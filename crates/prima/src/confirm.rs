// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-confirmation/v1`: what a person signs to confirm one change.
//!
//! The record says the whole change: the home, the person, the operation,
//! the hash of its arguments and the very words they are shown. They sign
//! its digest (`identity::sign_in`), so what they saw is what is done.

use std::collections::BTreeMap;
use std::fmt;
use std::net::Ipv4Addr;

use crate::b64;
use crate::digest::Digest;
use crate::id::{AthanorId, PersonId};
use crate::identity::grammar::{
    Fields, Home, Invalid, bytes, canonical, encoded, is_host, is_shown, number, text, time,
    written,
};
use crate::identity::sign_in::MAX_FRAGMENT_BYTES;
use crate::json::{Members, Value};
use crate::op::OpName;

/// The protocol a record names.
pub const PROTOCOL: &str = "cyfr-confirmation/v1";

const REFERENCE_PROTOCOL: &str = "cyfr-confirmation-ref/v1";

/// The most bytes a text of a preview spans.
pub const MAX_TEXT_BYTES: usize = 1_024;
/// The most details a preview shows.
pub const MAX_DETAILS: usize = 32;
/// The most items one detail lists.
pub const MAX_ITEMS: usize = 64;
const MAX_LABEL_BYTES: usize = 255;

/// The most bytes a preview's canonical form spans: a request that carries
/// the record fits one fragment, with room for the rest of it.
pub const MAX_PREVIEW_BYTES: usize = MAX_FRAGMENT_BYTES * 3 / 4 - 3_072;

/// The name a record carries for its card: `cnr_` and a hash of the card's
/// id, which alone would let its reader answer for it.
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub struct Reference(Digest);

impl Reference {
    /// The reference of the card whose id is `id`.
    pub fn of(id: &str) -> Self {
        Self(Digest::of(format!("{REFERENCE_PROTOCOL}{id}").as_bytes()))
    }

    pub fn parse(text: &str) -> Option<Self> {
        let bytes = b64::decode_url(text.strip_prefix("cnr_")?)?;
        bytes.try_into().ok().map(Digest::from_bytes).map(Self)
    }
}

impl fmt::Display for Reference {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "cnr_{}", b64::encode_url(self.0.as_bytes()))
    }
}

impl fmt::Debug for Reference {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}

/// Why a record is none a person may be asked to sign.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Unconfirmable {
    Invalid(Invalid),
    /// The relying party is neither the home's host nor a domain above it.
    InvalidRpId,
    /// The preview is of another home or another operation than the record.
    PreviewMismatch,
    /// A detail is named as a secret is.
    SecretInPreview,
    /// A detail, or the whole preview where none is named, is too long.
    TooLong(Option<String>),
    /// A detail holds text that cannot be shown.
    NotShown(String),
}

impl Unconfirmable {
    pub const fn name(&self) -> &'static str {
        match self {
            Self::Invalid(why) => why.name(),
            Self::InvalidRpId => "invalid_rp_id",
            Self::PreviewMismatch => "preview_mismatch",
            Self::SecretInPreview => "secret_in_preview",
            Self::TooLong(_) => "too_long",
            Self::NotShown(_) => "not_shown",
        }
    }
}

impl From<Invalid> for Unconfirmable {
    fn from(why: Invalid) -> Self {
        Self::Invalid(why)
    }
}

/// What one detail of a preview says.
#[derive(Clone, PartialEq, Eq)]
pub enum Detail {
    Text(String),
    List(Vec<String>),
}

impl fmt::Debug for Detail {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Text(text) => write!(f, "{} bytes", text.len()),
            Self::List(items) => write!(f, "a list of {}", items.len()),
        }
    }
}

/// A change as its person is shown it.
#[derive(Clone, PartialEq, Eq)]
pub struct Preview {
    pub home: Home,
    /// The athanor's name, as its person gave it.
    pub athanor: String,
    pub operation: OpName,
    pub resource: Option<String>,
    pub details: BTreeMap<String, Detail>,
    /// Each detail's name and what it is called to a person, in the order
    /// they are shown.
    pub labels: Vec<(String, String)>,
    /// Whether the change is one CYFR itself ships.
    pub known: bool,
}

/// Which change it is and never what it is of.
impl fmt::Debug for Preview {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "a preview of {} with {:?}", self.operation, self.details)
    }
}

/// The change a person is asked to confirm.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Record {
    pub id: Reference,
    pub home: Home,
    /// The relying party a passkey of the account answers for.
    pub rp_id: String,
    pub athanor: AthanorId,
    pub person: PersonId,
    pub operation: OpName,
    pub args_digest: Digest,
    /// Which row of the confirmation table the change is.
    pub action: String,
    pub preview: Preview,
    pub challenge: [u8; 32],
    pub expires_at: u64,
}

