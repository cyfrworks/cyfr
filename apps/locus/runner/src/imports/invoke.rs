// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr:host/invoke`: other reagents and CYFR's catalog tools, each
//! decided by CYFR under the authority it holds for the attempt.
//!
//! **A child** (`run`) is admitted by CYFR (`admit_child`) under a child
//! key the runner mints, and run as an attempt of this runner's subtree
//! (`crate::subtree::Tree`), its call waiting for its answer. A lost
//! admission is asked again under the same key, so CYFR admits one child
//! however its answer is lost. CYFR answers the child's assignment, its
//! attempt's keys sealed under the parent's attempt's seal key, the input
//! its digest binds (the child's call document) and its vault fields. The
//! child runs only when its keys open, they and its assignment name the
//! same attempt, its assignment names this runner's service and boot, the
//! parent's member and the subtree's athanor, its input is the digest's
//! and a JSON object, and the relay carries its attempt. One admitted
//! that fails any of these, or that the subtree does not start, is given
//! back (`release_child`) by its key, once, and its guest answered as a
//! call that failed; one whose assignment does not read is not started,
//! and is left to its parent's close. So is one whose call the guest drops
//! before it starts: whatever CYFR admitted under the parent and did not
//! end is settled by the parent's close, which ends every child still live
//! under it and gives its charge back.
//!
//! A started child is stopped when its call is dropped (`StopOnDrop`): it
//! closes `abandoned`, and the parent's close waits for it. Its answer is
//! its close as recorded: its result's JSON form, `ok` whatever its type
//! says (an `err` case included); or CYFR's error when its run broke.
//!
//! **A tool** (`tool`) is a catalog tool call (`tool_call`), answered its
//! result's JSON, or CYFR's refusal as it is.
//!
//! Each is one post for as long as it is outstanding: a child holds its
//! permit and room from its admission to its answer.

use std::time::Instant;

use serde_json::{Map, Value};
use wasmtime::component::{Accessor, HasSelf};
use zeroize::Zeroizing;

use super::bindings::cyfr::host::invoke::{self, Child};
use super::{Error, Guest, Run, Ticket, args, ended, failed, refused, run_of};
use crate::attempt::{Answer, Fields, Start};
use crate::budget;
use crate::control::{Event, Meta};
use crate::host::{Outcome, Reading};
use crate::subtree::{Stop, StopOnDrop, Unstarted};
use crate::wire::{Json, Unread, read};
use crate::words;

impl invoke::Host for Guest {}

impl<U: Send + 'static> invoke::HostWithStore<U> for HasSelf<Guest> {
    async fn run(
        accessor: &Accessor<U, Self>,
        child: Child,
    ) -> wasmtime::Result<Result<String, Error>> {
        let run = run_of(accessor);
        let invoked = Invoked::new(&run.host, "invoke.run");
        let (call, ticket) = match first_poll_child(&run, child) {
            Ok(asked) => asked,
            Err(refusal) => {
                invoked.end().await;
                return Ok(Err(refusal));
            }
        };
        let answer = run_child(&run, call, ticket).await?;
        invoked.end().await;
        Ok(answer)
    }

    async fn tool(
        accessor: &Accessor<U, Self>,
        name: String,
        action: String,
        args_json: String,
    ) -> wasmtime::Result<Result<String, Error>> {
        let run = run_of(accessor);
        let invoked = Invoked::new(&run.host, "invoke.tool");
        let (call, ticket) = match first_poll_tool(&run, name, action, &args_json) {
            Ok(asked) => asked,
            Err(refusal) => {
                invoked.end().await;
                return Ok(Err(refusal));
            }
        };
        drop(args_json);
        let answer = tool_call(&run, call, ticket).await?;
        invoked.end().await;
        Ok(answer)
    }
}

/// A guest's JSON document, depth-counted before it is parsed: an object,
/// or the refusal naming `what`.
fn object(text: &str, what: &str) -> Result<Map<String, Value>, Error> {
    match read(text.as_bytes()) {
        Ok(mut json) => match json.take_value() {
            Value::Object(members) => Ok(members),
            _ => Err(refused(words::INVALID_KIND, words::not_object(what))),
        },
        Err(Unread::TooDeep) => Err(refused(words::INVALID_KIND, words::request_too_deep())),
        Err(Unread::Malformed) => Err(refused(words::INVALID_KIND, words::not_json(what))),
    }
}

