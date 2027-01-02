// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person keeps with their Aqua besides what is said: threads of
//! their own, their crew, notes, tiles and what they attach; and
//! what Aqua does about what happens elsewhere in the home.

use std::sync::{Arc, Mutex};

use aqua::ops::{
    CrewHandlers, CrewList, CrewListAnswer, CrewSet, CrewSetAnswer, MessageAttachment,
    MessageAttachmentAnswer, MessageHandlers, MessageSendAnswer, NoteAdd, NoteAddAnswer,
    NoteHandlers, NoteList, NoteListAnswer, NoteRemove, NoteRemoveAnswer, ThreadCreate,
    ThreadCreateAnswer, ThreadHandlers, ThreadList, ThreadListAnswer, ThreadUpdate,
    ThreadUpdateAnswer, TileAct, TileActAnswer, TileHandlers,
};
use aqua::ports::{Capture, Fences};
use aqua::testkit::FIRST;
use aqua::testkit::{delivers, recovers};
use arca::{AthanorRead, Delivery, Lane, OutboxRecord, ScopedTx as _};
use opus::RunState;
use opus::testkit::Scripted;
use prima::digest::Digest;
use prima::{
    CardId, Class, EntryRef, MessageId, Operation, PersonId, Refusal, Revision, ScopeId, ScopeSet,
    SharedThreadId, StandingId, ThreadId, ThreadRef, TurnId,
};
use sanctum::cards::Code;
use sanctum::testing::{self, NoQuota, Parts, alice, athanor_of, bob, people, person};
use sanctum::{Admitted, Caller, EntryFacts, RawCall, StandingChange, StandingChanged};
use serde_json::{Value, json};

use super::live::{live, signs_in};
use super::turns::{Home, Meanwhile, calls, ended, home, home_with, lines, me, raw, says, turn};

/// The call `O` of `args` as `who`, under `key`, as the Gate lets it in.
pub(super) async fn admitted<O: Operation>(
    home: &Home,
    who: PersonId,
    key: &str,
    args: &Value,
) -> Admitted<O> {
    let caller = person(who);
    let admitted = home.sanctum.gate().admit::<O>(&caller, raw(args, key));
    admitted
        .await
        .unwrap_or_else(|why| panic!("{}: {why:?}", O::NAME))
}

/// What `me` is answered when they make a call of `$op`.
macro_rules! op {
    ($home:expr, $handlers:ident :: $method:ident, $op:ty, $key:expr, $args:expr) => {
        $handlers::$method(
            &*$home.aqua,
            admitted::<$op>($home, me(), $key, &$args).await,
        )
        .await
        .unwrap()
    };
}

/// What the Gate answers `me` each time, when they make the same keyed call
/// of `$op` twice.
macro_rules! twice {
    ($home:expr, $handlers:ident :: $first:ident / $repeat:ident, $op:ty, $key:expr, $args:expr) => {{
        let mut answered = Vec::new();
        for _ in 0..2 {
            let (first, repeat, caller) = ($home.aqua.clone(), $home.aqua.clone(), person(me()));
            let answer = $home.sanctum.gate().answer::<$op>(
                &caller,
                raw(&$args, $key),
                |call| Box::pin(async move { $handlers::$first(&*first, call).await }),
                |call| Box::pin(async move { $handlers::$repeat(&*repeat, call).await }),
            );
            answered.push(answer.await.unwrap().get().to_owned());
        }
        answered
    }};
}

/// Why `$who` is refused a call of `$op`.
macro_rules! refused {
    ($home:expr, $who:expr, $handlers:ident :: $method:ident, $op:ty, $args:expr) => {
        $handlers::$method(
            &*$home.aqua,
            admitted::<$op>($home, $who, "bad", &$args).await,
        )
        .await
        .unwrap_err()
        .class
    };
}

async fn threads(home: &Home, args: Value) -> Vec<(String, String)> {
    let ThreadListAnswer::Threads { threads, next } =
        op!(home, ThreadHandlers::list, ThreadList, "l", args);
    assert_eq!(next, None);
    let named = threads.into_iter();
    let mut named: Vec<_> = named
        .map(|it| (format!("{:?}", it.kind), it.title))
        .collect();
    // Two that were made in the same instant are listed in either order.
    named.sort();
    named
}

#[tokio::test]
async fn a_person_keeps_threads_for_work_and_with_their_crew() {
    let home = home(Scripted::default());
    let made = json!({ "title": "Taxes" });
    // The same call again made nothing more.
    let made = twice!(
        &home,
        ThreadHandlers::create / create_repeat,
        ThreadCreate,
        "t1",
        made
    );
    assert_eq!(made[0], made[1]);
    let ThreadCreateAnswer::Created { thread } = serde_json::from_str(&made[0]).unwrap();
    let daily = home.say("k1", "Hi").await;
    assert_ne!(daily, thread);
    let listed = threads(&home, json!({})).await;
    let title = |title: &str| title.to_owned();
    assert_eq!(
        listed,
        [
            ("Daily".to_owned(), title("")),
            ("Workspace".to_owned(), title("Taxes"))
        ]
    );
    // Nobody of that name is in their crew, so no thread is with them.
    let with = json!({ "title": "Ada", "member": "ada" });
    let refused = refused!(&home, me(), ThreadHandlers::create, ThreadCreate, with);
    assert_eq!(refused, Class::NotFound);

    let changed = json!({ "thread": thread, "title": "Taxes 2027", "archived": true });
    let ThreadUpdateAnswer::Updated { thread: now } =
        op!(&home, ThreadHandlers::update, ThreadUpdate, "u1", changed);
    assert_eq!((now.title.as_str(), now.archived), ("Taxes 2027", true));
    assert_eq!(threads(&home, json!({})).await.len(), 1);
    let away = threads(&home, json!({ "archived": true })).await;
    assert_eq!(away, [("Workspace".to_owned(), title("Taxes 2027"))]);
    // A day's thread is called by its day.
    let renamed = json!({ "thread": daily, "title": "Mine" });
    let refused = refused!(&home, me(), ThreadHandlers::update, ThreadUpdate, renamed);
    assert_eq!(refused, Class::InvalidArgument);
    // Another person's thread is none of theirs.
    let (theirs, other) = (json!({ "thread": thread }), people().seated[1]);
    let refused = refused!(&home, other, ThreadHandlers::update, ThreadUpdate, theirs);
    assert_eq!(refused, Class::NotFound);
}

async fn crew(home: &Home) -> (aqua::ops::crew::Aqua, Vec<aqua::ops::crew::Member>) {
    let CrewListAnswer::Crew { aqua, members, .. } =
        op!(home, CrewHandlers::list, CrewList, "c", json!({}));
    (aqua, members)
}

