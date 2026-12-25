// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Compendium answers for the crates below it. Each holds nothing, and
//! reads through the transaction it is given.

use arca::{AthanorRead, ScopedRead};
use prima::digest::Digest;
use prima::{EntryRef, Refusal};
use sanctum::{EntryFacts, FrameFacts};

use crate::rows;

/// What the Gate asks of an entry. It is handed an athanor's rows and
/// nothing that names their opening, so it answers from the one open store
/// that holds them.
pub struct Facts;

impl EntryFacts for Facts {
    fn manifest(
        &self,
        rows: &AthanorRead<'_, '_>,
        entry: &EntryRef,
    ) -> Result<Option<Digest>, Refusal> {
        let table = rows::holding(rows.scope())?;
        let version = table.and_then(|table| table.find(rows.scope(), entry));
        Ok(version.map(|version| version.manifest.digest))
    }

    fn frame(
        &self,
        rows: &AthanorRead<'_, '_>,
        entry: &EntryRef,
    ) -> Result<Option<FrameFacts>, Refusal> {
        let table = rows::holding(rows.scope())?;
        let version = table.and_then(|table| table.find(rows.scope(), entry));
        let policy = version.and_then(|version| version.frame_policy());
        Ok(policy.map(|policy| FrameFacts {
            manifest: policy.manifest(),
            invokes: policy.invokes().to_vec(),
            // No tincture this release ships asks its person for an
            // operation.
            requests: Vec::new(),
        }))
    }
}
