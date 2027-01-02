// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The rows of a person's file tree. `file.*` and what a reagent stores are
//! these same functions, each in the transaction of whoever asks. A file's
//! bytes are read and staged outside one (`bytes`, `stage`).
//!
//! No folder has a row: one is there while a file is in it, and nothing is a
//! file and a folder at once.

use arca::{
    AthanorTx, BlobRef, Blobs, Charge, HolderId, Record, Row, ScopedRead, ScopedTx, StagedBlob,
    StoreError, Value,
};
use prima::digest::Digest;
use prima::{AthanorId, Class, Reason, Refusal, ScopeId, ScopeSet};

use super::{CORRUPT, Count, natural, own, stored};
use crate::core::files::{
    FilePath, FolderPath, MAX_FILE_BYTES, MAX_FILES, Met, Path, Way, met, past,
};
use crate::rows::{read_scopes, write_scopes};
use crate::tables::{
    ADD_FILE, DROP_FILE, FILE, FILES_HELD, FILES_IN, FILES_UNDER, FILES_UPTO, FOLDER_NAMED,
    FOLDER_WHOLE, MOVE_FILE, MOVE_FOLDER, NEXT_FOLDER, REVISED, SET_FILE, SET_READ_FOR,
    SOURCES_AMONG,
};

/// How many files one transaction moves, and how many one deletes.
pub(crate) const MOVED_AT_ONCE: u64 = 5_000;
pub(super) const DELETED_AT_ONCE: u64 = 500;

pub(crate) const NO_FILE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("file_not_found"),
    "There is no such file.",
);
pub(super) const TAKEN: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("file_path_taken"),
    "Something else is already there.",
);
const INTO_ITSELF: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("folder_into_itself"),
    "A folder can't be moved into itself.",
);
const TOO_DEEP: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("file_path_too_long"),
    "The path of something in this folder would be too long there.",
);
const TOO_MANY_AT_ONCE: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("folder_too_full"),
    "This folder has too many files to move at once. Move what is in it bit by bit.",
);
const TOO_MANY: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("files_at_cap"),
    "You have as many files as this CYFR allows for one person. Delete some first.",
);
pub(super) const CHANGED: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("file_changed"),
    "This file has changed since. Look at it again.",
);
const TOO_LARGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("file_too_large"),
    "A file can have at most 20 MB.",
);

/// A file that is there.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Held {
    pub(crate) revision: u64,
    pub(crate) size: u64,
    /// In Unix milliseconds.
    pub(crate) written_at: u64,
    pub(crate) blob: BlobRef,
    /// What whoever is told of it has read: all that its bytes were written
    /// from, and what it and the folders it is in are called so from. It is
    /// empty for what its person wrote and named.
    pub(crate) drew_on: ScopeSet,
    /// Of that, what its bytes were written from. Whatever is written in their
    /// place is from whoever writes it.
    content: ScopeSet,
    /// What its name was chosen from, which stays with that.
    named: ScopeSet,
    /// And what the names of the folders it is in were.
    folders: Folders,
    holder: String,
}

struct FileRow {
    digest: Digest,
    holder: String,
    size: u64,
    revision: u64,
    written_at: u64,
    content: ScopeSet,
    named: ScopeSet,
    folders: Folders,
}

impl FileRow {
    fn drew_on(&self) -> ScopeSet {
        together([&self.content, &self.named, &self.folders.all()])
    }
}

fn together<const N: usize>(some: [&ScopeSet; N]) -> ScopeSet {
    let mut all = ScopeSet::new();
    some.into_iter().for_each(|one| all.absorb(one));
    all
}

/// What some files that `row` is of were written and named from.
fn told_from(row: &Row<'_>) -> Result<ScopeSet, StoreError> {
    let mut all = Folders::parse(row.text("folder_scopes")?)?.all();
    for of in ["source_scopes", "name_scopes"] {
        all.absorb(&read_scopes(row.text(of)?)?);
    }
    Ok(all)
}

impl Record for FileRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            digest: Digest::parse(row.text("digest")?).map_err(|_| CORRUPT)?,
            holder: row.text("holder")?.to_owned(),
            size: natural(row, "size")?,
            revision: natural(row, "revision")?,
            written_at: natural(row, "written_at")?,
            content: read_scopes(row.text("source_scopes")?)?,
            named: read_scopes(row.text("name_scopes")?)?,
            folders: Folders::parse(row.text("folder_scopes")?)?,
        })
    }
}

/// The file at `path`, or none.
pub(crate) fn find(rows: &impl ScopedRead, path: &FilePath) -> Result<Option<Held>, Refusal> {
    let row: Option<FileRow> = rows.one(FILE, [("path", Value::Text(path.as_str()))])?;
    Ok(row.map(|row| Held {
        revision: row.revision,
        size: row.size,
        written_at: row.written_at,
        blob: BlobRef {
            scope: rows.scope(),
            digest: row.digest,
            size: row.size,
        },
        drew_on: row.drew_on(),
        content: row.content,
        named: row.named,
        folders: row.folders,
        holder: row.holder,
    }))
}

struct Under {
    path: String,
    holder: HolderId,
    drew_on: ScopeSet,
}

impl Record for Under {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            path: row.text("path")?.to_owned(),
            holder: HolderId(row.text("holder")?.to_owned()),
            drew_on: told_from(row)?,
        })
    }
}

