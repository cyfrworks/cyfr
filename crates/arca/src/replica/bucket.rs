// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The home's part of its group's object storage, as whoever started the home
//! relays it (`contracts/vectors/replica_wire.json`). The home has no key to
//! the storage and cannot name what is another home's: every key here is of
//! this home, and the relay says of which storage.
//!
//! One connection has one question and its answer. What is not answered in
//! time is `Unknown`: it may be done, or be done later.

use std::io::{self, ErrorKind, Read, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use prima::digest::Digest;
use prima::jcs;
use prima::json::{self, Members, Value, object};

use crate::objects::Object;

/// The claim's own key.
pub(crate) const CLAIM: &str = "claim";
/// What the keys of the log, of the copies' pieces and of the blobs begin
/// with.
pub(crate) const LOG: &str = "log/";
pub(crate) const BASE: &str = "base/";
pub(crate) const BLOBS: &str = "blobs/";

/// The most bytes that say what is asked or answered, before the body.
const MAX_HEAD: usize = 4_096;
/// The most a list of keys spans.
const MAX_LIST: u64 = 1024 * 1024;

/// How long the relay takes at the most: for what is small, and for a body,
/// which has a second more for each mebibyte.
const SMALL_WITHIN: Duration = Duration::from_secs(5);
const BODY_WITHIN: Duration = Duration::from_secs(60);
/// How long the relay takes for what is at `key`, of so many bytes.
fn within(key: &str, bytes: u64) -> Duration {
    if key == CLAIM {
        SMALL_WITHIN
    } else {
        BODY_WITHIN + Duration::from_secs(bytes >> 20)
    }
}

/// How much longer whoever asks waits for it to say so.
const ANSWERS_AFTER: Duration = Duration::from_secs(1);
/// How often whoever waits looks whether the home has ended.
const LOOK: Duration = Duration::from_millis(100);

/// What has to be so of a key for something to be put there.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum If<'v> {
    Any,
    /// Nothing is there.
    Absent,
    /// What is there is this version of it.
    Is(&'v str),
}

/// What became of something that was put.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Put {
    /// It is there, and this is its version.
    Done(String),
    /// Something else was there, or nothing.
    Unmet,
    /// Nobody knows. It may come to be there still.
    Unknown,
}

/// What asking for a key comes to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Got {
    Is { bytes: Vec<u8>, version: String },
    Missing,
    Unknown,
}

/// A key of a list, and how long ago it was put there.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Listed {
    pub(crate) key: String,
    pub(crate) age_s: u64,
}

pub(crate) fn segment_key(generation: u64, seq: u64) -> String {
    format!("{LOG}{generation:016x}/{seq:016x}")
}

/// The key of a copy's list of pieces.
pub(crate) fn list_key(digest: &Digest) -> String {
    format!("{BASE}{}", digest.hex())
}

/// The key of a piece, of the bytes that hash to `digest`.
///
/// A deletion that nobody heard of may be done at any time after. So nothing is
/// ever put again where something may have been deleted: what is put there once
/// more, as the same bytes are, has a `mark` of its own.
pub(crate) fn piece_key(digest: &Digest, mark: &str) -> String {
    format!("{BASE}{}/{mark}", digest.hex())
}

/// What the keys of a blob begin with, each of which ends in a mark. Of several
/// the greatest is the last that was put there.
pub(crate) fn blob_place((scope, digest): &Object) -> String {
    format!("{BLOBS}{scope}/{}/", digest.hex())
}

/// What the opening of `generation` marks the `count`th thing with that it
/// puts there. A later opening's marks are greater, and so are its later ones.
pub(crate) fn mark(generation: u64, count: u64) -> String {
    format!("{generation:016x}-{count:016x}")
}

/// `key` in two: its place, and its mark where it has one.
pub(crate) fn marked(key: &str) -> (&str, &str) {
    key.split_at(key.rfind('/').map_or(0, |slash| slash + 1))
}

/// The relay's socket.
#[derive(Clone)]
pub(crate) struct Bucket {
    socket: PathBuf,
    /// Whether the home has ended, and waits for no answer any more.
    ended: Arc<AtomicBool>,
}

