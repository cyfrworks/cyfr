// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a reagent asks its person leave for, and the wait for what they
//! answer, there and to every other guarded call.

use std::time::Duration;

use prima::Class;
use prima::json::{Members, Value, object};
use sanctum::cards::LineKind;

use super::shown::Stopped;
use super::{Guarded, LOST, Of, Verdict, asks, by_number, denied};
use crate::core::{self, Asked, Standing};
use crate::locus::calls::{Request, read_question_ask, read_question_wait};
use crate::locus::host::Answer;
use crate::runs::{RUN_ENDED, RUN_EVENTS};
use crate::{Opus, rows};

/// The longest one wait for a person's answer is held open.
const MAX_WAIT_MS: u64 = 20_000;

/// What a person answered, or a permission of theirs.
fn said(answer: &str) -> Answer {
    Answer::Ok(object([("answer", answer.into())]))
}

/// Nobody was asked, and why.
fn none(why: &str) -> Answer {
    let none = object([("none", why.into())]);
    Answer::Ok(object([("answer", none)]))
}

fn pending() -> Answer {
    Answer::Ok(object([("pending", Value::Bool(true))]))
}

impl Opus {
    /// Asks the run's person whether the reagent may do what it says, or
    /// answers what they or a permission of theirs said before. An ask is its
    /// number's: the same again is answered the same, and spends nothing.
    pub(super) async fn question_ask(&self, of: Of, args: &Members) -> Answer {
        let Some(request) = read_question_ask(args) else {
            return Answer::refused(LOST);
        };
        let Request {
            ask_no,
            action,
            summary,
            operation,
        } = request;
        let digest = core::question::digest(&action, &summary, &operation);
        let at = of.clone();
        let answered = self.guarded(&of, move |tx, looked| {
            let live = at.live(tx, false)?;
            let runnable = live.runnable(&at)?;
            let line = rows::line(&live.rows, at.run, ask_no)?;
            match core::standing(line.as_ref(), digest) {
                Standing::Waiting => return Ok(pending()),
                Standing::Allowed(_) | Standing::Spent => return Ok(said("allowed")),
                Standing::Denied => return Ok(said("denied")),
                Standing::Mismatch => return Ok(none("invalid")),
                Standing::Decide => {}
            }
            if !runnable.asks.contains(&action) {
                denied(&live, "ask_undeclared")?;
                return Ok(none("invalid"));
            }
            if line.is_none()
                && let Err(wait) = rows::paced(&live.rows, live.run.root, tx.now().0)?
            {
                return Ok(Answer::Ok(object([("retry_after_ms", wait.into())])));
            }
            let guarded = Guarded {
                ask_no,
                digest,
                kind: LineKind::Ask {
                    action: action.clone(),
                    summary: summary.clone(),
                    payload: operation.clone(),
                },
                facts: Vec::new(),
                written: Vec::new(),
                stands: None,
                moved: None,
            };
            Ok(
                match asks(tx, &at.asker(&live, &runnable, looked), guarded)? {
                    Verdict::Allowed(_) => said("allowed"),
                    Verdict::Asked(_) if live.run.origin.is_watched() => pending(),
                    // Nobody is there: the run ended, and its question stays.
                    Verdict::Asked(_) => by_number("asked", ask_no),
                    // It cannot be shown to anyone as it is written.
                    Verdict::Refused(why) if why.class == Class::InvalidArgument => none("invalid"),
                    Verdict::Refused(_) => said("denied"),
                },
            )
        });
        match answered.await {
            Ok(answer) | Err(Stopped::Answered(answer)) => answer,
            // It is as one that no card can show.
            Err(Stopped::Tells) => none("invalid"),
            Err(Stopped::Unlooked) => none("unavailable"),
            Err(stopped @ (Stopped::Failed(_) | Stopped::Undone(_))) => stopped.answer(ask_no),
        }
    }

    /// Waits for the person's answer to the call under a number, as long
    /// as the runner says and no longer than one wait is held.
    pub(super) async fn question_wait(&self, of: &Of, args: &Members) -> Answer {
        let Some((ask_no, wait)) = read_question_wait(args) else {
            return Answer::refused(LOST);
        };
        let until = tokio::time::Instant::now() + Duration::from_millis(wait.min(MAX_WAIT_MS));
        // Whatever is settled or ended from here on, once it has committed,
        // wakes this wait.
        let store = self.sanctum.store();
        let (mut events, mut ended) = (store.signal(RUN_EVENTS), store.signal(RUN_ENDED));
        let mut waited = false;
        loop {
            let at = of.clone();
            let state = self.step(move |tx| {
                let live = at.live(tx, false)?;
                let line = rows::line(&live.rows, at.run, ask_no)?;
                // By the clock that its card runs out by.
                let deadline = live.attempt.deadline;
                let is_over = deadline.is_some_and(|deadline| tx.now().0 >= deadline);
                Ok(line.map(|line| (line.state, is_over)))
            });
            match state.await {
                // It was there to be waited on, and cannot be read now.
                Err(Answer::Refused {
                    error: "unavailable",
                    ..
                }) if waited => return none("unavailable"),
                Err(answer) => return answer,
                Ok(None) => return Answer::refused(LOST),
                // Its run is out of time, and nobody answered.
                Ok(Some((Asked::Open(_), true))) => return none("unavailable"),
                Ok(Some((Asked::Open(_), false))) => waited = true,
                Ok(Some((Asked::Answered { allowed: false } | Asked::Denied, _))) => {
                    return said("denied");
                }
                Ok(Some((
                    Asked::Answered { allowed: true } | Asked::Allowed(_) | Asked::Spent,
                    _,
                ))) => return said("allowed"),
            }
            let woken = async {
                tokio::select! {
                    changed = events.changed() => changed.is_ok(),
                    changed = ended.changed() => changed.is_ok(),
                }
            };
            // A home that says nothing more is waited on no longer.
            if !matches!(tokio::time::timeout_at(until, woken).await, Ok(true)) {
                return pending();
            }
        }
    }
}
