// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Emissary's tables, of the home's own rows: how far each bot's queue was
//! taken, and how far each chat was told. No other domain reads them.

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
    SAID = query "SELECT c.said FROM emissary_bridge_cursors c WHERE c.channel = :channel";
    FOLLOWS_FIRST = insert emissary_bridge_cursors (channel, thread, seq, said);
    FOLLOWS = update emissary_bridge_cursors
        set "thread = :thread, seq = :seq, said = :said" where "channel = :channel";
    SAYS = update emissary_bridge_cursors set "said = :said" where "channel = :channel";
    TELLS = update emissary_bridge_cursors
        set "seq = :seq" where "channel = :channel AND thread = :thread AND seq = :was";
    UNTELLS = update emissary_bridge_cursors
        set "seq = :seq" where "channel = :channel AND thread = :thread AND seq > :seq";
    FORGET_CHANNEL = delete emissary_bridge_cursors where "channel = :channel";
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

/// The place of the last call that took a chat somewhere. None where that was
/// before it was kept.
struct Said(Option<Seq>);

impl Record for Said {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let said = match row.get("said")? {
            Value::Null => return Ok(Self(None)),
            Value::Integer(said) => u64::try_from(said).ok(),
            _ => None,
        };
        let said = said.ok_or(corrupt("emissary_bridge_cursors"))?;
        Ok(Self(Some(Seq(said))))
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

/// Has the chat of `channel` go on in `on`, where its person wrote, unless
/// that is the thread it is in: how far it was told of one stays as it is.
///
/// `said` is the place of the call that sent it (`Answered::place`), and
/// whether that repeats one before (`Answered::is_repeat`). What was sent before
/// the last that took the chat somewhere, and comes again, takes it nowhere.
/// What the home stopped before it was followed still does. Where the place of
/// that last one was not kept, what comes again is told by its thread: a chat
/// is in the thread of a day, and those of later days are named later.
pub(crate) async fn follows(
    store: &Store,
    channel: StandingId,
    on: Told,
    (said, is_repeat): (Seq, bool),
) -> Result<(), StoreError> {
    let follows = store.write(Lane::Normal, move |tx| {
        let rows = tx.home::<EmissaryTables>();
        let (channel, thread) = (channel.to_string(), on.thread.to_string());
        let of = ("channel", Value::Text(&channel));
        let last: Option<Said> = rows.one(SAID, [of])?;
        let there: Option<Told> = rows.one(TOLD, [of])?;
        let is_before = match last {
            Some(Said(Some(last))) => last >= said,
            Some(Said(None)) => {
                let there = there.map(|there| there.thread.to_string());
                is_repeat && there.is_some_and(|there| there > thread)
            }
            None => false,
        };
        if is_before {
            return Ok(());
        }
        let said = ("said", Value::Integer(number(said)?));
        if there.is_some_and(|there| there.thread == on.thread) {
            return rows.run(SAYS, [said, of]).map(drop);
        }
        let params = [
            of,
            ("thread", Value::Text(&thread)),
            ("seq", Value::Integer(number(on.seq)?)),
            said,
        ];
        if rows.run(FOLLOWS, params)?.0 == 0 {
            rows.run(FOLLOWS_FIRST, params)?;
        }
        rows.signal(FOLLOWED);
        Ok(())
    });
    follows.await
}

/// Keeps that the chat of `channel` was told up to `told`, if it still goes
/// on in that thread and was told of it up to `was` until now.
pub(crate) async fn tells(
    store: &Store,
    channel: StandingId,
    told: Told,
    was: Seq,
) -> Result<(), StoreError> {
    let tells = store.write(Lane::Normal, move |tx| {
        let (channel, thread) = (channel.to_string(), told.thread.to_string());
        let params = [
            ("channel", Value::Text(&channel)),
            ("thread", Value::Text(&thread)),
            ("seq", Value::Integer(number(told.seq)?)),
            ("was", Value::Integer(number(was)?)),
        ];
        tx.home::<EmissaryTables>().run(TELLS, params).map(drop)
    });
    tells.await
}

/// Keeps that the chat of `channel` was told no further than `told`, if it
/// still goes on in that thread: what came after did not reach it.
pub(crate) async fn untells(
    store: &Store,
    channel: StandingId,
    told: Told,
) -> Result<(), StoreError> {
    let untells = store.write(Lane::Normal, move |tx| {
        let (channel, thread) = (channel.to_string(), told.thread.to_string());
        let params = [
            ("channel", Value::Text(&channel)),
            ("thread", Value::Text(&thread)),
            ("seq", Value::Integer(number(told.seq)?)),
        ];
        tx.home::<EmissaryTables>().run(UNTELLS, params).map(drop)
    });
    untells.await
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

        follows(&store, one, at("8798", 4), (Seq(1), false))
            .await
            .unwrap();
        assert!(rose());
        tells(&store, one, at("8798", 9), Seq(4)).await.unwrap();
        // Neither whoever read it from where it was before, nor what is
        // written there again, takes it back.
        tells(&store, one, at("8798", 7), Seq(4)).await.unwrap();
        follows(&store, one, at("8798", 5), (Seq(2), false))
            .await
            .unwrap();
        assert!(!rose());
        assert_eq!(told(&store, one).await, Ok(Some(at("8798", 9))));

        // What did not reach the chat is told again: it goes back, and
        // never on, and whoever was past that keeps nothing more.
        untells(&store, one, at("8798", 11)).await.unwrap();
        assert_eq!(told(&store, one).await, Ok(Some(at("8798", 9))));
        untells(&store, one, at("8798", 6)).await.unwrap();
        untells(&store, one, at("8798", 8)).await.unwrap();
        tells(&store, one, at("8798", 10), Seq(9)).await.unwrap();
        assert_eq!(told(&store, one).await, Ok(Some(at("8798", 6))));

        // Another thread counts anew, and the last one is told of no more.
        follows(&store, one, at("8799", 1), (Seq(4), false))
            .await
            .unwrap();
        assert!(rose());
        tells(&store, one, at("8798", 12), Seq(6)).await.unwrap();
        untells(&store, one, at("8798", 0)).await.unwrap();
        assert_eq!(told(&store, one).await, Ok(Some(at("8799", 1))));
        assert_eq!(told(&store, other).await, Ok(None));

        // What was sent before, and comes again, takes it back to no earlier
        // one, followed at the time or not. What is sent there now does.
        for earlier in [2, 3] {
            follows(&store, one, at("8798", 5), (Seq(earlier), false))
                .await
                .unwrap();
        }
        assert!(!rose());
        assert_eq!(told(&store, one).await, Ok(Some(at("8799", 1))));
        follows(&store, one, at("8798", 13), (Seq(5), false))
            .await
            .unwrap();
        assert!(rose());
        assert_eq!(told(&store, one).await, Ok(Some(at("8798", 13))));
    }

