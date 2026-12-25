// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One home from its opening to its end, on two runtimes. The home works on
//! the first. The second is this one thread, which keeps what the home rests
//! on: it renews the lease, hears who tells it to stop, and looks whether the
//! first still does anything at all.

use std::future::Future;
use std::time::Duration;

use arca::{LeaseKeeper, LeaseLost};
use tokio::runtime::{Builder, Handle};
use tokio::sync::oneshot;
use tokio::task::JoinHandle;
use tokio::time::{Instant, sleep, timeout_at};

use crate::description::{Description, End, is_alone};
use crate::opening::{self, Stop};
use crate::process::{self, Told};
use crate::scope::Scope;
use crate::status::Status;
use crate::wiring::{Home, Prepared};

/// The most threads the home works on.
const MAX_THREADS: usize = 8;

/// How often the lease is renewed: several times in the time it lasts.
const RENEW_EVERY: Duration = Duration::from_secs(5);

/// How often the home is looked at, how late it is when that is said, and
/// how late when the process ends: a home that has done nothing for as long
/// as its lease is believed cannot be taken to hold its file.
const LOOK_EVERY: Duration = Duration::from_secs(1);
const LATE: Duration = Duration::from_secs(2);
const STALLED: Duration = Duration::from_secs(14);

/// How long what was asked may take to be answered once the home closes, and
/// how long what it does by itself may take to end after that.
const DRAIN_WITHIN: Duration = Duration::from_secs(10);
const SETTLE_WITHIN: Duration = Duration::from_secs(15);

/// Opens the home `source` describes and serves it until it is told to stop.
pub(crate) fn serve(source: &str) -> Result<(), Stop> {
    process::harden()?;
    let description = Description::read(source)?;
    opening::unbarred(std::env::var_os(opening::RESTORE_BAR).as_deref())?;
    let failed = |why| Stop::Faulted(format!("no runtime: {why}"));
    let threads = std::thread::available_parallelism().map_or(1, usize::from);
    let work = Builder::new_multi_thread()
        .worker_threads(threads.min(MAX_THREADS))
        .enable_all()
        .build()
        .map_err(failed)?;
    let own = Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(failed)?;
    let served = own.block_on(keep(work.handle(), description));
    // Whatever still goes on is nobody's any more.
    work.shutdown_background();
    served
}

/// Work of the home's runtime that is waited for here, and cut off when it is
/// not any more.
struct There<T>(JoinHandle<T>);

impl<T> Drop for There<T> {
    fn drop(&mut self) {
        self.0.abort();
    }
}

impl<T: Send + 'static> There<T> {
    fn begin(on: &Handle, work: impl Future<Output = T> + Send + 'static) -> Self {
        Self(on.spawn(work))
    }

    async fn ended(&mut self) -> Result<T, Stop> {
        let ended = (&mut self.0).await;
        ended.map_err(|_| Stop::Faulted("the home panicked as it opened or closed".to_owned()))
    }

    /// Cuts it off where it is, and waits until nothing of it is left.
    async fn cut(mut self) {
        self.0.abort();
        let _ = (&mut self.0).await;
    }
}

/// Renews the lease for as long as it can be, and answers that it cannot.
async fn renews(lease: &mut LeaseKeeper) -> Stop {
    loop {
        if let Err(LeaseLost) = lease.renew().await {
            return Stop::Faulted("the home is another's, or its lease ran out".to_owned());
        }
        sleep(RENEW_EVERY).await;
    }
}

/// Ready once the runtime of `work` has done nothing for too long. It says
/// so on the way, with what goes on in `root`.
async fn stalls(work: &Handle, root: &Scope) -> Stop {
    loop {
        sleep(LOOK_EVERY).await;
        let (there, is_there) = oneshot::channel();
        let asked = Instant::now();
        work.spawn(async move { there.send(()) });
        let mut is_there = std::pin::pin!(is_there);
        if timeout_at(asked + LATE, &mut is_there).await.is_err() {
            eprintln!(
                "cyfrd: nothing is done; there is {}",
                root.names().join(", ")
            );
            if timeout_at(asked + STALLED, is_there).await.is_err() {
                return Stop::Faulted("the home stopped doing anything".to_owned());
            }
        }
    }
}

