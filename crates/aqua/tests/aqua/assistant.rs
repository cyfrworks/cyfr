// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person keeps with their Aqua besides what is said: threads of
//! their own, their crew, notes, thread cards and what they attach; and
//! what Aqua does about what happens elsewhere in the home.

use std::sync::Arc;

use aqua::consumers::AthanorSeeder;
use aqua::ops::{
    CardAct, CardActAnswer, CardHandlers, CrewHandlers, CrewList, CrewListAnswer, CrewSet,
    CrewSetAnswer, MessageAttachment, MessageAttachmentAnswer, MessageHandlers, MessageSendAnswer,
    NoteAdd, NoteAddAnswer, NoteHandlers, NoteList, NoteListAnswer, NoteRemove, NoteRemoveAnswer,
    ThreadCreate, ThreadCreateAnswer, ThreadHandlers, ThreadList, ThreadListAnswer, ThreadUpdate,
    ThreadUpdateAnswer,
};
use aqua::ports::{Capture, Fences, Packs};
use aqua::testkit::{delivers, recovers};
use aqua::{SeedFile, Seeding};
use arca::{AthanorTx, Delivery, Lane, OutboxRecord, ScopedTx as _};
use opus::testkit::Scripted;
use opus::{PackSource as _, RunState};
use prima::digest::Digest;
use prima::task::BoxFuture;
use prima::{
    AthanorId, CardId, Class, MessageId, Operation, PersonId, Refusal, Revision, ScopeId, ScopeSet,
    SharedThreadId, StandingId, ThreadId, ThreadRef, TurnId,
};
use sanctum::testing::{self, NoQuota, alice, athanor_of, bob, people, person};
use sanctum::{Admitted, Caller, RawCall, StandingChange, StandingChanged};
use serde_json::{Value, json};

use super::live::{live, signs_in};
use super::turns::{Home, calls, ended, home, lines, me, raw, says, turn};

