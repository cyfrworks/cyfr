// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The rows that say who holds which bytes. The bytes are where these say
//! and never the other way round: a row is there before its bytes are, and
//! goes after them, so that whatever a crash leaves is found by the rows or
//! is of none.

use prima::digest::Digest;
use prima::{AthanorId, ScopeId};
use rusqlite::params;

use crate::blob::{BlobRef, Charge, HolderId, STAGING, StagedBlob, Unmet};
use crate::db::{Db, defect};
use crate::engine::{Engine, read_back, unsigned};
use crate::error::StoreError;
use crate::objects::Object;
use crate::points::Point;
use crate::reserve::Marks;
use crate::schema::number;
use crate::sql;
use crate::storage::StorageAllowance;
use crate::store::{Lane, ReserveState, WallTime};

/// What `storage_reserve` calls the disk the home's folder is on.
const HOME: &str = "home";
/// How many rows one transaction of the collector looks at.
const PAGE: u32 = 256;
/// How many files one deletes or finds held by another.
const FILES: u32 = 32;

/// Writes down what is kept free on the home's disk, for an opening that is
/// not at any bytes yet. Nothing is being written, whatever the last one had
/// promised, and what others staged is let go of: they alone could publish
/// it, and nobody is charged for it any more.
pub(crate) fn keep(db: &Db, marks: Marks) -> rusqlite::Result<()> {
    db.run(
        "INSERT INTO storage_reserve (root, mark_bytes, reserve_bytes, held_bytes) \
         VALUES (?, ?, ?, 0) ON CONFLICT (root) DO UPDATE SET mark_bytes = excluded.mark_bytes, \
         reserve_bytes = excluded.reserve_bytes, held_bytes = 0",
        params![HOME, number(marks.mark)?, number(marks.reserve)?],
    )?;
    let ends = "UPDATE blobs SET state = 'dropping' WHERE state = 'staged'";
    db.run(ends, [])?;
    Ok(())
}

/// What the rows of an object say of one piece of it.
pub(crate) struct Listed {
    pub(crate) size: u64,
    /// Whether any of them lists what its pieces hash to.
    pub(crate) in_pieces: bool,
    /// What this one does.
    pub(crate) hash: Option<[u8; 32]>,
}

/// A row of `blobs` by its key.
pub(crate) type Row = (String, String, String);

fn key(row: &rusqlite::Row<'_>) -> rusqlite::Result<Row> {
    Ok((row.get(0)?, row.get(1)?, row.get(2)?))
}

fn object(row: &rusqlite::Row<'_>) -> rusqlite::Result<Object> {
    let scope = read_back(ScopeId::parse(&row.get::<_, String>(0)?))?;
    let digest = read_back(Digest::parse(&row.get::<_, String>(1)?))?;
    Ok((scope, digest))
}

impl Engine {
    /// Fails if the home takes on nothing more and `lane` is where it would:
    /// what is left is for what takes authority away.
    pub(crate) fn takes(&self, lane: Lane) -> Result<(), StoreError> {
        let depleted = self.reserve.state() == ReserveState::Depleted;
        if depleted && lane != Lane::Control {
            Err(StoreError::Depleted)
        } else {
            Ok(())
        }
    }

    /// Charges `payer` for `bytes`, unless that is past their ceiling with all they
    /// store that does not give way and all they were charged for besides. What was staged for them
    /// and nobody has any more, and so nobody can publish, is not theirs to
    /// pay for while it waits to be collected. Where the disk has no room for
    /// all of them above what is kept free, with all it was promised for, it
    /// fails as it does once the disk is nearly full.
    pub(crate) fn charge(
        &self,
        payer: AthanorId,
        bytes: u64,
        allowance: &StorageAllowance,
    ) -> Result<Charge, StoreError> {
        self.transact(Point::Charge, Lane::Normal, |tx| {
            let room = match allowance.limit(tx)? {
                Some(limit) => {
                    let stored = self.stored_bytes(payer, &self.had())?;
                    limit.saturating_sub(stored.saturating_sub(self.yielding_bytes(payer)?))
                }
                None => u64::MAX,
            };
            let free = self.reserve.free().unwrap_or(0);
            let free = free.saturating_sub(self.reserve.marks.mark);
            match self.depot.charge(payer, bytes, room, free) {
                Ok(charge) => {
                    self.hold()?;
                    Ok(charge)
                }
                Err(Unmet::Quota) => Err(StoreError::StorageQuota),
                Err(Unmet::Disk) => Err(StoreError::Depleted),
            }
        })
    }

