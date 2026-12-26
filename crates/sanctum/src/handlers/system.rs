// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The operations and the stream of cards.

use std::collections::VecDeque;
use std::sync::Arc;

use arca::Lane;
use prima::task::BoxFuture;
use prima::{AthanorId, Class, Reason, Refusal, Seq};
use tokio::sync::watch;
use tokio::time::{Duration, timeout};

use crate::deck::{self, Surface};
use crate::ops::system::Card;
use crate::ops::{
    SystemAnswers, SystemAnswersAnswer, SystemBroaden, SystemBroadenAnswer, SystemCards,
    SystemForget, SystemForgetAnswer, SystemHandlers, SystemSettle, SystemSettleAnswer,
};
use crate::rows::{CardEvent, CardState};
use crate::source::Items;
use crate::{Admitted, Core, Event, Grant, Repeat, Sanctum, Source, ops};

/// Those of them this home does not answer.
pub(super) const AWAITED: &[&str] = &[];

/// The cards of one person, as one surface reads them: those that wait,
/// and every change to any after, each in its order.
struct Deck {
    core: Arc<Core>,
    grant: Arc<Grant<SystemCards>>,
    /// The place of the last change that was listed. None before the first
    /// listing for one who asked from no place.
    after: Option<u64>,
    /// The changes that were listed and are still to be shown. Each is
    /// shown as its card is when it is handed over, and not as it was when
    /// it was listed.
    listed: VecDeque<CardEvent>,
    changed: watch::Receiver<u64>,
    /// When the next card that waits will have waited its time out.
    next_expiry: Option<u64>,
}

/// What one look at the cards found.
enum Look {
    /// A card has waited past its time, and the rows do not say so yet.
    Late(AthanorId),
    Listed {
        changes: Vec<CardEvent>,
        through: u64,
        next_expiry: Option<u64>,
    },
    /// One change, as its card is now. None for a card that is gone.
    Shown(Option<Box<Event<Card>>>),
}

/// The most changes one listing takes: as far back as the stream is read.
const PAGE: usize = 500;

impl Deck {
    /// One look, on one snapshot, if the right to read still stands: at
    /// `change` as its card is now, or at what changed since the last
    /// listing. Nothing is listed or shown while a card that waits has
    /// waited past its time.
    async fn look(&self, change: Option<CardEvent>) -> Result<Look, Refusal> {
        let (core, grant, after) = (self.core.clone(), self.grant.clone(), self.after);
        let read = self.core.store.read(move |tx| {
            let scope = arca::ScopedRead::scope(&grant.read(tx)?);
            let prima::ScopeId::Athanor(athanor) = scope else {
                return Err(NO_ATHANOR);
            };
            let (rows, now) = (core.rows(tx), tx.now().0);
            let (late, next_expiry) = deck::times(&rows, athanor, now)?;
            if late {
                return Ok(Look::Late(athanor));
            }
            if let Some(change) = change {
                let surface = Surface::of(&rows, grant.via())?;
                let Some(card) = rows.card(change.card)? else {
                    return Ok(Look::Shown(None));
                };
                return Ok(Look::Shown(Some(Box::new(Event {
                    seq: Seq(change.seq),
                    data: deck::item(&core, &rows, now, &card, &change, surface)?,
                }))));
            }
            let last = rows.last_card_seq()?;
            let changes: Vec<_> = match after {
                None => {
                    let waiting = rows.cards_waiting(athanor)?;
                    waiting.iter().map(CardEvent::of).collect()
                }
                Some(after) => rows.card_events_after(athanor, after)?,
            };
            // A full page is read on from its end, and anything less from
            // the last change there is.
            let through = match (after, changes.last()) {
                (Some(_), Some(change)) if changes.len() >= PAGE => change.seq,
                _ => last,
            };
            Ok(Look::Listed {
                changes,
                through,
                next_expiry,
            })
        });
        read.await
    }

    /// The same look, once every card that has waited past its time has
    /// been ended: the rows say so, whoever asked is owed their reaction,
    /// and the end is a change of its own, listed in its place. None once
    /// the right to read is gone.
    async fn look_in_time(&self, change: Option<&CardEvent>) -> Option<Look> {
        loop {
            match self.look(change.cloned()).await.ok()? {
                Look::Late(athanor) => {
                    // A card that ends takes nothing on: it ends while the
                    // home's storage is depleted too, and what still waits
                    // is listed after it.
                    let core = self.core.clone();
                    let swept = self
                        .core
                        .store
                        .write(Lane::Control, move |tx| deck::sweep(&core, tx, athanor));
                    swept.await.ok()?;
                }
                found => return Some(found),
            }
        }
    }

    /// Waits until a card changes, or until the next one that waits has
    /// waited its time out. None once nothing will change any more.
    async fn wait(&mut self) -> Option<()> {
        let Some(at) = self.next_expiry else {
            return self.changed.changed().await.ok();
        };
        let left = at.saturating_sub(self.core.store.now().0);
        match timeout(Duration::from_millis(left), self.changed.changed()).await {
            Ok(changed) => changed.ok(),
            Err(_) => Some(()),
        }
    }
}

