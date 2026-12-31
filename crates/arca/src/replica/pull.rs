// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Makes the home's file here what the storage has of it: the copy the record
//! names, with the log after that written over it, segment by segment. Every
//! piece is held to what it is called by, and the log to the chain the record
//! has, so what comes of it is the file as it was at `at` or nothing.
//!
//! It is made beside its place, and is put there once it is whole and every
//! blob that it refers to is here too. The claim is not this node's before
//! that: what goes wrong here leaves the home to whoever has it.

use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use prima::ScopeId;
use prima::digest::Digest;

use crate::db::{Db, Site};
use crate::disk::{self, Beside};
use crate::engine::{read_back, unsigned};
use crate::guard::Names;
use crate::objects::{Object, Objects};
use crate::open::{self, Found, Terms};
use crate::points::Point;
use crate::replica::SETTLES_WITHIN;
use crate::replica::base::{MAX_PIECES, PIECE, Pieces};
use crate::replica::bucket::{
    BLOBS, Bucket, Got, Listed, blob_place, list_key, marked, piece_key, segment_key,
};
use crate::replica::claim::{Base, Record};
use crate::replica::segment::{MAX_SEGMENT, Segment, chained};
use crate::store::OpenError;

/// What a file is called that is being made of what the storage has. It stays
/// where the process ends in the middle of it, and the next goes on with it.
pub(crate) const PULLED: &str = "home.db.pulled";

/// How long after something that was not answered it is asked again.
const AGAIN: Duration = Duration::from_millis(100);
/// How many keys are asked for at once.
const AT_ONCE: usize = 8;

/// What is at `key`, which the record says is there.
fn fetch(bucket: &Bucket, key: &str, most: u64) -> Result<Vec<u8>, OpenError> {
    let until = Instant::now() + SETTLES_WITHIN;
    loop {
        match bucket.get(key, most) {
            Got::Is { bytes, .. } => return Ok(bytes),
            Got::Missing => return Err(OpenError::Unrestorable),
            Got::Unknown if Instant::now() >= until => return Err(OpenError::Unreached),
            Got::Unknown => thread::sleep(AGAIN),
        }
    }
}

/// Every key that begins with `under`, a page of which is what `page` answers
/// for those after one.
pub(crate) fn listed<E>(
    mut page: impl FnMut(Option<&str>) -> Result<(Vec<Listed>, bool), E>,
) -> Result<Vec<Listed>, E> {
    let mut all: Vec<Listed> = Vec::new();
    loop {
        let (some, more) = page(all.last().map(|last| &*last.key))?;
        all.extend(some);
        if !more {
            return Ok(all);
        }
    }
}

/// The last key that each blob was put at, by its place, of keys in their
/// order.
pub(crate) fn last_put<'k>(
    keys: impl IntoIterator<Item = &'k Listed>,
) -> HashMap<&'k str, &'k str> {
    let keys = keys.into_iter().map(|it| &*it.key);
    keys.map(|key| (marked(key).0, key)).collect()
}

/// The pieces of `base`, by its list of them.
pub(crate) fn pieces(bucket: &Bucket, base: &Base) -> Result<Pieces, OpenError> {
    let list = fetch(bucket, &list_key(&base.pieces), MAX_PIECES)?;
    let is_it = Digest::of(&list) == base.pieces;
    let pieces = Pieces::read(&list).filter(|_| is_it);
    pieces.ok_or(OpenError::Unrestorable)
}

/// Does `then` with what `get` answers of each of `all`, in their order. A few
/// are asked for at once, and no more are here than that.
fn in_turn<T: Sync, R: Send>(
    all: &[T],
    get: impl Fn(&T) -> Result<R, OpenError> + Sync,
    mut then: impl FnMut(&T, R) -> Result<(), OpenError>,
) -> Result<(), OpenError> {
    for some in all.chunks(AT_ONCE) {
        let got = thread::scope(|scope| {
            let asked: Vec<_> = some.iter().map(|one| scope.spawn(|| get(one))).collect();
            let ended = |_| Err(OpenError::Unreached);
            let got = asked
                .into_iter()
                .map(|one| one.join().unwrap_or_else(ended));
            got.collect::<Vec<_>>()
        });
        for (one, got) in some.iter().zip(got) {
            then(one, got?)?;
        }
    }
    Ok(())
}

