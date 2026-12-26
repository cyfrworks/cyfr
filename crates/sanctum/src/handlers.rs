// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What answers for the operations and streams Sanctum owns.

use std::collections::VecDeque;
use std::sync::Arc;

use arca::Lane;
use prima::chat::Platform;
use prima::confirm::Unconfirmable;
use prima::task::BoxFuture;
use prima::teller::{Binding, CredentialKind, Sealed};
use prima::{AthanorId, Class, HomeId, OpDecl, Operation, Reason, Refusal, Seq, json};
use tokio::sync::watch;
use tokio::time::{Duration, timeout};

use crate::awaited::unanswered;
use crate::cards::{Also, Arguments};
use crate::channels;
use crate::deck::{self, Surface};
use crate::gate::Found;
use crate::ops::system::Card;
use crate::ops::{
    ChannelHandlers, ChannelPair, ChannelPairAnswer, SystemAnswers, SystemAnswersAnswer,
    SystemCards, SystemForget, SystemForgetAnswer, SystemHandlers, SystemSettle,
    SystemSettleAnswer, VaultAuthorize, VaultAuthorizeAnswer, VaultHandlers, VaultIntake,
    VaultIntakeAnswer, VaultList, VaultListAnswer, VaultPut, VaultPutAnswer, VaultPutArgs,
    VaultRevoke, VaultRevokeAnswer, VaultUpdate, VaultUpdateAnswer,
};
use crate::rows::{CardEvent, CardState, EntryRow};
use crate::source::Items;
use crate::{Admitted, Core, Event, Grant, Repeat, Sanctum, Source, ops};

const NOT_YOURS: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("entry_taken"),
    "There is another credential of that name or id.",
);
const NOT_NEXT: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("revision_not_next"),
    "This credential changed. Look at it again.",
);

const fn kind_of(kind: ops::vault::CredentialKind) -> CredentialKind {
    match kind {
        ops::vault::CredentialKind::ApiKey => CredentialKind::ApiKey,
        ops::vault::CredentialKind::Chat => CredentialKind::Chat,
        ops::vault::CredentialKind::Registry => CredentialKind::Registry,
    }
}

/// What a secret of these arguments is bound to. The binding is what the
/// call itself says: the teller opens the secret only if it was sealed for
/// exactly that, and its person signs for its digest.
fn binding(home: HomeId, athanor: AthanorId, args: &VaultPutArgs) -> Binding {
    Binding {
        home,
        athanor,
        entry: args.entry,
        revision: args.revision,
        kind: kind_of(args.kind),
        destination: args.destination.clone(),
        disclosable: args.disclosable,
        oauth: None,
    }
}

/// What a confirmation of `decl` shows beside the arguments it labels: for
/// a credential, the digest of what its secret is bound to, so that what
/// its person signs, what they saw and what is kept are one.
pub(crate) fn shown_too(
    core: &Core,
    found: &Found,
    decl: &OpDecl,
    asked: Arguments<'_>,
) -> Result<Vec<Also>, Refusal> {
    if decl.name != VaultPut::NAME {
        return Ok(Vec::new());
    }
    let unread = || crate::cards::unshowable(&Unconfirmable::PreviewMismatch);
    let written = json::write(&json::Value::Object(asked.0.clone()));
    let args: VaultPutArgs = serde_json::from_str(&written).map_err(|_| unread())?;
    let bound = binding(core.store.home(), found.athanor, &args);
    let digest = bound.digest().map_err(|_| unread())?;
    Ok(vec![Also {
        name: "binding",
        label: "Bound as",
        value: digest.to_string(),
    }])
}

