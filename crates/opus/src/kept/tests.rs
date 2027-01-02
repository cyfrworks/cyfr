// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use arca::testkit::{Clock, by_hand, read_by_hand};
use arca::{Delivery, LeaseKeeper, Quota, StorageCeiling};
use prima::digest::Digest;
use prima::json::Value as Json;
use prima::limits::CapacityCeiling;
use prima::task::BoxFuture;
use prima::{EntryRef, ScopeSet, StandingId, ThreadId};
use sanctum::authority::StandingKind;
use sanctum::testing::{people, work_ended};

use super::*;
use crate::ops::feed::CameTo;
use crate::ops::{RunGet, RunGetAnswer, RunHandlers};
use crate::ports::{Called, RunReaders};
use crate::runs::{CLAIM_MS, NewRun, Origin, RunState};
use crate::triggers::tests::{Folder, Home, fetching};
use crate::{feeds, schedules};

const DAY_MS: u64 = 24 * 60 * 60 * 1_000;
const WORKS_WITH: [&str; 4] = ["opus_lines", "opus_pins", "opus_rates", "opus_holds"];
const LEFT: [&str; 5] = [
    "opus_runs",
    "opus_attempts",
    "opus_run_events",
    "opus_uncertain",
    "opus_schedule_occurrences",
];

/// A run of `person`'s that nobody gives out: one that `root` asked for, or
/// none did.
fn admitted(
    rows: &AthanorTx<'_, '_>,
    person: PersonId,
    root: Option<RunId>,
) -> Result<RunId, Refusal> {
    admitted_with(rows, person, root, None)
}

/// The same, whose person had made these `changes`.
fn admitted_with(
    rows: &AthanorTx<'_, '_>,
    person: PersonId,
    root: Option<RunId>,
    changes: Option<&str>,
) -> Result<RunId, Refusal> {
    let id = RunId::mint(1, [7; 10]);
    let new = rows::Admits {
        id,
        entry: &EntryRef::parse("r:local.http:2.0.4").unwrap(),
        manifest: Digest::of(b"it"),
        artifact: Digest::of(b"its bytes"),
        most_output: 1,
        changes,
        function: "api#fetch",
        input: &json::read(b"{}").unwrap(),
        origin: Origin::Interactive,
        person,
        standing: None,
        thread: None,
        under: root.map(|root| (root, root, 1)),
        key: None,
        called: None,
        read_scopes: &ScopeSet::from_iter([rows.scope()]),
        opening: "op",
        claim_until: rows.now().0 + CLAIM_MS,
    };
    rows::admit(rows, &new)?;
    Ok(id)
}

/// A home in a folder, on a clock the test holds, that knows whose its one
/// athanor is.
struct Kept {
    folder: Folder,
    clock: Clock,
    home: Home,
    lease: LeaseKeeper,
}

impl Kept {
    async fn open() -> Self {
        let kept = Self::open_unknown().await;
        kept.knows_whose().await;
        kept
    }

    async fn open_unknown() -> Self {
        let (folder, clock) = (Folder::new(), arca::testkit::clock());
        let (home, lease) = Home::in_folder(&folder.0, &clock).await;
        Self {
            folder,
            clock,
            home,
            lease,
        }
    }

    /// The home is off for so long, with `does` done to its file meanwhile.
    async fn off_for(self, ms: u64, does: &[String]) -> Self {
        let Self {
            folder,
            clock,
            home,
            lease,
        } = self;
        drop(home);
        lease.release().await.unwrap();
        for sql in does {
            by_hand(&folder.0, sql);
        }
        clock.advance_ms(ms);
        let (home, lease) = Home::in_folder(&folder.0, &clock).await;
        Self {
            folder,
            clock,
            home,
            lease,
        }
    }

    async fn knows_whose(&self) {
        let (athanor, person) = (self.home.athanor(), people().seated[0]);
        let known = self.home.store().write(Lane::Normal, move |tx| {
            crate::usage::counts(&tx.home(), athanor, person)
        });
        known.await.unwrap();
    }

    /// Whoever hears of ends hears of every one there was.
    async fn heard(&self) {
        while work_ended(&self.home.sanctum).await.unwrap() != Delivery::Idle {}
    }

    async fn looks(&self) {
        self.home.opus.looks_after_runs(&mut None).await.unwrap();
    }

    /// The home is off for as long as a tree is kept, and open since for so long
    /// that it knows who read what.
    async fn off_for_its_time(self, does: &[String]) -> Self {
        let kept = self.off_for(KEPT_MS - LATELY_MS, does).await;
        kept.clock.advance_ms(LATELY_MS);
        kept
    }

    /// The same, and once more when nobody comes for what they were told of any
    /// longer.
    async fn settles(&self) {
        self.looks().await;
        self.clock.advance_ms(LATELY_MS);
        self.looks().await;
    }

    /// Does the next piece there is, after whoever had the last.
    async fn does_next(&self, last: &mut Option<AthanorId>) -> bool {
        let (mut around, mut within) = (0, BTreeSet::new());
        while around < 2 {
            let looked = self.home.opus.tends_next(last, &mut within).await;
            match looked.unwrap() {
                Looked::Did => return true,
                Looked::Idle => {}
                Looked::Around => around += 1,
            }
        }
        false
    }

    /// The same for as many rounds as it takes.
    async fn finishes(&self) {
        while self.does_next(&mut None).await {}
    }

    async fn begins(&self) -> RunId {
        let opus = self.home.opus.clone();
        let begun = self.home.among(move |rows| {
            let new = NewRun {
                person: people().seated[0],
                standing: None,
                thread: None,
                origin: Origin::Interactive,
                entry: &EntryRef::parse("r:local.http").unwrap(),
                function: "api#fetch",
                input: &json::read(b"{}").unwrap(),
                drew_on: &ScopeSet::new(),
                key: None,
            };
            Ok(opus.begin(rows, new)?.id)
        });
        begun.await
    }

    /// A run that `root` asked for.
    async fn asks(&self, root: RunId) -> RunId {
        let person = people().seated[0];
        let asked = self
            .home
            .among(move |rows| admitted(rows, person, Some(root)));
        asked.await
    }

    async fn ends(&self, run: RunId) {
        self.home.ends(run, RunEnd::Completed(Json::Null)).await;
    }

    async fn is_told(&self, run: RunId) -> bool {
        let told = self
            .home
            .among(move |rows| Ok(rows::view(rows, run)?.is_some()));
        told.await
    }

    /// What the feed `id` says its last run came to, and which that was.
    async fn came_to(&self, id: StandingId) -> (CameTo, Option<RunId>) {
        let last = self.home.among(move |rows| {
            let feed = feeds::find(rows, id)?.unwrap();
            Ok(feed.ran(rows)?.unwrap().0)
        });
        let last = last.await;
        (last.came_to, last.run)
    }

    /// The run the home's one schedule says it last started.
    async fn last(&self) -> Option<RunId> {
        let (opus, athanor) = (self.home.opus.clone(), self.home.athanor());
        let last = self.home.store().write(Lane::Control, move |tx| {
            let rows = tx.athanor(&arca::testkit::athanor(tx, athanor));
            let mut all = schedules::standings(&opus, tx, &rows)?;
            Ok::<_, Refusal>(all.remove(0).schedule.last.unwrap().run)
        });
        last.await.unwrap()
    }

    /// How much their person stores in all.
    async fn stores(&self) -> u64 {
        let blobs = self.home.store().blobs(Arc::new(Ceiling(0)));
        let allowance = blobs.allowance(self.home.athanor()).await.unwrap();
        let all = self.home.store().read(move |tx| allowance.past(tx));
        all.await.unwrap()
    }

    fn asked(&self, sql: &str) -> Vec<Vec<String>> {
        let rows = read_by_hand(&self.folder.0, sql).into_iter();
        rows.map(|row| row.into_iter().map(|(_, value)| value).collect())
            .collect()
    }