/// Up to `most` of the files in `folder`, however deep.
fn under(rows: &impl ScopedRead, folder: &FolderPath, most: u64) -> Result<Vec<Under>, StoreError> {
    let end = folder.end();
    let within = [
        ("after", Value::Text(folder.as_str())),
        ("end", Value::Text(&end)),
        ("most", stored(most)),
    ];
    rows.many(FILES_UNDER, within)
}

/// What some files drew on.
struct Among(ScopeSet);

impl Record for Among {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        told_from(row).map(Self)
    }
}

/// What every file drew on whose path is `from` or after it, and before
/// `end`, or none where there is none.
fn among(rows: &impl ScopedRead, from: &str, end: &str) -> Result<Option<ScopeSet>, StoreError> {
    let between = [("from", Value::Text(from)), ("end", Value::Text(end))];
    let found: Vec<Among> = rows.many(SOURCES_AMONG, between)?;
    let is_there = !found.is_empty();
    let mut all = ScopeSet::new();
    found.iter().for_each(|Among(one)| all.absorb(one));
    Ok(is_there.then_some(all))
}

/// What each folder on a path was named from, the outermost first, but for
/// `data/`. Every file in a folder says the same of that one and of those it is
/// in, so none that goes takes it along, and says it of no other folder.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Folders(Vec<ScopeSet>);

impl Folders {
    /// A list of scopes for each, which ends its line.
    fn parse(text: &str) -> Result<Self, StoreError> {
        text.lines()
            .map(read_scopes)
            .collect::<Result<_, _>>()
            .map(Self)
    }

    fn text(&self) -> Result<String, StoreError> {
        let lines = self.0.iter().map(|named| Ok(write_scopes(named)? + "\n"));
        lines.collect()
    }

    fn all(&self) -> ScopeSet {
        let mut all = ScopeSet::new();
        self.0.iter().for_each(|named| all.absorb(named));
        all
    }

    /// Of the `most` outermost.
    fn outer(mut self, most: usize) -> Result<Self, StoreError> {
        let has_all = self.0.len() >= most;
        self.0.truncate(most);
        has_all.then_some(self).ok_or(CORRUPT)
    }
}

impl Record for Folders {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Self::parse(row.text("folder_scopes")?)
    }
}

/// What the folders of `path` are called so from as something comes to be
/// there, put there by somebody who had read what `drew_on` names. One that is
/// there has its name already, and any other gets it by this.
fn folders_from(
    rows: &impl ScopedRead,
    path: &FilePath,
    drew_on: &ScopeSet,
) -> Result<Folders, StoreError> {
    let on_path: Vec<&str> = path.folders().collect();
    let mut from = Folders(Vec::new());
    for (below, folder) in on_path.iter().enumerate() {
        if let Some(there) = in_folder(rows, folder)? {
            from = there.outer(on_path.len() - below)?;
            break;
        }
    }
    from.0.resize(on_path.len(), drew_on.clone());
    Ok(from)
}

/// What some file in `folder`, however deep, says of the folders it is in, or
/// none where there is no such folder.
fn in_folder(rows: &impl ScopedRead, folder: &str) -> Result<Option<Folders>, StoreError> {
    let end = past(folder);
    let within = [("folder", Value::Text(folder)), ("end", Value::Text(&end))];
    rows.one(FOLDER_NAMED, within)
}

/// What everything in `folder` drew on, by which the folder is there and is
/// called so, or none where there is no such folder.
pub(crate) fn there_by(
    rows: &impl ScopedRead,
    folder: &FolderPath,
) -> Result<Option<ScopeSet>, Refusal> {
    Ok(among(rows, folder.as_str(), &folder.end())?)
}

/// What the file drew on that keeps a folder `path` is in from being one, or
/// none where each may be one: none of them is a file.
fn held_up_by(rows: &impl ScopedRead, path: &FilePath) -> Result<Option<ScopeSet>, Refusal> {
    for above in path.above() {
        let file: Option<FileRow> = rows.one(FILE, [("path", Value::Text(above))])?;
        if let Some(file) = file {
            return Ok(Some(file.drew_on()));
        }
    }
    Ok(None)
}

/// Whether every folder that a file at `path` is in may be one.
pub(crate) fn may_hold(rows: &impl ScopedRead, path: &FilePath) -> Result<bool, Refusal> {
    Ok(held_up_by(rows, path)?.is_none())
}

/// What whatever is in the way of a file at `path` drew on, or none where one
/// may come to be there: nothing is there yet, and every folder it would be in
/// may be one. Whoever is told that the place is taken is told of that.
pub(crate) fn taken_by(
    rows: &impl ScopedRead,
    path: &FilePath,
) -> Result<Option<ScopeSet>, Refusal> {
    if let Some(file) = find(rows, path)? {
        return Ok(Some(file.drew_on));
    }
    match there_by(rows, &path.as_folder())? {
        None => held_up_by(rows, path),
        folder => Ok(folder),
    }
}

/// Whether a file may come to be at `path`.
pub(crate) fn is_free(rows: &impl ScopedRead, path: &FilePath) -> Result<bool, Refusal> {
    Ok(taken_by(rows, path)?.is_none())
}

