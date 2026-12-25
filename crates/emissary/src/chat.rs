// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The chat gateway: one contract with every chat platform.
//!
//! A chat is paired with one person, and what is written there is theirs to
//! their own Aqua. The gateway reads what comes, has Sanctum say whose it is
//! and calls what that person may call, as any other surface does. It keeps
//! where each chat stands and nothing that was said.

use std::collections::{BTreeMap, BTreeSet};
use std::net::IpAddr;
use std::sync::{Arc, Mutex, PoisonError, Weak};
use std::time::Duration;

use hyper::Uri;
use prima::chat::{
    BridgeCx, BridgeError, BridgeRequest, BridgeResponse, ChatBridge, Inbound, Outbound, Sender,
    Sink,
};
use prima::secret::Secret;
use prima::task::{BoxFuture, Canceller, Token};
use prima::teller::{RequestHead, SendLimits};
use prima::{CardId, Class, OpName, Refusal, Seq, StandingId, StreamName, ThreadRef};
use sanctum::{Attach, CHANNELS, Caller, Event, Pairing, RawCall, RawSubject, Subscription};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;
use tokio::sync::watch;
use tokio::time::{Instant, sleep};

use crate::Home;
use crate::tables::Place;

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

/// A chat the gateway carries.
struct Carried {
    over: Canceller,
    /// Whether whoever carries it is still there.
    alive: Weak<()>,
}

impl Gateway {
    pub(crate) fn new(home: Arc<Home>, bridges: Vec<Box<dyn ChatBridge>>) -> Self {
        let bridges = bridges.into_iter().map(Arc::from).collect();
        Self { home, bridges }
    }

    /// Carries each chat there is, from when it waits for its code until it
    /// acts no more. One that ends by itself is begun again.
    pub(crate) async fn run(self: Arc<Self>) {
        let (sanctum, closing) = (&self.home.sanctum, self.home.closing());
        let mut changed = sanctum.store().signal(CHANNELS);
        let mut carried: BTreeMap<StandingId, Carried> = BTreeMap::new();
        while !closing.is_cancelled() {
            // Marked as seen before the rows are read.
            changed.borrow_and_update();
            if let Ok(live) = sanctum.channels().live().await {
                carried.retain(|channel, it| {
                    let stays = live.iter().any(|(live, _)| live == channel);
                    if !stays {
                        it.over.cancel();
                    }
                    stays && it.alive.strong_count() > 0
                });
                let channels = live.iter().map(|(channel, _)| *channel).collect();
                // What is left of one that is gone is looked for again.
                let _ = Place::forget_all_but(sanctum.store(), channels).await;
                for (channel, platform) in live {
                    let bridge = self.bridges.iter().find(|it| it.platform() == platform);
                    if let Some(bridge) = bridge.filter(|_| !carried.contains_key(&channel)) {
                        carried.insert(channel, self.begins(channel, bridge.clone()));
                    }
                }
            }
            tokio::select! {
                () = closing.cancelled() => {}
                _ = changed.changed() => {}
                () = sleep(LOOK_AGAIN) => {}
            }
        }
        carried.values().for_each(|it| it.over.cancel());
    }

    fn begins(&self, channel: StandingId, bridge: Arc<dyn ChatBridge>) -> Carried {
        let ((over, ended), there) = (Token::new(), Arc::new(()));
        let alive = Arc::downgrade(&there);
        let chat = Arc::new(Chat {
            home: self.home.clone(),
            channel,
            bridge,
            over: ended.or(&self.home.closing()),
            paired: watch::Sender::new(None),
            thread: watch::Sender::new(None),
            strangers: Mutex::default(),
        });
        let one = self.home.opened();
        let work = async move {
            chat.carried().await;
            drop((there, one));
        };
        self.home.tasks.effect("chat.channel", Box::pin(work));
        Carried { over, alive }
    }
}

