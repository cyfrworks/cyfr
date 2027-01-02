// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Addresses: the pages a person is sent to, and the links that bring them
//! back.
//!
//! A return link is delivered by the operating system, which any other
//! program may imitate, so it is a stranger's text: two shapes are read,
//! with exactly their parameters, and nothing else is a link at all.

use std::net::{Ipv4Addr, Ipv6Addr};

use prima::Secret;
use prima::identity::Identifier;
use prima::identity::sign_in::{PasskeyAnswer, parse_fragment};
use prima::net::is_this_computer;
use prima::task::BoxFuture;

use crate::outside::Draw;
use crate::signin::Signed;

/// The private-use scheme every package registers (RFC 8252 §7.1).
pub const SCHEME: &str = crate::app::NAME;

/// The scheme of a home's private link (`prima::link`), which every package
/// registers too: one that is pressed is shown to its person (`Homes::returned`).
pub const HOME_SCHEME: &str = "cyfr";

/// The page that says how a CYFR of one's own is installed and started. It is
/// the one address a key of the host's own pages opens, and no page says it.
pub const GUIDE: &str = "https://github.com/cyfrworks/cyfr#quick-start";

/// Where a person finds each release of CYFR and what it brings, as they read it
/// on the page that asks about an update: no key opens it.
pub const RELEASES: &str = "github.com/cyfrworks/cyfr/releases";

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
    site: String,
}

