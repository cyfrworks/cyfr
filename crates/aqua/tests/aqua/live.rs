// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A turn under Sanctum's own rows: what becomes of it when the session or
//! the paired chat it was asked by, or its person's place in the home, ends.

use std::future::poll_fn;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, mpsc};
use std::task::Poll;
use std::time::Duration;

use aqua::ops::{MessageSendAnswer, ThreadHandlers, ThreadStop, ThreadStopAnswer, ThreadUpdate};
use arca::testkit::opening_in;
use arca::{Lane, LeaseKeeper};
use opus::testkit::Scripted;
use opus::{RunEnd, RunState};
use prima::chat::Platform;
use prima::secret::Secret;
use prima::task::{BoxFuture, Exit};
use prima::teller::{Answer, Envelope};
use prima::{
    Class, EntryId, GateRejection, Generation, Ingress, Refusal, ScopeId, ScopeSet, SharedThreadId,
    StandingId, ThreadId, ThreadRef,
};
use sanctum::ops::{
    ChannelHandlers, ChannelPair, SystemCards, SystemHandlers, SystemSettle, VaultHandlers,
    VaultPut,
};
use sanctum::testing::{self, Account, Directory, FakeCustody, LiveGate, Parts, alice, bob};
use sanctum::{
    Admitted, Caller, Foundation, Outcome, RawCall, RawSubject, SessionToken, TurnClaim, Written,
};
use serde_json::value::to_raw_value;
use serde_json::{Value, json};
use tokio::sync::oneshot;

use super::aloud::drew_on;
use super::assistant::hears;
use super::turns::{
    Home, Meanwhile, ended, held_up, home_of, in_a_word, lines, reads_a_page, says, until_it_waits,
    waiting,
};

const ORIGIN: &str = "https://home.example";
const BOT: &str = "ent_01a09fee-045b-770b-b745-a62792bb8799";

fn parts(teller: &FakeCustody) -> Parts {
    Parts {
        directory: Arc::new(Directory::holding(&[&alice(), &bob()])),
        custody: teller.custody(),
        ..Parts::default()
    }
}

/// A home that decides by its own rows, and its teller.
pub(crate) fn live(runs: Scripted) -> (Home, FakeCustody) {
    let teller = FakeCustody::default();
    let home = home_of(runs, parts(&teller), |parts| LiveGate.sanctum(parts));
    (home, teller)
}

/// The same, whose time is `clock`'s.
pub(crate) fn live_by(clock: arca::testkit::Clock, runs: Scripted) -> (Home, FakeCustody) {
    let teller = FakeCustody::default();
    let parts = Parts {
        clock,
        ..parts(&teller)
    };
    let home = home_of(runs, parts, |parts| LiveGate.sanctum(parts));
    (home, teller)
}

/// The folder of a home that is kept in a file, and what holds it open.
pub(crate) struct Kept {
    pub(crate) folder: PathBuf,
    pub(crate) lease: Option<LeaseKeeper>,
}

impl Kept {
    /// Closes the home, so that it can be opened again.
    pub(crate) async fn closes(&mut self) {
        self.lease.take().unwrap().release().await.unwrap();
    }
}

impl Drop for Kept {
    fn drop(&mut self) {
        // A test that failed is already on its way out.
        let _ = std::fs::remove_dir_all(&self.folder);
    }
}

/// The same in a file, as `cyfrd` opens one: its writer is a thread of its
/// own, with a queue for each lane.
pub(crate) fn live_in_a_file(runs: Scripted) -> (Home, Kept) {
    let folder = a_folder();
    let (home, lease) = opened(&folder, runs);
    let lease = Some(lease);
    (home, Kept { folder, lease })
}

fn a_folder() -> PathBuf {
    static MADE: AtomicUsize = AtomicUsize::new(0);
    let nth = MADE.fetch_add(1, Ordering::Relaxed);
    let name = format!("aqua-{}-{nth}", std::process::id());
    Path::new(env!("CARGO_TARGET_TMPDIR")).join(name)
}

/// The home in `folder`, opened, and what holds it open.
pub(crate) fn opened(folder: &Path, runs: Scripted) -> (Home, LeaseKeeper) {
    let mut kept = None;
    let home = home_of(runs, parts(&FakeCustody::default()), |parts| {
        let opened = opening_in(folder, None, &parts.domains(), &parts.clock);
        let opened = opened.unwrap_or_else(|why| panic!("{why:?}"));
        kept = Some(opened.lease);
        Foundation::new(opened.store, opened.cap).open(parts.ports())
    });
    (home, kept.unwrap())
}

/// What comes of `work`, which a home in a file does in its own time.
pub(crate) async fn in_time<T>(work: impl Future<Output = T>) -> T {
    let most = Duration::from_secs(30);
    tokio::time::timeout(most, work).await.expect("it comes")
}

/// All that `thread` has up to the first that is `said`.
pub(crate) async fn up_to(home: &Home, me: &Caller, thread: ThreadId, said: &str) -> Vec<String> {
    let mut events = home.events(me, thread, None).await.unwrap();
    let mut read = Vec::new();
    while read.last().is_none_or(|last| last != said) {
        read.push(in_a_word(in_time(events.next()).await.unwrap()).1);
    }
    read
}

pub(crate) async fn signs_in(home: &Home, account: &Account) -> (Caller, SessionToken) {
    let session = sanctum::testing::signs_in(&home.sanctum, account, ORIGIN);
    let (people, token) = (home.sanctum.people(), session.await.unwrap().token);
    let caller: Caller = people
        .session(&token, ORIGIN, Ingress::Loopback)
        .await
        .unwrap()
        .into();
    // Each has an Aqua that is somebody, as most of whoever talks to theirs do.
    let athanor = sanctum::testing::athanor_kept(&home.sanctum, caller.person().unwrap()).await;
    let has = home.sanctum.store().write(Lane::Normal, move |tx| {
        aqua::testkit::has_first(&tx.athanor(&arca::testkit::athanor(tx, athanor)))
    });
    has.await.unwrap();
    (caller, token)
}

fn raw(args: &Value) -> RawCall {
    RawCall::new(to_raw_value(args).unwrap().into())
}