    fn count(&self, table: &str, runs: &[RunId]) -> u64 {
        let id = if table == "opus_holds" {
            "root_id"
        } else {
            "run_id"
        };
        let runs: Vec<_> = runs.iter().map(|run| format!("'{run}'")).collect();
        let sql = format!(
            "SELECT count(*) FROM {table} WHERE {id} IN ({})",
            runs.join(", ")
        );
        self.asked(&sql)[0][0].parse().unwrap()
    }

    fn has(&self, tables: &[&str], runs: &[RunId]) -> Vec<bool> {
        let has = |table: &&str| self.count(table, runs) > 0;
        tables.iter().map(has).collect()
    }

    /// The rows there are of the tree under `root`, which has these runs, its
    /// own in the home's list with them, and the bytes of what they were called
    /// with, said and returned.
    fn left(&self, root: RunId, runs: &[RunId]) -> (u64, u64) {
        let rows: u64 = LEFT[..4].iter().map(|table| self.count(table, runs)).sum();
        let listed = u64::from(self.stage(root).is_some());
        let runs: Vec<_> = runs.iter().map(|run| format!("'{run}'")).collect();
        let runs = runs.join(", ");
        let bytes = [
            ("event", "opus_run_events"),
            ("input", "opus_runs"),
            ("changes", "opus_runs"),
            ("output", "opus_runs"),
        ];
        let bytes = bytes.map(|(column, table)| {
            format!(
                "(SELECT coalesce(sum(length(CAST({column} AS BLOB))), 0) FROM {table}
                  WHERE run_id IN ({runs}))"
            )
        });
        let bytes = self.asked(&format!("SELECT {}", bytes.join(" + ")));
        (rows + listed, bytes[0][0].parse().unwrap())
    }

    /// Does the next piece of the tree under `root`, and says how many rows
    /// and bytes went.
    async fn goes_on(&self, root: RunId, runs: &[RunId]) -> (u64, u64) {
        let had = self.left(root, runs);
        assert!(self.does_next(&mut None).await);
        let has = self.left(root, runs);
        (had.0 - has.0, had.1 - has.1)
    }

    /// How far the home is with the tree under `root`, and when it looks at
    /// it next.
    fn stage(&self, root: RunId) -> Option<(String, u64)> {
        let sql =
            format!("SELECT state, coalesce(due_at, 0) FROM opus_trees WHERE root_id = '{root}'");
        let mut found = self.asked(&sql);
        found
            .pop()
            .map(|row| (row[0].clone(), row[1].parse().unwrap()))
    }

    /// `many` events of `run`, each of `bytes` or so.
    fn events(&self, run: RunId, many: u32, bytes: usize) -> String {
        let (athanor, text) = (self.home.athanor(), "x".repeat(bytes));
        format!(
            "WITH RECURSIVE n (n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM n WHERE n < {many})
             INSERT INTO opus_run_events (athanor_id, run_id, seq, event)
             SELECT '{athanor}', '{run}', 100 + n, '{{\"n\":\"{text}\"}}' FROM n"
        )
    }
}

/// What a tree works with is let go of as its root is over, and no sooner. The
/// rest of it is kept for 30 days though its person starts nothing more, and
/// what never ended stays.
#[tokio::test]
async fn a_tree_that_is_over_is_kept_for_thirty_days() {
    let kept = Kept::open().await;
    let goes_on = kept.begins().await;
    kept.home.places(StandingKind::Schedule, fetching()).await;
    let [root] = kept.home.claims().await[..] else {
        panic!("one is due")
    };
    let below = kept.asks(root).await;
    let athanor = kept.home.athanor();
    let mut works_with = Vec::new();
    for run in [root, below] {
        for row in [
            format!(
                "opus_lines (athanor_id, run_id, ask_no, digest, state)
                 VALUES ('{athanor}', '{run}', 1, 'of it', 'denied')"
            ),
            format!(
                "opus_pins (athanor_id, run_id, pin_id, ask_no, origin, address, expires_at)
                 VALUES ('{athanor}', '{run}', 'pin', 1, 'https://a', '1.1.1.1:443', 1)"
            ),
            format!(
                "opus_rates (athanor_id, run_id, bucket, began, taken)
                 VALUES ('{athanor}', '{run}', 'b', 1, 1)"
            ),
            format!(
                "opus_holds (athanor_id, root_id, kind, held_by, held, spent)
                 VALUES ('{athanor}', '{root}', 'emits', '{run}', 0, 1)"
            ),
            format!(
                "opus_uncertain (athanor_id, run_id, op, post_key, state, n)
                 VALUES ('{athanor}', '{run}', 'fetch', 'k', 'unknown', 1)"
            ),
        ] {
            works_with.push(format!("INSERT INTO {row}"));
        }
    }
    let kept = kept.off_for(0, &works_with).await;
    let runs = [root, below];

    kept.ends(below).await;
    kept.heard().await;
    kept.looks().await;
    assert_eq!(kept.has(&WORKS_WITH, &runs), [true; 4]);
    kept.ends(root).await;
    kept.heard().await;
    kept.looks().await;
    assert_eq!(kept.has(&WORKS_WITH, &runs), [false; 4]);
    assert_eq!(kept.has(&LEFT, &runs), [true; 5]);
    assert_eq!(kept.last().await, Some(root));

    kept.clock.advance_ms(KEPT_MS - 1);
    kept.looks().await;
    assert_eq!(kept.has(&LEFT, &runs), [true; 5]);
    kept.clock.advance_ms(1);
    kept.looks().await;
    assert_eq!(kept.has(&LEFT, &runs), [false; 5]);
    assert_eq!((kept.stage(root), kept.last().await), (None, None));
    assert!(kept.is_told(goes_on).await);
}

/// Of a feed whose last run asked its person that is said, and once the run is
/// kept no more that is, and never that none began.
#[tokio::test]
async fn a_feed_says_that_its_last_run_is_kept_no_more_apart_from_one_that_never_began() {
    let kept = Kept::open().await;
    let feed = kept.home.places(StandingKind::Feed, fetching()).await;
    let [run] = kept.home.claims().await[..] else {
        panic!("one is due")
    };
    kept.home.ends(run, RunEnd::Lapsed).await;
    kept.heard().await;
    kept.looks().await;
    assert_eq!(kept.came_to(feed).await, (CameTo::Lapsed, Some(run)));

    kept.clock.advance_ms(KEPT_MS);
    kept.looks().await;
    assert_eq!(kept.came_to(feed).await, (CameTo::Gone, None));
    let none = ["UPDATE opus_feeds SET last_run = NULL".to_owned()];
    let kept = kept.off_for(0, &none).await;
    assert_eq!(kept.came_to(feed).await, (CameTo::Unstarted, None));
}

/// A home that was off for longer than a tree is kept still has what whoever
/// hears of its end has not read, and keeps it for its whole time from when
/// they have.
#[tokio::test]
async fn what_somebody_still_has_to_read_is_kept_however_long_the_home_was_off() {
    let kept = Kept::open().await;
    let root = kept.begins().await;
    kept.ends(root).await;
    let kept = kept.off_for(40 * DAY_MS, &[]).await;
    for _ in 0..3 {
        kept.looks().await;
        assert!(kept.is_told(root).await);
        assert_eq!(kept.stage(root).unwrap().0, "over");
        kept.clock.advance_ms(UNREAD_MS);
    }

    kept.heard().await;
    kept.looks().await;
    let read_at = kept.clock.now().0;
    assert_eq!(
        kept.stage(root),
        Some(("told".to_owned(), read_at + LATELY_MS))
    );
    kept.clock.advance_ms(KEPT_MS - 1);
    kept.looks().await;
    assert!(kept.is_told(root).await);
    kept.clock.advance_ms(1);
    kept.looks().await;
    assert!(!kept.is_told(root).await);
}

/// What still waits for a run that ended, for as long as this is set.
struct Waits(AtomicBool);

impl RunReaders for Waits {
    fn waits(&self, _: &AthanorRead<'_, '_>, _: RunId) -> Result<bool, Refusal> {
        Ok(self.0.load(Ordering::SeqCst))
    }

    fn called(&self, _: &AthanorRead<'_, '_>, _: ThreadId) -> Result<Option<Called>, Refusal> {
        Ok(None)
    }
}

