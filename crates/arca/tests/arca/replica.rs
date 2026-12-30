// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home that is kept in object storage as well: that what is acknowledged
//! is there, that nobody commits once another node may have the home, and
//! that whoever has it next has all of it.

use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::time::{Duration, Instant};

use arca::testkit::{Fault, Point, Storage, committed, is_shipped, is_there};
use arca::{BlobRef, FileStanding, HolderId, LeaseLost, OpenError, Replica};
use prima::Mark;
use prima::digest::Digest;
use prima::json::{self, Value as Json};

use super::crash::{self, Case, Unlimited};
use super::*;

/// Many times what anything here needs.
const LONG: Duration = Duration::from_secs(20);
/// How long a home has that is not acknowledged.
const DEADLINE: u64 = 15_000;

/// Object storage with nothing in it.
fn storage() -> Storage {
    static MADE: AtomicU64 = AtomicU64::new(0);
    // The path of a socket is short.
    let name = format!(
        "arca-{}-{}",
        std::process::id(),
        MADE.fetch_add(1, Ordering::Relaxed)
    );
    let socket = std::env::temp_dir().join(name);
    let _ = std::fs::remove_file(&socket);
    Storage::at(&socket)
}

fn opened(folder: &Path, clock: &Clock, replica: &Replica) -> Result<Opening, OpenError> {
    testkit::opening_claimed(folder, None, DOMAINS, clock, replica)
}

/// A new home that is kept there, in which `ids` are admitted.
async fn kept(folder: &Path, clock: &Clock, replica: &Replica) -> Opening {
    admitted(opened(folder, clock, replica).unwrap()).await
}

async fn adds(store: &Store, number: i64) -> Result<(), StoreError> {
    let body = format!("note {number}");
    let done = store.write(Lane::Normal, move |tx| {
        let grant = testkit::athanor(tx, ids().0);
        add(&tx.athanor(&grant), number, &body)
    });
    done.await
}

async fn there(store: &Store) -> Vec<i64> {
    let read = store.read(|tx| notes(&tx.athanor(&testkit::athanor(tx, ids().0))));
    read.await.unwrap()
}

/// The keys that the blob was put at, in their order: it is under another each
/// time.
fn keys_of(storage: &Storage, blob: &BlobRef) -> Vec<String> {
    let place = format!("blobs/{}/{}/", blob.scope, blob.digest.hex());
    let mut keys = storage.keys();
    keys.retain(|key| key.starts_with(&place));
    keys
}

/// Has a note hold `bytes` as a blob.
async fn attaches(store: &Store, number: i64, bytes: &[u8]) -> Result<BlobRef, Refusal> {
    let blobs = store.blobs(Arc::new(Unlimited));
    let charge = blobs.charge(ids().0, bytes.len() as u64).await?;
    let staged = blobs
        .stage(athanor_scope(), &charge, bytes.to_vec())
        .await?;
    let blob = staged.blob();
    let done = store.write(Lane::Normal, move |tx| {
        let grant = testkit::athanor(tx, ids().0);
        let rows = tx.athanor(&grant);
        rows.publish_blob(staged, HolderId(number.to_string()), charge)?;
        let row = [
            ("seq", Value::Integer(number)),
            ("body", Value::Text("kept")),
            ("body_blob", Value::Text(&blob.digest.to_string())),
            ("holder", Value::Text(&number.to_string())),
        ];
        rows.run(ATTACH, row).map(drop)
    });
    done.await?;
    Ok(blob)
}

/// Waits for what comes by itself.
fn eventually(what: &str, mut is_so: impl FnMut() -> bool) {
    let began = Instant::now();
    while !is_so() {
        assert!(began.elapsed() < LONG, "{what} never comes");
        std::thread::sleep(Duration::from_millis(1));
    }
}

fn record(storage: &Storage) -> Json {
    json::read(&storage.get("claim").expect("there is a claim")).unwrap()
}

fn has_base(storage: &Storage) -> bool {
    storage.get("claim").is_some() && record(storage).get("base").is_some()
}

/// Ends an opening as a kill does: nothing of it is let go of.
async fn killed(opening: Opening) {
    let mut closed = std::pin::pin!(testkit::closed(&opening.store));
    drop(opening);
    soon(closed.as_mut()).await;
}

/// Another node's home, or the same one's whose disk is gone: what the
/// storage has, in a folder of its own.
fn pulled(storage: &Storage, clock: &Clock) -> (Folder, Opening) {
    let folder = Folder::new();
    let opening = opened(&folder, clock, &storage.replica("node-a"));
    (folder, opening.unwrap())
}

#[tokio::test]
async fn what_was_acknowledged_is_there_for_whoever_has_no_file() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let opening = kept(&folder, &clock, &storage.replica("node-a")).await;
    assert_eq!(opening.standing, FileStanding::Fresh);
    let blob = attaches(&opening.store, 1, b"the bytes of 1")
        .await
        .unwrap();
    for number in 2..20 {
        adds(&opening.store, number).await.unwrap();
    }
    eventually("a copy", || has_base(&storage));
    adds(&opening.store, 20).await.unwrap();
    assert!(is_shipped(&opening.store, LONG));
    // It ends without a word, and its lease stands by the row in the file.
    let generation = opening.store.generation();
    killed(opening).await;
    clock.start_again();

    let (_folder, next) = pulled(&storage, &clock);
    assert_eq!(next.standing, FileStanding::Continued);
    assert!(next.store.generation() > generation);
    assert_eq!(there(&next.store).await, (1..=20).collect::<Vec<_>>());
    let blobs = next.store.blobs(Arc::new(Unlimited));
    assert_eq!(blobs.read(&blob).await.unwrap(), b"the bytes of 1");
    // It goes on from there, with the same log.
    adds(&next.store, 21).await.unwrap();
    next.lease.release().await.unwrap();
    let closed = record(&storage);
    assert_eq!(closed.get("open").and_then(Json::as_bool), Some(false));
    assert_eq!(closed.get("runs").and_then(Json::as_list).unwrap().len(), 2);
    let (_folder, last) = pulled(&storage, &clock);
    assert_eq!(there(&last.store).await, (1..=21).collect::<Vec<_>>());
    last.lease.release().await.unwrap();
}

/// The claim is written again and again while a commit waits, and gives it no
/// more time: fifteen seconds after it was made nobody commits or reads here,
/// since another node may by then be about to.
#[tokio::test]
async fn a_claim_that_beats_gives_an_unshipped_commit_no_more_time() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let mut opening = kept(&folder, &clock, &storage.replica("node-a")).await;
    eventually("a copy", || has_base(&storage));
    assert!(is_shipped(&opening.store, LONG));
    // The log is not taken any more, and all else is.
    storage.fails(|asked| match (&*asked.op, asked.key.starts_with("log/")) {
        ("put", true) => Fault::Lost,
        _ => Fault::None,
    });
    let beats = || {
        let version = storage.version("claim");
        eventually("a beat", || storage.version("claim") != version);
        let version = storage.version("claim");
        eventually("another", || storage.version("claim") != version);
    };
    // While nothing is committed it goes on for ever by its beats.
    for _ in 0..10 {
        clock.pass_ms(5_000);
        opening.lease.renew().await.unwrap();
        beats();
    }
    adds(&opening.store, 1).await.unwrap();
    for _ in 0..2 {
        clock.pass_ms(5_000);
        opening.lease.renew().await.unwrap();
        // It is written while the commit waits: none of it stands still.
        beats();
    }
    clock.pass_ms(4_999);
    adds(&opening.store, 2).await.unwrap();
    beats();
    assert!(!is_shipped(&opening.store, Duration::ZERO));
    clock.pass_ms(1);
    assert_eq!(adds(&opening.store, 3).await, Err(StoreError::NotOwner));
    let read = opening.store.read(|_| Ok::<_, StoreError>(()));
    assert_eq!(read.await, Err(StoreError::NotOwner));
    assert_eq!(opening.lease.renew().await, Err(LeaseLost::Unshipped));
    // It is so for good, though the storage takes everything again.
    storage.fails(|_| Fault::None);
    std::thread::sleep(Duration::from_millis(50));
    assert_eq!(adds(&opening.store, 4).await, Err(StoreError::NotOwner));
    killed(opening).await;

    // Whoever opens it here again has what was committed, and sends it.
    let next = opened(&folder, &clock, &storage.replica("node-a")).unwrap();
    assert_eq!(there(&next.store).await, [1, 2]);
    next.lease.release().await.unwrap();
    let (_folder, last) = pulled(&storage, &clock);
    assert_eq!(there(&last.store).await, [1, 2]);
}

/// The same without a claim that beats, while nothing is committed at all.
#[tokio::test]
async fn a_home_whose_claim_cannot_be_written_stops_in_time() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let mut opening = kept(&folder, &clock, &storage.replica("node-a")).await;
    assert!(is_shipped(&opening.store, LONG));
    storage.fails(|_| Fault::Lost);
    std::thread::sleep(Duration::from_millis(50));
    for _ in 0..2 {
        clock.pass_ms(5_000);
        opening.lease.renew().await.unwrap();
    }
    clock.pass_ms(DEADLINE - 10_000);
    assert_eq!(opening.lease.renew().await, Err(LeaseLost::Unshipped));
    let read = opening.store.read(|_| Ok::<_, StoreError>(()));
    assert_eq!(read.await, Err(StoreError::NotOwner));
}

/// A copy takes as long as it takes: the claim is written meanwhile, what is
/// committed is acknowledged, and nobody loses the home for it. Nor is the
/// home another's for want of it, who has the copy before.
#[tokio::test]
async fn a_slow_copy_holds_up_nothing() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = Replica {
        standby: Some("node-b".to_owned()),
        ..storage.replica("node-a")
    };
    let mut opening = kept(&folder, &clock, &replica).await;
    eventually("a copy", || has_base(&storage));
    let first = record(&storage).get("base").cloned();
    let (is_let, was_asked) = (
        Arc::new(AtomicBool::new(false)),
        Arc::new(AtomicBool::new(false)),
    );
    let (lets, asked_for) = (is_let.clone(), was_asked.clone());
    storage.fails(move |asked| {
        if asked.op == "put" && asked.key.starts_with("base/") {
            asked_for.store(true, Ordering::SeqCst);
            while !lets.load(Ordering::SeqCst) {
                std::thread::sleep(Duration::from_millis(1));
            }
        }
        Fault::None
    });
    // It is due by its age, and is begun.
    let week = 7 * 24 * 60 * 60 * 1_000;
    clock.advance_ms(week);
    adds(&opening.store, 1).await.unwrap();
    eventually("a second copy", || was_asked.load(Ordering::SeqCst));
    for number in 2..14 {
        clock.pass_ms(5_000);
        opening.lease.renew().await.unwrap();
        adds(&opening.store, number).await.unwrap();
        assert!(is_shipped(&opening.store, LONG), "{number}");
        assert_eq!(record(&storage).get("base"), first.as_ref());
    }
    // Its node is gone in the middle of it, and the other takes over by the
    // copy before.
    let taken = Replica {
        takeover: storage.version("claim"),
        ..storage.replica("node-b")
    };
    storage.fails(|_| Fault::None);
    let elsewhere = Folder::new();
    // The one that is alive has written its claim since.
    eventually("a beat", || storage.version("claim") != taken.takeover);
    assert_eq!(
        opened(&elsewhere, &clock, &taken).err(),
        Some(OpenError::Elsewhere)
    );
    is_let.store(true, Ordering::SeqCst);
    eventually("the second copy", || {
        record(&storage).get("base") != first.as_ref() && has_base(&storage)
    });
    assert!(is_shipped(&opening.store, LONG));
    killed(opening).await;
    let taken = Replica {
        takeover: storage.version("claim"),
        ..storage.replica("node-b")
    };
    let next = opened(&elsewhere, &clock, &taken).unwrap();
    assert_eq!(there(&next.store).await, (1..14).collect::<Vec<_>>());
    next.lease.release().await.unwrap();
    // The one before is no more the home's, whatever it has.
    assert_eq!(
        opened(&folder, &clock, &replica).err(),
        Some(OpenError::Elsewhere)
    );
}

