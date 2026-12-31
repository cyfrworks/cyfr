// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Addresses: the pages a person is sent to, and the links that bring them
//! back.
//!
//! A return link is delivered by the operating system, which any other
//! program may imitate, so it is a stranger's text: two shapes are read,
//! with exactly their parameters, and nothing else is a link at all.

use prima::Secret;
use prima::digest::Digest;
use prima::identity::Identifier;
use prima::identity::grammar::Home;
use prima::task::BoxFuture;

use crate::outside::Draw;

/// The private-use scheme every package registers (RFC 8252 §7.1).
pub const SCHEME: &str = "run.cyfr.app";

/// The system's own window for a page that a person signs in at, where it has
/// one. The link that ends it is handed to whoever opened it, and no other
/// program hears of that.
pub trait Sessions: Send + Sync {
    /// Opens `address`, and comes to the link under `SCHEME` that the person
    /// came back by, or to none where they closed it. Dropped before that, it
    /// is taken away.
    fn open<'a>(&'a self, address: &'a str) -> BoxFuture<'a, Option<String>>;
}

/// The most characters an address has that a person types or the
/// application asks to have opened.
pub const MAX_ADDRESS_CHARS: usize = 2_048;

/// The most characters a return link has.
const MAX_LINK_CHARS: usize = 8_192;
/// The most characters a provider's code has.
const MAX_CODE_CHARS: usize = 4_096;

/// A page a person may be sent to: `https`, or `http` on this computer
/// itself, and nobody's name or password in it. It is written in the
/// characters an address has and in no other, so that what the host shows
/// of it is where a browser goes.
#[derive(Clone, PartialEq, Eq)]
pub struct Page {
    text: String,
    host: String,
}

impl std::fmt::Debug for Page {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "a page of {}", self.host)
    }
}

impl Page {
    pub fn parse(text: &str) -> Option<Self> {
        Self::within(text, MAX_ADDRESS_CHARS)
    }

    /// The page `text` is, of at most `chars` characters.
    pub(crate) fn within(text: &str, chars: usize) -> Option<Self> {
        let (scheme, rest) = text.split_once("://")?;
        // RFC 3986's characters. A browser reads a backslash as a slash,
        // and drops a tab or a line's end.
        let plain = |byte: u8| byte.is_ascii_graphic() && !b"\\\"<>^`{|}".contains(&byte);
        if text.len() > chars || !text.bytes().all(plain) {
            return None;
        }
        let authority = &rest[..rest.find(['/', '?', '#']).unwrap_or(rest.len())];
        let (host, port) = match authority.strip_prefix('[') {
            Some(rest) => {
                let (inside, after) = rest.split_once(']')?;
                inside.parse::<std::net::Ipv6Addr>().ok()?;
                (&authority[..inside.len() + 2], after)
            }
            None => {
                let end = authority.find(':').unwrap_or(authority.len());
                let (host, port) = authority.split_at(end);
                (is_name(host).then_some(host)?, port)
            }
        };
        let port_reads = match port.strip_prefix(':') {
            Some(digits) => digits.parse::<u16>().is_ok_and(|port| port > 0),
            None => port.is_empty(),
        };
        let allowed = match scheme {
            "https" => true,
            "http" => is_this_computer(host),
            _ => false,
        };
        (port_reads && allowed).then(|| Self {
            text: text.to_owned(),
            host: host.to_ascii_lowercase(),
        })
    }

    pub fn as_str(&self) -> &str {
        &self.text
    }

    /// The host's name, which a person is asked about.
    pub fn host(&self) -> &str {
        &self.host
    }

    /// The one parameter of the query that is called `name`. None where
    /// there is no such parameter, or more than one.
    pub(crate) fn parameter(&self, name: &str) -> Option<String> {
        let address = self.text.split('#').next()?;
        let (_, query) = address.split_once('?')?;
        let mut named = query.split('&').filter_map(|pair| {
            let (key, value) = pair.split_once('=').unwrap_or((pair, ""));
            // A name that is no text is another's, and none of this one.
            (unescaped(key).as_deref() == Some(name)).then_some(value)
        });
        match (named.next(), named.next()) {
            (Some(value), None) => unescaped(value),
            (_, _) => None,
        }
    }
}

/// Whether `host` is this computer by a name that no other answers to: only
/// there does anything go without TLS.
pub(crate) fn is_this_computer(host: &str) -> bool {
    matches!(host, "localhost" | "127.0.0.1" | "[::1]") || host.ends_with(".localhost")
}

/// A host by its name or its IPv4 address.
fn is_name(host: &str) -> bool {
    let label = |label: &str| {
        (1..=63).contains(&label.len())
            && label
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
    };
    host.len() <= 253 && host.split('.').all(label)
}

/// `text` with each `%` and its two digits as the byte they spell.
fn unescaped(text: &str) -> Option<String> {
    let mut bytes = Vec::with_capacity(text.len());
    let mut rest = text.bytes();
    while let Some(byte) = rest.next() {
        bytes.push(match byte {
            b'%' => {
                let mut digit = || char::from(rest.next()?).to_digit(16);
                let (high, low) = (digit()?, digit()?);
                u8::try_from(high << 4 | low).ok()?
            }
            other => other,
        });
    }
    String::from_utf8(bytes).ok()
}

