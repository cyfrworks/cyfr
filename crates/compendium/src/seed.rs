// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The entries a release ships, read from its folder and stored in an
//! athanor as they are.
//!
//! A shipped version is read whole and checked before anything is stored:
//! its manifest, a reagent's component, a tincture's files. Nothing of it
//! is run.

use std::collections::BTreeMap;
use std::path::Path;
use std::sync::Arc;

use arca::{AthanorTx, Consumer, ConsumerSpec, Delivered, Reaction, WriteTx};
use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::{Class, EntryRef, Reason, Refusal};
use sanctum::{ATHANOR_MADE, Entered};

use crate::Compendium;
use crate::entries::EntryView;
use crate::entries::Shelf;
use crate::frames::content_type;
use crate::manifest::{MAX_MANIFEST_BYTES, Manifest, is_page_path};
use crate::rows::{self, Stored, Version};
use crate::tables::CompendiumTables;

/// The seed entries this release loads into an athanor.
pub const SHIPPED: [&str; 3] = [
    "r:local.http:2.0.4",
    "r:local.openai:2.0.3",
    "t:local.weather-lookup:0.5.0",
];

/// The most bytes a reagent's component spans.
const MAX_REAGENT_BYTES: u64 = 16 * 1024 * 1024;
const MAX_FILE_BYTES: u64 = 8 * 1024 * 1024;
const MAX_FILES: usize = 256;
const MAX_TINCTURE_BYTES: u64 = 32 * 1024 * 1024;
const MAX_DEPTH: usize = 8;

/// What a WebAssembly component begins with: the magic, then the version
/// and layer of a component.
const COMPONENT: [u8; 8] = [0x00, 0x61, 0x73, 0x6d, 0x0d, 0x00, 0x01, 0x00];

const MISSING: Refusal = Refusal::new(
    Class::Corrupt,
    Reason::new("seed_unreadable"),
    "A shipped entry could not be read.",
);
const NOT_A_COMPONENT: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("reagent_invalid"),
    "The reagent is not a WebAssembly component.",
);
const TOO_LARGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("entry_too_large"),
    "The entry is too large.",
);
const NO_PAGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("tincture_invalid"),
    "The tincture does not hold the page it opens with.",
);

/// One shipped version, read and checked, and stored nowhere yet.
#[derive(Clone)]
pub struct Shipped(Arc<Version>);

impl Shipped {
    /// At its version.
    pub fn entry(&self) -> &EntryRef {
        &self.0.manifest.entry
    }

    /// Of its manifest.
    pub fn manifest(&self) -> Digest {
        self.0.manifest.digest
    }

