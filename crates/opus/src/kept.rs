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
//! and it is deleted in pieces, each a commit of its own: whatever ends one
//! early, the next goes on from there.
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
    AthanorRead, AthanorTx, Change, HomeTx, Lane, Record, Row, RowQuota, ScopedRead, ScopedTx,
    StoreError, Tx, Value, WriteTx,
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
    DUE_TREE, EVENT_BYTES, FORGOTTEN, HISTORY, HISTORY_AHEAD, HISTORY_STANDS, HISTORY_WAITS, KEPT,
    OpusTables, RUN_BYTES, TENDED, TENDS, TREE_ROW, TREE_SAID, TREE_STANDS, TREES_AHEAD, TURN,
};

/// How long a tree is kept once nobody has its end to read any more: no
/// shorter than the key it was asked for under is known.
pub(crate) const KEPT_MS: u64 = IDEMPOTENCY_RETENTION_MS;
/// The most bytes of events a tree stores in all.
pub(crate) const MOST_SAID: u64 = 16 * 1024 * 1024;

/// How many rows go in one commit, and of events as many of them as come to so
/// many bytes: one may have 64 KiB. Nobody else writes meanwhile.
const ROWS: u64 = 256;
const BYTES: u64 = 1024 * 1024;
/// How many events are asked for their size at once.
const SIZED: u64 = 16;
/// How many runs of an athanor's history are looked at in one commit.
const LOOKED_AT: u64 = 128;
/// How long one round works before others have the writer to themselves again.
const WORKS_FOR: Duration = Duration::from_secs(2);
/// How soon it is looked again at what somebody has still to read, at what
/// could not be done just now, and at what is of a person who is let in no
/// more: they may be again.
const UNREAD_MS: u64 = 10 * 60 * 1_000;
const TROUBLE_MS: u64 = 60 * 1_000;
const NOT_IN_MS: u64 = 60 * 60 * 1_000;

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
}

/// The same, and whose it is.
struct Of {
    athanor: AthanorId,
    person: PersonId,
    due: Due,
}

/// Whose turn it is, and the last run looked at of their history, where some
/// of that is due.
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
    let (id, now) = (root.to_string(), rows.now().0);
    if has(rows, &id)?.is_some() {
        return stands(rows, root, Stage::Over, now);
    }
    add(rows, (&id, rows.scope()), (Stage::Over.name(), stored(now)))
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

/// Deletes of each run in `tree` what `changes` name, so much of it in all.
/// True when none is left.
fn drops(
    rows: &AthanorTx<'_, '_>,
    tree: &[String],
    changes: &[&'static Change<OpusTables>],
    most: u64,
) -> Result<bool, StoreError> {
    let mut left = most;
    for run in tree {
        for change in changes.iter().copied() {
            let some = [("run_id", Value::Text(run)), ("most", stored(left))];
            left = left.saturating_sub(ScopedTx::run(rows, change, some)?.0);
            if left == 0 {
                return Ok(false);
            }
        }
    }
    Ok(true)
}

/// How far the count of what is kept of a tree is.
struct Counting {
    bytes: u64,
    /// The run it is at, and the last event of it that is counted: none is all
    /// of the run.
    at: Option<(String, Option<u64>)>,
}

impl Record for Counting {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let seq = match row.get("at_seq")? {
            Value::Null => None,
            _ => Some(rows::natural(row, "at_seq")?),
        };
        Ok(Self {
            bytes: rows::natural(row, "counted")?,
            at: optional(row, "at_run")?.map(|run| (run, seq)),
        })
    }
}

struct RunBytes(u64);

impl Record for RunBytes {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        rows::natural(row, "bytes").map(Self)
    }
}

