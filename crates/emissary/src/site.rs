// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a home is reached, and which requests a browser made from the home's
//! own address.
//!
//! A browser attaches a cookie to whatever asks for one, so what a cookie
//! lets in has to say where it was asked from, and be the home's own page.
//! A token is attached by whoever holds it, and has nothing to say.

use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use hyper::header::{AUTHORIZATION, COOKIE, HOST, HeaderName, HeaderValue, ORIGIN};
use hyper::{HeaderMap, Uri};
use prima::link::{LinkSecret, PEER_HEADER, PeerKey, SECRET_HEADER};
use prima::net::is_this_computer;
use prima::secret::Secret;
use prima::task::BoxFuture;
use prima::{Class, Ingress, Peer, Reason, Refusal, Stage};
use sanctum::{Addresses, Client, SessionToken};

use crate::AsyncConn;
use crate::shell::ShellBundle;

/// Opens a connection for a chat's socket, where a platform made the address
/// for that one alone (`prima::chat::SocketRequest::Alone`). It goes out with
/// no credential: whatever takes one is the teller's to open.
pub trait Dials: Send + Sync {
    /// A connection over TLS to `address`, once whoever is there showed that
    /// they are `host`.
    fn dial<'a>(
        &'a self,
        host: &'a str,
        address: SocketAddr,
    ) -> BoxFuture<'a, Result<Box<dyn AsyncConn>, Refusal>>;
}

/// What a home is told of how it is reached, of what it shows there, and of
/// how it reaches whoever its people have to do with.
pub struct Site {
    /// The names it answers to on each listener. A request for any other is
    /// somebody else's. None is said of the tunnel's: the home knows itself what
    /// it is called there.
    pub hosts: Vec<(Ingress, Vec<String>)>,
    /// The port that the proxy's listener is at. Whoever is at the computer itself
    /// comes by the same one there, and an operator's proxy is given another to
    /// go to (`apps/codex/internal/access/home.go`, `published`).
    pub own_port: Option<u16>,
    /// The most connections each listener takes of one peer: behind a proxy,
    /// of everyone.
    pub of_a_peer: usize,
    /// What the link service opens its control channel with. None for a home
    /// the link is off for: nothing opens one there.
    pub link_secret: Option<LinkSecret>,
    /// The account directory's address, which the kernel document names.
    pub directory: String,
    /// The screen's files, or none for a home that has no screen.
    pub shell: Option<ShellBundle>,
    /// Where a chat platform or an account's provider is dialed.
    pub addresses: Arc<dyn Addresses>,
    /// What dials a chat platform for a socket. The gateway alone asks it.
    pub dials: Arc<dyn Dials>,
}

pub(crate) const ANOTHER_HOST: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("another_host"),
    "There is no CYFR at this address.",
)
.at(Stage::Surface);
/// Said to whoever comes through a proxy that does not say by which scheme. It
/// is for whoever runs that.
pub(crate) const SCHEME_UNSAID: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("scheme_unsaid"),
    "The proxy in front of this CYFR has to say in X-Forwarded-Proto, exactly once, whether the \
     browser came by http or https. CYFR rejects every request without it. The lines for your \
     proxy are in CYFR's README, under “Your own proxy”.",
)
.at(Stage::Surface);
/// Said to whoever comes through a proxy that writes where it goes to as the host
/// they asked for, as nginx does until it is told otherwise.
pub(crate) const HOST_UNSAID: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("host_unsaid"),
    "CYFR can't be opened at this port. If you came through a proxy, it doesn't pass on the \
     Host the browser asked for, and CYFR rejects every such request: nginx needs \
     “proxy_set_header Host $http_host”. The lines for your proxy are in CYFR's README, under \
     “Your own proxy”.",
)
.at(Stage::Surface);
pub(crate) const ANOTHER_ORIGIN: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("another_origin"),
    "This request didn't come from this CYFR's own page.",
)
.at(Stage::Surface);

const FORWARDED_FOR: HeaderName = HeaderName::from_static("x-forwarded-for");
const FORWARDED_PROTO: HeaderName = HeaderName::from_static("x-forwarded-proto");

/// The scheme that a proxy `said` a browser came by. Some call it by a
/// WebSocket's own name where it came for one.
fn scheme_of(said: &str) -> Option<&'static str> {
    match said {
        "https" | "wss" => Some("https"),
        "http" | "ws" => Some("http"),
        _ => None,
    }
}

