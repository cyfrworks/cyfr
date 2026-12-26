// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The chat gateway: one contract with every chat platform.
//!
//! A chat is paired with one person, and what is written there is theirs to
//! their own Aqua. The gateway reads what comes to each bot, once however
//! many chats are paired through it, has Sanctum say whose it is and calls
//! what that person may call, as any other surface does. It keeps how far
//! each bot was read and each chat was told, and nothing that was said.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::net::IpAddr;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use hyper::Uri;
use prima::chat::{
    BridgeCx, BridgeError, BridgeRequest, BridgeResponse, ChatBridge, Inbound, Outbound, Platform,
    Sender, Sink,
};
use prima::secret::Secret;
use prima::task::{BoxFuture, Canceller, Token};
use prima::teller::{RequestHead, SendLimits};
use prima::{CardId, Class, EntryId, OpName, Refusal, Seq, StandingId, StreamName, ThreadRef};
use sanctum::{
    Attach, CHANNELS, Caller, Channel, Event, Paired, RawCall, RawSubject, Subscription, Writer,
    Written,
};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;
use tokio::time::{Instant, sleep};

use crate::Home;
use crate::tables::{self, FOLLOWED, Told};

/// How often the gateway looks which chats there are, when nothing told it
/// that they changed.
const LOOK_AGAIN: Duration = Duration::from_secs(30);
/// How long a chat that failed waits before it is tried again: twice as long
/// each time, and the most where its platform refuses its bot.
const FIRST_RETRY: Duration = Duration::from_secs(1);
const LAST_RETRY: Duration = Duration::from_secs(60);
const REFUSED_RETRY: Duration = Duration::from_secs(5 * 60);

/// What one request to a platform may be and take. A request for messages is
/// held open by the platform for less than that.
const LIMITS: SendLimits = SendLimits {
    request_bytes: 256 * 1024,
    response_bytes: 4 * 1024 * 1024,
    timeout_ms: 60_000,
};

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

pub(crate) struct Gateway {
    home: Arc<Home>,
    bridges: Vec<Arc<dyn ChatBridge>>,
}

/// What the gateway keeps going.
struct Kept<T> {
    it: Arc<T>,
    over: Canceller,
    /// Whether whoever keeps it going is still there.
    alive: Weak<()>,
}

impl<T> Kept<T> {
    /// Whether it goes on. One that is not `wanted` any more is ended here,
    /// and one that ended by itself is begun anew by whoever keeps it.
    fn stays(&self, wanted: bool) -> bool {
        if !wanted {
            self.over.cancel();
        }
        wanted && self.alive.strong_count() > 0
    }
}

/// A bot, and the platform it is one of.
type BotId = (Platform, EntryId);

impl Gateway {
    pub(crate) fn new(home: Arc<Home>, bridges: Vec<Box<dyn ChatBridge>>) -> Self {
        let bridges = bridges.into_iter().map(Arc::from).collect();
        Self { home, bridges }
    }

    /// Reads each bot for as long as a chat is paired through it or waits to
    /// be, and tells each chat that is paired, until the home takes nothing
    /// new.
    pub(crate) async fn run(self: Arc<Self>) {
        let (sanctum, closing) = (&self.home.sanctum, self.home.closing());
        let mut changed = sanctum.store().signal(CHANNELS);
        let mut bots: HashMap<BotId, Kept<Bot>> = HashMap::new();
        let mut chats: BTreeMap<StandingId, Kept<Chat>> = BTreeMap::new();
        while !closing.is_cancelled() {
            // Marked as seen before the rows are read.
            changed.borrow_and_update();
            if let Ok(live) = sanctum.channels().live().await {
                self.keeps(live, &mut bots, &mut chats).await;
            }
            tokio::select! {
                () = closing.cancelled() => {}
                _ = changed.changed() => {}
                () = sleep(LOOK_AGAIN) => {}
            }
        }
        bots.values().for_each(|it| it.over.cancel());
        chats.values().for_each(|it| it.over.cancel());
    }