/// Counts what is kept of the tree under `root`, from where it was and no more
/// of it than one commit may, and charges it to its person once all of it is
/// counted. True once it is charged, which it is once: nothing of a tree that
/// is over changes any more. It is counted whatever its person may store, since
/// it is there.
fn charges(
    (home, rows): (&HomeTx<'_, '_, OpusTables>, &AthanorTx<'_, '_>),
    root: &str,
    tree: &[String],
) -> Result<bool, StoreError> {
    let named = ("root_id", Value::Text(root));
    let kept: Option<Count> = ScopedRead::one(rows, KEPT, [named])?;
    if kept.is_some_and(|kept| kept.0 > 0) {
        return Ok(true);
    }
    let counting: Option<Counting> = home.one(COUNTING, [named])?;
    let Counting { mut bytes, at } = counting.ok_or(CORRUPT)?;
    let goes_on = |bytes: u64, run: &str, seq: Option<u64>| {
        let far = [
            ("counted", stored(bytes)),
            ("at_run", Value::Text(run)),
            ("at_seq", seq.map_or(Value::Null, stored)),
            named,
        ];
        home.run(COUNTS_ON, far).map(|_| false)
    };
    let mut tree: Vec<&String> = tree.iter().collect();
    tree.sort();
    let (began, mut many) = (bytes, 0);
    for run in tree {
        // Before the first there is.
        let mut after = 0;
        match &at {
            Some((at, _)) if run < at => continue,
            Some((at, seq)) if run == at => match seq {
                Some(seq) => after = *seq,
                None => continue,
            },
            _ => {}
        }
        let of = ("run_id", Value::Text(run));
        loop {
            let most = SIZED.min(ROWS - many);
            let next = [of, ("after", stored(after)), ("most", stored(most))];
            let next: Vec<EventSize> = ScopedRead::many(rows, EVENT_BYTES, next)?;
            for EventSize(seq, has) in &next {
                (after, many, bytes) = (*seq, many + 1, bytes + has);
            }
            if (next.len() as u64) < most {
                break;
            }
            if many == ROWS || bytes - began >= BYTES {
                return goes_on(bytes, run, Some(after));
            }
        }
        let own: Option<RunBytes> = ScopedRead::one(rows, RUN_BYTES, [of])?;
        (many, bytes) = (many + 1, bytes + own.map_or(0, |own| own.0));
        if many >= ROWS || bytes - began >= BYTES {
            return goes_on(bytes, run, None);
        }
    }
    let kept = [named, ("stored_bytes", stored(bytes))];
    rows.run_charged(ADD_KEPT, kept, RowQuota::Ending)?;
    Ok(true)
}