/// Whether a home is on this computer, by a name that is never anybody
/// else's (RFC 6761). It alone may be gone to in the clear.
pub fn is_here(home: &Home) -> bool {
    is_this_computer(home.host())
}

/// One opening of the account pages: 32 random bytes, by which its return
/// is known.
#[derive(Clone, Copy)]
pub struct AttemptId([u8; 32]);

/// Compared in constant time: a stranger's link is held to the open one.
impl PartialEq for AttemptId {
    fn eq(&self, other: &Self) -> bool {
        prima::secret::eq_ct(&self.0, &other.0)
    }
}

impl Eq for AttemptId {}

impl std::fmt::Debug for AttemptId {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("an attempt")
    }
}

impl AttemptId {
    pub fn draw(draw: &dyn Draw) -> Self {
        Self(draw.bytes())
    }

    pub fn parse(text: &str) -> Option<Self> {
        prima::b64::decode_url(text)?.try_into().ok().map(Self)
    }

    pub fn encoded(&self) -> String {
        prima::b64::encode_url(&self.0)
    }
}

/// The state of a native grant: `n.` and 32 random bytes as 43 characters.
#[derive(Clone)]
pub struct GrantState(String);

impl PartialEq for GrantState {
    fn eq(&self, other: &Self) -> bool {
        prima::secret::eq_ct(self.0.as_bytes(), other.0.as_bytes())
    }
}

impl Eq for GrantState {}

impl std::fmt::Debug for GrantState {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("a grant's state")
    }
}

impl GrantState {
    pub fn parse(text: &str) -> Option<Self> {
        let drawn = prima::b64::decode_url(text.strip_prefix("n.")?)?;
        (drawn.len() == 32).then(|| Self(text.to_owned()))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// What a link says it brings back.
pub enum Return {
    /// The account pages wrote, or found, a key.
    Done {
        attempt: AttemptId,
        account: Identifier,
        kid: Digest,
    },
    /// No passkey was used.
    None { attempt: AttemptId },
    /// A provider's code for one grant.
    Grant {
        state: GrantState,
        code: Secret<String>,
    },
}

impl std::fmt::Debug for Return {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Done { .. } => "a finished sign-in",
            Self::None { .. } => "a sign-in without a passkey",
            Self::Grant { .. } => "a provider's code",
        })
    }
}

impl Return {
    /// The return `link` is, or none: any other path, parameter, length or
    /// spelling is no link of the app's, and none has a fragment.
    pub fn parse(link: &str) -> Option<Self> {
        if link.len() > MAX_LINK_CHARS || !link.is_ascii() || link.contains('#') {
            return None;
        }
        let rest = link.strip_prefix(SCHEME)?.strip_prefix(":/")?;
        let (path, query) = rest.split_once('?')?;
        match path {
            "account/done" => {
                let [attempt, account, kid] = parameters(query, ["attempt", "account", "kid"])?;
                Some(Self::Done {
                    attempt: AttemptId::parse(&attempt)?,
                    account: Identifier::parse(&account)?,
                    kid: Digest::parse(&kid).ok()?,
                })
            }
            "account/none" => {
                let [attempt] = parameters(query, ["attempt"])?;
                let attempt = AttemptId::parse(&attempt)?;
                Some(Self::None { attempt })
            }
            "oauth" => {
                let [state, code] = parameters(query, ["state", "code"])?;
                let sized = (1..=MAX_CODE_CHARS).contains(&code.len());
                let shown = code.bytes().all(|byte| byte.is_ascii_graphic());
                Some(Self::Grant {
                    state: GrantState::parse(&state)?,
                    code: (sized && shown).then(|| Secret::new(code))?,
                })
            }
            _ => None,
        }
    }
}

/// The value of each of `names` in `query`, which has each once and no
/// other.
fn parameters<const N: usize>(query: &str, names: [&str; N]) -> Option<[String; N]> {
    let pairs: Vec<(&str, &str)> = query
        .split('&')
        .map(|pair| pair.split_once('='))
        .collect::<Option<_>>()?;
    if pairs.len() != N {
        return None;
    }
    let mut values = names.map(|_| String::new());
    for (name, value) in names.iter().zip(&mut values) {
        let (_, given) = pairs.iter().find(|(key, _)| key == name)?;
        *value = unescaped(given)?;
    }
    Some(values)
}

#[cfg(test)]
mod tests {
    use super::*;

    const ATTEMPT: &str = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8";
    const ACCOUNT: &str = "per_4ee91ba73aee72e286aefcf58355ac22f64778aadfb55108293a65a9593fabb5";
    const KID: &str = "sha256:96aad24ea69f89ca7c75682731165eae5043b7395109b6246f21c3a4a72d1fb4";

