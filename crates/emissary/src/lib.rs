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
mod auth;
mod chat;
mod device;
pub mod io;
mod kernel;
mod link;
mod outbox;
mod places;
mod right;
pub mod routes;
mod serve;
mod shell;
mod site;
mod socket;
pub mod sync;
mod tables;
mod telemetry;
#[cfg(feature = "testkit")]
pub mod testkit;

use std::collections::BTreeSet;
use std::pin::pin;
use std::sync::Arc;
use std::time::{Duration, Instant};

use hyper::server::conn::http1;
use hyper::service::service_fn;
use hyper::{HeaderMap, Uri};
use opus::Opus;
use prima::chat::ChatBridge;
use prima::identity::grammar::Home as Address;
use prima::link::{CONTROL_HOST, private_host};
use prima::op::{Door, Reduces};
use prima::task::{Canceller, Tasks, Token};
use prima::{AcceptedIngress, Ingress, OpName, Refusal};
use sanctum::Sanctum;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::watch;

pub use places::{Place, Places};
pub use shell::{InvalidBundle, ShellBundle};
use site::{ANOTHER_HOST, HOST_UNSAID, Reached, SCHEME_UNSAID};
pub use site::{Dials, Site};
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

/// What the program that opens a home is built of, which whoever connects by
/// a socket is told first.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Release {
    /// The digest of the wire catalog (`contracts/vectors/catalog_digest.json`).
    /// Whoever was built of another sends the home nothing.
    pub catalog: &'static str,
    /// The home's version.
    pub version: &'static str,
}

/// What every part of Emissary answers with.
struct Home {
    release: Release,
    sanctum: Arc<Sanctum>,
    opus: Arc<Opus>,
    site: Site,
    tasks: Arc<dyn Tasks>,
    /// Cancelled once the home takes nothing new.
    closing: (Canceller, Token),
    /// How many connections and sockets are open, and chats carried.
    open: watch::Sender<usize>,
    /// What each session holds, each chat and each device.
    holders: places::Holders,
    /// Who holds something of the home's and has proven nothing.
    strangers: places::Strangers,
    /// How much was asked, and how long it took.
    counts: telemetry::Counts,
    /// The home's addresses at which a device was asked to sign in and left
    /// without an answer, one for each name and scheme: the port of one is
    /// whoever asks to say.
    unsigned: watch::Sender<Vec<Address>>,
    /// What the proxy in front left out of a request, so that it was answered
    /// nothing.
    unsaid: watch::Sender<BTreeSet<Unsaid>>,
}

/// What an operator's proxy has to pass on, and did not.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Unsaid {
    /// The host that a browser asked for.
    Host,
    /// Whether it came by `http` or by `https`.
    Scheme,
}

/// One connection, socket or chat, for as long as this is kept.
struct Opened(Arc<Home>);

impl Drop for Opened {
    fn drop(&mut self) {
        self.0.open.send_modify(|open| *open -= 1);
    }
}

impl Home {
    /// Whether something other than HTTP's door takes a call of `name`. One
    /// the catalog gives `door: http` is refused there and never dispatched:
    /// what it is answered would stand in a socket's first lane, and a system
    /// card behind it.
    fn is_called_by_a_socket(&self, name: &OpName) -> bool {
        let declared = self.sanctum.gate().catalog().operation(name);
        declared.is_none_or(|decl| decl.door != Door::Http)
    }

    /// Whether a call of `name` may be one that only takes authority away,
    /// which its operation declares. Whether this very one does is asked once
    /// it is there (`Gate::only_takes_away`). None that does is refused for
    /// want of an ordinary place: whoever holds all there are of a session
    /// would keep it so.
    fn may_take_away(&self, name: &OpName) -> bool {
        let declared = self.sanctum.gate().catalog().operation(name);
        declared.is_some_and(|decl| decl.reduces_authority != Reduces::No)
    }

    /// A device was asked to sign in at `address`, and left.
    fn is_left_unsigned(&self, address: &Address) {
        let place = |it: &Address| (it.as_str().starts_with("https:"), it.host().to_owned());
        self.unsigned.send_if_modified(|known| {
            let is_new = !known.iter().any(|it| place(it) == place(address));
            if is_new {
                known.push(address.clone());
            }
            is_new
        });
    }

