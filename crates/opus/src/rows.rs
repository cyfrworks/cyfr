// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The runs of a home, as their rows say.
//!
//! Everything a run was given, asked or returned is a row of its person's
//! athanor, and is read and written there alone. Beside those the home has a
//! list of its own of the attempts that are open (`opus_live`), found by a
//! run's id before anyone's rows are entered: who answers for the run, who
//! holds it and until when.

use std::net::SocketAddr;

use arca::{
    AthanorTx, Change, Changed, Head, HomeRead, HomeTx, Params, Query, Record, Row, ScopedRead,
    ScopedTx, StoreError, Value, WallTime,
};
use compendium::{Began, Entries, Runnable};
use prima::digest::Digest;
use prima::json;
use prima::locus::authority::{Limits, parse_duration};
use prima::locus::host_api::Pin;
use prima::{
    AthanorId, CardId, EntryRef, Generation, PersonId, Refusal, RunId, ScopeId, ScopeSet, Seq,
    StandingId, ThreadId,
};
use sanctum::CardAnswer;
use sanctum::cards::{Chain, Link};

use crate::core::budget::{self, Kind, Taken};
use crate::core::question::{self, Window};
use crate::core::run::{Attempt, Node};
use crate::core::{Asked, Line, Url};
use crate::kept;
use crate::runs::{
    Answered, EXPIRED, NotAllowed, Origin, RunEnd, RunEvent, RunState, RunView, UncertainPost,
};
use crate::tables::{
    ADD_ATTEMPT, ADD_EVENT, ADD_HOLD, ADD_LINE, ADD_LIVE, ADD_PIN, ADD_POST, ADD_RATE, ADD_RUN,
    ASKED_BY, ATTEMPT, BY_KEY, CALLED, CLAIM, CLAIMED, CLOSE_LIVE, END_LIVE, END_RUN, EVENTS,
    FIRST_END, GIVE_OUT, HELD, HOLDS, HOLDS_CREDENTIAL, INPUT, LAPSED, LAST_ANSWER, LAST_ASKED,
    LAST_EVENT, LAST_GIVEN, LAST_LINE, LET_GO, LINE, LIVE, NOT_ALLOWED, OPEN_BEFORE, OPEN_UNDER,
    ORPHANED, OVER, OWED, OpusTables, PARKED, PIN, POST, POSTS, RATE, READS, REFUSALS, RENEW, RUN,
    RUNS, SET_ATTEMPT, SET_HOLD, SET_LINE, SET_POST, SET_RATE, SETTLE, SETTLING, TAKEN, TOLD,
    TOLD_OF, TREE, UNSURE, UNWRITTEN, WAITING_AT, WRITTEN,
};

/// A row that does not read as what was written there.
pub(crate) const CORRUPT: StoreError = StoreError::Corrupt {
    statement: "opus_runs",
};

/// What reads the home's own lists, whether or not it may write there.
pub(crate) trait HomeLooks {
    fn look<R: Record>(
        &self,
        query: &'static Query<OpusTables>,
        params: impl Params,
    ) -> Result<Option<R>, StoreError>;

    fn looks<R: Record>(
        &self,
        query: &'static Query<OpusTables>,
        params: impl Params,
    ) -> Result<Vec<R>, StoreError>;
}

impl<T: HomeRows> HomeLooks for T {
    fn look<R: Record>(
        &self,
        query: &'static Query<OpusTables>,
        params: impl Params,
    ) -> Result<Option<R>, StoreError> {
        self.one(query, params)
    }

    fn looks<R: Record>(
        &self,
        query: &'static Query<OpusTables>,
        params: impl Params,
    ) -> Result<Vec<R>, StoreError> {
        self.many(query, params)
    }
}

impl HomeLooks for HomeRead<'_, '_, OpusTables> {
    fn look<R: Record>(
        &self,
        query: &'static Query<OpusTables>,
        params: impl Params,
    ) -> Result<Option<R>, StoreError> {
        self.one(query, params)
    }

    fn looks<R: Record>(
        &self,
        query: &'static Query<OpusTables>,
        params: impl Params,
    ) -> Result<Vec<R>, StoreError> {
        self.many(query, params)
    }
}

/// The rows of the home itself, as whoever holds the writer reaches them:
/// with no athanor entered, or beside the rows of one.
pub(crate) trait HomeRows {
    fn one<R: Record>(
        &self,
        query: &'static Query<OpusTables>,
        params: impl Params,
    ) -> Result<Option<R>, StoreError>;

    fn many<R: Record>(
        &self,
        query: &'static Query<OpusTables>,
        params: impl Params,
    ) -> Result<Vec<R>, StoreError>;

    fn run(
        &self,
        change: &'static Change<OpusTables>,
        params: impl Params,
    ) -> Result<Changed, StoreError>;

    /// Raises `head` once this commits.
    fn raise(&self, head: Head);

    /// When this transaction is, by the store's clock.
    fn at(&self) -> WallTime;
}

impl HomeRows for HomeTx<'_, '_, OpusTables> {
    fn one<R: Record>(
        &self,
        query: &'static Query<OpusTables>,
        params: impl Params,
    ) -> Result<Option<R>, StoreError> {
        HomeTx::one(self, query, params)
    }

    fn many<R: Record>(
        &self,
        query: &'static Query<OpusTables>,
        params: impl Params,
    ) -> Result<Vec<R>, StoreError> {
        HomeTx::many(self, query, params)
    }

    fn run(
        &self,
        change: &'static Change<OpusTables>,
        params: impl Params,
    ) -> Result<Changed, StoreError> {
        HomeTx::run(self, change, params)
    }

    fn raise(&self, head: Head) {
        self.signal(head);
    }

    fn at(&self) -> WallTime {
        self.now()
    }
}

impl HomeRows for AthanorTx<'_, '_> {
    fn one<R: Record>(
        &self,
        query: &'static Query<OpusTables>,
        params: impl Params,
    ) -> Result<Option<R>, StoreError> {
        ScopedRead::one(self, query, params)
    }

    fn many<R: Record>(
        &self,
        query: &'static Query<OpusTables>,
        params: impl Params,
    ) -> Result<Vec<R>, StoreError> {
        ScopedRead::many(self, query, params)
    }

    fn run(
        &self,
        change: &'static Change<OpusTables>,
        params: impl Params,
    ) -> Result<Changed, StoreError> {
        ScopedTx::run(self, change, params)
    }

    fn raise(&self, head: Head) {
        self.signal(head);
    }

    fn at(&self) -> WallTime {
        self.now()
    }
}

/// A column that may hold nothing.
pub(crate) fn optional(row: &Row<'_>, name: &str) -> Result<Option<String>, StoreError> {
    match row.get(name)? {
        Value::Null => Ok(None),
        Value::Text(text) => Ok(Some(text.to_owned())),
        _ => Err(CORRUPT),
    }
}

pub(crate) fn natural(row: &Row<'_>, name: &str) -> Result<u64, StoreError> {
    u64::try_from(row.integer(name)?).map_err(|_| CORRUPT)
}

/// What is stored of a number: every one here is far below the most a row
/// holds.
pub(crate) fn stored(number: u64) -> Value<'static> {
    Value::Integer(i64::try_from(number).unwrap_or(i64::MAX))
}

fn text(value: &Option<String>) -> Value<'_> {
    value.as_deref().map_or(Value::Null, Value::Text)
}

/// The parse of a column that holds an id.
fn id<T>(text: &str, read: impl FnOnce(&str) -> Option<T>) -> Result<T, StoreError> {
    read(text).ok_or(CORRUPT)
}

fn standing_id(row: &Row<'_>) -> Result<Option<StandingId>, StoreError> {
    let standing = optional(row, "standing_id")?;
    let read = |text: String| id(&text, |text| StandingId::parse(text).ok());
    standing.map(read).transpose()
}

