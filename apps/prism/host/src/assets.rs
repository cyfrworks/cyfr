// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The asset broker of one realm: how the application comes to a picture or
//! a model of a thread, by `(thread, blob)`.
//!
//! **Whole or nothing.** An asset is read in pieces of 128 KiB at the HTTP
//! door, at most four at once with a home over all its threads and assets,
//! the oldest asset's first. Its bytes are given out only once their length,
//! their hash and their container's signature are what was asked for.
//!
//! **Bytes are not a right.** They are kept by their hash and mean nothing
//! alone. They are given out against a *grant*: the home admitted a piece of
//! that blob for that thread, and a `canvas.changes` or `canvas.presence`
//! stream that it admitted for the thread has been open ever since. The home
//! ends those streams with the right, so their end is the notice, and a
//! grant ends at once with the last of them. With no such stream, every
//! handing over is asked again: one piece, for one request.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet, VecDeque};
use std::sync::Arc;

use prima::digest::Digest;
use prima::json::{Value, object};
use prima::{Class, ThreadRef, b64};

use crate::outside::{Millis, Steady};
use crate::refusals::Fault;
use crate::sync::frame::Answer;
use crate::wire::{Fields, Raw};

/// The operation that answers a piece. Nothing but this calls it.
pub const OPERATION: &str = "canvas.asset";

/// The streams that cover the thread they are of.
pub const COVERS: [&str; 2] = ["canvas.changes", "canvas.presence"];

pub const PIECE_BYTES: u64 = 131_072;

/// The most pieces one host has outstanding with one home.
pub const MAX_OUTSTANDING: usize = 4;

/// The most bytes of one asset.
pub const MAX_ASSET_BYTES: u64 = 20_000_000;

/// The most characters of a piece: 128 KiB in padded base64.
const MAX_PIECE_CHARS: usize = 174_764;

/// What a realm keeps, on a desk and in a hand.
pub const DESK_CACHE_BYTES: usize = 256 * 1024 * 1024;
pub const HAND_CACHE_BYTES: usize = 64 * 1024 * 1024;

const FIRST_RETRY_MS: Millis = 250;
const LAST_RETRY_MS: Millis = 8_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Media {
    Glb,
    Vrm,
    Png,
    Jpeg,
    Webp,
    Ktx2,
}

impl Media {
    pub const fn name(self) -> &'static str {
        match self {
            Self::Glb => "glb",
            Self::Vrm => "vrm",
            Self::Png => "png",
            Self::Jpeg => "jpeg",
            Self::Webp => "webp",
            Self::Ktx2 => "ktx2",
        }
    }

    fn parse(text: &str) -> Option<Self> {
        Some(match text {
            "glb" => Self::Glb,
            "vrm" => Self::Vrm,
            "png" => Self::Png,
            "jpeg" => Self::Jpeg,
            "webp" => Self::Webp,
            "ktx2" => Self::Ktx2,
            _ => return None,
        })
    }

    /// Whether `bytes` begin as this container does. No more of it is read
    /// here: every decoder is the application's.
    fn signs(self, bytes: &[u8]) -> bool {
        let word = |at: usize| {
            let word = bytes.get(at..at + 4)?;
            Some(u32::from_le_bytes(word.try_into().ok()?))
        };
        let length = u32::try_from(bytes.len()).ok();
        match self {
            // A VRM is a glTF container.
            Self::Glb | Self::Vrm => {
                bytes.starts_with(b"glTF") && word(4) == Some(2) && word(8) == length
            }
            Self::Png => bytes.starts_with(b"\x89PNG\r\n\x1a\n"),
            Self::Jpeg => bytes.starts_with(b"\xff\xd8\xff"),
            Self::Webp => bytes.starts_with(b"RIFF") && bytes.get(8..12) == Some(b"WEBP"),
            Self::Ktx2 => bytes.starts_with(b"\xabKTX 20\xbb\r\n\x1a\n"),
        }
    }
}

/// A whole asset, which is what its hash says.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Asset {
    pub media: Media,
    pub bytes: Arc<[u8]>,
}

