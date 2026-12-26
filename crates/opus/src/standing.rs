// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Opus does about a right to act that changed: what a standing that is
//! gone had started ends, and one that is given back starts things again.

use arca::{Consumer, ConsumerSpec, Delivered, Reaction, Value, WriteTx};
use prima::{AthanorId, Refusal, ScopeId, StandingId};
use sanctum::{Entered, STANDING_CHANGED, StandingChange, StandingChanged};

use crate::Opus;
use crate::runs::{Ending, RunEnd, settle_anywhere, written_down};
use crate::tables::{CURSORS, DROP_DUE_OF, DROP_SLUGS_OF, GIVEN_UP, OPEN_OF, OpusTables};
use crate::triggers::{self, NamedRun};

/// Hears of each standing that is suspended, given back or revoked, and of
/// each person's own place in the home, which all of theirs follow.
///
/// It gives back too, so it goes in no lane of what only takes away. Until
/// it has heard, a right that is gone does nothing all the same: every claim
/// and every host call asks Sanctum in its own transaction.
pub(crate) struct Changes(pub(crate) Opus);

impl Consumer for Changes {
    type Domain = OpusTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "opus.standing",
        subscribes: &[STANDING_CHANGED],
        cursors: CURSORS,
        parked: GIVEN_UP,
    };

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
        let rows = match &entered {
            Entered::Athanor(grant) => Some(tx.athanor(grant)),
            Entered::Seats(_) | Entered::Nothing => None,
        };
        if change == StandingChange::Reenabled {
            if let Some(rows) = rows {
                match standing {
                    Some(id) => triggers::wake(&rows, id)?,
                    None => written_down(&rows)?,
                }
            }
            return Ok(Reaction::Done);
        }
        let home = tx.home::<OpusTables>();
        match standing {
            Some(id) => triggers::silence(&home, id)?,
            None => {
                let whose = athanor.to_string();
                for list in [DROP_DUE_OF, DROP_SLUGS_OF] {
                    home.run(list, [("scope", Value::Text(&whose))])?;
                }
            }
        }
        match (&rows, standing) {
            (Some(rows), _) => triggers::stop(rows, standing)?,
            (None, None) => {
                let whose = athanor.to_string();
                let open = home.many::<NamedRun>(OPEN_OF, [("athanor_id", Value::Text(&whose))])?;
                for NamedRun(run) in open {
                    settle_anywhere(&opus.sanctum, tx, run, &RunEnd::Stopped, Ending::HERE)?;
                }
            }
            // Their person's own place is gone too, and that stops them all.
            (None, Some(_)) => {}
        }
        ends_sessions(tx, athanor, standing)?;
        if let (Some(rows), Some(id), StandingChange::Revoked) = (&rows, standing, change) {
            triggers::forget(rows, id)?;
        }
        Ok(Reaction::Done)
    }
}

/// Ends the program sessions of `athanor` that stand on `standing`, or every
/// one where its person's own place in the home is gone.
pub(crate) fn ends_sessions(
    tx: &WriteTx<'_>,
    athanor: AthanorId,
    standing: Option<StandingId>,
) -> Result<(), Refusal> {
    // No program session is run in this release, so none is open.
    let _ = (tx, athanor, standing);
    Ok(())
}
