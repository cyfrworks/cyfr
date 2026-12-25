// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The rows that say who holds which bytes. The bytes are where these say
//! and never the other way round: a row is there before its bytes are, and
//! goes after them, so that whatever a crash leaves is found by the rows or
//! is of none.

use prima::digest::Digest;
use prima::{AthanorId, ScopeId};
use rusqlite::params;

use crate::blob::{BlobRef, HolderId, STAGING, StagedBlob};
use crate::db::{Db, defect};
use crate::engine::{Engine, read_back, unsigned};
use crate::error::StoreError;
use crate::objects::Object;
use crate::points::Point;
use crate::reserve::Marks;
use crate::schema::number;
use crate::store::{Lane, ReserveState, WallTime};

/// What `storage_reserve` calls the disk the home's folder is on.
const HOME: &str = "home";
/// How many rows one transaction of the collector looks at.
const PAGE: u32 = 256;
/// How many files one deletes.
const FILES: u32 = 32;

/// Writes down what is kept free on the home's disk. Nothing is being
/// written yet, whatever the last opening had promised.
pub(crate) fn keep(db: &Db, marks: Marks) -> rusqlite::Result<()> {
    db.run(
        "INSERT INTO storage_reserve (root, mark_bytes, reserve_bytes, held_bytes) \
         VALUES (?, ?, ?, 0) ON CONFLICT (root) DO UPDATE SET mark_bytes = excluded.mark_bytes, \
         reserve_bytes = excluded.reserve_bytes, held_bytes = 0",
        params![HOME, number(marks.mark)?, number(marks.reserve)?],
    )?;
    Ok(())
}

/// A row of `blobs` by its key.
pub(crate) type Row = (String, String, String);

fn object(row: &rusqlite::Row<'_>) -> rusqlite::Result<Object> {
    let scope = read_back(ScopeId::parse(&row.get::<_, String>(0)?))?;
    let digest = read_back(Digest::parse(&row.get::<_, String>(1)?))?;
    Ok((scope, digest))
}

impl Engine {
    /// Fails if the home takes on nothing more and `lane` is where it would.
    pub(crate) fn takes(&self, lane: Lane) -> Result<(), StoreError> {
        let depleted = self.reserve.state() == ReserveState::Depleted;
        if depleted && lane == Lane::Normal {
            Err(StoreError::Depleted)
        } else {
            Ok(())
        }
    }

    /// Promises `payer` this much, unless it is past `limit` with all they
    /// store and all they were promised.
    pub(crate) fn promised(
        &self,
        payer: AthanorId,
        bytes: u64,
        limit: Option<u64>,
    ) -> Result<bool, StoreError> {
        let Some(limit) = limit else {
            return Ok(self.depot.promise(payer, bytes, u64::MAX));
        };
        self.look(|_| {
            let stored = self.own("blobs", |db| {
                let sum = "SELECT coalesce(sum(size), 0) FROM blobs \
                           WHERE charged_to = ? AND state IN ('staged', 'live')";
                db.row(sum, [payer.to_string()], |row| unsigned(row, 0))
            })?;
            let room = limit.saturating_sub(stored.unwrap_or(0));
            Ok(self.depot.promise(payer, bytes, room))
        })
    }

    /// Writes down that `staging` holds `blob`, and that its bytes are to be
    /// written, if the disk has room for them and all others that are.
    pub(crate) fn staged(
        &self,
        blob: &BlobRef,
        staging: &str,
        payer: AthanorId,
        stored: impl FnOnce() + Send + 'static,
    ) -> Result<(), StoreError> {
        self.transact_at(Point::Stage, |tx| {
            let unwritten = self.depot.unwritten();
            let needed = self.reserve.marks.mark.saturating_add(unwritten);
            if self.reserve.free().map_or(true, |free| free < needed) {
                return Err(StoreError::Unavailable);
            }
            self.own("blobs", |db| {
                db.run(
                    "INSERT INTO blobs (scope_id, digest, held_by, charged_to, size, state, \
                     staged_by, at) VALUES (?, ?, ?, ?, ?, 'staged', ?, ?)",
                    params![
                        blob.scope.to_string(),
                        blob.digest.to_string(),
                        staging,
                        payer.to_string(),
                        number(blob.size)?,
                        self.claim.activation.to_string(),
                        number(tx.now().0)?,
                    ],
                )
            })?;
            self.hold(unwritten)?;
            tx.after_commit(stored);
            Ok(())
        })
    }