/// Whether an athanor may have so many files `more`, beside those it has and
/// those its person accepted that are not in their places yet: whatever was
/// accepted finds its room there, however many files came meanwhile.
pub(super) fn has_room_for(rows: &impl ScopedRead, more: usize) -> Result<bool, StoreError> {
    let held: Option<Count> = rows.one(FILES_HELD, ())?;
    Ok(held.map_or(0, |held| held.0) + more as u64 <= MAX_FILES)
}

/// Refuses a new file at `path` where it may not come to be, or where its
/// athanor has as many as it may.
pub(crate) fn may_add(rows: &impl ScopedRead, path: &FilePath) -> Result<(), Refusal> {
    if !is_free(rows, path)? {
        return Err(TAKEN);
    }
    if !has_room_for(rows, 1)? {
        return Err(TOO_MANY);
    }
    Ok(())
}

/// What is at a path, a file or a folder with everything in it, for whoever
/// is asked about all of it at once.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Whole {
    pub(crate) files: u64,
    pub(crate) size: u64,
    /// Of the revision of each file: with any of them written, brought there
    /// or gone it is another.
    pub(crate) digest: Digest,
    pub(crate) drew_on: ScopeSet,
}

impl Whole {
    fn of(files: Vec<InWhole>) -> Option<Self> {
        let mut revisions = Vec::new();
        let (mut count, mut size, mut drew_on) = (0, 0, ScopeSet::new());
        for part in &files {
            count += part.files;
            size += part.size;
            revisions.extend(part.revisions.split(','));
            drew_on.absorb(&part.drew_on);
        }
        revisions.sort_unstable();
        (count > 0).then(|| Self {
            files: count,
            size,
            digest: Digest::of(revisions.join(",").as_bytes()),
            drew_on,
        })
    }
}

/// The files of a folder that were written from the same.
struct InWhole {
    files: u64,
    size: u64,
    /// Of each, with a comma between them.
    revisions: String,
    drew_on: ScopeSet,
}

impl Record for InWhole {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            files: natural(row, "n")?,
            size: natural(row, "size")?,
            revisions: row.text("revisions")?.to_owned(),
            drew_on: told_from(row)?,
        })
    }
}

/// All of the folder, or none where there is no such folder.
fn whole_folder(rows: &impl ScopedRead, folder: &FolderPath) -> Result<Option<Whole>, StoreError> {
    let end = folder.end();
    let within = [
        ("after", Value::Text(folder.as_str())),
        ("end", Value::Text(&end)),
    ];
    Ok(Whole::of(rows.many(FOLDER_WHOLE, within)?))
}

fn whole_file(file: &Held) -> Option<Whole> {
    Whole::of(vec![InWhole {
        files: 1,
        size: file.size,
        revisions: file.revision.to_string(),
        drew_on: file.drew_on.clone(),
    }])
}

/// Something directly in a folder.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Entry {
    /// By its name, which ends in `/`.
    Folder(String),
    File {
        name: String,
        size: u64,
        revision: u64,
        written_at: u64,
    },
}

impl Entry {
    /// Its name, with the `/` of a folder's.
    pub(crate) fn name(&self) -> &str {
        match self {
            Self::Folder(name) | Self::File { name, .. } => name,
        }
    }
}

struct InFolder {
    path: String,
    size: u64,
    revision: u64,
    written_at: u64,
}

impl Record for InFolder {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            path: row.text("path")?.to_owned(),
            size: natural(row, "size")?,
            revision: natural(row, "revision")?,
            written_at: natural(row, "written_at")?,
        })
    }
}

/// The path of a folder that a file is directly in.
struct Folder(String);

impl Record for Folder {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self(row.text("folder")?.to_owned()))
    }
}

/// Up to `most` of what is directly in `folder`, in the order of the names,
/// from the one after `after`. An `after` that ends in `/` is a folder's.
pub(crate) fn list(
    rows: &impl ScopedRead,
    folder: &FolderPath,
    after: &str,
    most: usize,
) -> Result<Vec<Entry>, Refusal> {
    let (within, end) = (folder.as_str(), folder.end());
    let mut after = format!("{within}{after}");
    let files = [
        ("folder", Value::Text(within)),
        ("after", Value::Text(&after)),
        ("most", stored(most as u64)),
    ];
    let files: Vec<InFolder> = rows.many(FILES_IN, files)?;
    let mut found = Vec::new();
    for file in files {
        let name = file.path.strip_prefix(within).ok_or(CORRUPT)?;
        found.push(Entry::File {
            name: name.to_owned(),
            size: file.size,
            revision: file.revision,
            written_at: file.written_at,
        });
    }
    for _ in 0..most {
        // Whatever is in a folder that was named is passed over with it.
        if after != within && after.ends_with('/') {
            after = past(&after);
        }
        let next = [("after", Value::Text(&after)), ("end", Value::Text(&end))];
        let Some(Folder(path)) = rows.one(NEXT_FOLDER, next)? else {
            break;
        };
        let below = path.strip_prefix(within).ok_or(CORRUPT)?;
        let name = below.split_inclusive('/').next().ok_or(CORRUPT)?;
        after = format!("{within}{name}");
        found.push(Entry::Folder(name.to_owned()));
    }
    found.sort_by(|one, other| one.name().cmp(other.name()));
    found.truncate(most);
    Ok(found)
}

