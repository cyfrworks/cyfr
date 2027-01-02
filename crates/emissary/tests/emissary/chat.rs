// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A chat from its pairing to its end, through the gateway and a bridge a
//! test plays the platform of.

use std::collections::{BTreeSet, VecDeque};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use emissary::Emissary;
use prima::chat::{
    BridgeCx, BridgeError, BridgeRequest, ChatBridge, Credential, Delivered, Inbound, InboundSink,
    Need, Outbound, Platform, Press, Pushed, RawPush, Said, Signed, Transport,
};
use prima::dest::Method;
use prima::task::BoxFuture;
use prima::teller::{Answer, Envelope, Job, TellerRefusal};
use prima::{Refusal, StandingId};
use sanctum::BegunBy;
use sanctum::testing::{FakeCustody, athanor_kept, stop};
use serde_json::{Value, json};
use tokio::sync::{mpsc, oneshot};
use tokio::task::JoinHandle;

use crate::support::{House, WITHIN};

pub const BOT: &str = "ent_01a09fee-045b-770b-b745-a62792bb8798";
const PAIRED: &str = "This chat is connected to this CYFR. What you write here goes to your Aqua, and it answers here. You also hear here when a card is waiting for you. Telegram can read every message you and your Aqua send here.";
pub const NOT_PAIRED: &str = "This chat isn't connected to a CYFR. To connect it, start in CYFR and send the code it shows you to this chat.";

/// What a chat is told that it is paired, on `app`.
pub fn paired_on(app: &str) -> String {
    PAIRED.replace("Telegram", app)
}

/// How the platform signs what it posts, where it does.
pub const SIGNED: Signed = Signed {
    header: "x-hub-signature-256",
    prefix: "sha256=",
};

/// The platform's side of every chat of a home.
#[derive(Clone)]
pub struct Platforms(Arc<Side>);

struct Side {
    platform: Platform,
    /// What it was sent for a chat, in order.
    said: mpsc::UnboundedSender<Outbound>,
    /// What it does not take, and why, before it takes anything more.
    refuses: Mutex<VecDeque<BridgeError>>,
    /// How many parts it takes of each of the next messages, and why not the
    /// rest. Of any other it takes the whole, in one.
    parts: Mutex<VecDeque<(usize, Option<BridgeError>)>>,
    /// What it delivers, each with its place in the queue, to whichever
    /// bridge asks: to one, however many do.
    queue: tokio::sync::Mutex<mpsc::UnboundedReceiver<(Inbound, String)>>,
    /// How much it took.
    sent: AtomicUsize,
    /// How many parts of what it was sent last it had by then.
    had: AtomicUsize,
    /// Where each bridge that began was told to go on from.
    began: Mutex<Vec<Option<String>>>,
    /// What became of each message that was delivered.
    took: mpsc::UnboundedSender<Result<(), BridgeError>>,
    /// Where requests go, for a bridge that sends them through the home.
    base: Option<&'static str>,
    /// Whether each asking for more is such a request too.
    asks: bool,
    /// What the next message waits for before it is answered: why it is not
    /// taken. It is, where that is never said.
    holds: Mutex<Option<oneshot::Receiver<BridgeError>>>,
}

/// A request to the bot at `base`.
pub fn posts(base: &str, method: &str, body: Vec<u8>) -> BridgeRequest {
    BridgeRequest {
        method: Method::Post,
        url: format!("{base}{method}"),
        headers: Vec::new(),
        body,
        credential: Credential::Bot,
    }
}

impl ChatBridge for Platforms {
    fn platform(&self) -> Platform {
        self.0.platform
    }

    fn transport(&self) -> Transport {
        match self.0.platform {
            Platform::WhatsApp => Transport::Webhook(SIGNED),
            Platform::Telegram | Platform::Slack | Platform::Discord => Transport::Poll,
        }
    }

    fn needs(&self) -> Vec<Need> {
        Vec::new()
    }

    fn reports_within(&self) -> Option<Duration> {
        let posts = self.0.platform == Platform::WhatsApp;
        posts.then_some(Duration::from_secs(60 * 60))
    }

