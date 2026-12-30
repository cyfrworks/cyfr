// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The builds role, as a home speaks to it: a build order, the lines it is
//! answered in, and what the role says it builds with
//! (`contracts/vectors/locus_builds.json`).
//!
//! An order is one signed request. Its answer comes as the build goes: what
//! the build says, its files a piece at a time, and last of all a result
//! that names each file, or a refusal. The role is a stranger: a line is
//! held to every rule of the wire before anything of it is kept, and no file
//! is handed on before a result names it. Neither the sources nor what came
//! of them is ever printed.

use std::time::Duration;

use compendium::{BuildOrder, BuildRefusal, Output, Toolchain};
use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::json::{self, Integer, Members, Value, object};
use prima::locus::envelope::AUTH_HEADER;
use prima::locus::pool::Held;
use prima::mac::{Envelope, Field, FieldType, InvalidField, Key};
use prima::{HomeId, b64};

use super::http::{self, Broken, NoLine};
use super::{LocusClient, Way, now_ms, random};
use crate::ports::{LocusRole, RoleBytes};

/// The version every body and every line carries.
pub(crate) const VERSION: u64 = 4;
/// What its requests are signed as.
const LABEL: &str = "cyfr-locus/v1/builds";
/// A request's header, which names the home it is of.
pub(crate) const REQUEST: Envelope = Envelope {
    label: LABEL,
    kind: "request",
    fields: &[
        ("home", FieldType::Text),
        ("ts", FieldType::Integer),
        ("nonce", FieldType::Text),
    ],
};
pub(crate) const BUILD: &str = "/locus/v1/builds/build";
pub(crate) const HEALTH: &str = "/locus/v1/builds/health";

/// The most of an order's sources and libraries, together.
pub(crate) const MAX_INPUT_BYTES: usize = 1024 * 1024;
/// The most a request's body spans. The role reads nothing of a longer one.
pub(crate) const MAX_REQUEST_BYTES: usize = 2_000_000;
const MAX_OUTPUT_BYTES: usize = 64 * 1024 * 1024;
const MAX_OUTPUT_FILES: usize = 500;
const MAX_OUTPUT_PATH_BYTES: usize = 1024;
/// The most of a file in one line.
pub(crate) const MAX_CHUNK_BYTES: usize = 784_845;
/// The most a line of a file spans, its newline among it as in each bound of
/// a line.
const MAX_OUTPUT_LINE_BYTES: usize = 1024 * 1024;
/// The most a result spans, which is the most any line does.
const MAX_LINE_BYTES: usize = 1_079_592;
/// The most values of a request's body, and of a line.
const MAX_VALUES: usize = 1 << 16;
/// The most a build says at once, and the most a refusal's sentence spans.
const MAX_SAID_BYTES: usize = 65_536;
/// The most the lines of a build's log span together.
const MAX_LOG_BYTES: usize = 2_000_000;
const MAX_TEXT_BYTES: usize = 256;

const STAGES: [&str; 4] = ["preparing", "compiling", "validating", "output"];
const LANGUAGES: [&str; 2] = ["rust", "javascript"];
/// Why the role does not take a header.
const UNAUTHORIZED: [&str; 6] = [
    "unknown_version",
    "malformed",
    "outside_window",
    "unknown_home",
    "bad_mac",
    "replayed",
];
/// Those of them by which it does not know the home, or by another secret.
const UNKNOWN: [&str; 2] = ["unknown_home", "bad_mac"];

/// A reagent build's component and its lockfile. Whatever else it makes is
/// WIT, below its own folder.
const COMPONENT: &str = "reagent.wasm";
const LOCKFILE: &str = "Cargo.lock";
const WIT: &str = "wit/";

/// How long a build has. The role is told when that is over, and ends it.
const BUDGET: Duration = Duration::from_secs(270);
/// How long past that the role's own word of it is waited for.
const GRACE: Duration = Duration::from_secs(10);
/// How long the role has to say what it builds with.
const SAYS: Duration = Duration::from_secs(5);

/// The builds role of a home's Locus.
pub(super) struct Builds {
    /// Where it listens: a host and a port.
    pub(super) address: String,
    /// What it holds of the home, which signs each request to it.
    pub(super) key: Key,
    pub(super) way: Way,
}

impl Builds {
    pub(super) const fn new(address: String, key: Key, way: Way) -> Self {
        Self { address, key, way }
    }
}

/// The header of a request of `home`'s that `body` is, under what the role holds
/// of it.
fn signs(
    key: &Key,
    home: HomeId,
    ts: u64,
    nonce: &str,
    body: &[u8],
) -> Result<String, InvalidField> {
    let values = [
        Field::Text(home.as_str()),
        Field::Integer(ts),
        Field::Text(nonce),
    ];
    REQUEST.sign(key, &values, body)
}

/// What an entry is to the role, and the language it builds one from. None
/// for a scroll, which nothing builds: its source is what it holds.
pub(crate) const fn target(kind: EntryKind) -> Option<(&'static str, &'static str)> {
    match kind {
        EntryKind::Reagent => Some(("reagent", "rust")),
        EntryKind::Tincture => Some(("tincture", "javascript")),
        EntryKind::Scroll => None,
    }
}

/// Why a line is none of this wire's, or an answer breaks its rules.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Unread {
    NotJson,
    Version,
    UnknownField,
    MissingField,
    InvalidField,
    /// A target and a language that are not built together.
    Unpaired,
    TooLarge,
    TooMany,
    DuplicatePath,
    UnsafePath,
    /// A line of a file with nothing of it.
    EmptyChunk,
    OutOfOrder,
    /// A file gone on with after another began.
    PathRevisited,
    /// A result names a file that never came.
    Unsent,
    /// A file came that the result does not name.
    Unnamed,
    SizeMismatch,
    DigestMismatch,
    /// A line that answers something nobody asked here.
    Unasked,
}

/// What answers so does not speak this wire, whatever it calls itself.
impl From<Unread> for BuildRefusal {
    fn from(_: Unread) -> Self {
        Self::ProtocolMismatch
    }
}

