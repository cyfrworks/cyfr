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
//!
//! What nothing refers to is deleted, and a deletion nobody heard of may be done
//! long after. By then the same bytes may be needed again: a blob that is
//! stored once more, or a piece that is as it was two copies ago. So those are
//! put under another key (`bucket::mark`), and what is there already is counted
//! on only where nobody can have told it to go.

use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::os::unix::fs::FileExt as _;
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};

use prima::digest::Digest;
use prima::jcs;
use prima::json::{self, Value, object};

use crate::db::{Db, Site};
use crate::disk;
use crate::engine::{Engine, read_lease};
use crate::guard::Names;
use crate::log::Log;
use crate::objects::{Object, Objects};
use crate::open::Terms;
use crate::replica::bucket::{
    self, BASE, BLOBS, If, LOG, Listed, Put, blob_place, list_key, marked, piece_key, segment_key,
};
use crate::replica::claim::{Base, Place, Record};
use crate::replica::pull::{self, last_put};
use crate::replica::{Home, MadeCopy, SETTLES_WITHIN, Shared};
use crate::store::{Lane, OpenError};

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
/// How long after a copy or a sweep that failed a home opens for the next try,
/// if it closed meanwhile. While it is open it tries again sooner at first, and
/// later each time until it is as long: a home that never stopped trying would
/// never rest.
const PUT_OFF: Duration = Duration::from_secs(60 * 60);
/// How long the log is before a copy is due: as long as the file, or this.
const SHORTEST_LOG: u64 = 16 * 1024 * 1024;
/// And how many segments it has, by how many openings: each is to be fetched by
/// whoever has the home next, and each opening is in the record.
const MOST_SEGMENTS: u64 = 10_000;
const MOST_RUNS: usize = 64;
/// How long something waits to be sent before a copy holds back for it. They
/// share one line.
const HOLDS_BACK_MS: u64 = 3_000;
/// A private snapshot made before a long claim can serve.
pub(crate) const REPAIR: &str = "replica-repair.part";

/// When a copy is due, of a file of `size` bytes: in Unix milliseconds, or none
/// where it is due already.
pub(crate) fn due(record: &Record, size: u64) -> Option<u64> {
    let (at, base) = (record.at?, record.base?);
    let is_long = at.bytes.saturating_sub(base.bytes) >= size.max(SHORTEST_LOG)
        || at.seq.saturating_sub(base.seq) >= MOST_SEGMENTS
        || record.runs.len() >= MOST_RUNS;
    (!is_long).then_some(base.made_at.saturating_add(LONGEST_MS))
}

/// Whether one is due at `now`. A clock that was set back says nothing of how
/// old the last is.
fn is_due(record: &Record, size: u64, now: u64) -> bool {
    let made_at = record.base.map_or(0, |base| base.made_at);
    due(record, size).is_none_or(|due| now >= due || made_at.saturating_sub(now) >= LONGEST_MS)
}

/// The pieces of a copy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Pieces {
    /// The list's own, since no list is ever put where one was.
    pub(crate) mark: String,
    /// How long the file is, each piece of which but the last is `PIECE` long.
    pub(crate) size: u64,
    /// What each hashes to, and the mark it was put there with.
    pub(crate) each: Vec<(Digest, String)>,
}

impl Pieces {
    pub(crate) fn write(&self) -> Option<String> {
        let each = self.each.iter();
        let each = each.map(|(piece, mark)| Value::Text(format!("{}/{mark}", piece.hex())));
        let pieces = object([
            ("mark", Value::Text(self.mark.clone())),
            ("size", self.size.into()),
            ("pieces", Value::List(each.collect())),
        ]);
        jcs::canonical(&pieces).ok()
    }

    pub(crate) fn read(bytes: &[u8]) -> Option<Self> {
        let Ok(Value::Object(mut said)) = json::read(bytes) else {
            return None;
        };
        let mark = said.remove("mark")?.as_text()?.to_owned();
        let size = said.remove("size")?.as_integer()?;
        let each = said.remove("pieces")?;
        let piece = |piece: &Value| {
            let (digest, mark) = piece.as_text()?.split_once('/')?;
            let digest = Digest::parse(&format!("sha256:{digest}")).ok()?;
            Some((digest, mark.to_owned()))
        };
        let each: Vec<_> = each.as_list()?.iter().map(piece).collect::<Option<_>>()?;
        let is_whole = said.is_empty() && each.len() as u64 == size.div_ceil(PIECE);
        is_whole.then_some(Self { mark, size, each })
    }
}