#[tokio::test]
async fn a_run_that_a_turn_waits_for_is_kept_until_the_turn_has_it() {
    let mut kept = Kept::open().await;
    let waits = Arc::new(Waits(AtomicBool::new(false)));
    kept.home.opus.readers = waits.clone();
    let root = kept.begins().await;
    kept.ends(root).await;
    kept.heard().await;
    kept.settles().await;
    assert_eq!(kept.stage(root).unwrap().0, "read");
    // It is taken up again as the home comes back after all that time.
    waits.0.store(true, Ordering::SeqCst);
    kept.clock.advance_ms(KEPT_MS);
    kept.looks().await;
    assert!(kept.is_told(root).await);
    // Once the turn has it, it is kept for its whole time as any other is.
    waits.0.store(false, Ordering::SeqCst);
    kept.clock.advance_ms(UNREAD_MS);
    kept.looks().await;
    kept.clock.advance_ms(KEPT_MS - 1);
    kept.looks().await;
    assert!(kept.is_told(root).await);
    kept.clock.advance_ms(1);
    kept.looks().await;
    assert!(!kept.is_told(root).await);
}

/// However much a tree has, each commit deletes 256 rows of it and no more,
/// of whichever kinds and runs they are, and what was deleted stays so whatever
/// ends the home. Nobody is told of any of it from the first, and what is
/// behind it has its turn.
#[tokio::test]
async fn a_large_tree_goes_in_pieces_and_from_where_it_was() {
    let kept = Kept::open().await;
    let large = kept.begins().await;
    let below = kept.asks(large).await;
    kept.ends(large).await;
    kept.clock.advance_ms(1);
    let small = kept.begins().await;
    kept.ends(small).await;
    kept.heard().await;
    kept.settles().await;
    // The events of the one that goes first leave room for its attempt, and
    // then for no row more.
    let own = u32::try_from(kept.count("opus_run_events", &[below])).unwrap();
    let more = u32::try_from(7 * ROWS).unwrap() - 1 - own;
    let athanor = kept.home.athanor();
    let made = [
        kept.events(below, more, 1_000),
        kept.events(large, 700, 1_000),
        format!(
            "WITH RECURSIVE n (n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM n WHERE n < 300)
             INSERT INTO opus_uncertain (athanor_id, run_id, op, post_key, state, n)
             SELECT '{athanor}', '{large}', 'fetch', 'k' || n, 'unknown', n FROM n"
        ),
        format!(
            "WITH RECURSIVE n (n) AS (SELECT 2 UNION ALL SELECT n + 1 FROM n WHERE n < 300)
             INSERT INTO opus_attempts (athanor_id, run_id, generation, opening, state,
                 holds_credential)
             SELECT '{athanor}', '{large}', n, 'op', 'lost', 0 FROM n"
        ),
    ];
    let mut kept = kept.off_for_its_time(&made).await;
    let runs = [below, large];

    // It is out of sight in one commit, and whole until then.
    assert!(kept.is_told(large).await && kept.is_told(below).await);
    let (all, _) = kept.left(large, &runs);
    assert!(all > 3_000, "{all}");
    assert_eq!(kept.goes_on(large, &runs).await, (0, 0));
    assert!(!kept.is_told(large).await && !kept.is_told(below).await);
    let mut went = 0;
    while kept.stage(large).is_some() {
        let (rows, _) = kept.goes_on(large, &runs).await;
        went += rows;
        assert!(rows == ROWS || went == all, "{rows}");
        if went == 3 * ROWS {
            kept = kept.off_for(0, &[]).await;
            kept.clock.advance_ms(LATELY_MS);
            assert_eq!(kept.left(large, &runs).0, all - went);
            assert!(!kept.is_told(large).await && !kept.is_told(below).await);
        }
    }
    assert_eq!(went, all);
    kept.finishes().await;
    assert_eq!(kept.has(&LEFT[..4], &[large, below, small]), [false; 4]);
    assert_eq!(kept.stage(small), None);
}

/// Of what is large fewer rows go in one commit: as many as come to no more
/// than so many bytes, with what the run returned among them. One that has more
/// by itself goes with no byte of another.
#[tokio::test]
async fn a_piece_of_what_is_large_has_fewer_rows() {
    let kept = Kept::open().await;
    let root = kept.begins().await;
    kept.ends(root).await;
    kept.heard().await;
    kept.settles().await;
    let athanor = kept.home.athanor();
    let made = [
        kept.events(root, 100, 60_000),
        format!(
            "INSERT INTO opus_run_events (athanor_id, run_id, seq, event)
             VALUES ('{athanor}', '{root}', 1000, '{{\"n\":\"{}\"}}')",
            "x".repeat(2 * 1024 * 1024)
        ),
        format!(
            "UPDATE opus_runs SET output = '\"{}\"' WHERE run_id = '{root}'",
            "x".repeat(900_000)
        ),
    ];
    let kept = kept.off_for_its_time(&made).await;
    assert_eq!(kept.goes_on(root, &[root]).await, (0, 0));
    let mut pieces = Vec::new();
    while kept.stage(root).is_some() {
        pieces.push(kept.goes_on(root, &[root]).await);
    }
    let alone: Vec<_> = pieces.iter().filter(|piece| piece.1 > BYTES).collect();
    assert!(matches!(alone[..], [(_, 2_097_160)]), "{pieces:?}");
    // Five of 17 events or so, what is left of them, that one, and the run.
    assert_eq!(pieces.len(), 8, "{pieces:?}");
}

/// However much of one person's is due, another's has its turn after a piece
/// of it.
#[tokio::test]
async fn nobody_waits_behind_all_that_another_ran() {
    let kept = Kept::open().await;
    let mut theirs = Vec::new();
    for _ in 0..3 {
        theirs.push(kept.begins().await);
        kept.ends(theirs[theirs.len() - 1]).await;
    }
    let other = kept.home.beside().await;
    let (athanor, person) = (other.athanor(), people().seated[1]);
    let known = kept.home.store().write(Lane::Normal, move |tx| {
        crate::usage::counts(&tx.home(), athanor, person)
    });
    known.await.unwrap();
    let one = other.among(move |rows| admitted(rows, person, None)).await;
    other.ends(one, RunEnd::Stopped).await;
    kept.heard().await;
    kept.settles().await;
    let events: Vec<_> = theirs
        .iter()
        .map(|run| kept.events(*run, 1_000, 10))
        .collect();
    let kept = kept.off_for_its_time(&events).await;
    assert_eq!(kept.stage(one).unwrap().0, "read");
    let mut last = None;
    for _ in 0..6 {
        assert!(kept.does_next(&mut last).await);
    }
    assert_eq!(kept.stage(one), None);
    assert!(kept.count("opus_run_events", &theirs) >= 2_000);
}

/// What each tree is charged for, by its root.
fn charged(kept: &Kept) -> Vec<(String, u64)> {
    let rows = kept.asked("SELECT root_id, stored_bytes FROM opus_kept ORDER BY root_id");
    let row = |row: Vec<String>| (row[0].clone(), row[1].parse().unwrap());
    rows.into_iter().map(row).collect()
}

/// A policy that lets each person store so many bytes.
struct Ceiling(u64);

impl Quota for Ceiling {
    fn ceiling(&self, _: AthanorId) -> BoxFuture<'_, Result<StorageCeiling, Refusal>> {
        let ceiling = CapacityCeiling::At(self.0).into();
        Box::pin(async { Ok(ceiling) })
    }
}

