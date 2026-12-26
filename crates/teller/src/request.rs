// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A request held to what its credential was sealed for, and made whole
//! with the credential in it. Nothing here touches the network: what is
//! refused was never sent anywhere.

use std::net::SocketAddr;

use hyper::header::{ACCEPT_ENCODING, CONNECTION, HOST, HeaderName, HeaderValue, UPGRADE};
use hyper::{HeaderMap, Method, Uri};
use prima::dest::{self, HostPattern, Scheme, Target};
use prima::net::{self, Reach, Verdict};
use prima::teller::{Binding, Placement, RequestHead, TellerRefusal, Template};
use rustls::pki_types::ServerName;
use zeroize::Zeroizing;

use crate::policy::Policy;

/// A request ready to go out. Its headers and its target hold the
/// credential.
pub(crate) struct Ready {
    /// Whose certificate the other end must show, or none for plain HTTP.
    pub(crate) name: Option<ServerName<'static>>,
    pub(crate) address: SocketAddr,
    pub(crate) method: Method,
    pub(crate) target: Uri,
    pub(crate) headers: HeaderMap,
}

/// The parts of a URL: a lowercase scheme and host, no user and no fragment.
/// One spelled any other way is refused and never rewritten.
struct Url<'a> {
    scheme: Scheme,
    /// The host and the port, as written.
    authority: &'a str,
    host: &'a str,
    port: u16,
    path: &'a str,
    query: Option<&'a str>,
}

impl<'a> Url<'a> {
    fn read(text: &'a str) -> Option<Self> {
        if !text.bytes().all(|b| b.is_ascii_graphic() && b != b'#') {
            return None;
        }
        let (scheme, default, rest) = if let Some(rest) = text.strip_prefix("https://") {
            (Scheme::Https, 443, rest)
        } else {
            (Scheme::Http, 80, text.strip_prefix("http://")?)
        };
        let (rest, query) = match rest.split_once('?') {
            Some((rest, query)) => (rest, Some(query)),
            None => (rest, None),
        };
        let (authority, path) = match rest.find('/') {
            Some(at) => rest.split_at(at),
            None => (rest, "/"),
        };
        let (host, port) = match authority.split_once(':') {
            Some((host, text)) => {
                let port: u16 = text.parse().ok()?;
                (host, (port.to_string() == text).then_some(port)?)
            }
            None => (authority, default),
        };
        matches!(HostPattern::parse(host), Ok(HostPattern::Exact(_))).then_some(Self {
            scheme,
            authority,
            host,
            port,
            path,
            query,
        })
    }
}

/// The host `url` names, for the log: a name and nothing else, or none.
pub(crate) fn host(url: &str) -> Option<&str> {
    Url::read(url).map(|url| url.host)
}

/// Whether a request carries the credential, and where, or opens a socket.
#[derive(Clone, Copy)]
pub(crate) enum Carries<'a> {
    Credential(&'a Placement, &'a str),
    /// No credential in its head: what it sends has one, or its body.
    Nothing,
    /// None either, and it asks for a WebSocket. The caller made the key
    /// that is answered, and speaks what is said over it.
    Upgrade,
}

/// What of a WebSocket's opening the caller says. An extension is not:
/// what one changes, a compression above all, no credential is found in.
const SOCKET_HEADERS: [&str; 3] = [
    "sec-websocket-key",
    "sec-websocket-protocol",
    "sec-websocket-version",
];

/// Text the credential is part of. Each is made in a buffer of its own
/// length, so none leaves a part of itself behind.
type Filled = Zeroizing<String>;

fn joined(parts: &[&str]) -> Filled {
    Zeroizing::new(parts.concat())
}

fn filled(template: &Template, credential: &str) -> Filled {
    let (before, after) = template.halves();
    joined(&[before, credential, after])
}

/// `text` as a query and a form spell it.
pub(crate) fn escaped(text: &str) -> Filled {
    let mut out = Zeroizing::new(String::with_capacity(text.len() * 3));
    for b in text.bytes() {
        if b.is_ascii_alphanumeric() || b"-._~".contains(&b) {
            out.push(char::from(b));
        } else {
            out.push('%');
            for half in [b >> 4, b & 15] {
                out.extend(char::from_digit(half.into(), 16).map(|c| c.to_ascii_uppercase()));
            }
        }
    }
    out
}

