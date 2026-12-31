// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Compendium for another crate's tests: the entries of the seed folder, held
//! by every athanor there is, and builds that answer at once.

use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};

use arca::{AthanorRead, Lane};
use prima::digest::Digest;
use prima::entry::{EntryKind, compare_versions};
use prima::task::BoxFuture;
use prima::{AthanorId, EntryRef, Refusal, Revision, ScopeSet};
use sanctum::cards::Code;
use sanctum::testing::NoQuota;
use sanctum::{EntryFacts, Sanctum};

use crate::activation::Active;
use crate::bundle::Files;
use crate::component;
use crate::manifest::{MANIFEST, Manifest};
use crate::ops::registry::Registry;
use crate::registry;
use crate::rows::{self, Activated, Changes, Held};
use crate::scroll::{self, SCROLL_BOUNDS};
use crate::seed::{self, FETCHED};
use crate::version::{Content, Provenance, Version, page_files};
use crate::{
    BuildOrder, BuildOutput, BuildRefusal, BuildRunner, Compendium, Core, Output, Shipped,
    Toolchain, VersionId, bundle, entries,
};

/// One version a shelf has, and its bytes.
#[derive(Clone)]
struct Listed {
    held: Held,
    bytes: Arc<Vec<u8>>,
}

/// The entries every athanor holds in a test, by their versions. The latest
/// of each is the active one. It begins with every version in the release's
/// seed folder, each as its own manifest has it.
#[derive(Clone)]
pub struct Shelf(Arc<BTreeMap<EntryRef, Listed>>);

/// The release's seed folder, from this checkout.
pub fn seed_folder() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../seed")
}

/// Every version in the seed folder, by its reference.
pub fn seed_entries() -> Vec<EntryRef> {
    let below = |path: PathBuf| {
        let found = std::fs::read_dir(path).expect("the seed folder is there");
        let mut named: Vec<_> = found
            .map(|it| it.expect("it is read").file_name().into_string())
            .map(|it| it.expect("a name is text"))
            .collect();
        named.sort();
        named
    };
    let root = seed_folder().join("entries/local");
    let mut entries = Vec::new();
    for kind in below(root.clone()) {
        for name in below(root.join(&kind)) {
            for version in below(root.join(&kind).join(&name)) {
                let entry = EntryRef::parse(&format!("{kind}:local.{name}:{version}"));
                entries.push(entry.expect("a folder names an entry"));
            }
        }
    }
    entries
}

/// A version of the seed folder as it is listed: its manifest is read whole,
/// and its bytes are the folder's. That they are a component the runner
/// admits is `Shipped::read`'s to find.
fn listed(entry: &EntryRef) -> Listed {
    let folder = seed_folder()
        .join("entries/local")
        .join(entry.kind.letter().to_string())
        .join(entry.name())
        .join(entry.version().unwrap_or_default());
    let manifest = std::fs::read(folder.join(MANIFEST)).expect("it has a manifest");
    let manifest = Manifest::read(entry, &manifest).expect("its manifest reads");
    let bytes = match entry.kind {
        EntryKind::Reagent => std::fs::read(folder.join("reagent.wasm")).expect("it is built"),
        EntryKind::Tincture => bundle::write(&page_files(below(folder))),
        EntryKind::Scroll => {
            let mut files = below(folder);
            files.remove(MANIFEST);
            bundle::write(&files)
        }
    };
    list(manifest, bytes)
}

/// Every file below `folder`, by its path, but for the packages a build
/// fetched. A link is none, as `Shipped::read` has it.
fn below(folder: PathBuf) -> Files {
    let mut files = Files::new();
    let mut folders = vec![(folder, String::new())];
    while let Some((folder, below)) = folders.pop() {
        for item in std::fs::read_dir(folder).expect("a folder is read") {
            let item = item.expect("it is read");
            let named = item.file_name().into_string().expect("a name is text");
            let path = format!("{below}{named}");
            // Of the item itself, whatever a link leads to.
            let kind = item.file_type().expect("it is of a kind");
            if kind.is_dir() {
                if named != FETCHED {
                    folders.push((item.path(), format!("{path}/")));
                }
            } else {
                assert!(kind.is_file(), "{path} is no file");
                files.insert(path, std::fs::read(item.path()).expect("a file is read"));
            }
        }
    }
    files
}