/// The one value of `name`, none where there is none, and an error where
/// there are more or it is no text.
pub(crate) fn only<'h>(headers: &'h HeaderMap, name: &HeaderName) -> Result<Option<&'h str>, ()> {
    let mut values = headers.get_all(name).iter();
    match (values.next(), values.next()) {
        (None, _) => Ok(None),
        (Some(value), None) => value.to_str().map(Some).map_err(drop),
        (Some(_), Some(_)) => Err(()),
    }
}

/// Where whoever sent a request is, for their tries to be counted by: at the
/// other end of the connection, or where the proxy or the hosting daemon
/// there says. Each says the last address, and any before it was the
/// sender's own to write.
pub(crate) fn client(ingress: Ingress, peer: Peer, headers: &HeaderMap) -> Client {
    // What the link service passes on is counted by the installation it is
    // for: its own address is the same for all of them.
    if let (Ingress::Tunnel, Some(through)) = (ingress, self::peer(headers)) {
        return Client::Peer(through);
    }
    let said = match ingress {
        Ingress::Proxy | Ingress::HomeSocket => headers.get_all(&FORWARDED_FOR).iter().next_back(),
        Ingress::Loopback | Ingress::Tunnel => None,
    };
    let last = said.and_then(|it| it.to_str().ok()?.rsplit(',').next()?.trim().parse().ok());
    last.map_or(Client::from(peer), Client::Address)
}

const LINK_SECRET: HeaderName = HeaderName::from_static(SECRET_HEADER);
const LINK_PEER: HeaderName = HeaderName::from_static(PEER_HEADER);

/// The one peer a request the link service passed on names, or none when it
/// names none, two, or what is no tunnel key.
pub(crate) fn peer(headers: &HeaderMap) -> Option<PeerKey> {
    PeerKey::parse(only(headers, &LINK_PEER).ok()??)
}

/// The address one request was made to, as far as its listener believes its
/// head.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Reached {
    /// The home's name there, with its port where the browser said one.
    host: String,
    /// The scheme the browser used, where the listener is told.
    scheme: Option<&'static str>,
}

impl Site {
    /// Whether the proxy's listener has a name that an operator's proxy serves,
    /// beside the computer's own.
    fn is_behind_a_proxy(&self) -> bool {
        let mut of_it = self.hosts.iter().filter(|(by, _)| *by == Ingress::Proxy);
        of_it.any(|(_, names)| names.iter().any(|name| !is_this_computer(name)))
    }

    /// Whether a request is the link service's own, for its control
    /// channel: it carries the link's secret once, and names no peer.
    pub(crate) fn is_link_service(&self, headers: &HeaderMap) -> bool {
        let presented = only(headers, &LINK_SECRET).ok().flatten();
        let is_secret = |secret: &LinkSecret| presented.is_some_and(|it| secret.is(it));
        !headers.contains_key(LINK_PEER) && self.link_secret.as_ref().is_some_and(is_secret)
    }

    /// Where a request that came in by `ingress` was made to. It is another
    /// host's where that is not a name of this home on that listener: the `own`
    /// one that it has there, or one that it was told. At a name that a proxy
    /// serves, the proxy has to say by which scheme: one that does not would
    /// bring whoever writes the computer's own name there as if they sat at it.
    pub(crate) fn reached(
        &self,
        ingress: Ingress,
        own: Option<&str>,
        target: &Uri,
        headers: &HeaderMap,
    ) -> Result<Reached, Refusal> {
        // A target that names a host of its own would be a second one.
        if target.authority().is_some() {
            return Err(ANOTHER_HOST);
        }
        let host = only(headers, &HOST).ok().flatten().ok_or(ANOTHER_HOST)?;
        let host = host.to_ascii_lowercase();
        let (name, port) = match host.split_once(':') {
            None => (host.as_str(), None),
            Some((name, port)) => (name, Some(port)),
        };
        let port = port.map(str::parse::<u16>).transpose();
        let port = port.map_err(|_| ANOTHER_HOST)?;
        let told = || {
            let mut of_it = self.hosts.iter().filter(|(by, _)| *by == ingress);
            of_it.any(|(_, names)| names.iter().any(|it| it == name))
        };
        if !own.map_or_else(told, |own| own == name) {
            return Err(ANOTHER_HOST);
        }
        // Whoever is at the computer itself comes to its own names with nothing
        // between, and by the port that is its own there. What a proxy passed on
        // came from elsewhere, whatever name its sender wrote, or the proxy itself.
        let is_passed_on =
            headers.contains_key(FORWARDED_FOR) || headers.contains_key(FORWARDED_PROTO);
        let is_proxied = ingress == Ingress::Proxy && !is_this_computer(name);
        if ingress == Ingress::Proxy && !is_proxied {
            let is_own = self.own_port == Some(port.unwrap_or(80));
            if !is_own && self.is_behind_a_proxy() {
                return Err(HOST_UNSAID);
            }
            if is_passed_on {
                return Err(ANOTHER_HOST);
            }
        }
        // The proxy in front of the home, and the hosting daemon, remove
        // whatever the outside said and say the scheme themselves, as they
        // say where a request is from. Nobody else is believed about it.
        let scheme = match ingress {
            Ingress::Proxy | Ingress::HomeSocket => match only(headers, &FORWARDED_PROTO) {
                Ok(None) if !is_proxied => None,
                said => {
                    let unsaid = if is_proxied {
                        SCHEME_UNSAID
                    } else {
                        ANOTHER_HOST
                    };
                    let said = said.ok().flatten().and_then(scheme_of);
                    Some(said.ok_or(unsaid)?)
                }
            },
            Ingress::Loopback | Ingress::Tunnel => None,
        };
        Ok(Reached { host, scheme })
    }
}