/// What is kept of a tree is charged to its person once it is over, however
/// often it is looked at, and is theirs again once it is gone. It takes from the
/// room for their files, and is counted though they have none left.
#[tokio::test]
async fn what_is_kept_of_a_tree_is_charged_once_and_given_back_with_it() {
    let kept = Kept::open().await;
    let root = kept.begins().await;
    let below = kept.asks(root).await;
    let events = [kept.events(root, 30, 1_000), kept.events(below, 5, 100)];
    kept.home
        .ends(root, RunEnd::Completed(Json::from("it returned this")))
        .await;
    let kept = kept.off_for(0, &events).await;
    assert_eq!(charged(&kept), []);

    let bytes = kept.left(root, &[root, below]).1;
    assert!(bytes > 30_000, "{bytes}");
    let its = [(root.to_string(), bytes)];
    // What the home came with is theirs too.
    let files = kept.stores().await;
    let fits = async |kept: &Kept, most: u64| {
        let blobs = kept.home.store().blobs(Arc::new(Ceiling(most)));
        let charge = blobs.charge(kept.home.athanor(), 10).await;
        charge
            .map(drop)
            .map_err(|why| why.reason.as_str().to_owned())
    };
    let full = Err("storage_quota_reached".to_owned());
    assert_eq!(fits(&kept, files + 9).await, full);
    assert_eq!(fits(&kept, files + 10).await, Ok(()));
    // Nobody has heard of its end yet, so that it is looked at again and again.
    for _ in 0..3 {
        kept.looks().await;
        assert_eq!(charged(&kept), its);
        kept.clock.advance_ms(UNREAD_MS);
    }
    assert_eq!(fits(&kept, files + bytes + 9).await, full);
    assert_eq!(fits(&kept, files + bytes + 10).await, Ok(()));

    kept.heard().await;
    kept.looks().await;
    assert_eq!(charged(&kept), its);
    kept.clock.advance_ms(KEPT_MS);
    kept.finishes().await;
    assert_eq!((kept.stage(root), charged(&kept)), (None, vec![]));
    assert_eq!(fits(&kept, files + 10).await, Ok(()));
}

/// What waits for the runs that are named here.
#[derive(Default)]
struct WaitsFor(Mutex<Vec<RunId>>);

impl RunReaders for WaitsFor {
    fn waits(&self, _: &AthanorRead<'_, '_>, run: RunId) -> Result<bool, Refusal> {
        Ok(self.0.lock().unwrap().contains(&run))
    }

    fn called(&self, _: &AthanorRead<'_, '_>, _: ThreadId) -> Result<Option<Called>, Refusal> {
        Ok(None)
    }
}

/// A home whose person has some runs that are over, each with as many bytes, in
/// the order they ended in.
struct Full {
    kept: Kept,
    waits: Arc<WaitsFor>,
    runs: Vec<RunId>,
    /// What each run is charged for, and what else is theirs.
    each: u64,
    files: u64,
}

impl Full {
    /// So many of them, where something still waits for those of `unread`.
    async fn new<const N: usize>(unread: [usize; N], many: usize) -> Self {
        let mut kept = Kept::open().await;
        let waits = Arc::new(WaitsFor::default());
        kept.home.opus.readers = waits.clone();
        let mut runs = Vec::new();
        for _ in 0..many {
            let run = kept.begins().await;
            by_hand(&kept.folder.0, &kept.events(run, 10, 1_000));
            runs.push(run);
        }
        *waits.0.lock().unwrap() = unread.map(|n| runs[n]).to_vec();
        for run in &runs {
            kept.ends(*run).await;
            kept.clock.advance_ms(1);
        }
        Self::of(kept, waits, runs).await
    }

    /// The same, of a person whose `runs` are over by now.
    async fn of(kept: Kept, waits: Arc<WaitsFor>, runs: Vec<RunId>) -> Self {
        kept.heard().await;
        kept.settles().await;
        let each = kept.left(runs[0], &runs[..1]).1;
        assert!(each > 10_000, "{each}");
        let files = kept.stores().await - charged(&kept).iter().map(|it| it.1).sum::<u64>();
        Self {
            kept,
            waits,
            runs,
            each,
            files,
        }
    }

    /// They may store their files and so much more.
    fn may(&mut self, more: u64) -> arca::Blobs {
        let ceiling = Arc::new(Ceiling(self.files + more));
        self.kept.home.opus.blobs = self.kept.home.store().blobs(ceiling);
        self.kept.home.opus.blobs.clone()
    }

    fn stages(&self) -> Vec<String> {
        let stages = self.runs.iter().map(|run| self.kept.stage(*run));
        let name = |stage: Option<(String, u64)>| stage.map_or("gone".to_owned(), |it| it.0);
        stages.map(name).collect()
    }

    fn charged(&self) -> u64 {
        charged(&self.kept).iter().map(|it| it.1).sum()
    }
}

/// While a person stores more than they may, those of their runs that ended
/// first go before their time, in one commit with the room they give back, and
/// no more of them than that takes. None goes that goes on or that somebody has
/// yet to read. A person with no such limit keeps every one.
#[tokio::test]
async fn the_oldest_finished_runs_give_way_to_what_their_person_stores() {
    let mut full = Full::new([0], 4).await;
    let goes_on = full.kept.begins().await;
    let each = full.each;
    assert_eq!(full.stages(), ["over", "read", "read", "read"]);
    assert_eq!(full.charged(), 4 * each);

    // One byte past it, the first that may goes, and the others stay.
    full.may(4 * each - 1);
    assert!(full.kept.does_next(&mut None).await);
    assert_eq!(full.charged(), 3 * each);
    assert_eq!(full.stages(), ["over", "going", "read", "read"]);
    assert!(!full.kept.is_told(full.runs[1]).await);
    full.kept.looks().await;
    assert_eq!(full.stages(), ["over", "gone", "read", "read"]);

    // One that somebody has to read again by then is passed over, and is no
    // room for a file any more. They still start what they like.
    full.waits.0.lock().unwrap().push(full.runs[2]);
    let blobs = full.may(0);
    full.kept.looks().await;
    assert_eq!(full.stages(), ["over", "gone", "over", "gone"]);
    assert_eq!(full.charged(), 2 * each);
    let own = full.kept.home.athanor();
    assert!(blobs.charge(own, 1).await.is_err());
    let started = full.kept.begins().await;
    full.waits.0.lock().unwrap().clear();
    full.kept.clock.advance_ms(UNREAD_MS);
    full.kept.settles().await;
    assert_eq!(full.stages(), ["gone"; 4]);
    assert!(full.kept.is_told(goes_on).await && full.kept.is_told(started).await);
}

/// A file has all the room that what may go takes, and no more, and nothing
/// goes for one that is not there in the end: not as it is charged for, and not
/// as its bytes are stored.
#[tokio::test]
async fn an_upload_that_is_given_up_has_no_run_go() {
    let mut full = Full::new([0], 3).await;
    let (each, own) = (full.each, full.kept.home.athanor());
    let blobs = full.may(3 * each);
    let past = blobs.charge(own, 2 * each + 1).await.err().unwrap();
    assert_eq!(past.reason.as_str(), "storage_quota_reached");
    let charge = blobs.charge(own, 2 * each).await.unwrap();
    full.kept.looks().await;
    let bytes = vec![7; usize::try_from(2 * each).unwrap()];
    let staged = blobs.stage(ScopeId::Athanor(own), &charge, bytes).await;
    let staged = staged.unwrap();
    full.kept.looks().await;
    assert_eq!(full.stages(), ["over", "read", "read"]);
    drop((staged, charge));
    full.kept.looks().await;
    assert_eq!(full.stages(), ["over", "read", "read"]);
}

/// Which goes first is when it ended, however late it was read.
#[tokio::test]
async fn a_run_that_was_read_late_still_goes_before_a_newer_one() {
    let mut full = Full::new([0], 2).await;
    assert_eq!(full.stages(), ["over", "read"]);
    full.waits.0.lock().unwrap().clear();
    full.kept.clock.advance_ms(UNREAD_MS);
    full.kept.settles().await;
    assert_eq!(full.stages(), ["read", "read"]);
    full.may(2 * full.each - 1);
    full.kept.looks().await;
    assert_eq!(full.stages(), ["gone", "read"]);
}