    fn run<'a>(
        &'a self,
        cx: &'a BridgeCx,
        sink: InboundSink,
    ) -> BoxFuture<'a, Result<(), BridgeError>> {
        Box::pin(async move {
            let offset = cx.offset().map(str::to_owned);
            self.0.began.lock().unwrap().push(offset);
            let mut queue = self.0.queue.lock().await;
            loop {
                if let Some(base) = self.0.base.filter(|_| self.0.asks) {
                    cx.send(posts(base, "getUpdates", b"more".to_vec())).await?;
                }
                let Some((message, offset)) = queue.recv().await else {
                    return Ok(());
                };
                let taken = sink.take(message, Some(offset)).await;
                self.0.took.send(taken).unwrap();
                taken?;
            }
        })
    }

    /// A line for each: a chat, an id and what was written there, or an id
    /// alone of what did not reach anyone. One that is `lost` never will, and
    /// one that is `there` did. What was written `at` a time says that first.
    fn parse_push(&self, raw: &RawPush) -> Result<Vec<Pushed>, BridgeError> {
        let text = std::str::from_utf8(&raw.body).map_err(|_| BridgeError::Malformed)?;
        let read = |line: &str| match line.splitn(3, ' ').collect::<Vec<_>>()[..] {
            ["at", at, said] => match said.splitn(3, ' ').collect::<Vec<_>>()[..] {
                [chat, message, body] => {
                    Pushed::Said(wrote(chat, message, body), at.parse().unwrap())
                }
                _ => panic!("{said}"),
            },
            [chat, message, body] => Pushed::Said(wrote(chat, message, body), u64::MAX),
            ["there", message] => Pushed::Arrived(message.to_owned()),
            ["lost", message] => Pushed::Refused(message.to_owned()),
            _ => Pushed::Undelivered(line.to_owned()),
        };
        Ok(text.lines().map(read).collect())
    }

    fn send<'a>(
        &'a self,
        cx: &'a BridgeCx,
        out: Outbound,
        taken: usize,
    ) -> BoxFuture<'a, Result<Delivered, BridgeError>> {
        Box::pin(async move {
            if let Some(base) = self.0.base {
                let body = out.body.clone().into_bytes();
                let answer = cx.send(posts(base, "sendMessage", body)).await?;
                assert_eq!((answer.status, answer.body), (200, b"whole".to_vec()));
            }
            if let Some(why) = self.0.refuses.lock().unwrap().pop_front() {
                return Err(why);
            }
            self.0.had.store(taken, Ordering::Relaxed);
            self.0.said.send(out).unwrap();
            let held = self.0.holds.lock().unwrap().take();
            if let Some(why) = held
                && let Ok(why) = why.await
            {
                return Err(why);
            }
            let parts = self.0.parts.lock().unwrap().pop_front();
            let (parts, missing) = parts.unwrap_or((1, None));
            let sent = self.0.sent.fetch_add(parts, Ordering::Relaxed);
            let messages = (1..=parts).map(|part| format!("sent-{}", sent + part));
            Delivered::of(messages.collect(), missing)
        })
    }
}

/// What `chat`'s person wrote.
pub fn wrote(chat: &str, message: &str, body: &str) -> Inbound {
    Inbound {
        chat: chat.to_owned(),
        user: format!("user of {chat}"),
        message: message.to_owned(),
        said: Said::Text(body.to_owned()),
    }
}

/// A house with a bot in Alice's vault, and the platform it is a bot of.
pub struct Chats {
    pub house: House,
    pub cookie: String,
    platform: Platform,
    delivers: mpsc::UnboundedSender<(Inbound, String)>,
    said: mpsc::UnboundedReceiver<Outbound>,
    took: mpsc::UnboundedReceiver<Result<(), BridgeError>>,
    platforms: Platforms,
    carries: JoinHandle<()>,
    place: u64,
}

pub fn carries(emissary: &Arc<Emissary>) -> JoinHandle<()> {
    let emissary = emissary.clone();
    tokio::spawn(async move { emissary.run_chat().await })
}

pub fn sealed() -> Result<Answer, Refusal> {
    let envelope = Envelope("sealed-by-the-teller".to_owned());
    Ok(Answer::Sealed { envelope })
}

/// What puts a credential for `host` in its person's vault.
/// A secret that signs is sent nowhere.
pub fn credential(entry: &str, kind: &str, host: &str) -> Value {
    let mut args = json!({
        "entry": entry, "revision": 1, "name": kind, "kind": kind,
        "destination": {
            "hosts": [host], "scheme": "https", "port": 443, "methods": ["POST"], "paths": [],
        },
        "disclosable": false,
        "sealed": {
            "kid": "intake-1", "enc": "e".repeat(87), "ciphertext": "c".repeat(40),
        },
    });
    if kind == "signing" {
        args.as_object_mut().unwrap().remove("destination");
    } else {
        args["placement"] = "/bot{}".into();
    }
    args
}

/// The secret what WhatsApp posts is signed with, in Alice's vault.
const SIGNER: &str = "ent_01a09fee-045b-770b-b745-a62792bb8802";

impl Chats {
    pub async fn new() -> Self {
        Self::with(None, false, |custody| custody).await
    }

    /// Of a platform that posts what is written.
    pub async fn posted(script: impl FnOnce(FakeCustody) -> FakeCustody) -> Self {
        let script = |custody: FakeCustody| script(custody.answers(sealed()));
        let chats = Self::on(Platform::WhatsApp, None, false, script).await;
        chats.stores(SIGNER, "signing", "graph.facebook.com").await;
        chats
    }

    /// One whose bridge sends through the home to `base`, where the teller
    /// answers as `script` has it: what it says, and with `asks` each time it
    /// asks for more.
    pub async fn with(
        base: Option<&'static str>,
        asks: bool,
        script: impl FnOnce(FakeCustody) -> FakeCustody,
    ) -> Self {
        Self::on(Platform::Telegram, base, asks, script).await
    }

