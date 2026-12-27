// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is erased goes whole, and what a person shared stays with those they
//! shared it with. What there is, is read from the home's file by hand: every
//! table of Canvas's that says of which thread a row is, and no list of them.

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};

use arca::testkit::{by_hand, read_by_hand};
use arca::{Delivery, Lane, MAX_FAILURES, OutboxRecord, ScopedTx as _, StoreError};
use canvas::testkit::purges;
use prima::{Revision, ThreadRef};
use sanctum::testing::{erase, erasing, purging};
use serde_json::{Value as Json, json};

use super::support::*;

/// Every table of Canvas's that has rows of a thread.
const TABLES: [&str; 9] = [
    "canvas_acts",
    "canvas_answers",
    "canvas_assets",
    "canvas_gone",
    "canvas_history",
    "canvas_log",
    "canvas_nodes",
    "canvas_scenes",
    "canvas_told",
];

/// A home's folder, which goes with it.
struct Folder(PathBuf);

impl Folder {
    fn new() -> Self {
        static MADE: AtomicUsize = AtomicUsize::new(0);
        let (process, nth) = (std::process::id(), MADE.fetch_add(1, Ordering::Relaxed));
        let name = format!("cyfr-canvas-{process}-{nth}");
        Self(std::path::Path::new(env!("CARGO_TARGET_TMPDIR")).join(name))
    }

    /// What `sql` answers, each row as its two columns `name` and `n`.
    fn counts(&self, sql: &str) -> BTreeMap<String, usize> {
        let rows = read_by_hand(&self.0, sql).into_iter();
        let count = |row: Vec<(String, String)>| {
            let held: BTreeMap<_, _> = row.into_iter().collect();
            (held["name"].clone(), held["n"].parse().unwrap())
        };
        rows.map(count).collect()
    }

