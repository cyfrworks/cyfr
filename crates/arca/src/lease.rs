// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who may write the home's file: one opening at a time, for a while at a
//! time. What is decided here is decided on the row alone, and SQLite's one
//! write lock makes each decision and what follows it a single step.

use prima::{Activation, Generation};

/// How long an opening holds the home without renewing.
pub(crate) const LEASE_MS: u64 = 15_000;
/// How long before that its holder takes it for lost. It writes nothing
/// more by then, however near another is to taking the home.
pub(crate) const MARGIN_MS: u64 = 1_000;

/// The one row of `leases`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Lease {
    /// The opening that holds the home, or none once it let go.
    pub(crate) holder: Option<Activation>,
    pub(crate) generation: Generation,
    /// Rises with every write of this row.
    pub(crate) fence: u64,
    /// Which start of the machine `expires_boot_ms` counts from.
    pub(crate) boot_id: String,
    pub(crate) expires_boot_ms: u64,
    pub(crate) expires_wall_ms: u64,
}

/// The machine, as whoever asks finds it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Here {
    pub(crate) boot_id: String,
    /// Since the machine started, time it slept included.
    pub(crate) boot_ms: u64,
    pub(crate) wall_ms: u64,
    /// Whether the asker holds the lock on the home's folder.
    pub(crate) locked: bool,
}

/// One opening of the home, as it is known by the row.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Claim {
    pub(crate) activation: Activation,
    pub(crate) generation: Generation,
}

/// Why an opening does not get the home.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Denied {
    Held,
    RolledBack {
        row: Generation,
        floor: Generation,
    },
    /// There is no generation after the last.
    Spent,
}

/// The generation an opening of a home with `row` gets. A file with no row
/// was never served, so where a floor is known the one that was is gone.
pub(crate) fn admit(
    row: Option<&Lease>,
    floor: Option<Generation>,
    restored: bool,
    here: &Here,
) -> Result<Generation, Denied> {
    let last = row.map(|row| row.generation);
    if let Some(floor) = floor
        && last.is_none_or(|row| row < floor)
        && !restored
    {
        let row = last.unwrap_or(Generation::FIRST);
        return Err(Denied::RolledBack { row, floor });
    }
    let free = match row {
        // Whoever makes the file holds the lock while they do.
        None => here.locked,
        Some(row) => row.free(here),
    };
    if !free {
        return Err(Denied::Held);
    }
    match last.max(floor) {
        None => Ok(Generation::FIRST),
        Some(last) => {
            // SQLite keeps no greater number than an `i64`.
            let next = last.next().filter(|next| i64::try_from(next.get()).is_ok());
            next.ok_or(Denied::Spent)
        }
    }
}

impl Lease {
    /// The row that gives the home to `claim`, after `row`. There is none
    /// where a clock shows a time after which a lease has no end.
    pub(crate) fn taken(row: Option<&Self>, claim: Claim, here: &Here) -> Option<Self> {
        Some(Self {
            holder: Some(claim.activation),
            generation: claim.generation,
            fence: row.map_or(0, |row| row.fence).checked_add(1)?,
            boot_id: here.boot_id.clone(),
            expires_boot_ms: here.boot_ms.checked_add(LEASE_MS)?,
            expires_wall_ms: here.wall_ms.checked_add(LEASE_MS)?,
        })
    }

    /// Whether another may take it. The lock is let go of when its process
    /// ends, so one who has it knows that a holder of this same start of
    /// the machine is no more. Anyone else waits for the time to run out.
    fn free(&self, here: &Here) -> bool {
        let same_boot = self.boot_id == here.boot_id;
        self.holder.is_none()
            || (same_boot && here.locked)
            || if same_boot {
                here.boot_ms >= self.expires_boot_ms
            } else {
                here.wall_ms >= self.expires_wall_ms
            }
    }

    /// Whether the home is `claim`'s, and still is at `boot_ms`: to write
    /// it, to read it and to hold it for longer, all alike.
    pub(crate) fn held_by(&self, claim: Claim, boot_ms: u64) -> bool {
        let last = self.holder == Some(claim.activation) && self.generation == claim.generation;
        last && boot_ms < self.until()
    }

    /// When its holder takes it for lost.
    pub(crate) fn until(&self) -> u64 {
        self.expires_boot_ms.saturating_sub(MARGIN_MS)
    }

