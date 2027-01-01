// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr:host/invoke`: other reagents and CYFR's catalog tools, each
//! decided by CYFR under the authority it holds for the attempt.
//!
//! **A child** (`run`) is admitted by CYFR (`admit_child`) under a child
//! key the runner mints, and run as an attempt of this runner's subtree
//! (`crate::subtree::Tree`), its call waiting for its answer. A lost
//! admission is asked again under the same key, so CYFR admits one child
//! however its answer is lost. CYFR answers what admits the child, its
//! assignment and its attempt's keys sealed under the parent's attempt's seal
//! key, which the relay's service reads too, and beside it the child's attempt
//! and the input its digest binds (the child's call document); a child is asked
//! for its secrets at each get, as its root is. The
//! child runs only when its keys open, they, its assignment and the answer
//! beside them name the same attempt, its assignment names this runner's service and boot, the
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
//! **A tool** (`tool`) is a catalog tool call (`tool_call`): its `name`,
//! `action` and `args` sent apart, the args as the guest gave them,
//! answered its result's JSON, or CYFR's refusal as it is.
//!
//! Each is one post for as long as it is outstanding: a child holds its
//! permit and room from its admission to its answer.

use std::sync::Arc;
use std::time::Instant;

use prima::digest::Digest;
use prima::locus::envelope::{MAX_ARGUMENT_DEPTH, MAX_ARGUMENT_VALUES, MAX_BODY_BYTES};
use prima::locus::host_api::Callback;
use prima::locus::worker::{Assignment, Token, open_attempt_keys};
use serde::Serialize;
use serde_json::Value;
use wasmtime::component::{Accessor, HasSelf};
use zeroize::Zeroizing;

use super::bindings::cyfr::host::invoke::{self, Child};
use super::{Error, Guest, Run, Ticket, args, ended, failed, refused, run_of};
use crate::attempt::{Answer, Start, Told};
use crate::budget;
use crate::control::{Event, Meta};
use crate::host::{Keyed, Outcome, Reading, nonce};
use crate::relay::Unconnected;
use crate::subtree::{Stop, StopOnDrop, Unstarted};
use crate::time::OwnTime;
use crate::wire::{Document, Json, read, request_body, scan};
use crate::words;

impl invoke::Host for Guest {}

impl<U: Send + 'static> invoke::HostWithStore<U> for HasSelf<Guest> {
    async fn run(
        accessor: &Accessor<U, Self>,
        asked: Child,
    ) -> wasmtime::Result<Result<String, Error>> {
        child(&run_of(accessor), asked).await
    }

    async fn tool(
        accessor: &Accessor<U, Self>,
        name: String,
        action: String,
        args_json: String,
    ) -> wasmtime::Result<Result<String, Error>> {
        tool(&run_of(accessor), name, action, args_json).await
    }
}

/// The run's call of `child`: its answer, or the guest's refusal. An `Err`
/// of the outer result ends the run.
///
/// The event of its end waits for the control channel, so the call has
/// nothing by then that its ticket does not count: what it was asked with is
/// gone, and the ticket goes after what it is answered with is the guest's.
pub async fn child(run: &Run, child: Child) -> wasmtime::Result<Result<String, Error>> {
    let invoked = Invoked::new(&run.host, "invoke.run");
    let (answer, _ticket) = match first_poll_child(run, child) {
        Ok((body, key, ticket)) => (run_child(run, body, &key, &ticket).await?, Some(ticket)),
        Err(refusal) => (Err(refusal), None),
    };
    invoked.end().await;
    Ok(answer)
}

/// The run's call of the tool `name`, as `child` is one of a child.
pub async fn tool(
    run: &Run,
    name: String,
    action: String,
    args_json: String,
) -> wasmtime::Result<Result<String, Error>> {
    let invoked = Invoked::new(&run.host, "invoke.tool");
    let (answer, _ticket) = match first_poll_tool(run, name, action, args_json) {
        Ok((body, ticket)) => (tool_call(run, body, &ticket).await?, Some(ticket)),
        Err(refusal) => (Err(refusal), None),
    };
    invoked.end().await;
    Ok(answer)
}