/// None goes for a while after its end was told, or somebody read it: they may
/// be about to say that they wait for it, or be half through. A home that was
/// just opened does not know who was.
#[tokio::test]
async fn a_run_that_was_read_of_late_does_not_give_way() {
    let mut full = Full::new([], 2).await;
    let own = full.kept.home.athanor();
    let told = full.kept.begins().await;
    full.kept.ends(told).await;
    full.kept.heard().await;
    full.runs.push(told);
    let now = || full.kept.clock.now().0;
    full.kept.home.opus.lately.reads(full.runs[0], now());
    let blobs = full.may(0);
    full.kept.looks().await;
    assert_eq!(full.stages(), ["told", "gone", "told"]);
    assert!(blobs.charge(own, 1).await.is_err());
    // It is read on shortly before that is over.
    full.kept.clock.advance_ms(LATELY_MS - 1);
    let now = full.kept.clock.now().0;
    full.kept.home.opus.lately.reads(full.runs[0], now);
    full.kept.clock.advance_ms(1);
    full.kept.looks().await;
    assert_eq!(full.stages(), ["told", "gone", "gone"]);
    full.kept.clock.advance_ms(LATELY_MS - 1);
    full.kept.looks().await;
    assert_eq!(full.stages(), ["gone"; 3]);

    let full = Full::new([], 1).await;
    let mut full = Full {
        kept: full.kept.off_for(0, &[]).await,
        ..full
    };
    full.may(0);
    full.kept.clock.advance_ms(LATELY_MS - 1);
    full.kept.looks().await;
    assert_eq!(full.stages(), ["read"]);
    full.kept.clock.advance_ms(1);
    full.kept.looks().await;
    assert_eq!(full.stages(), ["gone"]);
}

/// Whoever reads a run again and again has it stay for no longer than an hour
/// from the first time, however far apart the readings are and also where one
/// begins as the last is over, with a sweep every 30 seconds between them. It is
/// so where room is needed and where its own time is up.
#[tokio::test]
async fn a_run_is_not_kept_by_reading_it_again_and_again() {
    let (sweeps, minute) = (30 * 1_000, 60 * 1_000);
    for (every, is_past) in [9 * minute, LATELY_MS, LATELY_MS + 1, 59 * minute]
        .into_iter()
        .flat_map(|every| [(every, true), (every, false)])
    {
        let how = format!("every {every} ms, over their limit: {is_past}");
        let mut full = Full::new([], 1).await;
        let root = full.runs[0];
        if is_past {
            full.may(0);
        } else {
            full.kept.clock.advance_ms(KEPT_MS - LATELY_MS - 1);
        }
        let begun = full.kept.clock.now().0;
        let (mut reads_at, mut sweeps_at) = (begun, begun + sweeps / 2);
        while full.stages() != ["gone"] {
            let next = reads_at.min(sweeps_at);
            assert!(next <= begun + HELD_MS + sweeps, "{how}");
            full.kept.clock.advance_ms(next - full.kept.clock.now().0);
            if next == reads_at {
                full.kept.home.opus.lately.reads(root, next);
                reads_at += every;
            } else {
                full.kept.looks().await;
                sweeps_at += sweeps;
            }
        }
        // For as long as no sweep came between two readings, and no longer.
        let held = full.kept.clock.now().0 - begun;
        let least = if every < LATELY_MS + sweeps {
            HELD_MS
        } else {
            LATELY_MS
        };
        assert!((least..=least + sweeps).contains(&held), "{how}: {held}");
    }
}

/// Once nobody has read it for an hour the next who does has as long as anyone.
#[tokio::test]
async fn a_run_that_was_read_long_ago_is_held_for_its_next_reader() {
    let mut full = Full::new([], 1).await;
    let root = full.runs[0];
    for left in [1, 0] {
        full.kept.home.opus.lately = Arc::default();
        let read = |full: &Full| {
            let now = full.kept.clock.now().0;
            full.kept.home.opus.lately.reads(root, now);
        };
        read(&full);
        full.kept.clock.advance_ms(HELD_MS - left);
        read(&full);
        let now = full.kept.clock.now().0;
        let until = full.kept.home.opus.lately.until(root, now);
        let expected = if left == 0 { LATELY_MS } else { 1 };
        assert_eq!(until, Some(now + expected));
    }
    full.may(0);
    full.kept.looks().await;
    assert_eq!(full.stages(), ["told"]);
}

/// A home that opens as a run's time is up does not know who was reading it,
/// and has it stay for as long as they may be. It gives it no time beside that.
#[tokio::test]
async fn a_run_whose_time_is_up_as_the_home_opens_stays_a_little_longer() {
    let full = Full::new([], 1).await;
    let root = full.runs[0];
    let kept = full.kept.off_for(KEPT_MS, &[]).await;
    kept.looks().await;
    assert!(kept.is_told(root).await);
    kept.clock.advance_ms(LATELY_MS - 1);
    kept.looks().await;
    assert!(kept.is_told(root).await);
    kept.clock.advance_ms(1);
    kept.looks().await;
    assert_eq!(kept.stage(root), None);
}

/// Which ended first is in what order they did. One that ended while the clock
/// was ahead goes before those that ended once it was set right.
#[tokio::test]
async fn a_run_that_ended_by_a_clock_that_was_ahead_goes_before_a_newer_one() {
    let kept = Kept::open().await;
    let mut runs = Vec::new();
    for _ in 0..3 {
        let run = kept.begins().await;
        by_hand(&kept.folder.0, &kept.events(run, 10, 1_000));
        runs.push(run);
    }
    kept.clock.advance_ms(DAY_MS);
    kept.ends(runs[0]).await;
    kept.clock.set_back_ms(DAY_MS);
    // At the same time, and not in the order they began in.
    kept.ends(runs[2]).await;
    kept.ends(runs[1]).await;
    let mut full = Full::of(kept, Arc::default(), runs).await;
    for left in [["gone", "read", "read"], ["gone", "read", "gone"]] {
        let gone = left.iter().filter(|it| **it == "gone").count() as u64;
        full.may((3 - gone) * full.each);
        full.kept.looks().await;
        assert_eq!(full.stages(), left);
    }
}

/// Nor does it wait longer than a newer one where it had been told of by then:
/// its ten minutes are of the time as it is now.
#[tokio::test]
async fn a_run_that_was_told_of_by_a_clock_that_was_ahead_goes_before_a_newer_one() {
    for ahead in [HELD_MS / 2, DAY_MS] {
        let kept = Kept::open().await;
        let mut runs = Vec::new();
        for _ in 0..2 {
            let run = kept.begins().await;
            by_hand(&kept.folder.0, &kept.events(run, 10, 1_000));
            runs.push(run);
        }
        kept.clock.advance_ms(ahead);
        kept.ends(runs[0]).await;
        kept.heard().await;
        kept.looks().await;
        assert_eq!(kept.stage(runs[0]).unwrap().0, "told");
        kept.clock.set_back_ms(ahead);
        kept.ends(runs[1]).await;
        let mut full = Full::of(kept, Arc::default(), runs).await;
        full.may(2 * full.each - 1);
        full.kept.looks().await;
        assert_eq!(full.stages(), ["gone", "read"], "{ahead}");
    }
}

/// The home may write down that a run ended while its person's rows are out of
/// reach. It has its place among the others from then on, whenever its rows say
/// so too and in whatever order they come to.
#[tokio::test]
async fn runs_whose_ends_were_kept_for_them_go_in_the_order_of_those() {
    let kept = Kept::open().await;
    let mut runs = Vec::new();
    for _ in 0..3 {
        let run = kept.begins().await;
        by_hand(&kept.folder.0, &kept.events(run, 10, 1_000));
        runs.push(run);
    }
    // They are written down by their ids, and those are not in that order.
    runs.sort_by_key(|run| std::cmp::Reverse(run.to_string()));
    for run in runs[..2].iter().copied() {
        let ends = kept.home.among(move |rows| {
            let leaves = rows::Leaves {
                written: false,
                kill: false,
                kept_until: rows.now().0,
            };
            Ok(rows::end_live(rows, run, &RunEnd::Stopped, &leaves)?)
        });
        assert!(ends.await);
    }
    // One that ends in its rows meanwhile is behind them.
    kept.home.ends(runs[2], RunEnd::Stopped).await;
    let kept = kept.off_for(1_000, &[]).await;
    assert!(!kept.home.among(crate::runs::written_down).await);
    let mut full = Full::of(kept, Arc::default(), runs).await;
    for left in [["gone", "read", "read"], ["gone", "gone", "read"]] {
        let gone = left.iter().filter(|it| **it == "gone").count() as u64;
        full.may((3 - gone) * full.each);
        full.kept.looks().await;
        assert_eq!(full.stages(), left);
    }
}

