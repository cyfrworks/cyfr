// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Opus does about an entry that is gone: what started it by itself is
//! paused.

use arca::{Consumer, ConsumerSpec, Delivered, Reaction, ScopedRead, Value, WriteTx};
use compendium::{ENTRY_REMOVED, EntryRemoved};
use prima::{Class, Refusal};
use sanctum::Entered;

use crate::Opus;
use crate::tables::{CURSORS, GIVEN_UP, OpusTables, STARTS_ENTRY};
use crate::triggers::{self, Named};

/// Suspends the standing of every schedule, webhook and feed that starts an
/// entry its person removed, whichever version of it they start. Their
/// person gives each back, once there is something for it to start.
pub(crate) struct Removals(pub(crate) Opus);

impl Consumer for Removals {
    type Domain = OpusTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "opus.entry",
        subscribes: &[ENTRY_REMOVED],
        cursors: CURSORS,
        parked: GIVEN_UP,
    };
    const REDUCES_AUTHORITY: bool = true;

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let Self(opus) = self;
        let EntryRemoved { entry, .. } = record.read()?;
        let Entered::Athanor(grant) = opus.sanctum.reactions().enter(tx, record)? else {
            return Ok(Reaction::Done);
        };
        let (rows, entry) = (tx.athanor(&grant), entry.unversioned());
        // One that was removed and is there again starts as it did.
        match opus.compendium.entries().version(&rows, &entry) {
            Ok(_) => return Ok(Reaction::Done),
            Err(why) if why.class == Class::NotFound => {}
            Err(why) => return Err(why),
        }
        let entry = entry.to_string();
        let starting: Vec<Named> = rows.many(STARTS_ENTRY, [("entry", Value::Text(&entry))])?;
        for Named(id) in starting {
            triggers::pause(opus, tx, &grant, id)?;
        }
        Ok(Reaction::Done)
    }
}