/// What is to be done, in the order given.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Act {
    /// Posts `OPERATION` with these arguments. `Broker::piece` is told what
    /// it came to, by `piece`.
    Ask {
        piece: u64,
        args: Raw,
    },
    /// Gives that request up.
    Abort {
        piece: u64,
    },
    Give {
        to: u64,
        asset: Asset,
    },
    Refuse {
        to: u64,
        fault: Fault,
    },
}

/// One piece, as a home answers it.
struct Piece {
    media: Media,
    size: u64,
    bytes: Vec<u8>,
}

impl Piece {
    /// The piece of `answer` that begins at `from`, or none: of a length its
    /// place does not have, or naming another next.
    fn read(answer: &Value, from: u64) -> Option<Self> {
        let answer = Fields::of(answer, "answer").ok()?;
        let answer = answer.only("answer", &["piece"], &[]).ok()?;
        let fields = Fields::of(answer.get("piece")?, "piece").ok()?;
        let all = ["media", "size", "base64"];
        fields.only("piece", &all, &["next"]).ok()?;
        let media = Media::parse(fields.get("media")?.as_text()?)?;
        let size = fields.get("size")?.as_integer()?;
        let text = fields.get("base64")?.as_text()?;
        if !(1..=MAX_ASSET_BYTES).contains(&size) || from >= size || text.len() > MAX_PIECE_CHARS {
            return None;
        }
        let bytes = b64::decode(text)?;
        let left = size - from;
        let next = match fields.get("next") {
            Some(next) => Some(next.as_integer()?),
            None => None,
        };
        let expected = (left > PIECE_BYTES).then_some(from + PIECE_BYTES);
        let whole = u64::try_from(bytes.len()).ok()? == left.min(PIECE_BYTES);
        (whole && next == expected).then_some(Self { media, size, bytes })
    }
}

/// What a read is for.
enum Reading {
    /// The bytes themselves: what the first piece said of them, and the
    /// pieces there are.
    Whole {
        said: Option<(Media, u64)>,
        pieces: BTreeMap<u64, Vec<u8>>,
    },
    /// Whether the home still admits it, for bytes that are here.
    Check,
}

struct Read {
    number: u64,
    thread: ThreadRef,
    blob: Digest,
    /// Who asked, by their numbers.
    askers: VecDeque<u64>,
    reading: Reading,
    /// Where the pieces still to be asked for begin.
    wanted: VecDeque<u64>,
    /// When it goes on, after a piece the home had no room for.
    until: Steady,
    wait: Millis,
}

impl Read {
    fn new(number: u64, thread: ThreadRef, blob: Digest, asker: u64, reading: Reading) -> Self {
        Self {
            number,
            thread,
            blob,
            askers: VecDeque::from([asker]),
            reading,
            wanted: VecDeque::from([0]),
            until: 0,
            wait: FIRST_RETRY_MS,
        }
    }

    const fn whole() -> Reading {
        Reading::Whole {
            said: None,
            pieces: BTreeMap::new(),
        }
    }
}

struct Kept {
    asset: Asset,
    used: u64,
}

pub struct Broker {
    /// The most bytes it keeps.
    room: usize,
    /// Whether the connection is one the home agreed over.
    live: bool,
    /// The oldest first.
    reads: Vec<Read>,
    /// Each piece that was asked for: of which read, and from where.
    outstanding: BTreeMap<u64, (u64, u64)>,
    /// The covering streams that are open, by who reads each.
    covers: BTreeMap<u64, ThreadRef>,
    grants: HashSet<(ThreadRef, Digest)>,
    kept: HashMap<Digest, Kept>,
    last: u64,
}

impl Broker {
    /// One whose numbers go on from `last`, the last that a broker before it
    /// gave: what is still on its way for that one is nothing of this one's.
    pub fn new(room: usize, last: u64) -> Self {
        Self {
            room,
            live: false,
            reads: Vec::new(),
            outstanding: BTreeMap::new(),
            covers: BTreeMap::new(),
            grants: HashSet::new(),
            kept: HashMap::new(),
            last,
        }
    }

    fn number(&mut self) -> u64 {
        self.last += 1;
        self.last
    }

    fn is_covered(&self, thread: &ThreadRef) -> bool {
        self.live && self.covers.values().any(|it| it == thread)
    }