/// Whether `path` stays below its root as both ends of the wire read it: no
/// root, no segment that is or decodes to a step up, and none of what a
/// system reads as a separator or an end. A segment of nothing is no
/// segment.
fn is_safe(path: &str) -> bool {
    let segments: Vec<&str> = path.split('/').filter(|it| !it.is_empty()).collect();
    let spans = segments.iter().map(|it| it.len() + 1).sum::<usize>();
    let segment = |segment: &&str| {
        !matches!(*segment, "." | "..")
            && !segment.contains(['\0', '\\'])
            && !climbs(segment.as_bytes())
            && segment.len() <= 240
    };
    !path.starts_with('/')
        && segments.len() <= 32
        && spans <= MAX_OUTPUT_PATH_BYTES + 1
        && segments.iter().all(segment)
}

/// Whether `segment`, decoded until nothing of it is encoded, is a dot or
/// holds a step up between separators. One newline at its end hides none.
fn climbs(segment: &[u8]) -> bool {
    let mut decoded = segment.to_vec();
    loop {
        let next = decode(&decoded);
        if next == decoded {
            break;
        }
        decoded = next;
    }
    let shown = decoded.strip_suffix(b"\n").unwrap_or(&decoded);
    let mut steps = shown.split(|b| matches!(b, b'/' | b'\\'));
    decoded == b"." || steps.any(|step| step == b"..")
}

/// `text` with each `%` and two hexadecimal digits as the byte they spell.
fn decode(text: &[u8]) -> Vec<u8> {
    let digit = |at: usize| (*text.get(at)? as char).to_digit(16);
    let mut decoded = Vec::with_capacity(text.len());
    let mut at = 0;
    while let Some(byte) = text.get(at) {
        let spelled = (*byte == b'%')
            .then(|| Some(digit(at + 1)? << 4 | digit(at + 2)?))
            .flatten();
        decoded.push(spelled.map_or(*byte, |spelled| spelled as u8));
        at += if spelled.is_some() { 3 } else { 1 };
    }
    decoded
}

/// The members of a body or a line, once it is an object of this version.
pub(crate) fn versioned(text: &[u8]) -> Result<Members, Unread> {
    let Ok(Value::Object(members)) = json::read_carried(text, MAX_VALUES) else {
        return Err(Unread::NotJson);
    };
    match members.get("version") {
        Some(version) if *version == Value::from(VERSION) => Ok(members),
        _ => Err(Unread::Version),
    }
}

/// Whether `members` are those `names` and nothing else.
pub(crate) fn exact(members: &Members, names: &[&str]) -> Result<(), Unread> {
    if members.names().any(|name| !names.contains(&name)) {
        return Err(Unread::UnknownField);
    }
    let whole = names.iter().all(|name| members.contains_key(name));
    whole.then_some(()).ok_or(Unread::MissingField)
}

/// The members of an entry of a list, which are exactly `names`.
pub(crate) fn entry<'v>(value: &'v Value, names: &[&str]) -> Result<&'v Members, Unread> {
    let members = value.as_object().ok_or(Unread::InvalidField)?;
    exact(members, names).map(|()| members)
}

pub(crate) fn text<'m>(members: &'m Members, name: &str) -> Result<&'m str, Unread> {
    let value = members.get(name).ok_or(Unread::MissingField)?;
    value.as_text().ok_or(Unread::InvalidField)
}

/// The bytes a member spells, as a carried wire reads them.
pub(crate) fn bytes(members: &Members, name: &str) -> Result<Vec<u8>, Unread> {
    b64::decode_carried(text(members, name)?).ok_or(Unread::InvalidField)
}

/// The relative path a member names.
pub(crate) fn path<'m>(members: &'m Members, name: &str) -> Result<&'m str, Unread> {
    let path = text(members, name)?;
    let safe = !path.is_empty() && is_safe(path);
    safe.then_some(path).ok_or(Unread::UnsafePath)
}

/// The path of a file a build made. A line's bound counts two bytes for each
/// of its own, so it has no character that is written in more.
fn output_path(members: &Members) -> Result<&str, Unread> {
    let named = text(members, "path")?;
    if named.len() > MAX_OUTPUT_PATH_BYTES || named.bytes().any(|b| b.is_ascii_control()) {
        return Err(Unread::InvalidField);
    }
    path(members, "path")
}

/// The integer of `value` when it is not below zero, however large.
pub(crate) fn whole(value: &Value) -> Option<&Integer> {
    let Value::Integer(value) = value else {
        return None;
    };
    (!value.as_str().starts_with('-')).then_some(value)
}

/// The same above zero.
pub(crate) fn positive(value: &Value) -> Option<&Integer> {
    whole(value).filter(|value| value.as_str() != "0")
}

/// The integer of a member, from `least` to the most bytes a build makes.
fn counted(members: &Members, name: &str, least: u64) -> Result<u64, Unread> {
    let counted = members.get(name).and_then(Value::as_integer);
    let within = least..=MAX_OUTPUT_BYTES as u64;
    counted
        .filter(|counted| within.contains(counted))
        .ok_or(Unread::InvalidField)
}

/// Which kind of entry a body is of: a target, and the language that is
/// built from.
pub(crate) fn pairing(members: &Members) -> Result<EntryKind, Unread> {
    let (language, named) = (text(members, "language")?, text(members, "target_type")?);
    let built = [EntryKind::Reagent, EntryKind::Tincture].into_iter();
    let mut built = built.filter_map(|kind| Some((kind, target(kind)?)));
    let (kind, (_, from)) = built
        .find(|(_, (target, _))| *target == named)
        .filter(|_| LANGUAGES.contains(&language))
        .ok_or(Unread::InvalidField)?;
    (from == language).then_some(kind).ok_or(Unread::Unpaired)
}

/// Files as a request carries them.
fn files<'f>(files: impl Iterator<Item = &'f (String, Vec<u8>)>) -> Value {
    let file = |(path, bytes): &(String, Vec<u8>)| {
        object([
            ("base64", b64::encode(bytes).as_str().into()),
            ("path", path.as_str().into()),
        ])
    };
    Value::List(files.map(file).collect())
}

