// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Opus does about an entry that is gone or switched off: what started
//! it by itself is paused.

use arca::{Consumer, ConsumerSpec, Delivered, Reaction, ScopedRead, Value, WriteTx};
use compendium::{ENTRY_DEACTIVATED, ENTRY_REMOVED, EntryDeactivated, EntryRemoved};
use prima::Refusal;
use sanctum::Entered;

use crate::Opus;
use crate::tables::{CURSORS, GIVEN_UP, OpusTables, STARTS_ENTRY};
use crate::triggers::{self, Named};

/// Suspends the standing of every schedule, webhook and feed that starts an
/// entry its person removed or switched off, whichever version of it they
/// start. Their person gives each back, once there is something for it to
/// start.
pub(crate) struct Removals(pub(crate) Opus);

impl Consumer for Removals {
    type Domain = OpusTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "opus.entry",
        subscribes: &[ENTRY_DEACTIVATED, ENTRY_REMOVED],
        cursors: CURSORS,
        parked: GIVEN_UP,
        undone: "What starts an entry that was switched off or removed was not paused.",
    };
    const REDUCES_AUTHORITY: bool = true;

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let Self(opus) = self;
        let entry = if record.is(ENTRY_DEACTIVATED) {
            let EntryDeactivated { entry, .. } = record.read()?;
            entry
        } else {
            let EntryRemoved { entry, .. } = record.read()?;
            entry
        };
        let Entered::Athanor(grant) = opus.sanctum.reactions().enter(tx, record)? else {
            return Ok(Reaction::Done);
        };
        let (rows, entry) = (tx.athanor(&grant), entry.unversioned());
        // One that was removed or switched off, and runs again by now, starts
        // as it did.
        if opus.compendium.entries().is_used(&rows, &entry)? {
            return Ok(Reaction::Done);
        }
        let entry = entry.to_string();
        let starting: Vec<Named> = rows.many(STARTS_ENTRY, [("entry", Value::Text(&entry))])?;
        for Named(id) in starting {
            triggers::pause(opus, tx, &grant, id)?;
        }
        Ok(Reaction::Done)
    }
}
