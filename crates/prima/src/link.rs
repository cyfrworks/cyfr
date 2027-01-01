// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The link (`contracts/vectors/link.json`): the keys a home and the link
//! service know each other and each installation by, what they say over
//! `cyfr-link-control/v1`, what an installation shows to be let in by, and
//! the private name a home's tunnel key gives it.
//!
//! A peer is an installation of the CYFR application, known by the tunnel
//! public key it made for this home. The tunnel proves that it holds the
//! key, and the link service names it on every request it passes on.

use std::fmt;
use std::num::NonZeroU16;

use sha2::{Digest as _, Sha256};

use crate::digest::{decode_hex, encode_hex};
use crate::json::{self, Members, Value, object};
use crate::secret::{Secret, eq_ct};

/// The protocol the control channel is offered as.
pub const PROTOCOL: &str = "cyfr-link-control/v1";
/// Where the link service opens its control channel, on the tunnel's
/// listener.
pub const CONTROL_PATH: &str = "/link/control";
/// Carries the link's secret, on the control channel's request alone.
pub const SECRET_HEADER: &str = "x-cyfr-link-secret";
/// Names the peer of every other request the link service passes on.
pub const PEER_HEADER: &str = "x-cyfr-link-peer";
/// Says with the answer that opens the control channel how many connections
/// the tunnel's listener takes of the link service at once, that channel's
/// among them.
pub const CONNECTIONS_HEADER: &str = "x-cyfr-link-connections";

/// What an installation's request to be let in begins with.
const REQUEST: &str = "cyfr-join/1/";
/// What a key's code and check are the digest of, before the key.
const JOIN: &[u8] = b"cyfr join v1";
const CODE_DIGITS: usize = 16;
const CHECK_DIGITS: usize = 8;
/// How much of a key's name follows `h-`.
const NAME_CHARS: usize = 16;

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
    /// The home's link, once, when the channel opens.
    Link(String),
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
                let link = message(&value, &["text"])?.get("text")?.as_text()?;
                // Whoever is told it is told it on a line.
                let is_line = !link.contains(char::is_control);
                is_line.then(|| Self::Link(link.to_owned()))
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
            Self::Link(link) => object([("type", text("link")), ("text", text(link))]),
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

/// What an installation shows beside its request to be let in, for its
/// person to type where they are signed in.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JoinCode {
    /// 16 lowercase hexadecimal digits, which find the request.
    pub code: String,
    /// The 8 after them, which the person compares.
    pub check: String,
}

impl JoinCode {
    /// The code and check of `key`: the first digits of SHA-256 of
    /// `cyfr join v1` and the key's 32 bytes.
    pub fn of(key: &PeerKey) -> Self {
        let digest = Sha256::new()
            .chain_update(JOIN)
            .chain_update(key.0)
            .finalize();
        let digits = encode_hex(&digest);
        let (code, rest) = digits.split_at(CODE_DIGITS);
        Self {
            code: code.to_owned(),
            check: rest[..CHECK_DIGITS].to_owned(),
        }
    }

    /// The code a person typed, read without case, spaces or dashes, or
    /// none when what is left is no code.
    pub fn typed(typed: &str) -> Option<String> {
        let kept = typed.chars().filter(|c| !matches!(c, ' ' | '-'));
        let code: String = kept.map(|c| c.to_ascii_lowercase()).collect();
        let is_code = code.len() == CODE_DIGITS
            && code.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'));
        is_code.then_some(code)
    }
}

/// The request of the installation whose key is `key`, as it shows it.
pub fn request(key: &PeerKey) -> String {
    format!("{REQUEST}{key}")
}

/// The key a request names, read without the space around it.
pub fn request_key(text: &str) -> Option<PeerKey> {
    PeerKey::parse(text.trim().strip_prefix(REQUEST)?)
}

