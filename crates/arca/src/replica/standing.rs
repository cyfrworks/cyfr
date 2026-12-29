// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! For how long an opening may take a replicated home for its own: until its
//! claim has gone unwritten for too long, or something it committed has gone
//! unacknowledged for as long. These are two clocks. Writing the claim again
//! moves the first, and never the second: only the acknowledgment of what was
//! committed does.
//!
//! Another node takes the home over only once the claim was left as it is for
//! longer than either (`DEADLINE_MS`), so by then this opening has stopped.

use std::sync::{Mutex, MutexGuard, PoisonError};

use crate::store::LeaseLost;

/// How long an opening goes on with a claim that is not written, or with a
/// commit that is not acknowledged.
pub(crate) const DEADLINE_MS: u64 = 15_000;

pub(crate) struct Standing(Mutex<Clocks>);

#[derive(Debug, Clone, Copy)]
struct Clocks {
    /// When the claim is taken for lost, since the machine started: a time
    /// after the last write of it began that is known to have landed.
    claimed: u64,
    /// When the first commit was made that nobody has read from the journal
    /// yet, and the first of those that were read and are being sent.
    unread: Option<u64>,
    sending: Option<u64>,
    /// How many commits there were, and how many of them were read and are
    /// acknowledged. Those by which the opening keeps its lease are among
    /// these and not above: they say something of this machine alone, which
    /// nobody who has the home after it reads. So they wait for the next that
    /// has more to say, and are no reason to stop.
    made: u64,
    read: u64,
    acknowledged: u64,
    /// Why the home is this opening's no more, once it is not. It never is
    /// again.
    lost: Option<LeaseLost>,
}

impl Clocks {
    /// Has the home be lost for good once either is over at `now`.
    fn look(&mut self, now: u64) {
        let since = [self.unread, self.sending].into_iter().flatten().min();
        let is_late = since.is_some_and(|since| now >= since.saturating_add(DEADLINE_MS));
        if is_late || now >= self.claimed {
            self.lost.get_or_insert(LeaseLost::Unshipped);
        }
    }
}

impl Standing {
    /// Of an opening whose claim is there by a write that began at `began`.
    pub(crate) fn new(began: u64) -> Self {
        Self(Mutex::new(Clocks {
            claimed: began.saturating_add(DEADLINE_MS),
            unread: None,
            sending: None,
            made: 0,
            read: 0,
            acknowledged: 0,
            lost: None,
        }))
    }

    fn clocks(&self) -> MutexGuard<'_, Clocks> {
        // Nothing panics while it holds this lock.
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Fails once the home is not this opening's any more, and each time after.
    pub(crate) fn holds(&self, now: u64) -> Result<(), LeaseLost> {
        let mut clocks = self.clocks();
        clocks.look(now);
        clocks.lost.map_or(Ok(()), Err)
    }

    pub(crate) fn loses(&self, why: LeaseLost) {
        self.clocks().lost.get_or_insert(why);
    }

    /// Something is committed, from `now` on. `counts` is whether it is more
    /// than the lease's own row. It says whether that is the first in a while.
    pub(crate) fn commits(&self, now: u64, counts: bool) -> bool {
        let mut clocks = self.clocks();
        clocks.made += 1;
        let is_first = counts && clocks.unread.is_none();
        if is_first {
            clocks.unread = Some(now);
        }
        is_first
    }

    /// All that is committed was read from the journal, and is being sent.
    pub(crate) fn reads(&self) {
        let mut clocks = self.clocks();
        clocks.sending = clocks.unread.take();
        clocks.read = clocks.made;
    }

    /// It is known at `now` that the claim is there by a write that began at
    /// `began`. `acknowledged` is whether it says that what was being sent is
    /// there. What came too late gives nobody the home back, though nobody has
    /// asked since it was.
    pub(crate) fn written(&self, now: u64, began: u64, acknowledged: bool) {
        let mut clocks = self.clocks();
        clocks.look(now);
        clocks.claimed = clocks.claimed.max(began.saturating_add(DEADLINE_MS));
        if acknowledged {
            clocks.sending = None;
            clocks.acknowledged = clocks.read;
        }
    }

    /// Whether anything waits that is to be sent soon.
    pub(crate) fn owes(&self) -> bool {
        let clocks = self.clocks();
        clocks.unread.is_some() || clocks.read > clocks.acknowledged
    }

    /// Whether every commit there is, is acknowledged.
    pub(crate) fn is_whole(&self) -> bool {
        let clocks = self.clocks();
        clocks.acknowledged == clocks.made
    }

