// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One bot, and what comes to it: whose each message is, and what it asks.

use std::collections::BTreeMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use prima::chat::{BridgeCx, BridgeError, Inbound, Press, Said, Sink, Transport};
use prima::digest::Digest;
use prima::secret::Secret;
use prima::task::{BoxFuture, Canceller, Token};
use prima::{CardId, Class, EntryId, OpName, Refusal, Seq, Stage, StandingId, ThreadRef};
use sanctum::{Answered, Caller, Channels, Paired, Posted, RawCall, Writer, Written};
use serde::{Deserialize, Serialize};
use tokio::time::{Instant, sleep};

use super::voice::Voice;
use super::{Backoff, HEALTHY, REPEATS_FOR_MS, card, lock, may_pass, read};
use crate::tables::{self, Told};

/// How often a chat nobody paired is answered, and how many such chats are
/// in that time.
const STRANGER_EVERY: Duration = Duration::from_secs(10 * 60);
const MAX_STRANGERS: usize = 32;
/// Said to every one of them alike, whatever they wrote.
const NOT_PAIRED: &str = "This chat isn't connected to a CYFR. To connect it, start in CYFR and \
    send the code it shows you to this chat.";
const NOTHING_TO_STOP: &str = "Your Aqua isn't doing anything in this chat.";
const NOT_KNOWN: &str =
    "CYFR can't tell whether that reached your Aqua. Look in CYFR before you send it again.";
/// Said of a button that was shown in another chat, or in this one before it
/// was paired anew.
const NOT_SHOWN_HERE: &str =
    "That button doesn't belong to this chat. Open CYFR to answer the card.";
/// Said to a command for what is done in CYFR alone.
const IN_CYFR: &str = "Open CYFR to do that.";
/// Those commands. What begins with one is said to nobody's Aqua.
const COMMANDS_IN_CYFR: [&str; 3] = ["/new", "/threads", "/crew"];

/// One bot, for as long as a chat is paired through it or waits to be. Its
/// platform keeps one queue for it, and hands each message to one reader:
/// this is the one, for every chat.
pub(super) struct Bot {
    /// What it says, by whichever of its channels: the one it names is none
    /// of them in particular.
    voice: Voice,
    bot: EntryId,
    /// The channels there are of it, by any of which it is read.
    channels: Mutex<Vec<StandingId>>,
    /// The one it is being read by, and what ends that.
    read_by: Mutex<Option<(StandingId, Canceller)>>,
    /// How many messages were taken by a bridge that reads.
    taken: AtomicU64,
    /// The chats nobody paired that were answered of late.
    strangers: Mutex<BTreeMap<String, Instant>>,
}

impl Bot {
    pub(super) fn new(voice: Voice, bot: EntryId, channels: Vec<StandingId>) -> Self {
        Self {
            voice,
            bot,
            channels: Mutex::new(channels),
            read_by: Mutex::default(),
            taken: AtomicU64::new(0),
            strangers: Mutex::default(),
        }
    }

    /// The channel it is read by now.
    fn channel(&self) -> Option<StandingId> {
        lock(&self.channels).first().copied()
    }

    /// Whether `channel` is one of its.
    pub(super) fn is_read_for(&self, channel: StandingId) -> bool {
        lock(&self.channels).contains(&channel)
    }

    /// Has it be read by one of `channels` from now on. What is read by
    /// another ends here, a socket that is open above all.
    pub(super) fn goes_by(&self, channels: Vec<StandingId>) {
        if let Some((by, ends)) = &*lock(&self.read_by)
            && !channels.contains(by)
        {
            ends.cancel();
        }
        *lock(&self.channels) = channels;
    }

    pub(super) async fn hears(self: Arc<Self>) {
        let over = &self.voice.over;
        match self.voice.bridge.transport() {
            // Its platform brings what is written by itself.
            Transport::Webhook(_) => over.cancelled().await,
            Transport::Poll | Transport::Socket => tokio::select! {
                () = over.cancelled() => {}
                () = self.asks() => {}
            },
        }
    }