    /// Gives back the room of what has been written since.
    pub(crate) fn unhold(&self) -> Result<(), StoreError> {
        self.transact_at(Point::Staged, |_| self.hold(self.depot.unwritten()))
    }

    fn hold(&self, bytes: u64) -> Result<(), StoreError> {
        self.own("storage_reserve", |db| {
            let held = "UPDATE storage_reserve SET held_bytes = ? WHERE root = ?";
            db.run(held, params![number(bytes)?, HOME])
        })?;
        Ok(())
    }

    /// Whether somebody holds `object`.
    pub(crate) fn holds(&self, object: &Object) -> Result<bool, StoreError> {
        self.look(|_| {
            let found = self.own("blobs", |db| {
                let held = "SELECT 1 FROM blobs WHERE scope_id = ? AND digest = ? \
                            AND state <> 'dropping' LIMIT 1";
                let of = [object.0.to_string(), object.1.to_string()];
                db.row(held, of, |_| Ok(()))
            })?;
            Ok(found.is_some())
        })
    }

    /// Gives what was staged to `holder`. One that holds the same bytes
    /// already holds them once, and is charged once.
    pub(crate) fn publish(
        &self,
        scope: ScopeId,
        staged: &StagedBlob,
        HolderId(holder): &HolderId,
        now: WallTime,
    ) -> Result<BlobRef, StoreError> {
        let blob = staged.blob();
        if blob.scope != scope || staged.opening != self.opening || holder.starts_with(STAGING) {
            return Err(defect("blobs", "it was not staged for this holder's scope"));
        }
        let of = [blob.scope.to_string(), blob.digest.to_string()];
        let ended = self.own("blobs", |db| {
            let ends = "DELETE FROM blobs \
                        WHERE scope_id = ? AND digest = ? AND held_by = ? AND state = 'staged'";
            db.run(ends, params![of[0], of[1], staged.staging.name])
        })?;
        if ended != 1 {
            return Err(defect("blobs", "what was staged is not there"));
        }
        self.own("blobs", |db| {
            db.run(
                "INSERT INTO blobs (scope_id, digest, held_by, charged_to, size, state, \
                 staged_by, at) VALUES (?, ?, ?, ?, ?, 'live', ?, ?) \
                 ON CONFLICT (scope_id, digest, held_by) DO UPDATE SET state = 'live', \
                 charged_to = excluded.charged_to, staged_by = excluded.staged_by, \
                 at = excluded.at",
                params![
                    of[0],
                    of[1],
                    holder,
                    staged.payer.to_string(),
                    number(blob.size)?,
                    self.claim.activation.to_string(),
                    number(now.0)?,
                ],
            )
        })?;
        Ok(blob)
    }

    /// Lets go of all that `holder` holds in `scope`.
    pub(crate) fn let_go(
        &self,
        scope: ScopeId,
        HolderId(holder): &HolderId,
    ) -> Result<(), StoreError> {
        self.own("blobs", |db| {
            let ends = "UPDATE blobs SET state = 'dropping' \
                        WHERE scope_id = ? AND held_by = ? AND state = 'live'";
            db.run(ends, params![scope.to_string(), holder])
        })?;
        Ok(())
    }

