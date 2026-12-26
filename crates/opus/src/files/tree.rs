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
use crate::core::files::{FilePath, FolderPath, MAX_FILE_BYTES, MAX_FILES, Met, met, past};
use crate::rows::{read_scopes, write_scopes};
use crate::tables::{
    ADD_FILE, DROP_FILE, FILE, FILES_HELD, FILES_IN, FILES_UNDER, MOVE_FILE, MOVE_FOLDER,
    NEXT_FOLDER, REVISED, SET_FILE, SET_READ_FOR,
};

/// How many files one transaction moves, and how many one deletes.
pub(crate) const MOVED_AT_ONCE: u64 = 5_000;
const DELETED_AT_ONCE: u64 = 500;

pub(crate) const NO_FILE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("file_not_found"),
    "There is no such file.",
);
pub(super) const TAKEN: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("file_path_taken"),
    "Something else is there already.",
);
const INTO_ITSELF: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("folder_into_itself"),
    "A folder cannot be moved into itself.",
);
const TOO_DEEP: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("file_path_too_long"),
    "Something in this folder would have too long a path there.",
);
const TOO_MANY_AT_ONCE: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("folder_too_full"),
    "This folder has too many files to be moved at once. Move what is in it.",
);
const TOO_MANY: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("files_at_cap"),
    "You have as many files as this CYFR keeps for one person.",
);
const CHANGED: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("file_changed"),
    "This file changed since. Look at it again.",
);
const TOO_LARGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("file_too_large"),
    "A file has at most 20 MB.",
);

/// A file that is there.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Held {
    pub(crate) revision: u64,
    pub(crate) size: u64,
    /// In Unix milliseconds.
    pub(crate) written_at: u64,
    pub(crate) blob: BlobRef,
    /// What the runs that wrote it had read. It is empty for what its person
    /// wrote.
    pub(crate) drew_on: ScopeSet,
    holder: String,
}

struct FileRow {
    digest: Digest,
    holder: String,
    size: u64,
    revision: u64,
    written_at: u64,
    drew_on: ScopeSet,
}

impl Record for FileRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            digest: Digest::parse(row.text("digest")?).map_err(|_| CORRUPT)?,
            holder: row.text("holder")?.to_owned(),
            size: natural(row, "size")?,
            revision: natural(row, "revision")?,
            written_at: natural(row, "written_at")?,
            drew_on: read_scopes(row.text("read_scopes")?)?,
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
        drew_on: row.drew_on,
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
            drew_on: read_scopes(row.text("read_scopes")?)?,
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

/// What the first file in `folder` drew on, by which the folder is there, or
/// none where there is no such folder.
pub(crate) fn there_by(
    rows: &impl ScopedRead,
    folder: &FolderPath,
) -> Result<Option<ScopeSet>, Refusal> {
    let first = under(rows, folder, 1)?.pop();
    Ok(first.map(|file| file.drew_on))
}

/// Whether every folder that a file at `path` is in may be one: none of them
/// is a file.
pub(crate) fn may_hold(rows: &impl ScopedRead, path: &FilePath) -> Result<bool, Refusal> {
    for above in path.above() {
        let file: Option<FileRow> = rows.one(FILE, [("path", Value::Text(above))])?;
        if file.is_some() {
            return Ok(false);
        }
    }
    Ok(true)
}

/// Whether a file may come to be at `path`: nothing is there, and every
/// folder it would be in may be one.
pub(crate) fn is_free(rows: &impl ScopedRead, path: &FilePath) -> Result<bool, Refusal> {
    let taken = find(rows, path)?.is_some() || there_by(rows, &path.as_folder())?.is_some();
    Ok(!taken && may_hold(rows, path)?)
}

/// Whether an athanor may have so many files `more`, beside those it has and
/// those its person accepted that are not in their places yet: whatever was
/// accepted finds its room there, however many files came meanwhile.
pub(super) fn has_room_for(rows: &impl ScopedRead, more: usize) -> Result<bool, StoreError> {
    let held: Option<Count> = rows.one(FILES_HELD, ())?;
    Ok(held.map_or(0, |held| held.0) + more as u64 <= MAX_FILES)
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
    drew_on: ScopeSet,
}

impl Record for InFolder {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            path: row.text("path")?.to_owned(),
            size: natural(row, "size")?,
            revision: natural(row, "revision")?,
            written_at: natural(row, "written_at")?,
            drew_on: read_scopes(row.text("read_scopes")?)?,
        })
    }
}

/// A folder that a file is directly in, by that file.
struct Folder {
    path: String,
    drew_on: ScopeSet,
}

impl Record for Folder {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            path: row.text("folder")?.to_owned(),
            drew_on: read_scopes(row.text("read_scopes")?)?,
        })
    }
}