/// An attempt that is open, or that ended of late.
pub(crate) struct Live {
    pub(crate) athanor: AthanorId,
    /// Who answers for the run, and the standing it was started by, if it
    /// was started by one.
    pub(crate) person: PersonId,
    pub(crate) standing: Option<StandingId>,
    pub(crate) generation: Generation,
    /// The opening that gave it out.
    pub(crate) opening: String,
    /// The runner that attached, whose calls alone are the attempt's.
    pub(crate) runner: Option<String>,
    /// Until when a runner may still claim it, and, once one has, until
    /// when it is its runner's without a renewal. Both are the store's
    /// time, in Unix milliseconds.
    claim_until: u64,
    lease_until: u64,
    /// When its runner stops it, by the machine's clock. None until it is
    /// given out.
    pub(crate) deadline: Option<u64>,
    pub(crate) ended: bool,
    /// The outcome its runner closed it with, and what that close was
    /// answered.
    pub(crate) closed: Option<(Digest, CloseAnswer)>,
}

/// What a close was answered, for the same close asked again.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum CloseAnswer {
    /// What its runner posted.
    Posted,
    /// That it was more than it may return.
    TooLarge,
    /// That what it returned could not be masked.
    Unmasked,
    /// What its runner posted, masked. Nothing here has that any more.
    Masked,
}

impl CloseAnswer {
    const ALL: [Self; 4] = [Self::Posted, Self::TooLarge, Self::Unmasked, Self::Masked];

    const fn name(self) -> &'static str {
        match self {
            Self::Posted => "posted",
            Self::TooLarge => "too_large",
            Self::Unmasked => "unmasked",
            Self::Masked => "masked",
        }
    }
}

impl Live {
    /// Whether nobody holds it any more at `now`.
    pub(crate) fn lapsed(&self, now: u64) -> bool {
        let claimed = self.runner.is_some();
        lapsed(claimed, self.claim_until, self.lease_until, now)
    }
}

/// Whether nobody holds an attempt any more at `now`: no runner claimed it
/// by the time it had, or the one that did has not renewed by its lease's
/// end.
fn lapsed(claimed: bool, claim_until: u64, lease_until: u64, now: u64) -> bool {
    now >= if claimed { lease_until } else { claim_until }
}

impl Record for Live {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let digest = optional(row, "closed_digest")?;
        let digest = digest.map(|digest| Digest::parse(&digest).map_err(|_| CORRUPT));
        let answer = optional(row, "closed_answer")?;
        let answer = CloseAnswer::ALL
            .into_iter()
            .find(|it| Some(it.name()) == answer.as_deref());
        Ok(Self {
            athanor: athanor(row)?,
            person: id(row.text("person_id")?, |text| PersonId::parse(text).ok())?,
            standing: standing_id(row)?,
            generation: Generation::new(natural(row, "generation")?).ok_or(CORRUPT)?,
            opening: row.text("opening")?.to_owned(),
            runner: optional(row, "runner")?,
            claim_until: natural(row, "claim_until")?,
            lease_until: natural(row, "lease_until")?,
            deadline: number(row, "deadline")?,
            ended: optional(row, "ended")?.is_some(),
            closed: digest.transpose()?.zip(answer),
        })
    }
}

pub(crate) struct Count(pub(crate) u64);

impl Record for Count {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        natural(row, "n").map(Self)
    }
}

struct Named(RunId);

impl Record for Named {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        id(row.text("run_id")?, |text| RunId::parse(text).ok()).map(Self)
    }
}

fn named(found: Vec<Named>) -> Vec<RunId> {
    found.into_iter().map(|run| run.0).collect()
}

impl Record for UncertainPost {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            op: row.text("op")?.to_owned(),
            key: row.text("post_key")?.to_owned(),
        })
    }
}

/// The attempt of `run` that is open, or that ended of late, whoever's the
/// run is.
pub(crate) fn live(home: &impl HomeLooks, run: RunId) -> Result<Option<Live>, StoreError> {
    let run = run.to_string();
    home.look(LIVE, [("run_id", Value::Text(&run))])
}

/// The attempt is given out, to be over by `deadline`, however long it waited
/// at cards.
pub(crate) fn give_out(
    home: &impl HomeRows,
    run: RunId,
    deadline: u64,
    claim_until: u64,
) -> Result<(), StoreError> {
    let run = run.to_string();
    let given = [
        ("claim_until", stored(claim_until)),
        ("deadline", stored(deadline)),
        ("run_id", Value::Text(&run)),
    ];
    home.run(GIVE_OUT, given).map(drop)
}

/// The attempt is `runner`'s from now, for as long as it renews.
pub(crate) fn claim(
    home: &impl HomeRows,
    run: RunId,
    runner: &str,
    lease_until: u64,
) -> Result<(), StoreError> {
    let run = run.to_string();
    let claimed = [
        ("runner", Value::Text(runner)),
        ("lease_until", stored(lease_until)),
        ("run_id", Value::Text(&run)),
    ];
    home.run(CLAIM, claimed).map(drop)
}

/// The attempt is its runner's until `lease_until`.
pub(crate) fn renew(home: &impl HomeRows, run: RunId, lease_until: u64) -> Result<(), StoreError> {
    let run = run.to_string();
    let renewed = [
        ("lease_until", stored(lease_until)),
        ("run_id", Value::Text(&run)),
    ];
    home.run(RENEW, renewed).map(drop)
}

/// The attempt is this very transaction's to hold, which writes down its
/// end: whoever answers for the run is entered as for one that is open.
pub(crate) fn settling(home: &impl HomeRows, run: RunId) -> Result<(), StoreError> {
    let run = run.to_string();
    home.run(SETTLING, [("run_id", Value::Text(&run))])
        .map(drop)
}

/// How an end is written: its name, and why, for one that failed.
pub(crate) fn spelled(end: &RunEnd) -> Result<(&'static str, Option<String>), StoreError> {
    Ok(match end {
        RunEnd::Completed(_) => ("completed", None),
        RunEnd::Failed(why) => {
            let why = serde_json::to_string(why).map_err(|_| StoreError::Internal)?;
            ("failed", Some(why))
        }
        RunEnd::Stopped => ("stopped", None),
        RunEnd::Lapsed => ("lapsed", None),
        RunEnd::Uncertain => ("uncertain", None),
    })
}

/// The end `ended` names. What a completed run returned is `output`.
pub(crate) fn end_of(
    ended: Option<String>,
    refusal: Option<String>,
    output: Option<String>,
) -> Result<Option<RunEnd>, StoreError> {
    let read = |text: String| serde_json::from_str::<Refusal>(&text).map_err(|_| CORRUPT);
    Ok(Some(match ended.as_deref() {
        None => return Ok(None),
        Some("completed") => {
            let output = output.map(|output| json::read(output.as_bytes()));
            let output = output.transpose().map_err(|_| CORRUPT)?;
            RunEnd::Completed(output.unwrap_or(json::Value::Null))
        }
        Some("failed") => RunEnd::Failed(read(refusal.ok_or(CORRUPT)?)?),
        Some("stopped") => RunEnd::Stopped,
        Some("lapsed") => RunEnd::Lapsed,
        Some("uncertain") => RunEnd::Uncertain,
        Some(_) => return Err(CORRUPT),
    }))
}

/// How an attempt leaves the home's own list.
pub(crate) struct Leaves {
    /// Whether its athanor's rows say how it ended.
    pub(crate) written: bool,
    /// Whether its worker service is still to be told.
    pub(crate) kill: bool,
    /// How long a close asked again is answered as it was.
    pub(crate) kept_until: u64,
}

/// Ends the attempt of `run` in the home's own list, unless it has ended:
/// the first end stands, and is the last of its athanor's by then. True when
/// this ended it.
pub(crate) fn end_live(
    home: &impl HomeRows,
    run: RunId,
    end: &RunEnd,
    leaves: &Leaves,
) -> Result<bool, StoreError> {
    let run = run.to_string();
    let (ended, refusal) = spelled(end)?;
    let ending = [
        ("ended", Value::Text(ended)),
        ("refusal", text(&refusal)),
        ("written", Value::Integer(i64::from(leaves.written))),
        ("kill_owed", Value::Integer(i64::from(leaves.kill))),
        ("kept_until", stored(leaves.kept_until)),
        ("now", stored(home.at().0)),
        ("run_id", Value::Text(&run)),
    ];
    Ok(home.run(END_LIVE, ending)?.0 > 0)
}

