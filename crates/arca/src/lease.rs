// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who may write the home's file: one opening at a time, for a while at a
//! time. What is decided here is decided on the row alone, and SQLite's one
//! write lock makes each decision and what follows it a single step.

use prima::{Activation, Generation, Mark};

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
    /// The last that was served, or none while nobody has served the home: it
    /// was made by one that had it aside.
    pub(crate) generation: Option<Generation>,
    /// Rises with every write of this row, and one that is kept in object
    /// storage as well writes it with every commit: it says how far the file is.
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
    /// Whether the asker holds the lock on the home's folder: the one its
    /// last holder had (`disk::Lock`).
    pub(crate) locked: bool,
}

/// One opening of the home, as it is known by the row.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Claim {
    pub(crate) activation: Activation,
    /// None for one that has a home aside which nobody served yet.
    pub(crate) generation: Option<Generation>,
}

/// Why an opening does not get the home.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Denied {
    Held,
    RolledBack {
        /// None of a file that was never served.
        row: Option<Mark>,
        floor: Mark,
    },
    /// There is no generation after the last.
    Spent,
}

/// Fails where a file that came as far as `row` is behind `floor`, which
/// somebody outside it was told: in either number, since a file of the last
/// opening may be of before authority was taken away in it.
pub(crate) fn reaches(row: Option<Mark>, floor: Option<Mark>) -> Result<(), Denied> {
    match floor {
        Some(floor) if row.is_none_or(|row| !row.covers(floor)) => {
            Err(Denied::RolledBack { row, floor })
        }
        _ => Ok(()),
    }
}

/// The generation an opening that serves a home with `row` gets, in whose file
/// `authority_rev` commits took authority away. A file with no row was never
/// served, and neither was one whose row has no generation: where a floor is
/// known, the file that was is gone.
pub(crate) fn admit(
    row: Option<&Lease>,
    authority_rev: u64,
    floor: Option<Mark>,
    restored: bool,
    here: &Here,
) -> Result<Generation, Denied> {
    let last = row.and_then(|row| row.generation);
    if !restored {
        let mark = |generation| Mark {
            generation,
            authority_rev,
        };
        reaches(last.map(mark), floor)?;
    }
    let free = match row {
        // Whoever makes the file holds the lock while they do.
        None => here.locked,
        Some(row) => row.is_free(here),
    };
    if !free {
        return Err(Denied::Held);
    }
    after(last.max(floor.map(|floor| floor.generation)))
}

