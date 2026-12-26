// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a reagent asks its person leave for, and the wait for what they
//! answer, there and to every other guarded call.

use std::time::Duration;

use prima::Class;
use prima::json::{Members, Value, object};
use sanctum::cards::LineKind;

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
        // What an attempt says that was shown a credential is masked before
        // a card shows it, as it is before an event does.
        let at = of.clone();
        let holder = match self.step(move |tx| Ok(at.live(tx, false)?.holder)).await {
            Ok(holder) => holder,
            Err(answer) => return answer,
        };
        let shown = if holder {
            self.masked_texts(&of, vec![summary, operation]).await.ok()
        } else {
            Some(vec![summary, operation])
        };
        let shown: Option<[String; 2]> = shown.and_then(|shown| shown.try_into().ok());
        let Some([summary, operation]) = shown else {
            return none("unavailable");
        };
        self.answered(move |tx| {
            let live = of.live(tx, false)?;
            // Shown one since: what is asked was not masked of it.
            if live.holder != holder {
                return Ok(none("unavailable"));
            }
            let runnable = live.runnable(&of)?;
            let line = rows::line(&live.rows, of.run, ask_no)?;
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
                    action,
                    summary,
                    payload: operation,
                },
                facts: Vec::new(),
            };
            Ok(match asks(tx, &of.asker(&live, &runnable), guarded)? {
                Verdict::Allowed(_) => said("allowed"),
                Verdict::Asked(_) if live.run.origin.is_watched() => pending(),
                // Nobody is there: the run ended, and its question stays.
                Verdict::Asked(_) => by_number("asked", ask_no),
                // It cannot be shown to anyone as it is written.
                Verdict::Refused(why) if why.class == Class::InvalidArgument => none("invalid"),
                Verdict::Refused(_) => said("denied"),
            })
        })
        .await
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
                Ok(line.map(|line| line.state))
            });
            match state.await {
                // It was there to be waited on, and cannot be read now.
                Err(Answer::Refused {
                    error: "unavailable",
                    ..
                }) if waited => return none("unavailable"),
                Err(answer) => return answer,
                Ok(None) => return Answer::refused(LOST),
                Ok(Some(Asked::Open(_))) => waited = true,
                Ok(Some(Asked::Answered { allowed: false } | Asked::Denied)) => {
                    return said("denied");
                }
                Ok(Some(Asked::Answered { allowed: true } | Asked::Allowed(_) | Asked::Spent)) => {
                    return said("allowed");
                }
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