/// Up to `most` of what is directly in `folder`, in the order of the names,
/// from the one after `after`. An `after` that ends in `/` is a folder's.
/// Whoever wrote a file named it, so with them is what the files drew on that
/// each is listed by.
pub(crate) fn list(
    rows: &impl ScopedRead,
    folder: &FolderPath,
    after: &str,
    most: usize,
) -> Result<(Vec<Entry>, ScopeSet), Refusal> {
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
        let entry = Entry::File {
            name: name.to_owned(),
            size: file.size,
            revision: file.revision,
            written_at: file.written_at,
        };
        found.push((entry, file.drew_on));
    }
    for _ in 0..most {
        // Whatever is in a folder that was named is passed over with it.
        if after != within && after.ends_with('/') {
            after = past(&after);
        }
        let next = [("after", Value::Text(&after)), ("end", Value::Text(&end))];
        let Some(Folder { path, drew_on }) = rows.one(NEXT_FOLDER, next)? else {
            break;
        };
        let below = path.strip_prefix(within).ok_or(CORRUPT)?;
        let name = below.split_inclusive('/').next().ok_or(CORRUPT)?;
        after = format!("{within}{name}");
        found.push((Entry::Folder(name.to_owned()), drew_on));
    }
    found.sort_by(|(one, _), (other, _)| one.name().cmp(other.name()));
    found.truncate(most);
    let mut drew_on = ScopeSet::new();
    let entries = found.into_iter().map(|(entry, by)| {
        drew_on.absorb(&by);
        entry
    });
    Ok((entries.collect(), drew_on))
}

/// Bytes on the disk, with what its person was charged for them, for a
/// transaction to put in their tree.
#[must_use]
pub(crate) struct Staged {
    pub(crate) blob: StagedBlob,
    pub(crate) charge: Charge,
}

/// How a file stands, and what it drew on: at 0 of either and on nothing
/// where there is none.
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
    /// It has what was to be written.
    Written(Stands),
    /// It is another than was seen, and nothing was written.
    Changed(Stands),
}

/// The next revision of the athanor's files. No two of them ever had one, so
/// that whoever saw a file at one saw these bytes, whatever was moved or
/// deleted since.
fn revised(rows: &AthanorTx<'_, '_>) -> Result<u64, Refusal> {
    let next = own(rows)?.revision + 1;
    rows.run(REVISED, [("revision", stored(next))])?;
    Ok(next)
}