fn list(manifest: Manifest, bytes: Vec<u8>) -> Listed {
    let scroll = (manifest.entry.kind == EntryKind::Scroll).then(|| {
        let files = bundle::read(&bytes, SCROLL_BOUNDS).expect("a scroll is an archive");
        scroll::listed(&files)
    });
    Listed {
        held: Held {
            manifest,
            artifact: Digest::of(&bytes),
            bytes: bytes.len() as u64,
            wit: None,
            functions: None,
            // Bytes that nobody reads may be no component.
            libraries: component::libraries(&bytes).unwrap_or_default(),
            scroll,
            provenance: Provenance::Seed {},
            drew_on: ScopeSet::new(),
            chosen: true,
        },
        bytes: Arc::new(bytes),
    }
}

impl Default for Shelf {
    fn default() -> Self {
        static SHIPPED: OnceLock<Shelf> = OnceLock::new();
        let read = || {
            let entries = seed_entries().into_iter();
            Self(Arc::new(
                entries.map(|it| (it.clone(), listed(&it))).collect(),
            ))
        };
        SHIPPED.get_or_init(read).clone()
    }
}

impl Shelf {
    /// The same shelf with the version `entry` names, of this manifest and
    /// these bytes. The bytes are read by nobody.
    pub fn with(mut self, entry: &EntryRef, manifest: &str, artifact: Vec<u8>) -> Self {
        let manifest = Manifest::read(entry, manifest.as_bytes()).expect("the manifest reads");
        Arc::make_mut(&mut self.0).insert(entry.clone(), list(manifest, artifact));
        self
    }

    /// Every version it has.
    pub fn entries(&self) -> impl Iterator<Item = &EntryRef> {
        self.0.keys()
    }

    pub(crate) fn held(&self, entry: &EntryRef) -> Option<Held> {
        let found = match entry.version() {
            Some(_) => self.0.get(entry),
            None => {
                let versions = self.0.iter().filter(|(it, _)| it.unversioned() == *entry);
                let version = |it: &EntryRef| it.version().unwrap_or_default().to_owned();
                let latest =
                    versions.max_by(|(a, _), (b, _)| compare_versions(&version(a), &version(b)));
                latest.map(|(_, listed)| listed)
            }
        };
        found.map(|listed| listed.held.clone())
    }

    pub(crate) fn bytes(&self, digest: Digest) -> Option<Vec<u8>> {
        let mut listed = self.0.values();
        let found = listed.find(|it| it.held.artifact == digest);
        found.map(|it| it.bytes.to_vec())
    }

    /// A Compendium whose every athanor holds these.
    pub fn compendium(self, sanctum: Arc<Sanctum>) -> Compendium {
        let builds = Arc::new(FakeBuilds::default());
        let core = Core::new(
            sanctum,
            builds,
            Arc::new(sanctum::testing::Outside::default()),
            Arc::new(NoQuota),
            Vec::new(),
        );
        Compendium::of(Core {
            listed: Some(self),
            ..core
        })
    }

    /// What the Gate is told of these.
    pub fn facts(self) -> Facts {
        Facts(self)
    }
}

/// What the Gate is told of every entry in the seed folder.
pub fn facts() -> Facts {
    Shelf::default().facts()
}

pub struct Facts(Shelf);

impl EntryFacts for Facts {
    fn in_use(
        &self,
        _rows: &AthanorRead<'_, '_>,
        entry: &EntryRef,
    ) -> Result<Option<Code>, Refusal> {
        Ok(self.0.held(entry).map(|held| held.code()))
    }

    fn makers(
        &self,
        _rows: &AthanorRead<'_, '_>,
        _entry: &EntryRef,
    ) -> Result<Vec<(Digest, String)>, Refusal> {
        // All it has is from one.
        Ok(Vec::new())
    }
}

/// Stores `shipped` in `athanor`, and has each run there that nothing of its entry
/// did before.
pub async fn fill(
    compendium: &Arc<Compendium>,
    athanor: AthanorId,
    shipped: &[Shipped],
) -> Result<Vec<VersionId>, Refusal> {
    let filling = compendium.seed().stage(athanor, shipped).await?;
    let filled = compendium.core.store().write(Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor);
        seed::stores(tx, &tx.athanor(&grant), filling)
    });
    filled.await
}