/// A node that dies while a copy is made leaves the one before, by which the
/// next has the home.
#[tokio::test]
async fn a_copy_that_was_never_whole_keeps_nobody_from_the_home() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = Replica {
        standby: Some("node-b".to_owned()),
        ..storage.replica("node-a")
    };
    let opening = kept(&folder, &clock, &replica).await;
    eventually("a copy", || has_base(&storage));
    storage.fails(
        |asked| match asked.op == "put" && asked.key.starts_with("base/") {
            true => Fault::Lost,
            false => Fault::None,
        },
    );
    clock.advance_ms(7 * 24 * 60 * 60 * 1_000);
    adds(&opening.store, 1).await.unwrap();
    let tried = |storage: &Storage| {
        let asked = storage.asked();
        asked
            .iter()
            .rev()
            .take(20)
            .any(|asked| asked.op == "put" && asked.key.starts_with("base/"))
    };
    eventually("a second copy", || tried(&storage));
    assert!(is_shipped(&opening.store, LONG));
    killed(opening).await;
    let taken = Replica {
        takeover: storage.version("claim"),
        ..storage.replica("node-b")
    };
    let elsewhere = Folder::new();
    let next = opened(&elsewhere, &clock, &taken).unwrap();
    assert_eq!(there(&next.store).await, [1]);
}

/// Of two nodes one has the home: the other is told so by the claim before it
/// commits once more, and reads nothing of it either.
#[tokio::test]
async fn a_home_that_was_taken_over_is_lost_to_its_node_at_once() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = Replica {
        standby: Some("node-b".to_owned()),
        ..storage.replica("node-a")
    };
    let mut opening = kept(&folder, &clock, &replica).await;
    adds(&opening.store, 1).await.unwrap();
    eventually("a copy", || has_base(&storage));
    assert!(is_shipped(&opening.store, LONG));
    // The first hears nothing of the storage for a while, and the other does.
    let silent = Arc::new(AtomicBool::new(true));
    let is_silent = silent.clone();
    storage.fails(move |_| match is_silent.load(Ordering::SeqCst) {
        true => Fault::Lost,
        false => Fault::None,
    });
    std::thread::sleep(Duration::from_millis(50));
    adds(&opening.store, 2).await.unwrap();
    // A second relay, of the same storage.
    let other =
        storage.beside(&std::env::temp_dir().join(format!("arca-b-{}", std::process::id())));
    let taken = Replica {
        takeover: storage.version("claim"),
        standby: None,
        ..other.replica("node-b")
    };
    let elsewhere = Folder::new();
    let next = opened(&elsewhere, &clock, &taken).unwrap();
    assert_eq!(there(&next.store).await, [1]);
    adds(&next.store, 3).await.unwrap();
    assert!(is_shipped(&next.store, LONG));
    silent.store(false, Ordering::SeqCst);
    let read = || opening.store.read(|_| Ok::<_, StoreError>(()));
    let began = Instant::now();
    while read().await.is_ok() {
        assert!(began.elapsed() < LONG, "it never hears of it");
    }
    assert_eq!(adds(&opening.store, 4).await, Err(StoreError::NotOwner));
    assert_eq!(opening.lease.renew().await, Err(LeaseLost::Claimed));
    // What it sent since is of no home: the next has none of it.
    next.lease.release().await.unwrap();
    let another = Folder::new();
    let last = opened(&another, &clock, &other.replica("node-b")).unwrap();
    assert_eq!(there(&last.store).await, [1, 3]);
}

/// Nobody knows of a write whether it is done, again and again. It is once,
/// and the home goes on.
#[tokio::test]
async fn a_write_nobody_heard_of_is_settled_and_done_once() {
    for fault in [Fault::Unheard, Fault::Lost] {
        let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
        let turns = AtomicU64::new(0);
        storage.fails(move |asked| {
            if asked.op == "get" {
                return Fault::None;
            }
            // Of three writes one is answered, and which is anybody's guess: in
            // turns it could be the same one's that never is.
            let turn = turns.fetch_add(1, Ordering::SeqCst) + 1;
            match (turn.wrapping_mul(0x9e37_79b9_7f4a_7c15) >> 33) % 3 {
                0 => Fault::None,
                _ => fault,
            }
        });
        let opening = kept(&folder, &clock, &storage.replica("node-a")).await;
        for number in 1..12 {
            let attached = attaches(&opening.store, number, &number.to_be_bytes()).await;
            if attached.is_err() {
                adds(&opening.store, number).await.unwrap();
            }
        }
        assert!(is_shipped(&opening.store, LONG));
        eventually("a copy", || has_base(&storage));
        opening.lease.release().await.unwrap();
        storage.fails(|_| Fault::None);
        let (folder, next) = pulled(&storage, &clock);
        assert_eq!(there(&next.store).await, (1..12).collect::<Vec<_>>());
        next.lease.release().await.unwrap();
        testkit::check_in(&folder, DOMAINS, &clock).unwrap();
    }
}

/// Two write at once while the journal is folded again and again, SQLite
/// begins it anew each time, and the home is killed in the middle of it. What
/// the storage has is a file that was, with all that was acknowledged.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_journal_that_is_folded_and_begun_anew_is_sent_whole() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let opening = kept(&folder, &clock, &storage.replica("node-a")).await;
    let store = opening.store.clone();
    let fills = tokio::spawn(async move {
        for number in 1_000.. {
            // A few of them are a long journal.
            let body = format!("{number} ").repeat(100_000);
            let done = store.write(Lane::Normal, move |tx| {
                let grant = testkit::athanor(tx, ids().0);
                let rows = tx.athanor(&grant);
                add(&rows, number, &body)?;
                rows.run(DROP, seq(number - 3)).map(drop)
            });
            if done.await.is_err() {
                break;
            }
        }
    });
    let journal = folder.join("home.db-wal");
    let salts = || {
        let (mut head, journal) = ([0; 32], std::fs::File::open(&journal).ok()?);
        std::io::Read::read_exact(&mut { journal }, &mut head).ok()?;
        Some(head[16..24].to_vec())
    };
    let (mut begun, mut last) = (0, None);
    let mut surely = 0;
    for number in 1.. {
        adds(&opening.store, number).await.unwrap();
        if number % 4 == 0 && is_shipped(&opening.store, LONG) {
            surely = number;
        }
        let now = salts();
        if now.is_some() && now != last {
            (begun, last) = (begun + 1, now);
        }
        if begun == 5 && has_base(&storage) {
            break;
        }
    }
    let (_, closed) = (drop(opening.lease), testkit::closed(&opening.store));
    // The home is gone while the other is at it still.
    storage.fails(|_| Fault::Lost);
    drop(opening.store);
    fills.abort();
    let _ = fills.await;
    soon(closed).await;
    storage.fails(|_| Fault::None);

    let (elsewhere, next) = pulled(&storage, &clock);
    let has = there(&next.store).await;
    let ticks: Vec<_> = has
        .iter()
        .copied()
        .filter(|number| *number < 1_000)
        .collect();
    // Each of them in its turn, with none left out before the last.
    assert_eq!(ticks, (1..=ticks.len() as i64).collect::<Vec<_>>());
    assert!(ticks.len() as i64 >= surely, "{} of {surely}", ticks.len());
    next.lease.release().await.unwrap();
    testkit::check_in(&elsewhere, DOMAINS, &clock).unwrap();
}

/// A home that nobody writes to renews its lease for as long as it is open,
/// and its journal grows by that alone. It is folded all the same.
#[tokio::test]
async fn a_journal_that_grows_by_its_lease_alone_is_folded() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let mut opening = kept(&folder, &clock, &storage.replica("node-a")).await;
    eventually("a copy", || has_base(&storage));
    assert!(is_shipped(&opening.store, LONG));
    let length = || {
        folder
            .join("home.db-wal")
            .metadata()
            .map_or(0, |it| it.len())
    };
    let long = 4 * 1024 * 1024;
    // Nearly as long as one that is folded.
    let write = opening.store.write(Lane::Normal, move |tx| {
        let grant = testkit::athanor(tx, ids().0);
        add(&tx.athanor(&grant), 1, &"x".repeat(3_900_000))
    });
    write.await.unwrap();
    assert!(is_shipped(&opening.store, LONG));
    let mut renewed = 0;
    while length() < long {
        opening.lease.renew().await.unwrap();
        renewed += 1;
        assert!(renewed < 200, "it does not grow: {}", length());
    }
    eventually("a fold", || length() < long);
    assert_eq!(there(&opening.store).await, [1]);
}

/// A home that is killed goes on with the same log and no new copy: what it
/// had not sent is in its journal.
#[tokio::test]
async fn a_home_that_was_killed_goes_on_without_a_copy() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = storage.replica("node-a");
    let opening = kept(&folder, &clock, &replica).await;
    adds(&opening.store, 1).await.unwrap();
    eventually("a copy", || has_base(&storage));
    assert!(is_shipped(&opening.store, LONG));
    let base = record(&storage).get("base").cloned();
    storage.fails(|_| Fault::Lost);
    for number in 2..6 {
        adds(&opening.store, number).await.unwrap();
    }
    killed(opening).await;
    storage.fails(|_| Fault::None);
    for number in 6..9 {
        let next = opened(&folder, &clock, &replica).unwrap();
        assert_eq!(there(&next.store).await, (1..number).collect::<Vec<_>>());
        adds(&next.store, number).await.unwrap();
        assert!(is_shipped(&next.store, LONG));
        assert_eq!(record(&storage).get("base"), base.as_ref());
        killed(next).await;
    }
    let (_folder, last) = pulled(&storage, &clock);
    assert_eq!(there(&last.store).await, (1..9).collect::<Vec<_>>());
}

/// A home is killed as it writes its claim, and opened again before that lands.
/// It is this node's still: what is there by then is looked at anew, with all
/// that it acknowledges, and is not taken for another node's.
#[tokio::test]
async fn a_claim_that_a_killed_opening_wrote_last_is_this_nodes_own() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = storage.replica("node-a");
    let opening = kept(&folder, &clock, &replica).await;
    eventually("a copy", || has_base(&storage));
    assert!(is_shipped(&opening.store, LONG));
    // From here on each write of the claim is late.
    let is_claim = |asked: &testkit::Asked| asked.op == "put" && asked.key == "claim";
    storage.fails(move |asked| match is_claim(asked) {
        true => Fault::Late,
        false => Fault::None,
    });
    adds(&opening.store, 1).await.unwrap();
    let before = storage.asked().len();
    eventually("a late one", || {
        let asked = storage.asked();
        asked[before..]
            .iter()
            .filter(|asked| is_claim(asked))
            .count()
            > 2
    });
    killed(opening).await;
    let was = record(&storage);
    // They land between the next one's look and its own write.
    let (lands, landed) = (storage.clone(), AtomicBool::new(false));
    storage.fails(move |asked| {
        if is_claim(asked) && !landed.swap(true, Ordering::SeqCst) {
            lands.lands();
        }
        Fault::None
    });
    let next = opened(&folder, &clock, &replica).unwrap();
    assert_eq!(there(&next.store).await, [1]);
    adds(&next.store, 2).await.unwrap();
    assert!(is_shipped(&next.store, LONG));
    let now = record(&storage);
    let seq = |record: &Json| record.get("at").and_then(|at| at.get("seq")?.as_integer());
    assert!(seq(&now) > seq(&was));
    killed(next).await;
    let (_folder, last) = pulled(&storage, &clock);
    assert_eq!(there(&last.store).await, [1, 2]);
}