/// What whoever is told of `listed`, which `list` found in `folder`, has read.
/// Whoever wrote a file named it, and a folder is called as it is by all that is
/// in it.
pub(crate) fn listed_from(
    rows: &impl ScopedRead,
    folder: &FolderPath,
    listed: &[Entry],
) -> Result<ScopeSet, Refusal> {
    let (Some(first), Some(last)) = (listed.first(), listed.last()) else {
        return Ok(ScopeSet::new());
    };
    let at = |entry: &Entry| format!("{}{}", folder.as_str(), entry.name());
    let end = match last {
        Entry::Folder(_) => past(&at(last)),
        // No path has this in it, so none is between the file's and this.
        Entry::File { .. } => format!("{}\0", at(last)),
    };
    Ok(among(rows, &at(first), &end)?.unwrap_or_default())
}

/// Bytes on the disk, with what its person was charged for them, for a
/// transaction to put in their tree.
#[must_use]
pub(crate) struct Staged {
    pub(crate) blob: StagedBlob,
    pub(crate) charge: Charge,
}

/// How a file stands, and what it drew on: at 0 of either and on nothing where
/// there is none.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Stands {
    pub(crate) revision: u64,
    pub(crate) size: u64,
    pub(crate) drew_on: ScopeSet,
}

impl Stands {
    pub(crate) fn of(file: Option<&Held>) -> Self {
        Self {
            revision: file.map_or(0, |file| file.revision),
            size: file.map_or(0, |file| file.size),
            drew_on: file.map_or_else(ScopeSet::new, |file| file.drew_on.clone()),
        }
    }
}

/// What a write came to, and how the file stands.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Wrote {
    /// It has what was to be written, by this.
    Written(Stands),
    /// It had that already, whoever wrote it, and nothing was written.
    Had(Stands),
    /// It is another than was seen, and nothing was written.
    Changed(Stands),
}

/// The next revision of the athanor's files. No two files ever had one, so
/// that whoever saw a file at one saw these bytes, whatever was moved or
/// deleted since. A move takes one too, by which what it moved came to its
/// place.
fn revised(rows: &AthanorTx<'_, '_>) -> Result<u64, Refusal> {
    let next = own(rows)?.revision + 1;
    rows.run(REVISED, [("revision", stored(next))])?;
    Ok(next)
}

/// How what is at `path` stands where `write` would put what `digest` is of
/// there, for whoever has `seen` it so. None where it would write nothing,
/// and a refusal where it would be refused.
pub(crate) fn takes(
    rows: &impl ScopedRead,
    path: &FilePath,
    seen: Option<u64>,
    digest: Digest,
) -> Result<Option<Stands>, Refusal> {
    let there = find(rows, path)?;
    let stands = Stands::of(there.as_ref());
    let same = there.as_ref().is_some_and(|it| it.blob.digest == digest);
    if met(stands.revision, same, seen) != Met::Writes {
        return Ok(None);
    }
    if there.is_none() {
        may_add(rows, path)?;
    }
    Ok(Some(stands))
}

/// What is at a place as something is written there: a revision, or 0 for
/// nothing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Over {
    /// What whoever writes has seen there, or else whatever is. None of its
    /// bytes stay.
    All(Option<u64>),
    /// This, whose bytes all stay, and more goes behind them.
    Behind(u64),
}

impl Over {
    pub(crate) fn seen(self) -> Option<u64> {
        match self {
            Self::All(seen) => seen,
            Self::Behind(revision) => Some(revision),
        }
    }
}

/// Puts `staged` at `path`, `over` what is there. Whoever writes had read what
/// `drew_on` names, and what stays of the file is from what that is from now:
/// the very same bytes may have been written from more since they were read.
pub(crate) fn write(
    rows: &AthanorTx<'_, '_>,
    path: &FilePath,
    over: Over,
    staged: Staged,
    drew_on: &ScopeSet,
) -> Result<Wrote, Refusal> {
    let (there, blob) = (find(rows, path)?, staged.blob.blob());
    let stands = Stands::of(there.as_ref());
    let same = there
        .as_ref()
        .is_some_and(|file| file.blob.digest == blob.digest);
    match met(stands.revision, same, over.seen()) {
        Met::Repeats => {
            if let Some(file) = &there {
                read_for(rows, path, &file.content, drew_on)?;
            }
            return Ok(Wrote::Had(Stands {
                drew_on: together([&stands.drew_on, drew_on]),
                ..stands
            }));
        }
        Met::Changed => return Ok(Wrote::Changed(stands)),
        Met::Writes => {}
    }
    let Some(file) = there else {
        return add(rows, path, staged, drew_on);
    };
    let mut from = drew_on.clone();
    if let Over::Behind(_) = over {
        from.absorb(&file.content);
    }
    let revision = revised(rows)?;
    let digest = blob.digest.to_string();
    let holder = HolderId(file.holder);
    let sources = write_scopes(&from)?;
    rows.release_blob(holder.clone())?;
    let now = [
        ("digest", Value::Text(&digest)),
        ("size", stored(blob.size)),
        ("revision", stored(revision)),
        ("written_at", stored(rows.now().0)),
        ("source_scopes", Value::Text(&sources)),
        ("path", Value::Text(path.as_str())),
    ];
    rows.run(SET_FILE, now)?;
    rows.publish_blob(staged.blob, holder, staged.charge)?;
    // It is called what it was, whoever named it.
    Ok(Wrote::Written(Stands {
        revision,
        size: blob.size,
        drew_on: together([&from, &file.named, &file.folders.all()]),
    }))
}