const RECORD: [&str; 12] = [
    "protocol",
    "id",
    "home",
    "rp_id",
    "athanor",
    "person",
    "operation",
    "args_digest",
    "action",
    "preview",
    "challenge",
    "expires_at",
];

fn operation(value: &Value) -> Option<OpName> {
    OpName::parse(value.as_text()?)
}

/// `first` and then up to `more` lowercase letters, digits and `_`.
fn is_word(text: &str, more: usize) -> bool {
    let rest = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_';
    text.as_bytes().first().is_some_and(u8::is_ascii_lowercase)
        && text.len() <= 1 + more
        && text.bytes().all(rest)
}

impl Record {
    pub fn read(value: &Value) -> Result<Self, Unconfirmable> {
        let fields = Fields::of(value, "confirmation")?;
        fields.protocol(PROTOCOL)?;
        fields.only(&RECORD, &[])?;
        let id = fields.need("id", |value| Reference::parse(value.as_text()?))?;
        let home = fields.need("home", Home::read)?;
        let rp_id = fields.need("rp_id", Value::as_text)?;
        if !is_rp_of(rp_id, home.host()) {
            return Err(Unconfirmable::InvalidRpId);
        }
        let athanor = fields.need("athanor", |value| AthanorId::parse(value.as_text()?).ok())?;
        let person = fields.need("person", |value| PersonId::parse(value.as_text()?).ok())?;
        let operation = fields.need("operation", operation)?;
        let args_digest =
            fields.need("args_digest", |value| Digest::parse(value.as_text()?).ok())?;
        let action = fields.need("action", |value| {
            value.as_text().filter(|text| is_word(text, 62))
        })?;
        let preview = Preview::read(fields.need("preview", Some)?)?;
        if preview.home != home || preview.operation != operation {
            return Err(Unconfirmable::PreviewMismatch);
        }
        Ok(Self {
            id,
            rp_id: rp_id.to_owned(),
            home,
            athanor,
            person,
            operation,
            args_digest,
            action: action.to_owned(),
            preview,
            challenge: fields.need("challenge", bytes)?,
            expires_at: fields.need("expires_at", time)?,
        })
    }

    pub fn to_json(&self) -> Value {
        let text = |text: &str| Value::from(text);
        let members = [
            text(PROTOCOL),
            text(&self.id.to_string()),
            text(self.home.as_str()),
            text(&self.rp_id),
            text(&self.athanor.to_string()),
            text(&self.person.to_string()),
            text(self.operation.as_str()),
            text(&self.args_digest.to_string()),
            text(&self.action),
            self.preview.to_json(),
            encoded(&self.challenge),
            number(self.expires_at),
        ];
        Value::Object(RECORD.map(str::to_owned).into_iter().zip(members).collect())
    }

    /// What the person signs, by way of a request that names it.
    pub fn digest(&self) -> Digest {
        Digest::of(written(&self.to_json()).as_bytes())
    }
}

/// Whether `rp_id` is `host` or a domain above it. A name of one label is
/// above every domain of its kind and nobody's own (`com`), and nothing is
/// above an address.
fn is_rp_of(rp_id: &str, host: &str) -> bool {
    let above = || {
        let below = host.strip_suffix(rp_id);
        below.is_some_and(|below| below.ends_with('.'))
            && rp_id.contains('.')
            && host.parse::<Ipv4Addr>().is_err()
    };
    is_host(rp_id) && (rp_id == host || above())
}

impl Preview {
    pub fn read(value: &Value) -> Result<Self, Unconfirmable> {
        let fields = Fields::of(value, "preview")?;
        fields.only(
            &["home", "athanor", "operation"],
            &["resource", "details", "labels", "known"],
        )?;
        let shown = |value| text(value, MAX_TEXT_BYTES);
        let home = fields.need("home", Home::read)?;
        let athanor = fields.need("athanor", shown)?;
        let operation = fields.need("operation", operation)?;
        let resource = fields.may("resource", shown)?;
        let details = match fields.may("details", Value::as_object)? {
            None => BTreeMap::new(),
            Some(details) => read_details(details)?,
        };
        let labels = fields.may("labels", |value| labels(value, &details))?;
        let known = fields.may("known", |value| value.as_bool().filter(|known| *known))?;
        if canonical(value)?.len() > MAX_PREVIEW_BYTES {
            return Err(Unconfirmable::TooLong(longest(&details)));
        }
        Ok(Self {
            home,
            athanor,
            operation,
            resource,
            details,
            labels: labels.unwrap_or_default(),
            known: known.is_some(),
        })
    }