    /// Has the bridge ask for what is written, again and again. It answers
    /// once there is no channel to ask by.
    async fn asks(self: &Arc<Self>) {
        let store = self.voice.home.sanctum.store();
        let (mut backoff, mut failed) = (Backoff::new(), None);
        loop {
            if let Some(why) = failed.take() {
                sleep(backoff.after(why)).await;
            }
            let Some(channel) = self.channel() else {
                return;
            };
            let (began, before) = (Instant::now(), self.taken.load(Ordering::Relaxed));
            let ended = match tables::taken(store, self.bot).await {
                Err(_) => Err(BridgeError::Unavailable),
                Ok(offset) => self.asks_by(channel, offset).await,
            };
            // It was of some use. That a session was begun is none: one that
            // ends at once is begun again no sooner for it.
            let took = self.taken.load(Ordering::Relaxed) != before;
            if took || began.elapsed() >= HEALTHY {
                backoff = Backoff::new();
            }
            let why = ended.err().unwrap_or(BridgeError::Ended);
            // The channel it was read by may have ended with others there.
            let passes_on = why == BridgeError::Ended && self.channel() != Some(channel);
            failed = (!passes_on).then_some(why);
        }
    }

    /// The same once, by the right of `channel` and for as long as it is
    /// one of the bot's.
    async fn asks_by(
        self: &Arc<Self>,
        channel: StandingId,
        offset: Option<String>,
    ) -> Result<(), BridgeError> {
        let (ends, ended) = Token::new();
        *lock(&self.read_by) = Some((channel, ends));
        // It may have gone just before that was said.
        if !lock(&self.channels).contains(&channel) {
            return Err(BridgeError::Ended);
        }
        let cx = BridgeCx::new(channel, offset, self.voice.sender());
        let sink = Arc::new(Received(self.clone()));
        tokio::select! {
            () = ended.cancelled() => Err(BridgeError::Ended),
            ended = self.voice.bridge.run(&cx, sink) => ended,
        }
    }

    fn voice(&self, channel: StandingId) -> Voice {
        Voice {
            channel,
            ..self.voice.clone()
        }
    }

    /// Whatever somebody wrote or pressed: their person's own, a pairing
    /// code, or nothing to anyone. What a platform `posted` is held to the
    /// channel it was posted to.
    pub(super) async fn takes(
        &self,
        message: Inbound,
        posted: Option<&Posted>,
    ) -> Result<(), BridgeError> {
        let Inbound {
            chat,
            user,
            message,
            said,
        } = message;
        let written = Written {
            platform: self.voice.bridge.platform(),
            bot: self.bot,
            chat,
            user,
            message,
        };
        let channels: Channels = self.voice.home.sanctum.channels();
        let channels = match posted {
            Some(posted) => channels.by_post(posted),
            None => channels,
        };
        let writer = channels.writer(&written).await;
        let writer = writer.map_err(|_| BridgeError::Unavailable)?;
        if let Writer::Theirs(paired) | Writer::TheirCode(paired) = &writer {
            self.voice.windows.opens(paired.channel);
        }
        if let Writer::TheirCode(paired) = writer {
            // It did all it is for when it paired them. Whether they were
            // told so before it came again is not known.
            self.greets(&paired);
            return Ok(());
        }
        // What is no code by its shape is no try at one. It is answered as
        // any other that pairs nothing.
        if let Said::Text(body) = &said
            && is_code(body)
        {
            match channels.redeem(&written, Secret::new(body.clone())).await {
                Ok(paired) => {
                    self.greets(&paired);
                    return Ok(());
                }
                // Whoever guesses too often holds up nobody else's messages:
                // what they wrote pairs nothing, and does not come again.
                Err(why) if why.class != Class::RateLimited && may_pass(why.class) => {
                    return Err(BridgeError::Unavailable);
                }
                Err(_) => {}
            }
        }
        match (writer, said) {
            (Writer::Theirs(paired), Said::Text(body)) => {
                self.own(paired, &written.message, &body).await
            }
            (Writer::Theirs(paired), Said::Pressed(press)) => {
                self.answers_card(paired, &written.message, press).await
            }
            (Writer::TheirCode(_) | Writer::Stranger, _) => {
                if self.answers(&written.chat)
                    && let Some(channel) = self.channel()
                {
                    self.voice(channel).replies(written.chat, NOT_PAIRED);
                }
                Ok(())
            }
        }
    }

