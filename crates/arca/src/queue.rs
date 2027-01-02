// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What waits for a thread that has a connection.

use std::collections::VecDeque;
use std::sync::{Condvar, Mutex, MutexGuard, PoisonError};
use std::time::Instant;

use crate::store::{Lane, Waits};

/// How much may wait to be audited before what would add to it is refused.
const AUDIT_WAITING: usize = 1_024;

/// Where a job waits. The first two are before every lane, for what a home is
/// lost without within seconds. Whoever renews and whoever sends each ask for
/// one thing at a time, so one waits in each at most, however much waits in
/// the lanes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Slot {
    /// The lease's renewal, before all else: it waits for the job that is
    /// being done and for no other.
    Lease,
    /// What is sent to object storage, of a home that is kept there as well.
    /// One such job may wait for the storage itself.
    Ships,
    Lane(Lane),
}

impl From<Lane> for Slot {
    fn from(lane: Lane) -> Self {
        Self::Lane(lane)
    }
}

/// Why a job is not taken.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Refused {
    /// Its lane is full.
    Full,
    /// Nobody works here any more.
    Closed,
}

/// What waits in one place, each job since when.
type Waiting<J> = VecDeque<(Instant, J)>;

struct Lanes<J> {
    lease: Waiting<J>,
    ships: Waiting<J>,
    control: Waiting<J>,
    normal: Waiting<J>,
    audit: Waiting<J>,
    closed: bool,
}

pub(crate) struct Queue<J> {
    lanes: Mutex<Lanes<J>>,
    changed: Condvar,
}

impl<J> Default for Queue<J> {
    fn default() -> Self {
        let lanes = Lanes {
            lease: VecDeque::new(),
            ships: VecDeque::new(),
            control: VecDeque::new(),
            normal: VecDeque::new(),
            audit: VecDeque::new(),
            closed: false,
        };
        Self {
            lanes: Mutex::new(lanes),
            changed: Condvar::new(),
        }
    }
}

impl<J> Queue<J> {
    fn lanes(&self) -> MutexGuard<'_, Lanes<J>> {
        // Nothing panics while it holds this lock.
        self.lanes.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub(crate) fn push(&self, slot: impl Into<Slot>, job: J) -> Result<(), Refused> {
        let mut lanes = self.lanes();
        if lanes.closed {
            return Err(Refused::Closed);
        }
        let is_full = lanes.audit.len() >= AUDIT_WAITING;
        let waiting = match slot.into() {
            Slot::Lease => &mut lanes.lease,
            Slot::Ships => &mut lanes.ships,
            Slot::Lane(Lane::Control) => &mut lanes.control,
            Slot::Lane(Lane::Room | Lane::Normal) => &mut lanes.normal,
            Slot::Lane(Lane::Audit) if is_full => return Err(Refused::Full),
            Slot::Lane(Lane::Audit) => &mut lanes.audit,
        };
        waiting.push_back((Instant::now(), job));
        drop(lanes);
        self.changed.notify_one();
        Ok(())
    }

    /// The next job: the lease's, what is sent, and then the earliest lane's
    /// first.
    /// It waits for one, and answers none once the queue is closed and empty.
    pub(crate) fn pop(&self) -> Option<J> {
        let mut lanes = self.lanes();
        loop {
            let next = lanes.lease.pop_front();
            let next = next.or_else(|| lanes.ships.pop_front());
            let next = next.or_else(|| lanes.control.pop_front());
            let next = next.or_else(|| lanes.normal.pop_front());
            let next = next.or_else(|| lanes.audit.pop_front());
            if next.is_some() || lanes.closed {
                return next.map(|(_, job)| job);
            }
            let woken = self.changed.wait(lanes);
            lanes = woken.unwrap_or_else(PoisonError::into_inner);
        }
    }

    /// How much waits in `slot`, and how long the first of it has.
    pub(crate) fn waits(&self, slot: impl Into<Slot>) -> Waits {
        let lanes = self.lanes();
        let waiting = match slot.into() {
            Slot::Lease => &lanes.lease,
            Slot::Ships => &lanes.ships,
            Slot::Lane(Lane::Control) => &lanes.control,
            Slot::Lane(Lane::Room | Lane::Normal) => &lanes.normal,
            Slot::Lane(Lane::Audit) => &lanes.audit,
        };
        let first = waiting.front().map(|(since, _)| since.elapsed());
        Waits {
            jobs: waiting.len(),
            longest: first.unwrap_or_default(),
        }
    }

    /// Takes no more. What waits is still done.
    pub(crate) fn close(&self) {
        let mut lanes = self.lanes();
        lanes.closed = true;
        drop(lanes);
        self.changed.notify_all();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_job_waits_for_every_one_of_a_lane_before_its_own() {
        let queue = Queue::default();
        for (lane, job) in [
            (Lane::Audit, "audit"),
            (Lane::Normal, "first"),
            (Lane::Normal, "second"),
            (Lane::Control, "control"),
        ] {
            queue.push(lane, job).unwrap();
        }
        // What the home is lost without waits for no lane, however late it
        // is asked for, and the lease for nothing that is sent.
        queue.push(Slot::Ships, "ships").unwrap();
        queue.push(Slot::Lease, "lease").unwrap();
        let waits = [Slot::Lease, Slot::Ships].map(|slot| queue.waits(slot).jobs);
        assert_eq!(waits, [1, 1]);
        let waits = [Lane::Control, Lane::Normal, Lane::Audit].map(|lane| queue.waits(lane).jobs);
        assert_eq!(waits, [1, 2, 1]);
        queue.close();
        assert_eq!(queue.push(Lane::Control, "late"), Err(Refused::Closed));
        let done: Vec<_> = std::iter::from_fn(|| queue.pop()).collect();
        let expected = ["lease", "ships", "control", "first", "second", "audit"];
        assert_eq!(done, expected);
        assert_eq!(queue.waits(Lane::Normal), Waits::default());
    }

    #[test]
    fn a_full_audit_lane_refuses_and_drops_nothing() {
        let queue = Queue::default();
        for job in 0..AUDIT_WAITING {
            queue.push(Lane::Audit, job).unwrap();
        }
        assert_eq!(queue.push(Lane::Audit, 0), Err(Refused::Full));
        assert_eq!(queue.push(Lane::Normal, 0), Ok(()));
        queue.close();
        let done = std::iter::from_fn(|| queue.pop()).count();
        assert_eq!(done, AUDIT_WAITING + 1);
    }
}
