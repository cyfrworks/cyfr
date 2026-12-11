// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr:host/ask`: each `ask` takes the run's next ask number in its first
//! poll, before any await, and is the `question_ask` host call under it.
//! CYFR keys an ask by attempt and number, so concurrent asks never share
//! one. The import loops itself, since the call is asked again only on a
//! lost answer: an ask past its root's allowance waits as long as CYFR
//! says and is sent again, the same arguments signed afresh, and an open
//! question is waited on in `question_wait` calls until it is decided.
//!
//! An ask is one post for as long as it is outstanding: it holds one permit
//! and one room from its first poll to its answer. An ask refused them, a
//! request past the host call's bound, or anything else CYFR does not
//! answer as an answer, its `lost` among it, is `none(unavailable)`, but a
//! request CYFR could not read is `none(invalid)`: an ask has no `error`.
//! A question whose waiter goes stays answerable until it is decided, its
//! deadline passes or its attempt ends, and an answer then acts on
//! nothing but a standing permission the person chose. The run's budget
//! ends the loop with the run. An ask CYFR refuses `asked`, an unwatched
//! run's that no standing answer covers, ends the run there: its question
//! stays for the person, and the ask is answered nothing.
//!
//! A guarded call's question is waited on here too (`waited`), under the
//! call's own number.

use std::time::Duration;

use serde_json::Value;
use wasmtime::component::{Accessor, HasSelf};

use super::bindings::cyfr::host::ask::{self, Answer, Request, Unanswered};
use super::{Ended, Guest, Ticket, args, ended, run_of};
use crate::budget;
use crate::host::{Outcome, Reading};

/// The longest a `question_wait` asks CYFR to hold its answer
/// (`Prima.HostAPI.max_question_wait_ms/0`).
pub const MAX_QUESTION_WAIT_MS: u64 = 20_000;

impl ask::Host for Guest {}

impl<U: Send + 'static> ask::HostWithStore<U> for HasSelf<Guest> {
    async fn ask(accessor: &Accessor<U, Self>, request: Request) -> wasmtime::Result<Answer> {
        let run = run_of(accessor);
        let ask_no = run.ask_no();
        let call = args([
            ("action", Value::String(request.action)),
            ("ask_no", Value::from(ask_no)),
            ("operation", Value::String(request.operation)),
            ("summary", Value::String(request.summary)),
        ]);
        let room = budget::call_room(0, crate::wire::json_len(&call) as u64);
        let Ok(ticket) = run.ticket(false, room) else {
            return Ok(Answer::None(Unanswered::Unavailable));
        };
        if ticket.admit(budget::SMALL_ANSWER_BYTES).await.is_err() {
            return Ok(Answer::None(Unanswered::Unavailable));
        }
        let host = &run.host;
        loop {
            let (outcome, opening) = host.post("question_ask", call.clone(), &ticket).await;
            // A question's answer is small and read at once: the opening
            // goes before any wait the answer asks for.
            drop(opening);
            ended("question_ask", &outcome)?;
            if matches!(
                outcome,
                Outcome::Answered(Reading::Line {
                    refusal: "asked",
                    ..
                })
            ) {
                return Err(wasmtime::Error::new(Ended(
                    crate::words::UNWATCHED_ASK.to_owned(),
                )));
            }
            let Outcome::Answered(Reading::Ok(asked)) = &outcome else {
                return Ok(unanswered(&outcome));
            };
            match asked.value() {
                Value::Object(asked) if asked.len() == 1 => {
                    if let Some(ms) = asked.get("retry_after_ms").and_then(Value::as_u64)
                        && ms > 0
                    {
                        tokio::time::sleep(Duration::from_millis(ms)).await;
                        continue;
                    }
                    if asked.get("pending") == Some(&Value::Bool(true)) {
                        return wait(host, ask_no, &ticket).await;
                    }
                    if let Some(answer) = asked.get("answer").and_then(answer) {
                        return Ok(answer);
                    }
                    return Ok(Answer::None(Unanswered::Unavailable));
                }
                _ => return Ok(Answer::None(Unanswered::Unavailable)),
            }
        }
    }
}

async fn wait(
    host: &crate::attempt::Host,
    ask_no: u64,
    ticket: &Ticket,
) -> wasmtime::Result<Answer> {
    loop {
        let call = args([
            ("ask_no", Value::from(ask_no)),
            ("max_wait_ms", Value::from(MAX_QUESTION_WAIT_MS)),
        ]);
        let (outcome, opening) = host.post("question_wait", call, ticket).await;
        drop(opening);
        ended("question_wait", &outcome)?;
        let Outcome::Answered(Reading::Ok(waited)) = &outcome else {
            return Ok(unanswered(&outcome));
        };
        match waited.value() {
            Value::Object(waited) if waited.len() == 1 => {
                if waited.get("pending") == Some(&Value::Bool(true)) {
                    continue;
                }
                return Ok(waited
                    .get("answer")
                    .and_then(answer)
                    .unwrap_or(Answer::None(Unanswered::Unavailable)));
            }
            _ => return Ok(Answer::None(Unanswered::Unavailable)),
        }
    }
}

/// Wait on the question numbered `ask_no`, a guarded call's, under the
/// call's `ticket` until it is decided: none once the person, or a
/// permission of theirs, allowed or denied it, the call to be posted again
/// under its number for CYFR to answer as decided; otherwise what ended the
/// wait, a wait answered no decision being lost.
pub async fn waited(
    host: &crate::attempt::Host,
    ask_no: u64,
    ticket: &Ticket,
) -> wasmtime::Result<Option<Outcome>> {
    loop {
        let call = args([
            ("ask_no", Value::from(ask_no)),
            ("max_wait_ms", Value::from(MAX_QUESTION_WAIT_MS)),
        ]);
        let (outcome, opening) = host.post("question_wait", call, ticket).await;
        drop(opening);
        ended("question_wait", &outcome)?;
        let Outcome::Answered(Reading::Ok(waited)) = &outcome else {
            return Ok(Some(outcome));
        };
        match waited.value() {
            Value::Object(waited) if waited.len() == 1 => {
                if waited.get("pending") == Some(&Value::Bool(true)) {
                    continue;
                }
                match waited.get("answer").and_then(answer) {
                    Some(Answer::Allowed | Answer::Denied) => return Ok(None),
                    _ => return Ok(Some(Outcome::Lost)),
                }
            }
            _ => return Ok(Some(Outcome::Lost)),
        }
    }
}

/// An answer as it crosses (`Prima.HostAPI.answer_from_wire/1`).
fn answer(wire: &Value) -> Option<Answer> {
    match wire {
        Value::String(word) if word == "allowed" => Some(Answer::Allowed),
        Value::String(word) if word == "denied" => Some(Answer::Denied),
        Value::Object(none) if none.len() == 1 => match none.get("none")?.as_str()? {
            "invalid" => Some(Answer::None(Unanswered::Invalid)),
            "unavailable" => Some(Answer::None(Unanswered::Unavailable)),
            _ => None,
        },
        _ => None,
    }
}

fn unanswered(outcome: &Outcome) -> Answer {
    match outcome {
        Outcome::TooLarge => Answer::None(Unanswered::Invalid),
        _ => Answer::None(Unanswered::Unavailable),
    }
}