#[tokio::test]
async fn every_change_of_the_crew_is_a_revision_and_a_turn_is_answered_by_who_it_is_with() {
    let script = Scripted::default().then(ended(&says("Ahoy.")));
    let home = home(script);
    // Before anything is written, their Aqua is as it ships.
    let (aqua, _) = crew(&home).await;
    assert_eq!(
        (aqua.is.as_deref(), aqua.revision, aqua.shipped),
        (Some(FIRST), 0, true)
    );

    let model = json!({ "model": { "reagent": "r:local.openrouter", "model": "m-1" } });
    let ada = json!({
        "name": "ada", "title": "Ada", "seen": 0, "text": "You count.", "tools": ["note.add"],
        "brain": model.clone(),
    });
    let set = op!(&home, CrewHandlers::set, CrewSet, "s1", ada.clone());
    assert_eq!(set, CrewSetAnswer::Set { revision: 1 });
    assert_eq!(crew(&home).await.1[0].tools, ["note.add"]);
    // Whoever changes what another changed first is told so.
    let stale = op!(&home, CrewHandlers::set, CrewSet, "s2", ada);
    assert!(matches!(stale, CrewSetAnswer::Changed { revision: 1 }));
    // She is changed whole: what is left out is chosen by nobody any more.
    let told = json!({
        "name": "ada", "title": "Ada", "seen": 1, "text": "You count twice.", "brain": model.clone(),
    });
    let set = op!(&home, CrewHandlers::set, CrewSet, "s3", told.clone());
    assert_eq!(set, CrewSetAnswer::Set { revision: 2 });
    assert!(crew(&home).await.1[0].tools.len() > 1);
    let mut hers = told;
    (hers["seen"], hers["tools"]) = (json!(2), json!(["note.add"]));
    let set = op!(&home, CrewHandlers::set, CrewSet, "s4", hers);
    assert_eq!(set, CrewSetAnswer::Set { revision: 3 });
    let (aqua, members) = crew(&home).await;
    let names: Vec<_> = members.into_iter().map(|it| it.name).collect();
    assert_eq!(
        (aqua.is.as_deref(), names),
        (Some(FIRST), vec!["ada".to_owned(), FIRST.to_owned()])
    );
    for bad in [
        json!({ "name": "Ada B", "title": "Ada B", "seen": 0, "text": "x", "brain": model }),
        json!({ "name": "rules", "seen": 0, "text": "x", "tools": [] }),
        json!({ "name": "rules", "seen": 0, "text": "x", "brain": model }),
        json!({ "name": "bob", "title": "Bob", "seen": 0, "text": "x" }),
        json!({ "name": "bob", "seen": 0, "text": "x", "brain": model }),
        json!({ "name": "bob", "title": " \u{200b}\n", "seen": 0, "brain": model }),
        json!({ "name": "aqua", "title": "Tom", "seen": 0 }),
        json!({ "name": "rules", "title": "Tom", "seen": 0, "text": "x" }),
        json!({ "name": "aqua", "seen": 0, "retired": true }),
        json!({ "name": "aqua", "seen": 0, "brain": model }),
        json!({ "name": "bob", "title": "Bob", "seen": 0, "brain": { "model": { "reagent": "nope", "model": "m" } } }),
    ] {
        let refused = refused!(&home, me(), CrewHandlers::set, CrewSet, bad);
        assert_eq!(refused, Class::InvalidArgument, "{bad}");
    }

    // A thread with her is answered by her: her model, and what she is told.
    let with = json!({ "title": "Sums", "member": "ada" });
    let ThreadCreateAnswer::Created { thread } =
        op!(&home, ThreadHandlers::create, ThreadCreate, "t1", with);
    let (caller, said) = (person(me()), json!({ "body": "2+2?", "thread": thread }));
    home.send(&caller, "k1", said).await.unwrap();
    home.carry().await;
    let asked = &home.runs.started()[0];
    assert_eq!(asked.entry.to_string(), "r:local.openrouter");
    let told = prima::json::write(&asked.input);
    assert!(
        told.contains("You count twice.") && told.contains(r#""model":"m-1""#),
        "{told}"
    );
    // She knows that she is not their Aqua, whose words she is told before her own.
    assert!(
        told.contains("You are “Ada”, one of this person's crew")
            && told.contains("You are not their Aqua here.")
            && told.contains("You are the Aqua of one person"),
        "{told}"
    );
    // And by what she may use: a note, and what a turn does itself.
    assert!(
        told.contains("note-add") && !told.contains("run-start"),
        "{told}"
    );
    assert_eq!(home.read(me(), thread).await.last().unwrap().1, "Answered");
}

/// Which version of its reagents a person uses, as a test says.
struct Uses(Mutex<Option<Digest>>);

impl EntryFacts for Uses {
    fn in_use(&self, _: &AthanorRead<'_, '_>, entry: &EntryRef) -> Result<Option<Code>, Refusal> {
        assert_eq!(entry.to_string(), "r:local.openai");
        Ok(self.0.lock().unwrap().map(Code::whole))
    }

    fn makers(
        &self,
        _: &AthanorRead<'_, '_>,
        _: &EntryRef,
    ) -> Result<Vec<(Digest, String)>, Refusal> {
        Ok(Vec::new())
    }
}

/// Whoever has one of their crew go by the version in use names the one they
/// were shown. Where another is by then, or none, their brain stays.
#[tokio::test]
async fn one_goes_by_the_version_in_use_only_while_that_is_the_one_that_was_seen() {
    let (seen, other) = (Digest::of(b"2.1.0"), Digest::of(b"2.2.0"));
    let uses = Arc::new(Uses(Mutex::new(Some(seen))));
    let parts = Parts {
        entries: uses.clone(),
        ..Parts::default()
    };
    let home = home_with(Scripted::default(), parts, None);
    let by = |reagent: &str| json!({ "model": { "reagent": reagent, "model": "m-1" } });
    let pinned = by("r:local.openai:2.0.3");
    let ada =
        json!({ "name": "ada", "title": "Ada", "seen": 0, "text": "You count.", "brain": pinned });
    let set = op!(&home, CrewHandlers::set, CrewSet, "s1", ada);
    assert!(matches!(set, CrewSetAnswer::Set { revision: 1 }));

    let follows = |seen: u64, in_use: Digest| {
        json!({
            "name": "ada", "title": "Ada", "seen": seen, "text": "You count.",
            "brain": by("r:local.openai"),
            "in_use": in_use.to_string(),
        })
    };
    let brain = async || {
        let (_, crew) = crew(&home).await;
        let ada = crew.into_iter().find(|it| it.name == "ada").unwrap();
        (ada.revision, serde_json::to_value(ada.brain).unwrap())
    };
    for (key, now) in [("s2", None), ("s3", Some(other))] {
        *uses.0.lock().unwrap() = now;
        let set = op!(&home, CrewHandlers::set, CrewSet, key, follows(1, seen));
        assert!(
            matches!(set, CrewSetAnswer::Changed { revision: 1 }),
            "{now:?}"
        );
        assert_eq!(brain().await, (1, pinned.clone()));
    }
    // It is said of nothing that names its version, or has none.
    let program = json!({ "program": { "name": "claude" } });
    for named in [Some(pinned.clone()), Some(program), None] {
        let mut args = follows(1, seen);
        match named {
            Some(brain) => args["brain"] = brain,
            None => drop(args.as_object_mut().unwrap().remove("brain")),
        }
        let refused = refused!(&home, me(), CrewHandlers::set, CrewSet, args);
        assert_eq!(refused, Class::InvalidArgument, "{args}");
    }

    *uses.0.lock().unwrap() = Some(seen);
    let set = op!(&home, CrewHandlers::set, CrewSet, "s4", follows(1, seen));
    assert!(matches!(set, CrewSetAnswer::Set { revision: 2 }));
    assert_eq!(brain().await, (2, by("r:local.openai")));
    // From there on they go by whichever is in use, and what does not name
    // one is held to none.
    *uses.0.lock().unwrap() = None;
    let told = json!({ "name": "ada", "title": "Ada", "seen": 2, "text": "You write.", "brain": by("r:local.openai") });
    let set = op!(&home, CrewHandlers::set, CrewSet, "s5", told);
    assert!(matches!(set, CrewSetAnswer::Set { revision: 3 }));
}

async fn notes(home: &Home) -> Vec<(String, String, String)> {
    let NoteListAnswer::Notes { notes, next } =
        op!(home, NoteHandlers::list, NoteList, "n", json!({}));
    assert_eq!(next, None);
    let kept = notes.into_iter();
    kept.map(|it| (it.note, format!("{:?}", it.by), it.body))
        .collect()
}

#[tokio::test]
async fn a_note_is_kept_once_listed_newest_first_and_thrown_away() {
    let home = home(Scripted::default());
    // The same call again is the note it kept.
    let milk = json!({ "body": "Milk" });
    let kept = twice!(&home, NoteHandlers::add / add_repeat, NoteAdd, "n1", milk);
    assert_eq!(kept, [r#"{"added":{"note":"1"}}"#; 2]);
    op!(
        &home,
        NoteHandlers::add,
        NoteAdd,
        "n2",
        json!({ "body": "Eggs" })
    );
    let person = |note: &str, body: &str| (note.to_owned(), "Person".to_owned(), body.to_owned());
    assert_eq!(
        notes(&home).await,
        [person("2", "Eggs"), person("1", "Milk")]
    );
    let gone = op!(
        &home,
        NoteHandlers::remove,
        NoteRemove,
        "r1",
        json!({ "note": "1" })
    );
    assert!(matches!(gone, NoteRemoveAnswer::Removed {}));
    let gone = op!(
        &home,
        NoteHandlers::remove,
        NoteRemove,
        "r2",
        json!({ "note": "1" })
    );
    assert!(matches!(gone, NoteRemoveAnswer::Absent {}));
    assert_eq!(notes(&home).await, [person("2", "Eggs")]);
    // And nobody else reads any of them.
    let theirs = admitted::<NoteList>(&home, people().seated[1], "n", &json!({})).await;
    let NoteListAnswer::Notes { notes, .. } =
        NoteHandlers::list(&*home.aqua, theirs).await.unwrap();
    assert!(notes.is_empty());
}

/// The scopes the turn `id` of `me` has drawn on, while it goes on.
pub(super) async fn read_by(home: &Home, id: TurnId) -> Option<ScopeSet> {
    use arca::Tx as _;
    let read = home.sanctum.store().read(move |tx| {
        let rows = tx.read_athanor(&arca::testkit::athanor(tx, athanor_of(me())));
        Fences.read_scopes(&rows, id, prima::Generation::FIRST)
    });
    read.await.unwrap()
}

#[tokio::test]
async fn a_tool_of_another_part_of_the_home_is_called_through_the_gate_and_what_it_read_is_read() {
    // Whatever answers for a name is the roster's to say: Aqua names none of
    // it. So is what remembers, which a turn asks as it asks anything.
    let lent = ScopeId::Athanor(athanor_of(people().seated[1]));
    let script = Scripted::default()
        .then(ended(&calls("note-list", "{}")))
        .then(Ok(RunState::Running));
    let home = home(script);
    home.tool_says(
        &json!({ "notes": { "notes": [] } }),
        ScopeSet::from_iter([lent]),
    );
    let thread = home.say("k1", "What do I know?").await;
    let id = turn(&home, thread).await;
    let mut carried = home.carried().unwrap();
    assert_eq!(super::turns::until_it_waits(&mut carried).await, None);
    assert_eq!(home.tools_asked(), ["note.list"]);
    // What its call read, the turn has read: whatever it writes next is
    // written from that too.
    let own = ScopeId::Athanor(athanor_of(me()));
    assert_eq!(
        read_by(&home, id).await,
        Some(ScopeSet::from_iter([own, lent]))
    );
    // Nobody else is told what a turn of theirs drew on, at any fence.
    assert_eq!(read_by(&home, TurnId::mint(1, [9; 10])).await, None);
    // It may act in its own thread, and was asked beside no other.
    let place = async |fence| home.place(athanor_of(me()), id, fence).await;
    assert_eq!(place(1).await, Some(sanctum::Place::new(thread, None)));
    assert_eq!(place(2).await, None);
    home.stop(me(), thread).await.unwrap();
    assert_eq!(read_by(&home, id).await, None);
    assert_eq!(place(1).await, None);
}

#[tokio::test]
async fn a_call_the_brain_was_not_offered_or_that_does_not_read_is_refused_and_told() {
    let bad = json!([
        { "tool-call": { "id": "c1", "name": "thread-stop", "arguments": "{}" } },
        { "tool-call": { "id": "c2", "name": "note-add", "arguments": "{" } },
        { "tool-call": { "id": "c3", "name": "say_aloud", "arguments": "{\"body\":\"Hi\"}" } },
    ]);
    let model = json!({ "ok": {
        "model": "m", "content": bad, "stop-reason": "end-turn",
        "usage": { "input-tokens": 1, "output-tokens": 1, "cache-read-tokens": 0, "cache-write-tokens": 0 },
    }});
    let script = Scripted::default()
        .then(ended(&model))
        .then(ended(&says("Sorry.")));
    let home = home(script);
    let thread = home.say("k1", "Hi").await;
    home.carry().await;
    // None of them reached anything, and the brain was told each.
    assert!(home.tools_asked().is_empty());
    let told = prima::json::write(&home.runs.started()[1].input);
    for call in ["c1", "c2", "c3"] {
        let result = format!(r#""tool-call-id":"{call}""#);
        assert!(told.contains(&result), "{call}: {told}");
    }
    assert_eq!(told.matches(r#""is-error":true"#).count(), 3, "{told}");
    assert_eq!(home.read(me(), thread).await.last().unwrap().1, "Answered");
}

#[tokio::test]
async fn what_is_attached_is_kept_with_its_message_and_told_of() {
    let home = home(Scripted::default().then(Ok(RunState::Running)));
    let file = json!({ "name": "a.txt", "media_type": "text/plain", "base64": "aGVsbG8=" });
    let said = json!({ "body": "See this", "attachments": [file] });
    let sent = home.send(&person(me()), "k1", said.clone()).await.unwrap();
    let MessageSendAnswer::Sent {
        thread, message, ..
    } = sent;
    // The same call again attaches nothing more.
    let MessageSendAnswer::Sent { message: again, .. } =
        home.send(&person(me()), "k1", said).await.unwrap();
    assert_eq!(again, message);
    let mut events = home.events(&person(me()), thread, None).await.unwrap();
    let first = events.next().await.unwrap().data;
    let aqua::ops::thread::ThreadEvent::Message(posted) = first else {
        panic!("a message")
    };
    let attached = posted.attachments.unwrap();
    assert_eq!(attached.len(), 1);
    assert_eq!(
        (
            attached[0].name.as_str(),
            attached[0].media_type.as_str(),
            attached[0].size
        ),
        ("a.txt", "text/plain", 5)
    );
    // What does not read is not taken, and nothing is said.
    let bad = json!({ "name": "b", "media_type": "text/plain", "base64": "***" });
    let said = json!({ "body": "And this", "attachments": [bad] });
    let refused = home.send(&person(me()), "k2", said).await.unwrap_err();
    assert_eq!(refused.class(), Class::InvalidArgument);
}

#[tokio::test]
async fn a_message_needs_words_or_an_attachment() {
    let home = home(Scripted::default().then(ended(&says("I got it."))));
    let caller = person(me());
    for (key, args) in [
        ("empty", json!({ "body": "" })),
        ("blank", json!({ "body": " \n\t", "attachments": [] })),
        ("invisible", json!({ "body": "\u{feff}\u{85}\u{200b}" })),
    ] {
        let why = home.send(&caller, key, args).await.unwrap_err();
        assert_eq!(why.refusal().reason.as_str(), "message_empty");
        assert_eq!(why.stage(), prima::Stage::Shaped);
    }
    assert!(home.begun().is_none());

    let png = include_bytes!("../../../../tests/fixtures/canvas_assets/orange.png");
    let attachment = json!({ "name": "orange.png", "media_type": "image/png", "base64": prima::b64::encode(png) });
    let invisible = "\u{feff}\u{85}";
    let args = json!({ "body": invisible, "attachments": [attachment] });
    let MessageSendAnswer::Sent {
        thread, message, ..
    } = home.send(&caller, "picture", args).await.unwrap();
    let mut events = home.events(&caller, thread, None).await.unwrap();
    let aqua::ops::thread::ThreadEvent::Message(posted) = events.next().await.unwrap().data else {
        panic!("a message")
    };
    assert_eq!(posted.body, invisible);
    assert_eq!(posted.attachments.unwrap()[0].name, "orange.png");
    assert_eq!(
        pieces(&home, &caller, (thread, message, 0)).await[0]
            .0
            .as_slice(),
        png.as_slice()
    );

    home.carry().await;
    let asked = home.asked_for(prima::model::CHAT);
    assert_eq!(
        asked[0]["request"]["messages"][0]["content"][0]["text"],
        "Attached file: \"orange.png\"."
    );
}

/// As many bytes as one attached file has at most.
const LARGEST: usize = 458_752 / 4 * 3;
/// The most of them one answer has.
const PIECE: usize = 32 * 1024;

/// A file of `size` bytes that are no text, as it is attached.
pub(crate) fn attached(name: &str, size: usize) -> (Vec<u8>, Value) {
    let bytes: Vec<u8> = (0..size).map(|at| (at % 251) as u8 | 0x80).collect();
    let base64 = prima::b64::encode(&bytes);
    let file = json!({ "name": name, "media_type": "image/png", "base64": base64 });
    (bytes, file)
}

/// `who` says something in `thread`, or in their Daily one, with `files`.
async fn attaches(
    home: &Home,
    who: &Caller,
    thread: Option<ThreadRef>,
    files: &[&Value],
) -> (ThreadRef, MessageId) {
    let mut said = json!({ "body": "See this", "attachments": files });
    if let Some(thread) = thread {
        said["thread"] = json!(thread);
    }
    let key = format!("attaches-{}", files.len());
    let MessageSendAnswer::Sent {
        thread, message, ..
    } = home.send(who, &key, said).await.unwrap();
    (thread, message)
}

pub(crate) type Piece = (Vec<u8>, Option<u64>, (String, String, u64));

/// The piece from `from` of the file at `index` of a message, as `who` is
/// answered it: its bytes, where the next begins, and what the file is.
pub(crate) async fn piece(
    home: &Home,
    who: &Caller,
    (thread, message, index): (ThreadRef, MessageId, u64),
    from: Option<u64>,
) -> Result<Piece, Refusal> {
    let mut args = json!({ "thread": thread, "message": message, "index": index });
    if let Some(from) = from {
        args["from"] = json!(from);
    }
    let call = RawCall::new(serde_json::value::to_raw_value(&args).unwrap().into());
    let call = home.sanctum.gate().admit::<MessageAttachment>(who, call);
    let call = call.await.map_err(|why| why.refusal().clone())?;
    let MessageAttachmentAnswer::Piece {
        base64,
        media_type,
        name,
        next,
        size,
    } = home.aqua.attachment(call).await?;
    let bytes = prima::b64::decode(&base64).unwrap();
    Ok((bytes, next, (name, media_type, size)))
}

/// Every piece of it, one after the other.
async fn pieces(home: &Home, who: &Caller, of: (ThreadRef, MessageId, u64)) -> Vec<Piece> {
    let mut read: Vec<Piece> = Vec::new();
    loop {
        let from = read.last().map(|(_, next, _)| next.unwrap());
        let next = piece(home, who, of, from).await.unwrap();
        let goes_on = next.1.is_some();
        read.push(next);
        if !goes_on {
            return read;
        }
    }
}

#[tokio::test]
async fn an_attached_file_is_read_a_piece_at_a_time_and_is_what_was_sent() {
    let home = home(Scripted::default().then(Ok(RunState::Running)));
    let me = person(me());
    let (large, first) = attached("photo.png", LARGEST);
    let (whole, second) = attached("dot.png", PIECE);
    let (thread, message) = attaches(&home, &me, None, &[&first, &second]).await;

    let read = pieces(&home, &me, (thread, message, 0)).await;
    let sizes: Vec<_> = read.iter().map(|(bytes, ..)| bytes.len()).collect();
    assert_eq!(sizes, [[PIECE; 10].as_slice(), &[PIECE / 2]].concat());
    for (at, (_, next, about)) in (1..).zip(&read) {
        assert_eq!(*next, (at < 11).then_some(at * PIECE as u64));
        let (name, media_type, size) = about;
        assert_eq!((&**name, &**media_type), ("photo.png", "image/png"));
        assert_eq!(*size, LARGEST as u64);
    }
    let read: Vec<u8> = read.into_iter().flat_map(|(bytes, ..)| bytes).collect();
    assert!(read == large);

    // The other is one piece to its very end, and nothing comes after it.
    let read = pieces(&home, &me, (thread, message, 1)).await;
    assert_eq!(read.len(), 1);
    assert!(read[0].0 == whole && read[0].2.0 == "dot.png");

    // A piece begins at the first byte, at the last, and at none past it.
    let from = async |from| piece(&home, &me, (thread, message, 0), Some(from)).await;
    assert!(from(0).await.unwrap().0 == large[..PIECE]);
    let last = LARGEST as u64 - 1;
    let (bytes, next, _) = from(last).await.unwrap();
    assert_eq!((bytes.as_slice(), next), (&large[LARGEST - 1..], None));
    for past in [last + 1, last + 2, 9_007_199_254_740_991] {
        let why = from(past).await.unwrap_err();
        assert_eq!(why.class, Class::InvalidArgument, "{past}");
        assert_eq!(why.reason.as_str(), "piece_invalid");
    }
}

/// Whichever of the thread, the message and the place is wrong, nobody is
/// told which.
#[tokio::test]
async fn a_file_is_found_by_its_own_thread_message_and_place_and_by_nothing_else() {
    let home = home(Scripted::default().then(Ok(RunState::Running)));
    let [me, other, _] = people().seated.map(person);
    let shared = ThreadRef::Shared(people().thread);
    let pair = ThreadRef::Shared(people().pair);
    let (_, file) = attached("a.png", 5);
    let (own, mine) = attaches(&home, &me, None, &[&file]).await;
    let (_, ours) = attaches(&home, &me, Some(shared), &[&file, &file]).await;
    let made = json!({ "title": "Taxes" });
    let ThreadCreateAnswer::Created { thread } =
        op!(&home, ThreadHandlers::create, ThreadCreate, "t1", made);
    let taxes = ThreadRef::Own(thread);

    // What is said in a shared thread is read by whoever sits there.
    for who in [&me, &other] {
        let read = piece(&home, who, (shared, ours, 1), None).await;
        assert_eq!(read.unwrap().0.len(), 5);
    }
    assert!(piece(&home, &me, (own, mine, 0), None).await.is_ok());

    let never = ThreadRef::Own(ThreadId::mint(9, [9; 10]));
    let nobodys = MessageId::mint(9, [9; 10]);
    let missing = [
        ("a place with nothing at it", &me, (own, mine, 1)),
        ("a message of another thread", &me, (taxes, mine, 0)),
        ("a message of a shared one", &me, (own, ours, 0)),
        (
            "a message of one's own in a shared one",
            &me,
            (shared, mine, 0),
        ),
        ("a message of another shared one", &me, (pair, ours, 0)),
        ("a message that never was", &me, (own, nobodys, 0)),
        ("a thread that never was", &me, (never, mine, 0)),
        ("somebody else's thread", &other, (own, mine, 0)),
    ];
    for (wrong, who, of) in missing {
        // Nor is it said by where a piece would begin.
        for from in [None, Some(1_000)] {
            let why = piece(&home, who, of, from).await.unwrap_err();
            assert_eq!(why.class, Class::NotFound, "{wrong}");
            assert_eq!(why.reason.as_str(), "attachment_not_found", "{wrong}");
        }
    }
    // A shared thread one does not sit in is there for them no more than one
    // that never was.
    let outside = person(people().administrator);
    let elsewhere = ThreadRef::Shared(SharedThreadId::mint(9, [9; 10]));
    let theirs = piece(&home, &outside, (shared, ours, 0), None).await;
    let theirs = theirs.unwrap_err();
    assert_eq!(theirs.class, Class::NotFound);
    let nowhere = piece(&home, &outside, (elsewhere, ours, 0), None).await;
    assert_eq!(nowhere.unwrap_err(), theirs);
}

/// Their seat is asked for by what reads the file, and not only as their
/// call comes in.
#[tokio::test]
async fn whoever_left_a_shared_thread_reads_no_file_of_it() {
    let (home, _teller) = live(Scripted::default());
    let (ann, _) = signs_in(&home, &alice()).await;
    testing::let_in(&home.sanctum, &bob()).await;
    let (bob, _) = signs_in(&home, &bob()).await;
    let thread = SharedThreadId::mint(1, testing::numbered(7));
    let seated = [ann.person().unwrap(), bob.person().unwrap()];
    testing::sits(&home.sanctum, thread, &seated).await;
    let (_, file) = attached("a.png", 5);
    let thread = ThreadRef::Shared(thread);
    let of = attaches(&home, &ann, Some(thread), &[&file]).await;
    let of = (of.0, of.1, 0);
    assert!(piece(&home, &bob, of, None).await.is_ok());

    let args = json!({ "thread": of.0, "message": of.1, "index": 0 });
    let call = RawCall::new(serde_json::value::to_raw_value(&args).unwrap().into());
    let gate = home.sanctum.gate();
    let call = gate.admit::<MessageAttachment>(&bob, call).await.unwrap();
    testing::unseated(&home.sanctum, bob.person().unwrap()).await;
    let why = home.aqua.attachment(call).await.map(drop).unwrap_err();
    assert_eq!(why.class, Class::NotFound);
    let why = piece(&home, &bob, of, None).await.unwrap_err();
    assert_eq!(why.class, Class::NotFound);
    // Whoever still sits there reads on.
    assert!(piece(&home, &ann, of, None).await.is_ok());
}

/// Writes a record of `kind` in `me`'s athanor, as its owner would.
pub(super) async fn owes(home: &Home, kind: arca::RecordKind, source: String, payload: Value) {
    let owed = home.sanctum.store().write(Lane::Normal, move |tx| {
        let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me())));
        rows.emit(OutboxRecord {
            kind,
            source_id: source,
            source_revision: Revision(1),
            payload,
        })?;
        Ok::<_, Refusal>(())
    });
    owed.await.unwrap();
}

/// Hands `consumer` every record it is owed.
pub(super) async fn hears(home: &Home, consumer: &str) {
    for _ in 0..64 {
        match delivers(&home.aqua, consumer).await.unwrap() {
            Delivery::Idle => return,
            Delivery::Passed(_) | Delivery::More(_) => {}
            other => panic!("{consumer}: {other:?}"),
        }
    }
    panic!("{consumer} is never through");
}

pub(super) fn asked_on(card: CardId) -> Value {
    json!({ "asked": { "card": card } })
}

#[tokio::test]
async fn a_turn_waits_at_a_card_and_makes_its_call_again_once_its_person_said_yes() {
    let card = CardId::mint(1, [5; 10]);
    let script = Scripted::default()
        .then(ended(&calls("note-add", r#"{"body":"Milk"}"#)))
        .then(ended(&says("Kept.")));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    // Its person is asked first, and nothing is done.
    home.tool_says(&asked_on(card), ScopeSet::new());
    let thread = home.say("k1", "Keep a note").await;
    home.carry().await;
    assert_eq!(home.read(me(), thread).await.last().unwrap().1, "Waiting");
    assert_eq!(home.tools_asked().len(), 1);

    home.tool_says(&json!({ "added": { "note": "1" } }), ScopeSet::new());
    testing::settle(&home.sanctum, me(), card, true).await;
    hears(&home, "aqua.card").await;
    home.carry().await;
    // The same call again, under another key, and then its answer.
    assert_eq!(home.tools_asked(), ["note.add", "note.add"]);
    let read = home.read(me(), thread).await;
    assert_eq!(read[1..], lines([(5, "aqua: Kept."), (6, "Answered")]));
    let told = prima::json::write(&home.runs.started()[1].input);
    assert!(told.contains(r#"{\"added\":{\"note\":\"1\"}}"#), "{told}");
}

#[tokio::test]
async fn a_no_to_a_card_is_told_to_the_brain_and_nothing_is_done() {
    let card = CardId::mint(1, [5; 10]);
    let script = Scripted::default()
        .then(ended(&calls("note-add", r#"{"body":"Milk"}"#)))
        .then(ended(&says("Then not.")));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    home.tool_says(&asked_on(card), ScopeSet::new());
    let thread = home.say("k1", "Keep a note").await;
    home.carry().await;
    testing::settle(&home.sanctum, me(), card, false).await;
    hears(&home, "aqua.card").await;
    home.carry().await;
    assert_eq!(home.tools_asked().len(), 1);
    let told = prima::json::write(&home.runs.started()[1].input);
    assert!(told.contains("Your person said no to this."), "{told}");
    assert_eq!(home.read(me(), thread).await.last().unwrap().1, "Answered");
    // A card of a turn that ended says nothing to anyone.
    testing::settle(&home.sanctum, me(), CardId::mint(1, [6; 10]), true).await;
    hears(&home, "aqua.card").await;
    assert!(home.begun().is_none());
}

/// A card nobody answered in time is told to the brain as that, and never as a
/// no: it says what is left undone. That may be known before the call that
/// raised the card has said that it waits there.
#[tokio::test]
async fn a_card_that_ran_out_is_told_to_the_brain_as_nobodys_answer() {
    for is_early in [false, true] {
        let card = CardId::mint(1, [5; 10]);
        let script = Scripted::default()
            .then(ended(&calls("note-add", r#"{"body":"Milk"}"#)))
            .then(ended(&says("Nobody answered, so the note is not kept.")));
        let home = home(script);
        testing::resident(&home.sanctum, me()).await;
        let (sanctum, aqua) = (home.sanctum.clone(), home.aqua.clone());
        let ends: Meanwhile = Box::new(move || {
            Box::pin(async move {
                testing::runs_out(&sanctum, me(), card).await;
                let heard = aqua::testkit::delivers(&aqua, "aqua.card").await;
                assert!(matches!(heard, Ok(Delivery::Passed(_))), "{heard:?}");
            })
        });
        home.tool_says(&asked_on(card), ScopeSet::new());
        let mut ends = Some(ends);
        if let Some(ends) = ends.take_if(|_| is_early) {
            home.before_the_answer(ends);
        }
        let thread = home.say("k1", "Keep a note").await;
        home.carry().await;
        if let Some(ends) = ends {
            assert_eq!(home.read(me(), thread).await.last().unwrap().1, "Waiting");
            ends().await;
            home.carry().await;
        }
        assert_eq!(home.tools_asked().len(), 1);
        let told = prima::json::write(&home.runs.started()[1].input);
        assert!(
            told.contains("Your person did not answer the card"),
            "{told}"
        );
        assert!(!told.contains("said no to this"), "{told}");
        assert_eq!(home.read(me(), thread).await.last().unwrap().1, "Answered");
    }
}

#[tokio::test]
async fn a_turn_the_home_was_closed_on_is_taken_over_and_goes_on_under_the_same_keys() {
    let script = Scripted::default()
        .then(ended(&calls("note-list", "{}")))
        .then(ended(&says("Nothing yet.")));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    let thread = home.say("k1", "What do I know?").await;
    let id = turn(&home, thread).await;
    // Whoever carried it is gone before it did anything.
    drop(home.begun().unwrap());
    assert_eq!(home.fence(me(), id).await, Some(1));
    recovers(&home.aqua).await;
    // It is another's now, and the one it was taken from carries nothing.
    assert_eq!(home.fence(me(), id).await, Some(2));
    home.tool_says(&json!({ "notes": { "notes": [] } }), ScopeSet::new());
    home.carry().await;
    let read = home.read(me(), thread).await;
    assert_eq!(
        read[1..],
        lines([(3, "aqua: Nothing yet."), (4, "Answered")])
    );
    // Each run was asked for once, under the key of its step.
    let written = home.decisions.written();
    let keys: Vec<_> = written
        .iter()
        .filter(|it| it.named == "run.start")
        .map(|it| {
            it.idem
                .as_deref()
                .unwrap()
                .rsplit_once(':')
                .unwrap()
                .1
                .to_owned()
        })
        .collect();
    assert_eq!(keys, ["1", "3"]);
    // One that is carried, and one that ended, is nobody's to take over.
    recovers(&home.aqua).await;
    assert!(home.begun().is_none());
}

#[tokio::test]
async fn a_turn_whose_standing_ended_is_stopped_and_what_was_said_meanwhile_is_not_lost() {
    let chat = StandingId::mint(1, [1; 10]);
    let home = home(Scripted::default().then(Ok(RunState::Running)));
    testing::resident(&home.sanctum, me()).await;
    let by_chat = testing::channel(chat, me());
    let sent = home
        .send(&by_chat, "k1", json!({ "body": "Hi" }))
        .await
        .unwrap();
    let MessageSendAnswer::Sent {
        thread: ThreadRef::Own(thread),
        ..
    } = sent
    else {
        panic!("their own")
    };
    let id = turn(&home, thread).await;
    // Another standing's end is nothing to it.
    let changed = |standing| StandingChanged {
        person: me(),
        standing: Some(standing),
        change: StandingChange::Suspended,
    };
    let other = StandingId::mint(1, [2; 10]);
    let record = |of: StandingId| {
        (
            sanctum::STANDING_CHANGED,
            of.to_string(),
            json!(changed(of)),
        )
    };
    let (kind, source, payload) = record(other);
    owes(&home, kind, source, payload).await;
    hears(&home, "aqua.standing").await;
    assert_eq!(home.fence(me(), id).await, Some(1));
    let (kind, source, payload) = record(chat);
    owes(&home, kind, source, payload).await;
    hears(&home, "aqua.standing").await;
    assert_eq!(home.fence(me(), id).await, None);
    assert_eq!(home.read(me(), thread).await.last().unwrap().1, "Stopped");
}

/// Aqua hears late that a chat was paused, and it was given back by then: a
/// turn that began by it since goes on.
#[tokio::test]
async fn a_loss_that_is_heard_of_late_stops_no_turn_that_began_since() {
    let chat = StandingId::mint(1, [1; 10]);
    let home = home(Scripted::default().then(Ok(RunState::Running)));
    testing::resident(&home.sanctum, me()).await;
    let pauses = async |nth: u64| {
        let changed = StandingChanged {
            person: me(),
            standing: Some(chat),
            change: StandingChange::Suspended,
        };
        let source = format!("{chat}/{nth}");
        owes(&home, sanctum::STANDING_CHANGED, source, json!(changed)).await;
    };
    pauses(1).await;
    let by_chat = testing::channel(chat, me());
    let sent = home.send(&by_chat, "k1", json!({ "body": "Hi" })).await;
    let MessageSendAnswer::Sent {
        thread: ThreadRef::Own(thread),
        ..
    } = sent.unwrap()
    else {
        panic!("their own")
    };
    let id = turn(&home, thread).await;
    hears(&home, "aqua.standing").await;
    assert_eq!(home.fence(me(), id).await, Some(1));
    pauses(2).await;
    hears(&home, "aqua.standing").await;
    assert_eq!(home.fence(me(), id).await, None);
}

#[tokio::test]
async fn everything_of_an_athanor_that_is_erased_is_deleted_and_nothing_of_another() {
    let script = Scripted::default()
        .then(ended(&says("Hello.")))
        .then(ended(&says("Hello.")));
    let home = home(script);
    let other = people().seated[1];
    testing::resident(&home.sanctum, me()).await;
    testing::resident(&home.sanctum, other).await;
    let file = json!({ "name": "a.txt", "media_type": "text/plain", "base64": "aGVsbG8=" });
    let said = json!({ "body": "Hi", "attachments": [file] });
    home.send(&person(me()), "k1", said).await.unwrap();
    home.carry().await;
    op!(
        &home,
        NoteHandlers::add,
        NoteAdd,
        "n1",
        json!({ "body": "Milk" })
    );
    let ada = json!({ "name": "ada", "title": "Ada", "seen": 0, "brain": { "model": { "reagent": "r:local.openrouter", "model": "m-1" } } });
    op!(&home, CrewHandlers::set, CrewSet, "s1", ada);
    // A turn of theirs goes on as they are erased.
    let thread = home.say("k2", "And?").await;
    drop(home.begun());
    let theirs = home
        .send(&person(other), "k1", json!({ "body": "Hi" }))
        .await;
    let MessageSendAnswer::Sent {
        thread: ThreadRef::Own(kept),
        ..
    } = theirs.unwrap()
    else {
        panic!("their own")
    };
    home.carry().await;

    assert_eq!(home.read(me(), thread).await.len(), 5);
    let first = home.sanctum.store().write(Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(me()));
        let id = aqua::testkit::daily_message(tx, &grant)?;
        Ok::<_, Refusal>((id, Capture::message(tx, &grant, id)?.is_some()))
    });
    let (message, there) = first.await.unwrap();
    assert!(there);

    testing::purging(&home.sanctum, me()).await;
    hears(&home, "aqua.purge").await;
    // Nothing is left of what was said, kept or made, or of who answers.
    let gone = home.sanctum.store().write(Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(me()));
        Ok::<_, Refusal>(Capture::message(tx, &grant, message)?.is_none())
    });
    assert!(gone.await.unwrap());
    assert!(notes(&home).await.is_empty());
    assert!(threads(&home, json!({})).await.is_empty());
    let (aqua, members) = crew(&home).await;
    assert_eq!((aqua.is, members), (None, Vec::new()));
    // Nothing of them goes on, so nothing of them is taken over.
    recovers(&home.aqua).await;
    assert!(home.begun().is_none());
    // The other's is as it was.
    assert_eq!(home.read(other, kept).await.len(), 3);
}

/// A workspace thread of `me`'s.
pub(super) async fn workspace(home: &Home) -> prima::ThreadId {
    let made = json!({ "title": "Mornings" });
    let ThreadCreateAnswer::Created { thread } =
        op!(home, ThreadHandlers::create, ThreadCreate, "w1", made);
    thread
}

/// A card about a note names the thread it goes to by what its person calls it.
#[tokio::test]
async fn a_thread_is_called_what_its_person_knows_it_by() {
    use opus::ports::Called;
    let home = home(Scripted::default());
    let called = async |thread: prima::ThreadId| {
        let read = home.sanctum.store().read(move |tx| {
            let grant = arca::testkit::athanor(tx, athanor_of(me()));
            opus::ports::RunReaders::called(&aqua::ports::Readers, &tx.athanor(&grant), thread)
        });
        read.await.unwrap()
    };
    let Some(Called::Daily(daily)) = called(home.say("k1", "Hi").await).await else {
        panic!("it is a day's")
    };
    let day = daily.strip_prefix("Daily, ").expect("it says its day");
    assert_eq!(day.split('-').map(str::len).collect::<Vec<_>>(), [4, 2, 2]);
    let titled = async |thread| match called(thread).await {
        Some(Called::Titled(title)) => Some(title),
        Some(Called::Daily(_)) | None => None,
    };
    let mornings = titled(workspace(&home).await).await;
    assert_eq!(mornings.as_deref(), Some("Mornings"));
    let with_ada = titled(super::unreadable::with_ada(&home).await).await;
    assert_eq!(with_ada.as_deref(), Some("Sums, with ada"));
    assert!(called(prima::ThreadId::mint(1, [9; 10])).await.is_none());
}

/// A schedule of `me`'s that says `note` in `thread` when it fires.
pub(super) async fn schedule(home: &Home, thread: prima::ThreadId, note: &str) -> StandingId {
    schedules(home, json!({ "thread": thread, "note": note })).await
}

/// One that says `says`.
pub(super) async fn schedules(home: &Home, says: Value) -> StandingId {
    use opus::ops::{ScheduleHandlers, ScheduleSet, ScheduleSetAnswer};
    let set = json!({
        "title": "Say it", "when": { "at": 4_102_444_800_000_u64 }, "starts": { "thread": &says },
    });
    let place = says["thread"].as_str().unwrap_or("today");
    let key = format!("sch-{place}");
    let call = admitted::<ScheduleSet>(home, me(), &key, &set).await;
    let ScheduleSetAnswer::Set { schedule, .. } = home.opus.set(call).await.unwrap() else {
        panic!("it is set")
    };
    schedule
}

/// The schedule fires, and nobody hears of it yet.
pub(super) async fn fires_unheard(home: &Home, schedule: StandingId, nth: u64) {
    let sanctum = home.sanctum.clone();
    let fired = home.sanctum.store().write(Lane::Normal, move |tx| {
        opus::testkit::fires(&sanctum, tx, schedule, nth)
    });
    fired.await.unwrap();
}

/// The schedule fires, and whoever hears of it is told.
pub(super) async fn fires(home: &Home, schedule: StandingId, nth: u64) {
    fires_unheard(home, schedule, nth).await;
    hears(home, "aqua.wake").await;
}

/// What a schedule says as it fires is of its right to: paused and given back
/// before anybody hears of that, it begins nothing, whichever is heard first.
#[tokio::test]
async fn a_note_of_before_a_pause_is_not_said_after_it() {
    for first in ["aqua.standing", "aqua.wake"] {
        let home = home(Scripted::default());
        testing::resident(&home.sanctum, me()).await;
        let thread = workspace(&home).await;
        let schedule = schedule(&home, thread, "Good morning").await;
        fires_unheard(&home, schedule, 1).await;
        let sanctum = home.sanctum.clone();
        let turned = home.sanctum.store().write(Lane::Control, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor_of(me()));
            sanctum.standings().suspend(tx, &grant, schedule)?;
            sanctum.standings().reenable(tx, &grant, schedule, None)
        });
        turned.await.unwrap();
        for consumer in [first, "aqua.wake", "aqua.standing"] {
            hears(&home, consumer).await;
        }
        assert!(home.begun().is_none());
        assert!(home.read(me(), thread).await.is_empty());
    }
}

/// What a schedule said as it fired is what it was set to say then, and is
/// said where that was to go, though its person sets it otherwise before
/// anybody hears.
#[tokio::test]
async fn a_note_is_said_as_it_was_when_its_schedule_fired() {
    use opus::ops::{ScheduleHandlers, ScheduleSet, ScheduleSetAnswer};
    let home = home(Scripted::default().then(Ok(RunState::Running)));
    testing::resident(&home.sanctum, me()).await;
    let thread = workspace(&home).await;
    let schedule = schedule(&home, thread, "Good morning").await;
    fires_unheard(&home, schedule, 1).await;
    let other = json!({ "title": "Evenings" });
    let ThreadCreateAnswer::Created { thread: other } =
        op!(&home, ThreadHandlers::create, ThreadCreate, "w2", other);
    let set = json!({
        "schedule": schedule, "seen": 1, "seen_paused": false, "title": "Say it", "when": { "at": 4_102_444_800_000_u64 },
        "starts": { "thread": { "thread": other, "note": "Good evening" } },
    });
    let call = admitted::<ScheduleSet>(&home, me(), "sch2", &set).await;
    let set = home.opus.set(call).await.unwrap();
    assert!(matches!(set, ScheduleSetAnswer::Set { .. }));

    hears(&home, "aqua.wake").await;
    assert_eq!(home.read(me(), thread).await[0].1, "home: Good morning");
    assert!(home.read(me(), other).await.is_empty());
}

#[tokio::test]
async fn what_a_schedule_says_when_it_fires_is_said_in_its_thread_and_answered() {
    let script = Scripted::default().then(ended(&says("Good morning to you.")));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    let thread = workspace(&home).await;
    let schedule = schedule(&home, thread, "Good morning").await;
    fires(&home, schedule, 1).await;
    home.carry().await;
    let read = home.read(me(), thread).await;
    let said = [
        (1, "home: Good morning"),
        (3, "aqua: Good morning to you."),
        (4, "Answered"),
    ];
    assert_eq!(read, lines(said));
    // Once it is suspended, what it fires begins nothing.
    fires_unheard(&home, schedule, 2).await;
    home.rights.end_standing(schedule);
    hears(&home, "aqua.wake").await;
    assert!(home.begun().is_none());
    assert_eq!(home.read(me(), thread).await.len(), 3);
}

#[tokio::test]
async fn a_turn_nobody_watches_ends_at_a_card_and_goes_on_once_its_person_said_yes() {
    let card = CardId::mint(1, [5; 10]);
    let script = Scripted::default()
        .then(ended(&calls("note-add", r#"{"body":"Watered"}"#)))
        .then(ended(&says("Noted.")));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    let thread = workspace(&home).await;
    let schedule = schedule(&home, thread, "Water the plants").await;
    home.tool_says(&asked_on(card), ScopeSet::new());
    fires(&home, schedule, 1).await;
    let id = turn(&home, thread).await;
    home.carry().await;
    // Nobody is there to ask: it ends, and the card waits for its person.
    assert_eq!(home.read(me(), thread).await.last().unwrap().1, "Paused");
    assert_eq!(home.fence(me(), id).await, None);
    assert!(home.begun().is_none());

    // Its schedule is paused and given back while it waits there, and nobody
    // hears of that until the turn goes on again.
    let paused = StandingChanged {
        person: me(),
        standing: Some(schedule),
        change: StandingChange::Suspended,
    };
    let source = schedule.to_string();
    owes(&home, sanctum::STANDING_CHANGED, source, json!(paused)).await;

    home.tool_says(&json!({ "added": { "note": "1" } }), ScopeSet::new());
    testing::settle(&home.sanctum, me(), card, true).await;
    hears(&home, "aqua.card").await;
    hears(&home, "aqua.standing").await;
    // The same turn goes on from what was said, carried by another.
    assert_eq!(home.fence(me(), id).await, Some(2));
    home.carry().await;
    assert_eq!(home.tools_asked(), ["note.add", "note.add"]);
    let read = home.read(me(), thread).await;
    let said: Vec<_> = read.iter().map(|(_, said)| said.as_str()).collect();
    assert_eq!(said, ["home: Water the plants", "aqua: Noted.", "Answered"]);
    assert_eq!(turn(&home, thread).await, id);
}

#[tokio::test]
async fn a_run_that_ended_while_nobody_carried_its_turn_has_the_turn_carried_on() {
    let script = Scripted::default()
        .then(ended(&super::turns::reads_a_page()))
        .then(Ok(RunState::Running))
        .then(ended(&says("It says hello.")));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    let thread = home.say("k1", "What does example.com say?").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(super::turns::until_it_waits(&mut carried).await, None);
    // Whoever waited for the page is gone before it came.
    drop(carried);
    let run = home.runs.started()[1].run;
    let page = json!({ "ok": { "title": "Example", "content": "Hello" } });
    home.runs.ends(
        run,
        opus::RunEnd::Completed(prima::json::read(page.to_string().as_bytes()).unwrap()),
    );
    let ended = opus::RunEnded { run };
    owes(&home, opus::RUN_ENDS, run.to_string(), json!(ended)).await;
    hears(&home, "aqua.work").await;
    home.carry().await;
    let read = home.read(me(), thread).await;
    assert_eq!(
        read[1..],
        lines([(3, "aqua: It says hello."), (4, "Answered")])
    );
}

/// A home that was closed for longer than the Gate keeps a key knows the run
/// it had started by its own name: it waits for that one, and starts no other.
#[tokio::test]
async fn a_run_a_home_was_closed_on_is_waited_for_however_long_that_was_ago() {
    let script = Scripted::default()
        .then(ended(&super::turns::reads_a_page()))
        .then(Ok(RunState::Running))
        .then(ended(&says("It says hello.")));
    let clock = arca::testkit::clock();
    let parts = Parts {
        clock: clock.clone(),
        ..Parts::default()
    };
    let home = home_with(script, parts, None);
    testing::resident(&home.sanctum, me()).await;
    let thread = home.say("k1", "What does example.com say?").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(super::turns::until_it_waits(&mut carried).await, None);
    drop(carried);

    clock.advance_ms(sanctum::IDEMPOTENCY_RETENTION_MS);
    let run = home.runs.started()[1].run;
    let page = json!({ "ok": { "title": "Example", "content": "Hello" } });
    let page = prima::json::read(page.to_string().as_bytes()).unwrap();
    home.runs.ends(run, opus::RunEnd::Completed(page));
    aqua::testkit::recovers(&home.aqua).await;
    home.carry().await;
    let asked = home.runs.started();
    assert_eq!(asked.len(), 3);
    let told = prima::json::write(&asked[2].input);
    assert!(told.contains("Example"), "{told}");
    // Their session is over by then as well, and they read it in this one.
    clock.set_back_ms(sanctum::IDEMPOTENCY_RETENTION_MS);
    let read = home.read(me(), thread).await;
    assert_eq!(read.last().unwrap().1, "Answered");
}

/// Such a home was closed before it knew that the run was started. Within the
/// time the Gate keeps the call it is the same run. After, it may have been
/// done, and is not done again: not where that time ran out before the home
/// took the turn up, nor between that and the call, nor while the call was on
/// its way. Her brain is told that nobody knows, and so is she, whatever it
/// says of it.
#[tokio::test]
async fn a_call_is_not_made_again_once_nobody_knows_whether_it_was() {
    const KEPT: u64 = sanctum::IDEMPOTENCY_RETENTION_MS;
    const UNSURE: &str =
        "aqua: It isn't known whether “Run” was done. Check before you ask for it again.";
    #[derive(Debug, Clone, Copy, PartialEq)]
    enum Runs {
        BeforeItOpens,
        BeforeItAsks,
        OnItsWay,
        Not,
    }
    for out in [
        Runs::Not,
        Runs::BeforeItOpens,
        Runs::BeforeItAsks,
        Runs::OnItsWay,
    ] {
        let page = json!({ "ok": { "title": "Example", "content": "Hello" } });
        let script = Scripted::default()
            .then(ended(&super::turns::reads_a_page()))
            .then(ended(&page))
            .then(ended(&says("Done.")))
            .then(ended(&says("Done.")));
        let clock = arca::testkit::clock();
        let parts = Parts {
            clock: clock.clone(),
            ..Parts::default()
        };
        let home = home_with(script, parts, None);
        testing::resident(&home.sanctum, me()).await;
        let thread = home.say("k1", "Read the page").await;
        // Whoever carries the turn is gone before it hears of the run.
        let lost: super::turns::Meanwhile = Box::new(|| Box::pin(std::future::pending()));
        home.meanwhile([None, Some(lost)]);
        let mut carried = home.carried().unwrap();
        assert_eq!(super::turns::until_it_waits(&mut carried).await, None);
        drop(carried);

        let opens_at = KEPT - u64::from(out != Runs::BeforeItOpens);
        clock.advance_ms(opens_at);
        aqua::testkit::recovers(&home.aqua).await;
        match out {
            Runs::BeforeItAsks => clock.advance_ms(1),
            Runs::OnItsWay => {
                let clock = clock.clone();
                let runs_out: super::turns::Meanwhile =
                    Box::new(move || Box::pin(async move { clock.advance_ms(1) }));
                home.before([Some(runs_out)]);
            }
            Runs::BeforeItOpens | Runs::Not => {}
        }
        home.carry().await;
        let started = home.runs.started();
        let read = started.iter().filter(|run| run.function == "api#read");
        assert_eq!(read.count(), 1, "{out:?}");
        let told = prima::json::write(&started.last().unwrap().input);
        let is_unsure = out != Runs::Not;
        let unsure = told.contains("not known whether this happened");
        assert_eq!(unsure, is_unsure, "{out:?}: {told}");
        clock.set_back_ms(KEPT);
        let said = home.read(me(), thread).await.into_iter();
        let said: Vec<_> = said.map(|(_, said)| said).collect();
        let notice: &[&str] = if is_unsure { &[UNSURE] } else { &[] };
        let expected = [
            &["person: Read the page"],
            notice,
            &["aqua: Done.", "Answered"],
        ];
        assert_eq!(said, expected.concat(), "{out:?}");
    }
}

/// What keeps her Aqua from hearing what came of an offer that it made.
#[derive(Debug, Clone, Copy, PartialEq)]
enum Unheard {
    /// The home closes, and opens so much later.
    Closed(u64),
    /// The home closes, and its clock is put back before it opens.
    PutBack,
    /// The answer cannot be written down just then, and the same turn asks
    /// again.
    NotWritten,
    /// Nothing does.
    Nothing,
}

/// Her Aqua offers a file to somebody in a shared thread, does not hear what came
/// of it, and asks again. She may have left that thread by then, and the Gate
/// says no more than that there is none: what became of her own offer is not
/// known, and that is what she and her brain are told, whatever the clock says.
/// The first time a call is refused, nothing was done.
#[tokio::test(start_paused = true)]
async fn a_call_that_may_have_been_made_is_not_said_to_be_refused() {
    const KEPT: u64 = sanctum::IDEMPOTENCY_RETENTION_MS;
    const BACK: u64 = 120_000;
    for (unheard, leaves) in [
        (Unheard::Closed(KEPT), true),
        (Unheard::Closed(KEPT), false),
        (Unheard::Closed(1), true),
        (Unheard::Closed(0), true),
        (Unheard::PutBack, true),
        (Unheard::NotWritten, true),
        (Unheard::Nothing, true),
    ] {
        let on = format!("{unheard:?}, leaves: {leaves}");
        let there = people().thread;
        let offer = json!({
            "beside": true, "to": people().seated[1], "files": ["data/page.txt"],
        });
        let script = Scripted::default()
            .then(ended(&calls("file-offer", &offer.to_string())))
            .then(ended(&says("Done.")));
        let clock = arca::testkit::clock();
        let parts = Parts {
            clock: clock.clone(),
            ..Parts::default()
        };
        let home = home_with(script, parts, None);
        testing::resident(&home.sanctum, me()).await;
        let aside = json!({ "body": "Offer the page", "thread": there, "aside": true });
        let sent = home.send(&person(me()), "k1", aside).await.unwrap();
        let MessageSendAnswer::Sent {
            thread: ThreadRef::Own(thread),
            ..
        } = sent
        else {
            panic!("it is said to her own Aqua")
        };
        let (store, full) = (home.sanctum.store().clone(), clock.clone());
        match unheard {
            Unheard::Closed(_) | Unheard::PutBack => {
                home.before_the_answer(Box::new(|| Box::pin(std::future::pending())));
            }
            Unheard::NotWritten => home.before_the_answer(Box::new(move || {
                Box::pin(async move {
                    full.leave_free(0);
                    arca::testkit::look_at_disk(&store);
                })
            })),
            Unheard::Nothing => {}
        }
        let is_first = unheard == Unheard::Nothing;
        let mut carried = home.carried().unwrap();
        if !is_first {
            assert_eq!(
                super::turns::until_it_waits(&mut carried).await,
                None,
                "{on}"
            );
            assert_eq!(home.calls_made().len(), 1, "{on}");
        }
        if leaves {
            home.rights.unseat(me(), there);
        }
        match unheard {
            Unheard::Closed(_) | Unheard::PutBack => {
                drop(carried);
                match unheard {
                    Unheard::Closed(away) => clock.advance_ms(away),
                    _ => clock.set_back_ms(BACK),
                }
                aqua::testkit::recovers(&home.aqua).await;
                home.carry().await;
            }
            Unheard::NotWritten => {
                clock.leave_free(1 << 40);
                arca::testkit::look_at_disk(home.sanctum.store());
                assert_eq!(carried.await, prima::task::Exit::Done);
            }
            Unheard::Nothing => assert_eq!(carried.await, prima::task::Exit::Done),
        }
        match unheard {
            Unheard::Closed(away) => clock.set_back_ms(away),
            Unheard::PutBack => clock.advance_ms(BACK),
            Unheard::NotWritten | Unheard::Nothing => {}
        }
        let made = home.calls_made();
        assert_eq!(made.len(), if is_first { 1 } else { 2 }, "{on}");
        assert!(made.iter().all(|it| *it == made[0]), "{on}: {made:?}");
        let told = prima::json::write(&home.runs.started().last().unwrap().input);
        let is_unsure = told.contains("not known whether this happened");
        assert_eq!(is_unsure, !is_first, "{on}: {told}");
        let said = home.read(me(), thread).await;
        let notices = said.iter().filter(|(_, it)| it.contains("known whether"));
        assert_eq!(notices.count(), usize::from(!is_first), "{on}: {said:?}");
    }
}

/// Her model may have been asked before the home closed. Once nobody can say,
/// it is not asked again, and she is told so.
#[tokio::test]
async fn a_model_is_not_asked_again_once_nobody_knows_whether_it_was() {
    let script = Scripted::default()
        .then(ended(&says("First.")))
        .then(ended(&says("Second.")));
    let clock = arca::testkit::clock();
    let parts = Parts {
        clock: clock.clone(),
        ..Parts::default()
    };
    let home = home_with(script, parts, None);
    testing::resident(&home.sanctum, me()).await;
    let thread = home.say("k1", "Tell me something").await;
    let lost: super::turns::Meanwhile = Box::new(|| Box::pin(std::future::pending()));
    home.meanwhile([Some(lost)]);
    let mut carried = home.carried().unwrap();
    assert_eq!(super::turns::until_it_waits(&mut carried).await, None);
    drop(carried);
    clock.advance_ms(sanctum::IDEMPOTENCY_RETENTION_MS);
    aqua::testkit::recovers(&home.aqua).await;
    home.carry().await;
    assert_eq!(home.runs.started().len(), 1);
    clock.set_back_ms(sanctum::IDEMPOTENCY_RETENTION_MS);
    let why = super::turns::unanswered(&home, thread).await;
    assert_eq!(why, Some(aqua::ops::thread::Unanswered::ModelUnsure));
    let of = turn(&home, thread).await;
    let unsure = [("call_brain".to_owned(), "uncertain".to_owned())];
    assert_eq!(not_done(&home, of).await, unsure);
}

#[tokio::test]
async fn a_build_that_ended_is_said_in_the_thread_of_the_turn_that_ordered_it() {
    let script = Scripted::default()
        .then(ended(&says("Ordered.")))
        .then(ended(&says("Good.")));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    let thread = home.say("k1", "Build it").await;
    let id = turn(&home, thread).await;
    home.carry().await;
    let entry = prima::EntryRef::parse("t:local.clock:1.0.0").unwrap();
    // The turn was never told what the build is from.
    let lent = ScopeId::Athanor(athanor_of(people().seated[1]));
    let built = compendium::BuildEnded {
        build: prima::RunId::mint(1, [3; 10]),
        entry,
        by: prima::Actor::Turn { id, person: me() },
        built: true,
        drew_on: ScopeSet::from_iter([lent]),
    };
    owes(
        &home,
        compendium::BUILD_ENDED,
        "build-1".to_owned(),
        json!(built),
    )
    .await;
    hears(&home, "aqua.work").await;
    home.carry().await;
    let read = home.read(me(), thread).await;
    let said: Vec<_> = read.iter().map(|(_, said)| said.as_str()).collect();
    let after = [
        "home: t:local.clock:1.0.0 is built.",
        "aqua: Good.",
        "Answered",
    ];
    assert_eq!(said[3..], after);
    // Which version it is, the build's own source says: the message is from
    // that, and so is the turn that answers it.
    let from = written_from(&home, thread).await;
    let is_told = from.iter().map(|it| it.contains(&lent));
    assert_eq!(is_told.collect::<Vec<_>>(), [false, false, true, true]);
}

/// What each message of `thread` of `me`'s was written from, the oldest
/// first.
pub(super) async fn written_from(home: &Home, thread: prima::ThreadId) -> Vec<ScopeSet> {
    use arca::Tx as _;
    let read = home.sanctum.store().read(move |tx| {
        let rows = tx.read_athanor(&arca::testkit::athanor(tx, athanor_of(me())));
        aqua::testkit::sources(&rows, ThreadRef::Own(thread))
    });
    read.await.unwrap()
}

/// The steps of `turn` that did not come to be done, and how each stands.
async fn not_done(home: &Home, turn: prima::TurnId) -> Vec<(String, String)> {
    use arca::Tx as _;

    let read = home.sanctum.store().read(move |tx| {
        let rows = tx.read_athanor(&arca::testkit::athanor(tx, athanor_of(me())));
        aqua::testkit::outcomes(&rows, turn)
    });
    let steps = read.await.unwrap().into_iter();
    steps.filter(|(_, outcome)| outcome != "done").collect()
}

/// That nobody knows whether a call was done is told from what the call comes
/// from, a run or a refusal of the Gate's: her person's note of it says so, as
/// her answer after it does.
#[tokio::test]
async fn that_a_call_is_unsure_is_written_from_what_it_comes_from() {
    let studio = ScopeId::Shared(SharedThreadId::mint(1, [9; 10]));
    let from = || ScopeSet::from_iter([studio]);
    for is_run in [true, false] {
        let script = if is_run {
            let unsure = Ok(RunState::Ended(opus::RunEnd::Uncertain));
            Scripted::default()
                .then(ended(&super::turns::reads_a_page()))
                .then_having_read(unsure, from())
        } else {
            Scripted::default().then(ended(&calls("note-add", r#"{"body":"Milk"}"#)))
        };
        let home = home(script.then(ended(&says("Done."))));
        if !is_run {
            home.tool_refuses(sanctum::Repeat::<NoteAdd>::unanswerable(), from());
        }
        let thread = home.say("k1", "Do it").await;
        home.carry().await;
        let said = home.read(me(), thread).await;
        let is_note = said[1].1.starts_with("aqua: It isn't known whether");
        assert!(is_note && said[2].1 == "aqua: Done.", "{said:?}");
        let written = written_from(&home, thread).await;
        let told: Vec<_> = written.iter().map(|it| it.contains(&studio)).collect();
        assert_eq!(told, [false, true, true], "a run: {is_run}");
        // And from all the turn had read before.
        let own = ScopeId::Athanor(athanor_of(me()));
        assert!(written[1].contains(&own));
        // The step says so too, and no other of the turn does.
        let of = turn(&home, thread).await;
        let unsure = [("call_tool".to_owned(), "uncertain".to_owned())];
        assert_eq!(not_done(&home, of).await, unsure, "a run: {is_run}");
    }
}

/// A tile that was written from what another lent is answered. What the home
/// says of that was written from the same, and whoever answers it has read
/// it: nothing of it is left behind with the tile.
#[tokio::test]
async fn what_a_tile_was_written_from_is_read_by_whoever_answers_what_is_done_with_it() {
    let lent = ScopeId::Athanor(athanor_of(people().seated[1]));
    let poll = json!({ "tiles": [{ "tile_kind": "question", "title": "Tea?", "asks": "words" }] });
    let script = Scripted::default()
        .then(ended(&calls("note-list", "{}")))
        .then(ended(&calls("put_tiles", &poll.to_string())))
        .then(ended(&says("Asked.")))
        .then(Ok(RunState::Running));
    let home = home(script);
    home.tool_says(
        &json!({ "notes": { "notes": [] } }),
        ScopeSet::from_iter([lent]),
    );
    let thread = workspace(&home).await;
    let asks = json!({ "body": "Ask me", "thread": thread });
    home.send(&person(me()), "k1", asks).await.unwrap();
    home.carry().await;
    let tile = super::tiles::list(&home, thread, json!({})).await.remove(0);
    let drops = json!({ "thread": thread, "acts": [{ "dismiss": { "tile": tile.tile, "seen": tile.revision, "holds": tile.holds } }] });
    let acted = op!(&home, TileHandlers::act, TileAct, "a1", drops);
    assert!(matches!(acted, TileActAnswer::Acted { .. }));
    let sources = written_from(&home, thread).await;
    assert!(sources.last().unwrap().contains(&lent), "{sources:?}");
    // The turn that answers it has read that by the note itself, whatever
    // else of the thread it was told.
    let turns = super::turns::turns_of(&home, thread).await;
    let read = read_by(&home, *turns.last().unwrap()).await.unwrap();
    assert!(read.contains(&lent), "{read:?}");
}

/// What a schedule says was written from nothing but its person's own, and
/// a build's end from all the turn that ordered it drew on.
#[tokio::test]
async fn what_the_home_says_of_a_build_was_written_from_what_its_turn_drew_on() {
    let lent = ScopeId::Athanor(athanor_of(people().seated[1]));
    let script = Scripted::default()
        .then(ended(&calls("note-list", "{}")))
        .then(ended(&says("Ordered.")))
        .then(Ok(RunState::Running));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    home.tool_says(
        &json!({ "notes": { "notes": [] } }),
        ScopeSet::from_iter([lent]),
    );
    let thread = home.say("k1", "Build it").await;
    let id = turn(&home, thread).await;
    home.carry().await;
    let built = compendium::BuildEnded {
        build: prima::RunId::mint(1, [3; 10]),
        entry: prima::EntryRef::parse("t:local.clock:1.0.0").unwrap(),
        by: prima::Actor::Turn { id, person: me() },
        built: true,
        drew_on: ScopeSet::new(),
    };
    let source = "build-1".to_owned();
    owes(&home, compendium::BUILD_ENDED, source, json!(built)).await;
    hears(&home, "aqua.work").await;
    let sources = written_from(&home, thread).await;
    assert!(sources.last().unwrap().contains(&lent), "{sources:?}");
}

/// A note keeps its number for good. One that is kept after another was
/// thrown away has a number of its own, so the same throwing away again
/// throws nothing else away.
#[tokio::test]
async fn no_note_is_ever_taken_for_one_that_was_thrown_away() {
    let home = home(Scripted::default());
    let add = |key: &'static str, body: &'static str| {
        let home = &home;
        async move {
            op!(
                home,
                NoteHandlers::add,
                NoteAdd,
                key,
                json!({ "body": body })
            )
        }
    };
    let remove = |key: &'static str| {
        let home = &home;
        async move {
            let gone = json!({ "note": "1" });
            op!(home, NoteHandlers::remove, NoteRemove, key, gone)
        }
    };
    let milk = || json!({ "body": "Milk" });
    let kept = twice!(&home, NoteHandlers::add / add_repeat, NoteAdd, "n1", milk());
    assert_eq!(kept[0], r#"{"added":{"note":"1"}}"#);
    assert!(matches!(remove("r1").await, NoteRemoveAnswer::Removed {}));
    assert!(matches!(add("n2", "Eggs").await, NoteAddAnswer::Added { note } if note == "2"));
    // The first is thrown away once more, as a call that is made again is.
    assert!(matches!(remove("r2").await, NoteRemoveAnswer::Absent {}));
    let kept = notes(&home).await;
    assert_eq!(kept.len(), 1);
    assert_eq!((kept[0].0.as_str(), kept[0].2.as_str()), ("2", "Eggs"));
    // And the call that kept the first is answered as it was.
    let again = twice!(&home, NoteHandlers::add / add_repeat, NoteAdd, "n1", milk());
    assert_eq!(again, [r#"{"added":{"note":"1"}}"#; 2]);
}

/// A turn is told which note is too long for it and how long it is, and where
/// the next page begins.
#[tokio::test]
async fn a_turn_is_told_of_a_note_too_long_for_it_and_reads_on() {
    let script = Scripted::default()
        .then(ended(&calls("note-list", "{}")))
        .then(ended(&says("One is long.")));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    let long = "\u{1f30a}".repeat(8_192);
    let note = json!({ "at": 1, "body": long, "by": "person", "note": "7" });
    let answer = json!({ "notes": { "next": "7", "notes": [note] } });
    home.tool_says(&answer, ScopeSet::new());
    home.say("k1", "What do I know?").await;
    home.carry().await;
    let told = prima::json::write(&home.runs.started()[1].input);
    let row = r#"{\"at\":1,\"by\":\"person\",\"left_out\":{\"body\":32770},\"note\":\"7\"}"#;
    assert!(
        told.contains(row) && told.contains(r#"\"next\":\"7\""#),
        "{told}"
    );
}

/// However long what they wrote is, whoever asks for a list is sent each page of
/// it, and comes to the last.
#[tokio::test]
async fn a_list_of_what_is_long_is_as_many_pages_as_it_needs() {
    use prima::answer::{TO_A_PERSON, bytes};
    let home = home(Scripted::default());
    // Three bytes to a letter.
    let (note, text) = ("說".repeat(8_000), "說".repeat(16_000));
    for nth in 0..25_u32 {
        let key: &'static str = format!("n{nth}").leak();
        op!(
            &home,
            NoteHandlers::add,
            NoteAdd,
            key,
            json!({ "body": note })
        );
    }
    for nth in 0..9_u32 {
        let (name, key) = (format!("m{nth}"), format!("c{nth}"));
        let args = json!({
            "name": name, "title": name, "seen": 0, "text": text,
            "brain": { "model": { "reagent": "r:local.openrouter", "model": "m-1" } },
        });
        op!(&home, CrewHandlers::set, CrewSet, key.leak(), args);
    }
    let (mut notes, mut pages, mut args) = (Vec::new(), 0, json!({}));
    loop {
        let answer = op!(&home, NoteHandlers::list, NoteList, "l", args);
        assert!(bytes(&answer) <= TO_A_PERSON, "{}", bytes(&answer));
        let NoteListAnswer::Notes { notes: page, next } = answer;
        notes.extend(page.into_iter().map(|it| it.note));
        pages += 1;
        match next {
            Some(next) => args = json!({ "before": next }),
            None => break,
        }
    }
    let all: Vec<_> = (1..=25).rev().map(|it| it.to_string()).collect();
    assert_eq!((notes, pages), (all, 3));
    let (mut crew, mut args) = (Vec::new(), json!({}));
    loop {
        let answer = op!(&home, CrewHandlers::list, CrewList, "l", args);
        assert!(bytes(&answer) <= TO_A_PERSON + 512, "{}", bytes(&answer));
        let CrewListAnswer::Crew { members, next, .. } = answer;
        crew.extend(members.into_iter().map(|it| it.name));
        match next {
            Some(next) => args = json!({ "after": next }),
            None => break,
        }
    }
    crew.retain(|name| name.starts_with('m'));
    assert_eq!(
        crew,
        (0..9).map(|nth| format!("m{nth}")).collect::<Vec<_>>()
    );
}

/// A home that is given no release is owed nothing of one. The first opening
/// that has one owes it to every athanor, and brings it.
#[tokio::test]
async fn an_athanor_made_without_a_release_is_brought_the_first_there_is() {
    let home = home(Scripted::default());
    testing::resident(&home.sanctum, me()).await;
    let made = sanctum::AthanorMade { person: me() };
    owes(&home, sanctum::ATHANOR_MADE, me().to_string(), json!(made)).await;
    let passed = delivers(&home.aqua, "aqua.fill").await;
    assert!(matches!(passed, Ok(Delivery::Passed(_))), "{passed:?}");
    assert_eq!(crew(&home).await.0.revision, 0);

    let (sanctum, opus) = (home.sanctum.clone(), home.opus.clone());
    let canvas = aqua::testkit::canvas(&sanctum);
    let brings = aqua::Aqua::new(sanctum, opus, canvas, Arc::new(NoQuota));
    let shipped = super::seed::shipped();
    let brings = brings.shipping(Some(shipped.clone()));
    let owed = home.sanctum.owes_follow().await.unwrap();
    brings.brings(&owed).await.unwrap();
    let (aqua, _) = crew(&home).await;
    assert_eq!((&*aqua.text, aqua.shipped), (shipped.soul(), true));
}

/// A turn goes on with the crew as it was when it began, whatever is
/// written of it meanwhile. The next begins with what stands then.
#[tokio::test]
async fn a_turn_goes_on_with_the_crew_it_began_with() {
    let script = Scripted::default()
        .then(ended(&calls("note-add", r#"{"body":"Milk"}"#)))
        .then(ended(&says("Kept.")))
        .then(ended(&says("Ahoy.")));
    let home = home(script);
    let (sanctum, aqua) = (home.sanctum.clone(), home.aqua.clone());
    // Its person writes their Aqua anew while its call is being made.
    home.before_the_answer(Box::new(move || {
        Box::pin(async move {
            let told = json!({ "name": "aqua", "seen": 0, "text": "You are a pirate now." });
            let me = person(me());
            let call = sanctum.gate().admit::<CrewSet>(&me, raw(&told, "c1"));
            let set = CrewHandlers::set(&*aqua, call.await.unwrap()).await;
            assert!(matches!(set, Ok(CrewSetAnswer::Set { .. })));
        })
    }));
    home.tool_says(&json!({ "added": { "note": "1" } }), ScopeSet::new());
    home.say("k1", "Keep a note").await;
    home.carry().await;
    home.say("k2", "Who are you?").await;
    home.carry().await;
    let started = home.runs.started();
    let told: Vec<_> = started
        .iter()
        .map(|it| prima::json::write(&it.input))
        .collect();
    assert!(told[1].contains("You are the Aqua of one person") && !told[1].contains("pirate"));
    assert!(told[2].contains("You are a pirate now."), "{}", told[2]);
}

/// What the home says of a build that a turn nobody watched ordered is
/// answered by a turn nobody watches either: at a card it ends, and the
/// card waits for its person.
#[tokio::test]
async fn what_follows_a_build_nobody_watched_is_not_watched_either() {
    let script = Scripted::default()
        .then(ended(&says("Ordered.")))
        .then(ended(&calls("note-add", r#"{"body":"Built"}"#)));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    let thread = workspace(&home).await;
    let schedule = schedule(&home, thread, "Build it").await;
    fires(&home, schedule, 1).await;
    let id = turn(&home, thread).await;
    home.carry().await;
    let built = compendium::BuildEnded {
        build: prima::RunId::mint(1, [3; 10]),
        entry: prima::EntryRef::parse("t:local.clock:1.0.0").unwrap(),
        by: prima::Actor::Turn { id, person: me() },
        built: true,
        drew_on: ScopeSet::new(),
    };
    let source = "build-1".to_owned();
    owes(&home, compendium::BUILD_ENDED, source, json!(built)).await;
    hears(&home, "aqua.work").await;
    home.tool_says(&asked_on(CardId::mint(1, [5; 10])), ScopeSet::new());
    home.carry().await;
    let turns = super::turns::turns_of(&home, thread).await;
    let follows = *turns.last().unwrap();
    assert_ne!(follows, id);
    assert_eq!(home.read(me(), thread).await.last().unwrap().1, "Paused");
    // It has ended there: one that is watched goes on, and waits.
    assert_eq!(home.fence(me(), follows).await, None);
}

/// A note that a turn set which had read elsewhere is said: whoever answers it
/// has read that too.
#[tokio::test]
async fn whoever_answers_a_note_has_read_what_it_was_written_from() {
    let home = home(Scripted::default().then(ended(&says("Good morning to you."))));
    testing::resident(&home.sanctum, me()).await;
    let thread = workspace(&home).await;
    let schedule = schedule(&home, thread, "Good morning").await;
    let studio = ScopeId::Shared(SharedThreadId::mint(1, [9; 10]));
    let (sanctum, from) = (home.sanctum.clone(), ScopeSet::from_iter([studio]));
    let fired = home.sanctum.store().write(Lane::Normal, move |tx| {
        opus::testkit::fires_from(&sanctum, tx, schedule, 1, &from)
    });
    fired.await.unwrap();
    hears(&home, "aqua.wake").await;
    let id = turn(&home, thread).await;
    let read = read_by(&home, id).await.expect("it goes on");
    assert!(read.contains(&studio), "{read:?}");
    home.carry().await;
}

/// A chat was paused and given back, and what is asked by it since goes on, though
/// that it was paused is tried again after that.
#[tokio::test]
async fn a_turn_by_a_right_that_was_given_back_goes_on_once_its_pause_is_tried_again() {
    let chat = StandingId::mint(1, [1; 10]);
    let home = home(Scripted::default().then(Ok(RunState::Running)));
    testing::resident(&home.sanctum, me()).await;
    let owes_change = async |change, source: &str| {
        let changed = json!(StandingChanged {
            person: me(),
            standing: Some(chat),
            change,
        });
        owes(&home, sanctum::STANDING_CHANGED, source.to_owned(), changed).await;
    };
    hears(&home, "aqua.standing").await;
    owes_change(StandingChange::Suspended, "one").await;
    let paused = aqua::testkit::gives_up(&home.aqua, "aqua.standing").await;
    owes_change(StandingChange::Reenabled, "two").await;
    hears(&home, "aqua.standing").await;

    let by_chat = testing::channel(chat, me());
    let sent = home.send(&by_chat, "k1", json!({ "body": "Hi" })).await;
    let MessageSendAnswer::Sent {
        thread: ThreadRef::Own(thread),
        ..
    } = sent.unwrap()
    else {
        panic!("their own")
    };
    let id = turn(&home, thread).await;
    assert_eq!(home.fence(me(), id).await, Some(1));
    home.sanctum.store().retry(paused).await.unwrap();
    hears(&home, "aqua.standing").await;
    assert_eq!(home.fence(me(), id).await, Some(1));
}
