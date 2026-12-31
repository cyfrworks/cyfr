// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A run's clocks. `cyfr:host/clock` is its one timer: a reagent that holds
//! output through a quiet interval flushes it on time with it, and a parent
//! that gives up on a slow child waits for the earliest of its deadlines with
//! it. A run has one sleep at a time: a second while one is pending is
//! refused, in its first poll. A sleep takes no permit: it posts nothing.
//!
//! That sleep and WASI's monotonic clock, with every wait on it, are the run's
//! own time (`crate::time`): they stand still while a question of the run, or
//! of one it called, waits for its person. WASI's wall clock is the real one.

use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;

use wasmtime::component::{Accessor, HasSelf, Linker, Resource};
use wasmtime_wasi::p2::bindings::clocks::monotonic_clock;
use wasmtime_wasi::p2::{DynPollable, Pollable, subscribe};

use super::bindings::cyfr::host::clock;
use super::{Error, Guest, refused, run_of};
use crate::time::OwnTime;
use crate::words;

/// Has `linker`, which has WASI's own, give each guest its run's own time as
/// its monotonic clock.
pub fn is_own_time(linker: &mut Linker<Guest>) -> wasmtime::Result<()> {
    linker.allow_shadowing(true);
    monotonic_clock::add_to_linker::<Guest, HasSelf<Guest>>(linker, |guest| guest)?;
    linker.allow_shadowing(false);
    Ok(())
}

fn nanos(time: Duration) -> u64 {
    u64::try_from(time.as_nanos()).unwrap_or(u64::MAX)
}

impl Guest {
    /// A `pollable` that is ready once the run was at work for `long`.
    fn ready_after(&mut self, long: Duration) -> wasmtime::Result<Resource<DynPollable>> {
        let time = self.run().host.time().clone();
        let waits = self.table.push(Worked { time, long })?;
        subscribe(&mut self.table, waits)
    }
}

impl monotonic_clock::Host for Guest {
    fn now(&mut self) -> wasmtime::Result<u64> {
        Ok(nanos(self.run().host.time().worked()))
    }

    fn resolution(&mut self) -> wasmtime::Result<u64> {
        // What the runner's timers go by.
        Ok(nanos(Duration::from_millis(1)))
    }

    fn subscribe_instant(&mut self, when: u64) -> wasmtime::Result<Resource<DynPollable>> {
        self.ready_after(Duration::from_nanos(when))
    }

    fn subscribe_duration(&mut self, long: u64) -> wasmtime::Result<Resource<DynPollable>> {
        let worked = self.run().host.time().worked();
        self.ready_after(worked.saturating_add(Duration::from_nanos(long)))
    }
}

/// A wait of a guest's on its run's own time.
struct Worked {
    time: Arc<OwnTime>,
    long: Duration,
}

#[wasmtime_wasi::async_trait]
impl Pollable for Worked {
    async fn ready(&mut self) {
        // A guest that asks again and again for what is so already leaves the
        // others their turn.
        tokio::task::yield_now().await;
        self.time.worked_for(self.long).await;
    }
}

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
        let time = run.host.time();
        let long = Duration::from_millis(milliseconds);
        time.worked_for(time.worked().saturating_add(long)).await;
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
