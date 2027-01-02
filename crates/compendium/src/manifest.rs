// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-manifest.json`: what a version says of itself, read whole or
//! refused.
//!
//! A manifest is a stranger's bytes. Every size and count is bounded, a
//! member nobody reads is refused, and a limit past the platform's ceiling
//! is refused and never lowered. It says what a run may try to reach, and
//! grants none of it.

use prima::dest::HostPattern;
use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::file::{is_file, is_folder};
use prima::form::is_name as is_function_name;
use prima::json::{self, Members, Value};
use prima::locus::authority::{Egress, Limits, parse_duration};
use prima::placement::Placement;
use prima::{Class, EntryRef, OpName, Reason, Refusal, jcs};

use crate::{defaults, shape};

/// The most bytes a manifest spans.
pub const MAX_MANIFEST_BYTES: usize = 64 * 1024;
/// Its name beside an entry's other files.
pub const MANIFEST: &str = "cyfr-manifest.json";

/// What no manifest's limits pass (`authority_wire.json`'s `ceiling`).
const CEILING_TIMEOUT_MS: i64 = 30 * 60 * 1_000;
const CEILING_MEMORY_BYTES: u64 = 268_435_456;
const CEILING_REQUEST_BYTES: u64 = 10_485_760;
const CEILING_RESPONSE_BYTES: u64 = 52_428_800;
const CEILING_RATE_REQUESTS: u64 = 10_000;

const MAX_LIST: usize = 64;
const MAX_NEEDS: usize = 16;
const MAX_ASKS: usize = 16;
const MAX_TEXT_BYTES: usize = 2_048;
const MAX_NAME_BYTES: usize = 64;
/// The streams or the widgets one canvas names, and the fields of a widget.
const MAX_CANVAS_NAMES: usize = 32;
const MAX_FIELDS: usize = 16;
const MAX_WINDOW: u64 = 16_384;
/// The most characters a preference that is a text may ask for.
const MAX_PREFERENCE_CHARS: u64 = 256;

/// What says how something runs, which no scroll does by itself: what a pack
/// is given is said nowhere in it.
const OF_WHAT_RUNS: [&str; 7] = [
    "asks",
    "caps",
    "defaults",
    "dependencies",
    "examples",
    "needs",
    "tincture",
];

const METHODS: [&str; 7] = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"];
const STORAGE: [&str; 6] = ["read", "write", "append", "list", "delete", "exists"];
/// What a canvas may do to a card of its thread.
const ACTS: [&str; 4] = ["answer.words", "dismiss", "change.words", "change.params"];
/// Where the cards an act is on are read from.
const CARDS: &str = "cards.changes";

const INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("manifest_invalid"),
    "CYFR can't read this manifest.",
);
pub(crate) const TOO_LARGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("manifest_too_large"),
    "The manifest is too large.",
);
const MISNAMED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("manifest_misnamed"),
    "The manifest names a different entry than this one.",
);
const PAST_CEILING: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("limit_past_ceiling"),
    "The manifest asks for more than an entry can have.",
);
pub(crate) const NO_DEFAULT: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("default_unknown"),
    "This version has no such default to change.",
);

/// A credential an entry's manifest asks for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Need {
    pub name: String,
    /// What kind of credential, as its author names it: `api_key:x.com`.
    pub kind: String,
    /// Why, for whoever is asked for it.
    pub reason: String,
    pub required: bool,
    /// The values it has, by the names the entry reads them by.
    pub fields: Vec<String>,
    /// Where the credential may go. In a manifest, `{base_url}` is the host of
    /// that default.
    pub hosts: Vec<String>,
    /// How it is attached, for a need the reagent never sees the value of.
    pub attach: Option<Placement>,
}

/// The files a run may try to reach, and what it may do to them.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Storage {
    pub paths: Vec<String>,
    pub actions: Vec<String>,
}

/// What of a tincture's page is held to its files. The rest its manifest
/// says of it is read whole all the same.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Page {
    /// The file it opens with.
    pub(crate) entry: String,
    /// What makes its files, for one that is built.
    pub(crate) tool: Option<String>,
}

