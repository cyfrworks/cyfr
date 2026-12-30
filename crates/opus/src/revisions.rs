// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The revisions of what a person defines. A change names the one it was made
//! from, and that is of one definition alone: something that was removed and
//! made anew under its name is at another.

use arca::{Record, Row, ScopedTx, StoreError, Value};

use crate::tables::{ADD_DEFINITIONS, LAST_REVISION, REVISED_DEFINITIONS};

struct Last(i64);

impl Record for Last {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        row.integer("revision").map(Self)
    }
}

/// The next revision of `rows`' athanor, which it gives nothing else.
pub(crate) fn next(rows: &impl ScopedTx) -> Result<u64, StoreError> {
    let last: Option<Last> = rows.one(LAST_REVISION, ())?;
    let next = last.as_ref().map_or(0, |last| last.0) + 1;
    let statement = match last {
        Some(_) => REVISED_DEFINITIONS,
        None => ADD_DEFINITIONS,
    };
    rows.run(statement, [("revision", Value::Integer(next))])?;
    u64::try_from(next).map_err(|_| StoreError::Internal)
}
