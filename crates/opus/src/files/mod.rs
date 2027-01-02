// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A person's files, and what they offer of them to another.
//!
//! The files are rows of their athanor (`tree`). A file reaches another
//! person by an offer they accept, and by nothing else: a copy is made as it
//! is offered (`offers`), which is theirs before it is put in its place
//! (`receipts`).
//!
//! What a turn changes of them its person is asked about first (`asks`).

pub(crate) mod asks;
#[cfg(test)]
pub(crate) mod home;
pub(crate) mod offers;
pub(crate) mod receipts;
pub(crate) mod run;
mod sweep;
#[cfg(test)]
mod tests;
pub(crate) mod tree;

use std::sync::Arc;

use arca::{
    AthanorGrant, AthanorRead, AthanorTx, BlobRef, Head, Lane, Record, Row, ScopedRead, ScopedTx,
    StoreError, Tx, Value,
};
use prima::digest::Digest;
use prima::picture::{self, Picture};
use prima::{
    AthanorId, CardId, Class, Generation, Operation, PersonId, Reason, Refusal, Revision, RunId,
    ScopeId, ScopeSet,
};
use sanctum::cards::WRITE_NOT_SHOWN;
use sanctum::{Admitted, Execution, Sanctum};

use crate::Opus;
use crate::core::files::{Behind, FilePath, FolderPath, Met, Path, Way, behind, met};
use crate::locus::random;
use crate::ops::{FileDelete, FileList, FileLook, FileMove, FileRead, FileWrite, FileWriteArgs};
use crate::tables::{ADD_FILE_TREE, FILE_TREE, TRANSFERS};
use asks::{Brings, Came, Was, Writing, asked};
use tree::{CHANGED, Entry, Held, Leaving, Moving, NO_FILE, Over, Stands, Whole, Wrote};

pub(crate) use offers::LostSeats;

/// Rises when an offer, or a file that was accepted, is somewhere else than
/// it was.
pub const OFFER_CHANGED: Head = Head::new("opus.offer.changed");

pub(crate) const PATH_INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("file_path_invalid"),
    "Name a file by its path under data/. A folder's path ends with a slash.",
);
pub(crate) const KEEPS_CHANGING: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("file_keeps_changing"),
    "This file keeps changing. Try again in a moment.",
);
const NO_REVISION: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("folder_has_no_revision"),
    "The revision that was seen only goes with a file.",
);

const NO_WHOLE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("file_is_no_folder"),
    "The fingerprint of everything in it only goes with a folder.",
);
const WHOLE_IS_A_PERSONS: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("whole_is_a_persons"),
    "Only a person can look at or delete a whole folder at once.",
);
const FOLDER_CHANGED: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("folder_changed"),
    "This folder has changed since. Look at it again.",
);

const PICTURE_TOO_LARGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("picture_too_large"),
    "A picture to look at can have at most 128 KB, and at most 2,048 pixels on each side.",
);
const NO_PICTURE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("not_a_picture"),
    "Only PNG, JPEG and WebP pictures can be looked at.",
);

/// The most bytes and the longest edge of a picture a turn looks at.
const MAX_PICTURE_BYTES: u64 = 131_072;
const MAX_PICTURE_EDGE: u32 = 2_048;

/// How often something that changes while it is looked at is looked at.
pub(crate) const TRIES: usize = 4;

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
/// something they accepted to put in its place.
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
    /// accepted with is asked no more: it was their doing then.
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

/// Tells the Gate what `call` is told from beside the rows it reached.
/// Whoever is told anything of a file, or of what was set to start by itself,
/// that it is there or what it is called, has read by it what that drew on:
/// whoever wrote it may have named it for that. A refusal tells as much, so
/// this is said before there may be one.
pub(crate) fn has_read<O: Operation>(call: &Admitted<O>, drew_on: &ScopeSet) {
    for scope in drew_on.iter() {
        call.drew_on(*scope);
    }
}