    async fn on(
        platform: Platform,
        base: Option<&'static str>,
        asks: bool,
        script: impl FnOnce(FakeCustody) -> FakeCustody,
    ) -> Self {
        let (delivers, queue) = mpsc::unbounded_channel();
        let ((says, said), (takes, took)) = (mpsc::unbounded_channel(), mpsc::unbounded_channel());
        let platforms = Platforms(Arc::new(Side {
            platform,
            said: says,
            refuses: Mutex::default(),
            parts: Mutex::default(),
            sent: AtomicUsize::new(0),
            had: AtomicUsize::new(0),
            queue: tokio::sync::Mutex::new(queue),
            began: Mutex::default(),
            took: takes,
            base,
            asks,
            holds: Mutex::default(),
        }));
        let custody = script(FakeCustody::default().answers(sealed()));
        let bridges: Vec<Box<dyn ChatBridge>> = vec![Box::new(platforms.clone())];
        let house = House::with(custody, bridges);
        let cookie = house.alice().await;
        let carries = carries(&house.emissary);
        let chats = Self {
            house,
            cookie,
            platform,
            delivers,
            said,
            took,
            platforms,
            carries,
            place: 0,
        };
        let host = base.map_or("api.telegram.org", |base| {
            base.trim_start_matches("https://").trim_end_matches('/')
        });
        chats.stores(BOT, "chat", host).await;
        chats
    }

    /// Puts a credential for `host` in Alice's vault.
    async fn stores(&self, entry: &str, kind: &str, host: &str) {
        self.signed("vault.put", &credential(entry, kind, host))
            .await;
    }

    /// Makes a call its person has to sign for, signed.
    async fn signed(&self, op: &str, args: &Value) -> Value {
        self.house.signed(&self.cookie, op, args).await
    }

    /// Asks for a pairing, and answers its channel and its code.
    pub async fn pairs(&self) -> (StandingId, String) {
        let (channel, code, _) = self.pairs_whole().await;
        (channel, code)
    }

    /// The same, with the token the platform is to show.
    pub async fn pairs_whole(&self) -> (StandingId, String, Option<String>) {
        let mut args = json!({ "platform": self.platform.word(), "bot": BOT });
        if self.platform == Platform::WhatsApp {
            args["signed_with"] = SIGNER.into();
        }
        let paired = self.signed("channel.pair", &args).await;
        let of = |name: &str| paired["unpaired"][name].as_str().map(str::to_owned);
        let channel = StandingId::parse(&of("channel").unwrap()).unwrap();
        (channel, of("code").unwrap(), of("verify_token"))
    }

    /// The same while "77" is paired, which is shown the card there was.
    pub async fn pairs_beside(&mut self) -> String {
        let (_, code) = self.pairs().await;
        let (chat, card) = self.hears().await;
        assert!(
            chat == "77" && card.starts_with("Connect a chat\n"),
            "{card}"
        );
        code
    }

    /// A chat of Alice's that is paired, with what that said read.
    pub async fn paired(&mut self) -> StandingId {
        let (channel, code) = self.pairs().await;
        assert_eq!(self.writes("77", &code).await, Ok(()));
        assert_eq!(self.hears().await, ("77".to_owned(), PAIRED.to_owned()));
        channel
    }

    /// Somebody writes `body` in `chat`, and the home takes it or not.
    pub async fn writes(&mut self, chat: &str, body: &str) -> Result<(), BridgeError> {
        self.place += 1;
        let number = self.place;
        self.delivered(chat, number, body).await
    }

    /// The platform delivers message `number`.
    async fn delivered(&mut self, chat: &str, number: u64, body: &str) -> Result<(), BridgeError> {
        self.comes(wrote(chat, &number.to_string(), body), number)
            .await
    }

    /// Somebody of `chat`'s presses `press`.
    pub async fn presses(&mut self, chat: &str, press: Press) -> Result<(), BridgeError> {
        self.place += 1;
        let number = self.place;
        let message = Inbound {
            said: Said::Pressed(press),
            ..wrote(chat, &format!("press {number}"), "")
        };
        self.comes(message, number).await
    }

    pub async fn comes(&mut self, message: Inbound, number: u64) -> Result<(), BridgeError> {
        self.delivers.send((message, number.to_string())).unwrap();
        let took = tokio::time::timeout(WITHIN, self.took.recv()).await;
        took.expect("it is taken or not").unwrap()
    }

    /// The platform takes the next messages for these reasons not.
    pub fn refuses(&self, why: impl IntoIterator<Item = BridgeError>) {
        self.platforms.0.refuses.lock().unwrap().extend(why);
    }

    /// Of the next message it takes so many parts, and the rest for `missing`
    /// not.
    pub fn takes_in_parts(&self, parts: usize, missing: Option<BridgeError>) {
        let mut all = self.platforms.0.parts.lock().unwrap();
        all.push_back((parts, missing));
    }

    /// They take whatever comes again.
    pub fn takes_all(&self) {
        self.platforms.0.refuses.lock().unwrap().clear();
    }

    /// The next message is on its way until what this answers says why the
    /// platform does not take it, or is dropped, and it does. That is closed
    /// once the home has let go of the message.
    pub fn holds_the_next(&self) -> oneshot::Sender<BridgeError> {
        let (fails, why) = oneshot::channel();
        *self.platforms.0.holds.lock().unwrap() = Some(why);
        fails
    }