/// `call` made again with the card it waits for, once Alice signed that.
async fn confirmed(
    home: &Home,
    me: &Caller,
    call: impl AsyncFn(RawCall) -> Outcome,
    args: Value,
) -> Value {
    let refused: GateRejection = call(raw(&args)).await.map(drop).unwrap_err();
    let card = refused.card().unwrap();
    let gate = home.sanctum.gate();
    let every = RawSubject(to_raw_value(&json!({})).unwrap().into());
    let cards = gate.open::<SystemCards>(me, every).await.unwrap();
    let cards = SystemHandlers::cards(&*home.sanctum, cards, None).await;
    let shown = cards.unwrap().next().await.unwrap().data;
    assert_eq!(shown.card, card);
    let signed = alice().passkey_signs(shown.signing.as_deref().unwrap());
    let verdict = json!({
        "card": card, "revision": shown.revision, "verdict": "sign", "signed": signed,
    });
    let settle = gate.admit::<SystemSettle>(me, raw(&verdict)).await;
    let settled = SystemHandlers::settle(&*home.sanctum, settle.unwrap()).await;
    settled.unwrap();
    let again = RawCall {
        confirmation: Some(card),
        ..raw(&args)
    };
    serde_json::from_str(call(again).await.unwrap().get()).unwrap()
}

/// A chat of `me`'s, paired as people pair one.
async fn chat(home: &Home, teller: &FakeCustody, me: &Caller) -> (StandingId, Caller) {
    let sanctum = &home.sanctum;
    let sealed = Answer::Sealed {
        envelope: Envelope("sealed".to_owned()),
    };
    let _ = teller.clone().answers(Ok(sealed));
    let bot = json!({
        "entry": BOT, "revision": 1, "name": "Bot", "kind": "chat", "disclosable": false,
        "placement": "authorization: Bearer {}",
        "destination": {
            "hosts": ["api.example.com"], "scheme": "https", "port": 443, "methods": ["POST"],
            "paths": []
        },
        "sealed": { "kid": "intake-1", "enc": "e".repeat(87), "ciphertext": "c".repeat(40) },
    });
    let put = async |raw| {
        let (owner, gate) = (sanctum.clone(), sanctum.gate());
        let first = move |call| Box::pin(async move { owner.put(call).await }) as _;
        gate.answer::<VaultPut>(me, raw, first, sanctum::unrepeatable)
            .await
    };
    confirmed(home, me, put, bot).await;
    let pair = async |raw| {
        let (owner, gate) = (sanctum.clone(), sanctum.gate());
        let first = move |call| Box::pin(async move { owner.pair(call).await }) as _;
        gate.answer::<ChannelPair>(me, raw, first, sanctum::unrepeatable)
            .await
    };
    let paired = confirmed(
        home,
        me,
        pair,
        json!({ "platform": "telegram", "bot": BOT }),
    )
    .await;
    let unpaired = &paired["unpaired"];
    let channel = serde_json::from_value(unpaired["channel"].clone()).unwrap();
    let written = Written {
        platform: Platform::Telegram,
        bot: EntryId::parse(BOT).unwrap(),
        chat: "chat-1".to_owned(),
        user: "user-1".to_owned(),
        message: "1".to_owned(),
    };
    let code = Secret::new(unpaired["code"].as_str().unwrap().to_owned());
    let paired = sanctum.channels().redeem(&written, code).await;
    (channel, paired.unwrap().caller)
}

pub(crate) async fn say(home: &Home, caller: &Caller, body: &str) -> ThreadId {
    let key = body.replace(' ', "-");
    let sent = home.send(caller, &key, json!({ "body": body })).await;
    let MessageSendAnswer::Sent { thread, .. } = sent.unwrap();
    let ThreadRef::Own(thread) = thread else {
        panic!("it is their own")
    };
    thread
}

async fn read(home: &Home, caller: &Caller, thread: ThreadId) -> Vec<(u64, String)> {
    waiting(&mut home.events(caller, thread, None).await.unwrap()).await
}

/// What is asked from a chat waits behind a turn its person's page began, and
/// the chat is paused or revoked meanwhile. The page is answered, what the chat
/// asked begins nothing and is told nothing, of its thread or beside a shared
/// one, and what the page asks next is answered as ever.
#[tokio::test]
async fn what_an_ended_chat_asked_holds_up_nothing_that_was_asked_elsewhere() {
    const THERE: &str = "The harbour opens at seven.";
    for (for_good, beside) in [(true, true), (true, false), (false, true), (false, false)] {
        let script = Scripted::default()
            .then(Ok(RunState::Running))
            .then(ended(&says("Two.")));
        let (home, teller) = live(script);
        let (me, _) = signs_in(&home, &alice()).await;
        let shared = SharedThreadId::mint(1, testing::numbered(7));
        testing::sits(&home.sanctum, shared, &[me.person().unwrap()]).await;
        let there = json!({ "body": THERE, "thread": shared });
        home.send(&me, "there", there).await.unwrap();
        let (channel, chat) = chat(&home, &teller, &me).await;
        let thread = say(&home, &me, "Hi").await;
        let mut carried = home.carried().unwrap();
        assert_eq!(until_it_waits(&mut carried).await, None);
        if beside {
            let aside = json!({ "body": "Ho", "thread": shared, "aside": true });
            home.send(&chat, "aside", aside).await.unwrap();
        } else {
            say(&home, &chat, "Ho").await;
        }
        testing::stop(&home.sanctum, channel, for_good).await;
        answers(&home, &says("Hello."), carried).await;
        home.carry().await;
        let on = format!("for good: {for_good}, beside: {beside}");
        let expected = [
            (1, "person: Hi"),
            (3, "person: Ho"),
            (4, "aqua: Hello."),
            (5, "Answered"),
            (7, "Stopped"),
        ];
        assert_eq!(read(&home, &me, thread).await, lines(expected), "{on}");
        assert_eq!(home.runs.started().len(), 1, "{on}");
        let own = testing::athanor_kept(&home.sanctum, me.person().unwrap()).await;
        let own = ScopeSet::from_iter([ScopeId::Athanor(own)]);
        assert_eq!(drew_on(&home, &me, thread).await, own, "{on}");

        say(&home, &me, "Still there?").await;
        home.carry().await;
        let after = read(&home, &me, thread).await.split_off(expected.len());
        let after: Vec<_> = after.into_iter().map(|(_, said)| said).collect();
        assert_eq!(
            after,
            ["person: Still there?", "aqua: Two.", "Answered"],
            "{on}"
        );
        let told = prima::json::write(&home.runs.started()[1].input);
        assert!(!told.contains(THERE), "{on}: {told}");
    }
}

/// The brain of the first turn answers so, and that turn is carried on.
async fn answers(home: &Home, answer: &Value, carried: BoxFuture<'static, Exit>) {
    home.answers(0, answer).await;
    assert_eq!(carried.await, Exit::Done);
}

