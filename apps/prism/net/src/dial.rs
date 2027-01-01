// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A connection to one place: in the clear on this computer alone, by a home's
//! private link through `cyfr-dial`, which seals it, and over TLS to any other,
//! which has to be who it says it is by whom the system trusts.

use std::future::poll_fn;
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::{Arc, Mutex};
use std::task::Poll;
use std::time::Duration;

use hyper::Uri;
use prism_host::by_link::ByLink;
use prism_host::prima::identity::grammar::Home;
use prism_host::prima::net::{Reach, Verdict, is_this_computer, judge};
use prism_host::prima::task::BoxFuture;
use prism_host::routes::Route;
use prism_host::transport;
use rustls::ClientConfig;
use rustls::client::danger::ServerCertVerifier;
use rustls::crypto::{CryptoProvider, aws_lc_rs};
use rustls::pki_types::ServerName;
use rustls_platform_verifier::Verifier;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::net::{TcpStream, lookup_host};
use tokio::time::{sleep, timeout};
use tokio_rustls::TlsConnector;

use crate::http::held;
use crate::link::Dialer;

/// How long a connection may take to be made.
const CONNECTED_WITHIN: Duration = Duration::from_secs(10);

/// How long one address of a place has to answer before the next is tried
/// beside it (RFC 8305).
const NEXT_AFTER: Duration = Duration::from_millis(250);

pub(crate) trait Carries: AsyncRead + AsyncWrite + Send + Unpin {}

impl<T: AsyncRead + AsyncWrite + Send + Unpin> Carries for T {}

pub(crate) type Stream = Box<dyn Carries>;

/// Why there is nobody to speak with at a place.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Unmet {
    /// Nobody answers, or not with what was asked for.
    Silent,
    /// Somebody does whom nobody the system trusts vouches for.
    Untrusted,
    /// This computer does not reach the relay of the link that leads there.
    Unrelayed,
    /// Somebody does who knows nothing of homes.
    NoHome,
    /// Somebody does who does not show that it is this home, or one.
    Another,
    /// The home speaks nothing that this app still does.
    TooOld,
}

impl Unmet {
    /// What the host is told of it beside that there is nobody.
    pub(crate) fn told(self) -> Option<transport::Unmet> {
        match self {
            Self::Silent => None,
            Self::Untrusted => Some(transport::Unmet::Untrusted),
            Self::Unrelayed => Some(transport::Unmet::Unrelayed),
            Self::NoHome => Some(transport::Unmet::NoHome),
            Self::Another => Some(transport::Unmet::Another),
            Self::TooOld => Some(transport::Unmet::TooOld),
        }
    }
}

impl From<io::Error> for Unmet {
    fn from(why: io::Error) -> Self {
        let tls = why.get_ref().and_then(|it| it.downcast_ref());
        match tls {
            Some(rustls::Error::InvalidCertificate(_) | rustls::Error::NoCertificatesPresented) => {
                Self::Untrusted
            }
            _ => Self::Silent,
        }
    }
}

/// Where somebody is reached.
pub(crate) struct Place {
    /// As a page there says where it is.
    pub(crate) origin: String,
    /// The host, and its port where that is not the scheme's own.
    pub(crate) authority: String,
    pub(crate) host: String,
    /// The address of the home that is there.
    pub(crate) home: Home,
    by: By,
}

/// How a place is gone to.
enum By {
    Address {
        port: u16,
        /// Who has to be there. None on this computer, where nobody says.
        name: Option<ServerName<'static>>,
        /// Whether the home alone told of it.
        is_told: bool,
    },
    Link(Box<Dialer>),
}