/// The call `O` of `args` as `who`, under `key`, as the Gate lets it in.
async fn admitted<O: Operation>(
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

async fn crew(home: &Home) -> Vec<aqua::ops::crew::Member> {
    let CrewListAnswer::Crew { members, .. } =
        op!(home, CrewHandlers::list, CrewList, "c", json!({}));
    members
}

#[tokio::test]
async fn every_change_of_the_crew_is_a_revision_and_a_turn_is_answered_by_who_it_is_with() {
    let script = Scripted::default().then(ended(&says("Ahoy.")));
    let home = home(script);
    // Before anything is written, their Aqua is as it ships.
    let aqua = &crew(&home).await[0];
    assert_eq!(
        (aqua.name.as_str(), aqua.revision, aqua.shipped),
        ("aqua", 0, true)
    );

    let model = json!({ "model": { "reagent": "r:local.openrouter:2.0.4", "model": "m-1" } });
    let ada = json!({
        "name": "ada", "seen": 0, "text": "You are Ada. You count.", "tools": ["note.add"],
        "brain": model,
    });
    let CrewSetAnswer::Set { member } = op!(&home, CrewHandlers::set, CrewSet, "s1", ada.clone())
    else {
        panic!("she is new")
    };
    assert_eq!((member.revision, member.tools.len()), (1, 1));
    // Whoever changes what another changed first is told so.
    let stale = op!(&home, CrewHandlers::set, CrewSet, "s2", ada);
    assert!(matches!(stale, CrewSetAnswer::Changed { revision: 1 }));
    let told = json!({ "name": "ada", "seen": 1, "text": "You are Ada. You count twice." });
    let CrewSetAnswer::Set { member } = op!(&home, CrewHandlers::set, CrewSet, "s3", told) else {
        panic!("it was seen")
    };
    // What was left out stays as it was.
    assert_eq!(
        (member.revision, member.tools.as_slice()),
        (2, &["note.add".to_owned()][..])
    );
    let names: Vec<_> = crew(&home).await.into_iter().map(|it| it.name).collect();
    assert_eq!(names, ["aqua", "ada"]);
    for bad in [
        json!({ "name": "Ada B", "text": "x" }),
        json!({ "name": "rules", "text": "x" }),
        json!({ "name": "bob" }),
        json!({ "name": "aqua", "retired": true }),
        json!({ "name": "bob", "text": "x", "brain": { "model": { "reagent": "nope", "model": "m" } } }),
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
    assert_eq!(asked.entry.to_string(), "r:local.openrouter:2.0.4");
    let told = prima::json::write(&asked.input);
    assert!(
        told.contains("You count twice.") && told.contains(r#""model":"m-1""#),
        "{told}"
    );
    // And by what she may use: a note, and what a turn does itself.
    assert!(
        told.contains("note-add") && !told.contains("run-start"),
        "{told}"
    );
    assert_eq!(home.read(me(), thread).await.last().unwrap().1, "Answered");
}

struct Ships(&'static str, &'static [u8]);

impl AthanorSeeder for Ships {
    fn lacks(&self, _rows: &AthanorTx<'_, '_>) -> Result<Option<Vec<String>>, Refusal> {
        unreachable!("this test stages by hand")
    }

    fn stage(
        &self,
        athanor: AthanorId,
        _lacks: Vec<String>,
    ) -> BoxFuture<'_, Result<Seeding, Refusal>> {
        unreachable!("{athanor}: this test stages by hand")
    }
}

/// What a release of `soul` and of one scroll file of `bytes` brings.
async fn shipped(home: &Home, Ships(soul, bytes): Ships) -> Seeding {
    let blobs = home.sanctum.store().blobs(Arc::new(NoQuota));
    let own = athanor_of(me());
    let charge = blobs.charge(own, bytes.len() as u64).await.unwrap();
    let staged = blobs.stage(ScopeId::Athanor(own), &charge, bytes.to_vec());
    let path = "cyfr/skills/web/SKILL.md".to_owned();
    Seeding {
        soul: soul.to_owned(),
        rules: "Be kind.".to_owned(),
        ships: [(path.clone(), Digest::of(bytes))].into(),
        files: vec![SeedFile {
            path,
            staged: staged.await.unwrap(),
            charge,
        }],
    }
}

async fn seeds(home: &Home, ships: Ships) {
    let seeding = shipped(home, ships).await;
    let seeded = home.sanctum.store().write(Lane::Normal, move |tx| {
        let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me())));
        aqua::Crew::seed(&rows, seeding)
    });
    seeded.await.unwrap();
}

/// The packs `me`'s program sessions are given, each by its path and size.
async fn packs(home: &Home) -> Vec<(String, u64)> {
    let read = home.sanctum.store().read(|tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(me()));
        Packs.packs(tx, &grant)
    });
    let mounts = read.await.unwrap().into_iter();
    mounts.map(|mount| (mount.path, mount.blob.size)).collect()
}

