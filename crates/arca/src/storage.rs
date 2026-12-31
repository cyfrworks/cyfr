// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The bytes charged to one athanor, in the writer's transaction.

use std::fmt::Write as _;

use prima::AthanorId;
use prima::limits::CapacityCeiling;
use rusqlite::params;

use crate::db::Db;
use crate::domain::RowBytes;
use crate::engine::{Engine, unsigned};
use crate::error::StoreError;
use crate::sql;
use crate::store::OpeningId;
use crate::tx::{ReadTx, Tx, WriteTx};

type ReadCeiling = dyn Fn(&ReadTx<'_>) -> Result<CapacityCeiling, StoreError> + Send + Sync;

/// A ceiling the quota policy supplies to the writer.
pub struct StorageCeiling(Box<ReadCeiling>);

impl StorageCeiling {
    /// Reads the quota policy in the transaction that charges the bytes.
    pub fn in_transaction(
        read: impl Fn(&ReadTx<'_>) -> Result<CapacityCeiling, StoreError> + Send + Sync + 'static,
    ) -> Self {
        Self(Box::new(read))
    }
}

impl From<CapacityCeiling> for StorageCeiling {
    /// A policy with a fixed ceiling.
    fn from(ceiling: CapacityCeiling) -> Self {
        Self::in_transaction(move |_| Ok(ceiling))
    }
}

/// The home's quota policy for one payer in this opening.
pub struct StorageAllowance {
    opening: OpeningId,
    payer: AthanorId,
    ceiling: StorageCeiling,
}

impl StorageAllowance {
    pub(crate) fn new(opening: OpeningId, payer: AthanorId, ceiling: StorageCeiling) -> Self {
        Self {
            opening,
            payer,
            ceiling,
        }
    }

    pub(crate) fn covers(&self, opening: OpeningId, payer: AthanorId) -> bool {
        self.opening == opening && self.payer == payer
    }

    /// How many bytes its payer stores past it as `tx` sees them, and none
    /// without a ceiling. What was charged for, or is staged and in no row's
    /// keeping yet, is no part of it: that may come to nothing. A domain whose
    /// rows give way has so many of theirs go.
    pub fn past<'x>(&self, tx: &impl Tx<'x>) -> Result<u64, StoreError> {
        let tx = tx.reads();
        if !self.covers(tx.engine().opening, self.payer) {
            return Err(StoreError::Internal);
        }
        match (self.ceiling.0)(&tx)? {
            CapacityCeiling::Unlimited => Ok(0),
            CapacityCeiling::At(limit) => {
                // As where nobody has any staging.
                let stored = tx.engine().stored_bytes(self.payer, "\n")?;
                Ok(stored.saturating_sub(limit))
            }
        }
    }

    pub(crate) fn limit(&self, tx: &WriteTx<'_>) -> Result<Option<u64>, StoreError> {
        (self.ceiling.0)(&tx.read_only())
            .and_then(|ceiling| match ceiling {
                CapacityCeiling::Unlimited => Ok(None),
                CapacityCeiling::At(0) => Err(StoreError::StorageQuota),
                CapacityCeiling::At(limit) => Ok(Some(limit)),
            })
            .inspect_err(|why| {
                if *why == StoreError::StorageQuota {
                    // Earlier changes in this transaction cannot commit.
                    tx.engine().broken.borrow_mut().get_or_insert(why.clone());
                }
            })
    }
}

/// How a write of a row that keeps bytes is held to its storage quota.
pub enum RowQuota<'a> {
    /// Hold any increase to the payer's allowance.
    Within(&'a StorageAllowance),
    /// Count every byte while ending work or taking authority away on the
    /// control lane, even if this spends more than the payer's allowance.
    Ending,
}

pub(crate) const TOTALS: &str = "arca_byte_totals";
pub(crate) const ACCOUNTS: &str = "arca_account_bytes_";

fn held(row: &str, stagings: &str) -> String {
    format!("instr({stagings}, char(10) || {row}.held_by || char(10)) > 0")
}

fn charged_blob(row: &str, stagings: &str) -> String {
    let held = held(row, stagings);
    format!("({row}.state = 'live' OR ({row}.state = 'staged' AND {held}))")
}

/// The one sum of stored bytes. It includes held stagings until they are
/// abandoned or published.
pub(crate) fn sum(columns: &[&RowBytes]) -> String {
    let charged = charged_blob("b", "?2");
    let mut query = format!(
        "SELECT coalesce(sum(bytes), 0), coalesce(min(bytes), 0) FROM (
         SELECT b.size AS bytes FROM blobs AS b
         WHERE b.charged_to = ?1 AND b.state IN ('staged', 'live') AND {charged}"
    );
    for charge in columns {
        let column = sql::name(charge.column);
        let table = sql::name(charge.table);
        write!(
            query,
            " UNION ALL SELECT {column} FROM main.{table} WHERE athanor_id = ?1"
        )
        .expect("writing to a String succeeds");
    }
    query.push(')');
    query
}

/// The sum of the stored bytes that give way as their payer needs the room.
pub(crate) fn yielding(columns: &[&RowBytes]) -> Option<String> {
    let of = |charge: &&RowBytes| {
        let (column, table) = (sql::name(charge.yields?), sql::name(charge.table));
        Some(format!(
            "SELECT {column} AS bytes FROM main.{table} WHERE athanor_id = ?1"
        ))
    };
    let all: Vec<String> = columns.iter().filter_map(of).collect();
    let all = (!all.is_empty()).then(|| all.join(" UNION ALL "))?;
    Some(format!("SELECT coalesce(sum(bytes), 0) FROM ({all})"))
}

/// Gives the writer connection its transaction-local balances. SQLite makes
/// the adjustments with the rows they account for, including cascades and
/// any changes it undoes when a statement fails.
pub(crate) fn track(db: &Db, columns: &[&RowBytes]) -> rusqlite::Result<()> {
    if columns.is_empty() {
        return Ok(());
    }
    // An oversized total can become a real and refuse ordinary admission.
    // The temporary update itself must still let an ending through.
    db.batch(&format!(
        "CREATE TEMP TABLE {TOTALS} (
             payer TEXT PRIMARY KEY, bytes ANY NOT NULL, stagings TEXT NOT NULL
         ) STRICT, WITHOUT ROWID"
    ))?;
    let adjust = |table: &str, payer: &str, column: &str, blob: bool| {
        let change = |row: &str, sign| {
            let mut sql = format!(
                "UPDATE {TOTALS} SET bytes = bytes {sign} {row}.{column} WHERE payer = {row}.{payer}"
            );
            if blob {
                let charged = charged_blob(row, "stagings");
                write!(sql, " AND {charged}").expect("writing to a String succeeds");
            }
            sql.push(';');
            sql
        };
        let add = change("new", '+');
        let remove = change("old", '-');
        let update = format!("{remove}{add}");
        let name = sql::name(table);
        for (when, body) in [("INSERT", add), ("DELETE", remove), ("UPDATE", update)] {
            let trigger = sql::name(&format!("{ACCOUNTS}{table}_{when}"));
            db.batch(&format!(
                "CREATE TEMP TRIGGER {trigger} AFTER {when} ON main.{name} BEGIN {body} END"
            ))?;
        }
        Ok(())
    };
    for charge in columns {
        adjust(charge.table, "athanor_id", &sql::name(charge.column), false)?;
    }
    adjust("blobs", "charged_to", "size", true)
}