    /// Has what is kept going be what `live` needs, and no more.
    async fn keeps(
        &self,
        live: Vec<Channel>,
        bots: &mut HashMap<BotId, Kept<Bot>>,
        chats: &mut BTreeMap<StandingId, Kept<Chat>>,
    ) {
        let mut by_bot: HashMap<BotId, Vec<StandingId>> = HashMap::new();
        for channel in &live {
            let bot = (channel.platform, channel.bot);
            by_bot.entry(bot).or_default().push(channel.channel);
        }
        bots.retain(|bot, it| it.stays(by_bot.contains_key(bot)));
        let paired = |id: &StandingId| {
            live.iter()
                .any(|it| it.channel == *id && it.paired.is_some())
        };
        chats.retain(|channel, it| it.stays(paired(channel)));
        // What is left of one that is gone is looked for again.
        let (known, channels) = (
            by_bot.keys().map(|(_, bot)| *bot).collect(),
            live.iter().map(|it| it.channel).collect(),
        );
        let store = self.home.sanctum.store();
        let _ = tables::forget_all_but(store, known, channels).await;

        let bridge = |of| self.bridges.iter().find(|it| it.platform() == of).cloned();
        for (id @ (platform, bot), channels) in by_bot {
            if let Some(kept) = bots.get(&id) {
                kept.it.goes_by(channels);
            } else if let Some(bridge) = bridge(platform) {
                bots.insert(id, self.reads(bot, bridge, channels));
            }
        }
        for Channel {
            channel,
            platform,
            paired,
            ..
        } in live
        {
            if let (Some(paired), Some(bridge)) = (paired, bridge(platform))
                && !chats.contains_key(&channel)
            {
                chats.insert(channel, self.tells(paired, bridge));
            }
        }
    }

    fn reads(
        &self,
        bot: EntryId,
        bridge: Arc<dyn ChatBridge>,
        channels: Vec<StandingId>,
    ) -> Kept<Bot> {
        let (over, ended) = Token::new();
        let it = Arc::new(Bot {
            home: self.home.clone(),
            bridge,
            bot,
            over: ended.or(&self.home.closing()),
            channels: Mutex::new(channels),
            strangers: Mutex::default(),
        });
        let reads = it.clone().hears();
        let alive = self.goes_on("chat.bot", reads);
        Kept { it, over, alive }
    }

    fn tells(&self, paired: Paired, bridge: Arc<dyn ChatBridge>) -> Kept<Chat> {
        let ((over, ended), (ends, right_ended)) = (Token::new(), Token::new());
        let over_with = ended.or(&self.home.closing()).or(&right_ended);
        let it = Arc::new(Chat {
            voice: Voice {
                home: self.home.clone(),
                bridge,
                channel: paired.channel,
                over: over_with,
            },
            paired,
            ends,
        });
        let speaks = it.clone().speaks();
        let alive = self.goes_on("chat.out", speaks);
        Kept { it, over, alive }
    }

    /// Begins `work` as a task the home waits for as it closes, and answers
    /// what is there for as long as it goes on.
    fn goes_on(
        &self,
        name: &'static str,
        work: impl Future<Output = ()> + Send + 'static,
    ) -> Weak<()> {
        let there = Arc::new(());
        let (alive, one) = (Arc::downgrade(&there), self.home.opened());
        let work = async move {
            work.await;
            drop((there, one));
        };
        self.home.tasks.effect(name, Box::pin(work));
        alive
    }
}

/// The wait after a failure, and the one after that.
struct Backoff(Duration);

impl Backoff {
    const fn new() -> Self {
        Self(FIRST_RETRY)
    }

    fn after(&mut self, why: BridgeError) -> Duration {
        if why == BridgeError::Unauthorized {
            return REFUSED_RETRY;
        }
        let wait = self.0;
        self.0 = (self.0 * 2).min(LAST_RETRY);
        wait
    }
}

