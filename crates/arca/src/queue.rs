// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What waits for a thread that has a connection.

use std::collections::VecDeque;
use std::sync::{Condvar, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use tokio::sync::oneshot;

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
    /// Who asked to be woken, and when.
    alarms: Vec<(Instant, oneshot::Sender<()>)>,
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
            alarms: Vec::new(),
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

    /// Answers after `wait`, or once nobody works here any more.
    pub(crate) fn alarm(&self, wait: Duration) -> oneshot::Receiver<()> {
        let (wake, woken) = oneshot::channel();
        let mut lanes = self.lanes();
        if !lanes.closed {
            lanes.alarms.push((Instant::now() + wait, wake));
            drop(lanes);
            self.changed.notify_one();
        }
        woken
    }

    /// The next job, the earliest lane's first. It waits for one, and
    /// answers none once the queue is closed and empty.
    pub(crate) fn pop(&self) -> Option<J> {
        let mut lanes = self.lanes();
        loop {
            let now = Instant::now();
            for (_, wake) in lanes.alarms.extract_if(.., |(at, _)| *at <= now) {
                // Whoever asked may have stopped waiting.
                let _ = wake.send(());
            }
            let Lanes {
                control,
                normal,
                audit,
                ..
            } = &mut *lanes;
            let next = control.pop_front().or_else(|| normal.pop_front());
            if let Some(job) = next.or_else(|| audit.pop_front()) {
                return Some(job);
            }
            if lanes.closed {
                return None;
            }
            let first = lanes.alarms.iter().map(|(at, _)| *at).min();
            lanes = match first {
                None => self
                    .changed
                    .wait(lanes)
                    .unwrap_or_else(PoisonError::into_inner),
                Some(first) => {
                    let wait = first.saturating_duration_since(now);
                    let woken = self.changed.wait_timeout(lanes, wait);
                    woken.unwrap_or_else(PoisonError::into_inner).0
                }
            };
        }
    }

    /// Takes no more. What waits is still done.
    pub(crate) fn close(&self) {
        let mut lanes = self.lanes();
        lanes.closed = true;
        lanes.alarms.clear();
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

    #[test]
    fn whoever_waits_is_woken_when_the_queue_closes() {
        let queue = Queue::<()>::default();
        let waiting = queue.alarm(Duration::from_secs(3_600));
        queue.close();
        assert!(waiting.blocking_recv().is_err());
        assert!(queue.alarm(Duration::ZERO).blocking_recv().is_err());
    }
}
