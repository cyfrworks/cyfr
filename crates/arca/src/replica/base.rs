// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Makes a new copy of the home's file beside its log, so that the log does
//! not grow for ever, and deletes what is of neither.
//!
//! The file is read while the home is at work, and may be folded into in the
//! middle of it. That does no harm: the copy counts from where the log was
//! before the first of it was read (`Signals::folded`), and each page that was
//! folded in since is in the log after that place. So nothing waits for a
//! copy, however long it takes: the journal is sent and folded and the claim
//! is written beside it, and until the record names the new copy the one
//! before is whole.
//!
//! A piece of a copy is called by what it hashes to. A piece that did not
//! change is there already, and one that was begun and not ended goes on where
//! it was.

use std::collections::HashSet;
use std::os::unix::fs::FileExt as _;
use std::sync::Arc;
use std::time::{Duration, Instant};

use prima::digest::Digest;
use prima::jcs;
use prima::json::{self, Value, object};

use crate::engine::Engine;
use crate::objects::Object;
use crate::replica::bucket::{BASE, BLOBS, If, LOG, Listed, Put, base_key, blob_key, segment_key};
use crate::replica::claim::{Base, Record};
use crate::replica::{Home, SETTLES_WITHIN, Shared, lock};
use crate::store::Lane;

/// How long a piece of a copy is.
pub(crate) const PIECE: u64 = 4 * 1024 * 1024;
/// The most bytes a list of pieces has.
pub(crate) const MAX_PIECES: u64 = 16 * 1024 * 1024;

/// How old a copy is at the most, so that what was erased from the home goes
/// from the storage as well: with the log before the next copy.
const LONGEST_MS: u64 = 7 * 24 * 60 * 60 * 1_000;
/// How long after it was put there something that nothing refers to is left: it
/// may be of a copy that is being made, or be read by whoever stands by.
const LEFT_S: u64 = 24 * 60 * 60;
/// How long after a sweep the next is.
const SWEEPS_EACH: Duration = Duration::from_secs(LEFT_S);
/// How long the log is before a copy is due: as long as the file, or this.
const SHORTEST_LOG: u64 = 16 * 1024 * 1024;
/// And how many segments it has, by how many openings: each is to be fetched by
/// whoever has the home next, and each opening is in the record.
const MOST_SEGMENTS: u64 = 10_000;
const MOST_RUNS: usize = 64;
/// How long something waits to be sent before a copy holds back for it. They
/// share one line.
const HOLDS_BACK_MS: u64 = 3_000;

/// Whether a copy is due, of a file of `size` bytes at `now`.
fn is_due(record: &Record, size: u64, now: u64) -> bool {
    let (Some(at), Some(base)) = (record.at, record.base) else {
        // The first is due once anything is there to go on it.
        return record.at.is_some();
    };
    // A clock that was set back says nothing of how old it is.
    now.abs_diff(base.made_at) >= LONGEST_MS
        || at.bytes.saturating_sub(base.bytes) >= size.max(SHORTEST_LOG)
        || at.seq.saturating_sub(base.seq) >= MOST_SEGMENTS
        || record.runs.len() >= MOST_RUNS
}

/// The pieces of a copy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Pieces {
    /// How long the file is, each piece of which but the last is `PIECE` long.
    pub(crate) size: u64,
    pub(crate) each: Vec<Digest>,
}

impl Pieces {
    pub(crate) fn write(&self) -> Option<String> {
        let each = self.each.iter().map(|piece| Value::Text(piece.to_string()));
        let pieces = object([
            ("size", self.size.into()),
            ("pieces", Value::List(each.collect())),
        ]);
        jcs::canonical(&pieces).ok()
    }

    pub(crate) fn read(bytes: &[u8]) -> Option<Self> {
        let Ok(Value::Object(mut said)) = json::read(bytes) else {
            return None;
        };
        let size = said.remove("size")?.as_integer()?;
        let each = said.remove("pieces")?;
        let digest = |piece: &Value| Digest::parse(piece.as_text()?).ok();
        let each: Vec<_> = each.as_list()?.iter().map(digest).collect::<Option<_>>()?;
        let is_whole = said.is_empty() && each.len() as u64 == size.div_ceil(PIECE);
        is_whole.then_some(Self { size, each })
    }
}

/// It failed, and is begun again later.
struct Undone;

pub(crate) struct Copier {
    shared: Arc<Shared>,
}