    /// The same row, held from `here` on, or none as for `taken`.
    pub(crate) fn renewed(&self, here: &Here) -> Option<Self> {
        Some(Self {
            fence: self.fence.checked_add(1)?,
            expires_boot_ms: here.boot_ms.checked_add(LEASE_MS)?,
            expires_wall_ms: here.wall_ms.checked_add(LEASE_MS)?,
            ..self.clone()
        })
    }

    /// The same row, held by nobody.
    pub(crate) fn released(&self) -> Option<Self> {
        Some(Self {
            holder: None,
            fence: self.fence.checked_add(1)?,
            ..self.clone()
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const BOOT: &str = "boot-a";

    fn here(boot_ms: u64, locked: bool) -> Here {
        Here {
            boot_id: BOOT.to_owned(),
            boot_ms,
            wall_ms: 1_000_000 + boot_ms,
            locked,
        }
    }

    fn generation(value: u64) -> Generation {
        Generation::new(value).unwrap()
    }

    fn claim(number: u8, of: u64) -> Claim {
        Claim {
            activation: Activation::mint(1, [number; 10]),
            generation: generation(of),
        }
    }

    fn held(of: u64) -> Lease {
        Lease::taken(None, claim(1, of), &here(0, true)).unwrap()
    }

    #[test]
    fn every_opening_gets_a_generation_past_every_one_served() {
        let ask = |row: Option<&Lease>, floor: Option<u64>, restored| {
            admit(row, floor.map(generation), restored, &here(0, true))
        };
        assert_eq!(ask(None, None, false), Ok(Generation::FIRST));
        assert_eq!(ask(Some(&held(4)), None, false), Ok(generation(5)));
        assert_eq!(ask(Some(&held(4)), Some(4), false), Ok(generation(5)));
        // One that let go is no different.
        assert_eq!(
            ask(held(4).released().as_ref(), Some(4), false),
            Ok(generation(5))
        );
        let back = |row, floor| {
            let (row, floor) = (generation(row), generation(floor));
            Err(Denied::RolledBack { row, floor })
        };
        assert_eq!(ask(Some(&held(4)), Some(5), false), back(4, 5));
        assert_eq!(ask(Some(&held(4)), Some(9), true), Ok(generation(10)));
        // The file that was served is not there at all.
        assert_eq!(ask(None, Some(1), false), back(1, 1));
        assert_eq!(ask(None, Some(3), true), Ok(generation(4)));
        let last = i64::MAX.unsigned_abs();
        assert_eq!(
            ask(Some(&held(last - 1)), None, false),
            Ok(generation(last))
        );
        for spent in [last, last + 1, u64::MAX] {
            assert_eq!(ask(Some(&held(spent)), None, false), Err(Denied::Spent));
            assert_eq!(ask(None, Some(spent), true), Err(Denied::Spent));
        }
    }

    #[test]
    fn a_holder_keeps_the_home_until_it_is_dead_lets_go_or_runs_out() {
        let row = held(1);
        let ask = |here: Here| admit(Some(&row), None, false, &here).is_ok();
        // Alive, as far as one without the lock can tell.
        assert!(!ask(here(LEASE_MS - 1, false)));
        assert!(ask(here(LEASE_MS, false)));
        // Its process is gone.
        assert!(ask(here(1, true)));
        // After the machine started again nobody's lock says who had it:
        // the wall clock does.
        let rebooted = |wall_ms| Here {
            boot_id: "boot-b".to_owned(),
            boot_ms: 5,
            wall_ms,
            locked: true,
        };
        assert!(!ask(rebooted(row.expires_wall_ms - 1)));
        assert!(ask(rebooted(row.expires_wall_ms)));
        assert_eq!(
            admit(row.released().as_ref(), None, false, &here(1, false)),
            Ok(generation(2))
        );
        // A file nobody has a row in is being made by whoever has the lock.
        assert_eq!(admit(None, None, false, &here(0, false)), Err(Denied::Held));
    }

    #[test]
    fn a_holder_takes_the_home_for_lost_before_another_can_have_it() {
        let (row, mine) = (held(1), claim(1, 1));
        let until = LEASE_MS - MARGIN_MS;
        assert_eq!(row.until(), until);
        assert!(row.held_by(mine, until - 1));
        assert!(!row.held_by(mine, until));
        assert!(!row.held_by(claim(2, 1), 0) && !row.held_by(claim(1, 2), 0));
        let ask = |boot_ms| admit(Some(&row), None, false, &here(boot_ms, false));
        assert_eq!(ask(LEASE_MS - 1), Err(Denied::Held));
        assert_eq!(ask(LEASE_MS), Ok(generation(2)));
    }

    #[test]
    fn a_lease_that_would_have_no_end_is_none() {
        let last = u64::MAX - LEASE_MS;
        let at = |boot_ms, wall_ms| Here {
            boot_ms,
            wall_ms,
            ..here(0, true)
        };
        let ends = |here: &Here| {
            let taken = Lease::taken(None, claim(1, 1), here);
            let renewed = held(1).renewed(here);
            assert_eq!(taken.is_some(), renewed.is_some());
            taken.map(|row| (row.expires_boot_ms, row.expires_wall_ms))
        };
        assert_eq!(ends(&at(last, last)), Some((u64::MAX, u64::MAX)));
        for late in [last + 1, u64::MAX] {
            assert_eq!(ends(&at(0, late)), None);
            assert_eq!(ends(&at(late, 0)), None);
        }
    }

    /// Everything two openings can do, in every order: a step is one of
    /// them trying to take, renew, let go or write, or time passing while
    /// both sleep. A holder never learns that it lost the home but by the
    /// row, so each acts as if it still had it.
    #[test]
    fn no_order_of_events_lets_two_openings_write() {
        #[derive(Clone)]
        struct World {
            row: Option<Lease>,
            claims: [Option<Claim>; 2],
            /// Who took the home last.
            owner: Option<usize>,
            now: u64,
            seen: Option<Generation>,
        }
        #[derive(Clone, Copy)]
        enum Act {
            Take,
            Renew,
            Release,
            Write,
        }
        fn step(world: &World, who: usize, act: Act) -> World {
            let mut next = world.clone();
            let here = here(world.now, false);
            let mine = world.claims[who].zip(world.row.as_ref());
            match act {
                Act::Take => {
                    // The first finds no row, and has the lock.
                    let here = Here {
                        locked: world.row.is_none(),
                        ..here
                    };
                    if let Ok(generation) = admit(world.row.as_ref(), None, false, &here) {
                        assert!(world.seen.is_none_or(|seen| generation > seen));
                        let claim = Claim {
                            activation: Activation::mint(generation.get(), [who as u8; 10]),
                            generation,
                        };
                        next.row = Lease::taken(world.row.as_ref(), claim, &here);
                        next.claims[who] = Some(claim);
                        next.owner = Some(who);
                        next.seen = Some(generation);
                    }
                }
                Act::Renew => {
                    if let Some((claim, row)) = mine
                        && row.held_by(claim, world.now)
                    {
                        assert_eq!(world.owner, Some(who), "renewed another's home");
                        next.row = row.renewed(&here);
                    }
                }
                Act::Release => {
                    if let Some((claim, row)) = mine
                        && row.held_by(claim, world.now)
                    {
                        assert_eq!(world.owner, Some(who), "let go of another's home");
                        next.row = row.released();
                        next.owner = None;
                    }
                }
                Act::Write => {
                    if let Some((claim, row)) = mine
                        && row.held_by(claim, world.now)
                    {
                        assert_eq!(world.owner, Some(who), "wrote another's home");
                    }
                }
            }
            next
        }
        fn explore(world: &World, left: u32, visited: &mut u64) {
            *visited += 1;
            if left == 0 {
                return;
            }
            for who in 0..2 {
                for act in [Act::Take, Act::Renew, Act::Release, Act::Write] {
                    explore(&step(world, who, act), left - 1, visited);
                }
            }
            for pass in [LEASE_MS - MARGIN_MS - 1, LEASE_MS] {
                let mut later = world.clone();
                later.now += pass;
                explore(&later, left - 1, visited);
            }
        }
        let fresh = World {
            row: None,
            claims: [None, None],
            owner: None,
            now: 0,
            seen: None,
        };
        let mut visited = 0;
        explore(&fresh, 5, &mut visited);
        assert_eq!(visited, 111_111);
    }
}
