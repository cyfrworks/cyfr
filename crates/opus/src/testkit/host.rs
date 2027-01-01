// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a run reaches, as a test has it: files in memory, and the operations
//! a manifest is said to name.

use std::collections::{BTreeMap, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::{AthanorTx, Lane, Quota, ScopedRead as _, Store};
use compendium::Runnable;
use prima::digest::Digest;
use prima::json::object;
use prima::task::BoxFuture;
use prima::{AthanorId, EntryRef, OpName, PersonId, Refusal, RunId, ScopeId, ScopeSet, ThreadId};
use tokio::sync::Semaphore;

use crate::core::storage::Act;
use crate::files::asks::Was;
use crate::files::run::Kept;
use crate::host::storage::{By, Found, NotBrought, Puts, Room, Tree};
use crate::host::tools::Declares;
use crate::places::Places;
use crate::runs::NewRun;
use crate::{Opus, Origin};

#[derive(Clone)]
struct Paper {
    bytes: Vec<u8>,
    drew_on: ScopeSet,
    revision: u64,
}

impl Paper {
    /// One that was written now: no two are of one revision.
    fn new(bytes: Vec<u8>, drew_on: ScopeSet) -> Self {
        static LAST: AtomicU64 = AtomicU64::new(0);
        let revision = LAST.fetch_add(1, Ordering::Relaxed) + 1;
        Self {
            bytes,
            drew_on,
            revision,
        }
    }
}

/// Whose file it is, and its path.
type At = (AthanorId, String);
type Shelf = BTreeMap<At, Paper>;

/// The athanor whose rows these are.
fn own(rows: &AthanorTx<'_, '_>) -> AthanorId {
    match rows.scope() {
        ScopeId::Athanor(own) => own,
        scope => unreachable!("{scope} is no athanor"),
    }
}

/// The files of a test's people, kept in memory. Each act is performed in a
/// transaction of the home's writer, which the attempt has to enter. Clones
/// are the same files.
#[derive(Clone)]
pub struct Papers {
    store: Store,
    shelf: Arc<Mutex<Shelf>>,
    /// What the next acts are refused with, in order: each once it was
    /// allowed, and as it is done.
    refuses: Arc<Mutex<VecDeque<Refusal>>>,
    /// Given, each act waits to be let go before it is performed.
    held: Option<Arc<Semaphore>>,
    /// How many acts were asked for.
    asked: Arc<Mutex<Vec<String>>>,
    /// What is saved right after somebody was shown what is there, and whether that
    /// is another each time.
    saved: Arc<Mutex<Option<(At, Paper)>>>,
    changes: Arc<AtomicBool>,
    /// How often what is there was read for a card.
    shown: Arc<AtomicU64>,
}

pub(super) fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Papers {
    pub fn new(store: &Store) -> Self {
        Self {
            store: store.clone(),
            shelf: Arc::default(),
            refuses: Arc::default(),
            held: None,
            asked: Arc::default(),
            saved: Arc::default(),
            changes: Arc::default(),
            shown: Arc::default(),
        }
    }

    /// Each act waits, once it was allowed, until `release` lets it go.
    pub fn holding(mut self) -> Self {
        self.held = Some(Arc::new(Semaphore::new(0)));
        self
    }

    pub fn release(&self) {
        if let Some(held) = &self.held {
            held.add_permits(1);
        }
    }

    /// The next act is refused so.
    pub fn refuses(&self, why: Refusal) {
        lock(&self.refuses).push_back(why);
    }

    /// `path` of `athanor` has these bytes, written from what `drew_on` names.
    pub fn has(&self, athanor: AthanorId, path: &str, bytes: &[u8], drew_on: ScopeSet) {
        let bytes = bytes.to_vec();
        lock(&self.shelf).insert((athanor, path.to_owned()), Paper::new(bytes, drew_on));
    }

    /// `path` of `athanor` has these bytes as soon as what is there now was read to
    /// be shown.
    pub fn has_once_shown(&self, athanor: AthanorId, path: &str, bytes: &[u8]) {
        let paper = Paper::new(bytes.to_vec(), ScopeSet::new());
        *lock(&self.saved) = Some(((athanor, path.to_owned()), paper));
    }

    /// Whatever is read to be shown is another right after that.
    pub fn keeps_changing(&self) {
        self.changes.store(true, Ordering::Relaxed);
    }

    /// How often what is there was read for a card.
    pub fn shown(&self) -> u64 {
        self.shown.load(Ordering::Relaxed)
    }

    /// What `path` of `athanor` has now, and what that was written from.
    pub fn at(&self, athanor: AthanorId, path: &str) -> Option<(Vec<u8>, ScopeSet)> {
        let shelf = lock(&self.shelf);
        let paper = shelf.get(&(athanor, path.to_owned()));
        paper.map(|paper| (paper.bytes.clone(), paper.drew_on.clone()))
    }

    /// Every act that was allowed so far, by its name and its path.
    pub fn asked(&self) -> Vec<String> {
        lock(&self.asked).clone()
    }

    /// The same Opus, whose runs reach these files.
    pub fn of(&self, opus: &Opus) -> Opus {
        Opus {
            tree: Arc::new(self.clone()),
            ..opus.clone()
        }
    }

    /// Notes that `act` was allowed at `path`, and lets it go on in its turn.
    async fn allowed(&self, act: &str, path: &str) {
        lock(&self.asked).push(format!("{act} {path}"));
        if let Some(held) = &self.held
            // Never closed: it is let go, or waits.
            && let Ok(let_go) = held.acquire().await
        {
            let_go.forget();
        }
    }

    /// Performs `act` on the shelf, as the athanor the attempt enters.
    fn perform<'a, T: Send + 'static>(
        &'a self,
        by: &'a By,
        (name, path): (&'static str, &'a str),
        act: impl FnOnce(&mut Shelf, (AthanorId, String)) -> T + Send + 'static,
    ) -> BoxFuture<'a, Result<T, Refusal>> {
        let (by, at, shelf) = (by.clone(), path.to_owned(), self.shelf.clone());
        Box::pin(async move {
            self.allowed(name, path).await;
            if let Some(why) = lock(&self.refuses).pop_front() {
                return Err(why);
            }
            let performed = self.store.write(Lane::Normal, move |tx| {
                let athanor = by.enter(tx)?.athanor();
                Ok(act(&mut lock(&shelf), (athanor, at)))
            });
            performed.await
        })
    }
}

