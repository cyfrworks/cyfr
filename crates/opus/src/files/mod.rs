// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A person's files, and what they offer of them to another.
//!
//! The files are rows of their athanor (`tree`). A file reaches another
//! person by an offer they accept, and by nothing else: a copy is made as it
//! is offered (`offers`), which is theirs before it is put in its place
//! (`receipts`).

#[cfg(test)]
mod home;
pub(crate) mod offers;
pub(crate) mod receipts;
pub(crate) mod run;
mod sweep;
#[cfg(test)]
mod tests;
pub(crate) mod tree;

use std::sync::Arc;

use arca::{
    AthanorGrant, AthanorTx, Head, Lane, ReadTx, Record, Row, ScopedRead, ScopedTx, StoreError, Tx,
    Value,
};
use prima::digest::Digest;
use prima::{
    AthanorId, Class, Generation, Operation, PersonId, Reason, Refusal, RunId, ScopeId, ScopeSet,
};
use sanctum::{Admitted, Execution, Sanctum};

use crate::Opus;
use crate::core::files::{Behind, FilePath, FolderPath, Met, Path, behind, met};
use crate::locus::random;
use crate::ops::{FileDelete, FileList, FileMove, FileRead, FileWrite, FileWriteArgs};
use crate::tables::{ADD_FILE_TREE, FILE_TREE, TRANSFERS};
use tree::{Entry, Held, NO_FILE, Stands, Touched, Wrote};

pub(crate) use offers::LostSeats;

/// Rises when an offer, or a file that was accepted, is somewhere else than
/// it was.
pub const OFFER_CHANGED: Head = Head::new("opus.offer.changed");

pub(crate) const PATH_INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("file_path_invalid"),
    "A file is named by its path under data/, and a folder by one that ends in a slash.",
);
const KEEPS_CHANGING: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("file_keeps_changing"),
    "This file is being written over and over. Try again in a moment.",
);
const NO_REVISION: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("folder_has_no_revision"),
    "Only a file is deleted by what was seen of it.",
);

/// How often something that changes while it is looked at is looked at.
const TRIES: usize = 4;

/// A row that does not read as what was written there.
const CORRUPT: StoreError = StoreError::Corrupt {
    statement: "opus_files",
};

fn natural(row: &Row<'_>, name: &str) -> Result<u64, StoreError> {
    u64::try_from(row.integer(name)?).map_err(|_| CORRUPT)
}

/// What is stored of a number: every one here is far below the most a row
/// holds.
fn stored(number: u64) -> Value<'static> {
    Value::Integer(i64::try_from(number).unwrap_or(i64::MAX))
}

/// The id a column holds.
fn id<T, E>(
    row: &Row<'_>,
    name: &str,
    parse: impl FnOnce(&str) -> Result<T, E>,
) -> Result<T, StoreError> {
    parse(row.text(name)?).map_err(|_| CORRUPT)
}

struct Count(u64);

impl Record for Count {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        natural(row, "n").map(Self)
    }
}

/// What an athanor has of its files as a whole.
struct Tree {
    revision: u64,
    run: RunId,
    attempt: Generation,
}

impl Record for Tree {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            revision: natural(row, "revision")?,
            run: id(row, "run_id", RunId::parse)?,
            attempt: Generation::new(natural(row, "generation")?).ok_or(CORRUPT)?,
        })
    }
}

fn made(rows: &impl ScopedRead) -> Result<Option<Tree>, StoreError> {
    rows.one(FILE_TREE, ())
}

/// The athanor's own, made with its first file or its first transfer.
fn own(rows: &AthanorTx<'_, '_>) -> Result<Tree, Refusal> {
    if let Some(tree) = made(rows)? {
        return Ok(tree);
    }
    let tree = Tree {
        revision: 0,
        run: RunId::mint(rows.now().0, random()?),
        attempt: Generation::FIRST,
    };
    let run = tree.run.to_string();
    let row = [
        ("revision", stored(tree.revision)),
        ("run_id", Value::Text(&run)),
        ("generation", stored(tree.attempt.get())),
    ];
    rows.run(ADD_FILE_TREE, row)?;
    Ok(tree)
}

/// What goes on for a person's transfers while they are away: an execution
/// of their own athanor's, which Opus holds open for as long as there is
/// something of theirs to end or to put in its place.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Transfers {
    person: PersonId,
    run: RunId,
    attempt: Generation,
}

impl Transfers {
    const fn of(tree: &Tree, person: PersonId) -> Self {
        Self {
            person,
            run: tree.run,
            attempt: tree.attempt,
        }
    }

    fn execution(&self) -> Execution {
        Execution::Run {
            run: self.run,
            attempt: self.attempt,
        }
    }

