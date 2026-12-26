// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The entries an athanor holds: what each is, which version runs, and what
//! its person may do with it.

use std::sync::Arc;

use arca::{BlobRef, HolderId, Lane, ScopedRead, ScopedTx, Value, WriteTx};
use prima::digest::Digest;
use prima::entry::{EntryKind, compare_versions};
use prima::json::{self, Document};
use prima::locus::authority::{Egress, Limits};
use prima::{Class, EntryRef, Reason, Refusal, Revision};
use sanctum::Admitted;

use crate::Core;
use crate::activation::{Active, Follows, Release};
use crate::bundle::{self, Files};
use crate::events::{ENTRY_REMOVED, EntryRemoved, owe};
use crate::frames::{Binding, Frames};
use crate::manifest::{MANIFEST, Manifest, Need, Storage};
use crate::ops::{EntryActivate, EntryFork, EntryPublish, EntryPull, EntryRemove};
use crate::registry::{Published, Pulled};
use crate::rows::{self, Activated, CORRUPT, Held, NOT_FOUND, number};
use crate::sources::{self, TREE_BOUNDS};
use crate::tables::{DROP_ACTIVATION, DROP_BINDING, DROP_ENTRY, DROP_VERSIONS, FORKS};
use crate::tincture::rules::FramePolicy;
use crate::version::{Origin, Provenance, TINCTURE_BOUNDS, Version, VersionId, wit_files};
use crate::{builds, registry};

pub(crate) const NO_VERSION: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("version_missing"),
    "This needs the version, as in r:local.weather:1.0.0.",
);
const NOT_ALL: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("version_not_wanted"),
    "An entry is removed whole: name it without a version.",
);
const NOT_ANOTHER: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("fork_name_wrong"),
    "Yours needs a name of its own, of the same kind and without a version.",
);
const TAKEN: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("entry_exists"),
    "You already have an entry of that name.",
);

const NOT_ITS_DEFAULTS: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("changes_do_not_fit"),
    "What you changed of the defaults does not fit this version. Say what they are to be, or nothing \
     of them.",
);

/// An entry's one version, as it was stored.
#[derive(Debug, Clone, PartialEq)]
pub struct EntryView {
    /// At its version.
    pub entry: EntryRef,
    /// Of its manifest: what a consent is given to.
    pub manifest: Digest,
    pub description: String,
    pub provenance: Provenance,
    /// A reagent's functions, as `prima::form` reads them.
    pub functions: Option<json::Value>,
}

/// A reagent's version with everything a run of it is held to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Runnable {
    /// At its version.
    pub entry: EntryRef,
    pub manifest: Digest,
    pub artifact: BlobRef,
    pub limits: Limits,
    pub egress: Egress,
    pub storage: Storage,
    pub needs: Vec<Need>,
    /// The actions it may ask its person about.
    pub asks: Vec<String>,
    /// The reagents it may invoke, each at a version.
    pub invokes: Vec<EntryRef>,
}

/// Which version of an entry runs from now on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Activation {
    pub version: VersionId,
    pub follows: Follows,
    pub revision: Revision,
}

/// Reads entries through a transaction its caller holds, and changes them
/// for a call the Gate let through.
pub struct Entries {
    pub(crate) core: Arc<Core>,
}

impl Entries {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// The version `rows` hold of `entry`: the one named, or the active one.
    /// A scope that holds none and an entry that never was are refused
    /// alike.
    pub fn version(&self, rows: &impl ScopedRead, entry: &EntryRef) -> Result<VersionId, Refusal> {
        let held = self.core.held(rows, entry)?;
        VersionId::of(&held.manifest.entry).ok_or(NOT_FOUND)
    }

    pub fn inspect(&self, rows: &impl ScopedRead, entry: &EntryRef) -> Result<EntryView, Refusal> {
        let held = self.core.held(rows, entry)?;
        let functions = held.functions.as_deref();
        let functions = functions.map(|text| json::read(text.as_bytes()));
        Ok(EntryView {
            entry: held.manifest.entry,
            manifest: held.manifest.digest,
            description: held.manifest.description,
            provenance: held.provenance,
            functions: functions.transpose().map_err(|_| CORRUPT)?,
        })
    }