const ANSWERED: [(u64, &str); 3] = [(1, "person: Hi"), (3, "aqua: Hello."), (4, "Answered")];
const STOPPED: [(u64, &str); 2] = [(1, "person: Hi"), (3, "Stopped")];

#[tokio::test]
async fn signing_out_ends_the_session_and_not_the_turn_asked_in_it() {
    let (home, _) = live(Scripted::default().then(Ok(RunState::Running)));
    let (me, token) = signs_in(&home, &alice()).await;
    let thread = say(&home, &me, "Hi").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    let people = home.sanctum.people();
    people.sign_out(&token, ORIGIN).await.unwrap();
    let said = home.send(&me, "k2", json!({ "body": "Ho" })).await;
    assert_eq!(said.unwrap_err().class(), Class::Unauthenticated);
    answers(&home, &says("Hello."), carried).await;
    let (me, _) = signs_in(&home, &alice()).await;
    assert_eq!(read(&home, &me, thread).await, lines(ANSWERED));
}

#[tokio::test]
async fn whoever_the_home_lets_go_has_nobody_waiting_on_a_turn() {
    for archived in [true, false] {
        let script = Scripted::default()
            .then(Ok(RunState::Running))
            .then(Ok(RunState::Running));
        let (home, _) = live(script);
        let (me, _) = signs_in(&home, &alice()).await;
        say(&home, &me, "Hi").await;
        let mut carried = home.carried().unwrap();
        assert_eq!(until_it_waits(&mut carried).await, None);
        let person = me.person().unwrap();
        if archived {
            testing::archive(&home.sanctum, person).await;
        } else {
            testing::deny(&home.sanctum, person).await;
        }
        // Nothing else happens in the home. Its rows are opened by nothing.
        assert_eq!(until_it_waits(&mut carried).await, Some(Exit::Done));
        assert_eq!(home.runs.started().len(), 1);
    }
}

#[tokio::test]
async fn a_turn_asked_by_a_chat_is_none_of_the_browsers() {
    let (home, teller) = live(Scripted::default().then(Ok(RunState::Running)));
    let (me, token) = signs_in(&home, &alice()).await;
    let (_, chat) = chat(&home, &teller, &me).await;
    let thread = say(&home, &chat, "Hi").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    let people = home.sanctum.people();
    people.sign_out(&token, ORIGIN).await.unwrap();
    answers(&home, &says("Hello."), carried).await;
    let (me, _) = signs_in(&home, &alice()).await;
    assert_eq!(read(&home, &me, thread).await, lines(ANSWERED));
}

#[tokio::test]
async fn an_empty_chat_message_is_asked_for_in_words() {
    let (home, teller) = live(Scripted::default());
    let (me, _) = signs_in(&home, &alice()).await;
    let (_, chat) = chat(&home, &teller, &me).await;
    let why = home
        .send(&chat, "empty", json!({ "body": "" }))
        .await
        .unwrap_err();
    assert_eq!(why.refusal().reason.as_str(), "message_empty");
    assert_eq!(
        why.refusal().message,
        "Write something to send in this chat."
    );
    assert!(home.begun().is_none());
}

#[tokio::test]
async fn the_next_turn_goes_by_whoever_asked_what_it_answers() {
    let script = Scripted::default()
        .then(Ok(RunState::Running))
        .then(ended(&says("Two.")));
    let (home, teller) = live(script);
    let (me, _) = signs_in(&home, &alice()).await;
    let (channel, chat) = chat(&home, &teller, &me).await;
    let thread = say(&home, &me, "Hi").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    // Asked by the chat while the first goes on, which is not the chat's.
    say(&home, &chat, "Ho").await;
    testing::stop(&home.sanctum, channel, true).await;
    answers(&home, &says("Hello."), carried).await;
    home.carry().await;
    let expected = [
        (1, "person: Hi"),
        (3, "person: Ho"),
        (4, "aqua: Hello."),
        (5, "Answered"),
        (7, "Stopped"),
    ];
    assert_eq!(read(&home, &me, thread).await, lines(expected));
    assert_eq!(home.runs.started().len(), 1);
}

#[tokio::test]
async fn a_chat_that_is_paused_or_revoked_ends_the_turn_it_asked_for_and_its_run() {
    for for_good in [true, false] {
        let script = Scripted::default()
            .then(Ok(RunState::Running))
            .then(ended(&says("Hello yourself.")));
        let (home, teller) = live(script);
        let (me, _) = signs_in(&home, &alice()).await;
        let (channel, chat) = chat(&home, &teller, &me).await;
        let thread = say(&home, &chat, "Hi").await;
        let mut carried = home.carried().unwrap();
        assert_eq!(until_it_waits(&mut carried).await, None);
        // Its person says something too, which waits for the turn's end.
        say(&home, &me, "Hello").await;
        assert!(home.begun().is_none());
        assert_eq!(until_it_waits(&mut carried).await, None);

        // Nothing else happens in the home.
        testing::stop(&home.sanctum, channel, for_good).await;
        assert_eq!(until_it_waits(&mut carried).await, Some(Exit::Done));
        let brain = home.runs.view(home.runs.started()[0].run).unwrap();
        assert_eq!(brain.state, RunState::Ended(RunEnd::Stopped));
        // What the chat did not ask is answered, by whoever hears of the end.
        assert!(home.begun().is_none());
        hears(&home, "aqua.next").await;
        home.carry().await;
        let expected = [
            (1, "person: Hi"),
            (3, "person: Hello"),
            (4, "Stopped"),
            (6, "aqua: Hello yourself."),
            (7, "Answered"),
        ];
        assert_eq!(read(&home, &me, thread).await, lines(expected));
    }
}

#[tokio::test]
async fn a_chat_revoked_before_the_gate_has_its_call_gets_no_tool() {
    for before_the_brain in [true, false] {
        let script = Scripted::default()
            .then(ended(&reads_a_page()))
            .then(Ok(RunState::Running));
        let (home, teller) = live(script);
        let (me, _) = signs_in(&home, &alice()).await;
        let (channel, chat) = chat(&home, &teller, &me).await;
        let thread = say(&home, &chat, "Hi").await;
        // The turn has read its step, and the Gate has not seen the call.
        let sanctum = home.sanctum.clone();
        let revokes: Meanwhile =
            Box::new(move || Box::pin(async move { testing::stop(&sanctum, channel, true).await }));
        if before_the_brain {
            home.before([Some(revokes)]);
        } else {
            home.before([None, Some(revokes)]);
        }
        home.carry().await;
        let started = home.runs.started();
        let functions: Vec<_> = started.iter().map(|run| run.function.as_str()).collect();
        let brain = [prima::model::CHAT];
        assert_eq!(functions, if before_the_brain { &[][..] } else { &brain });
        assert_eq!(read(&home, &me, thread).await, lines(STOPPED));
        // It was the Gate that refused.
        let decided = testing::decided(&home.sanctum).await;
        let refused = decided.iter().rfind(|it| it.named == "run.start").unwrap();
        assert_eq!(refused.ended, Some(Err(Class::Unauthenticated)));
    }
}

