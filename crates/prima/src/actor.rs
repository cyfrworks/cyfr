// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who a record says acted. It is a fact about the past and never a right.

use serde::{Deserialize, Serialize};

use crate::id::{PersonId, RunId, StandingId, TurnId};

/// Who acted, and the one person who answers for it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case", deny_unknown_fields)]
pub enum Actor {
    Person(PersonId),
    Standing {
        id: StandingId,
        person: PersonId,
    },
    Run {
        id: RunId,
        principal: PersonId,
    },
    Turn {
        id: TurnId,
        person: PersonId,
    },
    /// The home itself: a purge, a restore, an expiry.
    Home,
}

impl Actor {
    /// The person who answers for the act: none for the home's own.
    pub fn person(&self) -> Option<PersonId> {
        match self {
            Self::Person(person)
            | Self::Standing { person, .. }
            | Self::Run {
                principal: person, ..
            }
            | Self::Turn { person, .. } => Some(*person),
            Self::Home => None,
        }
    }
}