impl Bucket {
    pub(crate) fn new(socket: PathBuf, ended: Arc<AtomicBool>) -> Self {
        Self { socket, ended }
    }

    /// What is at `key`, of `most` bytes at the most.
    pub(crate) fn get(&self, key: &str, most: u64) -> Got {
        let head = object([("op", "get".into()), ("key", key.into())]);
        match self.ask(&head, &[], within(key, most), most) {
            Some(Answer::Done(Some(version), bytes)) => Got::Is { bytes, version },
            Some(Answer::Missing) => Got::Missing,
            _ => Got::Unknown,
        }
    }

    pub(crate) fn put(&self, key: &str, bytes: &[u8], when: If<'_>) -> Put {
        let mut head = Members::from([
            ("op".to_owned(), "put".into()),
            ("key".to_owned(), key.into()),
            // The storage holds what it is sent to this.
            ("sha256".to_owned(), Value::Text(Digest::of(bytes).hex())),
        ]);
        let when = match when {
            If::Any => None,
            If::Absent => Some("absent".into()),
            If::Is(version) => Some(object([("is", version.into())])),
        };
        if let Some(when) = when {
            head.insert("if".to_owned(), when);
        }
        let within = within(key, bytes.len() as u64);
        match self.ask(&Value::Object(head), bytes, within, 0) {
            Some(Answer::Done(Some(version), _)) => Put::Done(version),
            // What it was to be put in the place of is not there.
            Some(Answer::Unmet | Answer::Missing) => Put::Unmet,
            _ => Put::Unknown,
        }
    }

    /// Whether nothing is at `key` any more. Where that is not known it may
    /// come to be so at any time.
    pub(crate) fn delete(&self, key: &str) -> bool {
        let head = object([("op", "delete".into()), ("key", key.into())]);
        let answer = self.ask(&head, &[], SMALL_WITHIN, 0);
        matches!(answer, Some(Answer::Done(..) | Answer::Missing))
    }

    /// Some of the keys that begin with `under`, in their order: those after
    /// `after`, and whether there are more. None where that is not known.
    pub(crate) fn list(&self, under: &str, after: Option<&str>) -> Option<(Vec<Listed>, bool)> {
        let mut head = Members::from([
            ("op".to_owned(), "list".into()),
            ("under".to_owned(), under.into()),
        ]);
        if let Some(after) = after {
            head.insert("after".to_owned(), after.into());
        }
        let answer = self.ask(&Value::Object(head), &[], SMALL_WITHIN, MAX_LIST)?;
        let Answer::Done(_, page) = answer else {
            return None;
        };
        let (keys, more) = page_of(&page, under)?;
        // One that went on without going forward would never end.
        let goes_forward = match keys.first() {
            Some(first) => after.is_none_or(|after| *first.key > *after),
            None => !more,
        };
        goes_forward.then_some((keys, more))
    }

    /// The answer, or none where there was none in time or what came is none.
    /// The relay answers once it has read all of the body, and not before.
    fn ask(&self, head: &Value, body: &[u8], within: Duration, most: u64) -> Option<Answer> {
        let stream = UnixStream::connect(&self.socket).ok()?;
        stream.set_read_timeout(Some(LOOK)).ok()?;
        stream.set_write_timeout(Some(LOOK)).ok()?;
        let mut relay = Timed {
            stream,
            until: Instant::now() + within + ANSWERS_AFTER,
            ended: &self.ended,
        };
        let head = jcs::canonical(head).ok()?;
        let mut asks = Vec::with_capacity(PREFIX + head.len());
        asks.extend(u32::try_from(head.len()).ok()?.to_be_bytes());
        asks.extend((body.len() as u64).to_be_bytes());
        asks.extend(head.as_bytes());
        relay.write_all(&asks).ok()?;
        relay.write_all(body).ok()?;
        answer(&mut relay, most)
    }
}

/// How long what comes before a head is: the head's length and the body's.
const PREFIX: usize = 12;