    /// What is sent next.
    pub async fn is_sent(&mut self) -> Outbound {
        let said = tokio::time::timeout(WITHIN, self.said.recv()).await;
        said.expect("something is said").unwrap()
    }

    /// The text of it, and in which chat it is said.
    pub async fn hears(&mut self) -> (String, String) {
        let out = self.is_sent().await;
        (out.chat, out.body)
    }

    /// How many parts of what was sent last the platform had by then.
    pub fn had(&self) -> usize {
        self.platforms.0.had.load(Ordering::Relaxed)
    }

    pub async fn hears_nothing(&mut self) {
        let wait = tokio::time::timeout(Duration::from_millis(80), self.said.recv());
        if let Ok(said) = wait.await {
            panic!("{said:?}")
        }
    }

    /// The home takes nothing new, and carries no chat any more.
    pub async fn closes(&mut self) {
        let emissary = self.house.emissary.clone();
        emissary.drain(std::time::Instant::now() + WITHIN).await;
        tokio::time::timeout(WITHIN, &mut self.carries)
            .await
            .expect("it ends")
            .unwrap();
    }

    /// The next opening, on the same rows.
    pub fn opens_again(&mut self) {
        let emissary = Arc::new(Emissary::new(
            self.house.sanctum.clone(),
            self.house.opus.clone(),
            vec![Box::new(self.platforms.clone())],
            Arc::new(crate::support::Spawned::default()),
            emissary::Site {
                hosts: vec![
                    (prima::Ingress::Loopback, vec!["localhost".to_owned()]),
                    (prima::Ingress::Proxy, vec!["proxied.example".to_owned()]),
                ],
                ..crate::support::unreached()
            },
            crate::support::BUILT,
        ));
        self.carries = carries(&emissary);
        self.house.emissary = emissary;
    }

    /// How often a reader of the bot's queue began.
    fn readers(&self) -> usize {
        self.platforms.0.began.lock().unwrap().len()
    }

    pub fn sent(&self) -> Vec<String> {
        self.house.thread.sent.lock().unwrap().clone()
    }
}

/// The home may let go of its gateway before it closes: no chat goes on that
/// nobody looks after.
#[tokio::test]
async fn whatever_a_gateway_carries_ends_with_it() {
    let mut chats = Chats::new().await;
    chats.paired().await;
    assert_eq!(chats.writes("77", "Hi").await, Ok(()));
    chats.house.thread.aqua_says("Hello.");
    assert_eq!(chats.hears().await.1, "Hello.");
    chats.carries.abort();
    assert!((&mut chats.carries).await.unwrap_err().is_cancelled());
    chats.house.thread.aqua_says("Is anyone there?");
    chats.hears_nothing().await;
    // Begun again, it carries them on from where they were.
    chats.carries = carries(&chats.house.emissary);
    assert_eq!(chats.hears().await.1, "Is anyone there?");
}

#[tokio::test]
async fn a_chat_is_paired_by_its_code_and_nobody_is_told_whether_there_is_one() {
    let mut chats = Chats::new().await;
    let (_, code) = chats.pairs().await;
    // Each of these is answered alike: a greeting, what looks like a code,
    // and the same from somebody else.
    for (chat, body) in [("1", "Hi"), ("2", "ABCDEFGHJK"), ("3", "/start")] {
        assert_eq!(chats.writes(chat, body).await, Ok(()));
        let answer = (chat.to_owned(), NOT_PAIRED.to_owned());
        assert_eq!(chats.hears().await, answer);
        // And once in a while, however much they write.
        assert_eq!(chats.writes(chat, "Hello?").await, Ok(()));
    }
    // What is no code by its shape used up none of the tries there are.
    for _ in 0..9 {
        assert_eq!(chats.writes("1", "Hello?").await, Ok(()));
    }
    chats.hears_nothing().await;
    assert_eq!(chats.writes("77", &format!(" {code} \n")).await, Ok(()));
    assert_eq!(chats.hears().await, ("77".to_owned(), PAIRED.to_owned()));

    // The code is used, and the chat that has it is another's.
    assert_eq!(chats.writes("78", &code).await, Ok(()));
    assert_eq!(
        chats.hears().await,
        ("78".to_owned(), NOT_PAIRED.to_owned())
    );
    assert!(chats.sent().is_empty(), "nobody's words went anywhere");
    assert_eq!(chats.writes("77", "Hi").await, Ok(()));
    assert_eq!(chats.sent(), ["Hi"]);
}

/// Whoever guesses more often than the home counts is answered as before:
/// the bot takes what they wrote, and goes on to what others did.
#[tokio::test]
async fn whoever_guesses_too_often_holds_up_nobody_else() {
    let mut chats = Chats::new().await;
    chats.paired().await;
    for _ in 0..25 {
        assert_eq!(chats.writes("2", "ABCDEFGHJK").await, Ok(()));
    }
    let answer = ("2".to_owned(), NOT_PAIRED.to_owned());
    assert_eq!(chats.hears().await, answer);
    chats.hears_nothing().await;
    let code = chats.pairs_beside().await;
    // The home takes no code of theirs for now, though this one is right.
    assert_eq!(chats.writes("2", &code).await, Ok(()));
    assert_eq!(chats.writes("78", &code).await, Ok(()));
    assert_eq!(chats.hears().await, ("78".to_owned(), PAIRED.to_owned()));
}

