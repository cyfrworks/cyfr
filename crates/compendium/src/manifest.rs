// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-manifest.json`: what a version says of itself, read whole or
//! refused.
//!
//! A manifest is a stranger's bytes. Every size and count is bounded, a
//! member nobody reads is refused, and a limit past the platform's ceiling
//! is refused and never lowered.

use prima::dest::HostPattern;
use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::json::{self, Members, Value};
use prima::locus::authority::{Egress, Limits, parse_duration};
use prima::teller::{Placement, Template};
use prima::{Class, EntryRef, Reason, Refusal, jcs};

use crate::entries::Need;

/// The most bytes a manifest spans.
pub const MAX_MANIFEST_BYTES: usize = 256 * 1024;

/// What no manifest's limits pass (`authority_wire.json`'s `ceiling`).
pub(crate) const CEILING_TIMEOUT_MS: i64 = 30 * 60 * 1_000;
pub(crate) const CEILING_MEMORY_BYTES: u64 = 268_435_456;
pub(crate) const CEILING_REQUEST_BYTES: u64 = 10_485_760;
pub(crate) const CEILING_RESPONSE_BYTES: u64 = 52_428_800;
pub(crate) const CEILING_RATE_REQUESTS: u64 = 10_000;

const MAX_LIST: usize = 64;
const MAX_NEEDS: usize = 16;
const MAX_TEXT_BYTES: usize = 2_048;
const MAX_NAME_BYTES: usize = 64;

const INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("manifest_invalid"),
    "The manifest is not one CYFR reads.",
);
const TOO_LARGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("manifest_too_large"),
    "The manifest is too large.",
);
const MISNAMED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("manifest_misnamed"),
    "The manifest names another entry than the one it is stored as.",
);
const PAST_CEILING: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("limit_past_ceiling"),
    "The manifest asks for more than any entry may have.",
);

/// What a tincture's manifest says of its page.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Page {
    /// The file a frame opens with.
    pub(crate) entry: String,
    pub(crate) title: String,
}

/// One version's manifest, read whole.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Manifest {
    /// At its version.
    pub(crate) entry: EntryRef,
    /// Of the canonical text.
    pub(crate) digest: Digest,
    /// RFC 8785: what is stored, and what the digest is of.
    pub(crate) canonical: String,
    pub(crate) description: String,
    pub(crate) limits: Limits,
    pub(crate) egress: Egress,
    pub(crate) needs: Vec<Need>,
    /// `dependencies.static`: each at a version.
    pub(crate) invokes: Vec<EntryRef>,
    /// For a tincture alone.
    pub(crate) page: Option<Page>,
}

/// An object's members, every one of which must be read.
struct Reading<'a> {
    members: &'a Members,
    read: usize,
}

impl<'a> Reading<'a> {
    fn of(value: &'a Value) -> Result<Self, Refusal> {
        let members = value.as_object().ok_or(INVALID)?;
        Ok(Self { members, read: 0 })
    }

    fn may(&mut self, name: &str) -> Option<&'a Value> {
        let found = self.members.get(name);
        self.read += usize::from(found.is_some());
        found
    }

    fn need(&mut self, name: &str) -> Result<&'a Value, Refusal> {
        self.may(name).ok_or(INVALID)
    }

    /// Refuses a member nothing read.
    fn done(self) -> Result<(), Refusal> {
        (self.read == self.members.len())
            .then_some(())
            .ok_or(INVALID)
    }
}

fn text(value: &Value, most: usize) -> Result<&str, Refusal> {
    let text = value.as_text().ok_or(INVALID)?;
    let shown = !text.is_empty() && text.len() <= most && !text.chars().any(char::is_control);
    shown.then_some(text).ok_or(INVALID)
}

fn texts(value: &Value, most: usize) -> Result<Vec<String>, Refusal> {
    let items = value.as_list().filter(|items| items.len() <= MAX_LIST);
    let items = items.ok_or(INVALID)?.iter();
    items
        .map(|item| text(item, most).map(str::to_owned))
        .collect()
}

fn count(value: &Value, ceiling: u64) -> Result<u64, Refusal> {
    let count = value
        .as_integer()
        .filter(|count| *count > 0)
        .ok_or(INVALID)?;
    (count <= ceiling).then_some(count).ok_or(PAST_CEILING)
}