/// The body that orders a build for `athanor` to be over by `deadline`, in
/// Unix milliseconds. None for an order past what a request carries, of
/// which the role would read nothing, and for one of an entry it builds none
/// of.
///
/// A library is sent with its own package alone: the packages below its
/// `deps/` are none a build is made against. The role resolves a crate's
/// dependencies where the sources have no lockfile, and keeps to theirs
/// where they have one.
pub(crate) fn order(athanor: &str, order: &BuildOrder, deadline: u64) -> Option<String> {
    let own = |(path, _): &&(String, Vec<u8>)| !path.contains('/');
    let spans = |files: &[(String, Vec<u8>)]| files.iter().map(|(_, it)| it.len()).sum::<usize>();
    let libraries = order.libraries.iter();
    let inputs = libraries.clone().map(|library| {
        let wit = library.wit.iter().filter(own).map(|(_, it)| it.len());
        library.component.len() + wit.sum::<usize>()
    });
    if spans(&order.files) + inputs.sum::<usize>() > MAX_INPUT_BYTES {
        return None;
    }
    let (named, language) = target(order.kind)?;
    let mut body = Members::from([
        ("athanor_id".to_owned(), athanor.into()),
        ("deadline".to_owned(), deadline.into()),
        ("language".to_owned(), language.into()),
        ("resolve".to_owned(), Value::Bool(false)),
        ("sources".to_owned(), files(order.files.iter())),
        ("target_type".to_owned(), named.into()),
        ("version".to_owned(), VERSION.into()),
    ]);
    if !order.libraries.is_empty() {
        let library = |library: &compendium::Library| {
            object([
                ("digest", library.digest.to_string().as_str().into()),
                ("reference", library.entry.to_string().as_str().into()),
                ("wasm", b64::encode(&library.component).as_str().into()),
                ("wit", files(library.wit.iter().filter(own))),
            ])
        };
        let libraries = Value::List(libraries.map(library).collect());
        body.insert("libraries".to_owned(), libraries);
    }
    let body = json::write(&Value::Object(body));
    (body.len() <= MAX_REQUEST_BYTES).then_some(body)
}

/// The body that asks what the role builds with.
pub(crate) fn asks_health() -> String {
    json::write(&object([("version", VERSION.into())]))
}

/// One line of an answer.
enum Line {
    /// What the build says: the stage it is at, and a message.
    Said(&'static str, String),
    /// The next piece of a file, and which of the answer's pieces it is.
    Piece(String, u64, Vec<u8>),
    /// Each file the build made: its path, its size and what it hashes to.
    Result(EntryKind, Vec<(String, u64, Digest)>),
    /// Why there is no result, with how the build itself ended where it did.
    Refused(BuildRefusal, Option<String>),
    /// What the role builds with.
    Health(Vec<Toolchain>),
}

/// Reads one line, without its newline.
fn line(read: &[u8]) -> Result<Line, Unread> {
    let spans = read.len() + 1;
    if spans > MAX_LINE_BYTES {
        return Err(Unread::TooLarge);
    }
    let members = versioned(read)?;
    match text(&members, "type")? {
        "progress" => {
            exact(&members, &["version", "type", "stage", "message"])?;
            let stage = text(&members, "stage")?;
            let stage = STAGES.into_iter().find(|it| *it == stage);
            let stage = stage.ok_or(Unread::InvalidField)?;
            let message = text(&members, "message")?;
            if message.len() > MAX_SAID_BYTES {
                return Err(Unread::TooLarge);
            }
            Ok(Line::Said(stage, message.to_owned()))
        }
        "output" => {
            exact(&members, &["version", "type", "path", "seq", "bytes"])?;
            let path = output_path(&members)?.to_owned();
            let seq = counted(&members, "seq", 1)?;
            if text(&members, "bytes")?.len() > MAX_CHUNK_BYTES.div_ceil(3) * 4 {
                return Err(Unread::TooLarge);
            }
            let piece = bytes(&members, "bytes")?;
            if piece.is_empty() {
                return Err(Unread::EmptyChunk);
            }
            if piece.len() > MAX_CHUNK_BYTES || spans > MAX_OUTPUT_LINE_BYTES {
                return Err(Unread::TooLarge);
            }
            Ok(Line::Piece(path, seq, piece))
        }
        "result" => {
            exact(
                &members,
                &["version", "type", "language", "target_type", "outputs"],
            )?;
            let kind = pairing(&members)?;
            Ok(Line::Result(kind, outputs(kind, members.get("outputs"))?))
        }
        "refusal" => {
            exact(&members, &["version", "type", "class", "reason"])?;
            let refusal = BuildRefusal::of(text(&members, "class")?);
            let refusal = refusal.ok_or(Unread::InvalidField)?;
            let reason = members.get("reason").ok_or(Unread::MissingField)?;
            let ended = ended(&refusal, reason)?;
            Ok(Line::Refused(refusal, ended))
        }
        "health" => {
            exact(&members, &["version", "type", "toolchains"])?;
            let named = members.get("toolchains").ok_or(Unread::MissingField)?;
            let named = entry(named, &LANGUAGES)?;
            let offered = LANGUAGES.iter().map(|language| toolchain(named, language));
            let offered = offered.collect::<Result<Vec<_>, _>>()?;
            Ok(Line::Health(offered.into_iter().flatten().collect()))
        }
        _ => Err(Unread::InvalidField),
    }
}

/// The files a result names, each once.
fn outputs(kind: EntryKind, named: Option<&Value>) -> Result<Vec<(String, u64, Digest)>, Unread> {
    let named = named.and_then(Value::as_list).ok_or(Unread::InvalidField)?;
    if named.is_empty() {
        return Err(Unread::InvalidField);
    }
    if named.len() > MAX_OUTPUT_FILES {
        return Err(Unread::TooMany);
    }
    let mut read: Vec<(String, u64, Digest)> = Vec::new();
    let mut whole = 0;
    for output in named {
        let output = entry(output, &["path", "size", "digest"])?;
        let path = output_path(output)?;
        let size = counted(output, "size", 0)?;
        let digest = Digest::parse(text(output, "digest")?).map_err(|_| Unread::InvalidField)?;
        if read.iter().any(|(named, ..)| named == path) {
            return Err(Unread::DuplicatePath);
        }
        whole += size;
        if whole > MAX_OUTPUT_BYTES as u64 {
            return Err(Unread::TooLarge);
        }
        read.push((path.to_owned(), size, digest));
    }
    let of_a_reagent = |(path, ..): &(String, u64, Digest)| {
        path == COMPONENT || path == LOCKFILE || (path.starts_with(WIT) && path.ends_with(".wit"))
    };
    let is_it = |(path, ..): &(String, u64, Digest)| path == COMPONENT;
    let asked =
        kind != EntryKind::Reagent || (read.iter().any(is_it) && read.iter().all(of_a_reagent));
    asked.then_some(read).ok_or(Unread::InvalidField)
}

/// How the build itself ended, where `reason` is of one that ran and failed,
/// and why the role does not take the home's word, where it does not. Nobody
/// here says more of any other refusal than its name, whose reason only has to
/// be one of its own.
fn ended(refusal: &BuildRefusal, reason: &Value) -> Result<Option<String>, Unread> {
    let alone = |name: &str| {
        let members = reason.as_object().filter(|it| it.len() == 1)?;
        members.get(name)
    };
    let said = |value: Option<&Value>, most: usize| {
        let text = value.and_then(Value::as_text);
        text.is_some_and(|text| (1..=most).contains(&text.len()))
    };
    let reads = match refusal {
        BuildRefusal::Failed { .. } => match (alone("status"), alone("signal")) {
            // The build itself went well, and what it was to make is not
            // there.
            (Some(Value::Integer(status)), _) if status.as_str() == "0" => {
                return Ok(Some("the build failed".to_owned()));
            }
            (Some(Value::Integer(status)), _) => {
                return Ok(Some(format!("the build failed (exit {})", status.as_str())));
            }
            (_, Some(Value::Text(signal))) if said(alone("signal"), MAX_TEXT_BYTES) => {
                return Ok(Some(format!("the build was killed ({signal})")));
            }
            _ => false,
        },
        BuildRefusal::Malformed | BuildRefusal::Unavailable => said(Some(reason), MAX_SAID_BYTES),
        BuildRefusal::Unauthorized => {
            let why = reason.as_text().filter(|why| UNAUTHORIZED.contains(why));
            let why = why.ok_or(Unread::InvalidField)?;
            return Ok(Some(why.to_owned()));
        }
        BuildRefusal::Capacity => alone("max").and_then(positive).is_some(),
        BuildRefusal::Timeout => alone("budget_ms").and_then(whole).is_some(),
        BuildRefusal::Memory => {
            let cause = alone("cause").and_then(Value::as_text);
            let limit = alone("limit_bytes").and_then(positive);
            limit.is_some() || matches!(cause, Some("machine" | "either"))
        }
        BuildRefusal::NoMemory => Held::read(reason).is_some(),
        BuildRefusal::ProtocolMismatch => {
            let builder = reason.get("builder").and_then(positive);
            let client = reason.get("client");
            let client = client.is_some_and(|it| *it == Value::Null || positive(it).is_some());
            let both = reason.as_object().is_some_and(|it| it.len() == 2);
            both && builder.is_some() && client
        }
    };
    reads.then_some(None).ok_or(Unread::InvalidField)
}

/// The toolchain of `language`, where the role has it. The wire says nothing
/// it hashes to, so it is known by what the role says of it: it is another
/// once that is.
fn toolchain(named: &Members, language: &str) -> Result<Option<Toolchain>, Unread> {
    let said = named.get(language).ok_or(Unread::MissingField)?;
    let members = entry(said, &["available", "command", "description"])?;
    let available = members.get("available").and_then(Value::as_bool);
    let available = available.ok_or(Unread::InvalidField)?;
    for name in ["command", "description"] {
        if !(1..=MAX_TEXT_BYTES).contains(&text(members, name)?.len()) {
            return Err(Unread::InvalidField);
        }
    }
    Ok(available.then(|| Toolchain {
        name: language.to_owned(),
        digest: Digest::of(json::write(said).as_bytes()),
    }))
}

/// What a build made, as the result that ended it names it.
pub(crate) struct Made {
    pub(crate) outputs: Vec<Output>,
    /// Each thing the build said on a line of its own.
    pub(crate) log: String,
}

/// The answer to one order, as far as it was read.
pub(crate) struct Answer {
    /// What was ordered.
    kind: EntryKind,
    log: String,
    /// What the log's lines came to on the wire.
    logged: usize,
    /// Each file a piece came of, the one that is still coming last.
    files: Vec<(String, Vec<u8>)>,
    /// Of all the files.
    bytes: usize,
    pieces: u64,
    /// Whether the role said that it does not know the home by what it was
    /// asked with.
    is_unknown: bool,
}

impl Answer {
    pub(crate) fn new(kind: EntryKind) -> Self {
        Self {
            kind,
            log: String::new(),
            logged: 0,
            files: Vec::new(),
            bytes: 0,
            pieces: 0,
            is_unknown: false,
        }
    }

