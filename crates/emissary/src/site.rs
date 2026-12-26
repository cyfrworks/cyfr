// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a home is reached, and which requests a browser made from the home's
//! own address.
//!
//! A browser attaches a cookie to whatever asks for one, so what a cookie
//! lets in has to say where it was asked from, and be the home's own page.
//! A key is attached by whoever holds it, and has nothing to say.

use hyper::header::{AUTHORIZATION, COOKIE, HOST, HeaderName, HeaderValue, ORIGIN};
use hyper::{HeaderMap, Uri};
use opus::EgressPolicy;
use prima::secret::Secret;
use prima::{Class, Ingress, Peer, Reason, Refusal, Stage};
use sanctum::{Client, SessionToken};

use crate::shell::ShellBundle;

/// What a home is told of how it is reached, and of what it shows there.
#[derive(Default)]
pub struct Site {
    /// The names it answers to on each listener. A request for any other is
    /// somebody else's.
    pub hosts: Vec<(Ingress, Vec<String>)>,
    /// The account directory's address, which the kernel document names.
    pub directory: String,
    /// The screen's files, or none for a home that has no screen.
    pub shell: Option<ShellBundle>,
    /// Where a chat platform may be reached.
    pub egress: EgressPolicy,
}

pub(crate) const ANOTHER_HOST: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("another_host"),
    "There is no such CYFR here.",
)
.at(Stage::Surface);
pub(crate) const ANOTHER_ORIGIN: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("another_origin"),
    "This was not asked from this CYFR's own page.",
)
.at(Stage::Surface);

const FORWARDED_FOR: HeaderName = HeaderName::from_static("x-forwarded-for");
const FORWARDED_PROTO: HeaderName = HeaderName::from_static("x-forwarded-proto");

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
    let said = match ingress {
        Ingress::Proxy | Ingress::HomeSocket => headers.get_all(&FORWARDED_FOR).iter().next_back(),
        Ingress::Loopback | Ingress::Tunnel => None,
    };
    let last = said.and_then(|it| it.to_str().ok()?.rsplit(',').next()?.trim().parse().ok());
    last.map_or(Client::from(peer), Client::Address)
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
    /// Where a request that came in by `ingress` was made to, or none when
    /// that is not a name of this home on that listener.
    pub(crate) fn reached(
        &self,
        ingress: Ingress,
        target: &Uri,
        headers: &HeaderMap,
    ) -> Option<Reached> {
        // A target that names a host of its own would be a second one.
        if target.authority().is_some() {
            return None;
        }
        let host = only(headers, &HOST).ok()??.to_ascii_lowercase();
        let (name, port) = match host.split_once(':') {
            None => (host.as_str(), None),
            Some((name, port)) => (name, Some(port)),
        };
        if port.is_some_and(|port| port.parse::<u16>().is_err()) {
            return None;
        }
        let mut own = self.hosts.iter().filter(|(by, _)| *by == ingress);
        let known = own.any(|(_, names)| names.iter().any(|own| own == name));
        known.then_some(())?;
        // The hosting daemon removes whatever the outside said and says the
        // scheme itself. Nobody else is believed about it.
        let scheme = match ingress {
            Ingress::HomeSocket => match only(headers, &FORWARDED_PROTO).ok()? {
                None => None,
                Some("https") => Some("https"),
                Some("http") => Some("http"),
                Some(_) => return None,
            },
            Ingress::Loopback | Ingress::Proxy | Ingress::Tunnel => None,
        };
        Some(Reached { host, scheme })
    }
}

