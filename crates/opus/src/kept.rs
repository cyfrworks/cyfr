// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is kept of a tree of runs once its root has ended, for how long, and
//! how it goes: with nobody there, a piece at a time.
//!
//! The home's own list has every tree (`opus_trees`), and says when each is
//! looked at next. One that is over lets go of what it worked with, has what is
//! kept of it charged to its person, and waits
//! until nobody has its end to read any more, however long the home was off
//! meanwhile. It is kept from then on for its time, and where somebody has it
//! to read again by the end of that, it waits as before. Then nobody is told of it,
//! what was charged for it is given back, and it is deleted in pieces, each a
//! commit of its own: whatever ends one early, the next goes on from there.
//!
//! Where its person stores more than they may, those that were kept longest go
//! before their time is up, as many as bring them back under it. What can go so
//! takes no room from their files (`yields_bytes`), and what it was charged for
//! goes once they need it. A person with no such limit is touched by none of it.
//!
//! What an athanor ran before the list was there is taken up in the same way.
//! Each person the home knows has their turn, a piece at a time: however much
//! one of them ran, what is another's is no later for it.
//!
//! Whoever does this has entered nobody's rows. It enters them as an execution
//! of their person's that is open in that very transaction and at no other
//! time (`holds`).

use std::time::{Duration, Instant};

use arca::{
    AthanorRead, AthanorTx, Change, HomeTx, Lane, ReadTx, Record, Row, RowQuota, ScopedRead,
    ScopedTx, StorageAllowance, StoreError, Tx, Value, WriteTx,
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
    DUE_TREE, EVENT_BYTES, FORGOTTEN, GIVES_WAY, HISTORY, HISTORY_STANDS, HISTORY_WAITS, KEPT,
    KEPT_YIELDS, OpusTables, RUN_BYTES, TENDED, TENDS, TREE_ROW, TREE_SAID, TREE_STANDS,
    TREES_AHEAD, TURNS,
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
    /// Nobody has, and it is kept for its time.
    Read,
    /// It is being deleted, and nobody is told of it.
    Going,
}

impl Stage {
    const ALL: [Self; 3] = [Self::Over, Self::Read, Self::Going];