    /// How many rows each table has of `thread`, whoever's they are.
    fn rows_of(&self, thread: ThreadRef) -> BTreeMap<String, usize> {
        let tables = "SELECT m.name AS name, count(*) AS n \
            FROM sqlite_schema m JOIN pragma_table_info(m.name) c \
            WHERE m.type = 'table' AND m.name LIKE 'canvas@_%' ESCAPE '@' \
                AND c.name = 'thread_id' GROUP BY m.name";
        let tables = self.counts(tables);
        assert_eq!(tables.keys().collect::<Vec<_>>(), TABLES);
        let count = |table: &String| {
            format!(
                "SELECT '{table}' AS name, count(*) AS n FROM {table} WHERE thread_id = '{thread}'"
            )
        };
        let counts: Vec<_> = tables.keys().map(count).collect();
        self.counts(&counts.join(" UNION ALL "))
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// `count` notes, the first of them `from`.
fn notes(from: usize, count: usize) -> Json {
    (from..from + count)
        .map(|nth| note(&format!("n{nth}"), "x"))
        .collect()
}

/// Leaves a row of `thread` in every table there is: a picture that is shown,
/// a note that is gone, a press that is kept and, in a thread of her own, is
/// still to be told, and a call that was answered under a key.
async fn draws_all(home: &Home, thread: ThreadRef) {
    let seen = home.writes(&home.alice, "data/p.png", png(8, 8)).await;
    let ops = json!([
        { "bring": { "asset": "p", "file": "data/p.png", "seen": seen } },
        { "add": { "node": "i", "is": { "image": { "asset": "p", "says": "It" } } } },
        { "add": { "node": "go", "is": { "button": { "label": "Go" } } } },
        note("gone", "x"),
    ]);
    home.draws(&home.alice, thread, ops).await;
    let base = home.revision(&home.alice, thread).await;
    let gone = keyed(
        &format!("k-{thread}"),
        &batch(thread, base, json!([{ "remove": "gone" }])),
    );
    let gone = home.applies(&home.alice, gone, None).await;
    gone.is("applied");
    let seen = home.node(&home.alice, thread, "go").await["face"].clone();
    let press = json!({ "thread": thread, "node": "go", "seen": seen, "did": { "pressed": {} } });
    home.acts(&home.alice, raw(&press)).await.is("acted");
}

/// Hands on what is owed until nothing is, with Sanctum's own waiting behind
/// it, and answers in how many commits.
async fn erases(home: &Home) -> usize {
    for commits in 0..100 {
        let behind = erase(&home.sanctum).await.unwrap();
        match purges(&home.canvas).await.unwrap() {
            Delivery::More(_) | Delivery::Passed(_) => {
                assert!(matches!(behind, Delivery::Waits(..)), "{behind:?}");
            }
            Delivery::Idle => {
                assert!(matches!(behind, Delivery::Passed(_)), "{behind:?}");
                return commits;
            }
            other => panic!("{other:?}"),
        }
    }
    panic!("it does not end")
}

#[tokio::test]
async fn an_athanor_that_is_erased_leaves_only_what_it_shared() {
    let folder = Folder::new();
    let home = Home::in_folder(&folder.0).await;
    // More rows than one transaction deletes.
    for thread in [home.own, home.other] {
        for from in [0, 240] {
            home.draws(&home.alice, thread, notes(from, 240)).await;
        }
        draws_all(&home, thread).await;
        assert!(folder.rows_of(thread).values().all(|count| *count > 0));
    }
    draws_all(&home, home.shared).await;
    let shared = folder.rows_of(home.shared);
    // What is pressed where others read is told to nobody.
    let is_there = |it: (&String, &usize)| (*it.1 > 0) == (it.0 != "canvas_told");
    assert!(shared.iter().all(is_there), "{shared:?}");

    purging(&home.sanctum, person_of(&home.alice)).await;
    assert!(erases(&home).await >= 2);
    for thread in [home.own, home.other] {
        let left = folder.rows_of(thread);
        assert!(left.values().all(|count| *count == 0), "{left:?}");
    }
    // What she put where others read is that thread's, and what she was
    // answered of it was her own.
    let mut stays = shared;
    stays.insert("canvas_answers".to_owned(), 0);
    assert_eq!(folder.rows_of(home.shared), stays);
    let whole = json!({ "thread": home.shared, "of": { "nodes": ["i"] } });
    let read = home.read(&home.bob, whole).await.is("canvas");
    let (by, blob) = (
        &read["nodes"][0]["by"]["person"],
        &read["assets"][0]["blob"],
    );
    assert_eq!(by, &json!(person_of(&home.alice)));
    let piece = json!({ "thread": home.shared, "blob": blob });
    home.asset(&home.bob, piece).await.is("piece");
}

#[tokio::test]
async fn a_thread_that_is_erased_takes_its_canvas_and_no_other() {
    let folder = Folder::new();
    let home = Home::in_folder(&folder.0).await;
    draws_all(&home, home.shared).await;
    draws_all(&home, home.pair).await;
    let other = folder.rows_of(home.pair);
    let (thread, bob) = (shared_id(home.shared), person_of(&home.bob));
    erasing(&home.sanctum, thread).await;
    let owed = home.sanctum.store().write(Lane::Control, move |tx| {
        let seat = arca::testkit::seated(tx, thread, bob);
        tx.shared(&seat).emit(OutboxRecord {
            kind: sanctum::SHARED_THREAD_PURGING,
            source_id: thread.to_string(),
            source_revision: Revision(1),
            payload: Json::Null,
        })
    });
    let owed: Result<_, StoreError> = owed.await;
    owed.unwrap();
    erases(&home).await;
    // What each person was answered is kept with them, for as long as the key.
    let mut left = folder.rows_of(home.shared);
    assert_eq!(left.remove("canvas_answers"), Some(1));
    assert!(left.values().all(|count| *count == 0), "{left:?}");
    assert_eq!(folder.rows_of(home.pair), other);
}

/// A canvas that cannot be erased is given up on and kept for a person to see
/// to, and so is the athanor: what says whose it was goes after it, and never
/// without it.
#[tokio::test]
async fn an_erasure_that_canvas_gives_up_on_erases_nobody() {
    let folder = Folder::new();
    let home = Home::in_folder(&folder.0).await;
    draws_all(&home, home.own).await;
    let before = folder.rows_of(home.own);
    let stuck = "CREATE TRIGGER stuck BEFORE DELETE ON canvas_nodes \
        BEGIN SELECT RAISE(ABORT, 'it is stuck'); END";
    by_hand(&folder.0, stuck);
    purging(&home.sanctum, person_of(&home.alice)).await;
    for times in 1..MAX_FAILURES {
        let waits = erase(&home.sanctum).await.unwrap();
        assert!(matches!(waits, Delivery::Waits(..)), "{waits:?}");
        let fails = purges(&home.canvas).await.unwrap();
        assert!(
            matches!(fails, Delivery::Failed(_, nth) if nth == times),
            "{fails:?}"
        );
        assert!(home.sanctum.store().parked().await.unwrap().is_empty());
    }
    let waits = erase(&home.sanctum).await.unwrap();
    assert!(matches!(waits, Delivery::Waits(..)), "{waits:?}");
    for gives_up in [
        purges(&home.canvas).await.unwrap(),
        erase(&home.sanctum).await.unwrap(),
    ] {
        assert!(matches!(gives_up, Delivery::Parked(_)), "{gives_up:?}");
    }
    let parked = home.sanctum.store().parked().await.unwrap();
    let mut parked: Vec<_> = parked
        .into_iter()
        .map(|it| (it.consumer, it.scope))
        .collect();
    parked.sort();
    let own = Some(home.scope(&home.alice));
    let both = ["canvas.purge", "sanctum.purge"].map(|it| (it.to_owned(), own));
    assert_eq!(parked, both);
    assert_eq!(folder.rows_of(home.own), before);
    let own = home.athanor(&home.alice);
    let there = format!(
        "SELECT 'athanor' AS name, count(*) AS n FROM sanctum_athanors WHERE athanor_id = '{own}'"
    );
    assert_eq!(folder.counts(&there)["athanor"], 1);
}