    /// A chat of a home that is updated is where its person wrote last. What they
    /// wrote on an earlier day, and comes again, takes it back nowhere. What the
    /// home had taken and not followed yet does, and so does what they write.
    #[tokio::test]
    async fn a_chat_of_an_older_home_goes_back_nowhere() {
        const OLDER: &str = "ALTER TABLE emissary_bridge_cursors DROP COLUMN said;
            DELETE FROM migrations WHERE domain = 'emissary_' AND number >= 2;";
        struct Folder(std::path::PathBuf);
        impl Drop for Folder {
            fn drop(&mut self) {
                let _ = std::fs::remove_dir_all(&self.0);
            }
        }
        let named = format!("cyfr-emissary-{}", std::process::id());
        let folder = Folder(std::env::temp_dir().join(named));
        let clock = arca::testkit::clock();
        let opens = || {
            let domains = [sanctum::DOMAIN, crate::DOMAIN];
            arca::testkit::opening_in(&folder.0, None, &domains, &clock).unwrap()
        };
        let channel = StandingId::mint(1, [1; 10]);
        let day = |n: u8| Told {
            thread: ThreadRef::Own(prima::ThreadId::mint(u64::from(n) * 86_400_000, [1; 10])),
            seq: Seq(1),
        };
        let opening = opens();
        follows(&opening.store, channel, day(1), (Seq(1), false))
            .await
            .unwrap();
        follows(&opening.store, channel, day(2), (Seq(2), false))
            .await
            .unwrap();
        opening.lease.release().await.unwrap();
        drop(opening.store);
        arca::testkit::by_hand(&folder.0, OLDER);

        let store = opens().store;
        let at = async || told(&store, channel).await.unwrap().unwrap();
        follows(&store, channel, day(1), (Seq(1), true))
            .await
            .unwrap();
        assert_eq!(at().await, day(2));
        follows(&store, channel, day(3), (Seq(3), true))
            .await
            .unwrap();
        assert_eq!(at().await, day(3));
        follows(&store, channel, day(2), (Seq(2), true))
            .await
            .unwrap();
        assert_eq!(at().await, day(3));
        // What is written now is where they are, whatever the day is called.
        follows(&store, channel, day(2), (Seq(4), false))
            .await
            .unwrap();
        assert_eq!(at().await, day(2));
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
        follows(&store, channel, on, (Seq(1), false)).await.unwrap();

        forget_all_but(&store, vec![bot], vec![channel])
            .await
            .unwrap();
        assert_eq!(taken(&store, bot).await, Ok(Some("8".to_owned())));
        assert_eq!(taken(&store, gone).await, Ok(None));
        assert_eq!(told(&store, channel).await, Ok(Some(on)));
        forget_all_but(&store, vec![], vec![]).await.unwrap();
        assert_eq!(taken(&store, bot).await, Ok(None));
        assert_eq!(told(&store, channel).await, Ok(None));
    }
}
