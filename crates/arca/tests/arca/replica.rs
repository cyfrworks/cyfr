// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home that is kept in object storage as well: that what is acknowledged
//! is there, that nobody commits once another node may have the home, and
//! that whoever has it next has all of it.

use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::time::{Duration, Instant};

use arca::testkit::{Fault, Point, Storage, is_shipped};
use arca::{BlobRef, FileStanding, HolderId, LeaseLost, OpenError, Replica};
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
    let aside = testkit::opening_claimed_aside(&folder, DOMAINS, &clock, &other);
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
    let aside = testkit::opening_claimed_aside(&folder, DOMAINS, &clock, &replica).unwrap();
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

/// What nothing refers to goes once it is old, and nothing that anything does.
#[tokio::test]
async fn what_was_erased_goes_with_the_next_copy_and_nothing_else_does() {
    let (storage, clock, folder) = (storage(), testkit::clock(), Folder::new());
    let opening = kept(&folder, &clock, &storage.replica("node-a")).await;
    let stays = attaches(&opening.store, 1, b"stays").await.unwrap();
    let goes = attaches(&opening.store, 2, b"goes").await.unwrap();
    let key = |blob: &BlobRef| format!("blobs/{}/{}", blob.scope, blob.digest.hex());
    eventually("a copy", || has_base(&storage));
    // What a node that lost a home sent of it, and what nobody published.
    let of_no_home = "log/0000000000000000/00000000000000ff";
    storage.put(of_no_home, b"of no home");
    storage.put(
        &format!("blobs/{}/{}", athanor_scope(), Digest::of(b"no").hex()),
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
    eventually("the end of it", || !storage.keys().contains(&key(&goes)));
    let has = storage.keys();
    assert!(has.contains(&key(&stays)) && has.contains(&key(&again)));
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
    let key = |blob: &BlobRef| format!("blobs/{}/{}", blob.scope, blob.digest.hex());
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
    let both = |keys: Vec<String>| keys.contains(&key(&goes)) && keys.contains(&key(&again));
    assert!(both(storage.keys()));
    attaches(&opening.store, 4, b"again").await.unwrap();
    storage.fails(|_| Fault::None);
    eventually("the end of one", || !storage.keys().contains(&key(&goes)));
    assert!(is_shipped(&opening.store, LONG));
    std::thread::sleep(Duration::from_millis(50));
    assert!(storage.keys().contains(&key(&again)));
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
    let floor = opening.store.generation();
    opening.lease.release().await.unwrap();
    let replica = storage.replica("node-a");
    let opening = testkit::opening_claimed(&folder, Some(floor), DOMAINS, &clock, &replica);
    let opening = opening.unwrap();
    assert_eq!(opening.standing, FileStanding::Continued);
    eventually("a copy", || has_base(&storage));
    let floor = opening.store.generation();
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
    attaches(&opening.store, 1, b"some bytes").await.unwrap();
    eventually("a copy", || has_base(&storage));
    adds(&opening.store, 2).await.unwrap();
    opening.lease.release().await.unwrap();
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
