// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whom what is said in a home reaches, through every part of it: the chat a
//! person paired is told what was asked from it, and an Aqua what was said
//! where its person has it listen.

use prima::EntryId;
use prima::chat::{
    BridgeCx, BridgeError, ChatBridge, Delivered, Inbound, InboundSink, Need, Outbound, Platform,
    Pushed, RawPush, Said, Transport,
};
use prima::placement::Placement;
use prima::teller::CredentialKind;
use sanctum::VaultEntry;
use sanctum::testing::store;
use serde_json::{Value, json};
use tokio::sync::mpsc;
use tokio::time::timeout;

use super::world::{Page, WITHIN, World};
use super::*;

const BOT: &str = "ent_01a09fee-045b-770b-b745-a62792bb8798";

impl Page<'_> {
    /// Sends what `args` say, and answers the thread it is in.
    async fn sends(&self, args: Value) -> Value {
        self.does("message.send", args).await["sent"]["thread"].take()
    }

    /// Waits until its Aqua has said `text` in `thread` and is done.
    async fn is_told(&self, thread: &Value, text: &str) {
        let mut page = self.socket().await;
        let subject = json!({ "thread": thread });
        page.follows(1, "thread.events", subject).await;
        page.until(1, |it| it["data"]["message"]["body"] == text)
            .await;
        page.until(1, |it| it["data"]["turn"]["state"] == "answered")
            .await;
    }

    /// Sends what `args` say, and is told `text`.
    async fn asks(&self, args: Value, text: &str) {
        let thread = self.sends(args).await;
        self.is_told(&thread, text).await;
    }

    /// A shared thread of theirs that `other` sits in too.
    async fn shares_a_thread_with(&self, other: &Page<'_>) -> Value {
        let made = self
            .does("shared_thread.create", json!({ "title": "Plans" }))
            .await;
        let thread = made["created"]["thread"].clone();
        let sits = json!({ "thread": thread, "person": other.person });
        self.does("shared_thread.add", sits).await;
        thread
    }

    /// Whether their Aqua listens in `thread`.
    async fn has_it_listen(&self, thread: &Value, listens: bool) {
        let how = json!({ "thread": thread, "aqua_listens": listens });
        self.does("shared_thread.update", how).await;
    }
}

/// A chat app a test plays both sides of.
struct App {
    shows: mpsc::UnboundedSender<Outbound>,
    done: tokio::sync::Mutex<mpsc::UnboundedReceiver<Inbound>>,
}

impl ChatBridge for App {
    fn platform(&self) -> Platform {
        Platform::Telegram
    }

    fn transport(&self) -> Transport {
        Transport::Poll
    }

    fn needs(&self) -> Vec<Need> {
        Vec::new()
    }

    fn run<'a>(
        &'a self,
        _cx: &'a BridgeCx,
        sink: InboundSink,
    ) -> BoxFuture<'a, Result<(), BridgeError>> {
        Box::pin(async move {
            let mut done = self.done.lock().await;
            while let Some(message) = done.recv().await {
                sink.take(message, None).await?;
            }
            Ok(())
        })
    }

    fn parse_push(&self, _raw: &RawPush) -> Result<Vec<Pushed>, BridgeError> {
        Err(BridgeError::Malformed)
    }

    fn send<'a>(
        &'a self,
        _cx: &'a BridgeCx,
        out: Outbound,
        _taken: usize,
    ) -> BoxFuture<'a, Result<Delivered, BridgeError>> {
        self.shows.send(out).unwrap();
        Box::pin(async { Delivered::of(vec!["shown".to_owned()], None) })
    }
}

/// The one chat of that app.
struct Chat {
    shown: mpsc::UnboundedReceiver<Outbound>,
    does: mpsc::UnboundedSender<Inbound>,
    done: usize,
}

impl Chat {
    /// A home that app is carried by, and the chat.
    async fn and_its_world() -> (Self, World) {
        let (shows, shown) = mpsc::unbounded_channel();
        let (does, done) = mpsc::unbounded_channel();
        let done = tokio::sync::Mutex::new(done);
        let world = World::with(vec![Box::new(App { shows, done })]).await;
        let chat = Self {
            shown,
            does,
            done: 0,
        };
        (chat, world)
    }

