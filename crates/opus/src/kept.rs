// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is kept of a tree of runs once its root has ended, for how long, and
//! how it goes: with nobody there, a piece at a time.
//!
//! The home's own list has every tree (`opus_trees`), and says when each is
//! looked at next. One that is over lets go of what it worked with, has what is
//! kept of it charged to its person, and waits
//! until nobody has its end to read any more, however long the home was off
//! meanwhile, and then a little longer for whoever comes for what they were
//! told of. It is kept from then on for its time, and where somebody has it
//! to read again by the end of that, it waits as before. Then nobody is told of it,
//! what was charged for it is given back, and it is deleted in pieces, each a
//! commit of its own: whatever ends one early, the next goes on from there.
//!
//! Where its person stores more than they may, the trees that ended first go
//! before their time is up, as many as bring them back under it, and before
//! anything else of theirs is looked at. They ended in the order their first
//! ends were written down in, whatever a clock said. What can go so takes no
//! room from their files (`yields_bytes`), and what it was charged for goes
//! once they need it. None goes that somebody read of late (`Lately`). A person
//! with no such limit is touched by none of it.
//!
//! What an athanor ran before the list was there is taken up in the same way.
//! Each person the home knows has their turn, a piece at a time: however much
//! one of them ran, what is another's is no later for it.
//!
//! Whoever does this has entered nobody's rows. It enters them as an execution
//! of their person's that is open in that very transaction and at no other
//! time (`holds`).

use std::collections::{BTreeSet, HashMap};
use std::sync::{Mutex, PoisonError};
use std::time::{Duration, Instant};

use arca::{
    AthanorRead, AthanorTx, Change, HomeRead, HomeTx, Lane, Record, Row, RowQuota, ScopedRead,
    ScopedTx, StorageAllowance, Store, StoreError, Tx, Value, WriteTx,
};
use prima::json;
use prima::{AthanorId, Class, Generation, PersonId, Reason, Refusal, RunId, ScopeId};
use sanctum::{Execution, IDEMPOTENCY_RETENTION_MS};

use crate::Opus;
use crate::locus::{now_ms, random};
use crate::rows::{self, CORRUPT, Count, HomeRows, optional, stored};
use crate::runs::{Ending, RUN_ENDS, RunEnd, settle, undecided};
use crate::tables::{
    ADD_KEPT, ADD_TREE, COUNTING, COUNTS_ON, DROP_ATTEMPTS, DROP_EVENTS, DROP_HOLDS,
    DROP_ITS_OCCURRENCES, DROP_KEPT, DROP_LINES, DROP_PINS, DROP_POSTS, DROP_RATES, DROP_RUN,
    DUE_TREE, ENDED_AT, EVENT_BYTES, FORGOTTEN, GIVES_WAY, HISTORY, HISTORY_STANDS, HISTORY_WAITS,
    KEPT, KEPT_UNTIL, KEPT_YIELDS, OpusTables, READ_FROM, RUN_BYTES, TENDED, TENDS, TREE_ENDS,
    TREE_READ, TREE_ROW, TREE_SAID, TREE_STANDS, TREE_TOLD, TREE_WAITS, TREES_AHEAD, TURNS,
};

/// How long a tree is kept once nobody has its end to read any more: no
/// shorter than the key it was asked for under is known.
pub(crate) const KEPT_MS: u64 = IDEMPOTENCY_RETENTION_MS;
/// The most bytes of events a tree stores in all.
pub(crate) const MOST_SAID: u64 = 16 * 1024 * 1024;

/// How many rows go in one commit, and how many bytes of what runs were called
/// with, said and returned. Nobody else writes meanwhile.
const ROWS: u64 = 256;
const BYTES: u64 = 1024 * 1024;
/// How many events are asked for their size at once.
const SIZED: u64 = 16;
/// How many runs of an athanor's history are looked at in one commit.
const LOOKED_AT: u64 = 128;
/// How many trees give way in one commit.
const GIVE_WAY: u64 = 16;
/// How many of those the home knows are looked at for one who has something
/// due.
const TURNS_AT_ONCE: u64 = 64;
/// How long one round works before others have the writer to themselves again.
const WORKS_FOR: Duration = Duration::from_secs(2);
/// How soon it is looked again at what somebody has still to read, at what
/// could not be done just now, and at what is of a person who is let in no
/// more: they may be again.
const UNREAD_MS: u64 = 60 * 1_000;
/// How long no tree goes after somebody read it, or was told that it is over:
/// they may be about to read on, or to say that they wait for it.
const LATELY_MS: u64 = 10 * 60 * 1_000;
/// How long readings hold a tree at the most, from the first of them, and how
/// long nobody has to have read it before the next is a first again.
const HELD_MS: u64 = 60 * 60 * 1_000;
const TROUBLE_MS: u64 = 60 * 1_000;
const NOT_IN_MS: u64 = 60 * 60 * 1_000;
/// When a tree is due that waits for nothing: whatever a clock does later, it
/// is no time to come.
const AT_ONCE: u64 = 0;