const fn method(method: dest::Method) -> Method {
    match method {
        dest::Method::Get => Method::GET,
        dest::Method::Head => Method::HEAD,
        dest::Method::Post => Method::POST,
        dest::Method::Put => Method::PUT,
        dest::Method::Patch => Method::PATCH,
        dest::Method::Delete => Method::DELETE,
        dest::Method::Options => Method::OPTIONS,
    }
}

/// The caller's own headers, none of which may frame the request, send it
/// elsewhere or carry a credential.
fn callers(
    headers: &[(String, String)],
    placed: Option<&HeaderName>,
    is_upgrade: bool,
) -> Option<HeaderMap> {
    let mut all = HeaderMap::new();
    for (name, value) in headers {
        let name = HeaderName::from_bytes(name.as_bytes()).ok()?;
        let is_theirs = if name.as_str().starts_with("sec-websocket-") {
            is_upgrade && SOCKET_HEADERS.contains(&name.as_str())
        } else {
            !net::is_credential(name.as_str()) && !net::is_framing_or_override(name.as_str())
        };
        if !is_theirs || placed == Some(&name) {
            return None;
        }
        all.append(name, HeaderValue::from_str(value).ok()?);
    }
    Some(all)
}

/// Holds one request to its credential's `binding` and to the operator's
/// `policy`, and places in it what it `carries`. The checks are in the
/// order their refusals are answered in.
///
/// A credential placed in the path is the path: the URL names none of its
/// own, and what the binding is asked about is the path as it is sent.
pub(crate) fn ready(
    binding: &Binding,
    policy: &Policy,
    carries: Carries<'_>,
    head: &RequestHead,
    address: SocketAddr,
) -> Result<Ready, TellerRefusal> {
    use TellerRefusal::{AddressRefused, DestinationMismatch, HeaderRefused, KindRefused};

    let url = Url::read(&head.url).ok_or(DestinationMismatch)?;
    let path = match carries {
        Carries::Credential(Placement::Path { template }, credential) if url.path == "/" => {
            filled(template, credential)
        }
        Carries::Credential(Placement::Path { .. }, _) => return Err(DestinationMismatch),
        Carries::Credential(Placement::Header { .. } | Placement::Query { .. }, _)
        | Carries::Nothing
        | Carries::Upgrade => joined(&[url.path]),
    };
    // The scheme is one of the things covered: plain HTTP goes out only
    // under a binding that says so itself.
    let target = Target {
        scheme: url.scheme,
        host: url.host,
        port: url.port,
        method: head.method,
        path: &path,
    };
    if !binding.destination.covers(&target) {
        return Err(DestinationMismatch);
    }

    let reach = Reach {
        own: &[],
        private_host: policy.is_private(url.host),
    };
    if address.port() != url.port || matches!(net::judge(address.ip(), reach), Verdict::Refused(_))
    {
        return Err(AddressRefused);
    }

    let placed = match carries {
        Carries::Credential(Placement::Header { name, .. }, _) => {
            Some(HeaderName::from_bytes(name.as_bytes()).map_err(|_| HeaderRefused)?)
        }
        _ => None,
    };
    let is_upgrade = matches!(carries, Carries::Upgrade);
    let mut headers = callers(&head.headers, placed.as_ref(), is_upgrade).ok_or(HeaderRefused)?;

    if let Carries::Credential(placement, _) = carries
        && !placement.takes(binding.kind)
    {
        return Err(KindRefused);
    }
    let query = match carries {
        Carries::Credential(Placement::Query { name, template }, credential) => Some(joined(&[
            &escaped(name),
            "=",
            &escaped(&filled(template, credential)),
        ])),
        _ => None,
    };
    let target = match (url.query, query) {
        (None, None) => path,
        (Some(theirs), None) => joined(&[&path, "?", theirs]),
        (None, Some(ours)) => joined(&[&path, "?", &ours]),
        (Some(theirs), Some(ours)) => joined(&[&path, "?", theirs, "&", &ours]),
    };
    if let Carries::Credential(Placement::Header { template, .. }, credential) = carries {
        let mut value =
            HeaderValue::from_str(&filled(template, credential)).map_err(|_| HeaderRefused)?;
        value.set_sensitive(true);
        let name = placed
            .filter(|name| !net::is_framing_or_override(name.as_str()))
            .ok_or(HeaderRefused)?;
        headers.insert(name, value);
    }
    if is_upgrade {
        headers.insert(CONNECTION, HeaderValue::from_static("upgrade"));
        headers.insert(UPGRADE, HeaderValue::from_static("websocket"));
    }
    // An encoded response is one the credential cannot be found in.
    headers.insert(ACCEPT_ENCODING, HeaderValue::from_static("identity"));
    let host = HeaderValue::from_str(url.authority).map_err(|_| DestinationMismatch)?;
    headers.insert(HOST, host);

    Ok(Ready {
        name: match url.scheme {
            Scheme::Https => {
                let name = ServerName::try_from(url.host.to_owned());
                Some(name.map_err(|_| DestinationMismatch)?)
            }
            Scheme::Http => None,
        },
        address,
        method: method(head.method),
        target: target.parse().map_err(|_| DestinationMismatch)?,
        headers,
    })
}

