// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What this opening of the home knows of the programs it runs, in memory
//! alone: what each virtual machine they run in was last said to be, the versions
//! of programs it had that run, and each session that goes on. None of it
//! outlives the opening, and nothing waits while it is locked.

use std::collections::{BTreeMap, BTreeSet};
use std::pin::pin;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock, PoisonError, Weak};

use prima::task::{Canceller, Token};
use prima::teller::SessionOwner;
use prima::{AthanorId, Generation, RunId};
use sanctum::Allowance;
use tokio::sync::{MappedMutexGuard, MutexGuard, Notify, OnceCell};

use super::brain::{Asking, Rests};
use super::errors::Wrote;
use super::keys::{Kept, Room};
use super::output::{Tail, Written};
use super::packs::Given;
use super::resume::Resumes;
use super::server::{Slot, Talks};
use super::terminal::TYPED;
use crate::Opus;
use crate::core::session::Over;
use crate::locus::LocusClient;
use crate::locus::backends::answer::RefusedHost;
use crate::locus::backends::message::{Process, Size};
use crate::locus::brain::SIGN_IN_WORD;
use crate::ops::program::{Key, Way};

pub(super) fn lock<T>(held: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    // Nothing panics while it holds one of these.
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

/// A program at one version, as the service runs it for this opening.
pub(crate) struct Owner {
    pub(crate) of: SessionOwner,
    /// Set once the service said that it runs it, to the client that it said so
    /// to. Whoever comes first asks, and the others wait for that answer.
    pub(super) synced: OnceCell<Arc<LocusClient>>,
}

impl Owner {
    /// Whether it was made ready at `locus`: at that client, and not at another
    /// of the same service, which may know the home by another secret.
    pub(super) fn is_ready_at(&self, locus: &Arc<LocusClient>) -> bool {
        self.synced.get().is_some_and(|it| Arc::ptr_eq(it, locus))
    }
}

/// The process a session's was asked for as.
#[derive(Clone)]
pub(crate) struct Asked {
    pub(crate) owner: Arc<Owner>,
    pub(crate) process: Process,
}

/// A session that goes on.
pub(crate) struct Live {
    pub(crate) id: RunId,
    pub(crate) athanor: AthanorId,
    pub(crate) person: prima::PersonId,
    /// What the backends service knows its program by, and the version of it
    /// the session is of.
    pub(crate) server: String,
    pub(crate) epoch: u64,
    /// The program as its person defined it, which is what may reach what.
    pub(super) revision: u64,
    pub(crate) way: Way,
    /// Whether its program is given a credential,
    pub(super) is_shown: bool,
    /// whether it is run with its person's packs,
    pub(super) loads_packs: bool,
    /// whether it has its folder and nothing else of its person's,
    pub(super) apart: bool,
    /// whether it is there for one question (`rows::Session::once`),
    pub(super) once: bool,
    /// whether the process that ran under its key before it was not heard out,
    pub(super) unheard: bool,
    /// whether its program was asked to begin: nothing comes to its session by
    /// this process before that,
    pub(super) has_begun: AtomicBool,
    /// and the providers it asks with a key it is shown nothing of. A program
    /// that is given others is another version, which ends this.
    pub(super) asks: Vec<Key>,
    pub(crate) folder: Option<String>,
    pub(crate) process_key: String,
    /// The words after its program's command, and its terminal's size as it
    /// opens.
    pub(super) argv: Vec<String>,
    pub(super) size: Option<Size>,
    pub(super) asked: Mutex<Option<Asked>>,
    /// The packs its process has.
    pub(super) packs: Mutex<Option<Given>>,
    /// Whether a process that began now would be given something newer of its
    /// person's vault than its version was, or what that was has run out.
    pub(super) is_outdated: AtomicBool,
    /// What the service calls its process, once it said that it runs.
    pub(super) named: OnceCell<String>,
    /// Who holds it now.
    pub(super) generation: AtomicU64,
    /// Its last use, in Unix milliseconds by the store's clock.
    pub(super) used_at: AtomicU64,
    /// How many of the hosts its process was refused were heard of. Each answer
    /// says all of them, in the order they were asked for.
    refused: AtomicUsize,
    /// How it ended, once somebody found that it did, and whether it was heard
    /// out by then. What its rows say is written after.
    over: OnceLock<(Over, bool)>,
    /// Whether its program began something by itself that nobody has heard to
    /// its end, as far as its lines are read.
    stirs: AtomicBool,
    ends: Canceller,
    pub(super) ended: Token,
    /// Cancelled once what it was opened by may act no more.
    pub(super) right: Token,
    /// What its process writes, for one who reads at a time (`reads`). It has
    /// this session itself, and a place at the teller where that is masked:
    /// neither is there any longer than the session goes on.
    reader: tokio::sync::Mutex<Option<Written>>,
    /// The end of it, for everyone who reads a terminal.
    pub(super) tail: Tail,
    /// How much its person may type there.
    pub(super) typed: Allowance,
    /// What of it is for whoever has the session, where its requests to those
    /// providers are read from among it.
    pub(super) kept: Option<Kept>,
}

/// How a session is asked for.
pub(super) struct New {
    pub(super) id: RunId,
    pub(super) athanor: AthanorId,
    pub(super) person: prima::PersonId,
    pub(super) server: String,
    pub(super) epoch: u64,
    pub(super) revision: u64,
    pub(super) way: Way,
    pub(super) is_shown: bool,
    pub(super) loads_packs: bool,
    pub(super) apart: bool,
    pub(super) once: bool,
    pub(super) unheard: bool,
    pub(super) asks: Vec<Key>,
    pub(super) folder: Option<String>,
    pub(super) process_key: String,
    pub(super) argv: Vec<String>,
    pub(super) size: Option<Size>,
    pub(super) now: u64,
    pub(super) right: Token,
}

impl Live {
    pub(super) fn new(new: New) -> Self {
        let (ends, ended) = Token::new();
        Self {
            id: new.id,
            athanor: new.athanor,
            person: new.person,
            server: new.server,
            epoch: new.epoch,
            revision: new.revision,
            way: new.way,
            is_shown: new.is_shown,
            loads_packs: new.loads_packs,
            apart: new.apart,
            once: new.once,
            unheard: new.unheard,
            has_begun: AtomicBool::new(false),
            kept: (!new.asks.is_empty()).then(Kept::default),
            asks: new.asks,
            folder: new.folder,
            process_key: new.process_key,
            argv: new.argv,
            size: new.size,
            asked: Mutex::new(None),
            packs: Mutex::new(None),
            is_outdated: AtomicBool::new(false),
            named: OnceCell::new(),
            generation: AtomicU64::new(Generation::FIRST.get()),
            used_at: AtomicU64::new(new.now),
            refused: AtomicUsize::new(0),
            over: OnceLock::new(),
            stirs: AtomicBool::new(false),
            ends,
            ended,
            right: new.right,
            reader: tokio::sync::Mutex::new(None),
            tail: Tail::default(),
            typed: Allowance::new(TYPED),
        }
    }

    pub(super) fn asked(&self) -> Option<Asked> {
        lock(&self.asked).clone()
    }

    /// Whether the program may be another once it came and once it went: somebody is at
    /// its terminal, or it installs it.
    fn changes_it(&self) -> bool {
        self.way == Way::Terminal || self.apart
    }

    /// Whether its one process is used by whoever comes, and not by one who
    /// opened it for themselves.
    pub(super) fn is_shared(&self) -> bool {
        self.way == Way::Mcp
    }

    /// It is over, as `over` says. The first end that is found stands.
    pub(super) fn finds(&self, over: Over) {
        self.is_over(over, false);
    }

    /// The same of one that nothing is left to hear of: it waited for the home,
    /// had begun nothing by itself, and all it said was read.
    pub(super) fn finds_heard_out(&self, over: Over) {
        self.is_over(over, true);
    }

    fn is_over(&self, over: Over, is_heard_out: bool) {
        // One that was found before stays.
        let _ = self.over.set((over, is_heard_out));
        self.ends.cancel();
        self.lets_go_of_reader();
    }

    /// What its process writes, for whoever reads it next. Each has it for as
    /// long as they keep this, and leaves off where the last one did.
    pub(super) async fn reads<'l>(self: &'l Arc<Self>, opus: &Opus) -> Reads<'l> {
        // Whoever stops waiting for their turn may have been given it by then,
        // and does the same as one who stops reading.
        let after = AfterReading(self);
        let reader = self.reader.lock().await;
        let written = MutexGuard::map(reader, |reader| {
            reader.get_or_insert_with(|| Written::of(opus, self))
        });
        Reads {
            written,
            _after: after,
        }
    }

    /// Nobody reads on once it is over. Where somebody still does, this is
    /// done as they stop.
    fn lets_go_of_reader(&self) {
        if self.over.get().is_some()
            && let Ok(mut reader) = self.reader.try_lock()
        {
            *reader = None;
        }
    }

    /// How it ended, if anyone found that it did.
    pub(crate) fn over(&self) -> Option<&Over> {
        self.over.get().map(|(over, _)| over)
    }

    /// Whether it ended with nothing left to hear of it. One whose program was
    /// never asked to begin has in its session what was there before it.
    pub(super) fn is_heard_out(&self) -> bool {
        let Some((_, is_heard_out)) = self.over.get() else {
            return false;
        };
        if !self.has_begun.load(Ordering::Relaxed) {
            return !self.unheard;
        }
        *is_heard_out && !self.stirs.load(Ordering::Relaxed)
    }

    pub(super) fn stirs(&self, stirs: bool) {
        self.stirs.store(stirs, Ordering::Relaxed);
    }

    /// How it ended, once it did or what it was opened by may act no more.
    pub(super) async fn is_done(&self) -> Over {
        tokio::select! {
            biased;
            () = self.ended.cancelled() => self.over().cloned().unwrap_or(Over::CLOSED),
            () = self.right.cancelled() => Over::RIGHT_ENDED,
        }
    }

    pub(super) fn uses(&self, now: u64) {
        self.used_at.fetch_max(now, Ordering::Relaxed);
    }

    /// Who holds it now.
    pub(super) fn generation(&self) -> Generation {
        let generation = self.generation.load(Ordering::Relaxed);
        Generation::new(generation).unwrap_or(Generation::FIRST)
    }

    pub(super) fn is_held_by(&self, generation: Generation) {
        self.generation.store(generation.get(), Ordering::Relaxed);
    }
}

