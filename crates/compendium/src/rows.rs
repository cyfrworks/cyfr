// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The versions a home holds and which of them each athanor runs.
//!
//! They are kept in the memory of the process that opened the home, one
//! table for each opening of a store, and every opening fills its own
//! again. A reader names the scope it reads through the witness it was
//! handed, and no opening reads another's table.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::{Head, Store};

use prima::digest::Digest;
use prima::{Class, EntryRef, FrameId, Reason, Refusal, ScopeId};
use sanctum::CallKey;

use crate::manifest::Manifest;

pub(crate) const NOT_FOUND: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("entry_not_found"),
    "There is no such entry here.",
);
const CHANGED: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("version_immutable"),
    "This version is already stored, and it is not this one.",
);

/// One file of a tincture.
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct Stored {
    pub(crate) content_type: &'static str,
    pub(crate) bytes: Arc<[u8]>,
}

/// One version as it was stored. Nothing of it changes.
pub(crate) struct Version {
    pub(crate) manifest: Manifest,
    /// Of the reagent's bytes, or of a tincture's files by their paths.
    pub(crate) artifact: Digest,
    /// A reagent's component.
    pub(crate) reagent: Option<Arc<[u8]>>,
    /// A tincture's files, by their path below its root.
    pub(crate) files: BTreeMap<String, Stored>,
}

#[derive(Default)]
struct Athanor {
    /// The versions it holds, each at its version.
    held: BTreeSet<EntryRef>,
    /// The one version of each entry it runs, by the entry without one.
    active: BTreeMap<EntryRef, EntryRef>,
    /// The frame each keyed call opened.
    opened: BTreeMap<(CallKey, EntryRef), FrameId>,
}

const TWO_OPENINGS: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("scope_in_two_openings"),
    "Something went wrong.",
);

#[derive(Default)]
struct Home {
    /// Every version of the home, whichever athanor stored it first.
    versions: BTreeMap<EntryRef, Arc<Version>>,
    athanors: BTreeMap<ScopeId, Athanor>,
}

/// The rows of one opening of a store.
#[derive(Default)]
pub(crate) struct Table(Mutex<Home>);

/// One opening that is still held, and its table.
struct Opened {
    /// Whether a store is this opening's.
    is: Box<dyn Fn(&Store) -> bool + Send>,
    /// Whether anything still holds the opening.
    held: Box<dyn Fn() -> bool + Send>,
    table: Arc<Table>,
}

static OPENED: Mutex<Vec<Opened>> = Mutex::new(Vec::new());

/// A head nothing raises: each opening of a store has one of its own, which
/// tells that opening from every other, whatever ids two of them share.
const OPENING: Head = Head::new("compendium.rows");

fn opened_tables() -> MutexGuard<'static, Vec<Opened>> {
    let mut opened = OPENED.lock().unwrap_or_else(PoisonError::into_inner);
    opened.retain(|opening| (opening.held)());
    opened
}

/// The table of the opening `store` is of.
pub(crate) fn of(store: &Store) -> Arc<Table> {
    let mut opened = opened_tables();
    if let Some(found) = opened.iter().find(|opening| (opening.is)(store)) {
        return found.table.clone();
    }
    let (mine, watched) = (store.signal(OPENING), store.signal(OPENING));
    let table = Arc::new(Table::default());
    opened.push(Opened {
        is: Box::new(move |other| other.signal(OPENING).same_channel(&mine)),
        // Its head is gone with the store.
        held: Box::new(move || watched.has_changed().is_ok()),
        table: table.clone(),
    });
    table
}

/// The table of the one open store that holds rows of `scope`, for a reader
/// handed those rows and nothing that names their opening. A process serves
/// one opening, and a scope that two hold at once is answered for neither.
pub(crate) fn holding(scope: ScopeId) -> Result<Option<Arc<Table>>, Refusal> {
    let opened = opened_tables();
    let mut holding = opened
        .iter()
        .filter(|opening| opening.table.home().athanors.contains_key(&scope));
    let found = holding.next().map(|opening| opening.table.clone());
    match holding.next() {
        None => Ok(found),
        Some(_) => Err(TWO_OPENINGS),
    }
}

fn same(one: &Version, other: &Version) -> bool {
    one.manifest.digest == other.manifest.digest && one.artifact == other.artifact
}

impl Table {
    fn home(&self) -> MutexGuard<'_, Home> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Stores each of `versions` in `scope`, and makes it the one that runs
    /// there where the athanor runs none of that entry: a version it
    /// already runs stays the one it runs. Two of `versions` that are one
    /// version with other bytes, or one stored before with other bytes in
    /// whichever athanor, refuse them all, and nothing is stored.
    pub(crate) fn fill(&self, scope: ScopeId, versions: &[Arc<Version>]) -> Result<(), Refusal> {
        let mut home = self.home();
        let mut batch: BTreeMap<&EntryRef, &Arc<Version>> = BTreeMap::new();
        for version in versions {
            let entry = &version.manifest.entry;
            let stored = home.versions.get(entry);
            let before = batch.insert(entry, version).or(stored);
            if before.is_some_and(|before| !same(before, version)) {
                return Err(CHANGED);
            }
        }
        let home = &mut *home;
        let athanor = home.athanors.entry(scope).or_default();
        for (entry, version) in batch {
            home.versions
                .entry(entry.clone())
                .or_insert_with(|| version.clone());
            athanor.held.insert(entry.clone());
            athanor
                .active
                .entry(entry.unversioned())
                .or_insert_with(|| entry.clone());
        }
        Ok(())
    }

    /// The version `entry` names in `scope`: the one named, or the active
    /// one.
    pub(crate) fn find(&self, scope: ScopeId, entry: &EntryRef) -> Option<Arc<Version>> {
        let home = self.home();
        let athanor = home.athanors.get(&scope)?;
        let exact = match entry.version() {
            Some(_) => athanor.held.get(entry)?,
            None => athanor.active.get(entry)?,
        };
        home.versions.get(exact).cloned()
    }

    /// The version a frame was opened of, whoever's athanor it is in: a
    /// version is the same bytes in each.
    pub(crate) fn of_frame(&self, entry: &EntryRef, manifest: Digest) -> Option<Arc<Version>> {
        let home = self.home();
        let version = home.versions.get(entry)?;
        (version.manifest.digest == manifest).then(|| version.clone())
    }

    /// The reagent bytes `scope` holds under `digest`.
    pub(crate) fn reagent(&self, scope: ScopeId, digest: Digest) -> Option<Arc<[u8]>> {
        let home = self.home();
        let held = &home.athanors.get(&scope)?.held;
        let versions = held.iter().filter_map(|entry| home.versions.get(entry));
        versions
            .filter(|version| version.artifact == digest)
            .find_map(|version| version.reagent.clone())
    }

    /// Writes down the frame a keyed call opened.
    pub(crate) fn opened(&self, scope: ScopeId, key: CallKey, entry: EntryRef, frame: FrameId) {
        let mut home = self.home();
        let athanor = home.athanors.entry(scope).or_default();
        athanor.opened.insert((key, entry), frame);
    }

    /// The frame the call under `key` opened of `entry`.
    pub(crate) fn opened_by(
        &self,
        scope: ScopeId,
        key: &CallKey,
        entry: &EntryRef,
    ) -> Option<FrameId> {
        let home = self.home();
        let athanor = home.athanors.get(&scope)?;
        athanor.opened.get(&(key.clone(), entry.clone())).copied()
    }
}
