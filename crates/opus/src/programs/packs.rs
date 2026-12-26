// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The packs of a session's person, which its process sees and cannot
//! change. The service keeps a copy of each set under its name, and is
//! handed one only where it has none.

use std::time::Duration;

use arca::BlobRef;
use prima::digest::Digest;
use prima::{Class, Reason, Refusal};
use sanctum::Execution;
use tokio::time::Instant;

use super::held::{Asked, Live, lock};
use crate::Opus;
use crate::core::packs::{self, END, File};
use crate::locus::backends::answer::{PacksHeld, PacksTaken};
use crate::locus::backends::client::{Backends, Undone};
use crate::locus::backends::{Code, MAX_PACK_PART_BYTES};

/// How often a person's other start is looked at that hands over the same
/// packs now, and for how long.
const BUSY_EVERY: Duration = Duration::from_millis(500);
const BUSY_WITHIN: Duration = Duration::from_secs(60);
/// How often packs that changed while they were read are read again.
const MOVES: usize = 3;

const UNREADY: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("packs_not_ready"),
    "Your packs could not be made ready for the program. Try again.",
);
const NO_SET: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("packs_too_large"),
    "Your packs are more than a program can be given. Switch some off.",
);

/// Why packs are not ready.
enum Unready {
    /// What the service said, or did not.
    Undone(Undone),
    /// One of them is there no more: they changed since they were read.
    Moved,
    Refused(Refusal),
}

impl From<Undone> for Unready {
    fn from(undone: Undone) -> Self {
        Self::Undone(undone)
    }
}

impl Opus {
    /// Has the service hold the packs of the session's person for the process
    /// that is about to be asked for, and answers their name. None for a
    /// program that loads none.
    pub(super) async fn holds_packs(
        &self,
        live: &Live,
        asked: &Asked,
    ) -> Result<Result<Option<Digest>, Undone>, Refusal> {
        if !live.loads_packs {
            return Ok(Ok(None));
        }
        let until = Instant::now() + BUSY_WITHIN;
        let mut moves = 0;
        loop {
            let set = self.packs_of(live).await?;
            match self.hands_over(asked, &set).await {
                Ok(held) => return Ok(Ok(Some(held))),
                Err(Unready::Refused(why)) => return Err(why),
                Err(Unready::Moved) if moves < MOVES => moves += 1,
                Err(Unready::Moved) => return Err(UNREADY),
                Err(Unready::Undone(Undone::Refused(refused)))
                    if refused.code == Code::PacksBusy =>
                {
                    // Once the other is done the service has them, or has
                    // none and takes them.
                    if Instant::now() + BUSY_EVERY > until {
                        return Err(UNREADY);
                    }
                    tokio::time::sleep(BUSY_EVERY).await;
                }
                Err(Unready::Undone(undone)) => return Ok(Err(undone)),
            }
        }
    }

    /// Whether the session's process has its person's packs as they are now.
    /// Where nobody can say, it does not.
    pub(super) async fn has_the_same_packs(&self, live: &Live) -> bool {
        if !live.loads_packs {
            return true;
        }
        let Ok(set) = self.packs_of(live).await else {
            return false;
        };
        let files: Vec<_> = set.into_iter().map(|(file, _)| file).collect();
        *lock(&live.packs) == Some(packs::name(&files))
    }

    /// The packs of the session's person as their rows say now, read with
    /// the right the session goes on by.
    async fn packs_of(&self, live: &Live) -> Result<Vec<(File, BlobRef)>, Refusal> {
        let (sanctum, packs) = (self.sanctum.clone(), self.packs.clone());
        let (person, run, attempt) = (live.person, live.id, live.generation());
        let read = self.sanctum.store().read(move |tx| {
            let claim = Execution::Run { run, attempt };
            let grant = sanctum.enter_execution(tx, person, claim, None)?;
            packs.packs(tx, &grant)
        });
        let mut set: Vec<_> = read
            .await?
            .into_iter()
            .map(|mount| {
                let file = File {
                    path: mount.path,
                    size: mount.blob.size,
                    digest: mount.blob.digest,
                };
                (file, mount.blob)
            })
            .collect();
        set.sort_by(|(one, _), (other, _)| one.path.cmp(&other.path));
        let files: Vec<_> = set.iter().map(|(file, _)| file.clone()).collect();
        packs::is_set(&files).then_some(set).ok_or(NO_SET)
    }