#[cfg(test)]
mod tests {
    use prima::teller::CredentialKind;

    use super::*;
    use crate::testing::{Scratch, binding, bot, header, path};

    const OPENAI: &str = "https://api.openai.com/v1/chat/completions";
    const PUBLIC: &str = "104.18.6.192:443";

    fn head(url: &str) -> RequestHead {
        RequestHead {
            method: dest::Method::Post,
            url: url.to_owned(),
            headers: vec![("content-type".to_owned(), "application/json".to_owned())],
        }
    }

    fn policy(text: &str) -> Policy {
        let scratch = Scratch::new();
        let folder = scratch.folder();
        folder
            .replace("policy.json", text.as_bytes(), 0o600)
            .unwrap();
        Policy::load(&folder).unwrap()
    }

    fn asked(
        binding: &Binding,
        head: &RequestHead,
        address: &str,
        placement: &Placement,
    ) -> Result<Ready, TellerRefusal> {
        let policy = policy(r#"{"private_hosts":["models.lan"]}"#);
        ready(
            binding,
            &policy,
            Carries::Credential(placement, "s3cret"),
            head,
            address.parse().unwrap(),
        )
    }

    fn refused(head: &RequestHead, address: &str, placement: &Placement) -> Option<TellerRefusal> {
        asked(&binding(), head, address, placement).err()
    }

    #[test]
    fn a_header_holds_the_credential_and_the_rest_is_the_callers() {
        let port = head("https://api.openai.com:443/v1");
        assert!(asked(&binding(), &port, PUBLIC, &header()).is_ok());
        let ready = asked(&binding(), &head(OPENAI), PUBLIC, &header()).unwrap();
        assert_eq!(ready.target, "/v1/chat/completions");
        assert_eq!(ready.name, Some("api.openai.com".try_into().unwrap()));
        let sent: Vec<_> = ready
            .headers
            .iter()
            .map(|(name, value)| (name.as_str(), value.to_str().unwrap()))
            .collect();
        assert_eq!(sent.len(), 4);
        for pair in [
            ("authorization", "Bearer s3cret"),
            ("content-type", "application/json"),
            ("accept-encoding", "identity"),
            ("host", "api.openai.com"),
        ] {
            assert!(sent.contains(&pair), "{pair:?}");
        }
        assert!(ready.headers["authorization"].is_sensitive());
    }

    #[test]
    fn a_chat_token_is_placed_in_the_path_and_no_other_kind_is() {
        let url = "https://api.telegram.org/?timeout=30";
        let ready = asked(&bot(), &head(url), "149.154.167.220:443", &path()).unwrap();
        assert_eq!(ready.target, "/bots3cret/sendMessage?timeout=30");
        assert!(!ready.headers.contains_key("authorization"));

        let mut key = bot();
        key.kind = CredentialKind::ApiKey;
        let refused = asked(&key, &head(url), "149.154.167.220:443", &path());
        assert_eq!(refused.err(), Some(TellerRefusal::KindRefused));

        // The path that is sent is the one that is asked about, and a URL
        // that names another says two things.
        let url = "https://api.telegram.org/bot/getMe";
        let refused = asked(&bot(), &head(url), "149.154.167.220:443", &path());
        assert_eq!(refused.err(), Some(TellerRefusal::DestinationMismatch));
        let mut narrow = bot();
        narrow.destination.paths = vec![dest::PathPrefix::parse("/file").unwrap()];
        let url = "https://api.telegram.org/";
        let refused = asked(&narrow, &head(url), "149.154.167.220:443", &path());
        assert_eq!(refused.err(), Some(TellerRefusal::DestinationMismatch));
        for text in ["/bot{}/../x", "/bot{}//x", "bot{}", "/bot{}/x?a", "/{}%2f"] {
            let odd = Placement::Path {
                template: Template::parse(text).unwrap(),
            };
            let refused = asked(&bot(), &head(url), "149.154.167.220:443", &odd);
            assert_eq!(
                refused.err(),
                Some(TellerRefusal::DestinationMismatch),
                "{text}"
            );
        }
    }

    #[test]
    fn a_query_holds_the_credential_escaped() {
        let placement = Placement::Query {
            name: "key".to_owned(),
            template: Template::parse("a&{}").unwrap(),
        };
        for (query, sent) in [("", "?key="), ("?a=1", "?a=1&key=")] {
            let head = head(&format!("https://api.openai.com/v1/x{query}"));
            let ready = asked(&binding(), &head, PUBLIC, &placement).unwrap();
            assert_eq!(ready.target, format!("/v1/x{sent}a%26s3cret").as_str());
        }
    }

    #[test]
    fn a_request_outside_the_binding_is_refused() {
        for url in [
            "https://api.openai.com/v2/chat",
            "https://api.openai.com/v10",
            "https://api.openai.com/v1/../v2",
            "https://api.openai.com/v1/%2e%2e/v2",
            "https://api.openai.com/v1//x",
            "https://api.openai.com",
            "https://evil.example/v1/chat",
            "https://api.openai.com.evil.example/v1",
            "https://api.openai.com@evil.example/v1",
            "https://evil.example@api.openai.com/v1",
            "https://evil.example?api.openai.com/v1",
            "https://evil.example#api.openai.com/v1",
            "https://api.openai.com/v1#x",
            "https://api.openai.com:8443/v1",
            "https://api.openai.com:0443/v1",
            "https://api.openai.com:/v1",
            "https://API.openai.com/v1",
            "https://api.openai.com./v1",
            "http://api.openai.com/v1",
            "HTTPS://api.openai.com/v1",
            "https:/api.openai.com/v1",
            "https:\\\\api.openai.com\\v1",
            "//api.openai.com/v1",
            " https://api.openai.com/v1",
            "https://api.openai.com/v1 HTTP/1.1\r\nx: y",
            "https://api.openai.com/v1?é",
            "ftp://api.openai.com/v1",
            "",
        ] {
            assert_eq!(
                refused(&head(url), PUBLIC, &header()),
                Some(TellerRefusal::DestinationMismatch),
                "{url}"
            );
        }
        let get = RequestHead {
            method: dest::Method::Get,
            ..head(OPENAI)
        };
        assert_eq!(
            refused(&get, PUBLIC, &header()),
            Some(TellerRefusal::DestinationMismatch)
        );
    }

    #[test]
    fn plain_http_goes_out_only_under_a_binding_that_says_so() {
        let mut plain = binding();
        plain.destination.scheme = Scheme::Http;
        plain.destination.port = 80;
        let url = "http://api.openai.com/v1";
        let ready = asked(&plain, &head(url), "104.18.6.192:80", &header()).unwrap();
        assert_eq!(ready.name, None);
        let refused = asked(&plain, &head(OPENAI), PUBLIC, &header());
        assert_eq!(refused.err(), Some(TellerRefusal::DestinationMismatch));
    }

    #[test]
    fn an_address_is_judged_again_and_a_private_one_needs_its_host_listed() {
        for address in [
            "127.0.0.1:443",
            "[::1]:443",
            "[::ffff:127.0.0.1]:443",
            "169.254.169.254:443",
            "0.0.0.0:443",
            "224.0.0.1:443",
            "10.0.0.8:443",
            // Another port than the URL's is another service.
            "104.18.6.192:8443",
        ] {
            assert_eq!(
                refused(&head(OPENAI), address, &header()),
                Some(TellerRefusal::AddressRefused),
                "{address}"
            );
        }
        let mut lan = binding();
        lan.destination.hosts = vec![HostPattern::parse("models.lan").unwrap()];
        let url = head("https://models.lan/v1");
        assert!(asked(&lan, &url, "10.0.0.8:443", &header()).is_ok());
        for address in ["127.0.0.1:443", "169.254.169.254:443"] {
            let refused = asked(&lan, &url, address, &header());
            assert_eq!(refused.err(), Some(TellerRefusal::AddressRefused));
        }
    }

    #[test]
    fn a_header_of_the_callers_carries_no_credential_and_no_framing() {
        for (name, value) in [
            ("Authorization", "x"),
            ("cookie", "x"),
            ("x-api-key", "x"),
            ("x-goog-api-key", "x"),
            ("Host", "evil.example"),
            ("content-length", "1"),
            ("Transfer-Encoding", "chunked"),
            ("connection", "upgrade"),
            ("x-forwarded-host", "evil.example"),
            ("x-http-method-override", "DELETE"),
            ("x y", "x"),
            ("", "x"),
            ("x", "a\r\nauthorization: b"),
        ] {
            let mut head = head(OPENAI);
            head.headers.push((name.to_owned(), value.to_owned()));
            assert_eq!(
                refused(&head, PUBLIC, &header()),
                Some(TellerRefusal::HeaderRefused),
                "{name}"
            );
        }
        // Not under the credential's own name either, nor may that name be
        // one that frames the request.
        for (theirs, ours) in [("x-pass", "X-Pass"), ("x", "content-length"), ("x", "a b")] {
            let mut head = head(OPENAI);
            head.headers.push((theirs.to_owned(), "x".to_owned()));
            let placement = Placement::Header {
                name: ours.to_owned(),
                template: Template::parse("{}").unwrap(),
            };
            assert_eq!(
                refused(&head, PUBLIC, &placement),
                Some(TellerRefusal::HeaderRefused),
                "{ours}"
            );
        }
    }

    /// Each of these breaks every rule after its own as well.
    #[test]
    fn the_first_rule_broken_is_the_one_named() {
        let mut key = binding();
        key.kind = CredentialKind::Signing;
        let mut head = head("https://api.openai.com/v2");
        head.headers.push(("host".to_owned(), "x".to_owned()));
        let mut why = |url: &str, address: &str| {
            if !url.is_empty() {
                head.url = url.to_owned();
            }
            asked(&key, &head, address, &header()).err()
        };
        assert_eq!(
            why("", "127.0.0.1:443"),
            Some(TellerRefusal::DestinationMismatch)
        );
        assert_eq!(
            why(OPENAI, "127.0.0.1:443"),
            Some(TellerRefusal::AddressRefused)
        );
        assert_eq!(why("", PUBLIC), Some(TellerRefusal::HeaderRefused));
        head.headers.pop();
        let refused = asked(&key, &head, PUBLIC, &header());
        assert_eq!(refused.err(), Some(TellerRefusal::KindRefused));
    }

    /// The head of a socket's request holds what opens one, and neither
    /// the token nor an extension.
    #[test]
    fn an_upgrade_is_the_callers_and_carries_no_credential() {
        let mut gateway = bot();
        gateway.destination.hosts = vec![HostPattern::parse("gateway.discord.gg").unwrap()];
        gateway.destination.methods = vec![dest::Method::Get];
        let asked = |headers: &[(&str, &str)]| {
            let head = RequestHead {
                method: dest::Method::Get,
                url: "https://gateway.discord.gg/?v=10".to_owned(),
                headers: headers
                    .iter()
                    .map(|(name, value)| ((*name).to_owned(), (*value).to_owned()))
                    .collect(),
            };
            ready(
                &gateway,
                &policy("{}"),
                Carries::Upgrade,
                &head,
                "162.159.135.234:443".parse().unwrap(),
            )
        };
        let opening = [("sec-websocket-key", "a"), ("sec-websocket-version", "13")];
        let ready = asked(&opening).unwrap();
        assert_eq!(ready.target, "/?v=10");
        for (name, value) in opening
            .into_iter()
            .chain([("connection", "upgrade"), ("upgrade", "websocket")])
        {
            assert_eq!(ready.headers[name], value);
        }
        for name in [
            "sec-websocket-extensions",
            "authorization",
            "upgrade",
            "x-token",
        ] {
            assert_eq!(
                asked(&[(name, "x")]).err(),
                Some(TellerRefusal::HeaderRefused),
                "{name}"
            );
        }
        // Nor does any other request say what a socket's does.
        let mut plain = head(OPENAI);
        plain
            .headers
            .push(("sec-websocket-key".to_owned(), "a".to_owned()));
        assert_eq!(
            refused(&plain, PUBLIC, &header()),
            Some(TellerRefusal::HeaderRefused)
        );
    }
}