    pub fn to_json(&self) -> Value {
        let mut members = Members::new();
        let mut put = |name: &str, value: Value| {
            members.insert(name.to_owned(), value);
        };
        put("home", self.home.as_str().into());
        put("athanor", self.athanor.as_str().into());
        put("operation", self.operation.as_str().into());
        if let Some(resource) = &self.resource {
            put("resource", resource.as_str().into());
        }
        if !self.details.is_empty() {
            let detail = |(name, detail): (&String, &Detail)| (name.clone(), detail.to_json());
            put(
                "details",
                Value::Object(self.details.iter().map(detail).collect()),
            );
        }
        if !self.labels.is_empty() {
            let label = |(name, label): &(String, String)| {
                Value::List(vec![name.as_str().into(), label.as_str().into()])
            };
            put(
                "labels",
                Value::List(self.labels.iter().map(label).collect()),
            );
        }
        if self.known {
            put("known", Value::Bool(true));
        }
        Value::Object(members)
    }
}

impl Detail {
    fn read(value: &Value) -> Option<Self> {
        if let Some(text) = value.as_text() {
            return Some(Self::Text(text.to_owned()));
        }
        let item = |item: &Value| item.as_text().map(str::to_owned);
        value
            .as_list()?
            .iter()
            .map(item)
            .collect::<Option<_>>()
            .map(Self::List)
    }

    fn to_json(&self) -> Value {
        match self {
            Self::Text(text) => text.as_str().into(),
            Self::List(items) => {
                Value::List(items.iter().map(|item| item.as_str().into()).collect())
            }
        }
    }

    /// Whether every text of it can be shown.
    fn is_shown(&self) -> bool {
        match self {
            Self::Text(text) => is_shown(text),
            Self::List(items) => items.iter().all(|item| is_shown(item)),
        }
    }
}

fn read_details(members: &Members) -> Result<BTreeMap<String, Detail>, Unconfirmable> {
    if members.names().any(names_a_secret) {
        return Err(Unconfirmable::SecretInPreview);
    }
    let read = |(name, value): (&str, &Value)| {
        let detail = Detail::read(value).filter(|_| is_word(name, 63))?;
        Some((name.to_owned(), detail))
    };
    let details: BTreeMap<String, Detail> = members
        .iter()
        .map(read)
        .collect::<Option<_>>()
        .ok_or(Invalid::field("details"))?;
    if let Some((name, _)) = details.iter().find(|(_, detail)| !detail.is_shown()) {
        return Err(Unconfirmable::NotShown(name.clone()));
    }
    if details.len() > MAX_DETAILS {
        return Err(Unconfirmable::TooLong(None));
    }
    let long = |detail: &Detail| matches!(detail, Detail::List(items) if items.len() > MAX_ITEMS);
    match details.iter().find(|(_, detail)| long(detail)) {
        Some((name, _)) => Err(Unconfirmable::TooLong(Some(name.clone()))),
        None => Ok(details),
    }
}

/// The detail that takes the most of a preview.
fn longest(details: &BTreeMap<String, Detail>) -> Option<String> {
    details
        .iter()
        .max_by_key(|(_, detail)| written(&detail.to_json()).len())
        .map(|(name, _)| name.clone())
}

/// A label for every detail, each once.
fn labels(value: &Value, details: &BTreeMap<String, Detail>) -> Option<Vec<(String, String)>> {
    let label = |pair: &Value| match pair.as_list()? {
        [name, label] => Some((name.as_text()?.to_owned(), text(label, MAX_LABEL_BYTES)?)),
        _ => None,
    };
    let labels: Vec<_> = value.as_list()?.iter().map(label).collect::<Option<_>>()?;
    let mut named: Vec<&str> = labels.iter().map(|(name, _)| name.as_str()).collect();
    named.sort_unstable();
    let each_once = named.iter().eq(details.keys());
    (!labels.is_empty() && each_once).then_some(labels)
}

