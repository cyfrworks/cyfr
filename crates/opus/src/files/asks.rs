// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a turn's person is asked before a file of theirs is written, moved
//! or deleted: which file, and what is there now, and never what is in it.
//!
//! It is asked about what is there, so a file that somebody wrote between the
//! card and the yes is another question. A yes for good to a file is for the
//! folder it is in. What is deleted is asked about each time.

use arca::{ScopedRead, WriteTx};
use prima::digest::Digest;
use prima::{CardId, Operation, Refusal};
use sanctum::asking::{About, Doing, Leave};
use sanctum::cards::{Fact, StorageAction};
use sanctum::{Admitted, Sanctum};

use super::tree::{self, Stands, Whole};
use crate::core::files::FilePath;
use crate::ops::{FileDelete, FileMove};

/// What came of changing a person's files.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Came<T> {
    Done(T),
    /// Nothing is changed until they say yes to this card.
    Asked(CardId),
}

fn fact(label: &str, value: String) -> Fact {
    Fact {
        label: label.to_owned(),
        value,
        untrusted: false,
    }
}

fn bytes(size: u64) -> String {
    match size {
        1 => "1 byte".to_owned(),
        size => format!("{size} bytes"),
    }
}

/// A write that a turn asks for.
#[derive(Clone)]
pub(super) struct Writing {
    pub(super) path: FilePath,
    /// Of what it brings, and how much that is.
    pub(super) digest: Digest,
    pub(super) size: u64,
    /// Whether it goes behind what the file has.
    pub(super) is_behind: bool,
}

impl Writing {
    /// What is asked where the file comes to have what `whole` is of, in the
    /// place of what was `seen` of it. None where nothing would be written.
    pub(super) fn about(
        &self,
        rows: &impl ScopedRead,
        seen: Option<u64>,
        whole: Digest,
    ) -> Result<Option<About>, Refusal> {
        let there = tree::takes(rows, &self.path, seen, whole)?;
        Ok(there.map(|there| self.where_it_stands(&there)))
    }

    fn where_it_stands(&self, there: &Stands) -> About {
        let Self {
            path,
            digest,
            size,
            is_behind,
        } = self;
        let (path, revision) = (path.as_str(), there.revision);
        let now = match (revision, is_behind) {
            (0, _) => fact("There now", "Nothing".to_owned()),
            (_, true) => fact("Goes behind", bytes(there.size)),
            (_, false) => fact("Replaces", bytes(there.size)),
        };
        About {
            digest: Digest::of(format!("{path}\n{digest}\n{is_behind}\n{revision}").as_bytes()),
            what: Doing::Storage {
                path: path.to_owned(),
                action: StorageAction::Write,
                folder: self.path.allowed_with().to_owned(),
            },
            facts: vec![fact("Size", bytes(*size)), now],
        }
    }
}

/// How much is moved or deleted. How many files a folder has is said of a
/// folder alone.
fn all_of(path: &str, whole: &Whole) -> Vec<Fact> {
    let files = path
        .ends_with('/')
        .then(|| fact("Files", whole.files.to_string()));
    let size = fact("Size", bytes(whole.size));
    files.into_iter().chain([size]).collect()
}

/// A move of `whole`, each of whose places is with `folders` for good.
pub(super) fn moving(call: &Admitted<FileMove>, folders: [&str; 2], whole: &Whole) -> About {
    let (path, to) = (&call.args().path, &call.args().to);
    About {
        digest: Digest::of(format!("{path}\n{to}\n{}", whole.digest).as_bytes()),
        what: Doing::Move {
            path: path.clone(),
            to: to.clone(),
            folders: folders.map(str::to_owned),
        },
        facts: all_of(path, whole),
    }
}

/// Deleting `whole`.
pub(super) fn deleting(call: &Admitted<FileDelete>, folder: &str, whole: &Whole) -> About {
    let path = &call.args().path;
    About {
        digest: Digest::of(format!("{path}\n{}", whole.digest).as_bytes()),
        what: Doing::Storage {
            path: path.clone(),
            action: StorageAction::Delete,
            folder: folder.to_owned(),
        },
        facts: all_of(path, whole),
    }
}

/// The card its person is asked on before a turn does what `about` says, in
/// the transaction that does it, or none where it may be done. It is looked
/// up for a turn alone: what a person does themselves nobody is asked about.
/// Where it says none, nothing would be done.
pub(super) fn asked<O: Operation>(
    (sanctum, tx): (&Sanctum, &WriteTx<'_>),
    call: &Admitted<O>,
    about: impl FnOnce() -> Result<Option<About>, Refusal>,
) -> Result<Option<CardId>, Refusal> {
    if call.execution().is_none() {
        return Ok(None);
    }
    let Some(about) = about()? else {
        return Ok(None);
    };
    match sanctum.cards().turn(tx, call, about)? {
        Leave::Given => Ok(None),
        Leave::Asked(card) => Ok(Some(card)),
    }
}

#[cfg(test)]
mod tests;