#[tokio::test]
async fn a_chat_revoked_while_its_run_is_being_started_leaves_none() {
    let (home, teller) = live(Scripted::default().then(Ok(RunState::Running)));
    let (me, _) = signs_in(&home, &alice()).await;
    let (channel, chat) = chat(&home, &teller, &me).await;
    let thread = say(&home, &chat, "Hi").await;
    let sanctum = home.sanctum.clone();
    let revokes: Meanwhile =
        Box::new(move || Box::pin(async move { testing::stop(&sanctum, channel, true).await }));
    home.meanwhile([Some(revokes)]);
    home.carry().await;
    home.settles().await;
    let brain = home.runs.view(home.runs.started()[0].run).unwrap();
    assert_eq!(brain.state, RunState::Ended(RunEnd::Stopped));
    assert_eq!(read(&home, &me, thread).await, lines(STOPPED));
}

/// `me`'s stop of `thread`, let through and not yet made.
async fn stop(home: &Home, me: &Caller, thread: ThreadId) -> Admitted<ThreadStop> {
    let args = raw(&json!({ "thread": thread }));
    let gate = home.sanctum.gate();
    gate.admit::<ThreadStop>(me, args).await.unwrap()
}

/// A chat's turn that goes on in Alice's thread, with `more` said there by her
/// since, and then the chat is taken back: whoever hears of that has ended the
/// turn, and nobody has begun the next yet.
async fn ended_by_its_chat(home: &Home, teller: &FakeCustody, more: &[&str]) -> (Caller, ThreadId) {
    let (me, _) = signs_in(home, &alice()).await;
    let (channel, chat) = chat(home, teller, &me).await;
    let thread = say(home, &chat, "Hi").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    if more.len() > 1 {
        say(home, &chat, "Ho").await;
    }
    say(home, &me, more[more.len() - 1]).await;
    testing::stop(&home.sanctum, channel, false).await;
    hears(home, "aqua.standing").await;
    assert_eq!(carried.await, Exit::Done);
    assert!(home.begun().is_none());
    (me, thread)
}

/// Her stop comes between the end of one turn and the beginning of the next.
/// Nothing goes on just then, and what was said before it begins nothing all
/// the same: it is told to the turn that answers what she says after.
#[tokio::test]
async fn a_stop_between_two_turns_holds_back_what_was_said_before_it() {
    let (home, teller) = live(
        Scripted::default()
            .then(Ok(RunState::Running))
            .then(ended(&says("Both."))),
    );
    let (me, thread) = ended_by_its_chat(&home, &teller, &["And tidy up"]).await;
    let stopped = home.aqua.stop(stop(&home, &me, thread).await).await;
    assert_eq!(stopped.unwrap(), ThreadStopAnswer::Idle {});
    hears(&home, "aqua.next").await;
    assert!(home.begun().is_none());
    assert_eq!(home.runs.started().len(), 1);

    say(&home, &me, "Go on").await;
    home.carry().await;
    let started = home.runs.started();
    assert_eq!(started.len(), 2);
    let told = prima::json::write(&started[1].input);
    assert!(
        told.contains("And tidy up") && told.contains("Go on"),
        "{told}"
    );
    let last = read(&home, &me, thread).await.pop().unwrap().1;
    assert_eq!(last, "Answered");
}

/// What a chat had asked that acts no more is ended as it would begin, and is
/// nobody's to carry: a home that closes just then opens to what its person
/// said, and answers that once.
#[tokio::test]
async fn what_an_ended_chat_asked_strands_nothing_in_a_home_that_closes() {
    let (home, teller) = live(
        Scripted::default()
            .then(Ok(RunState::Running))
            .then(ended(&says("Hello yourself."))),
    );
    let (me, thread) = ended_by_its_chat(&home, &teller, &["Ho", "Hello"]).await;
    hears(&home, "aqua.next").await;
    // The home is closed on the turn that was begun.
    drop(home.begun().expect("hers is begun"));
    assert!(home.begun().is_none());
    aqua::testkit::recovers(&home.aqua).await;
    home.carry().await;
    let said = read(&home, &me, thread).await;
    let said: Vec<_> = said.into_iter().map(|(_, said)| said).collect();
    let expected = [
        "person: Hi",
        "person: Ho",
        "person: Hello",
        "Stopped",
        "Stopped",
        "aqua: Hello yourself.",
        "Answered",
    ];
    assert_eq!(said, expected);
    assert_eq!(home.runs.started().len(), 2);
}

/// A home that opens while one person's account cannot be read leaves that
/// one's turn as it is, takes over everybody else's, and goes on with it once
/// the account is read again.
#[tokio::test]
async fn a_turn_waits_for_its_persons_account_and_keeps_nobody_elses() {
    let script = Scripted::default()
        .then(Ok(RunState::Running))
        .then(Ok(RunState::Running));
    let clock = arca::testkit::clock();
    let parts = Parts {
        clock: clock.clone(),
        ..parts(&FakeCustody::default())
    };
    let home = home_of(script, parts, |parts| LiveGate.sanctum(parts));
    let (alice, _) = signs_in(&home, &alice()).await;
    testing::let_in(&home.sanctum, &bob()).await;
    let (bob, _) = signs_in(&home, &bob()).await;
    let hers = say(&home, &alice, "Hi").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    drop(carried);
    // Hers is the first of the two that a home finds.
    clock.advance_ms(1);
    let his = say(&home, &bob, "Hello").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    drop(carried);

    let person = alice.person().unwrap();
    testing::pauses(&home.sanctum, person).await;
    aqua::testkit::recovers(&home.aqua).await;
    home.answers(1, &says("Hello, Bob.")).await;
    home.carry().await;
    assert_eq!(read(&home, &bob, his).await.pop().unwrap().1, "Answered");

    home.answers(0, &says("Hello, Alice.")).await;
    testing::resumes(&home.sanctum, person).await;
    hears(&home, "aqua.next").await;
    home.carry().await;
    let said = read(&home, &alice, hers).await;
    assert_eq!(
        said,
        lines([
            (1, "person: Hi"),
            (3, "aqua: Hello, Alice."),
            (4, "Answered")
        ])
    );
}