/// Deletes the first events that `tree` still has, no more of them than one
/// commit may. True when none is left.
fn drops_events(rows: &AthanorTx<'_, '_>, tree: &[String]) -> Result<bool, StoreError> {
    let (mut many, mut bytes) = (0, 0);
    for run in tree {
        let run = ("run_id", Value::Text(run));
        // Before the first there is.
        let mut upto = 0;
        loop {
            let most = SIZED.min(ROWS - many);
            let next = [run, ("after", stored(upto)), ("most", stored(most))];
            let next: Vec<EventSize> = ScopedRead::many(rows, EVENT_BYTES, next)?;
            for EventSize(seq, has) in &next {
                (upto, many, bytes) = (*seq, many + 1, bytes + has);
            }
            let is_enough = many == ROWS || bytes >= BYTES;
            if !is_enough && next.len() as u64 == most {
                continue;
            }
            if upto > 0 {
                ScopedTx::run(rows, DROP_EVENTS, [run, ("upto", stored(upto))])?;
            }
            if is_enough {
                return Ok(false);
            }
            break;
        }
    }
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
                if !drops(rows, &runs, &[DROP_LINES, DROP_PINS, DROP_RATES], ROWS)? {
                    return Ok(());
                }
                ScopedTx::run(rows, DROP_HOLDS, [("root_id", Value::Text(&id))])?;
                if !charges((home, rows), &id, &runs)? {
                    return Ok(());
                }
                if unread()? {
                    return Ok(stands(home, root, Stage::Over, now + UNREAD_MS)?);
                }
                Ok(stands(home, root, Stage::Read, now + KEPT_MS)?)
            }
            Stage::Read => {
                // Its whole time begins anew once they have.
                if unread()? {
                    return Ok(stands(home, root, Stage::Over, now + UNREAD_MS)?);
                }
                // What a schedule came to at a time goes with the run it
                // started then.
                ScopedTx::run(rows, DROP_ITS_OCCURRENCES, [("run_id", Value::Text(&id))])?;
                Ok(stands(home, root, Stage::Going, now)?)
            }
            Stage::Going => {
                if !drops_events(rows, &runs)? || !drops(rows, &runs, &[DROP_POSTS], ROWS)? {
                    return Ok(());
                }
                if let Some(run) = runs.first() {
                    // What one returned may be large.
                    let run = [("run_id", Value::Text(run))];
                    ScopedTx::run(rows, DROP_ATTEMPTS, run)?;
                    ScopedTx::run(rows, DROP_RUN, run)?;
                }
                if runs.len() <= 1 {
                    ScopedTx::run(rows, DROP_KEPT, [("root_id", Value::Text(&id))])?;
                    home.run(FORGOTTEN, [("root_id", Value::Text(&id))])?;
                }
                Ok(())
            }
        }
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
            Due::History { after } => {
                let which = [("after", Value::Text(after)), ("most", stored(LOOKED_AT))];
                let past: Vec<Past> = ScopedRead::many(&rows, HISTORY, which)?;
                for Past(run, _) in past.iter().filter(|past| past.1) {
                    if has(&home, run)?.is_none() {
                        let over = (Stage::Over.name(), stored(tx.now().0));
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

    /// Does one piece for whoever's turn it is after `last`, and says whether
    /// there was one. What cannot be done is left for a while and keeps nothing
    /// else waiting.
    async fn tends_next(&self, last: &mut Option<AthanorId>) -> Result<bool, Refusal> {
        let store = self.sanctum.store();
        let after = last.map_or(String::new(), |last| last.to_string());
        let due = store.read(move |tx| {
            let (home, now) = (tx.home::<OpusTables>(), ("now", stored(tx.now().0)));
            let turn = |after: &str| home.one(TURN, [("after", Value::Text(after)), now]);
            // Behind the last of them is the first.
            let turn: Option<Turn> = match turn(&after)? {
                None => turn("")?,
                found => found,
            };
            let Some(turn) = turn else {
                return Ok::<_, Refusal>(None);
            };
            let athanor = turn.athanor.to_string();
            let athanor = ("athanor_id", Value::Text(&athanor));
            let tree: Option<DueTree> = home.one(DUE_TREE, [athanor, now])?;
            let history = || turn.history.map(|after| Due::History { after });
            Ok(tree.map(|it| it.0).or_else(history).map(|due| Of {
                athanor: turn.athanor,
                person: turn.person,
                due,
            }))
        });
        let Some(of) = due.await? else {
            return Ok(false);
        };
        *last = Some(of.athanor);
        let (opus, of) = (self.clone(), std::sync::Arc::new(of));
        let its = of.clone();
        let tended = store.write(Lane::Control, move |tx| opus.does_piece(tx, &its));
        let wait = match tended.await {
            Ok(()) => return Ok(true),
            Err(why) if why.class == Class::NotOwner => return Err(why),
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
            }
            Ok::<_, Refusal>(())
        });
        waits.await?;
        Ok(true)
    }

    /// Looks after the runs that are over, for as long as one round may, from
    /// whoever's turn it is after `last`. It only gives back, and is done though
    /// the disk is nearly full.
    pub(crate) async fn looks_after_runs(
        &self,
        last: &mut Option<AthanorId>,
    ) -> Result<(), Refusal> {
        let until = Instant::now() + WORKS_FOR;
        loop {
            // What is due goes on whatever a clock did to the rest.
            let any = self.tends_next(last).await?;
            if !(self.sets_back().await? || any) || Instant::now() >= until {
                return Ok(());
            }
        }
    }

    /// Takes back so many of the times a clock that was ahead gave: nothing is
    /// looked at later than what comes to the same now, and no tree is kept
    /// longer than one that was read now. Says whether there may be more.
    async fn sets_back(&self) -> Result<bool, Refusal> {
        let set = self.sanctum.store().write(Lane::Control, |tx| {
            let (home, now) = (tx.home::<OpusTables>(), tx.now().0);
            let mut more = false;
            for stage in Stage::ALL {
                // How long each waits at the most, and until when it does now.
                let (latest, due_at) = match stage {
                    Stage::Over | Stage::Going => (now + NOT_IN_MS, now),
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
            let ahead = [("latest", stored(now + NOT_IN_MS)), ("due_at", stored(now))];
            home.run(HISTORY_AHEAD, ahead)?;
            Ok::<_, Refusal>(more)
        });
        set.await
    }
}

#[cfg(test)]
#[path = "kept/tests.rs"]
mod tests;
