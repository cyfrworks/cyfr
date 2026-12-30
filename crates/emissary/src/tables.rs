// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Emissary's tables, of the home's own rows: how far each bot's queue was
//! taken, how far each chat was told, and what it is still owed of that. No
//! other domain reads them.

use arca::{Head, Lane, Record, Row, Store, StoreError, Value};
use prima::{EntryId, Seq, StandingId, ThreadRef};

/// Marks a statement as Emissary's.
pub(crate) enum EmissaryTables {}

arca::domain! {
    EmissaryTables, prefix = "emissary_", after = ["sanctum_"];
    migrations = "migrations/";
    tables {
        emissary_bot_cursors: Home,
        emissary_bridge_cursors: Home,
        emissary_bridge_owed: Home,
    }
}

arca::statements! { EmissaryTables;
    TAKEN = query "SELECT b.\"offset\" FROM emissary_bot_cursors b WHERE b.bot = :bot";
    BOTS = query "SELECT b.bot FROM emissary_bot_cursors b ORDER BY b.bot";
    TAKES_FIRST = insert emissary_bot_cursors (bot, offset);
    TAKES = update emissary_bot_cursors set "\"offset\" = :offset" where "bot = :bot";
    FORGET_BOT = delete emissary_bot_cursors where "bot = :bot";

    TOLD = query "SELECT c.thread, c.seq FROM emissary_bridge_cursors c WHERE c.channel = :channel";
    CHANNELS = query "SELECT c.channel FROM emissary_bridge_cursors c ORDER BY c.channel";
    FOLLOWS_FIRST = insert emissary_bridge_cursors (channel, thread, seq);
    FOLLOWS = update emissary_bridge_cursors
        set "thread = :thread, seq = :seq" where "channel = :channel";
    TELLS = update emissary_bridge_cursors
        set "seq = :seq" where "channel = :channel AND thread = :thread AND seq < :seq";
    FORGET_CHANNEL = delete emissary_bridge_cursors where "channel = :channel";

    OWED = query "SELECT o.thread, o.seq, o.is_whole FROM emissary_bridge_owed o
        WHERE o.channel = :channel ORDER BY o.thread, o.seq";
    OWES_FIRST = insert emissary_bridge_owed (channel, thread, seq, is_whole);
    OWES = update emissary_bridge_owed set "is_whole = :is_whole"
        where "channel = :channel AND thread = :thread AND seq = :seq";
    OWES_NOTHING = delete emissary_bridge_owed
        where "channel = :channel AND thread = :thread AND seq = :seq";
    FORGET_OWED = delete emissary_bridge_owed where "channel = :channel";
}

/// Rises when a chat goes on in another thread (`follows`).
pub(crate) const FOLLOWED: Head = Head::new("emissary.chat.followed");

const fn corrupt(statement: &'static str) -> StoreError {
    StoreError::Corrupt { statement }
}

fn number(seq: Seq) -> Result<i64, StoreError> {
    i64::try_from(seq.0).map_err(|_| corrupt("emissary_bridge_cursors"))
}

/// The platform's own place in a bot's queue.
struct Offset(String);

impl Record for Offset {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self(row.text("offset")?.to_owned()))
    }
}

struct Bot(EntryId);

impl Record for Bot {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let bot = EntryId::parse(row.text("bot")?);
        bot.map(Self).map_err(|_| corrupt("emissary_bot_cursors"))
    }
}

struct Channel(StandingId);

impl Record for Channel {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let channel = StandingId::parse(row.text("channel")?);
        channel
            .map(Self)
            .map_err(|_| corrupt("emissary_bridge_cursors"))
    }
}

/// The thread a chat goes on in, and the last item of it that was told
/// there.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Told {
    pub(crate) thread: ThreadRef,
    pub(crate) seq: Seq,
}

impl Record for Told {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let thread = ThreadRef::parse(row.text("thread")?).ok();
        let seq = u64::try_from(row.integer("seq")?).ok();
        let read = thread.zip(seq);
        let (thread, seq) = read.ok_or(corrupt("emissary_bridge_cursors"))?;
        Ok(Self {
            thread,
            seq: Seq(seq),
        })
    }
}

/// What a chat is still to be told of something.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Owed {
    /// All of it: none of it reached anyone.
    Whole,
    /// That it is there to be read in CYFR, and no more.
    Notice,
}

struct Owes(Told, Owed);

impl Record for Owes {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let owed = match row.integer("is_whole")? {
            1 => Owed::Whole,
            0 => Owed::Notice,
            _ => return Err(corrupt("emissary_bridge_owed")),
        };
        Ok(Self(Told::read(row)?, owed))
    }
}

/// How far the queue of `bot` was taken. None before its first message.
pub(crate) async fn taken(store: &Store, bot: EntryId) -> Result<Option<String>, StoreError> {
    let taken = store.read(move |tx| {
        let rows = tx.home::<EmissaryTables>();
        let taken: Option<Offset> = rows.one(TAKEN, [("bot", Value::Text(&bot.to_string()))])?;
        Ok(taken.map(|Offset(offset)| offset))
    });
    taken.await
}