    /// The person's own athanor, while the home lets them in. What they
    /// accepted or offered with is asked no more: it was their doing then.
    fn enter<'x>(&self, sanctum: &Sanctum, tx: &impl Tx<'x>) -> Result<AthanorGrant<'x>, Refusal> {
        sanctum.enter_execution(tx, self.person, self.execution(), None)
    }
}

/// Whether `run` is what the transfers of this athanor's person go on as, at
/// `attempt`, and there is something of theirs left to do.
pub(crate) fn holds(
    rows: &impl ScopedRead,
    run: RunId,
    attempt: Generation,
) -> Result<bool, StoreError> {
    let run = run.to_string();
    let open = [
        ("run_id", Value::Text(&run)),
        ("generation", stored(attempt.get())),
    ];
    let open: Option<Count> = rows.one(TRANSFERS, open)?;
    Ok(open.is_some_and(|open| open.0 > 0))
}

/// The athanor whose rows these are.
fn athanor(rows: &impl ScopedRead) -> Result<AthanorId, StoreError> {
    match rows.scope() {
        ScopeId::Athanor(id) => Ok(id),
        ScopeId::Shared(_) => Err(CORRUPT),
    }
}

/// Tells the Gate what the answer to `call` draws on beside the rows it
/// reached. Whoever is answered anything of a file, that it is there or what
/// it is called, has read by it what the file drew on: whoever wrote it may
/// have named it for that.
fn has_read<O: Operation>(call: &Admitted<O>, drew_on: &ScopeSet) {
    for scope in drew_on.iter() {
        call.drew_on(*scope);
    }
}

/// What a write comes to, before anything is stored for it.
enum Comes {
    /// The file is to have all this, in the place of the revision that was
    /// seen or of whatever is there. What it draws on is what stays of the
    /// file did: whatever its person, or a turn of theirs, brings to it is
    /// theirs to read already.
    To(Vec<u8>, Option<u64>, ScopeSet),
    /// Nothing is to be written.
    Already(Wrote),
}

pub struct Files<'o> {
    pub(crate) opus: &'o Opus,
}