/// Nobody can say whether something waits for a run.
struct Unsure;

impl RunReaders for Unsure {
    fn waits(&self, _: &AthanorRead<'_, '_>, _: RunId) -> Result<bool, Refusal> {
        Err(StoreError::Timeout.into())
    }

    fn called(&self, _: &AthanorRead<'_, '_>, _: ThreadId) -> Result<Option<Called>, Refusal> {
        Ok(None)
    }
}

/// What could not be done of a run by a clock that was ahead is done no sooner
/// for that: one that was told of has its ten minutes from when the clock was set
/// right, whatever its person stores.
#[tokio::test]
async fn a_run_that_was_told_of_keeps_its_ten_minutes_as_the_clock_is_set_right() {
    let mut full = Full::new([], 1).await;
    let told = full.kept.begins().await;
    full.kept.ends(told).await;
    full.kept.heard().await;
    full.kept.looks().await;
    full.runs.push(told);
    let due = full.kept.clock.now().0 + LATELY_MS;
    assert_eq!(full.kept.stage(told), Some(("told".to_owned(), due)));
    full.kept.clock.advance_ms(HELD_MS);
    full.kept.home.opus.readers = Arc::new(Unsure);
    full.kept.looks().await;
    let due = full.kept.clock.now().0 + TROUBLE_MS;
    assert_eq!(full.kept.stage(told), Some(("told".to_owned(), due)));

    full.kept.home.opus.readers = full.waits.clone();
    full.kept.clock.set_back_ms(HELD_MS);
    full.may(0);
    for (after, left) in [(0, "told"), (LATELY_MS - 1, "told"), (1, "gone")] {
        full.kept.clock.advance_ms(after);
        full.kept.looks().await;
        assert_eq!(full.stages(), ["gone", left], "{after}");
    }
}

/// Nor is one that is kept looked at before the rest of its thirty days is over.
#[tokio::test]
async fn a_run_that_is_kept_has_the_rest_of_its_time_as_the_clock_is_set_right() {
    let mut full = Full::new([], 1).await;
    let root = full.runs[0];
    let up = full.kept.stage(root).unwrap().1;
    full.kept.clock.advance_ms(up - full.kept.clock.now().0);
    full.kept.home.opus.readers = Arc::new(Unsure);
    full.kept.looks().await;
    let due = up + TROUBLE_MS;
    assert_eq!(full.kept.stage(root), Some(("read".to_owned(), due)));

    full.kept.home.opus.readers = full.waits.clone();
    full.kept.clock.set_back_ms(DAY_MS);
    full.kept.looks().await;
    assert_eq!(full.kept.stage(root), Some(("read".to_owned(), due)));
    full.kept.clock.advance_ms(DAY_MS + TROUBLE_MS);
    full.kept.looks().await;
    assert_eq!(full.stages(), ["gone"]);
}

/// One that waited long enough for whoever was told of it goes before a newer
/// one that was found so sooner, in the first round that looks at either.
#[tokio::test]
async fn an_older_run_that_may_go_by_now_goes_before_a_newer_one() {
    let mut full = Full::new([0], 2).await;
    full.waits.0.lock().unwrap().clear();
    full.kept.clock.advance_ms(UNREAD_MS);
    full.kept.looks().await;
    assert_eq!(full.stages(), ["told", "read"]);
    full.kept.clock.advance_ms(LATELY_MS);
    full.may(2 * full.each - 1);
    full.kept.looks().await;
    assert_eq!(full.stages(), ["gone", "read"]);
}

/// A home that kept its list before anything was charged has it as it was: what
/// goes on does, what was going goes, and what had been read is counted now.
#[tokio::test]
async fn the_list_of_a_home_that_charged_nothing_is_taken_over() {
    let kept = Kept::open().await;
    let mut runs = Vec::new();
    for _ in 0..3 {
        runs.push(kept.begins().await);
    }
    let [read, going, open] = runs[..] else {
        unreachable!()
    };
    kept.ends(read).await;
    kept.ends(going).await;
    kept.heard().await;
    let (athanor, now) = (kept.home.athanor(), kept.clock.now().0);
    let named = |name: &str| {
        let mut all = crate::DOMAIN.migrations.iter();
        let of = all.find(|it| it.name.split_once('_').unwrap().1 == name);
        of.unwrap().sql
    };
    let (list, _) = named("kept_runs").split_once("-- `history` is").unwrap();
    let before = [
        "DROP TABLE opus_trees; DROP TABLE opus_kept;".to_owned(),
        list.to_owned(),
        format!(
            "INSERT INTO opus_trees (root_id, athanor_id, said, state, due_at) VALUES
             ('{read}', '{athanor}', 0, 'read', {now}), ('{going}', '{athanor}', 0, 'going', 0),
             ('{open}', '{athanor}', 0, 'open', NULL)"
        ),
        named("charged_runs").to_owned(),
    ];
    let kept = kept.off_for(0, &before).await;
    let ended = "SELECT 1 FROM opus_trees t JOIN opus_runs r ON r.run_id = t.root_id
        WHERE t.ended_at = r.ended_at";
    assert_eq!(kept.asked(ended).len(), 2);
    kept.looks().await;
    assert_eq!(kept.stage(going), None);
    assert_eq!(kept.stage(open).unwrap().0, "open");
    assert_eq!(kept.stage(read).unwrap().0, "told");
    assert_eq!(
        charged(&kept),
        [(read.to_string(), kept.left(read, &[read]).1)]
    );
    kept.ends(open).await;
    kept.heard().await;
    kept.looks().await;
    assert_eq!(kept.stage(open).unwrap().0, "told");
}

/// What a run returned is read a piece at a time, and stays for whoever has the
/// first of it to read on, though its person is over what they may store.
#[tokio::test]
async fn a_result_that_is_being_read_stays_to_its_last_piece() {
    let mut home = Home::open().await;
    let (athanor, person) = (home.athanor(), people().seated[0]);
    let root = home.among(move |rows| admitted(rows, person, None)).await;
    // Each is written longer in an answer than it is kept, and longer once more.
    let returned = "\"x\n".repeat(17_000);
    home.ends(root, RunEnd::Completed(Json::from(returned.as_str())))
        .await;
    let known = home.store().write(Lane::Normal, move |tx| {
        crate::usage::counts(&tx.home(), athanor, person)
    });
    known.await.unwrap();
    while work_ended(&home.sanctum).await.unwrap() != Delivery::Idle {}
    for _ in 0..2 {
        home.opus.looks_after_runs(&mut None).await.unwrap();
        home.clock.advance_ms(LATELY_MS);
    }
    let (mut read, mut from) = (String::new(), None::<u64>);
    loop {
        let args = match from {
            None => serde_json::json!({ "run": root }),
            Some(from) => serde_json::json!({ "run": root, "from": from }),
        };
        let call = home.admits::<RunGet>(args).await;
        let answer = RunHandlers::get(&home.opus, call).await.unwrap();
        let told = prima::answer::bytes(&answer);
        assert!(told <= prima::answer::MAX_RESULT_BYTES, "{told}");
        let RunGetAnswer::Run { output, next, .. } = answer;
        read.push_str(&output.unwrap());
        // From the first piece on they are over what they may store.
        home.opus.blobs = home.store().blobs(Arc::new(Ceiling(0)));
        home.opus.looks_after_runs(&mut None).await.unwrap();
        from = next;
        if from.is_none() {
            break;
        }
    }
    assert_eq!(read, json::write(&Json::from(returned.as_str())));
    home.clock.advance_ms(LATELY_MS);
    home.opus.looks_after_runs(&mut None).await.unwrap();
    let told = home.among(move |rows| Ok(rows::view(rows, root)?.is_some()));
    assert!(!told.await);
}