    /// The reagent at the version named, or at the active one.
    pub fn runnable(&self, rows: &impl ScopedRead, entry: &EntryRef) -> Result<Runnable, Refusal> {
        if entry.kind != EntryKind::Reagent {
            return Err(NOT_FOUND);
        }
        let held = self.core.held(rows, entry)?;
        let artifact = held.blob(rows);
        let manifest = held.manifest;
        Ok(Runnable {
            entry: manifest.entry,
            manifest: manifest.digest,
            artifact,
            limits: manifest.limits,
            egress: manifest.egress,
            storage: manifest.storage,
            needs: manifest.needs,
            asks: manifest.asks,
            invokes: manifest.invokes,
        })
    }

    /// The bytes of a reagent, as `runnable` named them.
    pub async fn artifact(&self, artifact: &BlobRef) -> Result<Vec<u8>, Refusal> {
        self.core.bytes(artifact).await
    }

    /// What a frame of the tincture may do.
    pub fn frame_policy(
        &self,
        rows: &impl ScopedRead,
        version: &VersionId,
    ) -> Result<FramePolicy, Refusal> {
        let held = self.core.held(rows, version.entry())?;
        FramePolicy::of(&held.manifest).ok_or(NOT_FOUND)
    }

    /// Has the version named run from now on. What was admitted before goes
    /// on at the version it began with.
    pub async fn activate(&self, op: Admitted<EntryActivate>) -> Result<Activation, Refusal> {
        let core = self.core.clone();
        let activated = self.core.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&op.enter(tx)?);
            let entry = &op.args().entry;
            let version = VersionId::of(entry).ok_or(NO_VERSION)?;
            let held = core.held(&rows, entry)?;
            let before = rows::activated(&rows, entry)?;
            let changes = match &op.args().changes {
                Some(changes) => changed(&held.manifest, changes)?,
                None => match before.as_ref().and_then(|it| it.changes.as_deref()) {
                    Some(changes) => Some(kept(&held.manifest, changes)?),
                    None => None,
                },
            };
            let was = before.as_ref().map(|it| &it.active);
            let active = Active::chosen(was, version.version(), Some(changes.is_some()));
            // The same choice again is the one that was made.
            let stands = before.as_ref().filter(|it| {
                it.changes == changes
                    && it.active.follows == Follows::Pinned
                    && it.active.version == active.version
            });
            let revision = match stands {
                Some(stands) => stands.active.revision,
                None => {
                    let revision = active.revision;
                    let next = Activated { active, changes };
                    rows::activate(&rows, &held.manifest, before.as_ref(), &next)?;
                    revision
                }
            };
            Ok(Activation {
                version,
                follows: Follows::Pinned,
                revision,
            })
        });
        activated.await
    }

    /// Removes an entry: its versions, its source, its builds and what its
    /// frames kept.
    pub async fn remove(&self, op: Admitted<EntryRemove>) -> Result<EntryRef, Refusal> {
        let removed = self.core.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&op.enter(tx)?);
            let entry = op.args().entry.clone();
            if entry.version().is_some() {
                return Err(NOT_ALL);
            }
            remove(tx, &rows, &entry)?;
            Ok(entry)
        });
        removed.await
    }

    /// Gets a version from a registry with the credential the caller keeps
    /// for it, and stores it once everything that came was checked.
    pub async fn pull(&self, op: Admitted<EntryPull>) -> Result<Pulled, Refusal> {
        registry::pull(&self.core, op).await
    }

    /// Makes a version its person built or forked public, once they said so
    /// knowing it: the first asking answers what would be.
    pub async fn publish(&self, op: Admitted<EntryPublish>) -> Result<Published, Refusal> {
        registry::publish(&self.core, op).await
    }

    /// Stores the version named under a name of its person's own, and for a
    /// tincture the source to change it by.
    pub async fn fork(&self, op: Admitted<EntryFork>) -> Result<Forked, Refusal> {
        let (op, core) = (Arc::new(op), self.core.clone());
        let (from, into) = (op.args().entry.clone(), op.args().into.clone());
        let another =
            into.kind == from.kind && into.version().is_none() && into != from.unversioned();
        if !another {
            return Err(NOT_ANOTHER);
        }
        let read = self.core.store().read({
            let (core, op, from) = (core.clone(), op.clone(), from.clone());
            move |tx| {
                let rows = tx.athanor(&op.enter(tx)?);
                let held = core.held(&rows, &from)?;
                let blob = held.blob(&rows);
                Ok::<_, Refusal>((held, blob))
            }
        });
        let (held, blob) = read.await?;
        let version = forked(&held, &into, self.core.bytes(&blob).await?)?;
        let tree = match into.kind {
            EntryKind::Reagent => None,
            EntryKind::Tincture => {
                let mut files = bundle::read(&version.artifact, TINCTURE_BOUNDS)?;
                let manifest = version.manifest.canonical.clone().into_bytes();
                files.insert(MANIFEST.to_owned(), manifest);
                // A tincture larger than a source may be is changed nowhere.
                TREE_BOUNDS.hold(&files).is_ok().then_some(files)
            }
        };
        let athanor = blob.scope;
        let payer = sources::payer(athanor)?;
        let artifact = core.stage(athanor, payer, version.artifact.clone()).await?;
        let tree = match tree {
            Some(files) => Some(sources::stage(&core, athanor, &files).await?),
            None => None,
        };
        let from = held.manifest.entry.clone();
        let provenance = Provenance::Forked {
            from: from.clone(),
            manifest: held.manifest.digest,
        };
        let written = self.core.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&op.enter(tx)?);
            let entry = version.manifest.entry.clone();
            if let Some(there) = rows::find(&rows, &entry)? {
                // The same fork again is the one that was made.
                let same = there.provenance == provenance && rows::holds(&rows, &version)?;
                let source = sources::find(&rows, &entry)?.map(|it| it.revision);
                return same.then_some(Forked { entry, source }).ok_or(TAKEN);
            }
            let named =
                rows::origin(&rows, &entry)?.is_some() || sources::find(&rows, &entry)?.is_some();
            if named {
                return Err(TAKEN);
            }
            rows::store(&rows, &version, artifact, &provenance)?;
            let source =
                tree.map(|tree| sources::add(&rows, &entry.unversioned(), tree, Some(&from)));
            Ok(Forked {
                source: source.transpose()?,
                entry,
            })
        });
        written.await
    }

    /// Has a version that a newer release ships run where the one before it
    /// ran as it shipped, and leaves any other choice as it is. What the
    /// release ships is stored already.
    pub(crate) fn follow(rows: &impl ScopedTx, version: &Manifest) -> Result<Release, Refusal> {
        let shipped = version.entry.version().unwrap_or_default();
        let Some(before) = rows::activated(rows, &version.entry)? else {
            // One its person has and runs none of is one they chose not to.
            return Ok(Release::Offer);
        };
        let met = before
            .active
            .met_by(shipped, was_forked(rows, &version.entry)?);
        if met == Release::Advance {
            let next = Activated {
                active: Active {
                    version: shipped.to_owned(),
                    revision: Revision(before.active.revision.0 + 1),
                    ..before.active.clone()
                },
                changes: None,
            };
            rows::activate(rows, version, Some(&before), &next)?;
        }
        Ok(met)
    }
}