/// A child call's args and its ticket, read in the call's first poll. The
/// guest's lineage keys never reach CYFR: the child's parent and root are
/// the attempt's, and its input only the call's own function and args.
fn first_poll_child(run: &Run, child: Child) -> Result<(Map<String, Value>, Ticket), Error> {
    let lifted = (child.reference.len()
        + child.function.len()
        + child.args.len()
        + child.need.as_ref().map_or(0, String::len)
        + child.connection.as_ref().map_or(0, String::len)) as u64;
    if child.args.len() as u64 > run.limits.max_request_size {
        return Err(refused(
            words::TOO_LARGE_KIND,
            words::INVOKE_TOO_LARGE.to_owned(),
        ));
    }
    if child.reference.is_empty() {
        return Err(refused(words::INVALID_KIND, words::NO_REFERENCE.to_owned()));
    }
    let child_args = object(&child.args, "args")?;
    let mut members = vec![
        ("args", Value::Object(child_args)),
        ("child_key", Value::String(child_key())),
        ("function", Value::String(child.function)),
        ("need", child.need.map_or(Value::Null, Value::String)),
        ("reference", Value::String(child.reference)),
    ];
    if let Some(connection) = child.connection {
        members.push(("connection", Value::String(connection)));
    }
    let call = args(members);
    if crate::host::sealed_len("admit_child", &call) > crate::host::MAX_BODY_BYTES {
        return Err(refused(
            words::TOO_LARGE_KIND,
            words::INVOKE_TOO_LARGE.to_owned(),
        ));
    }
    let text = crate::wire::json_len(&call) as u64;
    let ticket = run.ticket(false, budget::call_room(lifted, text))?;
    Ok((call, ticket))
}

/// A tool call's args and its ticket, read in the call's first poll.
fn first_poll_tool(
    run: &Run,
    name: String,
    action: String,
    args_json: &str,
) -> Result<(Map<String, Value>, Ticket), Error> {
    let lifted = (name.len() + action.len() + args_json.len()) as u64;
    if args_json.len() as u64 > run.limits.max_request_size {
        return Err(refused(
            words::TOO_LARGE_KIND,
            words::INVOKE_TOO_LARGE.to_owned(),
        ));
    }
    let mut tool_args = object(args_json, "args")?;
    tool_args.insert("action".to_owned(), Value::String(action));
    let call = args([
        ("args", Value::Object(tool_args)),
        ("name", Value::String(name)),
    ]);
    if crate::host::sealed_len("tool_call", &call) > crate::host::MAX_BODY_BYTES {
        return Err(refused(
            words::TOO_LARGE_KIND,
            words::INVOKE_TOO_LARGE.to_owned(),
        ));
    }
    let text = crate::wire::json_len(&call) as u64;
    let ticket = run.ticket(false, budget::call_room(lifted, text))?;
    Ok((call, ticket))
}

/// CYFR's own words for the guest, handed on as they are: its type, its
/// sentence and, when it carries one, its remediation as JSON text.
pub fn cyfr_refusal(kind: &str, message: &str, remediation: Option<Json>) -> Error {
    Error::Refused(super::Refusal {
        kind: kind.to_owned(),
        message: message.to_owned(),
        remediation: remediation.map(|remediation| crate::wire::to_text(remediation.value())),
    })
}

// A refusal of a host call, as the guest is answered it.
fn host_refusal(run: &Run, op: &str, outcome: Outcome) -> Error {
    match outcome {
        Outcome::Answered(Reading::GuestError {
            kind,
            message,
            remediation,
        }) => cyfr_refusal(&kind, &message, remediation),
        Outcome::Answered(Reading::SetupRequired(payload)) => Error::Refused(super::Refusal {
            kind: words::SETUP_KIND.to_owned(),
            message: words::SETUP_REQUIRED.to_owned(),
            remediation: Some(crate::wire::to_text(payload.value())),
        }),
        Outcome::Uncertain => super::uncertain(op),
        _ => {
            let host = &run.host;
            host.note("a host call refused in no words of its own", || {
                format!("{}'s {op} was refused or not answered", host.execution_id())
            });
            failed(words::DISPATCH_KIND, words::CALL_FAILED)
        }
    }
}

