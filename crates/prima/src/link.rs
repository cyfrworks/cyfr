// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The link (`contracts/vectors/link.json`): its text, the keys a home and the
//! link service know each other and each installation by, what they say over
//! `cyfr-link-control/v1`, and the private name a home has by its link.
//!
//! A peer is an installation of the CYFR application, known by the tunnel
//! public key it made for this home. The tunnel proves that it holds the
//! key, and the link service names it on every request it passes on.

use std::fmt;
use std::num::NonZeroU16;

use sha2::{Digest as _, Sha256};

use crate::device::whose::HomeKey;
use crate::device::wire::Admission;
use crate::digest::{decode_hex, encode_hex};
use crate::identity::grammar::Home;
use crate::json::{self, Members, Value, object};
use crate::secret::{Secret, eq_ct};

/// The protocol the control channel is offered as.
pub const PROTOCOL: &str = "cyfr-link-control/v1";
/// Where the link service opens its control channel, on the tunnel's
/// listener.
pub const CONTROL_PATH: &str = "/link/control";
/// The host its request names: the service does not know the home's own name.
pub const CONTROL_HOST: &str = "cyfr-link.localhost";
/// Carries the link's secret, on the control channel's request alone.
pub const SECRET_HEADER: &str = "x-cyfr-link-secret";
/// Names the peer of every other request the link service passes on.
pub const PEER_HEADER: &str = "x-cyfr-link-peer";
/// Says with the answer that opens the control channel how many connections
/// the tunnel's listener takes of the link service at once, that channel's
/// among them.
pub const CONNECTIONS_HEADER: &str = "x-cyfr-link-connections";

/// Why a home refuses a peer that it does not list, whatever that asks.
pub const REFUSED: &str = "link_refused";

/// What every link begins with.
pub const LINK: &str = "cyfr://link/";
/// The page of a directory's that a home hands a link out by, for whoever may
/// have no CYFR app yet.
pub const PAGE: &str = "/open";
/// The version this release reads and writes: another wire has another.
const VERSION: &str = "1";
/// The most bytes a link is written in, without what it brings.
pub const MAX_LINK_BYTES: usize = 1_024;
/// How much of a key's name follows `h-`: 130 bits of its digest.
const NAME_CHARS: usize = 26;

/// A tunnel public key: 32 bytes, written as 64 lowercase hexadecimal
/// digits and no other way.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct PeerKey([u8; 32]);

impl PeerKey {
    pub fn parse(text: &str) -> Option<Self> {
        decode_hex(text).map(Self)
    }

    pub fn as_bytes(&self) -> &[u8; 32] {
        &self.0
    }

    pub fn hex(&self) -> String {
        encode_hex(&self.0)
    }
}

impl fmt::Display for PeerKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.hex())
    }
}

impl fmt::Debug for PeerKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}

/// The control channel's key, `CYFR_LINK_SECRET`: 64 lowercase hexadecimal
/// digits. It says nothing of itself.
pub struct LinkSecret(Secret<String>);

impl LinkSecret {
    pub fn parse(text: &str) -> Option<Self> {
        decode_hex::<32>(text).map(|_| Self(Secret::new(text.to_owned())))
    }

    /// Whether `presented` is this secret, in time that says nothing of
    /// where they differ.
    pub fn is(&self, presented: &str) -> bool {
        eq_ct(self.0.expose_secret().as_bytes(), presented.as_bytes())
    }
}

/// The path a peer's connection takes, as the link service reports it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Path {
    /// The service has a direct address for the peer.
    Direct,
    Relay,
    /// Nothing was heard of the peer for a while, as of one whose
    /// application closed: it is let in still, and is not connected.
    Away,
}

impl Path {
    pub const ALL: [Self; 3] = [Self::Direct, Self::Relay, Self::Away];

    pub const fn name(self) -> &'static str {
        match self {
            Self::Direct => "direct",
            Self::Relay => "relay",
            Self::Away => "away",
        }
    }

    fn parse(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|path| path.name() == name)
    }
}

