// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Compendium answers for the crates below it. Each holds nothing, and
//! reads through the transaction it is given.

use arca::{AthanorGrant, AthanorRead, ReadTx};
use prima::digest::Digest;
use prima::{EntryRef, Refusal, Seq};
use sanctum::cards::Code;
use sanctum::{EntryFacts, Execution, ExecutionFences};

use crate::scroll::{self, ActiveScroll};
use crate::{builds, rows};

/// What the Gate asks of an entry.
pub struct Facts;

impl EntryFacts for Facts {
    fn in_use(
        &self,
        rows: &AthanorRead<'_, '_>,
        entry: &EntryRef,
    ) -> Result<Option<Code>, Refusal> {
        match rows::find(rows, &entry.unversioned()) {
            Ok(held) => Ok(held.map(|held| held.code())),
            // No code of it runs, and its person can still be rid of it.
            Err(why) if why == rows::UNUSABLE => Ok(None),
            Err(why) => Err(why),
        }
    }

    fn makers(
        &self,
        rows: &AthanorRead<'_, '_>,
        entry: &EntryRef,
    ) -> Result<Vec<(Digest, String)>, Refusal> {
        let mut makers = Vec::new();
        for it in rows::versions(rows, entry)? {
            let of = it.stands.is_chosen.then_some((it.stands.tool, it.maker));
            makers.extend(of.filter(|of| !makers.contains(of)));
        }
        Ok(makers)
    }
}

/// The scrolls a person uses, for whoever hands them to a program.
pub struct Scrolls;

impl Scrolls {
    /// Reads in the transaction its caller holds. The grant is that
    /// transaction's own: a person's id opens nothing. No file is read, and
    /// each says enough of itself to tell whether a program has it already.
    pub fn active<'x>(
        &self,
        tx: &ReadTx<'x>,
        grant: &AthanorGrant<'x>,
    ) -> Result<Vec<ActiveScroll>, Refusal> {
        scroll::active(&tx.athanor(grant))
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

    fn asked_by(
        &self,
        rows: &AthanorRead<'_, '_>,
        execution: Execution,
    ) -> Result<Option<Seq>, Refusal> {
        match execution {
            Execution::Run { run, attempt } if builds::is_open(rows, run, attempt)? => {
                builds::asked_by(rows, run)
            }
            _ => Ok(None),
        }
    }
}