    /// Reads the next line, without its newline, and answers what the build
    /// came to once the line says it. Nothing is read after that one.
    pub(crate) fn line(
        &mut self,
        read: &[u8],
    ) -> Result<Option<Result<Made, BuildRefusal>>, Unread> {
        match line(read)? {
            Line::Said(stage, message) => {
                self.logged += read.len() + 1;
                if self.logged > MAX_LOG_BYTES {
                    return Err(Unread::TooLarge);
                }
                self.says(&format!("{stage}: {message}"));
                Ok(None)
            }
            Line::Piece(path, seq, piece) => self.piece(path, seq, piece).map(|()| None),
            Line::Result(kind, named) if kind == self.kind => {
                let outputs = self.named(named)?;
                let log = std::mem::take(&mut self.log);
                Ok(Some(Ok(Made { outputs, log })))
            }
            Line::Refused(BuildRefusal::Failed { .. }, ended) => {
                self.says(&ended.unwrap_or_default());
                let log = std::mem::take(&mut self.log);
                Ok(Some(Err(BuildRefusal::Failed { log })))
            }
            // Whether the role takes the home's word is between the home and
            // its Locus, and may be otherwise the next time. Whoever ordered
            // the build is told that nothing builds just now.
            Line::Refused(BuildRefusal::Unauthorized, why) => {
                self.is_unknown = why.is_some_and(|why| UNKNOWN.contains(&why.as_str()));
                Ok(Some(Err(BuildRefusal::Unavailable)))
            }
            Line::Refused(refusal, _) => Ok(Some(Err(refusal))),
            Line::Result(..) | Line::Health(_) => Err(Unread::Unasked),
        }
    }

    fn says(&mut self, text: &str) {
        self.log.push_str(text);
        self.log.push('\n');
    }