/// What the link service says over the control channel.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FromService {
    /// Where the home's tunnel is, said first and once: a service whose tunnel
    /// is elsewhere is another, and opens a channel of its own. The home writes
    /// its link of that (`PlainLink::of`).
    Link { port: NonZeroU16, address: String },
    /// A key that is not connected asks to be.
    Admit(PeerKey),
    /// Every peer the service holds, each with the path it takes.
    Peers(Vec<(PeerKey, Path)>),
}

/// What a home says over the control channel.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FromEndpoint {
    /// Whether the key an `admit` named is let in.
    Answer { key: PeerKey, admit: bool },
    /// A key that is let in no more.
    Drop(PeerKey),
}

/// The object `text` is, with its type, when it holds `fields` beside the
/// type and nothing else.
fn message<'m>(value: &'m Value, fields: &[&str]) -> Option<&'m Members> {
    let members = value.as_object()?;
    let whole = members.len() == fields.len() + 1;
    let held = fields.iter().all(|field| members.contains_key(field));
    (whole && held).then_some(members)
}

fn key_of(members: &Members) -> Option<PeerKey> {
    PeerKey::parse(members.get("key")?.as_text()?)
}

fn text(text: &str) -> Value {
    Value::Text(text.to_owned())
}

impl FromService {
    /// The message one text frame is, or none when it is none: one object,
    /// its type and exactly that type's fields, every key a tunnel public
    /// key.
    pub fn read(frame: &str) -> Option<Self> {
        let value = json::read(frame.as_bytes()).ok()?;
        match value.get("type")?.as_text()? {
            "link" => {
                let members = message(&value, &["port", "address"])?;
                let port = u16::try_from(members.get("port")?.as_integer()?).ok()?;
                let (port, address) = (NonZeroU16::new(port)?, members.get("address")?.as_text()?);
                is_address(address).then(|| Self::Link {
                    port,
                    address: address.to_owned(),
                })
            }
            "admit" => key_of(message(&value, &["key"])?).map(Self::Admit),
            "peers" => {
                let members = message(&value, &["keys", "paths"])?;
                let keys = members.get("keys")?.as_list()?;
                let paths = members.get("paths")?.as_list()?;
                if keys.len() != paths.len() {
                    return None;
                }
                let peer = |(key, path): (&Value, &Value)| {
                    Some((
                        PeerKey::parse(key.as_text()?)?,
                        Path::parse(path.as_text()?)?,
                    ))
                };
                keys.iter()
                    .zip(paths)
                    .map(peer)
                    .collect::<Option<_>>()
                    .map(Self::Peers)
            }
            _ => None,
        }
    }

    pub fn write(&self) -> String {
        json::write(&match self {
            Self::Link { port, address } => object([
                ("type", text("link")),
                ("port", Value::Integer(u64::from(port.get()).into())),
                ("address", text(address)),
            ]),
            Self::Admit(key) => object([("type", text("admit")), ("key", text(&key.hex()))]),
            Self::Peers(peers) => {
                let keys = peers.iter().map(|(key, _)| text(&key.hex()));
                let paths = peers.iter().map(|(_, path)| text(path.name()));
                object([
                    ("type", text("peers")),
                    ("keys", Value::List(keys.collect())),
                    ("paths", Value::List(paths.collect())),
                ])
            }
        })
    }
}

impl FromEndpoint {
    /// The message one text frame is, as the link service reads a home's.
    pub fn read(frame: &str) -> Option<Self> {
        let value = json::read(frame.as_bytes()).ok()?;
        match value.get("type")?.as_text()? {
            "answer" => {
                let members = message(&value, &["key", "admit"])?;
                let admit = members.get("admit")?.as_bool()?;
                key_of(members).map(|key| Self::Answer { key, admit })
            }
            "drop" => key_of(message(&value, &["key"])?).map(Self::Drop),
            _ => None,
        }
    }

