// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a test's gates count: they count nothing, and nobody asks too often
//! until a test says so.

use super::*;
use crate::rates::{Counted, Counting, Tried, too_often};
use crate::tables::RowsMut;

impl Rights {
    /// `person` has called as often as the home lets them: whatever they
    /// call themselves is refused so, but for what only takes authority
    /// away.
    pub fn too_often(&self, person: PersonId) {
        lock(&self.0).too_often.insert(person);
    }
}

/// Forgets how often anyone did anything, as the turn of a minute does.
pub async fn unhurried(sanctum: &Sanctum) {
    let core = sanctum.core.clone();
    let forgotten = sanctum.core.store.write(Lane::Control, move |tx| {
        core.rows_mut(tx).drop_rates_but(u64::MAX)
    });
    forgotten.await.expect("the counts are forgotten");
}

impl Counting for Allow {
    fn may(&self, _rows: &Rows<'_, '_>, tried: &Tried, now: WallTime) -> Result<(), Refusal> {
        match tried.by {
            Counted::Person(person) if lock(&self.rights.0).too_often.contains(&person) => {
                Err(too_often(now))
            }
            _ => Ok(()),
        }
    }

    fn counts(&self, rows: &RowsMut<'_, '_>, tried: &Tried, now: WallTime) -> Result<(), Refusal> {
        self.may(rows, tried, now)
    }
}

/// Whoever it refuses is refused as the test told it, and for nothing else.
impl Counting for Refuse {
    fn may(&self, _rows: &Rows<'_, '_>, _tried: &Tried, _now: WallTime) -> Result<(), Refusal> {
        Ok(())
    }

    fn counts(
        &self,
        _rows: &RowsMut<'_, '_>,
        _tried: &Tried,
        _now: WallTime,
    ) -> Result<(), Refusal> {
        Ok(())
    }
}
