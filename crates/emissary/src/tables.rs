// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Emissary's tables, of the home's own rows: how far each bot's queue was
//! taken, how far each chat was told, what it is still owed of that, and which
//! messages of it may not have arrived. No other domain reads them.

use arca::{Head, Lane, Record, Row, Store, StoreError, Value};
use prima::digest::Digest;
use prima::{CardId, EntryId, Seq, StandingId, ThreadRef};

/// Marks a statement as Emissary's.
pub(crate) enum EmissaryTables {}

arca::domain! {
    EmissaryTables, prefix = "emissary_", after = ["sanctum_"];
    migrations = "migrations/";
    tables {
        emissary_bot_cursors: Home,
        emissary_bridge_cursors: Home,
        emissary_bridge_owed: Home,
        emissary_bridge_sent: Home,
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
    TOLD_CHANNELS = query "SELECT o.channel FROM emissary_bridge_owed o
        UNION SELECT s.channel FROM emissary_bridge_sent s ORDER BY channel";
    FOLLOWS_FIRST = insert emissary_bridge_cursors (channel, thread, seq);
    FOLLOWS = update emissary_bridge_cursors
        set "thread = :thread, seq = :seq" where "channel = :channel";
    TELLS = update emissary_bridge_cursors
        set "seq = :seq" where "channel = :channel AND thread = :thread AND seq < :seq";
    FORGET_CHANNEL = delete emissary_bridge_cursors where "channel = :channel";

    OWED = query "SELECT o.said, o.seq, o.owed, o.taken, o.text FROM emissary_bridge_owed o
        WHERE o.channel = :channel ORDER BY o.said, o.seq";
    OWED_OF = query "SELECT o.said, o.seq, o.owed, o.taken, o.text FROM emissary_bridge_owed o
        WHERE o.channel = :channel AND o.said = :said AND o.seq = :seq";
    OWES_FIRST = insert emissary_bridge_owed (channel, said, seq, owed, taken, text);
    OWES_NO_MORE = delete emissary_bridge_owed
        where "channel = :channel AND said = :said AND seq = :seq";
    FORGET_OWED = delete emissary_bridge_owed where "channel = :channel";

    SENT = query "SELECT s.said, s.seq, s.is_whole, s.is_notice, s.wrote
        FROM emissary_bridge_sent s WHERE s.channel = :channel AND s.message = :message";
    SENT_OF = query "SELECT s.said, s.seq, s.is_whole, s.is_notice, s.wrote
        FROM emissary_bridge_sent s
        WHERE s.channel = :channel AND s.said = :said AND s.seq = :seq";
    SENDS = insert emissary_bridge_sent
        (channel, message, said, seq, is_whole, is_notice, wrote, until);
    IS_NOT_WHOLE = update emissary_bridge_sent set "is_whole = 0"
        where "channel = :channel AND said = :said AND seq = :seq";
    ENDS = delete emissary_bridge_sent where "channel = :channel AND message = :message";
    ENDS_OF = delete emissary_bridge_sent
        where "channel = :channel AND said = :said AND seq = :seq";
    ENDS_PAST = delete emissary_bridge_sent where "channel = :channel AND until < :now";
    FORGET_SENT = delete emissary_bridge_sent where "channel = :channel";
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

/// What a chat is told of.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum What {
    /// An item of a thread.
    Item(Told),
    Card(CardId),
}

impl What {
    /// It as its rows name it.
    fn named(self) -> Result<(String, i64), StoreError> {
        match self {
            Self::Item(Told { thread, seq }) => Ok((thread.to_string(), number(seq)?)),
            Self::Card(card) => Ok((card.to_string(), 0)),
        }
    }

    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let (said, seq) = (row.text("said")?, row.integer("seq")?);
        if let Ok(card) = CardId::parse(said) {
            return Ok(Self::Card(card));
        }
        let read = ThreadRef::parse(said).ok().zip(u64::try_from(seq).ok());
        let (thread, seq) = read.ok_or(corrupt("emissary_bridge_owed"))?;
        Ok(Self::Item(Told {
            thread,
            seq: Seq(seq),
        }))
    }
}

