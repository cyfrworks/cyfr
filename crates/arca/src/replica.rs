// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home that is kept in its group's object storage as well as on this disk,
//! so that another node can have it, all but what it committed last.
//!
//! What the storage has is a copy of the file, a log of what was committed
//! since, and every blob that a row there refers to. One record says whose the
//! home is and which of all this is it (`claim`). An opening writes that
//! record before anything else, and again and again after:
//!
//! - `ship` reads what was committed from the journal, in the writer's turn,
//!   sends it, and then has the record name it. That is the acknowledgment.
//! - `base` has the log not grow for ever: it makes a new copy beside all
//!   that, and deletes what nothing refers to any more.
//! - `standing` ends the opening once either has gone wrong for too long.
//! - `pull` is the way back: the file as the record has it.
//!
//! The file on this disk has nothing that is not acknowledged: what is
//! committed is in its journal until then (`Engine::fold`). So an opening that
//! follows one that was killed sends what is in the journal, and the log goes
//! on without a copy.

mod base;
mod bucket;
mod claim;
mod journal;
mod pull;
mod segment;
mod ship;
mod standing;
#[cfg(test)]
mod tests;

use std::fs::File;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::thread;
use std::time::{Duration, Instant};

use prima::{Generation, Mark};
use tokio::sync::oneshot;

use crate::blob::Depot;
use crate::db::{Db, Site};
use crate::disk;
use crate::engine::{Machine, read_lease};
use crate::error::StoreError;
use crate::guard::Names;
use crate::lease::{self, Lease};
use crate::objects::Object;
use crate::open::{self, Terms};
use crate::store::{LeaseLost, OpenError, WallTime, Workers};
use base::Copier;
use bucket::{Bucket, If, Put, blob_place, mark};
use claim::{Base, Found, Held, Place, Record, Right, SERVING_BYTES, Unwritten};
use ship::Shipper;
use standing::Standing;

pub(crate) use base::REPAIR;
pub(crate) use journal::Tail;
pub(crate) use pull::PULLED;
pub(crate) use ship::Read;

/// How a home that is kept in object storage as well reaches it, and who opens
/// the home.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Replica {
    /// Where whoever started the home relays to the storage.
    pub socket: PathBuf,
    /// The node this is.
    pub node: String,
    /// The node that may take the home over from this one.
    pub standby: Option<String>,
    /// The version of the claim that was left as it is for so long that this
    /// node, which stands by, may take the home over. It does so in the place
    /// of that version and of no other.
    pub takeover: Option<String>,
}

/// How often each thing is done.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Pace {
    /// How long after something was sent the next is.
    pub(crate) ship: Duration,
    /// How long the claim is left as it is while nothing is.
    pub(crate) beat: Duration,
    /// How long after something that failed it is tried again.
    pub(crate) again: Duration,
    /// How often it is looked whether a copy is due.
    pub(crate) look: Duration,
}

impl Pace {
    pub(crate) const HOME: Self = Self {
        ship: Duration::from_secs(1),
        beat: Duration::from_secs(5),
        again: Duration::from_millis(250),
        look: Duration::from_secs(60),
    };
}

/// How long an opening tries to have the claim, and one that closes to have
/// all it committed acknowledged.
const SETTLES_WITHIN: Duration = Duration::from_secs(10);

/// What is there of a home that opens by its claim alone.
const MARK: &str = "replicated";

/// Whether the home in `place` was ever claimed: one that is opened without
/// its claim then is one that two nodes may have.
pub(crate) fn is_marked(place: &Path) -> std::io::Result<bool> {
    disk::is_there(&place.join(MARK))
}

/// What the writer's side is to whoever sends and copies.
struct Home {
    workers: Arc<Workers>,
    depot: Arc<Depot>,
    journal: PathBuf,
    /// The home's file. It is closed after every connection to it is: SQLite's
    /// locks of it are this process's, and go with the first handle that does.
    file: Arc<File>,
}

impl Home {
    /// How many bytes its file has.
    fn size(&self) -> u64 {
        self.file.metadata().map_or(0, |file| file.len())
    }
}

/// What a home that is kept in object storage has to do there by itself: a copy
/// now and then, by which what was erased from it goes, and a day later what
/// was too young to go with that.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Upkeep {
    /// Whether it is at that, or is about to be: it is not to be closed then.
    pub goes_on: bool,
    /// When it is to be at that next. It stays the same until it was, and is
    /// past where it is to be now.
    pub due: WallTime,
}