/// Keeps that the queue of `bot` was taken up to `offset`.
pub(crate) async fn takes(store: &Store, bot: EntryId, offset: String) -> Result<(), StoreError> {
    let takes = store.write(Lane::Normal, move |tx| {
        let (rows, bot) = (tx.home::<EmissaryTables>(), bot.to_string());
        let params = [("bot", Value::Text(&bot)), ("offset", Value::Text(&offset))];
        if rows.run(TAKES, params)?.0 == 0 {
            rows.run(TAKES_FIRST, params)?;
        }
        Ok(())
    });
    takes.await
}

/// Where the chat of `channel` goes on. None before its person wrote
/// anything there.
pub(crate) async fn told(store: &Store, channel: StandingId) -> Result<Option<Told>, StoreError> {
    let told = store.read(move |tx| {
        let rows = tx.home::<EmissaryTables>();
        rows.one(TOLD, [("channel", Value::Text(&channel.to_string()))])
    });
    told.await
}

/// Has the chat of `channel` go on in `on`, unless that is the thread it is
/// in: how far it was told of one stays as it is.
pub(crate) async fn follows(
    store: &Store,
    channel: StandingId,
    on: Told,
) -> Result<(), StoreError> {
    let follows = store.write(Lane::Normal, move |tx| {
        let rows = tx.home::<EmissaryTables>();
        let (channel, thread) = (channel.to_string(), on.thread.to_string());
        let there: Option<Told> = rows.one(TOLD, [("channel", Value::Text(&channel))])?;
        if there.is_some_and(|there| there.thread == on.thread) {
            return Ok(());
        }
        let params = [
            ("channel", Value::Text(&channel)),
            ("thread", Value::Text(&thread)),
            ("seq", Value::Integer(number(on.seq)?)),
        ];
        if rows.run(FOLLOWS, params)?.0 == 0 {
            rows.run(FOLLOWS_FIRST, params)?;
        }
        rows.signal(FOLLOWED);
        Ok(())
    });
    follows.await
}

/// Keeps that the chat of `channel` was told the item `told`, but for what it
/// is still `owed` of it. How far it was told only ever goes on, and only in
/// the thread it goes on in.
pub(crate) async fn tells(
    store: &Store,
    channel: StandingId,
    told: Told,
    owed: Option<Owed>,
) -> Result<(), StoreError> {
    let tells = store.write(Lane::Normal, move |tx| {
        let rows = tx.home::<EmissaryTables>();
        let (channel, thread) = (channel.to_string(), told.thread.to_string());
        let item = [
            ("channel", Value::Text(&channel)),
            ("thread", Value::Text(&thread)),
            ("seq", Value::Integer(number(told.seq)?)),
        ];
        rows.run(TELLS, item)?;
        let Some(owed) = owed else {
            return rows.run(OWES_NOTHING, item).map(drop);
        };
        let [channel, thread, seq] = item;
        let is_whole = Value::Integer((owed == Owed::Whole).into());
        let owes = [channel, thread, seq, ("is_whole", is_whole)];
        if rows.run(OWES, owes)?.0 == 0 {
            rows.run(OWES_FIRST, owes)?;
        }
        Ok(())
    });
    tells.await
}

/// What the chat of `channel` is still to be told of what it was told, in its
/// order.
pub(crate) async fn owed(
    store: &Store,
    channel: StandingId,
) -> Result<Vec<(Told, Owed)>, StoreError> {
    let owed = store.read(move |tx| {
        let rows = tx.home::<EmissaryTables>();
        let owed: Vec<Owes> = rows.many(OWED, [("channel", Value::Text(&channel.to_string()))])?;
        Ok(owed
            .into_iter()
            .map(|Owes(told, owed)| (told, owed))
            .collect())
    });
    owed.await
}

/// Drops what is kept of every bot but `bots` and every chat but `channels`.
pub(crate) async fn forget_all_but(
    store: &Store,
    bots: Vec<EntryId>,
    channels: Vec<StandingId>,
) -> Result<(), StoreError> {
    let forgotten = store.write(Lane::Normal, move |tx| {
        let rows = tx.home::<EmissaryTables>();
        let kept: Vec<Bot> = rows.many(BOTS, [])?;
        for Bot(gone) in kept.iter().filter(|it| !bots.contains(&it.0)) {
            rows.run(FORGET_BOT, [("bot", Value::Text(&gone.to_string()))])?;
        }
        let kept: Vec<Channel> = rows.many(CHANNELS, [])?;
        for Channel(gone) in kept.iter().filter(|it| !channels.contains(&it.0)) {
            let gone = gone.to_string();
            rows.run(FORGET_CHANNEL, [("channel", Value::Text(&gone))])?;
            rows.run(FORGET_OWED, [("channel", Value::Text(&gone))])?;
        }
        Ok(())
    });
    forgotten.await
}

