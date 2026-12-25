// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The runs of a home, each with the one attempt it has open, as their rows
//! say.
//!
//! An attempt is a row of the home, found by its run's id before anyone's
//! rows are entered: it says who answers for the run, who holds it and until
//! when, and how it ended. Everything a run was given, asked or returned is
//! a row of its person's athanor, and is read and written there alone.

use std::net::SocketAddr;

use arca::{
    AthanorTx, Change, Changed, HomeTx, Params, Query, Record, Row, ScopedRead, ScopedTx,
    StoreError, Value,
};
use prima::digest::Digest;
use prima::json;
use prima::locus::authority::{Limits, parse_duration};
use prima::locus::host_api::Pin;
use prima::{CardId, EntryRef, PersonId, Refusal, RunId, ScopeSet, Seq, StandingId};

use crate::core::{Asked, Line, Url};
use crate::runs::{EXPIRED, RunEnd, RunEvent, RunState, RunView, UncertainPost};
use crate::tables::{
    ADD_ATTEMPT, ADD_EVENT, ADD_LINE, ADD_PIN, ADD_POST, ADD_RATE, ADD_RUN, ATTEMPT, BY_KEY, CLAIM,
    CLOSE, END, EVENTS, EXITED, HOLDS, LAPSE, LINE, ORPHAN, OUTPUT, OWED, OpusTables, PARKED, PIN,
    POSTS, RATE, RENEW, RUN, SAID, SET_LINE, SET_RATE, SETTLE, TOLD, UNSURE,
};

/// A row that does not read as what was written there.
const CORRUPT: StoreError = StoreError::Corrupt {
    statement: "opus_runs",
};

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
}

/// A column that may hold nothing.
fn optional(row: &Row<'_>, name: &str) -> Result<Option<String>, StoreError> {
    match row.get(name)? {
        Value::Null => Ok(None),
        Value::Text(text) => Ok(Some(text.to_owned())),
        _ => Err(CORRUPT),
    }
}

fn natural(row: &Row<'_>, name: &str) -> Result<u64, StoreError> {
    u64::try_from(row.integer(name)?).map_err(|_| CORRUPT)
}

/// What is stored of a number: every one here is far below the most a row
/// holds.
fn stored(number: u64) -> Value<'static> {
    Value::Integer(i64::try_from(number).unwrap_or(i64::MAX))
}

fn text(value: &Option<String>) -> Value<'_> {
    value.as_deref().map_or(Value::Null, Value::Text)
}

/// A run's attempt.
pub(crate) struct Attempt {
    /// The opening that gave it out.
    pub(crate) opening: String,
    /// Who answers for the run, and the standing it was started by, if it
    /// was started by one.
    pub(crate) person: PersonId,
    pub(crate) standing: Option<StandingId>,
    /// Counted from 1.
    pub(crate) fence: u64,
    /// The runner that attached, whose calls alone are the attempt's.
    pub(crate) runner: Option<String>,
    /// Until when a runner may still claim it, and, once one has, until
    /// when it is its runner's without a renewal. Both are the store's
    /// time, in Unix milliseconds.
    pub(crate) claim_until: u64,
    pub(crate) lease_until: u64,
    pub(crate) ended: bool,
    /// The outcome its runner closed it with, and whether that close was
    /// answered as one too large.
    pub(crate) closed: Option<(Digest, bool)>,
}

impl Attempt {
    /// Whether nobody holds it any more at `now`.
    pub(crate) fn lapsed(&self, now: u64) -> bool {
        lapsed(
            self.runner.is_some(),
            self.claim_until,
            self.lease_until,
            now,
        )
    }
}

/// Whether nobody holds an attempt any more at `now`: no runner claimed it
/// by the time it had, or the one that did has not renewed by its lease's
/// end.
fn lapsed(claimed: bool, claim_until: u64, lease_until: u64, now: u64) -> bool {
    now >= if claimed { lease_until } else { claim_until }
}

