// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr:host/storage`: a file operation CYFR runs for the attempt
//! (its `storage` call), under the paths the run's grant names.
//! What it may reach (actions, paths, scopes, sizes, quotas) is CYFR's to
//! decide, while the attempt still holds its row.
//!
//! In its first poll an operation reads its arguments against its room: a
//! write's or append's contents whose call would seal past a host call's
//! bound (`prima::locus::envelope::MAX_BODY_BYTES`), whatever the node's
//! `max_request_size` says, or past `max_request_size` itself, is refused
//! `request_too_large`, before anything is posted. So is a replace, as
//! `invalid_request`, whose `was` spells no digest. A read names only a
//! path, so its size is checked by the storage owner against the lesser of
//! `max_response_size` and a host answer's room. Then it takes its permit
//! and room, waits in the run's line for its answer's room, and asks CYFR,
//! a guarded call under the number it took in its first poll
//! (`super::guarded`): each act is its own number, so CYFR asks the person
//! for each one no standing answer covers.
//!
//! Which of `cyfr:host/types.error` a call that came to nothing is goes by
//! the shape of CYFR's answer (`unsuccessful`, `guest_error.json`'s
//! `cases`). Refused by CYFR, by the person or because the attempt is over,
//! and ended while the person was waited for, it is `refused`: nothing was
//! done. One that CYFR began and could not finish, such as a read of bytes
//! that are gone, is `failed`, and so is one whose answer does not read. A
//! call whose answer was lost is `uncertain`, since a write may be at the
//! path. Each call is a `storage.call` event.

use std::time::Instant;

use prima::b64;
use prima::digest::Digest;
use prima::locus::envelope::MAX_BODY_BYTES;
use prima::locus::host_api::Callback;
use serde_json::Value;
use wasmtime::component::{Accessor, HasSelf};

use super::bindings::cyfr::host::storage;
use super::{Error, Guest, Opening, Run, Ticket, args, guarded, refused, run_of};
use crate::budget;
use crate::control::{Event, Meta};
use crate::host::{Outcome, Reading};
use crate::wire::Json;
use crate::words;
use zeroize::Zeroizing;

impl storage::Host for Guest {}

impl<U: Send + 'static> storage::HostWithStore<U> for HasSelf<Guest> {
    async fn read(
        accessor: &Accessor<U, Self>,
        path: String,
    ) -> wasmtime::Result<Result<Vec<u8>, Error>> {
        read(&run_of(accessor), path).await
    }

    async fn write(
        accessor: &Accessor<U, Self>,
        path: String,
        contents: Vec<u8>,
    ) -> wasmtime::Result<Result<u64, Error>> {
        let run = run_of(accessor);
        operate(&run, "write", path, Some(contents.into()), |stored| {
            stored.small("size", Value::as_u64)
        })
        .await
    }

    async fn replace(
        accessor: &Accessor<U, Self>,
        path: String,
        was: String,
        contents: Vec<u8>,
    ) -> wasmtime::Result<Result<Option<u64>, Error>> {
        let run = run_of(accessor);
        let brought = Brought {
            was: Some(was),
            ..Brought::from(contents)
        };
        operate(&run, "replace", path, Some(brought), |stored| {
            if stored.small("written", Value::as_bool)? {
                stored.small("size", Value::as_u64).map(Some)
            } else {
                Ok(None)
            }
        })
        .await
    }

    async fn append(
        accessor: &Accessor<U, Self>,
        path: String,
        contents: Vec<u8>,
    ) -> wasmtime::Result<Result<u64, Error>> {
        let run = run_of(accessor);
        operate(&run, "append", path, Some(contents.into()), |stored| {
            stored.small("size", Value::as_u64)
        })
        .await
    }

    async fn list(
        accessor: &Accessor<U, Self>,
        prefix: String,
    ) -> wasmtime::Result<Result<Vec<String>, Error>> {
        let run = run_of(accessor);
        operate(&run, "list", prefix, None, Stored::files).await
    }

    async fn delete(
        accessor: &Accessor<U, Self>,
        path: String,
    ) -> wasmtime::Result<Result<bool, Error>> {
        let run = run_of(accessor);
        operate(&run, "delete", path, None, |stored| {
            stored.small("deleted", Value::as_bool)
        })
        .await
    }

    async fn exists(
        accessor: &Accessor<U, Self>,
        path: String,
    ) -> wasmtime::Result<Result<bool, Error>> {
        let run = run_of(accessor);
        operate(&run, "exists", path, None, |stored| {
            stored.small("exists", Value::as_bool)
        })
        .await
    }
}