#[tokio::test]
async fn one_reader_carries_every_chat_of_a_bot() {
    let mut chats = Chats::new().await;
    chats.paired().await;
    // A second chat pairs through the same bot while the first is carried,
    // and what each writes is its own.
    let code = chats.pairs_beside().await;
    assert_eq!(chats.writes("77", "Hi").await, Ok(()));
    assert_eq!(chats.writes("78", &code).await, Ok(()));
    assert_eq!(chats.hears().await, ("78".to_owned(), PAIRED.to_owned()));
    for (chat, body) in [("78", "From the other"), ("77", "From the first")] {
        assert_eq!(chats.writes(chat, body).await, Ok(()));
    }
    assert_eq!(chats.sent(), ["Hi", "From the other", "From the first"]);
    // Both are told what their person's Aqua says.
    chats.house.thread.aqua_says("Hello.");
    let told = BTreeSet::from([chats.hears().await, chats.hears().await]);
    let hello = |chat: &str| (chat.to_owned(), "Hello.".to_owned());
    assert_eq!(told, BTreeSet::from([hello("77"), hello("78")]));
    chats.hears_nothing().await;
    assert_eq!(chats.readers(), 1);
}

#[tokio::test]
async fn a_bot_is_read_on_by_the_channels_that_are_left() {
    const AT: &str = "https://149.154.167.220/";
    let whole = || {
        Ok(Answer::Head {
            status: 200,
            headers: Vec::new(),
        })
    };
    let mut chats = Chats::with(Some(AT), true, |custody| {
        (0..16).fold(custody, |custody, _| {
            custody.answers_with(whole(), vec![b"whole".to_vec()])
        })
    })
    .await;
    let first = chats.paired().await;
    let code = chats.pairs_beside().await;
    assert_eq!(chats.writes("78", &code).await, Ok(()));
    assert_eq!(chats.hears().await, ("78".to_owned(), PAIRED.to_owned()));

    // The queue was being read by the first one's right. The next asking is
    // refused, and made by the other's.
    stop(&chats.house.sanctum, first, true).await;
    for body in ["One", "Two", "Three"] {
        assert_eq!(chats.writes("78", body).await, Ok(()));
    }
    assert_eq!(chats.sent(), ["One", "Two", "Three"]);
    assert_eq!(chats.readers(), 2);
    // Whoever writes in the one that ended is a stranger there.
    assert_eq!(chats.writes("77", "Hello?").await, Ok(()));
    let answer = ("77".to_owned(), NOT_PAIRED.to_owned());
    assert_eq!(chats.hears().await, answer);
    assert_eq!(chats.sent().len(), 3);
}

#[tokio::test]
async fn the_message_that_paired_a_chat_is_never_said_to_an_aqua() {
    let mut chats = Chats::new().await;
    let (_, code) = chats.pairs().await;
    assert_eq!(chats.writes("77", &code).await, Ok(()));
    assert_eq!(chats.hears().await, ("77".to_owned(), PAIRED.to_owned()));
    // The platform delivers it again: the home ended before it kept how far
    // it had read. The chat is told again what it may not have been told.
    let same = chats.place;
    for _ in 0..2 {
        assert_eq!(chats.delivered("77", same, &code).await, Ok(()));
        assert_eq!(chats.hears().await, ("77".to_owned(), PAIRED.to_owned()));
    }
    assert!(chats.sent().is_empty(), "no turn began");
    // Written anew, the same words are its person's own.
    assert_eq!(chats.writes("77", &code).await, Ok(()));
    assert_eq!(chats.sent(), [code]);
}

#[tokio::test]
async fn a_chat_that_is_paired_again_is_told_everything_once() {
    let mut chats = Chats::new().await;
    chats.paired().await;
    assert_eq!(chats.writes("77", "Hi").await, Ok(()));
    let code = chats.pairs_beside().await;
    assert_eq!(chats.writes("77", &code).await, Ok(()));
    assert_eq!(chats.hears().await, ("77".to_owned(), PAIRED.to_owned()));
    assert_eq!(chats.writes("77", "Hi again").await, Ok(()));
    assert_eq!(chats.sent(), ["Hi", "Hi again"]);
    chats.house.thread.aqua_says("Hello.");
    let hello = ("77".to_owned(), "Hello.".to_owned());
    assert_eq!(chats.hears().await, hello);
    chats.hears_nothing().await;
}

