// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a test's gates decide of shares.

use super::*;
use crate::shares::Sharing;

impl Sharing for Allow {
    fn shared(
        &self,
        _rows: &Rows<'_, '_>,
        person: PersonId,
        share: ShareId,
    ) -> Result<Found, Refusal> {
        let taken = lock(&self.rights.0);
        let held = taken.shares.get(&share).filter(|(owner, with)| {
            with.contains(&person)
                && !taken.denied.contains(owner)
                && !taken.denied.contains(&person)
        });
        let (owner, _) = held.ok_or(NOT_SEATED)?;
        Ok(Found {
            person: *owner,
            athanor: athanor_of(*owner),
            via: None,
            standing: REV,
        })
    }
}

impl Sharing for Refuse {
    fn shared(
        &self,
        _rows: &Rows<'_, '_>,
        _person: PersonId,
        _share: ShareId,
    ) -> Result<Found, Refusal> {
        Err(self.why.clone())
    }
}