fn call_failed() -> Error {
    failed(words::DISPATCH_KIND, words::CALL_FAILED)
}

// A member of CYFR's answer, taken out of it.
fn member(answer: &mut Json, name: &str) -> Option<Value> {
    answer.take_member(name).map(|mut json| json.take_value())
}

/// Admit, start and wait for the child `call` asks for: its answer, or
/// CYFR's error. An `Err` of the outer result ends the run.
async fn run_child(
    run: &Run,
    call: Map<String, Value>,
    ticket: Ticket,
) -> wasmtime::Result<Result<String, Error>> {
    if let Err(refusal) = ticket.admit(budget::CHILD_ANSWER_BYTES).await {
        return Ok(Err(refusal));
    }
    let key = call
        .get("child_key")
        .and_then(Value::as_str)
        .expect("a child key")
        .to_owned();
    let (outcome, opening) = run.host.post("admit_child", call, &ticket).await;
    // The admission is read at once: the opening goes before the child
    // runs.
    drop(opening);
    ended("admit_child", &outcome)?;
    let answer = match outcome {
        Outcome::Answered(Reading::Ok(answer)) => answer,
        other => return Ok(Err(host_refusal(run, "admit_child", other))),
    };
    let start = match admitted(run, &key, answer).await? {
        Ok(start) => start,
        Err(refusal) => return Ok(Err(refusal)),
    };
    let stop = Stop::new();
    let tree = run.runner.tree.clone();
    let (waiter, answered) = tokio::sync::oneshot::channel();
    // The child is stopped if this call is dropped before its answer, and
    // leaves the relay if it is dropped before the subtree starts it.
    let guard = StopOnDrop::new(stop.clone());
    let carried = Carried {
        relay: &run.runner.relay,
        attempt: Some(start.assignment.attempt.clone()),
    };
    let started = tree
        .start_child(start, run.runner.clone(), stop, Some(waiter))
        .await;
    carried.handed();
    if let Err((why, start)) = started {
        guard.disarm();
        return unstarted(run, &key, &start, why).await.map(Err);
    }
    // Dropped before its answer, the call hands the answer to come to its
    // attempt, whose close waits for it: a child ends before its parent.
    let mut awaited = Awaited {
        answer: Some(answered),
        host: run.host.clone(),
    };
    let answer = awaited.answer.as_mut().expect("the answer").await.ok();
    awaited.answer = None;
    guard.disarm();
    Ok(match answer {
        // The child's output moves into the guest's string, never copied.
        Some(Answer::Output(mut output)) => {
            String::from_utf8(std::mem::take(&mut *output)).map_err(|_| call_failed())
        }
        // A child stopped with its work possibly still running: the guest
        // is told the operation it asked, and the sentence why goes to the
        // log (`wit/host.wit`'s `uncertain`).
        Some(Answer::Uncertain(message)) => {
            let host = &run.host;
            host.note("a child whose effect is not known", || {
                format!(
                    "{}'s child was stopped, its effect not known: {}",
                    host.execution_id(),
                    message.as_str()
                )
            });
            Err(super::uncertain("admit_child"))
        }
        Some(Answer::Failed(message)) => Err(failed(words::CHILD_KIND, message.as_str())),
        None => Err(failed(words::CHILD_KIND, words::ENDED)),
    })
}