impl Files<'_> {
    /// What `look` finds, with its bytes. A file that is written again
    /// between the two is looked for again.
    async fn read_as(
        &self,
        look: impl Fn(&ReadTx<'_>) -> Result<Held, Refusal> + Clone + Send + 'static,
    ) -> Result<(Held, Vec<u8>), Refusal> {
        for _ in 0..TRIES {
            let held = self.opus.sanctum.store().read(look.clone()).await?;
            match tree::bytes(&self.opus.blobs, &held).await {
                Err(why) if why.class == Class::NotFound => {}
                bytes => return Ok((held, bytes?)),
            }
        }
        Err(KEEPS_CHANGING)
    }

    /// Up to `most` of what is in a folder, after the name the call says.
    pub(crate) async fn list(
        &self,
        call: Admitted<FileList>,
        most: usize,
    ) -> Result<Vec<Entry>, Refusal> {
        let folder = FolderPath::parse(&call.args().folder).ok_or(PATH_INVALID)?;
        let listed = self.opus.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let after = call.args().after.as_deref().unwrap_or_default();
            let (entries, drew_on) = tree::list(&rows, &folder, after, most)?;
            has_read(&call, &drew_on);
            Ok(entries)
        });
        listed.await
    }

    /// A file, with all its bytes.
    pub(crate) async fn read(&self, call: Admitted<FileRead>) -> Result<(Held, Vec<u8>), Refusal> {
        let path = FilePath::parse(&call.args().path).ok_or(PATH_INVALID)?;
        let call = Arc::new(call);
        let at = call.clone();
        let read = self.read_as(move |tx| {
            let rows = tx.athanor(&at.enter(tx)?);
            tree::find(&rows, &path)?.ok_or(NO_FILE)
        });
        let (held, bytes) = read.await?;
        has_read(&call, &held.drew_on);
        Ok((held, bytes))
    }

    /// Writes `given` as the file the call names, or behind what it has. The
    /// same write again finds its bytes there, and is answered as the first:
    /// nothing is stored for it, and nobody is charged.
    pub(crate) async fn write(
        &self,
        call: Admitted<FileWrite>,
        given: Vec<u8>,
    ) -> Result<Wrote, Refusal> {
        let call = Arc::new(call);
        let wrote = self.writes(&call, given).await?;
        let (Wrote::Written(stands) | Wrote::Changed(stands)) = &wrote;
        has_read(&call, &stands.drew_on);
        Ok(wrote)
    }

    async fn writes(
        &self,
        call: &Arc<Admitted<FileWrite>>,
        given: Vec<u8>,
    ) -> Result<Wrote, Refusal> {
        let path = FilePath::parse(&call.args().path).ok_or(PATH_INVALID)?;
        tree::fits(given.len() as u64)?;
        for _ in 0..TRIES {
            let (at, named) = (call.clone(), path.clone());
            let found = self.opus.sanctum.store().read(move |tx| {
                let rows = tx.athanor(&at.enter(tx)?);
                Ok::<_, Refusal>((athanor(&rows)?, tree::find(&rows, &named)?))
            });
            let (own, there) = found.await?;
            let (whole, seen, drew_on) =
                match self.comes_to(there.as_ref(), &given, call.args()).await {
                    // It was written again while it was read.
                    Err(why) if why.class == Class::NotFound => continue,
                    comes_to => match comes_to? {
                        Comes::To(whole, seen, drew_on) => (whole, seen, drew_on),
                        Comes::Already(wrote) => return Ok(wrote),
                    },
                };
            let staged = tree::stage(&self.opus.blobs, own, whole).await?;
            let (at, named) = (call.clone(), path.clone());
            let wrote = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
                let rows = tx.athanor(&at.enter(tx)?);
                tree::write(&rows, &named, seen, staged, &drew_on)
            });
            let wrote = wrote.await?;
            // What someone faster left there may be this very write.
            if matches!(wrote, Wrote::Written(_)) || call.args().behind.is_none() {
                return Ok(wrote);
            }
        }
        Err(KEEPS_CHANGING)
    }

    /// What the file is to have once `given` is written as `args` say, where
    /// `there` is what it is now.
    async fn comes_to(
        &self,
        there: Option<&Held>,
        given: &[u8],
        args: &FileWriteArgs,
    ) -> Result<Comes, Refusal> {
        let stands = Stands::of(there);
        let Some(after) = args.behind else {
            let same = there.is_some_and(|file| file.blob.digest == Digest::of(given));
            return Ok(match met(stands.revision, same, args.seen) {
                Met::Writes => Comes::To(given.to_vec(), args.seen, ScopeSet::new()),
                Met::Repeats => Comes::Already(Wrote::Written(stands)),
                Met::Changed => Comes::Already(Wrote::Changed(stands)),
            });
        };
        let size = there.map(|file| file.size);
        let written = match behind(size, after, given.len() as u64) {
            Behind::Writes => {
                if met(stands.revision, false, args.seen) == Met::Writes {
                    let whole = tree::with(&self.opus.blobs, there, given).await?;
                    return Ok(Comes::To(whole, Some(stands.revision), stands.drew_on));
                }
                false
            }
            Behind::There => tree::with(&self.opus.blobs, there, &[])
                .await?
                .ends_with(given),
            Behind::Changed => false,
        };
        Ok(Comes::Already(if written {
            Wrote::Written(stands)
        } else {
            Wrote::Changed(stands)
        }))
    }

    /// Moves a file, or a folder whole, to where nothing is yet, and says
    /// how many files that is.
    pub(crate) async fn r#move(&self, call: Admitted<FileMove>) -> Result<u64, Refusal> {
        let args = call.args();
        let (from, to) = (Path::parse(&args.path), Path::parse(&args.to));
        let moved = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let moved = match (from, to) {
                (Some(Path::File(path)), Some(Path::File(to))) => {
                    tree::move_file(&rows, &path, &to)
                }
                (Some(Path::Folder(folder)), Some(Path::Folder(to))) => {
                    tree::move_folder(&rows, &folder, &to)
                }
                _ => return Err(PATH_INVALID),
            };
            let Touched { files, drew_on } = moved?;
            has_read(&call, &drew_on);
            Ok(files)
        });
        moved.await
    }

    /// Deletes a file, or a folder with everything in it, and says how many
    /// files that was. A folder of many goes a part at a time: whoever asks
    /// again deletes the rest.
    pub(crate) async fn delete(&self, call: Admitted<FileDelete>) -> Result<u64, Refusal> {
        let path = Path::parse(&call.args().path).ok_or(PATH_INVALID)?;
        if matches!(path, Path::Folder(_)) && call.args().seen.is_some() {
            return Err(NO_REVISION);
        }
        let (call, mut gone) = (Arc::new(call), 0);
        loop {
            let (at, path) = (call.clone(), path.clone());
            // It gives back what the disk has too little of.
            let deleted = self.opus.sanctum.store().write(Lane::Control, move |tx| {
                let rows = tx.athanor(&at.enter(tx)?);
                let (gone, more) = match &path {
                    Path::File(path) => (tree::delete(&rows, path, at.args().seen)?, false),
                    Path::Folder(folder) => tree::delete_in(&rows, folder)?,
                };
                has_read(&at, &gone.drew_on);
                Ok::<_, Refusal>((gone.files, more))
            });
            let (some, more) = deleted.await?;
            gone += some;
            if !more {
                return Ok(gone);
            }
        }
    }
}
