// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A teller inside a test, which is both its users and its upstream.

use std::net::SocketAddr;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use tokio::net::UnixStream;

use crate::folder::Folder;
use crate::policy::Policy;
use crate::teller::Teller;
use crate::{Config, Stop, process};

/// A teller that is handed its connections.
#[derive(Clone)]
pub struct Handed(Arc<Teller>);

impl Handed {
    /// The teller of the folder `dir`. It dials `upstream` in the place of
    /// the address a job pinned, and only after that one was judged: a
    /// test's own is one that is never dialed.
    pub fn open(dir: &Path, upstream: Option<SocketAddr>) -> Result<Self, Stop> {
        let mut teller = teller(dir)?;
        teller.upstream = upstream;
        Ok(Self(Arc::new(teller)))
    }

    /// Does the one job `stream` brings.
    pub async fn serve(&self, stream: UnixStream) {
        self.0.serve(stream).await;
    }

    /// Whether a key was read.
    pub fn is_warm(&self) -> bool {
        self.0.is_warm()
    }
}

fn teller(dir: &Path) -> Result<Teller, Stop> {
    let folder = Folder::open(dir, rustix::process::geteuid().as_raw())?;
    let policy = Policy::load(&folder)?;
    Ok(Teller::new(folder, policy))
}

/// `serve` for a home that is this very user, which `serve` refuses, and
/// with another idle time than its own.
pub async fn serve_oneself(config: &Config, idle: Duration) -> Result<(), Stop> {
    process::accept(config, teller(&config.dir)?, idle).await
}
