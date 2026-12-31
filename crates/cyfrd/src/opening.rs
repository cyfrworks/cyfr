// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Opening a home: each step ends before the next begins, and one that
//! fails ends the process having let nobody in.

use std::ffi::OsStr;
use std::fmt;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use arca::{
    DomainSpec, FileStanding, LeaseKeeper, LeaseLost, OpenError, Replica, SecurityCap, Store,
    StoreError,
};
use prima::task::BoxFuture;
use prima::teller::Opening;
use prima::{Class, HomeId, Mark, Refusal};
use sanctum::{Custody, Floor, Foundation, RestoreError, Unfollowed, Witness as _};
use tokio::time::{Instant, sleep, timeout_at};

use crate::admin::dumps;
use crate::description::Description;
use crate::listen::Listeners;
use crate::scope::Scope;
use crate::serve::STALLED;
use crate::wiring::{self, Home, Prepared};
use witness::Keeper;

pub(crate) mod witness;

/// Every part that keeps rows, each after those whose rows it refers to.
pub(crate) const DOMAINS: &[DomainSpec] = &[
    sanctum::DOMAIN,
    compendium::DOMAIN,
    opus::DOMAIN,
    canvas::DOMAIN,
    aqua::DOMAIN,
    aqua_memory::DOMAIN,
    emissary::DOMAIN,
];

/// Why the process ends, for whoever starts it again.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Stop {
    /// Something broke. Starting again may help.
    Faulted(String),
    /// Something was not there yet, or another opening holds the home.
    /// Starting again will help.
    Unavailable(String),
    /// Another machine holds the home, or may. Starting again here would have
    /// two of it open.
    ClaimLost(String),
    /// Somebody has to change something first.
    Refused(String),
}

impl fmt::Display for Stop {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Faulted(why)
            | Self::Unavailable(why)
            | Self::ClaimLost(why)
            | Self::Refused(why) => f.write_str(why),
        }
    }
}

impl Stop {
    /// What the process exits with (`contracts/vectors/host_control.json`).
    /// A home that closed cleanly exits with 0.
    pub(crate) fn code(&self) -> u8 {
        match self {
            Self::Faulted(_) => 70,
            Self::Unavailable(_) => 75,
            Self::ClaimLost(_) => 76,
            Self::Refused(_) => 78,
        }
    }
}

/// What `cyfr restore` sets, from before the first part of a snapshot lands
/// until the restore is declared. It is the one variable of the environment
/// that is read, and all it does is refuse.
pub(crate) const RESTORE_BAR: &str = "CYFR_RESTORE_INCOMPLETE";

/// Fails while `bar`, the bar's value, says anything: the home's files may be
/// a snapshot's by then, with nothing to suspend the authority they carry.
pub(crate) fn unbarred(bar: Option<&OsStr>) -> Result<(), Stop> {
    match bar {
        Some(bar) if !bar.is_empty() => Err(Stop::Refused(format!(
            "a restore of this home was begun and is not declared ({RESTORE_BAR} is set): run \
             `cyfr restore` again"
        ))),
        _ => Ok(()),
    }
}

impl From<OpenError> for Stop {
    fn from(why: OpenError) -> Self {
        Self::Refused(match why {
            OpenError::Held => {
                return Self::Unavailable("another process holds this home".to_owned());
            }
            OpenError::Late => {
                return Self::Unavailable(format!(
                    "opening this home took longer than {} s, for which it is held: the machine \
                     slept, or this process or its disk was too slow",
                    STALLED.as_secs()
                ));
            }
            OpenError::Failed(why) => return Self::Faulted(why.to_string()),
            OpenError::Elsewhere => return LeaseLost::Claimed.into(),
            OpenError::ClaimTooLarge => {
                "the home's replication claim needs a successful copy before it can open. Check \
                 object storage, local blobs, and disk space."
                    .to_owned()
            }
            OpenError::Unreached => {
                let why = "object storage does not say whether this home is this node's";
                return Self::Unavailable(why.to_owned());
            }
            OpenError::Unclaimed => {
                "the description: replica is missing: this home is kept in object storage as \
                 well, and opens by its claim there alone"
                    .to_owned()
            }
            OpenError::Behind => {
                "the home's file has less than object storage was told of it: it was put back \
                 without saying so"
                    .to_owned()
            }
            OpenError::Unrestorable => {
                "object storage has no claim of this home, or no whole copy, and this node has \
                 no file of it"
                    .to_owned()
            }
            OpenError::RestoreDeclared => {
                "a restore of this home is declared, and takes away what is made before the home \
                 has opened once"
                    .to_owned()
            }
            OpenError::AnotherHome => {
                "the description: folder is another home's than home_id".to_owned()
            }
            OpenError::RolledBack { row, floor } => {
                const WAS: &str = "it was put back, or made anew, without saying so";
                match row {
                    Some(row) if row.generation >= floor.generation => format!(
                        "the home's file is of before somebody's rights were taken away: it has {} \
                         such changes, and {} are known of: {WAS}",
                        row.authority_rev, floor.authority_rev
                    ),
                    _ => format!(
                        "the home's file is of opening {}, and {} was already served: {WAS}",
                        row.map_or(0, |row| row.generation.get()),
                        floor.generation.get()
                    ),
                }
            }
            OpenError::Absent => "there is no home in the folder".to_owned(),
            OpenError::Exposed => {
                "the description: folder is another user's, or is not shut to every other"
                    .to_owned()
            }
            OpenError::Denied => {
                "the machine does not let this user write the home's files".to_owned()
            }
            OpenError::UnknownMigration { domain, name } => {
                format!("this release does not know {domain}'s migration {name}")
            }
            OpenError::ChangedMigration { domain, name } => {
                format!("the home had another {domain} migration {name} than this release has")
            }
            OpenError::Full { needs_bytes } => format!(
                "the disk has no room to open this home: {needs_bytes} bytes have to be free"
            ),
            OpenError::Refused { statement, why } => {
                format!("{statement} is not what a home may have: {why}")
            }
        })
    }
}

