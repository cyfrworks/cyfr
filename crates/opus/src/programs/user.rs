// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whoever uses a program of theirs: a call the Gate admitted, or the step
//! of a turn that goes on with nobody there. Each thing they do is entered
//! for anew, in the transaction before it.

use std::sync::Arc;

use prima::{Operation, PersonId, Refusal, StandingId};
use sanctum::{Admitted, Caller, TurnClaim};

use super::sessions::{Enter, entering};
use super::{BROKEN, Programs};

/// A person, by what they ask for something of a program.
#[derive(Clone)]
pub struct ProgramUser {
    pub(super) enter: Enter,
    pub(super) person: PersonId,
    pub(super) standing: Option<StandingId>,
}

impl std::fmt::Debug for ProgramUser {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}", self.person)
    }
}

impl ProgramUser {
    /// Whoever makes the call `op`, for as long as it may be made.
    pub fn of_call<O: Operation<Args: Sync>>(op: &Arc<Admitted<O>>) -> Self {
        let (person, standing) = (op.person(), op.standing());
        let op = op.clone();
        Self {
            enter: entering(move |tx| op.enter(tx)),
            person,
            standing,
        }
    }
}

impl Programs<'_> {
    /// Whoever has the step `turn`, for as long as it goes on.
    pub fn of_turn(&self, turn: &TurnClaim) -> Result<ProgramUser, Refusal> {
        let caller = Caller::Turn(*turn);
        let (Some(step), Some(person)) = (caller.execution(), caller.person()) else {
            return Err(BROKEN);
        };
        let (sanctum, standing) = (self.opus.sanctum.clone(), caller.standing());
        Ok(ProgramUser {
            enter: entering(move |tx| sanctum.enter_execution(tx, person, step, standing)),
            person,
            standing,
        })
    }
}
