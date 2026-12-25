// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Emissary's one table, of the home's own rows: where each chat stands. No
//! other domain reads it.

use arca::{HomeTx, Lane, Record, Row, Store, StoreError, Value};
use prima::{Seq, StandingId, ThreadRef};

/// Marks a statement as Emissary's.
pub(crate) enum EmissaryTables {}

arca::domain! {
    EmissaryTables, prefix = "emissary_", after = ["sanctum_"];
    migrations = "migrations/";
    tables { emissary_bridge_cursors: Home }
}

arca::statements! { EmissaryTables;
    PLACE = query "SELECT c.\"offset\", c.thread, c.seq FROM emissary_bridge_cursors c WHERE c.channel = :channel";
    KEPT = query "SELECT c.channel FROM emissary_bridge_cursors c ORDER BY c.channel";
    BEGIN = insert emissary_bridge_cursors (channel, offset, thread, seq);
    MOVE = update emissary_bridge_cursors
        set "\"offset\" = :offset, thread = :thread, seq = :seq" where "channel = :channel";
    FORGET = delete emissary_bridge_cursors where "channel = :channel";
}

/// Where one chat stands.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Place {
    /// The platform's own place in its queue, or none before its first
    /// message.
    pub(crate) offset: Option<String>,
    /// The thread its person last wrote in from there, or none before they
    /// did.
    pub(crate) thread: Option<ThreadRef>,
    /// The last item of that thread that was sent out.
    pub(crate) seq: Seq,
}

const CORRUPT: StoreError = StoreError::Corrupt {
    statement: "emissary_bridge_cursors",
};

fn maybe<'r>(row: &Row<'r>, name: &str) -> Result<Option<&'r str>, StoreError> {
    match row.get(name)? {
        Value::Null => Ok(None),
        Value::Text(text) => Ok(Some(text)),
        Value::Integer(_) | Value::Blob(_) => Err(CORRUPT),
    }
}

impl Record for Place {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let thread = maybe(row, "thread")?.map(ThreadRef::parse).transpose();
        let seq = u64::try_from(row.integer("seq")?).map_err(|_| CORRUPT)?;
        Ok(Self {
            offset: maybe(row, "offset")?.map(str::to_owned),
            thread: thread.map_err(|_| CORRUPT)?,
            seq: Seq(seq),
        })
    }
}

/// A channel that has a place.
struct Channel(StandingId);

impl Record for Channel {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let channel = StandingId::parse(row.text("channel")?);
        channel.map(Self).map_err(|_| CORRUPT)
    }
}

impl Place {
    /// Where `channel` stands: at the beginning, before it moved at all.
    pub(crate) fn of(
        rows: &HomeTx<'_, '_, EmissaryTables>,
        channel: StandingId,
    ) -> Result<Self, StoreError> {
        let channel = channel.to_string();
        let kept: Option<Self> = rows.one(PLACE, [("channel", Value::Text(&channel))])?;
        Ok(kept.unwrap_or_default())
    }

    /// Moves `channel` as `moves` says, in one transaction, and answers where
    /// it stands then.
    pub(crate) async fn moved(
        store: &Store,
        channel: StandingId,
        moves: impl FnOnce(&mut Self) + Send + 'static,
    ) -> Result<Self, StoreError> {
        let moved = store.write(Lane::Normal, move |tx| {
            let rows = tx.home::<EmissaryTables>();
            let mut place = Self::of(&rows, channel)?;
            moves(&mut place);
            place.keep(&rows, channel)?;
            Ok(place)
        });
        moved.await
    }

    fn keep(
        &self,
        rows: &HomeTx<'_, '_, EmissaryTables>,
        channel: StandingId,
    ) -> Result<(), StoreError> {
        let (channel, thread) = (channel.to_string(), self.thread.map(|it| it.to_string()));
        let seq = i64::try_from(self.seq.0).map_err(|_| CORRUPT)?;
        let params = [
            ("channel", Value::Text(&channel)),
            (
                "offset",
                self.offset.as_deref().map_or(Value::Null, Value::Text),
            ),
            ("thread", thread.as_deref().map_or(Value::Null, Value::Text)),
            ("seq", Value::Integer(seq)),
        ];
        if rows.run(MOVE, params)?.0 == 0 {
            rows.run(BEGIN, params)?;
        }
        Ok(())
    }

    /// Drops the place of every channel but the `carried` ones.
    pub(crate) async fn forget_all_but(
        store: &Store,
        carried: Vec<StandingId>,
    ) -> Result<(), StoreError> {
        let forgotten = store.write(Lane::Normal, move |tx| {
            let rows = tx.home::<EmissaryTables>();
            let kept: Vec<Channel> = rows.many(KEPT, [])?;
            for Channel(gone) in kept.iter().filter(|it| !carried.contains(&it.0)) {
                rows.run(FORGET, [("channel", Value::Text(&gone.to_string()))])?;
            }
            Ok(())
        });
        forgotten.await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn its_statements_name_its_own_table() {
        arca::testkit::check::<EmissaryTables>();
    }

    #[tokio::test]
    async fn a_chat_stands_where_it_was_moved_to_until_it_is_carried_no_more() {
        let clock = arca::testkit::clock();
        let store =
            arca::testkit::opening_with_domains(&clock, &[sanctum::DOMAIN, crate::DOMAIN]).store;
        let [one, other] = [1, 2].map(|n| StandingId::mint(1, [n; 10]));
        let stands = async |channel| Place::moved(&store, channel, |_| {}).await.unwrap();
        assert_eq!(stands(one).await, Place::default());

        let thread = ThreadRef::parse("thr_01a09fee-045b-770b-b745-a62792bb8798").unwrap();
        let moved = Place::moved(&store, one, |place| place.offset = Some("7".to_owned()));
        assert_eq!(moved.await.unwrap().offset.as_deref(), Some("7"));
        // What one part of the gateway moves leaves the rest where it was.
        let moved = Place::moved(&store, one, move |place| {
            (place.thread, place.seq) = (Some(thread), Seq(9));
        });
        let place = Place {
            offset: Some("7".to_owned()),
            thread: Some(thread),
            seq: Seq(9),
        };
        assert_eq!(moved.await.unwrap(), place);
        assert_eq!(stands(one).await, place);
        assert_eq!(stands(other).await, Place::default());

        Place::forget_all_but(&store, vec![one]).await.unwrap();
        assert_eq!(stands(one).await, place);
        Place::forget_all_but(&store, vec![]).await.unwrap();
        assert_eq!(stands(one).await, Place::default());
    }
}
