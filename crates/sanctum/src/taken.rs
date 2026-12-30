// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is written down of a call that only takes authority away: in the very
//! transaction that takes it, and only where that takes anything.
//!
//! So nothing is waited for before such a call is done, and nothing is taken
//! without its own decision, under its own name, with its key and how it
//! ended. There are no more of those than there was to take: a turn's, which
//! may have to ask its person first, changes something by asking as well, and
//! once for each card. One that finds nothing to take is written down as what
//! is refused is, once its owner has answered (`tally`).

use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError};

use arca::{WallTime, WriteTx};
use prima::op::CameTo;
use prima::{AthanorId, CardId, Refusal};

use crate::Core;
use crate::gate::{Footing, Reach, RecordId, STILL_AT_WORK};
use crate::live::{Holder, holder, written};
use crate::rows::{DecisionRow, Kept};
use crate::tables::{Rows, RowsMut};
use crate::tally::Unsaid;

/// What the last step of a transaction that takes away is asked for under:
/// one call enters it, however often.
const LAST: &str = "sanctum.taken";

/// What one transaction of a call says of that, beside what it takes.
#[derive(Default)]
struct Says {
    /// The card its person is asked on first, where that is all it changes.
    asks: Option<CardId>,
    /// Why the call is refused, as its decision has it.
    refusal: Option<String>,
}

/// An admitted call that only takes away, until something is taken by it.
/// Whoever answers it has this, and so has each transaction of it that waits.
pub(crate) struct Taking {
    /// As the call was let in.
    row: DecisionRow,
    /// Whether its key is one call's.
    once: bool,
    reach: Reach,
    athanor: AthanorId,
    footing: Arc<Footing>,
    pub(crate) unsaid: Unsaid,
    /// What it came to as it changes something (`Operation::IF_CHANGED`).
    if_changed: Option<CameTo>,
    /// What the transaction that is being made says of it.
    says: Mutex<Says>,
    /// Its decision, once a transaction that took something has committed.
    written: OnceLock<RecordId>,
}

impl Taking {
    pub(crate) fn new(
        row: DecisionRow,
        once: bool,
        (reach, athanor): (Reach, AthanorId),
        footing: Arc<Footing>,
        (unsaid, if_changed): (Unsaid, Option<CameTo>),
    ) -> Self {
        Self {
            row,
            once,
            reach,
            athanor,
            footing,
            unsaid,
            if_changed,
            says: Mutex::default(),
            written: OnceLock::new(),
        }
    }

    fn says(&self) -> MutexGuard<'_, Says> {
        self.says.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Its person is asked first, on `card`, by the transaction that is being
    /// made.
    pub(crate) fn asks(&self, card: CardId) {
        self.says().asks = Some(card);
    }

    /// It is refused, though the transaction that is being made is kept.
    pub(crate) fn is_refused(&self, why: &Refusal) {
        self.says().refusal = written(why);
    }

    pub(crate) fn written(&self) -> Option<RecordId> {
        self.written.get().copied()
    }

    /// Its decision as `now` takes something: it has ended well, unless the
    /// transaction that says so says that it was refused. Whoever makes it
    /// again under its key is answered from what the rows say then. One that
    /// asked in a part of it that was undone left no card, and asked nobody.
    fn taken(&self, rows: &Rows<'_, '_>, now: WallTime) -> Kept<DecisionRow> {
        let read = self.footing.read(self.reach, self.athanor);
        let Says { asks, refusal } = std::mem::take(&mut *self.says());
        let card = asks.map(|card| rows.card(card)).transpose()?.flatten();
        let is_answered = refusal.is_none();
        let read = (self.once && is_answered).then(|| serde_json::to_string(&read).ok());
        Ok(DecisionRow {
            keyed: self.once,
            at: now.0,
            ended_at: Some(now.0),
            read_scopes: read.flatten(),
            came_to: match card {
                Some(_) => Some(CameTo::Asked),
                None => self.if_changed.filter(|_| is_answered),
            },
            refusal,
            ..self.row.clone()
        })
    }
}

/// Has `tx`, which a call that only takes away has entered, be counted among
/// those that do and have the call's decision in it, if it changes anything.
/// `taking` is none for a call whose decision is kept otherwise.
///
/// A call that comes under a key while another under it is being done finds
/// what that took here, and is asked to come again: it is answered then.
pub(crate) fn enters(
    core: &Core,
    tx: &WriteTx<'_>,
    taking: Option<&Arc<Taking>>,
) -> Result<(), Refusal> {
    let taking = taking.filter(|it| it.written().is_none()).cloned();
    let mut over = None;
    if let Some(taking) = taking.as_ref().filter(|it| it.once)
        && let Some(idem) = &taking.row.idem
    {
        let rows = core.rows(tx);
        match holder(core, &rows, taking.row.person, idem, tx.now().0)? {
            Holder::Nobody => {}
            Holder::Over(decision) => over = Some(decision),
            Holder::By(_) => return Err(STILL_AT_WORK),
        }
    }
    let (cap, its) = (core.cap.clone(), taking.clone());
    let is_first = tx.before_commit(LAST, move |tx| {
        if !tx.has_changed() {
            return Ok(());
        }
        let rows = RowsMut::of(tx.security(&cap));
        rows.reduces()?;
        let Some(taking) = taking else {
            return Ok(());
        };
        if let Some(decision) = over {
            rows.drop_decision(decision)?;
        }
        let mut row = taking.taken(&rows, tx.now())?;
        rows.add_decision(&mut row)?;
        let record = RecordId(row.id);
        tx.after_commit(move || {
            let _ = taking.written.set(record);
            taking.unsaid.said();
        });
        Ok(())
    });
    // What another transaction said of it, which was not kept, is not so.
    if let Some(taking) = its.filter(|_| is_first) {
        *taking.says() = Says::default();
    }
    Ok(())
}
