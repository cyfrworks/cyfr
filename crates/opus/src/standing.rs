// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Opus does about a right to act that changed: what a standing that is
//! gone had started ends, one that is given back starts things again, and of
//! one that was ended for good nothing is kept.
//!
//! It is heard of late, and the right may have changed again since. So what
//! ends is what had begun before the record, and nothing that began by a right
//! that was given back.

use arca::{Consumer, ConsumerSpec, Delivered, Reaction, Value, WriteTx};
use prima::{Refusal, ScopeId};
use sanctum::{Entered, STANDING_CHANGED, StandingChange, StandingChanged};

use crate::Opus;
use crate::programs;
use crate::runs::written_down;
use crate::tables::{CURSORS, DROP_DUE_OF, DROP_SLUGS_OF, GIVEN_UP, OpusTables};
use crate::{rows, schedules, triggers};

/// Hears of each standing that is suspended, given back or revoked, and of
/// each person's own place in the home, which all of theirs follow.
///
/// It is done though the disk is nearly full: a right that is gone stops
/// what it started. One that is given back is only put where it is looked
/// for, and is asked for again in the transaction that starts anything by
/// it, which waits for room. Until it has heard, a right that is gone does
/// nothing all the same: every claim and every host call asks Sanctum.
pub(crate) struct Changes(pub(crate) Opus);

impl Consumer for Changes {
    type Domain = OpusTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "opus.standing",
        subscribes: &[STANDING_CHANGED],
        cursors: CURSORS,
        parked: GIVEN_UP,
        undone: "What went on by a right that changed was not stopped, or not taken up again.",
    };
    const REDUCES_AUTHORITY: bool = true;

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let Self(opus) = self;
        let Some(ScopeId::Athanor(athanor)) = record.scope() else {
            return Ok(Reaction::Done);
        };
        let StandingChanged {
            standing, change, ..
        } = record.read()?;
        // Nobody's rows are entered of a person the home lets in no more.
        let entered = opus.sanctum.reactions().enter(tx, record)?;
        let grant = match &entered {
            Entered::Athanor(grant) => Some(grant),
            Entered::Seats(_) | Entered::Nothing => None,
        };
        if change == StandingChange::Reenabled {
            match (grant, standing) {
                (Some(grant), Some(id)) => {
                    let by = (record.source_revision(), record.at().0);
                    triggers::wake(opus, tx, grant, id, by)?;
                }
                (Some(grant), None) => {
                    let rows = tx.athanor(grant);
                    // Whoever would have said what their triggers did found
                    // nobody here meanwhile.
                    let more = triggers::unsaid(&rows, None, record.seq())?;
                    if written_down(&rows)? || more {
                        return Ok(Reaction::More);
                    }
                    programs::written_down(&rows)?;
                }
                (None, _) => {}
            }
            return Ok(Reaction::Done);
        }
        let home = tx.home::<OpusTables>();
        match standing {
            Some(id) if opus.sanctum.standings().acting(tx, id)?.is_none() => {
                triggers::silence(&home, id)?;
                if let Some(grant) = grant {
                    schedules::moved(&tx.athanor(grant), id)?;
                }
            }
            // It was given back since, and is found where that put it.
            Some(_) => {}
            // They are let in again. Each standing of theirs was suspended
            // with their place, and has a record of its own.
            None if grant.is_some() => {}
            None => {
                let whose = athanor.to_string();
                for list in [DROP_DUE_OF, DROP_SLUGS_OF] {
                    home.run(list, [("scope", Value::Text(&whose))])?;
                }
            }
        }
        let before = record.seq();
        let more = match (grant, standing) {
            (Some(grant), _) => {
                let rows = tx.athanor(grant);
                let more = triggers::unsaid(&rows, standing, before)?;
                triggers::stop(&rows, &rows::open_before(&rows, standing, before)?)? || more
            }
            (None, None) => triggers::stop_all(opus, tx, athanor)?,
            // Their person's own place is gone too, and that stops them all.
            (None, Some(_)) => false,
        };
        if more {
            return Ok(Reaction::More);
        }
        programs::ends_under(opus, tx, athanor, standing, before)?;
        Ok(Reaction::Done)
    }
}

/// Deletes what is kept of a schedule, a webhook or a feed whose standing
/// was ended for good: so much in one commit, however much there is, and
/// wherever the home stopped in between. Its person was answered before.
pub(crate) struct Endings(pub(crate) Opus);

impl Consumer for Endings {
    type Domain = OpusTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "opus.trigger",
        subscribes: &[STANDING_CHANGED],
        cursors: CURSORS,
        parked: GIVEN_UP,
        undone: "What is left of a schedule, a webhook or a feed that was ended is still stored.",
    };
    const REDUCES_AUTHORITY: bool = true;

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let Self(opus) = self;
        let changed: StandingChanged = record.read()?;
        let (StandingChange::Revoked, Some(id)) = (changed.change, changed.standing) else {
            return Ok(Reaction::Done);
        };
        // What is left of someone who is let in no more goes with their
        // athanor.
        let Entered::Athanor(grant) = opus.sanctum.reactions().enter(tx, record)? else {
            return Ok(Reaction::Done);
        };
        Ok(match triggers::forget(&tx.athanor(&grant), id)? {
            true => Reaction::More,
            false => Reaction::Done,
        })
    }
}
