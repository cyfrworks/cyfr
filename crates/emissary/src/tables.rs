// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Emissary's one table, of the home's own rows: where each paired chat
//! stands. No other domain reads it.

use arca::{HomeRead, HomeTx, Record, Row, StoreError, Value};
use prima::{Seq, StandingId};

/// Marks a statement as Emissary's.
pub(crate) enum EmissaryTables {}

arca::domain! {
    EmissaryTables, prefix = "emissary_", after = ["sanctum_"];
    migrations = "migrations/";
    tables { emissary_bridge_cursors: Home }
}

arca::statements! { EmissaryTables;
    PLACE = query "SELECT c.\"offset\", c.seq FROM emissary_bridge_cursors c WHERE c.channel = :channel";
    BEGIN = insert emissary_bridge_cursors (channel, offset, seq);
    MOVE = update emissary_bridge_cursors
        set "\"offset\" = :offset, seq = :seq" where "channel = :channel";
    FORGET = delete emissary_bridge_cursors where "channel = :channel";
}

/// Where one paired chat stands.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Place {
    /// The platform's own place in its queue, or none before its first
    /// message.
    pub(crate) offset: Option<String>,
    /// The last item sent out.
    pub(crate) seq: Seq,
}

impl Record for Place {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let offset = match row.get("offset")? {
            Value::Null => None,
            Value::Text(offset) => Some(offset.to_owned()),
            Value::Integer(_) | Value::Blob(_) => return Err(StoreError::Internal),
        };
        let seq = u64::try_from(row.integer("seq")?).map_err(|_| StoreError::Internal)?;
        Ok(Self {
            offset,
            seq: Seq(seq),
        })
    }
}

impl Place {
    /// Where `channel` stands, or none before it moved at all.
    pub(crate) fn of(
        rows: &HomeRead<'_, '_, EmissaryTables>,
        channel: StandingId,
    ) -> Result<Option<Self>, StoreError> {
        let channel = channel.to_string();
        rows.one(PLACE, [("channel", Value::Text(&channel))])
    }

    /// Moves `channel` here, in the transaction that took what it passed.
    pub(crate) fn keep(
        &self,
        rows: &HomeTx<'_, '_, EmissaryTables>,
        channel: StandingId,
    ) -> Result<(), StoreError> {
        let channel = channel.to_string();
        let seq = i64::try_from(self.seq.0).map_err(|_| StoreError::Internal)?;
        let params = [
            ("channel", Value::Text(&channel)),
            (
                "offset",
                self.offset.as_deref().map_or(Value::Null, Value::Text),
            ),
            ("seq", Value::Integer(seq)),
        ];
        if rows.run(MOVE, params)?.0 == 0 {
            rows.run(BEGIN, params)?;
        }
        Ok(())
    }

    /// Drops the place of a channel whose standing is gone.
    pub(crate) fn forget(
        rows: &HomeTx<'_, '_, EmissaryTables>,
        channel: StandingId,
    ) -> Result<(), StoreError> {
        let channel = channel.to_string();
        rows.run(FORGET, [("channel", Value::Text(&channel))])?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn its_statements_name_its_own_table() {
        arca::testkit::check::<EmissaryTables>();
    }
}
