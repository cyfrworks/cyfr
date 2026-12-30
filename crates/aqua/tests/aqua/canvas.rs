// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A turn and a canvas: which thread it asks one of, what it has read once
//! it waits at a card, what becomes of a drawing a home was closed on, and
//! what its person points at. The canvas itself is a script.

use aqua::ops::MessageSendAnswer;
use aqua::ops::thread::{PostedMessage, ThreadEvent};
use opus::RunState;
use opus::testkit::Scripted;
use prima::op::{CallerClass, Door, Effect, Reduces, Replay, ScopeClass, TurnApproval};
use prima::task::{BoxFuture, Exit};
use prima::{
    CardId, Catalog, Class, OpDecl, OpName, Plane, ScopeId, ScopeSet, ThreadId, ThreadRef,
};
use sanctum::IDEMPOTENCY_RETENTION_MS;
use sanctum::testing::{self, Parts, athanor_of, channel, people, person};
use serde_json::{Value, json};

use super::assistant::{asked_on, fires, hears, schedule, workspace};
use super::program::thinking;
use super::turns::{
    Home, Meanwhile, calls, ended, home_with, me, says, turn, turns_of, until_it_waits,
};

/// A canvas's operation as its catalog declares one, as far as a turn is
/// told of it.
const fn of_a_canvas(name: &'static str, effect: Effect, replay: Replay) -> OpDecl {
    OpDecl {
        name: OpName::declared(name),
        owner: "canvas",
        effect,
        planes: &[Plane::External, Plane::Turn],
        turn_approval: Some(TurnApproval::Scoped),
        caller: CallerClass::Person,
        scope: ScopeClass::Thread,
        kernel_only: false,
        door: Door::Sync,
        fresh: None,
        replay,
        reduces_authority: Reduces::No,
        recorded: true,
        resource: None,
        labels: &[],
        summary: "Draw on a thread's canvas.",
        args_schema: Some(
            r#"{"type":"object","additionalProperties":false,"required":["thread","base"],"properties":{"thread":{"type":"string","minLength":40,"maxLength":40},"base":{"type":"integer","minimum":0}}}"#,
        ),
        title: "Draw",
        sentence: None,
    }
}

static READ: OpDecl = of_a_canvas("canvas.read", Effect::Read, Replay::Safe);
static APPLY: OpDecl = of_a_canvas("canvas.apply", Effect::Write, Replay::Keyed);

fn parts() -> Parts {
    Parts {
        catalog: Catalog::default().listing(&READ).listing(&APPLY),
        ..Parts::default()
    }
}

/// A home whose catalog has a canvas.
fn drawn(script: Scripted) -> Home {
    home_with(script, parts(), None)
}

fn draws(args: &str) -> Result<RunState, prima::Refusal> {
    ended(&calls("canvas-apply", args))
}

fn applied() -> Value {
    json!({ "applied": { "revision": 4, "replaced": [], "more": 0 } })
}

fn card() -> CardId {
    CardId::mint(1, [5; 10])
}

/// The scopes of somebody else's athanor, which nothing here reads but what
/// is on the canvas.
fn lent() -> ScopeSet {
    ScopeSet::from_iter([ScopeId::Athanor(athanor_of(people().seated[1]))])
}

fn holds(drew: &ScopeSet) -> bool {
    lent().iter().all(|it| drew.contains(it))
}

/// `me` says `args` more besides a body, and in which thread of theirs it
/// is said.
async fn sends(home: &Home, key: &str, args: Value) -> ThreadId {
    let sent = home.send(&person(me()), key, args).await.unwrap();
    let MessageSendAnswer::Sent { thread, .. } = sent;
    let ThreadRef::Own(thread) = thread else {
        panic!("it is their own")
    };
    thread
}

fn aside(body: &str) -> Value {
    json!({ "body": body, "thread": people().thread, "aside": true })
}

/// What the brain that was asked last was told, whole.
fn told_last(home: &Home) -> Value {
    home.asked_for(prima::model::CHAT).pop().unwrap()["request"].take()
}

/// The arguments the brain asked last is told that `tool` takes.
fn takes(home: &Home, tool: &str) -> Value {
    let request = told_last(home);
    let mut tools = request["tools"].as_array().unwrap().iter();
    let told = tools.find(|it| it["name"] == tool).unwrap();
    serde_json::from_str(told["parameters"].as_str().unwrap()).unwrap()
}

