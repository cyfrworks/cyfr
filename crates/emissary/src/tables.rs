// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Emissary's tables, of the home's own rows: how far each bot's queue was
//! taken, how far each chat was told, what it is still owed of that, which
//! messages of it may not have arrived, and which stops met no turn. No other
//! domain reads them.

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
        emissary_idle_stops: Home,
    }
}

arca::statements! { EmissaryTables;
    TAKEN = query "SELECT b.\"offset\" FROM emissary_bot_cursors b WHERE b.bot = :bot";
    BOTS = query "SELECT b.bot FROM emissary_bot_cursors b ORDER BY b.bot";
    TAKES_FIRST = insert emissary_bot_cursors (bot, offset);
    TAKES = update emissary_bot_cursors set "\"offset\" = :offset" where "bot = :bot";
    FORGET_BOT = delete emissary_bot_cursors where "bot = :bot";

    TOLD = query "SELECT c.thread, c.seq FROM emissary_bridge_cursors c WHERE c.channel = :channel";
    CHANNELS = query "SELECT c.channel FROM emissary_bridge_cursors c
        UNION SELECT o.channel FROM emissary_bridge_owed o
        UNION SELECT s.channel FROM emissary_bridge_sent s ORDER BY channel";
    SAID = query "SELECT c.said FROM emissary_bridge_cursors c WHERE c.channel = :channel";
    FOLLOWS_FIRST = insert emissary_bridge_cursors (channel, thread, seq, said);
    FOLLOWS = update emissary_bridge_cursors
        set "thread = :thread, seq = :seq, said = :said" where "channel = :channel";
    SAYS = update emissary_bridge_cursors set "said = :said" where "channel = :channel";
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

    SENT = query "SELECT s.said, s.seq, s.part, s.word, s.is_notice, s.wrote
        FROM emissary_bridge_sent s
        WHERE s.channel = :channel AND s.message = :message AND s.word = 'sent'";
    SENT_BEFORE = query "SELECT s.said, s.seq, s.part, s.word, s.is_notice, s.wrote
        FROM emissary_bridge_sent s
        WHERE s.channel = :channel AND s.message = :message AND s.word != 'sent'";
    SENT_OF = query "SELECT s.said, s.seq, s.part, s.word, s.is_notice, s.wrote
        FROM emissary_bridge_sent s
        WHERE s.channel = :channel AND s.said = :said AND s.seq = :seq ORDER BY s.part";
    SENDS = insert emissary_bridge_sent
        (channel, said, seq, part, message, word, is_notice, wrote, until);
    BECOMES = update emissary_bridge_sent set "word = :word"
        where "channel = :channel AND said = :said AND seq = :seq AND part = :part";
    ENDS_OF = delete emissary_bridge_sent
        where "channel = :channel AND said = :said AND seq = :seq";
    ENDS_PAST = delete emissary_bridge_sent where "channel = :channel AND until < :now";
    FORGET_SENT = delete emissary_bridge_sent where "channel = :channel";

    IDLE_STOP = query "SELECT i.until FROM emissary_idle_stops i
        WHERE i.message = :message AND i.until >= :now";
    STOPS_NOTHING = insert emissary_idle_stops (message, until);
    PAST_IDLE_STOPS = delete emissary_idle_stops where "until < :now";
}

/// Rises when a chat goes on in another thread (`follows`).
pub(crate) const FOLLOWED: Head = Head::new("emissary.chat.followed");

const fn corrupt(statement: &'static str) -> StoreError {
    StoreError::Corrupt { statement }
}

fn number(seq: Seq) -> Result<i64, StoreError> {
    i64::try_from(seq.0).map_err(|_| corrupt("emissary_bridge_cursors"))
}

/// Until when a stop that the home has no decision of is known.
struct Until;

impl Record for Until {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        row.integer("until").map(|_| Self)
    }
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