/// The size of a home's claim and how recently it named a whole copy.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CopyStatus {
    /// Bytes of the current claim's canonical JSON.
    pub claim_bytes: usize,
    /// The home needs a new copy before serving above this size.
    pub serving_limit_bytes: usize,
    /// When the claim's current copy was made.
    pub last_copy_at: Option<WallTime>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct MadeCopy {
    base: Base,
    /// Where a snapshot reaches that the journal did not have to send.
    at: Option<Place>,
}

/// What each waits for of the others.
#[derive(Default)]
struct Signals {
    /// The writer's side, once it is there.
    home: Option<Arc<Home>>,
    /// All that is committed is to be sent, the lease's own too.
    sends: bool,
    /// The journal is to be folded once all of it is acknowledged, and whether
    /// that is not to wait for a moment at which nobody writes.
    folds: bool,
    presses: bool,
    /// Where the log was as the journal was last folded whole. The home's file
    /// has all of it up to there, and perhaps some that came after.
    folded: Option<Place>,
    /// A copy that is whole, for the record to name.
    base: Option<MadeCopy>,
    /// Whether a copy is being made, or what is there is being looked through.
    tends: bool,
    /// When what is there is to be looked through again, in Unix milliseconds:
    /// something is to go that was too young for it.
    sweeps_at: Option<u64>,
    /// When what failed is to be tried again by a home that closes until then.
    put_off: Option<u64>,
    /// Who waits for the last of it, where the home is to be let go of.
    closes: Option<oneshot::Sender<Result<(), LeaseLost>>>,
    /// Whether nobody sends any more.
    is_over: bool,
}

/// What every part of an opening knows of its claim.
pub(crate) struct Shared {
    pub(crate) standing: Standing,
    machine: Arc<dyn Machine>,
    pace: Pace,
    bucket: Bucket,
    /// The record, as it was last written.
    record: Mutex<Record>,
    signals: Mutex<Signals>,
    changed: Condvar,
    /// How many marks were given out.
    marks: AtomicU64,
    /// When the opening began, in Unix milliseconds.
    began: u64,
    ended: Arc<AtomicBool>,
}

fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    // Nothing panics while it holds one of these.
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Shared {
    /// Fails once the home is not this opening's.
    pub(crate) fn holds(&self) -> Result<(), LeaseLost> {
        self.standing.holds(self.machine.boot_ms())
    }

    /// Tells the others of a change.
    fn signals<T>(&self, change: impl FnOnce(&mut Signals) -> T) -> T {
        let done = change(&mut lock(&self.signals));
        self.changed.notify_all();
        done
    }

    /// Waits until `is_so`, or for `wait`, or until the opening ends. It says
    /// which.
    fn waits(&self, wait: Duration, mut is_so: impl FnMut(&Signals) -> bool) -> bool {
        let until = Instant::now() + wait;
        let mut signals = lock(&self.signals);
        loop {
            if self.has_ended() {
                return false;
            }
            if is_so(&signals) {
                return true;
            }
            let Some(left) = until.checked_duration_since(Instant::now()) else {
                return false;
            };
            let woken = self.changed.wait_timeout(signals, left);
            signals = woken.unwrap_or_else(PoisonError::into_inner).0;
        }
    }

    fn has_ended(&self) -> bool {
        self.ended.load(Ordering::SeqCst)
    }

    fn home(&self) -> Option<Arc<Home>> {
        lock(&self.signals).home.clone()
    }

    fn record(&self) -> Record {
        lock(&self.record).clone()
    }

    pub(crate) fn copy_status(&self) -> CopyStatus {
        let record = lock(&self.record);
        CopyStatus {
            claim_bytes: record.bytes(),
            serving_limit_bytes: SERVING_BYTES,
            last_copy_at: record.base.map(|base| WallTime(base.made_at)),
        }
    }

    /// A mark that nothing was ever put there with, and that is greater than
    /// every one before.
    fn mark(&self) -> String {
        let count = self.marks.fetch_add(1, Ordering::Relaxed);
        mark(lock(&self.record).generation.get(), count)
    }

    /// Where the bytes of a blob are put, this once.
    fn blob_key(&self, object: &Object) -> String {
        blob_place(object) + &self.mark()
    }

    pub(crate) fn upkeep(&self) -> Upkeep {
        let size = self.home().map_or(0, |home| home.size());
        let record = self.record();
        // One that is due now has been since the last, or since there is none.
        let last = record.base.map_or(self.began, |base| base.made_at);
        let copies = base::due(&record, size).unwrap_or(last);
        let signals = lock(&self.signals);
        let next = signals.sweeps_at.map_or(copies, |at| at.min(copies));
        Upkeep {
            goes_on: signals.tends,
            due: WallTime(signals.put_off.unwrap_or(next)),
        }
    }

    /// Something is committed now, which has its time from here on.
    pub(crate) fn commits(&self, now: u64, counts: bool) {
        if self.standing.commits(now, counts) {
            self.signals(|_| ());
        }
    }

    /// Asks for the journal to be folded once all of it is acknowledged.
    pub(crate) fn asks_for_a_fold(&self) {
        self.signals(|signals| signals.folds = true);
    }

    /// The journal is folded whole, all of which is acknowledged. The writer
    /// says so, before the next commit.
    pub(crate) fn folded(&self) {
        let at = self.record().at;
        self.signals(|signals| {
            (signals.folds, signals.presses, signals.folded) = (false, false, at)
        });
    }

    /// Has the storage have the bytes of a blob, of which there is a row by
    /// now and that nobody published yet: so no row that is acknowledged is
    /// ever of a blob that is not there.
    pub(crate) fn keeps(&self, object: &Object, bytes: &[u8]) -> Result<(), StoreError> {
        let (key, until) = (self.blob_key(object), Instant::now() + SETTLES_WITHIN);
        while !self.has_ended() && self.holds().is_ok() {
            match self.bucket.put(&key, bytes, If::Any) {
                Put::Done(_) => return Ok(()),
                Put::Unmet | Put::Unknown if Instant::now() >= until => break,
                Put::Unmet | Put::Unknown => thread::sleep(self.pace.again),
            }
        }
        Err(StoreError::Unavailable)
    }

    /// Has all that was committed before this be sent, and says whether it is
    /// acknowledged within `wait`.
    #[cfg(feature = "testkit")]
    pub(crate) fn ships(&self, wait: Duration) -> bool {
        let made = self.standing.made();
        self.signals(|signals| signals.sends = true);
        let until = Instant::now() + wait;
        while !self.standing.has(made) && Instant::now() < until && !self.has_ended() {
            thread::sleep(Duration::from_millis(1));
        }
        self.standing.has(made)
    }

    /// Sends what is left and lets go of the claim. It answers whether all of
    /// it is acknowledged.
    pub(crate) async fn closes(&self) -> Result<(), LeaseLost> {
        let (to, closed) = oneshot::channel();
        self.signals(|signals| signals.closes = (!signals.is_over).then_some(to));
        let lost = || self.holds().err().unwrap_or(LeaseLost::Unshipped);
        closed.await.unwrap_or_else(|_| Err(lost()))
    }
}

/// The claim of one opening, and the threads that keep it. They end with this.
pub(crate) struct Kept {
    pub(crate) shared: Arc<Shared>,
    threads: Vec<thread::JoinHandle<()>>,
}

impl Kept {
    /// Has what is written from here on be sent, by the writer among
    /// `workers`. What an opening did before is in the journal, and is the
    /// first of it.
    pub(crate) fn begins(
        &mut self,
        place: &Path,
        workers: Arc<Workers>,
        depot: Arc<Depot>,
        file: Arc<File>,
    ) -> std::io::Result<()> {
        let home = Home {
            workers,
            depot,
            journal: place.join("home.db-wal"),
            file,
        };
        let shared = &self.shared;
        shared.commits(shared.machine.boot_ms(), true);
        shared.signals(|signals| (signals.home, signals.tends) = (Some(Arc::new(home)), true));
        let copier = Copier::new(shared.clone());
        self.threads
            .push(spawn("arca-copies", move || copier.run())?);
        Ok(())
    }

    /// Has whoever waits for an answer from outside stop.
    pub(crate) fn stops(&self) {
        self.shared.ended.store(true, Ordering::SeqCst);
        self.shared.signals(|_| ());
    }

    /// Answers once nothing of it goes on.
    pub(crate) fn end(&mut self) {
        self.stops();
        for thread in self.threads.drain(..) {
            let _ = thread.join();
        }
        self.shared.signals(|signals| signals.home = None);
    }
}

impl Drop for Kept {
    fn drop(&mut self) {
        self.end();
    }
}

fn spawn(
    name: &str,
    work: impl FnOnce() + Send + 'static,
) -> std::io::Result<thread::JoinHandle<()>> {
    thread::Builder::new().name(name.to_owned()).spawn(work)
}