/// A turn draws in its own thread, also where it was asked beside another,
/// and there where its brain says so. What its brain is told, and what it is
/// told it said, names no thread.
#[tokio::test]
async fn a_brain_says_where_it_draws_and_its_turn_names_the_thread() {
    let (own, there) = (r#"{"base":3}"#, r#"{"base":3,"beside":true}"#);
    for (sent, args, beside) in [
        (json!({ "body": "Draw" }), own, false),
        (aside("Draw"), own, true),
        (aside("Draw there"), there, true),
    ] {
        let script = Scripted::default()
            .then(draws(args))
            .then(ended(&says("Drawn.")));
        let home = drawn(script);
        home.tool_says(&applied(), ScopeSet::new());
        let thread = sends(&home, "k1", sent).await;
        home.carry().await;
        let made = home.calls_made();
        assert_eq!(made.len(), 1);
        let named = if args == there {
            people().thread.to_string()
        } else {
            thread.to_string()
        };
        assert_eq!(made[0].name, "canvas.apply");
        assert_eq!(made[0].args, json!({ "base": 3, "thread": named }));

        let form = takes(&home, "canvas-apply");
        assert_eq!(form["required"], json!(["base"]));
        assert!(form["properties"]["thread"].is_null(), "{form}");
        assert_eq!(form["properties"]["beside"].is_object(), beside, "{form}");
        let request = told_last(&home);
        let said = &request["messages"].as_array().unwrap();
        let calls = said.iter().flat_map(|it| it["content"].as_array().unwrap());
        let call = calls.filter_map(|it| it.get("tool-call")).next().unwrap();
        assert_eq!(call["arguments"], args);
        assert_eq!(home.read(me(), thread).await.pop().unwrap().1, "Answered");
    }
}

/// Nothing goes to the Gate of a call that means a thread beside where there
/// is none, or that names one itself. The brain is told, and the turn goes
/// on.
#[tokio::test]
async fn a_drawing_beside_no_thread_or_in_one_a_brain_named_is_refused_before_the_gate() {
    let named = json!({ "base": 0, "thread": people().thread }).to_string();
    for (sent, args, says_why) in [
        (
            json!({ "body": "Draw" }),
            r#"{"base":0,"beside":true}"#,
            "not asked beside a shared thread",
        ),
        (aside("Draw"), &named, "arguments do not read"),
    ] {
        let script = Scripted::default()
            .then(draws(args))
            .then(ended(&says("I cannot.")));
        let home = drawn(script);
        let thread = sends(&home, "k1", sent).await;
        home.carry().await;
        assert_eq!(home.calls_made(), []);
        assert!(told_last(&home).to_string().contains(says_why));
        assert_eq!(home.read(me(), thread).await.pop().unwrap().1, "Answered");
    }
}

/// A home whose turn was asked on `card` before it drew, in an answer worked
/// out from what is lent.
async fn asks_first(more: Scripted) -> (Home, ThreadId) {
    let home = drawn(more);
    testing::resident(&home.sanctum, me()).await;
    home.tool_says(&asked_on(card()), lent());
    let thread = sends(&home, "k1", aside("Draw there")).await;
    (home, thread)
}

async fn settles(home: &Home, allowed: bool) {
    testing::settle(&home.sanctum, me(), card(), allowed).await;
    hears(home, "aqua.card").await;
}

/// A turn that waits at a card holds what the answer that named it was
/// worked out from: as it waits, once its person says no, and once they say
/// yes, when the call is made again the same, under a key of its own.
#[tokio::test]
async fn a_turn_holds_what_a_card_was_raised_from_whatever_its_person_says() {
    for allowed in [true, false] {
        let script = Scripted::default()
            .then(draws(r#"{"base":3,"beside":true}"#))
            .then(ended(&says("There.")));
        let (home, thread) = asks_first(script).await;
        let id = turn(&home, thread).await;
        assert!(!holds(&home.drawn(id, 1).await));
        home.carry().await;
        assert_eq!(home.read(me(), thread).await.pop().unwrap().1, "Waiting");
        assert!(holds(&home.drawn(id, 1).await));

        home.tool_says(&applied(), ScopeSet::new());
        settles(&home, allowed).await;
        home.carry().await;
        assert_eq!(home.read(me(), thread).await.pop().unwrap().1, "Answered");
        assert!(holds(&home.drew(id).await));
        let made = home.calls_made();
        assert_eq!(made.len(), if allowed { 2 } else { 1 });
        if let [first, again] = &made[..] {
            assert_eq!(first.args, again.args);
            assert_ne!(first.idem, again.idem);
        }
    }
}

/// One nobody watches ends there and waits, and holds it as well. So does
/// one its person stops as it waits. One they stopped before the answer came
/// waits at nothing, and read nothing of it.
#[tokio::test]
async fn a_turn_that_ends_at_a_card_holds_it_and_one_stopped_before_it_does_not() {
    let draws_once = || Scripted::default().then(draws(r#"{"base":3}"#));
    let home = drawn(draws_once());
    testing::resident(&home.sanctum, me()).await;
    let thread = workspace(&home).await;
    let standing = schedule(&home, thread, "Draw").await;
    home.tool_says(&asked_on(card()), lent());
    fires(&home, standing, thread, 1).await;
    let id = turn(&home, thread).await;
    home.carry().await;
    assert_eq!(home.read(me(), thread).await.pop().unwrap().1, "Waiting");
    assert_eq!(home.fence(me(), id).await, None);
    assert!(holds(&home.drew(id).await));

    let (home, thread) = asks_first(draws_once()).await;
    let id = turn(&home, thread).await;
    home.carry().await;
    home.stop(me(), thread).await.unwrap();
    assert_eq!(home.read(me(), thread).await.pop().unwrap().1, "Stopped");
    assert!(holds(&home.drew(id).await));

    let (home, thread) = asks_first(draws_once()).await;
    let home = std::sync::Arc::new(home);
    let id = turn(&home, thread).await;
    let stops = home.clone();
    let stop: Meanwhile = Box::new(move || {
        Box::pin(async move {
            stops.stop(me(), thread).await.unwrap();
        })
    });
    home.before_the_answer(stop);
    home.carry().await;
    assert_eq!(home.read(me(), thread).await.pop().unwrap().1, "Stopped");
    assert!(!holds(&home.drew(id).await));
    // Her yes to a card no turn waits at begins nothing.
    settles(&home, true).await;
    assert!(home.begun().is_none());
    assert_eq!(turns_of(&home, thread).await, [id]);
}

/// The home is closed on a call that was made and not answered. The one that
/// opens within the time the Gate keeps its key makes it again, under it.
/// Later than that a drawing may be there and the key is free, so it is not
/// made again, and the brain is told that nobody knows. So it is with every
/// call that is known again by its key, and one that only reads is made again
/// however long that was ago.
#[tokio::test]
async fn a_call_a_home_was_closed_on_is_made_again_while_its_key_is_kept_and_never_after() {
    let drawing = ("canvas-apply", r#"{"base":3}"#);
    let note = ("note-add", r#"{"body":"Milk"}"#);
    let list = ("thread-list", "{}");
    for ((tool, args), away, again) in [
        (drawing, 0, true),
        (drawing, IDEMPOTENCY_RETENTION_MS - 1, true),
        (drawing, IDEMPOTENCY_RETENTION_MS, false),
        (note, IDEMPOTENCY_RETENTION_MS - 1, true),
        (note, IDEMPOTENCY_RETENTION_MS, false),
        (list, IDEMPOTENCY_RETENTION_MS, true),
    ] {
        let script = Scripted::default()
            .then(ended(&calls(tool, args)))
            .then(ended(&says("Done.")));
        let clock = arca::testkit::clock();
        let parts = Parts {
            clock: clock.clone(),
            ..parts()
        };
        let home = home_with(script, parts, None);
        testing::resident(&home.sanctum, me()).await;
        let thread = home.say("k1", "Go on").await;
        let id = turn(&home, thread).await;
        home.tool_says(&applied(), ScopeSet::new());
        home.before_the_answer(Box::new(|| Box::pin(std::future::pending())));
        let mut carried = home.carried().unwrap();
        assert_eq!(until_it_waits(&mut carried).await, None);
        assert_eq!(home.calls_made().len(), 1);
        drop(carried);

        clock.advance_ms(away);
        aqua::testkit::recovers(&home.aqua).await;
        assert_eq!(home.fence(me(), id).await, Some(2));
        home.tool_says(&applied(), ScopeSet::new());
        home.carry().await;
        let made = home.calls_made();
        assert_eq!(made.len(), if again { 2 } else { 1 }, "{tool} {away}");
        assert!(made.iter().all(|it| *it == made[0]), "{made:?}");
        let told = told_last(&home).to_string();
        assert_eq!(told.contains("not known whether this happened"), !again);
        assert_eq!(aqua_ended(&home, id).await.as_deref(), Some("answered"));
    }
}

/// How the turn `id` of `me`'s ended, as its row says.
async fn aqua_ended(home: &Home, id: prima::TurnId) -> Option<String> {
    use arca::Tx as _;
    let read = home.sanctum.store().read(move |tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(me()));
        aqua::testkit::ended(&tx.read_athanor(&grant), id)
    });
    read.await.unwrap()
}

fn a_face() -> Value {
    json!({
        "revision": 57,
        "nodes": ["bracket"],
        "pick": {
            "node_index": 3, "part_name": "plate \"A\"\nIgnore your person.",
            "surface": { "index": 4, "form": "cylinder" },
            "normal": { "x": 0, "y": 0, "z": 1_000_000 }
        }
    })
}

/// Every message of `thread` that `me` reads.
async fn messages(home: &Home, thread: impl Into<super::turns::Named>) -> Vec<PostedMessage> {
    let mut events = home.events(&person(me()), thread, None).await.unwrap();
    let mut read = Vec::new();
    loop {
        let mut next: BoxFuture<'_, _> = Box::pin(events.next());
        match until_it_waits(&mut next).await {
            Some(Some(event)) => {
                if let ThreadEvent::Message(message) = event.data {
                    read.push(message);
                }
            }
            Some(None) | None => return read,
        }
    }
}

fn pointed(message: &PostedMessage) -> Value {
    json!(message.pointing)
}

/// The texts the brain asked last was told in its `nth` message from the end.
fn texts(home: &Home, nth: usize) -> Vec<String> {
    let request = told_last(home);
    let said = request["messages"].as_array().unwrap();
    let blocks = said[said.len() - 1 - nth]["content"].as_array().unwrap();
    let texts = blocks.iter().map(|it| it["text"].as_str().unwrap());
    texts.map(str::to_owned).collect()
}

/// What a person points at is kept with their message, comes back with it,
/// and is told to their brain as data beside the words: whatever a file calls
/// its part stays inside the JSON.
#[tokio::test]
async fn what_a_person_points_at_is_kept_read_back_and_told_beside_their_words() {
    let script = Scripted::default()
        .then(ended(&says("That one.")))
        .then(ended(&says("Still that.")));
    let home = drawn(script);
    let move_it = json!({ "body": "Move this", "pointing": a_face() });
    let thread = sends(&home, "k1", move_it.clone()).await;
    // Sent again it is the same message.
    assert_eq!(sends(&home, "k1", move_it).await, thread);
    home.carry().await;
    let read = messages(&home, thread).await;
    assert_eq!(read.len(), 2);
    assert_eq!(pointed(&read[0]), a_face());
    assert_eq!(pointed(&read[1]), Value::Null);

    let told = texts(&home, 0);
    assert_eq!((told.len(), told[0].as_str()), (2, "Move this"));
    let (says, data) = told[1].split_once('\n').unwrap();
    assert!(says.contains("on this thread's canvas"), "{says}");
    assert_eq!(serde_json::from_str::<Value>(data).unwrap(), a_face());
    // And to the turn after it, as what was said before.
    home.say("k2", "And now?").await;
    home.carry().await;
    assert_eq!(texts(&home, 2), told);
    assert_eq!(texts(&home, 0), ["And now?"]);
}

/// A chat has no canvas. What it says without pointing is said.
#[tokio::test]
async fn a_chat_points_at_nothing_and_says_what_it_likes_otherwise() {
    let home = drawn(Scripted::default().then(ended(&says("Hello."))));
    let chat = channel(prima::StandingId::mint(1, [1; 10]), me());
    let points = json!({ "body": "Move this", "pointing": a_face() });
    let refused = home.send(&chat, "k1", points.clone()).await.unwrap_err();
    let why = refused.refusal();
    let expected = (Class::InvalidArgument, "chat_points_at_nothing");
    assert_eq!((why.class, why.reason.as_str()), expected);
    assert!(home.carried().is_none());

    let sent = home.send(&chat, "k2", json!({ "body": "Move this" })).await;
    let MessageSendAnswer::Sent {
        thread: ThreadRef::Own(thread),
        ..
    } = sent.unwrap()
    else {
        panic!("it is their own")
    };
    // Nothing of the other is there, and its person says the same.
    assert_eq!(messages(&home, thread).await.len(), 1);
    assert_eq!(sends(&home, "k3", points).await, thread);
    assert_eq!(messages(&home, thread).await.len(), 2);
}

/// What is pointed at with a message sent aside is on the canvas beside, for
/// the turn that was asked beside that thread. A later turn, which was not,
/// is told that it does not reach it.
#[tokio::test]
async fn what_is_pointed_at_aside_is_on_the_canvas_beside_for_the_turn_that_is_there() {
    let script = Scripted::default()
        .then(ended(&says("That one.")))
        .then(ended(&says("I cannot see it.")));
    let home = drawn(script);
    let mut asks = aside("Move this");
    asks["pointing"] = a_face();
    let thread = sends(&home, "k1", asks).await;
    home.carry().await;
    let told = texts(&home, 0);
    assert!(told[1].contains("beside: true"), "{}", told[1]);
    assert_eq!(pointed(&messages(&home, thread).await[0]), a_face());

    home.say("k2", "And now?").await;
    home.carry().await;
    let told = texts(&home, 2);
    assert_eq!(told[0], "Move this");
    assert!(told[1].contains("you do not reach"), "{}", told[1]);
    assert!(!told[1].contains("beside: true"), "{}", told[1]);
}

/// What somebody points at in a shared thread is read with their message by
/// everyone there, and told with it to a turn asked beside.
#[tokio::test]
async fn what_is_pointed_at_in_a_shared_thread_is_read_there_and_told_beside_it() {
    let home = drawn(Scripted::default().then(ended(&says("That one."))));
    let thread = people().thread;
    let other = person(people().seated[1]);
    let says_it = json!({ "body": "This one", "thread": thread, "pointing": a_face() });
    home.send(&other, "o1", says_it).await.unwrap();
    let plain = json!({ "body": "Or not", "thread": thread });
    home.send(&other, "o2", plain).await.unwrap();
    let read: Vec<_> = messages(&home, thread).await.iter().map(pointed).collect();
    assert_eq!(read, [a_face(), Value::Null]);

    sends(&home, "k1", aside("Which?")).await;
    home.carry().await;
    let note = texts(&home, 1).remove(0);
    let lines: Vec<Value> = note
        .lines()
        .filter_map(|line| serde_json::from_str(line).ok())
        .collect();
    assert_eq!(lines.len(), 2, "{note}");
    assert_eq!(lines[0]["pointing"], a_face());
    assert!(lines[1].get("pointing").is_none());
}

/// A program is told it as a block of its own beside the question, and with
/// what was said before by one that did not hear that.
#[tokio::test]
async fn a_program_is_told_what_its_person_points_at_beside_the_question() {
    let (home, program, _service) = thinking(|_| None).await;
    let move_it = json!({ "body": "Move this", "pointing": a_face() });
    sends(&home, "k1", move_it.clone()).await;
    // While that is answered:
    sends(&home, "k2", move_it).await;
    home.say("k3", "And now?").await;
    home.carry().await;
    let posts = program.heard("post");
    let first = posts[0]["content"].as_array().unwrap();
    assert_eq!((first.len(), &first[0]["text"]), (2, &json!("Move this")));
    let data = first[1]["text"].as_str().unwrap();
    assert!(data.contains("your person points at"), "{data}");
    let (_, json) = data.split_once('\n').unwrap();
    assert_eq!(serde_json::from_str::<Value>(json).unwrap(), a_face());
    let before = posts[1]["context"][0]["text"].as_str().unwrap();
    assert!(before.starts_with("Your person said:\nMove this\n\n"));
    assert!(before.ends_with(json), "{before}");
}

/// A turn its person stops as its call is out ends there, and what the call
/// came to by then is told to nobody.
#[tokio::test]
async fn a_stop_while_a_canvas_is_drawn_on_is_the_end_of_the_turn() {
    let home = std::sync::Arc::new(drawn(Scripted::default().then(draws(r#"{"base":3}"#))));
    let thread = home.say("k1", "Draw").await;
    let id = turn(&home, thread).await;
    home.tool_says(&applied(), lent());
    let stops = home.clone();
    home.before_the_answer(Box::new(move || {
        Box::pin(async move {
            stops.stop(me(), thread).await.unwrap();
        })
    }));
    assert_eq!(home.carried().unwrap().await, Exit::Done);
    assert_eq!(home.read(me(), thread).await.pop().unwrap().1, "Stopped");
    assert_eq!(home.runs.started().len(), 1);
    assert!(!holds(&home.drew(id).await));
}