/// A duration of at least a millisecond and at most `ceiling_ms`.
fn duration(value: &Value, ceiling_ms: i64) -> Result<String, Refusal> {
    let written = text(value, MAX_NAME_BYTES)?;
    let ms = parse_duration(written)
        .filter(|ms| *ms > 0)
        .ok_or(INVALID)?;
    (ms <= ceiling_ms)
        .then(|| written.to_owned())
        .ok_or(PAST_CEILING)
}

fn limits(value: &Value) -> Result<Limits, Refusal> {
    let mut reading = Reading::of(value)?;
    let mut limits = Limits::default();
    if let Some(timeout) = reading.may("timeout") {
        limits.timeout = duration(timeout, CEILING_TIMEOUT_MS)?;
    }
    if let Some(bytes) = reading.may("max_memory_bytes") {
        limits.max_memory_bytes = count(bytes, CEILING_MEMORY_BYTES)?;
    }
    if let Some(bytes) = reading.may("max_request_size") {
        limits.max_request_size = count(bytes, CEILING_REQUEST_BYTES)?;
    }
    if let Some(bytes) = reading.may("max_response_size") {
        limits.max_response_size = count(bytes, CEILING_RESPONSE_BYTES)?;
    }
    if let Some(rate) = reading.may("rate_limit") {
        let mut rate = Reading::of(rate)?;
        limits.rate_requests = count(rate.need("requests")?, CEILING_RATE_REQUESTS)?;
        limits.rate_window = duration(rate.need("window")?, CEILING_TIMEOUT_MS)?;
        rate.done()?;
    }
    reading.done()?;
    Ok(limits)
}

/// Where a run may send requests. A manifest that names no scheme reaches
/// `https` alone, and one that names no method only reads.
fn egress(value: &Value) -> Result<Egress, Refusal> {
    let mut reading = Reading::of(value)?;
    let list = |value: Option<&Value>, otherwise: &str| match value {
        Some(value) => texts(value, 253),
        None => Ok(vec![otherwise.to_owned()]),
    };
    let egress = Egress {
        domains: texts(reading.need("domains")?, 253)?,
        methods: list(reading.may("methods"), "GET")?,
        schemes: list(reading.may("schemes"), "https")?,
        private_ips: Vec::new(),
    };
    reading.done()?;
    let known = |scheme: &String| scheme == "https" || scheme == "http";
    egress
        .schemes
        .iter()
        .all(known)
        .then_some(egress)
        .ok_or(INVALID)
}

/// A need's name: a lowercase letter, then up to 31 of `a-z0-9_-`.
fn is_need(name: &str) -> bool {
    let rest = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'_' | b'-');
    (1..=32).contains(&name.len())
        && name.as_bytes()[0].is_ascii_lowercase()
        && name.bytes().all(rest)
}

/// How a credential is placed in a request. A manifest writes where the
/// value goes as `{value}`.
fn attach(value: &Value) -> Result<Placement, Refusal> {
    let mut reading = Reading::of(value)?;
    let place = text(reading.need("in")?, MAX_NAME_BYTES)?;
    let name = text(reading.need("name")?, 256)?.to_owned();
    let template = text(reading.need("template")?, 256)?;
    reading.done()?;
    if template.contains("{}") {
        return Err(INVALID);
    }
    let template = Template::parse(&template.replace("{value}", "{}")).map_err(|_| INVALID)?;
    match place {
        "header" => Ok(Placement::Header { name, template }),
        "query" => Ok(Placement::Query { name, template }),
        _ => Err(INVALID),
    }
}

fn need(name: &str, value: &Value) -> Result<Need, Refusal> {
    if !is_need(name) {
        return Err(INVALID);
    }
    let mut reading = Reading::of(value)?;
    text(reading.need("type")?, 256)?;
    text(reading.need("reason")?, MAX_TEXT_BYTES)?;
    let required = match reading.may("required") {
        Some(value) => value.as_bool().ok_or(INVALID)?,
        None => true,
    };
    if let Some(fields) = reading.may("fields") {
        texts(fields, MAX_NAME_BYTES)?;
    }
    let hosts = match reading.may("hosts") {
        Some(hosts) => texts(hosts, 255)?,
        None => Vec::new(),
    };
    for host in &hosts {
        HostPattern::parse(host).map_err(|_| INVALID)?;
    }
    let attach = reading.may("attach").map(attach).transpose()?;
    reading.done()?;
    // A credential that is attached goes somewhere said.
    if attach.is_some() && hosts.is_empty() {
        return Err(INVALID);
    }
    Ok(Need {
        name: name.to_owned(),
        required,
        hosts,
        attach,
    })
}