/// Why a tree ends that has more to say than it may.
const SAID_TOO_MUCH: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("said_too_much"),
    "This run and those it started said more than the 16 MiB of events they may in all. \
     Have it say less as it goes, or give it less to do at once.",
);

/// How far the home is with a tree that is over.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Stage {
    /// Somebody may have its end to read.
    Over,
    /// Nobody has, and whoever was told of it may still come for it.
    Told,
    /// It is kept for its time, or for as long as there is room.
    Read,
    /// It is being deleted, and nobody is told of it.
    Going,
}

impl Stage {
    const ALL: [Self; 4] = [Self::Over, Self::Told, Self::Read, Self::Going];

    const fn name(self) -> &'static str {
        match self {
            Self::Over => "over",
            Self::Told => "told",
            Self::Read => "read",
            Self::Going => "going",
        }
    }
}

/// What is due to be done.
enum Due {
    Tree {
        root: RunId,
        stage: Stage,
    },
    /// The runs of an athanor after this one.
    History {
        after: String,
    },
}

/// The same, and whose it is.
struct Of {
    athanor: AthanorId,
    person: PersonId,
    due: Due,
}

/// One of those the home knows, and the last run looked at of their history,
/// where some of that is due.
struct Turn {
    athanor: AthanorId,
    person: PersonId,
    history: Option<String>,
}

impl Record for Turn {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            athanor: AthanorId::parse(row.text("athanor_id")?).map_err(|_| CORRUPT)?,
            person: PersonId::parse(row.text("person_id")?).map_err(|_| CORRUPT)?,
            history: optional(row, "history")?,
        })
    }
}

/// A tree that can give way, and what is given back for it.
struct GivesWay(RunId, u64);

impl Record for GivesWay {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let root = RunId::parse(row.text("root_id")?).map_err(|_| CORRUPT)?;
        Ok(Self(root, rows::natural(row, "counted")?))
    }
}

/// Which trees that are over somebody read of late, by their roots. A result is
/// read a piece at a time, and nobody says that they are through: a tree goes
/// only once nobody has read any of it for a while. It is not theirs to keep so:
/// readings hold it for so long from the first of them, whichever of its runs
/// each is of, and then for no longer. The first is known until nobody has read
/// any of it for as long again, so that however far apart they are the sweep has
/// had its time with it before one holds it anew.
///
/// The first is in the tree's own row as well (`read_from`), and the last is
/// known to this opening alone. So of a tree that was read before the home opened
/// it is known from when, and any reading of that may have been the last before.
#[derive(Default)]
pub(crate) struct Lately {
    /// When the home opened.
    since: Mutex<u64>,
    read: Mutex<HashMap<RunId, Readings>>,
}

/// When the first and the last of some readings were, and whether the tree's row
/// has the first.
struct Readings {
    first: u64,
    last: u64,
    is_kept: bool,
}

/// Readings of a tree that began, and that its row does not say yet.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Begins {
    root: RunId,
    first: u64,
}

impl Lately {
    pub(crate) fn opened(now: u64) -> Self {
        Self {
            since: Mutex::new(now),
            ..Self::default()
        }
    }

    /// `run` is read now by whoever has entered `rows`. What goes on goes
    /// nowhere, and the time a reading has begins no sooner than its tree is
    /// over. Whoever is answered has what begins with that written down first
    /// (`keeps`).
    pub(crate) fn notes(
        &self,
        rows: &impl ScopedRead,
        run: RunId,
        now: u64,
    ) -> Result<Option<Begins>, StoreError> {
        let of = rows::run(rows, run)?;
        let root = match of {
            Some(of) if of.root != run => rows::run(rows, of.root)?,
            root => root,
        };
        let Some(root) = root.filter(|root| root.end.is_some()) else {
            return Ok(None);
        };
        let id = root.id.to_string();
        let kept: Option<Count> = rows.one(READ_FROM, [("root_id", Value::Text(&id))])?;
        Ok(self.reads(root.id, kept.map(|kept| kept.0), now))
    }

    /// Some of the tree under `root` is read now, whose row says that readings of
    /// it began at `kept`. What begins with this one is answered.
    fn reads(&self, root: RunId, kept: Option<u64>, now: u64) -> Option<Begins> {
        let since = self.since(now);
        let mut read = self.read.lock().unwrap_or_else(PoisonError::into_inner);
        read.retain(|_, of| now.saturating_sub(of.last) < HELD_MS);
        let readings = read.entry(root).or_insert_with(|| {
            // Of those before the home opened nobody knows which was the last:
            // they go on for as long again as they held it, unless nobody has
            // read it for so long since.
            let goes_on = |first: &u64| {
                *first <= since && now < *first + 2 * HELD_MS && now < since + HELD_MS
            };
            let kept = kept.map(|first| first.min(now)).filter(goes_on);
            Readings {
                first: kept.unwrap_or(now),
                last: now,
                is_kept: kept.is_some(),
            }
        });
        readings.last = now;
        let first = readings.first;
        (!readings.is_kept).then_some(Begins { root, first })
    }