impl Record for Attempt {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let standing = optional(row, "standing_id")?;
        let standing = standing.map(|id| StandingId::parse(&id).map_err(|_| CORRUPT));
        let digest = optional(row, "closed_digest")?;
        let digest = digest.map(|digest| Digest::parse(&digest).map_err(|_| CORRUPT));
        let too_large = optional(row, "closed_answer")?.as_deref() == Some("too_large");
        Ok(Self {
            opening: row.text("opening")?.to_owned(),
            person: PersonId::parse(row.text("person_id")?).map_err(|_| CORRUPT)?,
            standing: standing.transpose()?,
            fence: natural(row, "fence")?,
            runner: optional(row, "runner")?,
            claim_until: natural(row, "claim_until")?,
            lease_until: natural(row, "lease_until")?,
            ended: optional(row, "ended")?.is_some(),
            closed: digest.transpose()?.map(|digest| (digest, too_large)),
        })
    }
}

struct Count(u64);

impl Record for Count {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        natural(row, "n").map(Self)
    }
}

struct Named(RunId);

impl Record for Named {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let id = RunId::parse(row.text("run_id")?);
        id.map(Self).map_err(|_| CORRUPT)
    }
}

impl Record for UncertainPost {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            op: row.text("op")?.to_owned(),
            key: row.text("post_key")?.to_owned(),
        })
    }
}

/// The attempt of `run`, whoever's the run is.
pub(crate) fn attempt(home: &impl HomeRows, run: RunId) -> Result<Option<Attempt>, StoreError> {
    let run = run.to_string();
    home.one(ATTEMPT, [("run_id", Value::Text(&run))])
}