fn needs(value: &Value) -> Result<Vec<Need>, Refusal> {
    let members = value.as_object().filter(|needs| needs.len() <= MAX_NEEDS);
    let members = members.ok_or(INVALID)?;
    members
        .iter()
        .map(|(name, value)| need(name, value))
        .collect()
}

/// `dependencies.static`: reagents, each at a version.
fn invokes(value: &Value) -> Result<Vec<EntryRef>, Refusal> {
    let mut reading = Reading::of(value)?;
    let named = match reading.may("static") {
        Some(named) => texts(named, prima::entry::MAX_REF_BYTES)?,
        None => Vec::new(),
    };
    reading.done()?;
    let reagent = |text: &String| {
        let entry = EntryRef::parse(text).map_err(|_| INVALID)?;
        let exact = entry.kind == EntryKind::Reagent && entry.version().is_some();
        exact.then_some(entry).ok_or(INVALID)
    };
    named.iter().map(reagent).collect()
}

/// A page's own path below its root: no parent, no root and no empty part.
pub(crate) fn is_page_path(path: &str) -> bool {
    let part = |part: &str| {
        !part.is_empty()
            && part != "."
            && part != ".."
            && part
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
    };
    path.len() <= 256 && path.split('/').all(part)
}

fn page(name: &str, value: &Value) -> Result<Page, Refusal> {
    let mut reading = Reading::of(value)?;
    let entry = text(reading.need("entry")?, 256)?;
    for shown in ["icon", "tagline"] {
        if let Some(value) = reading.may(shown) {
            text(value, MAX_TEXT_BYTES)?;
        }
    }
    if let Some(window) = reading.may("window") {
        let mut window = Reading::of(window)?;
        for side in ["width", "height"] {
            if let Some(size) = window.may(side) {
                count(size, 16_384)?;
            }
        }
        if let Some(resizable) = window.may("resizable") {
            resizable.as_bool().ok_or(INVALID)?;
        }
        window.done()?;
    }
    for held in ["build", "canvas"] {
        if let Some(value) = reading.may(held) {
            value.as_object().ok_or(INVALID)?;
        }
    }
    reading.done()?;
    is_page_path(entry)
        .then(|| Page {
            entry: entry.to_owned(),
            title: name.to_owned(),
        })
        .ok_or(INVALID)
}

impl Manifest {
    /// The rules of a frame of it, for a tincture.
    pub(crate) fn frame_policy(&self) -> Option<crate::FramePolicy> {
        let page = self.page.as_ref()?;
        Some(crate::FramePolicy::derived(
            self.entry.clone(),
            self.digest,
            page.entry.clone(),
            page.title.clone(),
            self.invokes.clone(),
        ))
    }