const NO_ATHANOR: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("cards_without_athanor"),
    "Something went wrong.",
);

impl Items<Event<Card>> for Deck {
    fn next(&mut self) -> BoxFuture<'_, Option<Event<Card>>> {
        Box::pin(async move {
            loop {
                // What was listed is shown one change at a time, each as its
                // card is at that moment: a card that was answered or ran
                // out of time since it was listed is shown as it was then,
                // with nothing left to answer.
                if let Some(change) = self.listed.front() {
                    let Look::Shown(shown) = self.look_in_time(Some(change)).await? else {
                        return None;
                    };
                    self.listed.pop_front();
                    match shown {
                        Some(event) => return Some(*event),
                        None => continue,
                    }
                }
                // Marked as seen before the rows are read: a change that
                // commits meanwhile is listed on the next turn.
                self.changed.borrow_and_update();
                let Look::Listed {
                    changes,
                    through,
                    next_expiry,
                } = self.look_in_time(None).await?
                else {
                    return None;
                };
                self.listed.extend(changes);
                self.after = Some(through);
                self.next_expiry = next_expiry;
                if self.listed.is_empty() {
                    self.wait().await?;
                }
            }
        })
    }
}

impl SystemHandlers for Sanctum {
    fn answers(
        &self,
        call: Admitted<SystemAnswers>,
    ) -> BoxFuture<'_, Result<SystemAnswersAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            let athanor = call.enter(tx)?.athanor();
            let after = call.args().after.as_deref().unwrap_or_default();
            let (answers, more) = deck::answers(&core.rows(tx), athanor, after, tx.now().0)?;
            Ok(SystemAnswersAnswer::Answers { answers, more })
        }))
    }

    fn broaden(
        &self,
        call: Admitted<SystemBroaden>,
    ) -> BoxFuture<'_, Result<SystemBroadenAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.write(Lane::Normal, move |tx| {
            let athanor = call.enter(tx)?.athanor();
            let answer = call.args().answer.clone();
            deck::broaden(&core.rows_mut(tx), athanor, &answer, tx.now().0)?;
            // Everything that could refuse the change has. The signature is
            // used up in the commit that makes it.
            drop(call.consume_confirmation(tx)?);
            Ok(SystemBroadenAnswer::Broadened { answer })
        }))
    }

    fn broaden_repeat(
        &self,
        call: Repeat<SystemBroaden>,
    ) -> BoxFuture<'_, Result<SystemBroadenAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            let scope = call.read(tx).map(|rows| arca::ScopedRead::scope(&rows))?;
            let answer = call.args().answer.clone();
            match scope {
                prima::ScopeId::Athanor(athanor)
                    if deck::is_broad(&core.rows(tx), athanor, &answer)? =>
                {
                    Ok(SystemBroadenAnswer::Broadened { answer })
                }
                _ => Err(Repeat::<SystemBroaden>::unanswerable()),
            }
        }))
    }

    fn forget(
        &self,
        call: Admitted<SystemForget>,
    ) -> BoxFuture<'_, Result<SystemForgetAnswer, Refusal>> {
        let core = self.core.clone();
        // It takes away what was allowed: a home whose storage is depleted
        // still takes it.
        Box::pin(self.core.store.write(Lane::Control, move |tx| {
            let athanor = call.enter(tx)?.athanor();
            let answer = call.args().answer.clone();
            deck::forget(&core.rows_mut(tx), athanor, &answer, tx.now().0)?;
            Ok(SystemForgetAnswer::Forgotten { answer })
        }))
    }

    fn settle(
        &self,
        call: Admitted<SystemSettle>,
    ) -> BoxFuture<'_, Result<SystemSettleAnswer, Refusal>> {
        Box::pin(async move { self.cards().settle(call).await })
    }

    fn settle_repeat(
        &self,
        call: Repeat<SystemSettle>,
    ) -> BoxFuture<'_, Result<SystemSettleAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            let scope = call.read(tx).map(|rows| arca::ScopedRead::scope(&rows))?;
            let args = call.args();
            let row = core.rows(tx).card(args.card)?.filter(|row| {
                prima::ScopeId::Athanor(row.athanor) == scope
                    && matches!(row.state, CardState::Settled | CardState::Spent)
                    && row.verdict == Some(args.verdict)
            });
            match row {
                Some(_) => Ok(SystemSettleAnswer::Settled {
                    card: args.card,
                    revision: args.revision + 1,
                    verdict: args.verdict,
                }),
                None => Err(Repeat::<SystemSettle>::unanswerable()),
            }
        }))
    }

    fn cards(
        &self,
        grant: Grant<SystemCards>,
        after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<ops::system::Card>>, Refusal>> {
        let deck = Deck {
            core: self.core.clone(),
            grant: Arc::new(grant),
            after: after.map(|after| after.0),
            listed: VecDeque::new(),
            changed: self.core.store.signal(deck::CARDS),
            next_expiry: None,
        };
        Box::pin(async move { Ok(Source::new(deck)) })
    }
}
