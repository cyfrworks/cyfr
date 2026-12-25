// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What waits for a thread that has a connection.

use std::collections::VecDeque;
use std::sync::{Condvar, Mutex, MutexGuard, PoisonError};

use crate::store::Lane;

/// How much may wait to be audited before what would add to it is refused.
const AUDIT_WAITING: usize = 1_024;

/// Why a job is not taken.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Refused {
    /// Its lane is full.
    Full,
    /// Nobody works here any more.
    Closed,
}

struct Lanes<J> {
    control: VecDeque<J>,
    normal: VecDeque<J>,
    audit: VecDeque<J>,
    closed: bool,
}

pub(crate) struct Queue<J> {
    lanes: Mutex<Lanes<J>>,
    changed: Condvar,
}

impl<J> Default for Queue<J> {
    fn default() -> Self {
        let lanes = Lanes {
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

    pub(crate) fn push(&self, lane: Lane, job: J) -> Result<(), Refused> {
        let mut lanes = self.lanes();
        if lanes.closed {
            return Err(Refused::Closed);
        }
        match lane {
            Lane::Control => lanes.control.push_back(job),
            Lane::Normal => lanes.normal.push_back(job),
            Lane::Audit if lanes.audit.len() >= AUDIT_WAITING => return Err(Refused::Full),
            Lane::Audit => lanes.audit.push_back(job),
        }
        drop(lanes);
        self.changed.notify_one();
        Ok(())
    }

    /// The next job, the earliest lane's first. It waits for one, and
    /// answers none once the queue is closed and empty.
    pub(crate) fn pop(&self) -> Option<J> {
        let mut lanes = self.lanes();
        loop {
            let next = lanes.control.pop_front();
            let next = next.or_else(|| lanes.normal.pop_front());
            let next = next.or_else(|| lanes.audit.pop_front());
            if next.is_some() || lanes.closed {
                return next;
            }
            let woken = self.changed.wait(lanes);
            lanes = woken.unwrap_or_else(PoisonError::into_inner);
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
        queue.close();
        assert_eq!(queue.push(Lane::Control, "late"), Err(Refused::Closed));
        let done: Vec<_> = std::iter::from_fn(|| queue.pop()).collect();
        assert_eq!(done, ["control", "first", "second", "audit"]);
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