    /// The home agreed, on this connection: reads begin.
    pub fn connected(&mut self, now: Steady) -> Vec<Act> {
        self.live = true;
        self.pump(now)
    }

    /// The connection is lost, or no longer agrees: every grant ends, and
    /// every read with them.
    pub fn disconnected(&mut self) -> Vec<Act> {
        self.live = false;
        self.covers.clear();
        self.grants.clear();
        self.stop(|_| true)
    }

    /// The home admitted the stream `reader`, which covers `thread`. That it
    /// brought something is what says so.
    pub fn covered(&mut self, reader: u64, thread: ThreadRef) {
        if self.live {
            self.covers.insert(reader, thread);
        }
    }

    /// The stream `reader` ended, for whatever reason.
    pub fn uncovered(&mut self, reader: u64) -> Vec<Act> {
        match self.covers.remove(&reader) {
            Some(thread) if !self.is_covered(&thread) => self.ended(thread),
            Some(_) | None => Vec::new(),
        }
    }

    /// The home refused the thread, or it left the person's threads: nothing
    /// of it is given out until it is admitted again.
    pub fn ended(&mut self, thread: ThreadRef) -> Vec<Act> {
        self.covers.retain(|_, it| *it != thread);
        self.grants.retain(|(it, _)| *it != thread);
        self.stop(|read| read.thread == thread)
    }

    /// The person's shared threads are `seated` and no other: whatever this
    /// has of another ends.
    pub fn seated(&mut self, seated: &BTreeSet<ThreadRef>) -> Vec<Act> {
        let granted = self.grants.iter().map(|(thread, _)| *thread);
        let read = self.reads.iter().map(|read| read.thread);
        let left: BTreeSet<ThreadRef> = granted
            .chain(self.covers.values().copied())
            .chain(read)
            .filter(|it| matches!(it, ThreadRef::Shared(_)) && !seated.contains(it))
            .collect();
        left.into_iter().flat_map(|it| self.ended(it)).collect()
    }

    /// Ends the reads `of` says, with what they had.
    fn stop(&mut self, of: impl Fn(&Read) -> bool) -> Vec<Act> {
        let (over, kept): (Vec<Read>, _) = std::mem::take(&mut self.reads)
            .into_iter()
            .partition(|read| of(read));
        self.reads = kept;
        let mut acts = Vec::new();
        for read in over {
            acts.extend(self.abort(read.number));
            let fault = Fault::NotGranted;
            acts.extend(read.askers.into_iter().map(|to| Act::Refuse { to, fault }));
        }
        acts
    }

    fn abort(&mut self, read: u64) -> Vec<Act> {
        let mut acts = Vec::new();
        self.outstanding.retain(|piece, (of, _)| {
            let is_its = *of == read;
            if is_its {
                acts.push(Act::Abort { piece: *piece });
            }
            !is_its
        });
        acts
    }

    /// The application asks for `blob` of `thread`, under its number `asker`.
    pub fn ask(&mut self, asker: u64, thread: ThreadRef, blob: Digest, now: Steady) -> Vec<Act> {
        let covered = self.is_covered(&thread);
        if covered
            && self.grants.contains(&(thread, blob))
            && let Some(asset) = self.keep(&blob)
        {
            return vec![Act::Give { to: asker, asset }];
        }
        let is_the_same = |read: &&mut Read| read.thread == thread && read.blob == blob;
        let joins = |read: &&mut Read| covered || matches!(read.reading, Reading::Whole { .. });
        if let Some(read) = self.reads.iter_mut().filter(is_the_same).find(joins) {
            read.askers.push_back(asker);
            return Vec::new();
        }
        let reading = if self.kept.contains_key(&blob) {
            Reading::Check
        } else {
            Read::whole()
        };
        let number = self.number();
        let read = Read::new(number, thread, blob, asker, reading);
        self.reads.push(read);
        self.pump(now)
    }

    /// The bytes kept of `blob`, as used last.
    fn keep(&mut self, blob: &Digest) -> Option<Asset> {
        let used = self.number();
        let kept = self.kept.get_mut(blob)?;
        kept.used = used;
        Some(kept.asset.clone())
    }