impl Engine {
    pub(crate) fn stored_bytes(&self, payer: AthanorId, stagings: &str) -> Result<u64, StoreError> {
        let stored = self.own("stored_bytes", |db| {
            db.row(
                &db.names.stored_bytes,
                params![payer.to_string(), stagings],
                |row| {
                    unsigned(row, 1)?;
                    unsigned(row, 0)
                },
            )
        })?;
        Ok(stored.unwrap_or(0))
    }

    /// How many of those give way as `payer` needs the room.
    pub(crate) fn yielding_bytes(&self, payer: AthanorId) -> Result<u64, StoreError> {
        let Some(sum) = &self.db.names.yielding_bytes else {
            return Ok(0);
        };
        let yields = self.own("stored_bytes", |db| {
            db.row(sum, [payer.to_string()], |row| unsigned(row, 0))
        })?;
        Ok(yields.unwrap_or(0))
    }

    /// The writer sums a payer's rows once, then follows their changes.
    fn track_bytes(&self, payer: AthanorId, stagings: &str) -> Result<u64, StoreError> {
        let key = payer.to_string();
        let found = self.own("stored_bytes", |db| {
            db.row(
                "SELECT bytes, stagings = ?2 FROM temp.arca_byte_totals WHERE payer = ?1",
                params![key, stagings],
                |row| Ok((unsigned(row, 0)?, row.get::<_, bool>(1)?)),
            )
        })?;
        if let Some((bytes, true)) = found {
            return Ok(bytes);
        }
        let bytes = if found.is_some() {
            // A staging can be abandoned without a change to its blob row.
            // Only the staged blobs need to be checked again in that case.
            let now = held("b", "?2");
            let before = held("b", "arca_byte_totals.stagings");
            let refresh = format!(
                "UPDATE temp.{TOTALS} SET bytes = bytes + (
                    SELECT coalesce(sum(b.size * (({now}) - ({before}))), 0)
                    FROM main.blobs AS b WHERE b.charged_to = ?1 AND b.state = 'staged'
                ), stagings = ?2 WHERE payer = ?1 RETURNING bytes"
            );
            self.own("stored_bytes", |db| {
                db.row(&refresh, params![key, stagings], |row| unsigned(row, 0))
            })?
            .ok_or(StoreError::Internal)?
        } else {
            let bytes = self.stored_bytes(payer, stagings)?;
            self.own("stored_bytes", |db| {
                db.run(
                    "INSERT INTO temp.arca_byte_totals (payer, bytes, stagings) VALUES (?, ?, ?)",
                    params![key, crate::schema::number(bytes)?, stagings],
                )
            })?;
            bytes
        };
        // Seeding or refreshing the temporary table does not change the home.
        self.had_changed.set(self.had_changed.get() + 1);
        Ok(bytes)
    }

    pub(crate) fn clear_byte_totals(&self) -> Result<(), StoreError> {
        if !self.db.names.row_bytes().is_empty() {
            self.own("stored_bytes", |db| {
                db.run("DELETE FROM temp.arca_byte_totals", [])
            })?;
        }
        Ok(())
    }

    pub(crate) fn within_bytes<T>(
        &self,
        payer: AthanorId,
        limit: Option<u64>,
        write: impl FnOnce() -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        let Some(limit) = limit else {
            return write();
        };
        let before = self.track_bytes(payer, &self.had())?;
        let written = write();
        let checked = self
            .own("stored_bytes", |db| {
                db.row(
                    "SELECT bytes FROM temp.arca_byte_totals WHERE payer = ?",
                    [payer.to_string()],
                    |row| unsigned(row, 0),
                )
            })
            .and_then(|after| {
                let after = after.ok_or(StoreError::Internal)?;
                let promised = self.depot.promised(payer);
                let is_past = |stored: u64| {
                    let used = stored.checked_add(promised);
                    used.is_none_or(|used| used > limit)
                };
                // What gives way is added up only where it decides.
                if after > before
                    && is_past(after)
                    && is_past(after.saturating_sub(self.yielding_bytes(payer)?))
                {
                    Err(StoreError::StorageQuota)
                } else {
                    Ok(())
                }
            });
        if let Err(why) = &checked {
            // The rows were written already. They cannot commit even if the
            // caller catches this refusal.
            self.broken.replace(Some(why.clone()));
        }
        checked?;
        written
    }
}