/// Something is stuck on its way as the home closes, and more was committed
/// behind it. The home is closed once all of that is there, and not once the
/// first of it is: the claim says so then, and so does the answer.
#[tokio::test]
async fn a_home_that_closes_with_something_stuck_sends_what_came_after_it_too() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = storage.replica("node-a");
    let opening = kept(&folder, &clock, &replica).await;
    eventually("a copy", || has_base(&storage));
    assert!(is_shipped(&opening.store, LONG));
    let of_the_log = |asked: &testkit::Asked| asked.op == "put" && asked.key.starts_with("log/");
    storage.fails(move |asked| match of_the_log(asked) {
        true => Fault::Lost,
        false => Fault::None,
    });
    let before = storage.asked().len();
    adds(&opening.store, 1).await.unwrap();
    eventually("it is stuck", || {
        storage.asked()[before..].iter().any(of_the_log)
    });
    adds(&opening.store, 2).await.unwrap();
    let heals = storage.clone();
    let healed = tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(50)).await;
        // From here on every second write of the claim is lost, the last of
        // them too: it is written again as the last, and not as one before.
        let turns = AtomicU64::new(0);
        heals.fails(move |asked| {
            let is_claim = asked.op == "put" && asked.key == "claim";
            match is_claim && turns.fetch_add(1, Ordering::SeqCst) % 2 == 1 {
                true => Fault::Lost,
                false => Fault::None,
            }
        });
    });
    opening.lease.release().await.unwrap();
    healed.await.unwrap();
    let closed = record(&storage);
    assert_eq!(closed.get("open").and_then(Json::as_bool), Some(false));
    let (_folder, next) = pulled(&storage, &clock);
    assert_eq!(there(&next.store).await, [1, 2]);
}

/// Whoever opens it without its claim would have it beside another node.
#[tokio::test]
async fn a_home_that_was_claimed_once_opens_in_no_other_way() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = storage.replica("node-a");
    let opening = kept(&folder, &clock, &replica).await;
    adds(&opening.store, 1).await.unwrap();
    opening.lease.release().await.unwrap();
    let before = std::fs::read(folder.join("home.db")).unwrap();
    let without = testkit::opening_in(&folder, None, DOMAINS, &clock);
    assert_eq!(without.err(), Some(OpenError::Unclaimed));
    let aside = testkit::opening_aside(&folder, DOMAINS, &clock);
    assert_eq!(aside.err(), Some(OpenError::Unclaimed));
    // Nor by a claim that is another's, that nobody answers for, or that is
    // gone.
    let other = storage.replica("node-b");
    let aside = testkit::opening_claimed_aside(&folder, None, DOMAINS, &clock, &other);
    assert_eq!(aside.err(), Some(OpenError::Elsewhere));
    let claim = storage.get("claim").unwrap();
    storage.delete("claim");
    assert_eq!(
        opened(&folder, &clock, &replica).err(),
        Some(OpenError::Unrestorable)
    );
    storage.put("claim", b"{}");
    assert_eq!(
        opened(&folder, &clock, &replica).err(),
        Some(OpenError::Unrestorable)
    );
    storage.put("claim", &claim);
    // Nothing of it was changed by any of that.
    assert_eq!(std::fs::read(folder.join("home.db")).unwrap(), before);
    let last = opened(&folder, &clock, &replica).unwrap();
    assert_eq!(there(&last.store).await, [1]);
}

/// What is changed in a home that is aside is of its one history: it is
/// claimed for that, and whoever opens it next anywhere has it.
#[tokio::test]
async fn what_is_changed_aside_is_claimed_and_sent() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = storage.replica("node-a");
    let opening = kept(&folder, &clock, &replica).await;
    eventually("a copy", || has_base(&storage));
    let generation = opening.store.generation();
    opening.lease.release().await.unwrap();
    let aside = testkit::opening_claimed_aside(&folder, None, DOMAINS, &clock, &replica).unwrap();
    assert!(aside.store.generation() > generation);
    adds(&aside.store, 1).await.unwrap();
    aside.lease.release().await.unwrap();
    let (_folder, next) = pulled(&storage, &clock);
    assert_eq!(there(&next.store).await, [1]);
}

/// A file that has less than was acknowledged is refused, with nothing
/// written: by the claim alone, whatever its teller says.
#[tokio::test]
async fn a_file_that_was_put_back_without_a_word_is_refused() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = storage.replica("node-a");
    let opening = kept(&folder, &clock, &replica).await;
    adds(&opening.store, 1).await.unwrap();
    eventually("a copy", || has_base(&storage));
    opening.lease.release().await.unwrap();
    let old = std::fs::read(folder.join("home.db")).unwrap();
    let opening = opened(&folder, &clock, &replica).unwrap();
    adds(&opening.store, 2).await.unwrap();
    opening.lease.release().await.unwrap();
    written(&folder.join("home.db"), &old);
    let version = storage.version("claim");
    assert_eq!(
        opened(&folder, &clock, &replica).err(),
        Some(OpenError::Behind)
    );
    assert_eq!(std::fs::read(folder.join("home.db")).unwrap(), old);
    assert_eq!(storage.version("claim"), version);

    // One that says so is another history, and has a copy of its own first.
    let base = record(&storage).get("base").cloned();
    testkit::declare_restore_in(&folder, DOMAINS, &clock).unwrap();
    let opening = opened(&folder, &clock, &replica).unwrap();
    assert!(matches!(opening.standing, FileStanding::RestoreDeclared(_)));
    adds(&opening.store, 3).await.unwrap();
    eventually("a copy of it", || {
        has_base(&storage) && record(&storage).get("base") != base.as_ref()
    });
    killed(opening).await;
    let (_folder, next) = pulled(&storage, &clock);
    assert_eq!(there(&next.store).await, [1, 3]);
}

/// The home's files in `folder` as they are now, and how to put them back.
struct Was(Vec<(&'static str, Option<Vec<u8>>)>);

impl Was {
    fn of(folder: &Path) -> Self {
        let files = ["home.db", "home.db-wal"];
        Self(
            files
                .map(|it| (it, std::fs::read(folder.join(it)).ok()))
                .into(),
        )
    }

    fn is_put_back(&self, folder: &Path) {
        let _ = std::fs::remove_file(folder.join("home.db-shm"));
        for (name, was) in &self.0 {
            let _ = std::fs::remove_file(folder.join(name));
            if let Some(was) = was {
                written(&folder.join(name), was);
            }
        }
    }
}

/// Has no more of the log be taken.
fn takes_no_log(storage: &Storage) {
    storage.fails(
        |asked| match asked.op == "put" && asked.key.starts_with("log/") {
            true => Fault::Lost,
            false => Fault::None,
        },
    );
}

/// Two commits of one opening are told from each other: a file that has the
/// first alone is refused once both were acknowledged, and the second is not
/// lost by it.
#[tokio::test]
async fn a_file_that_was_put_back_within_one_opening_is_refused() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = storage.replica("node-a");
    let opening = kept(&folder, &clock, &replica).await;
    eventually("a copy", || has_base(&storage));
    adds(&opening.store, 1).await.unwrap();
    assert!(is_shipped(&opening.store, LONG));
    let was = Was::of(&folder);
    adds(&opening.store, 2).await.unwrap();
    assert!(is_shipped(&opening.store, LONG));
    killed(opening).await;
    let is = Was::of(&folder);
    let version = storage.version("claim");
    was.is_put_back(&folder);
    assert_eq!(
        opened(&folder, &clock, &replica).err(),
        Some(OpenError::Behind)
    );
    assert_eq!(storage.version("claim"), version);
    // The control: as it was left it is as far as that.
    is.is_put_back(&folder);
    let next = opened(&folder, &clock, &replica).unwrap();
    assert_eq!(there(&next.store).await, [1, 2]);
    killed(next).await;
    let (_folder, last) = pulled(&storage, &clock);
    assert_eq!(there(&last.store).await, [1, 2]);
}

/// The storage says of a segment that something is there already. That is taken
/// for the segment only where it is.
#[tokio::test]
async fn a_segment_is_acknowledged_once_it_is_what_is_there() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let opening = kept(&folder, &clock, &storage.replica("node-a")).await;
    eventually("a copy", || has_base(&storage));
    assert!(is_shipped(&opening.store, LONG));
    let at = || record(&storage).get("at").cloned();
    let (seq, was) = (
        at().unwrap().get("seq").unwrap().as_integer().unwrap(),
        at(),
    );
    let generation = opening.store.generation().get();
    let next = format!("log/{generation:016x}/{:016x}", seq + 1);
    // Something else is there, and then nothing, though it is said that there is.
    storage.put(&next, b"another's");
    adds(&opening.store, 1).await.unwrap();
    assert!(!is_shipped(&opening.store, Duration::from_millis(200)));
    assert_eq!(at(), was);
    storage.fails(
        |asked| match asked.op == "put" && asked.key.starts_with("log/") {
            true => Fault::Unmet,
            false => Fault::None,
        },
    );
    // One that was on its way by then is over once the next is asked.
    let before = storage.asked().len();
    eventually("the next try", || {
        let asked = storage.asked();
        let is_put = |it: &testkit::Asked| it.op == "put" && it.key == next;
        asked[before..].iter().any(is_put)
    });
    storage.delete(&next);
    assert!(!is_shipped(&opening.store, Duration::from_millis(200)));
    assert_eq!((at(), storage.get(&next)), (was, None));
    storage.fails(|_| Fault::None);
    assert!(is_shipped(&opening.store, LONG));
    killed(opening).await;
    let (_folder, next) = pulled(&storage, &clock);
    assert_eq!(there(&next.store).await, [1]);
}

/// A disk changes the end of the journal before it was sent. SQLite's rule for
/// a journal after a crash has it end earlier; what was committed after that is
/// not taken for sent, and the opening ends.
#[tokio::test]
async fn a_commit_that_the_disk_changed_is_not_taken_for_sent() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = storage.replica("node-a");
    let mut opening = kept(&folder, &clock, &replica).await;
    eventually("a copy", || has_base(&storage));
    assert!(is_shipped(&opening.store, LONG));
    takes_no_log(&storage);
    let before = storage.asked().len();
    adds(&opening.store, 1).await.unwrap();
    // While storage drops puts for the first commit, the shipper keeps it
    // pending and reads no more.
    eventually("the first", || {
        let asked = storage.asked();
        asked[before..]
            .iter()
            .any(|it| it.op == "put" && it.key.starts_with("log/"))
    });
    adds(&opening.store, 2).await.unwrap();
    // A checkpoint can leave stale frames past the last commit. Change a
    // byte in the second note's page so that frame's checksum no longer fits.
    let path = folder.join("home.db-wal");
    let file = std::fs::File::options().write(true).open(&path).unwrap();
    let journal = std::fs::read(&path).unwrap();
    let note = b"note 2";
    let at = journal
        .windows(note.len())
        .rposition(|it| it == note)
        .expect("the WAL holds the second note");
    std::os::unix::fs::FileExt::write_all_at(&file, b"3", (at + note.len() - 1) as u64).unwrap();
    storage.fails(|_| Fault::None);
    let read = || opening.store.read(|_| Ok::<_, StoreError>(()));
    let began = Instant::now();
    while read().await.is_ok() {
        assert!(began.elapsed() < LONG, "it goes on without what it lost");
    }
    assert_eq!(opening.lease.renew().await, Err(LeaseLost::Unshipped));
    assert!(!is_shipped(&opening.store, Duration::ZERO));
    killed(opening).await;
    // The disk lost the second for good, and both sides have the first.
    let next = opened(&folder, &clock, &replica).unwrap();
    assert_eq!(there(&next.store).await, [1]);
    next.lease.release().await.unwrap();
    let (_folder, last) = pulled(&storage, &clock);
    assert_eq!(there(&last.store).await, [1]);
}

/// A disk changes what was committed after it was read, while the storage does
/// not take it. It is sent as it was committed or not at all, however often it
/// is tried.
#[tokio::test]
async fn a_commit_that_the_disk_changes_between_two_tries_is_not_sent() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = storage.replica("node-a");
    let mut opening = kept(&folder, &clock, &replica).await;
    eventually("a copy", || !opening.store.upkeep().unwrap().goes_on);
    assert!(is_shipped(&opening.store, LONG));
    let had = record(&storage).get("at").cloned();
    // One try is held on its way, as it was read before the disk changes it, and
    // is lost once that has. The storage takes every one after.
    let flag = || Arc::new(AtomicBool::new(false));
    let (is_held, is_changed) = (flag(), flag());
    let (holds, changed) = (is_held.clone(), is_changed.clone());
    storage.fails(move |asked| {
        let is_of_the_log = asked.op == "put" && asked.key.starts_with("log/");
        if !is_of_the_log || changed.load(Ordering::SeqCst) {
            return Fault::None;
        }
        holds.store(true, Ordering::SeqCst);
        while !changed.load(Ordering::SeqCst) {
            std::thread::sleep(Duration::from_millis(1));
        }
        Fault::Lost
    });
    adds(&opening.store, 1).await.unwrap();
    eventually("a try", || is_held.load(Ordering::SeqCst));
    // The note as it is in the journal, in a page that SQLite would still take.
    let path = folder.join("home.db-wal");
    let mut journal = std::fs::read(&path).unwrap();
    let note = b"note 1";
    let found = journal.windows(note.len()).rposition(|it| it == note);
    journal[found.unwrap() + 5] = b'7';
    // In its place, and not as another file.
    let file = std::fs::File::options().write(true).open(&path).unwrap();
    std::os::unix::fs::FileExt::write_all_at(&file, &journal, 0).unwrap();
    is_changed.store(true, Ordering::SeqCst);
    let read = || opening.store.read(|_| Ok::<_, StoreError>(()));
    let began = Instant::now();
    while read().await.is_ok() {
        assert!(began.elapsed() < LONG, "it goes on without what it lost");
    }
    assert_eq!(opening.lease.renew().await, Err(LeaseLost::Unshipped));
    assert_eq!(record(&storage).get("at").cloned(), had);
    killed(opening).await;
    let (_folder, next) = pulled(&storage, &clock);
    assert_eq!(there(&next.store).await, [] as [i64; 0]);
}