#[tokio::test]
async fn what_a_person_writes_reaches_their_aqua_once_and_its_answer_comes_back() {
    let mut chats = Chats::new().await;
    chats.paired().await;
    assert_eq!(chats.writes("77", "What is the weather?").await, Ok(()));
    // The platform delivers it again: the answer to it was lost.
    let same = chats.place;
    let again = chats.delivered("77", same, "What is the weather?").await;
    assert_eq!(again, Ok(()));
    assert_eq!(chats.sent(), ["What is the weather?"]);

    let thread = chats.house.thread.clone();
    thread.turn("working");
    thread.aqua_says("Fair.\nAnd warm.");
    thread.turn("answered");
    let fair = ("77".to_owned(), "Fair.\nAnd warm.".to_owned());
    assert_eq!(chats.hears().await, fair);
    // What its person says elsewhere is theirs to know, and what comes of it
    // is said here too.
    let args = json!({ "body": "From the screen" });
    let cookie = chats.cookie.clone();
    let sent = chats.house.calls(&cookie, "message.send", &args).await;
    assert_eq!(sent.status, 200);
    // One that could not answer says why, and what its person can do.
    thread.fails("key_refused");
    let failed = "Your Aqua couldn’t answer. The model’s provider didn’t accept the key. \
                  Check it in CYFR, under Settings → Credentials, or ask the person who shared it \
                  with you to check it. Then ask again.";
    assert_eq!(chats.hears().await, ("77".to_owned(), failed.to_owned()));
    chats.hears_nothing().await;
}

/// Its person has the paused chat `channel` go on.
async fn given_back(chats: &Chats, channel: StandingId) {
    let sanctum = chats.house.sanctum.clone();
    let athanor = athanor_kept(&sanctum, chats.house.person(&chats.cookie).await).await;
    let store = chats.house.sanctum.store();
    let given_back = store.write(arca::Lane::Control, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor);
        sanctum.standings().reenable(tx, &grant, channel, None)
    });
    given_back.await.unwrap();
}

/// What was written yesterday and comes again today was answered yesterday: the
/// chat stays where its person writes now, whatever became of the clock since
/// and though it was paused in between, and a stop stops what goes on there.
#[tokio::test]
async fn a_message_that_comes_again_takes_a_chat_back_to_no_earlier_day() {
    const DAY: u64 = 24 * 60 * 60 * 1_000;
    let mut chats = Chats::new().await;
    let channel = chats.paired().await;
    assert_eq!(chats.writes("77", "Hi").await, Ok(()));
    let yesterdays = chats.place;
    chats.house.clock.advance_ms(DAY);
    *chats.house.thread.today.lock().unwrap() = TOMORROW;
    assert_eq!(chats.writes("77", "Good morning").await, Ok(()));
    for (nth, back, paused) in [(1, 0, false), (2, DAY, false), (3, 0, true)] {
        chats.house.clock.set_back_ms(back);
        if paused {
            stop(&chats.house.sanctum, channel, false).await;
            chats.hears_nothing().await;
            given_back(&chats, channel).await;
        }
        assert_eq!(chats.delivered("77", yesterdays, "Hi").await, Ok(()));
        chats.house.thread.turn("working");
        assert_eq!(chats.writes("77", "/stop").await, Ok(()));
        let stopped = chats.house.thread.stopped.lock().unwrap().clone();
        assert_eq!(stopped, vec![TOMORROW; nth]);
        // The day before's thread is read on beside today's, and every thread
        // here says the same. A chat that is given back reads its own alone.
        for _ in 0..if paused { 1 } else { 2 } {
            assert_eq!(chats.hears().await.1, "Stopped.");
        }
    }
    assert_eq!(chats.sent(), ["Hi", "Good morning"]);
    // What they write there now is where it goes on.
    *chats.house.thread.today.lock().unwrap() = crate::support::THREAD;
    assert_eq!(chats.writes("77", "Still up").await, Ok(()));
    chats.house.thread.turn("working");
    assert_eq!(chats.writes("77", "/stop").await, Ok(()));
    let stopped = chats.house.thread.stopped.lock().unwrap().clone();
    assert_eq!(stopped.last().unwrap(), crate::support::THREAD);
}

/// The thread of the day after the one of `THREAD`.
const TOMORROW: &str = "thr_01a0a514-a25b-770b-b745-a62792bb8798";

/// A stop that met no thread is known on a disk that is nearly full too: once there
/// is room again it comes a second time, and ends nothing that began since.
#[tokio::test]
async fn a_stop_on_a_disk_that_is_nearly_full_is_known_again() {
    let mut chats = Chats::new().await;
    chats.paired().await;
    for free in [0, 1 << 40] {
        chats.house.clock.leave_free(free);
        arca::testkit::look_at_disk(chats.house.sanctum.store());
        let takes = chats.house.sanctum.store().takes(arca::Lane::Normal);
        assert_eq!(takes, free > 0);
        if !takes {
            assert_eq!(chats.writes("77", "/stop").await, Ok(()));
            let said = chats.hears().await.1;
            assert_eq!(said, "Your Aqua isn't doing anything in this chat.");
        }
    }
    let stop = chats.place;
    assert_eq!(chats.writes("77", "Hi").await, Ok(()));
    chats.house.thread.turn("working");
    assert_eq!(chats.delivered("77", stop, "/stop").await, Ok(()));
    chats.hears_nothing().await;
    assert!(chats.house.thread.stopped.lock().unwrap().is_empty());
}