/// Whoever reads just now what the process of a session writes.
pub(super) struct Reads<'l> {
    // The turn is over before what comes after it: they go in this order.
    written: MappedMutexGuard<'l, Written>,
    _after: AfterReading<'l>,
}

struct AfterReading<'l>(&'l Live);

impl Drop for AfterReading<'_> {
    fn drop(&mut self) {
        self.0.lets_go_of_reader();
    }
}

impl std::ops::Deref for Reads<'_> {
    type Target = Written;

    fn deref(&self) -> &Written {
        &self.written
    }
}

impl std::ops::DerefMut for Reads<'_> {
    fn deref_mut(&mut self) -> &mut Written {
        &mut self.written
    }
}

/// Somebody who wants the session `id`. It is over once they let go of this,
/// wherever that is: also while the session is still being written down, or
/// its process started.
pub(super) struct Wanted {
    id: RunId,
    held: Arc<Held>,
    /// Gone as soon as nobody wants it.
    by: Option<Arc<()>>,
}

/// What tells whoever begins the session whether anybody still wants it.
pub(super) struct IsWanted(Weak<()>);

impl Wanted {
    pub(super) fn new(held: &Arc<Held>, id: RunId) -> (Self, IsWanted) {
        let by = Arc::new(());
        let is_wanted = IsWanted(Arc::downgrade(&by));
        let wanted = Self {
            id,
            held: held.clone(),
            by: Some(by),
        };
        (wanted, is_wanted)
    }
}