/// Ready once something in `root` could not go on, however often it was begun
/// again.
async fn falls(root: &Scope) -> Stop {
    let fault = root.faulted().await;
    Stop::Faulted(format!("{} faulted: {}", fault.of, fault.why))
}

async fn keep(work: &Handle, mut description: Description) -> Result<(), Stop> {
    let mut told = Told::listen()?;
    if let Some(number) = description.status_fd {
        // It would be the reader it is told to miss.
        is_alone(number, End::Written)?;
    }
    let status = Status::open(description.status_fd)?;
    let prepared = Prepared::of(&mut description)?;
    let root = Scope::root(work.clone());

    // Nobody has been let in before the home is open, and until its file is
    // nothing has been written: whoever says stop is obeyed at once.
    let store = opening::store(
        description.home_id,
        description.folder.clone(),
        description.teller.clone(),
    );
    let mut store = There::begin(work, store);
    let (opened, mut lease) = tokio::select! {
        opened = store.ended() => opened??,
        () = told.stopped() => return Ok(()),
        () = status.reader_gone() => return Ok(()),
    };
    let (activation, generation) = (opened.activation(), opened.generation());

    // The lease is renewed from here on, whatever the home is at. One that is
    // told to stop before it is open has said nothing, and says nothing.
    let opening = opening::home(opened, description, prepared, root.clone());
    let mut opening = There::begin(work, opening);
    let opened = tokio::select! {
        opened = opening.ended() => opened.and_then(|home| home).map(Some),
        lost = renews(&mut lease) => return Err(lost),
        stalled = stalls(work, &root) => return Err(stalled),
        () = told.stopped() => Ok(None),
        () = status.reader_gone() => Ok(None),
    };
    let home = match opened {
        Ok(Some(home)) => home,
        unopened => {
            if unopened.is_ok() {
                opening.cut().await;
            }
            // Let go of, so that the next opening need not wait.
            let closing = root.clone();
            let deadline = Instant::now() + SETTLE_WITHIN;
            let closes = async move { closing.close(deadline).await };
            There::begin(work, closes).ended().await?;
            let _ = lease.release().await;
            return unopened.map(drop);
        }
    };
    status.ready(activation);

    let ended = tokio::select! {
        lost = renews(&mut lease) => return Err(lost),
        stalled = stalls(work, &root) => return Err(stalled),
        fault = falls(&root) => Err(fault),
        () = told.stopped() => Ok(()),
        // Whoever supervised the home is gone, and it does not go on alone.
        () = status.reader_gone() => Ok(()),
    };
    tokio::select! {
        // It writes nothing once the home is another's.
        lost = renews(&mut lease) => return Err(lost),
        stalled = stalls(work, &root) => return Err(stalled),
        closed = closes(work, home, &root, &mut told) => closed?,
    }
    lease
        .release()
        .await
        .map_err(|LeaseLost| Stop::Faulted("the lease was lost as the home closed".to_owned()))?;
    if ended.is_ok() {
        // Nothing a home does yet is due at a time.
        status.exit(None, generation);
    }
    ended
}

/// Closes the home: what was asked is answered, then what goes on by itself
/// ends, the last that began first. Told to stop once more, it waits for no
/// answer.
async fn closes(work: &Handle, home: Home, root: &Scope, told: &mut Told) -> Result<(), Stop> {
    let deadline = Instant::now() + DRAIN_WITHIN;
    let mut drains = There::begin(work, async move { home.drains(deadline).await });
    tokio::select! {
        drained = drains.ended() => drained?,
        () = told.stopped() => {}
    }
    drop(drains);
    let (root, deadline) = (root.clone(), Instant::now() + SETTLE_WITHIN);
    let closes = async move { root.close(deadline).await };
    let dropped = There::begin(work, closes).ended().await?;
    if !dropped.is_empty() {
        eprintln!("cyfrd: nobody knows what came of {}", dropped.join(", "));
    }
    Ok(())
}

#[cfg(test)]
#[path = "../tests/unit/serve.rs"]
mod tests;