/// The generation of the opening after `last`, which is the greatest that is
/// known from anywhere.
pub(crate) fn after(last: Option<Generation>) -> Result<Generation, Denied> {
    let Some(last) = last else {
        return Ok(Generation::FIRST);
    };
    // SQLite keeps no greater number than an `i64`.
    let next = last.next().filter(|next| i64::try_from(next.get()).is_ok());
    next.ok_or(Denied::Spent)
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
    pub(crate) fn is_free(&self, here: &Here) -> bool {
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
        self.is_of(claim) && boot_ms < self.until()
    }

    /// Whether `claim` is the last that got the home, and did not let go.
    pub(crate) fn is_of(&self, claim: Claim) -> bool {
        self.holder == Some(claim.activation) && self.generation == claim.generation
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

    fn at(value: u64) -> Mark {
        Mark::of(generation(value))
    }

    fn claim(number: u8, of: u64) -> Claim {
        Claim {
            activation: Activation::mint(1, [number; 10]),
            generation: Some(generation(of)),
        }
    }

    fn held(of: u64) -> Lease {
        Lease::taken(None, claim(1, of), &here(0, true)).unwrap()
    }

    #[test]
    fn every_opening_gets_a_generation_past_every_one_served() {
        let ask = |row: Option<&Lease>, floor: Option<u64>, restored| {
            admit(row, 0, floor.map(at), restored, &here(0, true))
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
            let floor = at(floor);
            Err(Denied::RolledBack { row, floor })
        };
        let of = |row| Some(at(row));
        assert_eq!(ask(Some(&held(4)), Some(5), false), back(of(4), 5));
        assert_eq!(ask(Some(&held(4)), Some(9), true), Ok(generation(10)));
        // The file that was served is not there at all.
        assert_eq!(ask(None, Some(1), false), back(None, 1));
        assert_eq!(ask(None, Some(3), true), Ok(generation(4)));
        // Nor is one that was made since, and served by nobody.
        let aside = Claim {
            generation: None,
            ..claim(1, 1)
        };
        let aside = Lease::taken(None, aside, &here(0, true)).unwrap();
        let aside = aside.released();
        assert_eq!(ask(aside.as_ref(), None, false), Ok(Generation::FIRST));
        assert_eq!(ask(aside.as_ref(), Some(1), false), back(None, 1));
        assert_eq!(ask(aside.as_ref(), Some(3), true), Ok(generation(4)));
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

    /// Neither number makes up for the other, and a declared restore is held to
    /// neither.
    #[test]
    fn a_file_of_before_authority_was_taken_away_is_an_old_one() {
        let row = held(4);
        let of = |generation, authority_rev| Mark {
            authority_rev,
            ..at(generation)
        };
        let ask = |reduced, floor, restored| {
            admit(Some(&row), reduced, Some(floor), restored, &here(0, true))
        };
        for (reduced, floor, comes) in [
            (7, of(4, 7), true),
            (7, of(3, 7), true),
            // It was not told of the last ones before it ended.
            (9, of(4, 7), true),
            (6, of(4, 7), false),
            (6, of(3, 7), false),
            (9, of(5, 7), false),
        ] {
            let refused = Denied::RolledBack {
                row: Some(of(4, reduced)),
                floor,
            };
            let expected = comes.then_some(generation(5)).ok_or(refused);
            assert_eq!(
                ask(reduced, floor, false),
                expected,
                "{reduced} of {floor:?}"
            );
            assert!(ask(reduced, floor, true).is_ok());
        }
        assert_eq!(ask(0, of(9, 7), true), Ok(generation(10)));
    }

    #[test]
    fn a_holder_keeps_the_home_until_it_is_dead_lets_go_or_runs_out() {
        let row = held(1);
        let ask = |here: Here| admit(Some(&row), 0, None, false, &here).is_ok();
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
            admit(row.released().as_ref(), 0, None, false, &here(1, false)),
            Ok(generation(2))
        );
        // A file nobody has a row in is being made by whoever has the lock.
        assert_eq!(
            admit(None, 0, None, false, &here(0, false)),
            Err(Denied::Held)
        );
    }

    #[test]
    fn a_holder_takes_the_home_for_lost_before_another_can_have_it() {
        let (row, mine) = (held(1), claim(1, 1));
        let until = LEASE_MS - MARGIN_MS;
        assert_eq!(row.until(), until);
        assert!(row.held_by(mine, until - 1));
        assert!(!row.held_by(mine, until));
        assert!(!row.held_by(claim(2, 1), 0) && !row.held_by(claim(1, 2), 0));
        let ask = |boot_ms| admit(Some(&row), 0, None, false, &here(boot_ms, false));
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
                    if let Ok(generation) = admit(world.row.as_ref(), 0, None, false, &here) {
                        assert!(world.seen.is_none_or(|seen| generation > seen));
                        let claim = Claim {
                            activation: Activation::mint(generation.get(), [who as u8; 10]),
                            generation: Some(generation),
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

    /// Longer than every order can be tried of, and with all that may befall
    /// a machine: three processes that are ended and started again, a lock
    /// that is let go of as its process ends and replaced by whoever takes
    /// the home without it, a machine that sleeps or is started again, and a
    /// wall clock that is set. No holder that is alive and in time loses the
    /// home to another, either.
    #[test]
    fn no_long_history_lets_two_openings_write() {
        /// One process, for as long as it runs.
        #[derive(Clone, Copy, Default)]
        struct Process {
            claim: Option<Claim>,
            has_lock: bool,
        }
        let (mut taken, mut refused, mut wrote, mut lost) = (0, 0, 0, 0);
        for run in 1..=2_000u64 {
            let mut state = run.wrapping_mul(0x9e37_79b9_7f4a_7c15);
            let mut roll = |sides: u64| {
                state ^= state >> 12;
                state ^= state << 25;
                state ^= state >> 27;
                (state.wrapping_mul(0x2545_f491_4f6c_dd1d) >> 32) % sides
            };
            let mut row: Option<Lease> = None;
            let mut processes = [Process::default(); 3];
            // The one process that may write, by the takes there were.
            let mut owner: Option<usize> = None;
            let mut seen = 0;
            let (mut boots, mut boot_ms, mut wall_ms) = (0, 0, 1_000_000_000);
            for _ in 0..200 {
                let who = roll(3) as usize;
                let here = |locked| Here {
                    boot_id: format!("boot-{boots}"),
                    boot_ms,
                    wall_ms,
                    locked,
                };
                let held = |process: Process| {
                    let mine = process.claim.zip(row.as_ref());
                    mine.is_some_and(|(claim, row)| row.held_by(claim, boot_ms))
                };
                match roll(16) {
                    // It starts, and tries the lock and the row.
                    0..4 => {
                        let free = processes.iter().all(|process| !process.has_lock);
                        processes[who].has_lock |= free;
                        let locked = processes[who].has_lock;
                        match admit(row.as_ref(), 0, None, false, &here(locked)) {
                            Ok(generation) => {
                                assert!(generation.get() > seen, "{run}: a generation again");
                                let alive = owner.filter(|it| *it != who);
                                let displaced = alive.is_some_and(|it| held(processes[it]));
                                assert!(!displaced, "{run}: a living holder is displaced");
                                seen = generation.get();
                                let activation = Activation::mint(seen, [who as u8; 10]);
                                let claim = Claim {
                                    activation,
                                    generation: Some(generation),
                                };
                                row = Lease::taken(row.as_ref(), claim, &here(locked));
                                // The lock that has the name is its own now.
                                for process in &mut processes {
                                    process.has_lock = false;
                                }
                                processes[who].has_lock = true;
                                processes[who].claim = Some(claim);
                                owner = Some(who);
                                taken += 1;
                            }
                            Err(why) => {
                                assert_eq!(why, Denied::Held);
                                refused += 1;
                            }
                        }
                    }
                    4..8 => {
                        if held(processes[who]) {
                            assert_eq!(owner, Some(who), "{run}: two write");
                            wrote += 1;
                        } else {
                            lost += u32::from(processes[who].claim.is_some());
                        }
                    }
                    8..11 => {
                        if held(processes[who]) {
                            assert_eq!(owner, Some(who), "{run}: another's is renewed");
                            row = row.as_ref().and_then(|row| row.renewed(&here(false)));
                        }
                    }
                    11 => {
                        if held(processes[who]) {
                            assert_eq!(owner, Some(who), "{run}: another's is let go of");
                            row = row.as_ref().and_then(Lease::released);
                            owner = None;
                        }
                    }
                    // It is ended, and its lock with it.
                    12 => processes[who] = Process::default(),
                    13 => {
                        let passes = [1, 5_000, LEASE_MS - MARGIN_MS, LEASE_MS][roll(4) as usize];
                        boot_ms += passes;
                        wall_ms += passes;
                    }
                    14 => {
                        let set = roll(2 * LEASE_MS);
                        wall_ms = if roll(2) == 0 {
                            wall_ms + set
                        } else {
                            wall_ms - set
                        };
                    }
                    _ => {
                        if roll(4) == 0 {
                            processes = [Process::default(); 3];
                            (boots, boot_ms) = (boots + 1, roll(100));
                        }
                    }
                }
                let writers = processes.iter().filter(|process| {
                    let mine = process.claim.zip(row.as_ref());
                    mine.is_some_and(|(claim, row)| row.held_by(claim, boot_ms))
                });
                assert!(writers.count() <= 1, "{run}: two could write");
            }
        }
        // Each of these is come to again and again.
        for often in [taken, refused, wrote, lost] {
            assert!(often > 10_000, "{taken} {refused} {wrote} {lost}");
        }
    }
}
