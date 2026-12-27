// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The entries a release ships, read from its folder and stored in an
//! athanor as they are.
//!
//! A shipped version is read whole and checked before anything is stored, as
//! a stranger's is. Nothing of it is run.

use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, Mutex};

use arca::{AthanorTx, Charge, Consumer, ConsumerSpec, Delivered, Reaction, StagedBlob, WriteTx};
use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::task::{BoxFuture, Canceller, Exit, Token};
use prima::{AthanorId, Class, EntryRef, Reason, Refusal, ScopeId};
use sanctum::{ATHANOR_MADE, Entered};

use crate::activation::Active;
use crate::bundle::Files;
use crate::component::{MAX_REAGENT_BYTES, WIT_BOUNDS};
use crate::entries::Entries;
use crate::manifest::{MANIFEST, MAX_MANIFEST_BYTES, Manifest, is_page_path};
use crate::rows::{self, Activated};
use crate::tables::CompendiumTables;
use crate::tincture::rules::content_type;
use crate::version::{Content, Origin, Provenance, TINCTURE_BOUNDS, Version, VersionId};
use crate::{Core, lock};

/// The seed entries this release loads into an athanor: each the seed folder
/// holds.
pub const SHIPPED: [&str; 10] = [
    "r:local.files:1.0.3",
    "r:local.github-actions:1.1.0",
    "r:local.http:2.0.4",
    "r:local.openai:2.0.3",
    "r:local.openrouter:2.0.4",
    "t:local.canvas:0.15.6",
    "t:local.kanban:1.4.1",
    "t:local.overview:2.0.2",
    "t:local.village:1.4.1",
    "t:local.weather-lookup:0.5.0",
];

const MAX_DEPTH: usize = 8;
/// Where a tincture's build keeps the packages it fetched.
pub(crate) const FETCHED: &str = "node_modules";

const MISSING: Refusal = Refusal::new(
    Class::Corrupt,
    Reason::new("seed_unreadable"),
    "A shipped entry could not be read.",
);
const TOO_LARGE: Refusal = crate::bundle::TOO_LARGE;

/// One shipped version, read and checked, and stored nowhere yet.
#[derive(Clone)]
pub struct Shipped(pub(crate) Arc<Version>);

impl Shipped {
    /// At its version.
    pub fn entry(&self) -> &EntryRef {
        &self.0.manifest.entry
    }

    /// Of its manifest.
    pub fn manifest(&self) -> Digest {
        self.0.manifest.digest
    }

    /// Of a reagent's component, or of a tincture's files as one.
    pub fn artifact(&self) -> Digest {
        self.0.digest
    }

    /// The version `entry` names, from the release's seed folder `root`,
    /// under `entries/<namespace>/<kind>/<name>/<version>`. A link anywhere
    /// below `root` refuses it: what a release ships is in its own folder.
    pub fn read(root: &Path, entry: &EntryRef) -> Result<Self, Refusal> {
        let version = entry.version().ok_or(MISSING)?;
        let kind = entry.kind.letter().to_string();
        let mut folder = root.to_owned();
        for part in ["entries", entry.namespace(), &kind, entry.name(), version] {
            folder.push(part);
            is_folder(&folder)?;
        }
        let manifest = file(&folder.join(MANIFEST), MAX_MANIFEST_BYTES)?;
        let manifest = Manifest::read(entry, &manifest)?;
        let mut files = Files::new();
        let content = match entry.kind {
            EntryKind::Reagent => {
                let component = file(&folder.join("reagent.wasm"), MAX_REAGENT_BYTES)?;
                let is_wit = |path: &str| path.ends_with(".wit");
                below(&folder.join("wit"), WIT_BOUNDS, &is_wit, &mut files)?;
                Content::Reagent {
                    component,
                    wit: files,
                }
            }
            EntryKind::Tincture => {
                let is_served = |path: &str| is_page_path(path) && content_type(path).is_some();
                below(&folder, TINCTURE_BOUNDS, &is_served, &mut files)?;
                Content::Tincture(files)
            }
        };
        Ok(Self(Arc::new(Version::of(manifest, content)?)))
    }