impl Tree for Papers {
    fn read<'a>(
        &'a self,
        by: &'a By,
        path: &'a str,
        most: u64,
    ) -> BoxFuture<'a, Result<Found, Refusal>> {
        self.perform(by, ("read", path), move |shelf, at| match shelf.get(&at) {
            None => Found::Nothing,
            Some(paper) if paper.bytes.len() as u64 > most => {
                Found::TooLarge(paper.bytes.len() as u64)
            }
            Some(paper) => Found::Contents {
                bytes: paper.bytes.clone(),
                drew_on: paper.drew_on.clone(),
            },
        })
    }

    /// It is no act of the run's, and is neither noted nor refused.
    fn was<'a>(&'a self, by: &'a By, path: &'a str) -> BoxFuture<'a, Result<Was, Refusal>> {
        let (by, at, papers) = (by.clone(), path.to_owned(), self.clone());
        let looked = self.store.write(Lane::Normal, move |tx| {
            let at = (by.enter(tx)?.athanor(), at);
            let mut shelf = lock(&papers.shelf);
            papers.shown.fetch_add(1, Ordering::Relaxed);
            let was = shelf.get(&at).cloned();
            shelf.extend(lock(&papers.saved).take());
            if papers.changes.load(Ordering::Relaxed)
                && let Some(Paper { bytes, drew_on, .. }) = was.clone()
            {
                shelf.insert(at, Paper::new(bytes, drew_on));
            }
            let was = was.map(|paper| Was::held(paper.revision, paper.bytes));
            Ok(was.unwrap_or(Was::NOTHING))
        });
        Box::pin(looked)
    }

    /// Nobody pays for a test's files.
    fn room<'a>(
        &'a self,
        _by: &'a By,
        _path: &'a str,
        _act: Act,
        _bytes: u64,
    ) -> BoxFuture<'a, Result<Room, Refusal>> {
        Box::pin(async { Ok(Room::default()) })
    }

    fn brings<'a>(
        &'a self,
        by: &'a By,
        path: &'a str,
        act: Act,
        contents: Vec<u8>,
        _room: Room,
    ) -> BoxFuture<'a, Result<Puts, NotBrought>> {
        Box::pin(async move {
            self.allowed(act.name(), path).await;
            let (papers, path) = (self.clone(), path.to_owned());
            if act == Act::Append {
                // Behind what the file has now.
                let (entered, shelf, at) = (by.clone(), self.shelf.clone(), path.clone());
                let there = self.store.write(Lane::Normal, move |tx| {
                    let at = (entered.enter(tx)?.athanor(), at);
                    let there = lock(&shelf).get(&at).cloned();
                    Ok(there.map_or_else(Vec::new, |paper| paper.bytes))
                });
                let there: Result<Vec<u8>, Refusal> = there.await;
                let mut whole = there?;
                whole.extend(&contents);
                by.joins(&whole, contents.len()).await?;
            }
            let puts = move |rows: &AthanorTx<'_, '_>, drew_on: &ScopeSet| {
                if let Some(why) = lock(&papers.refuses).pop_front() {
                    return Err(why);
                }
                let (mut shelf, at) = (lock(&papers.shelf), (own(rows), path));
                let there = shelf.remove(&at).filter(|_| act == Act::Append);
                let (mut all, mut drew) =
                    there.map_or_else(Default::default, |it| (it.bytes, it.drew_on));
                all.extend(contents);
                drew.absorb(drew_on);
                shelf.insert(at, Paper::new(all, drew));
                Ok(())
            };
            Ok(Box::new(puts) as Puts)
        })
    }

    fn delete(&self, rows: &AthanorTx<'_, '_>, path: &str) -> Result<(bool, ScopeSet), Refusal> {
        let gone = lock(&self.shelf).remove(&(own(rows), path.to_owned()));
        Ok((gone.is_some(), ScopeSet::new()))
    }

    fn list<'a>(
        &'a self,
        by: &'a By,
        folder: &'a str,
    ) -> BoxFuture<'a, Result<Vec<String>, Refusal>> {
        self.perform(by, ("list", folder), |shelf, (athanor, folder)| {
            let own = shelf.keys().filter(|(of, _)| *of == athanor);
            let below = own.filter_map(|(_, path)| path.strip_prefix(folder.as_str()));
            let mut names: Vec<String> = below
                .map(|rest| match rest.split_once('/') {
                    Some((name, _)) => format!("{name}/"),
                    None => rest.to_owned(),
                })
                .collect();
            names.dedup();
            names
        })
    }

    fn stands(&self, rows: &AthanorTx<'_, '_>, path: &str) -> Result<u64, Refusal> {
        let shelf = lock(&self.shelf);
        let paper = shelf.get(&(own(rows), path.to_owned()));
        Ok(paper.map_or(0, |paper| paper.revision))
    }

    fn holds(
        &self,
        rows: &AthanorTx<'_, '_>,
        path: &str,
    ) -> Result<Option<(Digest, ScopeSet)>, Refusal> {
        let shelf = lock(&self.shelf);
        let paper = shelf.get(&(own(rows), path.to_owned()));
        Ok(paper.map(|paper| (Digest::of(&paper.bytes), paper.drew_on.clone())))
    }

    fn exists<'a>(&'a self, by: &'a By, path: &'a str) -> BoxFuture<'a, Result<bool, Refusal>> {
        self.perform(by, ("exists", path), |shelf, (athanor, path)| {
            let there = |(of, held): &(AthanorId, String)| {
                *of == athanor && (*held == path || path.ends_with('/') && held.starts_with(&path))
            };
            shelf.keys().any(there)
        })
    }
}