/// Writes down the close of the run's attempt, so that the same close asked
/// again after a lost answer is answered the same.
pub(crate) fn close(
    home: &impl HomeRows,
    run: RunId,
    outcome: Digest,
    answer: CloseAnswer,
) -> Result<(), StoreError> {
    let (run, outcome) = (run.to_string(), outcome.to_string());
    let closed = [
        ("closed_digest", Value::Text(&outcome)),
        ("closed_answer", Value::Text(answer.name())),
        ("run_id", Value::Text(&run)),
    ];
    home.run(CLOSE_LIVE, closed).map(drop)
}

/// Some of the attempts nobody holds any more at `now`: no runner claimed
/// them in time, or the one that did let its lease run out.
pub(crate) fn lapsing(home: &impl HomeRows, now: u64) -> Result<Vec<RunId>, StoreError> {
    let until = [("claim_until", stored(now)), ("lease_until", stored(now))];
    home.many(LAPSED, until).map(named)
}

/// Some of the attempts an opening other than `opening` left open.
pub(crate) fn orphaned(home: &impl HomeRows, opening: &str) -> Result<Vec<RunId>, StoreError> {
    home.many(ORPHANED, [("opening", Value::Text(opening))])
        .map(named)
}

/// An attempt that is open, and the runner that has it.
pub(crate) struct Claimed {
    pub(crate) run: RunId,
    pub(crate) fence: Generation,
    pub(crate) runner: String,
    pub(crate) athanor: AthanorId,
}

impl Record for Claimed {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            run: id(row.text("run_id")?, |text| RunId::parse(text).ok())?,
            fence: Generation::new(natural(row, "generation")?).ok_or(CORRUPT)?,
            runner: row.text("runner")?.to_owned(),
            athanor: athanor(row)?,
        })
    }
}

fn athanor(row: &Row<'_>) -> Result<AthanorId, StoreError> {
    id(row.text("athanor_id")?, |text| AthanorId::parse(text).ok())
}

/// A run whose worker service is still to be told to end it.
pub(crate) struct Owed {
    pub(crate) run: RunId,
    pub(crate) athanor: AthanorId,
    /// The opening of the home that gave it out.
    pub(crate) opening: String,
}

impl Record for Owed {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            run: Named::read(row)?.0,
            athanor: athanor(row)?,
            opening: row.text("opening")?.to_owned(),
        })
    }
}

/// The attempts of `opening` that runners have.
pub(crate) fn claimed(home: &impl HomeRows, opening: &str) -> Result<Vec<Claimed>, StoreError> {
    home.many(CLAIMED, [("opening", Value::Text(opening))])
}

/// The runs whose worker service is still to be told to end them.
pub(crate) fn owed(home: &impl HomeRows) -> Result<Vec<Owed>, StoreError> {
    home.many(OWED, ())
}

/// The worker service of `run` was told.
pub(crate) fn told(home: &impl HomeRows, run: RunId) -> Result<(), StoreError> {
    let run = run.to_string();
    home.run(TOLD, [("run_id", Value::Text(&run))]).map(drop)
}

/// Forgets the attempts that ended and that nobody asks for any more at
/// `now`.
pub(crate) fn forget(home: &impl HomeRows, now: u64) -> Result<(), StoreError> {
    home.run(OVER, [("kept_until", stored(now))]).map(drop)
}

/// The most bytes kept of what a run was called with.
const INPUT_BYTES: usize = 4 * 1024;

/// `text`, or as much of its beginning as fits `most` bytes with a `…` that
/// says it went on.
fn beginning(mut text: String, most: usize) -> String {
    const ON: char = '…';
    if text.len() > most {
        text.truncate(text.floor_char_boundary(most - ON.len_utf8()));
        text.push(ON);
    }
    text
}

/// The key a post whose answer is waited for is written down under.
fn post<'a>(run: &'a str, post: &'a UncertainPost) -> [(&'static str, Value<'a>); 3] {
    [
        ("run_id", Value::Text(run)),
        ("op", Value::Text(&post.op)),
        ("post_key", Value::Text(&post.key)),
    ]
}

struct PostState {
    is_known: bool,
}

impl Record for PostState {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let is_known = row.text("state")? == "known";
        Ok(Self { is_known })
    }
}

/// What is known of a post.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Known {
    /// It is about to be sent. Until more is known it is one whose effect
    /// nobody knows, whatever becomes of whoever sent it.
    Sent,
    /// Nobody knows what came of it, and nobody will.
    Unknown,
    /// What came of it is known.
    Answered,
}

/// Writes down what is known of `of`. One that was written down is not made
/// another, and what is known of it stays known: whoever could not tell what
/// came of it takes nothing of that back.
pub(crate) fn posted(
    rows: &impl ScopedTx,
    run: RunId,
    of: &UncertainPost,
    known: Known,
) -> Result<(), StoreError> {
    let state = match known {
        Known::Sent => "sent",
        Known::Unknown => "unknown",
        Known::Answered => "known",
    };
    let (run, state) = (run.to_string(), ("state", Value::Text(state)));
    let [id, op, key] = post(&run, of);
    if let Some(PostState { is_known }) = rows.one(POST, [id, op, key])? {
        if is_known && known == Known::Unknown {
            return Ok(());
        }
        return rows.run(SET_POST, [state, id, op, key]).map(drop);
    }
    let made: Option<Count> = rows.one(POSTS, [id])?;
    let next = made.map_or(0, |made| made.0) + 1;
    let first = [id, op, key, state, ("n", stored(next))];
    rows.run(ADD_POST, first).map(drop)
}

/// A run as its athanor's rows have it.
pub(crate) struct Run {
    pub(crate) id: RunId,
    /// What it runs, at its version.
    pub(crate) entry: EntryRef,
    /// Which build of that it began with: of its manifest, and of its bytes.
    pub(crate) manifest: Digest,
    pub(crate) artifact: Option<Digest>,
    /// What its person had changed of the entry's defaults as it began.
    pub(crate) changes: Option<String>,
    /// The most bytes it may return.
    pub(crate) most_output: Option<u64>,
    pub(crate) function: String,
    pub(crate) origin: Origin,
    pub(crate) standing: Option<StandingId>,
    /// The thread of the turn it was started in.
    pub(crate) thread: Option<ThreadId>,
    pub(crate) parent: Option<RunId>,
    /// The run its whole tree is counted against.
    pub(crate) root: RunId,
    pub(crate) depth: u32,
    /// Which case it returned, of a function that returns a `result`.
    pub(crate) answered: Option<Answered>,
    /// Every scope whose rows it was shown.
    pub(crate) read_scopes: ScopeSet,
    pub(crate) started_at: u64,
    pub(crate) ended_at: Option<u64>,
    /// How it ended, if it has.
    pub(crate) end: Option<RunEnd>,
    /// Whether a runner claimed its attempt, and the attempt's two
    /// deadlines. None once the home's list has it no more.
    held: Option<(bool, u64, u64)>,
}

/// The scopes `text` names, a JSON list of them.
pub(crate) fn read_scopes(text: &str) -> Result<ScopeSet, StoreError> {
    let scopes: Vec<String> = serde_json::from_str(text).map_err(|_| CORRUPT)?;
    let scopes = scopes.iter().map(|scope| ScopeId::parse(scope));
    scopes.collect::<Result<_, _>>().map_err(|_| CORRUPT)
}

pub(crate) fn write_scopes(scopes: &ScopeSet) -> Result<String, StoreError> {
    let scopes: Vec<String> = scopes.iter().map(ToString::to_string).collect();
    serde_json::to_string(&scopes).map_err(|_| StoreError::Internal)
}

fn number(row: &Row<'_>, name: &str) -> Result<Option<u64>, StoreError> {
    match row.get(name)? {
        Value::Null => Ok(None),
        _ => natural(row, name).map(Some),
    }
}