/// Whether the same call may well be taken a little later.
fn may_pass(class: Class) -> bool {
    matches!(
        class,
        Class::Unavailable | Class::Timeout | Class::NotOwner | Class::RateLimited
    )
}

/// What `answer` spells, as far as this file reads it.
fn read<T: DeserializeOwned>(answer: &RawValue) -> Option<T> {
    serde_json::from_str(answer.get()).ok()
}

fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

/// What a bot says in the chats of one channel, by that channel's right to
/// its token.
#[derive(Clone)]
struct Voice {
    home: Arc<Home>,
    bridge: Arc<dyn ChatBridge>,
    channel: StandingId,
    /// Cancelled once nothing more is to be said.
    over: Token,
}

impl Voice {
    /// Says `body` in `chat`, as a task of its own: what comes in waits for
    /// nothing that goes out.
    fn replies(&self, chat: String, body: impl Into<String>) {
        let out = Outbound {
            chat,
            body: body.into(),
        };
        let (this, one) = (self.clone(), self.home.opened());
        let work = async move {
            this.delivers(out).await;
            drop(one);
        };
        self.home.tasks.effect("chat.reply", Box::pin(work));
    }

    /// Has the platform take `out`, trying again while it may. False once
    /// the channel has ended: nothing more is said there. One the platform
    /// will not take, and one it may have taken, are not said again.
    async fn delivers(&self, out: Outbound) -> bool {
        let mut backoff = Backoff::new();
        while !self.over.is_cancelled() {
            let cx = BridgeCx::new(self.channel, None, Arc::new(Attached(self.home.clone())));
            let wait = match self.bridge.send(&cx, out.clone()).await {
                Ok(_) | Err(BridgeError::Malformed | BridgeError::Uncertain) => return true,
                Err(BridgeError::Ended) => return false,
                Err(why @ (BridgeError::Unauthorized | BridgeError::Unavailable)) => {
                    backoff.after(why)
                }
            };
            tokio::select! {
                () = self.over.cancelled() => {}
                () = sleep(wait) => {}
            }
        }
        false
    }
}

/// One bot, for as long as a chat is paired through it or waits to be. Its
/// platform keeps one queue for it, and hands each message to one reader:
/// this is the one, for every chat.
struct Bot {
    home: Arc<Home>,
    bridge: Arc<dyn ChatBridge>,
    bot: EntryId,
    /// Cancelled once no chat is its any more.
    over: Token,
    /// The channels there are of it, by any of which it is read.
    channels: Mutex<Vec<StandingId>>,
    /// The chats nobody paired that were answered of late.
    strangers: Mutex<BTreeMap<String, Instant>>,
}

impl Bot {
    /// The channel it is read by now.
    fn channel(&self) -> Option<StandingId> {
        lock(&self.channels).first().copied()
    }

    fn goes_by(&self, channels: Vec<StandingId>) {
        *lock(&self.channels) = channels;
    }

    async fn hears(self: Arc<Self>) {
        tokio::select! {
            () = self.over.cancelled() => {}
            () = self.asks() => {}
        }
    }

    /// Has the bridge ask for what is written, again and again. It answers
    /// once there is no channel to ask by.
    async fn asks(self: &Arc<Self>) {
        let store = self.home.sanctum.store();
        let (mut backoff, mut before) = (Backoff::new(), None);
        let mut failed = None;
        loop {
            let taken = tables::taken(store, self.bot).await;
            if let Ok(offset) = &taken
                && before.as_ref() != Some(offset)
            {
                // It got further than the last time.
                (before, backoff) = (Some(offset.clone()), Backoff::new());
            }
            if let Some(why) = failed.take() {
                sleep(backoff.after(why)).await;
            }
            let Some(channel) = self.channel() else {
                return;
            };
            let ended = match taken {
                Err(_) => Err(BridgeError::Unavailable),
                Ok(offset) => {
                    let sender = Arc::new(Attached(self.home.clone()));
                    let cx = BridgeCx::new(channel, offset, sender);
                    let sink = Arc::new(Received(self.clone()));
                    self.bridge.run(&cx, sink).await
                }
            };
            let why = ended.err().unwrap_or(BridgeError::Ended);
            // The channel it was read by may have ended with others there.
            let passes_on = why == BridgeError::Ended && self.channel() != Some(channel);
            failed = (!passes_on).then_some(why);
        }
    }

