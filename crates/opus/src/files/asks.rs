// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a turn's person is asked before a file of theirs is written, moved
//! or deleted: which file, what is there now, and of a write what it would leave
//! there (`Brings`), to read while they are asked.
//!
//! It is asked about what is there, so a file that somebody wrote between the
//! card and the yes is another question. A yes for good to a file is for the
//! folder it is in. What is deleted is asked about each time.

use arca::{Blobs, ScopedRead, WriteTx};
use prima::digest::Digest;
use prima::{CardId, Class, Operation, Refusal};
use sanctum::asking::{About, Doing, Leave};
use sanctum::cards::{Fact, StorageAction};
use sanctum::writes::{MAX_COMPARED, There, Writes};
use sanctum::{Admitted, Sanctum};

use super::KEEPS_CHANGING;
use super::tree::{self, Held, Stands, Whole};
use crate::core::files::FilePath;
use crate::core::pictures;
use crate::ops::{FileDelete, FileMove};

/// What came of changing a person's files.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Came<T> {
    Done(T),
    /// Nothing is changed until they say yes to this card.
    Asked(CardId),
}

fn bytes(size: u64) -> String {
    match size {
        1 => "1 byte".to_owned(),
        size => format!("{size} bytes"),
    }
}

/// What is at a place, to be shown beside what comes there: a file as it was read
/// at a revision, which no other file ever has, or nothing at 0.
pub(crate) struct Was {
    pub(crate) revision: u64,
    pub(crate) file: Read,
}

impl Was {
    pub(crate) const NOTHING: Self = Self {
        revision: 0,
        file: Read::Nothing,
    };

    /// What is `there`. It is refused as `not_found` where that was written again
    /// while it was read, and by nothing else.
    pub(crate) async fn read(blobs: &Blobs, there: Option<&Held>) -> Result<Self, Refusal> {
        let Some(held) = there else {
            return Ok(Self::NOTHING);
        };
        let file = if held.size > MAX_COMPARED as u64 {
            Read::TooLarge(held.size)
        } else {
            match tree::bytes(blobs, held).await {
                Ok(bytes) => Read::Bytes(bytes),
                Err(why) if why.class == Class::NotFound => return Err(why),
                Err(_) => Read::Failed,
            }
        };
        Ok(Self {
            revision: held.revision,
            file,
        })
    }
}

pub(crate) enum Read {
    Nothing,
    Bytes(Vec<u8>),
    /// Of so many bytes, which is more than is compared.
    TooLarge(u64),
    /// Its bytes did not come. That keeps nobody from writing others.
    Failed,
}

/// What a write would leave at a place, as its card shows it, and the revision
/// of what it was held against: with another there by then it says nothing.
pub(crate) struct Brings {
    writes: Writes,
    revision: u64,
    /// How much is brought, and what it is held against.
    facts: Vec<Fact>,
}

impl Brings {
    /// `given` in the place of what `was` there, or behind that.
    pub(crate) fn of(given: &[u8], is_behind: bool, was: &Was) -> Self {
        let (there, size) = match &was.file {
            Read::Nothing => (There::Nothing, Some(0)),
            Read::Bytes(bytes) => (There::Bytes(bytes), Some(bytes.len() as u64)),
            Read::TooLarge(size) => (There::TooLarge, Some(*size)),
            Read::Failed => (There::Unread, None),
        };
        let other = pictures::read(given).map_or_else(
            || "not text".to_owned(),
            |it| format!("a picture of {} by {}", it.width, it.height),
        );
        let writes = if is_behind {
            Writes::behind(given, there, &other)
        } else {
            Writes::all(given, there, &other)
        };
        Self {
            writes,
            revision: was.revision,
            facts: said_of(given.len() as u64, is_behind, was.revision, size),
        }
    }

    /// What is shown where the file is at `revision` as its person is asked.
    pub(crate) fn beside(&self, revision: u64) -> Result<(Writes, Vec<Fact>), Refusal> {
        if self.revision != revision {
            return Err(KEEPS_CHANGING);
        }
        Ok((self.writes.clone(), self.facts.clone()))
    }
}

/// How much a write brings and what is at its place, as facts of its card: a file at
/// `revision` of `there` bytes, where that is known, or nothing at 0.
fn said_of(size: u64, is_behind: bool, revision: u64, there: Option<u64>) -> Vec<Fact> {
    let now = match there.map(bytes) {
        _ if revision == 0 => Some(Fact::said("There now", "Nothing")),
        Some(there) if is_behind => Some(Fact::said("Goes behind", there)),
        there => there.map(|there| Fact::said("Replaces", there)),
    };
    let size = Fact::said("Size", bytes(size));
    [Some(size), now].into_iter().flatten().collect()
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
        brings: Option<&Brings>,
    ) -> Result<Option<About>, Refusal> {
        let there = tree::takes(rows, &self.path, seen, whole)?;
        let about = there.map(|there| {
            let shown = brings.map(|it| it.beside(there.revision)).transpose()?;
            Ok(self.where_it_stands(&there, shown.map(|(writes, _)| writes)))
        });
        about.transpose()
    }

    fn where_it_stands(&self, there: &Stands, writes: Option<Writes>) -> About {
        let Self {
            path,
            digest,
            size,
            is_behind,
        } = self;
        let (path, revision) = (path.as_str(), there.revision);
        About {
            digest: Digest::of(format!("{path}\n{digest}\n{is_behind}\n{revision}").as_bytes()),
            what: Doing::Storage {
                path: path.to_owned(),
                action: StorageAction::Write,
                folder: self.path.allowed_with().to_owned(),
                writes,
            },
            facts: said_of(*size, *is_behind, revision, Some(there.size)),
        }
    }
}

/// How much is moved or deleted. How many files a folder has is said of a
/// folder alone.
fn all_of(path: &str, whole: &Whole) -> Vec<Fact> {
    let files = path
        .ends_with('/')
        .then(|| Fact::said("Files", whole.files));
    let size = Fact::said("Size", bytes(whole.size));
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
            writes: None,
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