/// A fork, as it was stored.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Forked {
    /// At its version.
    pub entry: EntryRef,
    /// The revision of the source it is changed by, where it has one.
    pub source: Option<Revision>,
}

/// What a person changed, held to the version's defaults. Nothing changed is
/// none.
fn changed(manifest: &Manifest, changes: &Document) -> Result<Option<String>, Refusal> {
    let text = manifest.customized(changes.value())?;
    Ok((text != "{}").then_some(text))
}

/// What a person changed in another version, held to the defaults of this
/// one: a version that has no such default, or one of another kind, is not
/// what they changed.
fn kept(manifest: &Manifest, changes: &str) -> Result<String, Refusal> {
    let changes = json::read(changes.as_bytes()).map_err(|_| CORRUPT)?;
    manifest.customized(&changes).map_err(|_| NOT_ITS_DEFAULTS)
}

/// Whether their person made an entry of their own from any version of
/// `entry`.
fn was_forked(rows: &impl ScopedRead, entry: &EntryRef) -> Result<bool, Refusal> {
    let (from, until) = rows::every_version(entry);
    let span = [("from", Value::Text(&from)), ("until", Value::Text(&until))];
    let forks: Option<rows::Count> = rows.one(FORKS, span)?;
    Ok(forks.is_some_and(|forks| forks.0 > 0))
}