enum Answer {
    Done(Option<String>, Vec<u8>),
    Unmet,
    Missing,
}

fn answer(from: &mut impl Read, most: u64) -> Option<Answer> {
    let mut lengths = [0; PREFIX];
    from.read_exact(&mut lengths).ok()?;
    let (head, body) = lengths.split_at(4);
    let head = u32::from_be_bytes(head.try_into().ok()?) as usize;
    let body = u64::from_be_bytes(body.try_into().ok()?);
    if head > MAX_HEAD || body > most {
        return None;
    }
    let mut said = vec![0; head];
    from.read_exact(&mut said).ok()?;
    let mut bytes = vec![0; usize::try_from(body).ok()?];
    from.read_exact(&mut bytes).ok()?;
    let Ok(Value::Object(mut said)) = json::read(&said) else {
        return None;
    };
    let is = said.remove("is")?;
    let version = said.remove("version");
    if !said.is_empty() {
        return None;
    }
    match (is.as_text()?, version) {
        ("done", None) => Some(Answer::Done(None, bytes)),
        ("done", Some(Value::Text(version))) => Some(Answer::Done(Some(version), bytes)),
        ("unmet", None) => Some(Answer::Unmet),
        ("missing", None) => Some(Answer::Missing),
        // `unknown`, and `refused`, which asking again does not change.
        _ => None,
    }
}

/// The keys of one page, each of which begins with `under`, in their order,
/// and whether there are more.
fn page_of(page: &[u8], under: &str) -> Option<(Vec<Listed>, bool)> {
    let Ok(Value::Object(mut page)) = json::read(page) else {
        return None;
    };
    let (keys, more) = (page.remove("keys")?, page.remove("more")?.as_bool()?);
    let key = |listed: &Value| {
        let key = listed.get("key")?.as_text()?;
        let age_s = listed.get("age_s")?.as_integer()?;
        let listed = Listed {
            key: key.to_owned(),
            age_s,
        };
        key.starts_with(under).then_some(listed)
    };
    let keys: Option<Vec<_>> = keys.as_list()?.iter().map(key).collect();
    let keys = keys?;
    let in_order = keys.windows(2).all(|two| two[0].key < two[1].key);
    (page.is_empty() && in_order).then_some((keys, more))
}

/// The relay, for as long as it is waited for.
struct Timed<'e> {
    stream: UnixStream,
    until: Instant,
    ended: &'e AtomicBool,
}

impl Timed<'_> {
    /// Does `one` again and again until it is not only slow.
    fn again<T>(&self, mut one: impl FnMut(&UnixStream) -> io::Result<T>) -> io::Result<T> {
        loop {
            match one(&self.stream) {
                Err(why)
                    if matches!(why.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut)
                        && Instant::now() < self.until
                        && !self.ended.load(Ordering::Relaxed) => {}
                done => return done,
            }
        }
    }
}

impl Read for Timed<'_> {
    fn read(&mut self, into: &mut [u8]) -> io::Result<usize> {
        self.again(|mut stream| stream.read(into))
    }
}

impl Write for Timed<'_> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.again(|mut stream| stream.write(bytes))
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// `replica_wire.json`, `bounds`: whoever relays is held to the same.
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_bounds_are_those_of_whoever_relays() {
        let wire = include_str!("../../../../contracts/vectors/replica_wire.json");
        let wire: serde_json::Value = serde_json::from_str(wire).unwrap();
        let bounds = &wire["bounds"];
        let ms = |within: Duration| u64::try_from(within.as_millis()).unwrap();
        let each =
            BODY_WITHIN + Duration::from_millis(bounds["body_ms_each_mib"].as_u64().unwrap());
        assert_eq!(bounds["head_bytes"], MAX_HEAD);
        assert_eq!(bounds["list_bytes"], MAX_LIST);
        assert_eq!(bounds["small_ms"], ms(within(CLAIM, 1 << 20)));
        assert_eq!(bounds["body_ms"], ms(within(LOG, (1 << 20) - 1)));
        assert_eq!(within(LOG, 1 << 20), each);
    }
}
