// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Having every athanor follow the release its home opens with. Each live one
//! is owed the record of it at every opening, and nothing says that it was:
//! one that was passed over, given up on or put back from a backup is owed it
//! again by the next. Nobody is let in before whoever brings something of the
//! release has passed them all.

use std::collections::BTreeMap;
use std::fmt;
use std::sync::Arc;
use std::time::Duration;

use arca::{Delivery, Lane, OutboxRecord, StoreError};
use prima::{AthanorId, EntryRef, Reason, Refusal, Revision, ScopeId, Seq};
use tokio::time::sleep;

use crate::Core;
use crate::events::ATHANOR_FOLLOW;
use crate::rows::AthanorRow;

/// How long after its first failure at a record a consumer is handed it
/// again, and how much longer after each one more.
const TRY_AGAIN: Duration = Duration::from_millis(100);

/// The records one opening owes, each by its place in the outbox. A record of
/// an earlier opening is none of these, whatever became of it.
#[derive(Debug, Default)]
pub struct Following(BTreeMap<Seq, AthanorId>);

/// Why a home does not open with the release it was given.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Unfollowed {
    /// The release ships this version with other bytes than the home had of
    /// it before.
    Changed(EntryRef),
    /// `consumer` could not bring the release to `athanor`, however often it
    /// tried.
    GaveUp {
        consumer: &'static str,
        athanor: AthanorId,
    },
    Failed(Refusal),
}

impl fmt::Display for Unfollowed {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Changed(version) => write!(
                f,
                "this release ships {version} with other bytes than the home has of it: what \
                 changed is a version of its own"
            ),
            Self::GaveUp { consumer, athanor } => {
                write!(f, "{consumer} could not bring this release to {athanor}")
            }
            Self::Failed(why) => write!(f, "this release cannot be followed: {why}"),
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

/// Whether `why` is that a person has no room left. What a release ships is
/// charged to whoever it is for, and a home is shut to nobody because one of
/// them is full: theirs waits for the next opening.
pub fn has_no_room(why: &Refusal) -> bool {
    why.reason == Reason::new("storage_quota_reached")
}

/// Whether `why` is that the disk has no room left above what is kept free.
/// Nobody it is for could make any, and a home that is shut lets in nobody who
/// could: it opens as it is, and what it lacks waits for the next opening too.
pub fn disk_has_no_room(why: &Refusal) -> bool {
    why.reason == Refusal::from(StoreError::Depleted).reason
}

/// Owes every live athanor the record, a page of the home's people in one
/// commit. It is done once in an opening: a record is told from another
/// opening's by the generation. A home whose disk is full owes none that it
/// has no room for: it opens for whoever frees some, and its next opening owes
/// them.
pub(crate) async fn owes(core: &Arc<Core>) -> Result<Following, Unfollowed> {
    let mut owed = Following::default();
    let mut after = String::new();
    loop {
        let (held, from) = (core.clone(), after.clone());
        let page = core.store.write(Lane::Normal, move |tx| {
            let rows = held.rows_mut(tx);
            let known = rows.people_after(&from)?;
            let mut owed = Vec::new();
            for person in &known {
                let athanor = rows.athanor_of(person.id)?.filter(AthanorRow::live);
                let Some(AthanorRow { id, .. }) = athanor else {
                    continue;
                };
                let record = OutboxRecord {
                    kind: ATHANOR_FOLLOW,
                    source_id: id.to_string(),
                    source_revision: Revision(held.store.generation().get()),
                    payload: serde_json::Value::Null,
                };
                let outbox = tx.security(&held.cap);
                owed.push((outbox.emit(Some(ScopeId::Athanor(id)), record)?, id));
            }
            let last = known.into_iter().next_back();
            Ok::<_, StoreError>((owed, last.map(|person| person.account)))
        });
        match page.await {
            Ok((page, last)) => {
                owed.0.extend(page);
                match last {
                    Some(last) => after = last,
                    None => return Ok(owed),
                }
            }
            Err(StoreError::Depleted) => return Ok(owed),
            Err(why) => return Err(why.into()),
        }
    }
}

impl Following {
    /// Whether `consumer`, whose next record came to `delivered`, has more of
    /// these to pass. It answers once the next may be handed out: after a
    /// failure, a while later. One of these that it gave up on ends the
    /// opening, and one of another opening's, or of another kind, does not. On
    /// a full disk what is left is owed until there is room.
    pub async fn goes_on(
        &self,
        consumer: &'static str,
        delivered: Result<Delivery, StoreError>,
    ) -> Result<bool, Unfollowed> {
        let passed = match delivered {
            Ok(Delivery::Passed(seq)) => seq,
            Ok(Delivery::Parked(seq)) => match self.0.get(&seq) {
                Some(&athanor) => return Err(Unfollowed::GaveUp { consumer, athanor }),
                None => seq,
            },
            Ok(Delivery::More(_)) => return Ok(true),
            Ok(Delivery::Failed(_, times)) => {
                sleep(TRY_AGAIN * times).await;
                return Ok(true);
            }
            Ok(Delivery::Idle) | Err(StoreError::Depleted) => return Ok(false),
            // Whoever waits for others brings nothing of a release.
            Ok(Delivery::Waits(..)) => return Err(StoreError::Internal.into()),
            Err(why) => return Err(why.into()),
        };
        let last = self.0.last_key_value();
        Ok(last.is_some_and(|(last, _)| passed < *last))
    }
}
