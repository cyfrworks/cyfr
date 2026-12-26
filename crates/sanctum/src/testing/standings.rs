// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a test's gates decide of standings.

use super::*;
use crate::standings::Acting;

impl Acting for Allow {
    fn hold(&self, _rows: &Rows<'_, '_>, id: StandingId) -> Result<(Found, Ceiling), Refusal> {
        let taken = lock(&self.rights.0);
        let held = taken.standings.get(&id);
        let held = held.filter(|(person, _)| !taken.denied.contains(person));
        let (person, ceiling) = held.ok_or(NOBODY.at(Stage::Whose))?;
        let found = Found {
            person: *person,
            athanor: athanor_of(*person),
            via: Some(id),
            standing: REV,
        };
        Ok((found, ceiling.clone()))
    }
}

impl Acting for Refuse {
    fn hold(&self, _rows: &Rows<'_, '_>, _id: StandingId) -> Result<(Found, Ceiling), Refusal> {
        Err(self.why.clone())
    }
}