fn copy_wait(look: Duration, failures: u32) -> Duration {
    let times = 1 << failures.saturating_sub(1).min(16);
    look.saturating_mul(times).min(PUT_OFF)
}

/// `why` the home's file was not copied beside itself. Where the disk is full, the
/// copy needs as much as is copied, the file and its journal, and not what a home
/// that serves keeps free.
fn copy_needs(place: &Path, why: OpenError) -> OpenError {
    let size = |name| std::fs::metadata(place.join(name)).map_or(0, |file| file.len());
    match why {
        OpenError::Full { .. } => OpenError::Full {
            needs_bytes: size("home.db").saturating_add(size("home.db-wal")),
        },
        why => why,
    }
}

struct Snapshot<'a>(&'a Path);

impl Drop for Snapshot<'_> {
    fn drop(&mut self) {
        let _ = disk::clear(self.0, REPAIR);
    }
}

pub(crate) struct Copier {
    shared: Arc<Shared>,
}

impl Copier {
    pub(crate) fn new(shared: Arc<Shared>) -> Self {
        Self { shared }
    }

    /// A long claim needs a whole copy before the local writer begins. The
    /// snapshot replaces the acknowledged log at its current sequence, so
    /// an unsuccessful repair adds no runs to the claim.
    pub(crate) fn repair(
        &self,
        place: &Path,
        names: &Arc<Names>,
        terms: &Terms<'_>,
    ) -> Result<(), OpenError> {
        let copied = self.snapshot(place, names, terms);
        let copied = copied.map_err(|why| copy_needs(place, why));
        self.shared.holds()?;
        if copied.is_err() {
            self.warn();
        }
        copied
    }

    fn snapshot(
        &self,
        place: &Path,
        names: &Arc<Names>,
        terms: &Terms<'_>,
    ) -> Result<(), OpenError> {
        let at = self.shared.record().at.ok_or(OpenError::ClaimTooLarge)?;
        let unwritable = |why| terms.unwritable(why);
        let stopped = terms.stopped("replica_snapshot");
        disk::clear(place, REPAIR).map_err(unwritable)?;
        let _cleanup = Snapshot(place);
        let path = place.join(REPAIR);
        drop(disk::file(&path).map_err(unwritable)?);
        let home = place.join("home.db");
        let db = Db::open(Site::Snapshot(&home), names.clone()).map_err(&stopped)?;
        db.backup(&path, || self.goes_on().is_ok())
            .map_err(&stopped)?;
        drop(db);
        let db = Db::open(Site::Still(&path), names.clone()).map_err(&stopped)?;
        let lease = read_lease(&db)
            .map_err(&stopped)?
            .ok_or(OpenError::ClaimTooLarge)?;
        let from = Place {
            generation: lease.generation.ok_or(OpenError::ClaimTooLarge)?,
            fence: lease.fence,
            ..at
        };
        let file = File::open(&path).map_err(unwritable)?;
        let objects = Objects::open(place.join("blobs")).map_err(unwritable)?;
        self.names(&file, from, Some(from), || {
            let live = pull::live_blobs(&db).map_err(stopped)?;
            self.has_every_blob(&objects, live.into_iter().map(|(object, _)| object), |_| {
                Ok(true)
            })
        })
    }

    fn warn(&self) {
        let status = self.shared.copy_status();
        let last = status.last_copy_at.map_or_else(
            || "no copy has succeeded".to_owned(),
            |at| format!("last successful copy at Unix millisecond {}", at.0),
        );
        Log::stderr().says(format!(
            "arca: replication copy failed for home {}. The claim is {} bytes. A claim over {} bytes \
             needs a successful copy before the home can serve. {}.",
            self.shared.record().home.as_str(),
            status.claim_bytes,
            status.serving_limit_bytes,
            last,
        ));
    }

