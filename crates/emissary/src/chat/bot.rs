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
use prima::{CardId, Class, EntryId, MessageId, OpName, Refusal, Seq, StandingId, ThreadRef};
use sanctum::{Caller, Channels, Paired, Posted, RawCall, Writer, Written};
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;
use tokio::time::{Instant, sleep};

use super::voice::Voice;
use super::{Backoff, HEALTHY, card, lock, may_pass, read};
use crate::tables::{self, Told};

/// How often a chat nobody paired is answered, and how many such chats are
/// in that time.
const STRANGER_EVERY: Duration = Duration::from_secs(10 * 60);
const MAX_STRANGERS: usize = 32;
/// Said to every one of them alike, whatever they wrote.
const NOT_PAIRED: &str = "This chat is not paired with a CYFR. To pair it, start in CYFR and \
    send the code it shows you here.";
const NOTHING_TO_STOP: &str = "Your Aqua is not doing anything here.";
const NOT_KNOWN: &str = "It is not known whether that reached your Aqua. Look at its answer \
    before you send it again.";
/// Said of a button that was shown in another chat, or in this one before it
/// was paired anew.
const NOT_SHOWN_HERE: &str = "That button is not of this chat. Open CYFR to answer it.";
/// Said to a command for what is done in CYFR alone.
const IN_CYFR: &str = "Open CYFR for that.";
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
            "This chat is paired with your CYFR. What you write here reaches your Aqua, which \
             answers you here. You are told here too when something waits for your yes. {app} can \
             read every message you and your Aqua send here."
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

    /// Calls `name` as whoever is spoken to there.
    async fn calls(
        &self,
        caller: &Caller,
        name: &'static str,
        idem: Option<String>,
        args: &impl Serialize,
    ) -> Result<Box<RawValue>, Refusal> {
        let call = RawCall {
            idem,
            ..RawCall::of(args)?
        };
        let gate = self.voice.home.sanctum.gate();
        let answered = gate.dispatch(caller, OpName::declared(name), call).await;
        match answered {
            Ok(answered) => Ok(answered.answer),
            Err(why) => Err(why.refusal().clone()),
        }
    }

    /// What its person wrote: a stop, what is done in CYFR alone, or
    /// something for their Aqua.
    async fn own(&self, paired: Paired, message: &str, body: &str) -> Result<(), BridgeError> {
        #[derive(Serialize)]
        struct Stop {
            thread: ThreadRef,
        }
        #[derive(Serialize)]
        struct Send<'a> {
            body: &'a str,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "snake_case")]
        enum Answer {
            Sent {
                message: MessageId,
                thread: ThreadRef,
                seq: u64,
            },
            Stopped {},
            Idle {},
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
        let asked_at = store.now().0;
        let answer = if body.trim() == "/stop" {
            let told = tables::told(store, channel).await;
            let Some(told) = told.map_err(|_| BridgeError::Unavailable)? else {
                voice.replies(chat, NOTHING_TO_STOP);
                return Ok(());
            };
            let stop = Stop {
                thread: told.thread,
            };
            self.calls(&caller, "thread.stop", None, &stop).await
        } else {
            let idem = Some(once(channel, message));
            self.calls(&caller, "message.send", idem, &Send { body })
                .await
        };
        match answer.map(|answer| read(&answer)) {
            Ok(Some(Answer::Sent {
                message,
                thread,
                seq,
            })) => {
                let on = Told {
                    thread,
                    seq: Seq(seq),
                };
                // One the platform delivers again was said when it first came.
                let new = message.minted_at() >= asked_at;
                let follows = tables::follows(store, channel, on, new).await;
                follows.map_err(|_| BridgeError::Unavailable)
            }
            Ok(Some(Answer::Idle {})) => {
                voice.replies(chat, NOTHING_TO_STOP);
                Ok(())
            }
            // The thread itself says so.
            Ok(Some(Answer::Stopped {})) => Ok(()),
            Ok(None) => {
                voice.replies(chat, NOT_KNOWN);
                Ok(())
            }
            Err(why) => not_done(&voice, chat, why),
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
        let idem = Some(once(channel, message));
        match self.calls(&caller, "system.settle", idem, &settle).await {
            Ok(_) => {
                voice.replies(chat, card::done(verdict));
                Ok(())
            }
            Err(why) => not_done(&voice, chat, why),
        }
    }
}

/// The key of what `message` asks of `channel`'s person, made of the
/// platform's own id of it: delivered twice, it is done once. An id is as
/// long as its platform likes and of any characters, and a key is not: it
/// has the hash of it.
fn once(channel: StandingId, message: &str) -> String {
    let message = Digest::of(message.as_bytes()).hex();
    format!("chat:{channel}:{message}")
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
