// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person's Aqua says or puts where others read. Each takes the
//! clearance its own transaction made of exactly what it writes.
//!
//! What was cleared to be read by everyone seated in a thread is of that
//! thread from then on, and of nothing else: whoever reads it there has
//! read the thread. What its turn drew on stays with the turn, with its
//! person's own rows and with the card they allowed it on.

use aqua_core::{CardEdit, NewMessage};
use arca::{ScopedRead, SharedTx};
use prima::digest::Digest;
use prima::{
    Class, Generation, MessageId, PersonId, Reason, Refusal, ScopeId, ScopeSet, SharedThreadId,
    StandingId, ThreadRef, TurnId,
};
use sanctum::Cleared;

use crate::cards::{Cards, Put};
use crate::messages::{self, By};
use crate::tables::json as written;

const NOT_CLEARED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("clearance_of_other_words"),
    "This was not cleared to be said here.",
);

/// The step of a turn that speaks, and all its turn has drawn on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OpenStep {
    pub(crate) turn: TurnId,
    pub(crate) fence: Generation,
    pub(crate) seq: u64,
    pub(crate) person: PersonId,
    pub(crate) standing: Option<StandingId>,
    pub(crate) member: Option<String>,
    pub(crate) read: ScopeSet,
}

pub struct Aloud;

impl Aloud {
    /// Of exactly `line`, said in `thread`: what a clearance is asked for.
    pub fn said(thread: SharedThreadId, line: &NewMessage) -> Digest {
        Digest::of(format!("say\n{thread}\n{}", line.body).as_bytes())
    }

    /// Of exactly `cards`, put in `thread`.
    pub fn put(thread: SharedThreadId, cards: &[CardEdit]) -> Result<Digest, Refusal> {
        let cards = written(cards)?;
        Ok(Digest::of(format!("put\n{thread}\n{cards}").as_bytes()))
    }

    /// Fails unless `clear` is of `digest` and of the thread `tx` writes, by
    /// the seat of the person whose turn `step` is of.
    fn holds(
        tx: &SharedTx<'_, '_>,
        clear: &Cleared<'_>,
        step: &OpenStep,
        digest: Digest,
    ) -> Result<(), Refusal> {
        let here = tx.scope() == ScopeId::Shared(clear.thread());
        let cleared = here && clear.digest() == digest && tx.person() == step.person;
        if cleared { Ok(()) } else { Err(NOT_CLEARED) }
    }

    /// Says `line` in the thread it was cleared for. The clearance is this
    /// transaction's own, and of exactly these words.
    pub fn say<'x>(
        tx: &SharedTx<'_, 'x>,
        clear: Cleared<'x>,
        step: &OpenStep,
        line: NewMessage,
    ) -> Result<MessageId, Refusal> {
        let thread = clear.thread();
        Self::holds(tx, &clear, step, Self::said(thread, &line))?;
        let by = By::Aqua {
            person: step.person,
            turn: step.turn,
            standing: step.standing,
            member: step.member.as_deref(),
            read: &of_thread(thread),
            key: None,
        };
        messages::add(tx, ThreadRef::Shared(thread), &by, &line)
    }

    /// Puts `cards` in the thread they were cleared for, or changes them
    /// there.
    pub(crate) fn puts<'x>(
        tx: &SharedTx<'_, 'x>,
        clear: Cleared<'x>,
        step: &OpenStep,
        cards: &[CardEdit],
    ) -> Result<Put, Refusal> {
        let thread = clear.thread();
        Self::holds(tx, &clear, step, Self::put(thread, cards)?)?;
        let by = (step.person, step.turn, step.standing);
        Cards::put(tx, ThreadRef::Shared(thread), by, cards, &of_thread(thread))
    }
}

/// What a write that was cleared for `thread` is kept as written from.
fn of_thread(thread: SharedThreadId) -> ScopeSet {
    ScopeSet::from_iter([ScopeId::Shared(thread)])
}

#[cfg(test)]
mod tests {
    use aqua_core::{CardLink, CardOf, Inside};
    use prima::ThreadCardId;

    use super::*;

    /// An edit that says nothing of `card` but what it is inside.
    fn moves(card: ThreadCardId, inside: Inside) -> CardEdit {
        CardEdit {
            of: CardOf::Known { card, base: 1 },
            kind: None,
            title: None,
            text: None,
            mark: None,
            asks: None,
            choices: None,
            inside,
            after: None,
            params: None,
        }
    }

    /// What a person allows to be put where others read is that very edit:
    /// a card that leaves its group is no card that stays there.
    #[test]
    fn a_card_that_is_taken_out_is_cleared_as_another_edit_than_one_that_stays() {
        let card = ThreadCardId::mint(1, [1; 10]);
        let of = |inside| moves(card, inside);
        let thread = SharedThreadId::mint(1, [2; 10]);
        let link = CardLink::Card(ThreadCardId::mint(1, [3; 10]));
        let all = [Inside::Keep, Inside::Clear, Inside::Set(link)];
        let [keeps, clears, sets] = all.map(|it| Aloud::put(thread, &[of(it)]).unwrap());
        assert!(keeps != clears && clears != sets && keeps != sets);
    }

    /// Taking a card out of the one it was inside is no less said than
    /// putting it in another, wherever a turn is written down.
    #[test]
    fn what_a_card_is_inside_is_kept_cleared_or_set_and_reads_as_it_was_written() {
        let card = ThreadCardId::mint(1, [1; 10]);
        let of = |inside| moves(card, inside);
        let all = [
            Inside::Keep,
            Inside::Clear,
            Inside::Set(CardLink::Card(card)),
            Inside::Set(CardLink::New("move".to_owned())),
        ];
        let mut met = std::collections::BTreeSet::new();
        for inside in all {
            let edit = of(inside);
            let written = serde_json::to_string(&edit).unwrap();
            assert_eq!(serde_json::from_str::<CardEdit>(&written).unwrap(), edit);
            assert!(met.insert(written), "{:?}", edit.inside);
        }
    }
}
