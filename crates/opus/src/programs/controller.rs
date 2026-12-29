// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What one opening of the home says to the backends service for all of its
//! programs: it greets it, has it let go of whatever an earlier opening
//! left, renews the lease of each program that is used, and pays what is
//! owed. It locks nothing while it waits.
//!
//! What is owed is found and not remembered: a process that is to end is a
//! row that says so, and a folder that is to go is one the service has of this
//! home and no row keeps. What it has of another home it never tells this one.
//! So the end of a session, the removal of a program and the erasure of an
//! athanor each commit without the service, and are done there afterwards
//! however often the home or the service starts again. The disk of an athanor
//! that was erased while this opening ran is removed whole.

use std::collections::BTreeMap;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;

use arca::Lane;
use prima::task::{Exit, Work};
use prima::teller::SessionOwner;
use prima::{AthanorId, Class, Refusal, RunId};

use super::environment::LEASE_MS;
use super::held::{Live, Owner};
use super::rows::{self, Attached};
use super::{BROKEN, UNANSWERED};
use crate::Opus;
use crate::core::program::PROGRAM;
use crate::core::session::Over;
use crate::locus::backends::answer::{DiskState, Greeting, OwnerState};
use crate::locus::backends::client::{Controller, Undone};
use crate::locus::backends::message::{HomeChange, OwnerEpoch, Process};
use crate::locus::backends::{Code, Lifetime, OwnerVersion};
use crate::ops::program::Way;
use crate::tables::OpusTables;

/// How often each lease is renewed: twice before it runs out.
const RENEW_EVERY: Duration = Duration::from_millis(LEASE_MS / 3);
/// How often what is owed is asked for again that was not done.
const OWED_EVERY: Duration = Duration::from_secs(10);

/// How long a session goes on that nobody uses: a terminal its person may
/// come back to, a server of tools that is started again when it is asked,
/// and what somebody holds until they let go of it.
const fn unused_for(way: Way) -> u64 {
    const MINUTE: u64 = 60_000;
    match way {
        Way::Terminal => 24 * 60 * MINUTE,
        Way::Mcp => 15 * MINUTE,
        Way::Brain | Way::Browser => u64::MAX,
    }
}

fn epoch_of(of: &SessionOwner) -> OwnerEpoch {
    OwnerEpoch {
        owner: OwnerVersion::from(of).owner,
        epoch: of.epoch,
    }
}

/// What the end of a session's process is asked for as, at the start `boot`
/// of the service. None for one that was never asked for.
fn process_of(of: &Attached, boot: &str) -> Option<(SessionOwner, Process)> {
    let owner = SessionOwner {
        athanor: of.athanor,
        server: of.server.clone(),
        generation: of.opening,
        epoch: of.epoch,
        boot: boot.to_owned(),
    };
    let process = Process {
        program: PROGRAM.to_owned(),
        home_id: of.folder.clone(),
        key: of.process_key.clone(),
        mode: of.mode,
        lifetime: Lifetime::read(of.lifetime.as_deref()?)?,
    };
    Some((owner, process))
}

impl Opus {
    /// This opening, to the start `boot` of the service.
    pub(super) fn controller(&self, boot: &str) -> Controller {
        let store = self.sanctum.store();
        Controller {
            generation: store.generation().get(),
            opening: store.activation().to_string(),
            boot: boot.to_owned(),
        }
    }

    /// What the service greeted this opening with: which start of it this is,
    /// and the key that start reads by. Whoever comes first greets it, and has
    /// it let go of everything it runs of the home that is not this opening's.
    pub(super) async fn greeted(&self) -> Result<Arc<Greeting>, Refusal> {
        if self.held.is_over() {
            return Err(UNANSWERED);
        }
        let greeting = self.held.greeting();
        greeting.get_or_try_init(|| self.greets()).await.cloned()
    }

    async fn greets(&self) -> Result<Arc<Greeting>, Refusal> {
        let backends = self.locus.backends()?;
        let by = self.controller("");
        let greeting = backends.hello(by.generation, &by.opening).await;
        let greeting = match greeting {
            Ok(greeting) => greeting,
            Err(undone) => return Err(self.unsaid(&undone).await),
        };
        // Nothing is run for this opening until it has greeted the service.
        let by = self.controller(&greeting.boot);
        let left = backends.reconcile(&by, Vec::new()).await;
        match left {
            Ok(_) => Ok(Arc::new(greeting)),
            Err(undone) => Err(self.unsaid(&undone).await),
        }
    }

    /// Why the service did not do what this opening told it.
    async fn unsaid(&self, undone: &Undone) -> Refusal {
        match undone {
            Undone::Refused(refused) if refused.code == Code::StaleControl => {
                self.is_overtaken().await
            }
            Undone::Refused(refused) if refused.code == Code::Version => BROKEN,
            Undone::Refused(_) | Undone::Lost => UNANSWERED,
        }
    }

