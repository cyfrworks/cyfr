// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The scrolls a session's person uses, which its process sees and cannot
//! change. The service calls each a pack, keeps a copy of each set under its
//! name, and is handed one only where it has none.

use std::time::Duration;

use compendium::ActiveScroll;
use compendium::ports::Scrolls;
use prima::digest::Digest;
use prima::{Class, Reason, Refusal, ScopeSet};
use sanctum::Execution;
use tokio::time::Instant;

use super::held::{Asked, Live, lock};
use crate::Opus;
use crate::core::packs::{self, END, File};
use crate::locus::backends::answer::{PacksHeld, PacksTaken};
use crate::locus::backends::client::{Backends, Undone};
use crate::locus::backends::{Code, MAX_PACK_PART_BYTES};

/// How often a person's other start is looked at that hands over the same
/// scrolls now, and for how long.
const BUSY_EVERY: Duration = Duration::from_millis(500);
const BUSY_WITHIN: Duration = Duration::from_secs(60);
/// How often scrolls that changed while they were read are read again.
const MOVES: usize = 3;

const UNREADY: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("packs_not_ready"),
    "Your scrolls could not be made ready for the program. Try again.",
);
const NO_SET: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("packs_too_large"),
    "Your scrolls are more than a program can be given. Switch some off.",
);

/// The scrolls a process was given.
#[derive(Clone)]
pub(super) struct Given {
    /// Of their set.
    pub(super) name: Digest,
    /// What they were written from. Its program says it on, so whoever hears
    /// the program has read it.
    pub(super) drew_on: ScopeSet,
}

/// Why they are not ready.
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

/// Every file of `scrolls`, each below its scroll's folder.
fn listed(scrolls: &[ActiveScroll]) -> Vec<File> {
    let below = |scroll: &ActiveScroll| {
        let file = |it: &compendium::ScrollFile| File {
            path: format!("{}/{}", scroll.mount, it.path),
            size: it.size,
            digest: it.digest,
            executable: it.executable,
        };
        scroll.files.iter().map(file).collect::<Vec<_>>()
    };
    scrolls.iter().flat_map(below).collect()
}

impl Opus {
    /// Has the service hold the scrolls of the session's person for the process
    /// that is about to be asked for, and answers which it is given. None for
    /// a program that loads none.
    pub(super) async fn holds_packs(
        &self,
        live: &Live,
        asked: &Asked,
    ) -> Result<Result<Option<Given>, Undone>, Refusal> {
        if !live.loads_packs {
            return Ok(Ok(None));
        }
        let until = Instant::now() + BUSY_WITHIN;
        let mut moves = 0;
        loop {
            let scrolls = self.scrolls_of(live).await?;
            match self.hands_over(asked, &scrolls).await {
                Ok(name) => {
                    let mut drew_on = ScopeSet::new();
                    scrolls.iter().for_each(|it| drew_on.absorb(&it.drew_on));
                    return Ok(Ok(Some(Given { name, drew_on })));
                }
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

    /// Whether the session's process has its person's scrolls as they are now.
    /// Where nobody can say, it does not.
    pub(super) async fn has_the_same_packs(&self, live: &Live) -> bool {
        if !live.loads_packs {
            return true;
        }
        let Ok(scrolls) = self.scrolls_of(live).await else {
            return false;
        };
        let given = lock(&live.packs).as_ref().map(|given| given.name);
        given == Some(packs::name(&listed(&scrolls)))
    }

    /// The scrolls the session's person uses as their rows say now, read with
    /// the right the session goes on by.
    async fn scrolls_of(&self, live: &Live) -> Result<Vec<ActiveScroll>, Refusal> {
        let sanctum = self.sanctum.clone();
        let (person, run, attempt) = (live.person, live.id, live.generation());
        let read = self.sanctum.store().read(move |tx| {
            let claim = Execution::Run { run, attempt };
            let grant = sanctum.enter_execution(tx, person, claim, None)?;
            Scrolls.active(tx, &grant)
        });
        let scrolls = read.await?;
        packs::is_set(&listed(&scrolls))
            .then_some(scrolls)
            .ok_or(NO_SET)
    }

    async fn hands_over(&self, asked: &Asked, scrolls: &[ActiveScroll]) -> Result<Digest, Unready> {
        let locus = self.loci.programs_now(asked.owner.of.athanor);
        let locus = locus.map_err(Unready::Refused)?;
        let files = listed(scrolls);
        let name = packs::name(&files);
        let backends = locus.backends().map_err(Unready::Refused)?;
        let (of, process) = (&asked.owner.of, asked.process.clone());
        if let PacksHeld::Held(held) = backends.packs_hold(of, process, name).await? {
            return Ok(held);
        }
        let begins = packs::begins(&files);
        let begins = begins.map_err(|_| Unready::Refused(super::BROKEN))?;
        let mut parts = Parts {
            backends,
            asked,
            name,
            seq: 0,
            left: begins,
        };
        let mut files = files.iter();
        for scroll in scrolls {
            // Its files are in the order its row lists them in.
            let held = scroll.unpack(&self.archive(scroll).await?);
            let held = held.map_err(Unready::Refused)?;
            for (bytes, file) in held.values().zip(files.by_ref()) {
                parts
                    .left
                    .extend(packs::head(&file.path, file.size, file.executable));
                parts.left.extend(bytes);
                parts.left.extend(packs::padding(file.size));
                parts.passes().await?;
            }
        }
        parts.left.extend(END);
        parts.ends().await
    }

    /// The files of `scroll` as one. One that is stored no more was removed.
    async fn archive(&self, scroll: &ActiveScroll) -> Result<Vec<u8>, Unready> {
        let archive = self.compendium.entries().artifact(&scroll.archive).await;
        archive.map_err(|why| match why.class {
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
    fn another_start_s_scrolls_are_waited_for_as_the_keeper_lets_go_of_them() {
        let waits = vectors("keeper_protocol").section("pack_waits");
        let ms = |name: &str| integer(&waits[name]);
        assert_eq!(ms("busy_every_ms"), BUSY_EVERY.as_millis() as u64);
        assert_eq!(ms("busy_wait_ms"), BUSY_WITHIN.as_millis() as u64);
        assert!(ms("put_idle_ms") < ms("busy_wait_ms"));
        assert_eq!(waits.as_object().unwrap().len(), 3);
    }
}