    /// Every entry this release loads, from its seed folder `root`.
    pub fn all(root: &Path) -> Result<Vec<Self>, Refusal> {
        let read = |named: &&str| {
            let entry = EntryRef::parse(named).map_err(|_| MISSING)?;
            Self::read(root, &entry)
        };
        SHIPPED.iter().map(read).collect()
    }
}

/// A link to a folder is none.
fn is_folder(path: &Path) -> Result<(), Refusal> {
    let about = std::fs::symlink_metadata(path).map_err(|_| MISSING)?;
    about.is_dir().then_some(()).ok_or(MISSING)
}

/// A file of at most `most` bytes. A link and a folder are no file.
fn file(path: &Path, most: usize) -> Result<Vec<u8>, Refusal> {
    let about = std::fs::symlink_metadata(path).map_err(|_| MISSING)?;
    if !about.is_file() {
        return Err(MISSING);
    }
    if about.len() > most as u64 {
        return Err(TOO_LARGE);
    }
    let bytes = std::fs::read(path).map_err(|_| MISSING)?;
    // It may have grown since it was measured.
    (bytes.len() <= most).then_some(bytes).ok_or(TOO_LARGE)
}

/// Every file below `folder` that is `wanted`, by its path. What is neither a
/// file nor a folder, a link above all, refuses them all, and so does a name
/// that is no text. The packages a build fetched beside its sources are none
/// of what is shipped.
fn below(
    folder: &Path,
    bounds: crate::bundle::Bounds,
    wanted: &dyn Fn(&str) -> bool,
    files: &mut Files,
) -> Result<(), Refusal> {
    is_folder(folder)?;
    let mut folders = vec![(folder.to_owned(), String::new(), 0)];
    while let Some((folder, name, depth)) = folders.pop() {
        if depth > MAX_DEPTH {
            return Err(TOO_LARGE);
        }
        for item in std::fs::read_dir(folder).map_err(|_| MISSING)? {
            let item = item.map_err(|_| MISSING)?;
            let named = item.file_name();
            let named = named.to_str().ok_or(MISSING)?;
            let path = format!("{name}{named}");
            // Of the item itself, whatever a link leads to.
            let kind = item.file_type().map_err(|_| MISSING)?;
            if kind.is_dir() {
                if named != FETCHED {
                    folders.push((item.path(), format!("{path}/"), depth + 1));
                }
            } else if !kind.is_file() {
                return Err(MISSING);
            } else if wanted(&path) {
                if files.len() == bounds.files {
                    return Err(TOO_LARGE);
                }
                files.insert(path, file(&item.path(), bounds.file_bytes)?);
            }
        }
    }
    Ok(())
}

/// Shipped versions whose bytes are where one athanor's rows can take them.
pub struct Filling {
    shipped: Vec<(Shipped, StagedBlob, Charge)>,
}

pub struct Seed {
    core: Arc<Core>,
}

impl Seed {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// Puts the bytes of `shipped` where the rows of `athanor` can take
    /// them. Nothing is stored until `fill` or `follow` is.
    pub async fn stage(&self, athanor: AthanorId, shipped: &[Shipped]) -> Result<Filling, Refusal> {
        let scope = ScopeId::Athanor(athanor);
        let mut staged = Vec::new();
        for one in shipped {
            let bytes = one.0.artifact.clone();
            let (blob, charge) = self.core.stage(scope, athanor, bytes).await?;
            staged.push((one.clone(), blob, charge));
        }
        Ok(Filling { shipped: staged })
    }

    /// Stores each version of `filling` in the athanor of `tx`, and has it
    /// run where the athanor runs none of that entry: the version a person
    /// runs is never changed under them. A version stored before with other
    /// bytes, or given twice with other bytes, refuses the whole fill. Every
    /// row of it is written in the transaction `tx` is of: one that does not
    /// commit leaves none.
    pub fn fill(
        &self,
        tx: &AthanorTx<'_, '_>,
        filling: Filling,
    ) -> Result<Vec<VersionId>, Refusal> {
        self.each(tx, filling, |version| {
            if rows::activated(tx, &version.entry)?.is_none() {
                let shipped = version.entry.version().unwrap_or_default();
                let next = Activated {
                    active: Active::shipped(shipped),
                    changes: None,
                };
                rows::activate(tx, version, None, &next)?;
            }
            Ok(())
        })
    }

