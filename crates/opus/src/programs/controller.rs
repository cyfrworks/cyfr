// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What one opening of the home says to the backends service of each Locus for
//! all of its programs there: it greets it, has it let go of whatever an earlier
//! opening left, renews the lease of each program that is used, and pays what is
//! owed. It locks nothing while it waits, and one service that does not answer
//! keeps no lease with another waiting.
//!
//! What is owed is found and not remembered: a process that is to end is a
//! row that says so, and a folder that is to go is one the service has of this
//! home and no row keeps. What it has of another home it never tells this one.
//! So the end of a session, the removal of a program and the erasure of an
//! athanor each commit without the service, and are done there afterwards
//! however often the home or the service starts again. The disk of an athanor
//! that was erased while this opening ran is removed whole. What a node of the
//! hosting group may have of either is looked for there until it has none.

use std::collections::BTreeMap;
use std::future::poll_fn;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::task::Poll;
use std::time::Duration;

use arca::Lane;
use prima::task::{BoxFuture, Exit, Work};
use prima::teller::SessionOwner;
use prima::{AthanorId, Class, Refusal, RunId};

use super::environment::LEASE_MS;
use super::held::{Owner, lock};
use super::rows::{self, Attached};
use super::sessions::{Enter, PROGRAMS_CHANGED};
use super::{OTHER_RELEASE, UNANSWERED};
use crate::Opus;
use crate::core::program::PROGRAM;
use crate::core::session::Over;
use crate::loci::rows::Left;
use crate::loci::{self, At};
use crate::locus::LocusClient;
use crate::locus::backends::answer::{DiskState, Greeting, OwnerState};
use crate::locus::backends::client::{Controller, Undone};
use crate::locus::backends::message::{OwnerEpoch, Process};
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
        Way::Brain => u64::MAX,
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

/// One start of the service at one Locus. What another calls its own is nothing to
/// this one.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub(super) struct Start {
    /// None for the home's own.
    node: Option<String>,
    pub(super) boot: String,
}

impl Start {
    fn of(locus: &LocusClient, boot: &str) -> Self {
        Self {
            node: locus.node().map(str::to_owned),
            boot: boot.to_owned(),
        }
    }
}

/// What is still to be ended with one Locus.
struct Ends {
    at: At,
    owed: Vec<Attached>,
    unused: Vec<Arc<Owner>>,
}

impl Ends {
    const fn at(at: At) -> Self {
        Self {
            at,
            owed: Vec::new(),
            unused: Vec::new(),
        }
    }
}

/// Where a process that is over for the home is to be ended.
enum Closed {
    At(At),
    /// It ended by itself.
    Already,
    /// Nobody can be asked now.
    Later,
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

    /// What the service at `locus` greeted this opening with: which start of it
    /// this is, and the key that start reads by. Whoever comes first greets it,
    /// and has it let go of everything it runs of the home that is not this
    /// opening's.
    pub(super) async fn greeted(&self, locus: &LocusClient) -> Result<Arc<Greeting>, Refusal> {
        if self.held.is_over() {
            return Err(UNANSWERED);
        }
        let greeting = locus.greeting();
        let greeted = greeting.get_or_try_init(|| self.greets(locus)).await;
        greeted.cloned()
    }

    /// Where the programs of `athanor` are that run, for whoever asks the service
    /// there about one of them. It is greeted before that: a service the home did
    /// not greet runs none of them, and what it would say of one is not why that
    /// ended.
    pub(super) async fn programs_of(&self, athanor: AthanorId) -> Result<At, Refusal> {
        let locus = self.loci.programs_now(athanor)?;
        self.greeted(&locus).await?;
        Ok(locus)
    }

    /// Whether the programs of whoever `enter`s their rows can be run just now.
    /// Nothing of a session is written down for one that cannot.
    pub(super) async fn is_there(&self, enter: &Enter) -> Result<(), Refusal> {
        if !self.loci.is_placing() {
            return self.greeted(&self.locus).await.map(drop);
        }
        let enter = enter.clone();
        let store = self.sanctum.store();
        let whose = store.write(Lane::Normal, move |tx| {
            Ok::<_, Refusal>(enter(tx)?.athanor())
        });
        let locus = self.programs_at(whose.await?).await?;
        self.greeted(&locus).await.map(drop)
    }

