// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a test's gates count: they count nothing, and nobody asks too often
//! until a test says so.

use super::*;
use crate::rates::{Counted, Counting, Tried, too_often};

impl Rights {
    /// `person` has called as often as the home lets them: whatever they
    /// call themselves is refused so, but for what only takes authority
    /// away.
    pub fn too_often(&self, person: PersonId) {
        lock(&self.0).too_often.insert(person);
    }
}

/// Forgets how often anyone did anything, and what of it was written down, as
/// the turn of an hour does.
pub fn unhurried(sanctum: &Sanctum) {
    sanctum.core.counts.forget();
    sanctum.core.tallies.forget();
}

impl Counting for Allow {
    fn may(&self, _core: &Core, tried: &Tried, now: WallTime) -> Result<(), Refusal> {
        match tried.by {
            Counted::Person(person) if lock(&self.rights.0).too_often.contains(&person) => {
                Err(too_often(now))
            }
            _ => Ok(()),
        }
    }

    fn counts(&self, core: &Core, tried: &[Tried], now: WallTime) -> Result<(), Refusal> {
        tried
            .iter()
            .try_for_each(|tried| self.may(core, tried, now))
    }
}

/// Whoever it refuses is refused as the test told it, and for nothing else.
impl Counting for Refuse {
    fn may(&self, _core: &Core, _tried: &Tried, _now: WallTime) -> Result<(), Refusal> {
        Ok(())
    }

    fn counts(&self, _core: &Core, _tried: &[Tried], _now: WallTime) -> Result<(), Refusal> {
        Ok(())
    }
}
