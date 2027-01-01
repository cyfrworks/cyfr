// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a turn's person is asked before a file of theirs is written, moved
//! or deleted: which file, what is there now, and of a write what it would leave
//! there (`Brings`), to read while they are asked.
//!
//! It is asked about what is there, so a file that somebody wrote between the
//! card and the yes is another question. What is added to a file is asked about as
//! that alone, whatever it goes behind. A yes for good to a file is for the folder it
//! is in. What is deleted is asked about each time.

use std::future::Future;

use arca::{Blobs, ScopedRead, WriteTx};
use prima::digest::Digest;
use prima::{CardId, Class, Operation, Refusal};
use sanctum::asking::{About, Doing, Leave};
use sanctum::cards::{Fact, StorageAction};
use sanctum::writes::{MAX_COMPARED, There, Writes};
use sanctum::{Admitted, Sanctum};

use super::tree::{self, Held, Stands, Whole};
use super::{KEEPS_CHANGING, TRIES};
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

/// What is at a place, as it is read for a card alone: to be shown beside what comes
/// there.
pub(crate) struct Was {
    /// Of the file that was read, which no other ever has, or 0 for nothing. None
    /// where the file was another each time.
    revision: Option<u64>,
    size: Option<u64>,
    file: Read,
}

enum Read {
    Nothing,
    Bytes(Vec<u8>),
    /// It has more than is compared.
    TooLarge,
    /// Its bytes did not come. That keeps nobody from writing others.
    Failed,
    Changes,
}

impl Was {
    pub(crate) const NOTHING: Self = Self {
        revision: Some(0),
        size: None,
        file: Read::Nothing,
    };
    /// A file that was another as often as it was looked at. What takes its place
    /// is asked about all the same, and the card says so.
    pub(crate) const CHANGING: Self = Self {
        revision: None,
        size: None,
        file: Read::Changes,
    };

    /// A file of `bytes` at `revision`.
    #[cfg(feature = "testkit")]
    pub(crate) const fn held(revision: u64, bytes: Vec<u8>) -> Self {
        Self {
            revision: Some(revision),
            size: Some(bytes.len() as u64),
            file: Read::Bytes(bytes),
        }
    }

    /// What `finds` finds, looked for anew where it was written again while it was
    /// read.
    pub(crate) async fn read<F>(blobs: &Blobs, finds: impl Fn() -> F) -> Result<Self, Refusal>
    where
        F: Future<Output = Result<Option<Held>, Refusal>>,
    {
        for _ in 0..TRIES {
            let Some(held) = finds().await? else {
                return Ok(Self::NOTHING);
            };
            let file = if held.size > MAX_COMPARED as u64 {
                Read::TooLarge
            } else {
                match tree::bytes(blobs, &held).await {
                    Ok(bytes) => Read::Bytes(bytes),
                    Err(why) if why.class == Class::NotFound => continue,
                    Err(_) => Read::Failed,
                }
            };
            return Ok(Self {
                revision: Some(held.revision),
                size: Some(held.size),
                file,
            });
        }
        Ok(Self::CHANGING)
    }
}

/// What a card of a write shows its person: what it would leave, and how much. It is
/// made once somebody is to be asked, and for that alone.
pub(crate) struct Brings {
    writes: Writes,
    facts: Vec<Fact>,
    /// The revision of what it was held against, where it was against one file.
    revision: Option<u64>,
}

impl Brings {
    /// `given` in the place of what `was` there.
    pub(crate) fn over(given: &[u8], was: &Was) -> Self {
        let there = match &was.file {
            Read::Nothing => There::Nothing,
            Read::Bytes(bytes) => There::Bytes(bytes),
            Read::TooLarge => There::TooLarge,
            Read::Failed => There::Unread,
            Read::Changes => There::Changes,
        };
        let now = match was.file {
            Read::Nothing => Some(Fact::said("There now", "Nothing")),
            _ => was.size.map(|size| Fact::said("Replaces", bytes(size))),
        };
        let size = Fact::said("Size", bytes(given.len() as u64));
        Self {
            writes: Writes::all(given, there, &is(given)),
            facts: [Some(size), now].into_iter().flatten().collect(),
            revision: was.revision,
        }
    }

    /// `given` at the end of a file, of which nothing is read.
    pub(crate) fn added(given: &[u8]) -> Self {
        Self {
            writes: Writes::added(given, &is(given)),
            facts: vec![Fact::said("Size", bytes(given.len() as u64))],
            revision: None,
        }
    }

    /// What is shown where the file is at `revision` as its person is asked.
    pub(crate) fn beside(&self, revision: u64) -> Result<(Writes, Vec<Fact>), Refusal> {
        if self.revision.is_some_and(|held| held != revision) {
            return Err(KEEPS_CHANGING);
        }
        Ok((self.writes.clone(), self.facts.clone()))
    }
}

/// What `given` is called where it is no text.
fn is(given: &[u8]) -> String {
    pictures::read(given).map_or_else(
        || "not text".to_owned(),
        |it| format!("a picture of {} by {}", it.width, it.height),
    )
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
    /// place of what was `seen` of it. None where nothing would be written. What
    /// its person reads is not there before they are to be asked (`WRITE_NOT_SHOWN`).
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
        let path = path.as_str();
        // What is added is asked about as that, whatever it goes behind: what the turn
        // has seen there is its own to hold to.
        let (held_to, now) = match there.revision {
            _ if *is_behind => ("behind".to_owned(), None),
            0 => ("0".to_owned(), Some(Fact::said("There now", "Nothing"))),
            revision => {
                let replaces = Fact::said("Replaces", bytes(there.size));
                (revision.to_string(), Some(replaces))
            }
        };
        let size = Fact::said("Size", bytes(*size));
        About {
            digest: Digest::of(format!("{path}\n{digest}\n{held_to}").as_bytes()),
            what: Doing::Storage {
                path: path.to_owned(),
                action: StorageAction::Write,
                folder: self.path.allowed_with().to_owned(),
                writes,
            },
            facts: [Some(size), now].into_iter().flatten().collect(),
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