impl Copier {
    pub(crate) fn new(shared: Arc<Shared>) -> Self {
        Self { shared }
    }

    pub(crate) fn run(&self) {
        let shared = &self.shared;
        let Some(home) = shared.home() else {
            return;
        };
        let mut swept: Option<Instant> = None;
        let mut wait = shared.pace.again;
        loop {
            // Once something was acknowledged there is something to copy.
            shared.waits(wait, |_| false);
            if shared.has_ended() || shared.holds().is_err() {
                return;
            }
            wait = shared.pace.look;
            let size = home.file.metadata().map_or(0, |file| file.len());
            let record = shared.record();
            if is_due(&record, size, shared.machine.wall().0) {
                if self.copies(&home).is_err() {
                    continue;
                }
                swept = None;
            } else if record.base.is_none() {
                wait = shared.pace.again;
                continue;
            }
            if swept.is_none_or(|swept| swept.elapsed() >= SWEEPS_EACH)
                && self.sweeps(&home).is_ok()
            {
                swept = Some(Instant::now());
            }
        }
    }

    /// Fails once the home is not this opening's, or it ends.
    fn goes_on(&self) -> Result<(), Undone> {
        let ends = self.shared.has_ended() || self.shared.holds().is_err();
        if ends { Err(Undone) } else { Ok(()) }
    }

    /// Lets what was committed go first, where that has waited for long.
    fn holds_back(&self) -> Result<(), Undone> {
        let shared = &self.shared;
        while shared.standing.waits(shared.machine.boot_ms()) >= HOLDS_BACK_MS {
            self.goes_on()?;
            shared.waits(shared.pace.again, |_| false);
        }
        self.goes_on()
    }

    /// Tries `once` again and again until it comes to something. A copy is many
    /// steps, and is not begun again for one of them that failed.
    fn settles<T>(&self, mut once: impl FnMut() -> Option<T>) -> Result<T, Undone> {
        let until = Instant::now() + SETTLES_WITHIN;
        loop {
            self.holds_back()?;
            if let Some(came) = once() {
                return Ok(came);
            }
            if Instant::now() >= until {
                return Err(Undone);
            }
            self.shared.waits(self.shared.pace.again, |_| false);
        }
    }

    fn puts(&self, key: &str, bytes: &[u8]) -> Result<(), Undone> {
        self.settles(|| match self.shared.bucket.put(key, bytes, If::Any) {
            Put::Done(_) => Some(()),
            Put::Unmet | Put::Unknown => None,
        })
    }

    fn lists(&self, under: &str) -> Result<Vec<Listed>, Undone> {
        let mut all: Vec<Listed> = Vec::new();
        loop {
            let after = all.last().map(|last| &*last.key);
            let (page, more) = self.settles(|| self.shared.bucket.list(under, after))?;
            all.extend(page);
            if !more {
                return Ok(all);
            }
        }
    }

    /// Makes a copy, and has the record name it.
    fn copies(&self, home: &Home) -> Result<(), Undone> {
        let shared = &self.shared;
        // From a place that is known, and as late as can be.
        shared.signals(|signals| {
            (signals.folded, signals.folds, signals.presses) = (None, true, true);
            signals.sends = true;
        });
        while !shared.waits(shared.pace.look, |signals| signals.folded.is_some()) {
            self.goes_on()?;
        }
        let from = shared.signals(|signals| signals.folded).ok_or(Undone)?;
        let made_at = shared.machine.wall().0;
        let there: HashSet<String> = self.lists(BASE)?.into_iter().map(|it| it.key).collect();
        let size = home.file.metadata().map_err(|_| Undone)?.len();
        let mut each = Vec::new();
        for start in (0..size).step_by(PIECE as usize) {
            let length = usize::try_from(PIECE.min(size - start)).map_err(|_| Undone)?;
            let mut piece = vec![0; length];
            home.file
                .read_exact_at(&mut piece, start)
                .map_err(|_| Undone)?;
            let digest = Digest::of(&piece);
            if !there.contains(&base_key(&digest)) {
                self.puts(&base_key(&digest), &piece)?;
            }
            each.push(digest);
        }
        self.has_every_blob(home)?;
        let list = Pieces { size, each }.write().ok_or(Undone)?;
        let pieces = Digest::of(list.as_bytes());
        self.puts(&base_key(&pieces), list.as_bytes())?;
        let base = Base {
            seq: from.seq,
            chain: from.chain,
            bytes: from.bytes,
            pieces,
            made_at,
        };
        shared.signals(|signals| signals.base = Some(base));
        while shared.record().base != Some(base) {
            self.goes_on()?;
            shared.waits(shared.pace.again, |_| false);
        }
        Ok(())
    }