    #[test]
    fn a_page_is_https_or_this_computers_own() {
        for (address, host) in [
            ("https://example.com", "example.com"),
            ("https://Example.com/a?b=c#d", "example.com"),
            ("https://example.com:8443/", "example.com"),
            ("https://[2001:db8::1]:8443/x", "[2001:db8::1]"),
            ("http://localhost:4000/x", "localhost"),
            ("http://127.0.0.1/", "127.0.0.1"),
            ("http://[::1]:80/", "[::1]"),
            ("https://example.com/a@b", "example.com"),
        ] {
            let page = Page::parse(address).unwrap_or_else(|| panic!("{address}"));
            assert_eq!((page.host(), page.as_str()), (host, address));
        }
        for address in [
            "",
            "https://",
            "example.com",
            "http://example.com",
            "http://localhost.example.com",
            "ftp://example.com",
            "javascript:alert(1)",
            "file:///etc/passwd",
            "HTTPS://example.com",
            "https://user@example.com",
            "https://user:pass@example.com",
            "https://example.com\\@evil.example",
            "https://exa\tmple.com",
            "https://example.com/ a",
            "https://example.com:0/",
            "https://example.com:99999/",
            "https://example.com:x/",
            "https://exämple.com/",
            "https://[::1/",
            "https://[::1]evil.example/",
            "https://a..b/",
        ] {
            assert!(Page::parse(address).is_none(), "{address}");
        }
        let long = format!("https://example.com/{}", "a".repeat(MAX_ADDRESS_CHARS - 20));
        assert!(Page::parse(&long).is_some());
        assert!(Page::parse(&format!("{long}a")).is_none());
    }

    #[test]
    fn a_parameter_is_there_once() {
        let read = |query: &str| {
            let page = Page::parse(&format!("https://provider.example/auth{query}")).unwrap();
            page.parameter("state")
        };
        assert_eq!(read("?a=1&state=n.x&b=2").as_deref(), Some("n.x"));
        assert_eq!(read("?state=n%2Ex").as_deref(), Some("n.x"));
        for query in [
            "",
            "?a=1",
            "?state=1&state=2",
            "?state=1&st%61te=2",
            "?state=%zz",
            "?state=%f",
            "?a=1#state=2",
            "?a=1#?state=2",
        ] {
            assert_eq!(read(query), None, "{query}");
        }
    }

    #[test]
    fn a_return_link_has_one_of_three_shapes() {
        let done =
            format!("run.cyfr.app:/account/done?attempt={ATTEMPT}&account={ACCOUNT}&kid={KID}");
        for link in [done.clone(), done.replace("sha256:", "sha256%3A")] {
            let Some(Return::Done {
                attempt,
                account,
                kid,
            }) = Return::parse(&link)
            else {
                panic!("{link}");
            };
            assert_eq!(attempt.encoded(), ATTEMPT);
            assert_eq!(
                (account.to_string(), kid.to_string()),
                (ACCOUNT.into(), KID.into())
            );
        }
        let none = format!("run.cyfr.app:/account/none?attempt={ATTEMPT}");
        assert!(matches!(Return::parse(&none), Some(Return::None { .. })));
        let oauth = format!("run.cyfr.app:/oauth?state=n.{ATTEMPT}&code=4%2F0Ab");
        let Some(Return::Grant { state, code }) = Return::parse(&oauth) else {
            panic!("expected valid oauth grant return link");
        };
        assert_eq!(state.as_str().len(), 45);
        assert_eq!(code.expose_secret(), "4/0Ab");

        for (idx, link) in [
            String::new(),
            done.replace("run.cyfr.app", "run.cyfr.app.evil"),
            done.replace(":/account", "://account"),
            done.replace("run.", "RUN."),
            format!("{done}&extra=1"),
            format!("{done}&kid={KID}"),
            done.replace("&kid=", "&key="),
            done.replace("done", "gone"),
            done.replace(ATTEMPT, &ATTEMPT[1..]),
            done.replace(KID, &KID[..KID.len() - 1]),
            done.replace("per_4e", "usr_4e"),
            format!("{none}#x"),
            none.replace(ATTEMPT, ""),
            oauth.replace("n.", "b."),
            oauth.replace("n.", ""),
            oauth.replace("n.", "n.A"),
            oauth.replace("code=4%2F0Ab", "code="),
            oauth.replace("4%2F0Ab", "a%0Ab"),
            oauth.replace("4%2F0Ab", &"a".repeat(MAX_CODE_CHARS + 1)),
            format!("{oauth}&scope=x"),
            format!("{oauth}#x"),
            "run.cyfr.app:/thread?id=1".to_owned(),
            "https://cyfr.run/account/done".to_owned(),
        ]
        .into_iter()
        .enumerate()
        {
            assert!(
                Return::parse(&link).is_none(),
                "expected invalid return link case {idx} to be rejected"
            );
        }
    }

    #[test]
    fn nothing_a_link_brings_is_printed() {
        let link = format!("run.cyfr.app:/account/none?attempt={ATTEMPT}");
        assert!(!format!("{:?}", Return::parse(&link)).contains(ATTEMPT));
        let state = GrantState::parse(&format!("n.{ATTEMPT}")).unwrap();
        assert!(!format!("{state:?}").contains(ATTEMPT));
    }
}