    fn does(&mut self, said: Said) {
        self.done += 1;
        let message = Inbound {
            chat: "77".to_owned(),
            user: "their account there".to_owned(),
            message: self.done.to_string(),
            said,
        };
        self.does.send(message).unwrap();
    }

    fn writes(&mut self, body: &str) {
        self.does(Said::Text(body.to_owned()));
    }

    /// Denies what `card` shows, by the one button there is.
    fn denies(&mut self, card: &Outbound) {
        assert_eq!(card.buttons.len(), 1, "{card:?}");
        self.does(Said::Pressed(card.buttons[0].press));
    }

    /// What it is shown next.
    async fn is_shown(&mut self) -> Outbound {
        let shown = timeout(WITHIN, self.shown.recv()).await;
        shown.expect("something is shown").unwrap()
    }

    /// Pairs it with whoever `page` is of.
    async fn pairs(&mut self, world: &World, page: &Page<'_>) {
        let bot = VaultEntry {
            entry: EntryId::parse(BOT).unwrap(),
            revision: 1,
            name: "telegram-studio".to_owned(),
            destination: serde_json::from_value(json!({
                "hosts": ["api.telegram.org"], "scheme": "https", "port": 443,
                "methods": ["POST"], "paths": [],
            }))
            .unwrap(),
            placement: Some(Placement::declared("authorization: Bearer {}")),
            disclosable: false,
            live: true,
            entered: 1,
            expires_at: None,
        };
        let sanctum = &world.home.sanctum;
        store(sanctum, page.person, CredentialKind::Chat, bot).await;
        let with = json!({ "platform": "telegram", "bot": BOT });
        let paired = page.signs("channel.pair", with).await;
        self.writes(paired["unpaired"]["code"].as_str().unwrap());
        let greets = self.is_shown().await.body;
        assert!(greets.starts_with("This chat is connected"), "{greets}");
    }
}

/// What is asked on a page, in the Daily thread or to one's Aqua alone, is
/// answered on that page: the chat beside it is told its own answers, in the
/// one thread they share, and of the rest that something waits for a yes.
#[tokio::test]
async fn what_is_asked_on_a_page_reaches_no_chat_and_what_is_asked_in_one_does() {
    const PRIVATE: &str = "maple-95";
    let (mut chat, world) = Chat::and_its_world().await;
    let [alice, bob] = world.people().await;
    alice.thinks().await;
    chat.pairs(&world, &alice).await;
    let thread = alice.shares_a_thread_with(&bob).await;

    // From its first message on, the chat follows the thread it is in.
    world.does_and_says([], "It is noon");
    chat.writes("What time is it?");
    assert_eq!(chat.is_shown().await.body, "It is noon");
    let answer = format!("The result of {PRIVATE} is in");
    world.does_and_says([], &answer);
    let asked = json!({ "body": format!("What of {PRIVATE}?") });
    alice.asks(asked, &answer).await;
    let answer = format!("Tell Bob nothing of {PRIVATE}");
    world.does_and_says([], &answer);
    let aside = json!({ "thread": thread, "aside": true, "body": format!("And {PRIVATE}?") });
    alice.asks(aside, &answer).await;
    // Both would have been shown before this is.
    world.does_and_says([], "It is one");
    chat.writes("And now?");
    assert_eq!(chat.is_shown().await.body, "It is one");

    // What the turn of a page asks leave for, with what it would do it to.
    for path in ["diary.md", "list.md"] {
        let file = json!({ "path": format!("data/{PRIVATE}/{path}"), "content": { "text": "x" } });
        alice.does("file.write", file).await;
    }
    // A turn that asks waits, and is carried on once it is answered.
    let deletes = |path: &str, then: &str| {
        let path = format!("data/{PRIVATE}/{path}");
        world.draws([("file-delete", json!({ "path": path }))]);
        world.does_and_says([], then);
    };
    let answer = format!("I leave {PRIVATE} be");
    deletes("diary.md", &answer);
    let daily = alice.sends(json!({ "body": "Delete my diary" })).await;
    let card = chat.is_shown().await;
    assert_eq!(
        card.body,
        "Delete a file\nWhat you delete is gone for good.\nAsked from: CYFR\nTo allow this, open CYFR.\nAnswer within 5 minutes."
    );
    assert!(card.link.is_some());
    assert!(!format!("{card:?}").contains(PRIVATE), "{card:?}");
    chat.denies(&card);
    assert_eq!(chat.is_shown().await.body, "Denied.");
    alice.is_told(&daily, &answer).await;

    // What a turn of its own asks leave for is said there, as is its answer.
    deletes("list.md", "I leave your list be");
    chat.writes("Delete my list");
    let card = chat.is_shown().await;
    let about = format!("{PRIVATE}/list.md");
    assert!(card.body.contains(&about), "{card:?}");
    // It says that her Aqua asks, and not what she calls that one.
    assert!(card.body.contains("Asked by: Your Aqua\n"), "{card:?}");
    chat.denies(&card);
    let mut told = [chat.is_shown().await.body, chat.is_shown().await.body];
    told.sort();
    assert_eq!(told, ["Denied.", "I leave your list be"]);
    drop((alice, bob));
    world.closes().await;
}

