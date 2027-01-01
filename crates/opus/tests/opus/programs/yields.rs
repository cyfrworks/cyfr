// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is at nothing gives its place at the teller to a session that finds
//! none, and is begun anew when it is next used. What is at something gives
//! it to nobody: whether a turn has it, or it does something of its own.

use std::collections::VecDeque;
use std::time::Duration;

use opus::testkit::programs::brain::FakeBrain;
use opus::{Brain, BrainPosted, BrainStart};
use prima::teller::CredentialKind;
use sanctum::testing::renews;

use super::brain::{COMMAND, going_on, hears, saying, thinker, thread};
use super::shown::{MINUTE_MS, elsewhere, key, rests, shown};
use super::teller::secret;
use super::*;
use crate::support::stops;

/// How many places one person has here, and the home.
const PLACES: u8 = 3;

const NO_PLACE: &str =
    "The session has ended. Too many programs that use a credential are open. Close one first.";
const MADE_ROOM: &str = "It was closed to make room for other work.";

/// The same thread's next turn, on the session its brain has.
fn again(n: u8) -> BrainStart {
    BrainStart {
        thread: thread(n),
        ..going_on("session-1", &[])
    }
}

/// Whether `brain` does its work.
async fn works(brain: &mut Brain, id: &str) {
    assert_eq!(brain.post(saying(id, "Hi.")).await, Ok(BrainPosted::Taken));
    hears(brain).await;
    hears(brain).await;
}

/// What a brain is at though no turn has it.
#[derive(Debug, Clone, Copy, PartialEq)]
enum At {
    /// Something of its own runs.
    Runs,
    /// It began something by itself while it rested.
    Woke,
    /// It said something the turn that left it did not read.
    Said,
}

impl At {
    const ALL: [Self; 3] = [Self::Runs, Self::Woke, Self::Said];
}

/// What a program does that says something nobody reads at once: it does its
/// work before it says that it was given the answer it waited for.
fn says_first(told: &Value) -> Option<Vec<Value>> {
    let accepted = json!({ "t": "accepted", "id": told["id"] });
    if told["t"] == "post" && told["id"] == "ask" {
        let asks = json!({ "t": "ask", "ask": "k", "name": "files", "arguments": {} });
        return Some(vec![accepted, asks]);
    }
    let says = json!({ "t": "said", "message": "m", "text": "Three files." });
    let rests = json!({ "t": "idle", "answered": ["ask"], "stop": "end_turn" });
    (told["t"] == "answer").then(|| vec![says, rests, accepted])
}

impl Home {
    /// One whose person has a program they think with that is shown their
    /// credential, and few places for such.
    async fn with_few_places() -> (Self, FakeBrain) {
        let home = Self::showing(CredentialKind::ApiKey, thinker()).await;
        let few = usize::from(PLACES);
        let home = home.with_places(few, few);
        let brain = FakeBrain::scripted(&home.backends, COMMAND, says_first);
        (home, brain)
    }

    /// The same, who has a server of tools as well, which is shown it too.
    /// It was used, and nobody uses it now.
    async fn with_server_and_few_places() -> (Self, server::Told) {
        let (home, _) = Self::with_few_places().await;
        let told = server::Told::default();
        told.plays(&home);
        home.signs_for(&shown(server::server()), false).await;
        home.connects().await.unwrap();
        home.uses(json!({})).await.unwrap();
        (home, told)
    }

    /// The process that runs under `key`, if one does.
    fn process_under(&self, key: &str) -> Option<String> {
        let running = self.backends.running().into_iter();
        let mut its = running.filter(|(_, it)| it.process.key == key);
        its.next().map(|(process, _)| process)
    }

    /// The process of the thread `n`'s brain, if one runs.
    fn process_of(&self, n: u8) -> Option<String> {
        self.process_under(&thread(n).to_string())
    }

    async fn thinks_at(&self, turn: u8, n: u8) -> Result<Brain, Refusal> {
        self.thinks(&self.turn(turn, 1), elsewhere(n)).await
    }