/// What a chat is still to be told of something.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Owed {
    /// All of it: none of it reached anyone.
    Whole,
    /// What comes after the parts its platform took of the message whose
    /// digest this is.
    Rest { taken: usize, text: Digest },
    /// That it is there to be read in CYFR, and no more.
    Notice,
}

impl Owed {
    const fn word(owed: Option<Self>) -> &'static str {
        match owed {
            None => "nothing",
            Some(Self::Whole) => "whole",
            Some(Self::Rest { .. }) => "rest",
            Some(Self::Notice) => "notice",
        }
    }
}

struct Owes(What, Option<Owed>);

impl Record for Owes {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        const CORRUPT: StoreError = corrupt("emissary_bridge_owed");
        let owed = match row.text("owed")? {
            "nothing" => None,
            "whole" => Some(Owed::Whole),
            "notice" => Some(Owed::Notice),
            "rest" => Some(Owed::Rest {
                taken: usize::try_from(row.integer("taken")?).map_err(|_| CORRUPT)?,
                text: Digest::parse(row.text("text")?).map_err(|_| CORRUPT)?,
            }),
            _ => return Err(CORRUPT),
        };
        Ok(Self(What::read(row)?, owed))
    }
}

/// The messages that something went out in.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Sent {
    /// The platform's own ids of them.
    pub(crate) messages: Vec<String>,
    /// Whether nothing of it reached anyone if none of all its messages did,
    /// and it can be said again.
    pub(crate) is_whole: bool,
    /// Whether it was the notice in its place.
    pub(crate) is_notice: bool,
    /// Whether they come after others of the same message.
    pub(crate) goes_on: bool,
    /// When the chat's person had written last by then, as it is counted.
    pub(crate) wrote: u64,
    /// Until when the platform may say that it did not deliver them. None for
    /// one that never does.
    pub(crate) until: Option<u64>,
}

/// One message, as its row has it.
struct Message {
    said: What,
    is_whole: bool,
    is_notice: bool,
    wrote: u64,
}

impl Record for Message {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let wrote = u64::try_from(row.integer("wrote")?);
        Ok(Self {
            said: What::read(row)?,
            is_whole: row.integer("is_whole")? == 1,
            is_notice: row.integer("is_notice")? == 1,
            wrote: wrote.map_err(|_| corrupt("emissary_bridge_sent"))?,
        })
    }
}

/// A message that did not arrive after all.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Loss {
    pub(crate) is_notice: bool,
    pub(crate) wrote: u64,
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

type Rows<'t, 'x> = arca::HomeTx<'t, 'x, EmissaryTables>;

/// What names the rows of one thing that `channel` was told of.
const fn place<'a>(channel: &'a str, said: &'a str, seq: i64) -> [(&'static str, Value<'a>); 3] {
    [
        ("channel", Value::Text(channel)),
        ("said", Value::Text(said)),
        ("seq", Value::Integer(seq)),
    ]
}

/// Has `said` be owed to the chat of `channel` as far as `owed` says. An item
/// that is owed nothing has no row, and nor has a card it was never told of,
/// which is one that all of is owed.
fn owes(
    rows: &Rows<'_, '_>,
    channel: &str,
    said: What,
    owed: Option<Owed>,
) -> Result<(), StoreError> {
    let (name, seq) = said.named()?;
    let of = place(channel, &name, seq);
    rows.run(OWES_NO_MORE, of)?;
    let has_none = match said {
        What::Item(_) => owed.is_none(),
        What::Card(_) => owed == Some(Owed::Whole),
    };
    if has_none {
        return Ok(());
    }
    let (taken, text) = match owed {
        Some(Owed::Rest { taken, text }) => (taken, text.to_string()),
        _ => (0, String::new()),
    };
    let taken = i64::try_from(taken).map_err(|_| corrupt("emissary_bridge_owed"))?;
    let [channel, said, seq] = of;
    let row = [
        channel,
        said,
        seq,
        ("owed", Value::Text(Owed::word(owed))),
        ("taken", Value::Integer(taken)),
        ("text", Value::Text(&text)),
    ];
    rows.run(OWES_FIRST, row).map(drop)
}