/// Gives out the first attempt of a new run, which a runner may claim
/// until `claim_until`.
pub(crate) fn assign(
    home: &impl HomeRows,
    run: RunId,
    opening: &str,
    (person, standing): (PersonId, Option<StandingId>),
    claim_until: u64,
) -> Result<(), StoreError> {
    let (run, person) = (run.to_string(), person.to_string());
    let standing = standing.map(|standing| standing.to_string());
    let attempt = [
        ("run_id", Value::Text(&run)),
        ("opening", Value::Text(opening)),
        ("person_id", Value::Text(&person)),
        ("standing_id", text(&standing)),
        ("fence", Value::Integer(1)),
        ("runner", Value::Null),
        ("claim_until", stored(claim_until)),
        ("lease_until", Value::Integer(0)),
        ("ended", Value::Null),
        ("refusal", Value::Null),
        ("closed_digest", Value::Null),
        ("closed_answer", Value::Null),
        ("kill_owed", Value::Integer(0)),
    ];
    home.run(ADD_ATTEMPT, attempt).map(drop)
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

/// How an end is written: its name, and why, for one that failed.
fn written(end: &RunEnd) -> Result<(&'static str, Option<String>), StoreError> {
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

fn failed(why: &Refusal) -> Result<String, StoreError> {
    serde_json::to_string(why).map_err(|_| StoreError::Internal)
}

/// Ends the run, unless it has ended: the first end stands. `kill` says
/// that its worker service is still to be told. True when this ended it.
/// What a completed run returned is written by whoever holds its rows
/// (`returned`).
pub(crate) fn end(
    home: &impl HomeRows,
    run: RunId,
    end: &RunEnd,
    kill: bool,
) -> Result<bool, StoreError> {
    let run = run.to_string();
    let (ended, refusal) = written(end)?;
    let ending = [
        ("ended", Value::Text(ended)),
        ("refusal", text(&refusal)),
        ("kill_owed", Value::Integer(i64::from(kill))),
        ("run_id", Value::Text(&run)),
    ];
    Ok(home.run(END, ending)?.0 > 0)
}

/// Writes down the close of the run's attempt, so that the same close asked
/// again after a lost answer is answered the same.
pub(crate) fn close(
    home: &impl HomeRows,
    run: RunId,
    outcome: Digest,
    too_large: bool,
) -> Result<(), StoreError> {
    let (run, outcome) = (run.to_string(), outcome.to_string());
    let answer = if too_large { "too_large" } else { "posted" };
    let closed = [
        ("closed_digest", Value::Text(&outcome)),
        ("closed_answer", Value::Text(answer)),
        ("run_id", Value::Text(&run)),
    ];
    home.run(CLOSE, closed).map(drop)
}

/// Ends the run whose attempt at `fence` the runner `runner` held, or had
/// been given, when it exited. True when this ended it.
pub(crate) fn exited(
    home: &impl HomeRows,
    run: RunId,
    fence: u64,
    runner: &str,
    why: &Refusal,
) -> Result<bool, StoreError> {
    let (run, why) = (run.to_string(), failed(why)?);
    let exited = [
        ("refusal", Value::Text(&why)),
        ("run_id", Value::Text(&run)),
        ("fence", stored(fence)),
        ("runner", Value::Text(runner)),
    ];
    Ok(home.run(EXITED, exited)?.0 > 0)
}

/// Ends every attempt nobody holds any more at `now`: no runner claimed it
/// in time, or the one that did let its lease run out. Says how many.
pub(crate) fn lapse(home: &impl HomeRows, now: u64, why: &Refusal) -> Result<u64, StoreError> {
    let why = failed(why)?;
    let lapsed = [
        ("refusal", Value::Text(&why)),
        ("claim_until", stored(now)),
        ("lease_until", stored(now)),
    ];
    Ok(home.run(LAPSE, lapsed)?.0)
}

/// Ends every attempt an opening other than `opening` left open.
pub(crate) fn orphan(
    home: &impl HomeRows,
    opening: &str,
    why: &Refusal,
) -> Result<u64, StoreError> {
    let why = failed(why)?;
    let orphaned = [
        ("refusal", Value::Text(&why)),
        ("opening", Value::Text(opening)),
    ];
    Ok(home.run(ORPHAN, orphaned)?.0)
}

/// The runs whose worker service is still to be told to end them.
pub(crate) fn owed(home: &impl HomeRows) -> Result<Vec<RunId>, StoreError> {
    let owed: Vec<Named> = home.many(OWED, ())?;
    Ok(owed.into_iter().map(|run| run.0).collect())
}

/// The worker service of `run` was told.
pub(crate) fn told(home: &impl HomeRows, run: RunId) -> Result<(), StoreError> {
    let run = run.to_string();
    home.run(TOLD, [("run_id", Value::Text(&run))]).map(drop)
}

/// Writes down a post of `run` whose effect nobody knows, once.
pub(crate) fn unsure(
    home: &impl HomeRows,
    run: RunId,
    post: &UncertainPost,
) -> Result<(), StoreError> {
    let run = run.to_string();
    let known: Vec<UncertainPost> = home.many(POSTS, [("run_id", Value::Text(&run))])?;
    if known.contains(post) {
        return Ok(());
    }
    let next = [
        ("run_id", Value::Text(&run)),
        ("n", stored(known.len() as u64 + 1)),
        ("op", Value::Text(&post.op)),
        ("post_key", Value::Text(&post.key)),
    ];
    home.run(ADD_POST, next).map(drop)
}

/// A run as its athanor's rows have it.
pub(crate) struct Run {
    /// What it runs, at its version.
    pub(crate) entry: EntryRef,
    pub(crate) function: String,
    /// How it ended, if it has.
    pub(crate) end: Option<RunEnd>,
    /// Whether a runner claimed its attempt, and the attempt's two
    /// deadlines.
    held: (bool, u64, u64),
}

impl Record for Run {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let read = |text: String| serde_json::from_str::<Refusal>(&text).map_err(|_| CORRUPT);
        let end = match optional(row, "ended")?.as_deref() {
            None => None,
            Some("completed") => {
                let output = optional(row, "output")?.ok_or(CORRUPT)?;
                let output = json::read(output.as_bytes()).map_err(|_| CORRUPT)?;
                Some(RunEnd::Completed(output))
            }
            Some("failed") => {
                let why = optional(row, "refusal")?.ok_or(CORRUPT)?;
                Some(RunEnd::Failed(read(why)?))
            }
            Some("stopped") => Some(RunEnd::Stopped),
            Some("lapsed") => Some(RunEnd::Lapsed),
            Some("uncertain") => Some(RunEnd::Uncertain),
            Some(_) => return Err(CORRUPT),
        };
        Ok(Self {
            entry: EntryRef::parse(row.text("entry")?).map_err(|_| CORRUPT)?,
            function: row.text("function")?.to_owned(),
            end,
            held: (
                optional(row, "runner")?.is_some(),
                natural(row, "claim_until")?,
                natural(row, "lease_until")?,
            ),
        })
    }
}

/// The run `id`, when it is one of the athanor of `rows`.
pub(crate) fn run(rows: &impl ScopedRead, id: RunId) -> Result<Option<Run>, StoreError> {
    let id = id.to_string();
    rows.one(RUN, [("run_id", Value::Text(&id))])
}

struct Card(CardId);

impl Record for Card {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let card = optional(row, "card_id")?.ok_or(CORRUPT)?;
        CardId::parse(&card).map(Self).map_err(|_| CORRUPT)
    }
}

