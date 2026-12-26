// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The source trees a person writes entries from. A tree is written a file at
//! a time, each at the revision the tree was read at, so nobody's change is
//! lost to another's.

use std::sync::Arc;

use arca::{
    BlobRef, Charge, HolderId, Lane, Record, Row, ScopedRead, ScopedTx, StagedBlob, StoreError,
    Value,
};
use prima::{AthanorId, Class, EntryRef, Reason, Refusal, Revision, ScopeId, b64};
use sanctum::Admitted;

use crate::Core;
use crate::bundle::{self, Bounds, Files, is_path};
use crate::ops::source::Content;
use crate::ops::{SourceWrite, SourceWriteArgs};
use crate::rows::{CORRUPT, Columns, NOT_FOUND, number, text_or_null};
use crate::tables::{ADD_SOURCE, DROP_SOURCE, SET_SOURCE, SOURCE};

/// The most a source comes to: what the builds service takes of one order.
pub(crate) const TREE_BOUNDS: Bounds = Bounds {
    files: 512,
    file_bytes: 1024 * 1024,
    bytes: 1024 * 1024,
};

const VERSIONED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("source_versioned"),
    "A source has no version of its own: name the entry without one.",
);
const PATH_INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("path_invalid"),
    "A path stays below the source's own folder.",
);
const CONTENT_INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("content_invalid"),
    "The file's content is not base64.",
);
pub(crate) const NO_FILE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("file_not_found"),
    "The source has no such file.",
);
const CONTENT_MISSING: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("content_missing"),
    "Say what the file is to hold, or that it is to be removed.",
);

/// A source tree, as its row has it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Tree {
    pub(crate) revision: Revision,
    pub(crate) files: BlobRef,
}

struct TreeRow {
    revision: u64,
    digest: prima::digest::Digest,
    bytes: u64,
}

impl Record for TreeRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            revision: row.count("revision")?,
            digest: row.digest("files_digest")?,
            bytes: row.count("files_bytes")?,
        })
    }
}

/// The source of `entry`, if it has one.
pub(crate) fn find(rows: &impl ScopedRead, entry: &EntryRef) -> Result<Option<Tree>, Refusal> {
    let name = entry.unversioned().to_string();
    let row: Option<TreeRow> = rows.one(SOURCE, [("entry", Value::Text(&name))])?;
    Ok(row.map(|row| Tree {
        revision: Revision(row.revision),
        files: BlobRef {
            scope: rows.scope(),
            digest: row.digest,
            size: row.bytes,
        },
    }))
}

/// Who pays for what is kept in `scope`: an athanor's own person.
pub(crate) fn payer(scope: ScopeId) -> Result<AthanorId, Refusal> {
    match scope {
        ScopeId::Athanor(own) => Ok(own),
        ScopeId::Shared(_) => Err(CORRUPT.into()),
    }
}

/// `files` where a row can take them.
pub(crate) struct Staged {
    staged: StagedBlob,
    charge: Charge,
}

pub(crate) async fn stage(core: &Core, scope: ScopeId, files: &Files) -> Result<Staged, Refusal> {
    let (staged, charge) = core
        .stage(scope, payer(scope)?, bundle::write(files))
        .await?;
    Ok(Staged { staged, charge })
}

fn holder(entry: &EntryRef, revision: Revision) -> HolderId {
    HolderId(format!("source:{entry}:{}", revision.0))
}

/// The first revision of `entry`'s source.
pub(crate) fn add(
    rows: &impl ScopedTx,
    entry: &EntryRef,
    tree: Staged,
    from: Option<&EntryRef>,
) -> Result<Revision, Refusal> {
    let (revision, name) = (Revision(1), entry.to_string());
    let (holder, blob) = (holder(entry, revision), tree.staged.blob());
    let (digest, from) = (blob.digest.to_string(), from.map(EntryRef::to_string));
    rows.run(
        ADD_SOURCE,
        [
            ("entry", Value::Text(&name)),
            ("revision", Value::Integer(1)),
            ("files_digest", Value::Text(&digest)),
            ("files_holder", Value::Text(&holder.0)),
            ("files_bytes", Value::Integer(number(blob.size)?)),
            ("forked_from", text_or_null(from.as_deref())),
        ],
    )?;
    rows.publish_blob(tree.staged, holder, tree.charge)?;
    Ok(revision)
}

