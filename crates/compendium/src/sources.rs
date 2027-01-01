// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The source trees a person writes entries from. A tree is written a file at
//! a time, each at the revision the tree was read at, so nobody's change is
//! lost to another's.

use std::sync::Arc;

use arca::{BlobRef, HolderId, Lane, Record, Row, ScopedRead, ScopedTx, StoreError, Value};
use prima::digest::Digest;
use prima::words::counted;
use prima::{AthanorId, Class, EntryRef, Reason, Refusal, Revision, ScopeId, ScopeSet, b64};
use sanctum::Admitted;
use sanctum::asking::{About, Leave};
use sanctum::cards::Fact;

use crate::asking::{Acted, about, has_read};
use crate::bundle::{self, Bounds, Files, is_path};
use crate::ops::source::Content;
use crate::ops::{SourceWrite, SourceWriteArgs};
use crate::rows::{CORRUPT, Columns, Count, NOT_FOUND, number, source_scopes, text_or_null};
use crate::tables::{
    ADD_REVISION, ADD_SOURCE, DROP_REVISIONS, DROP_SOURCE, LAST_REVISION, SET_SOURCE, SOURCE,
};
use crate::{Core, Put};

/// The most a source comes to: what the builds service takes of one order.
pub(crate) const TREE_BOUNDS: Bounds = Bounds {
    files: 512,
    file_bytes: 1024 * 1024,
    bytes: 1024 * 1024,
};

const VERSIONED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("source_versioned"),
    "A source has no version. Name the entry without one.",
);
const PATH_INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("path_invalid"),
    "The path has to stay inside the source's own folder.",
);
const CONTENT_INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("content_invalid"),
    "The file's content isn't valid base64.",
);
pub(crate) const NO_FILE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("file_not_found"),
    "The source has no such file.",
);
const CONTENT_MISSING: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("content_missing"),
    "Give the file's content, or say that it is to be removed.",
);

/// A source tree, as its row has it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Tree {
    pub(crate) revision: Revision,
    pub(crate) files: BlobRef,
    /// What it was written from: every scope that a turn which ever wrote a
    /// file of it, or forked it, had read. It only grows, for as long as there
    /// is a source of this name.
    pub(crate) drew_on: ScopeSet,
}

struct TreeRow {
    revision: u64,
    digest: Digest,
    bytes: u64,
    drew_on: ScopeSet,
}

impl Record for TreeRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            revision: row.count("revision")?,
            digest: row.digest("files_digest")?,
            bytes: row.count("files_bytes")?,
            drew_on: row.drew_on()?,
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
        drew_on: row.drew_on,
    }))
}

/// Who pays for what is kept in `scope`: an athanor's own person.
pub(crate) fn payer(scope: ScopeId) -> Result<AthanorId, Refusal> {
    match scope {
        ScopeId::Athanor(own) => Ok(own),
        ScopeId::Shared(_) => Err(CORRUPT.into()),
    }
}

fn holder(entry: &EntryRef, revision: Revision) -> HolderId {
    HolderId(format!("source:{entry}:{}", revision.0))
}

/// The next revision of the athanor's sources. No two of them ever had one, so
/// that whoever saw a source at one saw these files, whatever was removed and
/// made again since.
fn revised(rows: &impl ScopedTx) -> Result<Revision, Refusal> {
    let last: Option<Count> = rows.one(LAST_REVISION, ())?;
    let next = last.map_or(1, |last| last.0 + 1);
    let revision = [("revision", Value::Integer(number(next)?))];
    rows.run(ADD_REVISION, revision)?;
    rows.run(DROP_REVISIONS, revision)?;
    Ok(Revision(next))
}

/// Gives `entry` a source, where it has none, which was written from what
/// `drew_on` names.
pub(crate) fn add(
    rows: &impl ScopedTx,
    entry: &EntryRef,
    (staged, charge): Put,
    from: Option<&EntryRef>,
    drew_on: &ScopeSet,
) -> Result<Revision, Refusal> {
    let (revision, name) = (revised(rows)?, entry.to_string());
    let (holder, blob) = (holder(entry, revision), staged.blob());
    let (digest, from) = (blob.digest.to_string(), from.map(EntryRef::to_string));
    let sources = source_scopes(drew_on)?;
    rows.run(
        ADD_SOURCE,
        [
            ("entry", Value::Text(&name)),
            ("revision", Value::Integer(number(revision.0)?)),
            ("files_digest", Value::Text(&digest)),
            ("files_holder", Value::Text(&holder.0)),
            ("files_bytes", Value::Integer(number(blob.size)?)),
            ("forked_from", text_or_null(from.as_deref())),
            ("source_scopes", Value::Text(&sources)),
        ],
    )?;
    rows.publish_blob(staged, holder, charge)?;
    Ok(revision)
}

