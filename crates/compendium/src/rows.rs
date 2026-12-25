// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The versions a home holds and which of them each athanor runs.
//!
//! They are kept in the memory of the process that opened the home, which
//! is one process for one home, and every opening fills them again. A
//! reader names the scope it reads through the witness it was handed, and
//! nothing here is reached without one.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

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

#[derive(Default)]
struct Home {
    /// Every version of the home, whichever athanor stored it first.
    versions: BTreeMap<EntryRef, Arc<Version>>,
    athanors: BTreeMap<ScopeId, Athanor>,
}

static HOME: Mutex<Option<Home>> = Mutex::new(None);

fn home() -> MutexGuard<'static, Option<Home>> {
    HOME.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Stores each of `versions` in `scope` and makes it the one that runs
/// there. One that was stored before with other bytes, in whichever
/// athanor, refuses them all.
pub(crate) fn activate(scope: ScopeId, versions: &[Arc<Version>]) -> Result<(), Refusal> {
    let mut home = home();
    let home = home.get_or_insert_default();
    let changed = |version: &Arc<Version>| {
        let stored = home.versions.get(&version.manifest.entry);
        stored.is_some_and(|stored| !same(stored, version))
    };
    if versions.iter().any(changed) {
        return Err(CHANGED);
    }
    let athanor = home.athanors.entry(scope).or_default();
    for version in versions {
        let entry = &version.manifest.entry;
        home.versions
            .entry(entry.clone())
            .or_insert_with(|| version.clone());
        athanor.held.insert(entry.clone());
        athanor.active.insert(entry.unversioned(), entry.clone());
    }
    Ok(())
}

fn same(one: &Version, other: &Version) -> bool {
    one.manifest.digest == other.manifest.digest && one.artifact == other.artifact
}

/// The version `entry` names in `scope`: the one named, or the active one.
pub(crate) fn find(scope: ScopeId, entry: &EntryRef) -> Option<Arc<Version>> {
    let home = home();
    let home = home.as_ref()?;
    let athanor = home.athanors.get(&scope)?;
    let exact = match entry.version() {
        Some(_) => athanor.held.get(entry)?,
        None => athanor.active.get(entry)?,
    };
    home.versions.get(exact).cloned()
}

/// The version a frame was opened of, whoever's athanor it is in: a version
/// is the same bytes in each.
pub(crate) fn of_frame(entry: &EntryRef, manifest: Digest) -> Option<Arc<Version>> {
    let home = home();
    let version = home.as_ref()?.versions.get(entry)?;
    (version.manifest.digest == manifest).then(|| version.clone())
}

/// The reagent bytes `scope` holds under `digest`.
pub(crate) fn reagent(scope: ScopeId, digest: Digest) -> Option<Arc<[u8]>> {
    let home = home();
    let home = home.as_ref()?;
    let held = &home.athanors.get(&scope)?.held;
    let versions = held.iter().filter_map(|entry| home.versions.get(entry));
    versions
        .filter(|version| version.artifact == digest)
        .find_map(|version| version.reagent.clone())
}

/// Writes down the frame a keyed call opened.
pub(crate) fn opened(scope: ScopeId, key: CallKey, entry: EntryRef, frame: FrameId) {
    let mut home = home();
    let athanor = home
        .get_or_insert_default()
        .athanors
        .entry(scope)
        .or_default();
    athanor.opened.insert((key, entry), frame);
}

/// The frame the call under `key` opened of `entry`.
pub(crate) fn opened_by(scope: ScopeId, key: &CallKey, entry: &EntryRef) -> Option<FrameId> {
    let home = home();
    let athanor = home.as_ref()?.athanors.get(&scope)?;
    athanor.opened.get(&(key.clone(), entry.clone())).copied()
}