    async fn hands_over(&self, asked: &Asked, set: &[(File, BlobRef)]) -> Result<Digest, Unready> {
        let files: Vec<_> = set.iter().map(|(file, _)| file.clone()).collect();
        let name = packs::name(&files);
        let backends = self.locus.backends().map_err(Unready::Refused)?;
        let (of, process) = (&asked.owner.of, asked.process.clone());
        if let PacksHeld::Held(held) = backends.packs_hold(of, process, name).await? {
            return Ok(held);
        }
        // Whether a file is run is said before the first of them is handed
        // over, so each is looked at once before.
        let mut listed = Vec::with_capacity(set.len());
        for (file, blob) in set {
            let is_run = packs::is_run(&self.pack_file(blob).await?);
            listed.push((file.clone(), is_run));
        }
        let begins = packs::begins(&listed);
        let begins = begins.map_err(|_| Unready::Refused(super::BROKEN))?;
        let mut parts = Parts {
            backends,
            asked,
            name,
            seq: 0,
            left: begins,
        };
        for ((file, is_run), (_, blob)) in listed.iter().zip(set) {
            parts
                .left
                .extend(packs::head(&file.path, file.size, *is_run));
            parts.left.extend(self.pack_file(blob).await?);
            parts.left.extend(packs::padding(file.size));
            parts.passes().await?;
        }
        parts.left.extend(END);
        parts.ends().await
    }

    /// One file of a pack. One that is stored no more is a pack's that was
    /// changed.
    async fn pack_file(&self, blob: &BlobRef) -> Result<Vec<u8>, Unready> {
        self.blobs.read(blob).await.map_err(|why| match why.class {
            Class::NotFound => Unready::Moved,
            _ => Unready::Refused(why),
        })
    }
}

/// An archive on its way, a part at a time, each once the one before was
/// taken.
struct Parts<'a> {
    backends: &'a Backends,
    asked: &'a Asked,
    name: Digest,
    seq: u64,
    /// What was not handed over yet.
    left: Vec<u8>,
}

impl Parts<'_> {
    async fn put(&mut self, part: Vec<u8>, last: bool) -> Result<PacksTaken, Undone> {
        let (of, process) = (&self.asked.owner.of, self.asked.process.clone());
        let taken = self
            .backends
            .packs_put(of, process, self.name, self.seq, last, part);
        self.seq += 1;
        taken.await
    }

    /// Hands over every part that is whole, and keeps the rest.
    async fn passes(&mut self) -> Result<(), Undone> {
        while self.left.len() > MAX_PACK_PART_BYTES {
            let rest = self.left.split_off(MAX_PACK_PART_BYTES);
            let part = std::mem::replace(&mut self.left, rest);
            self.put(part, false).await?;
        }
        Ok(())
    }

    /// Hands over what is left, and answers what the service holds them as.
    async fn ends(mut self) -> Result<Digest, Unready> {
        self.passes().await?;
        let last = std::mem::take(&mut self.left);
        match self.put(last, true).await? {
            PacksTaken::Held(held) => Ok(held),
            PacksTaken::Taken => Err(Unready::Refused(super::BROKEN)),
        }
    }
}

#[cfg(test)]
mod tests {
    use prima::testkit::{integer, vectors};

    use super::*;

    /// A start that gave up handing them over lets them go within its bound
    /// at the keeper, and another looks again after that.
    #[test]
    fn another_start_s_packs_are_waited_for_as_the_keeper_lets_go_of_them() {
        let waits = vectors("keeper_protocol").section("pack_waits");
        let ms = |name: &str| integer(&waits[name]);
        assert_eq!(ms("busy_every_ms"), BUSY_EVERY.as_millis() as u64);
        assert_eq!(ms("busy_wait_ms"), BUSY_WITHIN.as_millis() as u64);
        assert!(ms("put_idle_ms") < ms("busy_wait_ms"));
        assert_eq!(waits.as_object().unwrap().len(), 3);
    }
}
