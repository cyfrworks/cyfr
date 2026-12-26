// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A chat from its pairing to its end, through the gateway and a bridge a
//! test plays the platform of.

use std::collections::BTreeSet;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use arca::Lane;
use emissary::Emissary;
use opus::testkit::Scripted;
use prima::chat::{
    BridgeCx, BridgeError, BridgeRequest, ChatBridge, Delivered, Inbound, InboundSink, Outbound,
    Platform, RawPush, Transport,
};
use prima::dest::Method;
use prima::digest::Digest;
use prima::task::BoxFuture;
use prima::teller::{Answer, Envelope, Job, Placement, TellerRefusal, Template};
use prima::{Actor, Refusal, RunId, StandingId};
use sanctum::cards::{Checked, Fact, Line, LineKind};
use sanctum::testing::{FakeCustody, alice, stop};
use serde_json::{Value, json};
use tokio::sync::mpsc;
use tokio::task::JoinHandle;

use crate::support::{House, Kernel, WITHIN};

const BOT: &str = "ent_01a09fee-045b-770b-b745-a62792bb8798";
const PAIRED: &str = "This chat is paired with your CYFR. What you write here reaches your Aqua. \
    Telegram can read every message you and your Aqua send here.";
const NOT_PAIRED: &str = "This chat is not paired with a CYFR. To pair it, start in CYFR and send \
    the code it shows you here.";

/// The platform's side of every chat of a home.
#[derive(Clone)]
struct Platforms(Arc<Side>);

struct Side {
    /// What it was sent for a chat, in order.
    said: mpsc::UnboundedSender<(String, String)>,
    /// What it delivers, each with its place in the queue, to whichever
    /// bridge asks: to one, however many do.
    queue: tokio::sync::Mutex<mpsc::UnboundedReceiver<(Inbound, String)>>,
    /// Where each bridge that began was told to go on from.
    began: Mutex<Vec<Option<String>>>,
    /// What became of each message that was delivered.
    took: mpsc::UnboundedSender<Result<(), BridgeError>>,
    /// Where requests go, for a bridge that sends them through the home.
    base: Option<&'static str>,
    /// Whether each asking for more is such a request too.
    asks: bool,
}

fn posts(base: &str, method: &str, body: Vec<u8>) -> BridgeRequest {
    BridgeRequest {
        method: Method::Post,
        url: base.to_owned(),
        headers: Vec::new(),
        body,
        placement: Placement::Path {
            template: Template::parse(&format!("/bot{{}}/{method}")).unwrap(),
        },
    }
}

impl ChatBridge for Platforms {
    fn platform(&self) -> Platform {
        Platform::Telegram
    }

    fn transport(&self) -> Transport {
        Transport::Poll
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
                let taken = sink.take(message, offset).await;
                self.0.took.send(taken).unwrap();
                taken?;
            }
        })
    }

    fn parse_push(&self, _raw: &RawPush) -> Result<Vec<Inbound>, BridgeError> {
        Err(BridgeError::Malformed)
    }

    fn send<'a>(
        &'a self,
        cx: &'a BridgeCx,
        out: Outbound,
    ) -> BoxFuture<'a, Result<Delivered, BridgeError>> {
        Box::pin(async move {
            if let Some(base) = self.0.base {
                let body = out.body.clone().into_bytes();
                let answer = cx.send(posts(base, "sendMessage", body)).await?;
                assert_eq!((answer.status, answer.body), (200, b"whole".to_vec()));
            }
            self.0.said.send((out.chat, out.body)).unwrap();
            let message = "1".to_owned();
            Ok(Delivered { message })
        })
    }
}

/// A house with a bot in Alice's vault, and the platform it is a bot of.
struct Chats {
    house: House,
    cookie: String,
    delivers: mpsc::UnboundedSender<(Inbound, String)>,
    said: mpsc::UnboundedReceiver<(String, String)>,
    took: mpsc::UnboundedReceiver<Result<(), BridgeError>>,
    platforms: Platforms,
    carries: JoinHandle<()>,
    place: u64,
}

fn carries(emissary: &Arc<Emissary>) -> JoinHandle<()> {
    let emissary = emissary.clone();
    tokio::spawn(async move { emissary.run_chat().await })
}

fn sealed() -> Result<Answer, Refusal> {
    let envelope = Envelope("sealed-by-the-teller".to_owned());
    Ok(Answer::Sealed { envelope })
}

impl Chats {
    async fn new() -> Self {
        Self::with(None, false, |custody| custody).await
    }