/// A commit is sent in the last moment, and that it is there is heard of once
/// its time is over, by a claim that was written all along. It is over then,
/// though nobody looked at the clock in between.
#[tokio::test]
async fn an_acknowledgment_that_comes_too_late_is_none() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let mut opening = kept(&folder, &clock, &storage.replica("node-a")).await;
    // First all is taken, then no more of the log, and then that again: from the
    // first of it on no claim is, before it is let.
    const NO_LOG: u64 = 1;
    const LOG: u64 = 2;
    const SENT: u64 = 3;
    let phase = Arc::new(AtomicU64::new(0));
    let flag = || Arc::new(AtomicBool::new(false));
    let (is_let, copies, claims) = (flag(), flag(), flag());
    let (now, shared) = (phase.clone(), [&is_let, &copies, &claims].map(Arc::clone));
    storage.fails(move |asked| {
        let [is_let, copies, claims] = &shared;
        let of = asked.key.split('/').next().unwrap();
        let waits = match (&*asked.op, of, now.load(Ordering::SeqCst)) {
            ("put", "log", NO_LOG) => return Fault::Lost,
            ("put", "log", LOG) => {
                now.store(SENT, Ordering::SeqCst);
                return Fault::None;
            }
            // Whoever makes the copy looks at the clock too, and is stuck.
            ("list", "base", _) => copies,
            ("put", "claim", SENT) => claims,
            _ => return Fault::None,
        };
        waits.store(true, Ordering::SeqCst);
        while !is_let.load(Ordering::SeqCst) {
            std::thread::sleep(Duration::from_millis(1));
        }
        Fault::None
    });
    eventually("the copy", || copies.load(Ordering::SeqCst));
    assert!(is_shipped(&opening.store, LONG));
    phase.store(NO_LOG, Ordering::SeqCst);
    adds(&opening.store, 1).await.unwrap();
    for _ in 0..2 {
        clock.pass_ms(5_000);
        opening.lease.renew().await.unwrap();
        for _ in 0..2 {
            let version = storage.version("claim");
            eventually("a beat", || storage.version("claim") != version);
        }
    }
    clock.pass_ms(4_900);
    let at = || record(&storage).get("at").cloned();
    let had = at();
    phase.store(LOG, Ordering::SeqCst);
    eventually("the claim", || claims.load(Ordering::SeqCst));
    clock.pass_ms(100);
    is_let.store(true, Ordering::SeqCst);
    eventually("the acknowledgment", || at() != had);
    std::thread::sleep(Duration::from_millis(50));
    assert_eq!(adds(&opening.store, 2).await, Err(StoreError::NotOwner));
    assert_eq!(opening.lease.renew().await, Err(LeaseLost::Unshipped));
}

/// A blob that is stored twice is there twice, until the second was there for a
/// day: whoever reads what is there meanwhile may have seen the first alone.
#[tokio::test]
async fn a_blob_that_is_stored_again_stays_once() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = storage.replica("node-a");
    let opening = kept(&folder, &clock, &replica).await;
    eventually("a copy", || !opening.store.upkeep().unwrap().goes_on);
    let blob = attaches(&opening.store, 1, b"the bytes").await.unwrap();
    opening.lease.release().await.unwrap();
    let sweeps = async |storage: &Storage| {
        let opening = opened(&folder, &clock, &replica).unwrap();
        eventually("a sweep", || !opening.store.upkeep().unwrap().goes_on);
        opening.lease.release().await.unwrap();
        keys_of(storage, &blob)
    };
    storage.age(24 * 60 * 60);
    let opening = opened(&folder, &clock, &replica).unwrap();
    attaches(&opening.store, 2, b"the bytes").await.unwrap();
    opening.lease.release().await.unwrap();
    let both = keys_of(&storage, &blob);
    assert_eq!(both.len(), 2);
    assert_eq!(sweeps(&storage).await, both);
    storage.age(24 * 60 * 60);
    assert_eq!(sweeps(&storage).await, both[1..]);
    let (_folder, next) = pulled(&storage, &clock);
    let blobs = next.store.blobs(Arc::new(Unlimited));
    assert_eq!(blobs.read(&blob).await.unwrap(), b"the bytes");
}

/// A home that had something in it was claimed for the first time, and nothing
/// of it was acknowledged before its disk was gone. It is lost, and is not made
/// anew as if it had never been. One that was new as it was claimed is.
#[tokio::test]
async fn a_home_that_lost_its_file_before_a_copy_is_not_made_anew() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = storage.replica("node-a");
    let claimed =
        |folder: &Path, floor| testkit::opening_claimed(folder, floor, DOMAINS, &clock, &replica);
    let opening = admitted(testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap()).await;
    adds(&opening.store, 1).await.unwrap();
    opening.lease.release().await.unwrap();
    takes_no_log(&storage);
    let opening = claimed(&folder, None).unwrap();
    let served = opening.store.generation();
    killed(opening).await;
    assert!(record(&storage).get("at").is_none() && record(&storage).get("fresh").is_none());
    let version = storage.version("claim");
    for floor in [None, Some(Mark::of(served))] {
        let refused = claimed(&Folder::new(), floor);
        assert_eq!(refused.err(), Some(OpenError::Unrestorable), "{floor:?}");
    }
    assert_eq!(storage.version("claim"), version);
    // With its file it goes on.
    storage.fails(|_| Fault::None);
    let next = claimed(&folder, Some(Mark::of(served))).unwrap();
    assert_eq!(there(&next.store).await, [1]);
    drop(next);

    let storage = self::storage();
    let replica = storage.replica("node-a");
    let claimed =
        |folder: &Path, floor| testkit::opening_claimed(folder, floor, DOMAINS, &clock, &replica);
    takes_no_log(&storage);
    let opening = claimed(&Folder::new(), None).unwrap();
    let served = opening.store.generation();
    killed(opening).await;
    assert_eq!(record(&storage).get("fresh"), Some(&Json::Bool(true)));
    // Somebody served it since by its teller's word: then it was not nothing.
    let gone = OpenError::RolledBack {
        row: None,
        floor: Mark::of(served),
    };
    assert_eq!(
        claimed(&Folder::new(), Some(Mark::of(served))).err(),
        Some(gone)
    );
    let next = claimed(&Folder::new(), None).unwrap();
    assert_eq!(next.standing, FileStanding::Fresh);
}

/// What the teller served last is asked of the storage before anything here is
/// written over, and of the file: one that is older is refused, whichever of
/// them was put back, and by whoever has the home aside too. The claim does not
/// rise by it.
#[tokio::test]
async fn neither_the_storage_nor_the_file_may_be_older_than_what_was_served() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = storage.replica("node-a");
    let claimed =
        |folder: &Path, floor| testkit::opening_claimed(folder, floor, DOMAINS, &clock, &replica);
    let first = kept(&folder, &clock, &replica).await;
    adds(&first.store, 1).await.unwrap();
    eventually("a copy", || has_base(&storage));
    first.lease.release().await.unwrap();
    let (old, old_claim) = (Was::of(&folder), storage.get("claim").unwrap());
    // Nothing of the second is acknowledged but that it is there.
    takes_no_log(&storage);
    let second = opened(&folder, &clock, &replica).unwrap();
    adds(&second.store, 2).await.unwrap();
    let served = second.store.generation();
    let floor = Some(Mark::of(served));
    killed(second).await;
    let (file, claim) = (Was::of(&folder), storage.get("claim").unwrap());
    storage.fails(|_| Fault::None);
    let unchanged = |claim: &[u8]| assert_eq!(storage.get("claim").unwrap(), claim);

    // The storage was put back.
    storage.put("claim", &old_claim);
    let rolled_back = |row: u64| {
        Some(OpenError::RolledBack {
            row: prima::Generation::new(row).map(Mark::of),
            floor: Mark::of(served),
        })
    };
    let elsewhere = Folder::new();
    for folder in [&folder, &elsewhere] {
        assert_eq!(claimed(folder, floor).err(), rolled_back(1));
        let aside = testkit::opening_claimed_aside(folder, floor, DOMAINS, &clock, &replica);
        assert_eq!(aside.err(), rolled_back(1));
    }
    assert!(!elsewhere.join("home.db").exists());
    // One that this node is to have in the place of its own is not had either.
    let mut offered = record(&storage).as_object().unwrap().clone();
    offered.insert("offered_to".to_owned(), "node-a".into());
    offered.insert("owner".to_owned(), "node-b".into());
    let offered = json::write(&Json::Object(offered));
    storage.put("claim", offered.as_bytes());
    let own = std::fs::read(folder.join("home.db")).unwrap();
    assert_eq!(claimed(&folder, floor).err(), rolled_back(1));
    assert_eq!(std::fs::read(folder.join("home.db")).unwrap(), own);
    unchanged(offered.as_bytes());

    // The file was, to one that had more than was acknowledged by then.
    storage.put("claim", &claim);
    old.is_put_back(&folder);
    let without = testkit::by_hand;
    without(&folder, "UPDATE leases SET fence = fence + 1");
    assert_eq!(claimed(&folder, floor).err(), rolled_back(1));
    let aside = testkit::opening_claimed_aside(&folder, floor, DOMAINS, &clock, &replica);
    assert_eq!(aside.err(), rolled_back(1));
    unchanged(&claim);
    // One that has what was acknowledged, all of it and no more, is what any
    // node has from the storage, which this one does too. It is an old one all
    // the same if authority was taken away since, and somebody was told of it.
    old.is_put_back(&folder);
    let told = Mark {
        generation: served,
        authority_rev: 1,
    };
    for folder in [&folder, &elsewhere] {
        let refused = claimed(folder, Some(told)).err();
        assert!(matches!(
            refused,
            Some(OpenError::RolledBack { row: Some(row), floor })
                if (row.authority_rev, floor) == (0, told)
        ));
        unchanged(&claim);
    }
    assert!(!elsewhere.join("home.db").exists());
    // Nor is it put in the place of one that has more than it, where this node
    // is to have another's: what is here stays, to the byte.
    file.is_put_back(&folder);
    let mut offered = record(&storage).as_object().unwrap().clone();
    offered.insert("offered_to".to_owned(), "node-a".into());
    offered.insert("owner".to_owned(), "node-b".into());
    let offered = json::write(&Json::Object(offered));
    storage.put("claim", offered.as_bytes());
    let all = || ["home.db", "home.db-wal"].map(|name| std::fs::read(folder.join(name)).ok());
    let had = all();
    assert!(had[0].is_some());
    let refused = claimed(&folder, Some(told)).err();
    assert!(
        matches!(refused, Some(OpenError::RolledBack { floor, .. }) if floor == told),
        "{refused:?}"
    );
    assert!(all() == had, "the file that was here is another");
    unchanged(offered.as_bytes());
    storage.put("claim", &claim);
    old.is_put_back(&folder);
    for folder in [&folder, &elsewhere] {
        let next = claimed(folder, floor).unwrap();
        assert_eq!(there(&next.store).await, [1]);
        killed(next).await;
        // As if it had never been.
        storage.put("claim", &claim);
        for key in storage.keys() {
            if key.starts_with("log/0000000000000003/") {
                storage.delete(&key);
            }
        }
    }
    // The control: the file as it was has the second's too.
    file.is_put_back(&folder);
    let next = claimed(&folder, floor).unwrap();
    assert_eq!(there(&next.store).await, [1, 2]);
}