/// Puts `staged` at `path`, where nothing is yet: what is there is never
/// written over.
pub(crate) fn add(
    rows: &AthanorTx<'_, '_>,
    path: &FilePath,
    staged: Staged,
    drew_on: &ScopeSet,
) -> Result<Wrote, Refusal> {
    may_add(rows, path)?;
    let (revision, blob) = (revised(rows)?, staged.blob.blob());
    // It keeps this name wherever it is moved, and no other file has it.
    let holder = HolderId(format!("file:{revision}"));
    let digest = blob.digest.to_string();
    let folders = folders_from(rows, path, drew_on)?;
    let (sources, named) = (write_scopes(drew_on)?, folders.text()?);
    let row = [
        ("path", Value::Text(path.as_str())),
        ("folder", Value::Text(path.folder())),
        ("digest", Value::Text(&digest)),
        ("holder", Value::Text(&holder.0)),
        ("size", stored(blob.size)),
        ("revision", stored(revision)),
        ("placed", stored(revision)),
        ("written_at", stored(rows.now().0)),
        ("source_scopes", Value::Text(&sources)),
        ("name_scopes", Value::Text(&sources)),
        ("folder_scopes", Value::Text(&named)),
    ];
    rows.run(ADD_FILE, row)?;
    rows.publish_blob(staged.blob, holder, staged.charge)?;
    Ok(Wrote::Written(Stands {
        revision,
        size: blob.size,
        drew_on: together([drew_on, &folders.all()]),
    }))
}

/// The file at `path`, whose bytes are from `before`, is written with those it
/// has by somebody who had read what `drew_on` names. They are from both from
/// here on.
fn read_for(
    rows: &AthanorTx<'_, '_>,
    path: &FilePath,
    before: &ScopeSet,
    drew_on: &ScopeSet,
) -> Result<(), StoreError> {
    let now = together([before, drew_on]);
    if now == *before {
        return Ok(());
    }
    let sources = write_scopes(&now)?;
    let set = [
        ("source_scopes", Value::Text(&sources)),
        ("path", Value::Text(path.as_str())),
    ];
    rows.run(SET_READ_FOR, set)?;
    Ok(())
}

/// The files something was done to, and what they drew on: whoever is told
/// how many they are is told that they were there.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Touched {
    pub(crate) files: u64,
    pub(crate) drew_on: ScopeSet,
}

impl Touched {
    fn all(files: &[Under]) -> Self {
        let mut drew_on = ScopeSet::new();
        for file in files {
            drew_on.absorb(&file.drew_on);
        }
        Self {
            files: files.len() as u64,
            drew_on,
        }
    }
}

fn drop_file(rows: &AthanorTx<'_, '_>, path: &str, holder: HolderId) -> Result<(), StoreError> {
    rows.run(DROP_FILE, [("path", Value::Text(path))])?;
    rows.release_blob(holder)
}

/// The file at `path` that is to be deleted, if it is the one whoever deletes
/// it has `seen`, or none where there is none.
fn deletes(
    rows: &impl ScopedRead,
    path: &FilePath,
    seen: Option<u64>,
) -> Result<Option<Held>, Refusal> {
    let file = find(rows, path)?;
    let another = |file: &Held| seen.is_some_and(|seen| seen != file.revision);
    if file.as_ref().is_some_and(another) {
        return Err(CHANGED);
    }
    Ok(file)
}

/// All that `delete`, or `Leaving` for as long as there is more, would
/// delete: none where there is nothing, and a refusal where it would be
/// refused.
pub(crate) fn leaves(
    rows: &impl ScopedRead,
    path: &Path,
    seen: Option<u64>,
) -> Result<Option<Whole>, Refusal> {
    match path {
        Path::File(path) => Ok(deletes(rows, path, seen)?.as_ref().and_then(whole_file)),
        Path::Folder(folder) => Ok(whole_folder(rows, folder)?),
    }
}

/// Deletes the file at `path`, if it is the one whoever deletes it has
/// `seen`, or none where there is none.
pub(crate) fn delete(
    rows: &AthanorTx<'_, '_>,
    path: &FilePath,
    seen: Option<u64>,
) -> Result<Touched, Refusal> {
    let Some(file) = deletes(rows, path, seen)? else {
        return Ok(Touched::default());
    };
    drop_file(rows, path.as_str(), HolderId(file.holder))?;
    Ok(Touched {
        files: 1,
        drew_on: file.drew_on,
    })
}

/// A folder that is deleted a part at a time, each in a transaction of its
/// own: what was in it as the first began, and nothing that was written or
/// moved there since.
pub(crate) struct Leaving {
    folder: FolderPath,
    /// The last revision there was by then.
    upto: u64,
}

impl Leaving {
    pub(crate) fn of(rows: &AthanorTx<'_, '_>, folder: FolderPath) -> Result<Self, Refusal> {
        let upto = own(rows)?.revision;
        Ok(Self { folder, upto })
    }