    /// Tells a chat that it is paired, what is said there from now on, and who
    /// else reads it.
    fn greets(&self, paired: &Paired) {
        let app = self.voice.bridge.platform().name();
        let said = format!(
            "This chat is connected to this CYFR. What you write here goes to your Aqua, and it \
             answers here. You also hear here when a card is waiting for you. {app} can read \
             every message you and your Aqua send here."
        );
        self.voice(paired.channel)
            .replies(paired.chat.clone(), said);
    }

    /// Whether a chat nobody paired is answered now, and says that it was.
    fn answers(&self, chat: &str) -> bool {
        let (now, mut strangers) = (Instant::now(), lock(&self.strangers));
        strangers.retain(|_, at| now.duration_since(*at) < STRANGER_EVERY);
        let answered = !strangers.contains_key(chat) && strangers.len() < MAX_STRANGERS;
        if answered {
            strangers.insert(chat.to_owned(), now);
        }
        answered
    }

    /// The key of what `message` asks there, made of the platform's own id of it:
    /// delivered twice, it is done once, also where the chat was paired again
    /// meanwhile. An id is as long as its platform likes and of any characters, and
    /// a key is not: it has the hash of it.
    fn once(&self, chat: &str, message: &str) -> String {
        let platform = self.voice.bridge.platform().name();
        let bot = self.bot.to_string();
        let parts = [platform, &bot, chat, message].map(|it| format!("{}:{it}", it.len()));
        let said = Digest::of(parts.concat().as_bytes()).hex();
        format!("chat:{said}")
    }

    /// Calls `name` as whoever is spoken to there.
    async fn calls(
        &self,
        caller: &Caller,
        name: &'static str,
        idem: Option<String>,
        args: &impl Serialize,
    ) -> Result<Answered, Refusal> {
        let call = RawCall {
            idem,
            ..RawCall::of(args)?
        };
        let gate = self.voice.home.sanctum.gate();
        let answered = gate.dispatch(caller, OpName::declared(name), call).await;
        answered.map_err(|why| why.refusal().clone())
    }

    /// What its person wrote: a stop, what is done in CYFR alone, or
    /// something for their Aqua.
    async fn own(&self, paired: Paired, message: &str, body: &str) -> Result<(), BridgeError> {
        #[derive(Serialize)]
        struct Send<'a> {
            body: &'a str,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "snake_case")]
        enum Answer {
            Sent { thread: ThreadRef, seq: u64 },
        }

        let Paired {
            channel,
            chat,
            caller,
        } = paired;
        let (store, voice) = (self.voice.home.sanctum.store(), self.voice(channel));
        let command = body.split_whitespace().next();
        if command.is_some_and(|command| COMMANDS_IN_CYFR.contains(&command)) {
            voice.replies(chat, IN_CYFR);
            return Ok(());
        }
        let idem = self.once(&chat, message);
        if body.trim() == "/stop" {
            return self.stops(&voice, (channel, chat), &caller, idem).await;
        }
        let send = Send { body };
        let answer = self.calls(&caller, "message.send", Some(idem), &send);
        match answer
            .await
            .map(|it| (read(&it.answer), it.place.map(|at| (at, it.is_repeat))))
        {
            Ok((Some(Answer::Sent { thread, seq }), Some(said))) => {
                let on = Told {
                    thread,
                    seq: Seq(seq),
                };
                let follows = tables::follows(store, channel, on, said).await;
                follows.map_err(|_| BridgeError::Unavailable)
            }
            // Whatever was sent is written down.
            Ok((Some(Answer::Sent { .. }) | None, _)) => {
                voice.replies(chat, NOT_KNOWN);
                Ok(())
            }
            Err(why) => not_done(&voice, chat, why),
        }
    }

    /// Stops what goes on in the thread the chat is in, as the message with the key
    /// `message` asks. It is that once, whatever it came to, and a message that
    /// comes again says nothing: what it stops now would be something that began
    /// since. A stop that was answered is the Gate's to know again. One that was
    /// refused, or came before the chat had a thread, is noted here.
    async fn stops(
        &self,
        voice: &Voice,
        (channel, chat): (StandingId, String),
        caller: &Caller,
        message: String,
    ) -> Result<(), BridgeError> {
        #[derive(Serialize)]
        struct Stop {
            thread: ThreadRef,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "snake_case")]
        enum Answer {
            Stopped {},
            Idle {},
        }