    pub fn write(&self) -> String {
        json::write(&match self {
            Self::Answer { key, admit } => object([
                ("type", text("answer")),
                ("key", text(&key.hex())),
                ("admit", Value::Bool(*admit)),
            ]),
            Self::Drop(key) => object([("type", text("drop")), ("key", text(&key.hex()))]),
        })
    }
}

/// Why a text leads nowhere.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NoLink {
    /// It is a link of a later version than this release reads.
    Newer,
    NotOne,
}

/// Whether `text` has the form of a tunnel's address, which is tailcat's own
/// of today. A link of version 1 is kept for years, and is read in that form
/// whatever form a later tailcat writes. What it names is for
/// `cyfr-dial` to read (`apps/codex/internal/link`), which goes there.
fn is_address(text: &str) -> bool {
    let spells = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_');
    text.strip_prefix("tc")
        .is_some_and(|rest| !rest.is_empty() && rest.bytes().all(spells))
}

/// A link that leads to a home, and brings nothing that lets anybody in:
/// `cyfr://link/1/<port>/<address>/<home key>`.
///
/// It says nothing of itself: whoever has it can knock.
#[derive(Clone, PartialEq, Eq)]
pub struct PlainLink {
    text: String,
    home_key: HomeKey,
    port: NonZeroU16,
}

impl fmt::Debug for PlainLink {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a link")
    }
}

impl PlainLink {
    /// The link to the home whose lasting key is `home_key`, by its tunnel at
    /// `address`. None for an address that is none, or that makes it too long.
    pub fn of(port: NonZeroU16, address: &str, home_key: HomeKey) -> Option<Self> {
        let text = format!("{LINK}{VERSION}/{port}/{address}/{home_key}");
        (is_address(address) && text.len() <= MAX_LINK_BYTES).then_some(Self {
            text,
            home_key,
            port,
        })
    }

    pub fn parse(text: &str) -> Result<Self, NoLink> {
        match Given::parse(text)? {
            Given {
                link,
                admission: None,
            } => Ok(link),
            Given { .. } => Err(NoLink::NotOne),
        }
    }

    pub fn as_str(&self) -> &str {
        &self.text
    }

    /// The key that whoever is there has to show before anything is said to
    /// them.
    pub const fn home_key(&self) -> &HomeKey {
        &self.home_key
    }

    /// The same home's, once its tunnel is at `address`.
    pub fn moved(&self, address: &str) -> Option<Self> {
        Self::of(self.port, address, self.home_key)
    }

    /// The address the home has by it.
    pub fn home(&self) -> String {
        private_address(&self.home_key, self.port)
    }

    /// The link as a home hands it out, by `PAGE` at the origin of its
    /// `directory`, with the code of an `invitation` where it brings one. What
    /// follows the page's `#` is what follows `LINK`, with a slash for the `#` of
    /// that, and no browser sends it anywhere. A setup link is never given to a
    /// page.
    pub fn page(&self, directory: &Home, invitation: Option<&str>) -> String {
        let rest = &self.text[LINK.len()..];
        let brings = invitation.map(|code| format!("/invite/{code}"));
        let brings = brings.unwrap_or_default();
        format!("{}{PAGE}#{rest}{brings}", directory.as_str())
    }
}

/// What a person was given: a link, and what lets them in where it is a setup
/// link or an invitation. `cyfr-dial` is handed the link alone, and nobody is
/// told whose page it came by: any page can hold any link.
#[derive(Debug)]
pub struct Given {
    pub link: PlainLink,
    pub admission: Option<Admission>,
}

impl Given {
    /// What `text` is, a link as `LINK` begins one or as a page has it
    /// (`PlainLink::page`). One of a later version is that, whatever follows its
    /// version.
    pub fn parse(text: &str) -> Result<Self, NoLink> {
        if let Some(rest) = text.strip_prefix(LINK) {
            return Self::versioned(rest);
        }
        let (page, rest) = text.split_once('#').ok_or(NoLink::NotOne)?;
        let directory = page.strip_suffix(PAGE).and_then(Home::parse);
        if directory.is_none() || rest.contains('#') {
            return Err(NoLink::NotOne);
        }
        Self::versioned(&rest.replacen("/invite/", "/invite#", 1))
    }

