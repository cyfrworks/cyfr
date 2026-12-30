// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The bytes charged to one athanor, in the writer's transaction.

use std::fmt::Write as _;

use prima::AthanorId;
use prima::limits::CapacityCeiling;
use rusqlite::params;

use crate::domain::RowBytes;
use crate::engine::{Engine, unsigned};
use crate::error::StoreError;
use crate::sql;
use crate::store::OpeningId;
use crate::tx::ReadTx;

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

    pub(crate) fn limit(&self, tx: &ReadTx<'_>) -> Result<Option<u64>, StoreError> {
        match (self.ceiling.0)(tx)? {
            CapacityCeiling::Unlimited => Ok(None),
            CapacityCeiling::At(0) => Err(StoreError::StorageQuota),
            CapacityCeiling::At(limit) => Ok(Some(limit)),
        }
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

/// The one sum of stored bytes. It includes held stagings until they are
/// abandoned or published.
pub(crate) fn sum(columns: &[&RowBytes]) -> String {
    let mut query = String::from(
        "SELECT coalesce(sum(bytes), 0), coalesce(min(bytes), 0) FROM (
         SELECT size AS bytes FROM blobs
         WHERE charged_to = ?1 AND state IN ('staged', 'live')
         AND (state = 'live' OR instr(?2, char(10) || held_by || char(10)) > 0)",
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

    pub(crate) fn within_bytes<T>(
        &self,
        payer: AthanorId,
        limit: Option<u64>,
        write: impl FnOnce() -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        let Some(limit) = limit else {
            return write();
        };
        let stagings = self.had();
        let before = self.stored_bytes(payer, &stagings)?;
        let written = write();
        let checked = self.stored_bytes(payer, &stagings).and_then(|after| {
            let used = after.checked_add(self.depot.promised(payer));
            if after > before && used.is_none_or(|used| used > limit) {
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