    /// Deletes some of it, and answers with the rest where there may be one.
    pub(crate) fn part(
        self,
        rows: &AthanorTx<'_, '_>,
    ) -> Result<(Touched, Option<Self>), StoreError> {
        let end = self.folder.end();
        let within = [
            ("after", Value::Text(self.folder.as_str())),
            ("end", Value::Text(&end)),
            ("upto", stored(self.upto)),
            ("most", stored(DELETED_AT_ONCE)),
        ];
        let files: Vec<Under> = rows.many(FILES_UPTO, within)?;
        let gone = Touched::all(&files);
        for file in files {
            drop_file(rows, &file.path, file.holder)?;
        }
        let more = gone.files == DELETED_AT_ONCE;
        Ok((gone, more.then_some(self)))
    }
}

/// A file, or a folder with everything in it, that nothing keeps from its new
/// place in the transaction that looked.
#[must_use]
pub(crate) struct Moving {
    way: Way,
    pub(crate) files: Touched,
}

/// What everything drew on that whoever moves something `way` is told of, also
/// where it is refused: what would go, and what is in its place already. Where
/// nothing would go, that is all they are told.
pub(crate) fn met_by(rows: &impl ScopedRead, way: &Way) -> Result<ScopeSet, Refusal> {
    let (goes, place) = match way {
        Way::File(path, to) => (find(rows, path)?.map(|it| it.drew_on), Some(to.clone())),
        Way::Folder(folder, to) => {
            let whole = whole_folder(rows, folder)?;
            (whole.map(|it| it.drew_on), to.as_file())
        }
    };
    let Some(mut met) = goes else {
        return Ok(ScopeSet::new());
    };
    let taken = place.map(|place| taken_by(rows, &place)).transpose()?;
    met.absorb(&taken.flatten().unwrap_or_default());
    Ok(met)
}

impl Moving {
    /// What goes `way`, or why it cannot: nothing is where it is to be, and a
    /// folder goes whole.
    pub(crate) fn of(rows: &impl ScopedRead, way: Way) -> Result<Self, Refusal> {
        let files = match &way {
            Way::File(path, to) => {
                let file = find(rows, path)?.ok_or(NO_FILE)?;
                if !is_free(rows, to)? {
                    return Err(TAKEN);
                }
                Touched {
                    files: 1,
                    drew_on: file.drew_on,
                }
            }
            Way::Folder(folder, to) => goes(rows, folder, to)?,
        };
        Ok(Self { way, files })
    }

    /// All that it moves.
    pub(crate) fn whole(&self, rows: &impl ScopedRead) -> Result<Option<Whole>, Refusal> {
        match &self.way {
            Way::File(path, _) => Ok(find(rows, path)?.as_ref().and_then(whole_file)),
            Way::Folder(folder, _) => Ok(whole_folder(rows, folder)?),
        }
    }

    /// Moves it for somebody who had read what `drew_on` names. Each file
    /// stays the same file, at its revision. What it is called from here on
    /// was chosen from that, and so was what a folder is called that comes to
    /// be by it. A file that keeps its name in another folder keeps what that
    /// was chosen from as well, and one that is called something else in the
    /// folder it is in what that folder was. So does a folder, and all in it
    /// keeps what it and the folders in it were called so from.
    pub(crate) fn moves(
        self,
        rows: &AthanorTx<'_, '_>,
        drew_on: &ScopeSet,
    ) -> Result<Touched, Refusal> {
        let placed = ("placed", stored(revised(rows)?));
        match &self.way {
            Way::File(path, to) => {
                let file = find(rows, path)?.ok_or(NO_FILE)?;
                let mut named = drew_on.clone();
                if path.name() == to.name() {
                    named.absorb(&file.named);
                }
                let named = write_scopes(&named)?;
                let folders = folders_from(rows, to, drew_on)?.text()?;
                let moved = [
                    ("to", Value::Text(to.as_str())),
                    ("folder", Value::Text(to.folder())),
                    ("path", Value::Text(path.as_str())),
                    ("name_scopes", Value::Text(&named)),
                    ("folder_scopes", Value::Text(&folders)),
                    placed,
                ];
                rows.run(MOVE_FILE, moved)?;
            }
            Way::Folder(folder, to) => {
                let (Some(from), Some(at)) = (folder.as_file(), to.as_file()) else {
                    return Err(CORRUPT.into());
                };
                let was = in_folder(rows, folder.as_str())?.ok_or(NO_FILE)?;
                let was = was.outer(from.folders().count() + 1)?;
                let mut now = folders_from(rows, &at, drew_on)?;
                let mut named = drew_on.clone();
                if from.name() == at.name() {
                    was.0.last().into_iter().for_each(|it| named.absorb(it));
                }
                now.0.push(named);
                let (end, was, now) = (folder.end(), was.text()?, now.text()?);
                let moved = [
                    ("to", Value::Text(to.as_str())),
                    ("from", Value::Text(folder.as_str())),
                    ("end", Value::Text(&end)),
                    ("was", Value::Text(&was)),
                    ("now", Value::Text(&now)),
                    placed,
                ];
                rows.run(MOVE_FOLDER, moved)?;
            }
        }
        Ok(self.files)
    }
}

