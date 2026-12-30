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
use crate::host::storage::{By, Came, Found, NotBrought, Puts, Room, Tree};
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
                Ok((athanor(rows)?, there.map_or(0, |file| file.size)))
            });
            let (own, size) = looked.await?;
            let stays = if act == Act::Append { size } else { 0 };
            let charge = tree::charge(&self.blobs, own, stays + bytes).await?;
            Ok(Room::charged(charge))
        })
    }

    fn brings<'a>(
        &'a self,
        by: &'a By,
        path: &'a str,
        act: Act,
        contents: Vec<u8>,
        room: Room,
    ) -> BoxFuture<'a, Result<Puts, NotBrought>> {
        Box::pin(async move {
            let path = file(path)?;
            let brought = contents.len();
            let (own, there) = self.finds(by, &path).await?;
            let (whole, seen, had) = if act == Act::Append {
                let whole = match tree::with(&self.blobs, there.as_ref(), &contents).await {
                    // It was written again meanwhile.
                    Err(why) if why.class == Class::NotFound => {
                        return Err(KEEPS_CHANGING.into());
                    }
                    Err(why) => {
                        let came = Came::Underway;
                        return Err(NotBrought { why, came });
                    }
                    Ok(whole) => whole,
                };
                let there = there.map(|file| (file.revision, file.drew_on));
                let (seen, had) = there.unwrap_or_default();
                (whole, Some(seen), had)
            } else {
                (contents, None, ScopeSet::new())
            };
            by.keeps(&whole, brought).await?;
            let size = whole.len() as u64;
            let charge = match room.of(size) {
                Some(charge) => charge,
                None => tree::charge(&self.blobs, own, size).await?,
            };
            let staged = tree::stage(&self.blobs, charge, whole).await?;
            let puts = move |rows: &AthanorTx<'_, '_>, drew_on: &ScopeSet| {
                let mut all = had;
                all.absorb(drew_on);
                match tree::write(rows, &path, seen, staged, &all)? {
                    Wrote::Written(_) => Ok(()),
                    Wrote::Changed(_) => Err(KEEPS_CHANGING),
                }
            };
            Ok(Box::new(puts) as Puts)
        })
    }

    fn delete(&self, rows: &AthanorTx<'_, '_>, path: &str) -> Result<(bool, ScopeSet), Refusal> {
        let gone = tree::delete(rows, &file(path)?, None)?;
        Ok((gone.files > 0, gone.drew_on))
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