    /// Writes down that `staging` holds `blob`, and that its bytes are to be
    /// written. The disk has the room for them: they were charged for.
    pub(crate) fn staged(
        &self,
        blob: &BlobRef,
        pieces: &[u8],
        staging: &str,
        payer: AthanorId,
        stored: impl FnOnce() + Send + 'static,
    ) -> Result<(), StoreError> {
        self.transact(Point::Stage, Lane::Normal, |tx| {
            self.own("blobs", |db| {
                db.run(
                    "INSERT INTO blobs (scope_id, digest, held_by, charged_to, size, state, \
                     staged_by, at, pieces) VALUES (?, ?, ?, ?, ?, 'staged', ?, ?, ?)",
                    params![
                        blob.scope.to_string(),
                        blob.digest.to_string(),
                        staging,
                        payer.to_string(),
                        number(blob.size)?,
                        self.claim.activation.to_string(),
                        number(tx.now().0)?,
                        pieces,
                    ],
                )
            })?;
            tx.after_commit(stored);
            Ok(())
        })
    }

    /// Gives back the room of what has been written since.
    pub(crate) fn unhold(&self) -> Result<(), StoreError> {
        self.transact(Point::Staged, Lane::Control, |_| self.hold())
    }

    fn hold(&self) -> Result<(), StoreError> {
        self.own("storage_reserve", |db| {
            let held = "UPDATE storage_reserve SET held_bytes = ?1 \
                        WHERE root = ?2 AND held_bytes <> ?1";
            db.run(held, params![number(self.depot.unwritten())?, HOME])
        })?;
        Ok(())
    }

    /// Whether `object` was published and somebody holds it still. Its bytes
    /// were on the disk before that, and are for as long as it is so.
    pub(crate) fn is_live(&self, object: &Object) -> Result<bool, StoreError> {
        self.look(|_| {
            let found = self.own("blobs", |db| {
                let held = "SELECT 1 FROM blobs WHERE scope_id = ? AND digest = ? \
                            AND state = 'live' LIMIT 1";
                let of = [object.0.to_string(), object.1.to_string()];
                db.row(held, of, |_| Ok(()))
            })?;
            Ok(found.is_some())
        })
    }

    /// Some of the objects there is a row of, in their order: those after
    /// `after`, and none once there are no more.
    pub(crate) fn objects(&self, after: Option<Object>) -> Result<Vec<Object>, StoreError> {
        let (scope, digest) = after.map_or_else(Default::default, |(scope, digest)| {
            (scope.to_string(), digest.to_string())
        });
        self.look(|_| {
            self.own("blobs", |db| {
                let page = "SELECT DISTINCT scope_id, digest FROM blobs \
                            WHERE (scope_id, digest) > (?, ?) ORDER BY scope_id, digest LIMIT ?";
                db.rows(page, params![scope, digest, PAGE], object)
            })
        })
    }