/// Keeps `one` in `athanor` as a version that is from where `from` says, which
/// nobody chose yet.
pub async fn keeps(
    compendium: &Arc<Compendium>,
    athanor: AthanorId,
    one: Shipped,
    from: Provenance,
) -> Result<(), Refusal> {
    let put = compendium.core.stage_version(athanor, &one.0, from).await?;
    let kept = compendium.core.store().write(Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor);
        rows::store(&tx.athanor(&grant), &one.0, put, &ScopeSet::new())
    });
    kept.await
}

/// Has `athanor` use registries, each with the credential it is given, as its
/// person having signed for each would.
pub async fn chooses(compendium: &Arc<Compendium>, athanor: AthanorId, registries: Vec<Registry>) {
    let used = compendium.core.store().write(Lane::Normal, move |tx| {
        let rows = tx.athanor(&arca::testkit::athanor(tx, athanor));
        let (before, at) = registry::own(&rows)?;
        let next = registry::Settings {
            registries,
            ..before
        };
        registry::keeps(&rows, &next, at).map(drop)
    });
    used.await.expect("the settings are written");
}

/// Has the person of `athanor` place `namespaces`, each at its registry and
/// held to its key, beside the registries they use.
pub async fn places(
    compendium: &Arc<Compendium>,
    athanor: AthanorId,
    namespaces: Vec<crate::ops::registry::Namespace>,
) {
    let placed = compendium.core.store().write(Lane::Normal, move |tx| {
        let rows = tx.athanor(&arca::testkit::athanor(tx, athanor));
        let (before, at) = registry::own(&rows)?;
        let next = registry::Settings {
            namespaces,
            ..before
        };
        registry::keeps(&rows, &next, at).map(drop)
    });
    placed.await.expect("the settings are written");
}

/// A scroll of `files` at the version `entry` names, as a release ships one.
pub fn scroll(entry: &EntryRef, files: &[(&str, &[u8])]) -> Shipped {
    let manifest = format!(
        r#"{{"name":"{}","publisher":"{}","version":"{}","scroll":{{}}}}"#,
        entry.name(),
        entry.namespace(),
        entry.version().unwrap_or_default()
    );
    let manifest = Manifest::read(entry, manifest.as_bytes()).expect("the manifest reads");
    let file = |(path, bytes): &(&str, &[u8])| ((*path).to_owned(), bytes.to_vec());
    let files = Content::Scroll(files.iter().map(file).collect());
    let version = Version::of(manifest, files).expect("the files are a scroll's");
    Shipped(Arc::new(version))
}

/// Has `athanor` use the scrolls `shipped` and no others: those it used are
/// removed, as their person removes one.
pub async fn uses(
    compendium: &Arc<Compendium>,
    athanor: AthanorId,
    shipped: &[Shipped],
) -> Result<(), Refusal> {
    let removed = compendium.core.store().write(Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor);
        let rows = tx.athanor(&grant);
        for used in scroll::active(&rows)? {
            entries::removes(&rows, &used.entry.unversioned())?;
        }
        Ok::<_, Refusal>(())
    });
    removed.await?;
    fill(compendium, athanor, shipped).await.map(drop)
}

/// Removes the entry of `made`, as its person does, and has `made` run by its
/// name, as one does that was built again from what `drew_on` names.
pub async fn made_anew(
    compendium: &Arc<Compendium>,
    athanor: AthanorId,
    made: Shipped,
    drew_on: ScopeSet,
) -> Result<(), Refusal> {
    let seeded = Provenance::Seed {};
    let put = compendium.core.stage_version(athanor, &made.0, seeded);
    let put = put.await?;
    let made = compendium.core.store().write(Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor);
        let (rows, version) = (tx.athanor(&grant), &made.0.manifest);
        entries::removes(&rows, &version.entry.unversioned())?;
        rows::store(&rows, &made.0, put, &drew_on)?;
        let number = version.entry.version().unwrap_or_default();
        let next = Activated {
            active: Active::shipped(number, Revision(0)),
            changes: None,
        };
        rows::activate(&rows, version, None, &next)
    });
    made.await
}

