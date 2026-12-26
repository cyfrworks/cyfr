// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A person's files as a run of theirs reaches them. They are the same rows
//! `file.*` reads and writes, each act in a transaction that the attempt
//! still enters.

use std::sync::Arc;

use arca::{AthanorTx, Blobs, Lane};
use prima::task::BoxFuture;
use prima::{AthanorId, Class, Reason, Refusal, ScopeSet};
use sanctum::Sanctum;

use super::tree::{self, Held, Wrote};
use super::{CORRUPT, KEEPS_CHANGING, PATH_INVALID, TRIES, athanor};
use crate::core::files::{FilePath, FolderPath, Path};
use crate::core::storage::Act;
use crate::host::storage::{By, Found, Room, Tree};
use crate::rows;

/// How many names one listing has. A run that lists a folder is told all of
/// it or that it is too much.
const LISTED: usize = 5_000;
const TOO_FULL: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("folder_too_full"),
    "This folder has too much in it to be listed.",
);

/// The files of whoever's run asks, as this home keeps them.
pub(crate) struct Kept {
    pub(crate) sanctum: Arc<Sanctum>,
    pub(crate) blobs: Blobs,
}

fn file(path: &str) -> Result<FilePath, Refusal> {
    FilePath::parse(path).ok_or(PATH_INVALID)
}

impl Kept {
    /// What `act` does to the rows of whoever's run it is, in one transaction
    /// that `by` enters.
    async fn acts<T: Send + 'static>(
        &self,
        by: &By,
        lane: Lane,
        act: impl FnOnce(&AthanorTx<'_, '_>) -> Result<T, Refusal> + Send + 'static,
    ) -> Result<T, Refusal> {
        let by = by.clone();
        let done = self.sanctum.store().write(lane, move |tx| {
            let owner = by.enter(tx)?;
            act(&tx.athanor(&owner))
        });
        done.await
    }

    /// The same of an act that tells its run something of files: the run has
    /// read what they drew on by the commit that says so, before it is told.
    async fn tells<T: Send + 'static>(
        &self,
        by: &By,
        lane: Lane,
        act: impl FnOnce(&AthanorTx<'_, '_>) -> Result<(T, ScopeSet), Refusal> + Send + 'static,
    ) -> Result<T, Refusal> {
        let run = by.run();
        self.acts(by, lane, move |files| {
            let (told, drew_on) = act(files)?;
            let run = rows::run(files, run)?.ok_or(CORRUPT)?;
            rows::reads(files, &run, &drew_on)?;
            Ok(told)
        })
        .await
    }

    async fn finds(&self, by: &By, path: &FilePath) -> Result<(AthanorId, Option<Held>), Refusal> {
        let path = path.clone();
        self.acts(by, Lane::Normal, move |rows| {
            Ok((athanor(rows)?, tree::find(rows, &path)?))
        })
        .await
    }

    /// Has the file at `path` be `bytes`, in the place of the revision that
    /// was `seen` or of whatever is there. They go where there is `room` for
    /// them, and are charged anew where it was made for another size.
    async fn puts(
        &self,
        (by, own): (&By, AthanorId),
        path: &FilePath,
        seen: Option<u64>,
        (bytes, drew_on): (Vec<u8>, ScopeSet),
        room: Room,
    ) -> Result<Wrote, Refusal> {
        let size = bytes.len() as u64;
        let charge = match room.of(size) {
            Some(charge) => charge,
            None => tree::charge(&self.blobs, own, size).await?,
        };
        let (staged, path) = (tree::stage(&self.blobs, charge, bytes).await?, path.clone());
        self.acts(by, Lane::Normal, move |rows| {
            tree::write(rows, &path, seen, staged, &drew_on)
        })
        .await
    }
}

impl Tree for Kept {
    fn stands(&self, rows: &AthanorTx<'_, '_>, path: &str) -> Result<u64, Refusal> {
        let there = tree::find(rows, &file(path)?)?;
        Ok(there.map_or(0, |file| file.revision))
    }