    /// Writes down what `begins` for the next opening of the home, before whoever
    /// reads is answered. It is written once. Where it cannot be, they are
    /// answered all the same, and it is tried again as they read on.
    pub(crate) async fn keeps(&self, store: &Store, begins: Option<Begins>) {
        let Some(Begins { root, first }) = begins else {
            return;
        };
        let kept = store.write(Lane::Control, move |tx| {
            let id = root.to_string();
            let from = [("read_from", stored(first)), ("root_id", Value::Text(&id))];
            tx.home::<OpusTables>().run(TREE_READ, from).map(drop)
        });
        if kept.await.is_ok() {
            let mut read = self.read.lock().unwrap_or_else(PoisonError::into_inner);
            let of = read.get_mut(&root).filter(|of| of.first == first);
            if let Some(of) = of {
                of.is_kept = true;
            }
        }
    }

    /// Until when the tree under `root`, whose row says that readings of it began
    /// at `kept`, does not go for whoever read it.
    fn until(&self, root: RunId, kept: Option<u64>, now: u64) -> Option<u64> {
        let since = self.since(now);
        let mut read = self.read.lock().unwrap_or_else(PoisonError::into_inner);
        let (first, last) = match read.get_mut(&root) {
            Some(of) => {
                // By a clock that was ahead.
                (of.first, of.last) = (now.min(of.first), now.min(of.last));
                (of.first, of.last)
            }
            None => (kept?.min(now), since),
        };
        // What began since the home opened, and is known no more, is long over.
        let until = (last + LATELY_MS).min(first + HELD_MS);
        (first <= last && until > now).then_some(until)
    }

    /// When the home opened, by the clock as it is `now`.
    fn since(&self, now: u64) -> u64 {
        let mut since = self.since.lock().unwrap_or_else(PoisonError::into_inner);
        *since = now.min(*since);
        *since
    }
}

/// What came of looking at the next few of those the home knows.
#[derive(Debug)]
enum Looked {
    /// A piece was done, or put off, of what is due for one of them.
    Did,
    /// None of them has anything due.
    Idle,
    /// Nor has any behind them: the next is the first of all.
    Around,
}

struct DueTree(Due);

impl Record for DueTree {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let root = RunId::parse(row.text("root_id")?).map_err(|_| CORRUPT)?;
        let state = row.text("state")?;
        let mut stages = Stage::ALL.into_iter();
        let stage = stages.find(|stage| stage.name() == state).ok_or(CORRUPT)?;
        Ok(Self(Due::Tree { root, stage }))
    }
}

/// An event's place in its run, and how many bytes it has.
struct EventSize(u64, u64);

impl Record for EventSize {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self(
            rows::natural(row, "seq")?,
            rows::natural(row, "bytes")?,
        ))
    }
}

/// How many bytes there are of what a run was called with and returned.
struct RunBytes(u64);

impl Record for RunBytes {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        rows::natural(row, "bytes").map(Self)
    }
}

struct Said(u64);

impl Record for Said {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        rows::natural(row, "said").map(Self)
    }
}

/// A run of an athanor's history, and when it ended if it is a root that is
/// over.
struct Past(String, Option<u64>);

impl Record for Past {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let is_root = optional(row, "parent_id")?.is_none();
        let is_over = optional(row, "ended")?.is_some();
        let ended_at = (is_root && is_over).then(|| rows::natural(row, "ended_at"));
        Ok(Self(row.text("run_id")?.to_owned(), ended_at.transpose()?))
    }
}

/// Whether `run` is what looks after the runs of this athanor in this very
/// transaction.
pub(crate) fn holds(
    rows: &AthanorRead<'_, '_>,
    run: RunId,
    attempt: Generation,
) -> Result<bool, StoreError> {
    let (athanor, run) = (rows.scope().to_string(), run.to_string());
    let named = [
        ("athanor_id", Value::Text(&athanor)),
        ("run_id", Value::Text(&run)),
    ];
    let tends: Option<Count> = rows.one(TENDS, named)?;
    Ok(attempt == Generation::FIRST && tends.is_some_and(|tends| tends.0 > 0))
}

/// What the tree under `root` has said, if the home's list has it.
fn has(home: &impl HomeRows, root: &str) -> Result<Option<u64>, StoreError> {
    let said: Option<Said> = home.one(TREE_ROW, [("root_id", Value::Text(root))])?;
    Ok(said.map(|said| said.0))
}

fn add(
    home: &impl HomeRows,
    (root, athanor): (&str, ScopeId),
    ended_at: Option<u64>,
) -> Result<(), StoreError> {
    let athanor = athanor.to_string();
    let (state, due_at) = match ended_at {
        Some(_) => (Stage::Over.name(), stored(AT_ONCE)),
        None => ("open", Value::Null),
    };
    let tree = [
        ("root_id", Value::Text(root)),
        ("athanor_id", Value::Text(&athanor)),
        ("said", Value::Integer(0)),
        ("state", Value::Text(state)),
        ("due_at", due_at),
        ("ended_at", ended_at.map_or(Value::Null, stored)),
    ];
    home.run(ADD_TREE, tree).map(drop)
}