/// Whom a chat is paired with: the platform's id of it, and who is spoken to
/// there.
#[derive(Clone)]
struct Paired {
    chat: String,
    caller: Caller,
}

/// One chat, while it is carried.
struct Chat {
    home: Arc<Home>,
    channel: StandingId,
    bridge: Arc<dyn ChatBridge>,
    /// Cancelled once it is carried no more.
    over: Token,
    /// None while it waits for its code.
    paired: watch::Sender<Option<Paired>>,
    /// The thread its person last wrote in from there, and the item after
    /// which it is read on.
    thread: watch::Sender<Option<(ThreadRef, Seq)>>,
    /// The chats nobody paired that were answered of late.
    strangers: Mutex<BTreeMap<String, Instant>>,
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

impl Chat {
    /// Carries the chat until it ends: what comes in, and what goes out.
    async fn carried(self: Arc<Self>) {
        let store = self.home.sanctum.store();
        let place = Place::moved(store, self.channel, |_| {}).await;
        let paired = self.home.sanctum.channels().paired(self.channel).await;
        let (Ok(place), Ok(paired)) = (place, paired) else {
            // The home could not say. Whoever began this begins it again.
            return;
        };
        if let Some((chat, caller)) = paired {
            self.paired.send_replace(Some(Paired { chat, caller }));
            let thread = place.thread.map(|thread| (thread, place.seq));
            self.thread.send_replace(thread);
        }
        // What goes out is begun beside this, each part a task of its own,
        // and ends by the same token.
        let speaks = self.clone().speaks();
        self.home.tasks.effect("chat.out", Box::pin(speaks));
        tokio::select! {
            () = self.over.cancelled() => {}
            () = self.hears(place.offset) => {}
        }
    }

    /// Has the bridge ask for what is written, again and again. It answers
    /// once the channel has ended.
    async fn hears(self: &Arc<Self>, mut offset: Option<String>) {
        let mut backoff = Backoff::new();
        loop {
            let sender = Arc::new(Attached(self.home.clone()));
            let cx = BridgeCx::new(self.channel, offset.clone(), sender);
            let why = match self.bridge.run(&cx, Arc::new(Received(self.clone()))).await {
                Ok(()) | Err(BridgeError::Ended) => return,
                Err(why) => why,
            };
            let place = Place::moved(self.home.sanctum.store(), self.channel, |_| {}).await;
            if let Ok(place) = place
                && place.offset != offset
            {
                // It got further than the last time.
                (offset, backoff) = (place.offset, Backoff::new());
            }
            sleep(backoff.after(why)).await;
        }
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
        let answer = gate.dispatch(caller, OpName::declared(name), call).await;
        answer.map_err(|why| why.refusal().clone())
    }

    /// Keeps where the platform's queue stands: what is before it was taken.
    async fn passes(&self, offset: String) -> Result<(), BridgeError> {
        let store = self.home.sanctum.store();
        let moved = Place::moved(store, self.channel, |place| place.offset = Some(offset));
        moved.await.map(drop).map_err(|_| BridgeError::Unavailable)
    }