    /// Every blob there is a row of, whoever holds it.
    fn rows(&self, home: &Home) -> Result<HashSet<Object>, Undone> {
        let mut all = HashSet::new();
        let mut after = None;
        loop {
            self.goes_on()?;
            let page = move |engine: &Engine| engine.objects(after);
            let page = home.workers.ask_now(Lane::Normal, true, page);
            let page = page.map_err(|_| Undone)?;
            let Some(last) = page.last() else {
                return Ok(all);
            };
            after = Some(*last);
            all.extend(page);
        }
    }

    /// Has the storage have every blob of the home: those that were there
    /// before it was kept in it, and any that went missing since.
    fn has_every_blob(&self, home: &Home) -> Result<(), Undone> {
        let there: HashSet<String> = self.lists(BLOBS)?.into_iter().map(|it| it.key).collect();
        for object in self.rows(home)? {
            if there.contains(&blob_key(&object)) {
                continue;
            }
            // One that is not here either was let go of meanwhile, or is only
            // being written. One the disk changed is not sent for another.
            if let Ok(bytes) = home.depot.objects.get(&object)
                && Digest::of(&bytes) == object.1
            {
                self.puts(&blob_key(&object), &bytes)?;
            }
        }
        Ok(())
    }

    /// Deletes what was there for long enough and nothing refers to.
    fn sweeps(&self, home: &Home) -> Result<(), Undone> {
        *lock(&self.shared.staged) = Some(HashSet::new());
        let swept = self.sweeps_while_noted(home);
        *lock(&self.shared.staged) = None;
        swept
    }

    fn sweeps_while_noted(&self, home: &Home) -> Result<(), Undone> {
        let shared = &self.shared;
        let is_old = |listed: &Listed| listed.age_s >= LEFT_S;
        let mut old = Vec::new();
        for under in [LOG, BASE, BLOBS] {
            old.extend(self.lists(under)?.into_iter().filter(is_old));
        }
        if old.is_empty() {
            return Ok(());
        }
        let blobs: HashSet<String> = self.rows(home)?.iter().map(blob_key).collect();
        // Nobody who has the home next finds a row of what goes: that none is
        // there any more is acknowledged first.
        let made = shared.standing.made();
        shared.signals(|signals| signals.sends = true);
        while !shared.standing.has(made) {
            self.goes_on()?;
            shared.waits(shared.pace.again, |_| false);
        }
        let record = shared.record();
        let mut kept = self.pieces_of(&record)?;
        kept.extend(blobs);
        for Listed { key, .. } in old {
            if kept.contains(&key) || is_of_the_log(&record, &key) {
                continue;
            }
            // Whoever stages it now has it be there after this, and not before.
            let staged = lock(&shared.staged);
            let is_staged = |object: &Object| blob_key(object) == key;
            if staged
                .as_ref()
                .is_some_and(|staged| staged.iter().any(is_staged))
            {
                continue;
            }
            // It takes no longer than whoever takes the home over waits.
            self.goes_on()?;
            shared.bucket.delete(&key).then_some(()).ok_or(Undone)?;
        }
        Ok(())
    }

    /// The keys of the copy the record names.
    fn pieces_of(&self, record: &Record) -> Result<HashSet<String>, Undone> {
        let Some(base) = record.base else {
            return Err(Undone);
        };
        let key = base_key(&base.pieces);
        let pieces = super::pull::pieces(&self.shared.bucket, &base).map_err(|_| Undone)?;
        let mut keys: HashSet<String> = pieces.each.iter().map(base_key).collect();
        keys.insert(key);
        Ok(keys)
    }
}

/// Whether `key` is of a segment that the record goes by, or that this opening
/// may be sending: whatever of its own is after the last.
fn is_of_the_log(record: &Record, key: &str) -> bool {
    if !key.starts_with(LOG) {
        return false;
    }
    let own = segment_key(record.generation.get(), record.last());
    let is_after = |key: &str| key > own.as_str();
    is_after(key)
        || record.runs.iter().any(|run| {
            let [first, last] =
                [run.from, run.to].map(|seq| segment_key(run.generation.get(), seq));
            (first.as_str()..=last.as_str()).contains(&key)
        })
}