/// One version's manifest, read whole.
#[derive(Debug, Clone, PartialEq)]
pub struct Manifest {
    /// At its version.
    pub(crate) entry: EntryRef,
    /// Of the canonical text.
    pub(crate) digest: Digest,
    /// RFC 8785: what is stored, and what the digest is of.
    pub(crate) canonical: String,
    pub(crate) description: String,
    pub(crate) limits: Limits,
    pub(crate) egress: Egress,
    pub(crate) storage: Storage,
    pub(crate) needs: Vec<Need>,
    pub(crate) asks: Vec<String>,
    /// `dependencies.static`: each at a version.
    pub(crate) invokes: Vec<EntryRef>,
    /// What its person may change, as it ships.
    pub(crate) defaults: Members,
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
    let domain = |domain: &String| {
        domain == "*" || defaults::named(domain).is_some() || HostPattern::parse(domain).is_ok()
    };
    let known = egress
        .schemes
        .iter()
        .all(|it| it == "https" || it == "http")
        && egress.methods.iter().all(|it| METHODS.contains(&&**it))
        && egress.domains.iter().all(domain);
    known.then_some(egress).ok_or(INVALID)
}

/// Folders and files of the person's, each spelt as a run reaches it, or `*`
/// for all there are.
fn storage(value: &Value) -> Result<Storage, Refusal> {
    let mut reading = Reading::of(value)?;
    let mut list = |name| match reading.may(name) {
        Some(value) => texts(value, 256),
        None => Ok(Vec::new()),
    };
    let storage = Storage {
        paths: list("paths")?,
        actions: list("actions")?,
    };
    reading.done()?;
    let path = |path: &String| path == "*" || is_file(path) || is_folder(path);
    let known =
        storage.paths.iter().all(path) && storage.actions.iter().all(|it| STORAGE.contains(&&**it));
    known.then_some(storage).ok_or(INVALID)
}

/// A lowercase letter, then letters, digits and `_`.
fn is_word(text: &str) -> bool {
    let rest = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_';
    (1..=MAX_NAME_BYTES).contains(&text.len())
        && text.as_bytes()[0].is_ascii_lowercase()
        && text.bytes().all(rest)
}

/// Whether nothing is in `items` twice.
fn distinct(items: &[String]) -> bool {
    let mut met = std::collections::BTreeSet::new();
    items.iter().all(|item| met.insert(item))
}

/// What an entry asks its person about: a reagent's are actions of its own,
/// and a tincture's operations of the home, by their names.
fn asks(kind: EntryKind, value: &Value) -> Result<Vec<String>, Refusal> {
    let asks = texts(value, prima::op::MAX_NAME_BYTES)?;
    let named = |ask: &String| match kind {
        EntryKind::Tincture => OpName::parse(ask).is_some(),
        _ => is_word(ask),
    };
    (asks.len() <= MAX_ASKS && distinct(&asks) && asks.iter().all(named))
        .then_some(asks)
        .ok_or(INVALID)
}

/// Calls to show a caller, by the function each is of.
fn examples(value: &Value) -> Result<(), Refusal> {
    let functions = value.as_object().filter(|it| it.len() <= MAX_LIST);
    for (function, calls) in functions.ok_or(INVALID)?.iter() {
        if !is_function_name(function) {
            return Err(INVALID);
        }
        let calls = calls.as_list().filter(|calls| calls.len() <= MAX_LIST);
        for call in calls.ok_or(INVALID)? {
            let mut call = Reading::of(call)?;
            text(call.need("name")?, MAX_TEXT_BYTES)?;
            if let Some(said) = call.may("description") {
                text(said, MAX_TEXT_BYTES)?;
            }
            call.need("args")?.as_object().ok_or(INVALID)?;
            call.done()?;
        }
    }
    Ok(())
}

/// A need's name: a lowercase letter, then up to 31 of `a-z0-9_-`.
fn is_need(name: &str) -> bool {
    let rest = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'_' | b'-');
    (1..=32).contains(&name.len())
        && name.as_bytes()[0].is_ascii_lowercase()
        && name.bytes().all(rest)
}