    /// The service heard something later than what it was told now. That may
    /// be this opening's own: what is said at once arrives in any order. Only
    /// where the home's file is another opening's by now is this one done,
    /// and says nothing after.
    pub(super) async fn is_overtaken(&self) -> Refusal {
        let store = self.sanctum.store();
        let is_ours = store.write(Lane::Control, |_| Ok::<_, Refusal>(()));
        if is_ours.await.is_err_and(|why| why.class == Class::NotOwner) {
            self.held.is_taken_over();
        }
        UNANSWERED
    }

    /// What the controller hears instead of an answer, and what follows from
    /// it for all it knows.
    async fn heard(&self, boot: &str, undone: &Undone) {
        match undone {
            Undone::Refused(refused) if refused.code == Code::StaleBoot => {
                self.held.restarted(boot);
            }
            undone => drop(self.unsaid(undone).await),
        }
    }

    /// Speaks for the home's programs until `token` is cancelled, or for
    /// good until a later opening does. What takes the service long keeps no
    /// lease waiting.
    pub(crate) fn speaks_for_programs(&self) -> Work {
        let opus = self.clone();
        Box::new(move |token| {
            let opus = opus.clone();
            Box::pin(async move {
                if opus.locus.backends().is_err() {
                    return Exit::Done;
                }
                let speaks = async {
                    tokio::join!(
                        opus.renews(),
                        opus.ends_what_is_over(),
                        opus.clears_folders(),
                        opus.held.rests.listens(&opus)
                    );
                };
                tokio::select! {
                    () = token.cancelled() => {}
                    () = speaks => {}
                }
                Exit::Done
            })
        })
    }

    async fn renews(&self) {
        while !self.held.is_over() {
            self.renews_leases().await;
            tokio::time::sleep(RENEW_EVERY).await;
        }
    }

    /// Renews every lease that is still wanted, once. A program the service
    /// runs no more takes its sessions with it.
    async fn renews_leases(&self) {
        let used = self.held.owners().into_iter();
        let used = used.filter(|(owner, goes_on)| *goes_on && owner.synced.initialized());
        let mut by_boot: BTreeMap<String, Vec<Arc<Owner>>> = BTreeMap::new();
        for (owner, _) in used {
            let boot = owner.of.boot.clone();
            by_boot.entry(boot).or_default().push(owner);
        }
        let Ok(backends) = self.locus.backends() else {
            return;
        };
        for (boot, owners) in by_boot {
            let by = self.controller(&boot);
            let named = owners.iter().map(|owner| epoch_of(&owner.of)).collect();
            let renewal = match backends.renew(&by, LEASE_MS, named).await {
                Ok(renewal) => renewal,
                Err(undone) => {
                    self.heard(&boot, &undone).await;
                    continue;
                }
            };
            let runs = |owner: &Arc<Owner>| {
                let of = epoch_of(&owner.of);
                let is_it =
                    |it: &(OwnerEpoch, OwnerState)| *it == (of.clone(), OwnerState::Running);
                renewal.renewed.iter().any(is_it)
            };
            for owner in owners.iter().filter(|owner| !runs(owner)) {
                self.held.drops(owner);
                let its =
                    |live: &Arc<Live>| live.asked().is_some_and(|it| Arc::ptr_eq(&it.owner, owner));
                let lost = self.held.all().into_iter().filter(its);
                lost.for_each(|live| live.finds(Over::LET_GO));
                self.held.owes.notify_one();
            }
        }
    }

    async fn ends_what_is_over(&self) {
        let mut unreached = None;
        while !self.held.is_over() {
            self.tends().await;
            self.closes(&mut unreached).await;
            tokio::select! {
                () = self.held.owes.notified() => {}
                () = tokio::time::sleep(OWED_EVERY) => {}
            }
        }
    }

    /// Writes down the end of each session that was found to be over: by
    /// whoever used it, because its right ended, or because nobody uses it.
    async fn tends(&self) {
        // Those that go on are looked up before the rows are read: each was
        // written down before it was one of them, and one that begins
        // meanwhile is none of these.
        let all = self.held.all();
        let store = self.sanctum.store();
        let now = store.now().0;
        let open = store.read(|tx| rows::attached_now(&tx.home::<OpusTables>()));
        let open = open.await;
        for live in all {
            let unused = now.saturating_sub(live.used_at.load(Ordering::Relaxed));
            if live.right.is_cancelled() {
                live.finds(Over::RIGHT_ENDED);
            } else if unused >= unused_for(live.way) {
                live.finds(Over::IDLE);
            }
            // Its rows are gone with its athanor, or say that it ended.
            if open.as_ref().is_ok_and(|open| !open.contains(&live.id)) {
                self.held.ended(live.id, Over::REMOVED);
            } else if let Some(over) = live.over().cloned() {
                self.ends(&live, over).await;
            }
        }
    }