/// Keeps that the chat of `channel` was told of `said`, but for what it is
/// still `owed` of it, and what it was `sent`. How far it was told of a thread
/// only ever goes on, and only in the one it goes on in. A part that went out
/// before the rest may be known by then to have arrived, or to be lost: what
/// is owed of that is not taken back by the rest of it.
pub(crate) async fn tells(
    store: &Store,
    channel: StandingId,
    said: What,
    mut owed: Option<Owed>,
    mut sent: Option<Sent>,
) -> Result<(), StoreError> {
    let tells = store.write(Lane::Normal, move |tx| {
        let (rows, channel) = (tx.home::<EmissaryTables>(), channel.to_string());
        let (name, seq) = said.named()?;
        if let What::Item(_) = said {
            let item = [
                ("channel", Value::Text(&channel)),
                ("thread", Value::Text(&name)),
                ("seq", Value::Integer(seq)),
            ];
            rows.run(TELLS, item)?;
        }
        let of = place(&channel, &name, seq);
        if let Some(sent) = sent.as_mut().filter(|sent| sent.goes_on) {
            let known: Vec<Message> = rows.many(SENT_OF, of)?;
            match rows.one(OWED_OF, of)? {
                // One that arrived has no row any more.
                Some(Owes(_, Some(Owed::Rest { taken, .. }))) => {
                    sent.is_whole &= known.len() == taken;
                }
                _ => (owed, sent.is_whole) = (Some(Owed::Notice), false),
            }
        }
        owes(&rows, &channel, said, owed)?;

        // Whatever becomes of what went out of it before, there is no more to
        // do about that, unless this is the rest of it.
        if !sent.as_ref().is_some_and(|sent| sent.goes_on) {
            rows.run(ENDS_OF, of)?;
        }
        let Some(sent) = sent else { return Ok(()) };
        if !sent.is_whole {
            rows.run(IS_NOT_WHOLE, of)?;
        }
        let Some(until) = sent.until else {
            return Ok(());
        };
        let now = i64::try_from(tx.now().0).map_err(|_| StoreError::Internal)?;
        let until = i64::try_from(until).map_err(|_| StoreError::Internal)?;
        let wrote = i64::try_from(sent.wrote).map_err(|_| StoreError::Internal)?;
        let past = [
            ("channel", Value::Text(&channel)),
            ("now", Value::Integer(now)),
        ];
        rows.run(ENDS_PAST, past)?;
        let [channel, said, seq] = of;
        for message in &sent.messages {
            let message = ("message", Value::Text(message));
            rows.run(ENDS, [channel, message])?;
            let row = [
                channel,
                message,
                said,
                seq,
                ("is_whole", Value::Integer(sent.is_whole.into())),
                ("is_notice", Value::Integer(sent.is_notice.into())),
                ("wrote", Value::Integer(wrote)),
                ("until", Value::Integer(until)),
            ];
            rows.run(SENDS, row)?;
        }
        Ok(())
    });
    tells.await
}