impl Drop for Wanted {
    fn drop(&mut self) {
        // It is said before the session is looked for: one that begins
        // meanwhile is found here, or finds that nobody wants it.
        if self.by.take().is_some()
            && let Some(live) = self.held.live(self.id)
        {
            self.held.lets_go_of(&live);
        }
    }
}

/// A session somebody holds. It ends when they let go of it, however they
/// do.
pub(super) struct Holds {
    live: Arc<Live>,
    wanted: Wanted,
}

impl Holds {
    pub(super) fn new(live: Arc<Live>, wanted: Wanted) -> Self {
        Self { live, wanted }
    }

    /// The session, which goes on by itself from here.
    pub(super) fn goes_on(mut self) -> Arc<Live> {
        self.wanted.by = None;
        self.live.clone()
    }
}

impl std::ops::Deref for Holds {
    type Target = Arc<Live>;

    fn deref(&self) -> &Arc<Live> {
        &self.live
    }
}

/// A host a program asked for by name and did not reach.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Unreached {
    pub(super) of: RefusedHost,
    /// When the home first heard of it, in Unix milliseconds by the store's
    /// clock.
    pub(super) at: u64,
}

/// The most hosts a program is said to have been refused.
pub(super) const MAX_REFUSED: usize = 16;

struct Known {
    /// Whether a later opening of the home speaks for its programs now. This
    /// one says nothing more.
    is_over: bool,
    owners: BTreeMap<String, Arc<Owner>>,
    live: BTreeMap<RunId, Arc<Live>>,
    /// Every session, from when it is written down until the service said that its
    /// process is gone: what runs on there writes in the program's folder, whoever has
    /// given it up.
    there: BTreeMap<RunId, There>,
    /// How often something was done to each program that a process of it may
    /// not know of: whatever it keeps may be another since, whom it is signed
    /// in as among it.
    marks: BTreeMap<String, u64>,
    /// The hosts each program did not reach, whichever of its sessions asked,
    /// the last first, and the revision of it that did not.
    refused: BTreeMap<String, (u64, Vec<Unreached>)>,
    /// The athanors that were erased here and whose disks the service was
    /// not heard to have removed.
    erased: BTreeSet<AthanorId>,
    /// Whether the service may have a folder that no program keeps.
    sweeps: bool,
    /// The disks by a name that is no athanor's which the log was told of.
    strange: BTreeSet<String>,
}