/// Whether a detail of this name would show a secret, by the words such
/// names are made of.
fn names_a_secret(name: &str) -> bool {
    const WHOLE: [&str; 7] = [
        "code",
        "state",
        "key",
        "fields",
        "invitationurl",
        "browserurl",
        "fragment",
    ];
    const WORDS: [&str; 21] = [
        "password",
        "secret",
        "token",
        "apikey",
        "auth",
        "bearer",
        "credential",
        "credentials",
        "passwd",
        "pwd",
        "authorization",
        "jwt",
        "stripe",
        "cookie",
        "signature",
        "proof",
        "ticket",
        "keyring",
        "keystore",
        "passphrase",
        "confirmationid",
    ];
    // Words run together, of a name with its separators dropped.
    const WITHIN: [&str; 21] = [
        "apikey",
        "accesstoken",
        "refreshtoken",
        "privatekey",
        "secretkey",
        "sessiontoken",
        "sessionid",
        "registrytoken",
        "cosignkey",
        "signingkey",
        "clientsecret",
        "devicecode",
        "basicauth",
        "codeverifier",
        "confirmationid",
        "recoverycode",
        "masterkey",
        "encryptionkey",
        "hmackey",
        "derivedkey",
        "keymaterial",
    ];
    let lower = name.to_ascii_lowercase();
    let joined: String = lower.chars().filter(|c| !matches!(c, '-' | '_')).collect();
    WHOLE.contains(&joined.as_str())
        || WITHIN.iter().any(|words| joined.contains(words))
        || lower
            .split(|c: char| !c.is_ascii_alphanumeric())
            .any(|word| WORDS.contains(&word))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::json;
    use crate::testkit::{text, vectors};

    type Json = serde_json::Value;

    fn value(json: &Json) -> Value {
        json::read(json.to_string().as_bytes()).unwrap()
    }

    fn preview(details: Json) -> Result<Preview, Unconfirmable> {
        Preview::read(&value(&serde_json::json!({
            "home": "https://alice.example",
            "athanor": "Household",
            "operation": "vault.create",
            "details": details,
        })))
    }

    #[test]
    fn confirmation_records() {
        let vectors = vectors("confirmation");
        vectors.assert_sections(
            &[
                "protocol",
                "record",
                "digest",
                "variations",
                "refusals",
                "ref",
            ],
            // How the carried home tells the carried CLI that a card waits.
            &["signal"],
        );
        assert_eq!(vectors.section("protocol"), PROTOCOL);
        let record = (vectors.section("record"), text(vectors.section("digest")));
        let mut cases = vec![record];
        for case in vectors.cases("variations") {
            // The two readers' stated difference: the carried one takes a
            // name of one label for the relying party of what is below it.
            if case["name"] == "another rp_id, a parent domain of the home" {
                assert_eq!(text(&case["record"]["rp_id"]), "example");
                let refused = Record::read(&value(&case["record"]));
                assert_eq!(refused, Err(Unconfirmable::InvalidRpId));
                continue;
            }
            assert_ne!(text(&case["digest"]), record.1, "{}", case["name"]);
            cases.push((&case["record"], text(&case["digest"])));
        }
        for (json, digest) in cases {
            let read = Record::read(&value(json)).unwrap_or_else(|why| panic!("{json}: {why:?}"));
            assert_eq!(read.to_json(), value(json));
            assert_eq!(read.digest().to_string(), digest);
        }
    }

    #[test]
    fn confirmation_refusals() {
        for case in vectors("confirmation").cases("refusals") {
            let read = Record::read(&value(&case["record"]));
            assert_eq!(
                read.map_err(|why| why.name()),
                Err(text(&case["error"])),
                "{}",
                case["name"]
            );
        }
    }

    #[test]
    fn a_relying_party_is_the_home_or_a_domain_of_its_own_above_it() {
        for (rp_id, host) in [
            ("alice.example.com", "alice.example.com"),
            ("example.com", "alice.example.com"),
            ("localhost", "localhost"),
            ("cyfr", "cyfr"),
            ("192.168.1.5", "192.168.1.5"),
        ] {
            assert!(is_rp_of(rp_id, host), "{rp_id} of {host}");
        }
        for (rp_id, host) in [
            ("com", "alice.example.com"),
            ("example", "alice.example"),
            ("localhost", "alice.localhost"),
            ("", "alice.example.com"),
            (".com", "alice.example.com"),
            ("ample.com", "alice.example.com"),
            ("bob.example.com", "alice.example.com"),
            ("www.alice.example.com", "alice.example.com"),
            ("1.5", "192.168.1.5"),
            ("168.1.5", "192.168.1.5"),
        ] {
            assert!(!is_rp_of(rp_id, host), "{rp_id} of {host}");
        }
    }

    #[test]
    fn a_preview_holds_no_text_that_is_read_in_another_order_than_written() {
        // Shown as "invoice_exe.pdf" by whatever obeys it.
        let hidden = "invoice_\u{202e}fdp.exe";
        let of = |member: &str, said: Json| {
            let mut preview = serde_json::json!({
                "home": "https://alice.example",
                "athanor": "Household",
                "operation": "vault.create",
                "resource": "github",
                "details": { "a": "1" },
                "labels": [["a", "First"]],
            });
            preview[member] = said;
            Preview::read(&value(&preview))
        };
        let invalid = |name| Unconfirmable::Invalid(Invalid::field(name));
        for (member, said, why) in [
            ("athanor", hidden.into(), invalid("athanor")),
            ("resource", hidden.into(), invalid("resource")),
            (
                "details",
                serde_json::json!({ "a": hidden }),
                Unconfirmable::NotShown("a".into()),
            ),
            (
                "details",
                serde_json::json!({ "a": ["1", "\u{9b}2J"] }),
                Unconfirmable::NotShown("a".into()),
            ),
            (
                "labels",
                serde_json::json!([["a", hidden]]),
                invalid("labels"),
            ),
        ] {
            assert_eq!(of(member, said), Err(why), "{member}");
        }
        assert!(of("athanor", "البيت".into()).is_ok());
    }

    #[test]
    fn confirmation_references() {
        let vectors = vectors("confirmation");
        let case = vectors.section("ref");
        assert_eq!(text(&case["protocol"]), REFERENCE_PROTOCOL);
        let reference = Reference::of(text(&case["id"]));
        assert_eq!(reference.to_string(), text(&case["ref"]));
        assert_eq!(Reference::parse(text(&case["ref"])), Some(reference));
        assert_eq!(Reference::parse(text(&case["id"])), None);
    }

    #[test]
    fn a_preview_shows_all_it_says_and_no_secret() {
        let many = |count: usize| -> Json {
            (0..count)
                .map(|n| (format!("d{n}"), "x".into()))
                .collect::<serde_json::Map<_, _>>()
                .into()
        };
        assert!(preview(many(MAX_DETAILS)).is_ok());
        assert!(preview(serde_json::json!({ "hosts": vec!["x"; MAX_ITEMS] })).is_ok());
        for (details, why) in [
            (many(MAX_DETAILS + 1), Unconfirmable::TooLong(None)),
            (
                serde_json::json!({ "hosts": vec!["x"; MAX_ITEMS + 1] }),
                Unconfirmable::TooLong(Some("hosts".into())),
            ),
            (
                serde_json::json!({ "a": "x", "note": "x".repeat(MAX_PREVIEW_BYTES) }),
                Unconfirmable::TooLong(Some("note".into())),
            ),
            (
                serde_json::json!({ "note": "a\u{1b}[2J" }),
                Unconfirmable::NotShown("note".into()),
            ),
            (
                serde_json::json!({ "note": "" }),
                Unconfirmable::NotShown("note".into()),
            ),
            (
                serde_json::json!({ "note": 1 }),
                Unconfirmable::Invalid(Invalid::field("details")),
            ),
            (
                serde_json::json!({ "Note": "x" }),
                Unconfirmable::Invalid(Invalid::field("details")),
            ),
            (
                serde_json::json!({ "api_key": "x" }),
                Unconfirmable::SecretInPreview,
            ),
            (
                serde_json::json!({ "key": "x" }),
                Unconfirmable::SecretInPreview,
            ),
        ] {
            assert_eq!(preview(details.clone()), Err(why), "{details}");
        }
        for name in ["key_names", "keyboard", "error_code", "author"] {
            assert!(!names_a_secret(name), "{name}");
        }
    }

    #[test]
    fn every_detail_has_one_label_or_none_has() {
        let labelled = |labels: Json| {
            Preview::read(&value(&serde_json::json!({
                "home": "https://alice.example",
                "athanor": "Household",
                "operation": "vault.create",
                "details": { "a": "1", "b": "2" },
                "labels": labels,
            })))
        };
        let labels = serde_json::json!([["b", "Second"], ["a", "First"]]);
        let read = labelled(labels.clone()).unwrap();
        assert_eq!(read.labels[0], ("b".into(), "Second".into()));
        assert_eq!(read.to_json().get("labels"), Some(&value(&labels)));
        for labels in [
            serde_json::json!([]),
            serde_json::json!([["a", "First"]]),
            serde_json::json!([["a", "First"], ["a", "Again"]]),
            serde_json::json!([["a", "First"], ["b", ""]]),
            serde_json::json!({ "a": "First", "b": "Second" }),
        ] {
            let why = Unconfirmable::Invalid(Invalid::field("labels"));
            assert_eq!(labelled(labels.clone()), Err(why), "{labels}");
        }
    }
}