    pub(crate) fn run(&self) {
        let shared = &self.shared;
        let Some(home) = shared.home() else {
            return;
        };
        let (mut swept, mut fails) = (None::<Instant>, 0_u32);
        let mut wait = shared.pace.again;
        loop {
            // Once something was acknowledged there is something to copy.
            shared.waits(wait, |_| false);
            if shared.has_ended() || shared.holds().is_err() {
                return;
            }
            let record = shared.record();
            if record.at.is_none() {
                continue;
            }
            let now = shared.machine.wall().0;
            let copies = is_due(&record, home.size(), now);
            let left = shared.signals(|signals| signals.sweeps_at);
            let sweeps = swept.is_none_or(|swept| swept.elapsed() >= SWEEPS_EACH)
                || left.is_some_and(|at| now >= at);
            if copies || sweeps {
                // The home is at work for as long as this goes on, whichever try
                // it is, and rests until the next.
                shared.signals(|signals| signals.tends = true);
                let copied = if copies { self.copies(&home) } else { Ok(()) };
                if copied.is_err() && self.goes_on().is_ok() {
                    self.warn();
                }
                let failed = copied.and_then(|()| self.sweeps(&home)).is_err();
                fails = if failed { fails.saturating_add(1) } else { 0 };
                swept = (!failed).then(Instant::now);
                let now = shared.machine.wall().0;
                shared.signals(|signals| {
                    let put_off = signals.put_off.filter(|at| *at > now);
                    let next = now + PUT_OFF.as_millis() as u64;
                    signals.put_off = failed.then(|| put_off.unwrap_or(next));
                });
            }
            shared.signals(|signals| signals.tends = false);
            wait = copy_wait(shared.pace.look, fails);
        }
    }

    /// Fails once the home is not this opening's, or it ends.
    fn goes_on(&self) -> Result<(), OpenError> {
        self.shared.holds()?;
        if self.shared.has_ended() {
            return Err(OpenError::Unreached);
        }
        Ok(())
    }

    /// Lets what was committed go first, where that has waited for long.
    fn holds_back(&self) -> Result<(), OpenError> {
        let shared = &self.shared;
        while shared.standing.waits(shared.machine.boot_ms()) >= HOLDS_BACK_MS {
            self.goes_on()?;
            shared.waits(shared.pace.again, |_| false);
        }
        self.goes_on()
    }

    /// Tries `once` again and again until it comes to something. A copy is many
    /// steps, and is not begun again for one of them that failed.
    fn settles<T>(&self, mut once: impl FnMut() -> Option<T>) -> Result<T, OpenError> {
        let until = Instant::now() + SETTLES_WITHIN;
        loop {
            self.holds_back()?;
            if let Some(came) = once() {
                return Ok(came);
            }
            if Instant::now() >= until {
                return Err(OpenError::Unreached);
            }
            self.shared.waits(self.shared.pace.again, |_| false);
        }
    }

    fn puts(&self, key: &str, bytes: &[u8]) -> Result<(), OpenError> {
        self.settles(|| match self.shared.bucket.put(key, bytes, If::Any) {
            Put::Done(_) => Some(()),
            Put::Unmet | Put::Unknown => None,
        })
    }

    fn lists(&self, under: &str) -> Result<Vec<Listed>, OpenError> {
        pull::listed(|after| self.settles(|| self.shared.bucket.list(under, after)))
    }

    /// Makes a copy, and has the record name it.
    fn copies(&self, home: &Home) -> Result<(), OpenError> {
        let shared = &self.shared;
        // From a place that is known, and as late as can be.
        shared.signals(|signals| {
            (signals.folded, signals.folds, signals.presses) = (None, true, true);
            signals.sends = true;
        });
        while !shared.waits(shared.pace.look, |signals| signals.folded.is_some()) {
            self.goes_on()?;
        }
        let from = shared
            .signals(|signals| signals.folded)
            .ok_or(OpenError::ClaimTooLarge)?;
        self.names(&home.file, from, None, || {
            self.has_every_blob(&home.depot.objects, self.rows(home)?, |object| {
                self.is_live(home, object)
            })
        })
    }

    /// Stores the pieces and has the claim name the copy.
    fn names(
        &self,
        file: &File,
        from: Place,
        at: Option<Place>,
        blobs: impl FnOnce() -> Result<(), OpenError>,
    ) -> Result<(), OpenError> {
        let shared = &self.shared;
        let made_at = shared.machine.wall().0;
        let mut there = self.pieces_there()?;
        let size = file.metadata().map_err(|_| OpenError::ClaimTooLarge)?.len();
        let mut each = Vec::new();
        for start in (0..size).step_by(PIECE as usize) {
            let length =
                usize::try_from(PIECE.min(size - start)).map_err(|_| OpenError::ClaimTooLarge)?;
            let mut piece = vec![0; length];
            file.read_exact_at(&mut piece, start)
                .map_err(|_| OpenError::ClaimTooLarge)?;
            let digest = Digest::of(&piece);
            let mark = match there.get(&digest) {
                Some(mark) => mark.clone(),
                None => {
                    let mark = shared.mark();
                    self.puts(&piece_key(&digest, &mark), &piece)?;
                    there.insert(digest, mark.clone());
                    mark
                }
            };
            each.push((digest, mark));
        }
        blobs()?;
        let mark = shared.mark();
        let list = Pieces { mark, size, each }
            .write()
            .ok_or(OpenError::ClaimTooLarge)?;
        let pieces = Digest::of(list.as_bytes());
        self.puts(&list_key(&pieces), list.as_bytes())?;
        let base = Base {
            seq: from.seq,
            chain: from.chain,
            bytes: from.bytes,
            pieces,
            made_at,
        };
        shared.signals(|signals| signals.base = Some(MadeCopy { base, at }));
        while shared.record().base != Some(base) {
            self.goes_on()?;
            shared.waits(shared.pace.again, |_| false);
        }
        Ok(())
    }

