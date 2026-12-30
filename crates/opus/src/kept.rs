// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How long a tree of runs is kept once its root has ended, and forgetting it
//! then, with nobody there.
//!
//! The home's own list says of each athanor which tree is the first to go,
//! and when (`opus_kept`). It is forgotten as an execution of its person's,
//! which is open in that very transaction and at no other time (`holds`).

use arca::{AthanorRead, AthanorTx, Lane, Record, Row, ScopedRead, StoreError, Value, WriteTx};
use prima::{AthanorId, Generation, PersonId, Refusal, RunId};
use sanctum::{Execution, IDEMPOTENCY_RETENTION_MS};

use crate::Opus;
use crate::rows::{self, CORRUPT, Count, HomeRows, stored};
use crate::tables::{
    ADD_TREE, DUE_TREES, GOES, HAS_TREE, NEXT_TREE, NO_TREE, OpusTables, TREE_GOES, TREE_WAITS,
};

/// How long a tree is kept: no shorter than the key it was asked for under is
/// known.
const RUNS_KEPT_MS: u64 = IDEMPOTENCY_RETENTION_MS;
/// How many trees go in one commit: nobody else writes while they do.
const TREES_AT_ONCE: u64 = 8;
/// How many athanors are looked at in one round.
const AT_ONCE: u64 = 64;
/// How long an athanor is left where nothing could be forgotten: its person
/// may be let in again.
const AGAIN_MS: u64 = 60 * 60 * 1_000;

/// An athanor whose first tree is due.
struct Due {
    athanor: AthanorId,
    person: PersonId,
    root: RunId,
}

impl Record for Due {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            athanor: AthanorId::parse(row.text("athanor_id")?).map_err(|_| CORRUPT)?,
            person: PersonId::parse(row.text("person_id")?).map_err(|_| CORRUPT)?,
            root: RunId::parse(row.text("run_id")?).map_err(|_| CORRUPT)?,
        })
    }
}

/// Whether `run` is the tree of this athanor that is being forgotten in this
/// very transaction.
pub(crate) fn holds(
    rows: &AthanorRead<'_, '_>,
    run: RunId,
    attempt: Generation,
) -> Result<bool, StoreError> {
    let (athanor, run) = (rows.scope().to_string(), run.to_string());
    let named = [
        ("athanor_id", Value::Text(&athanor)),
        ("run_id", Value::Text(&run)),
    ];
    let goes: Option<Count> = rows.one(GOES, named)?;
    Ok(attempt == Generation::FIRST && goes.is_some_and(|goes| goes.0 > 0))
}

/// The tree under `root` is over, as its athanor's rows say by now. It goes
/// after those that were over before it.
pub(crate) fn ended(rows: &AthanorTx<'_, '_>, root: RunId) -> Result<(), StoreError> {
    let athanor = rows.scope().to_string();
    let athanor = ("athanor_id", Value::Text(&athanor));
    let has: Option<Count> = HomeRows::one(rows, HAS_TREE, [athanor])?;
    if has.is_some_and(|has| has.0 > 0) {
        return Ok(());
    }
    let Some(live) = rows::live(rows, root)? else {
        return Ok(());
    };
    let (person, run) = (live.person.to_string(), root.to_string());
    let first = [
        athanor,
        ("person_id", Value::Text(&person)),
        ("run_id", Value::Text(&run)),
        ("due_at", stored(rows.now().0 + RUNS_KEPT_MS)),
        ("going", Value::Integer(0)),
    ];
    HomeRows::run(rows, ADD_TREE, first).map(drop)
}

/// Forgets the first trees of the athanor of `due` that were kept long
/// enough, and has its next one wait for its time.
fn forget(opus: &Opus, tx: &WriteTx<'_>, due: &Due) -> Result<(), Refusal> {
    let (home, now) = (tx.home::<OpusTables>(), tx.now().0);
    let athanor = due.athanor.to_string();
    let athanor = ("athanor_id", Value::Text(&athanor));
    let claim = Execution::Run {
        run: due.root,
        attempt: Generation::FIRST,
    };
    home.run(TREE_GOES, [athanor])?;
    let grant = opus.sanctum.enter_execution(tx, due.person, claim, None)?;
    let rows = tx.athanor(&grant);
    let mut over = rows::over(&rows, TREES_AT_ONCE + 1)?.into_iter().peekable();
    for _ in 0..TREES_AT_ONCE {
        let Some(tree) = over.next_if(|tree| tree.at + RUNS_KEPT_MS <= now) else {
            break;
        };
        rows::forget_tree(&rows, tree.root)?;
    }
    match over.next() {
        Some(next) => {
            let run = next.root.to_string();
            let waits = [
                ("run_id", Value::Text(&run)),
                ("due_at", stored(next.at + RUNS_KEPT_MS)),
                athanor,
            ];
            home.run(NEXT_TREE, waits)?;
        }
        None => {
            home.run(NO_TREE, [athanor])?;
        }
    }
    Ok(())
}