    /// The service at `locus` is no more the one that was started as `boot`: it is
    /// greeted anew, and every session that ran on it is over with it. What runs at
    /// another Locus is none of its, whatever that one's start is called.
    pub(super) fn restarted(&self, locus: &LocusClient, boot: &str) {
        locus.forgets(boot);
        let is_its = |athanor| self.loci.has_programs(locus, athanor);
        self.held.resumes.restarted(&Start::of(locus, boot), is_its);
        self.held.restarted(boot, is_its);
    }

    async fn greets(&self, locus: &LocusClient) -> Result<Arc<Greeting>, Refusal> {
        let backends = locus.backends()?;
        let by = self.controller("");
        let greeting = backends.hello(by.generation, &by.opening).await;
        let greeting = match greeting {
            Ok(greeting) => greeting,
            Err(undone) => return Err(self.is_ungreeted(locus, &undone).await),
        };
        // Nothing is run for this opening until it has greeted the service.
        let by = self.controller(&greeting.boot);
        let left = backends.reconcile(&by).await;
        match left {
            Ok(_) => {
                self.has_nothing_at(locus, &greeting.boot);
                Ok(Arc::new(greeting))
            }
            Err(undone) => Err(self.is_ungreeted(locus, &undone).await),
        }
    }

    /// The start `boot` of the service at `locus` runs nothing of the home by
    /// now. It ran something where a node has the home by another secret than it
    /// had, and its service is the same.
    fn has_nothing_at(&self, locus: &LocusClient, boot: &str) {
        for (owner, _) in self.held.owners() {
            if owner.of.boot == boot && self.loci.has_programs(locus, owner.of.athanor) {
                self.is_let_go(&owner, &Over::RESTARTED);
            }
        }
    }

    /// The service runs `owner` no more, and its sessions are `over` with it.
    fn is_let_go(&self, owner: &Arc<Owner>, over: &Over) {
        self.held.drops(owner);
        let its = self.held.of_owner(owner);
        its.iter().for_each(|live| live.finds(over.clone()));
        self.held.owes.notify_one();
    }

    /// Why the service at `locus` is not greeted. On a node the home may have its
    /// place by another secret by now, or elsewhere, whatever was said.
    async fn is_ungreeted(&self, locus: &LocusClient, undone: &Undone) -> Refusal {
        locus.doubt().arises();
        self.unsaid(undone).await
    }