    /// The pieces that are there and stay there, with the mark of each: those of
    /// the copy the record names, and those that are too young for anybody to
    /// have swept them. A copy that was begun is among these. One that is named
    /// and went missing is not: it is put there anew.
    fn pieces_there(&self) -> Result<HashMap<Digest, String>, OpenError> {
        let mut there = HashMap::new();
        let listed = self.lists(BASE)?;
        for Listed { key, age_s } in &listed {
            let (place, mark) = marked(key);
            let digest = place.strip_prefix(BASE).and_then(|it| it.strip_suffix('/'));
            let digest = digest.and_then(|hex| Digest::parse(&format!("sha256:{hex}")).ok());
            if let Some(digest) = digest.filter(|_| *age_s < LEFT_S) {
                there.insert(digest, mark.to_owned());
            }
        }
        if let Some(base) = self.shared.record().base {
            match pull::pieces(&self.shared.bucket, &base) {
                Ok(pieces) => {
                    let listed: HashSet<&str> = listed.iter().map(|it| &*it.key).collect();
                    let is_there = |(digest, mark): &(Digest, String)| {
                        listed.contains(&*piece_key(digest, mark))
                    };
                    there.extend(pieces.each.into_iter().filter(is_there));
                }
                // That one is no copy any more, and all of it is put there anew.
                Err(OpenError::Unrestorable) => {}
                Err(why) => return Err(why),
            }
        }
        Ok(there)
    }

    /// Every blob there is a row of, whoever holds it.
    fn rows(&self, home: &Home) -> Result<HashSet<Object>, OpenError> {
        let mut all = HashSet::new();
        let mut after = None;
        loop {
            self.goes_on()?;
            let page = move |engine: &Engine| engine.objects(after);
            let page = home.workers.ask_now(Lane::Normal, true, page);
            let page = page.map_err(OpenError::Failed)?;
            let Some(last) = page.last() else {
                return Ok(all);
            };
            after = Some(*last);
            all.extend(page);
        }
    }

    /// Has the storage have every blob of the home: those that were there
    /// before it was kept in it, and any that went missing since.
    fn has_every_blob(
        &self,
        objects: &Objects,
        rows: impl IntoIterator<Item = Object>,
        is_live: impl Fn(Object) -> Result<bool, OpenError>,
    ) -> Result<(), OpenError> {
        let shared = &self.shared;
        let record = shared.record();
        // A restore brings rows back whose blobs were swept, or were told to go.
        // So the first copy of a history counts on those alone that were put
        // there since it began, and any other on all.
        let since = match (record.base, record.runs.first()) {
            (Some(_), _) => 0,
            (None, Some(first)) => first.generation.get(),
            (None, None) => record.generation.get(),
        };
        let since = bucket::mark(since, 0);
        let there = self.lists(BLOBS)?;
        let there = last_put(&there);
        for object in rows {
            let last = there.get(&*blob_place(&object));
            if last.is_some_and(|key| *marked(key).1 >= *since) {
                continue;
            }
            match objects.get(&object) {
                // One the disk changed is not sent for another.
                Ok(bytes) if Digest::of(&bytes) == object.1 => {
                    self.puts(&shared.blob_key(&object), &bytes)?;
                }
                // Nobody holds it any more, or it is only being written: then it
                // is there before anybody does.
                _ if !is_live(object)? => {}
                // A copy without it is none that anybody has the home by.
                _ => return Err(OpenError::ClaimTooLarge),
            }
        }
        Ok(())
    }

    /// Whether somebody holds `object`.
    fn is_live(&self, home: &Home, object: Object) -> Result<bool, OpenError> {
        let is_live = move |engine: &Engine| engine.is_live(&object);
        let is_live = home.workers.ask_now(Lane::Normal, true, is_live);
        is_live.map_err(OpenError::Failed)
    }