/// The next revision of `entry`'s source, which was at `before`.
fn set(
    rows: &impl ScopedTx,
    entry: &EntryRef,
    before: Revision,
    tree: Staged,
) -> Result<Revision, Refusal> {
    let (revision, name) = (Revision(before.0 + 1), entry.to_string());
    let (next, blob) = (holder(entry, revision), tree.staged.blob());
    let digest = blob.digest.to_string();
    rows.release_blob(holder(entry, before))?;
    rows.run(
        SET_SOURCE,
        [
            ("entry", Value::Text(&name)),
            ("revision", Value::Integer(number(revision.0)?)),
            ("files_digest", Value::Text(&digest)),
            ("files_holder", Value::Text(&next.0)),
            ("files_bytes", Value::Integer(number(blob.size)?)),
        ],
    )?;
    rows.publish_blob(tree.staged, next, tree.charge)?;
    Ok(revision)
}

pub(crate) fn remove(rows: &impl ScopedTx, entry: &EntryRef) -> Result<(), Refusal> {
    if let Some(tree) = find(rows, entry)? {
        let name = entry.unversioned().to_string();
        rows.release_blob(holder(&entry.unversioned(), tree.revision))?;
        rows.run(DROP_SOURCE, [("entry", Value::Text(&name))])?;
    }
    Ok(())
}

/// What a write of a source came to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SourceWritten {
    Written(Revision),
    /// Somebody wrote it since it was read, and it is at this revision.
    Changed(Revision),
}

pub struct Sources {
    core: Arc<Core>,
}

/// What a call makes of its file: its bytes, or nothing where it goes.
fn content(args: &SourceWriteArgs) -> Result<Option<Vec<u8>>, Refusal> {
    match (&args.content, args.remove.unwrap_or_default()) {
        (Some(Content::Text(text)), false) => Ok(Some(text.clone().into_bytes())),
        (Some(Content::Base64(text)), false) => match b64::decode(text) {
            Some(bytes) => Ok(Some(bytes)),
            None => Err(CONTENT_INVALID),
        },
        (None, true) => Ok(None),
        _ => Err(CONTENT_MISSING),
    }
}

/// `files` with the one at `path` as `content` has it.
fn edited(mut files: Files, path: &str, content: Option<Vec<u8>>) -> Result<Files, Refusal> {
    match content {
        Some(_) if !is_path(path) => return Err(PATH_INVALID),
        Some(bytes) => files.insert(path.to_owned(), bytes),
        None => files.remove(path),
    };
    TREE_BOUNDS.hold(&files)?;
    // A path that is a file and a folder at once is no tree.
    let is_folder = |path: &String| {
        let below = format!("{path}/");
        let next = files.range(below.clone()..).next();
        next.is_some_and(|(path, _)| path.starts_with(&below))
    };
    if files.keys().any(is_folder) {
        return Err(PATH_INVALID);
    }
    Ok(files)
}

impl Sources {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// The files of `tree`.
    pub(crate) async fn files(core: &Core, tree: &BlobRef) -> Result<Files, Refusal> {
        bundle::read(&core.bytes(tree).await?, TREE_BOUNDS)
    }

