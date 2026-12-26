// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a test's gates decide of seats.

use super::*;
use crate::shared_threads::Seats;

impl Seats for Allow {
    fn seated(
        &self,
        _rows: &Rows<'_, '_>,
        person: PersonId,
        thread: SharedThreadId,
    ) -> Result<StandingRev, Refusal> {
        if self.sits(person, thread) {
            Ok(REV)
        } else {
            Err(NOT_SEATED)
        }
    }
}

impl Seats for Refuse {
    fn seated(
        &self,
        _rows: &Rows<'_, '_>,
        _person: PersonId,
        _thread: SharedThreadId,
    ) -> Result<StandingRev, Refusal> {
        Err(self.why.clone())
    }
}