/// Where in a request a credential goes. A manifest writes where the value
/// goes as `{value}`, and a header's name in any case.
fn attach(value: &Value) -> Result<Placement, Refusal> {
    let mut reading = Reading::of(value)?;
    let place = text(reading.need("in")?, MAX_NAME_BYTES)?;
    let name = text(reading.need("name")?, 256)?;
    let template = text(reading.need("template")?, 256)?;
    reading.done()?;
    if template.contains("{}") {
        return Err(INVALID);
    }
    let template = template.replace("{value}", "{}");
    let placement = match place {
        "header" => Placement::header(name, &template),
        "query" => Placement::query(name, &template),
        _ => return Err(INVALID),
    };
    placement.map_err(|_| INVALID)
}

fn need(name: &str, value: &Value) -> Result<Need, Refusal> {
    if !is_need(name) {
        return Err(INVALID);
    }
    let mut reading = Reading::of(value)?;
    let kind = text(reading.need("type")?, 256)?;
    let reason = text(reading.need("reason")?, MAX_TEXT_BYTES)?;
    let required = match reading.may("required") {
        Some(value) => value.as_bool().ok_or(INVALID)?,
        None => true,
    };
    let fields = match reading.may("fields") {
        Some(fields) => texts(fields, MAX_NAME_BYTES)?,
        None => Vec::new(),
    };
    let hosts = match reading.may("hosts") {
        Some(hosts) => texts(hosts, 255)?,
        None => Vec::new(),
    };
    let is_host = |it: &String| defaults::named(it).is_some() || HostPattern::parse(it).is_ok();
    if !hosts.iter().all(is_host) {
        return Err(INVALID);
    }
    let attach = reading.may("attach").map(attach).transpose()?;
    reading.done()?;
    // A credential that is attached goes somewhere said.
    if attach.is_some() && hosts.is_empty() {
        return Err(INVALID);
    }
    Ok(Need {
        name: name.to_owned(),
        kind: kind.to_owned(),
        reason: reason.to_owned(),
        required,
        fields,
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

fn page(value: &Value) -> Result<Page, Refusal> {
    let mut reading = Reading::of(value)?;
    let entry = text(reading.need("entry")?, 256)?;
    for name in ["icon", "tagline"] {
        let said = reading.may(name).map(|it| text(it, MAX_TEXT_BYTES));
        said.transpose()?;
    }
    reading.may("window").map(window).transpose()?;
    let tool = match reading.may("build") {
        Some(build) => {
            let mut build = Reading::of(build)?;
            let tool = text(build.need("tool")?, MAX_NAME_BYTES)?;
            build.done()?;
            Some(tool.to_owned())
        }
        None => None,
    };
    reading.may("canvas").map(canvas).transpose()?;
    reading.done()?;
    let known = is_page_path(entry) && tool.as_deref().is_none_or(is_word);
    let page = Page {
        entry: entry.to_owned(),
        tool,
    };
    known.then_some(page).ok_or(INVALID)
}

/// How large a tincture asks its window to be.
fn window(value: &Value) -> Result<(), Refusal> {
    let mut reading = Reading::of(value)?;
    for side in ["width", "height"] {
        let size = reading.may(side).map(|size| count(size, MAX_WINDOW));
        size.transpose()?;
    }
    let resizable = reading.may("resizable");
    resizable
        .map(|it| it.as_bool().ok_or(INVALID))
        .transpose()?;
    reading.done()
}

/// Two or more words with dots between: a stream's name.
fn is_stream(name: &str) -> bool {
    name.contains('.') && name.len() <= 128 && name.split('.').all(is_word)
}

/// What makes a tincture a canvas: the streams it draws of its thread, what
/// it may do to a card there, and what it keeps for its person.
fn canvas(value: &Value) -> Result<(), Refusal> {
    let mut reading = Reading::of(value)?;
    let mut list = |name| match reading.may(name) {
        Some(value) => texts(value, 128).and_then(|items| {
            let bounded = items.len() <= MAX_CANVAS_NAMES && distinct(&items);
            bounded.then_some(items).ok_or(INVALID)
        }),
        None => Ok(Vec::new()),
    };
    let (data, acts) = (list("data")?, list("acts")?);
    if let Some(params) = reading.may("params") {
        shape::normal(params).map_err(|_| INVALID)?;
    }
    reading.may("prefs").map(prefs).transpose()?;
    if let Some(chrome) = reading.may("chrome") {
        let path = text(chrome, 256)?;
        if !is_page_path(path) || !path.ends_with(".css") {
            return Err(INVALID);
        }
    }
    reading.done()?;
    let known = data.iter().all(|it| is_stream(it))
        && acts.iter().all(|it| ACTS.contains(&&**it))
        // An act is on a card the canvas was shown.
        && (acts.is_empty() || data.iter().any(|it| it == CARDS));
    known.then_some(()).ok_or(INVALID)
}

/// What a canvas keeps for its person: for each widget, and for itself, the
/// fields it has and what each may be.
fn prefs(value: &Value) -> Result<(), Refusal> {
    let mut reading = Reading::of(value)?;
    if let Some(widgets) = reading.may("widgets") {
        let widgets = widgets
            .as_object()
            .filter(|it| it.len() <= MAX_CANVAS_NAMES);
        for (name, widget) in widgets.ok_or(INVALID)?.iter() {
            let fields = fields(widget)?;
            // Whether it is shown and where is every widget's.
            if !is_need(name) || ["on", "rect"].iter().any(|it| fields.contains(it)) {
                return Err(INVALID);
            }
        }
    }
    if let Some(own) = reading.may("canvas") {
        fields(own)?;
    }
    reading.done()
}

/// The names of the fields a part of a canvas's preferences has.
fn fields(value: &Value) -> Result<Vec<&str>, Refusal> {
    let mut reading = Reading::of(value)?;
    let held = reading.may("fields");
    reading.done()?;
    let Some(held) = held else {
        return Ok(Vec::new());
    };
    let held = held.as_object().filter(|it| it.len() <= MAX_FIELDS);
    let held = held.ok_or(INVALID)?;
    for (name, field) in held.iter() {
        text(&name.into(), MAX_NAME_BYTES)?;
        // A shape says each of these, and more than a preference may be.
        shape::normal(field).map_err(|_| INVALID)?;
        let mut reading = Reading::of(field)?;
        match reading.need("type")?.as_text().ok_or(INVALID)? {
            "boolean" | "integer" => {}
            "string" => {
                let most = reading.may("max");
                most.map(|max| count(max, MAX_PREFERENCE_CHARS))
                    .transpose()?;
            }
            "enum" => {
                texts(reading.need("values")?, MAX_TEXT_BYTES)?;
            }
            _ => return Err(INVALID),
        }
        reading.done()?;
    }
    Ok(held.names().collect())
}

impl Manifest {
    /// At its version.
    pub fn entry(&self) -> &EntryRef {
        &self.entry
    }

    /// What a consent is given to: of the canonical text.
    pub fn digest(&self) -> Digest {
        self.digest
    }

    /// RFC 8785, as it is stored.
    pub fn canonical(&self) -> &str {
        &self.canonical
    }

    /// The manifest of a source tree, which names itself: the entry it is
    /// built as, at its version.
    pub(crate) fn named(kind: EntryKind, bytes: &[u8]) -> Result<Self, Refusal> {
        if bytes.len() > MAX_MANIFEST_BYTES {
            return Err(TOO_LARGE);
        }
        let value = json::read(bytes).map_err(|_| INVALID)?;
        let part = |name| value.get(name).and_then(Value::as_text).ok_or(INVALID);
        let (publisher, name, version) = (part("publisher")?, part("name")?, part("version")?);
        let named = format!("{}:{publisher}.{name}:{version}", kind.letter());
        let entry = EntryRef::parse(&named).map_err(|_| INVALID)?;
        Self::read(&entry, bytes)
    }

    /// The manifest `bytes` spell for the version `stored_as` names.
    pub fn read(stored_as: &EntryRef, bytes: &[u8]) -> Result<Self, Refusal> {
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
        if stored_as.kind == EntryKind::Scroll {
            // It says that it is one, and nothing of it.
            Reading::of(reading.need("scroll")?)?.done()?;
            if OF_WHAT_RUNS.iter().any(|name| reading.may(name).is_some()) {
                return Err(INVALID);
            }
        }
        reading.may("examples").map(examples).transpose()?;
        let asks = reading.may("asks").map(|it| asks(stored_as.kind, it));
        let (mut limits, mut egress) = (Limits::default(), Egress::default());
        let mut storage = Storage::default();
        if let Some(caps) = reading.may("caps") {
            let mut caps = Reading::of(caps)?;
            if let Some(value) = caps.may("limits") {
                limits = self::limits(value)?;
            }
            if let Some(value) = caps.may("egress") {
                egress = self::egress(value)?;
            }
            if let Some(value) = caps.may("storage") {
                storage = self::storage(value)?;
            }
            caps.done()?;
        }
        let needs = reading.may("needs").map(needs).transpose()?;
        let needs = needs.unwrap_or_default();
        let invokes = reading.may("dependencies").map(invokes).transpose()?;
        let defaults = match reading.may("defaults") {
            Some(value) => value.as_object().filter(|it| it.len() <= MAX_LIST).cloned(),
            None => Some(Members::new()),
        };
        let page = reading.may("tincture").map(page).transpose()?;
        reading.done()?;
        // A tincture has a page and nothing else has one.
        if page.is_some() != (stored_as.kind == EntryKind::Tincture) {
            return Err(INVALID);
        }
        // A number can be spelt in fewer bytes than its canonical text has,
        // and it is that text which is stored and read again.
        let canonical = jcs::canonical(&value).map_err(|_| INVALID)?;
        if canonical.len() > MAX_MANIFEST_BYTES {
            return Err(TOO_LARGE);
        }
        let manifest = Self {
            entry: stored_as.clone(),
            digest: Digest::of(canonical.as_bytes()),
            canonical,
            description,
            limits,
            egress,
            storage,
            needs,
            asks: asks.transpose()?.unwrap_or_default(),
            invokes: invokes.unwrap_or_default(),
            defaults: defaults.ok_or(INVALID)?,
            page,
        };
        // A credential goes nowhere its entry does not.
        let holds = manifest.reaches_what_it_names();
        holds.then_some(manifest).ok_or(INVALID)
    }
}

#[cfg(test)]
mod tests {
    use prima::json::object;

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

    /// What a manifest names is what a run can reach by it.
    #[test]
    fn a_manifest_names_only_files_and_folders_there_can_be() {
        let of = |path: &str| {
            let caps = object([(
                "storage",
                object([("paths", Value::List(vec![path.into()]))]),
            )]);
            let manifest = format!(r#"{SMALL},"caps":{}}}"#, json::write(&caps));
            read("r:local.a:1.0.0", &manifest).is_ok()
        };
        for there in ["*", "data/", "data/notes/", "data/a.md", "data/100%/a..b"] {
            assert!(of(there), "{there}");
        }
        for none in [
            "notes/",
            "data",
            "/data/",
            "data/../a",
            "data//",
            "data/\u{202e}a",
            "",
        ] {
            assert!(!of(none), "{none}");
        }
    }

    #[test]
    fn an_example_is_of_a_function_that_can_be_called() {
        let of = |letters: usize| {
            let function = "a".repeat(letters);
            let manifest = format!(r#"{SMALL},"examples":{{"{function}":[]}}}}"#);
            read("r:local.a:1.0.0", &manifest).is_ok()
        };
        assert_eq!([0, 1, 200, 201].map(of), [false, true, true, false]);
    }

    #[test]
    fn a_scroll_says_that_it_is_one_and_nothing_of_what_runs() {
        const SCROLL: &str = "s:local.a:1.0.0";
        let of = |more: &str| read(SCROLL, &format!("{SMALL}{more}}}"));
        let whole = r#","scroll":{},"description":"A pack","tags":["a"],"category":"b""#;
        let read_as = of(whole).unwrap();
        assert_eq!(read_as.description, "A pack");
        assert!(read_as.needs.is_empty() && read_as.page.is_none());
        assert!(of(r#","scroll":{}"#).is_ok());
        for more in [
            "",
            r#","scroll":true"#,
            r#","scroll":[]"#,
            // Where it is found is said by its name alone.
            r#","scroll":{"mount":"cyfr"}"#,
            r#","scroll":{},"mount":"cyfr""#,
            r#","scroll":{},"asks":[]"#,
            r#","scroll":{},"caps":{}"#,
            r#","scroll":{},"defaults":{}"#,
            r#","scroll":{},"dependencies":{}"#,
            r#","scroll":{},"examples":{}"#,
            r#","scroll":{},"needs":{}"#,
            r#","scroll":{},"tincture":{"entry":"index.html"}"#,
        ] {
            assert_eq!(of(more).unwrap_err(), INVALID, "{more}");
        }
        // And nothing else is one.
        for (stored_as, more) in [
            ("r:local.a:1.0.0", r#","scroll":{}"#),
            (
                "t:local.a:1.0.0",
                r#","scroll":{},"tincture":{"entry":"index.html"}"#,
            ),
        ] {
            let refused = read(stored_as, &format!("{SMALL}{more}}}")).unwrap_err();
            assert_eq!(refused, INVALID, "{stored_as}");
        }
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
            r#","results":{}"#,
            r#","examples":{"api#a":[{"name":"n","args":{},"why":1}]}"#,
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
        let need = r#","caps":{"egress":{"domains":["*.example.com"]}},"needs":{"api_key":{"type":"api_key:x","reason":"r","hosts":["api.example.com"],
            "attach":{"in":"header","name":"Authorization","template":"Bearer {value}"}}}"#;
        let manifest = read("r:local.a:1.0.0", &format!("{SMALL}{need}}}")).unwrap();
        let [need] = manifest.needs.as_slice() else {
            panic!("one need")
        };
        assert!(need.required);
        let placement = need.attach.as_ref().map(Placement::as_str);
        assert_eq!(placement, Some("authorization: Bearer {}"));
        // Attached nowhere said, it is refused.
        let nowhere = r#","needs":{"k":{"type":"t","reason":"r",
            "attach":{"in":"header","name":"A","template":"{value}"}}}"#;
        // And so it is where the entry itself does not go.
        let elsewhere = r#","caps":{"egress":{"domains":["a.example"]}},
            "needs":{"k":{"type":"t","reason":"r","hosts":["b.example"]}}"#;
        for need in [nowhere, elsewhere] {
            assert!(read("r:local.a:1.0.0", &format!("{SMALL}{need}}}")).is_err());
        }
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

    /// Every version the release ships, by its folder.
    fn shipped() -> Vec<(EntryRef, Vec<u8>)> {
        let root = concat!(env!("CARGO_MANIFEST_DIR"), "/../../seed/entries/local");
        let below = |path: std::path::PathBuf| {
            let mut found: Vec<_> = std::fs::read_dir(path)
                .unwrap()
                .map(|it| it.unwrap())
                .collect();
            found.sort_by_key(std::fs::DirEntry::file_name);
            let named = |it: std::fs::DirEntry| (it.file_name().into_string().unwrap(), it.path());
            found.into_iter().map(named)
        };
        let mut shipped = Vec::new();
        for (kind, folder) in below(root.into()) {
            for (name, folder) in below(folder) {
                for (version, folder) in below(folder) {
                    let entry = entry(&format!("{kind}:local.{name}:{version}"));
                    shipped.push((entry, std::fs::read(folder.join(MANIFEST)).unwrap()));
                }
            }
        }
        shipped
    }

    #[test]
    fn every_shipped_manifest_reads() {
        let mut read = Vec::new();
        for (entry, bytes) in shipped() {
            let manifest = Manifest::read(&entry, &bytes);
            let manifest = manifest.unwrap_or_else(|why| panic!("{entry}: {why:?}"));
            assert_eq!(Manifest::named(entry.kind, &bytes), Ok(manifest.clone()));
            assert_eq!(
                Manifest::read(&entry, manifest.canonical.as_bytes()),
                Ok(manifest)
            );
            read.push(entry.unversioned().to_string());
        }
        let named = [
            "r:local.files",
            "r:local.github-actions",
            "r:local.http",
            "r:local.openai",
            "r:local.openrouter",
            "s:local.cyfr",
            "t:local.canvas",
            "t:local.kanban",
            "t:local.overview",
            "t:local.village",
            "t:local.weather-lookup",
        ];
        assert_eq!(read, named);
    }

    #[test]
    fn a_canvas_acts_on_the_cards_it_was_shown() {
        let canvas = |canvas: &str| {
            let page = format!(r#","tincture":{{"entry":"index.html","canvas":{canvas}}}"#);
            read("t:local.a:1.0.0", &format!("{SMALL}{page}}}"))
        };
        let whole = canvas(
            r#"{"data":["cards.changes"],"acts":["dismiss"],"chrome":"chrome.css",
                "params":{"type":"object","fields":{}},
                "prefs":{"widgets":{"runs":{"fields":{"wide":{"type":"boolean"}}}}}}"#,
        );
        assert!(whole.unwrap().page.is_some());
        for wrong in [
            r#"{"acts":["dismiss"]}"#,
            r#"{"data":["cards.changes"],"acts":["erase"]}"#,
            r#"{"data":["cards"]}"#,
            r#"{"data":["a.b","a.b"]}"#,
            r#"{"feeds":["f"]}"#,
            r#"{"chrome":"../chrome.css"}"#,
            r#"{"params":{"type":"card"}}"#,
            r#"{"prefs":{"widgets":{"runs":{"fields":{"on":{"type":"boolean"}}}}}}"#,
            r#"{"prefs":{"canvas":{"fields":{"at":{"type":"time"}}}}}"#,
        ] {
            assert!(canvas(wrong).is_err(), "{wrong}");
        }
    }

    #[test]
    fn what_a_reagent_asks_is_a_word_and_a_tinctures_an_operation() {
        let asks = |kind: &str, asks: &str| {
            let page = match kind {
                "t" => r#","tincture":{"entry":"index.html"}"#,
                _ => "",
            };
            let manifest = format!("{SMALL}{page},\"asks\":{asks}}}");
            read(&format!("{kind}:local.a:1.0.0"), &manifest)
        };
        assert_eq!(
            asks("r", r#"["delete_table"]"#).unwrap().asks,
            ["delete_table"]
        );
        assert!(asks("t", r#"["schedule.create"]"#).is_ok());
        assert!(asks("t", r#"["refresh"]"#).is_err());
        assert!(asks("r", r#"["schedule.create"]"#).is_err());
        assert!(asks("r", r#"["a","a"]"#).is_err());
        assert!(asks("r", r#"["Delete it"]"#).is_err());
    }

    #[test]
    fn a_manifest_that_grows_past_its_ceiling_as_it_is_stored_is_refused() {
        let of = |numbers: usize| {
            let numbers = vec!["1e15"; numbers].join(",");
            let text = format!(
                r#"{{"name":"a","publisher":"local","version":"1.0.0","defaults":{{"a":[{numbers}]}}}}"#
            );
            assert!(text.len() < MAX_MANIFEST_BYTES);
            Manifest::read(&entry("r:local.a:1.0.0"), text.as_bytes())
        };
        assert_eq!(of(4_000).map(drop), Err(TOO_LARGE));
        // What is let in reads back from the text it is stored as.
        let held = of(3_000).unwrap();
        let again = Manifest::read(held.entry(), held.canonical().as_bytes()).unwrap();
        assert_eq!(again.canonical(), held.canonical());
    }

    #[test]
    fn a_person_changes_the_defaults_a_version_has_and_no_other() {
        let manifest =
            format!(r#"{SMALL},"defaults":{{"base_url":"https://a.example","days":3}}}}"#);
        let manifest = read("r:local.a:1.0.0", &manifest).unwrap();
        let changed = |text: &str| manifest.customized(&json::read(text.as_bytes()).unwrap(), None);
        assert_eq!(changed(r#"{ "days": 5 }"#).unwrap(), r#"{"days":5}"#);
        for wrong in [r#"{"days":"5"}"#, r#"{"weeks":1}"#, "[]"] {
            assert_eq!(
                changed(wrong).unwrap_err().reason.as_str(),
                "default_unknown"
            );
        }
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