    /// Has the thread `n` think, and leaves its brain to rest at something.
    async fn rests_at(&self, n: u8, at: At) {
        let mut brain = self.thinks_at(n, n).await.unwrap();
        works(&mut brain, "p").await;
        let process = self.process_of(n).unwrap();
        let says = |line| FakeBrain::says(&self.backends, &process, "", vec![line]);
        match at {
            At::Runs => {
                says(json!({ "t": "background", "on": ["npm run dev"] }));
                assert_eq!(hears(&mut brain).await, "goes on with npm run dev");
            }
            At::Said => {
                brain.post(saying("ask", "How many?")).await.unwrap();
                assert_eq!(hears(&mut brain).await, "calls files as k");
                let answered = brain.answer("k", "Three.".to_owned(), false).await;
                assert_eq!(answered, Ok(BrainPosted::Taken));
            }
            At::Woke => {}
        }
        assert_eq!(brain.rest().await, None);
        if at == At::Woke {
            says(json!({ "t": "woke" }));
            // The service hears that it waits for nothing any more.
            while self.backends.waits(&process) {
                tokio::task::yield_now().await;
            }
        }
    }

    /// The next turn of the thread `n` goes on with the very brain that was
    /// left at something, and finds that. No process of it was started since
    /// `before`.
    async fn finds(&self, turn: u8, n: u8, at: At, before: &str) -> Brain {
        let mut brain = self.thinks(&self.turn(turn, 1), again(n)).await.unwrap();
        assert_eq!(self.process_of(n).as_deref(), Some(before), "{at:?}");
        match at {
            At::Runs => assert_eq!(brain.background(), ["npm run dev"]),
            At::Woke => assert_eq!(hears(&mut brain).await, "woke"),
            At::Said => assert_eq!(hears(&mut brain).await, "said Three files."),
        }
        brain
    }

    /// Why the last session of the program `name` that ended did.
    async fn ended(&self, name: &str) -> Value {
        let listed = self.lists().await;
        let program = listed.iter().find(|it| it["program"] == name).unwrap();
        program["ended"][0]["reason"].clone()
    }

    /// Waits until as many sessions of the program `name` run as are said.
    pub(super) async fn until_open(&self, name: &str, count: usize) {
        loop {
            let listed = self.lists().await;
            let program = listed.iter().find(|it| it["program"] == name).unwrap();
            let sessions = program["sessions"].as_array().unwrap();
            let open = sessions.iter().filter(|it| it["state"] == "open").count();
            if open == count {
                return;
            }
        }
    }

    /// Has the thread `n` ask for a brain, which finds no place however long
    /// it waits.
    async fn finds_no_place(&self, n: u8, open: usize) {
        let mut wants = Box::pin(self.thinks_at(n, n));
        tokio::select! {
            _ = &mut wants => unreachable!("there is no place"),
            () = self.until_open("thinker", open + 1) => {}
        }
        // From here only the clock ends its wait.
        tokio::time::pause();
        let no = wants.await.unwrap_err();
        assert_eq!(no.message, NO_PLACE);
        tokio::time::resume();
    }
}

// --- Brains ---