    /// Stores each version of `filling` as `fill` does, and has it run where
    /// what ran was left as an earlier release shipped it. Where its person
    /// chose a version, changed a default or made an entry of their own from
    /// it, the newer one is held for them and nothing else changes. A version
    /// of that name they made or got themselves stays as it is, and the rest
    /// of the release is stored all the same.
    pub fn follow(
        &self,
        tx: &AthanorTx<'_, '_>,
        mut filling: Filling,
    ) -> Result<Vec<VersionId>, Refusal> {
        let mut theirs = Vec::new();
        for (Shipped(version), ..) in &filling.shipped {
            let held = rows::find(tx, &version.manifest.entry)?;
            let own = held.is_some_and(|it| it.provenance.origin() != Origin::Seed);
            theirs.push(own);
        }
        let mut theirs = theirs.into_iter();
        filling.shipped.retain(|_| theirs.next() != Some(true));
        self.each(tx, filling, |version| {
            Entries::follow(tx, version).map(drop)
        })
    }

    fn each(
        &self,
        tx: &AthanorTx<'_, '_>,
        filling: Filling,
        then: impl Fn(&Manifest) -> Result<(), Refusal>,
    ) -> Result<Vec<VersionId>, Refusal> {
        let mut stored = Vec::new();
        for (Shipped(version), blob, charge) in filling.shipped {
            rows::store(tx, &version, (blob, charge), &Provenance::Seed {})?;
            then(&version.manifest)?;
            stored.extend(VersionId::of(&version.manifest.entry));
        }
        Ok(stored)
    }
}

/// Fills each athanor with what the release ships, as it is made. The rows
/// and this consumer's place are one commit.
///
/// A reaction writes rows and waits for nothing, and bytes are staged before
/// a row can take them. So one that finds none staged asks for them and has
/// its record come again: `run` stops handing records out, stages them, and
/// goes on.
pub(crate) struct Fill {
    core: Arc<Core>,
    /// The athanor whose bytes are asked for.
    wanted: Mutex<Option<AthanorId>>,
    ready: Mutex<HashMap<AthanorId, Result<Filling, Refusal>>>,
    /// Stops the handing out of records.
    stop: Mutex<Option<Canceller>>,
}

impl Fill {
    pub(crate) fn start(core: &Arc<Core>) {
        let fill = Arc::new(Self {
            core: core.clone(),
            wanted: Mutex::default(),
            ready: Mutex::default(),
            stop: Mutex::default(),
        });
        let work = move |token: Token| -> BoxFuture<'static, Exit> {
            let fill = fill.clone();
            Box::pin(async move {
                fill.run(&token).await;
                Exit::Done
            })
        };
        let tasks = core.sanctum.tasks();
        tasks.run(Self::SPEC.name, Box::new(work));
    }

    async fn run(self: Arc<Self>, token: &Token) {
        let seed = Seed::new(self.core.clone());
        loop {
            let (stop, stopped) = Token::new();
            *lock(&self.stop) = Some(stop);
            let either = token.or(&stopped);
            self.core.store().consume(self.clone(), either).await;
            let wanted = lock(&self.wanted).take();
            // It ended by itself: the home is closing.
            let Some(athanor) = wanted.filter(|_| !token.is_cancelled()) else {
                return;
            };
            let filling = seed.stage(athanor, &self.core.shipped).await;
            lock(&self.ready).insert(athanor, filling);
        }
    }
}

impl Consumer for Fill {
    type Domain = CompendiumTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "compendium.fill",
        subscribes: &[ATHANOR_MADE],
        cursors: "compendium_outbox_cursors",
        parked: "compendium_parked",
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let entered = self.core.sanctum.reactions().enter(tx, record)?;
        let Entered::Athanor(grant) = entered else {
            return Ok(Reaction::Done);
        };
        let ready = lock(&self.ready).remove(&grant.athanor());
        let Some(filling) = ready else {
            *lock(&self.wanted) = Some(grant.athanor());
            if let Some(stop) = lock(&self.stop).take() {
                stop.cancel();
            }
            return Ok(Reaction::More);
        };
        // What could not be staged fails the record, which is owed again.
        Seed::new(self.core.clone()).fill(&tx.athanor(&grant), filling?)?;
        Ok(Reaction::Done)
    }
}