/// The next revision of `entry`'s source, which was at `before`, written from
/// what `drew_on` names and nothing else.
fn set(
    rows: &impl ScopedTx,
    entry: &EntryRef,
    before: Revision,
    (staged, charge): Put,
    drew_on: &ScopeSet,
) -> Result<Revision, Refusal> {
    let (revision, name) = (revised(rows)?, entry.to_string());
    let (next, blob) = (holder(entry, revision), staged.blob());
    let (digest, sources) = (blob.digest.to_string(), source_scopes(drew_on)?);
    rows.release_blob(holder(entry, before))?;
    rows.run(
        SET_SOURCE,
        [
            ("entry", Value::Text(&name)),
            ("revision", Value::Integer(number(revision.0)?)),
            ("files_digest", Value::Text(&digest)),
            ("files_holder", Value::Text(&next.0)),
            ("files_bytes", Value::Integer(number(blob.size)?)),
            ("source_scopes", Value::Text(&sources)),
        ],
    )?;
    rows.publish_blob(staged, next, charge)?;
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

/// What a write makes of a source.
struct Edit {
    /// Of what the file is to hold, if it is to be there: what it hashes to, and
    /// how many bytes it is.
    content: Option<(Digest, usize)>,
    /// It removes a file that is not there.
    removes_nothing: bool,
    /// The source has it already.
    same: bool,
    /// All of the source with it.
    archive: Vec<u8>,
}

impl Edit {
    fn of(before: Files, path: &str, content: Option<Vec<u8>>) -> Result<Self, Refusal> {
        let said = content
            .as_deref()
            .map(|content| (Digest::of(content), content.len()));
        let removes_nothing = content.is_none() && !before.contains_key(path);
        let files = edited(before.clone(), path, content)?;
        Ok(Self {
            content: said,
            removes_nothing,
            same: files == before,
            archive: bundle::write(&files),
        })
    }
}

impl Sources {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// Writes a file of a source or removes one, at the revision the caller
    /// read. Room for it is found before anyone is asked, and nothing is put
    /// there until they said yes.
    pub async fn write(&self, op: Admitted<SourceWrite>) -> Result<Acted<SourceWritten>, Refusal> {
        if op.args().entry.version().is_some() {
            return Err(VERSIONED);
        }
        let op = Arc::new(op);
        let entry = op.args().entry.clone();
        let content = Arc::new(content(op.args())?);
        let (scope, tree) = self.reads(&op).await?;
        let edit = self.edit(&op, tree.as_ref(), content.clone()).await??;
        let at = Revision(op.args().at);
        let asks = writing(&entry, &op.args().path, edit.content, tree.as_ref())?;
        let stands = revision(tree.as_ref());
        if edit.removes_nothing && stands == at {
            return Err(NO_FILE);
        }
        // What the source has already is not written again, whoever wrote it:
        // the answer to the write before this one may have been lost.
        if stands != at || edit.same {
            return Ok(Acted::Done(told(tree.as_ref(), edit.same)));
        }
        let core = self.core.clone();
        let fits = core.fits(payer(scope)?, edit.archive).await?;
        let cards = core.sanctum.cards();
        let asked = cards.asks(&op, {
            let (op, entry) = (op.clone(), entry.clone());
            let (tree, asks) = (tree.clone(), asks.clone());
            move |tx| {
                let stands = find(&tx.athanor(&op.enter(tx)?), &entry)?;
                Ok((stands == tree).then_some(asks))
            }
        });
        if let Some(card) = asked.await? {
            return Ok(Acted::Asked(card));
        }
        let staged = core.put(scope, fits).await?;
        let of = op.clone();
        let written = self.core.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&op.enter(tx)?);
            if find(&rows, &entry)? != tree {
                return Ok(None);
            }
            if let Leave::Asked(card) = core.sanctum.cards().turn(tx, &op, asks)? {
                return Ok(Some(Acted::Asked(card)));
            }
            // A turn may have read on since it was admitted, and what the
            // other files say stays where it was from.
            let mut drew_on = op.read_scopes(tx)?;
            let revision = match &tree {
                None => add(&rows, &entry, staged, None, &drew_on)?,
                Some(tree) => {
                    drew_on.absorb(&tree.drew_on);
                    set(&rows, &entry, at, staged, &drew_on)?
                }
            };
            Ok::<_, Refusal>(Some(Acted::Done(SourceWritten::Written(revision))))
        });
        if let Some(written) = written.await? {
            return Ok(written);
        }
        // Another came first, and this one writes no more: what the source
        // holds by now says only what it is answered.
        let (_, tree) = self.reads(&of).await?;
        let edit = self.edit(&of, tree.as_ref(), content).await?;
        let same = edit.is_ok_and(|edit| edit.same);
        Ok(Acted::Done(told(tree.as_ref(), same)))
    }

    /// What the source that stands as `tree` is with `content` written as `op`
    /// has it, or why it cannot be.
    async fn edit(
        &self,
        op: &Arc<Admitted<SourceWrite>>,
        tree: Option<&Tree>,
        content: Arc<Option<Vec<u8>>>,
    ) -> Result<Result<Edit, Refusal>, Refusal> {
        let path = op.args().path.clone();
        let edits = move |before: Files| Edit::of(before, &path, Option::clone(&content));
        match tree {
            Some(tree) => {
                let edits = move |archive: Vec<u8>| Ok(edits(bundle::read(&archive, TREE_BOUNDS)?));
                self.core.opens(&tree.files, edits).await
            }
            None => self.core.computes(move || Ok(edits(Files::new()))).await,
        }
    }

    /// The source that `op` is of as it stands, and whose it is.
    async fn reads(
        &self,
        op: &Arc<Admitted<SourceWrite>>,
    ) -> Result<(ScopeId, Option<Tree>), Refusal> {
        let op = op.clone();
        let read = self.core.store().read(move |tx| {
            let rows = tx.athanor(&op.enter(tx)?);
            let tree = find(&rows, &op.args().entry)?;
            if let Some(tree) = &tree {
                has_read(&op, &tree.drew_on);
            }
            Ok::<_, Refusal>((rows.scope(), tree))
        });
        read.await
    }
}