impl Reached {
    /// The home's own address, for a policy to name. A policy that names
    /// `http` holds for the same address under `https` too, and not the
    /// other way around.
    pub(crate) fn address(&self) -> String {
        format!("{}://{}", self.scheme.unwrap_or("http"), self.host)
    }

    /// Whether a browser is told to come here by TLS alone from now on. It
    /// is where it came so, and never of this machine itself: what it was
    /// told there would hold for every port of it.
    pub(crate) fn keeps_to_tls(&self) -> bool {
        let end = self.host.rfind(']').map_or(0, |at| at + 1);
        let port = self.host[end..].find(':').map(|at| end + at);
        let name = &self.host[..port.unwrap_or(self.host.len())];
        self.scheme == Some("https") && !is_this_computer(name)
    }

    /// The origin a request says it was made from: the home's own, none
    /// where it says nothing, and refused where it is any other.
    pub(crate) fn origin(&self, headers: &HeaderMap) -> Result<Option<String>, Refusal> {
        let Some(origin) = only(headers, &ORIGIN).map_err(|()| ANOTHER_ORIGIN)? else {
            return Ok(None);
        };
        let (scheme, host) = origin.split_once("://").ok_or(ANOTHER_ORIGIN)?;
        let own = match self.scheme {
            Some(own) => scheme == own,
            None => matches!(scheme, "http" | "https"),
        };
        if own && host == self.host {
            Ok(Some(origin.to_owned()))
        } else {
            Err(ANOTHER_ORIGIN)
        }
    }
}

/// The session cookie at an address without TLS, and at one with it. The
/// second name is one no page of another host or path can set.
const COOKIE_NAME: &str = "cyfr_session";
const SECURE_COOKIE_NAME: &str = "__Host-cyfr_session";

/// What a request presents to be let in by. Only one thing of it is looked
/// at, so that neither lends the other its rights.
pub(crate) enum Presented {
    /// The token a chat calls with, in an `Authorization` header. It needs no
    /// page, and a cookie beside it is not read.
    Token(Secret<String>),
    /// A session's token, in a cookie, and which of the home's own pages has
    /// it.
    Session(SessionToken, String),
    /// Nothing, or what is neither of these by its look.
    Nothing,
}

/// Each cookie `headers` carry, by its name.
fn cookies(headers: &HeaderMap) -> impl Iterator<Item = (&str, &str)> {
    let values = headers
        .get_all(COOKIE)
        .iter()
        .filter_map(|it| it.to_str().ok());
    let pairs = values.flat_map(|value| value.split(';'));
    pairs.filter_map(|pair| pair.trim().split_once('='))
}

impl Presented {
    /// The page a session's cookie came from.
    pub(crate) fn page(&self) -> Option<&str> {
        match self {
            Self::Session(_, origin) => Some(origin),
            Self::Token(_) | Self::Nothing => None,
        }
    }