/// How far a home's file is, by the generation and the fence of its lease:
/// each commit writes a greater one, so of two files of one home the greater
/// has more of it.
type Reached = Option<(u64, u64)>;

fn reached(lease: Option<&Lease>) -> Reached {
    lease.map(|lease| (lease.generation.map_or(0, Generation::get), lease.fence))
}

/// Whether the log goes on from the home's file at `path`, of which `found` is
/// what it says with its journal, or a copy is to be made before it does.
///
/// It does where the file by itself, without the journal, has nothing that is
/// not acknowledged: all else is in the journal then, and is sent from there.
/// A file that has less than was acknowledged is refused.
fn goes_on(path: &Path, found: &open::Found, record: &Record) -> Result<bool, OpenError> {
    // What was put back from a snapshot is another history.
    let Some(at) = record.at.filter(|_| found.marker.is_none()) else {
        return Ok(false);
    };
    let at = Some((at.generation.get(), at.fence));
    if reached(Some(&found.lease)) < at {
        return Err(OpenError::Behind);
    }
    let alone = Db::open(Site::Still(path), Arc::new(Names::of(&[])));
    // One that was killed as it was first folded may have no table yet, or be
    // of two minds. Of that nothing is taken for known.
    let alone = alone.and_then(|db| read_lease(&db));
    Ok(alone.is_ok_and(|lease| reached(lease.as_ref()) <= at))
}

/// Tries `once` again and again until it comes to something, for as long as an
/// opening may.
fn settles<T>(pace: Pace, mut once: impl FnMut() -> Option<T>) -> Result<T, OpenError> {
    let until = Instant::now() + SETTLES_WITHIN;
    loop {
        if let Some(came) = once() {
            return Ok(came);
        }
        if Instant::now() >= until {
            return Err(OpenError::Unreached);
        }
        thread::sleep(pace.again);
    }
}

/// Claims the home in `place` for an opening of `replica`'s node, which has
/// the lock of its folder, and answers the generation it is to have. Nothing
/// of the home's file is changed, but where this node has none, or an old one
/// of a home that is only now to be its own: then it is what the storage has.
pub(crate) fn claims(
    place: &Path,
    terms: &Terms<'_>,
    names: &Arc<Names>,
    replica: &Replica,
) -> Result<(Kept, Generation), OpenError> {
    if !terms.serves {
        // A restore that is declared here is found before anybody else is asked:
        // where the home is this node's to have back, what the storage has would
        // take the place of what was restored.
        let path = place.join("home.db");
        open::seen(&path, open::site(&path), names, terms, |_| Ok(()))?;
    }
    let until = Instant::now() + SETTLES_WITHIN;
    loop {
        // Somebody wrote the claim since it was read. It may have been this
        // node's own last opening, which was killed as it did: so whose the home
        // is, and what is there of it, is for the claim to say that is there now.
        if let Some(claimed) = claims_once(place, terms, names, replica)? {
            return Ok(claimed);
        }
        if Instant::now() >= until {
            return Err(OpenError::Unreached);
        }
    }
}