/// What is at the folder of the program that the service knows by `server`.
struct There {
    server: String,
    /// Whether it installs the program, or else is a session of it.
    installs: bool,
}

/// All of it.
pub(crate) struct Held {
    known: Mutex<Known>,
    /// Told whenever a session's end is owed to the service,
    pub(super) owes: Notify,
    /// and whenever a folder's is.
    pub(super) folders: Notify,
    /// Everybody who waits for one of those to be gone is told whenever one is.
    gone: Notify,
    /// Everybody who waits for that is told whenever a session comes to be at
    /// nothing.
    pub(super) idles: Arc<Notify>,
    pub(super) talks: Talks,
    /// The brains that wait for their next turn.
    pub(super) rests: Rests,
    /// What programs are being asked once.
    pub(super) asking: Asking,
    pub(super) resumes: Resumes,
    /// The room there is for what programs ask their providers.
    pub(super) room: Room,
    /// What they last wrote of their errors.
    pub(super) errors: Wrote,
}

/// Marks its program as it goes.
pub(super) struct Changes<'h>(&'h Held, &'h str);

impl Drop for Changes<'_> {
    fn drop(&mut self) {
        self.0.marks(self.1);
    }
}

impl Default for Held {
    fn default() -> Self {
        let known = Known {
            is_over: false,
            owners: BTreeMap::new(),
            live: BTreeMap::new(),
            there: BTreeMap::new(),
            marks: BTreeMap::new(),
            refused: BTreeMap::new(),
            erased: BTreeSet::new(),
            // What an earlier opening left is looked over once.
            sweeps: true,
            strange: BTreeSet::new(),
        };
        Self {
            known: Mutex::new(known),
            owes: Notify::new(),
            folders: Notify::new(),
            gone: Notify::new(),
            idles: Arc::default(),
            talks: Talks::default(),
            rests: Rests::default(),
            asking: Asking::default(),
            resumes: Resumes::default(),
            room: Room::default(),
            errors: Wrote::default(),
        }
    }
}