/// Her account cannot be read any more while her Aqua thinks. Whoever carries
/// that turn leaves it at once, and neither ends it nor tries for long: what
/// her model came to meanwhile is hers once the account is read again.
#[tokio::test]
async fn a_turn_that_goes_on_is_left_as_it_is_while_its_persons_account_is_unread() {
    let (home, _) = live(Scripted::default().then(Ok(RunState::Running)));
    let (me, _) = signs_in(&home, &alice()).await;
    let thread = say(&home, &me, "Hi").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);

    let person = me.person().unwrap();
    testing::pauses(&home.sanctum, person).await;
    home.answers(0, &says("Hello.")).await;
    let left = tokio::time::timeout(Duration::from_secs(5), carried).await;
    assert_eq!(left.expect("it is left at once"), Exit::Done);
    assert!(home.begun().is_none());

    testing::resumes(&home.sanctum, person).await;
    hears(&home, "aqua.next").await;
    home.carry().await;
    assert_eq!(read(&home, &me, thread).await, lines(ANSWERED));
    assert_eq!(home.runs.started().len(), 1);
}

/// What she asked behind another turn begins nothing when that one ends while
/// her account cannot be read. It is begun once it is.
#[tokio::test]
async fn what_was_asked_behind_a_turn_waits_for_its_persons_account_when_that_ends() {
    let (home, teller) = live(
        Scripted::default()
            .then(Ok(RunState::Running))
            .then(ended(&says("Hello."))),
    );
    let (me, thread) = ended_by_its_chat(&home, &teller, &["And tidy up"]).await;
    let person = me.person().unwrap();
    testing::pauses(&home.sanctum, person).await;
    hears(&home, "aqua.next").await;
    assert!(home.begun().is_none());

    testing::resumes(&home.sanctum, person).await;
    hears(&home, "aqua.next").await;
    home.carry().await;
    let last = read(&home, &me, thread).await.pop().unwrap().1;
    assert_eq!(last, "Answered");
    assert_eq!(home.runs.started().len(), 2);
}

/// The directory of `account` says that it is closed.
pub(crate) async fn closes(home: &Home, account: &Account) {
    let (sanctum, id) = (home.sanctum.clone(), account.identifier.clone());
    let closed = home.sanctum.store().write(Lane::Control, move |tx| {
        testing::closes_account(&sanctum, tx, &id)
    });
    closed.await.unwrap();
}

/// Her turn has begun and nobody carries it, and then her account is closed.
/// That turn is over, whether a later reading of the account or a home that
/// opens finds it first, and what she asks once she is back is answered: by
/// what came before what, wherever the clock is put meanwhile.
#[tokio::test]
async fn a_closed_account_ends_a_turn_that_nobody_carries_for_good() {
    type Moves = fn(&arca::testkit::Clock);
    let moves: [Moves; 3] = [
        |clock| clock.advance_ms(1),
        |_| {},
        |clock| clock.set_back_ms(1),
    ];
    let opens_first = [false, true];
    for (moves, opens_first) in moves
        .into_iter()
        .flat_map(|it| opens_first.map(|on| (it, on)))
    {
        let clock = arca::testkit::clock();
        let parts = Parts {
            clock: clock.clone(),
            ..parts(&FakeCustody::default())
        };
        let script = Scripted::default().then(ended(&says("Hello again.")));
        let home = home_of(script, parts, |parts| LiveGate.sanctum(parts));
        let (me, _) = signs_in(&home, &alice()).await;
        let thread = say(&home, &me, "Hi").await;
        drop(home.begun().expect("her turn has begun"));

        let person = me.person().unwrap();
        testing::pauses(&home.sanctum, person).await;
        aqua::testkit::recovers(&home.aqua).await;
        assert!(home.begun().is_none());
        moves(&clock);
        closes(&home, &alice()).await;
        moves(&clock);
        testing::resumes(&home.sanctum, person).await;
        if opens_first {
            aqua::testkit::recovers(&home.aqua).await;
        }
        hears(&home, "aqua.next").await;
        aqua::testkit::recovers(&home.aqua).await;
        assert!(home.begun().is_none(), "{opens_first}");
        assert!(home.runs.started().is_empty());

        let (me, _) = signs_in(&home, &alice()).await;
        assert_eq!(say(&home, &me, "Are you there?").await, thread);
        home.carry().await;
        let said = read(&home, &me, thread).await;
        let said: Vec<_> = said.iter().map(|(_, said)| said.as_str()).collect();
        let expected = [
            "person: Hi",
            "Stopped",
            "person: Are you there?",
            "aqua: Hello again.",
            "Answered",
        ];
        assert_eq!(said, expected, "{opens_first}");
        assert_eq!(home.runs.started().len(), 1);
    }
}

/// Whoever was to carry her turn had not begun to when her account was closed,
/// and does once it is read again: they do nothing of it, and what she asks
/// then is answered alone.
#[tokio::test]
async fn a_carrier_that_had_not_begun_as_an_account_was_closed_does_nothing_of_it() {
    let (home, _) = live(Scripted::default().then(ended(&says("Hello again."))));
    let (me, _) = signs_in(&home, &alice()).await;
    let thread = say(&home, &me, "Hi").await;
    let held = home.carried().expect("her turn has begun");
    closes(&home, &alice()).await;
    testing::resumes(&home.sanctum, me.person().unwrap()).await;
    hears(&home, "aqua.next").await;
    assert!(home.begun().is_none());
    let (me, _) = signs_in(&home, &alice()).await;
    assert_eq!(say(&home, &me, "Are you there?").await, thread);

    assert_eq!(held.await, Exit::Done);
    assert!(home.runs.started().is_empty());
    hears(&home, "aqua.next").await;
    home.carry().await;
    let said = read(&home, &me, thread).await.into_iter();
    let said: Vec<_> = said.map(|(_, said)| said).collect();
    let expected = [
        "person: Hi",
        "person: Are you there?",
        "Stopped",
        "aqua: Hello again.",
        "Answered",
    ];
    assert_eq!(said, expected);
    assert_eq!(home.runs.started().len(), 1);
}