/// A guest's JSON document that a call carries among its arguments: an
/// object, or the refusal naming `what`. It is measured first, so what CYFR
/// would not read of the call is never sent.
fn object(text: &str, what: &str) -> Result<Document, Error> {
    let invalid = |why| Err(refused(words::INVALID_KIND, why));
    let scanned = scan(text.as_bytes());
    if scanned.depth > MAX_ARGUMENT_DEPTH {
        return invalid(words::request_too_deep());
    }
    if scanned.values > MAX_ARGUMENT_VALUES {
        return invalid(words::request_too_many());
    }
    match Document::of(text) {
        Some(document) if document.is_object() => Ok(document),
        Some(_) => invalid(words::not_object(what)),
        None => invalid(words::not_json(what)),
    }
}

/// The args of an `admit_child`.
#[derive(Serialize)]
struct ChildArgs<'c> {
    args: Document,
    child_key: &'c str,
    #[serde(skip_serializing_if = "Option::is_none")]
    connection: Option<&'c str>,
    function: &'c str,
    need: Option<&'c str>,
    reference: &'c str,
}

/// The args of a `tool_call`. The action goes beside the tool's own, never
/// among them: CYFR reads the name and action as one operation and refuses
/// an "action" the guest put among its args.
#[derive(Serialize)]
struct ToolArgs<'c> {
    action: &'c str,
    args: Document,
    name: &'c str,
}

/// The body of the call `op` with `args`, and the ticket whose room holds
/// it and what `lifted` it.
fn asks(
    run: &Run,
    op: Callback,
    lifted: u64,
    args: &impl Serialize,
) -> Result<(Zeroizing<String>, Ticket), Error> {
    if crate::host::sealed_len(op, args) > MAX_BODY_BYTES {
        return Err(refused(
            words::TOO_LARGE_KIND,
            words::INVOKE_TOO_LARGE.to_owned(),
        ));
    }
    let text = crate::wire::json_len(args) as u64;
    let ticket = run.ticket(false, budget::call_room(lifted, text))?;
    Ok((request_body(op.name(), args), ticket))
}

/// A child call's body, the key it is admitted under and its ticket, made in
/// the call's first poll, past which its args are held cleared in that body
/// alone. The guest's lineage keys never reach CYFR: the
/// child's parent and root are the attempt's, and its input only the call's
/// own function and args, with its defaults where the child has any.
fn first_poll_child(
    run: &Run,
    mut child: Child,
) -> Result<(Zeroizing<String>, String, Ticket), Error> {
    let lifted = (child.reference.len()
        + child.function.len()
        + child.args.len()
        + child.need.as_ref().map_or(0, String::len)
        + child.connection.as_ref().map_or(0, String::len)) as u64;
    let args_json = Zeroizing::new(std::mem::take(&mut child.args));
    if args_json.len() as u64 > run.limits.max_request_size {
        return Err(refused(
            words::TOO_LARGE_KIND,
            words::INVOKE_TOO_LARGE.to_owned(),
        ));
    }
    if child.reference.is_empty() {
        return Err(refused(words::INVALID_KIND, words::NO_REFERENCE.to_owned()));
    }
    let key = nonce();
    let args = ChildArgs {
        args: object(&args_json, "args")?,
        child_key: &key,
        connection: child.connection.as_deref(),
        function: &child.function,
        need: child.need.as_deref(),
        reference: &child.reference,
    };
    let (body, ticket) = asks(run, Callback::AdmitChild, lifted, &args)?;
    Ok((body, key, ticket))
}