/// When readings of the tree under `root` began, as its row says.
fn read_from(home: &impl HomeRows, root: &str) -> Result<Option<u64>, StoreError> {
    let from: Option<Count> = home.one(READ_FROM, [("root_id", Value::Text(root))])?;
    Ok(from.map(|from| from.0))
}

fn stands(home: &impl HomeRows, root: RunId, stage: Stage, due_at: u64) -> Result<(), StoreError> {
    let root = root.to_string();
    let now = [
        ("state", Value::Text(stage.name())),
        ("due_at", stored(due_at)),
        ("root_id", Value::Text(&root)),
    ];
    home.run(TREE_STANDS, now).map(drop)
}

/// A tree begins with `root`.
pub(crate) fn begins(rows: &AthanorTx<'_, '_>, root: RunId) -> Result<(), StoreError> {
    let root = root.to_string();
    add(rows, (&root, rows.scope()), None)
}

/// The tree under `root` is over, and has the place among its athanor's that its
/// first end was given. One that was is as it was: how far the home is with it,
/// and what of it gives way, is not begun anew.
pub(crate) fn ended(rows: &AthanorTx<'_, '_>, root: RunId) -> Result<(), StoreError> {
    let id = root.to_string();
    let ended_at: Option<Count> = HomeRows::one(rows, ENDED_AT, [("run_id", Value::Text(&id))])?;
    let ended_at = ended_at.map_or(rows.now().0, |at| at.0);
    if has(rows, &id)?.is_none() {
        return add(rows, (&id, rows.scope()), Some(ended_at));
    }
    let ends = [
        ("due_at", stored(AT_ONCE)),
        ("ended_at", stored(ended_at)),
        ("root_id", Value::Text(&id)),
    ];
    HomeRows::run(rows, TREE_ENDS, ends).map(drop)
}

/// Stores `event` as something `run` said, for whoever reads it. Where its
/// tree has said all it may in bytes nothing of it is stored, and the tree
/// ends there, saying so: false then, and nothing more is asked of any run of
/// it. Each event a run says goes through here, as it is stored.
pub(crate) fn says(
    rows: &AthanorTx<'_, '_>,
    root: RunId,
    run: RunId,
    event: json::Value,
) -> Result<bool, Refusal> {
    let id = root.to_string();
    let bytes = json::write(&event).len() as u64;
    let said = has(rows, &id)?.ok_or(CORRUPT)?.saturating_add(bytes);
    if said > MOST_SAID {
        settle(rows, root, &RunEnd::Failed(SAID_TOO_MUCH), Ending::HERE)?;
        return Ok(false);
    }
    let now = [("said", stored(said)), ("root_id", Value::Text(&id))];
    HomeRows::run(rows, TREE_SAID, now)?;
    rows::tell(rows, run, &rows::Told::Said(event))?;
    Ok(true)
}

/// What still goes in one commit.
struct Piece {
    rows: u64,
    bytes: u64,
}

impl Piece {
    const WHOLE: Self = Self {
        rows: ROWS,
        bytes: BYTES,
    };

    /// Whether one more row goes in it, with so many bytes. The first does
    /// however many it has: it goes in no other either.
    fn takes(&mut self, bytes: u64) -> bool {
        if self.rows == 0 || (bytes > self.bytes && self.rows < ROWS) {
            return false;
        }
        self.rows -= 1;
        self.bytes = self.bytes.saturating_sub(bytes);
        true
    }
}

/// What is due of theirs whose `turn` it is, whatever they store.
fn is_due(
    home: &HomeRead<'_, '_, OpusTables>,
    turn: &Turn,
    now: u64,
) -> Result<Option<Due>, StoreError> {
    let athanor = turn.athanor.to_string();
    let its = [("athanor_id", Value::Text(&athanor)), ("now", stored(now))];
    let tree: Option<DueTree> = home.one(DUE_TREE, its)?;
    let history = || {
        let after = turn.history.clone()?;
        Some(Due::History { after })
    };
    Ok(tree.map(|it| it.0).or_else(history))
}

/// Deletes what each of `changes` names of the one it is asked for, as far as
/// it goes in `piece`. True when none is left.
fn drops(
    rows: &AthanorTx<'_, '_>,
    of: (&'static str, Value<'_>),
    changes: &[&'static Change<OpusTables>],
    piece: &mut Piece,
) -> Result<bool, StoreError> {
    for change in changes.iter().copied() {
        let went = ScopedTx::run(rows, change, [of, ("most", stored(piece.rows))])?;
        piece.rows = piece.rows.saturating_sub(went.0);
        if piece.rows == 0 {
            return Ok(false);
        }
    }
    Ok(true)
}

/// How far the count of what is kept of a tree is.
struct Counting {
    bytes: u64,
    /// The run it is at, and the last event of it that is counted.
    at: (String, u64),
}

impl Record for Counting {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            bytes: rows::natural(row, "counted")?,
            at: (
                row.text("at_run")?.to_owned(),
                rows::natural(row, "at_seq")?,
            ),
        })
    }
}