    /// Keeps the next piece: of the file that is coming, or of one that did
    /// not come before.
    fn piece(&mut self, path: String, seq: u64, piece: Vec<u8>) -> Result<(), Unread> {
        self.pieces += 1;
        if seq != self.pieces {
            return Err(Unread::OutOfOrder);
        }
        let goes_on = self.files.last().is_some_and(|(coming, _)| *coming == path);
        if !goes_on {
            if self.files.iter().any(|(came, _)| *came == path) {
                return Err(Unread::PathRevisited);
            }
            if self.files.len() == MAX_OUTPUT_FILES {
                return Err(Unread::TooMany);
            }
        }
        self.bytes += piece.len();
        if self.bytes > MAX_OUTPUT_BYTES {
            return Err(Unread::TooLarge);
        }
        match self.files.last_mut().filter(|_| goes_on) {
            Some((_, bytes)) => bytes.extend(piece),
            None => self.files.push((path, piece)),
        }
        Ok(())
    }

    /// The files that came, as a result names them: every one of them, each
    /// at the size and the digest of its own bytes, and no other but one
    /// with nothing in it, which is never sent.
    fn named(&mut self, named: Vec<(String, u64, Digest)>) -> Result<Vec<Output>, Unread> {
        let mut files = std::mem::take(&mut self.files);
        let came = |path: &str| files.iter().any(|(came, _)| came == path);
        if named.iter().any(|(path, size, _)| *size > 0 && !came(path)) {
            return Err(Unread::Unsent);
        }
        if !files
            .iter()
            .all(|(came, _)| named.iter().any(|(path, ..)| path == came))
        {
            return Err(Unread::Unnamed);
        }
        let mut outputs = Vec::with_capacity(named.len());
        for (path, size, digest) in named {
            let at = files.iter().position(|(came, _)| *came == path);
            let bytes = at.map(|at| files.swap_remove(at).1).unwrap_or_default();
            if bytes.len() as u64 != size {
                return Err(Unread::SizeMismatch);
            }
            if Digest::of(&bytes) != digest {
                return Err(Unread::DigestMismatch);
            }
            outputs.push(Output {
                path,
                digest,
                bytes,
            });
        }
        Ok(outputs)
    }
}

/// What a home without the role is told, and one whose role did not answer,
/// or not to the end: nothing came of the order, and it can be made again.
impl From<Broken> for BuildRefusal {
    fn from(Broken: Broken) -> Self {
        Self::Unavailable
    }
}

impl From<NoLine> for BuildRefusal {
    fn from(why: NoLine) -> Self {
        match why {
            NoLine::Broken => Self::Unavailable,
            NoLine::TooLong => Unread::TooLarge.into(),
        }
    }
}

type Lines = http::Lines<tokio::io::BufReader<RoleBytes>>;

impl LocusClient {
    /// Posts `body` to the role's `route`, signed where the route takes
    /// nobody's word, and answers the lines of its answer. The last of them
    /// says what came of it, whatever the answer's status.
    async fn posts(&self, route: &str, body: &str, signed: bool) -> Result<Lines, BuildRefusal> {
        const UNAVAILABLE: BuildRefusal = BuildRefusal::Unavailable;
        let role = self.builds.as_ref().ok_or(UNAVAILABLE)?;
        let mut headers = vec![("content-type", "application/json".to_owned())];
        if signed {
            let nonce = b64::encode_url(&random::<18>().map_err(|_| UNAVAILABLE)?);
            let header = signs(&role.key, self.home, now_ms(), &nonce, body.as_bytes());
            headers.push((AUTH_HEADER, header.map_err(|_| UNAVAILABLE)?));
        }
        let headers: Vec<_> = headers
            .iter()
            .map(|(name, it)| (*name, it.as_str()))
            .collect();
        let reached = role.way.reaches(LocusRole::Builds, &role.address).await?;
        let reached = std::future::ready(Ok(reached));
        let opened = http::open(reached, &role.address, route, &headers, body.as_bytes()).await;
        if signed && opened.is_err() {
            self.doubt.arises();
        }
        Ok(opened?)
    }

    /// Has the role run a build of the home's, and answers what it made or
    /// why it made nothing. Whoever lets go of it lets go of the build: the
    /// role ends one whose connection closed.
    pub(crate) async fn build(&self, ordered: &BuildOrder) -> Result<Made, BuildRefusal> {
        // The role is asked for a kind of entry, which it builds one way, and
        // for none that nothing builds.
        if target(ordered.kind).is_none_or(|(_, language)| ordered.toolchain != language) {
            return Err(BuildRefusal::Unavailable);
        }
        let built = async {
            let deadline = now_ms().saturating_add(BUDGET.as_millis() as u64);
            // The header says which home's it is.
            let athanor = ordered.athanor.to_string();
            let body = order(&athanor, ordered, deadline).ok_or(BuildRefusal::Malformed)?;
            let mut lines = self.posts(BUILD, &body, true).await?;
            let mut answer = Answer::new(ordered.kind);
            loop {
                let line = lines.next(MAX_LINE_BYTES).await;
                // An answer that ends before it says what came of the build
                // is one that was cut short. The role ends that of a home it
                // knows no more so, and says nothing of why.
                if matches!(line, Ok(None) | Err(NoLine::Broken)) {
                    self.doubt.arises();
                }
                let line = line?.ok_or(Broken)?;
                if let Some(came) = answer.line(&line)? {
                    if answer.is_unknown {
                        self.doubt.arises();
                    }
                    return came;
                }
            }
        };
        let within = tokio::time::timeout(BUDGET + GRACE, built);
        within.await.unwrap_or(Err(BuildRefusal::Timeout))
    }

