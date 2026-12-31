// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the host asks of the machine it is on: the time, and randomness.
//! Every rule takes both from here, so a test hands it a clock and a draw
//! of its own.
//!
//! There are two times. The **steady** one only ever goes forward and says
//! how long something has taken: every guard, wait and deadline of the
//! host's own is by it, so nobody shortens one by setting a clock. The
//! **wall** one is a date, and is for what is written down or came from
//! elsewhere: when an attempt, a grant or a challenge expires.

use std::time::{Instant, SystemTime, UNIX_EPOCH};

/// How long, in milliseconds.
pub type Millis = u64;

/// Milliseconds since some moment before the process first asked.
pub type Steady = u64;

/// Milliseconds since the Unix epoch.
pub type Wall = u64;

/// One moment, by both.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Now {
    pub steady: Steady,
    pub wall: Wall,
}

impl Now {
    /// The steady time at which it is `at` by the wall, as both stand now.
    pub(crate) fn steady_at(&self, at: Wall) -> Steady {
        self.steady.saturating_add(at.saturating_sub(self.wall))
    }
}

pub trait Clock: Send + Sync {
    fn now(&self) -> Now;
}

/// Random bytes nobody can foretell.
pub trait Draw: Send + Sync {
    fn fill(&self, bytes: &mut [u8]);
}

impl dyn Draw + '_ {
    pub fn bytes<const N: usize>(&self) -> [u8; N] {
        let mut bytes = [0; N];
        self.fill(&mut bytes);
        bytes
    }
}

/// The machine's own clocks.
pub struct SystemClock {
    started: Instant,
}

impl SystemClock {
    pub fn start() -> Self {
        Self {
            started: Instant::now(),
        }
    }
}

impl Clock for SystemClock {
    fn now(&self) -> Now {
        let millis = |it: std::time::Duration| u64::try_from(it.as_millis()).unwrap_or(u64::MAX);
        let since = SystemTime::now().duration_since(UNIX_EPOCH);
        Now {
            steady: millis(self.started.elapsed()),
            wall: since.map_or(0, millis),
        }
    }
}

/// The machine's own randomness.
pub struct SystemDraw;

impl Draw for SystemDraw {
    /// A machine that has none to give can hold no key and make no token,
    /// so nothing goes on without it.
    fn fill(&self, bytes: &mut [u8]) {
        getrandom::fill(bytes).expect("the system draws random bytes");
    }
}

/// When a sleeper is to be woken. It sleeps to the first thing that is due,
/// and anything due before that wakes it, whether or not there was something
/// to do at the time.
#[derive(Debug, Default)]
pub struct Alarm {
    set: Option<Steady>,
}

impl Alarm {
    /// It sleeps until `due`, or until it is woken where nothing is.
    pub fn set(&mut self, due: Option<Steady>) {
        self.set = due;
    }

    /// Whether `due` is sooner than it sleeps to, so that it is to be woken.
    pub fn is_late_for(&self, due: Option<Steady>) -> bool {
        match (self.set, due) {
            (_, None) => false,
            (None, Some(_)) => true,
            (Some(set), Some(due)) => due < set,
        }
    }
}

/// How often what the machine refused, or what ended by itself, is tried again
/// before it is given up. The count begins anew once nothing went wrong for a
/// while: that something began says nothing, since it may end as soon as it
/// has.
#[derive(Debug, Default)]
pub(crate) struct Tries {
    count: u32,
    /// When something went wrong last, and whether that was one that had
    /// begun.
    last: Option<(Steady, bool)>,
}

impl Tries {
    const MOST: u32 = 5;
    const FIRST_MS: Millis = 250;
    const WHILE_MS: Millis = 60_000;

    /// It was refused at `now`: when it is tried again, or none once it has
    /// been tried often enough. The wait doubles.
    pub(crate) fn again(&mut self, now: Steady) -> Option<Steady> {
        self.counts(now, false)
    }

    /// The same, of one that had begun and ended by itself at `now`.
    pub(crate) fn fell(&mut self, now: Steady) -> Option<Steady> {
        self.counts(now, true)
    }

    fn counts(&mut self, now: Steady, had_begun: bool) -> Option<Steady> {
        if self.last.is_none_or(|(at, _)| now >= at + Self::WHILE_MS) {
            self.count = 0;
        }
        self.last = Some((now, had_begun));
        self.count += 1;
        (self.count < Self::MOST).then(|| now + (Self::FIRST_MS << (self.count - 1)))
    }

