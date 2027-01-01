// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a run says where others read.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use opus::{Aloud, Spoken};
use prima::digest::Digest;
use prima::{Generation, PersonId, Refusal, RunId, SharedThreadId};
use sanctum::cards::{Fact, FactKind};
use sanctum::testing::{card_state, known, sits};

use super::questions::{deaf, live, scheduled, watched};
use super::*;

const WORDS: &[u8] = b"The table has three rows.";

fn studio() -> SharedThreadId {
    SharedThreadId::mint(1, [7; 10])
}

/// Two others, whom the home knows.
async fn others(home: &Home) -> [PersonId; 2] {
    let [_, one, two] = sanctum::testing::people().seated;
    let callers = [one, two].map(sanctum::testing::person);
    known(&home.sanctum, &[&callers[0], &callers[1]]).await;
    [one, two]
}

/// Has `run`'s attempt say it, and how often it was written.
struct Speaks<'a> {
    home: &'a Home,
    written: Arc<AtomicU64>,
}

impl<'a> Speaks<'a> {
    fn of(home: &'a Home) -> Self {
        Self {
            home,
            written: Arc::default(),
        }
    }

    async fn says(&self, run: RunId, attempt: u64) -> Result<Spoken<u64>, Refusal> {
        let digest = Digest::of(WORDS);
        let aloud = Aloud {
            run,
            attempt: Generation::new(attempt).unwrap(),
            thread: studio(),
            digest,
            words: vec![Fact {
                label: "It says".to_owned(),
                value: String::from_utf8(WORDS.to_vec()).unwrap(),
                untrusted: true,
                kind: FactKind::Plain,
            }],
        };
        let written = self.written.clone();
        let write = move |_: &arca::SharedTx<'_, '_>, cleared: sanctum::Cleared<'_>| {
            assert_eq!((cleared.thread(), cleared.digest()), (studio(), digest));
            Ok(written.fetch_add(1, Ordering::Relaxed) + 1)
        };
        self.home.opus.runs().say(aloud, write).await
    }

    fn times(&self) -> u64 {
        self.written.load(Ordering::Relaxed)
    }

    /// The card `run` waits at, once it is another than `last`.
    async fn asked(&self, run: RunId, last: Option<CardId>) -> CardId {
        loop {
            match self.home.run(run).await.unwrap().state {
                RunState::Parked(card) if Some(card) != last => return card,
                RunState::Running | RunState::Parked(_) => tokio::task::yield_now().await,
                state => panic!("it goes on: {state:?}"),
            }
        }
    }
}

#[tokio::test]
async fn what_everyone_seated_could_have_read_is_said_at_once() {
    let (home, mut worker, browser) = live().await;
    let (run, _runner) = watched(&home, &mut worker, &browser).await;
    sits(&home.sanctum, studio(), &[home.me]).await;
    let speaks = Speaks::of(&home);
    assert_eq!(speaks.says(run, 1).await, Ok(Spoken::Said(1)));
    assert_eq!(home.run(run).await.unwrap().state, RunState::Running);
}

