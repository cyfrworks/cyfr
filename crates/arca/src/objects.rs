// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Where a home keeps bytes: one file for each scope and digest, which is
//! never written again. Which of them are needed is for the rows to say
//! (`holding`).

#[cfg(feature = "testkit")]
use std::collections::BTreeMap;
use std::io::{self, ErrorKind, Read as _, Seek as _, SeekFrom};
use std::path::{Path, PathBuf};
#[cfg(feature = "testkit")]
use std::sync::{Mutex, MutexGuard, PoisonError};

use prima::ScopeId;
use prima::digest::Digest;

use crate::disk::{self, Content};
use crate::points::Point;

/// Bytes of one scope, by what they hash to.
pub(crate) type Object = (ScopeId, Digest);

pub(crate) enum Objects {
    /// `<scope>/<digest>` in the home's `blobs`, and `staging` beside the
    /// scopes for what is still written.
    Folder(PathBuf),
    /// Of a home that has no folder.
    #[cfg(feature = "testkit")]
    Memory(Mutex<BTreeMap<(String, String), Vec<u8>>>),
}

const STAGING: &str = "staging";

#[cfg(feature = "testkit")]
type Kept = BTreeMap<(String, String), Vec<u8>>;

#[cfg(feature = "testkit")]
fn lock(held: &Mutex<Kept>) -> MutexGuard<'_, Kept> {
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

#[cfg(feature = "testkit")]
fn key((scope, digest): &Object) -> (String, String) {
    (scope.to_string(), digest.hex())
}

fn place(blobs: &Path, (scope, digest): &Object) -> PathBuf {
    blobs.join(scope.to_string()).join(digest.hex())
}

impl Objects {
    /// Makes ready the folder of a home that is this opening's. What others
    /// were writing when they ended is cleared away.
    pub(crate) fn open(blobs: PathBuf) -> io::Result<Self> {
        let staging = blobs.join(STAGING);
        disk::folder(&blobs)?;
        disk::folder(&staging)?;
        disk::clear(&staging, "")?;
        Ok(Self::Folder(blobs))
    }

    /// Keeps `bytes` as `object`. Those that are there already are not
    /// written again, once they are found to be the same: a disk may have
    /// changed them. `staging` is a name no other has.
    pub(crate) fn put(&self, object: &Object, staging: &str, bytes: &[u8]) -> io::Result<()> {
        match self {
            Self::Folder(blobs) => {
                let place = place(blobs, object);
                let scope = place.parent().unwrap_or(blobs);
                let same = std::fs::read(&place).is_ok_and(|found| found == bytes);
                if same {
                    // Whoever wrote it may not have come to this yet.
                    return disk::settle(scope);
                }
                disk::folder(scope)?;
                disk::settle(blobs)?;
                disk::put(
                    &Content::Bytes(bytes),
                    (&blobs.join(STAGING).join(staging), Point::ObjectWritten),
                    (&place, Point::ObjectMade),
                )
            }
            #[cfg(feature = "testkit")]
            Self::Memory(kept) => {
                lock(kept).insert(key(object), bytes.to_owned());
                Ok(())
            }
        }
    }

    pub(crate) fn get(&self, object: &Object) -> io::Result<Vec<u8>> {
        match self {
            Self::Folder(blobs) => std::fs::read(place(blobs, object)),
            #[cfg(feature = "testkit")]
            Self::Memory(kept) => {
                let found = lock(kept).get(&key(object)).cloned();
                found.ok_or_else(|| ErrorKind::NotFound.into())
            }
        }
    }