    /// Why the service did not do what this opening told it.
    async fn unsaid(&self, undone: &Undone) -> Refusal {
        match undone {
            Undone::Refused(refused) if refused.code == Code::StaleControl => {
                self.is_overtaken().await
            }
            Undone::Refused(refused) if refused.code == Code::Version => OTHER_RELEASE,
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
    async fn heard(&self, locus: &LocusClient, boot: &str, undone: &Undone) {
        match undone {
            Undone::Refused(refused) if refused.code == Code::StaleBoot => {
                self.restarted(locus, boot);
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
                if opus.locus.backends().is_err() && !opus.loci.is_placing() {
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

    /// Renews every lease that is still wanted, those of each start of a service
    /// by themselves: one that does not answer is asked again once it did not.
    /// What a start that was not heard for a while is then asked has a place of
    /// its own, once for each, so that no lease waits for that answer.
    async fn renews(&self) {
        let mut under_way: BTreeMap<Start, BoxFuture<'_, Vec<Arc<Owner>>>> = BTreeMap::new();
        let mut asks: BTreeMap<Start, BoxFuture<'_, ()>> = BTreeMap::new();
        while !self.held.is_over() {
            for (start, owners) in self.leases() {
                let renews = under_way.entry(start);
                renews.or_insert_with_key(|start| {
                    Box::pin(self.renews_leases(start.clone(), owners))
                });
            }
            let answered = poll_fn(|cx| {
                under_way.retain(|start, renews| {
                    let Poll::Ready(run) = renews.as_mut().poll(cx) else {
                        return true;
                    };
                    let asks = asks.entry(start.clone());
                    asks.or_insert_with_key(|start| Box::pin(self.sees_again(start.clone(), run)));
                    false
                });
                asks.retain(|_, sees| sees.as_mut().poll(cx).is_pending());
                Poll::<()>::Pending
            });
            tokio::select! {
                () = answered => {}
                () = tokio::time::sleep(RENEW_EVERY) => {}
            }
        }
    }

    /// Every version whose lease is still wanted, by the start that runs it.
    fn leases(&self) -> BTreeMap<Start, Vec<Arc<Owner>>> {
        let used = self.held.owners().into_iter();
        let used = used.filter(|(owner, goes_on)| *goes_on && owner.synced.initialized());
        let mut by_start: BTreeMap<Start, Vec<Arc<Owner>>> = BTreeMap::new();
        for (owner, _) in used {
            // What is nowhere now has nobody to renew it.
            if let Ok(at) = self.loci.programs_now(owner.of.athanor) {
                let start = Start::of(&at, &owner.of.boot);
                by_start.entry(start).or_default().push(owner);
            }
        }
        by_start
    }

    /// Renews the leases of `owners`, which the start `start` runs, once, and
    /// answers those that it still runs. A program the service runs no more takes
    /// its sessions with it.
    async fn renews_leases(&self, start: Start, owners: Vec<Arc<Owner>>) -> Vec<Arc<Owner>> {
        let Some(first) = owners.first() else {
            return Vec::new();
        };
        let Ok(locus) = self.programs_of(first.of.athanor).await else {
            self.lost_sight(&start, &owners);
            return Vec::new();
        };
        let Ok(backends) = locus.backends() else {
            return Vec::new();
        };
        let by = self.controller(&start.boot);
        let named = owners.iter().map(|owner| epoch_of(&owner.of)).collect();
        let renewal = match backends.renew(&by, LEASE_MS, named).await {
            Ok(renewal) => renewal,
            Err(undone) => {
                self.lost_sight(&start, &owners);
                self.heard(&locus, &start.boot, &undone).await;
                return Vec::new();
            }
        };
        let runs = |owner: &Arc<Owner>| {
            let of = epoch_of(&owner.of);
            let is_it = |it: &(OwnerEpoch, OwnerState)| *it == (of.clone(), OwnerState::Running);
            renewal.renewed.iter().any(is_it)
        };
        let (run, lost): (Vec<_>, Vec<_>) = owners.into_iter().partition(runs);
        for owner in &lost {
            self.is_let_go(owner, &Over::LET_GO);
        }
        run
    }

    async fn ends_what_is_over(&self) {
        let mut unreached = BTreeMap::new();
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
                // One that cannot be written down waits for the next round, as all
                // does that is still owed after this one.
                self.writes_end(&live, over).await;
            }
        }
    }

    /// Has each service end the processes whose session is over, and let go of
    /// each program nobody uses. Each stays owed until its service says that it is
    /// done, and one it never answers for keeps no other waiting: `unreached` has
    /// the last such of each Locus, and its next round begins after it.
    async fn closes(&self, unreached: &mut BTreeMap<Option<String>, RunId>) {
        let store = self.sanctum.store();
        let opening = store.generation().get();
        // Their ends were written down before this looks for what is owed.
        let leaving = self.held.leaving();
        let owed = store.read(|tx| rows::closes_owed(&tx.home::<OpusTables>()));
        let mut by_locus: BTreeMap<Option<String>, Ends> = BTreeMap::new();
        let mut of_locus = |at: At, owes: &dyn Fn(&mut Ends)| {
            let ends = by_locus.entry(at.node().map(str::to_owned));
            owes(ends.or_insert_with(|| Ends::at(at)));
        };
        let owed = owed.await;
        for id in leaving {
            // None was ever asked for, or its rows are gone with its athanor.
            if owed
                .as_ref()
                .is_ok_and(|owed| owed.iter().all(|of| of.id != id))
            {
                self.is_closed(id).await;
            }
        }
        for of in owed.unwrap_or_default() {
            match self.closed_at(&of, opening) {
                Closed::At(at) => of_locus(at, &|ends| ends.owed.push(of.clone())),
                Closed::Already => self.is_closed(of.id).await,
                Closed::Later => {}
            }
        }
        for (owner, _) in self
            .held
            .owners()
            .into_iter()
            .filter(|(_, goes_on)| !goes_on)
        {
            if let Ok(at) = self.loci.programs_now(owner.of.athanor) {
                of_locus(at, &|ends| ends.unused.push(owner.clone()));
            }
        }
        let last = std::mem::take(unreached);
        let unreached = Mutex::new(unreached);
        let each = by_locus.into_iter().map(|(named, mut ends)| {
            if let Some(after) = last.get(&named)
                && !ends.owed.is_empty()
            {
                // They are in the order of their ids.
                let first = ends.owed.partition_point(|it| it.id <= *after);
                let first = first % ends.owed.len();
                ends.owed.rotate_left(first);
            }
            let unreached = &unreached;
            Box::pin(async move {
                if let Some(last) = self.closes_at(ends).await {
                    lock(unreached).insert(named, last);
                }
            }) as BoxFuture<'_, ()>
        });
        loci::all(each.collect()).await;
    }

    /// Where the process of `of` is to be ended.
    fn closed_at(&self, of: &Attached, opening: u64) -> Closed {
        // Only the home's own Locus knows the home by the same secret for longer
        // than an opening. What a node ran for an earlier one ended with that.
        let at = if of.opening != opening && self.loci.is_placing() {
            let Some(own) = self.loci.own_at() else {
                return Closed::Already;
            };
            Ok(own)
        } else {
            self.loci.programs_now(of.athanor)
        };
        at.map_or(Closed::Later, Closed::At)
    }

    async fn is_closed(&self, id: RunId) {
        // Nothing of it writes anywhere any more, whether or not that can be
        // written down.
        let installed = self.held.is_gone(id);
        let told = self.sanctum.store().write(Lane::Control, move |tx| {
            let home = tx.home::<OpusTables>();
            if installed {
                home.signal(PROGRAMS_CHANGED);
            }
            rows::closed(&home, id)
        });
        // One that is not written down is closed again.
        drop(told.await);
    }

    /// The same at one Locus. It answers the first whose end was not heard, and
    /// asks for no other after that.
    async fn closes_at(&self, ends: Ends) -> Option<RunId> {
        let at = &ends.at;
        let (Ok(greeting), Ok(backends)) = (self.greeted(at).await, at.backends()) else {
            return None;
        };
        let boot = greeting.boot.as_str();
        for of in ends.owed {
            let closed = match process_of(&of, boot) {
                Some((owner, process)) => backends.close(&owner, process).await,
                None => Ok(()),
            };
            match closed {
                Ok(()) => self.is_closed(of.id).await,
                Err(Undone::Lost) => return Some(of.id),
                Err(undone) => self.heard(at, boot, &undone).await,
            }
        }
        for owner in ends.unused {
            let by = self.controller(&owner.of.boot);
            match backends.release(&by, vec![epoch_of(&owner.of)]).await {
                Ok(_) => self.held.drops(&owner),
                Err(undone) => self.heard(at, &owner.of.boot, &undone).await,
            }
        }
        None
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

    /// Has each service remove the disk of each athanor that was erased, and each
    /// folder no program keeps. True once none is known to be left.
    async fn clears(&self) -> bool {
        if !self.held.takes_sweep() && self.held.erased().is_empty() {
            return true;
        }
        let store = self.sanctum.store();
        // Asked in the writer's turn: an athanor whose disk is among what was left
        // by then is one of those that were erased by then too. What is left after
        // it has its node be asked again.
        let left = store.write(Lane::Control, |tx| {
            Ok::<_, Refusal>(loci::rows::left(&tx.home::<OpusTables>())?)
        });
        let Ok(left) = left.await else {
            return false;
        };
        let erased = self.held.erased();
        let is_clear = AtomicBool::new(true);
        // One that is slow to answer keeps none of the others waiting.
        let own = async {
            if self.locus.backends().is_ok() && !self.clears_at(&self.locus, &erased).await {
                is_clear.store(false, Ordering::Relaxed);
            }
        };
        let mut each: Vec<BoxFuture<'_, ()>> = vec![Box::pin(own)];
        for left in left {
            let (is_clear, erased) = (&is_clear, &erased);
            each.push(Box::pin(async move {
                if !self.clears_node(left, erased).await {
                    is_clear.store(false, Ordering::Relaxed);
                }
            }));
        }
        loci::all(each).await;
        let is_clear = is_clear.into_inner();
        // A disk is with one of them, and nothing says any more with which.
        if is_clear {
            erased.into_iter().for_each(|it| self.held.is_removed(it));
        }
        is_clear
    }

    /// The same at the node that `left` names. True once nothing is left there.
    async fn clears_node(&self, left: Left, erased: &[AthanorId]) -> bool {
        let Ok(at) = self.loci.node(&left.node).await else {
            return false;
        };
        if !self.clears_at(&at, erased).await {
            return false;
        }
        let told = self.sanctum.store().write(Lane::Control, move |tx| {
            loci::rows::is_clear(&tx.home::<OpusTables>(), &left)
        });
        told.await.is_ok_and(|is_all| is_all)
    }

    async fn clears_at(&self, at: &LocusClient, erased: &[AthanorId]) -> bool {
        let (Ok(greeting), Ok(backends)) = (self.greeted(at).await, at.backends()) else {
            return false;
        };
        let boot = greeting.boot.as_str();
        let by = self.controller(boot);
        let mut is_clear = true;
        for athanor in erased {
            match backends.remove_disk(&by, &athanor.to_string()).await {
                Ok(DiskState::Removed) => {}
                Ok(DiskState::Removing) => is_clear = false,
                Err(undone) => {
                    self.heard(at, boot, &undone).await;
                    is_clear = false;
                }
            }
        }
        // The service is asked before the rows are: an athanor is there before its
        // disk is, and a program's folder is written down before it is ever asked
        // for, so what the service has by now and no row knows is nobody's.
        let there = match backends.disks(&by).await {
            Ok(there) => there,
            Err(undone) => {
                self.heard(at, boot, &undone).await;
                return false;
            }
        };
        let sanctum = self.sanctum.clone();
        let kept = self.sanctum.store().write(Lane::Control, move |tx| {
            let home = tx.home::<OpusTables>();
            let (kept, mut left) = (rows::folders(&home)?, Vec::new());
            let mut strange = Vec::new();
            for disk in there {
                // A removal is final, so what nobody could have made is left.
                let Ok(athanor) = AthanorId::parse(&disk.athanor) else {
                    strange.push(disk.athanor);
                    continue;
                };
                // All of an athanor's that is there no more goes at once: once
                // Sanctum has it no more and nothing is written down of it here.
                let is_there = rows::has_athanor(&home, &disk.athanor)?
                    || sanctum.reactions().is_there(tx, athanor)?;
                if !is_there {
                    left.push((disk.athanor, None));
                    continue;
                }
                let folders = disk.home_ids.into_iter().filter(|it| !kept.contains(it));
                left.extend(folders.map(|it| (disk.athanor.clone(), Some(it))));
            }
            Ok::<_, Refusal>((left, strange))
        });
        let Ok((left, strange)) = kept.await else {
            return false;
        };
        for name in strange {
            if self.held.is_news(&name) {
                eprintln!("cyfrd: its Locus has a disk {name:?}, which is no athanor's: it stays");
            }
        }
        for (athanor, folder) in left {
            let gone = if let Some(folder) = folder {
                let retired = backends.retire_home(&by, &athanor, &folder).await;
                retired.map(|()| true)
            } else {
                let removed = backends.remove_disk(&by, &athanor).await;
                removed.map(|state| state == DiskState::Removed)
            };
            match gone {
                Ok(gone) => is_clear &= gone,
                Err(undone) => {
                    self.heard(at, boot, &undone).await;
                    is_clear = false;
                }
            }
        }
        is_clear
    }

    /// The athanor `athanor` was erased: whatever the service has of it is
    /// to go.
    pub(crate) fn erased_disk(&self, athanor: AthanorId) {
        self.loci.erases(athanor);
        self.held.erases(athanor);
    }
}