    /// What the role builds with just now. A home that was given no such role
    /// builds with nothing, which is no failure of anything.
    pub(crate) async fn builds_with(&self) -> Result<Vec<Toolchain>, BuildRefusal> {
        if self.builds.is_none() {
            return Ok(Vec::new());
        }
        let said = async {
            let mut lines = self.posts(HEALTH, &asks_health(), false).await?;
            let read = lines.next(MAX_LINE_BYTES).await?.ok_or(Broken)?;
            match line(&read)? {
                Line::Health(toolchains) => Ok(toolchains),
                Line::Refused(refusal, _) => Err(refusal),
                Line::Said(..) | Line::Piece(..) | Line::Result(..) => Err(Unread::Unasked.into()),
            }
        };
        let within = tokio::time::timeout(SAYS, said);
        within.await.unwrap_or(Err(BuildRefusal::Unavailable))
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use prima::locus::worker::Root;
    use prima::mac;
    use prima::testkit::{Vectors, case_bytes, integer, vectors};
    use prima::{AthanorId, RunId, Secret};
    use serde_json::Value as Json;

    use super::*;

    fn wire() -> Vectors {
        vectors("locus_builds")
    }

    /// The text a grammar of the file makes: its template, with each `@@`
    /// replaced by the next fill.
    fn makes(grammar: &Json) -> String {
        let mut fills = grammar["fills"].as_array().unwrap().iter();
        let mut parts = grammar["template"].as_str().unwrap().split("@@");
        let mut made = parts.next().unwrap().to_owned();
        for part in parts {
            let fill = fills.next().unwrap();
            let item = match fill["item"].as_str() {
                Some(item) => item.to_owned(),
                None => makes(&fill["item"]),
            };
            for at in 1..=integer(&fill["times"]) {
                if at > 1 {
                    made.push_str(fill["joiner"].as_str().unwrap());
                }
                match item.contains("{n}") {
                    true => made.push_str(&item.replace("{n}", &at.to_string())),
                    false => made.push_str(&item),
                }
            }
            made.push_str(part);
        }
        assert!(fills.next().is_none());
        made
    }

    /// The text of a case, written out or made. None where it has neither.
    pub(crate) fn given(case: &Json) -> Option<String> {
        if let Some(body) = case.get("body") {
            return Some(body.as_str().unwrap().to_owned());
        }
        let grammar = case.get("synthesize")?;
        let made = makes(grammar);
        assert_eq!(Digest::of(made.as_bytes()).hex(), grammar["sha256"]);
        Some(made)
    }

    /// Why something does not read, by the name the file gives it.
    pub(crate) fn named(why: Unread) -> &'static str {
        match why {
            Unread::NotJson => "not_json",
            Unread::Version => "version",
            Unread::UnknownField => "unknown_field",
            Unread::MissingField => "missing_field",
            Unread::InvalidField => "invalid_field",
            Unread::Unpaired => "unpaired",
            Unread::TooLarge => "too_large",
            Unread::TooMany => "too_many",
            Unread::DuplicatePath => "duplicate_path",
            Unread::UnsafePath => "unsafe_path",
            Unread::EmptyChunk => "empty_chunk",
            Unread::OutOfOrder => "out_of_order",
            Unread::PathRevisited => "path_revisited",
            Unread::Unsent => "unsent",
            Unread::Unnamed => "unnamed",
            Unread::SizeMismatch => "size_mismatch",
            Unread::DigestMismatch => "digest_mismatch",
            Unread::Unasked => "unasked",
        }
    }

    /// What an answer of one line comes to.
    pub(crate) fn answers(line: &str) -> Result<(), BuildRefusal> {
        let read = Answer::new(EntryKind::Reagent).line(line.as_bytes());
        read.unwrap().expect("the last line").map(drop)
    }

    #[test]
    fn the_wire_is_what_its_file_says() {
        wire().assert_sections(
            &[
                "auth_accepted",
                "auth_header",
                "auth_rejected",
                "backends_key_hex",
                "backends_request_key_hex",
                "bounds",
                "domain",
                "health_request",
                "invalid_health_requests",
                "invalid_lines",
                "invalid_requests",
                "key_hex",
                "key_text",
                "label",
                "language_for",
                "languages",
                "lines",
                "paths",
                "reagent_lockfile",
                "reagent_wasm",
                "reagent_wit",
                "request",
                "request_key_hex",
                "request_reads",
                "routes",
                "service",
                "stages",
                "statuses",
                "version",
                "window_ms",
            ],
            // The role's own: what it counts a build as, how it meets a
            // connection, what it keeps of a build's log, and what its
            // writers refuse to write.
            &["counted", "listener", "log", "writes"],
        );
        let text = |section: &str| wire().section(section).as_str().unwrap();
        assert_eq!(*wire().section("version"), VERSION);
        assert_eq!(format!("{}/{}", text("domain"), text("service")), LABEL);
        assert_eq!(text("label"), LABEL);
        assert_eq!(text("auth_header"), AUTH_HEADER);
        assert_eq!(*wire().section("window_ms"), mac::WINDOW_MS);
        let routes = serde_json::json!({ "build": BUILD, "health": HEALTH });
        assert_eq!(*wire().section("routes"), routes);
        assert_eq!(wire().texts("languages"), LANGUAGES);
        assert_eq!(wire().texts("stages"), STAGES);
        assert_eq!(text("reagent_wasm"), COMPONENT);
        assert_eq!(text("reagent_lockfile"), LOCKFILE);
        assert_eq!(format!("{}/", text("reagent_wit")), WIT);
        assert_eq!(target(EntryKind::Scroll), None);
        let kinds = [EntryKind::Reagent, EntryKind::Tincture].map(|it| target(it).unwrap());
        let kinds = Json::from_iter(kinds.map(|(kind, language)| (kind, language)));
        assert_eq!(*wire().section("language_for"), kinds);

        let bounds = wire().section("bounds").as_object().unwrap();
        assert_eq!(bounds.len(), 13);
        for (name, most) in bounds {
            let held = match name.as_str() {
                "max_source_bytes" => MAX_INPUT_BYTES,
                "max_source_files" => crate::testkit::locus::builds::MAX_SOURCE_FILES,
                "max_request_bytes" => MAX_REQUEST_BYTES,
                "max_output_bytes" => MAX_OUTPUT_BYTES,
                "max_output_files" => MAX_OUTPUT_FILES,
                "max_output_path_bytes" => MAX_OUTPUT_PATH_BYTES,
                "max_output_line_bytes" => MAX_OUTPUT_LINE_BYTES,
                "max_chunk_bytes" => MAX_CHUNK_BYTES,
                "max_result_line_bytes" | "max_line_size" => MAX_LINE_BYTES,
                "max_line_bytes" => MAX_SAID_BYTES,
                "max_log_bytes" => MAX_LOG_BYTES,
                "max_library_wit_files" => crate::testkit::locus::builds::MAX_LIBRARY_WIT_FILES,
                other => panic!("nobody holds to {other}"),
            };
            assert_eq!(held as u64, integer(most), "{name}");
        }
    }

    fn key(section: &str) -> Key {
        let digits = wire().section(section).as_str().unwrap();
        mac::key_from_hex(&Secret::new(digits.to_owned())).unwrap()
    }