/// What describes a run may be longer than a turn is told at once. It comes with
/// the first piece of what the run returned, and every piece after that goes on.
#[tokio::test]
async fn what_a_run_returned_is_read_to_its_end_whatever_describes_it() {
    let home = Home::open().await;
    let person = people().seated[0];
    // A text and a list, each of which is too long by itself.
    let (text, item) = ("x".repeat(40_000), "x".repeat(100));
    let list = format!("\"{item}\",").repeat(400);
    let changes = format!(
        r#"{{"list":[{}],"text":"{text}","tone":"calm"}}"#,
        &list[..list.len() - 1]
    );
    let root = home.among(move |rows| admitted_with(rows, person, None, Some(&changes)));
    let root = root.await;
    let returned = Json::from("y".repeat(50_000).as_str());
    let whole = json::write(&returned);
    home.ends(root, RunEnd::Completed(returned)).await;
    let (mut read, mut from) = (String::new(), 0);
    loop {
        let args = serde_json::json!({ "run": root, "from": from });
        let call = home.admits::<RunGet>(args).await;
        let answer = RunHandlers::get(&home.opus, call).await.unwrap();
        // As the Aqua reads it.
        let told = json::text(&answer).unwrap();
        let told = json::write(&prima::answer::told(json::read(told.as_bytes()).unwrap()));
        assert!(
            told.len() <= prima::answer::MAX_RESULT_BYTES,
            "{}",
            told.len()
        );
        let told: serde_json::Value = serde_json::from_str(&told).unwrap();
        let told = &told["run"];
        let changed = serde_json::json!({
            "left_out": { "list": 41_201, "text": 40_002 }, "tone": "calm",
        });
        assert_eq!(
            told.get("changes"),
            (from == 0).then_some(&changed),
            "{from}"
        );
        read.push_str(told["output"].as_str().unwrap());
        let next = told["next"].as_u64();
        match next {
            Some(next) => from = next,
            None => break,
        }
    }
    assert_eq!(read, whole);
}

/// Room is made before any of what is merely looked at again, however much of
/// that there is.
#[tokio::test]
async fn room_is_made_before_what_is_unread_is_looked_at_again() {
    let mut full = Full::new([0, 1, 2, 3, 4, 5, 6, 7], 9).await;
    full.may(9 * full.each - 1);
    full.kept.clock.advance_ms(UNREAD_MS);
    let mut last = None;
    assert!(full.kept.does_next(&mut last).await);
    assert_eq!(full.stages()[8], "going");
    assert!(full.stages()[..8].iter().all(|stage| stage == "over"));
}

/// A policy that cannot say what one of them may store.
struct Unsaid(AthanorId);

impl Quota for Unsaid {
    fn ceiling(&self, payer: AthanorId) -> BoxFuture<'_, Result<StorageCeiling, Refusal>> {
        let is_unsaid = payer == self.0;
        let ceiling = StorageCeiling::in_transaction(move |_| {
            if is_unsaid {
                Err(StoreError::Timeout)
            } else {
                Ok(CapacityCeiling::At(0))
            }
        });
        Box::pin(async { Ok(ceiling) })
    }
}

/// One of whom it cannot be told what they store is passed over: the round goes
/// on, with what else is due of theirs and with everybody else.
#[tokio::test]
async fn one_whose_sum_does_not_come_keeps_nobody_waiting() {
    let mut full = Full::new([], 1).await;
    let own = full.kept.home.athanor();
    let other = full.kept.home.beside().await;
    let (athanor, person) = (other.athanor(), people().seated[1]);
    let known = full.kept.home.store().write(Lane::Normal, move |tx| {
        crate::usage::counts(&tx.home(), athanor, person)
    });
    known.await.unwrap();
    let theirs = other.among(move |rows| admitted(rows, person, None)).await;
    other
        .ends(theirs, RunEnd::Completed(Json::from("theirs")))
        .await;
    full.kept.heard().await;
    full.kept.settles().await;
    let mine = full.kept.begins().await;
    full.kept.ends(mine).await;
    full.kept.heard().await;
    full.kept.home.opus.blobs = full.kept.home.store().blobs(Arc::new(Unsaid(own)));
    full.kept.looks().await;
    assert_eq!(full.stages(), ["read"]);
    assert_eq!(full.kept.stage(mine).unwrap().0, "told");
    assert_eq!(full.kept.stage(theirs), None);
}

/// A home that ran things before it kept such rows counts them once it is open,
/// in as many commits as that takes and from where it was. Each has no more
/// bytes than it may, but for one row that has more by itself.
#[tokio::test]
async fn what_was_kept_before_is_charged_once_the_home_is_open() {
    let kept = Kept::open().await;
    let (large, small) = (kept.begins().await, kept.begins().await);
    let below = kept.asks(large).await;
    kept.ends(large).await;
    kept.ends(small).await;
    kept.heard().await;
    let before = [
        kept.events(large, 900, 100),
        kept.events(below, 60, 60_000),
        format!(
            "UPDATE opus_runs SET output = '\"{}\"', changes = '{{\"at\":1}}' WHERE run_id = '{below}'",
            "x".repeat(1_500_000)
        ),
        "DELETE FROM opus_trees".to_owned(),
        "UPDATE opus_usage_athanors SET history = '', history_at = 0".to_owned(),
    ];
    let mut kept = kept.off_for(0, &before).await;
    let counted = |kept: &Kept| -> u64 {
        let all = "SELECT coalesce((SELECT k.stored_bytes FROM opus_kept k
                WHERE k.root_id = t.root_id), t.counted) FROM opus_trees t";
        let all = kept.asked(all).into_iter();
        all.map(|row| row[0].parse::<u64>().unwrap()).sum()
    };
    let (mut had, mut pieces) = (0, Vec::new());
    while kept.does_next(&mut None).await {
        let has = counted(&kept);
        pieces.push(has - had);
        had = has;
        // It is another opening's each time.
        kept = kept.off_for(0, &[]).await;
    }
    // Their history, four pieces of 256 rows and more for those that are large.
    assert!((6..40).contains(&pieces.len()), "{pieces:?}");
    let alone: Vec<_> = pieces.iter().filter(|piece| **piece > BYTES).collect();
    assert!(matches!(alone[..], [1_500_000..1_500_100]), "{pieces:?}");
    let mut all = [
        (large.to_string(), kept.left(large, &[large, below]).1),
        (small.to_string(), kept.left(small, &[small]).1),
    ];
    all.sort();
    assert_eq!(charged(&kept), all);
}

/// What was there before the home had its list is taken up behind whoever
/// opens it, so many runs at a time, once the home knows whose it is.
#[tokio::test]
async fn an_athanors_history_is_taken_up_once_its_person_is_known() {
    let kept = Kept::open_unknown().await;
    let mut past = Vec::new();
    for _ in 0..3 {
        let root = kept.begins().await;
        kept.ends(root).await;
        past.push(root);
    }
    let goes_on = kept.begins().await;
    kept.heard().await;
    let (athanor, root) = (kept.home.athanor(), past[0]);
    // As many more, by their rows alone, as take three commits to look at.
    let more = format!(
        "WITH RECURSIVE n (n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM n WHERE n < {})
         INSERT INTO opus_runs (athanor_id, run_id, entry, manifest, function, origin, root_id,
             depth, read_scopes, started_at, ended, ended_at)
         SELECT athanor_id, printf('exec_00000000-0000-7000-8000-%012d', n), entry, manifest,
             function, origin, printf('exec_00000000-0000-7000-8000-%012d', n), 0, read_scopes,
             started_at, 'completed', ended_at
         FROM n JOIN opus_runs ON run_id = '{root}' AND athanor_id = '{athanor}'",
        2 * LOOKED_AT
    );
    let before = ["DELETE FROM opus_trees".to_owned(), more];
    let kept = kept.off_for(0, &before).await;
    // Nobody knows whose they are, and the person starts nothing.
    kept.looks().await;
    assert!(kept.asked("SELECT 1 FROM opus_trees").is_empty());

    kept.knows_whose().await;
    kept.finishes().await;
    kept.clock.advance_ms(LATELY_MS);
    kept.finishes().await;
    let over = "SELECT count(*) FROM opus_trees WHERE state = 'read'";
    assert_eq!(kept.asked(over)[0][0], (2 * LOOKED_AT + 3).to_string());
    let looked = "SELECT 1 FROM opus_usage_athanors WHERE history IS NOT NULL";
    assert!(kept.asked(looked).is_empty());
    assert_eq!(kept.stage(goes_on), None);

    kept.clock.advance_ms(KEPT_MS);
    kept.finishes().await;
    assert_eq!(kept.has(&LEFT[..1], &past), [false]);
    assert_eq!(
        kept.asked("SELECT run_id FROM opus_runs"),
        [[goes_on.to_string()]]
    );
}