    /// Fails unless a row refers to each blob that is held once `published`
    /// is. One that no row does would be collected as if it were let go of,
    /// and be missed later.
    pub(crate) fn referred_to(&self, published: &[Object]) -> Result<(), StoreError> {
        for (scope, digest) in published {
            let lost = self.own("blobs", |db| {
                let of = [scope.to_string(), digest.to_string()];
                db.row(&self.plans.blobs.lost, of, |row| row.get::<_, i64>(0))
            })?;
            if lost != Some(0) {
                let why = "it was published, and no column its domain declared refers to it";
                return Err(defect("blobs", why));
            }
        }
        Ok(())
    }

    /// Lets go of up to `limit` blobs of `scope` that no row refers to any
    /// more, and says how many.
    pub(crate) fn unrefer(&self, scope: ScopeId, limit: i64) -> Result<i64, StoreError> {
        let gone = self.own("blobs", |db| {
            db.run(&self.plans.blobs.unrefer, params![scope.to_string(), limit])
        })?;
        Ok(i64::try_from(gone).unwrap_or(limit))
    }

    /// Lets go of what a page of the rows after `after` holds for nobody: a
    /// staging nobody has any more, and a blob nothing refers to. It answers
    /// where the page ended, if that is not at the end.
    pub(crate) fn drop_unheld(&self, after: &Row) -> Result<Option<Row>, StoreError> {
        self.transact_at(Point::Drop, |_| {
            let last = self.own("blobs", |db| {
                let last = "SELECT scope_id, digest, held_by FROM blobs \
                            WHERE (scope_id, digest, held_by) > (?, ?, ?) \
                            ORDER BY scope_id, digest, held_by LIMIT 1 OFFSET ?";
                let after = params![after.0, after.1, after.2, PAGE - 1];
                db.row(last, after, |row| {
                    Ok((row.get(0)?, row.get(1)?, row.get(2)?))
                })
            })?;
            // Each on a line of its own, and a line before the first.
            let had = self.depot.stagings().into_iter();
            let had: String = ["\n".to_owned()]
                .into_iter()
                .chain(had.map(|staging| staging + "\n"))
                .collect();
            let to: &Row = &last.clone().unwrap_or_default();
            self.own("blobs", |db| {
                let within = params![
                    after.0,
                    after.1,
                    after.2,
                    last.is_none(),
                    to.0,
                    to.1,
                    to.2,
                    self.claim.activation.to_string(),
                    had
                ];
                db.run(&self.plans.blobs.drop_unheld, within)
            })?;
            Ok(last)
        })
    }

    /// Deletes some of the bytes that nobody holds, and their rows after
    /// them. It says how many it deleted, and whether there may be more.
    ///
    /// No other opening can have the home while this runs, and whoever
    /// stages the same bytes again has a row before it looks for them.
    pub(crate) fn sweep(&self) -> Result<(u64, bool), StoreError> {
        self.transact_at(Point::Collect, |_| {
            // The bytes stay for whoever else holds them.
            self.own("blobs", |db| {
                db.run(
                    "DELETE FROM blobs WHERE state = 'dropping' AND EXISTS (SELECT 1 \
                     FROM blobs AS other WHERE other.scope_id = blobs.scope_id \
                     AND other.digest = blobs.digest AND other.state <> 'dropping')",
                    [],
                )
            })?;
            let gone = self.own("blobs", |db| {
                let gone = "SELECT DISTINCT scope_id, digest FROM blobs \
                            WHERE state = 'dropping' LIMIT ?";
                db.rows(gone, [FILES], object)
            })?;
            for object in &gone {
                let deleted = self.depot.objects.delete(object);
                deleted.map_err(|_| StoreError::Unavailable)?;
                self.own("blobs", |db| {
                    let rows = "DELETE FROM blobs WHERE scope_id = ? AND digest = ?";
                    db.run(rows, [object.0.to_string(), object.1.to_string()])
                })?;
            }
            Ok((gone.len() as u64, gone.len() as u32 == FILES))
        })
    }