/// A turn that goes on as her account is closed stops there, and what she had
/// asked behind it is over by itself. What she says next in the same place is
/// answered, and not that.
#[tokio::test]
async fn what_was_asked_before_a_closing_is_not_answered_with_what_was_asked_after() {
    let script = Scripted::default()
        .then(Ok(RunState::Running))
        .then(ended(&says("Hello again.")));
    let (home, _) = live(script);
    let (me, _) = signs_in(&home, &alice()).await;
    let thread = say(&home, &me, "Hi").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    say(&home, &me, "Throw it all away").await;
    closes(&home, &alice()).await;
    assert_eq!(carried.await, Exit::Done);
    testing::resumes(&home.sanctum, me.person().unwrap()).await;

    // Nobody has heard of the reading yet.
    let (me, _) = signs_in(&home, &alice()).await;
    say(&home, &me, "Are you there?").await;
    home.carry().await;
    hears(&home, "aqua.next").await;
    assert!(home.begun().is_none());
    let said = read(&home, &me, thread).await.into_iter();
    let said: Vec<_> = said.map(|(_, said)| said).collect();
    let expected = [
        "person: Hi",
        "person: Throw it all away",
        "Stopped",
        "person: Are you there?",
        "Stopped",
        "aqua: Hello again.",
        "Answered",
    ];
    assert_eq!(said, expected);
}

/// What a chat asked waits for its person's account to be read, and what she
/// asked herself behind it does not. The chat's stays in its place: it is
/// answered once the account is read, and never where the chat is taken back
/// first, though no turn ends and nothing is read after that.
#[tokio::test]
async fn what_a_chat_asked_waits_alone_until_it_may_be_answered_or_never_is() {
    for is_taken_back in [false, true] {
        let script = Scripted::default()
            .then(Ok(RunState::Running))
            .then(ended(&says("Tidied up.")))
            .then(ended(&says("Ho yourself.")));
        let (home, teller) = live(script);
        let (me, _) = signs_in(&home, &alice()).await;
        let (channel, chat) = chat(&home, &teller, &me).await;
        let thread = say(&home, &me, "Hi").await;
        let mut carried = home.carried().unwrap();
        assert_eq!(until_it_waits(&mut carried).await, None);
        say(&home, &chat, "Ho").await;
        say(&home, &chat, "Hark").await;
        say(&home, &me, "And tidy up").await;
        let person = me.person().unwrap();
        testing::pauses_from_outside(&home.sanctum, person).await;
        answers(&home, &says("Hello."), carried).await;
        home.carry().await;
        hears(&home, "aqua.next").await;
        assert!(home.begun().is_none());
        let words = async || {
            let said = read(&home, &me, thread).await.into_iter();
            said.map(|(_, said)| said).collect::<Vec<_>>()
        };
        let by_then = [
            "person: Hi",
            "person: Ho",
            "person: Hark",
            "person: And tidy up",
            "aqua: Hello.",
            "Answered",
            "aqua: Tidied up.",
            "Answered",
        ];
        assert_eq!(words().await, by_then);

        let then: &[&str] = if is_taken_back {
            testing::stop(&home.sanctum, channel, false).await;
            hears(&home, "aqua.standing").await;
            &["Stopped"]
        } else {
            testing::resumes(&home.sanctum, person).await;
            &["aqua: Ho yourself.", "Answered"]
        };
        hears(&home, "aqua.next").await;
        home.carry().await;
        assert_eq!(words().await, [&by_then, then].concat());
        let started = home.runs.started();
        assert_eq!(started.len(), if is_taken_back { 2 } else { 3 });
        // Hers was answered without a word of what the chat still waited for.
        let told = prima::json::write(&started[1].input);
        assert!(
            told.contains("And tidy up") && !told.contains("Ho\""),
            "{told}"
        );
        // The chat's is told once each, and last.
        if !is_taken_back {
            let told = prima::json::write(&started[2].input);
            let at = |it: &str| told.match_indices(it).map(|(at, _)| at).collect::<Vec<_>>();
            let [ho, hark] = [at("\"Ho\""), at("\"Hark\"")];
            assert_eq!([ho.len(), hark.len()], [1, 1], "{told}");
            assert!(at("Tidied up.") < ho && ho < hark, "{told}");
        }
        // And neither is answered again.
        hears(&home, "aqua.next").await;
        assert!(home.begun().is_none());
    }
}

#[tokio::test]
async fn an_oversized_chat_queue_still_waits_for_each_batch_after_a_newer_answer() {
    let (home, teller) = live(
        Scripted::default()
            .then(Ok(RunState::Running))
            .then(ended(&says("Page answered.")))
            .then(ended(&says("First chat group.")))
            .then(ended(&says("Second chat group."))),
    );
    let (me, _) = signs_in(&home, &alice()).await;
    let (_, chat) = chat(&home, &teller, &me).await;
    let thread = say(&home, &me, "Hi").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    let text = "a".repeat(29_980);
    for n in 1..=9 {
        let body = format!("Chat waiting {n}: {text}");
        home.send(
            &chat,
            &format!("chat-{n}"),
            json!({ "body": body, "thread": thread }),
        )
        .await
        .unwrap();
    }
    say(&home, &me, "And tidy up").await;
    let person = me.person().unwrap();
    testing::pauses_from_outside(&home.sanctum, person).await;
    answers(&home, &says("Hello."), carried).await;
    home.carry().await;
    assert_eq!(home.runs.started().len(), 2);

    testing::resumes(&home.sanctum, person).await;
    hears(&home, "aqua.next").await;
    home.carry().await;
    let runs = home.runs.started();
    assert_eq!(runs.len(), 4);
    let first = prima::json::write(&runs[2].input);
    let rest = prima::json::write(&runs[3].input);
    let order = (1..=8).map(|n| first.find(&format!("Chat waiting {n}:")).unwrap());
    assert!(order.is_sorted());
    assert!(!first.contains("Chat waiting 9:"));
    assert!(rest.contains("Chat waiting 9:"));
}

/// Her stop holds back what waited while she was answered too: it is told to
/// the turn that answers what she says next, and to none before.
#[tokio::test]
async fn a_stop_holds_back_what_a_chat_asked_and_waited_with() {
    let (home, teller) = live(
        Scripted::default()
            .then(Ok(RunState::Running))
            .then(ended(&says("Tidied up.")))
            .then(ended(&says("Both."))),
    );
    let (me, _) = signs_in(&home, &alice()).await;
    let (_, chat) = chat(&home, &teller, &me).await;
    let thread = say(&home, &me, "Hi").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);
    say(&home, &chat, "Water the plants").await;
    say(&home, &me, "And tidy up").await;
    let person = me.person().unwrap();
    testing::pauses_from_outside(&home.sanctum, person).await;
    answers(&home, &says("Hello."), carried).await;
    home.carry().await;

    let stopped = home.aqua.stop(stop(&home, &me, thread).await).await;
    assert_eq!(stopped.unwrap(), ThreadStopAnswer::Idle {});
    testing::resumes(&home.sanctum, person).await;
    hears(&home, "aqua.next").await;
    assert!(home.begun().is_none());
    say(&home, &me, "Go on").await;
    home.carry().await;
    let started = home.runs.started();
    assert_eq!(started.len(), 3);
    assert!(prima::json::write(&started[2].input).contains("Water the plants"));
}