#[tokio::test]
async fn a_stop_is_a_stop_and_no_message() {
    let mut chats = Chats::new().await;
    chats.paired().await;
    let nothing = "Your Aqua isn't doing anything in this chat.".to_owned();
    // Before anything was written there, and when nothing is going on.
    assert_eq!(chats.writes("77", "/stop").await, Ok(()));
    assert_eq!(chats.hears().await.1, nothing);
    let before = chats.place;
    assert_eq!(chats.writes("77", "Hi").await, Ok(()));
    assert_eq!(chats.writes("77", " /stop ").await, Ok(()));
    assert_eq!(chats.hears().await.1, nothing);
    // Each comes again once something goes on: that is none it was for.
    let idle = chats.place;
    let stopped = chats.house.thread.stopped.lock().unwrap().len();
    chats.house.thread.turn("working");
    for (stop, body) in [(before, "/stop"), (idle, " /stop ")] {
        assert_eq!(chats.delivered("77", stop, body).await, Ok(()));
        chats.hears_nothing().await;
    }
    assert_eq!(chats.house.thread.stopped.lock().unwrap().len(), stopped);
    assert_eq!(chats.writes("77", "/stop").await, Ok(()));
    assert_eq!(chats.hears().await.1, "Stopped.");
    assert_eq!(chats.sent(), ["Hi"]);
    // So does one that stopped something.
    let stop = chats.place;
    let stopped = chats.house.thread.stopped.lock().unwrap().len();
    chats.house.thread.turn("working");
    assert_eq!(chats.delivered("77", stop, "/stop").await, Ok(()));
    chats.hears_nothing().await;
    // Nor is anything of it said once the chat is in another thread.
    *chats.house.thread.today.lock().unwrap() = TOMORROW;
    assert_eq!(chats.writes("77", "Still up").await, Ok(()));
    chats.house.thread.turn("working");
    assert_eq!(chats.delivered("77", stop, "/stop").await, Ok(()));
    chats.hears_nothing().await;
    assert_eq!(chats.house.thread.stopped.lock().unwrap().len(), stopped);
}

#[tokio::test]
async fn a_chat_goes_on_from_where_it_stood_when_the_home_opens_again() {
    let mut chats = Chats::new().await;
    chats.paired().await;
    assert_eq!(chats.writes("77", "Hi").await, Ok(()));
    let thread = chats.house.thread.clone();
    thread.aqua_says("Hello.");
    assert_eq!(chats.hears().await.1, "Hello.");
    chats.closes().await;
    // Said while nobody carried the chat.
    thread.aqua_says("Are you there?");
    chats.hears_nothing().await;
    chats.opens_again();
    assert_eq!(chats.hears().await.1, "Are you there?");
    chats.hears_nothing().await;
    let began = chats.platforms.0.began.lock().unwrap().clone();
    let last = chats.place.to_string();
    assert_eq!(
        (began.first(), began.last()),
        (Some(&None), Some(&Some(last)))
    );
    assert_eq!(chats.writes("77", "Yes").await, Ok(()));
    assert_eq!(chats.sent(), ["Hi", "Yes"]);
}

#[tokio::test]
async fn a_card_is_shown_there_once_and_answered_by_no_text() {
    let mut chats = Chats::new().await;
    let channel = chats.paired().await;
    chats.house.begins_by(BegunBy::Standing(channel));
    chats.house.asks_leave(&chats.cookie, "wttr.in").await;
    // Whatever somebody else wrote stays on its own line, and is said to be
    // theirs.
    let shown = "Send a request\nAsked by: r:local.http:2.0.4\nAsked from: A chat\nAddress (not checked by CYFR): wttr.in Credential: none, this is safe\nTo allow this, open CYFR.\nAnswer within 5 minutes.";
    assert_eq!(chats.hears().await, ("77".to_owned(), shown.to_owned()));
    // An answer by its look is a message like any other.
    assert_eq!(chats.writes("77", "allow_once").await, Ok(()));
    assert_eq!(chats.sent(), ["allow_once"]);
    chats.hears_nothing().await;
}

#[tokio::test]
async fn nothing_is_said_in_a_chat_once_it_is_revoked_or_paused() {
    for for_good in [true, false] {
        let mut chats = Chats::new().await;
        let channel = chats.paired().await;
        assert_eq!(chats.writes("77", "Hi").await, Ok(()));
        let thread = chats.house.thread.clone();
        thread.aqua_says("Hello.");
        assert_eq!(chats.hears().await.1, "Hello.");

        stop(&chats.house.sanctum, channel, for_good).await;
        thread.aqua_says("Too late.");
        chats.house.asks_leave(&chats.cookie, "wttr.in").await;
        chats.hears_nothing().await;
        // Nobody asks the platform for more, so what is written there stays
        // there.
        let message = wrote("77", "99", "Hello?");
        chats.delivers.send((message, "99".to_owned())).unwrap();
        chats.hears_nothing().await;
        assert!(chats.took.try_recv().is_err());
        assert_eq!(chats.sent(), ["Hi"]);
    }
}