    /// Deletes each of `objects` that no row is of, and the place of `scope`
    /// if none is of that. It says how many it deleted.
    pub(crate) fn sweep_strays(
        &self,
        scope: ScopeId,
        objects: &[Object],
    ) -> Result<u64, StoreError> {
        self.transact_at(Point::Collect, |_| {
            let known = |digest: Option<&Digest>| {
                self.own("blobs", |db| {
                    let of = "SELECT 1 FROM blobs WHERE scope_id = ?1 \
                              AND digest = coalesce(?2, digest) LIMIT 1";
                    let digest = digest.map(Digest::to_string);
                    db.row(of, params![scope.to_string(), digest], |_| Ok(()))
                })
            };
            let mut gone = 0;
            for object in objects {
                if known(Some(&object.1))?.is_none() {
                    let deleted = self.depot.objects.delete(object);
                    deleted.map_err(|_| StoreError::Unavailable)?;
                    gone += 1;
                }
            }
            if known(None)?.is_none() {
                self.depot.objects.close(scope);
            }
            Ok(gone)
        })
    }
}

/// Lets go of all that nobody holds, a little at a time, and deletes it.
pub(crate) fn collect(store: &crate::Store) -> Result<u64, StoreError> {
    let mut after = Row::default();
    while let Some(last) = store.ask_now(false, move |engine| engine.drop_unheld(&after))? {
        after = last;
    }
    let mut deleted = 0;
    loop {
        let (some, more) = store.ask_now(false, Engine::sweep)?;
        deleted += some;
        if !more {
            break;
        }
    }
    // A crash between a file and its rows, or an opening that was slow to
    // learn that it lost the home, leaves bytes of no row.
    let unreadable = |_| StoreError::Unavailable;
    let objects = &store.depot().objects;
    for scope in objects.scopes().map_err(unreadable)? {
        let there = objects.of(scope).map_err(unreadable)?;
        let pages = there.chunks(FILES as usize).map(<[_]>::to_vec);
        // One that holds nothing has a place all the same.
        let pages = pages.chain(there.is_empty().then(Vec::new));
        for page in pages.collect::<Vec<_>>() {
            deleted += store.ask_now(false, move |engine| engine.sweep_strays(scope, &page))?;
        }
    }
    Ok(deleted)
}

/// The statements that ask what refers to a blob.
#[derive(Debug, Default)]
pub(crate) struct Referring {
    /// How many live rows of the scope `?1` and the digest `?2` nothing
    /// refers to.
    lost: String,
    /// Lets go of up to `?2` blobs of the scope `?1` that nothing refers to.
    unrefer: String,
    drop_unheld: String,
}

impl Referring {
    /// `columns` are each the table, its owner's column and the column that
    /// keeps a blob, as SQL writes them.
    pub(crate) fn by(columns: &[[String; 3]]) -> Self {
        let each = columns.iter().map(|[table, owner, column]| {
            format!(
                "EXISTS (SELECT 1 FROM main.{table} AS refers WHERE refers.{owner} = \
                 blobs.scope_id AND refers.{column} = blobs.digest)"
            )
        });
        let any: Vec<_> = each.chain(["0".to_owned()]).collect();
        let any = any.join(" OR ");
        let lost = format!("state = 'live' AND NOT ({any})");
        Self {
            lost: format!(
                "SELECT count(*) FROM blobs WHERE scope_id = ?1 AND digest = ?2 AND {lost}"
            ),
            unrefer: format!(
                "UPDATE blobs SET state = 'dropping' WHERE (scope_id, digest, held_by) IN \
                 (SELECT scope_id, digest, held_by FROM blobs WHERE scope_id = ?1 AND {lost} \
                 LIMIT ?2)"
            ),
            drop_unheld: format!(
                "UPDATE blobs SET state = 'dropping' \
                 WHERE (scope_id, digest, held_by) > (?1, ?2, ?3) \
                 AND (?4 OR (scope_id, digest, held_by) <= (?5, ?6, ?7)) \
                 AND ((state = 'staged' AND (staged_by <> ?8 \
                 OR instr(?9, char(10) || held_by || char(10)) = 0)) OR ({lost}))"
            ),
        }
    }