/// Whoever has their session may spend all they may ask for, and their home
/// may be out of room: neither keeps them from stopping their own Aqua.
#[tokio::test]
async fn a_person_stops_their_aqua_with_nothing_left_to_ask_for_and_no_room_on_the_disk() {
    let teller = FakeCustody::default();
    let clock = arca::testkit::clock();
    let parts = Parts {
        clock: clock.clone(),
        ..parts(&teller)
    };
    let script = Scripted::default().then(Ok(RunState::Running));
    let home = home_of(script, parts, |parts| LiveGate.sanctum(parts));
    let (me, _) = signs_in(&home, &alice()).await;
    let thread = say(&home, &me, "Hi").await;
    let mut carried = home.carried().unwrap();
    assert_eq!(until_it_waits(&mut carried).await, None);

    let more = async || {
        let sent = home.send(&me, "more", json!({ "body": "More" })).await;
        sent.unwrap_err().refusal().reason.clone()
    };
    let gate = home.sanctum.gate();
    let renames = json!({ "thread": thread, "archived": false });
    let mut asked = 0;
    while gate.admit::<ThreadUpdate>(&me, raw(&renames)).await.is_ok() {
        asked += 1;
        assert!(asked < 1_000, "they may ask for as much as they like");
    }
    assert_eq!(more().await.as_str(), "rate_limited");
    clock.leave_free(0);
    arca::testkit::look_at_disk(home.sanctum.store());
    assert_eq!(more().await.as_str(), "storage_depleted");

    let stopped = home.aqua.stop(stop(&home, &me, thread).await).await;
    assert!(matches!(stopped, Ok(ThreadStopAnswer::Stopped { .. })));
    assert_eq!(carried.await, Exit::Done);
    let brain = home.runs.view(home.runs.started()[0].run).unwrap();
    assert_eq!(brain.state, RunState::Ended(RunEnd::Stopped));
    assert_eq!(read(&home, &me, thread).await, lines(STOPPED));
}

/// A home in a file, and the turn of a message its brain answers at once,
/// which nobody carries on yet.
async fn asked() -> (Home, Kept, Caller, ThreadId, BoxFuture<'static, Exit>) {
    let (home, kept) = live_in_a_file(Scripted::default().then(ended(&says("Hello."))));
    let (me, _) = signs_in(&home, &alice()).await;
    let thread = say(&home, &me, "Hi").await;
    let carried = home.carried().unwrap();
    (home, kept, me, thread, carried)
}

/// Fails unless `expected` is all that ever happened in `thread`. A home in a
/// file answers in its own time, so what it has is waited for.
async fn holds(home: &Home, me: &Caller, thread: ThreadId, expected: &[(u64, String)]) {
    let mut events = home.events(me, thread, None).await.unwrap();
    for expected in expected {
        assert_eq!(&in_a_word(events.next().await.unwrap()), expected);
    }
    let sent = home.send(me, "after", json!({ "body": "After" })).await;
    let MessageSendAnswer::Sent { seq, .. } = sent.unwrap();
    assert_eq!(Some(seq - 1), expected.last().map(|(last, _)| *last));
}

/// How often such a turn asks for its step: the last time as its reply is
/// written, and the time before as it is seen that its brain has answered.
async fn asks() -> usize {
    let (home, _kept, me, thread, carried) = asked().await;
    assert_eq!(carried.await, Exit::Done);
    holds(&home, &me, thread, &lines(ANSWERED)).await;
    home.steps.asked()
}

/// Goes on with `work` until `there` says so.
async fn until(work: &mut BoxFuture<'static, Exit>, there: oneshot::Receiver<()>) {
    tokio::select! {
        biased;
        there = there => there.unwrap(),
        done = work => panic!("{done:?} too early"),
    }
}

/// Asks `work` once, which waits.
async fn once<T>(work: &mut BoxFuture<'_, T>) {
    let asked = poll_fn(|cx| Poll::Ready(work.as_mut().poll(cx).is_pending()));
    assert!(asked.await);
}

#[tokio::test]
async fn whoever_is_gone_carries_nothing_on_though_what_they_asked_is_still_read() {
    let sees = asks().await - 2;
    let script = Scripted::default()
        .then(Ok(RunState::Running))
        .then(ended(&says("Hello.")));
    let (home, _kept) = live_in_a_file(script);
    let (me, _) = signs_in(&home, &alice()).await;
    let thread = say(&home, &me, "Hi").await;
    let (reads, goes_on) = home.steps.holds_up(sees);
    let mut carried = home.carried().unwrap();
    until(&mut carried, reads).await;
    // Its run is being looked at.
    drop(carried);
    say(&home, &me, "Still there?").await;
    let brain = home.runs.view(home.runs.started()[0].run).unwrap();
    assert_eq!(brain.state, RunState::Ended(RunEnd::Stopped));
    goes_on.send(()).unwrap();
    home.carry().await;
    let expected = [
        (1, "person: Hi"),
        (3, "person: Still there?"),
        (4, "Stopped"),
        (6, "aqua: Hello."),
        (7, "Answered"),
    ];
    holds(&home, &me, thread, &lines(expected)).await;
}

#[tokio::test]
async fn a_stop_that_waits_for_the_writer_with_the_reply_is_written_first() {
    let last = asks().await - 1;
    let (home, _kept, me, thread, mut carried) = asked().await;
    let admitted = stop(&home, &me, thread).await;
    let (seen, goes_on) = home.steps.holds_up(last - 1);
    until(&mut carried, seen).await;

    // The writer is at something else when the reply comes to be written.
    let ((is_busy, busy), (free, freed)) = (oneshot::channel(), mpsc::channel::<()>());
    let store = home.sanctum.store();
    let mut other: BoxFuture<'_, _> = Box::pin(store.write(Lane::Normal, move |_| {
        is_busy.send(()).unwrap();
        freed.recv().unwrap();
        Ok::<_, Refusal>(())
    }));
    once(&mut other).await;
    busy.await.unwrap();
    let mut asked = 0;
    poll_fn(|cx| {
        assert!(carried.as_mut().poll(cx).is_pending());
        asked += 1;
        if asked == 1 {
            goes_on.send(()).unwrap();
            Poll::Pending
        } else {
            // It has seen the answer, and waits for the writer.
            Poll::Ready(())
        }
    })
    .await;

    // So does something else, and then the stop.
    let changes = store.signal(arca::Head::new("aqua.thread.events"));
    let mut before: BoxFuture<'_, _> = Box::pin(store.write(Lane::Normal, move |_| {
        Ok::<_, Refusal>(changes.has_changed().unwrap())
    }));
    once(&mut before).await;
    let mut stopped = home.aqua.stop(admitted);
    once(&mut stopped).await;
    free.send(()).unwrap();

    let (other, stopped_before, stopped, carried) = tokio::join!(other, before, stopped, carried);
    other.unwrap();
    assert!(stopped_before.unwrap(), "the stop waited for its turn");
    assert!(matches!(stopped, Ok(ThreadStopAnswer::Stopped { .. })));
    assert_eq!(carried, Exit::Done);
    holds(&home, &me, thread, &lines(STOPPED)).await;
}