impl Record for Run {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let run = |text: &str| id(text, |text| RunId::parse(text).ok());
        let (ended, refusal) = (optional(row, "ended")?, optional(row, "refusal")?);
        let end = end_of(ended, refusal, optional(row, "output")?)?;
        let deadlines = (number(row, "claim_until")?, number(row, "lease_until")?);
        let claimed = optional(row, "runner")?.is_some();
        let held = match deadlines {
            (Some(claim), Some(lease)) => Some((claimed, claim, lease)),
            _ => None,
        };
        let parent = optional(row, "parent_id")?;
        let answered = optional(row, "answered")?;
        let thread = optional(row, "thread_id")?;
        let thread = thread.map(|thread| id(&thread, |text| ThreadId::parse(text).ok()));
        Ok(Self {
            id: run(row.text("run_id")?)?,
            entry: EntryRef::parse(row.text("entry")?).map_err(|_| CORRUPT)?,
            manifest: Digest::parse(row.text("manifest")?).map_err(|_| CORRUPT)?,
            artifact: optional(row, "artifact")?
                .map(|digest| Digest::parse(&digest).map_err(|_| CORRUPT))
                .transpose()?,
            changes: optional(row, "changes")?,
            most_output: number(row, "most_output")?,
            function: row.text("function")?.to_owned(),
            origin: Origin::from_name(row.text("origin")?).ok_or(CORRUPT)?,
            standing: standing_id(row)?,
            thread: thread.transpose()?,
            parent: parent.as_deref().map(run).transpose()?,
            root: run(row.text("root_id")?)?,
            depth: u32::try_from(natural(row, "depth")?).map_err(|_| CORRUPT)?,
            answered: answered
                .map(|case| id(&case, Answered::from_name))
                .transpose()?,
            read_scopes: read_scopes(row.text("read_scopes")?)?,
            started_at: natural(row, "started_at")?,
            ended_at: number(row, "ended_at")?,
            end,
            held,
        })
    }
}

impl Run {
    /// What it runs, as it began: a version is never changed, and what its
    /// person changes of the defaults from then on is of later runs.
    pub(crate) fn runnable(
        &self,
        entries: &Entries,
        rows: &impl ScopedRead,
    ) -> Result<Runnable, Refusal> {
        let began = Began {
            manifest: self.manifest,
            artifact: self.artifact.ok_or(CORRUPT)?,
            changes: self.changes.clone(),
            sources: self.read_scopes.clone(),
        };
        entries.began(rows, &self.entry, began)
    }

    /// The runs it was started by, each by the one before it, from the root of its
    /// tree on. That is no deeper than a run may be under its root, and goes as a whole.
    pub(crate) fn above(&self, rows: &impl ScopedRead) -> Result<Vec<Self>, StoreError> {
        let (mut above, mut next) = (Vec::new(), self.parent);
        while let Some(parent) = next {
            let parent = run(rows, parent)?.ok_or(CORRUPT)?;
            next = parent.parent;
            above.push(parent);
        }
        above.reverse();
        Ok(above)
    }

    /// Who asks where it does: it, and all that it was started by, each as its person
    /// has that version now.
    pub(crate) fn chain(
        &self,
        entries: &Entries,
        rows: &impl ScopedRead,
    ) -> Result<Chain, Refusal> {
        let link = |run: &Self| {
            Ok::<_, Refusal>(Link {
                code: entries.code(rows, &run.entry, run.manifest)?,
                entry: Some(run.entry.clone()),
            })
        };
        let above = self.above(rows)?;
        let above = above.iter().map(link).collect::<Result<_, _>>()?;
        Ok(Chain::of(above, link(self)?))
    }
}

/// The run `id`, when it is one of the athanor of `rows`.
pub(crate) fn run(rows: &impl ScopedRead, id: RunId) -> Result<Option<Run>, StoreError> {
    let id = id.to_string();
    rows.one(RUN, [("run_id", Value::Text(&id))])
}

struct Input(String);

impl Record for Input {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self(row.text("input")?.to_owned()))
    }
}

/// The beginning of what the run `id` was called with, where it is kept: its
/// person's to read, and no turn's.
pub(crate) fn input(rows: &impl ScopedRead, id: RunId) -> Result<Option<String>, StoreError> {
    let id = id.to_string();
    let input: Option<Input> = rows.one(INPUT, [("run_id", Value::Text(&id))])?;
    Ok(input.map(|input| input.0))
}

struct Card(CardId);

impl Record for Card {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let card = optional(row, "card_id")?.ok_or(CORRUPT)?;
        CardId::parse(&card).map(Self).map_err(|_| CORRUPT)
    }
}

/// `run` as its person sees it at the time of `rows`. A run whose attempt
/// nobody holds any more is seen ended so, whether or not anything has
/// written that down yet.
fn seen(rows: &impl ScopedRead, run: Run) -> Result<RunView, StoreError> {
    let named = run.id.to_string();
    let named = [("run_id", Value::Text(&named))];
    let now = rows.now().0;
    let expired = || RunState::Ended(RunEnd::Failed(EXPIRED));
    let state = match (run.end, run.held) {
        (Some(end), _) => RunState::Ended(end),
        (None, None) => expired(),
        (None, Some((claimed, claim, lease))) if lapsed(claimed, claim, lease, now) => expired(),
        (None, Some((false, ..))) => RunState::Admitted,
        // It waits at the card one of its calls waits at, if one does.
        (None, Some(_)) => match parked(rows, run.id)? {
            Some(card) => RunState::Parked(card),
            None => RunState::Running,
        },
    };
    let over = matches!(state, RunState::Ended(_));
    let [named] = named;
    let which = [named, ("over", Value::Integer(i64::from(over)))];
    let uncertain_posts = rows.many(UNSURE, which)?;
    Ok(RunView {
        id: run.id,
        entry: run.entry,
        function: run.function,
        changes: run.changes,
        state,
        answered: run.answered,
        origin: run.origin,
        standing: run.standing,
        thread: run.thread,
        parent: run.parent,
        read_scopes: run.read_scopes,
        started_at: run.started_at,
        ended_at: run.ended_at,
        uncertain_posts,
    })
}

/// The run as its person sees it, or none of this athanor's.
pub(crate) fn view(rows: &impl ScopedRead, id: RunId) -> Result<Option<RunView>, StoreError> {
    run(rows, id)?.map(|run| seen(rows, run)).transpose()
}

/// Which runs `views` lists.
pub(crate) struct Listed {
    /// Those started before this one.
    pub(crate) before: Option<RunId>,
    /// Those of a reagent whose name this is, or is a part of, in small
    /// letters.
    pub(crate) named: Option<String>,
    /// Those that have not ended.
    pub(crate) open: bool,
    pub(crate) most: u64,
}

/// The runs of this athanor, the last one started first.
pub(crate) fn views(rows: &impl ScopedRead, listed: &Listed) -> Result<Vec<RunView>, StoreError> {
    // Past every id there is.
    let before = listed.before.map_or("f".to_owned(), |run| run.to_string());
    let which = [
        ("before", Value::Text(&before)),
        ("named", text(&listed.named)),
        ("open", Value::Integer(i64::from(listed.open))),
        ("most", stored(listed.most)),
    ];
    let found: Vec<Run> = rows.many(RUNS, which)?;
    found.into_iter().map(|run| seen(rows, run)).collect()
}

