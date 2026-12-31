// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The process itself: what it gives up before it reads anything, what a
//! panic says, and who tells it to stop.

use rustix::process::{DumpableBehavior, Resource, Rlimit};
use tokio::signal::unix::{Signal, SignalKind, signal};

use crate::opening::Stop;

/// Before anything is read: no memory of this process goes to a file or to
/// another process of its user, and nothing it could start would hold more
/// rights. A core limit of 0 still hands a core to a handler; 1 does not.
///
/// It opens as many files as the system lets it: what a process begins with
/// may be fewer than a home has connections, its teller's among them.
pub(crate) fn harden() -> Result<(), Stop> {
    let core = Rlimit {
        current: Some(1),
        maximum: Some(1),
    };
    let failed = |what: &'static str| move |why| Stop::Faulted(format!("{what}: {why}"));
    rustix::process::setrlimit(Resource::Core, core).map_err(failed("limiting cores"))?;
    let files = rustix::process::getrlimit(Resource::Nofile);
    let files = Rlimit {
        current: files.maximum,
        ..files
    };
    // One that may not say so goes on with what it has.
    let _ = rustix::process::setrlimit(Resource::Nofile, files);
    rustix::process::set_dumpable_behavior(DumpableBehavior::NotDumpable)
        .map_err(failed("refusing dumps"))?;
    rustix::thread::set_no_new_privs(true).map_err(failed("refusing privileges"))
}

/// A panic ends its task and says where it was. What it was told may be
/// somebody's words, and is not said.
pub(crate) fn say_where_a_panic_was() {
    std::panic::set_hook(Box::new(|panic| {
        if let Some(place) = panic.location() {
            eprintln!("cyfrd: panicked at {place}");
        }
    }));
}

/// Whoever started this process telling it to stop.
pub(crate) struct Told {
    terminate: Signal,
    interrupt: Signal,
}

impl Told {
    pub(crate) fn listen() -> Result<Self, Stop> {
        let listen = |kind| {
            signal(kind).map_err(|why| Stop::Faulted(format!("listening for a signal: {why}")))
        };
        Ok(Self {
            terminate: listen(SignalKind::terminate())?,
            interrupt: listen(SignalKind::interrupt())?,
        })
    }

    /// Ready each time it is told.
    pub(crate) async fn stopped(&mut self) {
        tokio::select! {
            _ = self.terminate.recv() => {}
            _ = self.interrupt.recv() => {}
        }
    }
}