        let store = self.voice.home.sanctum.store();
        let away = |_| BridgeError::Unavailable;
        let came = tables::stopped_nothing(store, message.clone()).await;
        if came.map_err(away)? {
            return Ok(());
        }
        let refused = match tables::told(store, channel).await.map_err(away)? {
            Some(Told { thread, .. }) => {
                let (idem, stop) = (Some(message.clone()), Stop { thread });
                match self.calls(caller, "thread.stop", idem, &stop).await {
                    Ok(it) => {
                        match read(&it.answer) {
                            _ if it.is_repeat => {}
                            // The thread itself says so.
                            Some(Answer::Stopped {}) => {}
                            Some(Answer::Idle {}) => voice.replies(chat, NOTHING_TO_STOP),
                            None => voice.replies(chat, NOT_KNOWN),
                        }
                        return Ok(());
                    }
                    Err(why) if may_pass(why.class) => return Err(BridgeError::Unavailable),
                    // It came before, when the chat was in another thread.
                    Err(why) if why.stage == Stage::Once => return Ok(()),
                    Err(why) => Some(why),
                }
            }
            None => None,
        };
        let noted = tables::stops_nothing(store, message, REPEATS_FOR_MS).await;
        noted.map_err(away)?;
        match refused {
            Some(why) => not_done(voice, chat, why),
            None => {
                voice.replies(chat, NOTHING_TO_STOP);
                Ok(())
            }
        }
    }

    /// Has the card `press` names be answered with what was pressed. Whether
    /// that may be answered from a chat is for Sanctum to say, and what it
    /// refuses is said there in its own words.
    async fn answers_card(
        &self,
        paired: Paired,
        message: &str,
        press: Press,
    ) -> Result<(), BridgeError> {
        #[derive(Serialize)]
        struct Settle {
            card: CardId,
            revision: u64,
            verdict: &'static str,
        }

        let Paired {
            channel,
            chat,
            caller,
        } = paired;
        let voice = self.voice(channel);
        let Press {
            channel: shown_in,
            card,
            revision,
            verdict,
        } = press;
        // Its person may have more chats than one, and what each may answer
        // is its own.
        if shown_in != channel {
            voice.replies(chat, NOT_SHOWN_HERE);
            return Ok(());
        }
        let settle = Settle {
            card,
            revision,
            verdict: verdict.word(),
        };
        let idem = Some(self.once(&chat, message));
        match self.calls(&caller, "system.settle", idem, &settle).await {
            Ok(_) => {
                voice.replies(chat, card::done(verdict));
                Ok(())
            }
            Err(why) => not_done(&voice, chat, why),
        }
    }
}

/// What becomes of a message whose call was refused.
fn not_done(voice: &Voice, chat: String, why: Refusal) -> Result<(), BridgeError> {
    match why.class {
        // Its right ended as it was taken: whoever writes there next is
        // looked up anew.
        Class::Unauthenticated => {}
        class if may_pass(class) => return Err(BridgeError::Unavailable),
        Class::Uncertain => voice.replies(chat, NOT_KNOWN),
        _ => voice.replies(chat, why.message),
    }
    Ok(())
}

/// Takes what a bot's bridge was sent.
struct Received(Arc<Bot>);

impl Sink for Received {
    fn take(
        &self,
        message: Inbound,
        offset: Option<String>,
    ) -> BoxFuture<'_, Result<(), BridgeError>> {
        Box::pin(async move {
            self.0.takes(message, None).await?;
            self.0.taken.fetch_add(1, Ordering::Relaxed);
            // Only once it was taken: what is taken twice is said once, and
            // what is passed by is never said.
            match offset {
                Some(offset) => self.keeps(offset).await,
                None => Ok(()),
            }
        })
    }

    fn keeps(&self, offset: String) -> BoxFuture<'_, Result<(), BridgeError>> {
        let Self(bot) = self;
        Box::pin(async move {
            let store = bot.voice.home.sanctum.store();
            let takes = tables::takes(store, bot.bot, offset).await;
            takes.map_err(|_| BridgeError::Unavailable)
        })
    }
}

/// Whether `text` may be a pairing code, by the shape `channel.pair`
/// declares for one.
fn is_code(text: &str) -> bool {
    let text = text.trim();
    (8..=16).contains(&text.len()) && text.bytes().all(|b| b.is_ascii_alphanumeric())
}