// What CYFR answered for the child admitted under `key`, checked: the
// child's start, or the guest's refusal once it is given back.
async fn admitted(
    run: &Run,
    key: &str,
    mut answer: Json,
) -> wasmtime::Result<Result<Start, Error>> {
    // The child is identified by its assignment first: one that does not
    // read names nothing to give back, and is left to the parent's close.
    let token = match member(&mut answer, "assignment") {
        Some(Value::String(token)) => Zeroizing::new(token),
        _ => return Ok(Err(call_failed())),
    };
    let Ok(assignment) = crate::assignment::read(&token) else {
        return Ok(Err(call_failed()));
    };
    // Checked whole while each part is still the answer's, which clears
    // them all as it drops; taken apart only once it is known good.
    let whole = {
        let projected = answer.value();
        matches!(projected.get("attempt_keys"), Some(Value::String(_)))
            && matches!(projected.get("input"), Some(Value::String(_)))
            && matches!(projected.get("secrets"), Some(Value::Object(_)))
    };
    if !whole {
        release(
            run,
            key,
            &assignment.execution_id,
            "its admission is incomplete",
        )
        .await?;
        return Ok(Err(call_failed()));
    }
    let (Some(Value::String(sealed)), Some(Value::String(input)), Some(secrets)) = (
        member(&mut answer, "attempt_keys"),
        member(&mut answer, "input"),
        answer.take_member("secrets"),
    ) else {
        unreachable!("checked whole")
    };
    let (sealed, input) = (Zeroizing::new(sealed), Zeroizing::new(input));
    // Admitted for this runner but not startable by it: given back at
    // once, rather than left to the parent's close.
    let Some(keys) = checked(run, &assignment, &sealed, &input).await else {
        release(run, key, &assignment.execution_id, "it does not run here").await?;
        return Ok(Err(call_failed()));
    };
    let Value::Object(secrets) = secrets.value() else {
        unreachable!("an object")
    };
    let fields: Fields = secrets
        .iter()
        .filter_map(|(name, value)| {
            value
                .as_str()
                .map(|value| (name.clone(), Zeroizing::new(value.to_owned())))
        })
        .collect();
    Ok(Ok(Start {
        token,
        assignment,
        input: Zeroizing::new(input.as_bytes().to_vec()),
        keys,
        admitted: Some(fields),
    }))
}

// Give the child admitted under `key` (its execution `execution_id`) back,
// once, for `why`. CYFR's answer decides nothing here: a release it does
// not confirm leaves the child to the parent's close.
async fn release(run: &Run, key: &str, execution_id: &str, why: &str) -> wasmtime::Result<()> {
    let host = &run.host;
    host.note("a child admitted that does not run here", || {
        format!(
            "the child {execution_id} admitted for {} is given back: {why}",
            host.execution_id()
        )
    });
    let released = host
        .call(
            "release_child",
            args([("child_key", Value::String(key.to_owned()))]),
        )
        .await;
    ended("release_child", &released)
}

// The child's keys, when what CYFR answered for it is a child this runner
// runs for this attempt; the relay then carries the child's attempt.
async fn checked(
    run: &Run,
    assignment: &crate::assignment::Assignment,
    sealed: &str,
    input: &str,
) -> Option<crate::auth::AttemptKeys> {
    let host = &run.host;
    let caller = host.caller();
    let keys = crate::auth::open_attempt_keys(&caller.keys.seal, sealed).ok()?;
    let attempt = &keys.attempt;
    let named = assignment.athanor_id == attempt.athanor_id
        && assignment.execution_id == attempt.execution_id
        && assignment.attempt == attempt.attempt
        && assignment.fence == attempt.fence
        && assignment.generation == attempt.generation
        && assignment.service == attempt.service;
    let ours = assignment.service == caller.keys.attempt.service
        && assignment.boot == caller.boot
        && assignment.member == caller.member
        && assignment.athanor_id == run.runner.tree.athanor_id();
    if !named || !ours {
        return None;
    }
    if crate::engine::digest(input.as_bytes()) != assignment.input_digest {
        return None;
    }
    read(input.as_bytes())
        .ok()
        .filter(|input| input.value().is_object())?;
    run.runner
        .relay
        .admit(&assignment.attempt)
        .await
        .then_some(keys)
}

/// A child the relay carries that the subtree has not yet started or
/// handed back: dropped so, its call was dropped while its `child` frame
/// was being written, and the relay carries it no longer. It ran nothing,
/// and the parent's close settles its row and charge.
struct Carried<'a> {
    relay: &'a crate::relay::Relay,
    attempt: Option<String>,
}

