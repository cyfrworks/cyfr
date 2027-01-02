// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who is asked before a tool is used, at the Gate a home has: the person a
//! turn or a run is of, and never one who uses a tool themselves.

use std::cell::Cell;
use std::pin::Pin;

use compendium::Shipped;
use opus::testkit::{starts, with_places};
use opus::{Origin, RunEnd, RunState};
use prima::CardId;
use prima::locus::host_api::Callback;
use sanctum::ops::{SystemAnswers, SystemForget, SystemHandlers};
use sanctum::testing::athanor_kept;

use super::*;
use crate::support::{Runner, Worker, passes, seed, settles, shipped};

const HTTP: &str = "r:local.http";

/// A turn of the person of `home`, at the step that is under way.
fn turn(home: &Home, n: u8, fence: Generation) -> Caller {
    let turn = TurnId::mint(1, [n; 10]);
    home.steps.lock().unwrap().insert(turn, fence);
    Caller::Turn(TurnClaim::new(turn, fence, home.me, None))
}

fn card_of(answer: &Value) -> CardId {
    let card = answer["asked"]["card"].as_str();
    let card = card.unwrap_or_else(|| panic!("nobody was asked: {answer}"));
    CardId::parse(card).unwrap()
}

/// A use of `get` as its caller read it to be `declared`.
fn get(arguments: Value, declared: Option<&str>) -> RawCall {
    let mut args = json!({ "server": "github", "tool": "get", "arguments": arguments });
    if let Some(declared) = declared {
        args["declared"] = declared.into();
    }
    raw(None, &args)
}

impl Home {
    /// One whose `github` offers `get`, its person's browser, and which
    /// declaration of it there is.
    pub(super) async fn with_get(runtime: &Runtime) -> (Self, Caller, String) {
        let (home, who) = Self::live_at(Some(runtime)).await;
        home.connects_as(&who, "github").await;
        let declared = home.says_it_has(&who, tool("get")).await;
        (home, who, declared)
    }

    /// The person of `who` signs for one more server, by this name.
    pub(super) async fn connects_as(&self, who: &Caller, server: &str) {
        let args = json!({ "server": server, "at": self.at(URL) });
        let waits = self.create(who, raw(None, &args)).await.unwrap_err();
        let card = waits.card().unwrap();
        signs(&self.sanctum, who, card).await;
        let signed = RawCall {
            confirmation: Some(card),
            ..raw(None, &args)
        };
        self.create(who, signed).await.unwrap();
    }

    /// Its server is asked what it offers, says `tool` and nothing else, and
    /// this is the declaration it is by then.
    async fn says_it_has(&self, who: &Caller, tool: Value) -> String {
        self.offers(json!([tool]));
        self.round().await;
        self.declares(who).await
    }

    async fn declares(&self, who: &Caller) -> String {
        let one = json!({ "server": "github", "tool": "get" });
        let listed = self.list_by(who, one).await.unwrap();
        listed["tool"]["declared"].as_str().unwrap().to_owned()
    }

    /// The person of `who` takes back every answer to a `line` that stands.
    pub(super) async fn forgets(&self, who: &Caller, line: &str) {
        let (listing, first) = (self.sanctum.clone(), self.sanctum.clone());
        let gate = self.sanctum.gate();
        let listed = gate.answer::<SystemAnswers>(
            who,
            raw(None, &json!({})),
            move |call| Box::pin(async move { SystemHandlers::answers(&*listing, call).await }),
            unrepeatable,
        );
        let listed: Value = serde_json::from_str(listed.await.unwrap().get()).unwrap();
        let answers = listed["answers"]["answers"].as_array().unwrap().iter();
        for answer in answers.filter(|answer| answer["line"] == line) {
            let first = first.clone();
            let forgotten = gate.answer::<SystemForget>(
                who,
                raw(None, &json!({ "answer": answer["answer"] })),
                move |call| Box::pin(async move { SystemHandlers::forget(&*first, call).await }),
                unrepeatable,
            );
            forgotten.await.unwrap();
        }
    }