/// What is written down of a run as it is admitted.
pub(crate) struct Admits<'a> {
    pub(crate) id: RunId,
    pub(crate) entry: &'a EntryRef,
    pub(crate) manifest: Digest,
    pub(crate) artifact: Digest,
    pub(crate) most_output: u64,
    pub(crate) changes: Option<&'a str>,
    pub(crate) function: &'a str,
    /// The function's arguments by name.
    pub(crate) input: &'a json::Value,
    pub(crate) origin: Origin,
    pub(crate) person: PersonId,
    pub(crate) standing: Option<StandingId>,
    /// The thread of the turn it is started in. What such a run is called
    /// with may be what others said there, and is not kept: it would stay
    /// when its person's seat is gone.
    pub(crate) thread: Option<ThreadId>,
    /// The run that asks for it, its root and how deep this one is.
    pub(crate) under: Option<(RunId, RunId, u32)>,
    pub(crate) key: Option<String>,
    /// All that a run asked for under `key`, for one a run asks for.
    pub(crate) called: Option<Digest>,
    pub(crate) read_scopes: &'a ScopeSet,
    /// The opening that gives its attempt out, and until when a runner may
    /// claim it.
    pub(crate) opening: &'a str,
    pub(crate) claim_until: u64,
}

/// Writes the rows of a new run and of its first attempt.
pub(crate) fn admit(rows: &AthanorTx<'_, '_>, new: &Admits<'_>) -> Result<(), StoreError> {
    let (run, entry, person) = (
        new.id.to_string(),
        new.entry.to_string(),
        new.person.to_string(),
    );
    let (athanor, manifest) = (rows.scope().to_string(), new.manifest.to_string());
    let artifact = new.artifact.to_string();
    let standing = new.standing.map(|standing| standing.to_string());
    let (parent, root, depth) = match new.under {
        Some((parent, root, depth)) => (Some(parent.to_string()), root.to_string(), depth),
        None => (None, run.clone(), 0),
    };
    let scopes = write_scopes(new.read_scopes)?;
    let digest = new.called.map(|digest| digest.to_string());
    let first = stored(Generation::FIRST.get());
    let thread = new.thread.map(|thread| thread.to_string());
    let input = match new.thread {
        Some(_) => None,
        None => Some(beginning(json::write(new.input), INPUT_BYTES)),
    };
    let row = [
        ("run_id", Value::Text(&run)),
        ("entry", Value::Text(&entry)),
        ("manifest", Value::Text(&manifest)),
        ("artifact", Value::Text(&artifact)),
        ("changes", new.changes.map_or(Value::Null, Value::Text)),
        ("most_output", stored(new.most_output)),
        ("function", Value::Text(new.function)),
        ("origin", Value::Text(new.origin.name())),
        ("standing_id", text(&standing)),
        ("thread_id", text(&thread)),
        ("parent_id", text(&parent)),
        ("root_id", Value::Text(&root)),
        ("depth", stored(u64::from(depth))),
        ("call_key", text(&new.key)),
        ("call_digest", text(&digest)),
        ("read_scopes", Value::Text(&scopes)),
        ("started_at", stored(rows.now().0)),
        ("ended", Value::Null),
        ("refusal", Value::Null),
        ("output", Value::Null),
        ("ended_at", Value::Null),
        ("input", text(&input)),
        ("answered", Value::Null),
        ("began_after", stored(rows.last_record()?.0)),
    ];
    ScopedTx::run(rows, ADD_RUN, row)?;
    if new.under.is_none() {
        kept::begins(rows, new.id)?;
    }
    let attempt = [
        ("run_id", Value::Text(&run)),
        ("generation", first),
        ("opening", Value::Text(new.opening)),
        ("state", Value::Text(Attempt::Assigned.name())),
        ("holds_credential", Value::Integer(0)),
    ];
    ScopedTx::run(rows, ADD_ATTEMPT, attempt)?;
    let live = [
        ("run_id", Value::Text(&run)),
        ("athanor_id", Value::Text(&athanor)),
        ("person_id", Value::Text(&person)),
        ("standing_id", text(&standing)),
        ("generation", first),
        ("opening", Value::Text(new.opening)),
        ("runner", Value::Null),
        ("claim_until", stored(new.claim_until)),
        ("lease_until", Value::Integer(0)),
        ("deadline", Value::Null),
        ("settling", Value::Integer(0)),
        ("ended", Value::Null),
        ("refusal", Value::Null),
        ("written", Value::Integer(0)),
        ("closed_digest", Value::Null),
        ("closed_answer", Value::Null),
        ("kill_owed", Value::Integer(0)),
        ("kept_until", Value::Integer(0)),
        ("record", stored(rows.last_record()?.0)),
    ];
    HomeRows::run(rows, ADD_LIVE, live).map(drop)
}

/// The place among the home's records of what asked for `run`, which is open: a
/// run, or a session of a program.
pub(crate) fn asked_by(rows: &impl ScopedRead, run: RunId) -> Result<Option<Seq>, StoreError> {
    let run = run.to_string();
    let record: Option<Count> = rows.one(ASKED_BY, [("run_id", Value::Text(&run))])?;
    Ok(record.map(|record| Seq(record.0)))
}

/// Writes down in its athanor how a run ended, and which case it returned,
/// unless it says so already. True when it did not.
pub(crate) fn end(
    rows: &impl ScopedTx,
    run: RunId,
    end: &RunEnd,
    answered: Option<Answered>,
) -> Result<bool, StoreError> {
    let run = run.to_string();
    let (ended, refusal) = spelled(end)?;
    let (output, answered) = match end {
        RunEnd::Completed(output) => (Some(json::write(output)), answered.map(Answered::name)),
        _ => (None, None),
    };
    // One that did what it was asked did so without it.
    let last: Option<Asking> = if answered == Some(Answered::Ok.name()) {
        None
    } else {
        rows.one(LAST_ASKED, [("run_id", Value::Text(&run))])?
    };
    let last = last.and_then(|it| it.0).map(NotAllowed::name);
    let ending = [
        ("ended", Value::Text(ended)),
        ("refusal", text(&refusal)),
        ("output", text(&output)),
        ("answered", answered.map_or(Value::Null, Value::Text)),
        ("not_allowed", last.map_or(Value::Null, Value::Text)),
        ("ended_at", stored(rows.now().0)),
        ("run_id", Value::Text(&run)),
    ];
    Ok(rows.run(END_RUN, ending)?.0 > 0)
}

/// What a guarded call came to, where its person did not allow it.
struct Asking(Option<NotAllowed>);

impl Record for Asking {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        row.text("state").map(NotAllowed::from_name).map(Self)
    }
}

/// Why `run` has nothing to show, where that is that its person did not allow
/// what it asked last.
pub(crate) fn not_allowed(
    rows: &impl ScopedRead,
    run: RunId,
) -> Result<Option<NotAllowed>, StoreError> {
    let run = run.to_string();
    let why: Option<Asking> = rows.one(NOT_ALLOWED, [("run_id", Value::Text(&run))])?;
    Ok(why.and_then(|it| it.0))
}

struct Unwritten(RunId, RunEnd);

impl Record for Unwritten {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let Named(run) = Named::read(row)?;
        let end = end_of(optional(row, "ended")?, optional(row, "refusal")?, None)?;
        Ok(Self(run, end.ok_or(CORRUPT)?))
    }
}

/// The first `most` ends of this athanor's runs that its own rows do not say
/// yet.
pub(crate) fn unwritten(
    rows: &impl ScopedRead,
    most: usize,
) -> Result<Vec<(RunId, RunEnd)>, StoreError> {
    let athanor = rows.scope().to_string();
    let which = [
        ("athanor_id", Value::Text(&athanor)),
        ("most", stored(most as u64)),
    ];
    let found: Vec<Unwritten> = rows.many(UNWRITTEN, which)?;
    Ok(found.into_iter().map(|it| (it.0, it.1)).collect())
}

/// How `run` ended, where only the home's own list says it.
pub(crate) fn first_end(home: &impl HomeRows, run: RunId) -> Result<Option<RunEnd>, StoreError> {
    let run = run.to_string();
    let found: Option<Unwritten> = home.one(FIRST_END, [("run_id", Value::Text(&run))])?;
    Ok(found.map(|it| it.1))
}

/// The athanor's rows say how `run` ended.
pub(crate) fn written(home: &impl HomeRows, run: RunId) -> Result<(), StoreError> {
    let run = run.to_string();
    home.run(WRITTEN, [("run_id", Value::Text(&run))]).map(drop)
}