#[cfg(test)]
mod tests {
    use super::*;

    fn store() -> Store {
        let clock = arca::testkit::clock();
        arca::testkit::opening_with_domains(&clock, &[sanctum::DOMAIN, crate::DOMAIN]).store
    }

    #[test]
    fn its_statements_name_its_own_tables() {
        arca::testkit::check::<EmissaryTables>();
    }

    #[tokio::test]
    async fn a_chat_is_told_on_in_the_thread_it_went_to_last() {
        let store = store();
        let [one, other] = [1, 2].map(|n| StandingId::mint(1, [n; 10]));
        let at = |thread: &str, seq| Told {
            thread: ThreadRef::parse(&format!("thr_01a09fee-045b-770b-b745-a62792bb{thread}"))
                .unwrap(),
            seq: Seq(seq),
        };
        assert_eq!(told(&store, one).await, Ok(None));
        let mut followed = store.signal(FOLLOWED);
        let mut rose = || {
            let rose = followed.has_changed().unwrap();
            followed.borrow_and_update();
            rose
        };

        follows(&store, one, at("8798", 4)).await.unwrap();
        assert!(rose());
        tells(&store, one, at("8798", 9), None).await.unwrap();
        // Neither what was told before, nor what is written there again,
        // takes it back.
        tells(&store, one, at("8798", 7), None).await.unwrap();
        follows(&store, one, at("8798", 5)).await.unwrap();
        assert!(!rose());
        assert_eq!(told(&store, one).await, Ok(Some(at("8798", 9))));

        // Another thread counts anew, and the last one is told of no more.
        follows(&store, one, at("8799", 1)).await.unwrap();
        assert!(rose());
        tells(&store, one, at("8798", 12), None).await.unwrap();
        assert_eq!(told(&store, one).await, Ok(Some(at("8799", 1))));
        assert_eq!(told(&store, other).await, Ok(None));
    }

    /// What did not reach a chat is owed to it, whichever thread that goes on
    /// in and however far it was told by then, until it is told.
    #[tokio::test]
    async fn what_a_chat_is_owed_is_kept_until_it_is_told() {
        let store = store();
        let [one, other] = [1, 2].map(|n| StandingId::mint(1, [n; 10]));
        let at = |seq| Told {
            thread: ThreadRef::parse("thr_01a09fee-045b-770b-b745-a62792bb8798").unwrap(),
            seq: Seq(seq),
        };
        follows(&store, one, at(1)).await.unwrap();
        // It is told on past what it is owed.
        tells(&store, one, at(5), Some(Owed::Notice)).await.unwrap();
        tells(&store, one, at(6), None).await.unwrap();
        tells(&store, one, at(3), Some(Owed::Whole)).await.unwrap();
        assert_eq!(told(&store, one).await, Ok(Some(at(6))));
        let all = vec![(at(3), Owed::Whole), (at(5), Owed::Notice)];
        assert_eq!(owed(&store, one).await, Ok(all));
        assert_eq!(owed(&store, other).await, Ok(vec![]));

        tells(&store, one, at(5), Some(Owed::Whole)).await.unwrap();
        tells(&store, one, at(3), None).await.unwrap();
        assert_eq!(owed(&store, one).await, Ok(vec![(at(5), Owed::Whole)]));
        assert_eq!(told(&store, one).await, Ok(Some(at(6))));
    }

    #[tokio::test]
    async fn what_nobody_carries_any_more_is_forgotten() {
        let store = store();
        let [bot, gone] = [1, 2].map(|n| EntryId::mint(1, [n; 10]));
        let channel = StandingId::mint(1, [1; 10]);
        let on = Told {
            thread: ThreadRef::parse("thr_01a09fee-045b-770b-b745-a62792bb8798").unwrap(),
            seq: Seq(1),
        };
        for of in [bot, gone] {
            assert_eq!(taken(&store, of).await, Ok(None));
            for offset in ["7", "8"] {
                takes(&store, of, offset.to_owned()).await.unwrap();
            }
        }
        follows(&store, channel, on).await.unwrap();
        tells(&store, channel, on, Some(Owed::Whole)).await.unwrap();
        let is_owed = vec![(on, Owed::Whole)];

        forget_all_but(&store, vec![bot], vec![channel])
            .await
            .unwrap();
        assert_eq!(taken(&store, bot).await, Ok(Some("8".to_owned())));
        assert_eq!(taken(&store, gone).await, Ok(None));
        assert_eq!(told(&store, channel).await, Ok(Some(on)));
        assert_eq!(owed(&store, channel).await, Ok(is_owed));
        forget_all_but(&store, vec![], vec![]).await.unwrap();
        assert_eq!(taken(&store, bot).await, Ok(None));
        assert_eq!(told(&store, channel).await, Ok(None));
        assert_eq!(owed(&store, channel).await, Ok(vec![]));
    }
}