    /// What a request that was made to `reached` presents. One that says it
    /// was made from any other page than the home's own is refused, whatever
    /// it presents, and so is a cookie from what says nothing of it.
    pub(crate) fn of(reached: &Reached, headers: &HeaderMap) -> Result<Self, Refusal> {
        let origin = reached.origin(headers)?;
        if headers.contains_key(AUTHORIZATION) {
            return Ok(bearer(headers).map_or(Self::Nothing, Self::Token));
        }
        let ours = |(name, _): (&str, &str)| name == COOKIE_NAME || name == SECURE_COOKIE_NAME;
        if !cookies(headers).any(ours) {
            return Ok(Self::Nothing);
        }
        let origin = origin.ok_or(ANOTHER_ORIGIN)?;
        let token = session_token(headers, &origin);
        Ok(token.map_or(Self::Nothing, |token| Self::Session(token, origin)))
    }
}

/// The token whoever bears it presents, if there is exactly one.
fn bearer(headers: &HeaderMap) -> Option<Secret<String>> {
    let (scheme, token) = only(headers, &AUTHORIZATION).ok()??.split_once(' ')?;
    let token = token.trim_matches(' ');
    let borne = scheme.eq_ignore_ascii_case("bearer") && !token.is_empty();
    borne.then(|| Secret::new(token.to_owned()))
}

/// The session token a page at `origin` presents: that address's own cookie,
/// if there is exactly one of the name. Which of two is the home's own
/// nobody can say.
fn session_token(headers: &HeaderMap, origin: &str) -> Option<SessionToken> {
    let own = if is_secure(origin) {
        SECURE_COOKIE_NAME
    } else {
        COOKIE_NAME
    };
    let mut held = cookies(headers).filter(|(name, _)| *name == own);
    match (held.next(), held.next()) {
        (Some((_, token)), None) => Some(Secret::new(token.to_owned())),
        _ => None,
    }
}

fn is_secure(origin: &str) -> bool {
    origin.starts_with("https://")
}

/// The header that has a browser at `origin` keep `token` for as long as it `lasts`,
/// or for none until it is closed. No script reads it, and no other site's page has it
/// sent.
pub(crate) fn keeps(
    token: &SessionToken,
    lasts: Option<Duration>,
    origin: &str,
) -> Option<HeaderValue> {
    let (name, secure) = if is_secure(origin) {
        (SECURE_COOKIE_NAME, "; Secure")
    } else {
        (COOKIE_NAME, "")
    };
    let token = token.expose_secret();
    let lasts = lasts.map_or_else(String::new, |it| format!("; Max-Age={}", it.as_secs()));
    let cookie = format!("{name}={token}; HttpOnly; SameSite=Strict; Path=/{secure}{lasts}");
    let mut cookie = HeaderValue::from_str(&cookie).ok()?;
    cookie.set_sensitive(true);
    Some(cookie)
}