/// Nobody has a home aside whose restore is declared, and what the storage has
/// of it stays: it is all there is of the home until that has opened.
#[tokio::test]
async fn a_restore_that_is_declared_is_not_claimed_by_whoever_has_the_home_aside() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = storage.replica("node-a");
    let opening = kept(&folder, &clock, &replica).await;
    adds(&opening.store, 1).await.unwrap();
    eventually("a copy", || has_base(&storage));
    opening.lease.release().await.unwrap();
    testkit::declare_restore_in(&folder, DOMAINS, &clock).unwrap();
    let file = std::fs::read(folder.join("home.db")).unwrap();
    let version = storage.version("claim");
    let aside = testkit::opening_claimed_aside(&folder, None, DOMAINS, &clock, &replica);
    assert_eq!(aside.err(), Some(OpenError::RestoreDeclared));
    assert_eq!(storage.version("claim"), version);
    assert_eq!(std::fs::read(folder.join("home.db")).unwrap(), file);
    // Nor where another node has the home to give: what that has would take the
    // place of what was restored. Nobody is even asked.
    let mut offered = record(&storage).as_object().unwrap().clone();
    offered.insert("offered_to".to_owned(), "node-a".into());
    offered.insert("owner".to_owned(), "node-b".into());
    storage.put("claim", json::write(&Json::Object(offered)).as_bytes());
    let (version, asked) = (storage.version("claim"), storage.asked().len());
    let aside = testkit::opening_claimed_aside(&folder, None, DOMAINS, &clock, &replica);
    assert_eq!(aside.err(), Some(OpenError::RestoreDeclared));
    assert_eq!(std::fs::read(folder.join("home.db")).unwrap(), file);
    assert_eq!(
        (storage.version("claim"), storage.asked().len()),
        (version, asked)
    );
    let (_folder, next) = pulled(&storage, &clock);
    assert_eq!(there(&next.store).await, [1]);
}

/// Nor is it by whoever serves the home, where another node hands that to this
/// one: what was restored here stays, and the claim with it, until somebody
/// says which of the two the home is. Without the restore it is had.
#[tokio::test]
async fn a_home_that_is_handed_over_is_not_put_over_a_restore_that_is_declared() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = storage.replica("node-a");
    let opening = kept(&folder, &clock, &replica).await;
    adds(&opening.store, 1).await.unwrap();
    eventually("a copy", || has_base(&storage));
    opening.lease.release().await.unwrap();
    let before = std::fs::read(folder.join("home.db")).unwrap();
    testkit::declare_restore_in(&folder, DOMAINS, &clock).unwrap();
    let mut offered = record(&storage).as_object().unwrap().clone();
    offered.insert("offered_to".to_owned(), "node-a".into());
    offered.insert("owner".to_owned(), "node-b".into());
    storage.put("claim", json::write(&Json::Object(offered)).as_bytes());
    let restored = std::fs::read(folder.join("home.db")).unwrap();
    let (version, keys) = (storage.version("claim"), storage.keys());
    for _ in 0..2 {
        let refused = opened(&folder, &clock, &replica);
        assert_eq!(refused.err(), Some(OpenError::RestoreDeclared));
        assert_eq!(std::fs::read(folder.join("home.db")).unwrap(), restored);
        assert_eq!(
            (storage.version("claim"), storage.keys()),
            (version.clone(), keys.clone())
        );
    }
    // The control: the same file, of which no restore is declared.
    for name in ["home.db-wal", "home.db-shm"] {
        let _ = std::fs::remove_file(folder.join(name));
    }
    std::fs::write(folder.join("home.db"), before).unwrap();
    let next = opened(&folder, &clock, &replica).unwrap();
    assert_eq!(there(&next.store).await, [1]);
}

/// A blob that somebody holds is not on the disk, or is not what it was. A copy
/// without it would be none, so there is none before it is.
#[tokio::test]
async fn a_copy_that_lacks_a_blob_is_none() {
    for damage in [&b""[..], b"other bytes"] {
        let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
        let opening = admitted(testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap()).await;
        let blob = attaches(&opening.store, 1, b"the bytes").await.unwrap();
        opening.lease.release().await.unwrap();
        let place = folder.join("blobs").join(blob.scope.to_string());
        let place = place.join(blob.digest.hex());
        std::fs::remove_file(&place).unwrap();
        if !damage.is_empty() {
            written(&place, damage);
        }
        let opening = opened(&folder, &clock, &storage.replica("node-a")).unwrap();
        let lists = || {
            let asked = storage.asked().into_iter();
            asked.filter(|it| it.key == "blobs/").count()
        };
        eventually("a few tries", || lists() > 3);
        assert!(!has_base(&storage));
        // The home does not wait for that, and opens for it again in an hour.
        eventually("the end of one", || {
            let upkeep = opening.store.upkeep().unwrap();
            let left = upkeep.due.0.saturating_sub(opening.store.now().0);
            !upkeep.goes_on && left == 60 * 60 * 1_000
        });
        written(&place, b"the bytes");
        eventually("a copy", || has_base(&storage));
        killed(opening).await;
        let (_folder, next) = pulled(&storage, &clock);
        let blobs = next.store.blobs(Arc::new(Unlimited));
        assert_eq!(blobs.read(&blob).await.unwrap(), b"the bytes");
    }
}

/// A long claim needs a copy before the home serves. A failed attempt keeps
/// its log intact and another opening can finish the copy when the blob returns.
#[tokio::test]
async fn a_long_claim_is_compacted_before_the_home_opens() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = storage.replica("node-a");
    let opening = kept(&folder, &clock, &replica).await;
    let home = opening.store.home();
    let blob = attaches(&opening.store, 1, b"the bytes").await.unwrap();
    eventually("the first copy", || has_base(&storage));
    let mark = opening.store.mark().await.unwrap();
    opening.lease.release().await.unwrap();

    let mut long: serde_json::Value =
        serde_json::from_slice(&storage.get("claim").unwrap()).unwrap();
    let from = long["base"]["seq"].as_u64().unwrap();
    let runs: Vec<_> = (1..=1_000)
        .map(|generation| {
            let seq = from + generation;
            serde_json::json!({"from": seq, "generation": generation, "to": seq})
        })
        .collect();
    long["at"]["seq"] = (from + 1_000).into();
    long["generation"] = 1_000.into();
    long["runs"] = runs.into();
    let long = json::read(&serde_json::to_vec(&long).unwrap()).unwrap();
    let canonical = prima::jcs::canonical(&long).unwrap();
    assert!((32 * 1024 + 1..=64 * 1024).contains(&canonical.len()));
    storage.put("claim", canonical.as_bytes());

    storage.fails(|asked| {
        if asked.key.starts_with("base/") {
            Fault::Lost
        } else {
            Fault::None
        }
    });
    let refused = Store::open(&folder, home, Some(mark), DOMAINS, Some(&replica)).await;
    assert_eq!(refused.err(), Some(OpenError::Unreached));
    let failed = record(&storage);
    assert_eq!(failed.get("runs"), long.get("runs"));
    assert_eq!(failed.get("base"), long.get("base"));
    storage.fails(|_| Fault::None);

    for key in keys_of(&storage, &blob) {
        storage.delete(&key);
    }
    let local = folder
        .join("blobs")
        .join(blob.scope.to_string())
        .join(blob.digest.hex());
    std::fs::remove_file(&local).unwrap();
    let refused = Store::open(&folder, home, Some(mark), DOMAINS, Some(&replica)).await;
    assert_eq!(refused.err(), Some(OpenError::ClaimTooLarge));
    let failed = record(&storage);
    assert_eq!(failed.get("runs"), long.get("runs"));
    assert_eq!(failed.get("base"), long.get("base"));

    written(&local, b"the bytes");
    let opened = Store::open(&folder, home, Some(mark), DOMAINS, Some(&replica))
        .await
        .unwrap();
    assert_eq!(
        opened.store.mark().await.unwrap().authority_rev,
        mark.authority_rev
    );
    assert_eq!(there(&opened.store).await, vec![1]);
    assert!(storage.get("claim").unwrap().len() < 32 * 1024);
    assert!(!keys_of(&storage, &blob).is_empty());
    opened.lease.release().await.unwrap();

    let scratch = folder.join("replica-repair.part");
    written(&scratch, b"an interrupted copy");
    let reopened = Store::open(&folder, home, Some(mark), DOMAINS, Some(&replica))
        .await
        .unwrap();
    assert!(!scratch.exists());
    reopened.lease.release().await.unwrap();
}

/// A piece of the copy that the claim names is gone from the storage. The next
/// copy, whose piece is the same, puts it there again and is whole.
#[tokio::test]
async fn a_copy_counts_on_no_piece_that_went_missing() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let opening = kept(&folder, &clock, &storage.replica("node-a")).await;
    // Some pieces of the file stay as they are.
    let long = opening.store.write(Lane::Normal, |tx| {
        let grant = testkit::athanor(tx, ids().0);
        add(&tx.athanor(&grant), 1, &"x".repeat(9 * 1024 * 1024))
    });
    long.await.unwrap();
    assert!(is_shipped(&opening.store, LONG));
    let week = 7 * 24 * 60 * 60 * 1_000;
    let named = || {
        let base = record(&storage).get("base").cloned().unwrap();
        let list = base.get("pieces").unwrap().as_text().unwrap().to_owned();
        let list = format!("base/{}", list.strip_prefix("sha256:").unwrap());
        let list = json::read(&storage.get(&list).unwrap()).unwrap();
        let each = list.get("pieces").unwrap().as_list().unwrap().iter();
        each.map(|it| format!("base/{}", it.as_text().unwrap()))
            .collect::<Vec<_>>()
    };
    let copies = || {
        let base = record(&storage).get("base").cloned();
        storage.age(week / 1_000);
        clock.advance_ms(week);
        eventually("the next copy", || {
            record(&storage).get("base") != base.as_ref()
        });
        named()
    };
    eventually("a copy", || has_base(&storage));
    let first = copies();
    // The control: what stayed as it was is not sent again.
    let second = copies();
    let stayed: Vec<_> = first.iter().filter(|it| second.contains(it)).collect();
    assert!(!stayed.is_empty());
    storage.delete(stayed[0]);
    let third = copies();
    assert!(!third.contains(stayed[0]));
    assert!(third.iter().all(|key| storage.get(key).is_some()));
    killed(opening).await;
    let (_folder, next) = pulled(&storage, &clock);
    assert_eq!(there(&next.store).await, [1]);
}

/// Nobody knows whether something was deleted, and it is, long after. By then
/// the same bytes are needed again, and are there: a blob that was stored once
/// more, and the pieces of a copy.
#[tokio::test]
async fn a_deletion_that_is_late_takes_nothing_that_is_needed_since() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let opening = kept(&folder, &clock, &storage.replica("node-a")).await;
    // Some pieces of the file stay as they are.
    let long = opening.store.write(Lane::Normal, |tx| {
        let grant = testkit::athanor(tx, ids().0);
        add(&tx.athanor(&grant), 9, &"x".repeat(9 * 1024 * 1024))
    });
    long.await.unwrap();
    let goes = attaches(&opening.store, 1, b"goes").await.unwrap();
    eventually("a copy", || !opening.store.upkeep().unwrap().goes_on);
    let done = opening.store.write(Lane::Normal, |tx| {
        let grant = testkit::athanor(tx, ids().0);
        let rows = tx.athanor(&grant);
        rows.run(DROP, seq(1))?;
        rows.release_blob(HolderId("1".to_owned()))
    });
    done.await.unwrap();
    opening.store.collect().await.unwrap();
    assert!(is_shipped(&opening.store, LONG));
    storage.age(24 * 60 * 60);
    // The copy has no list any more. So none of its pieces is known from what is
    // to go, and all are put there anew, those that are as they were too.
    let base = record(&storage).get("base").cloned().unwrap();
    let list = base.get("pieces").unwrap().as_text().unwrap();
    storage.delete(&format!("base/{}", list.strip_prefix("sha256:").unwrap()));
    let mut had: Vec<_> = storage.keys();
    had.retain(|key| key.starts_with("base/"));
    let deleted = Arc::new(AtomicBool::new(false));
    let deletes = deleted.clone();
    storage.fails(
        move |asked| match asked.op == "delete" && asked.key.starts_with("blobs/") {
            true => {
                deletes.store(true, Ordering::SeqCst);
                Fault::Late
            }
            false => Fault::None,
        },
    );
    clock.advance_ms(7 * 24 * 60 * 60 * 1_000);
    eventually("a deletion", || deleted.load(Ordering::SeqCst));
    assert_ne!(record(&storage).get("base"), Some(&base));
    let again = attaches(&opening.store, 2, b"goes").await.unwrap();
    assert_eq!(again, goes);
    adds(&opening.store, 3).await.unwrap();
    assert!(is_shipped(&opening.store, LONG));
    killed(opening).await;
    storage.lands();
    // A piece from before may go as late.
    assert!(had.len() > 2);
    for key in had {
        storage.delete(&key);
    }
    storage.fails(|_| Fault::None);
    let (_folder, next) = pulled(&storage, &clock);
    assert_eq!(there(&next.store).await, [2, 3, 9]);
    let blobs = next.store.blobs(Arc::new(Unlimited));
    assert_eq!(blobs.read(&again).await.unwrap(), b"goes");
}