/// The contents of the run's file at `path`, or the guest's refusal. An
/// `Err` of the outer result ends the run.
pub async fn read(run: &Run, path: String) -> wasmtime::Result<Result<Vec<u8>, Error>> {
    operate(run, "read", path, None, Stored::content).await
}

/// What a call has beside its path: a file's contents, cleared when they are
/// dropped, and the digest of what the file still has to hold, where it is
/// written over no other.
struct Brought {
    contents: Zeroizing<Vec<u8>>,
    was: Option<String>,
}

impl From<Vec<u8>> for Brought {
    fn from(contents: Vec<u8>) -> Self {
        Self {
            contents: Zeroizing::new(contents),
            was: None,
        }
    }
}

/// CYFR's answer to a storage call, read under the run's opening, which it
/// holds until its typed value is made: its value's text, read with no
/// tree built of it (`crate::wire::raw_ok`), and where its members are.
struct Stored {
    text: Zeroizing<Vec<u8>>,
    members: Vec<(String, std::ops::Range<usize>)>,
    _opening: Opening,
}

impl Stored {
    /// The first member named `name`, as its text.
    fn member(&self, name: &str) -> Option<&[u8]> {
        self.members
            .iter()
            .find(|(member, _)| member == name)
            .map(|(_, at)| &self.text[at.clone()])
    }

    /// A small member, read as a value.
    fn small<T>(&self, name: &str, read: impl Fn(&Value) -> Option<T>) -> Result<T, Error> {
        self.member(name)
            .and_then(|text| serde_json::from_slice::<Value>(text).ok())
            .and_then(|value| read(&value))
            .ok_or_else(not_current)
    }

    /// A read's contents: its base64 text decoded straight from the
    /// answer's text, which base64 needs no escape in.
    fn content(&self) -> Result<Vec<u8>, Error> {
        let text = self.member("content").ok_or_else(not_current)?;
        let quoted = text.len() >= 2 && text[0] == b'"' && !text.contains(&b'\\');
        if !quoted {
            return Err(not_current());
        }
        std::str::from_utf8(&text[1..text.len() - 1])
            .ok()
            .and_then(b64::decode_carried)
            .ok_or_else(not_current)
    }

    /// A list's names, made only when what they hold as the typed value
    /// fits the answer's room.
    fn files(&self) -> Result<Vec<String>, Error> {
        let text = self.member("files").ok_or_else(not_current)?;
        let names = crate::wire::elements(text).ok_or_else(not_current)?;
        let held = names
            .iter()
            .map(|at| budget::name_bytes(at.len() as u64))
            .sum::<u64>();
        if held > budget::LARGE_ANSWER_BYTES {
            return Err(super::failed(
                words::STORAGE_KIND,
                words::LIST_TOO_LARGE.to_owned(),
            ));
        }
        serde_json::from_slice::<Vec<String>>(text).map_err(|_| not_current())
    }
}

/// The answer's room of `action`: a read's (its contents) and a list's
/// (its names) are a large answer's ceiling, any other a small one's.
fn answer_room(action: &str) -> u64 {
    match action {
        "read" | "list" => budget::LARGE_ANSWER_BYTES,
        _ => budget::SMALL_ANSWER_BYTES,
    }
}

/// Run `action` on `path`, with what a write, a replace or an append brings: CYFR's
/// answer's members, or the guest's refusal. An `Err` of the outer result
/// ends the run.
async fn operate<T>(
    run: &Run,
    action: &'static str,
    path: String,
    brought: Option<Brought>,
    typed: impl FnOnce(&Stored) -> Result<T, Error>,
) -> wasmtime::Result<Result<T, Error>> {
    let started = Instant::now();
    let ask_no = run.ask_no();
    // The ticket goes last: what is answered is counted until the guest has
    // it, however long the event waits for the channel.
    let (answer, _ticket) = match first_poll(run, action, ask_no, path, brought) {
        Err(refusal) => (Ok(Err(refusal)), None),
        Ok((call, ticket)) => {
            let answer = asked(run, action, call, ask_no, &ticket).await;
            (answer, Some(ticket))
        }
    };
    // The event's status is the guest's answer's, its typed value made.
    let answer = answer.map(|stored| stored.and_then(|stored| typed(&stored)));
    let status = if matches!(answer, Ok(Ok(_))) {
        "ok"
    } else {
        "error"
    };
    run.host
        .event(Event {
            name: "storage.call",
            measurements: vec![("duration_ms", elapsed_ms(started))],
            metadata: vec![
                ("entry_ref", Meta::text(&run.entry_ref)),
                ("action", Meta::text(action)),
                ("status", Meta::text(status)),
            ],
        })
        .await;
    answer
}