    /// Has the service end each process whose session is over, and let go of
    /// each program nobody uses. Each stays owed until the service says that
    /// it is done, and one it never answers for keeps no other waiting:
    /// `unreached` is the last such, and the next round begins after it.
    async fn closes(&self, unreached: &mut Option<RunId>) {
        let Ok(greeting) = self.greeted().await else {
            return;
        };
        let boot = greeting.boot.as_str();
        let Ok(backends) = self.locus.backends() else {
            return;
        };
        let store = self.sanctum.store();
        let owed = store.read(|tx| rows::closes_owed(&tx.home::<OpusTables>()));
        let mut owed = owed.await.unwrap_or_default();
        if let Some(after) = unreached.take()
            && !owed.is_empty()
        {
            // They are in the order of their ids.
            let first = owed.partition_point(|it| it.id <= after) % owed.len();
            owed.rotate_left(first);
        }
        for of in owed {
            let closed = match process_of(&of, boot) {
                Some((owner, process)) => backends.close(&owner, process).await,
                None => Ok(()),
            };
            match closed {
                Ok(()) => {
                    let told = store.write(Lane::Control, move |tx| {
                        rows::closed(&tx.home::<OpusTables>(), of.id)
                    });
                    // One that is not written down is closed again.
                    drop(told.await);
                }
                Err(Undone::Lost) => {
                    *unreached = Some(of.id);
                    return;
                }
                Err(undone) => self.heard(boot, &undone).await,
            }
        }
        let unused = self.held.owners().into_iter();
        for (owner, _) in unused.filter(|(_, goes_on)| !goes_on) {
            let by = self.controller(&owner.of.boot);
            match backends.release(&by, vec![epoch_of(&owner.of)]).await {
                Ok(_) => self.held.drops(&owner),
                Err(undone) => self.heard(&owner.of.boot, &undone).await,
            }
        }
    }

    async fn clears_folders(&self) {
        while !self.held.is_over() {
            if !self.clears().await {
                self.held.sweeps_again();
            }
            tokio::select! {
                () = self.held.folders.notified() => {}
                () = tokio::time::sleep(OWED_EVERY) => {}
            }
        }
    }

    /// Has the service remove the disk of each athanor that was erased, and
    /// each folder no program keeps. True once none is known to be left.
    async fn clears(&self) -> bool {
        let erased = self.held.erased();
        if !self.held.takes_sweep() && erased.is_empty() {
            return true;
        }
        let (Ok(greeting), Ok(backends)) = (self.greeted().await, self.locus.backends()) else {
            return false;
        };
        let boot = greeting.boot.as_str();
        let by = self.controller(boot);
        let mut is_clear = true;
        for athanor in erased {
            match backends.remove_disk(&by, &athanor.to_string()).await {
                Ok(DiskState::Removed) => self.held.is_removed(athanor),
                Ok(DiskState::Removing) => is_clear = false,
                Err(undone) => {
                    self.heard(boot, &undone).await;
                    is_clear = false;
                }
            }
        }
        // The service is asked before the rows are: a program's folder is
        // written down before it is ever asked for, so one the service has
        // by now and no row keeps is nobody's.
        let there = match backends.homes(&by).await {
            Ok(there) => there,
            Err(undone) => {
                self.heard(boot, &undone).await;
                return false;
            }
        };
        let kept = self.sanctum.store().read(move |tx| {
            let home = tx.home::<OpusTables>();
            let kept = rows::folders(&home)?;
            let left = there.into_iter().filter(|it| !kept.contains(&it.home_id));
            let left = left.map(|it| Ok((rows::has_athanor(&home, &it.athanor)?, it)));
            left.collect::<Result<Vec<_>, arca::StoreError>>()
        });
        let Ok(left) = kept.await else {
            return false;
        };
        for (has_athanor, folder) in left {
            let gone = if has_athanor {
                let retired = backends.home(&by, HomeChange::Retire, folder, None).await;
                retired.map(|_| true)
            } else {
                // All of an athanor's that is there no more goes at once.
                let removed = backends.remove_disk(&by, &folder.athanor).await;
                removed.map(|state| state == DiskState::Removed)
            };
            match gone {
                Ok(gone) => is_clear &= gone,
                Err(undone) => {
                    self.heard(boot, &undone).await;
                    is_clear = false;
                }
            }
        }
        is_clear
    }

    /// The athanor `athanor` was erased: whatever the service has of it is
    /// to go.
    pub(crate) fn erased_disk(&self, athanor: AthanorId) {
        self.held.erases(athanor);
    }
}
