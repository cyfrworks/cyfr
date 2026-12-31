// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What each keyed call was answered, among its caller's own rows, wherever
//! the thread it drew on is. It is written in the transaction that decided
//! it, and kept for as long as the Gate keeps the key.

use arca::{AthanorRead, AthanorTx, ScopedRead as _, ScopedTx as _, StoreError, Value};
use prima::{Refusal, ThreadRef};
use sanctum::{CallKey, IDEMPOTENCY_RETENTION_MS};
use serde::Serialize;
use serde::de::DeserializeOwned;

use crate::tables::{ADD_ANSWER, ANSWER, DROP_ANSWER, TRIM_ANSWERS, TextRow, integer, json};

/// Keeps `answer` as what the call under `key` was given, in the place of
/// any that stood there.
pub(crate) fn keep(
    rows: &AthanorTx<'_, '_>,
    key: Option<&CallKey>,
    thread: ThreadRef,
    answer: &impl Serialize,
) -> Result<(), Refusal> {
    let now = rows.now().0;
    let past = [(
        "through",
        integer(now.saturating_sub(IDEMPOTENCY_RETENTION_MS)),
    )];
    rows.run(TRIM_ANSWERS, past)?;
    let Some(key) = key else {
        return Ok(());
    };
    rows.run(DROP_ANSWER, [("idem", Value::Text(key.key()))])?;
    let (thread, answer) = (thread.to_string(), json(answer)?);
    let row = [
        ("idem", Value::Text(key.key())),
        ("thread_id", Value::Text(&thread)),
        ("answer", Value::Text(&answer)),
        ("at", integer(now)),
    ];
    Ok(rows.run(ADD_ANSWER, row).map(drop)?)
}

/// What the call under `key` was answered, of `thread`, or none where that is
/// kept no more.
pub(crate) fn kept<A: DeserializeOwned>(
    rows: &AthanorRead<'_, '_>,
    key: &CallKey,
    thread: ThreadRef,
) -> Result<Option<A>, Refusal> {
    let since = rows.now().0.saturating_sub(IDEMPOTENCY_RETENTION_MS);
    let thread = thread.to_string();
    let of = [
        ("idem", Value::Text(key.key())),
        ("thread", Value::Text(&thread)),
        ("since", integer(since)),
    ];
    let row: Option<TextRow> = rows.one(ANSWER, of)?;
    let read = |row: TextRow| {
        serde_json::from_str(&row.0).map_err(|_| {
            StoreError::Corrupt {
                statement: "ANSWER",
            }
            .into()
        })
    };
    row.map(read).transpose()
}