/// A brain that rests gives its place up to one that has work, the one that
/// has rested the longest first, and is begun anew as its thread is next
/// used. One that has no place is left alone.
#[tokio::test]
async fn a_brain_that_rests_gives_its_place_to_one_with_work() {
    let (home, _) = Home::with_few_places().await;
    let _speaks = home.speaks();
    let mut plain = thinker();
    plain["program"] = "plain".into();
    home.signs_for(&plain, false).await;
    let start = BrainStart {
        program: "plain".to_owned(),
        ..elsewhere(20)
    };
    rests(home.thinks(&home.turn(20, 1), start).await.unwrap()).await;
    for n in 1..=PLACES {
        rests(home.thinks_at(n, n).await.unwrap()).await;
    }
    let before: Vec<_> = (1..=PLACES).map(|n| home.process_of(n).unwrap()).collect();

    let mut new = home.thinks_at(9, 9).await.unwrap();
    works(&mut new, "p").await;
    let all = usize::from(PLACES) + 1;
    home.backends.until_running(all).await;
    let there = |n: u8| home.process_of(n).as_ref() == before.get(usize::from(n) - 1);
    assert_eq!(home.process_of(1), None);
    assert!((2..=PLACES).all(there), "one was enough");
    assert_eq!(home.ended("thinker").await, MADE_ROOM);

    // Its thread goes on with another, for which the next one gives way.
    let mut first = home.thinks(&home.turn(10, 1), again(1)).await.unwrap();
    assert!(!first.began().unheard, "nothing was left to hear of it");
    works(&mut first, "p").await;
    home.backends.until_running(all).await;
    assert_eq!(home.process_of(2), None);
    assert!((3..=PLACES).all(there));
    assert!(home.process_of(20).is_some(), "it has no place to give");
}

/// What a turn has is ended for nobody: with nothing at rest whoever finds no
/// place is refused, once they waited. Of two who wait already as a brain
/// comes to rest, one has the place that it gives up.
#[tokio::test]
async fn a_brain_at_work_gives_its_place_to_nobody() {
    let (home, _) = Home::with_few_places().await;
    let _speaks = home.speaks();
    let mut at_work = Vec::new();
    for n in 1..=PLACES {
        at_work.push(home.thinks_at(n, n).await.unwrap());
    }
    let mut one = Box::pin(home.thinks_at(9, 9));
    let mut other = Box::pin(home.thinks_at(10, 10));
    let (has, waits) = tokio::select! {
        biased;
        has = &mut one => (has, other),
        has = &mut other => (has, one),
        () = async {
            home.until_open("thinker", usize::from(PLACES) + 2).await;
            rests(at_work.pop().unwrap()).await;
            std::future::pending::<()>().await;
        } => unreachable!("one of them has its place"),
    };
    at_work.push(has.unwrap());
    // From here only the clock ends its wait.
    tokio::time::pause();
    let no = waits.await.unwrap_err();
    assert_eq!(no.message, NO_PLACE);
    tokio::time::resume();
    for brain in &mut at_work {
        works(brain, "p").await;
    }
    assert_eq!(home.process_of(PLACES), None);
}

/// A thread's brain may be gone on with at the very moment it is to give way.
/// Wherever the two cross, the turn has that brain whole or another that is
/// begun anew, and the one place is given to one of the two who want it.
#[tokio::test]
async fn a_brain_that_is_gone_on_with_as_it_gives_way_is_whole_or_begun_anew() {
    let (home, _) = Home::with_few_places().await;
    let _speaks = home.speaks();
    let mut at_work = VecDeque::new();
    for n in 1..PLACES {
        at_work.push_back(home.thinks_at(n, n).await.unwrap());
    }
    rests(home.thinks_at(8, 8).await.unwrap()).await;
    let (mut went_on, mut began_anew) = (0, 0);
    for waits in 0_u8.. {
        let rested = home.process_of(8);
        let another = 100 + waits;
        let mut wants = Box::pin(home.thinks_at(another, another));
        let early = stops(&mut wants, usize::from(waits)).await;
        let is_last = early.is_some();
        let mut wants = Box::pin(async {
            match early {
                Some(done) => done,
                None => wants.await,
            }
        });
        let turn = home.turn(200, u64::from(waits) + 1);
        let mut goes_on = Box::pin(home.thinks(&turn, again(8)));
        // One of them has the place there is, and the other waits for one.
        let soon = Duration::from_millis(20);
        let (mut new, mut its) = tokio::select! {
            biased;
            its = &mut goes_on => {
                assert!(tokio::time::timeout(soon, &mut wants).await.is_err(), "{waits}");
                drop(at_work.pop_front());
                (wants.await.unwrap(), its.unwrap())
            }
            new = &mut wants => {
                assert!(tokio::time::timeout(soon, &mut goes_on).await.is_err(), "{waits}");
                drop(at_work.pop_front());
                (new.unwrap(), goes_on.await.unwrap())
            }
        };
        works(&mut new, "p").await;
        works(&mut its, "q").await;
        if home.process_of(8) == rested {
            went_on += 1;
        } else {
            began_anew += 1;
        }
        at_work.push_back(new);
        assert_eq!(its.rest().await, None);
        home.backends.until_running(usize::from(PLACES)).await;
        if is_last {
            break;
        }
    }
    assert!(went_on > 0 && began_anew > 0, "{went_on} {began_anew}");
}