    #[test]
    fn a_home_signs_a_request_as_itself_under_the_roles_own_key() {
        let made = |section: &str| Root::new(key(section)).builds_key();
        let derived = made("key_hex");
        assert!(derived.eq_ct(&key("request_key_hex")));
        // Another secret's key signs nothing for this one.
        let others = made("backends_key_hex");
        assert!(!others.eq_ct(&derived) && !others.eq_ct(&key("backends_request_key_hex")));
        let texts = &wire().section("key_text");
        for (which, reads) in [("valid", true), ("invalid", false)] {
            for text in texts[which].as_array().unwrap() {
                let text = Secret::new(text.as_str().unwrap().to_owned());
                assert_eq!(mac::key_from_hex(&text).is_some(), reads);
            }
        }

        let request = wire().section("request");
        let body = request["body"].as_str().unwrap();
        let nonce = request["nonce"].as_str().unwrap();
        let (home, ts) = ("abcdefghijklmnop", integer(&request["ts"]));
        let values = [Field::Text(home), Field::Integer(ts), Field::Text(nonce)];
        let hash = Digest::of(body.as_bytes()).hex();
        let canonical = REQUEST.canonical(&values, &hash).unwrap();
        assert_eq!(canonical, request["canonical"]);
        let home = HomeId::parse(home).unwrap();
        let header = signs(&derived, home, ts, nonce, body.as_bytes()).unwrap();
        assert_eq!(header, request["header"]);
        assert!(header.ends_with(request["mac"].as_str().unwrap()));
    }

    fn ordered(files: Vec<(String, Vec<u8>)>, libraries: Vec<compendium::Library>) -> BuildOrder {
        BuildOrder {
            build: RunId::mint(1, [1; 10]),
            athanor: AthanorId::mint(1, [1; 10]),
            kind: EntryKind::Reagent,
            toolchain: "rust".to_owned(),
            sources: Digest::of(b""),
            files,
            libraries,
        }
    }

    #[test]
    fn an_order_is_written_as_the_role_reads_it() {
        let request = wire().section("request");
        let fields = &request["fields"];
        assert_eq!(fields["resolve"], false);
        let mut files = Vec::new();
        for path in fields["sources"].as_object().unwrap().keys() {
            files.push((path.clone(), case_bytes(&fields["sources"], path)));
        }
        files.sort_unstable();
        let athanor = fields["athanor_id"].as_str().unwrap();
        let body = order(
            athanor,
            &ordered(files, vec![]),
            integer(&fields["deadline"]),
        );
        assert_eq!(body.as_deref(), request["body"].as_str());
        let health = wire().section("health_request")["body"].as_str();
        assert_eq!(Some(asks_health().as_str()), health);
    }

    #[test]
    fn an_order_the_role_would_read_nothing_of_is_not_written() {
        let of = |bytes: usize| ("a".to_owned(), vec![b'x'; bytes]);
        let written = |ordered: &BuildOrder| order("ath", ordered, 1).is_some();
        assert!(written(&ordered(vec![of(MAX_INPUT_BYTES)], vec![])));
        assert!(!written(&ordered(vec![of(MAX_INPUT_BYTES + 1)], vec![])));
        // Its libraries count with it, but for what is not sent of them.
        let library = |bytes: usize| compendium::Library {
            entry: prima::EntryRef::parse("r:local.lib:1.0.0").unwrap(),
            digest: Digest::of(b""),
            component: vec![0; bytes - 1],
            wit: vec![
                ("lib.wit".to_owned(), vec![b' ']),
                ("deps/a/a.wit".to_owned(), vec![b' '; 9]),
            ],
        };
        let half = MAX_INPUT_BYTES / 2;
        assert!(written(&ordered(vec![of(half)], vec![library(half)])));
        assert!(!written(&ordered(vec![of(half)], vec![library(half + 1)])));
        // Names enough make a request too long, whatever is in the files.
        let many = |at: usize| (format!("{at}/{}", "\"".repeat(1000)), Vec::new());
        assert!(!written(&ordered((0..1000).map(many).collect(), vec![])));
    }

    #[test]
    fn every_line_is_read_to_its_fields() {
        let lines = wire().section("lines");
        let parts: Vec<_> = lines.as_object().unwrap().keys().collect();
        assert_eq!(
            parts,
            [
                "health",
                "output",
                "progress",
                "reagent_result",
                "refusals",
                "streams",
                "tincture_result"
            ]
        );
        let read = |case: &Json| line(case["body"].as_str().unwrap().as_bytes()).unwrap();
        let progress = &lines["progress"];
        let Line::Said(stage, message) = read(progress) else {
            panic!("what a build says")
        };
        assert_eq!((stage, message.as_str()), {
            let text = |name: &str| progress[name].as_str().unwrap();
            (text("stage"), text("message"))
        });
        let output = &lines["output"];
        let Line::Piece(path, seq, piece) = read(output) else {
            panic!("a piece of a file")
        };
        assert_eq!((path.into(), seq.into()), {
            let fields: (Json, Json) = (output["path"].clone(), output["seq"].clone());
            fields
        });
        assert_eq!(piece, case_bytes(output, "bytes"));
        for (of, kind) in [
            ("reagent_result", EntryKind::Reagent),
            ("tincture_result", EntryKind::Tincture),
        ] {
            let Line::Result(read, named) = read(&lines[of]) else {
                panic!("a result")
            };
            assert_eq!(read, kind);
            let (target, language) = target(kind).unwrap();
            assert_eq!(target, lines[of]["target_type"]);
            assert_eq!(language, lines[of]["language"]);
            let named = named.into_iter().map(|(path, size, digest)| {
                serde_json::json!({ "path": path, "size": size, "digest": digest })
            });
            assert_eq!(Json::from_iter(named), lines[of]["outputs"]);
        }
        let Line::Health(offered) = read(&lines["health"]) else {
            panic!("what the role builds with")
        };
        // What it has not got it does not build with.
        let there = lines["health"]["toolchains"].as_object().unwrap().iter();
        let there = there.filter(|(_, it)| it["available"] == true);
        let there: Vec<_> = there.map(|(language, _)| language.as_str()).collect();
        let offered: Vec<_> = offered.iter().map(|it| it.name.as_str()).collect();
        assert_eq!((offered, there.len()), (there, 1));

        let mut classes = Vec::new();
        for refused in lines["refusals"].as_array().unwrap() {
            let Line::Refused(refusal, ended) = read(refused) else {
                panic!("a refusal")
            };
            assert_eq!(refusal.word(), refused["class"]);
            // How the build ended is said, in the words both ends have, and why
            // the role does not take the home's word.
            let said = match refusal {
                BuildRefusal::Failed { .. } => Some(refused["sentence"].clone()),
                BuildRefusal::Unauthorized => Some(refused["reason"].clone()),
                _ => None,
            };
            assert_eq!(ended.map(Json::from), said);
            classes.push(refusal.word());
        }
        classes.dedup();
        assert_eq!(classes.len(), 9);
        // A build that went well and made nothing did not exit wrongly.
        let nothing = r#"{"class":"failed","reason":{"status":0},"type":"refusal","version":4}"#;
        let Ok(Line::Refused(_, Some(ended))) = line(nothing.as_bytes()) else {
            panic!("a refusal")
        };
        assert_eq!(ended, "the build failed");
    }