/// Puts the home's file in `place`, as `record` has it, in the place of any
/// that is there. One that does not `fit` is put nowhere: what is there stays
/// as it is, and so do the blobs.
pub(crate) fn pull(
    place: &Path,
    terms: &Terms<'_>,
    names: &Arc<Names>,
    (bucket, record): (&Bucket, &Record),
    fits: impl FnOnce(Option<&Found>) -> Result<(), OpenError>,
) -> Result<(), OpenError> {
    let unwritable = |why| terms.unwritable(why);
    let (Some(base), Some(at)) = (record.base, record.at) else {
        // Its first copy was never whole.
        return Err(OpenError::Unrestorable);
    };
    let path = place.join(PULLED);
    let file = Beside::begin(&path).map_err(unwritable)?;
    let pieces = pieces(bucket, &base)?;
    let numbered: Vec<_> = (0..pieces.size)
        .step_by(PIECE as usize)
        .zip(pieces.each)
        .collect();
    // What an earlier try had is there still.
    let lacks = |(start, (digest, _)): &(u64, (Digest, String))| {
        let length = PIECE.min(pieces.size - start);
        !file
            .read(*start, length)
            .is_ok_and(|had| Digest::of(&had) == *digest)
    };
    let lacking: Vec<_> = numbered.into_iter().filter(lacks).collect();
    in_turn(
        &lacking,
        |(_, (digest, mark))| {
            let piece = fetch(bucket, &piece_key(digest, mark), PIECE)?;
            let is_it = Digest::of(&piece) == *digest;
            is_it.then_some(piece).ok_or(OpenError::Unrestorable)
        },
        |(start, _), piece| file.write(*start, &piece).map_err(unwritable),
    )?;

    let runs = record.runs.iter();
    let segments = runs.flat_map(|run| (run.from..=run.to).map(|seq| (run.generation.get(), seq)));
    let segments: Vec<_> = segments.collect();
    let (mut chain, mut size) = (base.chain, pieces.size);
    in_turn(
        &segments,
        |(generation, seq)| fetch(bucket, &segment_key(*generation, *seq), MAX_SEGMENT),
        |(generation, seq), bytes| {
            let segment = Segment::read(&bytes);
            let segment = segment.filter(|it| (it.generation, it.seq) == (*generation, *seq));
            let segment = segment.ok_or(OpenError::Unrestorable)?;
            chain = chained(&chain, &bytes);
            let long = u64::from(segment.page_size);
            for (number, page) in &segment.changed {
                let start = u64::from(number - 1) * long;
                file.write(start, page).map_err(unwritable)?;
            }
            size = u64::from(segment.pages) * long;
            Ok(())
        },
    )?;
    if chain != at.chain {
        return Err(OpenError::Unrestorable);
    }
    file.end(size).map_err(unwritable)?;
    drop(file);
    open::seen(&path, Site::Still(&path), names, terms, fits)?;

    blobs(place, &path, terms, bucket)?;
    // A journal that is there is of the file that was, and would be read as
    // this one's. Where the process ends between these there is no file, which
    // is had again.
    for old in ["home.db", "home.db-wal", "home.db-shm"] {
        disk::delete(&place.join(old), Point::Clear).map_err(unwritable)?;
    }
    disk::settle(place).map_err(unwritable)?;
    let put = disk::name(&path, &place.join("home.db"), Point::Pulled);
    put.map_err(unwritable)
}

/// Has every blob be here that somebody holds by the file at `path`.
fn blobs(place: &Path, path: &Path, terms: &Terms<'_>, bucket: &Bucket) -> Result<(), OpenError> {
    let db = Db::open(Site::Still(path), Arc::new(Names::of(&[])));
    let live = db.and_then(|db| live_blobs(&db));
    let live: Vec<(Object, u64)> = live.map_err(|_| OpenError::Unrestorable)?;
    let objects = Objects::open(place.join("blobs")).map_err(|why| terms.unwritable(why))?;
    let is_it = |object: &Object, bytes: &[u8]| Digest::of(bytes) == object.1;
    let lacks =
        |(object, _): &(Object, u64)| !objects.get(object).is_ok_and(|bytes| is_it(object, &bytes));
    let lacking: Vec<_> = live.into_iter().filter(lacks).collect();
    if lacking.is_empty() {
        return Ok(());
    }
    let there = listed(|after| {
        let until = Instant::now() + SETTLES_WITHIN;
        loop {
            match bucket.list(BLOBS, after) {
                Some(page) => return Ok(page),
                None if Instant::now() >= until => return Err(OpenError::Unreached),
                None => thread::sleep(AGAIN),
            }
        }
    })?;
    let there = last_put(&there);
    in_turn(
        &lacking,
        |(object, size)| {
            let key = there.get(&*blob_place(object));
            let bytes = fetch(bucket, key.ok_or(OpenError::Unrestorable)?, *size)?;
            let is_it = is_it(object, &bytes);
            is_it.then_some(bytes).ok_or(OpenError::Unrestorable)
        },
        |(object, _), bytes| {
            let put = objects.put(object, PULLED, &bytes);
            put.map_err(|why| terms.unwritable(why))
        },
    )
}

/// The objects a standalone SQLite snapshot refers to.
pub(crate) fn live_blobs(db: &Db) -> rusqlite::Result<Vec<(Object, u64)>> {
    let live = "SELECT DISTINCT scope_id, digest, size FROM blobs WHERE state = 'live'";
    db.rows(live, [], |row| {
        let scope = read_back(ScopeId::parse(&row.get::<_, String>(0)?))?;
        let digest = read_back(Digest::parse(&row.get::<_, String>(1)?))?;
        Ok(((scope, digest), unsigned(row, 2)?))
    })
}