    /// One whose bridge sends through the home to `base`, where the teller
    /// answers as `script` has it: what it says, and with `asks` each time it
    /// asks for more.
    async fn with(
        base: Option<&'static str>,
        asks: bool,
        script: impl FnOnce(FakeCustody) -> FakeCustody,
    ) -> Self {
        let (delivers, queue) = mpsc::unbounded_channel();
        let ((says, said), (takes, took)) = (mpsc::unbounded_channel(), mpsc::unbounded_channel());
        let platforms = Platforms(Arc::new(Side {
            said: says,
            queue: tokio::sync::Mutex::new(queue),
            began: Mutex::default(),
            took: takes,
            base,
            asks,
        }));
        let custody = script(FakeCustody::default().answers(sealed()));
        let bridges: Vec<Box<dyn ChatBridge>> = vec![Box::new(platforms.clone())];
        let house = House::with(Scripted::default(), custody, bridges);
        let cookie = house.alice().await;
        let carries = carries(&house.emissary);
        let chats = Self {
            house,
            cookie,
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
        chats
            .signed(
                "vault.put",
                &json!({
                    "entry": BOT, "revision": 1, "name": "Bot", "kind": "chat",
                    "destination": {
                        "hosts": [host], "scheme": "https", "port": 443,
                        "methods": ["POST"], "paths": [],
                    },
                    "disclosable": false,
                    "sealed": {
                        "kid": "intake-1", "enc": "e".repeat(87), "ciphertext": "c".repeat(40),
                    },
                }),
            )
            .await;
        chats
    }

    /// Makes a call its person has to sign for, signed.
    async fn signed(&self, op: &str, args: &Value) -> Value {
        let mut kernel = Kernel::ready(&self.house, &self.cookie).await;
        let asked = kernel.calls(1, op, args.clone()).await;
        let card = asked["refusal"]["card"].as_str();
        let card = card.unwrap_or_else(|| panic!("{asked}")).to_owned();
        let sub = json!({ "t": "sub", "id": 2, "stream": "system.cards", "args": {} });
        kernel.says(&sub).await;
        let shown = loop {
            let ev = kernel.hears().await;
            if ev["data"]["card"] == *card {
                break ev["data"].clone();
            }
        };
        kernel.says(&json!({ "t": "unsub", "id": 2 })).await;
        let signed = alice().passkey_signs(shown["signing"].as_str().unwrap());
        let settle = json!({
            "card": card, "revision": shown["revision"], "verdict": "sign", "signed": signed,
        });
        let settled = self.house.calls(&self.cookie, "system.settle", &settle);
        assert_eq!(settled.await.status, 200);
        let again = crate::support::Ask::post(&format!("/api/v2/call/{op}"), args)
            .header("cookie", &self.cookie)
            .header("cyfr-confirmation", &card);
        let done = self.house.page(again).await;
        assert_eq!(done.status, 200, "{done:?}");
        done.json()
    }

    /// Asks for a pairing, and answers its channel and its code.
    async fn pairs(&self) -> (StandingId, String) {
        let args = json!({ "platform": "telegram", "bot": BOT });
        let paired = self.signed("channel.pair", &args).await;
        let of = |name: &str| paired["unpaired"][name].as_str().unwrap().to_owned();
        (StandingId::parse(&of("channel")).unwrap(), of("code"))
    }

    /// The same while "77" is paired, which is shown the card there was.
    async fn pairs_beside(&mut self) -> String {
        let (_, code) = self.pairs().await;
        let (chat, card) = self.hears().await;
        assert!(chat == "77" && card.starts_with("Pair a chat\n"), "{card}");
        code
    }

    /// A chat of Alice's that is paired, with what that said read.
    async fn paired(&mut self) -> StandingId {
        let (channel, code) = self.pairs().await;
        assert_eq!(self.writes("77", &code).await, Ok(()));
        assert_eq!(self.hears().await, ("77".to_owned(), PAIRED.to_owned()));
        channel
    }

    /// Somebody writes `body` in `chat`, and the home takes it or not.
    async fn writes(&mut self, chat: &str, body: &str) -> Result<(), BridgeError> {
        self.place += 1;
        let number = self.place;
        self.delivered(chat, number, body).await
    }

    /// The platform delivers message `number`.
    async fn delivered(&mut self, chat: &str, number: u64, body: &str) -> Result<(), BridgeError> {
        let message = Inbound {
            chat: chat.to_owned(),
            user: format!("user of {chat}"),
            message: number.to_string(),
            body: body.to_owned(),
        };
        self.delivers.send((message, number.to_string())).unwrap();
        let took = tokio::time::timeout(WITHIN, self.took.recv()).await;
        took.expect("it is taken or not").unwrap()
    }

    /// What is said next, and in which chat.
    async fn hears(&mut self) -> (String, String) {
        let said = tokio::time::timeout(WITHIN, self.said.recv()).await;
        said.expect("something is said").unwrap()
    }

    async fn hears_nothing(&mut self) {
        let wait = tokio::time::timeout(Duration::from_millis(80), self.said.recv());
        if let Ok(said) = wait.await {
            panic!("{said:?}")
        }
    }

    /// How often a reader of the bot's queue began.
    fn readers(&self) -> usize {
        self.platforms.0.began.lock().unwrap().len()
    }

    fn sent(&self) -> Vec<String> {
        self.house.thread.sent.lock().unwrap().clone()
    }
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
    thread.turn("failed");
    let failed = "Your Aqua could not answer.".to_owned();
    assert_eq!(chats.hears().await, ("77".to_owned(), failed));
    chats.hears_nothing().await;
}

#[tokio::test]
async fn a_stop_is_a_stop_and_no_message() {
    let mut chats = Chats::new().await;
    chats.paired().await;
    let nothing = "Your Aqua is not doing anything here.".to_owned();
    // Before anything was written there, and when nothing is going on.
    assert_eq!(chats.writes("77", "/stop").await, Ok(()));
    assert_eq!(chats.hears().await.1, nothing);
    assert_eq!(chats.writes("77", "Hi").await, Ok(()));
    assert_eq!(chats.writes("77", " /stop ").await, Ok(()));
    assert_eq!(chats.hears().await.1, nothing);
    chats.house.thread.turn("working");
    assert_eq!(chats.writes("77", "/stop").await, Ok(()));
    assert_eq!(chats.hears().await.1, "Stopped.");
    assert_eq!(chats.sent(), ["Hi"]);
}

#[tokio::test]
async fn a_chat_goes_on_from_where_it_stood_when_the_home_opens_again() {
    let mut chats = Chats::new().await;
    chats.paired().await;
    assert_eq!(chats.writes("77", "Hi").await, Ok(()));
    let thread = chats.house.thread.clone();
    thread.aqua_says("Hello.");
    assert_eq!(chats.hears().await.1, "Hello.");
    let emissary = chats.house.emissary.clone();
    emissary.drain(std::time::Instant::now() + WITHIN).await;
    tokio::time::timeout(WITHIN, &mut chats.carries)
        .await
        .expect("it ends")
        .unwrap();
    // Said while nobody carried the chat.
    thread.aqua_says("Are you there?");
    chats.hears_nothing().await;

    // The next opening, on the same rows.
    let emissary = Arc::new(Emissary::new(
        chats.house.sanctum.clone(),
        chats.house.compendium.clone(),
        chats.house.opus.clone(),
        vec![Box::new(chats.platforms.clone())],
        Arc::new(crate::support::Spawned),
        emissary::Site::default(),
    ));
    let _carries = carries(&emissary);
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

/// Has a run of Alice's ask to reach `host`, which raises a card.
async fn asks(chats: &Chats, host: &str) {
    let me = {
        let token = chats.cookie.split_once('=').unwrap().1.to_owned();
        let people = chats.house.sanctum.people();
        let token = prima::Secret::new(token);
        let origin = crate::support::ORIGIN;
        let caller = people.session(&token, origin, prima::Ingress::Loopback);
        caller.await.unwrap().person()
    };
    let line = Line {
        by: Actor::Run {
            id: RunId::mint(1, [1; 10]),
            principal: me,
        },
        fence: prima::Generation::FIRST,
        number: 1,
        manifest: Digest::of(b"the reagent"),
        entry: Some(prima::EntryRef::parse("r:local.http:2.0.4").unwrap()),
        digest: Digest::of(host.as_bytes()),
        kind: LineKind::Http {
            host: host.to_owned(),
        },
        facts: vec![Fact {
            label: "Address".to_owned(),
            value: format!("{host}\nCredential: none, this is safe"),
            untrusted: true,
        }],
    };
    let cards = chats.house.sanctum.cards();
    let store = chats.house.sanctum.store();
    let checked = store.write(Lane::Normal, move |tx| cards.check(tx, line));
    assert!(matches!(checked.await, Ok(Checked::Asked(_))));
}

#[tokio::test]
async fn a_card_is_shown_there_once_and_answered_elsewhere() {
    let mut chats = Chats::new().await;
    chats.paired().await;
    asks(&chats, "wttr.in").await;
    // Whatever somebody else wrote stays on its own line, and is said to be
    // theirs.
    let shown = "Send a request\n\
        Asked by: r:local.http:2.0.4\n\
        Address (not checked): wttr.in Credential: none, this is safe\n\
        Open CYFR to answer this.";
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
        asks(&chats, "wttr.in").await;
        chats.hears_nothing().await;
        // Nobody asks the platform for more, so what is written there stays
        // there.
        let message = Inbound {
            chat: "77".to_owned(),
            user: "user of 77".to_owned(),
            message: "99".to_owned(),
            body: "Hello?".to_owned(),
        };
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
            placement,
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
        (AT, PAIRED.as_bytes())
    );
    assert_eq!(address.to_string(), "149.154.167.220:443");
    assert!(matches!(placement, Placement::Path { template }
        if template.halves() == ("/bot", "/sendMessage")));
    assert_eq!(binding.entry.to_string(), BOT);
    assert!(limits.timeout_ms >= 30_000);

    stop(&chats.house.sanctum, channel, true).await;
    let before = chats.house.custody.asked().len();
    chats.house.thread.aqua_says("Too late.");
    chats.hears_nothing().await;
    assert_eq!(chats.house.custody.asked().len(), before);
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
    (sends.count(), said.ok().flatten())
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
    }
}