/// What the import does before its first await: the call's args read
/// against its room, its permit and its argument's room.
fn first_poll(
    run: &Run,
    action: &'static str,
    ask_no: u64,
    path: String,
    brought: Option<Brought>,
) -> Result<(Json, Ticket), Error> {
    let (contents, was) = brought.map(|it| (it.contents, it.was)).unzip();
    let was = was.flatten();
    if was.as_ref().is_some_and(|was| Digest::parse(was).is_err()) {
        return Err(refused(words::INVALID_KIND, words::STORAGE_WAS));
    }
    let lifted = [
        path.len(),
        contents.as_ref().map_or(0, |contents| contents.len()),
        was.as_ref().map_or(0, String::len),
    ];
    let lifted = lifted.iter().sum::<usize>() as u64;
    if let Some(contents) = &contents
        && contents.len() as u64 > run.limits.max_request_size
    {
        return Err(refused(
            words::TOO_LARGE_KIND,
            words::storage_too_large(run.limits.max_request_size),
        ));
    }
    let mut members = vec![
        ("action", Value::String(action.to_owned())),
        ("ask_no", Value::from(ask_no)),
        ("path", Value::String(path)),
    ];
    if let Some(contents) = contents {
        members.push(("content", Value::String(b64::encode(&contents))));
    }
    if let Some(was) = was {
        members.push(("was", Value::String(was)));
    }
    let call = args(members);
    let text = crate::wire::json_len(&call) as u64;
    if crate::host::sealed_len(Callback::Storage, &call) > MAX_BODY_BYTES {
        return Err(refused(
            words::TOO_LARGE_KIND,
            words::storage_past_call(MAX_BODY_BYTES),
        ));
    }
    let ticket = run.ticket(false, budget::call_room(lifted, text))?;
    Ok((call, ticket))
}

async fn asked(
    run: &Run,
    action: &'static str,
    call: Json,
    ask_no: u64,
    ticket: &Ticket,
) -> wasmtime::Result<Result<Stored, Error>> {
    if let Err(refusal) = ticket.admit(answer_room(action)).await {
        return Ok(Err(refusal));
    }
    let (outcome, opening) = guarded(&run.host, Callback::Storage, call, ask_no, ticket).await?;
    Ok(match outcome {
        Outcome::Answered(Reading::Raw { text, at }) => {
            match crate::wire::members(&text[at.clone()]) {
                Some(members) => Ok(Stored {
                    members: members
                        .into_iter()
                        .map(|(name, span)| (name, at.start + span.start..at.start + span.end))
                        .collect(),
                    text,
                    _opening: opening,
                }),
                None => Err(not_current()),
            }
        }
        outcome => Err(unsuccessful(outcome)),
    })
}

/// What the guest is told of a storage call that came to nothing.
fn unsuccessful(outcome: Outcome) -> Error {
    match outcome {
        Outcome::Answered(Reading::GuestError {
            kind,
            message,
            remediation,
        }) => super::invoke::cyfr_refusal(&kind, &message, remediation),
        Outcome::Answered(Reading::Line {
            refusal: "line_denied",
            ..
        }) => refused(words::LINE_DENIED_KIND, words::LINE_DENIED),
        Outcome::Answered(Reading::Unanswered) => refused(words::STORAGE_KIND, words::UNANSWERED),
        Outcome::Answered(Reading::Refused("unavailable")) => {
            refused(words::STORAGE_KIND, words::STORAGE_UNAVAILABLE)
        }
        Outcome::Answered(Reading::Refused(_) | Reading::Line { .. }) => {
            refused(words::STORAGE_KIND, words::STORAGE_NOT_CURRENT)
        }
        Outcome::Answered(Reading::Failed(message)) => {
            super::failed(words::STORAGE_KIND, message.as_str())
        }
        Outcome::Uncertain => super::uncertain(Callback::Storage),
        _ => not_current(),
    }
}

fn not_current() -> Error {
    super::failed(words::STORAGE_KIND, words::STORAGE_NOT_CURRENT)
}

/// Milliseconds since `started`.
pub fn elapsed_ms(started: Instant) -> u64 {
    u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX)
}
