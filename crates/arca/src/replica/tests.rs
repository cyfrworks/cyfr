// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The wire that cyfr-hostd speaks too, held to the vector both read, and
//! SQLite's journal as it is read here.

use std::io::{Read as _, Write as _};
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::thread;

use prima::Generation;
use prima::digest::{Digest, encode_hex};
use prima::json::{self, Value};
use rusqlite::Connection;

use super::Replica;
use super::base::{PIECE, Pieces};
use super::bucket::{Bucket, CLAIM, Got, If, Listed, Put};
use super::claim::{Found, Held, Record, Right, Unwritten, find};
use super::journal::{Tail, Torn};
use super::segment::{Segment, chained, no_chain};
use super::standing::{DEADLINE_MS, Standing};
use crate::store::LeaseLost;

const VECTOR: &str = include_str!("../../../../contracts/vectors/replica_wire.json");

struct Vector(Value);

impl Vector {
    fn read() -> Self {
        Self(json::read(VECTOR.as_bytes()).unwrap())
    }

    fn section(&self, name: &str) -> &[Value] {
        let section = self.0.get(name).and_then(Value::as_list).unwrap();
        assert!(!section.is_empty(), "{name}");
        section
    }
}

fn text<'v>(of: &'v Value, name: &str) -> &'v str {
    of.get(name).and_then(Value::as_text).unwrap()
}

fn number(of: &Value, name: &str) -> u64 {
    of.get(name).and_then(Value::as_integer).unwrap()
}

fn unhex(text: &str) -> Vec<u8> {
    let each = text.as_bytes().chunks(2);
    let byte = |two: &[u8]| u8::from_str_radix(std::str::from_utf8(two).unwrap(), 16).unwrap();
    each.map(byte).collect()
}

/// A place of a test's own, gone with it.
struct Place(PathBuf);

impl Place {
    fn new() -> Self {
        static MADE: AtomicU64 = AtomicU64::new(0);
        let number = MADE.fetch_add(1, Ordering::Relaxed);
        let name = format!("arca-replica-{}-{number}", std::process::id());
        let place = Self(std::env::temp_dir().join(name));
        let _ = std::fs::remove_dir_all(&place.0);
        std::fs::create_dir(&place.0).unwrap();
        place
    }
}