#[tokio::test]
async fn a_stop_that_comes_while_the_reply_is_being_written_is_first() {
    let last = asks().await - 1;
    let (home, _kept, me, thread, mut carried) = asked().await;
    let admitted = stop(&home, &me, thread).await;
    let (written, goes_on) = home.steps.holds_up(last);
    until(&mut carried, written).await;
    let mut stopped = home.aqua.stop(admitted);
    once(&mut stopped).await;
    goes_on.send(()).unwrap();
    let (stopped, carried) = tokio::join!(stopped, carried);
    assert!(matches!(stopped, Ok(ThreadStopAnswer::Stopped { .. })));
    assert_eq!(carried, Exit::Done);
    holds(&home, &me, thread, &lines(STOPPED)).await;
}

#[tokio::test]
async fn a_stop_that_is_refused_leaves_the_reply_to_land() {
    let last = asks().await - 1;
    let (home, _kept, me, thread, mut carried) = asked().await;
    let (tab, token) = signs_in(&home, &alice()).await;
    let admitted = stop(&home, &tab, thread).await;
    let people = home.sanctum.people();
    people.sign_out(&token, ORIGIN).await.unwrap();
    let (written, goes_on) = home.steps.holds_up(last);
    until(&mut carried, written).await;
    let mut stopped = home.aqua.stop(admitted);
    once(&mut stopped).await;
    goes_on.send(()).unwrap();
    let (stopped, carried) = tokio::join!(stopped, carried);
    assert_eq!(stopped.unwrap_err().class, Class::Unauthenticated);
    assert_eq!(carried, Exit::Done);
    holds(&home, &me, thread, &lines(ANSWERED)).await;
}

#[tokio::test]
async fn a_stop_from_another_session_ends_what_is_being_started_whoever_is_left() {
    let (home, _) = live(Scripted::default().then(Ok(RunState::Running)));
    let home = Arc::new(home);
    let (me, phone) = signs_in(&home, &alice()).await;
    let thread = say(&home, &me, "Hi").await;
    let (tab, laptop) = signs_in(&home, &alice()).await;
    let there = home.clone();
    let stops: Meanwhile = Box::new(move || {
        Box::pin(async move {
            let people = there.sanctum.people();
            people.sign_out(&phone, ORIGIN).await.unwrap();
            let stopped = there.aqua.stop(stop(&there, &tab, thread).await).await;
            assert!(matches!(stopped, Ok(ThreadStopAnswer::Stopped { .. })));
            // Nor is that session there when it is known what was started.
            people.sign_out(&laptop, ORIGIN).await.unwrap();
        })
    });
    home.meanwhile([Some(stops)]);
    home.carry().await;
    let brain = home.runs.view(home.runs.started()[0].run).unwrap();
    assert_eq!(brain.state, RunState::Ended(RunEnd::Stopped));
    let (me, _) = signs_in(&home, &alice()).await;
    assert_eq!(read(&home, &me, thread).await, lines(STOPPED));
}

#[tokio::test]
async fn what_a_revoked_chat_was_starting_is_ended_by_its_persons_stop() {
    let (home, teller) = live(Scripted::default().then(Ok(RunState::Running)));
    let (me, _) = signs_in(&home, &alice()).await;
    let (channel, chat) = chat(&home, &teller, &me).await;
    let thread = say(&home, &chat, "Hi").await;
    let home = Arc::new(home);
    let there = home.clone();
    let stops: Meanwhile = Box::new(move || {
        Box::pin(async move {
            testing::stop(&there.sanctum, channel, true).await;
            let stopped = there.aqua.stop(stop(&there, &me, thread).await).await;
            assert!(matches!(stopped, Ok(ThreadStopAnswer::Stopped { .. })));
        })
    });
    home.meanwhile([Some(stops)]);
    home.carry().await;
    let brain = home.runs.view(home.runs.started()[0].run).unwrap();
    assert_eq!(brain.state, RunState::Ended(RunEnd::Stopped));
}

#[tokio::test]
async fn a_stopped_turn_opens_nothing_in_a_home_that_is_opened_again() {
    let script = Scripted::default()
        .then(Ok(RunState::Running))
        .then(Ok(RunState::Running));
    let (home, mut kept) = live_in_a_file(script.clone());
    let (me, _) = signs_in(&home, &alice()).await;
    let thread = say(&home, &me, "Hi").await;
    let (goes_on, waits) = held_up();
    let (is_there, there) = oneshot::channel();
    let held: Meanwhile = Box::new(move || {
        Box::pin(async move {
            is_there.send(()).unwrap();
            waits.unwrap()().await;
        })
    });
    home.meanwhile([Some(held)]);
    let mut carried = home.carried().unwrap();
    until(&mut carried, there).await;
    let admitted = stop(&home, &me, thread).await;
    let stopped = home.aqua.stop(admitted).await.unwrap();
    let ThreadStopAnswer::Stopped { turn } = stopped else {
        panic!("it was going on")
    };
    let person = me.person().unwrap();
    let refuses = async |home: &Home| {
        for fence in 1..=6 {
            let step = TurnClaim::new(turn, Generation::new(fence).unwrap(), person, None);
            assert_eq!(home.fetches(&Caller::Turn(step)).await, Err(Class::Stale));
        }
        let [brain] = &script.started()[..] else {
            panic!("only the brain runs")
        };
        let state = script.view(brain.run).unwrap().state;
        assert_eq!(state, RunState::Ended(RunEnd::Stopped));
    };
    refuses(&home).await;

    // The home closes before anyone heard which run was started.
    drop((carried, goes_on));
    kept.closes().await;
    drop(home);
    let (home, lease) = opened(&kept.folder, script.clone());
    kept.lease = Some(lease);
    // The opening takes up every turn that was left, and this is none.
    aqua::testkit::recovers(&home.aqua).await;
    refuses(&home).await;
}