/// Keeps that `message` did not arrive in the chat of `channel` after all:
/// `for_now`, as long as its person does not write, or for good. All of what
/// it was of is owed where nothing of that arrived and it can be said again,
/// and else the notice. None where the chat was sent no such message, or that
/// is known already: a platform may say so twice, and late.
pub(crate) async fn loses(
    store: &Store,
    channel: StandingId,
    message: String,
    for_now: bool,
) -> Result<Option<Loss>, StoreError> {
    let loses = store.write(Lane::Normal, move |tx| {
        let (rows, channel) = (tx.home::<EmissaryTables>(), channel.to_string());
        let this = [
            ("channel", Value::Text(&channel)),
            ("message", Value::Text(&message)),
        ];
        let Some(lost) = rows.one::<Message>(SENT, this)? else {
            return Ok(None);
        };
        rows.run(ENDS, this)?;
        let (name, seq) = lost.said.named()?;
        let of = place(&channel, &name, seq);
        let is_whole = lost.is_whole && for_now;
        if !is_whole {
            rows.run(IS_NOT_WHOLE, of)?;
        }
        let others: Vec<Message> = rows.many(SENT_OF, of)?;
        let owed = if is_whole && others.is_empty() {
            Owed::Whole
        } else {
            Owed::Notice
        };
        owes(&rows, &channel, lost.said, Some(owed))?;
        Ok(Some(Loss {
            is_notice: lost.is_notice,
            wrote: lost.wrote,
        }))
    });
    loses.await
}

/// Keeps that `message` arrived in the chat of `channel`: it is not lost any
/// more, and what it was a part of is not said again as a whole. False where
/// the chat was sent no such message.
pub(crate) async fn arrives(
    store: &Store,
    channel: StandingId,
    message: String,
) -> Result<bool, StoreError> {
    let arrives = store.write(Lane::Normal, move |tx| {
        let (rows, channel) = (tx.home::<EmissaryTables>(), channel.to_string());
        let this = [
            ("channel", Value::Text(&channel)),
            ("message", Value::Text(&message)),
        ];
        let Some(arrived) = rows.one::<Message>(SENT, this)? else {
            return Ok(false);
        };
        rows.run(ENDS, this)?;
        let (name, seq) = arrived.said.named()?;
        let of = place(&channel, &name, seq);
        rows.run(IS_NOT_WHOLE, of)?;
        Ok(true)
    });
    arrives.await
}

/// What the chat of `channel` is still owed of what it was told of, the items
/// of each thread in their order. Of a card it may be nothing.
pub(crate) async fn owed(
    store: &Store,
    channel: StandingId,
) -> Result<Vec<(What, Option<Owed>)>, StoreError> {
    let owed = store.read(move |tx| {
        let rows = tx.home::<EmissaryTables>();
        let owed: Vec<Owes> = rows.many(OWED, [("channel", Value::Text(&channel.to_string()))])?;
        Ok(owed
            .into_iter()
            .map(|Owes(said, owed)| (said, owed))
            .collect())
    });
    owed.await
}

/// Drops all that is kept of `cards`, which wait no more, for the chat of
/// `channel`.
pub(crate) async fn forget_cards(
    store: &Store,
    channel: StandingId,
    cards: Vec<CardId>,
) -> Result<(), StoreError> {
    let forgotten = store.write(Lane::Normal, move |tx| {
        let (rows, channel) = (tx.home::<EmissaryTables>(), channel.to_string());
        for card in cards {
            let (name, seq) = What::Card(card).named()?;
            let of = place(&channel, &name, seq);
            rows.run(OWES_NO_MORE, of)?;
            rows.run(ENDS_OF, of)?;
        }
        Ok(())
    });
    forgotten.await
}

/// The channels of whose chats it is kept what they are owed, or were sent.
pub(crate) async fn owing(store: &Store) -> Result<Vec<StandingId>, StoreError> {
    let owing = store.read(|tx| {
        let rows = tx.home::<EmissaryTables>();
        let owing: Vec<Channel> = rows.many(TOLD_CHANNELS, [])?;
        Ok(owing.into_iter().map(|Channel(channel)| channel).collect())
    });
    owing.await
}