impl Held {
    fn known(&self) -> std::sync::MutexGuard<'_, Known> {
        lock(&self.known)
    }

    pub(super) fn is_over(&self) -> bool {
        self.known().is_over
    }

    /// A later opening of the home was heard of. This one is done for good.
    pub(super) fn is_taken_over(&self) {
        self.known().is_over = true;
        self.owes.notify_one();
        self.folders.notify_one();
        self.rests.looks_again();
    }

    /// The service at its start `boot` is there no more, and every session that
    /// ran on it is over with it. `is_its` says of an athanor whether its programs
    /// are at that service.
    pub(super) fn restarted(&self, boot: &str, is_its: impl Fn(AthanorId) -> bool) {
        let over: Vec<Arc<Live>> = {
            let mut known = self.known();
            let ran_on = |of: &SessionOwner| of.boot == boot && is_its(of.athanor);
            known.owners.retain(|_, owner| !ran_on(&owner.of));
            // Whatever it kept is there still, and may be nobody's.
            known.sweeps = true;
            let ran = |live: &&Arc<Live>| {
                let asked = live.asked();
                live.named.initialized() && asked.is_some_and(|it| ran_on(&it.owner.of))
            };
            known.live.values().filter(ran).cloned().collect()
        };
        over.iter().for_each(|live| live.finds(Over::RESTARTED));
        self.owes.notify_one();
        self.folders.notify_one();
    }

    /// The program `of` names, at that version and no other. One at an
    /// earlier version, or at another start of the service, is let go of.
    pub(super) fn owner(&self, of: SessionOwner) -> Arc<Owner> {
        let mut known = self.known();
        if let Some(owner) = known.owners.get(&of.server)
            && owner.of == of
        {
            return owner.clone();
        }
        let owner = Arc::new(Owner {
            of,
            synced: OnceCell::new(),
        });
        known.owners.insert(owner.of.server.clone(), owner.clone());
        owner
    }

    /// Lets go of `owner`: the service runs it no more, or never will.
    pub(super) fn drops(&self, owner: &Arc<Owner>) {
        let mut known = self.known();
        let is_it = |it: &Arc<Owner>| Arc::ptr_eq(it, owner);
        if known.owners.get(&owner.of.server).is_some_and(is_it) {
            known.owners.remove(&owner.of.server);
        }
    }

    /// Whether `owner` is still what its program runs as, and so is renewed.
    pub(super) fn has(&self, owner: &Arc<Owner>) -> bool {
        let runs = self.runs(&owner.of.server);
        runs.is_some_and(|it| Arc::ptr_eq(&it, owner))
    }

    /// The sessions whose process `owner` runs.
    pub(super) fn of_owner(&self, owner: &Arc<Owner>) -> Vec<Arc<Live>> {
        let is_its = |live: &Arc<Live>| {
            let asked = live.asked();
            asked.is_some_and(|it| Arc::ptr_eq(&it.owner, owner))
        };
        self.all().into_iter().filter(is_its).collect()
    }

    /// Every athanor something of whose programs is held here.
    pub(crate) fn athanors(&self) -> Vec<AthanorId> {
        let known = self.known();
        let live = known.live.values().map(|live| live.athanor);
        let owners = known.owners.values().map(|owner| owner.of.athanor);
        live.chain(owners).collect()
    }

    /// The version of the program `server` that the service runs, if it runs
    /// any.
    pub(super) fn runs(&self, server: &str) -> Option<Arc<Owner>> {
        self.known().owners.get(server).cloned()
    }

    /// Every version the service runs for this opening, and whether anything
    /// goes on of it.
    pub(super) fn owners(&self) -> Vec<(Arc<Owner>, bool)> {
        let known = self.known();
        let goes_on = |owner: &Arc<Owner>| {
            let its = |live: &Arc<Live>| {
                live.server == owner.of.server
                    && live.epoch == owner.of.epoch
                    && live.over().is_none()
            };
            known.live.values().any(its)
        };
        let owners = known.owners.values();
        owners.map(|it| (it.clone(), goes_on(it))).collect()
    }

    /// The session `live` was written down. One that nobody wants any more is
    /// over.
    pub(super) fn begins(&self, live: Arc<Live>, is_wanted: &IsWanted) {
        if live.changes_it() {
            self.marks(&live.server);
        }
        let there = There {
            server: live.server.clone(),
            installs: live.apart,
        };
        self.known().there.insert(live.id, there);
        self.known().live.insert(live.id, live.clone());
        if is_wanted.0.strong_count() == 0 {
            self.lets_go_of(&live);
        }
    }

    /// Nobody wants `live` any more: it is over, unless it was before, and
    /// its end is owed to its rows and to the service.
    fn lets_go_of(&self, live: &Live) {
        if live.over().is_none() {
            live.finds(Over::CLOSED);
            self.owes.notify_one();
        }
    }

    /// Something was done to the program `server`: somebody came to a terminal
    /// of it or left it, typed there or was shown something, changed it, had its
    /// folder emptied, or had it update itself or forget a session.
    pub(super) fn marks(&self, server: &str) {
        *self.known().marks.entry(server.to_owned()).or_default() += 1;
    }

    /// The mark of the program `server`. A process that began at another one
    /// may not be as one that begins now.
    pub(super) fn mark(&self, server: &str) -> u64 {
        self.known().marks.get(server).copied().unwrap_or_default()
    }

    /// Something is about to be done to the program `server`. It is marked
    /// once this goes, however whoever does it stops waiting.
    pub(super) fn changes<'h>(&'h self, server: &'h str) -> Changes<'h> {
        Changes(self, server)
    }

    /// The process of `live` was refused `hosts` so far, as was heard at `now`.
    /// Of a session that is over nothing is news, and neither is what a program
    /// was refused as it was before it was changed.
    pub(super) fn refuses(&self, live: &Live, hosts: Vec<RefusedHost>, now: u64) {
        let mut known = self.known();
        let heard = live.refused.fetch_max(hosts.len(), Ordering::Relaxed);
        if hosts.len() <= heard || live.over().is_some() {
            return;
        }
        let kept = known.refused.entry(live.server.clone()).or_default();
        if kept.0 > live.revision {
            return;
        }
        if kept.0 < live.revision {
            *kept = (live.revision, Vec::new());
        }
        let kept = &mut kept.1;
        for of in hosts.into_iter().skip(heard) {
            if kept.iter().all(|it| it.of.host != of.host) {
                kept.insert(0, Unreached { of, at: now });
            }
        }
        kept.truncate(MAX_REFUSED);
    }

    /// The hosts the program `server` was refused as it is at `revision`, the
    /// last first.
    pub(super) fn refused(&self, server: &str, revision: u64) -> Vec<Unreached> {
        let known = self.known();
        let kept = known.refused.get(server);
        let kept = kept.filter(|(of, _)| *of == revision);
        kept.map(|(_, hosts)| hosts.clone()).unwrap_or_default()
    }

    /// The program `server` is another from here on, or gone: what it was
    /// refused says nothing of it.
    pub(super) fn forgets(&self, server: &str) {
        self.known().refused.remove(server);
    }

    pub(crate) fn live(&self, id: RunId) -> Option<Arc<Live>> {
        self.known().live.get(&id).cloned()
    }

    pub(super) fn all(&self) -> Vec<Arc<Live>> {
        self.known().live.values().cloned().collect()
    }

    /// Whether the program `server` is being installed, or brought up to date. An
    /// opening of the home that is over left nothing that goes on: the service ends
    /// what runs for one as it greets the next.
    pub(super) fn installs(&self, server: &str) -> bool {
        let known = self.known();
        let mut there = known.there.values();
        there.any(|it| it.installs && it.server == server)
    }

    /// Those of them that are over, whose process the service was not heard to have
    /// ended.
    pub(super) fn leaving(&self) -> Vec<RunId> {
        let known = self.known();
        let over = known.there.keys().copied();
        over.filter(|id| !known.live.contains_key(id)).collect()
    }

    /// The process of the session `id` is gone, or there never was one. True where it
    /// installed a program.
    pub(super) fn is_gone(&self, id: RunId) -> bool {
        let gone = self.known().there.remove(&id);
        if gone.is_some() {
            self.gone.notify_waiters();
        }
        gone.is_some_and(|it| it.installs)
    }

    /// Waits until the process of the session `id`, which installed a program, is gone.
    pub(super) async fn until_gone(&self, id: RunId) {
        self.until(|there| !there.contains_key(&id)).await;
    }

    /// Waits until nothing of the program `server` runs but what installs it.
    pub(super) async fn until_alone(&self, server: &str) {
        let is_its = |it: &There| !it.installs && it.server == server;
        self.until(|there| !there.values().any(is_its)).await;
    }

    async fn until(&self, is_so: impl Fn(&BTreeMap<RunId, There>) -> bool) {
        loop {
            let mut told = pin!(self.gone.notified());
            // It is heard from here on.
            told.as_mut().enable();
            if is_so(&self.known().there) {
                return;
            }
            told.await;
        }
    }

    /// Each terminal that goes on at which somebody signs in to the program
    /// `server`.
    pub(super) fn signs_in(&self, server: &str) -> Vec<Arc<Live>> {
        let is_it = |live: &Arc<Live>| {
            live.server == server && live.argv == [SIGN_IN_WORD] && live.over().is_none()
        };
        let mut all = self.all();
        all.retain(is_it);
        all
    }

    /// The session that goes on of the program `server` under `key`.
    pub(super) fn of_key(&self, server: &str, key: &str) -> Option<Arc<Live>> {
        let known = self.known();
        let is_it = |live: &&Arc<Live>| {
            live.server == server && live.process_key == key && live.over().is_none()
        };
        known.live.values().find(is_it).cloned()
    }

    /// The rows say that the session `id` ended so.
    pub(super) fn ended(&self, id: RunId, over: Over) {
        let live = self.known().live.remove(&id);
        self.resumes.forgets(id);
        if let Some(live) = live {
            if live.changes_it() {
                self.marks(&live.server);
            }
            live.finds(over);
        }
        self.owes.notify_one();
    }

    /// Does `what` with the sessions of the program `server` that are at
    /// nothing: its brains that only rest, and its process as a server of
    /// tools while nobody uses that. None of them comes to be at anything
    /// before that is done.
    fn with_idle<T>(&self, server: &str, what: impl FnOnce(&BTreeMap<RunId, Arc<Live>>) -> T) -> T {
        self.rests.with_idle(server, |mut idle| {
            self.talks.with_idle(server, |talk| {
                idle.extend(talk.map(|live| (live.id, live.clone())));
                what(&idle)
            })
        })
    }

    /// The sessions of the program `server` that are at nothing just now.
    pub(super) fn idle(&self, server: &str) -> BTreeSet<RunId> {
        self.with_idle(server, |idle| idle.keys().copied().collect())
    }

    /// Finds that all of `open`, sessions of the program `server`, ended as
    /// `over` says, if each is at nothing. False where one is not: none ends
    /// then.
    pub(super) fn ends_idle(&self, server: &str, open: &[RunId], over: &Over) -> bool {
        let is_done = self.with_idle(server, |idle| {
            let all: Option<Vec<_>> = open.iter().map(|id| idle.get(id)).collect();
            let ends = |all: Vec<&Arc<Live>>| {
                all.iter().for_each(|it| it.finds_heard_out(over.clone()));
            };
            all.map(ends).is_some()
        });
        if is_done {
            self.owes.notify_one();
        }
        is_done
    }

    /// The place of the program `server`'s process as a server of tools.
    pub(super) fn talk(&self, server: &str) -> Arc<Slot> {
        self.talks.of(server)
    }

    /// A program keeps a folder no more.
    pub(super) fn left_a_folder(&self) {
        self.sweeps_again();
        self.folders.notify_one();
    }

    /// Something of it was not done, and is asked for again in its time.
    pub(super) fn sweeps_again(&self) {
        self.known().sweeps = true;
    }

    /// Whether the service's folders are to be looked over, from now on
    /// until something is owed again.
    pub(super) fn takes_sweep(&self) -> bool {
        std::mem::take(&mut self.known().sweeps)
    }

    pub(crate) fn erases(&self, athanor: AthanorId) {
        self.known().erased.insert(athanor);
        self.errors.is_erased(athanor);
        self.left_a_folder();
    }

    pub(super) fn erased(&self) -> Vec<AthanorId> {
        self.known().erased.iter().copied().collect()
    }

    /// Whether the log is to be told of the disk `name`, which is no athanor's.
    pub(super) fn is_news(&self, name: &str) -> bool {
        self.known().strange.insert(name.to_owned())
    }

    pub(super) fn is_removed(&self, athanor: AthanorId) {
        self.known().erased.remove(&athanor);
    }
}

