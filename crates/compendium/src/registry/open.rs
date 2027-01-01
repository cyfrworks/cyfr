// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How much one person has asked of registries at once. A registry that is
//! slow keeps what asks it, and up to a part of an entry in memory, so what
//! one person may have open is counted for that person.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use prima::{Class, PersonId, Reason, Refusal};

use crate::lock;

/// The pulls, publications and searches of one person that may be open at once, as the
/// builds of one athanor are.
const MAX_OPEN: usize = 4;

const TOO_MANY: Refusal = Refusal::new(
    Class::RateLimited,
    Reason::new("pulls_open"),
    "CYFR is still waiting for several registries. Try again in a moment.",
);

/// What of these the person of a pull can do something about.
#[cfg(test)]
pub(super) const MET: &[Refusal] = &[TOO_MANY];

/// Those that are open, for each person who has any.
#[derive(Clone, Default)]
pub(crate) struct Pulls(Arc<Mutex<BTreeMap<PersonId, usize>>>);

/// One of them, until it is let go of.
#[must_use]
pub(crate) struct Open {
    of: Pulls,
    person: PersonId,
}

impl Pulls {
    /// Begins one of `person`'s, or refuses one too many.
    pub(crate) fn open(&self, person: PersonId) -> Result<Open, Refusal> {
        let mut held = lock(&self.0);
        let open = held.entry(person).or_default();
        if *open >= MAX_OPEN {
            return Err(TOO_MANY);
        }
        *open += 1;
        Ok(Open {
            of: self.clone(),
            person,
        })
    }
}

impl Drop for Open {
    fn drop(&mut self) {
        let mut held = lock(&self.of.0);
        if let Some(open) = held.get_mut(&self.person) {
            *open -= 1;
            if *open == 0 {
                held.remove(&self.person);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn each_person_has_so_many_open_and_no_other_is_counted_with_them() {
        let pulls = Pulls::default();
        let [one, other] = [1, 2].map(|n| PersonId::mint(1, [n; 10]));
        let mut open: Vec<_> = (0..MAX_OPEN).map(|_| pulls.open(one).unwrap()).collect();
        assert_eq!(pulls.open(one).err(), Some(TOO_MANY));
        drop(pulls.open(other).unwrap());
        // Whatever comes of one, there is room for the next.
        open.pop();
        open.push(pulls.open(one).unwrap());
        assert_eq!(pulls.open(one).err(), Some(TOO_MANY));
        drop(open);
        assert!(lock(&pulls.0).is_empty());
    }
}