impl Place {
    /// None for a place in the clear that is not this computer. Where the home
    /// alone told of it, it leads to none of the addresses that nobody is sent to
    /// (`net::judge`).
    pub(crate) fn of(home: &Home, is_told: bool) -> Option<Self> {
        let url: Uri = home.as_str().parse().ok()?;
        let is_secure = url.scheme_str() == Some("https");
        let name = if is_secure {
            Some(ServerName::try_from(home.host().to_owned()).ok()?)
        } else if is_this_computer(home.host()) {
            None
        } else {
            return None;
        };
        let port = url.port_u16().unwrap_or(if is_secure { 443 } else { 80 });
        Self::by(
            home,
            By::Address {
                port,
                name,
                is_told,
            },
        )
    }

    /// A home to which its link leads.
    pub(crate) fn through(home: &Home, dialer: Dialer) -> Option<Self> {
        Self::by(home, By::Link(Box::new(dialer)))
    }

    fn by(home: &Home, by: By) -> Option<Self> {
        let url: Uri = home.as_str().parse().ok()?;
        Some(Self {
            origin: home.as_str().to_owned(),
            authority: url.authority()?.as_str().to_owned(),
            host: home.host().to_owned(),
            home: home.clone(),
            by,
        })
    }

    /// The link by which it is gone to, where it is by one.
    pub(crate) fn link(&self) -> Option<&ByLink> {
        match &self.by {
            By::Link(dialer) => Some(&dialer.by),
            By::Address { .. } => None,
        }
    }

    /// Whether it is where `route` leads, and by that way.
    pub(crate) fn is_by(&self, route: &Route) -> bool {
        match (&self.by, route) {
            (By::Link(dialer), Route::Link(by)) => dialer.by == *by,
            (By::Address { is_told, .. }, Route::Address { home, is_told: of }) => {
                self.home == *home && is_told == of
            }
            (_, _) => false,
        }
    }

    /// Every address of the place. A name of this computer's own is asked of
    /// nobody (RFC 6761).
    async fn addresses(&self, port: u16, is_told: bool) -> io::Result<Vec<SocketAddr>> {
        if self.host == "localhost" || self.host.ends_with(".localhost") {
            let own = [Ipv4Addr::LOCALHOST.into(), Ipv6Addr::LOCALHOST.into()];
            return Ok(own.map(|ip| SocketAddr::new(ip, port)).to_vec());
        }
        let found = lookup_host((self.host.as_str(), port)).await?;
        Ok(found.filter(|it| !is_told || is_gone_to(it.ip())).collect())
    }

    /// A connection to it, by `tls` where it is over that. There is none where
    /// the system trusts nobody.
    pub(crate) async fn dials(&self, tls: Option<TlsConnector>) -> Result<Stream, Unmet> {
        let (port, name, is_told) = match &self.by {
            By::Address {
                port,
                name,
                is_told,
            } => (*port, name, *is_told),
            By::Link(dialer) => return dialer.dials().await,
        };
        let dials = async {
            let stream = first(self.addresses(port, is_told).await?).await?;
            stream.set_nodelay(true)?;
            Ok::<Stream, Unmet>(match (name, tls) {
                (None, _) => Box::new(stream),
                (Some(name), Some(tls)) => Box::new(tls.connect(name.clone(), stream).await?),
                (Some(_), None) => return Err(Unmet::Untrusted),
            })
        };
        let dialed = timeout(CONNECTED_WITHIN, dials).await;
        dialed.unwrap_or(Err(Unmet::Silent))
    }

    pub(crate) fn is_secure(&self) -> bool {
        matches!(self.by, By::Address { name: Some(_), .. })
    }
}

/// Whether a device goes to this address because a home told it a name that
/// leads there. Many have a name lead into their own house, and there its
/// certificate holds.
pub(crate) fn is_gone_to(address: IpAddr) -> bool {
    let reach = Reach {
        own: &[],
        private_host: true,
    };
    !matches!(judge(address, reach), Verdict::Refused(_))
}