    #[test]
    fn a_line_that_is_none_of_the_wires_is_refused_by_its_error() {
        let cases = wire().cases("invalid_lines");
        assert_eq!(cases.len(), 60);
        for case in cases {
            let read = line(given(case).unwrap().as_bytes()).map(drop);
            assert_eq!(
                read.map_err(named),
                Err(case["error"].as_str().unwrap()),
                "{case}"
            );
        }
        // No line is longer than the longest, whatever it would be.
        let long = " ".repeat(MAX_LINE_BYTES);
        assert_eq!(line(long.as_bytes()).map(drop), Err(Unread::TooLarge));
    }

    #[test]
    fn a_stream_is_read_to_what_it_came_to_or_to_the_rule_it_breaks() {
        let streams = wire().section("lines")["streams"].as_array().unwrap();
        assert_eq!(streams.len(), 19);
        for case in streams {
            let name = case["name"].as_str().unwrap();
            let made;
            let lines: Vec<&str> = match case.get("lines") {
                Some(lines) => lines
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|it| it.as_str().unwrap())
                    .collect(),
                None => {
                    made = given(case).unwrap();
                    made.split('\n').collect()
                }
            };
            let kind = match name.starts_with("reagent") {
                true => EntryKind::Reagent,
                false => EntryKind::Tincture,
            };
            let mut answer = Answer::new(kind);
            let read = lines
                .iter()
                .find_map(|line| answer.line(line.as_bytes()).transpose());
            let read = read.unwrap_or_else(|| panic!("{name} ends"));
            if let Some(error) = case.get("error") {
                assert_eq!(read.map(drop).map_err(named), Err(error.as_str().unwrap()));
            } else if let Some(refused) = case.get("refusal") {
                let refusal = read.unwrap().map(drop).unwrap_err();
                assert_eq!(refusal.word(), refused["class"], "{name}");
            } else {
                let made = read
                    .unwrap()
                    .unwrap_or_else(|why| panic!("{name}: {why:?}"));
                let said = case["diagnostics"].as_array().unwrap().iter();
                let said: String = said
                    .map(|it| format!("{}\n", it.as_str().unwrap()))
                    .collect();
                assert_eq!(made.log, said, "{name}");
                let files = made.outputs.iter().map(|it| {
                    assert_eq!(it.digest, Digest::of(&it.bytes));
                    (it.path.clone(), Json::from(b64::encode(&it.bytes)))
                });
                assert_eq!(Json::from_iter(files), case["outputs"], "{name}");
            }
        }
    }

    /// Whatever it is that the role does not take the home's word for, whoever
    /// ordered the build is told that nothing builds now: it is no fault of the
    /// order's, and may be otherwise the next time. A header that came twice says
    /// nothing of whether the role knows the home.
    #[test]
    fn a_home_the_role_does_not_know_is_told_of_no_fault_of_its_own() {
        let refusals = wire().section("lines")["refusals"].as_array().unwrap();
        let unauthorized = |it: &&Json| it["class"] == "unauthorized";
        let mut reasons = Vec::new();
        for refused in refusals.iter().filter(unauthorized) {
            let mut answer = Answer::new(EntryKind::Reagent);
            let told = answer.line(refused["body"].as_str().unwrap().as_bytes());
            let told = told.unwrap().expect("the last line").map(drop);
            assert_eq!(told, Err(BuildRefusal::Unavailable), "{refused}");
            reasons.push((refused["reason"].as_str().unwrap(), answer.is_unknown));
        }
        assert_eq!(
            reasons,
            [
                ("bad_mac", true),
                ("replayed", false),
                ("unknown_home", true)
            ]
        );
        let other = r#"{"class":"unauthorized","reason":"no_home","type":"refusal","version":4}"#;
        assert_eq!(line(other.as_bytes()).map(drop), Err(Unread::InvalidField));
    }

    #[test]
    fn a_line_that_answers_another_question_is_no_answer() {
        let lines = wire().section("lines");
        let body = |of: &str| lines[of]["body"].as_str().unwrap().as_bytes();
        for (kind, unasked) in [
            (EntryKind::Reagent, "tincture_result"),
            (EntryKind::Tincture, "reagent_result"),
            (EntryKind::Reagent, "health"),
        ] {
            let read = Answer::new(kind).line(body(unasked)).map(drop);
            assert_eq!(read, Err(Unread::Unasked), "{unasked}");
        }
    }

    #[test]
    fn a_log_is_held_to_what_its_lines_span() {
        let message = "x".repeat(MAX_SAID_BYTES - 1);
        let line = object([
            ("message", message.as_str().into()),
            ("stage", "compiling".into()),
            ("type", "progress".into()),
            ("version", VERSION.into()),
        ]);
        let line = json::write(&line);
        let mut answer = Answer::new(EntryKind::Reagent);
        for _ in 0..MAX_LOG_BYTES / (line.len() + 1) {
            assert!(answer.line(line.as_bytes()).unwrap().is_none());
        }
        let over = answer.line(line.as_bytes()).map(drop);
        assert_eq!(over, Err(Unread::TooLarge));
    }

    #[test]
    fn a_path_is_safe_by_the_rule_both_ends_have() {
        for case in wire().cases("paths") {
            let path = case["path"].as_str().unwrap();
            assert_eq!(is_safe(path), case["refusal"].is_null(), "{case}");
        }
    }
}