/// The files of `folder`, all of which may be in `to` instead.
fn goes(rows: &impl ScopedRead, folder: &FolderPath, to: &FolderPath) -> Result<Touched, Refusal> {
    let files = under(rows, folder, MOVED_AT_ONCE + 1)?;
    if files.is_empty() {
        return Err(NO_FILE);
    }
    if files.len() as u64 > MOVED_AT_ONCE {
        return Err(TOO_MANY_AT_ONCE);
    }
    if to.as_str().starts_with(folder.as_str()) {
        return Err(INTO_ITSELF);
    }
    let place = to.as_file().ok_or(TAKEN)?;
    if !is_free(rows, &place)? {
        return Err(TAKEN);
    }
    if files
        .iter()
        .any(|file| folder.moved(&file.path, to).is_none())
    {
        return Err(TOO_DEEP);
    }
    Ok(Touched::all(&files))
}

/// Fails for a file of more bytes than one has.
pub(crate) fn fits(bytes: u64) -> Result<(), Refusal> {
    (bytes <= MAX_FILE_BYTES).then_some(()).ok_or(TOO_LARGE)
}

/// The bytes of a file that was found. They are gone once it is written again
/// or deleted: whoever asks looks for it anew.
pub(crate) async fn bytes(blobs: &Blobs, file: &Held) -> Result<Vec<u8>, Refusal> {
    blobs.read(&file.blob).await
}

/// Charges the person of `athanor` for a file of `size` bytes, before any of
/// it is stored. It is given back once what this answers is gone.
pub(crate) async fn charge(
    blobs: &Blobs,
    athanor: AthanorId,
    size: u64,
) -> Result<Charge, Refusal> {
    fits(size)?;
    blobs.charge(athanor, size).await
}

/// Stores `bytes`, which their person was given `charge` for, for a
/// transaction to put in their tree.
pub(crate) async fn stage(
    blobs: &Blobs,
    charge: Charge,
    bytes: Vec<u8>,
) -> Result<Staged, Refusal> {
    let scope = ScopeId::Athanor(charge.payer());
    let blob = blobs.stage(scope, &charge, bytes).await?;
    Ok(Staged { blob, charge })
}

/// What a file has once `more` is behind what it has now, or behind nothing
/// where there is no file. Whoever adds to a file's end stages this, and
/// writes it as what was seen of the file (`write`): where that comes to
/// `Changed`, somebody wrote it meanwhile, and it is found anew.
pub(crate) async fn with(
    blobs: &Blobs,
    file: Option<&Held>,
    more: &[u8],
) -> Result<Vec<u8>, Refusal> {
    fits(file.map_or(0, |file| file.size) + more.len() as u64)?;
    let mut whole = match file {
        Some(file) => bytes(blobs, file).await?,
        None => Vec::new(),
    };
    whole.extend_from_slice(more);
    Ok(whole)
}

#[cfg(test)]
mod tests {
    use std::time::{Duration, Instant};

    use arca::Lane;
    use sanctum::testing::athanor_of;

    use super::*;
    use crate::files::home::home;

    /// A file is refused for its size before anybody is charged for it.
    #[tokio::test]
    async fn a_file_has_so_many_bytes_and_no_more() {
        let home = home();
        let (blobs, own) = (&home.opus.blobs, athanor_of(home.sender));
        let most = usize::try_from(MAX_FILE_BYTES).unwrap();
        home.rooms.at(home.sender, 0);
        let refused = charge(blobs, own, MAX_FILE_BYTES + 1).await.err();
        assert_eq!(refused, Some(TOO_LARGE));
        let charged = charge(blobs, own, MAX_FILE_BYTES).await.err().unwrap();
        assert_eq!(charged.reason.as_str(), "storage_quota_reached");

        // What is added to one counts with what it has.
        home.rooms.at(home.sender, 100);
        home.puts(home.sender, "data/a", b"1234").await;
        let path = FilePath::parse("data/a").unwrap();
        let there = home.rows(home.sender, move |rows| find(rows, &path)).await;
        let there = there.unwrap();
        let whole = with(blobs, there.as_ref(), b"56").await;
        assert_eq!(whole, Ok(b"123456".to_vec()));
        let more = vec![0; most - 3];
        assert_eq!(with(blobs, there.as_ref(), &more).await, Err(TOO_LARGE));
    }

    /// What is deleted a part at a time is what was there at its beginning: a
    /// file that is written meanwhile, or written over, stays, and so does
    /// one that was moved there, however old it is.
    #[tokio::test]
    async fn a_folder_goes_as_it_was_when_its_first_part_did() {
        let (home, folder) = (home(), FolderPath::parse("data/in/").unwrap());
        let me = home.sender;
        for n in 0..=DELETED_AT_ONCE {
            home.puts(me, &format!("data/in/{n:03}"), b"1").await;
        }
        for older in [
            "data/in/over",
            "data/in/turned",
            "data/old",
            "data/side/deep/a",
        ] {
            home.puts(me, older, b"1").await;
        }
        let moves = |path: &str, to: &str| {
            let way = Way::parse(path, to).unwrap();
            home.rows(me, |rows| {
                Moving::of(rows, way)?.moves(rows, &ScopeSet::new())
            })
        };
        let part = |left: Option<Leaving>| {
            let folder = folder.clone();
            home.rows(me, move |rows| {
                let left = left.map_or_else(|| Leaving::of(rows, folder), Ok)?;
                Ok(left.part(rows)?)
            })
        };
        let (gone, left) = part(None).await.unwrap();
        assert_eq!(gone.files, DELETED_AT_ONCE);
        home.puts(me, "data/in/new", b"2").await;
        home.puts(me, "data/in/over", b"2").await;
        for (path, to) in [
            ("data/old", "data/in/old"),
            ("data/side/", "data/in/side/"),
            ("data/in/turned", "data/in/under"),
        ] {
            assert_eq!(moves(path, to).await.unwrap().files, 1);
        }
        let (gone, left) = part(left).await.unwrap();
        assert_eq!((gone.files, left.is_none()), (1, true));
        let stay = home.everything(me).await.into_keys();
        let stay: Vec<_> = stay.collect();
        let moved = ["new", "old", "over", "side/deep/a", "under"];
        assert_eq!(stay, moved.map(|name| format!("data/in/{name}")));
    }

