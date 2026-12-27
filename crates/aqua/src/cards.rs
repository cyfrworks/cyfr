// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Thread cards: what a person's Aqua places in a thread for its readers to
//! look at and press. One carries no authority, and asks nobody anything a
//! card of the home's asks: those are Sanctum's alone.

use aqua_core::CardSpec;
use arca::{ScopedRead, ScopedTx, Value};
use prima::json;
use prima::{Class, PersonId, Reason, Refusal, ScopeSet, Seq, ThreadRef, TurnId};

use crate::tables::{
    ACT_CARD, ADD_CARD, CARD, CARD_CHANGED, CARDS_AFTER, CardRow, EVENTS, integer, json as written,
};
use crate::threads;

const NO_CARD: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("thread_card_not_found"),
    "There is no such card.",
);
const NO_ACT: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("thread_card_act_unknown"),
    "This card does not let you do that.",
);

/// What using a card came to.
pub enum Used {
    /// It is at this revision now.
    Acted(u64),
    /// It is at another revision than was seen, and nothing was done.
    Changed(u64),
}

pub struct Cards;

impl Cards {
    /// Places a card in `thread`, for the turn `turn` of `person`, and
    /// answers the place that names it from then on.
    pub(crate) fn place(
        rows: &impl ScopedTx,
        thread: ThreadRef,
        (person, turn): (PersonId, TurnId),
        spec: &CardSpec,
        read: &ScopeSet,
    ) -> Result<u64, Refusal> {
        let place = threads::next(rows, thread)?.0;
        let (thread, person, turn) = (thread.to_string(), person.to_string(), turn.to_string());
        let (acts, sources) = (written(&spec.acts)?, written(read)?);
        let content = json::write(spec.content.value());
        let row = [
            ("thread_id", Value::Text(&thread)),
            ("card", integer(place)),
            ("seq", integer(place)),
            ("person_id", Value::Text(&person)),
            ("turn_id", Value::Text(&turn)),
            ("kind", Value::Text(&spec.kind)),
            ("acts", Value::Text(&acts)),
            ("content", Value::Text(&content)),
            ("acted", Value::Null),
            ("acted_by", Value::Null),
            ("revision", integer(1)),
            ("source_scopes", Value::Text(&sources)),
            ("at", integer(rows.now().0)),
        ];
        rows.run(ADD_CARD, row)?;
        rows.signal(CARD_CHANGED);
        rows.signal(EVENTS);
        Ok(place)
    }

    pub(crate) fn get(
        rows: &impl ScopedRead,
        thread: ThreadRef,
        card: u64,
    ) -> Result<CardRow, Refusal> {
        let thread = thread.to_string();
        let of = [("thread", Value::Text(&thread)), ("card", integer(card))];
        rows.one(CARD, of)?.ok_or(NO_CARD)
    }

    /// Does `act` with the card as `seen`, for whoever reads the thread. It
    /// is one of the acts the card declares, and gives nobody a right.
    pub fn act(
        rows: &impl ScopedTx,
        thread: ThreadRef,
        card: u64,
        (act, seen): (&str, u64),
        by: PersonId,
    ) -> Result<Used, Refusal> {
        let stands = Self::get(rows, thread, card)?;
        if stands.revision != seen {
            return Ok(Used::Changed(stands.revision));
        }
        if !stands.acts.iter().any(|it| it == act) {
            return Err(NO_ACT);
        }
        let (id, by) = (thread.to_string(), by.to_string());
        let revision = stands.revision + 1;
        let row = [
            ("thread", Value::Text(&id)),
            ("card", integer(card)),
            ("seq", integer(threads::next(rows, thread)?.0)),
            ("acted", Value::Text(act)),
            ("acted_by", Value::Text(&by)),
            ("revision", integer(revision)),
        ];
        rows.run(ACT_CARD, row)?;
        rows.signal(CARD_CHANGED);
        rows.signal(EVENTS);
        Ok(Used::Acted(revision))
    }

    /// The cards of `thread` that changed after `after`, in order.
    pub(crate) fn after(
        rows: &impl ScopedRead,
        thread: ThreadRef,
        after: Seq,
        limit: u64,
    ) -> Result<Vec<CardRow>, Refusal> {
        let thread = thread.to_string();
        let of = [
            ("thread", Value::Text(&thread)),
            ("after", integer(after.0)),
            ("limit", integer(limit)),
        ];
        Ok(rows.many(CARDS_AFTER, of)?)
    }
}
