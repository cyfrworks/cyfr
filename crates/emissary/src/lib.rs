// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every protocol by which anything outside a home reaches it.
//!
//! Emissary reads what came and says who presented what. Sanctum decides,
//! and whoever owns the name answers: Emissary calls every domain by name
//! and holds none of the ones that are not its own business.
#![forbid(unsafe_code)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("emissary's `testkit` feature is for tests: a release build must not enable it");

mod asking;
mod chat;
pub mod io;
mod kernel;
mod outbox;
mod router;
pub mod routes;
mod serve;
mod shell;
mod site;
mod socket;
pub mod sync;
mod tables;
#[cfg(feature = "testkit")]
pub mod testkit;

use std::collections::BTreeMap;
use std::pin::pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use compendium::Compendium;
use hyper::server::conn::http1;
use hyper::service::service_fn;
use opus::Opus;
use prima::AcceptedIngress;
use prima::chat::ChatBridge;
use prima::task::{Canceller, Tasks, Token};
use sanctum::Sanctum;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::watch;

use asking::Holder;
pub use shell::{InvalidBundle, ShellBundle};
pub use site::Site;
pub use socket::MAX_SYNC_FRAME_BYTES;

/// Emissary's table, for `Store::open`.
pub const DOMAIN: arca::DomainSpec = arca::DomainSpec::of::<tables::EmissaryTables>();

/// How long the head of a request may take to come, and how long a
/// connection may wait for its next one.
const HEAD_WITHIN: Duration = Duration::from_secs(60);
/// The most a request's head spans.
const MAX_HEAD_BYTES: usize = 64 * 1024;

/// A connection a listener accepted.
pub trait AsyncConn: AsyncRead + AsyncWrite + Send + Unpin + 'static {}

impl<C: AsyncRead + AsyncWrite + Send + Unpin + 'static> AsyncConn for C {}

/// What every part of Emissary answers with.
struct Home {
    sanctum: Arc<Sanctum>,
    compendium: Arc<Compendium>,
    opus: Arc<Opus>,
    site: Site,
    tasks: Arc<dyn Tasks>,
    /// Cancelled once the home takes nothing new.
    closing: (Canceller, Token),
    /// How many connections and sockets are open, and chats carried.
    open: watch::Sender<usize>,
    /// How many sockets each session has, and each chat.
    sockets: Mutex<BTreeMap<Holder, usize>>,
}

/// One connection, socket or chat, for as long as this is kept.
struct Opened(Arc<Home>);

impl Drop for Opened {
    fn drop(&mut self) {
        self.0.open.send_modify(|open| *open -= 1);
    }
}

impl Home {
    fn closing(&self) -> Token {
        self.closing.1.clone()
    }

    fn opened(self: &Arc<Self>) -> Opened {
        self.open.send_modify(|open| *open += 1);
        Opened(self.clone())
    }

    fn sockets(&self) -> MutexGuard<'_, BTreeMap<Holder, usize>> {
        self.sockets.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

pub struct Emissary {
    home: Arc<Home>,
    chat: Arc<chat::Gateway>,
}

impl Emissary {
    pub fn new(
        sanctum: Arc<Sanctum>,
        compendium: Arc<Compendium>,
        opus: Arc<Opus>,
        bridges: Vec<Box<dyn ChatBridge>>,
        tasks: Arc<dyn Tasks>,
        site: Site,
    ) -> Self {
        let home = Arc::new(Home {
            sanctum,
            compendium,
            opus,
            site,
            tasks,
            closing: Token::new(),
            open: watch::Sender::new(0),
            sockets: Mutex::default(),
        });
        let chat = Arc::new(chat::Gateway::new(home.clone(), bridges));
        Self { home, chat }
    }

    /// Answers whatever comes over one connection, until it closes.
    pub async fn serve<C: AsyncConn>(&self, accepted: AcceptedIngress<C>) {
        let (home, closing) = (&self.home, self.home.closing());
        if closing.is_cancelled() {
            return;
        }
        let _one = home.opened();
        let (ingress, peer) = (accepted.ingress(), *accepted.peer());
        let answers = service_fn(|request| serve::request::<C>(home, (ingress, peer), request));
        let connection = http1::Builder::new()
            .timer(io::Clock)
            .header_read_timeout(HEAD_WITHIN)
            .max_buf_size(MAX_HEAD_BYTES)
            .serve_connection(io::Io(accepted.into_connection()), answers)
            .with_upgrades();
        let mut connection = pin!(connection);
        // How a connection ends is for whoever was at the other end of it.
        let ended = tokio::select! {
            ended = &mut connection => Some(ended),
            () = closing.cancelled() => None,
        };
        if ended.is_none() {
            // What was asked is answered, and nothing more is taken.
            connection.as_mut().graceful_shutdown();
            let _ = connection.await;
        }
    }

    /// Carries every paired chat, until the home takes nothing new. `cyfrd`
    /// runs it as one long-lived task, beside `serve`'s one for each
    /// connection.
    pub async fn run_chat(&self) {
        self.chat.clone().run().await;
    }

    /// Takes nothing new, and ends by `deadline` what is open. A kernel whose
    /// socket is closed so comes back to whatever opens the home next.
    pub async fn drain(&self, deadline: Instant) {
        self.home.closing.0.cancel();
        let mut open = self.home.open.subscribe();
        let all = open.wait_for(|open| *open == 0);
        // Whatever is left by then ends with its scope.
        let _ = tokio::time::timeout_at(deadline.into(), all).await;
    }
}