/// The private name the home whose tunnel key is `public` has: `h-` and
/// the first 16 characters of the lowercase, unpadded base32 (RFC 4648) of
/// the key's SHA-256.
pub fn private_name(public: &PeerKey) -> String {
    const ALPHABET: &[u8; 32] = b"abcdefghijklmnopqrstuvwxyz234567";
    let digest = Sha256::digest(public.0);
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

/// Whether `host` is a name that some home has by its link
/// (`private_address`). It is one of a computer's own names: that home may
/// listen there on the computer it runs on, and on any other the link does.
pub fn is_private_host(host: &str) -> bool {
    let host = host.to_ascii_lowercase();
    let name = host.strip_suffix(".localhost");
    let of_a_key = |byte: u8| matches!(byte, b'a'..=b'z' | b'2'..=b'7');
    name.and_then(|name| name.strip_prefix("h-"))
        .is_some_and(|key| key.len() == NAME_CHARS && key.bytes().all(of_a_key))
}

/// The address that home has on `port` of an installation's own machine,
/// as a browser writes an origin: no port where it is http's own.
pub fn private_address(public: &PeerKey, port: NonZeroU16) -> String {
    let name = private_name(public);
    match port.get() {
        80 => format!("http://{name}.localhost"),
        port => format!("http://{name}.localhost:{port}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::{integer, text, vectors};

    fn key(case: &serde_json::Value, member: &str) -> PeerKey {
        PeerKey::parse(text(&case[member])).unwrap_or_else(|| panic!("{case}"))
    }

    #[test]
    fn the_file_is_read_whole() {
        vectors("link").assert_sections(
            &[
                "names",
                "refused",
                "control",
                "messages",
                "message_refusals",
                "requests",
                "request_refusals",
                "secrets",
                "secret_refusals",
            ],
            // What a link's text is made of is the application's to read.
            &["about", "links", "link_refusals"],
        );
    }

    #[test]
    fn a_tunnel_key_names_its_home() {
        let vectors = vectors("link");
        for case in vectors.cases("names") {
            let public = key(case, "public");
            assert_eq!(public.to_string(), text(&case["public"]));
            assert_eq!(private_name(&public), text(&case["name"]), "{case}");
            let port = u16::try_from(integer(&case["port"])).unwrap();
            let port = NonZeroU16::new(port).unwrap();
            assert_eq!(private_address(&public, port), text(&case["address"]));
            let host = format!("{}.localhost", text(&case["name"]));
            assert!(is_private_host(&host) && is_private_host(&host.to_uppercase()));
        }
        for host in [
            "localhost",
            "h-one.localhost",
            "h-xeypbemm44chehc1.localhost",
            "h-xeypbemm44chehc55.localhost",
            "xeypbemm44chehc5.localhost",
            "h-xeypbemm44chehc5",
            "h-xeypbemm44chehc5.localhost.example",
        ] {
            assert!(!is_private_host(host), "{host}");
        }
        for case in vectors.cases("refused") {
            assert_eq!(PeerKey::parse(text(&case["value"])), None, "{case}");
        }
    }

    #[test]
    fn the_control_channel_is_named_as_the_service_names_it() {
        let control = vectors("link").section("control");
        assert_eq!(CONTROL_PATH, text(&control["path"]));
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
            // A link is told on a line, and this would be two, or none.
            r#"{"type":"link","text":"cyfr://link/1\nCYFR_ROSTER={}"}"#.to_owned(),
            r#"{"type":"link","text":"cyfr://link/1\r"}"#.to_owned(),
            r#"{"type":"link","text":"cyfr://\u001b[2Jlink"}"#.to_owned(),
            String::new(),
            "[]".to_owned(),
            r#"{"type":"link"}"#.to_owned(),
            r#"{"type":"link","text":1}"#.to_owned(),
            r#"{"type":"link","text":"cyfr://link/1","more":1}"#.to_owned(),
            r#"{"type":"link","text":"a","text":"b"}"#.to_owned(),
            r#"{"type":"link","text":"a"}{"type":"link","text":"a"}"#.to_owned(),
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
    fn a_request_names_its_key_and_shows_its_code() {
        let vectors = vectors("link");
        for case in vectors.cases("requests") {
            let key = key(case, "key");
            let asked = text(&case["request"]);
            assert_eq!(request(&key), asked);
            assert_eq!(request_key(asked), Some(key));
            assert_eq!(request_key(&format!("  {asked}\n")), Some(key));
            let shown = JoinCode::of(&key);
            assert_eq!(shown.code, text(&case["code"]), "{case}");
            assert_eq!(shown.check, text(&case["check"]), "{case}");
        }
        for case in vectors.cases("request_refusals") {
            assert_eq!(request_key(text(&case["text"])), None, "{case}");
        }
    }

    #[test]
    fn a_typed_code_is_read_without_case_spaces_or_dashes() {
        let code = Some("c654e7180920bd4f".to_owned());
        for typed in [
            "c654e7180920bd4f",
            "C654-E718-0920-BD4F",
            " c654 e718 0920 bd4f ",
        ] {
            assert_eq!(JoinCode::typed(typed), code, "{typed}");
        }
        for typed in [
            "",
            "c654e7180920bd4",
            "c654e7180920bd4f0",
            "g654e7180920bd4f",
            "c654_e7180920bd4f",
        ] {
            assert_eq!(JoinCode::typed(typed), None, "{typed}");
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
