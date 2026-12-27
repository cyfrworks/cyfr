// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a release ships of Aqua, read from its seed folder: the soul, the
//! rules and the files of its scrolls. `aqua.fill` gives them to each new
//! athanor, and `Crew::seed` has an athanor that was given an earlier
//! release's follow this one. What an athanor has already is told by the
//! digests, and is neither staged nor paid for again.

use std::collections::BTreeMap;
use std::io::Read;
use std::path::Path;

use arca::{AthanorTx, Blobs};
use prima::digest::Digest;
use prima::task::BoxFuture;
use prima::{AthanorId, Class, Reason, Refusal, ScopeId};

use crate::consumers::AthanorSeeder;
use crate::crew::{Crew, SeedFile, Seeding};

/// The longest a member of the crew is told, as `crew.set` takes it: a
/// person changes what was shipped by the same operation.
const MAX_TEXT_BYTES: u64 = 16 * 1024;

const MAX_FILES: usize = 1_024;
const MAX_FILE_BYTES: u64 = 1024 * 1024;
const MAX_BYTES: u64 = 16 * 1024 * 1024;
/// How many folders a file is in at most, its pack among them.
const MAX_DEPTH: usize = 8;
/// The longest path a program's session finds a file at.
const MAX_PATH_BYTES: usize = 240;

/// The instructions a scroll is: a folder below `skills` that holds none is
/// no scroll.
const SCROLL: &str = "SKILL.md";
const SCROLLS: &str = "skills";

const UNREADABLE: Refusal = Refusal::new(
    Class::Corrupt,
    Reason::new("aqua_seed_unreadable"),
    "What this release ships of Aqua could not be read.",
);
const TOO_LARGE: Refusal = Refusal::new(
    Class::Corrupt,
    Reason::new("aqua_seed_too_large"),
    "What this release ships of Aqua is larger than it may be.",
);

/// What a release ships of Aqua, read whole and checked, and stored nowhere
/// yet.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Shipped {
    soul: String,
    rules: String,
    files: BTreeMap<String, Vec<u8>>,
}

impl Shipped {
    /// From the release's seed folder `root`: `aqua/aqua.md`,
    /// `aqua/rules.md`, and each file under `aqua/scrolls` at its path below
    /// it, its pack first. Anything there that is neither a file nor a
    /// folder, a link above all, refuses the whole of it, and so does a file
    /// that says nothing.
    pub fn read(root: &Path) -> Result<Self, Refusal> {
        let root = root.join("aqua");
        is_folder(&root)?;
        let soul = text(&root.join("aqua.md"))?;
        // Its settings stand before what it says. They name the tools of the
        // release that reads them there, and a revision keeps its own.
        let soul = soul.strip_prefix("---\n");
        let (_, soul) = soul
            .and_then(|it| it.split_once("\n---\n"))
            .ok_or(UNREADABLE)?;
        let soul = soul.trim_matches('\n').to_owned();
        if is_blank(soul.as_bytes()) {
            return Err(UNREADABLE);
        }
        let rules = text(&root.join("rules.md"))?;
        if is_blank(rules.as_bytes()) {
            return Err(UNREADABLE);
        }
        Ok(Self {
            soul,
            rules: rules.trim_matches('\n').to_owned(),
            files: scrolls(&root.join("scrolls"))?,
        })
    }

    /// What a person's Aqua is told of who it is.
    pub fn soul(&self) -> &str {
        &self.soul
    }

    /// What every one of the crew is told besides.
    pub fn rules(&self) -> &str {
        &self.rules
    }

    /// Each file of the scrolls, by where a session finds it.
    pub fn files(&self) -> &BTreeMap<String, Vec<u8>> {
        &self.files
    }
}

fn is_folder(path: &Path) -> Result<(), Refusal> {
    let about = std::fs::symlink_metadata(path).map_err(|_| UNREADABLE)?;
    about.is_dir().then_some(()).ok_or(UNREADABLE)
}

/// A file of at most `most` bytes. A link and a folder are no file.
fn file(path: &Path, most: u64) -> Result<Vec<u8>, Refusal> {
    let about = std::fs::symlink_metadata(path).map_err(|_| UNREADABLE)?;
    if !about.is_file() {
        return Err(UNREADABLE);
    }
    let opened = std::fs::File::open(path).map_err(|_| UNREADABLE)?;
    let mut bytes = Vec::new();
    let read = opened.take(most + 1).read_to_end(&mut bytes);
    if read.map_err(|_| UNREADABLE)? as u64 > most {
        return Err(TOO_LARGE);
    }
    Ok(bytes)
}

fn text(path: &Path) -> Result<String, Refusal> {
    String::from_utf8(file(path, MAX_TEXT_BYTES)?).map_err(|_| UNREADABLE)
}