/// The same of what is at `path`, or in the way of a file there. Each look a
/// write takes at its place says it: whether anything is written, and whether
/// somebody is asked first, tells what was found there.
fn has_met<O: Operation>(
    call: &Admitted<O>,
    rows: &impl ScopedRead,
    path: &FilePath,
) -> Result<(), Refusal> {
    has_read(call, &tree::taken_by(rows, path)?.unwrap_or_default());
    Ok(())
}

/// What a write comes to, before anything is stored for it.
enum Comes {
    /// The file is to have all this. What it is from is found as it is
    /// written.
    To(Vec<u8>, Over),
    /// Nothing is to be written.
    Already(Wrote),
}

/// One file as it stands.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FileAt {
    pub blob: BlobRef,
    pub revision: Revision,
    pub size: u64,
    /// What whoever wrote it had read. Whoever copies the file elsewhere has
    /// read it too.
    pub drew_on: ScopeSet,
}

pub struct Files<'o> {
    pub(crate) opus: &'o Opus,
}

impl Files<'_> {
    /// The file of `rows` at `path`: for whoever copies it elsewhere, who
    /// saw it at some revision and says themselves that it is at another. The
    /// rows are its whole right to it, and its bytes are Arca's to read,
    /// outside the transaction. Nothing is held by it: whoever commits a copy
    /// asks again in that transaction.
    pub fn at(&self, rows: &AthanorRead<'_, '_>, path: &str) -> Result<FileAt, Refusal> {
        let path = FilePath::parse(path).ok_or(PATH_INVALID)?;
        let held = tree::find(rows, &path)?.ok_or(NO_FILE)?;
        Ok(FileAt {
            blob: held.blob,
            revision: Revision(held.revision),
            size: held.size,
            drew_on: held.drew_on,
        })
    }

    /// Up to `most` of what is in a folder, after the name the call says.
    pub(crate) async fn list(
        &self,
        call: Admitted<FileList>,
        most: usize,
    ) -> Result<(Vec<Entry>, Option<Whole>), Refusal> {
        let folder = FolderPath::parse(&call.args().folder).ok_or(PATH_INVALID)?;
        if call.args().whole.is_some() && call.execution().is_some() {
            return Err(WHOLE_IS_A_PERSONS);
        }
        let listed = self.opus.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let after = call.args().after.as_deref().unwrap_or_default();
            let entries = tree::list(&rows, &folder, after, most)?;
            if call.execution().is_some() {
                has_read(&call, &tree::listed_from(&rows, &folder, &entries)?);
            }
            let whole = match call.args().whole {
                Some(true) => tree::leaves(&rows, &Path::Folder(folder), None)?,
                _ => None,
            };
            Ok((entries, whole))
        });
        listed.await
    }

    pub(crate) async fn read(&self, call: Admitted<FileRead>) -> Result<(Held, Vec<u8>), Refusal> {
        let path = FilePath::parse(&call.args().path).ok_or(PATH_INVALID)?;
        self.whole(call, path, |_| Ok(())).await
    }

    /// What the picture a turn is about to be shown is, by its header. It is
    /// of a size that is one piece of a blob, and no larger one is read.
    pub(crate) async fn look(&self, call: Admitted<FileLook>) -> Result<(Held, Picture), Refusal> {
        let path = FilePath::parse(&call.args().path).ok_or(PATH_INVALID)?;
        let seen = call.args().seen;
        let is_wanted = |held: &Held| {
            if seen.is_some_and(|seen| seen != held.revision) {
                Err(CHANGED)
            } else if held.size > MAX_PICTURE_BYTES {
                Err(PICTURE_TOO_LARGE)
            } else {
                Ok(())
            }
        };
        let (held, bytes) = self.whole(call, path, is_wanted).await?;
        let picture = picture::read(&bytes)
            .and_then(Result::ok)
            .ok_or(NO_PICTURE)?;
        if picture.width.max(picture.height) > MAX_PICTURE_EDGE {
            return Err(PICTURE_TOO_LARGE);
        }
        Ok((held, picture))
    }

    /// A file that `is_wanted`, with all its bytes. One that is written again
    /// between the two is looked for again.
    async fn whole<O: Operation<Args: Sync>>(
        &self,
        call: Admitted<O>,
        path: FilePath,
        is_wanted: impl Fn(&Held) -> Result<(), Refusal>,
    ) -> Result<(Held, Vec<u8>), Refusal> {
        let call = Arc::new(call);
        for _ in 0..TRIES {
            let (at, named) = (call.clone(), path.clone());
            let found = self.opus.sanctum.store().read(move |tx| {
                let rows = tx.athanor(&at.enter(tx)?);
                tree::find(&rows, &named)?.ok_or(NO_FILE)
            });
            let held = found.await?;
            has_read(&call, &held.drew_on);
            is_wanted(&held)?;
            match tree::bytes(&self.opus.blobs, &held).await {
                Err(why) if why.class == Class::NotFound => {}
                bytes => return Ok((held, bytes?)),
            }
        }
        Err(KEEPS_CHANGING)
    }

    /// Writes `given` as the file the call names, or behind what it has. The
    /// same write again finds its bytes there, and is answered as the first
    /// but that they were there already: nothing is stored for it, and nobody
    /// is charged or asked.
    pub(crate) async fn write(
        &self,
        call: Admitted<FileWrite>,
        given: Vec<u8>,
    ) -> Result<Came<Wrote>, Refusal> {
        let call = Arc::new(call);
        let came = self.writes(&call, given).await?;
        if let Came::Done(Wrote::Written(stands) | Wrote::Had(stands) | Wrote::Changed(stands)) =
            &came
        {
            has_read(&call, &stands.drew_on);
        }
        Ok(came)
    }

    /// The charge for it is made before anyone is asked, as nobody is asked
    /// about what there is no room for, and is given back where somebody is.
    async fn writes(
        &self,
        call: &Arc<Admitted<FileWrite>>,
        given: Vec<u8>,
    ) -> Result<Came<Wrote>, Refusal> {
        let path = FilePath::parse(&call.args().path).ok_or(PATH_INVALID)?;
        tree::fits(given.len() as u64)?;
        let asks = Writing {
            path: path.clone(),
            digest: Digest::of(&given),
            size: given.len() as u64,
            is_behind: call.args().behind.is_some(),
        };
        for _ in 0..TRIES {
            let (at, named) = (call.clone(), path.clone());
            let found = self.opus.sanctum.store().read(move |tx| {
                let rows = tx.athanor(&at.enter(tx)?);
                has_met(&at, &rows, &named)?;
                let there = tree::find(&rows, &named)?;
                let may = match there {
                    Some(_) => Ok(()),
                    None => tree::may_add(&rows, &named),
                };
                Ok::<_, Refusal>((athanor(&rows)?, there, may))
            });
            let (own, there, may) = found.await?;
            let given = (given.as_slice(), asks.digest);
            let comes_to = self.comes_to(there.as_ref(), given, call.args());
            let (whole, over) = match comes_to.await {
                // It was written again while it was read.
                Err(why) if why.class == Class::NotFound => continue,
                comes_to => match comes_to? {
                    Comes::To(whole, over) => (whole, over),
                    Comes::Already(wrote) => return Ok(Came::Done(wrote)),
                },
            };
            may?;
            let charge = tree::charge(&self.opus.blobs, own, whole.len() as u64).await?;
            let to = Digest::of(&whole);
            let (at, says) = (call.clone(), asks.clone());
            let cards = self.opus.sanctum.cards();
            let asking = cards.asks(call, move |tx| {
                let rows = tx.athanor(&at.enter(tx)?);
                has_met(&at, &rows, &says.path)?;
                says.about(&rows, over.seen(), to, None)
            });
            let asked_of = match asking.await {
                Err(why) if why == WRITE_NOT_SHOWN => {
                    let what = (given.0, over.seen(), to);
                    self.asks_showing(call, &asks, what).await?
                }
                asked_of => asked_of?,
            };
            if let Some(card) = asked_of {
                return Ok(Came::Asked(card));
            }
            let staged = tree::stage(&self.opus.blobs, charge, whole).await?;
            let (at, says) = (call.clone(), asks.clone());
            let sanctum = self.opus.sanctum.clone();
            let wrote = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
                let rows = tx.athanor(&at.enter(tx)?);
                has_met(&at, &rows, &says.path)?;
                let about = || says.about(&rows, over.seen(), to, None);
                if let Some(card) = asked((&sanctum, tx), &at, about)? {
                    return Ok(Came::Asked(card));
                }
                // A turn may have read on since it was admitted.
                let drew_on = at.read_scopes(tx)?;
                let wrote = tree::write(&rows, &says.path, over, staged, &drew_on)?;
                Ok::<_, Refusal>(Came::Done(wrote))
            });
            let came = match wrote.await {
                // Its person took back meanwhile what they had allowed.
                Err(why) if why == WRITE_NOT_SHOWN => continue,
                came => came?,
            };
            // What someone faster left there may be this very write.
            if !matches!(came, Came::Done(Wrote::Changed(_))) || call.args().behind.is_none() {
                return Ok(came);
            }
        }
        Err(KEEPS_CHANGING)
    }

    /// Asks the turn's person about a write that nobody allowed, with what it would
    /// leave before them. What is there is read for that card and for nothing else:
    /// the turn is told none of it.
    async fn asks_showing(
        &self,
        call: &Arc<Admitted<FileWrite>>,
        asks: &Writing,
        (given, seen, to): (&[u8], Option<u64>, Digest),
    ) -> Result<Option<CardId>, Refusal> {
        let was = async || {
            let finds = || {
                let (at, path) = (call.clone(), asks.path.clone());
                self.opus.sanctum.store().read(move |tx| {
                    let rows = tx.athanor(&at.enter(tx)?);
                    tree::find(&rows, &path)
                })
            };
            Was::read(&self.opus.blobs, finds).await
        };
        let mut tries = 0..TRIES;
        loop {
            let is_last = tries.next().is_none();
            let brings = match is_last {
                _ if asks.is_behind => Brings::added(given),
                true => Brings::over(given, &Was::CHANGING),
                false => Brings::over(given, &was().await?),
            };
            let (at, says) = (call.clone(), asks.clone());
            let cards = self.opus.sanctum.cards();
            let asking = cards.asks(call, move |tx| {
                let rows = tx.athanor(&at.enter(tx)?);
                has_met(&at, &rows, &says.path)?;
                says.about(&rows, seen, to, Some(&brings))
            });
            match asking.await {
                // Another is there by now, which is to be read.
                Err(why) if why == KEEPS_CHANGING && !is_last => {}
                asked_of => return asked_of,
            }
        }
    }

    /// What the file is to have once `given` is written as `args` say, where
    /// `there` is what it is now.
    async fn comes_to(
        &self,
        there: Option<&Held>,
        (given, digest): (&[u8], Digest),
        args: &FileWriteArgs,
    ) -> Result<Comes, Refusal> {
        let stands = Stands::of(there);
        let Some(after) = args.behind else {
            let same = there.is_some_and(|file| file.blob.digest == digest);
            return Ok(match met(stands.revision, same, args.seen) {
                Met::Writes => Comes::To(given.to_vec(), Over::All(args.seen)),
                Met::Repeats => Comes::Already(Wrote::Had(stands)),
                Met::Changed => Comes::Already(Wrote::Changed(stands)),
            });
        };
        let size = there.map(|file| file.size);
        let had = match behind(size, after, given.len() as u64) {
            Behind::Writes => {
                if met(stands.revision, false, args.seen) == Met::Writes {
                    let whole = tree::with(&self.opus.blobs, there, given).await?;
                    return Ok(Comes::To(whole, Over::Behind(stands.revision)));
                }
                false
            }
            Behind::There => tree::with(&self.opus.blobs, there, &[])
                .await?
                .ends_with(given),
            Behind::Changed => false,
        };
        Ok(Comes::Already(if had {
            Wrote::Had(stands)
        } else {
            Wrote::Changed(stands)
        }))
    }

    /// Moves a file, or a folder whole, to where nothing is yet, and says
    /// how many files that is.
    pub(crate) async fn r#move(&self, call: Admitted<FileMove>) -> Result<Came<u64>, Refusal> {
        let way = Way::parse(&call.args().path, &call.args().to);
        let sanctum = self.opus.sanctum.clone();
        let moved = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let way = way.ok_or(PATH_INVALID)?;
            let with = way.allowed_with().map(str::to_owned);
            // That it is there is said by the card too.
            has_read(&call, &tree::met_by(&rows, &way)?);
            let moving = Moving::of(&rows, way)?;
            let about = || {
                let whole = moving.whole(&rows)?;
                let with = with.each_ref().map(String::as_str);
                Ok(whole.map(|whole| asks::moving(&call, with, &whole)))
            };
            if let Some(card) = asked((&sanctum, tx), &call, about)? {
                return Ok(Came::Asked(card));
            }
            let read = call.read_scopes(tx)?;
            Ok(Came::Done(moving.moves(&rows, &read)?.files))
        });
        moved.await
    }

    /// Deletes a file, or a folder with everything in it, and says how many
    /// files that was. A folder of many goes a part at a time: whoever asks
    /// again deletes the rest. The person of a turn is asked about all of it
    /// before the first part goes, and what comes there afterwards stays.
    pub(crate) async fn delete(&self, call: Admitted<FileDelete>) -> Result<Came<u64>, Refusal> {
        let path = Path::parse(&call.args().path).ok_or(PATH_INVALID)?;
        if matches!(path, Path::Folder(_)) && call.args().seen.is_some() {
            return Err(NO_REVISION);
        }
        if matches!(path, Path::File(_)) && call.args().whole.is_some() {
            return Err(NO_WHOLE);
        }
        if call.args().whole.is_some() && call.execution().is_some() {
            return Err(WHOLE_IS_A_PERSONS);
        }
        let (call, mut gone, mut left) = (Arc::new(call), 0, None::<Leaving>);
        loop {
            let (at, path) = (call.clone(), path.clone());
            let sanctum = self.opus.sanctum.clone();
            // It gives back what the disk has too little of.
            let deleted = self.opus.sanctum.store().write(Lane::Control, move |tx| {
                let rows = tx.athanor(&at.enter(tx)?);
                if let Path::File(path) = &path
                    && let Some(file) = tree::find(&rows, path)?
                {
                    has_read(&at, &file.drew_on);
                }
                let about = || {
                    let whole = tree::leaves(&rows, &path, at.args().seen)?;
                    Ok(whole.map(|whole| {
                        // That it is there is said by the card too.
                        has_read(&at, &whole.drew_on);
                        asks::deleting(&at, path.allowed_with(), &whole)
                    }))
                };
                // It is held to what was seen as its first part goes, and so all of it is.
                if left.is_none()
                    && let Some(seen) = &at.args().whole
                    && let Some(whole) = tree::leaves(&rows, &path, None)?
                    && whole.digest.to_string() != *seen
                {
                    return Err(FOLDER_CHANGED);
                }
                // What goes on after a part went goes on as the same call.
                if left.is_none()
                    && let Some(card) = asked((&sanctum, tx), &at, about)?
                {
                    return Ok(Came::Asked(card));
                }
                let (gone, rest) = match (path, left) {
                    (Path::File(path), _) => (tree::delete(&rows, &path, at.args().seen)?, None),
                    (Path::Folder(_), Some(left)) => left.part(&rows)?,
                    (Path::Folder(folder), None) => Leaving::of(&rows, folder)?.part(&rows)?,
                };
                has_read(&at, &gone.drew_on);
                Ok::<_, Refusal>(Came::Done((gone.files, rest)))
            });
            let some;
            (some, left) = match deleted.await? {
                Came::Done(deleted) => deleted,
                Came::Asked(card) => return Ok(Came::Asked(card)),
            };
            gone += some;
            if left.is_none() {
                return Ok(Came::Done(gone));
            }
        }
    }
}
