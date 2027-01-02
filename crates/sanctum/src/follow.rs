// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Having every athanor follow the release its home opens with. Each live one
//! is owed the record of it at every opening, and nothing says that it was:
//! one that was passed over, given up on or put back from a backup is owed it
//! again by the next. Nobody is let in before whoever brings something of the
//! release has passed them all.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use arca::{Delivery, Lane, OutboxRecord, StoreError, WriteTx};
use prima::{AthanorId, EntryRef, Reason, Refusal, Revision, ScopeId, Seq};
use tokio::time::sleep;

use crate::Core;
use crate::events::ATHANOR_FOLLOW;
use crate::people::AT_ONCE;
use crate::rows::AthanorRow;
use crate::tables::Rows;

/// How long after its first failure at a record a consumer is handed it
/// again, and how much longer after each one more.
const TRY_AGAIN: Duration = Duration::from_millis(100);

/// The records one opening owes, each by its place in the outbox. A record of
/// an earlier opening is none of these, whatever became of it.
#[derive(Debug, Default)]
pub struct Following {
    owed: BTreeMap<Seq, AthanorId>,
    /// Those whose record the disk had no room for.
    unowed: BTreeSet<AthanorId>,
    /// Who passes them now, and what came of it so far.
    by: Mutex<Option<(&'static str, Arc<Bringing>)>>,
}

/// What a consumer that brings a release came to, by the athanor.
#[derive(Debug, Default)]
pub struct Bringing(Mutex<Came>);

#[derive(Debug, Default)]
struct Came {
    brought: BTreeSet<AthanorId>,
    /// Those whose person has no room for it.
    full: BTreeSet<AthanorId>,
    /// Those the disk had no room for.
    unstored: BTreeSet<AthanorId>,
    /// Why it failed last at each record it has not passed.
    failed: BTreeMap<Seq, Refusal>,
}

/// In how many athanors a release is followed, and in how many it waits for
/// the next opening.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct Followed {
    pub brought: usize,
    /// Whose person has no room left.
    pub full: usize,
    /// Which the disk has no room for.
    pub unstored: usize,
}

/// Why a home does not open with the release it was given.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Unfollowed {
    /// The release ships this version with other bytes than the home had of
    /// it before.
    Changed(EntryRef),
    /// `consumer` could not bring the release to `athanor`, however often it
    /// tried, and failed last at that by `why`, where it was the reaction that
    /// did.
    GaveUp {
        consumer: &'static str,
        athanor: AthanorId,
        why: Option<Refusal>,
    },
    Failed(Refusal),
}

impl fmt::Display for Unfollowed {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Changed(version) => write!(
                f,
                "this release ships {version} with other bytes than this CYFR has of it: what \
                 changed needs a version of its own"
            ),
            Self::GaveUp {
                consumer,
                athanor,
                why,
            } => {
                write!(f, "{consumer} couldn't bring this release to {athanor}")?;
                match why {
                    Some(why) => write!(f, ": {}: {why}", why.reason.as_str()),
                    None => Ok(()),
                }
            }
            Self::Failed(why) => write!(f, "this release can't be followed: {why}"),
        }
    }
}

impl From<Refusal> for Unfollowed {
    fn from(why: Refusal) -> Self {
        Self::Failed(why)
    }
}

impl From<StoreError> for Unfollowed {
    fn from(why: StoreError) -> Self {
        Self::Failed(why.into())
    }
}

impl Followed {
    /// Whether it waits for the next opening anywhere.
    pub const fn is_short(&self) -> bool {
        self.full + self.unstored > 0
    }
}

impl fmt::Display for Followed {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let Self {
            brought,
            full,
            unstored,
        } = self;
        let all = brought + full + unstored;
        write!(
            f,
            "in {brought} of {all} athanors; {full} have no room left, and the disk has none for \
             {unstored}"
        )
    }
}

/// Whether `why` is that whoever is to pay has no room left.
fn is_full(why: &Refusal) -> bool {
    why.reason == Reason::new("storage_quota_reached")
}

impl Bringing {
    fn came(&self) -> MutexGuard<'_, Came> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Whether `why` is that there is no room for what was to be stored: its
    /// person has none, or the disk.
    pub fn is_no_room(why: &Refusal) -> bool {
        is_full(why) || why.reason == Refusal::from(StoreError::Depleted).reason
    }

    /// Whether `athanor` is passed over for now, since what was to be stored
    /// for it was refused by `why`: there is no room. What a release ships is
    /// charged to whoever it is for, and a home is shut to nobody because one
    /// of them is full, nor because the disk is: a home that is shut lets in
    /// nobody who could make some. It has what it had, and the next opening
    /// owes it again.
    pub fn passes(self: &Arc<Self>, tx: &WriteTx<'_>, athanor: AthanorId, why: &Refusal) -> bool {
        if !Self::is_no_room(why) {
            return false;
        }
        let (this, is_full) = (self.clone(), is_full(why));
        tx.after_commit(move || {
            let mut came = this.came();
            let of = if is_full {
                &mut came.full
            } else {
                &mut came.unstored
            };
            of.insert(athanor);
        });
        true
    }

    /// `athanor` has the release once `tx` commits.
    pub fn brings(self: &Arc<Self>, tx: &WriteTx<'_>, athanor: AthanorId) {
        let this = self.clone();
        tx.after_commit(move || {
            let came = &mut *this.came();
            came.brought.insert(athanor);
            came.full.remove(&athanor);
            came.unstored.remove(&athanor);
        });
    }

    /// It failed at `record` by `why`, and tries again.
    pub fn fails(&self, record: Seq, why: &Refusal) {
        self.came().failed.insert(record, why.clone());
    }
}