impl Drop for Place {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// What `asks` says to a relay that answers it with `answer`, and what it makes
/// of that.
fn relayed<T>(answer: &[u8], asks: impl FnOnce(&Bucket) -> T) -> (Vec<u8>, T) {
    let place = Place::new();
    let socket = place.0.join("replica.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let answer = answer.to_vec();
    thread::scope(|scope| {
        let relay = scope.spawn(move || {
            let (mut asked, _) = listener.accept().unwrap();
            let mut said = vec![0; 12];
            asked.read_exact(&mut said).unwrap();
            let head = u32::from_be_bytes(said[..4].try_into().unwrap()) as usize;
            let body = u64::from_be_bytes(said[4..].try_into().unwrap()) as usize;
            said.resize(12 + head + body, 0);
            asked.read_exact(&mut said[12..]).unwrap();
            asked.write_all(&answer).unwrap();
            said
        });
        let made = asks(&Bucket::new(socket, Default::default()));
        (relay.join().unwrap(), made)
    })
}

#[test]
fn what_is_asked_and_answered_is_the_vectors() {
    let vector = Vector::read();
    let answers = vector.section("answers");
    let answer = |why: &str| {
        let found = answers.iter().find(|answer| text(answer, "why") == why);
        unhex(text(found.unwrap(), "bytes"))
    };
    let unknown = answer("nobody knows");
    for ask in vector.section("asks") {
        let head = json::read(text(ask, "head").as_bytes()).unwrap();
        let body = text(ask, "body").as_bytes();
        let key = head.get("key").and_then(Value::as_text).unwrap_or_default();
        let (said, ()) = relayed(&unknown, |bucket| match text(&head, "op") {
            "get" => assert_eq!(bucket.get(key, 0), Got::Unknown),
            "put" => {
                let when = match head.get("if") {
                    None => If::Any,
                    Some(Value::Text(_)) => If::Absent,
                    Some(is) => If::Is(text(is, "is")),
                };
                assert_eq!(bucket.put(key, body, when), Put::Unknown);
            }
            "delete" => assert!(!bucket.delete(key)),
            _ => {
                let after = head.get("after").and_then(Value::as_text);
                assert_eq!(bucket.list(text(&head, "under"), after), None);
            }
        });
        assert_eq!(
            encode_hex(&said),
            text(ask, "bytes"),
            "{}",
            text(ask, "why")
        );
    }

    let got = |why: &str, most: u64| relayed(&answer(why), |bucket| bucket.get(CLAIM, most)).1;
    let (bytes, version) = (b"a segment".to_vec(), "\"0123\"".to_owned());
    assert_eq!(got("what was asked for", 9), Got::Is { bytes, version });
    // More than it can be is not read.
    assert_eq!(got("what was asked for", 8), Got::Unknown);
    assert_eq!(got("nothing is there", 9), Got::Missing);
    let put = |why: &str| relayed(&answer(why), |it| it.put(CLAIM, b"{}", If::Absent)).1;
    assert_eq!(put("it was put"), Put::Done("\"0124\"".to_owned()));
    assert_eq!(put("something else was there, or nothing"), Put::Unmet);
    assert_eq!(put("nothing is there"), Put::Unmet);
    // Neither is the answer to a write whose version is to be known.
    for why in [
        "it is deleted",
        "nobody knows",
        "the storage does not let this node",
    ] {
        assert_eq!(put(why), Put::Unknown, "{why}");
    }
    assert!(relayed(&answer("it is deleted"), |it| it.delete("log/a")).1);
    let list = |why: &str, under: &str, after: Option<&str>| {
        relayed(&answer(why), |bucket| bucket.list(under, after)).1
    };
    let keys = [(1, 90_000), (42, 0)].map(|(seq, age_s)| Listed {
        key: super::bucket::segment_key(3, seq),
        age_s,
    });
    let more = "some keys, and there are more";
    assert_eq!(list(more, "log/", None), Some((keys.to_vec(), true)));
    assert_eq!(list("none", "log/", None), Some((Vec::new(), false)));
    // Of something else, or not after what it was to be.
    assert_eq!(list(more, "base/", None), None);
    assert_eq!(list(more, "log/", Some(&keys[0].key)), None);
    // It ends in the middle of what it says.
    let whole = answer("what was asked for");
    for ends in 0..whole.len() {
        let (_, got) = relayed(&whole[..ends], |bucket| bucket.get(CLAIM, 9));
        assert_eq!(got, Got::Unknown, "{ends}");
    }
}

/// Nobody is waited for longer than the home is there.
#[test]
fn a_relay_that_says_nothing_is_not_waited_for_once_the_home_ends() {
    let place = Place::new();
    let socket = place.0.join("replica.sock");
    let _silent = UnixListener::bind(&socket).unwrap();
    let ended = std::sync::Arc::<std::sync::atomic::AtomicBool>::default();
    let bucket = Bucket::new(socket, ended.clone());
    let asks = thread::scope(|scope| {
        let asks = scope.spawn(|| bucket.get(CLAIM, 9));
        ended.store(true, Ordering::SeqCst);
        asks.join().unwrap()
    });
    assert_eq!(asks, Got::Unknown);
}

#[test]
fn a_claim_is_what_the_vector_has_for_one() {
    let vector = Vector::read();
    for claim in vector.section("claims") {
        let (why, text) = (text(claim, "why"), text(claim, "text"));
        let read = Record::read(text.as_bytes()).unwrap_or_else(|| panic!("{why}"));
        assert_eq!(read.write().as_deref(), Some(text), "{why}");
    }
    for claim in vector.section("claims_refused") {
        let read = Record::read(text(claim, "text").as_bytes());
        assert_eq!(read, None, "{}", text(claim, "why"));
    }
    for case in vector.section("rights") {
        let claim = Record::read(text(case, "claim").as_bytes()).unwrap();
        let node = Replica {
            socket: PathBuf::new(),
            node: text(case, "node").to_owned(),
            standby: None,
            takeover: case
                .get("takeover")
                .and_then(Value::as_text)
                .map(str::to_owned),
        };
        let right = claim
            .right(&node, text(case, "version"))
            .map(|right| match right {
                Right::Owns => "owns",
                Right::Offered => "offered",
                Right::TakesOver => "takes_over",
            });
        let wanted = case.get("right").and_then(Value::as_text);
        assert_eq!(right, wanted, "{}", text(case, "why"));
    }
}

#[cfg(feature = "testkit")]
fn claim_of_size(runs: u64, size: usize) -> Record {
    use super::claim::Run;

    let vector = Vector::read();
    let claim = &vector.section("claims")[2];
    let mut record = Record::read(text(claim, "text").as_bytes()).unwrap();
    record.base = None;
    record.standby = None;
    record.owner = "a".to_owned();
    record.generation = Generation::new(runs).unwrap();
    let at = record.at.as_mut().unwrap();
    (at.seq, at.generation) = (runs, record.generation);
    record.runs = (1..=runs)
        .map(|seq| Run {
            generation: Generation::new(seq).unwrap(),
            from: seq,
            to: seq,
        })
        .collect();
    let unpadded = record.write().unwrap().len();
    record.owner.push_str(&"a".repeat(size - unpadded));
    record
}

#[cfg(feature = "testkit")]
#[test]
fn a_claim_fits_what_its_readers_can_read() {
    use crate::testkit::Storage;

    let place = Place::new();
    let storage = Storage::at(&place.0.join("replica.sock"));
    let record = claim_of_size(1_632, 64 * 1024);
    let bucket = Bucket::new(storage.replica(&record.owner).socket, Default::default());
    let mut held = Held::new(bucket, record.clone(), None);
    assert!(held.write(record, 0).is_ok());
    let kept = storage.get(CLAIM).unwrap();
    assert_eq!(kept.len(), 64 * 1024);
    assert_eq!(Record::read(&kept), Some(held.record.clone()));

    let mut too_large = held.record.clone();
    too_large.owner.push('a');
    let text = too_large.write().unwrap();
    assert_eq!(held.write(too_large, 1), Err(Unwritten::TooLarge));
    assert_eq!(storage.get(CLAIM), Some(kept));
    assert_eq!(Record::read(text.as_bytes()), None);
}

#[cfg(feature = "testkit")]
#[test]
fn a_claim_leaves_room_for_the_opening_to_ship_and_copy() {
    use super::claim::Base;
    use crate::testkit::Storage;

    let place = Place::new();
    let storage = Storage::at(&place.0.join("replica.sock"));
    let record = claim_of_size(840, 32 * 1024 + 1);
    let replica = storage.replica(&record.owner);
    let bucket = Bucket::new(replica.socket.clone(), Default::default());
    let kept = record.write().unwrap();
    storage.put(CLAIM, kept.as_bytes());
    let mut held = Held::new(bucket, record.clone(), storage.version(CLAIM));
    let reopened = record.opened(&replica, record.generation.next().unwrap());
    assert_eq!(held.write(reopened, 0), Err(Unwritten::TooLarge));
    assert_eq!(storage.get(CLAIM).as_deref(), Some(kept.as_bytes()));
    let at = record.at.unwrap();
    let base = Base {
        seq: at.seq,
        chain: at.chain,
        bytes: at.bytes,
        pieces: no_chain(),
        made_at: 0,
    };
    let compacted = record.shipped(None, Some(base));
    assert_eq!(held.write(compacted.clone(), 1), Ok(1));
    assert_eq!(
        held.write(
            compacted.opened(&replica, record.generation.next().unwrap()),
            2
        ),
        Ok(2)
    );
}

#[test]
fn a_segment_and_a_list_of_pieces_are_the_vectors() {
    let vector = Vector::read();
    let mut chain = no_chain();
    for segment in vector.section("segments") {
        let changed = segment.get("changed").and_then(Value::as_list).unwrap();
        let page_size = number(segment, "page_size") as u32;
        let page = |page: &Value| {
            let byte = number(page, "each_byte") as u8;
            (
                number(page, "number") as u32,
                vec![byte; page_size as usize],
            )
        };
        let made = Segment {
            generation: number(segment, "generation"),
            seq: number(segment, "seq"),
            page_size,
            pages: number(segment, "pages") as u32,
            changed: changed.iter().map(page).collect(),
        };
        let bytes = unhex(text(segment, "bytes"));
        assert_eq!(made.write(), bytes);
        assert_eq!(Segment::read(&bytes), Some(made));
        chain = chained(&chain, &bytes);
        assert_eq!(chain.to_string(), text(segment, "chain"));
    }
    for refused in vector.section("segments_refused") {
        let read = Segment::read(&unhex(text(refused, "bytes")));
        assert_eq!(read, None, "{}", text(refused, "why"));
    }
    let pieces = vector.0.get("pieces").unwrap();
    assert_eq!(number(pieces, "piece_bytes"), PIECE);
    let list = text(pieces, "text");
    let read = Pieces::read(list.as_bytes()).unwrap();
    assert_eq!(read.mark, super::bucket::mark(5, 9));
    let each = pieces.get("pieces").and_then(Value::as_list).unwrap();
    let keys = read.each.iter();
    let keys = keys.map(|(digest, mark)| super::bucket::piece_key(digest, mark));
    assert!(
        keys.eq(each
            .iter()
            .map(|it| format!("base/{}", it.as_text().unwrap())))
    );
    assert_eq!(read.size, number(pieces, "size"));
    assert_eq!(read.write().as_deref(), Some(list));
    assert_eq!(
        Digest::of(list.as_bytes()).to_string(),
        text(pieces, "digest")
    );
    // One that has too few of them for how long it is, or too many.
    for size in [PIECE, 2 * PIECE + 1] {
        let wrong = Pieces {
            size,
            ..read.clone()
        };
        assert_eq!(Pieces::read(wrong.write().unwrap().as_bytes()), None);
    }
}

/// How many frames SQLite says that it committed.
type Frames = Arc<AtomicU64>;

/// A file in SQLite's own hands, whose journal it folds when it is told to.
fn file(place: &Place) -> (Connection, PathBuf, Frames) {
    let path = place.0.join("home.db");
    let mut db = Connection::open(&path).unwrap();
    let begins = "PRAGMA journal_mode = WAL; PRAGMA wal_autocheckpoint = 0; \
                  PRAGMA cache_spill = 1; PRAGMA cache_size = 4; \
                  CREATE TABLE notes (seq INTEGER PRIMARY KEY, body BLOB) STRICT;";
    db.execute_batch(begins).unwrap();
    let frames = Frames::default();
    let says = frames.clone();
    let hook = move |_: &mut rusqlite::hooks::Wal, frames: i32| {
        says.store(frames as u64, Ordering::SeqCst);
        Ok(())
    };
    db.wal_hook(Some(hook)).unwrap();
    // It says so from its next commit on.
    db.execute("INSERT INTO notes VALUES (-1, NULL)", [])
        .unwrap();
    (db, place.0.join("home.db-wal"), frames)
}

fn adds(db: &Connection, from: i64, count: i64) {
    let add = "WITH RECURSIVE n (i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i + 1 < ?2) \
               INSERT INTO notes SELECT ?1 + i, randomblob(3000) FROM n";
    db.execute(add, [from, count]).unwrap();
}

/// Writes what `tail` finds over the copy at `to`, as whoever has the home next
/// does, and says how many pages that were.
fn follows(tail: &mut Tail, frames: &Frames, journal: &Path, to: &Path) -> Result<usize, Torn> {
    use std::os::unix::fs::FileExt as _;
    let Some(changes) = tail.read(frames.load(Ordering::SeqCst))? else {
        return Ok(0);
    };
    let copy = std::fs::OpenOptions::new().write(true).open(to).unwrap();
    let mut count = 0;
    for numbers in changes.parts(3 * 4_096) {
        let images = changes.images(journal, &numbers).map_err(Torn::from)?;
        for (number, page) in images.ok_or(Torn)? {
            let at = u64::from(number - 1) * u64::from(changes.page_size);
            copy.write_all_at(&page, at).unwrap();
            count += 1;
        }
    }
    let length = u64::from(changes.pages) * u64::from(changes.page_size);
    copy.set_len(length).unwrap();
    Ok(count)
}

/// What the file is, as SQLite reads it: every row there is.
fn rows(db: &Connection) -> Vec<(i64, String)> {
    let mut all = db
        .prepare("SELECT seq, hex(body) FROM notes ORDER BY seq")
        .unwrap();
    let rows = all.query_map([], |row| Ok((row.get(0)?, row.get(1)?)));
    rows.unwrap().map(Result::unwrap).collect()
}

fn copy_is(to: &Path, db: &Connection) {
    // As it lies: it has no journal of its own.
    let path = format!("file:{}?immutable=1", to.display());
    let copy = Connection::open(path).unwrap();
    let says = "PRAGMA integrity_check";
    let says: String = copy.query_row(says, [], |row| row.get(0)).unwrap();
    assert_eq!(says, "ok");
    assert!(rows(&copy) == rows(db));
}

#[test]
fn what_is_read_of_the_journal_makes_the_file_anew() {
    let place = Place::new();
    let (db, journal, frames) = file(&place);
    let committed = || frames.load(Ordering::SeqCst);
    let copy = place.0.join("copy.db");
    std::fs::write(&copy, []).unwrap();
    let mut tail = Tail::new(journal.clone());
    assert!(follows(&mut tail, &frames, &journal, &copy).unwrap() > 0);
    assert_eq!(follows(&mut tail, &frames, &journal, &copy), Ok(0));
    copy_is(&copy, &db);
    for round in 0..6 {
        adds(&db, 1_000 * round, 20);
        // One that is undone leaves frames behind that ended up in the file as
        // it went: the cache was too small for it. None of them is of a commit.
        let length = || journal.metadata().unwrap().len();
        let before = length();
        db.execute_batch("BEGIN IMMEDIATE").unwrap();
        adds(&db, 1_000 * round + 500, 60);
        db.execute_batch("ROLLBACK").unwrap();
        // A journal that was not emptied is as long as it ever was.
        let shows = round % 2 == 1 || round == 0;
        assert!(!shows || length() > before, "nothing was left behind");
        assert!(follows(&mut tail, &frames, &journal, &copy).unwrap() > 0);
        assert_eq!(follows(&mut tail, &frames, &journal, &copy), Ok(0));
        copy_is(&copy, &db);
        // Two commits of one page are its last alone, and a file that is
        // shorter after is shorter there.
        db.execute("DELETE FROM notes WHERE seq % 3 = 0", [])
            .unwrap();
        db.execute_batch("PRAGMA incremental_vacuum; VACUUM")
            .unwrap();
        db.execute("UPDATE notes SET body = zeroblob(10) WHERE seq % 3 = 1", [])
            .unwrap();
        follows(&mut tail, &frames, &journal, &copy).unwrap();
        copy_is(&copy, &db);
        // Whether it empties the journal or writes over it from its start.
        let folds = [
            "PRAGMA wal_checkpoint(TRUNCATE)",
            "PRAGMA wal_checkpoint(PASSIVE)",
        ];
        assert_eq!(tail.folds(committed()), Ok(true));
        db.query_row(folds[round as usize % 2], [], |_| Ok(()))
            .unwrap();
        assert_eq!(follows(&mut tail, &frames, &journal, &copy), Ok(0));
        copy_is(&copy, &db);
    }
}

/// Something was folded and written over that nobody had read: what is left is
/// not taken for all there was.
#[test]
fn a_journal_that_was_begun_anew_too_early_is_torn() {
    for how in [
        "PRAGMA wal_checkpoint(TRUNCATE)",
        "PRAGMA wal_checkpoint(PASSIVE)",
    ] {
        let place = Place::new();
        let (db, journal, frames) = file(&place);
        let committed = || frames.load(Ordering::SeqCst);
        let mut tail = Tail::new(journal.clone());
        tail.read(committed()).unwrap().unwrap();
        adds(&db, 0, 5);
        // It is not said that this may be folded, since it was not read.
        db.query_row(how, [], |_| Ok(())).unwrap();
        adds(&db, 5, 5);
        assert_eq!(tail.read(committed()).err(), Some(Torn), "{how}");
        // Nor is it later.
        adds(&db, 10, 5);
        assert_eq!(tail.read(committed()).err(), Some(Torn), "{how}");
    }
    // The control: it was read, and is said to be folded.
    let place = Place::new();
    let (db, journal, frames) = file(&place);
    let committed = || frames.load(Ordering::SeqCst);
    let mut tail = Tail::new(journal);
    assert_eq!(tail.folds(committed()), Ok(false), "nobody read it yet");
    tail.read(committed()).unwrap().unwrap();
    adds(&db, 0, 5);
    assert_eq!(tail.folds(committed()), Ok(false), "some of it came after");
    // What was asked in vain is there still.
    tail.read(committed()).unwrap().unwrap();
    assert_eq!(tail.folds(committed()), Ok(true));
    db.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_| Ok(()))
        .unwrap();
    adds(&db, 5, 5);
    assert!(tail.read(committed()).unwrap().is_some());
}

/// A frame that is not as it was written, and an image whose place in the
/// journal another took meanwhile.
#[test]
fn a_frame_is_held_to_its_checksum_and_to_its_salts() {
    let place = Place::new();
    let (db, journal, frames) = file(&place);
    let committed = || frames.load(Ordering::SeqCst);
    adds(&db, 0, 5);
    let was = std::fs::read(&journal).unwrap();
    let whole = Tail::new(journal.clone())
        .read(committed())
        .unwrap()
        .unwrap();
    let all = |changes: &super::journal::Changes| changes.parts(usize::MAX).concat();
    // Its last commit is not one where any of it is another byte: after a crash
    // it is none, and here SQLite said that there is one.
    let last = was.len() - 1_000;
    let mut wrong = was.clone();
    wrong[last] ^= 1;
    std::fs::write(&journal, &wrong).unwrap();
    let mut tail = Tail::new(journal.clone());
    assert_eq!(tail.read(committed()).err(), Some(Torn));
    assert_eq!(tail.folds(committed()), Err(Torn));
    let of_the_first = (was.len() - 32) as u64 / (24 + 4_096) - 1;
    let less = (1..=of_the_first).find_map(|frames| tail.read(frames).ok());
    assert!(all(&less.unwrap().unwrap()).len() < all(&whole).len());
    // Nor is what it committed there where the journal ends before it, or is
    // not there at all.
    for ends in [was.len() - 1, 32, 0] {
        std::fs::write(&journal, &was[..ends]).unwrap();
        assert_eq!(tail.read(committed()).err(), Some(Torn), "{ends}");
    }
    std::fs::remove_file(&journal).unwrap();
    assert_eq!(tail.read(committed()).err(), Some(Torn));
    // Nor is there anything in one whose head is.
    for at in [0, 8, 17, 25] {
        let mut wrong = was.clone();
        wrong[at] ^= 1;
        std::fs::write(&journal, &wrong).unwrap();
        assert_eq!(
            Tail::new(journal.clone()).read(committed()).err(),
            Some(Torn),
            "{at}"
        );
    }
    std::fs::write(&journal, &was).unwrap();
    // What was read once is the same each time it is read again, or is not
    // there: whether its place was taken, or a byte of the page is another.
    let images = || whole.images(&journal, &all(&whole)).unwrap();
    let is = images().unwrap();
    assert_eq!(is.len(), all(&whole).len());
    let last_frame = was.len() - (24 + 4_096);
    for at in [last_frame, last_frame + 8, last_frame + 24, was.len() - 1] {
        let mut wrong = was.clone();
        wrong[at] ^= 1;
        std::fs::write(&journal, &wrong).unwrap();
        assert_eq!(images(), None, "{at}");
    }
    std::fs::write(&journal, &was[..was.len() - 1]).unwrap();
    assert_eq!(images(), None);
    std::fs::remove_file(&journal).unwrap();
    assert_eq!(images(), None);
    std::fs::write(&journal, &was).unwrap();
    assert_eq!(images(), Some(is));
}

/// One node of two, and what it knows of the home.
#[cfg(feature = "testkit")]
struct Node {
    replica: Replica,
    bucket: Bucket,
    has: Option<(Held, Standing)>,
    /// The version it saw last, and since when it did.
    seen: Option<(String, u64)>,
}

/// Runs two nodes through a history that `seed` leads to, one of which stands
/// by for the other, and takes the home over once its claim was left as it is
/// for `waits`. It says how often one had the home, how often it was taken over
/// and whether both ever had it at once.
#[cfg(feature = "testkit")]
fn history(seed: u64, waits: u64) -> (u32, u32, bool) {
    use crate::testkit::{Fault, Storage};
    use std::sync::Mutex;
    let mut state = seed.wrapping_mul(0x9e37_79b9_7f4a_7c15) | 1;
    let mut roll = move |sides: u64| {
        state ^= state >> 12;
        state ^= state << 25;
        state ^= state >> 27;
        (state.wrapping_mul(0x2545_f491_4f6c_dd1d) >> 32) % sides
    };
    let place = Place::new();
    let storage = Storage::at(&place.0.join("replica.sock"));
    let next = Arc::new(Mutex::new(Fault::None));
    let fault = next.clone();
    storage.fails(move |asked| match &*asked.op {
        "put" => *fault.lock().unwrap(),
        _ => Fault::None,
    });
    let home = prima::HomeId::mint([1; 10]);
    let node = |own: &str, other: &str| {
        let replica = Replica {
            standby: Some(other.to_owned()),
            ..storage.replica(own)
        };
        Node {
            bucket: Bucket::new(replica.socket.clone(), Arc::default()),
            replica,
            has: None,
            seen: None,
        }
    };
    let mut nodes = [node("a", "b"), node("b", "a")];
    let (mut now, mut had, mut taken, mut both) = (0, 0, 0, false);
    let mut greatest = 0;
    for _ in 0..90 {
        *next.lock().unwrap() = match roll(8) {
            0 => Fault::Lost,
            1 => Fault::Unheard,
            2 => Fault::Late,
            _ => Fault::None,
        };
        let who = roll(2) as usize;
        let node = &mut nodes[who];
        match roll(10) {
            // It opens the home, if it may.
            0..3 if node.has.is_none() => {
                let (found, version) = match find(&node.bucket) {
                    Found::There(record, version) => (Some(*record), Some(version)),
                    _ => (None, None),
                };
                let silent = node.seen.as_ref().filter(|(_, since)| now - since >= waits);
                node.replica.takeover = silent.map(|(version, _)| version.clone());
                let first = Generation::FIRST;
                let next = match &found {
                    None => Record::enrolled(home, &node.replica, first, true),
                    Some(record) => {
                        let version = version.as_deref().unwrap();
                        let Some(right) = record.right(&node.replica, version) else {
                            continue;
                        };
                        taken += u32::from(right == Right::TakesOver);
                        let generation = record.generation.next().unwrap();
                        record.opened(&node.replica, generation)
                    }
                };
                let generation = next.generation.get();
                let read = found.unwrap_or_else(|| next.clone());
                let mut held = Held::new(node.bucket.clone(), read, version);
                if let Ok(began) = held.write(next, now) {
                    assert!(generation > greatest, "{seed}: a generation again");
                    (greatest, had) = (generation, had + 1);
                    node.has = Some((held, Standing::new(began)));
                }
            }
            // It writes its claim again, as often as not in vain.
            0..7 => {
                if let Some((held, standing)) = &mut node.has {
                    match held.write(held.record.clone(), now) {
                        Ok(began) => standing.written(now, began, true),
                        Err(Unwritten::Unsettled) => {}
                        Err(Unwritten::Lost) => standing.loses(LeaseLost::Claimed),
                        Err(Unwritten::TooLarge) => panic!("the claim has no runs"),
                    }
                    if standing.holds(now).is_err() {
                        node.has = None;
                    }
                }
            }
            // It is killed.
            7 if roll(4) == 0 => node.has = None,
            _ => now += [1_000, 2_500, 5_000, 7_000][roll(4) as usize],
        }
        if roll(3) == 0 {
            storage.lands();
        }
        // Each looks at the claim now and then, by its own clock.
        for node in &mut nodes {
            let version = storage.version("claim");
            if node.seen.as_ref().map(|(version, _)| version) != version.as_ref() {
                node.seen = version.map(|version| (version, now));
            }
        }
        let holds = |node: &Node| {
            let standing = node.has.as_ref().map(|(_, standing)| standing);
            standing.is_some_and(|standing| standing.holds(now).is_ok())
        };
        both |= nodes.iter().all(holds);
    }
    (had, taken, both)
}

/// Whatever is lost, unheard of or late, there is no moment at which two nodes
/// have one home.
#[cfg(feature = "testkit")]
#[test]
fn no_history_has_two_nodes_have_the_home_at_once() {
    const MARGIN: u64 = 5_000;
    let run = |waits: u64| {
        let next = AtomicU64::new(1);
        let runs = || {
            let (mut had, mut taken, mut both) = (0, 0, Vec::new());
            loop {
                let seed = next.fetch_add(1, Ordering::Relaxed);
                if seed > 600 {
                    return (had, taken, both);
                }
                let came = history(seed, waits);
                (had, taken) = (had + came.0, taken + came.1);
                both.extend(came.2.then_some(seed));
            }
        };
        thread::scope(|scope| {
            let all: Vec<_> = (0..8).map(|_| scope.spawn(runs)).collect();
            let all = all.into_iter().map(|one| one.join().unwrap());
            all.fold((0, 0, Vec::new()), |(had, taken, mut both), one| {
                both.extend(one.2);
                (had + one.0, taken + one.1, both)
            })
        })
    };
    let (had, taken, both) = run(DEADLINE_MS + MARGIN);
    assert_eq!(both, [] as [u64; 0]);
    assert!(had > 800 && taken > 150, "{had}, {taken}");
    // The control: one that waits less than the other goes on for.
    let (.., both) = run(DEADLINE_MS / 2);
    assert!(!both.is_empty());
}