#[cfg(test)]
pub(super) mod tests {
    use prima::PersonId;

    use super::*;
    use crate::locus::backends::answer::HostReason;

    pub(in crate::programs) fn person(n: u8) -> PersonId {
        PersonId::mint(1, [n; 10])
    }

    /// The session `n`, of a program of `whose` that has no other.
    pub(in crate::programs) fn live(n: u8, whose: PersonId, way: Way, is_shown: bool) -> Arc<Live> {
        Arc::new(Live::new(New {
            id: RunId::mint(1, [n; 10]),
            athanor: AthanorId::mint(1, [n; 10]),
            person: whose,
            server: format!("prg_{n}"),
            epoch: 1,
            revision: 1,
            way,
            is_shown,
            loads_packs: false,
            apart: false,
            once: false,
            unheard: false,
            asks: Vec::new(),
            folder: None,
            process_key: "one".to_owned(),
            argv: Vec::new(),
            size: None,
            now: 1,
            right: Token::default(),
        }))
    }

    impl Live {
        /// What its process writes was read as far as `written`.
        pub(in crate::programs) fn was_read(&self, written: Written) {
            *self.reader.try_lock().unwrap() = Some(written);
        }
    }

    /// Two sessions that were refused more hosts together than are kept do not
    /// bring back what was let go of, however often each says its own.
    #[test]
    fn a_refused_host_is_heard_of_once() {
        let held = Held::default();
        let said = |live: &Live, n: usize| -> Vec<RefusedHost> {
            let named = |at| RefusedHost {
                host: format!("h{at}.{}.example", live.id),
                reason: HostReason::NotNamed,
            };
            (0..n).map(named).collect()
        };
        let one = live(1, person(1), Way::Mcp, false);
        let mut other = live(2, person(1), Way::Terminal, false);
        Arc::get_mut(&mut other).unwrap().server = one.server.clone();
        for (at, (live, n)) in [(&one, 10), (&other, 9), (&one, 10), (&other, 10)]
            .into_iter()
            .enumerate()
        {
            held.refuses(live, said(live, n), at as u64);
        }
        let kept = held.refused(&one.server, 1);
        assert_eq!(kept.len(), MAX_REFUSED);
        assert_eq!((&kept[0].of, kept[0].at), (&said(&other, 10)[9], 3));
        assert_eq!(kept[9].of, said(&other, 1)[0]);
        assert_eq!(kept[10].of, said(&one, 10)[9]);
        // What one that is over says late is of the program as it was.
        held.forgets(&one.server);
        one.finds(Over::CHANGED);
        held.refuses(&one, said(&one, 11), 5);
        assert!(held.refused(&one.server, 1).is_empty());
    }