impl VaultHandlers for Sanctum {
    fn authorize(
        &self,
        _call: Admitted<VaultAuthorize>,
    ) -> BoxFuture<'_, Result<VaultAuthorizeAnswer, Refusal>> {
        unanswered()
    }

    fn list(&self, _call: Admitted<VaultList>) -> BoxFuture<'_, Result<VaultListAnswer, Refusal>> {
        unanswered()
    }

    fn revoke(
        &self,
        _call: Admitted<VaultRevoke>,
    ) -> BoxFuture<'_, Result<VaultRevokeAnswer, Refusal>> {
        unanswered()
    }

    fn update(
        &self,
        _call: Admitted<VaultUpdate>,
    ) -> BoxFuture<'_, Result<VaultUpdateAnswer, Refusal>> {
        unanswered()
    }

    fn intake(
        &self,
        call: Admitted<VaultIntake>,
    ) -> BoxFuture<'_, Result<VaultIntakeAnswer, Refusal>> {
        Box::pin(async move {
            let store = &self.core.store;
            let entered = store.read(move |tx| Ok::<_, Refusal>(call.enter(tx)?.athanor()));
            let athanor = entered.await?;
            // Asked each time and never raised: the key it answers is the
            // one the teller opens with now.
            let floor = self.core.custody.hello(store.home(), None).await?;
            Ok(VaultIntakeAnswer::Intake {
                athanor,
                home: store.home(),
                kid: floor.intake.kid,
                public_key: floor.intake.public_key,
            })
        })
    }

    fn put(&self, call: Admitted<VaultPut>) -> BoxFuture<'_, Result<VaultPutAnswer, Refusal>> {
        Box::pin(async move {
            let (core, store) = (self.core.clone(), &self.core.store);
            let athanor = store.read({
                let (core, entry, revision) =
                    (core.clone(), call.args().entry, call.args().revision);
                let person = call.person();
                move |tx| {
                    let rows = core.rows(tx);
                    let athanor = rows.athanor_of(person)?.ok_or(NOT_YOURS)?;
                    next(rows.entry(entry)?.as_ref(), athanor.id, revision)?;
                    Ok::<_, Refusal>(athanor.id)
                }
            });
            let args = call.args();
            // The binding is what the call itself says. The teller opens
            // the secret only if it was sealed for exactly that.
            let binding = binding(store.home(), athanor.await?, args);
            let sealed = Sealed {
                kid: args.sealed.kid.clone(),
                enc: args.sealed.enc.clone(),
                ciphertext: args.sealed.ciphertext.clone(),
            };
            let custody = &self.core.custody;
            let envelope = custody.seal(store.generation(), binding.clone(), sealed);
            let envelope = envelope.await?;
            let stored = store.write(Lane::Normal, move |tx| {
                let grant = call.enter(tx)?;
                let rows = core.rows_mut(tx);
                let args = call.args();
                let held = rows.entry(args.entry)?;
                next(held.as_ref(), grant.athanor(), args.revision)?;
                let named = rows.entries(grant.athanor())?;
                if named
                    .iter()
                    .any(|it| it.id != args.entry && it.name == args.name)
                {
                    return Err(NOT_YOURS);
                }
                // Everything that could refuse the change has. The signature
                // is used up in the commit that makes it.
                drop(call.consume_confirmation(tx)?);
                let row = EntryRow {
                    id: args.entry,
                    athanor: grant.athanor(),
                    name: args.name.clone(),
                    kind: binding.kind,
                    destination: binding.destination.clone(),
                    disclosable: binding.disclosable,
                    live: true,
                    revision: args.revision,
                };
                if held.is_some() {
                    rows.set_entry(&row)?;
                } else {
                    rows.add_entry(&row)?;
                }
                rows.add_envelope(row.athanor, row.id, row.revision, &envelope)?;
                Ok(VaultPutAnswer::Stored {
                    entry: row.id,
                    revision: row.revision,
                })
            });
            stored.await
        })
    }

    fn put_repeat(&self, call: Repeat<VaultPut>) -> BoxFuture<'_, Result<VaultPutAnswer, Refusal>> {
        let core = self.core.clone();
        Box::pin(self.core.store.read(move |tx| {
            let athanor = call.read(tx).map(|rows| arca::ScopedRead::scope(&rows))?;
            let (entry, revision) = (call.args().entry, call.args().revision);
            let rows = core.rows(tx);
            let kept = rows.entry(entry)?.filter(|row| {
                prima::ScopeId::Athanor(row.athanor) == athanor && row.revision >= revision
            });
            let sealed = rows.envelope(entry, revision)?;
            match kept.zip(sealed) {
                Some(_) => Ok(VaultPutAnswer::Stored { entry, revision }),
                None => Err(Repeat::<VaultPut>::unanswerable()),
            }
        }))
    }
}

/// Whether `revision` is the one after what `athanor` holds of an entry: 1
/// for one it holds nothing of. An entry of anyone else is said to be
/// taken, and nothing more of it.
fn next(held: Option<&EntryRow>, athanor: prima::AthanorId, revision: u64) -> Result<(), Refusal> {
    match held {
        Some(row) if row.athanor != athanor => Err(NOT_YOURS),
        Some(row) if revision != row.revision + 1 => Err(NOT_NEXT),
        None if revision != 1 => Err(NOT_NEXT),
        Some(_) | None => Ok(()),
    }
}

impl ChannelHandlers for Sanctum {
    fn pair(
        &self,
        call: Admitted<ChannelPair>,
    ) -> BoxFuture<'_, Result<ChannelPairAnswer, Refusal>> {
        Box::pin(async move {
            let code = channels::code()?;
            let drawn = channels::Drawn {
                standing: crate::entropy::bytes()?,
                code: channels::hashed(&code),
            };
            let core = self.core.clone();
            let paired = self.core.store.write(Lane::Normal, move |tx| {
                let grant = call.enter(tx)?;
                let of = match call.args().platform {
                    ops::channel::Platform::Telegram => Platform::Telegram,
                };
                let bot = call.args().bot;
                channels::bot(&core.rows(tx), grant.athanor(), bot)?;
                // Everything that could refuse the pairing has. The
                // signature is used up in the commit that makes it.
                drop(call.consume_confirmation(tx)?);
                channels::pair(&core, tx, grant.athanor(), (of, bot), &drawn)
            });
            let paired = paired.await?;
            Ok(ChannelPairAnswer::Unpaired {
                channel: paired.channel,
                code,
                expires_at: paired.expires_at,
            })
        })
    }
}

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
                    data: deck::item(&core, &card, &change, surface)?,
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
        _call: Admitted<SystemAnswers>,
    ) -> BoxFuture<'_, Result<SystemAnswersAnswer, Refusal>> {
        unanswered()
    }

    fn forget(
        &self,
        _call: Admitted<SystemForget>,
    ) -> BoxFuture<'_, Result<SystemForgetAnswer, Refusal>> {
        unanswered()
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