/// The addresses of both families in turn, as each has them.
pub(crate) fn in_turn(addresses: Vec<SocketAddr>) -> Vec<SocketAddr> {
    let first_is_v6 = addresses.first().is_some_and(SocketAddr::is_ipv6);
    let (one, other): (Vec<_>, Vec<_>) = addresses
        .into_iter()
        .partition(|it| it.is_ipv6() == first_is_v6);
    let (mut one, mut other) = (one.into_iter(), other.into_iter());
    let mut all = Vec::new();
    loop {
        let (next, after) = (one.next(), other.next());
        if next.is_none() && after.is_none() {
            return all;
        }
        all.extend(next.into_iter().chain(after));
    }
}

/// The first connection there is to one of `addresses`. Each is tried beside
/// the ones before it once they have not answered at once: an address that
/// leads nowhere holds up nothing.
pub(crate) async fn first(addresses: Vec<SocketAddr>) -> io::Result<TcpStream> {
    let mut left = in_turn(addresses).into_iter();
    let mut tries: Vec<BoxFuture<'static, io::Result<TcpStream>>> = Vec::new();
    loop {
        if let Some(next) = left.next() {
            tries.push(Box::pin(TcpStream::connect(next)));
        } else if tries.is_empty() {
            return Err(io::ErrorKind::HostUnreachable.into());
        }
        let next = async {
            if left.len() == 0 {
                std::future::pending().await
            } else {
                sleep(NEXT_AFTER).await;
            }
        };
        // One that connected, or none once one of them did not.
        let answers = poll_fn(|cx| {
            let before = tries.len();
            let mut came = None;
            tries.retain_mut(|it| match it.as_mut().poll(cx) {
                Poll::Pending => true,
                Poll::Ready(stream) => {
                    came = came.take().or(stream.ok());
                    false
                }
            });
            if came.is_some() || tries.len() < before {
                Poll::Ready(came)
            } else {
                Poll::Pending
            }
        });
        tokio::select! {
            came = answers => if let Some(stream) = came {
                return Ok(stream);
            },
            () = next => {}
        }
    }
}

/// What says who somebody is, for whoever trusts it.
type Vouches = Arc<dyn ServerCertVerifier>;

/// Whom the system trusts to say who somebody is, as its browser does.
pub(crate) struct Trust {
    provider: Arc<CryptoProvider>,
    /// Reads whom the system trusts now.
    reads: Box<dyn Fn(Arc<CryptoProvider>) -> Option<Vouches> + Send + Sync>,
    /// Whom it trusted as it was read last.
    held: Mutex<Option<Vouches>>,
}

impl Trust {
    pub(crate) fn of_the_system() -> Self {
        Self::by(|provider| match Verifier::new(provider) {
            Ok(verifier) => Some(Arc::new(verifier)),
            Err(_) => None,
        })
    }

    pub(crate) fn by(
        reads: impl Fn(Arc<CryptoProvider>) -> Option<Vouches> + Send + Sync + 'static,
    ) -> Self {
        Self {
            provider: Arc::new(aws_lc_rs::default_provider()),
            reads: Box::new(reads),
            held: Mutex::default(),
        }
    }

    /// Has it read again: a person who was told that nobody vouches for their
    /// home may have the system trust whoever does.
    pub(crate) fn begins_anew(&self) {
        *held(&self.held) = None;
    }

    fn verifier(&self) -> Option<Vouches> {
        let mut held = held(&self.held);
        if held.is_none() {
            *held = (self.reads)(self.provider.clone());
        }
        held.clone()
    }

    /// What goes to one place by TLS. What one remembers of that place, to
    /// come back to it sooner, is no other's.
    pub(crate) fn connector(&self) -> Option<TlsConnector> {
        let config = ClientConfig::builder_with_provider(self.provider.clone());
        let config = config.with_safe_default_protocol_versions().ok()?;
        let config = config
            .dangerous()
            .with_custom_certificate_verifier(self.verifier()?);
        let mut config = config.with_no_client_auth();
        config.alpn_protocols = vec![b"http/1.1".to_vec()];
        Some(TlsConnector::from(Arc::new(config)))
    }
}