/// What people say in a shared thread is remembered, and is found by the Aqua
/// of whoever has it listen there. The Aqua of whoever does not is told none
/// of it, unless its person asks it beside the thread.
#[tokio::test]
async fn an_aqua_is_told_of_a_shared_thread_where_its_person_has_it_listen() {
    const SAID: &str = "The harbour opens at seven";
    let world = World::new().await;
    let [alice, bob] = world.people().await;
    alice.thinks().await;
    bob.thinks().await;
    let thread = alice.shares_a_thread_with(&bob).await;
    bob.has_it_listen(&thread, true).await;
    let says = json!({ "thread": thread, "body": SAID });
    bob.does("message.send", says).await;
    let is_kept = async {
        let list = json!({ "thread": thread });
        while !alice
            .does("memory.list", list.clone())
            .await
            .to_string()
            .contains(SAID)
        {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    };
    timeout(WITHIN, is_kept).await.expect("it is remembered");

    // What a turn of theirs was given: by its context, and by looking.
    let recalls = || [("memory-recall", json!({ "about": "harbour" }))];
    let given = || {
        let mut script = world.script.lock().unwrap();
        let told = std::mem::take(&mut script.told).concat();
        (told, std::mem::take(&mut script.came).concat())
    };
    let daily = json!({ "body": "When may we sail?" });
    given();

    world.does_and_says(recalls(), "I do not know");
    alice.asks(daily.clone(), "I do not know").await;
    let (told, came) = given();
    assert!(!told.contains(SAID), "{told}");
    assert!(came.contains("recalled") && !came.contains(SAID), "{came}");

    world.does_and_says(recalls(), "At seven, Bob");
    bob.asks(daily.clone(), "At seven, Bob").await;
    let (_, came) = given();
    assert!(came.contains(SAID), "{came}");

    let aside = json!({ "thread": thread, "aside": true, "body": "When may we sail?" });
    world.does_and_says(recalls(), "At seven, between us");
    alice.asks(aside, "At seven, between us").await;
    let (told, came) = given();
    assert!(told.contains(SAID), "{told}");
    assert!(came.contains(SAID), "{came}");

    // Hers finds it once she has it listen, and no more once she does not.
    for (listens, says) in [(true, "At seven, Alice"), (false, "I no longer know")] {
        alice.has_it_listen(&thread, listens).await;
        world.does_and_says(recalls(), says);
        alice.asks(daily.clone(), says).await;
        let (_, came) = given();
        assert_eq!(came.contains(SAID), listens, "{came}");
    }
    drop((alice, bob));
    world.closes().await;
}