    fn read<'a>(
        &'a self,
        by: &'a By,
        path: &'a str,
        most: u64,
    ) -> BoxFuture<'a, Result<Found, Refusal>> {
        Box::pin(async move {
            let path = file(path)?;
            for _ in 0..TRIES {
                let at = path.clone();
                let found = self.tells(by, Lane::Normal, move |rows| {
                    let held = tree::find(rows, &at)?;
                    let drew_on = held.as_ref().map(|file| file.drew_on.clone());
                    Ok((held, drew_on.unwrap_or_default()))
                });
                let Some(held) = found.await? else {
                    return Ok(Found::Nothing);
                };
                if held.size > most {
                    return Ok(Found::TooLarge(held.size));
                }
                match tree::bytes(&self.blobs, &held).await {
                    // It was written again meanwhile.
                    Err(why) if why.class == Class::NotFound => {}
                    bytes => {
                        return Ok(Found::Contents {
                            bytes: bytes?,
                            drew_on: held.drew_on,
                        });
                    }
                }
            }
            Err(KEEPS_CHANGING)
        })
    }

    fn room<'a>(
        &'a self,
        by: &'a By,
        path: &'a str,
        act: Act,
        bytes: u64,
    ) -> BoxFuture<'a, Result<Room, Refusal>> {
        Box::pin(async move {
            let path = file(path)?;
            let looked = self.acts(by, Lane::Normal, move |rows| {
                let there = tree::find(rows, &path)?;
                if there.is_none() {
                    tree::may_add(rows, &path)?;
                }
                let there = there.map_or((0, 0), |file| (file.size, file.revision));
                Ok((athanor(rows)?, there))
            });
            let (own, (size, revision)) = looked.await?;
            let (stays, behind) = match act {
                Act::Append => (size, Some(revision)),
                _ => (0, None),
            };
            let charge = tree::charge(&self.blobs, own, stays + bytes).await?;
            Ok(Room::charged(charge, behind))
        })
    }

    fn write<'a>(
        &'a self,
        by: &'a By,
        path: &'a str,
        contents: Vec<u8>,
        drew_on: &'a ScopeSet,
        room: Room,
    ) -> BoxFuture<'a, Result<(), Refusal>> {
        Box::pin(async move {
            let path = file(path)?;
            let own = self.acts(by, Lane::Normal, |rows| Ok(athanor(rows)?));
            let what = (contents, drew_on.clone());
            let own = own.await?;
            let wrote = self.puts((by, own), &path, None, what, room);
            wrote.await.map(drop)
        })
    }

    fn append<'a>(
        &'a self,
        by: &'a By,
        path: &'a str,
        contents: Vec<u8>,
        drew_on: &'a ScopeSet,
        mut room: Room,
    ) -> BoxFuture<'a, Result<(), Refusal>> {
        Box::pin(async move {
            let path = file(path)?;
            for _ in 0..TRIES {
                let (own, there) = self.finds(by, &path).await?;
                let whole = match tree::with(&self.blobs, there.as_ref(), &contents).await {
                    Err(why) if why.class == Class::NotFound => continue,
                    whole => whole?,
                };
                let seen = there.as_ref().map_or(0, |file| file.revision);
                let mut all = there.map(|file| file.drew_on).unwrap_or_default();
                all.absorb(drew_on);
                let held = std::mem::take(&mut room);
                let wrote = self.puts((by, own), &path, Some(seen), (whole, all), held);
                if matches!(wrote.await?, Wrote::Written(_)) {
                    return Ok(());
                }
            }
            Err(KEEPS_CHANGING)
        })
    }

    fn list<'a>(
        &'a self,
        by: &'a By,
        folder: &'a str,
    ) -> BoxFuture<'a, Result<Vec<String>, Refusal>> {
        Box::pin(async move {
            let folder = FolderPath::parse(folder).ok_or(PATH_INVALID)?;
            let listed = self.tells(by, Lane::Normal, move |rows| {
                tree::list(rows, &folder, "", LISTED + 1)
            });
            let listed = listed.await?;
            if listed.len() > LISTED {
                return Err(TOO_FULL);
            }
            let names = listed.iter().map(|entry| entry.name().to_owned());
            Ok(names.collect())
        })
    }

    fn delete<'a>(
        &'a self,
        by: &'a By,
        path: &'a str,
        seen: u64,
    ) -> BoxFuture<'a, Result<bool, Refusal>> {
        Box::pin(async move {
            let path = file(path)?;
            // It gives back what the disk has too little of.
            self.tells(by, Lane::Control, move |rows| {
                let gone = tree::delete(rows, &path, Some(seen))?;
                Ok((gone.files > 0, gone.drew_on))
            })
            .await
        })
    }

    fn exists<'a>(&'a self, by: &'a By, path: &'a str) -> BoxFuture<'a, Result<bool, Refusal>> {
        Box::pin(async move {
            let path = Path::parse(path).ok_or(PATH_INVALID)?;
            self.tells(by, Lane::Normal, move |rows| {
                let there = match &path {
                    Path::File(path) => tree::find(rows, path)?.map(|file| file.drew_on),
                    Path::Folder(folder) => tree::there_by(rows, folder)?,
                };
                Ok((there.is_some(), there.unwrap_or_default()))
            })
            .await
        })
    }
}