/// Has `changes` stand of the defaults of `entry`, which runs, as a turn that
/// had read `sources` writes them.
pub async fn changed(
    compendium: &Arc<Compendium>,
    athanor: AthanorId,
    entry: &EntryRef,
    changes: &str,
    sources: ScopeSet,
) -> Result<(), Refusal> {
    let (entry, text) = (entry.unversioned(), changes.to_owned());
    let allowance = compendium.core.blobs.allowance(athanor).await?;
    let changed = compendium.core.store().write(Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor);
        let rows = tx.athanor(&grant);
        let before = rows::activated(&rows, &entry)?
            .ok_or(rows::NOT_FOUND)?
            .changes;
        let active = rows::find(&rows, &entry)?.ok_or(rows::NOT_FOUND)?.manifest;
        let versions = rows::manifests(&rows, &entry)?;
        let changes = Changes::of(text, sources, &active, &versions)?;
        rows::change(&rows, &entry, before.as_ref(), Some(&changes), &allowance)
    });
    changed.await
}

/// Builds that end at once: each source tree has the output or the refusal a
/// test gave it, and every other has none.
#[derive(Default)]
pub struct FakeBuilds {
    made: HashMap<Digest, Made>,
}

/// What a build came to: each output by its path, or why there is none.
pub type Made = Result<Vec<(String, Vec<u8>)>, BuildRefusal>;

impl FakeBuilds {
    /// `sources` is what a tree's files hash to as one (`FakeBuilds::sources`),
    /// and `made` each output by its path.
    pub fn builds(mut self, sources: Digest, made: Made) -> Self {
        self.made.insert(sources, made);
        self
    }

    /// What an order of these files names its sources by.
    pub fn sources(files: &[(String, Vec<u8>)]) -> Digest {
        Digest::of(&bundle::write(&files.iter().cloned().collect()))
    }

    fn output(&self, order: &BuildOrder) -> Result<BuildOutput, BuildRefusal> {
        let made = self.made.get(&order.sources).cloned();
        let made = made.unwrap_or(Err(BuildRefusal::Unavailable))?;
        let output = |(path, bytes): (String, Vec<u8>)| Output {
            digest: Digest::of(&bytes),
            path,
            bytes,
        };
        let embedded = |library: &crate::Library| crate::Embedded {
            entry: library.entry.clone(),
            digest: library.digest,
        };
        Ok(BuildOutput {
            outputs: made.into_iter().map(output).collect(),
            libraries: order.libraries.iter().map(embedded).collect(),
            toolchain: Some(Digest::of(order.toolchain.as_bytes())),
            log: format!("built {} files\n", order.files.len()),
        })
    }
}

impl BuildRunner for FakeBuilds {
    fn run(&self, order: BuildOrder) -> BoxFuture<'_, Result<BuildOutput, BuildRefusal>> {
        let output = self.output(&order);
        Box::pin(async { output })
    }

    fn toolchains(
        &self,
        _athanor: AthanorId,
    ) -> BoxFuture<'_, Result<Option<Vec<Toolchain>>, BuildRefusal>> {
        let toolchain = |name: &str| Toolchain {
            name: name.to_owned(),
            digest: Digest::of(name.as_bytes()),
        };
        let both = ["javascript", "rust"].map(toolchain).to_vec();
        Box::pin(async { Ok(Some(both)) })
    }
}

#[cfg(all(test, unix))]
mod tests {
    use std::os::unix::fs::symlink;

    use super::*;

    #[test]
    fn what_a_build_fetched_is_not_listed_and_a_link_of_its_name_is_no_folder() {
        let root = std::env::temp_dir().join(format!("cyfr-shelf-{}", std::process::id()));
        let entry = root.join("entry");
        std::fs::create_dir_all(entry.join("node_modules/.bin")).unwrap();
        std::fs::write(entry.join("node_modules/a.js"), "0").unwrap();
        symlink("../a.js", entry.join("node_modules/.bin/a")).unwrap();
        std::fs::write(entry.join("index.html"), "0").unwrap();
        let listed = below(entry.clone());
        std::fs::rename(entry.join("node_modules"), root.join("elsewhere")).unwrap();
        symlink(root.join("elsewhere"), entry.join("node_modules")).unwrap();
        let linked = std::panic::catch_unwind(|| below(entry));
        std::fs::remove_dir_all(root).unwrap();
        assert_eq!(listed.keys().collect::<Vec<_>>(), ["index.html"]);
        assert!(linked.is_err());
    }
}