/// What of something went out, in one try.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Sent {
    /// How many parts of it had gone before.
    pub(crate) taken: usize,
    /// The platform's own ids of the parts after those.
    pub(crate) messages: Vec<String>,
    /// Whether it may have taken one more.
    pub(crate) is_unsure: bool,
    /// Whether it was the notice in its place.
    pub(crate) is_notice: bool,
    /// When the chat's person had written last by then, as it is counted.
    pub(crate) wrote: u64,
    /// Until when the platform may say what became of them. None for one that
    /// never does.
    pub(crate) until: Option<u64>,
}

/// What a platform says of one part.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Word {
    /// It took it, and has said no more yet.
    Sent,
    Arrived,
    /// It did not deliver it, and takes it once the chat's person writes.
    Failed,
    /// It did not deliver it, and never will.
    Refused,
    /// It may have taken it.
    Unknown,
}

impl Word {
    const ALL: [(Self, &'static str); 5] = [
        (Self::Sent, "sent"),
        (Self::Arrived, "arrived"),
        (Self::Failed, "failed"),
        (Self::Refused, "refused"),
        (Self::Unknown, "unknown"),
    ];

    const fn is_lost(self) -> bool {
        matches!(self, Self::Failed | Self::Refused)
    }

    fn written(self) -> &'static str {
        let word = Self::ALL.into_iter().find(|(word, _)| *word == self);
        word.map_or("unknown", |(_, written)| written)
    }
}

/// One part, as its row has it.
struct Part {
    of: What,
    part: i64,
    word: Word,
    is_notice: bool,
    wrote: u64,
}

impl Record for Part {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        const CORRUPT: StoreError = corrupt("emissary_bridge_sent");
        let written = row.text("word")?;
        let word = Word::ALL.into_iter().find(|(_, word)| *word == written);
        Ok(Self {
            of: What::read(row)?,
            part: row.integer("part")?,
            word: word.map(|(word, _)| word).ok_or(CORRUPT)?,
            is_notice: row.integer("is_notice")? == 1,
            wrote: u64::try_from(row.integer("wrote")?).map_err(|_| CORRUPT)?,
        })
    }
}

/// What is owed of something for the word of each of its `parts`, which are in
/// their order, and for nothing else: all of it where none is anywhere and it
/// is taken once the chat's person writes, the notice where any was lost, and
/// nothing for these where none was. One that has no row any more may be there.
fn owed_for(parts: &[Part]) -> Option<Owed> {
    if !parts.iter().any(|it| it.word.is_lost()) {
        return None;
    }
    let is_nowhere =
        |(nth, it): (i64, &Part)| nth == it.part && it.word == Word::Failed && !it.is_notice;
    Some(if (0..).zip(parts).all(is_nowhere) {
        Owed::Whole
    } else {
        Owed::Notice
    })
}

/// What is new of a chat by a word its platform said.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Heard {
    /// It was sent no such message.
    NotIts,
    /// Nothing: it arrived, or that was known.
    Nothing,
    /// A part of what it was told was lost, or of the notice in its place,
    /// which was sent when its person had written last at `wrote`.
    Lost { is_notice: bool, wrote: u64 },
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

/// Keeps that the queue of `bot` was taken up to `offset`. It is written as a no to
/// a card is, however full the disk: that no would come again and again otherwise,
/// and whatever is pressed after it would wait behind it. It is a few bytes in the
/// place of those before.
pub(crate) async fn takes(store: &Store, bot: EntryId, offset: String) -> Result<(), StoreError> {
    let takes = store.write(Lane::Control, move |tx| {
        let (rows, bot) = (tx.home::<EmissaryTables>(), bot.to_string());
        let params = [("bot", Value::Text(&bot)), ("offset", Value::Text(&offset))];
        if rows.run(TAKES, params)?.0 == 0 {
            rows.run(TAKES_FIRST, params)?;
        }
        Ok(())
    });
    takes.await
}

/// `at` as a row of these stops has it.
fn moment(at: u64) -> Result<Value<'static>, StoreError> {
    let at = i64::try_from(at).map_err(|_| corrupt("emissary_idle_stops"))?;
    Ok(Value::Integer(at))
}