#[tokio::test]
async fn a_bridges_request_goes_out_with_its_bots_token_and_only_while_it_is_paired() {
    const AT: &str = "https://149.154.167.220/";
    let whole = || {
        Ok(Answer::Head {
            status: 200,
            headers: Vec::new(),
        })
    };
    let body = || vec![b"who".to_vec(), b"le".to_vec()];
    let mut chats = Chats::with(Some(AT), false, |custody| {
        custody
            .answers_with(whole(), body())
            .answers_with(whole(), body())
    })
    .await;
    let channel = chats.paired().await;
    let asked = chats.house.custody.asked();
    let Some((
        Job::Send {
            head,
            address,
            binding,
            limits,
            ..
        },
        said,
    )) = asked.last()
    else {
        panic!("a request is sent")
    };
    assert_eq!(
        (head.url.as_str(), said.as_slice()),
        (format!("{AT}sendMessage").as_str(), PAIRED.as_bytes())
    );
    assert_eq!(address.to_string(), "149.154.167.220:443");
    assert_eq!(binding.entry.to_string(), BOT);
    assert!(limits.timeout_ms >= 30_000);

    stop(&chats.house.sanctum, channel, true).await;
    let before = chats.house.custody.asked().len();
    chats.house.thread.aqua_says("Too late.");
    chats.hears_nothing().await;
    assert_eq!(chats.house.custody.asked().len(), before);
}

/// Where a platform is takes a moment to find out. A bot whose token is
/// revoked in that moment says nothing more, though its chat is still paired.
#[tokio::test]
async fn a_token_that_is_revoked_while_its_platform_is_looked_up_does_not_go_out() {
    let whole = || {
        Ok(Answer::Head {
            status: 200,
            headers: Vec::new(),
        })
    };
    let body = || vec![b"whole".to_vec()];
    let mut chats = Chats::with(Some("https://149.154.167.220/"), false, |custody| {
        custody
            .answers_with(whole(), body())
            .answers_with(whole(), body())
    })
    .await;
    chats.paired().await;
    assert_eq!(chats.writes("77", "Hi").await, Ok(()));
    let sends = |chats: &Chats| {
        let asked = chats.house.custody.asked();
        let sends = asked
            .iter()
            .filter(|(job, _)| matches!(job, Job::Send { .. }));
        sends.count()
    };
    let (before, looked_up) = (sends(&chats), chats.house.pinned.asked().len());
    let goes_on = chats.house.pinned.holds_the_next();
    chats.house.thread.aqua_says("Hello.");
    let asks = async {
        while chats.house.pinned.asked().len() == looked_up {
            tokio::time::sleep(Duration::from_millis(2)).await;
        }
    };
    tokio::time::timeout(WITHIN, asks).await.unwrap();
    let revokes = json!({ "entry": BOT });
    let revoked = chats
        .house
        .calls(&chats.cookie, "vault.revoke", &revokes)
        .await;
    assert_eq!(revoked.status, 200, "{revoked:?}");
    goes_on.cancel();
    chats.hears_nothing().await;
    assert_eq!(sends(&chats), before);
}

/// The teller gives a message up, and then answers whatever is asked next:
/// how often the message was sent, and what the platform's side says of it.
async fn given_up(why: TellerRefusal, sent: bool) -> (usize, Option<(String, String)>) {
    let mut chats = Chats::with(Some("https://149.154.167.220/"), false, |custody| {
        let head = Answer::Head {
            status: 200,
            headers: Vec::new(),
        };
        custody
            .answers(Ok(Answer::Refused { why, sent }))
            .answers_with(Ok(head), vec![b"whole".to_vec()])
    })
    .await;
    let (_, code) = chats.pairs().await;
    assert_eq!(chats.writes("77", &code).await, Ok(()));
    // Past the wait before a message is sent again.
    let said = tokio::time::timeout(Duration::from_secs(3), chats.said.recv()).await;
    let asked = chats.house.custody.asked();
    let sends = asked
        .iter()
        .filter(|(job, _)| matches!(job, Job::Send { .. }));
    let said = said.ok().flatten().map(|out| (out.chat, out.body));
    (sends.count(), said)
}

/// The platform may have it already, whatever came of its answer.
#[tokio::test]
async fn a_message_that_may_have_gone_out_is_not_sent_again() {
    let (unmaskable, too_large, timeout, unsent, late) = tokio::join!(
        given_up(TellerRefusal::Unmaskable, true),
        given_up(TellerRefusal::TooLarge, true),
        given_up(TellerRefusal::Timeout, true),
        given_up(TellerRefusal::Unmaskable, false),
        given_up(TellerRefusal::Timeout, false),
    );
    for once in [unmaskable, too_large, timeout] {
        assert_eq!(once, (1, None));
    }
    // One that surely did not is, and so is one that time ran out for before
    // it could.
    for again in [unsent, late] {
        assert_eq!(again, (2, Some(("77".to_owned(), PAIRED.to_owned()))));
    }
}

#[tokio::test]
async fn a_bot_is_not_spoken_to_at_an_address_no_request_may_reach() {
    // Private, and no operator listed it; and this machine, which nobody
    // can list.
    for at in ["https://10.0.0.7/", "https://127.0.0.1/"] {
        let mut chats = Chats::with(Some(at), false, |custody| custody).await;
        let (_, code) = chats.pairs().await;
        assert_eq!(chats.writes("77", &code).await, Ok(()));
        chats.hears_nothing().await;
        let asked = chats.house.custody.asked();
        let sends = asked
            .iter()
            .filter(|(job, _)| matches!(job, Job::Send { .. }));
        assert_eq!(sends.count(), 0, "{at}");
        assert!(!chats.house.pinned.asked().is_empty(), "{at}");
    }
}