#[tokio::test]
async fn what_someone_seated_could_not_have_read_is_said_once_its_person_allows_it() {
    let (home, mut worker, browser) = live().await;
    let (run, mut runner) = watched(&home, &mut worker, &browser).await;
    let [other, _] = others(&home).await;
    sits(&home.sanctum, studio(), &[home.me, other]).await;
    let speaks = Speaks::of(&home);
    let allows = async {
        let card = speaks.asked(run, None).await;
        assert_eq!(speaks.times(), 0);
        // Its number is no runner's to name.
        let own = format!(r#"{{"ask_no":{},"max_wait_ms":20}}"#, 1_u64 << 53);
        let named = runner.call(Callback::QuestionWait, &own).await;
        assert!(matches!(named, Reply::Refused(..)), "{named:?}");
        answers(&home, &browser, (card, 0), "allow_once").await;
        card
    };
    let (said, card) = tokio::join!(speaks.says(run, 1), allows);
    assert_eq!(said, Ok(Spoken::Said(1)));
    // It was allowed for once, and it is the write that used that up.
    assert_eq!(card_state(&home.sanctum, card).await, "spent");
    assert_eq!(home.run(run).await.unwrap().state, RunState::Running);
    // The same words again are asked about again.
    let denies = async {
        let card = speaks.asked(run, None).await;
        answers(&home, &browser, (card, 0), "deny").await;
    };
    let (said, ()) = tokio::join!(speaks.says(run, 1), denies);
    assert_eq!(said.unwrap_err().reason.as_str(), "line_denied");
    assert_eq!(speaks.times(), 1);
}

/// Allowed, and its person's own seat is gone before it is written.
#[tokio::test]
async fn nothing_is_said_from_a_seat_that_was_lost_between_the_answer_and_the_write() {
    let (home, mut worker, browser, told) = deaf().await;
    let (run, _runner) = watched(&home, &mut worker, &browser).await;
    let [other, _] = others(&home).await;
    sits(&home.sanctum, studio(), &[home.me, other]).await;
    let speaks = Speaks::of(&home);
    let loses = async {
        let card = speaks.asked(run, None).await;
        answers(&home, &browser, (card, 0), "allow_once").await;
        sits(&home.sanctum, studio(), &[other]).await;
        tokio::spawn(told);
        card
    };
    let (said, card) = tokio::join!(speaks.says(run, 1), loses);
    assert_eq!(said.unwrap_err().class, Class::NotFound);
    assert_eq!(speaks.times(), 0);
    // And the answer was not used up by a write that was not made.
    assert_eq!(card_state(&home.sanctum, card).await, "settled");
}

/// Allowed for those who sat there, and one more sits there before it is
/// written: it is another question.
#[tokio::test]
async fn whoever_is_seated_after_the_answer_was_given_is_asked_about_anew() {
    let (home, mut worker, browser, told) = deaf().await;
    let (run, _runner) = watched(&home, &mut worker, &browser).await;
    let [other, third] = others(&home).await;
    sits(&home.sanctum, studio(), &[home.me, other]).await;
    let speaks = Speaks::of(&home);
    let seats = async {
        let first = speaks.asked(run, None).await;
        answers(&home, &browser, (first, 0), "allow_once").await;
        sits(&home.sanctum, studio(), &[home.me, other, third]).await;
        tokio::spawn(told);
        let anew = speaks.asked(run, Some(first)).await;
        assert_eq!(speaks.times(), 0);
        answers(&home, &browser, (anew, 0), "allow_once").await;
    };
    let (said, ()) = tokio::join!(speaks.says(run, 1), seats);
    assert_eq!(said, Ok(Spoken::Said(1)));
    assert_eq!(speaks.times(), 1);
}

/// She said no to it. Before the run heard of that somebody joined them, and she
/// always allows it since, on the card of another run: the no is the answer to this
/// one all the same.
#[tokio::test]
async fn a_no_stays_a_no_for_whoever_reads_there_by_then() {
    let (home, mut worker, browser, told) = deaf().await;
    let (run, _runner) = watched(&home, &mut worker, &browser).await;
    let [other, third] = others(&home).await;
    sits(&home.sanctum, studio(), &[home.me, other]).await;
    let speaks = Speaks::of(&home);
    let joins = async {
        let card = speaks.asked(run, None).await;
        answers(&home, &browser, (card, 0), "deny").await;
        sits(&home.sanctum, studio(), &[home.me, other, third]).await;
        let (next, _runner) = scheduled(&home, &mut worker).await;
        let Ok(Spoken::Left(anew)) = speaks.says(next, 1).await else {
            panic!("nobody is there to allow it")
        };
        let revision = super::questions::left(&home, &browser).await.revision;
        answers(&home, &browser, (anew, revision), "allow_always").await;
        tokio::spawn(told);
    };
    let (said, ()) = tokio::join!(speaks.says(run, 1), joins);
    assert_eq!(said.unwrap_err().reason.as_str(), "line_denied");
    assert_eq!(speaks.times(), 0);
}

/// Whoever else read there left while she was asked. Nobody has to be asked about it
/// any more: it is said as it is looked at next, and its card is gone, so that nobody
/// says no to what is done.
#[tokio::test]
async fn what_nobody_else_reads_any_more_is_said_and_its_card_is_gone() {
    let (home, mut worker, browser) = live().await;
    let (run, _runner) = watched(&home, &mut worker, &browser).await;
    let [other, _] = others(&home).await;
    sits(&home.sanctum, studio(), &[home.me, other]).await;
    let speaks = Speaks::of(&home);
    let leaves = async {
        let card = speaks.asked(run, None).await;
        sanctum::testing::unseat(&home.sanctum, studio(), other).await;
        // Another run that ends has each look again.
        let (next, _runner) = scheduled(&home, &mut worker).await;
        home.stop(next).await;
        card
    };
    let (said, card) = tokio::join!(speaks.says(run, 1), leaves);
    assert_eq!((said, speaks.times()), (Ok(Spoken::Said(1)), 1));
    assert_eq!(card_state(&home.sanctum, card).await, "withdrawn");
}

#[tokio::test]
async fn a_run_nobody_watches_says_nothing_and_leaves_the_question() {
    let (home, mut worker, browser) = live().await;
    let (run, _runner) = scheduled(&home, &mut worker).await;
    let [other, _] = others(&home).await;
    sits(&home.sanctum, studio(), &[home.me, other]).await;
    let speaks = Speaks::of(&home);
    let Ok(Spoken::Left(card)) = speaks.says(run, 1).await else {
        panic!("nobody is there to allow it")
    };
    assert_eq!(speaks.times(), 0);
    assert_eq!(
        home.run(run).await.unwrap().state,
        RunState::Ended(RunEnd::Lapsed)
    );
    assert_eq!(card_state(&home.sanctum, card).await, "left");
    // Allowed for good, the next run of it says it with nobody there.
    let revision = super::questions::left(&home, &browser).await.revision;
    answers(&home, &browser, (card, revision), "allow_always").await;
    assert_eq!(speaks.times(), 0);
    let (next, _runner) = scheduled(&home, &mut worker).await;
    assert_eq!(speaks.says(next, 1).await, Ok(Spoken::Said(1)));
}

#[tokio::test]
async fn nobody_speaks_for_a_run_that_ended_or_for_an_attempt_that_is_not_its_own() {
    let (home, mut worker, browser) = live().await;
    let (run, _runner) = watched(&home, &mut worker, &browser).await;
    let [other, _] = others(&home).await;
    sits(&home.sanctum, studio(), &[home.me, other]).await;
    let speaks = Speaks::of(&home);
    let over = async |run, attempt| speaks.says(run, attempt).await.unwrap_err().reason;
    assert_eq!(over(run, 2).await.as_str(), "attempt_over");
    let nobody = RunId::mint(1, [3; 10]);
    assert_eq!(over(nobody, 1).await.as_str(), "attempt_over");
    // One that ends while its question waits is told so.
    let stops = async {
        speaks.asked(run, None).await;
        home.stop(run).await;
    };
    let (said, ()) = tokio::join!(speaks.says(run, 1), stops);
    assert_eq!(said.unwrap_err().reason.as_str(), "attempt_over");
    assert_eq!(speaks.times(), 0);
}

/// Where its person does not sit, nothing is said, asked or told: not even
/// that there is a thread.
#[tokio::test]
async fn a_thread_its_person_does_not_sit_in_is_none() {
    let (home, mut worker, browser) = live().await;
    let (run, _runner) = watched(&home, &mut worker, &browser).await;
    let [other, third] = others(&home).await;
    let speaks = Speaks::of(&home);
    let none = speaks.says(run, 1).await.unwrap_err();
    sits(&home.sanctum, studio(), &[other, third]).await;
    assert_eq!(speaks.says(run, 1).await, Err(none.clone()));
    assert_eq!(none.class, Class::NotFound);
    assert_eq!(home.run(run).await.unwrap().state, RunState::Running);
    assert_eq!(speaks.times(), 0);
}