impl Opus {
    /// Forgets every tree that was kept long enough. An athanor where that
    /// cannot be done, as its person is let in no more, is left for a while
    /// and keeps no other waiting. It only
    /// gives back, and is done though the disk is nearly full.
    pub(crate) async fn forgets_runs(&self) -> Result<(), Refusal> {
        let store = self.sanctum.store();
        loop {
            let due = store.read(|tx| {
                let which = [("now", stored(tx.now().0)), ("most", stored(AT_ONCE))];
                Ok::<Vec<Due>, Refusal>(tx.home::<OpusTables>().many(DUE_TREES, which)?)
            });
            let due = due.await?;
            if due.is_empty() {
                return Ok(());
            }
            for due in due {
                let (opus, athanor) = (self.clone(), due.athanor.to_string());
                let forgot = store.write(Lane::Control, move |tx| forget(&opus, tx, &due));
                if forgot.await.is_ok() {
                    continue;
                }
                let waits = store.write(Lane::Control, move |tx| {
                    let until = [
                        ("due_at", stored(tx.now().0 + AGAIN_MS)),
                        ("athanor_id", Value::Text(&athanor)),
                    ];
                    tx.home::<OpusTables>().run(TREE_WAITS, until)?;
                    Ok::<_, Refusal>(())
                });
                waits.await?;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use arca::testkit::{by_hand, read_by_hand};
    use prima::digest::Digest;
    use prima::json::{self, Value};
    use prima::{EntryRef, ScopeSet};
    use sanctum::testing::people;

    use super::*;
    use crate::runs::{CLAIM_MS, NewRun, Origin, RunEnd};
    use crate::schedules;
    use crate::triggers::tests::{Folder, Home, fetching};

    /// What a tree works with goes as its root ends, and not before. The rest
    /// of it goes 30 days later though its person starts nothing more, and what
    /// never ended stays.
    #[tokio::test]
    async fn a_tree_is_kept_for_thirty_days_and_what_it_worked_with_for_none() {
        let (folder, clock) = (Folder::new(), arca::testkit::clock());
        let (home, lease) = Home::in_folder(&folder.0, &clock).await;
        let starts = async |home: &Home| {
            let opus = home.opus.clone();
            let begun = home.among(move |rows| {
                let new = NewRun {
                    person: people().seated[0],
                    standing: None,
                    origin: Origin::Interactive,
                    entry: &EntryRef::parse("r:local.http").unwrap(),
                    function: "api#fetch",
                    input: &json::read(b"{}").unwrap(),
                    key: None,
                };
                Ok(opus.begin(rows, new)?.id)
            });
            begun.await
        };
        let goes_on = starts(&home).await;
        home.places(sanctum::authority::StandingKind::Schedule, fetching())
            .await;
        let [root] = home.claims().await[..] else {
            panic!("one is due")
        };
        let below = home.among(move |rows| {
            let id = RunId::mint(1, [7; 10]);
            let entry = EntryRef::parse("r:local.http:2.0.4").unwrap();
            let under = rows::Admits {
                id,
                entry: &entry,
                manifest: Digest::of(b"it"),
                function: "api#fetch",
                input: &json::read(b"{}").unwrap(),
                origin: Origin::Schedule,
                person: people().seated[0],
                standing: None,
                under: Some((root, root, 1)),
                key: None,
                called: None,
                read_scopes: &ScopeSet::from_iter([rows.scope()]),
                opening: "op",
                claim_until: rows.now().0 + CLAIM_MS,
            };
            rows::admit(rows, &under)?;
            Ok(id)
        });
        let (below, athanor) = (below.await, home.athanor());
        drop(home);
        lease.release().await.unwrap();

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
                by_hand(&folder.0, &format!("INSERT INTO {row}"));
            }
        }
        let has = |tables: &[&str]| -> Vec<bool> {
            let has = |table: &&str| {
                let id = if *table == "opus_holds" {
                    "root_id"
                } else {
                    "run_id"
                };
                let sql = format!("SELECT 1 FROM {table} WHERE {id} IN ('{root}', '{below}')");
                !read_by_hand(&folder.0, &sql).is_empty()
            };
            tables.iter().map(has).collect()
        };
        let works_with = ["opus_lines", "opus_pins", "opus_rates", "opus_holds"];
        let left = [
            "opus_runs",
            "opus_attempts",
            "opus_run_events",
            "opus_uncertain",
            "opus_schedule_occurrences",
        ];

        let (home, _lease) = Home::in_folder(&folder.0, &clock).await;
        let returned = || RunEnd::Completed(Value::Null);
        home.ends(below, returned()).await;
        assert_eq!(has(&works_with), [true; 4]);
        home.ends(root, returned()).await;
        assert_eq!(
            (has(&works_with), has(&left)),
            (vec![false; 4], vec![true; 5])
        );
        let last = async |home: &Home| {
            let last = home.among(|rows| {
                let mut all = schedules::standings(rows)?;
                Ok(all.remove(0).schedule.last.unwrap().run)
            });
            last.await
        };
        assert_eq!(last(&home).await, Some(root));

        clock.advance_ms(RUNS_KEPT_MS - 1);
        home.opus.forgets_runs().await.unwrap();
        assert_eq!(has(&left), [true; 5]);
        clock.advance_ms(1);
        home.opus.forgets_runs().await.unwrap();
        assert_eq!(has(&left), [false; 5]);
        assert_eq!(last(&home).await, None);
        let open = home.among(move |rows| Ok(rows::run(rows, goes_on)?.is_some()));
        assert!(open.await);
    }
}