    /// Whoever reads a file has read what those who wrote what is in it had.
    #[tokio::test]
    async fn a_file_draws_on_what_its_writers_had_read() {
        let home = home();
        let thread = |n: u8| ScopeId::Shared(prima::SharedThreadId::mint(1, [n; 10]));
        let [one, other] = [thread(1), thread(2)];
        let (me, path) = (home.sender, "data/a");
        let drew_on = async || {
            let path = FilePath::parse(path).unwrap();
            let there = home.rows(me, move |rows| find(rows, &path)).await;
            there.unwrap().unwrap().drew_on
        };
        let from = |scopes: &[ScopeId]| ScopeSet::from_iter(scopes.iter().copied());
        home.puts_from(me, path, b"1", from(&[one])).await;
        assert_eq!(drew_on().await, from(&[one]));
        // The same bytes from somebody who had read more are from there too.
        home.puts_from(me, path, b"1", from(&[other])).await;
        assert_eq!(drew_on().await, from(&[one, other]));
        // Moved, it is the same file. What it is called now was chosen by
        // whoever moved it.
        let moved = home.rows(me, |rows| {
            let way = Way::parse("data/a", "data/b").unwrap();
            Moving::of(rows, way)?.moves(rows, &ScopeSet::new())?;
            find(rows, &FilePath::parse("data/b").unwrap())
        });
        let moved = moved.await.unwrap().unwrap();
        assert_eq!(moved.drew_on, from(&[one, other]));
        // Written over it has other bytes, and is called what it was.
        home.puts_from(me, path, b"2", from(&[other])).await;
        assert_eq!(drew_on().await, from(&[other]));
        home.puts(me, path, b"3").await;
        assert_eq!(drew_on().await, from(&[other]));
        home.deletes(me, path).await;
        home.puts(me, path, b"3").await;
        assert_eq!(drew_on().await, ScopeSet::new());
    }

    /// Whoever is told of one folder is told from all that is in it, however
    /// many threads that is, within a quarter of a second. The test has a
    /// clock of its own for that: a home's store writes what is at its end
    /// later, and stops only a statement that runs so long by itself.
    #[tokio::test]
    async fn a_folder_of_files_that_are_each_from_elsewhere_is_told_of_in_time() {
        const MANY: u64 = 5_000;
        const IN_TIME: Duration = Duration::from_millis(250);
        let home = home();
        let me = athanor_of(home.sender);
        let thread = |n: u64| {
            let mut own = [0; 10];
            own[2..].copy_from_slice(&n.to_be_bytes());
            ScopeId::Shared(prima::SharedThreadId::mint(1, own))
        };
        home.puts(home.sender, "data/one.txt", b"1").await;
        let puts = home.rows(home.sender, move |rows| {
            let digest = Digest::of(b"").to_string();
            for n in 0..MANY {
                let (path, holder) = (format!("data/many/{n:06}"), format!("none:{n}"));
                let sources = write_scopes(&ScopeSet::from_iter([thread(n)]))?;
                let row = [
                    ("path", Value::Text(&path)),
                    ("folder", Value::Text("data/many/")),
                    ("digest", Value::Text(&digest)),
                    ("holder", Value::Text(&holder)),
                    ("size", stored(0)),
                    ("revision", stored(n + 2)),
                    ("placed", stored(n + 2)),
                    ("written_at", stored(0)),
                    ("source_scopes", Value::Text(&sources)),
                    ("name_scopes", Value::Text("[]")),
                    ("folder_scopes", Value::Text("[]\n")),
                ];
                rows.run(ADD_FILE, row)?;
            }
            Ok(())
        });
        puts.await.unwrap();
        let store = home.opus.sanctum.store();
        let told = store.write(Lane::Normal, move |tx| {
            let began = Instant::now();
            let rows = tx.athanor(&arca::testkit::athanor(tx, me));
            let folder = FolderPath::parse("data/").unwrap();
            let listed = list(&rows, &folder, "", 10)?;
            let from = listed_from(&rows, &folder, &listed)?;
            Ok::<_, Refusal>((listed.len(), from, began.elapsed()))
        });
        let (listed, from, took) = told.await.unwrap();
        assert!(took < IN_TIME, "{took:?}");
        assert_eq!(listed, 2);
        assert_eq!(from, (0..MANY).map(thread).collect());
    }
}