    const fn name(self) -> &'static str {
        match self {
            Self::Over => "over",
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
    /// So many of the trees as their person stores past what they may.
    Past(StorageAllowance),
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

/// A run of an athanor's history: whether it is a root that is over.
struct Past(String, bool);

impl Record for Past {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let is_root = optional(row, "parent_id")?.is_none();
        let is_over = optional(row, "ended")?.is_some();
        Ok(Self(row.text("run_id")?.to_owned(), is_root && is_over))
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
    (state, due_at): (&str, Value<'_>),
) -> Result<(), StoreError> {
    let athanor = athanor.to_string();
    let tree = [
        ("root_id", Value::Text(root)),
        ("athanor_id", Value::Text(&athanor)),
        ("said", Value::Integer(0)),
        ("state", Value::Text(state)),
        ("due_at", due_at),
    ];
    home.run(ADD_TREE, tree).map(drop)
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
    add(rows, (&root, rows.scope()), ("open", Value::Null))
}

/// The tree under `root` is over.
pub(crate) fn ended(rows: &AthanorTx<'_, '_>, root: RunId) -> Result<(), StoreError> {
    let id = root.to_string();
    if has(rows, &id)?.is_some() {
        return stands(rows, root, Stage::Over, AT_ONCE);
    }
    let over = (Stage::Over.name(), stored(AT_ONCE));
    add(rows, (&id, rows.scope()), over)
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

/// What is due of theirs whose `turn` it is.
fn is_due(
    tx: &ReadTx<'_>,
    turn: Turn,
    allowance: StorageAllowance,
) -> Result<Option<Due>, StoreError> {
    let (home, athanor) = (tx.home::<OpusTables>(), turn.athanor.to_string());
    let athanor = ("athanor_id", Value::Text(&athanor));
    let tree: Option<DueTree> = home.one(DUE_TREE, [athanor, ("now", stored(tx.now().0))])?;
    if let Some(DueTree(due)) = tree {
        return Ok(Some(due));
    }
    if let Some(after) = turn.history {
        return Ok(Some(Due::History { after }));
    }
    let first: Option<GivesWay> = home.one(GIVES_WAY, [athanor, ("most", stored(1))])?;
    let is_past = first.is_some() && allowance.past(tx)? > 0;
    Ok(is_past.then_some(Due::Past(allowance)))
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
        root: RunId,
        stage: Stage,
    ) -> Result<(), Refusal> {
        let now = tx.now().0;
        let tree = rows::tree(rows, root)?;
        // Those that asked are after those they asked for: the root, which
        // the others are found by, is the last to go.
        let mut runs: Vec<RunId> = tree.iter().map(|node| node.id).collect();
        runs.sort_by_key(|run| *run == root);
        let runs: Vec<String> = runs.iter().map(ToString::to_string).collect();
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
                yields(rows, &id, true)?;
                Ok(stands(home, root, Stage::Read, now + KEPT_MS)?)
            }
            Stage::Read => {
                // Its whole time begins anew once they have.
                if unread()? {
                    yields(rows, &id, false)?;
                    return Ok(stands(home, root, Stage::Over, now + UNREAD_MS)?);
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

    /// Has the trees that were kept longest go now, as many as their person
    /// stores past what they may, and no more of them than one commit may.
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
            ("most", stored(GIVE_WAY)),
        ];
        let first: Vec<GivesWay> = home.many(GIVES_WAY, which)?;
        for GivesWay(root, bytes) in first {
            if past == 0 {
                break;
            }
            self.tree_goes_on((tx, home), (rows, read), root, Stage::Read)?;
            let kept: Option<Count> =
                ScopedRead::one(rows, KEPT, [("root_id", Value::Text(&root.to_string()))])?;
            // One that somebody has to read again stays, and gives nothing.
            if kept.is_none_or(|kept| kept.0 == 0) {
                past = past.saturating_sub(bytes);
            }
        }
        Ok(())
    }

    /// Does one piece of what is due, as its person's own.
    fn does_piece(&self, tx: &WriteTx<'_>, of: &Of) -> Result<(), Refusal> {
        let home = tx.home::<OpusTables>();
        let run = RunId::mint(now_ms(), random()?);
        let (athanor, id) = (of.athanor.to_string(), run.to_string());
        let athanor = ("athanor_id", Value::Text(&athanor));
        home.run(TENDED, [("tended_as", Value::Text(&id)), athanor])?;
        let claim = Execution::Run {
            run,
            attempt: Generation::FIRST,
        };
        let grant = self.sanctum.enter_execution(tx, of.person, claim, None)?;
        let (rows, read) = (tx.athanor(&grant), tx.read_athanor(&grant));
        match &of.due {
            Due::Tree { root, stage } => {
                self.tree_goes_on((tx, &home), (&rows, &read), *root, *stage)?;
            }
            Due::Past(allowance) => {
                self.give_way((tx, &home), (&rows, &read), allowance)?;
            }
            Due::History { after } => {
                let which = [("after", Value::Text(after)), ("most", stored(LOOKED_AT))];
                let past: Vec<Past> = ScopedRead::many(&rows, HISTORY, which)?;
                for Past(run, _) in past.iter().filter(|past| past.1) {
                    if has(&home, run)?.is_none() {
                        let over = (Stage::Over.name(), stored(AT_ONCE));
                        add(&home, (run, rows.scope()), over)?;
                    }
                }
                let last = past.last().filter(|_| past.len() as u64 == LOOKED_AT);
                let last = last.map_or(Value::Null, |past| Value::Text(&past.0));
                home.run(HISTORY_STANDS, [("history", last), athanor])?;
            }
        }
        home.run(TENDED, [("tended_as", Value::Null), athanor])?;
        Ok(())
    }

    /// Looks at the next few after `last` for the first who has something due,
    /// and does one piece of it. What cannot be done is left for a while and
    /// keeps nothing else waiting.
    async fn tends_next(&self, last: &mut Option<AthanorId>) -> Result<Looked, Refusal> {
        let store = self.sanctum.store();
        let after = last.map_or(String::new(), |last| last.to_string());
        let turns = store.read(move |tx| {
            let now = tx.now().0;
            let which = [
                ("after", Value::Text(&after)),
                ("now", stored(now)),
                ("latest", stored(now + NOT_IN_MS)),
                ("most", stored(TURNS_AT_ONCE)),
            ];
            Ok::<Vec<Turn>, Refusal>(tx.home::<OpusTables>().many(TURNS, which)?)
        });
        let turns = turns.await?;
        let behind = turns.last().filter(|_| turns.len() as u64 == TURNS_AT_ONCE);
        let behind = behind.map(|last| last.athanor);
        let mut theirs = Vec::with_capacity(turns.len());
        for turn in turns {
            let allowance = self.blobs.allowance(turn.athanor).await?;
            theirs.push((turn, allowance));
        }
        let due = store.read(move |tx| {
            for (turn, allowance) in theirs {
                let (athanor, person) = (turn.athanor, turn.person);
                if let Some(due) = is_due(tx, turn, allowance)? {
                    return Ok(Some(Of {
                        athanor,
                        person,
                        due,
                    }));
                }
            }
            Ok::<_, Refusal>(None)
        });
        let Some(of) = due.await? else {
            *last = behind;
            return Ok(behind.map_or(Looked::Around, |_| Looked::Idle));
        };
        *last = Some(of.athanor);
        let (opus, of) = (self.clone(), std::sync::Arc::new(of));
        let its = of.clone();
        let tended = store.write(Lane::Control, move |tx| opus.does_piece(tx, &its));
        let wait = match tended.await {
            Ok(()) => return Ok(Looked::Did),
            Err(why) if why.class == Class::NotOwner => return Err(why),
            // Nothing says when: it is looked at again in the next round.
            Err(_) if matches!(of.due, Due::Past(_)) => return Ok(Looked::Idle),
            Err(why) if undecided(&why) => TROUBLE_MS,
            Err(_) => NOT_IN_MS,
        };
        let waits = store.write(Lane::Control, move |tx| {
            let (home, at) = (tx.home::<OpusTables>(), tx.now().0 + wait);
            match &of.due {
                Due::Tree { root, stage } => stands(&home, *root, *stage, at)?,
                Due::History { .. } => {
                    let athanor = of.athanor.to_string();
                    let athanor = ("athanor_id", Value::Text(&athanor));
                    home.run(HISTORY_WAITS, [("history_at", stored(at)), athanor])?;
                }
                Due::Past(_) => {}
            }
            Ok::<_, Refusal>(())
        });
        waits.await?;
        Ok(Looked::Did)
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
        while around < 2 && Instant::now() < until {
            // What is due goes on whatever a clock did to the rest.
            match self.tends_next(last).await? {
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
    /// one that was read now. Says whether there may be more.
    async fn sets_back(&self) -> Result<bool, Refusal> {
        let set = self.sanctum.store().write(Lane::Control, |tx| {
            let (home, now) = (tx.home::<OpusTables>(), tx.now().0);
            let mut more = false;
            for stage in Stage::ALL {
                // How long each waits at the most, and until when it does now.
                let (latest, due_at) = match stage {
                    Stage::Over | Stage::Going => (now + NOT_IN_MS, AT_ONCE),
                    Stage::Read => (now + KEPT_MS, now + KEPT_MS),
                };
                let ahead = [
                    ("state", Value::Text(stage.name())),
                    ("latest", stored(latest)),
                    ("due_at", stored(due_at)),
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