/// A brain that something of its own runs in, that began something by itself
/// or that said something nobody read is at work, though it has rested the
/// longest: another gives way, and its thread's next turn finds all of it.
#[tokio::test]
async fn a_brain_that_is_at_something_gives_its_place_to_nobody() {
    for at in At::ALL {
        let (home, program) = Home::with_few_places().await;
        let _speaks = home.speaks();
        home.rests_at(1, at).await;
        for n in 2..=PLACES {
            rests(home.thinks_at(n, n).await.unwrap()).await;
        }
        let its = home.process_of(1).unwrap();
        let mut new = home.thinks_at(9, 9).await.unwrap();
        works(&mut new, "p").await;
        home.backends.until_running(usize::from(PLACES)).await;
        assert_eq!(home.process_of(2), None, "{at:?}");
        let starts = program.heard("start").len();
        home.finds(10, 1, at, &its).await;
        assert_eq!(program.heard("start").len(), starts, "{at:?}");
    }
}

/// Where each is at something, whoever finds no place is refused, and none
/// of them ends.
#[tokio::test]
async fn where_each_is_at_something_none_gives_way() {
    let (home, _) = Home::with_few_places().await;
    let _speaks = home.speaks();
    for (n, at) in (1..).zip(At::ALL) {
        home.rests_at(n, at).await;
    }
    let before: Vec<_> = (1..=PLACES).map(|n| home.process_of(n).unwrap()).collect();
    home.finds_no_place(9, usize::from(PLACES)).await;
    for ((n, at), its) in (1..).zip(At::ALL).zip(&before) {
        home.finds(10 + n, n, at, its).await;
    }
}

/// One whose own work is done is at nothing from then on, and gives way to
/// whoever waits already.
#[tokio::test]
async fn a_brain_whose_own_work_ends_gives_way_to_who_waits() {
    let (home, _) = Home::with_few_places().await;
    let _speaks = home.speaks();
    home.rests_at(1, At::Runs).await;
    let mut at_work = Vec::new();
    for n in 2..=PLACES {
        at_work.push(home.thinks_at(n, n).await.unwrap());
    }
    let mut wants = Box::pin(home.thinks_at(9, 9));
    tokio::select! {
        _ = &mut wants => unreachable!("there is no place"),
        () = home.until_open("thinker", usize::from(PLACES) + 1) => {}
    }
    let is_done = json!({ "t": "background", "on": [] });
    let process = home.process_of(1).unwrap();
    FakeBrain::says(&home.backends, &process, "", vec![is_done]);
    at_work.push(wants.await.unwrap());
    assert_eq!(home.ended("thinker").await, MADE_ROOM);
    for brain in &mut at_work {
        works(brain, "p").await;
    }
}