    fn voice(&self, channel: StandingId) -> Voice {
        Voice {
            home: self.home.clone(),
            bridge: self.bridge.clone(),
            channel,
            over: self.over.clone(),
        }
    }

    /// Whatever somebody wrote: their person's own to their Aqua, a pairing
    /// code, or nothing to anyone.
    async fn takes(&self, message: Inbound) -> Result<(), BridgeError> {
        let Inbound {
            chat,
            user,
            message,
            body,
        } = message;
        let written = Written {
            platform: self.bridge.platform(),
            bot: self.bot,
            chat,
            user,
            message,
        };
        let channels = self.home.sanctum.channels();
        let writer = channels.writer(&written).await;
        let writer = writer.map_err(|_| BridgeError::Unavailable)?;
        if let Writer::TheirCode(paired) = writer {
            // It did all it is for when it paired them. Whether they were
            // told so before it came again is not known.
            self.greets(&paired);
            return Ok(());
        }
        // What is no code by its shape is no try at one. It is answered as
        // any other that pairs nothing.
        if is_code(&body) {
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
        match writer {
            Writer::Theirs(paired) => self.own(paired, &written.message, &body).await,
            Writer::TheirCode(_) | Writer::Stranger => {
                if self.answers(&written.chat)
                    && let Some(channel) = self.channel()
                {
                    self.voice(channel).replies(written.chat, NOT_PAIRED);
                }
                Ok(())
            }
        }
    }

    /// Tells a chat that it is paired, and who else reads what is said there.
    fn greets(&self, paired: &Paired) {
        let app = self.bridge.platform().name();
        let said = format!(
            "This chat is paired with your CYFR. What you write here reaches your Aqua. {app} \
             can read every message you and your Aqua send here."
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
        let gate = self.home.sanctum.gate();
        let answered = gate.dispatch(caller, OpName::declared(name), call).await;
        match answered {
            Ok(answered) => Ok(answered.answer),
            Err(why) => Err(why.refusal().clone()),
        }
    }

    /// What its person wrote: a stop, or something for their Aqua.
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
            Sent { thread: ThreadRef, seq: u64 },
            Stopped {},
            Idle {},
        }

        let Paired {
            channel,
            chat,
            caller,
        } = paired;
        let (store, voice) = (self.home.sanctum.store(), self.voice(channel));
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
            // The platform's own id of it: delivered twice, it is said once.
            let idem = Some(format!("chat:{channel}:{message}"));
            self.calls(&caller, "message.send", idem, &Send { body })
                .await
        };
        match answer.map(|answer| read(&answer)) {
            Ok(Some(Answer::Sent { thread, seq })) => {
                let on = Told {
                    thread,
                    seq: Seq(seq),
                };
                let follows = tables::follows(store, channel, on).await;
                follows.map_err(|_| BridgeError::Unavailable)?;
            }
            Ok(Some(Answer::Idle {})) => voice.replies(chat, NOTHING_TO_STOP),
            // The thread itself says so.
            Ok(Some(Answer::Stopped {})) => {}
            Ok(None) => voice.replies(chat, NOT_KNOWN),
            // Its right ended as it was taken: whoever writes there next is
            // looked up anew.
            Err(why) if why.class == Class::Unauthenticated => {}
            Err(why) if may_pass(why.class) => return Err(BridgeError::Unavailable),
            Err(why) if why.class == Class::Uncertain => voice.replies(chat, NOT_KNOWN),
            Err(why) => voice.replies(chat, why.message),
        }
        Ok(())
    }
}

