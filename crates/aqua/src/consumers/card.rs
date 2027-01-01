// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `aqua.card`: tells the turn that waits at a card how its person settled
//! it, or that they did not, and carries on one that ended there with nobody to
//! ask.

use aqua_core::Settlement;
use arca::{Consumer, ConsumerSpec, Delivered, Reaction, WriteTx};
use prima::Refusal;
use sanctum::{CARD_SETTLED, CardAnswer, CardSettled, Entered};

use crate::engine::Engine;
use crate::tables::{AquaTables, CURSORS, GIVEN_UP};

pub(crate) struct Settled(pub(crate) Engine);

/// How a card was settled, as the turn that waits at it is told.
pub(crate) fn outcome(settled: &CardSettled) -> Settlement {
    match settled.answer() {
        CardAnswer::AsksAgain if settled.allowed => Settlement::Allowed,
        CardAnswer::AsksAgain => Settlement::Gone,
        CardAnswer::No => Settlement::Denied,
        CardAnswer::Nobody => Settlement::Unanswered,
    }
}

impl Consumer for Settled {
    type Domain = AquaTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "aqua.card",
        subscribes: &[CARD_SETTLED],
        cursors: CURSORS,
        parked: GIVEN_UP,
        undone: "A turn was not told how the card it waited at was answered.",
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let Self(engine) = self;
        let settled: CardSettled = record.read()?;
        if let Entered::Athanor(grant) = engine.sanctum.reactions().enter(tx, record)? {
            let rows = tx.athanor(&grant);
            // Their yes is as old as the place of the record that says it,
            // however late this hears of it.
            let said_yes = settled.allowed.then(|| record.seq());
            let turns = engine.turns(tx, &rows);
            let next = turns.card_settled(settled.card, outcome(&settled), said_yes)?;
            engine.starts_after(tx, next.into_iter().collect());
        }
        Ok(Reaction::Done)
    }
}