    /// How large `object` is and what its piece `index` hashes to, if it was
    /// published and somebody holds it still. A row that lists its pieces is
    /// asked before one that lists none.
    pub(crate) fn listed(&self, object: &Object, index: u32) -> Result<Option<Listed>, StoreError> {
        self.look(|_| {
            self.own("blobs", |db| {
                let held = "SELECT size, length(pieces) > 0, substr(pieces, 1 + 32 * ?3, 32) \
                            FROM blobs WHERE scope_id = ?1 AND digest = ?2 AND state = 'live' \
                            ORDER BY length(pieces) DESC LIMIT 1";
                let of = params![object.0.to_string(), object.1.to_string(), index];
                db.row(held, of, |row| {
                    Ok(Listed {
                        size: unsigned(row, 0)?,
                        in_pieces: row.get(1)?,
                        hash: row.get::<_, Vec<u8>>(2)?.try_into().ok(),
                    })
                })
            })
        })
    }

    /// Gives what was staged to `holder`. One that holds the same bytes
    /// already holds them once, and is charged once. Whoever else holds them
    /// and lists no piece of theirs is given the list, and has it still once
    /// `holder` lets go.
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
        let pieces = self.own("blobs", |db| {
            let ends = "DELETE FROM blobs \
                        WHERE scope_id = ? AND digest = ? AND held_by = ? AND state = 'staged' \
                        RETURNING pieces";
            let of = params![of[0], of[1], staged.staging.name];
            db.row(ends, of, |row| row.get::<_, Vec<u8>>(0))
        })?;
        let Some(pieces) = pieces else {
            return Err(defect("blobs", "what was staged is not there"));
        };
        self.own("blobs", |db| {
            db.run(
                "INSERT INTO blobs (scope_id, digest, held_by, charged_to, size, state, \
                 staged_by, at, pieces) VALUES (?, ?, ?, ?, ?, 'live', ?, ?, ?) \
                 ON CONFLICT (scope_id, digest, held_by) DO UPDATE SET state = 'live', \
                 charged_to = excluded.charged_to, staged_by = excluded.staged_by, \
                 at = excluded.at, pieces = excluded.pieces",
                params![
                    of[0],
                    of[1],
                    holder,
                    staged.payer.to_string(),
                    number(blob.size)?,
                    self.claim.activation.to_string(),
                    number(now.0)?,
                    pieces,
                ],
            )
        })?;
        self.own("blobs", |db| {
            let lists = "UPDATE blobs SET pieces = ?3 \
                         WHERE scope_id = ?1 AND digest = ?2 AND length(pieces) = 0 AND size > 0";
            db.run(lists, params![of[0], of[1], pieces])
        })?;
        Ok(blob)
    }

    /// Lets go of all that `holder` holds in `scope`, and says what that was.
    pub(crate) fn let_go(
        &self,
        scope: ScopeId,
        HolderId(holder): &HolderId,
    ) -> Result<Vec<Row>, StoreError> {
        self.own("blobs", |db| {
            let ends = "UPDATE blobs SET state = 'dropping' \
                        WHERE scope_id = ? AND held_by = ? AND state = 'live' \
                        RETURNING scope_id, digest, held_by";
            db.rows(ends, params![scope.to_string(), holder], key)
        })
    }

    /// Fails unless each of `claims`, which a transaction published or let go
    /// of, is held as it ends if a row refers to it as its holder's, and is
    /// not if none does. One that no row refers to would be collected and be
    /// missed later, and so would one that a row still counts on.
    pub(crate) fn settled(&self, claims: &[Row]) -> Result<(), StoreError> {
        for (scope, digest, holder) in claims {
            let settled = self.own("blobs", |db| {
                let of = [scope, digest, holder];
                db.row(&self.plans.blobs.settled, of, |row| row.get::<_, bool>(0))
            })?;
            if settled != Some(true) {
                let why = "it was published and no row its domain declared refers to it, \
                           or it was let go of and one still does";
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

    /// Every staging somebody has, each on a line of its own, and a line
    /// before the first.
    pub(crate) fn had(&self) -> String {
        let had = self.depot.stagings().into_iter();
        let had = had.map(|staging| staging + "\n");
        ["\n".to_owned()].into_iter().chain(had).collect()
    }

    /// Lets go of what a page of the rows after `after` holds for nobody: a
    /// staging nobody has any more, and a blob that no row of its holder
    /// refers to, whoever else holds the same. It answers where the page
    /// ended, and nothing where there was no row after `after`.
    ///
    /// One that was let go of stays so, whatever refers to it since: nobody
    /// was charged for it again, and its bytes may be gone.
    pub(crate) fn reconcile(&self, after: &Row) -> Result<Option<Row>, StoreError> {
        self.transact(Point::Drop, Lane::Control, |_| {
            let last = self.own("blobs", |db| {
                let last = "SELECT * FROM (SELECT scope_id, digest, held_by FROM blobs \
                            WHERE (scope_id, digest, held_by) > (?, ?, ?) \
                            ORDER BY scope_id, digest, held_by LIMIT ?) \
                            ORDER BY scope_id DESC, digest DESC, held_by DESC LIMIT 1";
                db.row(last, params![after.0, after.1, after.2, PAGE], key)
            })?;
            let Some(to) = &last else {
                return Ok(None);
            };
            let had = self.had();
            self.own("blobs", |db| {
                let within = params![after.0, after.1, after.2, to.0, to.1, to.2, had];
                db.run(&self.plans.blobs.reconcile, within)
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
        self.transact(Point::Collect, Lane::Control, |_| {
            let dropped = self.own("blobs", |db| {
                let dropped = "SELECT DISTINCT scope_id, digest FROM blobs \
                               WHERE state = 'dropping' LIMIT ?";
                db.rows(dropped, [FILES], object)
            })?;
            let mut gone = 0;
            for object in &dropped {
                let of = [object.0.to_string(), object.1.to_string()];
                let held = self.own("blobs", |db| {
                    let held = "SELECT 1 FROM blobs WHERE scope_id = ? AND digest = ? \
                                AND state <> 'dropping' LIMIT 1";
                    db.row(held, of.clone(), |_| Ok(()))
                })?;
                // The bytes stay for whoever else holds them.
                if held.is_none() {
                    let deleted = self.depot.objects.delete(object);
                    deleted.map_err(|_| StoreError::Unavailable)?;
                    gone += 1;
                }
                self.own("blobs", |db| {
                    let rows = "DELETE FROM blobs WHERE scope_id = ? AND digest = ? \
                                AND state = 'dropping'";
                    db.run(rows, of)
                })?;
            }
            Ok((gone, dropped.len() as u32 == FILES))
        })
    }

    /// Deletes each of `objects` that no row is of, and the place of `scope`
    /// if none is of that. It says how many it deleted.
    pub(crate) fn sweep_strays(
        &self,
        scope: ScopeId,
        objects: &[Object],
    ) -> Result<u64, StoreError> {
        self.transact(Point::Collect, Lane::Control, |_| {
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
    while let Some(last) = store.ask_now(false, move |engine| engine.reconcile(&after))? {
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
    // What was charged and given back unused is written down by whoever comes
    // next, or here.
    store.ask_now(false, Engine::unhold)?;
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
    /// Whether what the holder `?3` has of the digest `?2` in the scope `?1`
    /// is live if a row refers to it, and is not if none does.
    settled: String,
    /// Lets go of up to `?2` blobs of the scope `?1` that nothing refers to.
    unrefer: String,
    /// Lets go of what nothing refers to and of the stagings that are not in
    /// `?7`, from the row after `?1`, `?2`, `?3` to `?4`, `?5`, `?6`.
    reconcile: String,
}

/// A table whose rows each hold a blob, as SQL writes its names.
pub(crate) struct Refers {
    pub(crate) table: String,
    pub(crate) owner: String,
    pub(crate) digest: String,
    pub(crate) holder: String,
}

impl Referring {
    pub(crate) fn by(tables: &[Refers]) -> Self {
        let any = |scope: &str, digest: &str, holder: &str| {
            let each = tables.iter().map(|it| {
                format!(
                    "EXISTS (SELECT 1 FROM main.{} AS refers WHERE refers.{} = {scope} \
                     AND refers.{} = {digest} AND refers.{} = {holder})",
                    it.table, it.owner, it.digest, it.holder
                )
            });
            let any: Vec<_> = each.chain(["0".to_owned()]).collect();
            format!("({})", any.join(" OR "))
        };
        let given = any("?1", "?2", "?3");
        let any = any("blobs.scope_id", "blobs.digest", "blobs.held_by");
        Self {
            settled: format!(
                "SELECT EXISTS (SELECT 1 FROM blobs WHERE scope_id = ?1 AND digest = ?2 \
                 AND held_by = ?3 AND state = 'live') = {given}"
            ),
            unrefer: format!(
                "UPDATE blobs SET state = 'dropping' WHERE {}",
                sql::among(
                    "scope_id, digest, held_by",
                    &format!(
                        "SELECT scope_id, digest, held_by FROM blobs WHERE scope_id = ?1 \
                         AND state = 'live' AND NOT {any} LIMIT ?2"
                    )
                )
            ),
            reconcile: format!(
                "UPDATE blobs SET state = 'dropping' \
                 WHERE (scope_id, digest, held_by) > (?1, ?2, ?3) \
                 AND (scope_id, digest, held_by) <= (?4, ?5, ?6) \
                 AND ((state = 'staged' AND instr(?7, char(10) || held_by || char(10)) = 0) \
                 OR (state = 'live' AND NOT {any}))"
            ),
        }
    }

    pub(crate) fn all(&self) -> [&str; 3] {
        [&self.settled, &self.unrefer, &self.reconcile]
    }
}

#[cfg(all(test, feature = "testkit"))]
mod tests {
    use prima::limits::CapacityCeiling;

    use super::*;
    use crate::testkit::{self, MARK, bench, clock};

    /// Whatever was charged is held until it is written or given back, and the
    /// home's row says so.
    #[test]
    fn room_is_held_for_bytes_until_they_are_written() {
        let clock = clock();
        let engine = bench(&clock, &[]);
        clock.leave_free(MARK + 100);
        let payer = AthanorId::mint(1, [1; 10]);
        let held = || {
            engine.unhold().unwrap();
            let held = "SELECT held_bytes FROM storage_reserve";
            engine.db.row(held, [], |row| unsigned(row, 0)).unwrap()
        };
        let allowance =
            |ceiling: CapacityCeiling| StorageAllowance::new(engine.opening, payer, ceiling.into());
        let unlimited = allowance(CapacityCeiling::Unlimited);
        let charge = |bytes| engine.charge(payer, bytes, &unlimited);
        let first = charge(60).unwrap();
        assert_eq!(held(), Some(60));
        // One that is refused holds nothing, for either reason.
        assert_eq!(charge(41).err(), Some(StoreError::Depleted));
        let limited = allowance(CapacityCeiling::At(60));
        assert_eq!(
            engine.charge(payer, 1, &limited).err(),
            Some(StoreError::StorageQuota)
        );
        assert_eq!(held(), Some(60));
        let second = charge(40).unwrap();
        assert_eq!(held(), Some(100));
        drop(first);
        assert_eq!(held(), Some(40));
        drop(second);
        assert_eq!(held(), Some(0));
        assert!(charge(u64::MAX).is_err() && charge(100).is_ok());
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
                      kept TEXT, by TEXT, PRIMARY KEY (scope_id, n)) STRICT",
            }],
            tables: &[crate::Table {
                name: "sheet_rows",
                scope: crate::TableScope::Either,
            }],
            exports: &[],
            blobs: &[crate::BlobColumn {
                table: "sheet_rows",
                digest: "kept",
                holder: "by",
            }],
            row_bytes: &[],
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