/// A tool call's body and its ticket, made in the call's first poll, past
/// which nothing of what the guest gave is held.
fn first_poll_tool(
    run: &Run,
    name: String,
    action: String,
    args_json: String,
) -> Result<(Zeroizing<String>, Ticket), Error> {
    let lifted = (name.len() + action.len() + args_json.len()) as u64;
    let args_json = Zeroizing::new(args_json);
    if args_json.len() as u64 > run.limits.max_request_size {
        return Err(refused(
            words::TOO_LARGE_KIND,
            words::INVOKE_TOO_LARGE.to_owned(),
        ));
    }
    let args = ToolArgs {
        action: &action,
        args: object(&args_json, "args")?,
        name: &name,
    };
    asks(run, Callback::ToolCall, lifted, &args)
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
fn host_refusal(run: &Run, op: Callback, outcome: Outcome) -> Error {
    match outcome {
        Outcome::Answered(Reading::GuestError {
            kind,
            message,
            remediation,
        }) => cyfr_refusal(&kind, &message, remediation),
        Outcome::Uncertain => super::uncertain(op),
        _ => {
            let host = &run.host;
            host.note("a host call refused in no words of its own", || {
                format!(
                    "{}'s {} was refused or not answered",
                    host.execution_id(),
                    op.name()
                )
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

/// Admit, start and wait for the child `body` asks for under `key`: its
/// answer, or CYFR's error. An `Err` of the outer result ends the run.
async fn run_child(
    run: &Run,
    body: Zeroizing<String>,
    key: &str,
    ticket: &Ticket,
) -> wasmtime::Result<Result<String, Error>> {
    let argument = ticket.room.bytes();
    let room = budget::child_room(crate::wire::embedded_len(&body) as u64);
    if let Err(refusal) = ticket.admit(room).await {
        return Ok(Err(refusal));
    }
    let admitting = run.host.post_written(Callback::AdmitChild, &body, ticket);
    let (outcome, opening) = admitting.await;
    drop(body);
    // The admission is read at once: the opening goes before the child
    // runs, and the room beyond its output's.
    drop(opening);
    ticket.room.shrink_to(argument + budget::CHILD_ANSWER_BYTES);
    ended(Callback::AdmitChild, &outcome)?;
    let (admits, answer) = match outcome {
        Outcome::Answered(Reading::Admitted { admits, answer }) => (admits, answer),
        // An answer that says it grants and admits nobody names nothing to
        // give back.
        Outcome::Answered(Reading::Ok(_)) => return Ok(Err(call_failed())),
        other => return Ok(Err(host_refusal(run, Callback::AdmitChild, other))),
    };
    let start = match admitted(run, key, admits, answer).await? {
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
        attempt: Some(start.assignment.attempt.attempt.clone()),
    };
    let started = tree
        .start_child(start, run.runner.clone(), stop, Some(waiter))
        .await;
    carried.handed();
    if let Err((why, start)) = started {
        guard.disarm();
        return unstarted(run, key, &start, why).await.map(Err);
    }
    // Dropped before its answer, the call hands the answer to come to its
    // attempt, whose close waits for it: a child ends before its parent.
    let mut awaited = Awaited {
        answer: Some(answered),
        host: run.host.clone(),
    };
    let told = awaited.answer.as_mut().expect("the answer").await.ok();
    awaited.answer = None;
    guard.disarm();
    if told.as_ref().is_none_or(|told| told.in_doubt) {
        run.host.doubts();
    }
    Ok(match told.map(|told| told.answer) {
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
            Err(super::uncertain(Callback::AdmitChild))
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
    mut admits: Json,
    mut answer: Json,
) -> wasmtime::Result<Result<Start, Error>> {
    // The child is identified by its assignment first: one that does not
    // read names nothing to give back, and is left to the parent's close.
    let token = match member(&mut admits, "assignment") {
        Some(Value::String(token)) => Token::from_wire(token),
        _ => return Ok(Err(call_failed())),
    };
    let Ok(assignment) = Assignment::read(&token).map(Zeroizing::new) else {
        return Ok(Err(call_failed()));
    };
    let execution_id = &assignment.attempt.execution_id;
    // Checked whole while each part is still the answer's, which clears
    // them all as it drops; taken apart only once it is known good.
    let whole = matches!(admits.value().get("attempt_keys"), Some(Value::String(_)))
        && matches!(answer.value().get("input"), Some(Value::String(_)));
    if !whole {
        release(run, key, execution_id, "its admission is incomplete").await?;
        return Ok(Err(call_failed()));
    }
    // What admits it was read by the relay's service too: an answer beside it
    // that is another child's is none of this one's.
    let named = answer.value().get("attempt").and_then(Value::as_str);
    if named != Some(assignment.attempt.attempt.as_str()) {
        release(run, key, execution_id, "its answer names another").await?;
        return Ok(Err(call_failed()));
    }
    let (Some(Value::String(sealed)), Some(Value::String(input))) = (
        member(&mut admits, "attempt_keys"),
        member(&mut answer, "input"),
    ) else {
        unreachable!("checked whole")
    };
    let (sealed, input) = (Zeroizing::new(sealed), Zeroizing::new(input));
    // Admitted for this runner but not startable by it: given back at
    // once, rather than left to the parent's close.
    let Some(keyed) = checked(run, &assignment, &sealed, &input).await else {
        release(run, key, execution_id, "it does not run here").await?;
        return Ok(Err(call_failed()));
    };
    Ok(Ok(Start {
        token,
        assignment,
        input: Zeroizing::new(input.as_bytes().to_vec()),
        keyed,
        child: true,
        unconnected: Unconnected::called_by(run.host.unconnected()).into(),
        time: OwnTime::called_by(run.host.time()).into(),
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
            Callback::ReleaseChild,
            args([("child_key", Value::String(key.to_owned()))]),
        )
        .await;
    ended(Callback::ReleaseChild, &released)
}

// The child's keys, when what CYFR answered for it is a child this runner
// runs for this attempt; the relay then carries the child's attempt.
async fn checked(run: &Run, assignment: &Assignment, sealed: &str, input: &str) -> Option<Keyed> {
    let caller = run.host.caller();
    let Keyed {
        attempt: ours,
        keys,
    } = &caller.keyed;
    let (attempt, keys) = open_attempt_keys(&keys.seal, sealed).ok()?;
    let is_ours = attempt.service == ours.service
        && assignment.boot == caller.boot
        && assignment.member == caller.member
        && attempt.athanor_id == run.runner.tree.athanor_id();
    if assignment.attempt != attempt || !is_ours {
        return None;
    }
    if Digest::of(input.as_bytes()) != assignment.input_digest {
        return None;
    }
    read(input.as_bytes())
        .ok()
        .filter(|input| input.value().is_object())?;
    let is_carried = run.runner.relay.admit(&attempt.attempt).await;
    is_carried.then_some(Keyed {
        attempt,
        keys: Arc::new(keys),
    })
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
    answer: Option<tokio::sync::oneshot::Receiver<Told>>,
    host: Arc<crate::attempt::Host>,
}

impl Drop for Awaited {
    fn drop(&mut self) {
        if let Some(answer) = self.answer.take() {
            self.host.awaiting(answer);
        }
    }
}

// A child CYFR admitted under `key` that the subtree did not start:
// nothing of it ran. One the subtree runs already is that running child,
// which is left as it is and the runner is not reused; any other leaves
// the relay and is given back.
async fn unstarted(run: &Run, key: &str, start: &Start, why: Unstarted) -> wasmtime::Result<Error> {
    let execution_id = &start.assignment.attempt.execution_id;
    if why == Unstarted::Known {
        run.host.note("a child admitted twice", || {
            format!("the child {execution_id} was admitted again while it runs")
        });
        run.runner.tree.doubt();
        return Ok(call_failed());
    }
    run.runner.relay.retire(&start.assignment.attempt.attempt);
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
    body: Zeroizing<String>,
    ticket: &Ticket,
) -> wasmtime::Result<Result<String, Error>> {
    if let Err(refusal) = ticket.admit(budget::LARGE_ANSWER_BYTES).await {
        return Ok(Err(refusal));
    }
    let calling = run.host.post_written(Callback::ToolCall, &body, ticket);
    let (outcome, _opening) = calling.await;
    ended(Callback::ToolCall, &outcome)?;
    // A tool's result is handed on as CYFR wrote it, read with no tree
    // built of it (`crate::wire::raw_ok`), under the run's opening.
    Ok(match outcome {
        Outcome::Answered(Reading::Raw { text, at }) => {
            String::from_utf8(text[at].to_vec()).map_err(|_| call_failed())
        }
        other => Err(host_refusal(run, Callback::ToolCall, other)),
    })
}

/// A guest's child call or tool call from its start to its end, awaited or
/// dropped: the operator event (`invoke.run` or `invoke.tool`) its end
/// sends, under the execution that made it. A call its guest dropped sends
/// it from a task of its own, since a drop cannot wait.
struct Invoked {
    host: Arc<crate::attempt::Host>,
    name: &'static str,
    started: Instant,
    sent: bool,
}

impl Invoked {
    fn new(host: &Arc<crate::attempt::Host>, name: &'static str) -> Invoked {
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