impl std::fmt::Debug for Page {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "a page of {}", self.site)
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
                inside.parse::<Ipv6Addr>().ok()?;
                (&authority[..inside.len() + 2], after)
            }
            None => {
                let end = authority.find(':').unwrap_or(authority.len());
                let (host, port) = authority.split_at(end);
                (is_name(host).then_some(host)?, port)
            }
        };
        let own = match scheme {
            "https" => 443,
            "http" if is_this_computer(host) => 80,
            _ => return None,
        };
        let port = match port.strip_prefix(':') {
            Some(digits) => Some(port_of(digits)?),
            None if port.is_empty() => None,
            None => return None,
        };
        let mut site = shown(host)?;
        if let Some(port) = port.filter(|port| *port != own) {
            site.push_str(&format!(":{port}"));
        }
        Some(Self {
            text: text.to_owned(),
            site,
        })
    }

    pub fn as_str(&self) -> &str {
        &self.text
    }

    /// Where it is, which a person is asked about: its host as a browser
    /// writes it, and the port where that is not the scheme's own.
    pub fn site(&self) -> &str {
        &self.site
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

/// The port `digits` say, which are digits alone.
fn port_of(digits: &str) -> Option<u16> {
    let are_digits = digits.len() <= 5 && digits.bytes().all(|byte| byte.is_ascii_digit());
    let port = are_digits.then(|| digits.parse().ok()).flatten();
    port.filter(|port| *port > 0)
}

/// `host` as a browser writes it, so that one that is a number is shown as
/// the address it leads to. None where a browser has no such host.
fn shown(host: &str) -> Option<String> {
    if let Some(inside) = host.strip_prefix('[').and_then(|it| it.strip_suffix(']')) {
        let address: Ipv6Addr = inside.parse().ok()?;
        // An address of the older kind within one is written in its digits.
        return Some(match address.to_ipv4_mapped() {
            Some(_) => {
                let [.., high, low] = address.segments();
                format!("[::ffff:{high:x}:{low:x}]")
            }
            None => format!("[{address}]"),
        });
    }
    let last = host.rsplit('.').next().unwrap_or_default();
    let is_number = !last.is_empty() && last.bytes().all(|byte| byte.is_ascii_digit());
    if is_number || part_of(last).is_some() {
        return Some(address_of(host)?.to_string());
    }
    Some(host.to_ascii_lowercase())
}

/// The IPv4 address `host` is, by the reading every browser has of one
/// (WHATWG URL, "IPv4 parser"): one to four numbers, each in tens, eights or
/// sixteens, of which the last fills what the others leave.
fn address_of(host: &str) -> Option<Ipv4Addr> {
    let parts: Vec<u64> = host.split('.').map(part_of).collect::<Option<_>>()?;
    let (last, first) = parts.split_last().filter(|(_, first)| first.len() < 4)?;
    let mut address = 0;
    for part in first {
        address = address << 8 | u8::try_from(*part).ok().map(u64::from)?;
    }
    let room = 8 * (4 - u32::try_from(first.len()).ok()?);
    let address = (*last < 1 << room).then(|| address << room | last)?;
    u32::try_from(address).ok().map(Ipv4Addr::from)
}

/// The number `part` is.
fn part_of(part: &str) -> Option<u64> {
    let hex = part.strip_prefix("0x").or_else(|| part.strip_prefix("0X"));
    let (digits, radix) = match hex {
        // A browser reads `0x` as nothing at all.
        Some("") => return Some(0),
        Some(digits) => (digits, 16),
        None if part.len() > 1 && part.starts_with('0') => (part, 8),
        None => (part, 10),
    };
    let are_digits = digits.chars().all(|digit| digit.is_digit(radix));
    are_digits.then(|| u64::from_str_radix(digits, radix).ok())?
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

    /// What a proof names it by.
    pub(crate) fn bytes(&self) -> &[u8; 32] {
        &self.0
    }

    /// Whether it is these bytes, in constant time.
    pub(crate) fn is(&self, bytes: &[u8; 32]) -> bool {
        prima::secret::eq_ct(&self.0, bytes)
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
    /// What the account pages had a passkey sign, for one attempt.
    Done {
        attempt: AttemptId,
        account: Identifier,
        signed: Signed,
    },
    /// What they had a passkey sign to let this device in at a home, which is
    /// found by its challenge.
    LetIn(Box<PasskeyAnswer>),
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
            Self::LetIn(_) => "what lets a device in",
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
                let [attempt, signed] = parameters(query, ["attempt", "signed"])?;
                let attempt = AttemptId::parse(&attempt)?;
                let (account, signed) = Signed::read(&signed)?;
                Some(Self::Done {
                    attempt,
                    account,
                    signed,
                })
            }
            "account/let-in" => {
                let [answer] = parameters(query, ["answer"])?;
                let answer = PasskeyAnswer::read(&parse_fragment(&answer).ok()?).ok()?;
                Some(Self::LetIn(Box::new(answer)))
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

    /// The guide is a page a browser opens, and the part of the README it
    /// points at is there under that name.
    #[test]
    fn the_guide_is_a_page_that_is_there() {
        let page = Page::parse(GUIDE).unwrap();
        assert_eq!((page.as_str(), page.site()), (GUIDE, "github.com"));
        let readme = include_str!("../../../../README.md");
        assert!(GUIDE.ends_with("/cyfrworks/cyfr#quick-start"));
        assert!(readme.lines().any(|line| line == "## Quick start"));
    }

    #[test]
    fn a_page_is_https_or_this_computers_own() {
        for (address, site) in [
            ("https://example.com", "example.com"),
            ("https://example.com:8443/", "example.com:8443"),
            ("http://localhost:4000/x", "localhost:4000"),
            ("http://127.0.0.1/", "127.0.0.1"),
            ("http://[::1]:80/", "[::1]"),
            ("https://example.com/a@b", "example.com"),
        ] {
            let page = Page::parse(address).unwrap_or_else(|| panic!("{address}"));
            assert_eq!((page.site(), page.as_str()), (site, address));
        }
        for address in [
            "",
            "https://",
            "example.com",
            "http://example.com",
            "http://localhost.example.com",
            "http://h-hm66mhqsq43xng7g77b4uinxcp.localhost:4000/x",
            "http://H-HM66MHQSQ43XNG7G77B4UINXCP.localhost/",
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

    /// What the pages hand back for a new key, in the form a link carries it.
    fn signed() -> (Identifier, String) {
        let mut log = crate::testkit::FakeLog::new(1);
        log.passkey();
        let entry = log.signs(crate::keys::PublicKey([5; 32])).to_json();
        let account = log.account();
        let named = account.to_string().as_str().into();
        let all = prima::json::object([("account", named), ("entry", entry)]);
        (account, prima::identity::sign_in::fragment(&all))
    }

    #[test]
    fn a_return_link_has_one_of_three_shapes() {
        let (of, signed) = signed();
        let done = format!("{SCHEME}:/account/done?attempt={ATTEMPT}&signed={signed}");
        let Some(Return::Done {
            attempt,
            account,
            signed: Signed::Entry(_),
        }) = Return::parse(&done)
        else {
            panic!("{done}");
        };
        assert_eq!((attempt.encoded(), account), (ATTEMPT.to_owned(), of));
        let none = format!("{SCHEME}:/account/none?attempt={ATTEMPT}");
        assert!(matches!(Return::parse(&none), Some(Return::None { .. })));
        let oauth = format!("{SCHEME}:/oauth?state=n.{ATTEMPT}&code=4%2F0Ab");
        let Some(Return::Grant { state, code }) = Return::parse(&oauth) else {
            panic!("expected valid oauth grant return link");
        };
        assert_eq!(state.as_str().len(), 45);
        assert_eq!(code.expose_secret(), "4/0Ab");

        for (idx, link) in [
            String::new(),
            done.replace(SCHEME, &format!("{SCHEME}.evil")),
            done.replace(":/account", "://account"),
            done.replace(SCHEME, &SCHEME.to_uppercase()),
            format!("{done}&extra=1"),
            format!("{done}&signed={signed}"),
            done.replace("&signed=", "&entry="),
            done.replace("done", "gone"),
            done.replace(ATTEMPT, &ATTEMPT[1..]),
            done.replace(&signed, &signed[..signed.len() - 4]),
            done.replace(&signed, ""),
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
            format!("{SCHEME}:/thread?id=1"),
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
        let link = format!("{SCHEME}:/account/none?attempt={ATTEMPT}");
        assert!(!format!("{:?}", Return::parse(&link)).contains(ATTEMPT));
        let state = GrantState::parse(&format!("n.{ATTEMPT}")).unwrap();
        assert!(!format!("{state:?}").contains(ATTEMPT));
    }
}