    /// Whoever asked under `asker` asks no more.
    pub fn cancel(&mut self, asker: u64, now: Steady) -> Vec<Act> {
        let asks = |read: &Read| read.askers.contains(&asker);
        let Some(at) = self.reads.iter().position(asks) else {
            return Vec::new();
        };
        self.reads[at].askers.retain(|it| *it != asker);
        if !self.reads[at].askers.is_empty() {
            return Vec::new();
        }
        let read = self.reads.remove(at);
        let mut acts = self.abort(read.number);
        acts.extend(self.pump(now));
        acts
    }

    /// Asks for pieces while there is room, the oldest read's first. Until
    /// the first piece says how long an asset is, no other is asked for.
    fn pump(&mut self, now: Steady) -> Vec<Act> {
        let mut acts = Vec::new();
        if !self.live {
            return acts;
        }
        for read in &mut self.reads {
            while self.outstanding.len() < MAX_OUTSTANDING && read.until <= now {
                let Some(from) = read.wanted.pop_front() else {
                    break;
                };
                self.last += 1;
                self.outstanding.insert(self.last, (read.number, from));
                acts.push(Act::Ask {
                    piece: self.last,
                    args: asked(&read.thread, &read.blob, from),
                });
            }
        }
        acts
    }

    /// When after `now` a read goes on that waits, if nothing happens before.
    pub fn due(&self, now: Steady) -> Option<Steady> {
        let waits = self.reads.iter().filter(|read| !read.wanted.is_empty());
        waits.map(|read| read.until).filter(|at| *at > now).min()
    }

    pub fn tick(&mut self, now: Steady) -> Vec<Act> {
        self.pump(now)
    }

    /// What asking for `piece` came to, or none when no answer came. The
    /// answer to one that was given up is nobody's.
    pub fn piece(&mut self, piece: u64, came: Option<Answer>, now: Steady) -> Vec<Act> {
        let Some((number, from)) = self.outstanding.remove(&piece) else {
            return Vec::new();
        };
        let Some(at) = self.reads.iter().position(|read| read.number == number) else {
            return self.pump(now);
        };
        let answer = match came {
            Some(Ok(answer)) => answer,
            Some(Err(why)) => match why.class() {
                Class::Forbidden | Class::NotFound => {
                    let thread = self.reads[at].thread;
                    let mut acts = self.ended(thread);
                    acts.extend(self.pump(now));
                    return acts;
                }
                Class::RateLimited | Class::Unavailable | Class::Timeout => {
                    return self.later(at, from, now);
                }
                Class::Unauthenticated
                | Class::ConfirmationRequired
                | Class::SetupRequired
                | Class::InvalidArgument
                | Class::Conflict
                | Class::Stale
                | Class::NotOwner
                | Class::Corrupt
                | Class::Cancelled
                | Class::Uncertain
                | Class::Internal => return self.fail(at, now),
            },
            None => return self.later(at, from, now),
        };
        let Some(piece) = Piece::read(&answer.value(), from) else {
            return self.fail(at, now);
        };
        match self.take(at, from, piece) {
            Taken::Fails => self.fail(at, now),
            Taken::Waits => self.pump(now),
            Taken::Whole => {
                let mut acts = self.give(at);
                acts.extend(self.pump(now));
                acts
            }
        }
    }

    /// The piece is asked for again, after a wait.
    fn later(&mut self, at: usize, from: u64, now: Steady) -> Vec<Act> {
        let read = &mut self.reads[at];
        read.wanted.push_front(from);
        read.until = now + read.wait;
        read.wait = (read.wait * 2).min(LAST_RETRY_MS);
        self.pump(now)
    }

    /// It is not what was asked for: nothing of it is handed over.
    fn fail(&mut self, at: usize, now: Steady) -> Vec<Act> {
        let read = self.reads.remove(at);
        let mut acts = self.abort(read.number);
        let fault = Fault::AssetCorrupt;
        acts.extend(read.askers.into_iter().map(|to| Act::Refuse { to, fault }));
        acts.extend(self.pump(now));
        acts
    }