    /// The link that `rest` is, which follows `LINK`.
    fn versioned(rest: &str) -> Result<Self, NoLink> {
        let (version, rest) = rest.split_once('/').ok_or(NoLink::NotOne)?;
        let is_number = !version.starts_with('0') && version.bytes().all(|b| b.is_ascii_digit());
        if version.is_empty() || !is_number {
            return Err(NoLink::NotOne);
        }
        if version != VERSION {
            return Err(NoLink::Newer);
        }
        Self::of(rest).ok_or(NoLink::NotOne)
    }

    /// The link of which `rest` follows the version.
    fn of(rest: &str) -> Option<Self> {
        let (body, secret) = match rest.split_once('#') {
            Some((body, secret)) => (body, Some(secret)),
            None => (rest, None),
        };
        let mut parts = body.split('/');
        let (port, address, key) = (parts.next()?, parts.next()?, parts.next()?);
        let (role, more) = (parts.next(), parts.next());
        let number: NonZeroU16 = port.parse().ok()?;
        if number.to_string() != port || more.is_some() {
            return None;
        }
        let admission = match (role, secret) {
            (None, None) => None,
            (Some("setup"), Some(token)) => Some(Admission::setup(token)?),
            (Some("invite"), Some(code)) => Some(Admission::invitation(code)?),
            (_, _) => return None,
        };
        let link = PlainLink::of(number, address, HomeKey::parse(key)?)?;
        Some(Self { link, admission })
    }
}

/// The private name of the home whose lasting key is `home_key`: `h-` and the
/// first 26 characters of the lowercase, unpadded base32 (RFC 4648) of the
/// key's SHA-256. It is the home's for as long as the key is, whatever tunnel
/// leads to it.
pub fn private_name(home_key: &HomeKey) -> String {
    const ALPHABET: &[u8; 32] = b"abcdefghijklmnopqrstuvwxyz234567";
    let digest = Sha256::digest(home_key.as_bytes());
    let mut name = String::from("h-");
    // Five bits a character, from the first bit on.
    for at in 0..NAME_CHARS {
        let (byte, bit) = (at * 5 / 8, at * 5 % 8);
        let pair = u16::from(digest[byte]) << 8 | u16::from(digest[byte + 1]);
        let five = (pair >> (11 - bit)) & 31;
        name.push(char::from(ALPHABET[usize::from(five)]));
    }
    name
}

/// The host that the home whose lasting key is `home_key` has by its link.
pub fn private_host(home_key: &HomeKey) -> String {
    format!("{}.localhost", private_name(home_key))
}

/// Whether `host` is a name that some home has by its link
/// (`private_address`). It ends as a name of this computer does, and nothing
/// of that home listens here: only the link leads to it.
pub fn is_private_host(host: &str) -> bool {
    let host = host.to_ascii_lowercase();
    let name = host.strip_suffix(".localhost");
    let of_a_key = |byte: u8| matches!(byte, b'a'..=b'z' | b'2'..=b'7');
    name.and_then(|name| name.strip_prefix("h-"))
        .is_some_and(|key| key.len() == NAME_CHARS && key.bytes().all(of_a_key))
}

/// The address that home has on `port` of an installation's own machine,
/// as a browser writes an origin: no port where it is http's own.
pub fn private_address(home_key: &HomeKey, port: NonZeroU16) -> String {
    let host = private_host(home_key);
    match port.get() {
        80 => format!("http://{host}"),
        port => format!("http://{host}:{port}"),
    }
}

