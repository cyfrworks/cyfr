// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person's Aqua says or places where others read. Each takes the
//! clearance its own transaction made of exactly what it writes.
//!
//! What was cleared to be read by everyone seated in a thread is of that
//! thread from then on, and of nothing else: whoever reads it there has
//! read the thread. What its turn drew on stays with the turn, with its
//! person's own rows and with the card they allowed it on.

use aqua_core::{CardSpec, NewMessage};
use arca::{ScopedRead, SharedTx};
use prima::digest::Digest;
use prima::json::{self, Value};
use prima::{
    Class, Generation, MessageId, PersonId, Reason, Refusal, ScopeId, ScopeSet, SharedThreadId,
    ThreadRef, TurnId,
};
use sanctum::Cleared;

use crate::cards::Cards;
use crate::messages::{self, By};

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
    pub(crate) member: Option<String>,
    pub(crate) read: ScopeSet,
}

pub struct Aloud;

impl Aloud {
    /// Of exactly `line`, said in `thread`: what a clearance is asked for.
    pub fn said(thread: SharedThreadId, line: &NewMessage) -> Digest {
        Digest::of(format!("say\n{thread}\n{}", line.body).as_bytes())
    }

    /// Of exactly `card`, placed in `thread`.
    pub fn placed(thread: SharedThreadId, card: &CardSpec) -> Digest {
        let acts = Value::List(card.acts.iter().map(|it| it.as_str().into()).collect());
        let (acts, content) = (json::write(&acts), json::write(card.content.value()));
        Digest::of(format!("place\n{thread}\n{}\n{acts}\n{content}", card.kind).as_bytes())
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
            member: step.member.as_deref(),
            read: &of_thread(thread),
        };
        messages::add(tx, ThreadRef::Shared(thread), &by, &line)
    }

    /// Places `card` in the thread it was cleared for, and answers its
    /// place there.
    pub fn place<'x>(
        tx: &SharedTx<'_, 'x>,
        clear: Cleared<'x>,
        step: &OpenStep,
        card: &CardSpec,
    ) -> Result<u64, Refusal> {
        let thread = clear.thread();
        Self::holds(tx, &clear, step, Self::placed(thread, card))?;
        let by = (step.person, step.turn);
        Cards::place(tx, ThreadRef::Shared(thread), by, card, &of_thread(thread))
    }
}

/// What a write that was cleared for `thread` is kept as written from.
fn of_thread(thread: SharedThreadId) -> ScopeSet {
    ScopeSet::from_iter([ScopeId::Shared(thread)])
}