    /// Says `body` in `chat`, as a task of its own: what comes in waits for
    /// nothing that goes out.
    fn replies(self: &Arc<Self>, chat: String, body: impl Into<String>) {
        let (this, out) = (
            self.clone(),
            Outbound {
                chat,
                body: body.into(),
            },
        );
        let one = self.home.opened();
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

    /// What somebody wrote whom the chat is not paired with: a pairing code,
    /// or nothing to anyone.
    async fn stranger(self: &Arc<Self>, message: Inbound) -> Result<(), BridgeError> {
        let Inbound {
            chat, user, body, ..
        } = message;
        let platform = self.bridge.platform();
        // What is no code by its shape is no try at one. It is answered as
        // any other that pairs nothing.
        if is_code(&body) {
            let pairing = Pairing {
                channel: self.channel,
                platform,
                chat: &chat,
                user: &user,
                code: Secret::new(body),
            };
            match self.home.sanctum.channels().redeem(pairing).await {
                Ok(caller) => {
                    let app = platform.name();
                    let paired = Paired {
                        chat: chat.clone(),
                        caller,
                    };
                    self.paired.send_replace(Some(paired));
                    let said = format!(
                        "This chat is paired with your CYFR. What you write here reaches your \
                         Aqua. {app} can read every message you and your Aqua send here."
                    );
                    self.replies(chat, said);
                    return Ok(());
                }
                Err(why) if may_pass(why.class) => return Err(BridgeError::Unavailable),
                Err(_) => {}
            }
        }
        if self.answers(&chat) {
            self.replies(chat, NOT_PAIRED);
        }
        Ok(())
    }

    /// Whether a chat nobody paired is answered now, and says that it was.
    fn answers(&self, chat: &str) -> bool {
        let now = Instant::now();
        let mut strangers = self
            .strangers
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        strangers.retain(|_, at| now.duration_since(*at) < STRANGER_EVERY);
        let answered = !strangers.contains_key(chat) && strangers.len() < MAX_STRANGERS;
        if answered {
            strangers.insert(chat.to_owned(), now);
        }
        answered
    }

    /// What its person wrote: a stop, or something for their Aqua.
    async fn own(self: &Arc<Self>, caller: &Caller, message: Inbound) -> Result<(), BridgeError> {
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

        let stops = message.body.trim() == "/stop";
        let thread = self.thread.borrow().map(|(thread, _)| thread);
        let answer = match (stops, thread) {
            (true, None) => {
                self.replies(message.chat, NOTHING_TO_STOP);
                return Ok(());
            }
            (true, Some(thread)) => {
                self.calls(caller, "thread.stop", None, &Stop { thread })
                    .await
            }
            (false, _) => {
                // The platform's own id of it: delivered twice, it is said
                // once.
                let idem = Some(format!("chat:{}:{}", self.channel, message.message));
                let send = Send {
                    body: &message.body,
                };
                self.calls(caller, "message.send", idem, &send).await
            }
        };
        match answer.map(|answer| read(&answer)) {
            Ok(Some(Answer::Sent { thread, seq })) => self.follows(thread, Seq(seq)).await?,
            Ok(Some(Answer::Idle {})) => self.replies(message.chat, NOTHING_TO_STOP),
            // The thread itself says so.
            Ok(Some(Answer::Stopped {})) => {}
            Ok(None) => self.replies(message.chat, NOT_KNOWN),
            // Whoever is spoken to there acts no more.
            Err(why) if why.class == Class::Unauthenticated => return Err(BridgeError::Ended),
            Err(why) if may_pass(why.class) => return Err(BridgeError::Unavailable),
            Err(why) if why.class == Class::Uncertain => self.replies(message.chat, NOT_KNOWN),
            Err(why) => self.replies(message.chat, why.message),
        }
        Ok(())
    }

    /// Reads `thread` on from what was written there, if it is another than
    /// the one that is read already.
    async fn follows(&self, thread: ThreadRef, from: Seq) -> Result<(), BridgeError> {
        if self.thread.borrow().is_some_and(|(read, _)| read == thread) {
            return Ok(());
        }
        let store = self.home.sanctum.store();
        let moved = Place::moved(store, self.channel, move |place| {
            (place.thread, place.seq) = (Some(thread), from);
        });
        moved.await.map_err(|_| BridgeError::Unavailable)?;
        self.thread.send_replace(Some((thread, from)));
        Ok(())
    }
}

/// Takes what a chat's bridge was sent.
struct Received(Arc<Chat>);

impl Sink for Received {
    fn take(&self, message: Inbound, offset: String) -> BoxFuture<'_, Result<(), BridgeError>> {
        let Self(chat) = self;
        Box::pin(async move {
            let channels = chat.home.sanctum.channels();
            let caller = channels.caller(chat.channel, &message.chat, &message.user);
            match caller.await {
                Ok(caller) => chat.own(&caller, message).await?,
                Err(why) if why.class == Class::Unauthenticated => chat.stranger(message).await?,
                Err(_) => return Err(BridgeError::Unavailable),
            }
            // Only once it was taken: what is taken twice is said once, and
            // what is passed by is never said.
            chat.passes(offset).await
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
            head: RequestHead {
                method,
                url,
                headers,
            },
            address: (address, port).into(),
            placement,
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

impl Chat {
    /// Tells the chat, once it is paired, what its person's Aqua says there
    /// and which cards wait for them.
    async fn speaks(self: Arc<Self>) {
        let mut paired = self.paired.subscribe();
        let paired = tokio::select! {
            () = self.over.cancelled() => return,
            paired = paired.wait_for(Option::is_some) => paired.ok().and_then(|it| it.clone()),
        };
        let Some(paired) = paired else {
            return;
        };
        let cards = self.clone().tells_cards(paired.clone());
        self.home.tasks.effect("chat.cards", Box::pin(cards));

        // A turn that began before its day ended answers in that day's
        // thread, though its person has written in the next one's since. So
        // the one before is read too.
        let (mut threads, mut before) = (self.thread.subscribe(), None::<Canceller>);
        let mut last = None::<Canceller>;
        loop {
            let thread = *threads.borrow_and_update();
            if let Some((thread, after)) = thread {
                let (over, ended) = Token::new();
                if let Some(oldest) = std::mem::replace(&mut before, last.replace(over)) {
                    oldest.cancel();
                }
                let tells = self
                    .clone()
                    .tells_thread(paired.clone(), thread, after, ended);
                self.home.tasks.effect("chat.thread", Box::pin(tells));
            }
            let changed = tokio::select! {
                () = self.over.cancelled() => return,
                changed = threads.changed() => changed,
            };
            if changed.is_err() {
                return;
            }
        }
    }

    async fn tells_thread(
        self: Arc<Self>,
        paired: Paired,
        thread: ThreadRef,
        after: Seq,
        ended: Token,
    ) {
        #[derive(Serialize)]
        struct Subject {
            thread: ThreadRef,
        }
        let (over, _one) = (self.over.or(&ended), self.home.opened());
        let caller = paired.caller.clone();
        let subject = Subject { thread };
        let mut reading = Reading::new(&self, caller, "thread.events", &subject, over);
        reading.after = Some(after);
        while let Some(Event { seq, data }) = reading.next().await {
            if let Some(body) = told(&data) {
                let chat = paired.chat.clone();
                if !self.delivers(Outbound { chat, body }).await {
                    return;
                }
            }
            // Said and then kept: an item is said twice rather than never.
            let store = self.home.sanctum.store();
            let moved = Place::moved(store, self.channel, move |place| {
                if place.thread == Some(thread) {
                    place.seq = place.seq.max(seq);
                }
            });
            // One that is not kept is said again after the next opening.
            let _ = moved.await;
        }
    }

    async fn tells_cards(self: Arc<Self>, paired: Paired) {
        #[derive(Serialize)]
        struct Subject {}
        let (over, _one) = (self.over.clone(), self.home.opened());
        let caller = paired.caller.clone();
        let mut reading = Reading::new(&self, caller, "system.cards", &Subject {}, over);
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
            if shown.insert(card.card) {
                let (chat, body) = (paired.chat.clone(), card.preview());
                if !self.delivers(Outbound { chat, body }).await {
                    return;
                }
            }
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
    fn new(
        chat: &Chat,
        caller: Caller,
        name: &'static str,
        subject: &impl Serialize,
        over: Token,
    ) -> Self {
        Self {
            home: chat.home.clone(),
            caller,
            name,
            subject: serde_json::value::to_raw_value(subject).ok().map(Arc::from),
            after: None,
            opened: None,
            over,
        }
    }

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

#[cfg(test)]
mod tests;