impl From<LeaseLost> for Stop {
    fn from(why: LeaseLost) -> Self {
        match why {
            LeaseLost::Taken => {
                Self::Faulted("the home's file is another opening's by now".to_owned())
            }
            LeaseLost::StoodStill { held } => Self::Faulted(format!(
                "this process did nothing for {} s, and a home is given up after {}: it was \
                 paused, the machine slept, or too much else ran on it",
                held.as_secs(),
                STALLED.as_secs()
            )),
            LeaseLost::Unrenewed { held, why } => Self::Faulted(format!(
                "the home's file was not written for {} s, and a home is given up after {}: {}",
                held.as_secs(),
                STALLED.as_secs(),
                why.map_or_else(
                    || "the disk, or a change before this one, came to no end".to_owned(),
                    |why| why.to_string()
                )
            )),
            LeaseLost::GaveUp => Self::Faulted(
                "a change to the home's file panicked, and once more soon after".to_owned(),
            ),
            LeaseLost::Unreleased { why } => Self::Faulted(format!(
                "this home was closed, and its file could not be told so: {why}"
            )),
            LeaseLost::Claimed => {
                Self::ClaimLost("this home is another node's, or may be open there".to_owned())
            }
            LeaseLost::Unshipped => Self::Unavailable(
                "object storage did not have what this home committed in time".to_owned(),
            ),
        }
    }
}

impl From<RestoreError> for Stop {
    fn from(why: RestoreError) -> Self {
        match why {
            RestoreError::Full { needs_bytes } => Self::Refused(format!(
                "the restore needs {needs_bytes} bytes the disk does not have"
            )),
            RestoreError::Failed(why) => {
                Self::Refused(format!("the restore did not commit: {why}"))
            }
        }
    }
}

impl From<Unfollowed> for Stop {
    fn from(why: Unfollowed) -> Self {
        match why {
            Unfollowed::Changed(_) => Self::Refused(why.to_string()),
            Unfollowed::GaveUp { .. } | Unfollowed::Failed(_) => Self::Faulted(why.to_string()),
        }
    }
}

const SILENT: &str = "the teller does not answer";

/// What a teller that does not answer as one is.
fn teller(why: Refusal) -> Stop {
    match why.class {
        Class::Unavailable | Class::Timeout => Stop::Unavailable(SILENT.to_owned()),
        _ => Stop::Refused(format!("the teller refused this home: {why}")),
    }
}

const UNWITNESSED: &str = "the home's rollback witness does not answer";

/// What a witness that does not answer as the home's own is.
fn unwitnessed(why: Refusal) -> Stop {
    match why.class {
        Class::Unavailable | Class::Timeout => Stop::Unavailable(UNWITNESSED.to_owned()),
        _ => Stop::Refused(format!("the rollback witness refused this home: {why}")),
    }
}

/// How long one opening waits for the teller and the witness, however often it
/// asks: until each is there, and until it says something.
const ANSWERED_WITHIN: Duration = Duration::from_secs(10);
/// How long after a question that nobody took the next is.
const ASK_AGAIN: Duration = Duration::from_millis(50);

/// When an opening waits for nobody any more: one time for all it asks,
/// whatever it does in between.
struct Patience(Instant);

impl Patience {
    fn begins() -> Self {
        Self(Instant::now() + ANSWERED_WITHIN)
    }