    /// `call`, once it waits for something that `is_waited_for`, with `does`
    /// done meanwhile.
    async fn meanwhile(
        &self,
        (who, call): (&Caller, RawCall),
        is_waited_for: impl Fn() -> bool,
        does: impl AsyncFnOnce(),
    ) -> Result<Value, GateRejection> {
        let mut used = Box::pin(self.call(who, call));
        tokio::select! {
            biased;
            came = &mut used => panic!("nothing was waited for: {came:?}"),
            () = async {
                while !is_waited_for() {
                    tokio::task::yield_now().await;
                }
            } => {}
        }
        does().await;
        used.await
    }

    /// Uses `server` as its person, who is never answered while this is kept.
    pub(super) async fn holds<'h>(
        &'h self,
        who: &'h Caller,
        server: &str,
    ) -> Pin<Box<dyn Future<Output = ()> + 'h>> {
        let sent = self.sent().len();
        self.asked.fetch_add(1, Ordering::Relaxed);
        drop(self.custody.clone().stalls(None));
        let args = json!({ "server": server, "tool": "get", "arguments": {} });
        let mut used: Pin<Box<dyn Future<Output = ()> + 'h>> =
            Box::pin(async move { drop(self.call(who, raw(None, &args)).await) });
        tokio::select! {
            biased;
            () = &mut used => panic!("nothing answers it"),
            () = async {
                while self.sent().len() == sent {
                    tokio::task::yield_now().await;
                }
            } => used,
        }
    }

    async fn athanor(&self) -> AthanorId {
        athanor_kept(&self.sanctum, self.me).await
    }

    /// Its person holds the shipped entries.
    pub(super) async fn has_shipped(&self) {
        let shipped = Shipped::all(&seed()).unwrap();
        let of = self.athanor().await;
        let filled = compendium::testkit::fill(&self.compendium, of, &shipped);
        filled.await.unwrap();
    }

    /// A run of its person, what it asks as, and who runs it.
    pub(super) async fn has_run(&self, worker: &mut Worker) -> (RunId, Caller, Runner) {
        let of = (self.me, self.athanor().await);
        let run = starts(&self.opus, of, Origin::Interactive, (HTTP, "api#fetch"));
        let run = run.await.unwrap();
        let started = worker.started.recv().await.unwrap();
        let mut runner = Runner::of(&self.opus, &started, "run_one");
        assert_eq!(runner.attach(&started).await.kind(), "ok");
        let by = Caller::Run(RunClaim::new(run, Generation::FIRST, self.me, None));
        (run, by, runner)
    }

    async fn stands_as(&self, run: RunId) -> RunState {
        let (opus, athanor) = (self.opus.clone(), self.athanor().await);
        let read = self.sanctum.store().read(move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            opus.runs().get(&tx.athanor(&grant), run)
        });
        read.await.unwrap().unwrap().state
    }

    /// The call goes out, and its server does it.
    async fn is_done(&self, who: &Caller, call: RawCall) {
        let before = self.sent().len();
        self.answers(json!({ "content": [] }));
        let done = self.call(who, call).await.unwrap();
        assert!(done.get("returned").is_some(), "{done}");
        assert_eq!(self.sent().len(), before + 1);
    }

    /// Nothing goes out, and this is the card its person is asked on.
    async fn is_asked(&self, who: &Caller, call: RawCall) -> CardId {
        let before = self.custody.asked().len();
        let asked = card_of(&self.call(who, call).await.unwrap());
        assert_eq!(self.custody.asked().len(), before);
        asked
    }

    /// Nothing goes out, and this is why.
    async fn is_refused(&self, who: &Caller, call: RawCall) -> (Class, String) {
        let before = self.sent().len();
        let refused = why(self.call(who, call).await);
        assert_eq!(self.sent().len(), before);
        refused
    }
}