impl Record for Node<RunId> {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let Named(run) = Named::read(row)?;
        let parent = optional(row, "parent_id")?;
        let read = |text: String| id(&text, |text| RunId::parse(text).ok());
        Ok(Self {
            id: run,
            parent: parent.map(read).transpose()?,
            ended: optional(row, "ended")?.is_some(),
        })
    }
}

/// Every run of the tree under `root`.
pub(crate) fn tree(rows: &impl ScopedRead, root: RunId) -> Result<Vec<Node<RunId>>, StoreError> {
    let root = root.to_string();
    rows.many(TREE, [("root_id", Value::Text(&root))])
}

/// The runs `standing` started that have not ended.
pub(crate) fn open(rows: &impl ScopedRead, standing: StandingId) -> Result<Vec<RunId>, StoreError> {
    let standing = standing.to_string();
    let under = [("standing_id", Value::Text(&standing))];
    rows.many(OPEN_UNDER, under).map(named)
}

/// The runs of this athanor that have not ended and began before the record
/// at `before`: those `standing` started, or every one.
pub(crate) fn open_before(
    rows: &impl ScopedRead,
    standing: Option<StandingId>,
    before: Seq,
) -> Result<Vec<RunId>, StoreError> {
    let standing = standing.map(|standing| standing.to_string());
    let which = [
        ("standing_id", text(&standing)),
        ("before", stored(before.0)),
    ];
    rows.many(OPEN_BEFORE, which).map(named)
}

/// Has the run draw on `scope` too, before anything of it is shown to it.
/// What it asks for from here on draws on it as well.
pub(crate) fn reads(
    rows: &impl ScopedTx,
    run: &Run,
    drawn: &ScopeSet,
) -> Result<ScopeSet, StoreError> {
    let mut scopes = run.read_scopes.clone();
    scopes.absorb(drawn);
    if scopes != run.read_scopes {
        let (id, written) = (run.id.to_string(), write_scopes(&scopes)?);
        let now = [
            ("read_scopes", Value::Text(&written)),
            ("run_id", Value::Text(&id)),
        ];
        rows.run(READS, now)?;
    }
    Ok(scopes)
}

/// The run of this athanor that was asked for under `key`.
pub(crate) fn by_key(rows: &impl ScopedRead, key: &str) -> Result<Option<RunId>, StoreError> {
    let found: Option<Named> = rows.one(BY_KEY, [("call_key", Value::Text(key))])?;
    Ok(found.map(|run| run.0))
}

/// The last run of this athanor that `asked`, a person and their own text for
/// it, asked for: under whichever claim the Gate gave that text
/// (`sanctum::CallKey`), which is the digits behind it and a `/`. A text that
/// itself goes on so is another.
pub(crate) fn last_given(rows: &impl ScopedRead, asked: &str) -> Result<Option<RunId>, StoreError> {
    // `0` is what comes after `/`.
    let (begins, ends) = (format!("{asked}/"), format!("{asked}0"));
    let between = [
        ("begins", Value::Text(&begins)),
        ("ends", Value::Text(&ends)),
    ];
    let found: Option<Named> = rows.one(LAST_GIVEN, between)?;
    Ok(found.map(|run| run.0))
}

/// What was asked for under a key by a run: what became of it, and what it
/// was.
pub(crate) struct Called {
    pub(crate) run: RunId,
    pub(crate) digest: Digest,
    pub(crate) ended: bool,
}

impl Record for Called {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let Named(run) = Named::read(row)?;
        let digest = optional(row, "call_digest")?.ok_or(CORRUPT)?;
        Ok(Self {
            run,
            digest: Digest::parse(&digest).map_err(|_| CORRUPT)?,
            ended: optional(row, "ended")?.is_some(),
        })
    }
}

/// The run that a run of this athanor asked for under `key`.
pub(crate) fn called(rows: &impl ScopedRead, key: &str) -> Result<Option<Called>, StoreError> {
    rows.one(CALLED, [("call_key", Value::Text(key))])
}

/// Whether `run` is one of this athanor's and its attempt of `generation`
/// has not ended and is still held at the time of `rows`.
pub(crate) fn holds(
    rows: &impl ScopedRead,
    run: RunId,
    generation: Generation,
) -> Result<bool, StoreError> {
    let (run, now) = (run.to_string(), rows.now().0);
    let open = [
        ("run_id", Value::Text(&run)),
        ("generation", stored(generation.get())),
        ("claim_until", stored(now)),
        ("lease_until", stored(now)),
    ];
    let open: Option<Count> = rows.one(HOLDS, open)?;
    Ok(open.is_some_and(|open| open.0 > 0))
}

/// Where an attempt is, and whether it was shown a credential.
pub(crate) struct Stands {
    pub(crate) state: Attempt,
    pub(crate) holds_credential: bool,
}

impl Record for Stands {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            state: Attempt::from_name(row.text("state")?).ok_or(CORRUPT)?,
            holds_credential: row.integer("holds_credential")? != 0,
        })
    }
}

/// The attempt of `run` of `generation`.
fn of(run: &str, generation: Generation) -> [(&'static str, Value<'_>); 2] {
    [
        ("run_id", Value::Text(run)),
        ("generation", stored(generation.get())),
    ]
}

pub(crate) fn attempt(
    rows: &impl ScopedRead,
    run: RunId,
    generation: Generation,
) -> Result<Stands, StoreError> {
    let run = run.to_string();
    rows.one(ATTEMPT, of(&run, generation))?.ok_or(CORRUPT)
}

pub(crate) fn set_attempt(
    rows: &impl ScopedTx,
    run: RunId,
    generation: Generation,
    state: Attempt,
) -> Result<(), StoreError> {
    let run = run.to_string();
    let [run, generation] = of(&run, generation);
    let state = ("state", Value::Text(state.name()));
    rows.run(SET_ATTEMPT, [state, run, generation]).map(drop)
}

/// The attempt is shown a credential, or is about to be. That is never
/// taken back.
pub(crate) fn holds_credential(
    rows: &impl ScopedTx,
    run: RunId,
    generation: Generation,
) -> Result<(), StoreError> {
    let run = run.to_string();
    rows.run(HOLDS_CREDENTIAL, of(&run, generation)).map(drop)
}

impl Record for Taken {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            held: natural(row, "held")?,
            spent: natural(row, "spent")?,
        })
    }
}

/// Writes what `holder` has of `kind` under `root`, one more than before
/// or so many more.
fn takes(
    rows: &impl ScopedTx,
    root: RunId,
    kind: Kind,
    holder: &str,
    (held, spent): (u64, u64),
) -> Result<(), StoreError> {
    let root = root.to_string();
    let of = [
        ("root_id", Value::Text(&root)),
        ("kind", Value::Text(kind.name())),
        ("held_by", Value::Text(holder)),
    ];
    let Some(had) = rows.one::<_, Taken>(HELD, of)? else {
        let [root, kind, holder] = of;
        let first = [
            root,
            kind,
            holder,
            ("held", stored(held)),
            ("spent", stored(spent)),
        ];
        return rows.run(ADD_HOLD, first).map(drop);
    };
    let [root, kind, holder] = of;
    let now = [
        ("held", stored(had.held + held)),
        ("spent", stored(had.spent + spent)),
        root,
        kind,
        holder,
    ];
    rows.run(SET_HOLD, now).map(drop)
}

fn taken(rows: &impl ScopedRead, root: RunId, kind: Kind) -> Result<Taken, StoreError> {
    let root = root.to_string();
    let of = [
        ("root_id", Value::Text(&root)),
        ("kind", Value::Text(kind.name())),
    ];
    Ok(rows.one(TAKEN, of)?.unwrap_or_default())
}

/// Has `holder` hold one of `kind` of the tree under `root`, until it lets
/// go (`let_go`). False when the tree has no more of it.
pub(crate) fn hold(
    rows: &impl ScopedTx,
    root: RunId,
    kind: Kind,
    holder: &str,
) -> Result<bool, StoreError> {
    let room = budget::hold(kind, taken(rows, root, kind)?).is_some();
    if room {
        takes(rows, root, kind, holder, (1, 1))?;
    }
    Ok(room)
}

