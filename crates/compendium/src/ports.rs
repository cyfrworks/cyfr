// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Compendium answers for the crates below it. Each holds nothing, and
//! reads through the transaction it is given.

use arca::{AthanorRead, SharedTx};
use prima::digest::Digest;
use prima::{EntryRef, Refusal};
use sanctum::{EntryFacts, Execution, ExecutionFences, FrameFacts};

use crate::manifest::Manifest;
use crate::rows;
use crate::tincture::rules::FramePolicy;
use crate::{builds, frames};

/// What the Gate asks of an entry.
pub struct Facts;

/// What the Gate is told a frame of the version `manifest` is of may ask
/// for, or none for a reagent.
pub(crate) fn frame_facts(manifest: &Manifest) -> Option<FrameFacts> {
    let policy = FramePolicy::of(manifest)?;
    Some(FrameFacts {
        manifest: policy.manifest(),
        invokes: policy.invokes().to_vec(),
        requests: policy.requests().to_vec(),
    })
}

impl EntryFacts for Facts {
    fn manifest(
        &self,
        rows: &AthanorRead<'_, '_>,
        entry: &EntryRef,
    ) -> Result<Option<Digest>, Refusal> {
        let held = rows::find(rows, entry)?;
        Ok(held.map(|held| held.manifest.digest))
    }

    fn frame(
        &self,
        rows: &AthanorRead<'_, '_>,
        entry: &EntryRef,
    ) -> Result<Option<FrameFacts>, Refusal> {
        Ok(rows::find(rows, entry)?
            .as_ref()
            .and_then(|held| frame_facts(&held.manifest)))
    }

    fn page(&self, rows: &SharedTx<'_, '_>) -> Result<Option<FrameFacts>, Refusal> {
        let page = frames::page(rows)?;
        Ok(page.and_then(|(_, page)| frame_facts(&page.manifest)))
    }
}

/// Which build orders are open. A build goes on after whoever ordered it has
/// gone, as an attempt of theirs: its order's id is the attempt's run, and
/// the opening that runs it its fence.
pub struct Fences;

impl ExecutionFences for Fences {
    fn holds(&self, rows: &AthanorRead<'_, '_>, execution: Execution) -> Result<bool, Refusal> {
        match execution {
            Execution::Run { run, attempt } => builds::is_open(rows, run, attempt),
            Execution::Turn { .. } => Ok(false),
        }
    }
}