/// No renewal ends what is at something, and neither does a token that runs
/// out. Another thread shares what that was given, or is refused where nobody
/// may be given it any more, and the turn that goes on with it does so with
/// what it has.
#[tokio::test]
async fn an_account_that_is_renewed_or_runs_out_ends_no_brain_at_something() {
    for (at, runs_out) in At::ALL.into_iter().flat_map(|at| [(at, false), (at, true)]) {
        let home = Home::with_an_account(60, thinker()).await;
        let _ = FakeBrain::scripted(&home.backends, COMMAND, says_first);
        let _speaks = home.speaks();
        home.rests_at(1, at).await;
        let its = home.process_of(1).unwrap();
        if runs_out {
            home.clock.advance_ms(59 * MINUTE_MS);
        } else {
            renews(&home.sanctum, key()).await;
        }
        let other = home.thinks_at(2, 2).await;
        if runs_out {
            let no = other.unwrap_err();
            assert_eq!(no.reason.as_str(), "program_credential_run_out");
        } else {
            rests(other.unwrap()).await;
            assert_eq!(home.were_shown(), [(1, secret(1)), (1, secret(1))]);
        }
        home.finds(3, 1, at, &its).await;
    }
}

// --- Servers of tools ---

/// A server of tools that nobody uses gives its place up as well, once no
/// brain can. That is no fault of its program's, however often it happens,
/// and its next use starts it again and is answered.
#[tokio::test]
async fn a_server_nobody_uses_gives_its_place_to_a_brain() {
    let (home, told) = Home::with_server_and_few_places().await;
    let _speaks = home.speaks();
    let mut at_work = VecDeque::new();
    for n in 1..PLACES - 1 {
        at_work.push_back(home.thinks_at(n, n).await.unwrap());
    }
    // It has been at nothing for longer than the brain has.
    rests(home.thinks_at(8, 8).await.unwrap()).await;
    let its = home.process_under("mcp");
    at_work.push_back(home.thinks_at(9, 9).await.unwrap());
    assert_eq!(home.ended("thinker").await, MADE_ROOM);
    assert_eq!(home.process_under("mcp"), its);

    for nth in 1..=4 {
        let n = 10 + nth;
        let mut brain = home.thinks_at(n, n).await.unwrap();
        works(&mut brain, "p").await;
        at_work.push_back(brain);
        assert_eq!(home.ended("tools").await, MADE_ROOM);
        assert_eq!(told.greeted(), usize::from(nth));
        at_work.pop_front().unwrap().end().await;
        let said = home.uses(json!({ "nth": nth })).await.unwrap();
        assert_eq!(said, json!([{ "nth": nth }]));
        assert_eq!(told.greeted(), usize::from(nth) + 1);
    }
}

/// A server somebody waits for an answer of is at work, however long they do.
/// It gives way once they have it.
#[tokio::test]
async fn a_server_somebody_waits_on_gives_its_place_to_nobody() {
    let (home, told) = Home::with_server_and_few_places().await;
    let _speaks = home.speaks();
    let mut at_work = Vec::new();
    for n in 1..PLACES {
        at_work.push(home.thinks_at(n, n).await.unwrap());
    }
    let its = home.process_under("mcp").unwrap();
    let mut waits = Box::pin(home.uses(json!({ "do": "hold" })));
    let is_asked = |told: &server::Told| told.last()["params"]["arguments"]["do"] == "hold";
    tokio::select! {
        _ = &mut waits => unreachable!("nothing answers it"),
        () = told.until(is_asked) => {}
    }
    let asked = told.last();
    // That others are done with it is nothing to whoever waits.
    home.uses(json!({ "a": 1 })).await.unwrap();
    home.finds_no_place(8, at_work.len()).await;
    assert_eq!(home.process_under("mcp").as_ref(), Some(&its));

    let mut wants = Box::pin(home.thinks_at(9, 9));
    tokio::select! {
        _ = &mut wants => unreachable!("there is no place"),
        () = home.until_open("thinker", at_work.len() + 1) => {}
    }
    let answer = json!({ "jsonrpc": "2.0", "id": asked["id"],
        "result": { "content": ["at last"] } });
    let answer = Does::line(&answer.to_string());
    home.backends.has(&its, vec![answer]);
    let (said, new) = tokio::join!(waits, wants);
    assert_eq!(said.unwrap(), json!(["at last"]));
    works(&mut new.unwrap(), "p").await;
    assert_eq!(home.ended("tools").await, MADE_ROOM);
}

