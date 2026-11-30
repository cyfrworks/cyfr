// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr:host/storage`: a file operation CYFR runs for the attempt
//! (`Prima.HostAPI`'s `storage`), under the paths the run's grant names.
//! What it may reach (actions, paths, scopes, sizes, quotas) is CYFR's to
//! decide, while the attempt still holds its row.
//!
//! In its first poll an operation reads its arguments against its room: a
//! write's or append's contents whose call would seal past a host call's
//! bound (`crate::host::MAX_BODY_BYTES`), whatever the node's
//! `max_request_size` says, or past `max_request_size` itself, is refused
//! `request_too_large`, before anything is posted. A read names only a
//! path, so its size is checked by the storage owner against the lesser of
//! `max_response_size` and a host answer's room. Then it takes its permit
//! and room, waits in the run's line for its answer's room, and asks CYFR.
//!
//! CYFR's own refusal is answered as it is (`refused`); the attempt no
//! longer holding its row, or CYFR's store unable to answer, is
//! `storage_error`; a call whose answer was lost is `uncertain`, since a
//! write may be at the path. Each call is a `storage.call` event.

use std::time::Instant;

use serde_json::Value;
use wasmtime::component::{Accessor, HasSelf};

use super::bindings::cyfr::host::storage;
use super::{Error, Guest, Run, Ticket, args, ended, refused, run_of};
use crate::budget;
use crate::control::{Event, Meta};
use crate::host::{Outcome, Reading};
use crate::wire::{decode_base64, encode_base64};
use crate::words;

impl storage::Host for Guest {}

impl<U: Send + 'static> storage::HostWithStore<U> for HasSelf<Guest> {
    async fn read(
        accessor: &Accessor<U, Self>,
        path: String,
    ) -> wasmtime::Result<Result<Vec<u8>, Error>> {
        let run = run_of(accessor);
        let answer = operate(&run, "read", path, None).await?;
        Ok(answer.and_then(|mut members| {
            let content = members
                .take_member("content")
                .and_then(|content| content.value().as_str().and_then(decode_base64));
            content.ok_or_else(not_current)
        }))
    }

    async fn write(
        accessor: &Accessor<U, Self>,
        path: String,
        contents: Vec<u8>,
    ) -> wasmtime::Result<Result<u64, Error>> {
        let run = run_of(accessor);
        let answer = operate(&run, "write", path, Some(contents)).await?;
        Ok(answer.and_then(|members| size(&members)))
    }

    async fn append(
        accessor: &Accessor<U, Self>,
        path: String,
        contents: Vec<u8>,
    ) -> wasmtime::Result<Result<u64, Error>> {
        let run = run_of(accessor);
        let answer = operate(&run, "append", path, Some(contents)).await?;
        Ok(answer.and_then(|members| size(&members)))
    }

    async fn list(
        accessor: &Accessor<U, Self>,
        prefix: String,
    ) -> wasmtime::Result<Result<Vec<String>, Error>> {
        let run = run_of(accessor);
        let answer = operate(&run, "list", prefix, None).await?;
        Ok(
            answer.and_then(|members| match members.value().get("files") {
                Some(Value::Array(files)) => files
                    .iter()
                    .map(|file| file.as_str().map(str::to_owned))
                    .collect::<Option<Vec<String>>>()
                    .ok_or_else(not_current),
                _ => Err(not_current()),
            }),
        )
    }

    async fn delete(
        accessor: &Accessor<U, Self>,
        path: String,
    ) -> wasmtime::Result<Result<bool, Error>> {
        let run = run_of(accessor);
        let answer = operate(&run, "delete", path, None).await?;
        Ok(answer.and_then(|members| flag(&members, "deleted")))
    }

    async fn exists(
        accessor: &Accessor<U, Self>,
        path: String,
    ) -> wasmtime::Result<Result<bool, Error>> {
        let run = run_of(accessor);
        let answer = operate(&run, "exists", path, None).await?;
        Ok(answer.and_then(|members| flag(&members, "exists")))
    }
}

/// The answer's room of `action`: a read's or a list's is a host answer's
/// bound, any other a small acknowledgement.
fn answer_room(action: &str) -> u64 {
    budget::answer_room(match action {
        "read" | "list" => budget::LARGE_ANSWER_BYTES,
        _ => budget::SMALL_ANSWER_BYTES,
    })
}

/// Run `action` on `path`, with `contents` for a write or an append: CYFR's
/// answer's members, or the guest's refusal. An `Err` of the outer result
/// ends the run.
async fn operate(
    run: &Run,
    action: &'static str,
    path: String,
    contents: Option<Vec<u8>>,
) -> wasmtime::Result<Result<crate::wire::Json, Error>> {
    let started = Instant::now();
    let answer = match first_poll(run, action, path, contents) {
        Err(refusal) => Ok(Err(refusal)),
        Ok((call, ticket)) => asked(run, action, call, ticket).await,
    };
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
                ("component_ref", Meta::text(&run.component_ref)),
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
    path: String,
    contents: Option<Vec<u8>>,
) -> Result<(serde_json::Map<String, Value>, Ticket), Error> {
    let lifted = (path.len() + contents.as_ref().map_or(0, Vec::len)) as u64;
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
        ("path", Value::String(path)),
    ];
    if let Some(contents) = contents {
        members.push(("content", Value::String(encode_base64(&contents))));
    }
    let call = args(members);
    let text = crate::wire::json_len(&call) as u64;
    if crate::host::sealed_len("storage", &call) > crate::host::MAX_BODY_BYTES {
        return Err(refused(
            words::TOO_LARGE_KIND,
            words::storage_past_call(crate::host::MAX_BODY_BYTES),
        ));
    }
    let ticket = run.ticket(false, budget::call_room(lifted, text))?;
    Ok((call, ticket))
}

async fn asked(
    run: &Run,
    action: &'static str,
    call: serde_json::Map<String, Value>,
    ticket: Ticket,
) -> wasmtime::Result<Result<crate::wire::Json, Error>> {
    if let Err(refusal) = ticket.admit(answer_room(action)).await {
        return Ok(Err(refusal));
    }
    let outcome = run.host.post("storage", call, &ticket).await;
    ended("storage", &outcome)?;
    Ok(stored(outcome))
}

fn stored(outcome: Outcome) -> Result<crate::wire::Json, Error> {
    match outcome {
        Outcome::Answered(Reading::Ok(members)) if members.value().is_object() => Ok(members),
        Outcome::Answered(Reading::GuestError {
            kind,
            message,
            remediation,
        }) => Err(super::invoke::cyfr_refusal(&kind, &message, remediation)),
        Outcome::Answered(Reading::Refused("unavailable")) => Err(super::failed(
            words::STORAGE_KIND,
            words::STORAGE_UNAVAILABLE,
        )),
        Outcome::Uncertain => Err(super::uncertain("storage")),
        _ => Err(not_current()),
    }
}

fn not_current() -> Error {
    super::failed(words::STORAGE_KIND, words::STORAGE_NOT_CURRENT)
}

// A write's or append's size, as CYFR answered it.
fn size(members: &crate::wire::Json) -> Result<u64, Error> {
    members
        .value()
        .get("size")
        .and_then(Value::as_u64)
        .ok_or_else(not_current)
}

// A flag of CYFR's answer.
fn flag(members: &crate::wire::Json, name: &str) -> Result<bool, Error> {
    members
        .value()
        .get(name)
        .and_then(Value::as_bool)
        .ok_or_else(not_current)
}

/// Milliseconds since `started`.
pub fn elapsed_ms(started: Instant) -> u64 {
    u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX)
}