    /// The `length` bytes of `object` that begin at `from`, and none of the
    /// rest. Fewer than that are no piece of it: `UnexpectedEof`.
    pub(crate) fn part(&self, object: &Object, from: u64, length: usize) -> io::Result<Vec<u8>> {
        match self {
            Self::Folder(blobs) => {
                let mut file = std::fs::File::open(place(blobs, object))?;
                file.seek(SeekFrom::Start(from))?;
                let mut bytes = vec![0; length];
                file.read_exact(&mut bytes)?;
                Ok(bytes)
            }
            #[cfg(feature = "testkit")]
            Self::Memory(kept) => {
                let kept = lock(kept);
                let whole = kept.get(&key(object)).ok_or(ErrorKind::NotFound)?;
                let from = usize::try_from(from).unwrap_or(usize::MAX);
                let part = whole.get(from..).and_then(|rest| rest.get(..length));
                Ok(part.ok_or(ErrorKind::UnexpectedEof)?.to_vec())
            }
        }
    }

    pub(crate) fn delete(&self, object: &Object) -> io::Result<()> {
        match self {
            Self::Folder(blobs) => disk::delete(&place(blobs, object), Point::ObjectGone),
            #[cfg(feature = "testkit")]
            Self::Memory(kept) => {
                lock(kept).remove(&key(object));
                Ok(())
            }
        }
    }

    /// Whether all there is in the home's `blobs` is for its user alone: every
    /// folder, and every blob. What was being written is cleared away.
    pub(crate) fn kept(blobs: &Path) -> io::Result<bool> {
        if !disk::is_there(blobs)? {
            return Ok(true);
        }
        if !disk::is_private(blobs)? {
            return Ok(false);
        }
        for name in names(blobs)? {
            let folder = blobs.join(&name);
            // Whatever else is there is not the home's: a disk has places of
            // its own.
            let kept = if name == STAGING {
                disk::is_private(&folder)?
            } else if ScopeId::parse(&name).is_ok() {
                disk::is_private(&folder)? && disk::are_private(&folder, names(&folder)?)?
            } else {
                true
            };
            if !kept {
                return Ok(false);
            }
        }
        Ok(true)
    }

    /// Every scope there is a place for.
    pub(crate) fn scopes(&self) -> io::Result<Vec<ScopeId>> {
        let mut names = match self {
            Self::Folder(blobs) => names(blobs)?,
            #[cfg(feature = "testkit")]
            Self::Memory(kept) => lock(kept).keys().map(|(scope, _)| scope.clone()).collect(),
        };
        names.dedup();
        // `staging` is none, and nothing else is there.
        Ok(names
            .iter()
            .filter_map(|name| ScopeId::parse(name).ok())
            .collect())
    }

    /// Every object of `scope` that is there.
    pub(crate) fn of(&self, scope: ScopeId) -> io::Result<Vec<Object>> {
        let names = match self {
            Self::Folder(blobs) => names(&blobs.join(scope.to_string()))?,
            #[cfg(feature = "testkit")]
            Self::Memory(kept) => {
                let (kept, scope) = (lock(kept), scope.to_string());
                let own = kept.keys().filter(|(of, _)| *of == scope);
                own.map(|(_, name)| name.clone()).collect()
            }
        };
        let digests = names
            .iter()
            .filter_map(|name| Digest::parse(&format!("sha256:{name}")).ok());
        Ok(digests.map(|digest| (scope, digest)).collect())
    }

    /// Takes away the place of a scope that holds nothing. One that holds
    /// something stays.
    pub(crate) fn close(&self, scope: ScopeId) {
        match self {
            Self::Folder(blobs) => {
                let _ = disk::delete_empty(&blobs.join(scope.to_string()));
            }
            #[cfg(feature = "testkit")]
            Self::Memory(_) => {}
        }
    }
}

/// What is in `folder`. One that is not there holds nothing.
fn names(folder: &Path) -> io::Result<Vec<String>> {
    let found = match std::fs::read_dir(folder) {
        Err(why) if why.kind() == ErrorKind::NotFound => return Ok(Vec::new()),
        found => found?,
    };
    found
        .map(|file| Ok(file?.file_name().to_string_lossy().into_owned()))
        .collect()
}