/// A home that is restored has rows again whose blobs were told to go. The
/// first copy of its new history brings each, whatever is there of it.
#[tokio::test]
async fn a_restored_home_counts_on_no_blob_from_before() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = storage.replica("node-a");
    let opening = kept(&folder, &clock, &replica).await;
    let blob = attaches(&opening.store, 1, b"the bytes").await.unwrap();
    eventually("a copy", || has_base(&storage));
    opening.lease.release().await.unwrap();
    let had = keys_of(&storage, &blob);
    testkit::declare_restore_in(&folder, DOMAINS, &clock).unwrap();
    let base = record(&storage).get("base").cloned();
    let opening = opened(&folder, &clock, &replica).unwrap();
    eventually("a copy of it", || {
        has_base(&storage) && record(&storage).get("base") != base.as_ref()
    });
    killed(opening).await;
    for key in had {
        storage.delete(&key);
    }
    let (_folder, next) = pulled(&storage, &clock);
    let blobs = next.store.blobs(Arc::new(Unlimited));
    assert_eq!(blobs.read(&blob).await.unwrap(), b"the bytes");
}

/// The home is at work until a copy that is due is there and what it left was
/// looked through, and says when it is to be next: a day later for what was too
/// young to go, and a week after the copy was made. That is by the copy's own
/// time, however often the home opens and closes in between.
#[tokio::test]
async fn a_home_says_when_its_next_copy_is_due() {
    const DAY: u64 = 24 * 60 * 60 * 1_000;
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = storage.replica("node-a");
    let is_let = Arc::new(AtomicBool::new(false));
    let lets = is_let.clone();
    storage.fails(move |asked| {
        while asked.key.starts_with("base/") && !lets.load(Ordering::SeqCst) {
            std::thread::sleep(Duration::from_millis(1));
        }
        Fault::None
    });
    let opening = kept(&folder, &clock, &replica).await;
    let upkeep = |opening: &Opening| opening.store.upkeep().unwrap();
    assert!(is_shipped(&opening.store, LONG));
    std::thread::sleep(Duration::from_millis(100));
    let first = upkeep(&opening);
    assert!(
        first.goes_on && first.due <= opening.store.now(),
        "{first:?}"
    );
    is_let.store(true, Ordering::SeqCst);
    eventually("the end of it", || !upkeep(&opening).goes_on);
    let made_at = record(&storage)
        .get("base")
        .unwrap()
        .get("made_at")
        .cloned();
    let made_at = made_at.unwrap().as_integer().unwrap();
    // The log from before the copy is to go once it is a day old.
    assert_eq!(upkeep(&opening).due.0, opening.store.now().0 + DAY);
    opening.lease.release().await.unwrap();
    for day in 1..7 {
        storage.age(DAY / 1_000);
        clock.advance_ms(DAY);
        let opening = opened(&folder, &clock, &replica).unwrap();
        eventually("the end of it", || !upkeep(&opening).goes_on);
        assert_eq!(upkeep(&opening).due.0, made_at + 7 * DAY, "day {day}");
        opening.lease.release().await.unwrap();
        let base = record(&storage)
            .get("base")
            .unwrap()
            .get("made_at")
            .cloned();
        assert_eq!(base.unwrap().as_integer(), Some(made_at), "day {day}");
    }
    clock.advance_ms(DAY);
    let opening = opened(&folder, &clock, &replica).unwrap();
    eventually("the end of it", || !upkeep(&opening).goes_on);
    let base = record(&storage)
        .get("base")
        .unwrap()
        .get("made_at")
        .cloned();
    assert_eq!(base.unwrap().as_integer(), Some(made_at + 7 * DAY));
}

/// A copy that failed is tried again, and the home is at work for that as it was
/// the first time: it is not to be closed in the middle of it. Between two tries
/// it rests, and each comes later than the one before.
#[tokio::test]
async fn a_home_is_at_work_for_every_try_of_a_copy() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let opening = admitted(testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap()).await;
    let blob = attaches(&opening.store, 1, b"the bytes").await.unwrap();
    opening.lease.release().await.unwrap();
    let place = folder.join("blobs").join(blob.scope.to_string());
    let place = place.join(blob.digest.hex());
    std::fs::remove_file(&place).unwrap();
    let flag = || Arc::new(AtomicBool::new(false));
    let (is_let, is_held) = (flag(), flag());
    let (lets, holds) = (is_let.clone(), is_held.clone());
    storage.fails(move |asked| {
        if asked.op == "put" && asked.key.starts_with("blobs/") {
            holds.store(true, Ordering::SeqCst);
            while !lets.load(Ordering::SeqCst) {
                std::thread::sleep(Duration::from_millis(1));
            }
        }
        Fault::None
    });
    let opening = opened(&folder, &clock, &storage.replica("node-a")).unwrap();
    let goes_on = || opening.store.upkeep().unwrap().goes_on;
    let last_copy = || opening.store.copy_status().unwrap().last_copy_at;
    let tried = || {
        let asked = storage.asked().into_iter();
        asked.filter(|it| it.key == "blobs/").count()
    };
    eventually("a try", || tried() > 0);
    for _ in 0..4 {
        eventually("the end of one", || !goes_on());
        assert_eq!(last_copy(), None);
        let tries = tried();
        eventually("the next", || tried() > tries);
    }
    written(&place, b"the bytes");
    eventually("one that sends it", || is_held.load(Ordering::SeqCst));
    assert!(goes_on() && !has_base(&storage));
    let began = clock.now();
    clock.advance_ms(1_000);
    is_let.store(true, Ordering::SeqCst);
    eventually("the end of it", || !goes_on());
    assert!(has_base(&storage));
    assert_eq!(last_copy(), Some(began));
}

/// What a copy took the place of is gone a day after it, however often the home
/// opened since and whatever was left by then: what is left later goes a day
/// after that.
#[tokio::test]
async fn what_a_copy_left_goes_a_day_later_whatever_comes_between() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let replica = storage.replica("node-a");
    let passes = |hours: u64| passes(&storage, &clock, hours);
    let due = next_look;
    let opening = kept(&folder, &clock, &replica).await;
    let made = due(&opening) - 24 * HOUR;
    assert_eq!(made_at(&storage), made);
    opening.lease.release().await.unwrap();
    let left = storage.keys();
    passes(23);
    let opening = opened(&folder, &clock, &replica).unwrap();
    assert_eq!(due(&opening), made + 24 * HOUR);
    opening.lease.release().await.unwrap();
    // Something is left that is younger, and does not have the rest wait.
    let orphan = format!("blobs/{}/{}/0", athanor_scope(), Digest::of(b"no").hex());
    storage.put(&orphan, b"no");
    let opening = opened(&folder, &clock, &replica).unwrap();
    assert_eq!(due(&opening), made + 24 * HOUR);
    // It stays open, and looks again by itself then.
    passes(1);
    eventually("the end of the first", || {
        opening.store.upkeep().unwrap().due.0 != made + 24 * HOUR
    });
    let gone = left.iter().filter(|it| !storage.keys().contains(it));
    assert!(gone.count() > 0);
    assert!(storage.keys().contains(&orphan));
    assert_eq!(due(&opening), made + 47 * HOUR);
    opening.lease.release().await.unwrap();
    passes(23);
    let opening = opened(&folder, &clock, &replica).unwrap();
    assert_eq!(due(&opening), made + 7 * 24 * HOUR);
    assert!(!storage.keys().contains(&orphan));
}

const HOUR: u64 = 60 * 60 * 1_000;

/// A home whose first copy is made now, just after a blob of it was erased, and
/// the blob. What is there of that is to be gone a day from now. Each deletion
/// takes `takes`, in milliseconds.
async fn erases(
    storage: &Storage,
    clock: &Clock,
    folder: &Path,
    takes: u64,
) -> (Opening, u64, BlobRef) {
    let is_let = Arc::new(AtomicBool::new(false));
    let lets = is_let.clone();
    let (ages, passes) = (storage.clone(), clock.clone());
    storage.fails(move |asked| {
        if asked.op == "delete" {
            ages.age(takes / 1_000);
            passes.advance_ms(takes);
        }
        while asked.key.starts_with("base/") && !lets.load(Ordering::SeqCst) {
            std::thread::sleep(Duration::from_millis(1));
        }
        Fault::None
    });
    let opening = kept(folder, clock, &storage.replica("node-a")).await;
    let blob = attaches(&opening.store, 1, b"goes").await.unwrap();
    let done = opening.store.write(Lane::Normal, |tx| {
        let grant = testkit::athanor(tx, ids().0);
        let rows = tx.athanor(&grant);
        rows.run(DROP, seq(1))?;
        rows.release_blob(HolderId("1".to_owned()))
    });
    done.await.unwrap();
    opening.store.collect().await.unwrap();
    assert!(is_shipped(&opening.store, LONG));
    let made = opening.store.now().0;
    is_let.store(true, Ordering::SeqCst);
    eventually("a copy", || has_base(storage));
    assert_eq!(made_at(storage), made);
    (opening, made, blob)
}

/// When the last copy was made.
fn made_at(storage: &Storage) -> u64 {
    let base = record(storage).get("base").cloned().unwrap();
    base.get("made_at").unwrap().as_integer().unwrap()
}

/// When the home is to look again at what is there, once it has.
fn next_look(opening: &Opening) -> u64 {
    eventually("the end of it", || !opening.store.upkeep().unwrap().goes_on);
    opening.store.upkeep().unwrap().due.0
}

/// Time passes for both. What is there is older first: a home that is open looks
/// as soon as its clock says so, and would find all of it too young still.
fn passes(storage: &Storage, clock: &Clock, hours: u64) {
    storage.age(hours * HOUR / 1_000);
    clock.advance_ms(hours * HOUR);
}

/// A home opens so often within a day that another copy is due. What the first
/// left goes a day after the first, and not after the second.
#[tokio::test]
async fn a_second_copy_by_many_openings_has_nothing_wait_that_the_first_left() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let (opening, made, blob) = erases(&storage, &clock, &folder, 0).await;
    assert_eq!(next_look(&opening), made + 24 * HOUR);
    opening.lease.release().await.unwrap();
    passes(&storage, &clock, 23);
    let opens = || opened(&folder, &clock, &storage.replica("node-a")).unwrap();
    let mut openings = 0;
    while made_at(&storage) == made {
        let opening = opens();
        next_look(&opening);
        opening.lease.release().await.unwrap();
        openings += 1;
        assert!(openings < 70, "no copy is due by them");
    }
    assert_eq!(made_at(&storage), made + 23 * HOUR);
    let opening = opens();
    assert_eq!(next_look(&opening), made + 24 * HOUR);
    opening.lease.release().await.unwrap();
    assert!(!keys_of(&storage, &blob).is_empty());
    passes(&storage, &clock, 1);
    let opening = opens();
    let next = next_look(&opening);
    assert_eq!(keys_of(&storage, &blob), [] as [String; 0]);
    // What the second left is younger, and is looked for once more.
    assert_eq!(next, made + 47 * HOUR);
}