/// Has the tree under `root` spend `count` of `kind`. False when it has not
/// so much left, and nothing is spent.
pub(crate) fn spend(
    rows: &impl ScopedTx,
    root: RunId,
    kind: Kind,
    holder: &str,
    count: u64,
) -> Result<bool, StoreError> {
    let room = budget::spend(kind, taken(rows, root, kind)?, count).is_some();
    if room {
        takes(rows, root, kind, holder, (0, count))?;
    }
    Ok(room)
}

/// `holder` holds one of `kind` fewer of the tree under `root`. What it
/// spent stays spent.
pub(crate) fn give_back(
    rows: &impl ScopedTx,
    root: RunId,
    kind: Kind,
    holder: &str,
) -> Result<(), StoreError> {
    let root = root.to_string();
    let of = [
        ("root_id", Value::Text(&root)),
        ("kind", Value::Text(kind.name())),
        ("held_by", Value::Text(holder)),
    ];
    let Some(had) = rows.one::<_, Taken>(HELD, of)? else {
        return Ok(());
    };
    let [root, kind, holder] = of;
    let now = [
        ("held", stored(had.held.saturating_sub(1))),
        ("spent", stored(had.spent)),
        root,
        kind,
        holder,
    ];
    rows.run(SET_HOLD, now).map(drop)
}

/// `holder` holds nothing more of the tree under `root`. What it spent stays
/// spent.
pub(crate) fn let_go(rows: &impl ScopedTx, root: RunId, holder: &str) -> Result<(), StoreError> {
    let root = root.to_string();
    let of = [
        ("root_id", Value::Text(&root)),
        ("held_by", Value::Text(holder)),
    ];
    rows.run(LET_GO, of).map(drop)
}

struct LineRow {
    digest: String,
    state: String,
    card: Option<String>,
    pin: Option<String>,
}

impl Record for LineRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            digest: row.text("digest")?.to_owned(),
            state: row.text("state")?.to_owned(),
            card: optional(row, "card_id")?,
            pin: optional(row, "pin_id")?,
        })
    }
}

struct PinRow {
    ask_no: u64,
    origin: String,
    address: String,
    expires_at: u64,
}

impl Record for PinRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            ask_no: natural(row, "ask_no")?,
            origin: row.text("origin")?.to_owned(),
            address: row.text("address")?.to_owned(),
            expires_at: natural(row, "expires_at")?,
        })
    }
}

/// The pin `id` of `run`, and the origin it goes to.
fn pin(rows: &impl ScopedRead, run: RunId, id: &str) -> Result<Option<(Pin, Url)>, StoreError> {
    let run = run.to_string();
    let named = [("run_id", Value::Text(&run)), ("pin_id", Value::Text(id))];
    let Some(row) = rows.one::<_, PinRow>(PIN, named)? else {
        return Ok(None);
    };
    let url = Url::parse(&row.origin).ok_or(CORRUPT)?;
    let pin = Pin {
        id: id.to_owned(),
        ask_no: row.ask_no,
        scheme: url.scheme.to_owned(),
        host: url.host.clone(),
        address: row.address.parse::<SocketAddr>().map_err(|_| CORRUPT)?,
        expires_at: row.expires_at,
    };
    Ok(Some((pin, url)))
}

/// The origin the pin `id` of `run` goes to.
pub(crate) fn pinned(
    rows: &impl ScopedRead,
    run: RunId,
    id: &str,
) -> Result<Option<Url>, StoreError> {
    Ok(pin(rows, run, id)?.map(|(_, url)| url))
}

/// The call under the number `ask_no` of `run`, if one was decided.
pub(crate) fn line(
    rows: &impl ScopedRead,
    run: RunId,
    ask_no: u64,
) -> Result<Option<Line>, StoreError> {
    let named = run.to_string();
    let numbered = [("run_id", Value::Text(&named)), ("ask_no", stored(ask_no))];
    let Some(row) = rows.one::<_, LineRow>(LINE, numbered)? else {
        return Ok(None);
    };
    let state = match row.state.as_str() {
        "open" => {
            let card = row.card.ok_or(CORRUPT)?;
            Asked::Open(CardId::parse(&card).map_err(|_| CORRUPT)?)
        }
        "yes" => Asked::Answered { allowed: true },
        "no" => Asked::Answered { allowed: false },
        "unanswered" => Asked::Unanswered,
        "allowed" => match row.pin {
            None => Asked::Allowed(None),
            Some(id) => {
                let (pin, _) = pin(rows, run, &id)?.ok_or(CORRUPT)?;
                Asked::Allowed(Some(pin))
            }
        },
        "spent" => Asked::Spent,
        "denied" => Asked::Denied,
        _ => return Err(CORRUPT),
    };
    Ok(Some(Line {
        digest: Digest::parse(&row.digest).map_err(|_| CORRUPT)?,
        state,
    }))
}

/// Whether `run` was let make the call `digest`, and did, and was not refused
/// it since: what the last of its numbers for that call that was answered and
/// is over came to.
pub(crate) fn was_let(
    rows: &impl ScopedRead,
    run: RunId,
    digest: Digest,
) -> Result<bool, StoreError> {
    let (run, digest) = (run.to_string(), digest.to_string());
    let of = [
        ("run_id", Value::Text(&run)),
        ("digest", Value::Text(&digest)),
    ];
    let last = rows.one::<_, LineRow>(LAST_ANSWER, of)?;
    Ok(last.is_some_and(|line| line.state == "spent"))
}

/// Writes down what the number `ask_no` of `run` has come to. A pin it
/// holds is one `pin_to` wrote.
pub(crate) fn decide(
    rows: &impl ScopedTx,
    run: RunId,
    ask_no: u64,
    line: &Line,
) -> Result<(), StoreError> {
    let (named, digest) = (run.to_string(), line.digest.to_string());
    let (state, card, pin) = match &line.state {
        Asked::Open(card) => ("open", Some(card.to_string()), None),
        Asked::Answered { allowed: true } => ("yes", None, None),
        Asked::Answered { allowed: false } => ("no", None, None),
        Asked::Unanswered => ("unanswered", None, None),
        Asked::Allowed(pin) => ("allowed", None, pin.as_ref().map(|pin| pin.id.clone())),
        Asked::Spent => ("spent", None, None),
        Asked::Denied => ("denied", None, None),
    };
    let numbered = [("run_id", Value::Text(&named)), ("ask_no", stored(ask_no))];
    if rows.one::<_, LineRow>(LINE, numbered)?.is_none() {
        let first = [
            ("run_id", Value::Text(&named)),
            ("ask_no", stored(ask_no)),
            ("digest", Value::Text(&digest)),
            ("state", Value::Text(state)),
            ("card_id", text(&card)),
            ("pin_id", text(&pin)),
        ];
        return rows.run(ADD_LINE, first).map(drop);
    }
    let now = [
        ("state", Value::Text(state)),
        ("card_id", text(&card)),
        ("pin_id", text(&pin)),
        ("run_id", Value::Text(&named)),
        ("ask_no", stored(ask_no)),
    ];
    rows.run(SET_LINE, now).map(drop)
}

/// Writes down a pin `run` is given, and the origin of `url`, where it goes.
pub(crate) fn pin_to(
    rows: &impl ScopedTx,
    run: RunId,
    pin: &Pin,
    url: &Url,
) -> Result<(), StoreError> {
    let (run, origin, address) = (run.to_string(), url.origin(), pin.address.to_string());
    let given = [
        ("run_id", Value::Text(&run)),
        ("pin_id", Value::Text(&pin.id)),
        ("ask_no", stored(pin.ask_no)),
        ("origin", Value::Text(&origin)),
        ("address", Value::Text(&address)),
        ("expires_at", stored(pin.expires_at)),
    ];
    rows.run(ADD_PIN, given).map(drop)
}

/// The least number of the calls the home itself numbers: past every one a
/// runner can name.
const OWN_LINES: u64 = json::MAX_SAFE_INTEGER + 1;