/// Counts what is kept of the tree under `root`, from where it was and as far
/// as it goes in `piece`, and charges it to its person once all of it is
/// counted. True once it is charged, which it is once: nothing of a tree that
/// is over changes any more. It is counted whatever its person may store, since
/// it is there.
fn charges(
    (home, rows): (&HomeTx<'_, '_, OpusTables>, &AthanorTx<'_, '_>),
    root: &str,
    tree: &[String],
    piece: &mut Piece,
) -> Result<bool, StoreError> {
    let named = ("root_id", Value::Text(root));
    let kept: Option<Count> = ScopedRead::one(rows, KEPT, [named])?;
    if kept.is_some_and(|kept| kept.0 > 0) {
        return Ok(true);
    }
    let counting: Option<Counting> = home.one(COUNTING, [named])?;
    let Counting { mut bytes, at } = counting.ok_or(CORRUPT)?;
    let goes_on = |bytes: u64, run: &str, seq: u64| {
        let far = [
            ("counted", stored(bytes)),
            ("at_run", Value::Text(run)),
            ("at_seq", stored(seq)),
            named,
        ];
        home.run(COUNTS_ON, far).map(|_| false)
    };
    let mut tree: Vec<&String> = tree.iter().filter(|run| **run >= at.0).collect();
    tree.sort();
    for run in tree {
        let of = ("run_id", Value::Text(run));
        // Before the first there is.
        let mut after = if *run == at.0 { at.1 } else { 0 };
        loop {
            let next = [of, ("after", stored(after)), ("most", stored(SIZED))];
            let next: Vec<EventSize> = ScopedRead::many(rows, EVENT_BYTES, next)?;
            for EventSize(seq, has) in &next {
                if !piece.takes(*has) {
                    return goes_on(bytes, run, after);
                }
                (after, bytes) = (*seq, bytes + has);
            }
            if (next.len() as u64) < SIZED {
                break;
            }
        }
        let own: Option<RunBytes> = ScopedRead::one(rows, RUN_BYTES, [of])?;
        let own = own.map_or(0, |own| own.0);
        if !piece.takes(own) {
            return goes_on(bytes, run, after);
        }
        bytes += own;
    }
    goes_on(bytes, "", 0)?;
    let kept = [
        named,
        ("stored_bytes", stored(bytes)),
        ("yields_bytes", stored(0)),
    ];
    rows.run_charged(ADD_KEPT, kept, RowQuota::Ending)?;
    Ok(true)
}

/// Whether what is kept of the tree under `root` gives way from now on as its
/// person needs the room.
fn yields(rows: &AthanorTx<'_, '_>, root: &str, does: bool) -> Result<(), StoreError> {
    let does = [
        ("yields", stored(u64::from(does))),
        ("root_id", Value::Text(root)),
    ];
    rows.run_charged(KEPT_YIELDS, does, RowQuota::Ending)?;
    Ok(())
}

/// Deletes the first events that `run` still has, as far as they go in
/// `piece`. True when none is left.
fn drops_events(
    rows: &AthanorTx<'_, '_>,
    run: (&'static str, Value<'_>),
    piece: &mut Piece,
) -> Result<bool, StoreError> {
    // Before the first there is.
    let mut upto = 0;
    let is_all = 'pages: loop {
        let next = [run, ("after", stored(upto)), ("most", stored(SIZED))];
        let next: Vec<EventSize> = ScopedRead::many(rows, EVENT_BYTES, next)?;
        for EventSize(seq, bytes) in &next {
            if !piece.takes(*bytes) {
                break 'pages false;
            }
            upto = *seq;
        }
        if (next.len() as u64) < SIZED {
            break true;
        }
    };
    if upto > 0 {
        ScopedTx::run(rows, DROP_EVENTS, [run, ("upto", stored(upto))])?;
    }
    Ok(is_all)
}

/// Deletes `run` and all it left, as far as that goes in `piece`. True when
/// none is left.
fn drops_run(rows: &AthanorTx<'_, '_>, run: &str, piece: &mut Piece) -> Result<bool, StoreError> {
    let run = ("run_id", Value::Text(run));
    if !drops_events(rows, run, piece)? || !drops(rows, run, &[DROP_POSTS, DROP_ATTEMPTS], piece)? {
        return Ok(false);
    }
    let own: Option<RunBytes> = ScopedRead::one(rows, RUN_BYTES, [run])?;
    if !piece.takes(own.map_or(0, |own| own.0)) {
        return Ok(false);
    }
    ScopedTx::run(rows, DROP_RUN, [run])?;
    Ok(true)
}