    /// The version `entry` names, from the release's seed folder `root`,
    /// under `entries/<namespace>/<kind>/<name>/<version>`.
    pub fn read(root: &Path, entry: &EntryRef) -> Result<Self, Refusal> {
        let version = entry.version().ok_or(MISSING)?;
        let kind = entry.kind.letter().to_string();
        let folder = root
            .join("entries")
            .join(entry.namespace())
            .join(kind)
            .join(entry.name())
            .join(version);
        let manifest = file(
            &folder.join("cyfr-manifest.json"),
            MAX_MANIFEST_BYTES as u64,
        )?;
        let manifest = Manifest::read(entry, &manifest)?;
        let stored = match entry.kind {
            EntryKind::Reagent => {
                let bytes = file(&folder.join("reagent.wasm"), MAX_REAGENT_BYTES)?;
                if !bytes.starts_with(&COMPONENT) {
                    return Err(NOT_A_COMPONENT);
                }
                Version {
                    manifest,
                    artifact: Digest::of(&bytes),
                    reagent: Some(bytes),
                    files: BTreeMap::new(),
                }
            }
            EntryKind::Tincture => {
                let mut files = BTreeMap::new();
                served(&folder, "", 0, &mut files)?;
                files.remove("cyfr-manifest.json");
                let size: u64 = files.values().map(|it| it.bytes.len() as u64).sum();
                if size > MAX_TINCTURE_BYTES {
                    return Err(TOO_LARGE);
                }
                let page = manifest.page.as_ref().map(|page| page.entry.as_str());
                if !page.is_some_and(|page| files.contains_key(page)) {
                    return Err(NO_PAGE);
                }
                Version {
                    manifest,
                    artifact: digest_of(&files),
                    reagent: None,
                    files,
                }
            }
        };
        Ok(Self(Arc::new(stored)))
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

/// A file of at most `most` bytes. A link and a folder are no file.
fn file(path: &Path, most: u64) -> Result<Vec<u8>, Refusal> {
    let about = std::fs::symlink_metadata(path).map_err(|_| MISSING)?;
    if !about.is_file() {
        return Err(MISSING);
    }
    if about.len() > most {
        return Err(TOO_LARGE);
    }
    let bytes = std::fs::read(path).map_err(|_| MISSING)?;
    // It may have grown since it was measured.
    (bytes.len() as u64 <= most)
        .then_some(bytes)
        .ok_or(TOO_LARGE)
}

/// Every file below `folder` that a frame may be served, by its path.
fn served(
    folder: &Path,
    below: &str,
    depth: usize,
    files: &mut BTreeMap<String, Stored>,
) -> Result<(), Refusal> {
    if depth > MAX_DEPTH {
        return Err(TOO_LARGE);
    }
    let listed = std::fs::read_dir(folder).map_err(|_| MISSING)?;
    for item in listed {
        let item = item.map_err(|_| MISSING)?;
        let Some(name) = item.file_name().to_str().map(str::to_owned) else {
            continue;
        };
        let path = format!("{below}{name}");
        let kind = item.file_type().map_err(|_| MISSING)?;
        if kind.is_dir() {
            served(&item.path(), &format!("{path}/"), depth + 1, files)?;
        } else if let (true, true, Some(content_type)) =
            (kind.is_file(), is_page_path(&path), content_type(&path))
        {
            if files.len() == MAX_FILES {
                return Err(TOO_LARGE);
            }
            let bytes = file(&item.path(), MAX_FILE_BYTES)?;
            files.insert(
                path,
                Stored {
                    content_type,
                    bytes,
                },
            );
        }
    }
    Ok(())
}

/// What a tincture's files hash to: each path and what its bytes hash to,
/// in the order of their paths.
fn digest_of(files: &BTreeMap<String, Stored>) -> Digest {
    let mut listing = String::new();
    for (path, stored) in files {
        listing.push_str(&format!("{path}\n{}\n", Digest::of(&stored.bytes)));
    }
    Digest::of(listing.as_bytes())
}

pub struct Seed<'c> {
    pub(crate) shelf: &'c Shelf,
}

impl Seed<'_> {
    /// Stores each of `shipped` in the athanor of `tx`, and makes it the
    /// version that runs there where the athanor runs none of that entry:
    /// the version a person runs is never changed under them. A version
    /// stored before with other bytes, or given twice with other bytes,
    /// refuses the whole fill. Every row of it is written in the transaction
    /// `tx` is of: one that does not commit leaves none.
    pub fn fill(
        &self,
        tx: &AthanorTx<'_, '_>,
        shipped: &[Shipped],
    ) -> Result<Vec<EntryView>, Refusal> {
        let versions: Vec<_> = shipped.iter().map(|it| &*it.0).collect();
        match self.shelf {
            Shelf::Stored => rows::fill(tx, &versions)?,
            // A test's list is what it was made with.
            #[cfg(feature = "testkit")]
            Shelf::Listed(_) => return Err(MISSING),
        }
        let view = |version: &&Version| EntryView {
            entry: version.manifest.entry.clone(),
            manifest: version.manifest.digest,
            description: version.manifest.description.clone(),
        };
        let filled = versions.iter().map(view).collect();
        Ok(filled)
    }
}

/// Fills each athanor with what the release ships, as it is made. The rows
/// and this consumer's place are one commit.
pub(crate) struct Fill(pub(crate) Arc<Compendium>);

impl Consumer for Fill {
    type Domain = CompendiumTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "compendium.fill",
        subscribes: &[ATHANOR_MADE],
        cursors: "compendium_cursors",
        parked: "compendium_parked",
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let Self(compendium) = self;
        if let Entered::Athanor(grant) = compendium.sanctum.reactions().enter(tx, record)? {
            let athanor = tx.athanor(&grant);
            compendium.seed().fill(&athanor, &compendium.shipped)?;
        }
        Ok(Reaction::Done)
    }
}