/// Takes what a bot's bridge was sent.
struct Received(Arc<Bot>);

impl Sink for Received {
    fn take(&self, message: Inbound, offset: String) -> BoxFuture<'_, Result<(), BridgeError>> {
        let Self(bot) = self;
        Box::pin(async move {
            bot.takes(message).await?;
            // Only once it was taken: what is taken twice is said once, and
            // what is passed by is never said.
            let store = bot.home.sanctum.store();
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

/// Sends a bridge's requests with its channel's token, which neither of
/// them sees.
struct Attached(Arc<Home>);

impl Attached {
    async fn sent(
        &self,
        channel: StandingId,
        request: BridgeRequest,
    ) -> Result<BridgeResponse, BridgeError> {
        let BridgeRequest {
            method,
            url,
            headers,
            body,
            placement,
        } = request;
        let sanctum = &self.0.sanctum;
        // Asked for each request: once the chat has ended none goes out.
        let allowed = sanctum.cards().channel(channel).await.map_err(|why| {
            if why.class == Class::Forbidden {
                BridgeError::Ended
            } else {
                BridgeError::Unavailable
            }
        })?;
        let target: Uri = url.parse().map_err(|_| BridgeError::Malformed)?;
        let host = target.host().ok_or(BridgeError::Malformed)?;
        let port = target.port_u16().unwrap_or(443);
        let addresses: Vec<IpAddr> = match tokio::net::lookup_host((host, port)).await {
            Ok(found) => found.map(|at| at.ip()).collect(),
            Err(_) => Vec::new(),
        };
        // The one rule of where a request may go, and the operator's word on
        // what is private.
        let address = self.0.site.egress.pick(host, addresses);
        let address = address.ok_or(BridgeError::Unavailable)?;
        let attach = Attach {
            // A chat's leave is for its channel, and names no one request.
            line: allowed.line(),
            head: RequestHead {
                method,
                url,
                headers,
            },
            address: (address, port).into(),
            placement,
            field: None,
            limits: LIMITS,
            body,
        };
        let mut answered = sanctum
            .custody()
            .send(allowed, attach)
            .await
            .map_err(|why| {
                match why.class {
                    Class::Uncertain | Class::Timeout => BridgeError::Uncertain,
                    // The token is not one for that address, or not for a chat.
                    Class::Forbidden => BridgeError::Unauthorized,
                    Class::InvalidArgument => BridgeError::Malformed,
                    _ => BridgeError::Unavailable,
                }
            })?;
        let mut body = Vec::new();
        while let Some(piece) = answered.body.next().await {
            // The teller holds the whole to `LIMITS`.
            body.extend(piece.map_err(|_| BridgeError::Uncertain)?);
        }
        Ok(BridgeResponse {
            status: answered.status,
            body,
        })
    }
}

impl Sender for Attached {
    fn send(
        &self,
        channel: StandingId,
        request: BridgeRequest,
    ) -> BoxFuture<'_, Result<BridgeResponse, BridgeError>> {
        Box::pin(self.sent(channel, request))
    }
}

/// One item of `thread.events`, as far as a chat is told of it.
#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum Happened {
    Message { author: Author, body: String },
    Turn { state: String },
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum Author {
    Person(serde::de::IgnoredAny),
    Aqua(serde::de::IgnoredAny),
}

/// What a chat is told of `item`: what the Aqua said, and that it was
/// stopped or could not. What its person wrote they know.
fn told(item: &RawValue) -> Option<String> {
    match read(item)? {
        Happened::Message {
            author: Author::Aqua(_),
            body,
        } => Some(body),
        Happened::Turn { state } if state == "stopped" => Some("Stopped.".to_owned()),
        Happened::Turn { state } if state == "failed" => {
            Some("Your Aqua could not answer.".to_owned())
        }
        Happened::Message { .. } | Happened::Turn { .. } => None,
    }
}

/// One item of `system.cards`, as Sanctum words it for this chat.
#[derive(Deserialize)]
struct Card {
    card: CardId,
    state: String,
    title: String,
    sentence: Option<String>,
    facts: Vec<Fact>,
}

#[derive(Deserialize)]
struct Fact {
    label: String,
    value: String,
    untrusted: bool,
}

/// The most of one fact that is said in a chat.
const MAX_FACT_CHARS: usize = 500;

/// `text` on one line, with nothing in it that is not shown.
fn plain(text: &str) -> String {
    let shown = |c: char| if c.is_control() { ' ' } else { c };
    let mut line: String = text.chars().take(MAX_FACT_CHARS).map(shown).collect();
    if text.chars().nth(MAX_FACT_CHARS).is_some() {
        line.push('…');
    }
    line
}

impl Card {
    /// What the chat is shown of it. It is answered in CYFR.
    fn preview(&self) -> String {
        let mut lines = vec![plain(&self.title)];
        lines.extend(self.sentence.as_deref().map(plain));
        for fact in &self.facts {
            // Somebody else's words, which may say anything.
            let whose = if fact.untrusted { " (not checked)" } else { "" };
            let (label, value) = (plain(&fact.label), plain(&fact.value));
            lines.push(format!("{label}{whose}: {value}"));
        }
        lines.push("Open CYFR to answer this.".to_owned());
        lines.join("\n")
    }
}

/// One chat that is paired, while it is told what its person's Aqua says.
struct Chat {
    paired: Paired,
    voice: Voice,
    /// Ends it once its right to read has ended. One that is given it back is
    /// begun anew.
    ends: Canceller,
}

impl Chat {
    /// Tells the chat what its person's Aqua says in the thread they wrote in
    /// last from there, and which cards wait for them.
    async fn speaks(self: Arc<Self>) {
        let tasks = &self.voice.home.tasks;
        let store = self.voice.home.sanctum.store();
        tasks.effect("chat.cards", Box::pin(self.clone().tells_cards()));

        // A turn that began before its day ended answers in that day's
        // thread, though its person has written in the next one's since. So
        // the one before is read too.
        let (mut before, mut last) = (None::<Canceller>, None::<Canceller>);
        let (mut followed, mut read) = (store.signal(FOLLOWED), None);
        loop {
            // Marked as seen before the row is read.
            followed.borrow_and_update();
            let told = tables::told(store, self.paired.channel).await;
            if let Ok(Some(told)) = told
                && read != Some(told.thread)
            {
                read = Some(told.thread);
                let (over, ended) = Token::new();
                if let Some(oldest) = std::mem::replace(&mut before, last.replace(over)) {
                    oldest.cancel();
                }
                let tells = self.clone().tells_thread(told, ended);
                tasks.effect("chat.thread", Box::pin(tells));
            }
            let unread = told.is_err();
            tokio::select! {
                () = self.voice.over.cancelled() => return,
                _ = followed.changed() => {}
                () = sleep(FIRST_RETRY), if unread => {}
            }
        }
    }

    async fn tells_thread(self: Arc<Self>, on: Told, passed: Token) {
        #[derive(Serialize)]
        struct Subject {
            thread: ThreadRef,
        }
        let (home, thread) = (&self.voice.home, on.thread);
        let (over, _one) = (self.voice.over.or(&passed), home.opened());
        let mut reading = self.reads("thread.events", &Subject { thread }, over);
        reading.after = Some(on.seq);
        while let Some(Event { seq, data }) = reading.next().await {
            if let Some(body) = told(&data)
                && !self.says(body).await
            {
                break;
            }
            // Said and then kept: an item is said twice rather than never.
            // One that is not kept is said again after the next opening.
            let store = home.sanctum.store();
            let _ = tables::tells(store, self.paired.channel, Told { thread, seq }).await;
        }
        if !passed.is_cancelled() {
            self.ends.cancel();
        }
    }

    async fn tells_cards(self: Arc<Self>) {
        #[derive(Serialize)]
        struct Subject {}
        let _one = self.voice.home.opened();
        let mut reading = self.reads("system.cards", &Subject {}, self.voice.over.clone());
        let mut shown = BTreeSet::new();
        while let Some(Event { data, .. }) = reading.next().await {
            let Some(card) = read::<Card>(&data) else {
                continue;
            };
            if card.state != "open" {
                shown.remove(&card.card);
                continue;
            }
            // Each is said once, however often it changes while it waits.
            if shown.insert(card.card) && !self.says(card.preview()).await {
                break;
            }
        }
        self.ends.cancel();
    }

    /// Says `body` there. False once nothing more is said there.
    async fn says(&self, body: String) -> bool {
        let chat = self.paired.chat.clone();
        self.voice.delivers(Outbound { chat, body }).await
    }

    fn reads(&self, name: &'static str, subject: &impl Serialize, over: Token) -> Reading {
        Reading {
            home: self.voice.home.clone(),
            caller: self.paired.caller.clone(),
            name,
            subject: serde_json::value::to_raw_value(subject).ok().map(Arc::from),
            after: None,
            opened: None,
            over,
        }
    }
}

/// A stream a chat reads for its person, opened again whenever it breaks
/// off and for as long as they may read it.
struct Reading {
    home: Arc<Home>,
    caller: Caller,
    name: &'static str,
    subject: Option<Arc<RawValue>>,
    /// The last item that was read.
    after: Option<Seq>,
    opened: Option<Subscription>,
    over: Token,
}

impl Reading {
    /// The next item in order. None once the chat is over or its right has
    /// ended: nothing is handed out after.
    async fn next(&mut self) -> Option<Event<Arc<RawValue>>> {
        let mut wait = Duration::ZERO;
        loop {
            if self.opened.is_none() {
                tokio::select! {
                    () = self.over.cancelled() => return None,
                    () = sleep(wait) => {}
                }
                self.opened = Some(self.opens().await?);
            }
            let opened = self.opened.as_mut()?;
            let item = tokio::select! {
                biased;
                () = self.over.cancelled() => return None,
                () = opened.ends.revoked.cancelled() => return None,
                item = opened.items.next() => item,
            };
            match item {
                Some(item) if self.after.is_none_or(|after| item.seq > after) => {
                    self.after = Some(item.seq);
                    return Some(item);
                }
                // Read before it broke off.
                Some(_) => {}
                None => (self.opened, wait) = (None, FIRST_RETRY),
            }
        }
    }

    /// Opens the stream from after the last item that was read, trying again
    /// while the home cannot say. None once the chat is over, or may not
    /// read it.
    async fn opens(&mut self) -> Option<Subscription> {
        let gate = self.home.sanctum.gate();
        let (mut after, mut backoff) = (self.after, Backoff::new());
        loop {
            let subject = RawSubject(self.subject.clone()?);
            let name = StreamName::declared(self.name);
            let opened = tokio::select! {
                () = self.over.cancelled() => return None,
                opened = gate.subscribe(&self.caller, name, subject, after) => opened,
            };
            let wait = match opened {
                Ok(opened) => return Some(opened),
                // More has happened since than is sent again: from as far
                // back as it goes.
                Err(why) if why.class == Class::Stale && after.is_some() => {
                    after = None;
                    continue;
                }
                Err(why) if may_pass(why.class) => backoff.after(BridgeError::Unavailable),
                Err(_) => return None,
            };
            tokio::select! {
                () = self.over.cancelled() => return None,
                () = sleep(wait) => {}
            }
        }
    }
}