    /// Deletes what was there for long enough and nothing refers to. A blob that
    /// is stored again meanwhile is at a key of its own by then.
    fn sweeps(&self, home: &Home) -> Result<(), OpenError> {
        let shared = &self.shared;
        let is_old = |listed: &Listed| listed.age_s >= LEFT_S;
        // What is listed is so old by then, however long all of this takes.
        let (listed_at, day) = (shared.machine.wall().0, LEFT_S * 1_000);
        let mut all = Vec::new();
        for under in [LOG, BASE, BLOBS] {
            all.extend(self.lists(under)?);
        }
        let blobs: HashSet<String> = self.rows(home)?.iter().map(blob_place).collect();
        if all.iter().any(is_old) {
            // Nobody who has the home next finds a row of what goes: that none is
            // there any more is acknowledged first.
            let made = shared.standing.made();
            shared.signals(|signals| signals.sends = true);
            while !shared.standing.has(made) {
                self.goes_on()?;
                shared.waits(shared.pace.again, |_| false);
            }
        }
        let record = shared.record();
        let kept = self.pieces_of(&record)?;
        // Of a blob that was stored more than once the last stays, once that was
        // there for as long: whoever reads what is there reads that one.
        let last = last_put(all.iter().filter(|it| is_old(it)));
        let is_needed = |it: &Listed| {
            let place = marked(&it.key).0;
            let is_last = !is_old(it) || last.get(place) == Some(&&*it.key);
            blobs.contains(place) && is_last
                || kept.contains(&it.key)
                || is_of_the_log(&record, &it.key)
        };
        let (old, young): (Vec<_>, Vec<_>) = all
            .iter()
            .filter(|it| !is_needed(it))
            .partition(|it| is_old(it));
        for Listed { key, .. } in old {
            self.goes_on()?;
            shared
                .bucket
                .delete(key)
                .then_some(())
                .ok_or(OpenError::Unreached)?;
        }
        // Each that was too young goes as soon as it is old enough, the oldest of
        // them first: nothing that is left later, by another copy too, has it
        // wait. One that is old enough is deleted above, and is none of these.
        let oldest = young.iter().map(|it| it.age_s).max();
        let next = oldest.map(|age_s| listed_at + day - age_s * 1_000);
        let copied = record.base.map(|base| base.made_at.saturating_add(day));
        let copied = copied.filter(|at| *at > listed_at && *at < listed_at + day);
        let next = next.map(|next| copied.map_or(next, |copied| next.min(copied)));
        shared.signals(|signals| signals.sweeps_at = next);
        Ok(())
    }

    /// The keys of the copy the record names.
    fn pieces_of(&self, record: &Record) -> Result<HashSet<String>, OpenError> {
        let Some(base) = record.base else {
            return Err(OpenError::ClaimTooLarge);
        };
        let pieces = pull::pieces(&self.shared.bucket, &base)?;
        let pieces = pieces.each.iter();
        let mut keys: HashSet<_> = pieces.map(|(it, mark)| piece_key(it, mark)).collect();
        keys.insert(list_key(&base.pieces));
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn copy_retry_delays_double_until_the_limit() {
        let look = Duration::from_secs(60);
        let delays = [60, 60, 120, 240, 480, 960, 1_920, 3_600, 3_600];

        for (failures, seconds) in (0..).zip(delays) {
            assert_eq!(
                copy_wait(look, failures),
                Duration::from_secs(seconds),
                "{failures} failures",
            );
        }
        assert_eq!(copy_wait(look, u32::MAX), PUT_OFF);
    }

    /// A copy says of a full disk what it copies, whatever a home that serves
    /// keeps free, and of anything else what that was.
    #[test]
    fn a_copy_needs_room_for_the_file_and_its_journal() {
        let place = std::env::temp_dir().join(format!("arca-copy-needs-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&place);
        std::fs::create_dir(&place).unwrap();
        let kept_free = OpenError::Full { needs_bytes: 128 };
        let needs = |why: &OpenError| copy_needs(&place, why.clone());

        std::fs::write(place.join("home.db"), [0; 300]).unwrap();
        assert_eq!(needs(&kept_free), OpenError::Full { needs_bytes: 300 });
        std::fs::write(place.join("home.db-wal"), [0; 41]).unwrap();
        assert_eq!(needs(&kept_free), OpenError::Full { needs_bytes: 341 });
        assert_eq!(needs(&OpenError::Denied), OpenError::Denied);
        std::fs::remove_dir_all(&place).unwrap();
    }
}