/// Owes every live athanor the record, a page of the home's people in one
/// commit. It is done once in an opening: a record is told from another
/// opening's by the generation. A home whose disk is full owes none that it
/// has no room for, and knows who they are: it opens for whoever frees some,
/// and its next opening owes them.
pub(crate) async fn owes(core: &Arc<Core>) -> Result<Following, Unfollowed> {
    let mut owed = Following::default();
    let mut after = String::new();
    loop {
        let (held, from) = (core.clone(), after.clone());
        let page = core.store.write(Lane::Normal, move |tx| {
            let (live, last) = live_after(&held.rows(tx), &from)?;
            let mut owed = Vec::new();
            for id in live {
                let record = OutboxRecord {
                    kind: ATHANOR_FOLLOW,
                    source_id: id.to_string(),
                    source_revision: Revision(held.store.generation().get()),
                    payload: serde_json::Value::Null,
                };
                let outbox = tx.security(&held.cap);
                owed.push((outbox.emit(Some(ScopeId::Athanor(id)), record)?, id));
            }
            Ok::<_, StoreError>((owed, last))
        });
        match page.await {
            Ok((page, last)) => {
                owed.owed.extend(page);
                match last {
                    Some(last) => after = last,
                    None => return Ok(owed),
                }
            }
            Err(StoreError::Depleted) => {
                owed.unowed = everybody_after(core, after).await?;
                return Ok(owed);
            }
            Err(why) => return Err(why.into()),
        }
    }
}

/// The live athanors of the people after `from`, a page of them, and whom the
/// next page is after, where there may be one.
fn live_after(
    rows: &Rows<'_, '_>,
    from: &str,
) -> Result<(Vec<AthanorId>, Option<String>), StoreError> {
    let known = rows.people_after(from, AT_ONCE)?;
    let mut live = Vec::new();
    for person in &known {
        let athanor = rows.athanor_of(person.id)?.filter(AthanorRow::live);
        live.extend(athanor.map(|athanor| athanor.id));
    }
    let last = known.into_iter().next_back();
    Ok((live, last.map(|person| person.account)))
}

/// Every live athanor of the people after `from`.
async fn everybody_after(
    core: &Arc<Core>,
    from: String,
) -> Result<BTreeSet<AthanorId>, StoreError> {
    let held = core.clone();
    let everybody = core.store.read(move |tx| {
        let (rows, mut after) = (held.rows(tx), Some(from));
        let mut everybody = BTreeSet::new();
        while let Some(from) = after {
            let (live, last) = live_after(&rows, &from)?;
            everybody.extend(live);
            after = last;
        }
        Ok(everybody)
    });
    everybody.await
}

impl Following {
    /// Has `consumer`, which `next` hands record after record, pass all of
    /// these, and answers what `came` of them. After a failure the next is
    /// handed out a while later. One of these that it gave up on ends the
    /// opening, and one of another opening's, or of another kind, does not. On
    /// a full disk what is left is owed until there is room.
    pub async fn passed_by<F: Future<Output = Result<Delivery, StoreError>>>(
        &self,
        consumer: &'static str,
        came: &Arc<Bringing>,
        mut next: impl FnMut() -> F,
    ) -> Result<Followed, Unfollowed> {
        *self.by() = Some((consumer, came.clone()));
        let last = self.owed.last_key_value().map(|(last, _)| *last);
        // How far it is: what it passed, whatever came of it.
        let mut at = Seq(0);
        while let Some(last) = last.filter(|last| at < *last) {
            at = match next().await {
                Ok(Delivery::Passed(seq)) => {
                    came.came().failed.remove(&seq);
                    seq
                }
                Ok(Delivery::Parked(seq)) => {
                    let why = came.came().failed.remove(&seq);
                    if let Some(&athanor) = self.owed.get(&seq) {
                        return Err(Unfollowed::GaveUp {
                            consumer,
                            athanor,
                            why,
                        });
                    }
                    seq
                }
                Ok(Delivery::More(_)) => continue,
                Ok(Delivery::Failed(_, times)) => {
                    sleep(TRY_AGAIN * times).await;
                    continue;
                }
                Ok(Delivery::Idle) => last,
                Err(StoreError::Depleted) => {
                    let left = self.owed.iter().filter(|(seq, _)| at < **seq);
                    came.came()
                        .unstored
                        .extend(left.map(|(_, athanor)| *athanor));
                    last
                }
                // Whoever waits for others brings nothing of a release.
                Ok(Delivery::Waits(..)) => return Err(StoreError::Internal.into()),
                Err(why) => return Err(why.into()),
            };
        }
        Ok(self.followed(came))
    }

    fn by(&self) -> MutexGuard<'_, Option<(&'static str, Arc<Bringing>)>> {
        self.by.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Of the athanors these are owed to, and of those the disk had no room to
    /// owe one: such a one has it all the same where an earlier opening owed
    /// it. One that nobody may enter any more is counted nowhere.
    fn followed(&self, came: &Bringing) -> Followed {
        let came = came.came();
        let mut followed = Followed::default();
        for athanor in self.owed.values().chain(&self.unowed) {
            if came.brought.contains(athanor) {
                followed.brought += 1;
            } else if came.full.contains(athanor) {
                followed.full += 1;
            } else if came.unstored.contains(athanor) || self.unowed.contains(athanor) {
                followed.unstored += 1;
            }
        }
        followed
    }

    /// How far whoever passes these is, for whoever waits for it to end.
    pub fn progress(&self) -> String {
        let by = self.by().clone();
        let (consumer, brought) = by.map_or(("nobody", 0), |(consumer, came)| {
            (consumer, self.followed(&came).brought)
        });
        let all = self.owed.len() + self.unowed.len();
        format!("{consumer} brought this release to {brought} of {all} athanors so far")
    }
}
