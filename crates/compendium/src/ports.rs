// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Compendium answers for the crates below it. Each holds nothing, and
//! reads through the transaction it is given.

use arca::AthanorRead;
use prima::digest::Digest;
use prima::{EntryRef, Refusal};
use sanctum::{EntryFacts, FrameFacts};

/// What the Gate asks of an entry.
pub struct Facts;

impl EntryFacts for Facts {
    fn manifest(
        &self,
        rows: &AthanorRead<'_, '_>,
        entry: &EntryRef,
    ) -> Result<Option<Digest>, Refusal> {
        todo!()
    }

    fn frame(
        &self,
        rows: &AthanorRead<'_, '_>,
        entry: &EntryRef,
    ) -> Result<Option<FrameFacts>, Refusal> {
        todo!()
    }
}