/// The same of a home that stays open, whose log grows until another copy is
/// due. It looks by itself.
#[tokio::test]
async fn a_second_copy_by_a_long_log_has_nothing_wait_that_the_first_left() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let (opening, made, blob) = erases(&storage, &clock, &folder, 0).await;
    assert_eq!(next_look(&opening), made + 24 * HOUR);
    passes(&storage, &clock, 23);
    let mut number = 10;
    while made_at(&storage) == made {
        let long = opening.store.write(Lane::Normal, move |tx| {
            let grant = testkit::athanor(tx, ids().0);
            let rows = tx.athanor(&grant);
            add(&rows, number, &"x".repeat(5 * 1024 * 1024))?;
            rows.run(DROP, seq(number - 1)).map(drop)
        });
        long.await.unwrap();
        assert!(is_shipped(&opening.store, LONG));
        std::thread::sleep(Duration::from_millis(50));
        number += 1;
        assert!(number < 40, "no copy is due by it");
    }
    assert_eq!(next_look(&opening), made + 24 * HOUR);
    assert_eq!(made_at(&storage), made + 23 * HOUR);
    assert!(!keys_of(&storage, &blob).is_empty());
    passes(&storage, &clock, 1);
    eventually("the end of it", || keys_of(&storage, &blob).is_empty());
    eventually("the next look", || next_look(&opening) == made + 47 * HOUR);
}

/// Something that is no home's, and was put there `hours` ago.
fn leaves(storage: &Storage, count: u64, hours: u64) {
    for number in 0..count {
        storage.put(&format!("log/0000000000000000/{number:016x}"), b"old");
    }
    storage.age(hours * HOUR / 1_000);
}

/// A second copy is made within a day of the first, and deletes for a while what
/// is old by then. What the first left is as old at the end of that as it is: it
/// goes a day after the first, and not that much later.
#[tokio::test]
async fn a_sweep_that_takes_long_has_nothing_wait_that_is_young() {
    const MINUTE: u64 = 60 * 1_000;
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    leaves(&storage, 5, 1);
    let (opening, made, blob) = erases(&storage, &clock, &folder, 2 * MINUTE).await;
    next_look(&opening);
    opening.lease.release().await.unwrap();
    passes(&storage, &clock, 23);
    // The log is long enough by what the claim says of it.
    let mut claim = record(&storage).as_object().unwrap().clone();
    let at = record(&storage).get("at").cloned().unwrap();
    let long = at.get("bytes").unwrap().as_integer().unwrap() + 64 * 1024 * 1024;
    let mut at = at.as_object().unwrap().clone();
    at.insert("bytes".to_owned(), long.into());
    claim.insert("at".to_owned(), Json::Object(at));
    storage.put("claim", json::write(&Json::Object(claim)).as_bytes());
    let opening = opened(&folder, &clock, &storage.replica("node-a")).unwrap();
    assert_eq!(next_look(&opening), made + 24 * HOUR);
    assert_eq!(made_at(&storage), made + 23 * HOUR);
    assert_eq!(opening.store.now().0, made + 23 * HOUR + 10 * MINUTE);
    // Nothing of it is gone a moment before.
    storage.age(50 * 60 - 1);
    clock.advance_ms(50 * MINUTE - 1_000);
    std::thread::sleep(Duration::from_millis(100));
    assert!(!keys_of(&storage, &blob).is_empty());
    storage.age(1);
    clock.advance_ms(1_000);
    eventually("the end of it", || keys_of(&storage, &blob).is_empty());
}

/// One takes so long that what was young is old by its end. That goes at once
/// then, and the home does not look again and again after.
#[tokio::test]
async fn what_grew_old_during_a_sweep_goes_with_the_next_at_once() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    leaves(&storage, 1, 24);
    let (opening, made, blob) = erases(&storage, &clock, &folder, 25 * HOUR).await;
    eventually("the end of it", || keys_of(&storage, &blob).is_empty());
    eventually("the next look", || {
        next_look(&opening) == made + 7 * 24 * HOUR
    });
    let looks = || {
        let asked = storage.asked().into_iter();
        asked.filter(|it| it.key == "blobs/").count()
    };
    let before = looks();
    std::thread::sleep(Duration::from_millis(200));
    assert_eq!(looks(), before);
}

/// What nothing refers to goes once it is old, and nothing that anything does.
#[tokio::test]
async fn what_was_erased_goes_with_the_next_copy_and_nothing_else_does() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let opening = kept(&folder, &clock, &storage.replica("node-a")).await;
    let stays = attaches(&opening.store, 1, b"stays").await.unwrap();
    let goes = attaches(&opening.store, 2, b"goes").await.unwrap();
    let is_there = |blob: &BlobRef| !keys_of(&storage, blob).is_empty();
    eventually("a copy", || has_base(&storage));
    // What a node that lost a home sent of it, and what nobody published.
    let of_no_home = "log/0000000000000000/00000000000000ff";
    storage.put(of_no_home, b"of no home");
    storage.put(
        &format!("blobs/{}/{}/0", athanor_scope(), Digest::of(b"no").hex()),
        b"no",
    );
    let done = opening.store.write(Lane::Normal, |tx| {
        let grant = testkit::athanor(tx, ids().0);
        let rows = tx.athanor(&grant);
        rows.run(DROP, seq(2))?;
        rows.release_blob(HolderId("2".to_owned()))
    });
    done.await.unwrap();
    opening.store.collect().await.unwrap();
    assert!(is_shipped(&opening.store, LONG));
    let had = storage.keys();
    storage.age(24 * 60 * 60);
    // Something is staged again as the sweep is about to come.
    let again = attaches(&opening.store, 3, b"no").await.unwrap();
    clock.advance_ms(7 * 24 * 60 * 60 * 1_000);
    let first = record(&storage).get("base").cloned();
    eventually("the next copy", || {
        record(&storage).get("base") != first.as_ref()
    });
    eventually("the end of it", || !is_there(&goes));
    let has = storage.keys();
    assert!(is_there(&stays));
    // What was there of it before is not the only one.
    assert!(keys_of(&storage, &again).len() > 1);
    let of_the_log = |keys: &[String]| keys.iter().filter(|key| key.starts_with("log/")).count();
    assert!(of_the_log(&has) < of_the_log(&had));
    assert!(!has.contains(&of_no_home.to_owned()));
    killed(opening).await;
    let (elsewhere, next) = pulled(&storage, &clock);
    assert_eq!(there(&next.store).await, [1, 3]);
    next.lease.release().await.unwrap();
    testkit::check_in(&elsewhere, DOMAINS, &clock).unwrap();
}

/// A sweep is in the middle of its work as a blob goes that it would delete.
/// Whoever has the home next by what is acknowledged has the row of it still,
/// so it stays until that is no more; and one that is stored again meanwhile
/// stays for good.
#[tokio::test]
async fn a_sweep_deletes_nothing_that_what_is_acknowledged_refers_to() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let opening = kept(&folder, &clock, &storage.replica("node-a")).await;
    let goes = attaches(&opening.store, 1, b"goes").await.unwrap();
    let again = attaches(&opening.store, 2, b"again").await.unwrap();
    let is_there = |blob: &BlobRef| !keys_of(&storage, blob).is_empty();
    eventually("a copy", || has_base(&storage));
    assert!(is_shipped(&opening.store, LONG));
    storage.age(24 * 60 * 60);
    // The sweep after the next copy asks for the blobs a second time, and is
    // held there. Nothing of the log is taken from then on.
    let (is_held, is_let) = (
        Arc::new(AtomicBool::new(false)),
        Arc::new(AtomicBool::new(false)),
    );
    let (holds, lets) = (is_held.clone(), is_let.clone());
    let first = record(&storage).get("base").cloned();
    let (looks, asked_for) = (storage.clone(), AtomicU64::new(0));
    storage.fails(move |asked| {
        if holds.load(Ordering::SeqCst) && asked.key.starts_with("log/") && asked.op == "put" {
            return Fault::Lost;
        }
        let has_next = asked.key == "blobs/" && {
            let claim = looks.get("claim").unwrap();
            json::read(&claim).unwrap().get("base") != first.as_ref()
        };
        if has_next && asked_for.fetch_add(1, Ordering::SeqCst) == 0 {
            holds.store(true, Ordering::SeqCst);
            while !lets.load(Ordering::SeqCst) {
                std::thread::sleep(Duration::from_millis(1));
            }
        }
        Fault::None
    });
    clock.advance_ms(7 * 24 * 60 * 60 * 1_000);
    adds(&opening.store, 3).await.unwrap();
    eventually("the sweep", || is_held.load(Ordering::SeqCst));
    let done = opening.store.write(Lane::Normal, |tx| {
        let grant = testkit::athanor(tx, ids().0);
        let rows = tx.athanor(&grant);
        for number in [1, 2] {
            rows.run(DROP, seq(number))?;
            rows.release_blob(HolderId(number.to_string()))?;
        }
        Ok::<_, StoreError>(())
    });
    done.await.unwrap();
    opening.store.collect().await.unwrap();
    is_let.store(true, Ordering::SeqCst);
    // It has found neither to be anybody's by now, and waits for that to be
    // acknowledged. Nothing goes meanwhile.
    std::thread::sleep(Duration::from_millis(200));
    assert!(is_there(&goes) && is_there(&again));
    let first = keys_of(&storage, &again);
    attaches(&opening.store, 4, b"again").await.unwrap();
    storage.fails(|_| Fault::None);
    eventually("the end of one", || !is_there(&goes));
    // Of the other what was there before goes too, and it is there all the same.
    eventually("the end of the other's first", || {
        !keys_of(&storage, &again).contains(&first[0])
    });
    assert!(is_shipped(&opening.store, LONG));
    assert_eq!(keys_of(&storage, &again).len(), 1);
    killed(opening).await;
    let (_folder, next) = pulled(&storage, &clock);
    assert_eq!(there(&next.store).await, [3, 4]);
}

/// A home that was there before it was kept in object storage has every blob
/// of its be there with its first copy.
#[tokio::test]
async fn a_home_that_is_enrolled_brings_its_blobs() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let opening = admitted(testkit::opening_in(&folder, None, DOMAINS, &clock).unwrap()).await;
    let blob = attaches(&opening.store, 1, b"from before").await.unwrap();
    let floor = Mark::of(opening.store.generation());
    opening.lease.release().await.unwrap();
    let replica = storage.replica("node-a");
    let opening = testkit::opening_claimed(&folder, Some(floor), DOMAINS, &clock, &replica);
    let opening = opening.unwrap();
    assert_eq!(opening.standing, FileStanding::Continued);
    eventually("a copy", || has_base(&storage));
    let floor = Mark::of(opening.store.generation());
    opening.lease.release().await.unwrap();
    // The teller of a node whose disk is gone knows of the last opening too.
    let elsewhere = Folder::new();
    let next = testkit::opening_claimed(&elsewhere, Some(floor), DOMAINS, &clock, &replica);
    let blobs = next.unwrap().store.blobs(Arc::new(Unlimited));
    assert_eq!(blobs.read(&blob).await.unwrap(), b"from before");
}