/// The header that has a browser at `origin` keep the session's cookie no
/// more.
pub(crate) fn forgets(origin: &str) -> HeaderValue {
    if is_secure(origin) {
        HeaderValue::from_static(
            "__Host-cyfr_session=; Max-Age=0; HttpOnly; SameSite=Strict; Path=/; Secure",
        )
    } else {
        HeaderValue::from_static("cyfr_session=; Max-Age=0; HttpOnly; SameSite=Strict; Path=/")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_browser_is_kept_to_tls_where_it_came_so_and_never_at_this_machine() {
        let vectors = prima::testkit::own_vectors("transport_security");
        vectors.assert_sections(&["hosts", "hosts_refused"], &["value"]);
        let at = |host: &str, scheme| Reached {
            host: host.to_owned(),
            scheme,
        };
        for (section, keeps) in [("hosts_refused", false), ("hosts", true)] {
            for host in vectors.texts(section) {
                assert_eq!(at(host, Some("https")).keeps_to_tls(), keeps, "{host}");
                for scheme in [Some("http"), None] {
                    assert!(!at(host, scheme).keeps_to_tls(), "{host} by {scheme:?}");
                }
            }
        }
    }

    fn site() -> Site {
        let names = |names: &[&str]| names.iter().map(|name| (*name).to_owned()).collect();
        Site {
            of_a_peer: 512,
            own_port: Some(4000),
            hosts: vec![
                (Ingress::Loopback, names(&["localhost", "127.0.0.1"])),
                (Ingress::HomeSocket, names(&["home.example"])),
                (Ingress::Proxy, names(&["proxied.example"])),
            ],
            link_secret: None,
            directory: String::new(),
            shell: None,
            addresses: Arc::new(Nobody),
            dials: Arc::new(Nobody),
        }
    }

    /// Nothing here dials anybody.
    struct Nobody;

    impl Dials for Nobody {
        fn dial<'a>(
            &'a self,
            host: &'a str,
            _: SocketAddr,
        ) -> BoxFuture<'a, Result<Box<dyn AsyncConn>, Refusal>> {
            unreachable!("{host} is dialed")
        }
    }

    impl Addresses for Nobody {
        fn pin<'a>(&'a self, host: &'a str, _: u16) -> BoxFuture<'a, Result<SocketAddr, Refusal>> {
            unreachable!("{host} is dialed")
        }
    }

    fn headers(pairs: &[(&str, &str)]) -> HeaderMap {
        let mut headers = HeaderMap::new();
        for (name, value) in pairs {
            let name = HeaderName::from_bytes(name.as_bytes()).unwrap();
            headers.append(name, HeaderValue::from_str(value).unwrap());
        }
        headers
    }

    fn reached(ingress: Ingress, pairs: &[(&str, &str)]) -> Result<Reached, Refusal> {
        site().reached(ingress, None, &Uri::from_static("/"), &headers(pairs))
    }

    #[test]
    fn whoever_sent_a_request_is_where_its_listener_can_know() {
        let near = Peer::Address("192.0.2.1:4711".parse().unwrap());
        let at = |ip: &str| Client::Address(ip.parse().unwrap());
        let of = |ingress, peer, said: &[&str]| {
            let said: Vec<_> = said.iter().map(|it| ("x-forwarded-for", *it)).collect();
            client(ingress, peer, &headers(&said))
        };
        for ingress in [Ingress::Proxy, Ingress::HomeSocket] {
            // What the sender wrote before is not where they are.
            for said in [
                vec!["203.0.113.9"],
                vec!["198.51.100.7, 203.0.113.9"],
                vec!["198.51.100.7", "203.0.113.9"],
            ] {
                assert_eq!(of(ingress, near, &said), at("203.0.113.9"), "{said:?}");
            }
            for said in [vec![], vec!["203.0.113.9, unknown"], vec![""]] {
                assert_eq!(of(ingress, near, &said), at("192.0.2.1"), "{said:?}");
            }
            assert_eq!(of(ingress, Peer::Process { uid: 7 }, &[]), Client::Here);
        }
        // Nobody stands between these and the home, whatever they say.
        for ingress in [Ingress::Loopback, Ingress::Tunnel] {
            assert_eq!(of(ingress, near, &["203.0.113.9"]), at("192.0.2.1"));
        }
        // What the link service passes on is its installation's, and by no
        // other listener is a request anyone's for naming one.
        let key = "5a".repeat(32);
        let through = |ingress| client(ingress, near, &headers(&[(PEER_HEADER, &key)]));
        let installation = Client::Peer(PeerKey::parse(&key).unwrap());
        assert_eq!(through(Ingress::Tunnel), installation);
        for ingress in [Ingress::Loopback, Ingress::Proxy, Ingress::HomeSocket] {
            assert_eq!(through(ingress), at("192.0.2.1"));
        }
    }

    #[test]
    fn a_home_answers_to_its_own_names_on_the_listener_that_has_them() {
        use Ingress::{HomeSocket, Loopback, Proxy, Tunnel};
        for (ingress, host) in [
            (Loopback, "localhost"),
            (Loopback, "localhost:4000"),
            (Loopback, "LOCALHOST:4000"),
            (Loopback, "127.0.0.1:1"),
            (HomeSocket, "home.example"),
            (HomeSocket, "home.example:8443"),
        ] {
            assert!(reached(ingress, &[("host", host)]).is_ok(), "{host}");
        }
        for (ingress, pairs) in [
            // A name some page had resolve to this machine.
            (Loopback, vec![("host", "rebound.example:4000")]),
            (Loopback, vec![("host", "localhost.rebound.example")]),
            (Loopback, vec![("host", "home.example")]),
            (HomeSocket, vec![("host", "localhost")]),
            (Proxy, vec![("host", "home.example")]),
            (Tunnel, vec![("host", "home.example")]),
            (Loopback, vec![]),
            (Loopback, vec![("host", "localhost"), ("host", "localhost")]),
            (Loopback, vec![("host", "localhost:")]),
            (Loopback, vec![("host", "localhost:x")]),
            (Loopback, vec![("host", "localhost:4000:1")]),
            (Loopback, vec![("host", "user@localhost")]),
            // The daemon says one scheme, and one of two.
            (
                HomeSocket,
                vec![("host", "home.example"), ("x-forwarded-proto", "ftp")],
            ),
            (
                HomeSocket,
                vec![
                    ("host", "home.example"),
                    ("x-forwarded-proto", "https"),
                    ("x-forwarded-proto", "http"),
                ],
            ),
        ] {
            assert_eq!(reached(ingress, &pairs), Err(ANOTHER_HOST), "{pairs:?}");
        }
        // By the tunnel it is the one name that it has there, and no other of its
        // own, which stand for whoever is at the computer itself.
        let by_link = |host: &str| {
            let (at, host) = (Uri::from_static("/"), headers(&[("host", host)]));
            site().reached(Tunnel, Some("h-one.localhost"), &at, &host)
        };
        assert!(by_link("h-one.localhost:4000").is_ok());
        for host in ["localhost:4000", "home.example", "h-two.localhost:4000"] {
            assert_eq!(by_link(host), Err(ANOTHER_HOST), "{host}");
        }
        let elsewhere = Uri::from_static("http://localhost/");
        let host = headers(&[("host", "localhost")]);
        let at = site().reached(Loopback, None, &elsewhere, &host);
        assert_eq!(at, Err(ANOTHER_HOST));
    }

    #[test]
    fn an_origin_is_the_homes_own_to_the_letter() {
        let at = reached(Ingress::Loopback, &[("host", "localhost:4000")]).unwrap();
        assert_eq!(at.address(), "http://localhost:4000");
        let says = |origin: &str| at.origin(&headers(&[("origin", origin)]));
        assert_eq!(at.origin(&HeaderMap::new()), Ok(None));
        for own in ["http://localhost:4000", "https://localhost:4000"] {
            assert_eq!(says(own), Ok(Some(own.to_owned())));
        }
        for other in [
            "http://localhost",
            "http://localhost:4002",
            "http://127.0.0.1:4000",
            "http://localhost:4000/",
            "http://localhost:4000.evil.example",
            "ws://localhost:4000",
            "HTTP://localhost:4000",
            "null",
            "",
        ] {
            assert_eq!(says(other), Err(ANOTHER_ORIGIN), "{other}");
        }
        let twice = headers(&[
            ("origin", "http://localhost:4000"),
            ("origin", "http://localhost:4000"),
        ]);
        assert_eq!(at.origin(&twice), Err(ANOTHER_ORIGIN));
    }

    #[test]
    fn only_whoever_stands_before_the_home_is_believed_about_the_scheme() {
        let forwarded = |ingress, host, scheme| {
            reached(ingress, &[("host", host), ("x-forwarded-proto", scheme)]).unwrap()
        };
        // The hosting daemon, and the proxy in front of the home.
        for (ingress, host) in [
            (Ingress::HomeSocket, "home.example"),
            (Ingress::Proxy, "proxied.example"),
        ] {
            let served = forwarded(ingress, host, "https");
            assert_eq!(served.address(), format!("https://{host}"));
            let says = |origin: &str| served.origin(&headers(&[("origin", origin)]));
            assert!(says(&format!("https://{host}")).is_ok());
            assert_eq!(says(&format!("http://{host}")), Err(ANOTHER_ORIGIN));
            for (said, scheme) in [("http", "http"), ("wss", "https"), ("ws", "http")] {
                let at = forwarded(ingress, host, said);
                assert_eq!(at.address(), format!("{scheme}://{host}"));
            }
        }
        // By the home's socket come CYFR's own alone, which all say it, and no name
        // of this computer's is served there.
        let silent = reached(Ingress::HomeSocket, &[("host", "home.example")]);
        assert_eq!(silent.unwrap().address(), "http://home.example");
        // Anyone on this machine can say so.
        let here = forwarded(Ingress::Loopback, "localhost", "https");
        assert_eq!(here.address(), "http://localhost");
    }

    /// A home in a container is published on its machine's loopback and
    /// listens for a proxy, since nobody reaches the container's own. Whoever
    /// comes to it there by `localhost`, with nothing before it to say another
    /// scheme, is at the same address as by a loopback listener. With no proxy of an
    /// operator's there that is so by any port, as one that they forward themselves.
    #[test]
    fn a_home_published_on_its_machine_is_at_its_machines_own_address() {
        let published = Site {
            hosts: vec![(
                Ingress::Proxy,
                vec!["localhost".to_owned(), "127.0.0.1".to_owned()],
            )],
            ..site()
        };
        for host in ["localhost:4000", "127.0.0.1:4000", "localhost:5000"] {
            let said = headers(&[("host", host), ("origin", &format!("http://{host}"))]);
            let at = published.reached(Ingress::Proxy, None, &Uri::from_static("/"), &said);
            let at = at.unwrap();
            assert_eq!(at.address(), format!("http://{host}"));
            assert_eq!(at.origin(&said), Ok(Some(format!("http://{host}"))));
            assert_eq!(Ok(at), reached(Ingress::Loopback, &[("host", host)]));
        }
    }

    /// The listener that is published on its machine is the one a person's own
    /// proxy passes on to as well. Somebody elsewhere writes whatever name they
    /// like there: this computer's own are none of the home's for them.
    #[test]
    fn nobody_comes_to_the_machines_own_names_through_a_proxy() {
        let names = ["localhost", "127.0.0.1", "cyfr.example.com"];
        let proxied = Site {
            hosts: vec![(Ingress::Proxy, names.map(str::to_owned).to_vec())],
            ..site()
        };
        let at = |host, said: &[(&str, &str)]| {
            let said = [&[("host", host)], said].concat();
            let at = proxied.reached(
                Ingress::Proxy,
                None,
                &Uri::from_static("/"),
                &headers(&said),
            );
            at.map(|at| at.address())
        };
        let (from, scheme) = (
            ("x-forwarded-for", "203.0.113.9"),
            ("x-forwarded-proto", "https"),
        );
        let (plain, empty) = (("x-forwarded-proto", "http"), ("x-forwarded-for", ""));
        let passed_on = [
            vec![from],
            vec![scheme],
            vec![from, scheme],
            vec![plain],
            vec![empty],
        ];
        for host in ["localhost:4000", "LOCALHOST:4000", "127.0.0.1:4000"] {
            let here = format!("http://{}", host.to_ascii_lowercase());
            assert_eq!(at(host, &[]), Ok(here), "{host}");
            for said in &passed_on {
                assert_eq!(at(host, said), Err(ANOTHER_HOST), "{host} {said:?}");
            }
        }
        // By another port it is the proxy that came, which writes where it goes to
        // as the host, whatever else it says. Without one it is port 80.
        for host in ["127.0.0.1:4001", "localhost:4002", "127.0.0.1", "localhost"] {
            assert_eq!(at(host, &[]), Err(HOST_UNSAID), "{host}");
            for said in &passed_on {
                assert_eq!(at(host, said), Err(HOST_UNSAID), "{host} {said:?}");
            }
        }
        let public = "cyfr.example.com";
        let passed = at(public, &[from, scheme]);
        assert_eq!(passed, Ok(format!("https://{public}")));
        // One that says nothing would bring them there all the same. So it serves
        // nobody at the name it is for, until it says by which scheme they come.
        let (other, empty) = (("x-forwarded-proto", "ftp"), ("x-forwarded-proto", ""));
        for said in [
            vec![],
            vec![from],
            vec![other],
            vec![empty],
            vec![scheme, scheme],
            vec![("x-forwarded-proto", "https, https")],
        ] {
            assert_eq!(at(public, &said), Err(SCHEME_UNSAID), "{said:?}");
        }
        assert_eq!(at("evil.example", &[]), Err(ANOTHER_HOST));
    }

    /// What the home at `localhost:4000` finds presented, in the words of
    /// this test.
    fn presented(pairs: &[(&str, &str)]) -> Result<String, Refusal> {
        let at = reached(Ingress::Loopback, &[("host", "localhost:4000")]).unwrap();
        Ok(match Presented::of(&at, &headers(pairs))? {
            Presented::Token(token) => format!("token {}", token.expose_secret()),
            Presented::Session(token, origin) => {
                format!("session {} of {origin}", token.expose_secret())
            }
            Presented::Nothing => "nothing".to_owned(),
        })
    }

    #[test]
    fn one_credential_is_looked_at_and_never_two() {
        let of = |pairs: &[(&str, &str)]| presented(pairs).unwrap();
        let ours = ("origin", "http://localhost:4000");
        let cookie = ("cookie", "a=b; cyfr_session=t; c=d");
        assert_eq!(of(&[]), "nothing");
        assert_eq!(of(&[("cookie", "a=b")]), "nothing");
        assert_eq!(of(&[cookie, ours]), "session t of http://localhost:4000");
        // One of an address with TLS is no session of this page's.
        assert_eq!(of(&[("cookie", "__Host-cyfr_session=t"), ours]), "nothing");
        for (said, token) in [
            ("Bearer k", "token k"),
            ("bearer  k ", "token k"),
            ("Bearer", "nothing"),
            ("Bearer ", "nothing"),
            ("Basic a", "nothing"),
            ("k", "nothing"),
            ("", "nothing"),
        ] {
            for beside in [&[cookie, ours][..], &[cookie], &[ours], &[]] {
                let pairs = [beside, &[("authorization", said)]].concat();
                assert_eq!(of(&pairs), token, "{said}");
            }
        }
        // Which of two is meant nobody can say.
        let twice = [("authorization", "Bearer k"), ("authorization", "Bearer k")];
        assert_eq!(of(&twice), "nothing");
    }

    #[test]
    fn no_other_page_presents_anything() {
        let cookie = ("cookie", "cyfr_session=t");
        let token = ("authorization", "Bearer k");
        let other = ("origin", "http://evil.example");
        for pairs in [
            &[cookie][..],
            &[cookie, other],
            &[token, other],
            &[token, cookie, other],
            &[other],
        ] {
            assert_eq!(presented(pairs), Err(ANOTHER_ORIGIN), "{pairs:?}");
        }
    }

    #[test]
    fn a_session_cookie_is_the_one_of_its_address() {
        let (open, secure) = ("http://localhost:4000", "https://home.example");
        let token = |cookie: &str, origin| {
            let token = session_token(&headers(&[("cookie", cookie)]), origin);
            token.map(|token| token.expose_secret().clone())
        };
        let both = "cyfr_session=one; __Host-cyfr_session=two";
        assert_eq!(token(both, open).as_deref(), Some("one"));
        assert_eq!(token(both, secure).as_deref(), Some("two"));
        assert_eq!(token("cyfr_session=one", secure), None);
        // Another page of this machine put one beside it.
        assert_eq!(token("cyfr_session=one; cyfr_session=two", open), None);
        let split = headers(&[("cookie", "cyfr_session=1"), ("cookie", "cyfr_session=2")]);
        assert!(session_token(&split, open).is_none());

        let token = Secret::new("t0k-en_".to_owned());
        let lasts = Duration::from_millis(90_500);
        let kept = |lasts, origin| keeps(&token, lasts, origin).unwrap();
        assert_eq!(
            kept(None, open),
            "cyfr_session=t0k-en_; HttpOnly; SameSite=Strict; Path=/"
        );
        assert_eq!(
            kept(Some(lasts), secure),
            "__Host-cyfr_session=t0k-en_; HttpOnly; SameSite=Strict; Path=/; Secure; Max-Age=90"
        );
        assert!(!format!("{:?}", kept(None, open)).contains("t0k"));
        // What forgets one is what kept it, with nothing in it and no time
        // left.
        assert_eq!(
            forgets(open),
            "cyfr_session=; Max-Age=0; HttpOnly; SameSite=Strict; Path=/"
        );
        assert_eq!(
            forgets(secure),
            "__Host-cyfr_session=; Max-Age=0; HttpOnly; SameSite=Strict; Path=/; Secure"
        );
    }

    #[test]
    fn the_link_service_is_who_carries_the_links_secret_and_names_no_peer() {
        let (secret, key) = ("0123456789abcdef".repeat(4), "6b".repeat(32));
        let (secret, key) = (secret.as_str(), key.as_str());
        let linked = Site {
            link_secret: LinkSecret::parse(secret),
            ..site()
        };
        let is = |home: &Site, pairs: &[(&str, &str)]| home.is_link_service(&headers(pairs));
        assert!(is(&linked, &[(SECRET_HEADER, secret)]));
        for pairs in [
            &[][..],
            &[(SECRET_HEADER, "")],
            &[(SECRET_HEADER, &secret[1..])],
            &[(SECRET_HEADER, &secret.to_uppercase())],
            &[(SECRET_HEADER, secret), (SECRET_HEADER, secret)],
            &[(SECRET_HEADER, secret), (PEER_HEADER, key)],
            &[(SECRET_HEADER, secret), (PEER_HEADER, "")],
        ] {
            assert!(!is(&linked, pairs), "{pairs:?}");
        }
        // A home the link is off for has no secret anyone could carry.
        assert!(!is(&site(), &[(SECRET_HEADER, secret)]));
        assert!(!is(&site(), &[]));

        let named = |pairs: &[(&str, &str)]| peer(&headers(pairs));
        let upper = key.to_uppercase();
        assert_eq!(named(&[(PEER_HEADER, key)]), PeerKey::parse(key));
        for pairs in [
            &[][..],
            &[(PEER_HEADER, upper.as_str())],
            &[(PEER_HEADER, &key[1..])],
            &[(PEER_HEADER, key), (PEER_HEADER, key)],
        ] {
            assert_eq!(named(pairs), None, "{pairs:?}");
        }
    }
}