/// A clock that was ahead gives no tree a longer time than one that ends now
/// has, and no other tree waits behind it.
#[tokio::test]
async fn a_clock_that_is_set_back_makes_no_deadline_later() {
    let kept = Kept::open().await;
    let before = kept.begins().await;
    kept.clock.advance_ms(10 * DAY_MS);
    kept.ends(before).await;
    kept.heard().await;
    kept.looks().await;
    kept.clock.set_back_ms(10 * DAY_MS);
    let after = kept.begins().await;
    kept.ends(after).await;
    kept.heard().await;
    kept.looks().await;
    let due = kept.clock.now().0 + LATELY_MS;
    for root in [before, after] {
        assert_eq!(kept.stage(root), Some(("told".to_owned(), due)));
    }
    kept.clock.advance_ms(KEPT_MS);
    kept.looks().await;
    assert!(!kept.is_told(before).await && !kept.is_told(after).await);
}

/// Nor does one that ended by such a clock keep what it worked with, or wait
/// to be looked at or deleted, until that time has come, however little ahead
/// the clock was.
#[tokio::test]
async fn a_tree_that_ended_by_a_clock_that_was_ahead_is_looked_at_now() {
    for ahead in [10 * DAY_MS, NOT_IN_MS / 2, 1] {
        let kept = Kept::open().await;
        let root = kept.begins().await;
        kept.clock.advance_ms(ahead);
        kept.ends(root).await;
        kept.heard().await;
        kept.clock.set_back_ms(ahead);
        kept.looks().await;
        let due = kept.clock.now().0 + LATELY_MS;
        assert_eq!(kept.stage(root), Some(("told".to_owned(), due)), "{ahead}");

        kept.settles().await;
        kept.clock.advance_ms(KEPT_MS + ahead);
        assert!(kept.does_next(&mut None).await);
        assert_eq!(kept.stage(root).unwrap().0, "going");
        kept.clock.set_back_ms(ahead);
        kept.looks().await;
        assert_eq!(kept.stage(root), None, "{ahead}");
    }
}

/// So many of those the home knows are looked at in one read, whether or not
/// anything of theirs is due, and none of them keeps another waiting. A time
/// their history has from a clock that was ahead is none to wait for.
#[tokio::test]
async fn those_the_home_knows_are_gone_through_a_few_at_a_time() {
    let kept = Kept::open().await;
    let root = kept.begins().await;
    kept.ends(root).await;
    kept.heard().await;
    let now = kept.clock.now().0;
    let person = people().seated[0];
    let many = |first: &str, many: u64, history: &str, at: u64| {
        format!(
            "WITH RECURSIVE n (n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM n WHERE n < {many})
             INSERT INTO opus_usage_athanors (athanor_id, person_id, history, history_at)
             SELECT printf('ath_{first}-%012d', n), '{person}', {history}, {at} FROM n"
        )
    };
    let made = [
        "UPDATE opus_usage_athanors SET history = NULL".to_owned(),
        many("00000000-0000-7000-8000", TURNS_AT_ONCE, "NULL", 0),
        many(
            "00000000-0000-7000-8001",
            TURNS_AT_ONCE,
            "''",
            now + NOT_IN_MS,
        ),
        many("ffffffff-ffff-7fff-bffe", 3, "''", now + 10 * DAY_MS),
        many("ffffffff-ffff-7fff-bfff", 2 * TURNS_AT_ONCE, "NULL", 0),
    ];
    let kept = kept.off_for(0, &made).await;
    let mut last = None;
    let mut looked = Vec::new();
    while !matches!(looked.last(), Some(Looked::Around)) {
        let mut within = BTreeSet::new();
        let next = kept.home.opus.tends_next(&mut last, &mut within);
        looked.push(next.await.unwrap());
        if looked.len() == 3 {
            assert_eq!(kept.stage(root).unwrap().0, "told");
        }
    }
    use Looked::{Around, Did, Idle};
    assert!(
        matches!(
            looked[..],
            [Idle, Idle, Did, Did, Did, Did, Idle, Idle, Around]
        ),
        "{looked:?}"
    );
    // Nobody is let in there, so that they wait as any other does.
    let latest = kept.clock.now().0 + NOT_IN_MS;
    let ahead = format!("SELECT 1 FROM opus_usage_athanors WHERE history_at > {latest}");
    assert!(kept.asked(&ahead).is_empty());
}

/// However many trees such a clock gave their time, so many are set right in
/// one commit, and what is due by now goes meanwhile.
#[tokio::test]
async fn what_is_due_goes_while_a_clock_s_mistake_is_mended() {
    let kept = Kept::open().await;
    let due = kept.begins().await;
    kept.ends(due).await;
    kept.heard().await;
    kept.settles().await;
    let (athanor, many) = (kept.home.athanor(), 3 * ROWS);
    let ahead = kept.clock.now().0 + 100 * DAY_MS;
    let trees = format!(
        "WITH RECURSIVE n (n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM n WHERE n < {many})
         INSERT INTO opus_trees (root_id, athanor_id, said, state, due_at, ended_at, kept_until)
         SELECT 'tree ' || n, '{athanor}', 0, 'read', {ahead}, 1, {ahead} FROM n"
    );
    let kept = kept.off_for_its_time(&[trees]).await;
    let late = |kept: &Kept| {
        let latest = kept.clock.now().0 + KEPT_MS;
        let sql = format!("SELECT count(*) FROM opus_trees WHERE due_at > {latest}");
        kept.asked(&sql)[0][0].parse::<u64>().unwrap()
    };
    assert_eq!(late(&kept), many);
    assert!(kept.home.opus.sets_back().await.unwrap());
    assert_eq!(late(&kept), many - ROWS);
    assert!(kept.is_told(due).await);
    kept.looks().await;
    assert_eq!(late(&kept), 0);
    assert_eq!(kept.stage(due), None);
}

/// Whichever run of a tree says what is past the last byte, the tree ends
/// there with a reason of its own, and what is stored is no more than it may.
#[tokio::test]
async fn a_tree_that_says_too_much_ends_and_says_so() {
    let kept = Kept::open().await;
    let root = kept.begins().await;
    let below = kept.asks(root).await;
    let said = async |run: RunId, bytes: usize| {
        let event = format!(r#"{{"n":"{}"}}"#, "x".repeat(bytes - 8));
        let event = json::read(event.as_bytes()).unwrap();
        kept.home
            .among(move |rows| says(rows, root, run, event))
            .await
    };
    let piece = 1024 * 1024;
    for n in 0..16 {
        assert!(said([root, below][n % 2], piece).await, "{n}");
    }
    assert!(!said(below, 16).await);

    let state = async |run: RunId| {
        let view = kept.home.among(move |rows| Ok(rows::view(rows, run)?));
        view.await.unwrap().state
    };
    assert_eq!(
        state(root).await,
        RunState::Ended(RunEnd::Failed(SAID_TOO_MUCH))
    );
    assert_eq!(state(below).await, RunState::Ended(RunEnd::Stopped));
    let stored = "SELECT sum(length(CAST(event AS BLOB))) FROM opus_run_events";
    assert_eq!(kept.asked(stored)[0][0], MOST_SAID.to_string());
}