/// Drops how far every bot but `bots` was taken and every chat but `channels`
/// was told, and what is owed to those that `ended`. One that is paused may be
/// given back, and is told then what became of what it was sent.
pub(crate) async fn forget_all_but(
    store: &Store,
    bots: Vec<EntryId>,
    channels: Vec<StandingId>,
    ended: Vec<StandingId>,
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
        for gone in ended {
            let gone = gone.to_string();
            rows.run(FORGET_OWED, [("channel", Value::Text(&gone))])?;
            rows.run(FORGET_SENT, [("channel", Value::Text(&gone))])?;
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
        tells(&store, one, What::Item(at("8798", 9)), None, None)
            .await
            .unwrap();
        // Neither what was told before, nor what is written there again,
        // takes it back.
        tells(&store, one, What::Item(at("8798", 7)), None, None)
            .await
            .unwrap();
        follows(&store, one, at("8798", 5)).await.unwrap();
        assert!(!rose());
        assert_eq!(told(&store, one).await, Ok(Some(at("8798", 9))));

        // Another thread counts anew, and the last one is told of no more.
        follows(&store, one, at("8799", 1)).await.unwrap();
        assert!(rose());
        tells(&store, one, What::Item(at("8798", 12)), None, None)
            .await
            .unwrap();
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
        let tells = async |seq, owed| {
            let said = What::Item(at(seq));
            tells(&store, one, said, owed, None).await.unwrap();
        };
        let owed = async |of| owed(&store, of).await.unwrap();
        follows(&store, one, at(1)).await.unwrap();
        // It is told on past what it is owed.
        tells(5, Some(Owed::Notice)).await;
        tells(6, None).await;
        tells(3, Some(Owed::Whole)).await;
        assert_eq!(told(&store, one).await, Ok(Some(at(6))));
        let (third, fifth) = (What::Item(at(3)), What::Item(at(5)));
        let all = [(third, Some(Owed::Whole)), (fifth, Some(Owed::Notice))];
        assert_eq!(owed(one).await, all);
        assert_eq!(owed(other).await, []);

        tells(5, Some(Owed::Whole)).await;
        tells(3, None).await;
        assert_eq!(owed(one).await, [(fifth, Some(Owed::Whole))]);
        assert_eq!(told(&store, one).await, Ok(Some(at(6))));
    }

    fn sent(messages: &[&str], goes_on: bool, until: Option<u64>) -> Option<Sent> {
        Some(Sent {
            messages: messages.iter().map(|it| (*it).to_owned()).collect(),
            is_whole: true,
            is_notice: false,
            goes_on,
            wrote: 7,
            until,
        })
    }

    /// A card is kept for as long as it waits, with nothing owed of it too,
    /// and as long as nothing of it is there it is none it was told of.
    #[tokio::test]
    async fn a_card_is_owed_by_its_parts() {
        let (store, channel) = (store(), StandingId::mint(1, [1; 10]));
        let [one, other] = [1, 2].map(|n| CardId::mint(1, [n; 10]));
        let rest = Owed::Rest {
            taken: 1,
            text: Digest::of(b"a card"),
        };
        let said = What::Card(one);
        let owed = async || owed(&store, channel).await.unwrap();
        let first = sent(&["a"], false, Some(u64::MAX >> 1));
        let tells = async |owed, sent| tells(&store, channel, said, owed, sent).await.unwrap();
        tells(Some(rest), first.clone()).await;
        assert_eq!(owed().await, [(said, Some(rest))]);
        tells(None, sent(&["b"], true, Some(u64::MAX >> 1))).await;
        assert_eq!(owed().await, [(said, None)]);
        // Both of its parts are known, and it is whole again once neither
        // is there.
        let loses = async |message: &str| {
            let lost = loses(&store, channel, message.to_owned(), true).await;
            lost.unwrap().map(|loss| loss.wrote)
        };
        assert_eq!(loses("b").await, Some(7));
        assert_eq!(owed().await, [(said, Some(Owed::Notice))]);
        assert_eq!(loses("a").await, Some(7));
        assert_eq!(owed().await, []);
        assert_eq!(loses("a").await, None);

        // One that was answered is owed nothing, whatever is said of it.
        tells(None, first).await;
        forget_cards(&store, channel, vec![other]).await.unwrap();
        assert_eq!(owed().await, [(said, None)]);
        forget_cards(&store, channel, vec![one]).await.unwrap();
        assert_eq!(owed().await, []);
        assert_eq!(loses("a").await, None);
    }

    /// A message is known until its platform says that it arrived, or can say
    /// nothing of it any more, and by the chat it went to alone.
    #[tokio::test]
    async fn a_message_is_known_for_as_long_as_it_may_be_lost() {
        let store = store();
        let [one, other] = [1, 2].map(|n| StandingId::mint(1, [n; 10]));
        let now = store.now().0;
        let at = |seq| {
            What::Item(Told {
                thread: ThreadRef::parse("thr_01a09fee-045b-770b-b745-a62792bb8798").unwrap(),
                seq: Seq(seq),
            })
        };
        for (seq, messages, until) in [
            (1, &["past"][..], Some(now - 1)),
            (2, &["never"], None),
            (3, &["a", "b"], Some(now + 1)),
            (4, &["c"], Some(now + 1)),
        ] {
            let sent = sent(messages, false, until);
            tells(&store, one, at(seq), None, sent).await.unwrap();
        }
        for message in ["past", "never", "d"] {
            let lost = loses(&store, one, message.to_owned(), false).await;
            assert_eq!(lost, Ok(None), "{message}");
            assert_eq!(arrives(&store, one, message.to_owned()).await, Ok(false));
        }
        assert_eq!(loses(&store, other, "c".to_owned(), true).await, Ok(None));

        // A part that arrived is not said again with the other.
        assert_eq!(arrives(&store, one, "a".to_owned()).await, Ok(true));
        assert_eq!(arrives(&store, one, "a".to_owned()).await, Ok(false));
        for message in ["b", "c"] {
            let lost = loses(&store, one, message.to_owned(), true).await;
            assert!(lost.unwrap().is_some());
        }
        let is_owed = [(at(3), Some(Owed::Notice)), (at(4), Some(Owed::Whole))];
        assert_eq!(owed(&store, one).await.unwrap(), is_owed);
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
        // One is told of a card before anything is written there.
        let [card, unwritten] = [CardId::mint(1, [1; 10]), CardId::mint(1, [2; 10])];
        let new = StandingId::mint(1, [2; 10]);
        for (channel, card) in [(channel, card), (new, unwritten)] {
            let sent = sent(&["a"], false, Some(u64::MAX >> 1));
            let said = What::Card(card);
            tells(&store, channel, said, None, sent).await.unwrap();
        }
        let is_owed = vec![(What::Card(card), None)];

        assert_eq!(owing(&store).await, Ok(vec![channel, new]));
        forget_all_but(&store, vec![bot], vec![channel], vec![new])
            .await
            .unwrap();
        assert_eq!(taken(&store, bot).await, Ok(Some("8".to_owned())));
        assert_eq!(taken(&store, gone).await, Ok(None));
        assert_eq!(told(&store, channel).await, Ok(Some(on)));
        assert_eq!(owed(&store, channel).await, Ok(is_owed));
        assert_eq!(owed(&store, new).await, Ok(vec![]));
        assert_eq!(loses(&store, new, "a".to_owned(), true).await, Ok(None));
        // One that is paused keeps what it is owed.
        forget_all_but(&store, vec![bot], vec![], vec![])
            .await
            .unwrap();
        assert_eq!(told(&store, channel).await, Ok(None));
        assert_eq!(owing(&store).await, Ok(vec![channel]));
        forget_all_but(&store, vec![], vec![], vec![channel])
            .await
            .unwrap();
        assert_eq!(taken(&store, bot).await, Ok(None));
        assert_eq!(told(&store, channel).await, Ok(None));
        assert_eq!(owed(&store, channel).await, Ok(vec![]));
        assert_eq!(loses(&store, channel, "a".to_owned(), true).await, Ok(None));
    }
}