    pub(crate) fn all(&self) -> [&str; 3] {
        [&self.lost, &self.unrefer, &self.drop_unheld]
    }
}

#[cfg(all(test, feature = "testkit"))]
mod tests {
    use super::*;
    use crate::testkit::{self, MARK, bench, clock};

    /// Two that would each fit alone, and not both.
    #[test]
    fn room_is_held_for_bytes_until_they_are_written() {
        let clock = clock();
        let engine = bench(&clock, &[]);
        clock.leave_free(MARK + 100);
        let payer = AthanorId::mint(1, [1; 10]);
        let scope = ScopeId::Athanor(payer);
        let blob = |size: u64| BlobRef {
            scope,
            digest: Digest::of(&size.to_le_bytes()),
            size,
        };
        let stage = |size| {
            let staging = crate::blob::Staging::begin(engine.depot.clone(), size);
            let staged = engine.staged(&blob(size), &staging.name, payer, || {});
            staged.map(|()| staging)
        };
        let held = || {
            let held = "SELECT held_bytes FROM storage_reserve";
            engine.db.row(held, [], |row| unsigned(row, 0)).unwrap()
        };
        let first = stage(60).unwrap();
        assert_eq!(held(), Some(60));
        // One that is refused holds nothing.
        assert_eq!(stage(41).err(), Some(StoreError::Unavailable));
        assert_eq!(held(), Some(60));
        let second = stage(40).unwrap();
        assert_eq!(held(), Some(100));
        // Once written, they are part of what is not free.
        first.written();
        clock.leave_free(MARK + 40);
        engine.unhold().unwrap();
        assert_eq!(held(), Some(40));
        assert_eq!(stage(1).err(), Some(StoreError::Unavailable));
        drop(second);
        engine.unhold().unwrap();
        assert_eq!(held(), Some(0));
        assert!(stage(40).is_ok());
    }

    /// Whatever refers to a blob is found by an index, however many rows its
    /// table has: it is asked of each blob, and as each is published.
    #[test]
    fn what_refers_to_a_blob_is_looked_for_by_an_index() {
        let sheets = crate::DomainSpec {
            prefix: "sheet_",
            after: &[],
            migrations: &[crate::Migration {
                name: "0001_rows",
                sql: "CREATE TABLE sheet_rows (scope_id TEXT NOT NULL, n INTEGER NOT NULL, \
                      kept TEXT, PRIMARY KEY (scope_id, n)) STRICT",
            }],
            tables: &[crate::Table {
                name: "sheet_rows",
                scope: crate::TableScope::Either,
            }],
            exports: &[],
            blobs: &[("sheet_rows", "kept")],
            search: &[],
            statements: &[],
            emits: &[],
            consumers: &[],
        };
        let engine = bench(&testkit::clock(), &[sheets]);
        for sql in engine.plans.blobs.all() {
            // It is planned whatever it is given.
            let explain = format!("EXPLAIN QUERY PLAN {sql}");
            let given = sql.matches('?').map(|_| rusqlite::types::Null);
            let count = (1..=9).rev().find(|n| sql.contains(&format!("?{n}")));
            let given: Vec<_> = given.take(count.unwrap_or(0)).collect();
            let given = rusqlite::params_from_iter(given);
            let steps = engine
                .db
                .rows(&explain, given, |row| row.get::<_, String>(3));
            let steps = steps.unwrap();
            let by = "SEARCH refers USING COVERING INDEX arca_held_sheet_rows_kept";
            assert!(steps.iter().any(|step| step.starts_with(by)), "{steps:?}");
        }
    }
}