    fn take(&mut self, at: usize, from: u64, piece: Piece) -> Taken {
        let read = &mut self.reads[at];
        if matches!(read.reading, Reading::Check) {
            if let Some(kept) = self.kept.get(&read.blob) {
                let asset = &kept.asset;
                let size = asset.bytes.len() as u64;
                let same = (piece.media, piece.size) == (asset.media, size);
                return if same && asset.bytes.starts_with(&piece.bytes) {
                    Taken::Whole
                } else {
                    Taken::Fails
                };
            }
            // They were let go meanwhile: this is the first piece of them.
            read.reading = Read::whole();
        }
        let Reading::Whole { said, pieces } = &mut read.reading else {
            return Taken::Fails;
        };
        match said {
            None => {
                *said = Some((piece.media, piece.size));
                let rest = (1..piece.size.div_ceil(PIECE_BYTES)).map(|nth| nth * PIECE_BYTES);
                read.wanted.extend(rest);
            }
            Some(said) if *said != (piece.media, piece.size) => return Taken::Fails,
            Some(_) => {}
        }
        pieces.insert(from, piece.bytes);
        if (pieces.len() as u64) < piece.size.div_ceil(PIECE_BYTES) {
            return Taken::Waits;
        }
        let bytes: Vec<u8> = std::mem::take(pieces).into_values().flatten().collect();
        let is_it = bytes.len() as u64 == piece.size
            && Digest::of(&bytes) == read.blob
            && piece.media.signs(&bytes);
        if !is_it {
            return Taken::Fails;
        }
        let blob = read.blob;
        let asset = Asset {
            media: piece.media,
            bytes: bytes.into(),
        };
        let used = self.number();
        self.kept.insert(blob, Kept { asset, used });
        Taken::Whole
    }

    /// Hands over what the home just admitted. Under a covering stream the
    /// admission stands, for everyone who asked and who will. Without one it
    /// was for one request, and each of the others has its own asked.
    fn give(&mut self, at: usize) -> Vec<Act> {
        let mut read = self.reads.remove(at);
        let Some(asset) = self.keep(&read.blob) else {
            return Vec::new();
        };
        let mut acts = Vec::new();
        let give = |to: u64| Act::Give {
            to,
            asset: asset.clone(),
        };
        if self.is_covered(&read.thread) {
            self.grants.insert((read.thread, read.blob));
            acts.extend(read.askers.into_iter().map(give));
        } else {
            acts.extend(read.askers.pop_front().map(give));
            for (nth, asker) in read.askers.into_iter().enumerate() {
                let number = self.number();
                let check = Read::new(number, read.thread, read.blob, asker, Reading::Check);
                self.reads.insert(at + nth, check);
            }
        }
        self.evict(&read.blob);
        acts
    }

    /// Lets bytes go until there is room: those no grant names first, and of
    /// each the ones that were used longest ago. What was just used stays.
    fn evict(&mut self, but: &Digest) {
        loop {
            let held: usize = self.kept.values().map(|it| it.asset.bytes.len()).sum();
            if held <= self.room {
                return;
            }
            let is_granted = |blob: &Digest| self.grants.iter().any(|(_, it)| it == blob);
            let next = self
                .kept
                .iter()
                .filter(|(blob, _)| *blob != but)
                .min_by_key(|(blob, it)| (is_granted(blob), it.used))
                .map(|(blob, _)| *blob);
            let Some(blob) = next else {
                return;
            };
            self.kept.remove(&blob);
        }
    }

    /// The last number it gave.
    pub fn last(&self) -> u64 {
        self.last
    }

    /// The realm ends, and everything it had here with it.
    pub fn close(mut self) -> Vec<Act> {
        let pieces = std::mem::take(&mut self.outstanding);
        pieces
            .into_keys()
            .map(|piece| Act::Abort { piece })
            .collect()
    }
}

enum Taken {
    /// More pieces are to come.
    Waits,
    Whole,
    Fails,
}

/// The arguments of one piece. The first names no place.
fn asked(thread: &ThreadRef, blob: &Digest, from: u64) -> Raw {
    let (thread, blob) = (thread.to_string(), blob.to_string());
    let mut args = object([
        ("thread", thread.as_str().into()),
        ("blob", blob.as_str().into()),
    ]);
    if let (Value::Object(members), true) = (&mut args, from > 0) {
        members.insert("from".to_owned(), from.into());
    }
    Raw::of(&args)
}

#[cfg(test)]
mod tests;