    /// Writes a file of a source or removes one, at the revision the caller
    /// read.
    pub async fn write(&self, op: Admitted<SourceWrite>) -> Result<SourceWritten, Refusal> {
        let op = Arc::new(op);
        let entry = op.args().entry.clone();
        if entry.version().is_some() {
            return Err(VERSIONED);
        }
        let content = content(op.args())?;
        let read = self.core.store().read({
            let (op, entry) = (op.clone(), entry.clone());
            move |tx| {
                let rows = tx.athanor(&op.enter(tx)?);
                Ok::<_, Refusal>((rows.scope(), find(&rows, &entry)?))
            }
        });
        let (scope, tree) = read.await?;
        let at = Revision(op.args().at);
        let stands = tree.as_ref().map_or(Revision(0), |it| it.revision);
        let before = match &tree {
            Some(tree) => Self::files(&self.core, &tree.files).await?,
            None => Files::new(),
        };
        let (path, goes) = (&op.args().path, content.is_none());
        let is_there = before.contains_key(path);
        let files = edited(before.clone(), path, content)?;
        // The write that was made last, asked again: it changes nothing.
        let repeats = stands.0 == at.0 + 1 && files == before;
        if repeats || stands != at {
            return Ok(if repeats {
                SourceWritten::Written(stands)
            } else {
                SourceWritten::Changed(stands)
            });
        }
        if goes && !is_there {
            return Err(NO_FILE);
        }
        let staged = stage(&self.core, scope, &files).await?;
        let written = self.core.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&op.enter(tx)?);
            let stands = find(&rows, &entry)?.map_or(Revision(0), |it| it.revision);
            if stands != at {
                return Ok(SourceWritten::Changed(stands));
            }
            let revision = if at == Revision(0) {
                add(&rows, &entry, staged, None)?
            } else {
                set(&rows, &entry, at, staged)?
            };
            Ok::<_, Refusal>(SourceWritten::Written(revision))
        });
        written.await
    }
}

/// The source of `entry`, or the refusal of one that is not there.
pub(crate) fn needed(rows: &impl ScopedRead, entry: &EntryRef) -> Result<Tree, Refusal> {
    find(rows, entry)?.ok_or(NOT_FOUND)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn with(files: &Files, path: &str, text: &str) -> Result<Files, Refusal> {
        edited(files.clone(), path, Some(text.as_bytes().to_vec()))
    }

    #[test]
    fn a_source_is_a_tree_of_files_below_its_folder() {
        let before = with(&Files::new(), "src/a.rs", "a").unwrap();
        let before = with(&before, "b", "b").unwrap();
        let after = edited(with(&before, "src/a.rs", "c").unwrap(), "b", None).unwrap();
        assert_eq!(after, Files::from([("src/a.rs".to_owned(), b"c".to_vec())]));
        for wrong in ["../a", "/a", "src", "b/c", ""] {
            assert_eq!(with(&before, wrong, ""), Err(PATH_INVALID), "{wrong}");
        }
        let large = "x".repeat(TREE_BOUNDS.bytes);
        assert!(with(&before, "c", &large).is_err());
    }

    #[test]
    fn a_file_is_written_or_removed_and_never_by_leaving_something_out() {
        let of = |said: Option<Content>, remove| {
            content(&SourceWriteArgs {
                at: 0,
                content: said,
                entry: EntryRef::parse("t:local.board").unwrap(),
                path: "a.png".to_owned(),
                remove,
            })
        };
        let text = |text: &str| Some(Content::Text(text.to_owned()));
        let bytes = |text: &str| Some(Content::Base64(text.to_owned()));
        assert_eq!(of(text("a"), None), Ok(Some(b"a".to_vec())));
        assert_eq!(of(bytes("AAEC"), Some(false)), Ok(Some(vec![0, 1, 2])));
        assert_eq!(of(None, Some(true)), Ok(None));
        assert_eq!(of(bytes("no"), None), Err(CONTENT_INVALID));
        for (said, remove) in [(None, None), (None, Some(false)), (text("a"), Some(true))] {
            assert_eq!(of(said, remove), Err(CONTENT_MISSING));
        }
    }
}