/// A server that is started for a use is there for that from its greeting on:
/// it is asked, and answers, before it gives its place to who waits already.
#[tokio::test]
async fn a_server_is_asked_what_it_was_started_for_before_it_ends() {
    let (home, told) = Home::with_server_and_few_places().await;
    let _speaks = home.speaks();
    let mut at_work = Vec::new();
    for n in 1..PLACES {
        at_work.push(home.thinks_at(n, n).await.unwrap());
    }
    home.thinks_at(8, 8).await.unwrap().end().await;
    home.backends.until_running(at_work.len()).await;
    told.greets_with(server::Greets::Never);
    let mut used = Box::pin(home.uses(json!({ "a": 1 })));
    tokio::select! {
        _ = &mut used => unreachable!("it was not greeted"),
        () = told.until(|told| told.greeted() == 2) => {}
    }
    let mut wants = Box::pin(home.thinks_at(9, 9));
    tokio::select! {
        _ = &mut wants => unreachable!("there is no place"),
        _ = &mut used => unreachable!("it was not greeted"),
        () = home.until_open("thinker", at_work.len() + 1) => {}
    }
    let its = home.process_under("mcp").unwrap();
    home.backends.has(&its, vec![told.greets_at_last()]);
    let (new, said) = tokio::join!(wants, used);
    assert_eq!(said.unwrap(), json!([{ "a": 1 }]));
    works(&mut new.unwrap(), "p").await;
    assert_eq!(told.greeted(), 2, "it was started once for it");
}

/// A brain may want the place of a server at any moment of a use of that. Either the server ends before anything of the use is sent, and that is
/// made of the next process, or it answers first. None is lost, or handed over
/// twice, and a server that is started for a use answers it before it ends.
#[tokio::test]
async fn a_use_that_crosses_the_end_of_its_server_is_answered_once() {
    let (home, told) = Home::with_server_and_few_places().await;
    let _speaks = home.speaks();
    let mut at_work = VecDeque::new();
    for n in 1..PLACES {
        at_work.push_back(home.thinks_at(n, n).await.unwrap());
    }
    let mut threads = (10..250).cycle();
    let (mut answered_first, mut ended_first, mut uses) = (0, 0, 0);
    for is_there in [true, false] {
        for waits in 0.. {
            if is_there {
                home.uses(json!({})).await.unwrap();
            } else {
                // Another has it end, if it is there, and leaves the place.
                let n = threads.next().unwrap();
                home.thinks_at(n, n).await.unwrap().end().await;
            }
            let before = told.greeted();
            let n = threads.next().unwrap();
            let mut wants = Box::pin(home.thinks_at(n, n));
            // The use begins once this came so far.
            let early = stops(&mut wants, waits).await;
            let is_last = early.is_some();
            let wants = async {
                let new = match early {
                    Some(new) => new,
                    None => wants.await,
                };
                // There is a place for a server that is started now.
                at_work.pop_front().unwrap().end().await;
                at_work.push_back(new.unwrap());
            };
            let arguments = json!({ "at": [is_there, waits] });
            let ((), said) = tokio::join!(wants, home.uses(arguments.clone()));
            assert_eq!(said.unwrap(), json!([arguments]));
            uses += 1;
            match (is_there, told.greeted() - before) {
                (true, 0) => answered_first += 1,
                (true, 1) => ended_first += 1,
                (false, 1) => {}
                (_, times) => panic!("it was started {times} times: {arguments}"),
            }
            if is_last {
                break;
            }
        }
    }
    assert!(answered_first > 0 && ended_first > 0);
    let mut calls = told.calls();
    calls.retain(|it| it.contains("at"));
    assert_eq!(calls.len(), uses);
    calls.sort();
    calls.dedup();
    assert_eq!(calls.len(), uses, "each was handed over once");
}