/// The run as its person sees it at the time of `rows`, or none of this
/// athanor's. A run whose attempt nobody holds any more is seen ended so,
/// whether or not anything has written that down yet.
pub(crate) fn view(rows: &impl ScopedRead, id: RunId) -> Result<Option<RunView>, StoreError> {
    let Some(run) = run(rows, id)? else {
        return Ok(None);
    };
    let named = id.to_string();
    let named = [("run_id", Value::Text(&named))];
    let (claimed, claim_until, lease_until) = run.held;
    let state = match run.end {
        Some(end) => RunState::Ended(end),
        None if lapsed(claimed, claim_until, lease_until, rows.now().0) => {
            RunState::Ended(RunEnd::Failed(EXPIRED))
        }
        // It waits at the card one of its calls waits at, if one does.
        None => match rows.one::<_, Card>(PARKED, named)? {
            Some(card) => RunState::Parked(card.0),
            None => RunState::Running,
        },
    };
    Ok(Some(RunView {
        id,
        entry: run.entry,
        function: run.function,
        state,
        read_scopes: ScopeSet::from_iter([rows.scope()]),
        uncertain_posts: rows.many(UNSURE, named)?,
    }))
}

/// Writes the row of a new run, with the key it was asked for under.
pub(crate) fn admit(
    rows: &impl ScopedTx,
    id: RunId,
    entry: &EntryRef,
    function: &str,
    key: Option<String>,
) -> Result<(), StoreError> {
    let (id, entry) = (id.to_string(), entry.to_string());
    let run = [
        ("run_id", Value::Text(&id)),
        ("entry", Value::Text(&entry)),
        ("function", Value::Text(function)),
        ("call_key", text(&key)),
        ("output", Value::Null),
    ];
    rows.run(ADD_RUN, run).map(drop)
}

/// The run of this athanor that was asked for under `key`.
pub(crate) fn by_key(rows: &impl ScopedRead, key: &str) -> Result<Option<RunId>, StoreError> {
    let found: Option<Named> = rows.one(BY_KEY, [("call_key", Value::Text(key))])?;
    Ok(found.map(|run| run.0))
}

/// Whether `run` is one of this athanor's and its attempt at `fence` has
/// not ended and is still held at the time of `rows`.
pub(crate) fn holds(rows: &impl ScopedRead, run: RunId, fence: u64) -> Result<bool, StoreError> {
    let (run, now) = (run.to_string(), rows.now().0);
    let open = [
        ("run_id", Value::Text(&run)),
        ("fence", stored(fence)),
        ("claim_until", stored(now)),
        ("lease_until", stored(now)),
    ];
    let open: Option<Count> = rows.one(HOLDS, open)?;
    Ok(open.is_some_and(|open| open.0 > 0))
}

/// What the run's function returned.
pub(crate) fn returned(
    rows: &impl ScopedTx,
    run: RunId,
    output: &json::Value,
) -> Result<(), StoreError> {
    let (run, output) = (run.to_string(), json::write(output));
    let returned = [
        ("output", Value::Text(&output)),
        ("run_id", Value::Text(&run)),
    ];
    rows.run(OUTPUT, returned).map(drop)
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
    url: String,
    address: String,
    expires_at: u64,
}

impl Record for PinRow {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            ask_no: natural(row, "ask_no")?,
            url: row.text("url")?.to_owned(),
            address: row.text("address")?.to_owned(),
            expires_at: natural(row, "expires_at")?,
        })
    }
}