    /// How many commits there were.
    pub(crate) fn made(&self) -> u64 {
        self.clocks().made
    }

    /// Whether the first `made` of them are acknowledged.
    pub(crate) fn has(&self, made: u64) -> bool {
        self.clocks().acknowledged >= made
    }

    /// How long the first of what waits has, at `now`.
    pub(crate) fn waits(&self, now: u64) -> u64 {
        let clocks = self.clocks();
        let since = [clocks.unread, clocks.sending].into_iter().flatten().min();
        since.map_or(0, |since| now.saturating_sub(since))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The deadline of what was committed is its own, however often the claim
    /// is written meanwhile.
    #[test]
    fn a_claim_that_is_written_again_gives_an_unshipped_commit_no_more_time() {
        let standing = Standing::new(0);
        assert!(standing.commits(1_000, true));
        for now in (2_000..16_000).step_by(1_000) {
            standing.written(now, now, false);
            assert_eq!(standing.holds(now), Ok(()), "{now}");
        }
        assert_eq!(standing.holds(15_999), Ok(()));
        assert_eq!(standing.holds(16_000), Err(LeaseLost::Unshipped));
        // Nor is it had back, whatever is acknowledged after.
        standing.reads();
        standing.written(16_001, 16_001, true);
        assert_eq!(standing.holds(16_001), Err(LeaseLost::Unshipped));
    }

    /// Nor is a commit given more time by being read, by one after it or by
    /// the acknowledgment of one before.
    #[test]
    fn each_commit_has_the_time_from_its_own_making() {
        let standing = Standing::new(0);
        standing.commits(1_000, true);
        assert!(!standing.commits(5_000, true));
        standing.reads();
        standing.commits(9_000, true);
        standing.written(14_000, 14_000, false);
        assert_eq!(standing.waits(14_000), 13_000);
        assert_eq!(standing.holds(15_999), Ok(()));
        // The two that were read are there, and the third has as long as any.
        standing.written(15_600, 15_500, true);
        assert_eq!(standing.waits(16_000), 7_000);
        assert_eq!(standing.holds(16_000), Ok(()));
        standing.written(23_000, 23_000, false);
        assert_eq!(standing.holds(23_999), Ok(()));
        assert_eq!(standing.holds(24_000), Err(LeaseLost::Unshipped));
    }

    /// What was written in time and is heard of too late is of no use, though
    /// nobody asked in between whether the home is this opening's: neither for a
    /// commit nor for the claim.
    #[test]
    fn what_is_heard_of_too_late_gives_nobody_the_home_back() {
        for (heard, holds) in [(14_999, Ok(())), (15_000, Err(LeaseLost::Unshipped))] {
            let standing = Standing::new(5_000);
            standing.commits(0, true);
            standing.reads();
            standing.written(heard, 14_000, true);
            assert_eq!(standing.holds(heard), holds, "a commit, at {heard}");
            assert_eq!(standing.holds(0), holds);
            let standing = Standing::new(0);
            standing.written(heard, 14_000, false);
            assert_eq!(standing.holds(heard), holds, "the claim, at {heard}");
        }
    }

    #[test]
    fn a_claim_nobody_writes_is_lost_though_nothing_was_committed() {
        let standing = Standing::new(1_000);
        assert_eq!(standing.holds(15_999), Ok(()));
        standing.written(10_000, 10_000, false);
        assert_eq!(standing.holds(24_999), Ok(()));
        assert_eq!(standing.holds(25_000), Err(LeaseLost::Unshipped));
        // What it was lost by first is what is said.
        standing.loses(LeaseLost::Claimed);
        assert_eq!(standing.holds(0), Err(LeaseLost::Unshipped));
        let standing = Standing::new(0);
        standing.loses(LeaseLost::Claimed);
        assert_eq!(standing.holds(0), Err(LeaseLost::Claimed));
    }

    /// A renewal of the lease is sent with the next commit, and is no reason
    /// to stop. It keeps the journal from being folded all the same.
    #[test]
    fn a_renewed_lease_waits_for_the_next_commit() {
        let standing = Standing::new(0);
        assert!(!standing.commits(0, false));
        assert!(!standing.owes() && !standing.is_whole());
        standing.written(10_000, 10_000, false);
        assert_eq!(standing.holds(20_000), Ok(()));
        assert!(standing.commits(20_000, true) && standing.owes());
        standing.reads();
        assert!(standing.owes() && !standing.is_whole());
        standing.written(21_000, 21_000, true);
        assert!(!standing.owes() && standing.is_whole());
    }
}