#[tokio::test]
async fn what_nobody_changed_follows_the_release_and_what_was_changed_is_kept() {
    let home = home(Scripted::default());
    seeds(&home, Ships("You are Aqua, v1.", b"web v1")).await;
    let aqua = crew(&home).await.remove(0);
    assert_eq!(
        (aqua.text.as_str(), aqua.revision, aqua.shipped),
        ("You are Aqua, v1.", 1, true)
    );
    let path = "cyfr/skills/web/SKILL.md".to_owned();
    assert_eq!(packs(&home).await, [(path.clone(), 6)]);
    // The same release again brings nothing.
    seeds(&home, Ships("You are Aqua, v1.", b"web v1")).await;
    assert_eq!(crew(&home).await[0].revision, 1);

    // Nobody changed them, so they follow the next release.
    seeds(&home, Ships("You are Aqua, v2.", b"web v2, longer")).await;
    let aqua = crew(&home).await.remove(0);
    assert_eq!(
        (aqua.text.as_str(), aqua.revision, aqua.shipped),
        ("You are Aqua, v2.", 2, true)
    );
    assert_eq!(packs(&home).await, [(path.clone(), 14)]);

    // What its person changed is kept, and the new one stands beside it.
    let mine = json!({ "name": "aqua", "seen": 2, "text": "You are mine." });
    let changed = op!(&home, CrewHandlers::set, CrewSet, "s1", mine);
    assert!(matches!(changed, CrewSetAnswer::Set { .. }));
    seeds(&home, Ships("You are Aqua, v3.", b"web v3")).await;
    let aqua = crew(&home).await.remove(0);
    assert_eq!(
        (aqua.text.as_str(), aqua.revision, aqua.shipped),
        ("You are mine.", 3, false)
    );
    // And it is not brought again by the same release.
    seeds(&home, Ships("You are Aqua, v3.", b"web v3")).await;
    assert_eq!(crew(&home).await[0].revision, 3);
    assert_eq!(packs(&home).await, [(path, 6)]);
    // Nobody else's sessions are given any of it.
    let theirs = home.sanctum.store().read(|tx| {
        let grant = arca::testkit::athanor(tx, athanor_of(people().seated[1]));
        Packs.packs(tx, &grant)
    });
    assert_eq!(theirs.await.unwrap().len(), 0);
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
    home.stop(me(), thread).await.unwrap();
    assert_eq!(read_by(&home, id).await, None);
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

fn places(args: &Value) -> Value {
    calls("place_card", &args.to_string())
}

#[tokio::test]
async fn a_card_a_turn_places_is_read_in_the_thread_and_using_it_is_said_to_aqua() {
    let poll = json!({ "kind": "poll", "content": { "q": "Tea?" }, "acts": ["yes", "no"] });
    let script = Scripted::default()
        .then(ended(&places(&poll)))
        .then(ended(&says("Asked.")))
        .then(ended(&says("Tea it is.")));
    let home = home(script);
    let thread = home.say("k1", "Ask me about tea").await;
    home.carry().await;
    let read = home.read(me(), thread).await;
    let expected = [
        (1, "person: Ask me about tea"),
        (3, "card: poll"),
        (4, "aqua: Asked."),
        (5, "Answered"),
    ];
    assert_eq!(read, lines(expected));

    let act =
        |act: &str, seen: u64| json!({ "thread": thread, "card": 3, "act": act, "seen": seen });
    // Only what the card declares is done with it.
    let refused = refused!(&home, me(), CardHandlers::act, CardAct, act("maybe", 1));
    assert_eq!(refused, Class::InvalidArgument);
    let acted = op!(&home, CardHandlers::act, CardAct, "a1", act("yes", 1));
    assert!(matches!(acted, CardActAnswer::Acted { revision: 2 }));
    // Whoever saw it before that is told it is another by now.
    let late = op!(&home, CardHandlers::act, CardAct, "a2", act("no", 1));
    assert!(matches!(late, CardActAnswer::Changed { revision: 2 }));
    // It is said to their Aqua, which answers it.
    home.carry().await;
    let read = home.read(me(), thread).await;
    let said: Vec<_> = read.iter().map(|(_, said)| said.as_str()).collect();
    let after = [
        "aqua: Asked.",
        "Answered",
        "card: poll yes",
        "home: Card 3: yes.",
        "aqua: Tea it is.",
        "Answered",
    ];
    assert_eq!(said[1..], after);
    // Nobody else uses it: it is no card of theirs.
    let stranger = people().seated[1];
    let refused = refused!(&home, stranger, CardHandlers::act, CardAct, act("no", 2));
    assert_eq!(refused, Class::NotFound);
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

/// As many bytes as one attached file has at most.
const LARGEST: usize = 458_752 / 4 * 3;
/// The most of them one answer has.
const PIECE: usize = 32 * 1024;

/// A file of `size` bytes that are no text, as it is attached.
fn attached(name: &str, size: usize) -> (Vec<u8>, Value) {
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

type Piece = (Vec<u8>, Option<u64>, (String, String, u64));

/// The piece from `from` of the file at `index` of a message, as `who` is
/// answered it: its bytes, where the next begins, and what the file is.
async fn piece(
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
    let ada = json!({ "name": "ada", "text": "You are Ada." });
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
    assert_eq!(crew(&home).await.len(), 1);
    // Nothing of them goes on, so nothing of them is taken over.
    recovers(&home.aqua).await;
    assert!(home.begun().is_none());
    // The other's is as it was.
    assert_eq!(home.read(other, kept).await.len(), 3);
}

impl AthanorSeeder for Home {
    fn lacks(&self, _rows: &AthanorTx<'_, '_>) -> Result<Option<Vec<String>>, Refusal> {
        Ok(Some(Vec::new()))
    }

    fn stage(
        &self,
        _athanor: AthanorId,
        _lacks: Vec<String>,
    ) -> BoxFuture<'_, Result<Seeding, Refusal>> {
        Box::pin(async { Ok(shipped(self, Ships("You are Aqua, as shipped.", b"web")).await) })
    }
}

/// Brings what a home that is made after it stages.
#[derive(Default)]
struct Later(std::sync::OnceLock<Arc<Home>>);

impl AthanorSeeder for Later {
    fn lacks(&self, rows: &AthanorTx<'_, '_>) -> Result<Option<Vec<String>>, Refusal> {
        self.0.get().expect("the home is made").lacks(rows)
    }

    fn stage(
        &self,
        athanor: AthanorId,
        lacks: Vec<String>,
    ) -> BoxFuture<'_, Result<Seeding, Refusal>> {
        self.0
            .get()
            .expect("the home is made")
            .stage(athanor, lacks)
    }
}

#[tokio::test]
async fn a_new_athanor_is_given_what_the_release_ships_of_aqua() {
    let seeder = Arc::new(Later::default());
    let open = |parts| sanctum::testing::AllowGate::default().sanctum(parts);
    let made = super::turns::home_seeded(
        Scripted::default(),
        sanctum::testing::Parts::default(),
        open,
        Some(seeder.clone()),
    );
    let home = Arc::new(made);
    assert!(seeder.0.set(home.clone()).is_ok());
    testing::resident(&home.sanctum, me()).await;
    let made = sanctum::AthanorMade { person: me() };
    owes(&home, sanctum::ATHANOR_MADE, me().to_string(), json!(made)).await;
    hears(&home, "aqua.fill").await;
    let aqua = crew(&home).await.remove(0);
    assert_eq!(
        (aqua.text.as_str(), aqua.shipped),
        ("You are Aqua, as shipped.", true)
    );
    assert_eq!(packs(&home).await.len(), 1);
}

#[tokio::test]
async fn an_athanor_whose_seeder_brings_nothing_is_passed_and_stays_as_it_ships() {
    let open = |parts| sanctum::testing::AllowGate::default().sanctum(parts);
    let seeder: Arc<dyn AthanorSeeder> = Arc::new(aqua::testkit::NoSeed);
    let parts = sanctum::testing::Parts::default();
    let home = super::turns::home_seeded(Scripted::default(), parts, open, Some(seeder));
    testing::resident(&home.sanctum, me()).await;
    let made = sanctum::AthanorMade { person: me() };
    owes(&home, sanctum::ATHANOR_MADE, me().to_string(), json!(made)).await;
    hears(&home, "aqua.fill").await;
    assert_eq!(crew(&home).await[0].revision, 0);
    assert!(packs(&home).await.is_empty());
}

/// A workspace thread of `me`'s.
pub(super) async fn workspace(home: &Home) -> prima::ThreadId {
    let made = json!({ "title": "Mornings" });
    let ThreadCreateAnswer::Created { thread } =
        op!(home, ThreadHandlers::create, ThreadCreate, "w1", made);
    thread
}

/// A schedule of `me`'s that says `note` in `thread` when it fires.
pub(super) async fn schedule(home: &Home, thread: prima::ThreadId, note: &str) -> StandingId {
    use opus::ops::{ScheduleHandlers, ScheduleSet, ScheduleSetAnswer};
    let says = json!({ "thread": thread, "note": note });
    let set = json!({
        "title": "Say it", "when": { "at": 4_102_444_800_000_u64 }, "starts": { "thread": says },
    });
    let call = admitted::<ScheduleSet>(home, me(), "sch", &set).await;
    let ScheduleSetAnswer::Set { schedule, .. } = home.opus.set(call).await.unwrap() else {
        panic!("it is set")
    };
    schedule
}

/// The schedule fires, and whoever hears of it is told.
pub(super) async fn fires(home: &Home, schedule: StandingId, thread: prima::ThreadId, nth: u64) {
    let fired = opus::ScheduleFired {
        schedule,
        due_at: nth,
        thread,
    };
    let source = format!("{schedule}:{nth}");
    owes(home, opus::SCHEDULE_FIRED, source, json!(fired)).await;
    hears(home, "aqua.wake").await;
}

#[tokio::test]
async fn what_a_schedule_says_when_it_fires_is_said_in_its_thread_and_answered() {
    let script = Scripted::default().then(ended(&says("Good morning to you.")));
    let home = home(script);
    testing::resident(&home.sanctum, me()).await;
    let thread = workspace(&home).await;
    let schedule = schedule(&home, thread, "Good morning").await;
    fires(&home, schedule, thread, 1).await;
    home.carry().await;
    let read = home.read(me(), thread).await;
    let said = [
        (1, "home: Good morning"),
        (3, "aqua: Good morning to you."),
        (4, "Answered"),
    ];
    assert_eq!(read, lines(said));
    // Once it is suspended, what it fires begins nothing.
    home.rights.end_standing(schedule);
    fires(&home, schedule, thread, 2).await;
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
    fires(&home, schedule, thread, 1).await;
    let id = turn(&home, thread).await;
    home.carry().await;
    // Nobody is there to ask: it ends, and the card waits for its person.
    assert_eq!(home.read(me(), thread).await.last().unwrap().1, "Waiting");
    assert_eq!(home.fence(me(), id).await, None);
    assert!(home.begun().is_none());

    home.tool_says(&json!({ "added": { "note": "1" } }), ScopeSet::new());
    testing::settle(&home.sanctum, me(), card, true).await;
    hears(&home, "aqua.card").await;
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
    let built = compendium::BuildEnded {
        build: prima::RunId::mint(1, [3; 10]),
        entry,
        by: prima::Actor::Turn { id, person: me() },
        built: true,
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
}

/// What each message of `thread` of `me`'s was written from, the oldest
/// first.
async fn written_from(home: &Home, thread: prima::ThreadId) -> Vec<ScopeSet> {
    use arca::Tx as _;
    let read = home.sanctum.store().read(move |tx| {
        let rows = tx.read_athanor(&arca::testkit::athanor(tx, athanor_of(me())));
        aqua::testkit::sources(&rows, ThreadRef::Own(thread))
    });
    read.await.unwrap()
}

/// A card that was written from what another lent is pressed. What the
/// home says of that was written from the same, and whoever answers it has
/// read it: nothing of it is left behind with the card.
#[tokio::test]
async fn what_a_card_was_written_from_is_read_by_whoever_answers_its_press() {
    let lent = ScopeId::Athanor(athanor_of(people().seated[1]));
    let poll = json!({ "kind": "poll", "content": { "q": "?" }, "acts": ["yes"] });
    let script = Scripted::default()
        .then(ended(&calls("note-list", "{}")))
        .then(ended(&places(&poll)))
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
    let read = home.read(me(), thread).await;
    let place = read.iter().find(|(_, it)| it == "card: poll").unwrap().0;
    let press = json!({ "thread": thread, "card": place, "act": "yes", "seen": 1 });
    let acted = op!(&home, CardHandlers::act, CardAct, "a1", press);
    assert!(matches!(acted, CardActAnswer::Acted { .. }));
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
    };
    let source = "build-1".to_owned();
    owes(&home, compendium::BUILD_ENDED, source, json!(built)).await;
    hears(&home, "aqua.work").await;
    let sources = written_from(&home, thread).await;
    assert!(sources.last().unwrap().contains(&lent), "{sources:?}");
}

/// Somebody wrote the key first, from what another lent. The brain is told
/// what stands, so its turn has read what that was written from.
#[tokio::test]
async fn a_turn_told_what_stands_under_a_key_has_read_what_that_was_written_from() {
    use compendium::testkit::Shelf;
    let lent = ScopeId::Athanor(athanor_of(people().seated[1]));
    let state = json!({ "key": "board", "value": { "n": 2 }, "at_revision": 0 });
    let script = Scripted::default()
        .then(ended(&calls("write_frame_state", &state.to_string())))
        .then(Ok(RunState::Running));
    let home = home(script);
    let thread = workspace(&home).await;
    let shelf = Shelf::default().compendium(home.sanctum.clone());
    let wrote = home.sanctum.store().write(Lane::Normal, move |tx| {
        let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me())));
        let (binding, key) = (
            compendium::Binding::Thread(thread),
            compendium::StateKey::parse("board")?,
        );
        let value = prima::json::read(br#"{"n":1}"#).map_err(|_| arca::StoreError::Internal)?;
        let drew_on = ScopeSet::from_iter([lent]);
        let frames = shelf.frames();
        frames.write_own(&rows, &binding, &drew_on, &key, &value, Revision(0))
    });
    assert!(matches!(
        wrote.await.unwrap(),
        compendium::StateWrite::Written { .. }
    ));
    let asks = json!({ "body": "Count on", "thread": thread });
    home.send(&person(me()), "k1", asks).await.unwrap();
    let id = turn(&home, thread).await;
    let mut carried = home.carried().unwrap();
    assert_eq!(super::turns::until_it_waits(&mut carried).await, None);
    let told = prima::json::write(&home.runs.started()[1].input);
    assert!(told.contains("conflict"), "{told}");
    let read = read_by(&home, id).await.unwrap();
    assert!(read.contains(&lent), "{read:?}");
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