/// The pin `id` of `run`, and where it goes.
fn pin(rows: &impl ScopedRead, run: RunId, id: &str) -> Result<Option<(Pin, Url)>, StoreError> {
    let run = run.to_string();
    let named = [("run_id", Value::Text(&run)), ("pin_id", Value::Text(id))];
    let Some(row) = rows.one::<_, PinRow>(PIN, named)? else {
        return Ok(None);
    };
    let url = Url::parse(&row.url).ok_or(CORRUPT)?;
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

/// Where the pin `id` of `run` goes.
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

/// Writes down a pin `run` is given, and where it goes.
pub(crate) fn pin_to(
    rows: &impl ScopedTx,
    run: RunId,
    pin: &Pin,
    url: &Url,
) -> Result<(), StoreError> {
    let (run, url, address) = (run.to_string(), url.form(), pin.address.to_string());
    let given = [
        ("run_id", Value::Text(&run)),
        ("pin_id", Value::Text(&pin.id)),
        ("ask_no", stored(pin.ask_no)),
        ("url", Value::Text(&url)),
        ("address", Value::Text(&address)),
        ("expires_at", stored(pin.expires_at)),
    ];
    rows.run(ADD_PIN, given).map(drop)
}

/// Every call of this athanor that waits at `card` is answered so. Says how
/// many were.
pub(crate) fn settle(rows: &impl ScopedTx, card: CardId, allowed: bool) -> Result<u64, StoreError> {
    let card = card.to_string();
    let answered = [
        ("state", Value::Text(if allowed { "yes" } else { "no" })),
        ("card_id", Value::Text(&card)),
    ];
    Ok(rows.run(SETTLE, answered)?.0)
}

impl Record for RunEvent {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            seq: Seq(natural(row, "seq")?),
            event: json::read(row.text("event")?.as_bytes()).map_err(|_| CORRUPT)?,
        })
    }
}

/// What `run` said after `after`, in order.
pub(crate) fn events(
    rows: &impl ScopedRead,
    run: RunId,
    after: Seq,
) -> Result<Vec<RunEvent>, StoreError> {
    let run = run.to_string();
    rows.many(
        EVENTS,
        [("run_id", Value::Text(&run)), ("seq", stored(after.0))],
    )
}

/// How many things `run` has said.
pub(crate) fn said(rows: &impl ScopedRead, run: RunId) -> Result<u64, StoreError> {
    let run = run.to_string();
    let said: Option<Count> = rows.one(SAID, [("run_id", Value::Text(&run))])?;
    Ok(said.map_or(0, |said| said.0))
}

/// Adds `event` to what `run` said, as its `seq`th.
pub(crate) fn say(
    rows: &impl ScopedTx,
    run: RunId,
    seq: u64,
    event: &json::Value,
) -> Result<(), StoreError> {
    let (run, event) = (run.to_string(), json::write(event));
    let next = [
        ("run_id", Value::Text(&run)),
        ("seq", stored(seq)),
        ("event", Value::Text(&event)),
    ];
    rows.run(ADD_EVENT, next).map(drop)
}

struct Window {
    began: u64,
    taken: u64,
}

impl Record for Window {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            began: natural(row, "began")?,
            taken: natural(row, "taken")?,
        })
    }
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
    let window = parse_duration(&limits.rate_window);
    let window = window
        .and_then(|ms| u64::try_from(ms).ok())
        .unwrap_or(60_000);
    let run = run.to_string();
    let named = [
        ("run_id", Value::Text(&run)),
        ("bucket", Value::Text(bucket)),
    ];
    let Some(open) = rows.one::<_, Window>(RATE, named)? else {
        let first = [
            ("run_id", Value::Text(&run)),
            ("bucket", Value::Text(bucket)),
            ("began", stored(now)),
            ("taken", Value::Integer(1)),
        ];
        rows.run(ADD_RATE, first)?;
        return Ok(limits.rate_requests >= 1);
    };
    let (began, taken) = if now.saturating_sub(open.began) >= window {
        (now, 1)
    } else {
        (open.began, open.taken.saturating_add(1))
    };
    let counted = [
        ("began", stored(began)),
        ("taken", stored(taken)),
        ("run_id", Value::Text(&run)),
        ("bucket", Value::Text(bucket)),
    ];
    rows.run(SET_RATE, counted)?;
    Ok(taken <= limits.rate_requests)
}
