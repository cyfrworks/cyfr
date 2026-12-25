// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Compendium answers for the crates below it. Each reads through the
//! transaction it is given, in the rows of the opening it was made for.

use arca::{AthanorRead, ScopedRead};
use prima::digest::Digest;
use prima::{EntryRef, Refusal};
use sanctum::{EntryFacts, FrameFacts};

use crate::rows::Rows;

/// What the Gate asks of an entry, answered from the rows of one opening:
/// the one it was made with, and never another's.
#[derive(Clone)]
pub struct Facts {
    rows: Rows,
}

impl Facts {
    /// The facts of the opening whose rows are `rows`.
    pub fn new(rows: &Rows) -> Self {
        Self { rows: rows.clone() }
    }
}

impl EntryFacts for Facts {
    fn manifest(
        &self,
        rows: &AthanorRead<'_, '_>,
        entry: &EntryRef,
    ) -> Result<Option<Digest>, Refusal> {
        let version = self.rows.0.find(rows.scope(), entry);
        Ok(version.map(|version| version.manifest.digest))
    }

    fn frame(
        &self,
        rows: &AthanorRead<'_, '_>,
        entry: &EntryRef,
    ) -> Result<Option<FrameFacts>, Refusal> {
        let version = self.rows.0.find(rows.scope(), entry);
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