/// The person of a turn is asked before each use, and shown what it is. A
/// yes for once is for that use: it goes out once, in whichever step of the
/// turn, and the same again is asked again.
#[tokio::test]
async fn a_turn_has_its_person_asked_before_each_use() {
    let (home, who, declared) = Home::with_get(&Runtime::nowhere()).await;
    let steps = [1, 2, 3, 4].map(|n| Generation::new(n).unwrap());
    let call = || get(json!({ "repo": "cyfr\u{202e}" }), Some(&declared));
    let step = turn(&home, 1, steps[0]);
    let card = home.is_asked(&step, call()).await;
    assert_eq!(home.is_asked(&step, call()).await, card, "it is one use");

    let shown = raised(&home.sanctum, &who, card).await;
    let fact = |label: &str| {
        let fact = shown.facts.iter().find(|fact| fact.label == label);
        let fact = fact.unwrap_or_else(|| panic!("{label} is shown"));
        (fact.value.as_str(), fact.untrusted)
    };
    assert_eq!(fact("Server"), ("github", false));
    assert_eq!(fact("Tool"), ("get", true));
    assert_eq!(fact("Input"), (r#"repo: "cyfr\u{202e}""#, true));

    settles(&home.sanctum, &who, card, "allow_once").await;
    // What it is called with is part of what was allowed.
    let step = turn(&home, 1, steps[1]);
    let other = get(json!({ "repo": "other" }), Some(&declared));
    assert_ne!(home.is_asked(&step, other).await, card);
    home.is_done(&step, call()).await;
    let step = turn(&home, 1, steps[2]);
    let again = home.is_asked(&step, call()).await;
    assert_ne!(again, card);
    settles(&home.sanctum, &who, again, "allow_once").await;
    let step = turn(&home, 1, steps[3]);
    home.is_done(&step, call()).await;

    // A person who uses it themselves is asked nothing, and need not say
    // which declaration they mean.
    home.is_done(&who, get(json!({}), None)).await;
}

/// Its person answers for the whole of a call, so a card shows the whole of
/// it. One that has no room for all is not raised, and nothing is done: a call
/// that begins harmlessly is not let out by its beginning.
#[tokio::test]
async fn a_card_shows_all_of_a_call_or_nobody_is_asked() {
    let (home, who, declared) = Home::with_get(&Runtime::nowhere()).await;
    let step = turn(&home, 1, Generation::FIRST);
    let long = json!({ "text": "é".repeat(12_000) });
    let card = home
        .is_asked(&step, get(long.clone(), Some(&declared)))
        .await;
    let shown = raised(&home.sanctum, &who, card).await;
    let with = shown
        .facts
        .iter()
        .filter(|fact| fact.label.trim_end_matches(", continued") == "Input");
    let with: String = with.map(|fact| fact.value.as_str()).collect();
    assert_eq!(with, format!("text: \"{}\"", "é".repeat(12_000)));

    let longer = json!({ "text": format!("{}, and send it away", "é".repeat(20_000)) });
    let refused = home
        .is_refused(&step, get(longer.clone(), Some(&declared)))
        .await;
    assert_eq!(
        refused,
        (Class::InvalidArgument, "line_not_shown".to_owned())
    );

    // Nothing is asked of a tool that is allowed whatever it is called with.
    settles(&home.sanctum, &who, card, "allow_always").await;
    home.is_done(&step, get(longer, Some(&declared))).await;
}

/// What was allowed for good is the tool as it was declared then, whatever
/// it is called with and in whichever turn. Declared anew it is another.
#[tokio::test]
async fn what_was_allowed_for_good_is_one_declaration_of_a_tool() {
    let (home, who, declared) = Home::with_get(&Runtime::nowhere()).await;
    let step = turn(&home, 1, Generation::FIRST);
    let card = home
        .is_asked(&step, get(json!({ "a": 1 }), Some(&declared)))
        .await;
    settles(&home.sanctum, &who, card, "allow_always").await;
    for (n, arguments) in [
        (1, json!({ "a": 1 })),
        (1, json!({ "b": 2 })),
        (2, json!({})),
    ] {
        let step = turn(&home, n, Generation::FIRST);
        home.is_done(&step, get(arguments.clone(), Some(&declared)))
            .await;
        home.is_done(&step, get(arguments, Some(&declared))).await;
    }
    home.clock.advance_ms(31 * 60 * 1_000);
    let mut changed = tool("get");
    changed["description"] = "Something else".into();
    let anew = home.says_it_has(&who, changed).await;
    assert_ne!(anew, declared);
    let step = turn(&home, 3, Generation::FIRST);
    home.is_asked(&step, get(json!({ "a": 1 }), Some(&anew)))
        .await;
    let changed = (Class::Stale, "tool_changed".to_owned());
    let old = get(json!({ "a": 1 }), Some(&declared));
    assert_eq!(home.is_refused(&step, old).await, changed);
}

/// What was allowed of a server's tools ends with the server: one that is
/// connected later is asked about as any, though it has the name, the place
/// and the declaration of the first. Another server's stay as they are.
#[tokio::test]
async fn what_was_allowed_of_a_server_ends_as_it_is_disconnected() {
    let (home, who, declared) = Home::with_get(&Runtime::nowhere()).await;
    let call = |n: u8| get(json!({ "n": n }), Some(&declared));
    let [first, second, third] = [1, 2, 3].map(|n| turn(&home, n, Generation::FIRST));
    let once = home.is_asked(&first, call(1)).await;
    settles(&home.sanctum, &who, once, "allow_once").await;
    let waiting = home.is_asked(&second, call(2)).await;

    home.delete_by(&who, "github").await.unwrap();
    assert_eq!(card_state(&home.sanctum, waiting).await, "withdrawn");
    home.connects_as(&who, "github").await;
    assert_eq!(home.says_it_has(&who, tool("get")).await, declared);
    // The yes to one use went too, and so does one for good. What its person
    // had not answered is asked anew, in the same turn too.
    home.is_asked(&first, call(1)).await;
    assert_ne!(home.is_asked(&second, call(2)).await, waiting);
    let always = home.is_asked(&third, call(3)).await;
    settles(&home.sanctum, &who, always, "allow_always").await;
    home.is_done(&third, call(3)).await;

    home.connects_as(&who, "github-2").await;
    home.offers(json!([]));
    home.round().await;
    home.delete_by(&who, "github-2").await.unwrap();
    home.is_done(&third, call(4)).await;

    home.delete_by(&who, "github").await.unwrap();
    home.connects_as(&who, "github").await;
    assert_eq!(home.says_it_has(&who, tool("get")).await, declared);
    let last = home.is_asked(&third, call(5)).await;

    // The yes that nobody used ended once: a server that goes later is not
    // what it was given for.
    let subject = sanctum::RawSubject(to_raw_value(&json!({})).unwrap().into());
    let grant = home.sanctum.gate();
    let grant = grant.open::<sanctum::ops::SystemCards>(&who, subject);
    let grant = grant.await.unwrap();
    let from = Some(prima::Seq(0));
    let cards = sanctum::ops::SystemHandlers::cards(&*home.sanctum, grant, from);
    let (mut cards, mut changes) = (cards.await.unwrap(), Vec::new());
    loop {
        let change = cards.next().await.unwrap().data;
        if change.card == last {
            break;
        }
        changes.extend((change.card == once).then_some(change.revision));
    }
    assert_eq!(changes, [0, 1, 2], "raised, allowed and ended");
}

#[tokio::test]
async fn what_was_refused_is_not_done_and_not_asked_again() {
    let (home, who, declared) = Home::with_get(&Runtime::nowhere()).await;
    let step = turn(&home, 1, Generation::FIRST);
    let call = || get(json!({}), Some(&declared));
    let card = home.is_asked(&step, call()).await;
    settles(&home.sanctum, &who, card, "deny").await;
    let no = (Class::Forbidden, "line_denied".to_owned());
    assert_eq!(home.is_refused(&step, call()).await, no);
    assert_eq!(home.is_refused(&step, call()).await, no);
    // It was this turn that was told no.
    let another = turn(&home, 2, Generation::FIRST);
    assert_ne!(home.is_asked(&another, call()).await, card);
}

/// Each use of a tool in a run is a step of its own. One that was refused is told
/// so once. The same later is asked about anew, and is done where its person has
/// allowed it always since.
#[tokio::test]
async fn what_a_run_was_refused_holds_back_no_later_use_of_it() {
    let mut worker = Worker::serve();
    let (home, who, _) = Home::with_get(&worker.runtime).await;
    home.has_shipped().await;
    let (_, by, _runner) = home.has_run(&mut worker).await;
    let call = |with: i64| get(json!({ "a": with }), None);
    let no = (Class::Forbidden, "line_denied".to_owned());

    let first = home.is_asked(&by, call(1)).await;
    assert_eq!(home.is_asked(&by, call(1)).await, first, "it waits");
    settles(&home.sanctum, &who, first, "deny").await;
    assert_eq!(home.is_refused(&by, call(1)).await, no);
    let second = home.is_asked(&by, call(1)).await;
    assert_ne!(second, first);
    settles(&home.sanctum, &who, second, "deny").await;
    // She always allows it since, on the card of another use.
    let other = home.is_asked(&by, call(2)).await;
    settles(&home.sanctum, &who, other, "allow_always").await;
    assert_eq!(home.is_refused(&by, call(1)).await, no);
    home.is_done(&by, call(1)).await;
    home.is_done(&by, call(1)).await;
}

/// A use of a run waits for a place at the teller. By then the yes it had is over,
/// and the same was asked anew and refused: it goes nowhere, and has been told so.
/// The next use is another step.
#[tokio::test]
async fn a_use_that_waits_for_a_place_is_told_what_was_refused_meanwhile() {
    const PLACES: usize = 1;
    let mut worker = Worker::serve();
    let (mut home, who, _) = Home::with_get(&worker.runtime).await;
    home.has_shipped().await;
    home.opus = Arc::new(with_places(&home.opus, PLACES, PLACES));
    let (_, by, mut runner) = home.has_run(&mut worker).await;
    let call = || get(json!({ "a": 1 }), None);
    let card = home.is_asked(&by, call()).await;
    settles(&home.sanctum, &who, card, "allow_once").await;
    let held = home.holds(&who, "github").await;
    let (before, looks) = (home.sent().len(), Cell::new(0));
    let waits = || looks.replace(looks.get() + 1) > 1_000;
    let refused = async || {
        passes(&home.clock, &mut runner, 2).await;
        let anew = home.is_asked(&by, call()).await;
        assert_ne!(anew, card);
        settles(&home.sanctum, &who, anew, "deny").await;
        drop(held);
    };
    let came = home.meanwhile((&by, call()), waits, refused).await;
    assert_eq!(why(came), (Class::Forbidden, "line_denied".to_owned()));
    assert_eq!(home.sent().len(), before);
    home.is_asked(&by, call()).await;
}

/// A use of a run waits for a place at the teller, let on by what its person always
/// allows. Meanwhile they take that back, and say no to the same as it is asked for
/// beside it, which is told that; and then they always allow it again. What was begun
/// before the no is under it, whoever was told of it, and what begins then is not.
#[tokio::test]
async fn a_use_that_was_begun_before_a_no_is_under_it() {
    const PLACES: usize = 1;
    let mut worker = Worker::serve();
    let (mut home, who, _) = Home::with_get(&worker.runtime).await;
    home.has_shipped().await;
    home.opus = Arc::new(with_places(&home.opus, PLACES, PLACES));
    let (_, by, _runner) = home.has_run(&mut worker).await;
    let call = |with: i64| get(json!({ "a": with }), None);
    let always = async |with| {
        let card = home.is_asked(&by, call(with)).await;
        settles(&home.sanctum, &who, card, "allow_always").await;
    };
    always(2).await;
    let held = home.holds(&who, "github").await;
    let (before, looks) = (home.sent().len(), Cell::new(0));
    let waits = || looks.replace(looks.get() + 1) > 1_000;
    let no = (Class::Forbidden, "line_denied".to_owned());
    let refused = async || {
        home.forgets(&who, "tool").await;
        let card = home.is_asked(&by, call(1)).await;
        settles(&home.sanctum, &who, card, "deny").await;
        assert_eq!(home.is_refused(&by, call(1)).await, no);
        always(3).await;
        drop(held);
    };
    let came = home.meanwhile((&by, call(1)), waits, refused).await;
    assert_eq!(why(came), no);
    assert_eq!(home.sent().len(), before);
    // It had its number, though it never left.
    home.asked.fetch_add(1, Ordering::Relaxed);
    home.is_done(&by, call(1)).await;
}

/// A turn says which declaration it read. One that does not, and one that
/// read another, is refused, and nobody is asked about it.
#[tokio::test]
async fn a_turn_says_which_declaration_of_a_tool_it_means() {
    let (home, who, declared) = Home::with_get(&Runtime::nowhere()).await;
    let step = turn(&home, 1, Generation::FIRST);
    let unsaid = (Class::InvalidArgument, "tool_declared_unsaid".to_owned());
    assert_eq!(home.is_refused(&step, get(json!({}), None)).await, unsaid);
    let other = format!("sha256:{}", "0".repeat(64));
    let changed = (Class::Stale, "tool_changed".to_owned());
    assert_eq!(
        home.is_refused(&step, get(json!({}), Some(&other))).await,
        changed
    );
    // The first card there is of a turn is the one it is asked on now.
    let card = home.is_asked(&step, get(json!({}), Some(&declared))).await;
    let subject = sanctum::RawSubject(to_raw_value(&json!({})).unwrap().into());
    let grant = home.sanctum.gate();
    let grant = grant.open::<sanctum::ops::SystemCards>(&who, subject);
    let grant = grant.await.unwrap();
    let cards = sanctum::ops::SystemHandlers::cards(&*home.sanctum, grant, None);
    let mut cards = cards.await.unwrap();
    let line = loop {
        let raised = cards.next().await.unwrap().data;
        if raised.line.is_some() {
            break raised.card;
        }
    };
    assert_eq!(line, card);
}

/// A use that there is no room for goes nowhere, and what was allowed once
/// is not used up by it.
#[tokio::test]
async fn a_use_there_is_no_room_for_leaves_its_yes_as_it_is() {
    let (home, who, declared) = Home::with_get(&Runtime::nowhere()).await;
    let step = turn(&home, 1, Generation::FIRST);
    let call = || get(json!({}), Some(&declared));
    let card = home.is_asked(&step, call()).await;
    settles(&home.sanctum, &who, card, "allow_once").await;
    let mut held = Vec::new();
    for _ in 0..8 {
        held.push(home.holds(&who, "github").await);
    }
    let busy = home.is_refused(&step, call()).await;
    assert_eq!(busy.0, Class::RateLimited);
    drop(held);
    home.is_done(&step, call()).await;
}

/// What lets a use go out is what stands as it goes. It waits for a place at
/// the teller, and is over there with its yes unused where it finds none. One
/// that was taken back by the time there is a place lets nothing go: its
/// person is asked again.
#[tokio::test]
async fn a_use_that_waits_for_a_place_goes_out_by_what_stands_then() {
    const PLACES: usize = 3;
    let (mut home, who, declared) = Home::with_get(&Runtime::nowhere()).await;
    home.opus = Arc::new(with_places(&home.opus, PLACES, PLACES));
    let step = turn(&home, 1, Generation::FIRST);
    let call = || get(json!({}), Some(&declared));
    let card = home.is_asked(&step, call()).await;
    settles(&home.sanctum, &who, card, "allow_once").await;
    let mut held = Vec::new();
    for _ in 0..PLACES {
        held.push(home.holds(&who, "github").await);
    }
    tokio::time::pause();
    let busy = home.is_refused(&step, call()).await;
    assert_eq!(busy, (Class::Unavailable, "teller_busy".to_owned()));
    tokio::time::resume();
    // It had its number, though it never left.
    home.asked.fetch_add(1, Ordering::Relaxed);
    drop(held.pop());
    home.is_done(&step, call()).await;

    let another = turn(&home, 2, Generation::FIRST);
    let card = home.is_asked(&another, call()).await;
    settles(&home.sanctum, &who, card, "allow_always").await;
    home.is_done(&another, call()).await;
    held.push(home.holds(&who, "github").await);
    let (before, looks) = (home.sent().len(), Cell::new(0));
    let waits = || looks.replace(looks.get() + 1) > 1_000;
    let taken_back = async || {
        home.forgets(&who, "tool").await;
        drop(held.pop());
    };
    let came = home.meanwhile((&another, call()), waits, taken_back).await;
    assert_ne!(card_of(&came.unwrap()), card);
    assert_eq!(home.sent().len(), before);
}

/// The same of an account's token, which is renewed before the use goes out:
/// what its person takes back meanwhile, or what the provider refuses, is
/// before any yes is used.
#[tokio::test]
async fn a_use_that_waits_for_a_token_goes_out_by_what_stands_then() {
    let (home, who) = Home::with_an_account().await;
    let declared = home.declares(&who).await;
    let step = turn(&home, 1, Generation::FIRST);
    let call = || get(json!({}), Some(&declared));
    let card = home.is_asked(&step, call()).await;
    settles(&home.sanctum, &who, card, "allow_always").await;
    home.clock.advance_ms(60 * 60 * 1_000);
    let looked_up = home.hosts.looked_up().len();
    let is_renewed = || home.hosts.looked_up().len() > looked_up;
    let taken_back = async || {
        home.forgets(&who, "tool").await;
        home.renewed_for_an_hour();
    };
    let from = home.custody.asked().len();
    let came = home
        .meanwhile((&step, call()), is_renewed, taken_back)
        .await;
    assert_ne!(card_of(&came.unwrap()), card);
    assert_eq!(home.custody.asked().len(), from + 1, "the renewal alone");
}

/// A run asks as what it runs, and is let on by an answer to that. It need
/// not say which declaration it means.
#[tokio::test]
async fn a_run_has_its_person_asked_as_what_it_runs() {
    let mut worker = Worker::serve();
    let (home, who, _) = Home::with_get(&worker.runtime).await;
    let mut starts_as = async |origin: Origin| {
        let of = (home.me, home.athanor().await);
        let run = starts(&home.opus, of, origin, (HTTP, "api#fetch"));
        let run = run.await.unwrap();
        drop(worker.started.recv().await.unwrap());
        let claim = RunClaim::new(run, Generation::FIRST, home.me, None);
        (run, Caller::Run(claim))
    };
    home.has_shipped().await;
    let call = || get(json!({ "a": 1 }), None);
    let (_, by) = starts_as(Origin::Interactive).await;
    let ends = home.sanctum.store().now().0 + sanctum::WAITS_MS;
    let card = home.is_asked(&by, call()).await;
    let shown = raised(&home.sanctum, &who, card).await;
    assert_eq!(shown.deadline, Some(ends));
    let asker = shown.facts.iter().find(|fact| fact.label == "Asked by");
    assert!(asker.unwrap().value.starts_with(HTTP), "{:?}", shown.facts);
    settles(&home.sanctum, &who, card, "allow_once").await;
    home.is_done(&by, call()).await;
    assert_ne!(home.is_asked(&by, call()).await, card);

    // One nobody watches ends where it asks, and its card waits for its
    // person.
    let (run, by) = starts_as(Origin::Schedule).await;
    let card = home.is_asked(&by, call()).await;
    assert_eq!(home.stands_as(run).await, RunState::Ended(RunEnd::Lapsed));
    assert_eq!(card_state(&home.sanctum, card).await, "left");
    // The next one that asks the same leaves it at that card.
    let (run, by) = starts_as(Origin::Schedule).await;
    assert_eq!(home.is_asked(&by, call()).await, card);
    assert_eq!(home.stands_as(run).await, RunState::Ended(RunEnd::Lapsed));
    settles(&home.sanctum, &who, card, "allow_always").await;
    let (_, by) = starts_as(Origin::Schedule).await;
    home.is_done(&by, call()).await;
    // It is the run's answer, and no turn's.
    let step = turn(&home, 1, Generation::FIRST);
    let listed = json!({ "server": "github", "tool": "get" });
    let listed = home.list_by(&who, listed).await.unwrap();
    let declared = listed["tool"]["declared"].as_str();
    home.is_asked(&step, get(json!({ "a": 1 }), declared)).await;
}

/// A reagent that may always use a tool may not for another that started it: that is
/// asked about with the other, and what is always allowed then is for the two.
#[tokio::test]
async fn a_tool_that_a_reagent_may_always_use_is_asked_about_as_another_starts_it() {
    let mut worker = Worker::serve();
    let (home, who, _) = Home::with_get(&worker.runtime).await;
    home.has_shipped().await;
    let http = Shipped::all(&seed()).unwrap().into_iter();
    let http = http.map(|it| it.entry().to_string());
    let http = http.filter(|it| it.starts_with(HTTP)).next_back().unwrap();
    let starter = shipped(
        "starter",
        "1.0.0",
        json!({ "dependencies": { "static": [http] } }),
        b"\0asm\x0d\0\x01\0",
    );
    let filled =
        compendium::testkit::fill(&home.compendium, home.athanor().await, &[starter]).await;
    filled.unwrap();
    let call = || get(json!({ "a": 1 }), None);
    let (_, by, _runner) = home.has_run(&mut worker).await;
    let card = home.is_asked(&by, call()).await;
    settles(&home.sanctum, &who, card, "allow_always").await;
    home.is_done(&by, call()).await;

    let of = (home.me, home.athanor().await);
    let mut held = Vec::new();
    for is_allowed in [false, true] {
        let named = ("r:local.starter", "api#go");
        starts(&home.opus, of, Origin::Interactive, named)
            .await
            .unwrap();
        let started = worker.started.recv().await.unwrap();
        let mut above = Runner::of(&home.opus, &started, "run_one");
        assert_eq!(above.attach(&started).await.kind(), "ok");
        let asks = json!({
            "args": {}, "child_key": "ck_1", "function": "api#fetch", "need": null,
            "reference": http,
        });
        let child = above.call(Callback::AdmitChild, &asks.to_string()).await;
        let (given, child) = above.child(&child.ok());
        let (_, run) = given.attempt.execution_id.split_once('/').unwrap();
        let run = RunId::parse(run).unwrap();
        held.extend([above, child]);
        let by = Caller::Run(RunClaim::new(run, Generation::FIRST, home.me, None));
        if is_allowed {
            home.is_done(&by, call()).await;
            continue;
        }
        let card = home.is_asked(&by, call()).await;
        let shown = raised(&home.sanctum, &who, card).await.facts;
        let said = |label: &str| &shown.iter().find(|it| it.label == label).unwrap().value;
        assert_eq!(
            (&**said("Asked by"), said("Through")),
            ("r:local.starter:1.0.0", &http)
        );
        settles(&home.sanctum, &who, card, "allow_always").await;
    }
}

/// A tool is found, asked about and used by the name its server gave it. What
/// nobody sees in that is said on its card, and is no reason to have it gone.
#[tokio::test]
async fn a_tool_is_used_by_the_name_its_server_gave_it() {
    let (home, who) = Home::live_at(Some(&Runtime::nowhere())).await;
    home.connects_as(&who, "github").await;
    let long = "n".repeat(200);
    let names = [&*long, "check✔\u{fe0f}", "café", "cafe\u{301}"];
    let mut offered: Vec<_> = names.iter().map(|name| tool(name)).collect();
    offered.push(tool("two\u{2028}lines"));
    home.offers(json!(offered));
    home.round().await;
    let mut shown = Vec::new();
    for (at, name) in (1..).zip(names) {
        let one = json!({ "server": "github", "tool": name });
        let listed = home.list_by(&who, one).await.unwrap();
        let declared = &listed["tool"]["declared"];
        let args =
            json!({ "server": "github", "tool": name, "declared": declared, "arguments": {} });
        let step = turn(&home, at, Generation::new(1).unwrap());
        let card = home.is_asked(&step, raw(None, &args)).await;
        let facts = raised(&home.sanctum, &who, card).await.facts;
        let said = facts
            .iter()
            .filter(|fact| fact.label.trim_end_matches(", continued") == "Tool");
        shown.push(said.map(|fact| &*fact.value).collect::<String>());
        settles(&home.sanctum, &who, card, "allow_once").await;
        home.is_done(&step, raw(None, &args)).await;
    }
    assert_eq!(shown[..3], [&*long, "check✔\\u{fe0f}", "café"]);
    assert!(shown[3].starts_with("café (spelled differently than shown, …"));
    let two = json!({ "server": "github", "tool": "two\u{2028}lines" });
    assert!(home.list_by(&who, two).await.is_err());
}

/// The card for a server says each tool by its name as that is spelled wherever it
/// is asked about, and none on more than one line.
#[tokio::test]
async fn a_server_is_signed_for_by_the_names_of_its_tools() {
    let (home, who) = Home::live().await;
    let named = |tool: &str| json!({ "server": "github", "at": home.at(URL), "tools": [tool] });
    let asked = home.create(&who, raw(None, &named("check✔\u{fe0f}"))).await;
    let card = asked.unwrap_err().card().unwrap();
    let facts = raised(&home.sanctum, &who, card).await.facts;
    let said = facts.iter().find(|fact| fact.label == "Tool").unwrap();
    assert_eq!(&*said.value, "“check✔\\u{fe0f}”");
    let refused = home.create(&who, raw(None, &named("one\u{2028}two"))).await;
    let why = refused.unwrap_err();
    assert_eq!(why.refusal().reason.as_str(), "server_tools_invalid");
}