impl Carried<'_> {
    fn handed(mut self) {
        self.attempt = None;
    }
}

impl Drop for Carried<'_> {
    fn drop(&mut self) {
        if let Some(attempt) = &self.attempt {
            self.relay.retire(attempt);
        }
    }
}

/// A started child's answer while its call waits for it: dropped first,
/// the call hands it to its attempt, which waits for it before it closes.
struct Awaited {
    answer: Option<tokio::sync::oneshot::Receiver<Answer>>,
    host: std::sync::Arc<crate::attempt::Host>,
}

impl Drop for Awaited {
    fn drop(&mut self) {
        if let Some(answer) = self.answer.take() {
            self.host.awaiting(answer);
        }
    }
}

/// A fresh child key: 18 random bytes in unpadded base64url.
fn child_key() -> String {
    let mut bytes = [0u8; 18];
    getrandom::fill(&mut bytes).expect("the operating system's random source answers");
    crate::wire::encode_base64url(&bytes)
}

// A child CYFR admitted under `key` that the subtree did not start:
// nothing of it ran. One the subtree runs already is that running child,
// which is left as it is and the runner is not reused; any other leaves
// the relay and is given back.
async fn unstarted(run: &Run, key: &str, start: &Start, why: Unstarted) -> wasmtime::Result<Error> {
    let execution_id = &start.assignment.execution_id;
    if why == Unstarted::Known {
        run.host.note("a child admitted twice", || {
            format!("the child {execution_id} was admitted again while it runs")
        });
        run.runner.tree.doubt();
        return Ok(call_failed());
    }
    run.runner.relay.retire(&start.assignment.attempt);
    let reason = match why {
        Unstarted::Full => "its subtree runs as many attempts as an exit can name",
        Unstarted::Unannounced => "its child frame was not written",
        _ => "its subtree is ending",
    };
    release(run, key, execution_id, reason).await?;
    Ok(call_failed())
}

// A catalog tool call: its result's JSON text, or the guest's refusal.
async fn tool_call(
    run: &Run,
    call: Map<String, Value>,
    ticket: Ticket,
) -> wasmtime::Result<Result<String, Error>> {
    if let Err(refusal) = ticket.admit(budget::LARGE_ANSWER_BYTES).await {
        return Ok(Err(refusal));
    }
    let (outcome, _opening) = run.host.post("tool_call", call, &ticket).await;
    ended("tool_call", &outcome)?;
    // A tool's result is handed on as CYFR wrote it, read with no tree
    // built of it (`crate::host::Op::large`), under the run's opening.
    Ok(match outcome {
        Outcome::Answered(Reading::Raw { text, at }) => {
            String::from_utf8(text[at].to_vec()).map_err(|_| call_failed())
        }
        other => Err(host_refusal(run, "tool_call", other)),
    })
}

// The event of one tool or child call.
/// A guest's child call or tool call from its start to its end, awaited or
/// dropped: the operator event (`invoke.run` or `invoke.tool`) its end
/// sends, under the execution that made it. A call its guest dropped sends
/// it from a task of its own, since a drop cannot wait.
struct Invoked {
    host: std::sync::Arc<crate::attempt::Host>,
    name: &'static str,
    started: Instant,
    sent: bool,
}

impl Invoked {
    fn new(host: &std::sync::Arc<crate::attempt::Host>, name: &'static str) -> Invoked {
        Invoked {
            host: host.clone(),
            name,
            started: Instant::now(),
            sent: false,
        }
    }

    fn event(&self) -> Event {
        Event {
            name: self.name,
            measurements: vec![("duration_ms", super::storage::elapsed_ms(self.started))],
            metadata: vec![("parent_execution_id", Meta::text(self.host.execution_id()))],
        }
    }

    async fn end(mut self) {
        self.sent = true;
        self.host.event(self.event()).await;
    }
}

impl Drop for Invoked {
    fn drop(&mut self) {
        if self.sent {
            return;
        }
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            let (host, event) = (self.host.clone(), self.event());
            runtime.spawn(async move { host.event(event).await });
        }
    }
}