/// The same Opus, whose people store as much as `quota` says, also what their
/// runs do.
pub fn held_to(opus: &Opus, quota: Arc<dyn Quota>) -> Opus {
    let blobs = opus.sanctum.store().blobs(quota);
    let tree = Kept {
        sanctum: opus.sanctum.clone(),
        blobs: blobs.clone(),
    };
    Opus {
        blobs,
        tree: Arc::new(tree),
        ..opus.clone()
    }
}

/// The same Opus, with as many places of each kind at the teller: `one` for
/// each person, and `home` for all of them.
pub fn with_places(opus: &Opus, one: usize, home: usize) -> Opus {
    Opus {
        places: Arc::new(Places::with(|_| (one, home))),
        ..opus.clone()
    }
}

/// The operations every manifest of a test's home is said to name.
pub struct Tools(Vec<OpName>);

impl Tools {
    pub fn named(names: &[&str]) -> Self {
        let named = names.iter().map(|name| OpName::parse(name));
        Self(named.map(|name| name.expect("a name is one")).collect())
    }

    /// The same Opus, whose runs may call these.
    pub fn of(self, opus: &Opus) -> Opus {
        Opus {
            declares: Arc::new(self),
            ..opus.clone()
        }
    }
}

impl Declares for Tools {
    fn tools(&self, _runnable: &Runnable) -> Vec<OpName> {
        self.0.clone()
    }
}

/// Starts a run of `entry` for `person` in their `athanor`, as what `origin`
/// names does: in a transaction of its own, with nobody there.
pub async fn starts(
    opus: &Opus,
    whose: (PersonId, AthanorId),
    origin: Origin,
    what: (&str, &'static str),
) -> Result<RunId, Refusal> {
    starts_in(opus, whose, origin, what, None).await
}

/// The same of a run that the turn in `thread` starts.
pub async fn starts_in(
    opus: &Opus,
    (person, athanor): (PersonId, AthanorId),
    origin: Origin,
    (entry, function): (&str, &'static str),
    thread: Option<ThreadId>,
) -> Result<RunId, Refusal> {
    let of = opus.clone();
    let entry = EntryRef::parse(entry).expect("a test names an entry");
    let begun = opus.sanctum.store().write(Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor);
        let new = NewRun {
            person,
            standing: None,
            thread,
            origin,
            entry: &entry,
            function,
            input: &object([]),
            drew_on: &ScopeSet::new(),
            key: None,
        };
        of.begin(&tx.athanor(&grant), new)
    });
    let begun = begun.await?;
    let id = begun.id;
    opus.give_out(begun).await?;
    Ok(id)
}