/// Whether `said`, an answer that something is forbidden, is a home's own that it
/// does not list the peer that asked. What is before the home may forbid as well,
/// and says nothing of that.
pub fn is_refused(said: &[u8]) -> bool {
    let said = json::read(said).ok();
    let reason = said.as_ref().and_then(|said| said.get("reason"));
    reason.and_then(Value::as_text) == Some(REFUSED)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::{integer, text, vectors};

    fn home_key(case: &serde_json::Value) -> HomeKey {
        HomeKey::parse(text(&case["home_key"])).unwrap_or_else(|| panic!("{case}"))
    }

    fn port(case: &serde_json::Value) -> NonZeroU16 {
        let port = u16::try_from(integer(&case["port"])).unwrap();
        NonZeroU16::new(port).unwrap()
    }

    #[test]
    fn a_peer_that_is_not_listed_is_told_so_by_the_home_alone() {
        let refused = br#"{"class":"forbidden","reason":"link_refused","message":"No."}"#;
        assert!(is_refused(refused));
        for other in [
            &b"Forbidden\n"[..],
            b"",
            b"{}",
            br#"{"reason":"another_host"}"#,
            br#"{"reason":["link_refused"]}"#,
            br#"{"message":"link_refused"}"#,
        ] {
            assert!(!is_refused(other), "{}", other.escape_ascii());
        }
    }

    #[test]
    fn the_file_is_read_whole() {
        vectors("link").assert_sections(
            &[
                "keys",
                "names",
                "refused",
                "control",
                "messages",
                "message_refusals",
                "links",
                "link_refusals",
                "pages",
                "page_refusals",
                "secrets",
                "secret_refusals",
            ],
            // What is said to `cyfr-dial` is the application's.
            &["about", "dials", "pipe"],
        );
    }

    #[test]
    fn a_tunnel_key_is_spelled_one_way() {
        let vectors = vectors("link");
        for case in vectors.cases("keys") {
            let said = text(&case["public"]);
            assert_eq!(PeerKey::parse(said).unwrap().to_string(), said);
        }
        for case in vectors.cases("refused") {
            assert_eq!(PeerKey::parse(text(&case["value"])), None, "{case}");
        }
    }

    #[test]
    fn a_homes_lasting_key_names_it() {
        for case in vectors("link").cases("names") {
            let key = home_key(case);
            assert_eq!(private_name(&key), text(&case["name"]), "{case}");
            assert_eq!(private_address(&key, port(case)), text(&case["address"]));
            let host = format!("{}.localhost", text(&case["name"]));
            assert!(is_private_host(&host) && is_private_host(&host.to_uppercase()));
        }
        let name = "h-abcdefghijklmnopqrstuvwxyz";
        assert!(is_private_host(&format!("{name}.localhost")));
        for host in [
            "localhost".to_owned(),
            "h-one.localhost".to_owned(),
            name.to_owned(),
            format!("{name}.localhost.example"),
            format!("{name}2.localhost"),
            format!("{}.localhost", &name[..27]),
            format!("{}1.localhost", &name[..27]),
            format!("{}.localhost", &name[2..]),
        ] {
            assert!(!is_private_host(&host), "{host}");
        }
    }

    #[test]
    fn the_control_channel_is_named_as_the_service_names_it() {
        let control = vectors("link").section("control");
        assert_eq!(CONTROL_PATH, text(&control["path"]));
        assert_eq!(CONTROL_HOST, text(&control["host"]));
        assert_eq!(PROTOCOL, text(&control["protocol"]));
        assert_eq!(SECRET_HEADER, text(&control["secret_header"]));
        assert_eq!(PEER_HEADER, text(&control["peer_header"]));
        assert_eq!(CONNECTIONS_HEADER, text(&control["connections_header"]));
    }

    /// The document a message is written as, whatever the order of its
    /// members.
    fn written(frame: &str) -> serde_json::Value {
        serde_json::from_str(frame).unwrap()
    }

    #[test]
    fn each_side_reads_what_the_other_says_and_writes_it_back() {
        let vectors = vectors("link");
        let mut kinds = Vec::new();
        for case in vectors.cases("messages") {
            let (message, frame) = (&case["message"], case["message"].to_string());
            let again = match text(&case["from"]) {
                "service" => {
                    assert_eq!(FromEndpoint::read(&frame), None, "{case}");
                    let read = FromService::read(&frame).unwrap_or_else(|| panic!("{case}"));
                    assert_eq!(FromService::read(&read.write()).as_ref(), Some(&read));
                    read.write()
                }
                "endpoint" => {
                    assert_eq!(FromService::read(&frame), None, "{case}");
                    let read = FromEndpoint::read(&frame).unwrap_or_else(|| panic!("{case}"));
                    read.write()
                }
                other => panic!("{other}"),
            };
            assert_eq!(&written(&again), message, "{case}");
            kinds.push(text(&message["type"]));
        }
        kinds.dedup();
        assert_eq!(kinds, ["link", "admit", "peers", "answer", "drop"]);
        // A home writes its own with their members by name.
        let key = PeerKey([0x6b; 32]);
        assert_eq!(
            FromEndpoint::Answer { key, admit: false }.write(),
            format!(r#"{{"admit":false,"key":"{key}","type":"answer"}}"#)
        );
        assert_eq!(
            FromEndpoint::Drop(key).write(),
            format!(r#"{{"key":"{key}","type":"drop"}}"#)
        );
    }

    #[test]
    fn what_is_no_message_of_a_homes_is_none() {
        for case in vectors("link").cases("message_refusals") {
            assert_eq!(FromEndpoint::read(text(&case["text"])), None, "{case}");
        }
    }

    #[test]
    fn what_is_no_message_of_the_services_is_none() {
        let key = "6b".repeat(32);
        for frame in [
            String::new(),
            "[]".to_owned(),
            r#"{"type":"link"}"#.to_owned(),
            r#"{"type":"link","port":4000}"#.to_owned(),
            r#"{"type":"link","address":"tcAA"}"#.to_owned(),
            r#"{"type":"link","port":0,"address":"tcAA"}"#.to_owned(),
            r#"{"type":"link","port":65536,"address":"tcAA"}"#.to_owned(),
            r#"{"type":"link","port":"4000","address":"tcAA"}"#.to_owned(),
            r#"{"type":"link","port":4000,"address":1}"#.to_owned(),
            // What is told goes into a link as it stands.
            r#"{"type":"link","port":4000,"address":""}"#.to_owned(),
            r#"{"type":"link","port":4000,"address":"tc"}"#.to_owned(),
            r#"{"type":"link","port":4000,"address":"AA"}"#.to_owned(),
            r#"{"type":"link","port":4000,"address":"tcA/A"}"#.to_owned(),
            r#"{"type":"link","port":4000,"address":"tcA\nA"}"#.to_owned(),
            r#"{"type":"link","port":4000,"address":"tcAA","more":1}"#.to_owned(),
            r#"{"type":"link","port":4000,"address":"tcAA","port":4030}"#.to_owned(),
            format!(r#"{{"type":"admit","key":"{}"}}"#, key.to_uppercase()),
            format!(r#"{{"type":"admit","key":"nodekey:{key}"}}"#),
            format!(r#"{{"type":"admit","key":"{key}","admit":true}}"#),
            format!(r#"{{"type":"peers","keys":["{key}"],"paths":[]}}"#),
            format!(r#"{{"type":"peers","keys":["{key}"],"paths":["near"]}}"#),
            format!(r#"{{"type":"peers","keys":["{key}"]}}"#),
            format!(r#"{{"type":"peers","keys":"{key}","paths":"direct"}}"#),
            format!(r#"{{"type":"answer","key":"{key}","admit":true}}"#),
            format!(r#"{{"key":"{key}"}}"#),
        ] {
            assert_eq!(FromService::read(&frame), None, "{frame}");
        }
    }

    #[test]
    fn a_link_is_read_by_its_form() {
        let vectors = vectors("link");
        for case in vectors.cases("links") {
            let said = text(&case["text"]);
            let given = Given::parse(said).unwrap_or_else(|why| panic!("{why:?}: {case}"));
            let of = PlainLink::of(port(case), text(&case["tailcat"]), home_key(case));
            assert_eq!(of.as_ref(), Some(&given.link));
            assert_eq!(given.link.home_key(), &home_key(case));
            assert_eq!(given.link.home(), text(&case["home"]));
            let plain = given.link.as_str();
            assert_eq!(PlainLink::parse(plain).as_ref().unwrap(), &given.link);
            let (role, secret) = match &given.admission {
                Some(Admission::Setup(token)) => ("setup", token.expose_secret().as_str()),
                Some(Admission::Invitation(code)) => ("invite", code.expose_secret().as_str()),
                None => ("", ""),
            };
            assert_eq!(role, text(&case["role"]), "{case}");
            assert_eq!(secret, text(&case["secret"]), "{case}");
            if role.is_empty() {
                assert_eq!(plain, said);
            } else {
                assert_eq!(PlainLink::parse(said), Err(NoLink::NotOne), "{case}");
                assert_eq!(format!("{plain}/{role}#{secret}"), said);
            }
            // It is in no word that is printed of it.
            assert!(!format!("{given:?}").contains(text(&case["tailcat"])));
        }
        let mut by_address = 0;
        for case in vectors.cases("link_refusals") {
            let read = Given::parse(text(&case["text"])).map(drop);
            if case["by_address"] == true {
                // Whoever opens it finds that.
                by_address += 1;
                assert_eq!(read, Ok(()), "{case}");
                continue;
            }
            let newer = case["newer"].as_bool().unwrap();
            let why = if newer { NoLink::Newer } else { NoLink::NotOne };
            assert_eq!(read, Err(why), "{case}");
        }
        assert_eq!(by_address, 3);
        let key = HomeKey::of([7; 32]);
        let long = |more: usize| format!("{LINK}{VERSION}/4000/tc{}/{key}", "A".repeat(more));
        let most = MAX_LINK_BYTES - long(0).len();
        let longest = Given::parse(&long(most)).unwrap().link;
        assert!(Given::parse(&long(most + 1)).is_err());
        // What it brings comes on top.
        let code = crate::b64::encode_url(&[7; 32]);
        let whole = format!("{}/invite#{code}", longest.as_str());
        assert_eq!(Given::parse(&whole).unwrap().link, longest);
    }

    #[test]
    fn a_page_hands_out_the_same_link_and_never_one_that_sets_up() {
        let vectors = vectors("link");
        for case in vectors.cases("pages") {
            let (said, whole) = (text(&case["page"]), text(&case["text"]));
            let given = Given::parse(said).unwrap_or_else(|why| panic!("{why:?}: {case}"));
            let invitation = match &given.admission {
                Some(Admission::Invitation(code)) => Some(code.expose_secret().as_str()),
                Some(Admission::Setup(_)) => panic!("{case}"),
                None => None,
            };
            let directory = Home::parse(text(&case["directory"])).unwrap();
            assert_eq!(given.link.page(&directory, invitation), said);
            let plain = given.link.as_str();
            let same = invitation.map(|code| format!("{plain}/invite#{code}"));
            assert_eq!(same.as_deref().unwrap_or(plain), whole);
        }
        for case in vectors.cases("page_refusals") {
            let newer = case["newer"].as_bool().unwrap();
            let why = if newer { NoLink::Newer } else { NoLink::NotOne };
            let read = Given::parse(text(&case["text"])).map(drop);
            assert_eq!(read, Err(why), "{case}");
        }
    }

    #[test]
    fn the_links_secret_is_spelled_one_way_and_says_nothing() {
        let vectors = vectors("link");
        for case in vectors.cases("secrets") {
            let said = text(&case["text"]);
            let secret = LinkSecret::parse(said).unwrap_or_else(|| panic!("{case}"));
            assert!(secret.is(said));
            assert!(!secret.is(&said.replacen('0', "1", 1)));
            assert!(!secret.is(&said[1..]));
            assert!(!secret.is(""));
        }
        for case in vectors.cases("secret_refusals") {
            assert!(LinkSecret::parse(text(&case["text"])).is_none(), "{case}");
        }
        static_assertions::assert_not_impl_any!(LinkSecret: fmt::Debug, fmt::Display, Clone);
    }
}