/// A number for a call of `run` that no runner made.
pub(crate) fn own_line(rows: &impl ScopedRead, run: RunId) -> Result<u64, StoreError> {
    let run = run.to_string();
    let last = [("run_id", Value::Text(&run)), ("first", stored(OWN_LINES))];
    let last: Option<Count> = rows.one(LAST_LINE, last)?;
    Ok(last.map_or(0, |last| last.0).max(OWN_LINES - 1) + 1)
}

/// Writes down that `run` was told that what it asked for, `digest`, is not done:
/// its person said no, or nothing in time.
pub(crate) fn refused(
    rows: &impl ScopedTx,
    run: RunId,
    digest: Digest,
    is_unanswered: bool,
) -> Result<(), StoreError> {
    let state = if is_unanswered {
        Asked::Unanswered
    } else {
        Asked::Denied
    };
    decide(rows, run, own_line(rows, run)?, &Line { digest, state })
}

/// How often `run` was told that of `digest`.
pub(crate) fn refusals(
    rows: &impl ScopedRead,
    run: RunId,
    digest: Digest,
) -> Result<u64, StoreError> {
    let (run, digest) = (run.to_string(), digest.to_string());
    let of = [
        ("run_id", Value::Text(&run)),
        ("digest", Value::Text(&digest)),
    ];
    let refused: Option<Count> = rows.one(REFUSALS, of)?;
    Ok(refused.map_or(0, |refused| refused.0))
}

/// Every call of this athanor that waits at `card` is answered so. Says whose
/// they were, of those that go on.
pub(crate) fn settle(
    rows: &impl ScopedTx,
    card: CardId,
    answer: CardAnswer,
) -> Result<Vec<RunId>, StoreError> {
    let card = card.to_string();
    let waiting = rows.many(WAITING_AT, [("card_id", Value::Text(&card))]);
    let waiting = waiting.map(named)?;
    let state = match answer {
        CardAnswer::AsksAgain => "yes",
        CardAnswer::No => "no",
        CardAnswer::Nobody => "unanswered",
    };
    let answered = [
        ("state", Value::Text(state)),
        ("card_id", Value::Text(&card)),
    ];
    rows.run(SETTLE, answered)?;
    Ok(waiting)
}

/// The card `run` waits at, if a call of it waits at one.
pub(crate) fn parked(rows: &impl ScopedRead, run: RunId) -> Result<Option<CardId>, StoreError> {
    let run = run.to_string();
    let card: Option<Card> = rows.one(PARKED, [("run_id", Value::Text(&run))])?;
    Ok(card.map(|card| card.0))
}

/// Something that is told of a run: what it said, or a state it went into.
pub(crate) enum Told {
    Said(json::Value),
    State(&'static str, Option<CardId>),
}

/// The states there are, as they are written.
const STATES: [&str; 7] = [
    "running",
    "parked",
    "completed",
    "failed",
    "stopped",
    "lapsed",
    "uncertain",
];

pub(crate) struct ToldOf(pub(crate) Seq, pub(crate) Told);

impl Record for ToldOf {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let told = match (optional(row, "event")?, optional(row, "state")?) {
            (Some(event), None) => Told::Said(json::read(event.as_bytes()).map_err(|_| CORRUPT)?),
            (None, Some(state)) => {
                let state = STATES.into_iter().find(|name| *name == state);
                let card = optional(row, "card_id")?;
                let read = |text: String| id(&text, |text| CardId::parse(text).ok());
                Told::State(state.ok_or(CORRUPT)?, card.map(read).transpose()?)
            }
            _ => return Err(CORRUPT),
        };
        Ok(Self(Seq(natural(row, "seq")?), told))
    }
}

/// The first `most` things there are to tell of `run` after `after`.
pub(crate) fn told_of(
    rows: &impl ScopedRead,
    run: RunId,
    after: Seq,
    most: u64,
) -> Result<Vec<ToldOf>, StoreError> {
    let run = run.to_string();
    let next = [
        ("run_id", Value::Text(&run)),
        ("seq", stored(after.0)),
        ("most", stored(most)),
    ];
    rows.many(TOLD_OF, next)
}

/// Adds one more thing to tell of `run`.
pub(crate) fn tell(rows: &impl ScopedTx, run: RunId, told: &Told) -> Result<(), StoreError> {
    let run = run.to_string();
    let last: Option<Count> = rows.one(LAST_EVENT, [("run_id", Value::Text(&run))])?;
    let (event, state, card) = match told {
        Told::Said(event) => (Some(json::write(event)), None, None),
        Told::State(state, card) => (None, Some(*state), card.map(|card| card.to_string())),
    };
    let next = [
        ("run_id", Value::Text(&run)),
        ("seq", stored(last.map_or(0, |last| last.0) + 1)),
        ("event", text(&event)),
        ("state", state.map_or(Value::Null, Value::Text)),
        ("card_id", text(&card)),
    ];
    rows.run(ADD_EVENT, next).map(drop)
}

impl Record for RunEvent {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            seq: Seq(natural(row, "seq")?),
            event: json::read(row.text("event")?.as_bytes()).map_err(|_| CORRUPT)?,
        })
    }
}

/// The first `most` things `run` said after `after`, in order.
pub(crate) fn events(
    rows: &impl ScopedRead,
    run: RunId,
    after: Seq,
    most: u64,
) -> Result<Vec<RunEvent>, StoreError> {
    let run = run.to_string();
    let next = [
        ("run_id", Value::Text(&run)),
        ("seq", stored(after.0)),
        ("most", stored(most)),
    ];
    rows.many(EVENTS, next)
}

impl Record for Window {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            began: natural(row, "began")?,
            taken: natural(row, "taken")?,
        })
    }
}

/// The window `bucket` of `run` is counted in, if one was opened.
fn window(rows: &impl ScopedRead, run: &str, bucket: &str) -> Result<Option<Window>, StoreError> {
    let named = [
        ("run_id", Value::Text(run)),
        ("bucket", Value::Text(bucket)),
    ];
    rows.one(RATE, named)
}

/// Writes `next` where `bucket` of `run` is counted, in the place of `was`.
fn counts(
    rows: &impl ScopedTx,
    (run, bucket): (&str, &str),
    was: Option<Window>,
    next: Window,
) -> Result<(), StoreError> {
    let counted = [
        ("run_id", Value::Text(run)),
        ("bucket", Value::Text(bucket)),
        ("began", stored(next.began)),
        ("taken", stored(next.taken)),
    ];
    let change = if was.is_some() { SET_RATE } else { ADD_RATE };
    rows.run(change, counted).map(drop)
}

/// One use of `bucket` of the run's rate, in the window `limits` names.
/// False when the window's count is spent.
pub(crate) fn take(
    rows: &impl ScopedTx,
    run: RunId,
    bucket: &str,
    limits: &Limits,
    now: u64,
) -> Result<bool, StoreError> {
    let length = parse_duration(&limits.rate_window);
    let length = length
        .and_then(|ms| u64::try_from(ms).ok())
        .unwrap_or(60_000);
    let run = run.to_string();
    let was = window(rows, &run, bucket)?;
    let open = was.filter(|open| now.saturating_sub(open.began) < length);
    let next = Window {
        began: open.map_or(now, |open| open.began),
        taken: open.map_or(0, |open| open.taken).saturating_add(1),
    };
    counts(rows, (&run, bucket), was, next)?;
    Ok(next.taken <= limits.rate_requests)
}

/// Where the asks of a tree are counted, beside the rates of its root.
const ASKS: &str = "asks";

/// One more ask of the tree under `root`, or for how many milliseconds it may
/// make none.
pub(crate) fn paced(
    rows: &impl ScopedTx,
    root: RunId,
    now: u64,
) -> Result<Result<(), u64>, StoreError> {
    let root = root.to_string();
    let was = window(rows, &root, ASKS)?;
    Ok(match question::paced(was, now) {
        Ok(next) => Ok(counts(rows, (&root, ASKS), was, next)?),
        Err(wait) => Err(wait),
    })
}