    /// The manifest `bytes` spell for the version `stored_as` names.
    pub(crate) fn read(stored_as: &EntryRef, bytes: &[u8]) -> Result<Self, Refusal> {
        if bytes.len() > MAX_MANIFEST_BYTES {
            return Err(TOO_LARGE);
        }
        let value = json::read(bytes).map_err(|_| INVALID)?;
        let mut reading = Reading::of(&value)?;
        let name = text(reading.need("name")?, MAX_NAME_BYTES)?;
        let publisher = text(reading.need("publisher")?, 253)?;
        let version = text(reading.need("version")?, MAX_NAME_BYTES)?;
        let named = name == stored_as.name()
            && publisher == stored_as.namespace()
            && Some(version) == stored_as.version();
        if !named {
            return Err(MISNAMED);
        }
        let description = match reading.may("description") {
            Some(value) => text(value, MAX_TEXT_BYTES)?.to_owned(),
            None => String::new(),
        };
        if let Some(tags) = reading.may("tags") {
            texts(tags, MAX_NAME_BYTES)?;
        }
        if let Some(category) = reading.may("category") {
            text(category, MAX_NAME_BYTES)?;
        }
        for held in ["examples", "defaults"] {
            if let Some(value) = reading.may(held) {
                value.as_object().ok_or(INVALID)?;
            }
        }
        if let Some(asks) = reading.may("asks") {
            texts(asks, MAX_NAME_BYTES)?;
        }
        let (mut held_limits, mut held_egress) = (Limits::default(), Egress::default());
        if let Some(caps) = reading.may("caps") {
            let mut caps = Reading::of(caps)?;
            if let Some(value) = caps.may("limits") {
                held_limits = limits(value)?;
            }
            if let Some(value) = caps.may("egress") {
                held_egress = egress(value)?;
            }
            if let Some(storage) = caps.may("storage") {
                let mut storage = Reading::of(storage)?;
                for list in ["paths", "actions"] {
                    if let Some(value) = storage.may(list) {
                        texts(value, 256)?;
                    }
                }
                storage.done()?;
            }
            caps.done()?;
        }
        let needs = reading.may("needs").map(needs).transpose()?;
        let invokes = reading.may("dependencies").map(invokes).transpose()?;
        let page = reading
            .may("tincture")
            .map(|value| page(name, value))
            .transpose()?;
        reading.done()?;
        // A tincture has a page and a reagent has none.
        if page.is_some() != (stored_as.kind == EntryKind::Tincture) {
            return Err(INVALID);
        }
        let canonical = jcs::canonical(&value).map_err(|_| INVALID)?;
        Ok(Self {
            entry: stored_as.clone(),
            digest: Digest::of(canonical.as_bytes()),
            canonical,
            description,
            limits: held_limits,
            egress: held_egress,
            needs: needs.unwrap_or_default(),
            invokes: invokes.unwrap_or_default(),
            page,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(text: &str) -> EntryRef {
        EntryRef::parse(text).unwrap()
    }

    fn read(stored_as: &str, manifest: &str) -> Result<Manifest, Refusal> {
        Manifest::read(&entry(stored_as), manifest.as_bytes())
    }

    const SMALL: &str = r#"{"name":"a","publisher":"local","version":"1.0.0""#;

    #[test]
    fn a_manifest_is_stored_canonically_and_named_by_its_digest() {
        let spaced = r#"{ "version": "1.0.0", "publisher": "local", "name": "a" }"#;
        let (one, other) = (
            read("r:local.a:1.0.0", &format!("{SMALL}}}")).unwrap(),
            read("r:local.a:1.0.0", spaced).unwrap(),
        );
        assert_eq!(
            one.canonical,
            r#"{"name":"a","publisher":"local","version":"1.0.0"}"#
        );
        assert_eq!(one.digest, other.digest);
        assert_eq!(one.digest, Digest::of(one.canonical.as_bytes()));
        // Bound to no node's limits, it is held to the least.
        assert_eq!(one.limits, Limits::default());
        assert!(one.egress.domains.is_empty());
    }

    #[test]
    fn a_manifest_that_names_another_entry_is_refused() {
        for stored_as in ["r:local.b:1.0.0", "r:other.a:1.0.0", "r:local.a:1.0.1"] {
            let refused = read(stored_as, &format!("{SMALL}}}")).unwrap_err();
            assert_eq!(refused.reason.as_str(), "manifest_misnamed");
        }
    }

    #[test]
    fn a_member_nobody_reads_is_refused_wherever_it_is() {
        for more in [
            r#","surprise":1"#,
            r#","caps":{"egress":{"domains":["*"],"ports":[1]}}"#,
            r#","caps":{"limits":{"cpus":4}}"#,
            r#","needs":{"k":{"type":"t","reason":"r","more":1}}"#,
            r#","dependencies":{"dynamic":[]}"#,
        ] {
            let refused = read("r:local.a:1.0.0", &format!("{SMALL}{more}}}")).unwrap_err();
            assert_eq!(refused.reason.as_str(), "manifest_invalid", "{more}");
        }
    }

    #[test]
    fn a_limit_past_the_ceiling_is_refused_and_not_lowered() {
        let limit = |limits: &str| {
            let manifest = format!(r#"{SMALL},"caps":{{"limits":{{{limits}}}}}}}"#);
            read("r:local.a:1.0.0", &manifest)
        };
        assert_eq!(limit(r#""timeout":"30m""#).unwrap().limits.timeout, "30m");
        for past in [
            r#""timeout":"31m""#,
            r#""max_memory_bytes":268435457"#,
            r#""max_request_size":10485761"#,
            r#""max_response_size":52428801"#,
            r#""rate_limit":{"requests":10001,"window":"1m"}"#,
        ] {
            assert_eq!(
                limit(past).unwrap_err().reason.as_str(),
                "limit_past_ceiling",
                "{past}"
            );
        }
    }

    #[test]
    fn the_ceiling_is_the_one_the_runner_is_held_to() {
        let ceiling = prima::testkit::vectors("authority_wire").section("ceiling");
        let timeout = parse_duration(ceiling["timeout"].as_str().unwrap());
        assert_eq!(timeout, Some(CEILING_TIMEOUT_MS));
        let bytes = |name: &str| ceiling[name].as_u64().unwrap();
        assert_eq!(bytes("max_memory_bytes"), CEILING_MEMORY_BYTES);
        assert_eq!(bytes("max_request_size"), CEILING_REQUEST_BYTES);
        assert_eq!(bytes("max_response_size"), CEILING_RESPONSE_BYTES);
        assert_eq!(bytes("rate_limit_requests"), CEILING_RATE_REQUESTS);
    }

    #[test]
    fn a_need_is_attached_where_its_manifest_says() {
        let need = r#","needs":{"api_key":{"type":"api_key:x","reason":"r","hosts":["api.example.com"],
            "attach":{"in":"header","name":"Authorization","template":"Bearer {value}"}}}"#;
        let manifest = read("r:local.a:1.0.0", &format!("{SMALL}{need}}}")).unwrap();
        let [need] = manifest.needs.as_slice() else {
            panic!("one need")
        };
        assert!(need.required);
        let Some(Placement::Header { name, template }) = &need.attach else {
            panic!("a header")
        };
        assert_eq!(name, "Authorization");
        assert_eq!(template.halves(), ("Bearer ", ""));
        // Attached nowhere said, it is refused.
        let nowhere = r#","needs":{"k":{"type":"t","reason":"r",
            "attach":{"in":"header","name":"A","template":"{value}"}}}"#;
        assert!(read("r:local.a:1.0.0", &format!("{SMALL}{nowhere}}}")).is_err());
    }

    #[test]
    fn a_tincture_has_a_page_and_a_reagent_has_none() {
        let page = r#","tincture":{"entry":"index.html"}"#;
        let tincture = read("t:local.a:1.0.0", &format!("{SMALL}{page}}}")).unwrap();
        assert_eq!(tincture.page.unwrap().entry, "index.html");
        assert!(read("r:local.a:1.0.0", &format!("{SMALL}{page}}}")).is_err());
        assert!(read("t:local.a:1.0.0", &format!("{SMALL}}}")).is_err());
        let outside = r#","tincture":{"entry":"../index.html"}"#;
        assert!(read("t:local.a:1.0.0", &format!("{SMALL}{outside}}}")).is_err());
    }

    #[test]
    fn no_bytes_panic_the_reader() {
        let whole = format!(
            r#"{SMALL},"caps":{{"egress":{{"domains":["*"]}},"limits":{{"timeout":"1s"}}}},
            "needs":{{"k":{{"type":"t","reason":"r"}}}},"dependencies":{{"static":["r:local.b:1.0.0"]}}}}"#
        );
        let stored_as = entry("r:local.a:1.0.0");
        assert!(Manifest::read(&stored_as, whole.as_bytes()).is_ok());
        // Every prefix, and every byte changed to another.
        for end in 0..whole.len() {
            let _ = Manifest::read(&stored_as, &whole.as_bytes()[..end]);
            let mut changed = whole.clone().into_bytes();
            changed[end] = changed[end].wrapping_add(1);
            let _ = Manifest::read(&stored_as, &changed);
        }
        let large = vec![b' '; MAX_MANIFEST_BYTES + 1];
        let refused = Manifest::read(&stored_as, &large).unwrap_err();
        assert_eq!(refused.reason.as_str(), "manifest_too_large");
    }
}