/// Whether the stop that `message` is the key of came before, and was refused or
/// met no thread. It is known for as long as `stops_nothing` was told.
pub(crate) async fn stopped_nothing(store: &Store, message: String) -> Result<bool, StoreError> {
    let ended = store.read(move |tx| {
        let rows = tx.home::<EmissaryTables>();
        let of = [
            ("message", Value::Text(&message)),
            ("now", moment(tx.now().0)?),
        ];
        let known: Option<Until> = rows.one(IDLE_STOP, of)?;
        Ok(known.is_some())
    });
    ended.await
}

/// Keeps that it did, for `repeats` milliseconds, on a disk that is nearly full
/// too: once there is room again, it would end what began since.
pub(crate) async fn stops_nothing(
    store: &Store,
    message: String,
    repeats: u64,
) -> Result<(), StoreError> {
    let ends = store.write(Lane::Control, move |tx| {
        let (rows, now) = (tx.home::<EmissaryTables>(), tx.now().0);
        let at = ("now", moment(now)?);
        rows.run(PAST_IDLE_STOPS, [at])?;
        let of = ("message", Value::Text(&message));
        let known: Option<Until> = rows.one(IDLE_STOP, [of, at])?;
        if known.is_none() {
            let until = ("until", moment(now.saturating_add(repeats))?);
            rows.run(STOPS_NOTHING, [of, until])?;
        }
        Ok(())
    });
    ends.await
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
/// only ever goes on, and only in the one it goes on in. What was said by then
/// of the parts before the rest stands, and what is owed for that with it. It is
/// kept however full the disk: nothing else is said there before it is, and a card
/// that waits behind it could not be said no to.
pub(crate) async fn tells(
    store: &Store,
    channel: StandingId,
    said: What,
    owed: Option<Owed>,
    sent: Option<Sent>,
) -> Result<(), StoreError> {
    let tells = store.write(Lane::Control, move |tx| {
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
        // Whatever becomes of what went out of it before, there is no more to
        // do about that, unless this is the rest of it.
        let goes_on = sent.as_ref().is_some_and(|sent| sent.taken > 0);
        if !goes_on {
            rows.run(ENDS_OF, of)?;
        }
        if let Some(sent) = &sent {
            sends(&rows, of, sent, tx.now().0)?;
        }
        let parts: Vec<Part> = if goes_on {
            rows.many(SENT_OF, of)?
        } else {
            Vec::new()
        };
        owes(&rows, &channel, said, owed_for(&parts).or(owed))
    });
    tells.await
}

/// Writes down each part of `sent`, if its platform says what becomes of them.
fn sends(
    rows: &Rows<'_, '_>,
    [channel, said, seq]: [(&'static str, Value<'_>); 3],
    sent: &Sent,
    now: u64,
) -> Result<(), StoreError> {
    let number = |it: u64| i64::try_from(it).map(Value::Integer);
    let internal = |_| StoreError::Internal;
    let Some(until) = sent.until else {
        return Ok(());
    };
    let (now, until) = (
        number(now).map_err(internal)?,
        number(until).map_err(internal)?,
    );
    let wrote = number(sent.wrote).map_err(internal)?;
    rows.run(ENDS_PAST, [channel, ("now", now)])?;
    let known = sent.messages.iter().map(|id| (id.as_str(), Word::Sent));
    let unsure = sent.is_unsure.then_some(("", Word::Unknown));
    for (nth, (message, word)) in known.chain(unsure).enumerate() {
        let part = number((sent.taken + nth) as u64).map_err(internal)?;
        let row = [
            channel,
            said,
            seq,
            ("part", part),
            ("message", Value::Text(message)),
            ("word", Value::Text(word.written())),
            ("is_notice", Value::Integer(sent.is_notice.into())),
            ("wrote", wrote),
            ("until", until),
        ];
        rows.run(SENDS, row)?;
    }
    Ok(())
}

/// Keeps the `word` that the platform says of `message`, which was sent to the
/// chat of `channel`, and what is owed of what it is a part of from there on.
/// The first word said of a part stands: a platform may say one twice, and
/// late. Once its platform can say nothing of it any more it is nobody's,
/// whether or not anything was sent there since.
pub(crate) async fn hears(
    store: &Store,
    channel: StandingId,
    message: String,
    word: Word,
) -> Result<Heard, StoreError> {
    let hears = store.write(Lane::Normal, move |tx| {
        let (rows, channel) = (tx.home::<EmissaryTables>(), channel.to_string());
        let of_channel = ("channel", Value::Text(&channel));
        let now = i64::try_from(tx.now().0).map_err(|_| StoreError::Internal)?;
        rows.run(ENDS_PAST, [of_channel, ("now", Value::Integer(now))])?;
        let this = [of_channel, ("message", Value::Text(&message))];
        let Some(part) = rows.one::<Part>(SENT, this)? else {
            let before: Vec<Part> = rows.many(SENT_BEFORE, this)?;
            let is_its = !before.is_empty();
            return Ok(if is_its {
                Heard::Nothing
            } else {
                Heard::NotIts
            });
        };
        let (name, seq) = part.of.named()?;
        let of = place(&channel, &name, seq);
        let [of_channel, of_said, of_seq] = of;
        let becomes = [
            of_channel,
            of_said,
            of_seq,
            ("part", Value::Integer(part.part)),
            ("word", Value::Text(word.written())),
        ];
        rows.run(BECOMES, becomes)?;
        let parts: Vec<Part> = rows.many(SENT_OF, of)?;
        if word.is_lost() {
            owes(&rows, &channel, part.of, owed_for(&parts))?;
            return Ok(Heard::Lost {
                is_notice: part.is_notice,
                wrote: part.wrote,
            });
        }
        // There is no more to be said of what arrived whole.
        let owed: Option<Owes> = rows.one(OWED_OF, of)?;
        let goes_on = matches!(owed, Some(Owes(_, Some(Owed::Rest { .. }))));
        if !goes_on && parts.iter().all(|it| it.word == Word::Arrived) {
            rows.run(ENDS_OF, of)?;
        }
        Ok(Heard::Nothing)
    });
    hears.await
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
/// `channel`. It goes with the no to them, however full the disk: a chat is shown no
/// card before those that are over are forgotten.
pub(crate) async fn forget_cards(
    store: &Store,
    channel: StandingId,
    cards: Vec<CardId>,
) -> Result<(), StoreError> {
    let forgotten = store.write(Lane::Control, move |tx| {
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

/// The channels of whose chats anything is kept: where one goes on, what it is
/// owed, or what it was sent.
pub(crate) async fn chats(store: &Store) -> Result<Vec<StandingId>, StoreError> {
    let chats = store.read(|tx| {
        let rows = tx.home::<EmissaryTables>();
        let chats: Vec<Channel> = rows.many(CHANNELS, [])?;
        Ok(chats.into_iter().map(|Channel(channel)| channel).collect())
    });
    chats.await
}

/// Drops how far every bot but `bots` was taken, and all that is kept of the
/// chats that `ended`. One that is paused may be given back: it goes on where
/// it was, and is told then what became of what it was sent.
pub(crate) async fn forget_all_but(
    store: &Store,
    bots: Vec<EntryId>,
    ended: Vec<StandingId>,
) -> Result<(), StoreError> {
    let forgotten = store.write(Lane::Normal, move |tx| {
        let rows = tx.home::<EmissaryTables>();
        let kept: Vec<Bot> = rows.many(BOTS, [])?;
        for Bot(gone) in kept.iter().filter(|it| !bots.contains(&it.0)) {
            rows.run(FORGET_BOT, [("bot", Value::Text(&gone.to_string()))])?;
        }
        for gone in ended {
            let gone = gone.to_string();
            for of_it in [FORGET_CHANNEL, FORGET_OWED, FORGET_SENT] {
                rows.run(of_it, [("channel", Value::Text(&gone))])?;
            }
        }
        Ok(())
    });
    forgotten.await
}

#[cfg(test)]
mod tests {
    use super::*;

    fn store() -> Store {
        store_by(&arca::testkit::clock())
    }

    fn store_by(clock: &arca::testkit::Clock) -> Store {
        arca::testkit::opening_with_domains(clock, &[sanctum::DOMAIN, crate::DOMAIN]).store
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
        tells(&store, one, What::Item(at("8798", 9)), None, None)
            .await
            .unwrap();
        // Neither what was told before, nor what is written there again,
        // takes it back.
        tells(&store, one, What::Item(at("8798", 7)), None, None)
            .await
            .unwrap();
        follows(&store, one, at("8798", 5), (Seq(2), false))
            .await
            .unwrap();
        assert!(!rose());
        assert_eq!(told(&store, one).await, Ok(Some(at("8798", 9))));

        // Another thread counts anew, and the last one is told of no more.
        follows(&store, one, at("8799", 1), (Seq(4), false))
            .await
            .unwrap();
        assert!(rose());
        tells(&store, one, What::Item(at("8798", 12)), None, None)
            .await
            .unwrap();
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
        const OLDER: &str = "DROP TABLE emissary_idle_stops;
            ALTER TABLE emissary_bridge_cursors DROP COLUMN said;
            DELETE FROM migrations WHERE domain = 'emissary_' AND number >= 3;";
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
        follows(&store, one, at(1), (Seq(1), false)).await.unwrap();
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

    fn sent(taken: usize, messages: &[&str], until: Option<u64>) -> Option<Sent> {
        Some(Sent {
            taken,
            messages: messages.iter().map(|it| (*it).to_owned()).collect(),
            is_unsure: false,
            is_notice: false,
            wrote: 7,
            until,
        })
    }

    const LATE: Option<u64> = Some(u64::MAX >> 1);
    const LOST: Heard = Heard::Lost {
        is_notice: false,
        wrote: 7,
    };

    /// What is owed goes by the word of each part, and by the first that is
    /// said of it.
    #[tokio::test]
    async fn what_is_owed_goes_by_the_word_of_each_part() {
        use Word::{Arrived, Failed, Refused};
        let (store, channel) = (store(), StandingId::mint(1, [1; 10]));
        let said = What::Card(CardId::mint(1, [1; 10]));
        for (words, wanted) in [
            (&[("a", Failed)][..], Some(Owed::Notice)),
            (&[("a", Failed), ("b", Failed)], Some(Owed::Whole)),
            (&[("a", Failed), ("b", Refused)], Some(Owed::Notice)),
            (&[("a", Refused), ("b", Failed)], Some(Owed::Notice)),
            (&[("a", Arrived), ("b", Failed)], Some(Owed::Notice)),
            (&[("b", Failed), ("a", Arrived)], Some(Owed::Notice)),
            (&[("a", Arrived)], None),
            (&[("a", Arrived), ("a", Failed)], None),
            (
                &[("a", Failed), ("a", Arrived), ("b", Failed)],
                Some(Owed::Whole),
            ),
        ] {
            let both = sent(0, &["a", "b"], LATE);
            tells(&store, channel, said, None, both).await.unwrap();
            let mut before = Vec::new();
            for (message, word) in words {
                let heard = hears(&store, channel, (*message).to_owned(), *word).await;
                let is_new = !before.contains(message) && *word != Arrived;
                let wanted = if is_new { LOST } else { Heard::Nothing };
                assert_eq!(heard, Ok(wanted), "{words:?}");
                before.push(*message);
            }
            let all = match wanted {
                Some(Owed::Whole) => Vec::new(),
                wanted => vec![(said, wanted)],
            };
            assert_eq!(owed(&store, channel).await, Ok(all), "{words:?}");
        }
    }

    /// The rest of a card finds what was said of the first part by then, and
    /// takes none of it back.
    #[tokio::test]
    async fn the_rest_of_a_card_takes_back_nothing_of_its_first_part() {
        use Word::{Arrived, Failed, Refused};
        let rest = Owed::Rest {
            taken: 1,
            text: Digest::of(b"a card"),
        };
        for (first, then, last) in [
            // What was said of the first, what is owed as the rest goes, and
            // once that is lost as well.
            (None, None, None),
            (Some(Arrived), None, Some(Owed::Notice)),
            (Some(Failed), Some(Owed::Notice), None),
            (Some(Refused), Some(Owed::Notice), Some(Owed::Notice)),
        ] {
            let (store, channel) = (store(), StandingId::mint(1, [1; 10]));
            let said = What::Card(CardId::mint(1, [1; 10]));
            let one = sent(0, &["a"], LATE);
            tells(&store, channel, said, Some(rest), one).await.unwrap();
            if let Some(word) = first {
                hears(&store, channel, "a".to_owned(), word).await.unwrap();
            }
            let other = sent(1, &["b"], LATE);
            tells(&store, channel, said, None, other).await.unwrap();
            assert_eq!(owed(&store, channel).await, Ok(vec![(said, then)]));
            if let Some(last) = last {
                let heard = hears(&store, channel, "b".to_owned(), Failed).await;
                assert_eq!(heard, Ok(LOST));
                assert_eq!(owed(&store, channel).await, Ok(vec![(said, Some(last))]));
            }
        }
    }

    /// A part whose outcome is not known is never taken for one that is
    /// nowhere.
    #[tokio::test]
    async fn a_part_that_is_not_known_is_not_sent_again_with_another() {
        let (store, channel) = (store(), StandingId::mint(1, [1; 10]));
        let said = What::Card(CardId::mint(1, [1; 10]));
        let unsure = sent(0, &["a"], LATE).map(|sent| Sent {
            is_unsure: true,
            ..sent
        });
        tells(&store, channel, said, None, unsure).await.unwrap();
        let heard = hears(&store, channel, "a".to_owned(), Word::Failed).await;
        assert_eq!(heard, Ok(LOST));
        let is_owed = vec![(said, Some(Owed::Notice))];
        assert_eq!(owed(&store, channel).await, Ok(is_owed));
        // Nobody names it, and nor does an id of nothing.
        let nothing = hears(&store, channel, String::new(), Word::Failed).await;
        assert_eq!(nothing, Ok(Heard::Nothing));
    }

    /// A card that was answered is owed nothing, whatever is said of it.
    #[tokio::test]
    async fn a_card_that_was_answered_is_owed_nothing() {
        let (store, channel) = (store(), StandingId::mint(1, [1; 10]));
        let [one, other] = [1, 2].map(|n| CardId::mint(1, [n; 10]));
        let (said, a) = (What::Card(one), sent(0, &["a"], LATE));
        tells(&store, channel, said, None, a).await.unwrap();
        forget_cards(&store, channel, vec![other]).await.unwrap();
        assert_eq!(owed(&store, channel).await, Ok(vec![(said, None)]));
        forget_cards(&store, channel, vec![one]).await.unwrap();
        assert_eq!(owed(&store, channel).await, Ok(vec![]));
        let heard = hears(&store, channel, "a".to_owned(), Word::Failed).await;
        assert_eq!(heard, Ok(Heard::NotIts));
    }

    /// A message is known until all of what it is a part of arrived, or its
    /// platform can say nothing of it any more, and by the chat it went to
    /// alone.
    #[tokio::test]
    async fn a_message_is_known_for_as_long_as_it_may_be_lost() {
        let store = store();
        let [one, other] = [1, 2].map(|n| StandingId::mint(1, [n; 10]));
        let now = store.now().0;
        for (n, messages, until) in [
            (1, &["past"][..], Some(now - 1)),
            (2, &["never"], None),
            (3, &["a", "b"], Some(now + 1)),
        ] {
            let said = What::Card(CardId::mint(1, [n; 10]));
            let sent = sent(0, messages, until);
            tells(&store, one, said, None, sent).await.unwrap();
        }
        let hears = async |of, message: &str, word| {
            let heard = hears(&store, of, message.to_owned(), word).await;
            heard.unwrap()
        };
        for message in ["past", "never", "d"] {
            assert_eq!(hears(one, message, Word::Failed).await, Heard::NotIts);
        }
        assert_eq!(hears(other, "a", Word::Failed).await, Heard::NotIts);
        for message in ["a", "a", "b"] {
            assert_eq!(hears(one, message, Word::Arrived).await, Heard::Nothing);
        }
        assert_eq!(hears(one, "b", Word::Failed).await, Heard::NotIts);
    }

    /// Nor does it take another message to be sent there for that.
    #[tokio::test]
    async fn a_message_is_known_no_longer_than_that_in_a_chat_nothing_goes_to() {
        let clock = arca::testkit::clock();
        let domains = [sanctum::DOMAIN, crate::DOMAIN];
        let store = arca::testkit::opening_with_domains(&clock, &domains).store;
        let channel = StandingId::mint(1, [1; 10]);
        let until = store.now().0 + 10;
        for (n, message, until) in [(1, "a", until), (2, "b", until), (3, "c", until + 1)] {
            let said = What::Card(CardId::mint(1, [n; 10]));
            let sent = sent(0, &[message], Some(until));
            tells(&store, channel, said, None, sent).await.unwrap();
        }
        let hears = async |message: &str| {
            let heard = hears(&store, channel, message.to_owned(), Word::Failed).await;
            heard.unwrap()
        };
        clock.advance_ms(10);
        assert_eq!(hears("a").await, LOST);
        clock.advance_ms(1);
        assert_eq!(hears("b").await, Heard::NotIts);
        assert_eq!(hears("c").await, LOST);
    }

    /// It is known for as long as its platform may send it again, and no longer.
    #[tokio::test]
    async fn a_stop_that_met_nothing_is_known_until_it_comes_no_more() {
        let clock = arca::testkit::clock();
        let store = store_by(&clock);
        let known = async |message: &str| stopped_nothing(&store, message.to_owned()).await;
        for _ in 0..2 {
            stops_nothing(&store, "a".to_owned(), 10).await.unwrap();
        }
        assert_eq!((known("a").await, known("b").await), (Ok(true), Ok(false)));
        clock.advance_ms(10);
        assert_eq!(known("a").await, Ok(true));
        // No other stop has to come for that.
        clock.advance_ms(1);
        assert_eq!(known("a").await, Ok(false));
        stops_nothing(&store, "b".to_owned(), 10).await.unwrap();
        assert_eq!((known("a").await, known("b").await), (Ok(false), Ok(true)));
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
        // One is told of a card before anything is written there.
        let [card, unwritten] = [CardId::mint(1, [1; 10]), CardId::mint(1, [2; 10])];
        let new = StandingId::mint(1, [2; 10]);
        for (channel, card) in [(channel, card), (new, unwritten)] {
            let sent = sent(0, &["a"], LATE);
            let said = What::Card(card);
            tells(&store, channel, said, None, sent).await.unwrap();
        }
        let is_owed = vec![(What::Card(card), None)];

        assert_eq!(chats(&store).await, Ok(vec![channel, new]));
        forget_all_but(&store, vec![bot], vec![new]).await.unwrap();
        assert_eq!(taken(&store, bot).await, Ok(Some("8".to_owned())));
        assert_eq!(taken(&store, gone).await, Ok(None));
        assert_eq!(told(&store, channel).await, Ok(Some(on)));
        assert_eq!(owed(&store, channel).await, Ok(is_owed));
        assert_eq!(owed(&store, new).await, Ok(vec![]));
        let heard = hears(&store, new, "a".to_owned(), Word::Failed).await;
        assert_eq!(heard, Ok(Heard::NotIts));
        assert_eq!(chats(&store).await, Ok(vec![channel]));
        forget_all_but(&store, vec![], vec![channel]).await.unwrap();
        assert_eq!(taken(&store, bot).await, Ok(None));
        assert_eq!(told(&store, channel).await, Ok(None));
        assert_eq!(owed(&store, channel).await, Ok(vec![]));
        let heard = hears(&store, channel, "a".to_owned(), Word::Failed).await;
        assert_eq!(heard, Ok(Heard::NotIts));
    }
}