    /// What the witness answers to `asks`, again and again while it is not
    /// there.
    async fn witnessed<'w, T>(
        &self,
        asks: impl Fn() -> BoxFuture<'w, Result<T, Refusal>>,
    ) -> Result<T, Stop> {
        let answered = timeout_at(self.0, async {
            loop {
                match asks().await {
                    Err(why) if why.class == Class::Unavailable => sleep(ASK_AGAIN).await,
                    answered => return answered.map_err(unwitnessed),
                }
            }
        });
        let answered = answered.await;
        answered.unwrap_or_else(|_| Err(Stop::Unavailable(UNWITNESSED.to_owned())))
    }

    /// Greets the teller of `home`, again and again while it is not there.
    async fn greets(
        &self,
        custody: &Custody,
        home: HomeId,
        opening: Option<Opening>,
    ) -> Result<Floor, Stop> {
        let answered = timeout_at(self.0, async {
            loop {
                match custody.hello(home, opening).await {
                    Err(why) if why.class == Class::Unavailable => sleep(ASK_AGAIN).await,
                    answered => return answered.map_err(teller),
                }
            }
        });
        let answered = answered.await;
        answered.unwrap_or_else(|_| Err(Stop::Unavailable(SILENT.to_owned())))
    }
}

/// Where whoever keeps what is known of a home outside its file listens.
#[derive(Clone)]
pub(crate) struct Outside {
    pub(crate) teller: PathBuf,
    /// None for a home nobody hosts, whose teller is its witness.
    pub(crate) witness: Option<PathBuf>,
}

/// How far `home` has come by its teller and by its witness, the greater of
/// each number, which they say to whoever opens the home, whatever for.
pub(crate) async fn floor(home: HomeId, at: &Outside) -> Result<Option<Mark>, Stop> {
    let witness = Keeper::new(home, at.witness.as_deref(), &at.teller);
    let patience = Patience::begins();
    known(home, &Custody::new(&at.teller), &witness, &patience).await
}

async fn known(
    home: HomeId,
    custody: &Custody,
    witness: &Keeper,
    patience: &Patience,
) -> Result<Option<Mark>, Stop> {
    let served = patience.greets(custody, home, None).await?.floor;
    let witnessed = patience.witnessed(|| witness.has()).await?;
    Ok(match (served, witnessed) {
        (Some(served), Some(witnessed)) => Some(served.furthest(witnessed)),
        (served, witnessed) => served.or(witnessed),
    })
}

/// The home's file, held by this process, and the one that opens its
/// credentials.
pub(crate) struct Opened {
    pub(crate) store: Store,
    cap: SecurityCap,
    standing: FileStanding,
    custody: Custody,
    witness: Keeper,
    patience: Patience,
}

/// Asks the teller and the witness how far the home has come, and opens the
/// file that has come as far. One that is older than what was served, or of
/// before something was taken away, is refused with nothing written. The home
/// is this process's for as long as somebody renews what is answered beside
/// it.
///
/// One that is kept in object storage as well is claimed there first, by
/// `replica`, and is another node's where that fails.
pub(crate) async fn store(
    home: HomeId,
    folder: PathBuf,
    at: Outside,
    replica: Option<Replica>,
) -> Result<(Opened, LeaseKeeper), Stop> {
    let (custody, patience) = (Custody::new(&at.teller), Patience::begins());
    let witness = Keeper::new(home, at.witness.as_deref(), &at.teller);
    let floor = known(home, &custody, &witness, &patience).await?;
    let opening = Store::open(&folder, home, floor, DOMAINS, replica.as_ref()).await?;
    let opened = Opened {
        store: opening.store,
        cap: opening.cap,
        standing: opening.standing,
        custody,
        witness,
        patience,
    };
    Ok((opened, opening.lease))
}

/// Opens the home whose file is `opened`: nobody can reach it until this
/// answers, and then through its listeners. What it needs of the disk was
/// read before (`Prepared`).
pub(crate) async fn home(
    opened: Opened,
    description: Description,
    prepared: Prepared,
    root: Scope,
) -> Result<Home, Stop> {
    let Opened {
        store,
        custody,
        witness,
        patience,
        ..
    } = opened;
    let unread = |why: StoreError| Stop::Faulted(format!("how far the home is: {why}"));
    let mark = store.mark().await.map_err(unread)?;
    let opening = Opening {
        activation: store.activation(),
        generation: mark.generation,
        authority_rev: mark.authority_rev,
    };
    // From here on the teller serves no opening before this one.
    let greeting = patience.greets(&custody, store.home(), Some(opening));
    greeting.await?;
    witness.greeted(opening);

    let base = Foundation::new(store.clone(), opened.cap);
    if let FileStanding::RestoreDeclared(id) = opened.standing {
        base.restore(id).await?;
    }
    // The witness has this opening, all that the last one had not told of and
    // what a restore took away, before anybody is let in.
    let mark = store.mark().await.map_err(unread)?;
    let tells = patience.witnessed(|| witness.keeps(mark));
    tells.await?;
    let home = wiring::home(base, custody, Arc::new(witness), prepared, &root);
    let settled = home.settle().await;
    let left = |why| format!("what the last opening left cannot be settled: {why}");
    settled.map_err(|why| Stop::Faulted(left(why)))?;
    home.follow().await?;
    home.start(dumps(&description));
    // The last there is: nothing outside reaches the home before all of it is
    // at work. What began ends with `root` where one of these is not had.
    home.lets_in(Listeners::bind(&description).await?);
    Ok(home)
}

#[cfg(test)]
#[path = "../tests/unit/opening.rs"]
pub(crate) mod tests;