impl Reached {
    /// The home's own address, for a policy to name. A policy that names
    /// `http` holds for the same address under `https` too, and not the
    /// other way around.
    pub(crate) fn address(&self) -> String {
        format!("{}://{}", self.scheme.unwrap_or("http"), self.host)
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
    /// An `Authorization` header. A cookie beside it is not read.
    Key,
    /// A session cookie. Only the home's own page may present one.
    Cookie,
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
    pub(crate) fn of(headers: &HeaderMap) -> Self {
        let ours = |(name, _): (&str, &str)| name == COOKIE_NAME || name == SECURE_COOKIE_NAME;
        if headers.contains_key(AUTHORIZATION) {
            Self::Key
        } else if cookies(headers).any(ours) {
            Self::Cookie
        } else {
            Self::Nothing
        }
    }
}

/// The session token a page at `origin` presents: that address's own cookie,
/// if there is exactly one of the name. Which of two is the home's own
/// nobody can say.
pub(crate) fn session_token(headers: &HeaderMap, origin: &str) -> Option<SessionToken> {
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

/// The header that has a browser at `origin` keep `token`. No script reads
/// it, and no other site's page has it sent.
pub(crate) fn keeps(token: &SessionToken, origin: &str) -> Option<HeaderValue> {
    let (name, secure) = if is_secure(origin) {
        (SECURE_COOKIE_NAME, "; Secure")
    } else {
        (COOKIE_NAME, "")
    };
    let token = token.expose_secret();
    let cookie = format!("{name}={token}; HttpOnly; SameSite=Strict; Path=/{secure}");
    let mut cookie = HeaderValue::from_str(&cookie).ok()?;
    cookie.set_sensitive(true);
    Some(cookie)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn site() -> Site {
        let names = |names: &[&str]| names.iter().map(|name| (*name).to_owned()).collect();
        Site {
            hosts: vec![
                (Ingress::Loopback, names(&["localhost", "127.0.0.1"])),
                (Ingress::HomeSocket, names(&["home.example"])),
            ],
            ..Site::default()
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

    fn reached(ingress: Ingress, pairs: &[(&str, &str)]) -> Option<Reached> {
        site().reached(ingress, &Uri::from_static("/"), &headers(pairs))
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
            assert!(reached(ingress, &[("host", host)]).is_some(), "{host}");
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
            assert_eq!(reached(ingress, &pairs), None, "{pairs:?}");
        }
        let elsewhere = Uri::from_static("http://localhost/");
        let host = headers(&[("host", "localhost")]);
        assert_eq!(site().reached(Loopback, &elsewhere, &host), None);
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
            "http://localhost:4001",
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
    fn only_the_hosting_daemon_is_believed_about_the_scheme() {
        let forwarded = |ingress, host, scheme| {
            reached(ingress, &[("host", host), ("x-forwarded-proto", scheme)]).unwrap()
        };
        let hosted = forwarded(Ingress::HomeSocket, "home.example", "https");
        assert_eq!(hosted.address(), "https://home.example");
        let says = |origin: &str| hosted.origin(&headers(&[("origin", origin)]));
        assert!(says("https://home.example").is_ok());
        assert_eq!(says("http://home.example"), Err(ANOTHER_ORIGIN));
        // Anyone on this machine can say so.
        let here = forwarded(Ingress::Loopback, "localhost", "https");
        assert_eq!(here.address(), "http://localhost");
    }

    #[test]
    fn one_credential_is_looked_at_and_never_two() {
        let of = |pairs: &[(&str, &str)]| Presented::of(&headers(pairs));
        let cookie = ("cookie", "a=b; cyfr_session=t; c=d");
        assert!(matches!(of(&[]), Presented::Nothing));
        assert!(matches!(of(&[("cookie", "a=b")]), Presented::Nothing));
        assert!(matches!(of(&[cookie]), Presented::Cookie));
        let secure = ("cookie", "__Host-cyfr_session=t");
        assert!(matches!(of(&[secure]), Presented::Cookie));
        for key in ["Bearer k", "Basic a", ""] {
            assert!(matches!(
                of(&[cookie, ("authorization", key)]),
                Presented::Key
            ));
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
        let kept = |origin| keeps(&token, origin).unwrap();
        assert_eq!(
            kept(open),
            "cyfr_session=t0k-en_; HttpOnly; SameSite=Strict; Path=/"
        );
        assert_eq!(
            kept(secure),
            "__Host-cyfr_session=t0k-en_; HttpOnly; SameSite=Strict; Path=/; Secure"
        );
        assert!(!format!("{:?}", kept(open)).contains("t0k"));
    }
}