/// Puts `staged` at `path`, in the place of whatever is there, or of what
/// whoever writes has `seen` there: a revision, or 0 for nothing. Whoever
/// writes had read what `drew_on` names.
pub(crate) fn write(
    rows: &AthanorTx<'_, '_>,
    path: &FilePath,
    seen: Option<u64>,
    staged: Staged,
    drew_on: &ScopeSet,
) -> Result<Wrote, Refusal> {
    let (there, blob) = (find(rows, path)?, staged.blob.blob());
    let stands = Stands::of(there.as_ref());
    let same = there
        .as_ref()
        .is_some_and(|file| file.blob.digest == blob.digest);
    match met(stands.revision, same, seen) {
        Met::Repeats => {
            let drew_on = read_for(rows, path, &stands.drew_on, drew_on)?;
            return Ok(Wrote::Written(Stands { drew_on, ..stands }));
        }
        Met::Changed => return Ok(Wrote::Changed(stands)),
        Met::Writes => {}
    }
    let Some(file) = there else {
        return add(rows, path, staged, drew_on);
    };
    let revision = revised(rows)?;
    let digest = blob.digest.to_string();
    let holder = HolderId(file.holder);
    let read_scopes = write_scopes(drew_on)?;
    rows.release_blob(holder.clone())?;
    let now = [
        ("digest", Value::Text(&digest)),
        ("size", stored(blob.size)),
        ("revision", stored(revision)),
        ("written_at", stored(rows.now().0)),
        ("read_scopes", Value::Text(&read_scopes)),
        ("path", Value::Text(path.as_str())),
    ];
    rows.run(SET_FILE, now)?;
    rows.publish_blob(staged.blob, holder, staged.charge)?;
    Ok(Wrote::Written(Stands {
        revision,
        size: blob.size,
        drew_on: drew_on.clone(),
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
    if !is_free(rows, path)? {
        return Err(TAKEN);
    }
    if !has_room_for(rows, 1)? {
        return Err(TOO_MANY);
    }
    let (revision, blob) = (revised(rows)?, staged.blob.blob());
    // It keeps this name wherever it is moved, and no other file has it.
    let holder = HolderId(format!("file:{revision}"));
    let digest = blob.digest.to_string();
    let read_scopes = write_scopes(drew_on)?;
    let row = [
        ("path", Value::Text(path.as_str())),
        ("folder", Value::Text(path.folder())),
        ("digest", Value::Text(&digest)),
        ("holder", Value::Text(&holder.0)),
        ("size", stored(blob.size)),
        ("revision", stored(revision)),
        ("written_at", stored(rows.now().0)),
        ("read_scopes", Value::Text(&read_scopes)),
    ];
    rows.run(ADD_FILE, row)?;
    rows.publish_blob(staged.blob, holder, staged.charge)?;
    Ok(Wrote::Written(Stands {
        revision,
        size: blob.size,
        drew_on: drew_on.clone(),
    }))
}

/// The file at `path`, which drew on `before`, is written with the bytes it
/// has by somebody who had read what `drew_on` names. It draws on both from
/// here on, which is what is answered.
fn read_for(
    rows: &AthanorTx<'_, '_>,
    path: &FilePath,
    before: &ScopeSet,
    drew_on: &ScopeSet,
) -> Result<ScopeSet, StoreError> {
    let mut now = before.clone();
    now.absorb(drew_on);
    if now == *before {
        return Ok(now);
    }
    let read_scopes = write_scopes(&now)?;
    let set = [
        ("read_scopes", Value::Text(&read_scopes)),
        ("path", Value::Text(path.as_str())),
    ];
    rows.run(SET_READ_FOR, set)?;
    Ok(now)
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

/// Deletes the file at `path`, if it is the one whoever deletes it has
/// `seen`, or none where there is none.
pub(crate) fn delete(
    rows: &AthanorTx<'_, '_>,
    path: &FilePath,
    seen: Option<u64>,
) -> Result<Touched, Refusal> {
    let Some(file) = find(rows, path)? else {
        return Ok(Touched::default());
    };
    if seen.is_some_and(|seen| seen != file.revision) {
        return Err(CHANGED);
    }
    drop_file(rows, path.as_str(), HolderId(file.holder))?;
    Ok(Touched {
        files: 1,
        drew_on: file.drew_on,
    })
}

/// Deletes some of what is in `folder`, and says whether more is left: the
/// rest is for a transaction of its own.
pub(crate) fn delete_in(
    rows: &AthanorTx<'_, '_>,
    folder: &FolderPath,
) -> Result<(Touched, bool), Refusal> {
    let files = under(rows, folder, DELETED_AT_ONCE)?;
    let gone = Touched::all(&files);
    for file in files {
        drop_file(rows, &file.path, file.holder)?;
    }
    let more = gone.files == DELETED_AT_ONCE;
    Ok((gone, more))
}

/// Moves a file to where nothing is yet. It stays the same file, at its
/// revision.
pub(crate) fn move_file(
    rows: &AthanorTx<'_, '_>,
    path: &FilePath,
    to: &FilePath,
) -> Result<Touched, Refusal> {
    let file = find(rows, path)?.ok_or(NO_FILE)?;
    if !is_free(rows, to)? {
        return Err(TAKEN);
    }
    let moved = [
        ("to", Value::Text(to.as_str())),
        ("folder", Value::Text(to.folder())),
        ("path", Value::Text(path.as_str())),
    ];
    rows.run(MOVE_FILE, moved)?;
    Ok(Touched {
        files: 1,
        drew_on: file.drew_on,
    })
}

/// Moves a folder with everything in it to where nothing is yet, whole.
pub(crate) fn move_folder(
    rows: &AthanorTx<'_, '_>,
    folder: &FolderPath,
    to: &FolderPath,
) -> Result<Touched, Refusal> {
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
    let end = folder.end();
    let moved = [
        ("to", Value::Text(to.as_str())),
        ("from", Value::Text(folder.as_str())),
        ("end", Value::Text(&end)),
    ];
    rows.run(MOVE_FOLDER, moved)?;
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

/// Charges the person of `athanor` for `bytes`, and then stores them for a
/// transaction to put in their tree.
pub(crate) async fn stage(
    blobs: &Blobs,
    athanor: AthanorId,
    bytes: Vec<u8>,
) -> Result<Staged, Refusal> {
    let size = bytes.len() as u64;
    fits(size)?;
    let charge = blobs.charge(athanor, size).await?;
    let scope = ScopeId::Athanor(athanor);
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
        let refused = stage(blobs, own, vec![0; most + 1]).await.err();
        assert_eq!(refused, Some(TOO_LARGE));
        let charged = stage(blobs, own, vec![0; most]).await.err().unwrap();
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
        // Moved, it is the same file, and written over it is another.
        let moved = home.rows(me, |rows| {
            let [from, to] = ["data/a", "data/b"].map(|it| FilePath::parse(it).unwrap());
            move_file(rows, &from, &to)?;
            find(rows, &to)
        });
        let moved = moved.await.unwrap().unwrap();
        assert_eq!(moved.drew_on, from(&[one, other]));
        home.puts_from(me, path, b"2", from(&[other])).await;
        assert_eq!(drew_on().await, from(&[other]));
        home.puts(me, path, b"3").await;
        assert_eq!(drew_on().await, ScopeSet::new());
    }
}