/// The same, or none where another claim was there by the time it was written.
fn claims_once(
    place: &Path,
    terms: &Terms<'_>,
    names: &Arc<Names>,
    replica: &Replica,
) -> Result<Option<(Kept, Generation)>, OpenError> {
    let unwritable = |why| terms.unwritable(why);
    let path = place.join("home.db");
    let ended = Arc::<AtomicBool>::default();
    let bucket = Bucket::new(replica.socket.clone(), ended.clone());
    let found = settles(terms.pace, || match claim::find(&bucket) {
        Found::Unknown => None,
        found => Some(found),
    })?;
    let (found, version) = match found {
        Found::There(record, version) => (Some(*record), Some(version)),
        // A home that was claimed once has a claim, wherever it is kept.
        Found::Missing if !is_marked(place).map_err(unwritable)? => (None, None),
        Found::Missing | Found::Damaged | Found::Unknown => return Err(OpenError::Unrestorable),
    };
    let reaches = |mark| lease::reaches(mark, terms.floor).map_err(OpenError::from);
    // Of its openings alone: a claim does not say what was taken away in them.
    let has_opened = |last: Generation| {
        let floor = terms.floor.unwrap_or(Mark::of(last));
        reaches(Some(Mark {
            generation: last,
            ..floor
        }))
    };
    let mut goes_on = false;
    let file = if let Some(record) = &found {
        if record.home != terms.home {
            return Err(OpenError::AnotherHome);
        }
        let version = version.as_deref().unwrap_or_default();
        let right = record.right(replica, version).ok_or(OpenError::Elsewhere)?;
        let has_file = path.metadata().is_ok_and(|file| file.len() > 0);
        // One that is new has nothing to have back. Of any other what is not here
        // is there, or is lost.
        let pulls = right != Right::Owns || !has_file && !record.fresh;
        if right != Right::Owns {
            // What was put back here, and declared, is not written over by what
            // another node hands on: whoever did both decides between the two.
            let here = open::seen(&path, open::site(&path), names, terms, |_| Ok(()))?;
            if here.is_some_and(|here| here.marker.is_some()) {
                return Err(OpenError::RestoreDeclared);
            }
        }
        // Of what the storage has, before it is put here, and of what is here.
        let fits = |file: Option<&open::Found>| {
            if file.is_some_and(|file| file.marker.is_some()) {
                return Ok(());
            }
            // The storage may have been put back itself, and then says too
            // little, and so may the file. One that has all that was ever
            // acknowledged and no more is what another node would have too: of
            // the opening that was served last there may be nothing in it.
            // It is an old one all the same where it is of before authority was
            // taken away: nobody has that back for want of what was lost.
            has_opened(record.generation)?;
            let lease = file.map(|file| &file.lease);
            let is_at = |at: Place| reached(lease) == Some((at.generation.get(), at.fence));
            let mut mark = file.and_then(open::Found::mark);
            if record.at.is_some_and(is_at) {
                mark = mark.map(|mark| Mark {
                    generation: record.generation,
                    ..mark
                });
            }
            reaches(mark)
        };
        if pulls {
            // Nothing is asked for that is less than was served.
            has_opened(record.generation)?;
            pull::pull(place, terms, names, (&bucket, record), fits)?;
        }
        let file = open::seen(&path, open::site(&path), names, terms, fits)?;
        match &file {
            Some(file) => goes_on = self::goes_on(&path, file, record)?,
            None if record.at.is_some() => return Err(OpenError::Behind),
            None if !record.fresh => return Err(OpenError::Unrestorable),
            None => {}
        }
        file
    } else {
        open::fit(&path, open::site(&path), names, terms, true)?;
        open::seen(&path, open::site(&path), names, terms, |_| Ok(()))?
    };
    let row = file.as_ref().and_then(|file| file.lease.generation);
    let last = found.as_ref().map(|record| record.generation);
    let floor = terms.floor.map(|floor| floor.generation);
    let generation = lease::after(row.max(floor).max(last))?;
    let next = match &found {
        Some(record) if goes_on => record.opened(replica, generation),
        _ => Record::enrolled(terms.home, replica, generation, file.is_none()),
    };
    let needs_copy = goes_on
        && found
            .as_ref()
            .is_some_and(|record| record.bytes() > SERVING_BYTES);
    let mut held = Held::new(
        bucket.clone(),
        found.unwrap_or_else(|| next.clone()),
        version,
    );
    let began = settles(terms.pace, || {
        match held.write(next.clone(), terms.machine.boot_ms()) {
            Ok(began) => Some(Ok(Some(began))),
            Err(Unwritten::Lost) => Some(Ok(None)),
            Err(Unwritten::Unsettled) => None,
            Err(Unwritten::TooLarge) => Some(Err(OpenError::ClaimTooLarge)),
        }
    })??;
    let Some(began) = began else {
        return Ok(None);
    };
    drop(disk::file(&place.join(MARK)).map_err(unwritable)?);
    disk::settle(place).map_err(unwritable)?;

    let shared = Arc::new(Shared {
        standing: Standing::new(began),
        machine: terms.machine.clone(),
        pace: terms.pace,
        bucket,
        record: Mutex::new(held.record.clone()),
        signals: Mutex::default(),
        changed: Condvar::new(),
        marks: AtomicU64::new(0),
        began: terms.machine.wall().0,
        ended,
    });
    let mut kept = Kept {
        shared: shared.clone(),
        threads: Vec::new(),
    };
    // From here on the claim is written again and again, however long the
    // opening takes.
    let shipper = Shipper::new(shared.clone(), held);
    let ships = spawn("arca-ships", move || shipper.run()).map_err(unwritable)?;
    kept.threads.push(ships);
    if needs_copy || shared.copy_status().claim_bytes > SERVING_BYTES {
        Copier::new(shared).repair(place, names)?;
    }
    Ok(Some((kept, generation)))
}