    /// Where a request that came in by `ingress` was made to, and why it is
    /// answered nothing where that is no name of this home's there or a proxy does
    /// not say by which scheme. What comes through the link is for the
    /// name the home has by its own key, and the link service's own channel,
    /// which `is_control`, for the one it calls any home by: it does not know
    /// this one's.
    async fn reached(
        &self,
        ingress: Ingress,
        is_control: bool,
        target: &Uri,
        headers: &HeaderMap,
    ) -> Result<Reached, Refusal> {
        let own = match ingress {
            Ingress::Tunnel if is_control => Some(CONTROL_HOST.to_owned()),
            Ingress::Tunnel => {
                let home_key = self.sanctum.home_proof().home_key().await;
                Some(private_host(&home_key.map_err(|_| ANOTHER_HOST)?))
            }
            Ingress::Loopback | Ingress::Proxy | Ingress::HomeSocket => None,
        };
        let reached = self.site.reached(ingress, own.as_deref(), target, headers);
        let unsaid = match &reached {
            Err(why) if *why == HOST_UNSAID => Some(Unsaid::Host),
            Err(why) if *why == SCHEME_UNSAID => Some(Unsaid::Scheme),
            Ok(_) | Err(_) => None,
        };
        if let Some(unsaid) = unsaid {
            self.unsaid.send_if_modified(|known| known.insert(unsaid));
        }
        reached
    }

    fn closing(&self) -> Token {
        self.closing.1.clone()
    }

    fn opened(self: &Arc<Self>) -> Opened {
        self.open.send_modify(|open| *open += 1);
        Opened(self.clone())
    }
}

pub struct Emissary {
    home: Arc<Home>,
    chat: Arc<chat::Gateway>,
}

impl Emissary {
    pub fn new(
        sanctum: Arc<Sanctum>,
        opus: Arc<Opus>,
        bridges: Vec<Box<dyn ChatBridge>>,
        tasks: Arc<dyn Tasks>,
        site: Site,
        release: Release,
    ) -> Self {
        let of_a_peer = site.of_a_peer;
        let home = Arc::new(Home {
            release,
            sanctum,
            opus,
            site,
            tasks,
            closing: Token::new(),
            open: watch::Sender::new(0),
            holders: places::Holders::of(of_a_peer),
            strangers: places::Strangers::of(of_a_peer),
            counts: telemetry::Counts::default(),
            unsigned: watch::Sender::default(),
            unsaid: watch::Sender::default(),
        });
        let chat = Arc::new(chat::Gateway::new(home.clone(), bridges));
        Self { home, chat }
    }

    /// Answers whatever comes over one connection, until it closes.
    pub async fn serve<C: AsyncConn>(&self, accepted: AcceptedIngress<C>) {
        let (home, chat, closing) = (&self.home, &self.chat, self.home.closing());
        if closing.is_cancelled() {
            return;
        }
        let _one = home.opened();
        let (ingress, peer) = (accepted.ingress(), *accepted.peer());
        let answers =
            service_fn(|request| serve::request::<C>((home, chat), (ingress, peer), request));
        let connection = http1::Builder::new()
            .timer(io::Clock)
            .header_read_timeout(HEAD_WITHIN)
            .max_buf_size(MAX_HEAD_BYTES)
            .serve_connection(io::Io(io::Taking::of(accepted.into_connection())), answers)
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

    /// How many connections and sockets are open, and chats carried, as it
    /// changes: whoever closes the home's listeners sees when the last of
    /// what they accepted is gone.
    pub fn open_connections(&self) -> watch::Receiver<usize> {
        self.home.open.subscribe()
    }

    /// The addresses at which a device was asked to sign in here and left
    /// without an answer, one for each name and scheme, as they come to be
    /// known: a device signs for the address its person gave it alone, so what
    /// stands in front of the home may be telling it another.
    pub fn unsigned(&self) -> watch::Receiver<Vec<Address>> {
        self.home.unsigned.subscribe()
    }

    /// What the proxy in front left out of whatever it brought since this opening
    /// began, for which nobody was answered.
    pub fn unsaid(&self) -> watch::Receiver<BTreeSet<Unsaid>> {
        self.home.unsaid.subscribe()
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