/// Whether they are a text of nothing but white space, in any script. What is
/// no text says something.
fn is_blank(bytes: &[u8]) -> bool {
    std::str::from_utf8(bytes).is_ok_and(|text| text.trim().is_empty())
}

/// Whether `name` is one a file or a folder of a pack is called on every
/// machine a session runs on.
fn is_name(name: &str) -> bool {
    let plain = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-');
    !matches!(name, "" | "." | "..") && name.bytes().all(plain)
}

/// Every file below `folder`, by its path there.
fn scrolls(folder: &Path) -> Result<BTreeMap<String, Vec<u8>>, Refusal> {
    is_folder(folder)?;
    let mut files = BTreeMap::new();
    let mut bytes = 0;
    // The folders of the scrolls themselves: `<pack>/skills/<scroll>/`.
    let mut found = Vec::new();
    let mut folders = vec![(folder.to_owned(), String::new(), 0)];
    while let Some((folder, below, depth)) = folders.pop() {
        for item in std::fs::read_dir(folder).map_err(|_| UNREADABLE)? {
            let item = item.map_err(|_| UNREADABLE)?;
            let name = item.file_name();
            let name = name.to_str().filter(|it| is_name(it)).ok_or(UNREADABLE)?;
            let path = format!("{below}{name}");
            if path.len() > MAX_PATH_BYTES {
                return Err(TOO_LARGE);
            }
            let kind = item.file_type().map_err(|_| UNREADABLE)?;
            if kind.is_dir() {
                if depth == MAX_DEPTH {
                    return Err(TOO_LARGE);
                }
                let inside = format!("{path}/");
                if depth == 2 && below.ends_with(&format!("/{SCROLLS}/")) {
                    found.push(inside.clone());
                }
                folders.push((item.path(), inside, depth + 1));
                continue;
            }
            // What is of no pack is found by no session.
            if depth == 0 {
                return Err(UNREADABLE);
            }
            let read = file(&item.path(), MAX_FILE_BYTES)?;
            if is_blank(&read) {
                return Err(UNREADABLE);
            }
            bytes += read.len() as u64;
            if files.len() == MAX_FILES || bytes > MAX_BYTES {
                return Err(TOO_LARGE);
            }
            files.insert(path, read);
        }
    }
    let whole = |scroll: &String| files.contains_key(&format!("{scroll}{SCROLL}"));
    if found.is_empty() || !found.iter().all(whole) {
        return Err(UNREADABLE);
    }
    Ok(files)
}

/// Brings an athanor what a release ships of Aqua. Its bytes are charged to
/// the athanor they are for.
pub struct Seeder {
    blobs: Blobs,
    shipped: Shipped,
    /// Of each of its files, by its path.
    digests: BTreeMap<String, Digest>,
}

impl Seeder {
    pub fn new(blobs: Blobs, shipped: Shipped) -> Self {
        let files = shipped.files.iter();
        let digests = files.map(|(path, bytes)| (path.clone(), Digest::of(bytes)));
        Self {
            blobs,
            digests: digests.collect(),
            shipped,
        }
    }
}

impl AthanorSeeder for Seeder {
    fn lacks(&self, rows: &AthanorTx<'_, '_>) -> Result<Option<Vec<String>>, Refusal> {
        Crew::lacks(rows, &self.shipped.soul, &self.shipped.rules, &self.digests)
    }

    fn stage(
        &self,
        athanor: AthanorId,
        lacks: Vec<String>,
    ) -> BoxFuture<'_, Result<Seeding, Refusal>> {
        Box::pin(async move {
            let Shipped { soul, rules, files } = &self.shipped;
            let named = |path: String| {
                let bytes = files.get(&path).ok_or(UNREADABLE)?;
                Ok::<_, Refusal>((path, bytes))
            };
            let lacks: Vec<_> = lacks.into_iter().map(named).collect::<Result<_, _>>()?;
            let mut staged = Vec::with_capacity(lacks.len());
            // Whoever is given no bytes needs no room, and is not asked for
            // any.
            if !lacks.is_empty() {
                let bytes = lacks.iter().map(|(_, bytes)| bytes.len() as u64).sum();
                let mut charge = self.blobs.charge(athanor, bytes).await?;
                for (path, bytes) in lacks {
                    let part = charge.part(bytes.len() as u64)?;
                    let blob = self
                        .blobs
                        .stage(ScopeId::Athanor(athanor), &part, bytes.clone());
                    staged.push(SeedFile {
                        path,
                        staged: blob.await?,
                        charge: part,
                    });
                }
            }
            Ok(Seeding {
                soul: soul.clone(),
                rules: rules.clone(),
                ships: self.digests.clone(),
                files: staged,
            })
        })
    }
}