/// What a write that is not done is answered where `tree` stands: that it is
/// written, if that is the `same` with it done, and else that it is another.
/// Where no source is, nothing is written.
fn told(tree: Option<&Tree>, same: bool) -> SourceWritten {
    let stands = revision(tree);
    if same && tree.is_some() {
        SourceWritten::Written(stands)
    } else {
        SourceWritten::Changed(stands)
    }
}

/// What a source is at, which is 0 where there is none.
fn revision(tree: Option<&Tree>) -> Revision {
    tree.map_or(Revision(0), |tree| tree.revision)
}

/// What a turn's person is asked before the file at `path` of `entry`'s
/// source holds `content`, or is removed: never what it is to hold.
fn writing(
    entry: &EntryRef,
    path: &str,
    content: Option<(Digest, usize)>,
    tree: Option<&Tree>,
) -> Result<About, Refusal> {
    let at = tree.map(|tree| (tree.revision.0, tree.files.digest));
    let said = (path, content.map(|(digest, _)| digest), at);
    let facts = match content {
        Some((_, bytes)) => {
            let mut facts = Fact::whole("File", path);
            facts.push(Fact::said("Size", counted(bytes as u64, "byte")));
            facts
        }
        None => Fact::whole("Removes the file", path),
    };
    about(entry, None, said, facts)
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

    /// One that lost to another writes no more, also where the other is gone by
    /// the time it looks and nothing stands in its way.
    #[test]
    fn a_write_that_is_not_done_is_told_by_what_stands() {
        let tree = Tree {
            revision: Revision(7),
            files: BlobRef {
                scope: ScopeId::Athanor(AthanorId::mint(1, [1; 10])),
                digest: Digest::of(b""),
                size: 0,
            },
            drew_on: ScopeSet::new(),
        };
        let (written, changed) = (SourceWritten::Written, SourceWritten::Changed);
        assert_eq!(told(Some(&tree), true), written(Revision(7)));
        assert_eq!(told(Some(&tree), false), changed(Revision(7)));
        for same in [true, false] {
            assert_eq!(told(None, same), changed(Revision(0)));
        }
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