/// A home that opens with nobody to bring what a release ships passes no
/// athanor that was made: each stays owed it, for the home that opens with
/// somebody who does.
#[tokio::test]
async fn an_athanor_stays_owed_what_ships_until_a_home_opens_that_brings_it() {
    let home = Arc::new(home(Scripted::default()));
    testing::resident(&home.sanctum, me()).await;
    let made = sanctum::AthanorMade { person: me() };
    owes(&home, sanctum::ATHANOR_MADE, me().to_string(), json!(made)).await;
    assert_eq!(delivers(&home.aqua, "aqua.fill").await, Ok(Delivery::Idle));
    assert_eq!(crew(&home).await[0].revision, 0);

    let seeder = Arc::new(Later::default());
    assert!(seeder.0.set(home.clone()).is_ok());
    let shelf = compendium::testkit::Shelf::default().compendium(home.sanctum.clone());
    let (sanctum, opus) = (home.sanctum.clone(), home.opus.clone());
    let brings = aqua::Aqua::new(sanctum, Arc::new(shelf), opus, Arc::new(NoQuota));
    let brings = brings.seeded_by(seeder);
    let passed = delivers(&brings, "aqua.fill").await;
    assert!(matches!(passed, Ok(Delivery::Passed(_))), "{passed:?}");
    let aqua = crew(&home).await.remove(0);
    assert_eq!(aqua.text, "You are Aqua, as shipped.");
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
            let told = json!({ "name": "aqua", "seen": 0, "text": "You are Ada now." });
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
    assert!(told[1].contains("You are Aqua, the assistant") && !told[1].contains("Ada"));
    assert!(told[2].contains("You are Ada now."), "{}", told[2]);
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
    fires(&home, schedule, thread, 1).await;
    let id = turn(&home, thread).await;
    home.carry().await;
    let built = compendium::BuildEnded {
        build: prima::RunId::mint(1, [3; 10]),
        entry: prima::EntryRef::parse("t:local.clock:1.0.0").unwrap(),
        by: prima::Actor::Turn { id, person: me() },
        built: true,
    };
    let source = "build-1".to_owned();
    owes(&home, compendium::BUILD_ENDED, source, json!(built)).await;
    hears(&home, "aqua.work").await;
    home.tool_says(&asked_on(CardId::mint(1, [5; 10])), ScopeSet::new());
    home.carry().await;
    let turns = super::turns::turns_of(&home, thread).await;
    let follows = *turns.last().unwrap();
    assert_ne!(follows, id);
    assert_eq!(home.read(me(), thread).await.last().unwrap().1, "Waiting");
    // It has ended there: one that is watched goes on, and waits.
    assert_eq!(home.fence(me(), follows).await, None);
}