    /// What a program was refused is of it as it was defined then, whichever of
    /// the change and the word of it is heard first.
    #[test]
    fn a_refused_host_is_of_the_program_as_it_was_then() {
        let held = Held::default();
        let refused = |host: &str| RefusedHost {
            host: host.to_owned(),
            reason: HostReason::NotNamed,
        };
        let hosts = |revision| {
            let kept = held.refused("prg_1", revision).into_iter();
            kept.map(|it| it.of.host).collect::<Vec<_>>()
        };
        let was = live(1, person(1), Way::Terminal, false);
        let mut now = live(2, person(1), Way::Terminal, false);
        let of = Arc::get_mut(&mut now).unwrap();
        (of.server, of.revision) = (was.server.clone(), 2);
        held.refuses(&was, vec![refused("a.example")], 1);
        assert_eq!(hosts(1), ["a.example"]);
        assert!(hosts(2).is_empty());
        held.refuses(&now, vec![refused("b.example")], 2);
        held.refuses(&was, vec![refused("a.example"), refused("c.example")], 3);
        assert_eq!(hosts(2), ["b.example"]);
        assert!(hosts(1).is_empty());
    }

    /// The writer may be done with a session before or after whoever asked
    /// for it lets go. Either way it is over, and whose end stands is owed.
    #[tokio::test]
    async fn a_session_that_is_let_go_of_is_over_however_it_crosses_its_beginning() {
        let held = Arc::new(Held::default());
        for (nth, is_late) in [(1, false), (2, true)] {
            let live = live(nth, person(1), Way::Brain, false);
            let (wanted, is_wanted) = Wanted::new(&held, live.id);
            if is_late {
                drop(wanted);
                held.begins(live.clone(), &is_wanted);
            } else {
                held.begins(live.clone(), &is_wanted);
                assert_eq!(live.over(), None);
                drop(wanted);
            }
            assert_eq!(live.over(), Some(&Over::CLOSED), "late: {is_late}");
            held.owes.notified().await;
        }
        // One that goes on by itself is let go of by nobody.
        let live = live(3, person(1), Way::Brain, false);
        let (wanted, is_wanted) = Wanted::new(&held, live.id);
        held.begins(live.clone(), &is_wanted);
        drop(Holds::new(live.clone(), wanted).goes_on());
        assert_eq!(live.over(), None);
    }
}
