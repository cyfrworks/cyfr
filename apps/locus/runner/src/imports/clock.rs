// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr:host/clock`: the run's one timer. A reagent that holds output
//! through a quiet interval flushes it on time with it, and a parent that
//! gives up on a slow child waits for the earliest of its deadlines with
//! it. A run has one sleep at a time: a second while one is pending is
//! refused, in its first poll. A sleep takes no permit: it posts nothing.
//! It waits at most the node's timeout, which ends the run first.

use std::sync::atomic::Ordering;
use std::time::Duration;

use wasmtime::component::{Accessor, HasSelf};

use super::bindings::cyfr::host::clock;
use super::{Error, Guest, refused, run_of};
use crate::words;

impl clock::Host for Guest {}

impl<U: Send + 'static> clock::HostWithStore<U> for HasSelf<Guest> {
    async fn sleep(
        accessor: &Accessor<U, Self>,
        milliseconds: u64,
    ) -> wasmtime::Result<Result<(), Error>> {
        let run = run_of(accessor);
        if run
            .sleeping
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .is_err()
        {
            return Ok(Err(refused(
                words::SLEEP_KIND,
                words::SLEEP_PENDING.to_owned(),
            )));
        }
        // The pending sleep ends when its call does, slept or dropped.
        let _sleeping = Sleeping(&run.sleeping);
        let most = run.limits.timeout_ms();
        tokio::time::sleep(Duration::from_millis(milliseconds.min(most))).await;
        Ok(Ok(()))
    }
}

/// A run's pending sleep, which ends as it is dropped.
struct Sleeping<'a>(&'a std::sync::atomic::AtomicBool);

impl Drop for Sleeping<'_> {
    fn drop(&mut self) {
        self.0.store(false, Ordering::Release);
    }
}