    /// Something says that it may work now: whether it is tried at once, and
    /// as often as at first. It is not where one that had begun ended a moment
    /// ago. What says so then is brought about by that very end, as the focus
    /// that comes to the window beneath.
    pub(crate) fn wakes(&mut self, now: Steady) -> bool {
        let is_fresh = |(at, had_begun)| had_begun && now < at + Self::WHILE_MS;
        let wakes = !self.last.is_some_and(is_fresh);
        if wakes {
            self.reset();
        }
        wakes
    }

    /// Its person asks for it, or it is something else's turn.
    pub(crate) fn reset(&mut self) {
        *self = Self::default();
    }
}

/// How long until a home that was lost is gone to again, or is asked again what
/// it said nothing of: twice as long each time, until one held.
#[derive(Debug, Default)]
pub(crate) struct Retry(u32);

impl Retry {
    const FIRST_MS: Millis = 250;
    const LAST_MS: Millis = 8_000;

    /// Between half the wait and all of it: hosts a home dropped together do
    /// not all come back at once.
    pub(crate) fn next(&mut self, draw: &dyn Draw) -> Millis {
        self.grows(draw, Self::LAST_MS)
    }

    /// The same, of what may wait up to `most`.
    pub(crate) fn grows(&mut self, draw: &dyn Draw, most: Millis) -> Millis {
        let wait = (Self::FIRST_MS << self.0).min(most);
        if wait < most {
            self.0 += 1;
        }
        let [drawn] = draw.bytes::<1>();
        wait / 2 + wait * Millis::from(drawn) / (2 * 255)
    }

    /// The last one held.
    pub(crate) fn reset(&mut self) {
        self.0 = 0;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_sleeper_is_woken_for_what_is_due_sooner() {
        let mut alarm = Alarm::default();
        assert!(!alarm.is_late_for(None));
        assert!(alarm.is_late_for(Some(10_000)));
        alarm.set(Some(10_000));
        assert!(alarm.is_late_for(Some(9_999)));
        assert!(!alarm.is_late_for(Some(10_000)) && !alarm.is_late_for(None));
    }

    #[test]
    fn what_is_refused_is_tried_a_few_times() {
        let mut tries = Tries::default();
        let waits: Vec<_> = std::iter::from_fn(|| tries.again(100)).collect();
        assert_eq!(waits, [350, 600, 1_100, 2_100]);
        assert_eq!(tries.again(100), None);
        tries.reset();
        assert_eq!(tries.again(0), Some(250));
    }

    /// What ends as soon as it has begun is no better than what never did, and
    /// the count begins anew by nothing but time, or by whoever asks for it.
    #[test]
    fn what_ends_as_soon_as_it_began_is_tried_a_few_times() {
        let mut tries = Tries::default();
        let ends: Vec<_> = (0..5).map(|_| tries.fell(100)).collect();
        assert_eq!(ends, [Some(350), Some(600), Some(1_100), Some(2_100), None]);
        assert!(!tries.wakes(60_099), "its own end may be why it is said");
        assert_eq!(tries.fell(60_099), None);
        assert_eq!(tries.fell(120_099), Some(120_349));
        assert!(tries.wakes(180_099));
        // What the machine refused is tried as soon as something says so.
        assert_eq!(tries.again(180_100), Some(180_350));
        assert!(tries.wakes(180_100));
        assert_eq!(tries.again(180_101), Some(180_351));
    }

    #[test]
    fn a_home_is_gone_to_again_after_longer_each_time() {
        struct Draws(u8);
        impl Draw for Draws {
            fn fill(&self, bytes: &mut [u8]) {
                bytes.fill(self.0);
            }
        }
        for (drawn, waits) in [
            (0, [125, 250, 500, 1_000, 2_000, 4_000, 4_000]),
            (255, [250, 500, 1_000, 2_000, 4_000, 8_000, 8_000]),
        ] {
            let mut retry = Retry::default();
            assert_eq!([(); 7].map(|()| retry.next(&Draws(drawn))), waits);
            retry.reset();
            assert_eq!(retry.next(&Draws(drawn)), waits[0]);
        }
    }

    #[test]
    fn the_steady_clock_goes_forward() {
        let clock = SystemClock::start();
        let (one, two) = (clock.now(), clock.now());
        assert!(one.steady <= two.steady && one.steady < 60_000);
        assert!(one.wall > 1_700_000_000_000);
        let now = Now {
            steady: 5,
            wall: 1_000,
        };
        assert_eq!((now.steady_at(1_250), now.steady_at(900)), (255, 5));
    }
}
