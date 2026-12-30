// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Memory does about what happened elsewhere: it writes down what was
//! said and done, and deletes what an erased scope left. A reaction and its
//! place are one commit, and a record gives no right: what a reaction
//! enters, it enters by what Sanctum says of the record's scope now.

use std::sync::Arc;

use arca::{
    AthanorGrant, AthanorTx, Consumer, ConsumerSpec, Delivered, Head, Purged, Reaction, RecordKind,
    WriteTx,
};
use opus::{Opus, RUN_ENDS, RunEnded, RunView};
use prima::{MessageId, Refusal, RunId};
use sanctum::{ATHANOR_PURGING, Entered, SHARED_THREAD_PURGING, Sanctum, TURN_ENDED, TurnEnded};
use serde::Deserialize;

use crate::learned::Learned;
use crate::tables::{AquaMemoryTables, CURSORS, GIVEN_UP};
use crate::{CaptureScope, CaptureSource};

/// Owed when a message is committed, in the scope it was said in. Aqua names
/// it, and nothing here names Aqua.
pub const MESSAGE_POSTED: RecordKind = RecordKind::new("aqua.message.posted");

/// What of a `MESSAGE_POSTED` record is read here.
#[derive(Deserialize)]
struct MessagePosted {
    message: MessageId,
}

/// Rises with each record that Memory is past: what it wrote down of it is
/// there to publish.
pub(crate) const CAPTURED: Head = Head::new("aqua.memory.captured");

/// Every record something is learned from.
pub(crate) const LEARNED_FROM: &[RecordKind] = &[MESSAGE_POSTED, TURN_ENDED, RUN_ENDS];

/// Reads a run in the transaction that remembers it.
pub(crate) trait Ran: Send + Sync {
    fn run(&self, rows: &AthanorTx<'_, '_>, id: RunId) -> Result<Option<RunView>, Refusal>;
}

impl Ran for Opus {
    fn run(&self, rows: &AthanorTx<'_, '_>, id: RunId) -> Result<Option<RunView>, Refusal> {
        self.runs().get(rows, id)
    }
}

/// `aqua.memory`: writes down what was said, what a turn did and what a run
/// came to, as it was committed. Nothing is made of it here, and what is
/// gone by now, or is nobody's any more, is passed.
pub(crate) struct Capture {
    pub(crate) sanctum: Arc<Sanctum>,
    pub(crate) runs: Arc<dyn Ran>,
    pub(crate) source: Arc<dyn CaptureSource>,
}

impl Capture {
    /// What there is to learn of `record` in its person's own athanor.
    fn own<'x>(
        &self,
        tx: &WriteTx<'x>,
        grant: &AthanorGrant<'x>,
        record: &Delivered<'x>,
    ) -> Result<Option<Learned>, Refusal> {
        if record.is(TURN_ENDED) {
            let TurnEnded { turn } = record.read()?;
            let turn = self.source.turn(tx, grant, turn)?;
            return Ok(turn.map(|turn| Learned::of_turn(turn, record.source_revision())));
        }
        if record.is(RUN_ENDS) {
            let RunEnded { run } = record.read()?;
            let run = self.runs.run(&tx.athanor(grant), run)?;
            return Ok(run.and_then(Learned::of_run));
        }
        self.said(tx, CaptureScope::Athanor(grant), record)
    }

    fn said<'x>(
        &self,
        tx: &WriteTx<'x>,
        scope: CaptureScope<'_, 'x>,
        record: &Delivered<'x>,
    ) -> Result<Option<Learned>, Refusal> {
        if !record.is(MESSAGE_POSTED) {
            return Ok(None);
        }
        let MessagePosted { message } = record.read()?;
        Ok(self.source.message(tx, scope, message)?.map(Learned::from))
    }
}

impl Consumer for Capture {
    type Domain = AquaMemoryTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "aqua.memory",
        subscribes: LEARNED_FROM,
        cursors: CURSORS,
        parked: GIVEN_UP,
        undone: "Something that was said or done is not remembered.",
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        tx.home::<AquaMemoryTables>().signal(CAPTURED);
        match self.sanctum.reactions().enter(tx, record)? {
            Entered::Athanor(grant) => {
                if let Some(learned) = self.own(tx, &grant, record)? {
                    learned.keep(&tx.athanor(&grant), record.at())?;
                }
            }
            Entered::Seats(seats) => {
                // It is the thread's, whoever's seat it is read from.
                if let Some(seat) = seats.first()
                    && let Some(learned) = self.said(tx, CaptureScope::Shared(seat), record)?
                {
                    learned.keep(&tx.shared(seat), record.at())?;
                }
            }
            Entered::Nothing => {}
        }
        Ok(Reaction::Done)
    }
}

/// How many rows go in one commit: nobody else writes while they do.
const BATCH: u32 = 500;

/// `aqua.memory.purge`: deletes what is remembered in an athanor or in a
/// shared thread that is being erased, with its index and what it means. The
/// capability it is handed deletes and does nothing else, so nothing of what
/// it deletes is read, and nobody need sit there any more.
pub(crate) struct Purge(pub(crate) Arc<Sanctum>);

impl Consumer for Purge {
    type Domain = AquaMemoryTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "aqua.memory.purge",
        subscribes: &[ATHANOR_PURGING, SHARED_THREAD_PURGING],
        cursors: CURSORS,
        parked: GIVEN_UP,
        undone: "What is remembered of something that is being erased is still stored.",
    };
    /// It deletes what is being erased, which gives back what the disk has too
    /// little of.
    const REDUCES_AUTHORITY: bool = true;

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let gone = self.0.reactions().purge(tx, record)?;
        Ok(match tx.purge(&gone).rows::<AquaMemoryTables>(BATCH)? {
            Purged::More => Reaction::More,
            Purged::Done => Reaction::Done,
        })
    }
}