fn remove(tx: &WriteTx<'_>, rows: &impl ScopedTx, entry: &EntryRef) -> Result<(), Refusal> {
    let versions = rows::versions(rows, entry)?;
    let has_source = sources::find(rows, entry)?.is_some();
    if versions.is_empty() && !has_source {
        return Err(NOT_FOUND);
    }
    builds::forget(tx, rows, entry)?;
    let name = entry.to_string();
    let at = [("entry", Value::Text(&name))];
    let active = rows::activated(rows, entry)?;
    for listed in &versions {
        let version = EntryRef::parse(&format!("{name}:{}", listed.version));
        let holder: HolderId = rows::holder(&version.map_err(|_| CORRUPT)?);
        rows.release_blob(holder)?;
    }
    rows.run(DROP_ACTIVATION, at)?;
    rows.run(DROP_VERSIONS, at)?;
    rows.run(DROP_ENTRY, at)?;
    sources::remove(rows, entry)?;
    if entry.kind == EntryKind::Tincture {
        let binding = Binding::Tincture(entry.clone()).text();
        rows.run(DROP_BINDING, [("binding", Value::Text(&binding))])?;
        Frames::serves_no_more(tx, rows, entry)?;
    }
    if !versions.is_empty() {
        let removed = EntryRemoved {
            entry: entry.clone(),
            manifests: versions.iter().map(|it| it.manifest).collect(),
        };
        let revision = active.map_or(Revision(0), |it| it.active.revision);
        owe(rows, ENTRY_REMOVED, &name, revision, &removed)?;
    }
    Ok(())
}

/// `held` under the name `into`, with the same bytes.
fn forked(held: &Held, into: &EntryRef, artifact: Vec<u8>) -> Result<Version, Refusal> {
    let read = json::read(held.manifest.canonical.as_bytes()).map_err(|_| CORRUPT)?;
    let mut members = read.as_object().ok_or(CORRUPT)?.clone();
    members.insert("name".to_owned(), into.name().into());
    members.insert("publisher".to_owned(), into.namespace().into());
    let version = held.manifest.entry.version().unwrap_or_default();
    let named = EntryRef::parse(&format!("{into}:{version}")).map_err(|_| NOT_ANOTHER)?;
    let manifest = json::write(&json::Value::Object(members));
    let functions = held.functions.as_deref();
    let functions = functions.map(|text| json::read(text.as_bytes()));
    Ok(Version {
        manifest: Manifest::read(&named, manifest.as_bytes())?,
        digest: Digest::of(&artifact),
        artifact,
        wit: held.wit.as_deref().and_then(wit_files),
        functions: functions.transpose().map_err(|_| CORRUPT)?,
    })
}

/// What `entry.search` finds, up to a page of it.
pub(crate) fn search(
    rows: &impl ScopedRead,
    text: Option<&str>,
    kind: Option<EntryKind>,
    after: Option<&EntryRef>,
) -> Result<(Vec<rows::Found>, bool), Refusal> {
    const PAGE: usize = 50;
    let words = text.unwrap_or_default().to_lowercase();
    let words: Vec<&str> = words.split_whitespace().collect();
    let matches = |found: &rows::Found| {
        let said = format!("{} {}", found.entry, found.description).to_lowercase();
        kind.is_none_or(|kind| found.entry.kind == kind)
            && words.iter().all(|word| said.contains(word))
    };
    let mut at = after.map(EntryRef::to_string).unwrap_or_default();
    let mut found = Vec::new();
    loop {
        let page = rows::entries(rows, &at, number(PAGE as u64)?)?;
        let last = page.len() < PAGE;
        for entry in page {
            at = entry.entry.to_string();
            if matches(&entry) {
                if found.len() == PAGE {
                    return Ok((found, true));
                }
                found.push(entry);
            }
        }
        if last {
            return Ok((found, false));
        }
    }
}

/// The latest version an athanor holds past the active one, which nobody
/// chose yet.
pub(crate) fn offered(versions: &[rows::Listed], active: Option<&Active>) -> Option<String> {
    let active = active?;
    let latest = versions.first()?;
    let later = compare_versions(&latest.version, &active.version).is_gt();
    later.then(|| latest.version.clone())
}

/// Whether a version is its person's own to publish, and not under the one
/// namespace that never leaves a home.
pub(crate) fn publishable(held: &Held) -> bool {
    matches!(held.provenance.origin(), Origin::Built | Origin::Forked)
        && held.manifest.entry.namespace() != registry::LOCAL
}

/// The files of an artifact that is a tincture's.
pub(crate) fn tincture_files(artifact: &[u8]) -> Result<Files, Refusal> {
    bundle::read(artifact, TINCTURE_BOUNDS)
}