impl Opus {
    /// Does the next piece of what is due for the tree under `root`.
    fn tree_goes_on(
        &self,
        (tx, home): (&WriteTx<'_>, &HomeTx<'_, '_, OpusTables>),
        (rows, read): (&AthanorTx<'_, '_>, &AthanorRead<'_, '_>),
        (root, stage): (RunId, Stage),
    ) -> Result<(), Refusal> {
        let now = tx.now().0;
        let tree = rows::tree(rows, root)?;
        // Those that asked are after those they asked for: the root, which
        // the others are found by, is the last to go.
        let mut tree: Vec<RunId> = tree.iter().map(|node| node.id).collect();
        tree.sort_by_key(|run| *run == root);
        let runs: Vec<String> = tree.iter().map(ToString::to_string).collect();
        let id = root.to_string();
        let mut piece = Piece::WHOLE;
        // A turn waits for the run it started, and every end is owed to
        // whoever hears of ends.
        let unread = || -> Result<bool, Refusal> {
            for run in &runs {
                if tx.is_owed(RUN_ENDS, run)? {
                    return Ok(true);
                }
            }
            self.readers.waits(read, root)
        };
        match stage {
            Stage::Over => {
                for run in &runs {
                    let run = ("run_id", Value::Text(run));
                    let all = [DROP_LINES, DROP_PINS, DROP_RATES];
                    if !drops(rows, run, &all, &mut piece)? {
                        return Ok(());
                    }
                }
                let root_id = ("root_id", Value::Text(&id));
                if !drops(rows, root_id, &[DROP_HOLDS], &mut piece)? {
                    return Ok(());
                }
                if !charges((home, rows), &id, &runs, &mut piece)? {
                    return Ok(());
                }
                if unread()? {
                    return Ok(stands(home, root, Stage::Over, now + UNREAD_MS)?);
                }
                let told = [
                    ("due_at", stored(now + LATELY_MS)),
                    ("kept_until", stored(now + KEPT_MS)),
                    ("root_id", Value::Text(&id)),
                ];
                home.run(TREE_TOLD, told)?;
                Ok(())
            }
            Stage::Told => {
                if unread()? {
                    return Ok(stands(home, root, Stage::Over, now + UNREAD_MS)?);
                }
                if let Some(until) = self.lately.until(root, read_from(home, &id)?, now) {
                    return Ok(stands(home, root, Stage::Told, until)?);
                }
                yields(rows, &id, true)?;
                let until: Option<Count> = home.one(KEPT_UNTIL, [("root_id", Value::Text(&id))])?;
                // None by a clock that was ahead.
                let until = until.ok_or(CORRUPT)?.0.min(now + KEPT_MS);
                Ok(stands(home, root, Stage::Read, until)?)
            }
            Stage::Read => {
                // Its whole time begins anew once they have. Whoever reads it
                // has it stay for that, and its time is up as it was.
                let again = if unread()? {
                    Some((Stage::Over, now + UNREAD_MS))
                } else {
                    let until = self.lately.until(root, read_from(home, &id)?, now);
                    until.map(|until| (Stage::Told, until))
                };
                if let Some((stage, due_at)) = again {
                    yields(rows, &id, false)?;
                    return Ok(stands(home, root, stage, due_at)?);
                }
                ScopedTx::run(rows, DROP_KEPT, [("root_id", Value::Text(&id))])?;
                // What a schedule came to at a time goes with the run it
                // started then.
                ScopedTx::run(rows, DROP_ITS_OCCURRENCES, [("run_id", Value::Text(&id))])?;
                Ok(stands(home, root, Stage::Going, AT_ONCE)?)
            }
            Stage::Going => {
                for run in &runs {
                    if !drops_run(rows, run, &mut piece)? {
                        return Ok(());
                    }
                }
                if piece.takes(0) {
                    home.run(FORGOTTEN, [("root_id", Value::Text(&id))])?;
                }
                Ok(())
            }
        }
    }

    /// Has the trees that ended first go now, of those that may, as many as
    /// their person stores past what they may, and no more of them than one
    /// commit may.
    fn give_way(
        &self,
        (tx, home): (&WriteTx<'_>, &HomeTx<'_, '_, OpusTables>),
        (rows, read): (&AthanorTx<'_, '_>, &AthanorRead<'_, '_>),
        allowance: &StorageAllowance,
    ) -> Result<(), Refusal> {
        let mut past = allowance.past(tx)?;
        let athanor = rows.scope().to_string();
        let which = [
            ("athanor_id", Value::Text(&athanor)),
            ("now", stored(tx.now().0)),
            ("most", stored(GIVE_WAY)),
        ];
        let first: Vec<GivesWay> = home.many(GIVES_WAY, which)?;
        for GivesWay(root, bytes) in first {
            if past == 0 {
                break;
            }
            self.tree_goes_on((tx, home), (rows, read), (root, Stage::Read))?;
            let kept: Option<Count> =
                ScopedRead::one(rows, KEPT, [("root_id", Value::Text(&root.to_string()))])?;
            // One that somebody has to read again, or reads, stays and gives
            // nothing.
            if kept.is_none_or(|kept| kept.0 == 0) {
                past = past.saturating_sub(bytes);
            }
        }
        Ok(())
    }

    /// Has `does` look after the runs of `athanor`, as its person's own.
    fn enters(
        &self,
        tx: &WriteTx<'_>,
        (athanor, person): (AthanorId, PersonId),
        does: impl FnOnce(
            &HomeTx<'_, '_, OpusTables>,
            (&AthanorTx<'_, '_>, &AthanorRead<'_, '_>),
        ) -> Result<(), Refusal>,
    ) -> Result<(), Refusal> {
        let home = tx.home::<OpusTables>();
        let run = RunId::mint(now_ms(), random()?);
        let (athanor, id) = (athanor.to_string(), run.to_string());
        let athanor = ("athanor_id", Value::Text(&athanor));
        home.run(TENDED, [("tended_as", Value::Text(&id)), athanor])?;
        let claim = Execution::Run {
            run,
            attempt: Generation::FIRST,
        };
        let grant = self.sanctum.enter_execution(tx, person, claim, None)?;
        does(&home, (&tx.athanor(&grant), &tx.read_athanor(&grant)))?;
        home.run(TENDED, [("tended_as", Value::Null), athanor])?;
        Ok(())
    }

    /// Does one piece of what is due.
    fn does_piece(&self, tx: &WriteTx<'_>, of: &Of) -> Result<(), Refusal> {
        self.enters(tx, (of.athanor, of.person), |home, (rows, read)| {
            let after = match &of.due {
                Due::Tree { root, stage } => {
                    return self.tree_goes_on((tx, home), (rows, read), (*root, *stage));
                }
                Due::History { after } => after,
            };
            let which = [("after", Value::Text(after)), ("most", stored(LOOKED_AT))];
            let past: Vec<Past> = ScopedRead::many(rows, HISTORY, which)?;
            for Past(run, ended_at) in &past {
                if ended_at.is_some() && has(home, run)?.is_none() {
                    add(home, (run, rows.scope()), *ended_at)?;
                }
            }
            let last = past.last().filter(|_| past.len() as u64 == LOOKED_AT);
            let last = last.map_or(Value::Null, |past| Value::Text(&past.0));
            let athanor = of.athanor.to_string();
            let athanor = ("athanor_id", Value::Text(&athanor));
            home.run(HISTORY_STANDS, [("history", last), athanor])?;
            Ok(())
        })
    }

    /// Looks at the next few after `last` for the first who has something due,
    /// and does one piece of it. What cannot be done is left for a while and
    /// keeps nothing else waiting. Whoever stores more than they may has room
    /// made before anything else of theirs is done. `within` are those who were
    /// found not to in this round, or of whom it could not be told.
    async fn tends_next(
        &self,
        last: &mut Option<AthanorId>,
        within: &mut BTreeSet<AthanorId>,
    ) -> Result<Looked, Refusal> {
        let store = self.sanctum.store();
        let after = last.map_or(String::new(), |last| last.to_string());
        let turns = store.read(move |tx| {
            let (home, now) = (tx.home::<OpusTables>(), tx.now().0);
            let which = [
                ("after", Value::Text(&after)),
                ("now", stored(now)),
                ("latest", stored(now + NOT_IN_MS)),
                ("most", stored(TURNS_AT_ONCE)),
            ];
            let turns: Vec<Turn> = home.many(TURNS, which)?;
            let turns = turns.into_iter().map(|turn| {
                let athanor = turn.athanor.to_string();
                let which = [
                    ("athanor_id", Value::Text(&athanor)),
                    ("now", stored(now)),
                    ("most", stored(1)),
                ];
                let first: Option<GivesWay> = home.one(GIVES_WAY, which)?;
                let due = is_due(&home, &turn, now)?;
                Ok::<_, Refusal>((turn, first.is_some(), due))
            });
            turns.collect::<Result<Vec<_>, _>>()
        });
        let turns = turns.await?;
        let behind = turns.last().filter(|_| turns.len() as u64 == TURNS_AT_ONCE);
        let behind = behind.map(|(last, ..)| last.athanor);
        for (
            Turn {
                athanor, person, ..
            },
            gives_way,
            due,
        ) in turns
        {
            *last = Some(athanor);
            if gives_way && !within.contains(&athanor) {
                if self.makes_room(athanor, person).await? {
                    return Ok(Looked::Did);
                }
                within.insert(athanor);
            }
            if let Some(due) = due {
                self.does(Of {
                    athanor,
                    person,
                    due,
                })
                .await?;
                return Ok(Looked::Did);
            }
        }
        *last = behind;
        Ok(behind.map_or(Looked::Around, |_| Looked::Idle))
    }

    /// Has some of the trees of `person` go, where they store more than they
    /// may, and says whether it did. What each stores is added up by itself: of
    /// somebody of whom it cannot be told in time nothing goes, and it is asked
    /// again in the next round.
    async fn makes_room(&self, athanor: AthanorId, person: PersonId) -> Result<bool, Refusal> {
        let store = self.sanctum.store();
        let Ok(allowance) = self.blobs.allowance(athanor).await else {
            return Ok(false);
        };
        let past = store.read(move |tx| {
            let is_past = allowance.past(tx)? > 0;
            Ok::<_, Refusal>(is_past.then_some(allowance))
        });
        let Ok(Some(allowance)) = past.await else {
            return Ok(false);
        };
        let opus = self.clone();
        let made = store.write(Lane::Control, move |tx| {
            opus.enters(tx, (athanor, person), |home, rows| {
                opus.give_way((tx, home), rows, &allowance)
            })
        });
        match made.await {
            Ok(()) => Ok(true),
            Err(why) if why.class == Class::NotOwner => Err(why),
            Err(_) => Ok(false),
        }
    }

    /// Does one piece of what is due, or puts it off.
    async fn does(&self, of: Of) -> Result<(), Refusal> {
        let store = self.sanctum.store();
        let (opus, of) = (self.clone(), std::sync::Arc::new(of));
        let its = of.clone();
        let tended = store.write(Lane::Control, move |tx| opus.does_piece(tx, &its));
        let wait = match tended.await {
            Ok(()) => return Ok(()),
            Err(why) if why.class == Class::NotOwner => return Err(why),
            Err(why) if undecided(&why) => TROUBLE_MS,
            Err(_) => NOT_IN_MS,
        };
        let waits = store.write(Lane::Control, move |tx| {
            let (home, at) = (tx.home::<OpusTables>(), tx.now().0 + wait);
            match &of.due {
                Due::Tree { root, .. } => {
                    let root = root.to_string();
                    let waits = [("due_at", stored(at)), ("root_id", Value::Text(&root))];
                    home.run(TREE_WAITS, waits)?;
                }
                Due::History { .. } => {
                    let athanor = of.athanor.to_string();
                    let athanor = ("athanor_id", Value::Text(&athanor));
                    home.run(HISTORY_WAITS, [("history_at", stored(at)), athanor])?;
                }
            }
            Ok::<_, Refusal>(())
        });
        waits.await
    }

    /// Looks after the runs that are over, for as long as one round may, from
    /// whoever's turn it is after `last`. It only gives back, and is done though
    /// the disk is nearly full.
    pub(crate) async fn looks_after_runs(
        &self,
        last: &mut Option<AthanorId>,
    ) -> Result<(), Refusal> {
        let until = Instant::now() + WORKS_FOR;
        // Once all were gone round twice with nothing done meanwhile, nobody
        // has anything due, whoever was the first.
        let (mut is_ahead, mut around) = (true, 0);
        let mut within = BTreeSet::new();
        while around < 2 && Instant::now() < until {
            // What is due goes on whatever a clock did to the rest.
            match self.tends_next(last, &mut within).await? {
                Looked::Did => around = 0,
                Looked::Idle => {}
                Looked::Around => around += 1,
            }
            if is_ahead {
                is_ahead = self.sets_back().await?;
                around = if is_ahead { 0 } else { around };
            }
        }
        Ok(())
    }

    /// Takes back so many of the times a clock that was ahead gave a tree: none
    /// is looked at later than what comes to the same now, nor kept longer than
    /// one that was read now. What could not be done waits longest, and is tried
    /// at once then. Says whether there may be more.
    async fn sets_back(&self) -> Result<bool, Refusal> {
        let set = self.sanctum.store().write(Lane::Control, |tx| {
            let (home, now) = (tx.home::<OpusTables>(), tx.now().0);
            let mut more = false;
            let all = Stage::ALL.into_iter();
            for (stage, retries) in all.flat_map(|stage| [(stage, false), (stage, true)]) {
                // How long each waits at the most, and until when it does now.
                let (latest, due_at) = match stage {
                    _ if retries => (now + NOT_IN_MS, AT_ONCE),
                    Stage::Over | Stage::Going => (now + UNREAD_MS, AT_ONCE),
                    Stage::Told => (now + LATELY_MS, now + LATELY_MS),
                    Stage::Read => (now + KEPT_MS, now + KEPT_MS),
                };
                let ahead = [
                    ("state", Value::Text(stage.name())),
                    ("retries", stored(u64::from(retries))),
                    ("latest", stored(latest)),
                    ("due_at", stored(due_at)),
                    ("kept_until", stored(now + KEPT_MS)),
                    ("most", stored(ROWS)),
                ];
                more |= home.run(TREES_AHEAD, ahead)?.0 == ROWS;
            }
            Ok::<_, Refusal>(more)
        });
        set.await
    }
}

#[cfg(test)]
#[path = "kept/tests.rs"]
mod tests;