/// A piece that is not what it is called, or a log with a hole, makes no
/// home: nothing is claimed, and nothing is put in its place.
#[tokio::test]
async fn what_the_storage_changed_makes_no_home() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let opening = kept(&folder, &clock, &storage.replica("node-a")).await;
    let blob = attaches(&opening.store, 1, b"some bytes").await.unwrap();
    eventually("a copy", || has_base(&storage));
    adds(&opening.store, 2).await.unwrap();
    opening.lease.release().await.unwrap();
    // The first copy may have brought it a second time, and the last counts.
    let mut keys = keys_of(&storage, &blob);
    keys.pop().unwrap();
    keys.iter().for_each(|key| storage.delete(key));
    let version = storage.version("claim");
    let is_of_it = |key: &String| {
        let runs = record(&storage).get("runs").cloned();
        let run = runs
            .as_ref()
            .and_then(Json::as_list)
            .and_then(|it| it.last().cloned());
        let last = run.and_then(|run| run.get("to")?.as_integer()).unwrap();
        !key.starts_with("log/") || key.ends_with(&format!("{last:016x}"))
    };
    let keys = storage
        .keys()
        .into_iter()
        .filter(|key| key != "claim" && is_of_it(key));
    for key in keys {
        let was = storage.get(&key).unwrap();
        let mut changed = was.clone();
        let middle = changed.len() / 2;
        changed[middle] ^= 1;
        for wrong in [Some(changed), Some(was[..was.len() - 1].to_vec()), None] {
            match &wrong {
                Some(wrong) => storage.put(&key, wrong),
                None => storage.delete(&key),
            }
            let elsewhere = Folder::new();
            let refused = opened(&elsewhere, &clock, &storage.replica("node-a"));
            assert_eq!(refused.err(), Some(OpenError::Unrestorable), "{key}");
            assert!(!elsewhere.join("home.db").exists(), "{key}");
        }
        storage.put(&key, &was);
    }
    assert_eq!(storage.version("claim"), version);
    let (_folder, next) = pulled(&storage, &clock);
    assert_eq!(there(&next.store).await, [1, 2]);
}

/// Where the storage is that the process below reaches.
const STORAGE: &str = "ARCA_TEST_STORAGE";

/// The process of a home that is kept there, which ends itself at one of its
/// writes. It does nothing where nobody started it as one.
#[tokio::test]
async fn the_process_that_is_ended() {
    let [folder, ends, socket] = [crash::FOLDER, crash::ENDS, STORAGE].map(std::env::var_os);
    let (Some(folder), Some(ends), Some(socket)) = (folder, ends, socket) else {
        return;
    };
    let ends = ends.into_string().unwrap();
    let ends: Vec<usize> = ends.split(' ').map(|it| it.parse().unwrap()).collect();
    if let [point, after, passes] = ends[..] {
        testkit::die_at(Point::ALL[point], after == 1, passes as u32);
    }
    let folder = Path::new(&folder);
    let mut said = std::fs::OpenOptions::new();
    let mut said = said
        .append(true)
        .create(true)
        .open(crash::told(folder))
        .unwrap();
    let mut say = |what: String| {
        std::io::Write::write_all(&mut said, format!("{what}\n").as_bytes()).unwrap();
    };
    let clock = testkit::clock();
    let replica = Replica {
        socket: socket.into(),
        node: "node-a".to_owned(),
        standby: None,
        takeover: None,
    };
    let mut journal = Vec::new();
    for opens in 0..2 {
        let opening = opened(folder, &clock, &replica).unwrap();
        let mut opening = match opening.standing {
            FileStanding::Fresh => admitted(opening).await,
            _ => opening,
        };
        for number in opens * 10 + 1..opens * 10 + 5 {
            attaches(&opening.store, number, &number.to_be_bytes())
                .await
                .unwrap();
            say(format!("kept {number}"));
            opening.lease.renew().await.unwrap();
        }
        let long = opening.store.write(Lane::Normal, |tx| {
            let grant = testkit::athanor(tx, ids().0);
            add(&tx.athanor(&grant), 1_000, &"x".repeat(5 * 1024 * 1024))?;
            tx.athanor(&grant).run(DROP, seq(1_000)).map(drop)
        });
        long.await.unwrap();
        journal = std::fs::read(folder.join("home.db-wal")).unwrap();
        // The journal is folded once all of it is there.
        assert!(is_shipped(&opening.store, LONG));
        let emptied = || {
            let journal = folder.join("home.db-wal").metadata();
            journal.is_ok_and(|journal| journal.len() < 4 * 1024 * 1024)
        };
        eventually("a fold", emptied);
        opening.lease.release().await.unwrap();
    }
    // Its file is gone, and it has the home back from the storage. An old
    // journal is there still, which is none of the file that comes.
    say("loses 1".to_owned());
    std::fs::remove_dir_all(folder.join("blobs")).unwrap();
    std::fs::remove_file(folder.join("home.db")).unwrap();
    written(&folder.join("home.db-wal"), &journal);
    let opening = opened(folder, &clock, &replica).unwrap();
    opening.lease.release().await.unwrap();
}

/// Wherever it ends, nothing that it was told is done is missing: neither here
/// nor for whoever has the home next from the storage alone.
#[test]
fn a_home_that_is_kept_elsewhere_too_is_whole_wherever_its_process_ends() {
    let points = [
        Point::FileMade,
        Point::Take,
        Point::Clear,
        Point::Write,
        Point::Lease,
        Point::Fold,
        Point::Stage,
        Point::ObjectMade,
        Point::PulledSome,
        Point::Pulled,
    ];
    let mut cases = Vec::new();
    for point in points {
        for after in [false, true] {
            for passes in [0, 2] {
                cases.push((point, after, passes));
            }
        }
    }
    let reached = std::sync::Mutex::new(Vec::new());
    let next = AtomicU64::new(0);
    std::thread::scope(|scope| {
        for _ in 0..8 {
            scope.spawn(|| {
                while let Some(case) = cases.get(next.fetch_add(1, Ordering::Relaxed) as usize) {
                    let (point, after, passes) = *case;
                    let at = Point::ALL.iter().position(|it| *it == point).unwrap();
                    let (storage, folder) = (storage(), Case(Folder::new()));
                    let ended = crash::run_as(
                        "replica::the_process_that_is_ended",
                        &folder,
                        Some((at, after, passes)),
                        Some((STORAGE, &storage.replica("node-a").socket)),
                    );
                    let how = format!("{point:?}, after: {after}, past {passes}");
                    let wrong = std::fs::read_to_string(crash::wrong(&folder));
                    match std::os::unix::process::ExitStatusExt::signal(&ended) {
                        Some(9) => reached.lock().unwrap().push((at, after)),
                        _ => assert!(ended.success(), "{how}: {}", wrong.unwrap_or_default()),
                    }
                    let runtime = tokio::runtime::Builder::new_current_thread();
                    let runtime = { runtime }.enable_all().build().unwrap();
                    runtime.block_on(is_whole(&folder, &storage, &how));
                }
            });
        }
    });
    let reached = reached.into_inner().unwrap();
    for point in points {
        let at = Point::ALL.iter().position(|it| *it == point).unwrap();
        for after in [false, true] {
            assert!(reached.contains(&(at, after)), "nothing came to {point:?}");
        }
    }
}

async fn is_whole(folder: &Folder, storage: &Storage, how: &str) {
    let said = crash::said(folder);
    let kept = said.get("kept").cloned().unwrap_or_default();
    let (clock, replica) = (testkit::clock(), storage.replica("node-a"));
    // It is another start of the machine, and the lease of the one that was
    // killed has not run out by any clock.
    clock.start_again();
    let opening = opened(folder, &clock, &replica);
    let opening = opening.unwrap_or_else(|why| panic!("{how}: {why:?}"));
    let opening = match opening.standing {
        FileStanding::Fresh => admitted(opening).await,
        _ => opening,
    };
    let here: std::collections::BTreeSet<_> = there(&opening.store).await.into_iter().collect();
    assert!(here.is_superset(&kept), "{how}: {here:?} lacks of {kept:?}");
    eventually("a copy", || has_base(storage));
    opening
        .lease
        .release()
        .await
        .unwrap_or_else(|why| panic!("{how}: {why:?}"));
    testkit::check_in(folder, DOMAINS, &clock).unwrap_or_else(|why| panic!("{how}: {why:?}"));

    let (elsewhere, next) = pulled(storage, &clock);
    assert_eq!(
        there(&next.store).await,
        here.into_iter().collect::<Vec<_>>(),
        "{how}"
    );
    next.lease.release().await.unwrap();
    testkit::check_in(&elsewhere, DOMAINS, &clock).unwrap_or_else(|why| panic!("{how}: {why:?}"));
    let left = std::fs::read_dir(&*elsewhere).unwrap();
    let left = left.map(|file| file.unwrap().file_name().into_string().unwrap());
    assert!(
        !left.into_iter().any(|name| name.contains("pulled")),
        "{how}"
    );
}

/// What is committed is sent before whatever waited for the writer by then: a
/// home that is kept there is lost without that, as it is without its lease.
/// Whoever sends asks for one thing at a time, and is not kept from any by
/// more than what the writer is at.
#[tokio::test]
async fn what_is_committed_is_sent_before_all_that_waits() {
    let (folder, clock, storage) = (Folder::new(), testkit::clock(), storage());
    let opening = kept(&folder, &clock, &storage.replica("one")).await;
    let store = opening.store.clone();
    // Whatever whoever sends has asked for by now, it was before the commit.
    let mut busy = Holds::the_writer(&store, Lane::Control);
    soon(&mut busy.begun).await.unwrap();
    let commits = Holds::then(&store, Lane::Control, |tx| {
        add(&tx.athanor(&testkit::athanor(tx, ids().0)), 1, "a note")
    });
    let after = [(); 6].map(|()| Holds::the_writer(&store, Lane::Control));
    waits_in(&store, &["control"], 1 + after.len()).await;
    busy.ends().await;
    commits.ends().await;
    let committed = committed(&store);
    let mut left = after.len();
    for mut holds in after {
        soon(&mut holds.begun).await.unwrap();
        left -= 1;
        // While this has the writer it is asked for what is to be sent, unless
        // that is there.
        let sends = async {
            while !is_there(&store, committed) && waiting(&store, &["ships", "control"]) <= left {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        };
        soon(sends).await;
        assert!(
            left > 0 || is_there(&store, committed),
            "it waited for all of them"
        );
        holds.ends().await;
    }
    drop((store, opening));
}

/// A takeover that did not get to write the claim leaves the file here that it
/// fetched. The home goes on where it is, and this node's witness is told how
/// far. Once the home is this node's by its claim, and this node is put back to
/// that moment, the file is refused: by what the witness knows, which is asked
/// first, or by what the storage was told of. With the file out of the way the
/// home has all that was acknowledged, and nothing of the file is lost by it.
#[tokio::test]
async fn a_file_that_a_takeover_left_is_refused_as_an_old_one_and_is_not_needed() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let first = Replica {
        standby: Some("node-b".to_owned()),
        ..storage.replica("node-a")
    };
    let opening = kept(&folder, &clock, &first).await;
    adds(&opening.store, 1).await.unwrap();
    eventually("a copy", || has_base(&storage));
    assert!(is_shipped(&opening.store, LONG));
    killed(opening).await;
    let takes = |storage: &Storage| Replica {
        takeover: storage.version("claim"),
        ..storage.replica("node-b")
    };
    storage.fails(|asked| match asked.op == "put" && asked.key == "claim" {
        true => Fault::Lost,
        false => Fault::None,
    });
    let here = Folder::new();
    assert!(opened(&here, &clock, &takes(&storage)).is_err());
    let left = Was::of(&here);
    assert!(here.join("home.db").exists());
    storage.fails(|_| Fault::None);
    clock.start_again();
    let more = opened(&folder, &clock, &first).unwrap();
    adds(&more.store, 2).await.unwrap();
    assert!(is_shipped(&more.store, LONG));
    let known = more.store.generation();
    killed(more).await;
    let taken = opened(&here, &clock, &takes(&storage)).unwrap();
    adds(&taken.store, 3).await.unwrap();
    assert!(is_shipped(&taken.store, LONG));
    killed(taken).await;
    left.is_put_back(&here);
    clock.start_again();
    let own = storage.replica("node-b");
    let version = storage.version("claim");
    let refused = |floor| testkit::opening_claimed(&here, floor, DOMAINS, &clock, &own).err();
    assert_eq!(refused(None), Some(OpenError::Behind));
    assert!(matches!(
        refused(Some(Mark::of(known))),
        Some(OpenError::RolledBack { .. })
    ));
    assert_eq!(storage.version("claim"), version);
    // As cyfr-hostd sets it aside.
    for name in ["home.db-wal", "home.db-shm", "home.db"] {
        let _ = std::fs::rename(here.join(name), here.join(format!("{name}.aside")));
    }
    let again =
        testkit::opening_claimed(&here, Some(Mark::of(known)), DOMAINS, &clock, &own).unwrap();
    assert_eq!(there(&again.store).await, [1, 2, 3]);
    assert!(here.join("home.db.aside").exists());
}
