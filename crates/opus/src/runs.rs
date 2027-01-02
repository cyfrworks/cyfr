// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Runs: one started thing, and what became of it.

use std::sync::Arc;
use std::time::Duration;

use arca::{
    AthanorTx, Consumer, ConsumerSpec, Delivered, Head, Lane, OutboxRecord, Reaction, RecordKind,
    ScopedRead, ScopedTx, Store, WriteTx,
};
use compendium::{Moved, Runnable};
use prima::digest::Digest;
use prima::json::{self, MAX_DEPTH, Members, Value, object};
use prima::locus::authority::{Authority, parse_duration};
use prima::locus::envelope::MAX_BODY_BYTES;
use prima::locus::worker::{
    self, Assignment, AttemptKeys, Dispatched, MAX_LIBRARIES, Reagent, Start, Token,
    seal_attempt_keys,
};
use prima::{
    CardId, Class, EntryRef, Generation, PersonId, Reason, Refusal, Revision, RunId, ScopeId,
    ScopeSet, Seq, StandingId, ThreadId,
};
use sanctum::{
    Admitted, CARD_SETTLED, CardAnswer, CardSettled, Entered, Execution, Repeat, Sanctum,
};
use serde_json::json;

use crate::core::run::{Closed, Event};
use crate::locus::{Killed, UNAVAILABLE, attempt_id, authority, execution_id, now_ms, random};
use crate::ops::{RunStart, RunStop};
use crate::tables::{CURSORS, GIVEN_UP, OpusTables};
use crate::{LocusEndpoint, Opus, core, feeds, kept, rows, schedules};

/// Rises when a run is started.
pub const RUN_STARTED: Head = Head::new("opus.run.started");
/// Rises when a run says something more.
pub const RUN_EVENTS: Head = Head::new("opus.run.events");
/// Rises when a run ends.
pub const RUN_ENDED: Head = Head::of(RUN_ENDS);
/// Owed when a run ends, in its athanor's scope.
pub const RUN_ENDS: RecordKind = sanctum::RUN_ENDED;
pub use sanctum::RunEnded;

/// How long a worker service has to claim an attempt it was given.
pub(crate) const CLAIM_MS: u64 = 30_000;
/// How long an attempt is its runner's between two renewals.
pub(crate) const LEASE_MS: u64 = 180_000;
/// How long a run may wait at cards beside the time its manifest gives it, all
/// of its waits together: as long as the longest run may work, so that the two
/// are the hour of the turn that waits for it. The time it waits is none of its
/// own (`Assignment::deadline`).
pub(crate) const AT_CARDS_MS: u64 = 30 * 60 * 1_000;
/// How often Opus looks for attempts nobody holds any more.
const TEND_EVERY: Duration = Duration::from_secs(1);
/// How many ends that only the home's own list says are written down in one
/// commit.
const WRITTEN_AT_ONCE: usize = 64;
/// How often a change that a run begins with is made at most, where each time
/// before was refused for its time, and how long after that.
const TIMES: u32 = 5;
const AGAIN_AFTER: Duration = Duration::from_millis(100);
/// How long a close that is asked again is answered as it was.
const KEPT_MS: u64 = 10 * 60 * 1_000;

pub(crate) const EXPIRED: Refusal = Refusal::new(
    Class::Timeout,
    Reason::new("attempt_expired"),
    "The part of CYFR that ran this stopped responding.",
);
const OPENING_GONE: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("opening_gone"),
    "CYFR was restarted while this was running.",
);

pub(crate) const NOT_FOUND: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("run_not_found"),
    "There is no such run here.",
);
const NOT_ARGUMENTS: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("input_not_object"),
    "Give a function its arguments by name.",
);
pub(crate) const UNASSIGNABLE: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("run_unassignable"),
    "This couldn't be started.",
);
pub(crate) const RUNNER_EXITED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("runner_exited"),
    "The part of CYFR that ran this stopped before it was finished.",
);
pub(crate) const RUN_TOO_LARGE: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("run_memory_exceeded"),
    "This needed more memory than a run can have.",
);
pub(crate) const MEMORY_RAN_OUT: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("memory_ran_out"),
    "CYFR ran out of memory while this was running. Try again when less is running.",
);
pub(crate) const MEMORY_LIMIT_MET: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("memory_limit_met"),
    "This ran out of memory. It may need more than a run can have, or too much was running at \
     once.",
);
pub(crate) const INPUT_TOO_LARGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("input_too_large"),
    "This is too much input for a run.",
);
/// The most bytes a run's input spans as its worker service is sent it. The
/// signed assignment and the keys beside it fit in what is left.
pub(crate) const MAX_INPUT_BYTES: usize = MAX_BODY_BYTES - 64 * 1024;
pub(crate) const UNDELIVERABLE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("reagent_too_large"),
    "This reagent is too large to run.",
);
pub(crate) const REFUSED_BY_LOCUS: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("locus_refused"),
    "Nothing can run right now. Try again in a moment.",
);

/// What runs a run: Locus, or a test's script.
#[derive(Clone)]
pub(crate) enum Engine {
    Locus,
    #[cfg(feature = "testkit")]
    Scripted(crate::testkit::Scripted),
}

/// Where a run is.
#[derive(Debug, Clone, PartialEq)]
pub enum RunState {
    /// It was given out, and nothing runs it yet.
    Admitted,
    Running,
    /// It waits for its person at this card.
    Parked(CardId),
    Ended(RunEnd),
}

/// What a run came of. It is for whoever looks back, and is no right.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Origin {
    /// Its person asked for it, in a session of theirs or through their Aqua.
    Interactive,
    /// A turn that a chat of theirs began did.
    Programmatic,
    Schedule,
    Webhook,
    Feed,
}

impl Origin {
    pub const fn name(self) -> &'static str {
        match self {
            Self::Interactive => "interactive",
            Self::Programmatic => "programmatic",
            Self::Schedule => "schedule",
            Self::Webhook => "webhook",
            Self::Feed => "feed",
        }
    }

    /// Whether anyone is there to answer what a run of it asks. Of a person
    /// who began one themselves, or whose chat did, nothing here can say that
    /// they went away: what it asks waits its five minutes.
    pub(crate) const fn is_watched(self) -> bool {
        match self {
            Self::Interactive | Self::Programmatic => true,
            Self::Schedule | Self::Webhook | Self::Feed => false,
        }
    }

    pub(crate) fn from_name(name: &str) -> Option<Self> {
        let all = [
            Self::Interactive,
            Self::Programmatic,
            Self::Schedule,
            Self::Webhook,
            Self::Feed,
        ];
        all.into_iter().find(|origin| origin.name() == name)
    }
}

/// How a run ended.
#[derive(Debug, Clone, PartialEq)]
pub enum RunEnd {
    /// Its function returned this.
    Completed(Value),
    Failed(Refusal),
    /// Its person, or the turn it was for, ended it.
    Stopped,
    /// It stopped at a question nobody was watching.
    Lapsed,
    /// It may have done what it was asked. Nobody asks again.
    Uncertain,
}

impl RunEnd {
    /// What its function returned, or why whoever asked for it has nothing.
    pub fn returned(self) -> Result<Value, Refusal> {
        const STOPPED: Refusal = Refusal::new(
            Class::Cancelled,
            Reason::new("run_stopped"),
            "This was stopped before it was finished.",
        );
        const LAPSED: Refusal = Refusal::new(
            Class::Cancelled,
            Reason::new("run_lapsed"),
            "Nobody was there to allow this.",
        );
        const NOT_KNOWN: Refusal = Refusal::new(
            Class::Uncertain,
            Reason::new("run_uncertain"),
            "It isn't known how this ended.",
        );
        match self {
            Self::Completed(returned) => Ok(returned),
            Self::Failed(why) => Err(why),
            Self::Stopped => Err(STOPPED),
            Self::Lapsed => Err(LAPSED),
            Self::Uncertain => Err(NOT_KNOWN),
        }
    }
}

/// Why a run has nothing to show whose person did not allow what it asked last.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NotAllowed {
    /// They said no.
    Denied,
    /// They did not answer in time, or could not be asked any more.
    Unanswered,
}

impl NotAllowed {
    /// As the call's own row has it.
    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Denied => "no",
            Self::Unanswered => "unanswered",
        }
    }

    pub(crate) fn from_name(name: &str) -> Option<Self> {
        let both = [Self::Denied, Self::Unanswered];
        both.into_iter().find(|it| it.name() == name)
    }
}

/// Which case a function that returns a `result` returned.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Answered {
    Ok,
    /// Its own word that it did not do what it was asked.
    Err,
}

impl Answered {
    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Ok => "ok",
            Self::Err => "err",
        }
    }

    pub(crate) fn from_name(name: &str) -> Option<Self> {
        [Self::Ok, Self::Err]
            .into_iter()
            .find(|it| it.name() == name)
    }

    /// The case `returned` is, of a function whose functions document says it
    /// `returns` this type. A `result` crosses as its case alone, or as an
    /// object of what the case holds under its name. What any other type
    /// returns is no case, though it reads the same.
    pub(crate) fn of(returned: &Value, returns: &Value) -> Option<Self> {
        returns.get("result")?;
        if let Value::Text(case) = returned {
            return Self::from_name(case);
        }
        let (case, _) = returned.as_object()?.iter().next()?;
        Self::from_name(case)
    }
}

/// A run as its person sees it.
#[derive(Debug, Clone, PartialEq)]
pub struct RunView {
    pub id: RunId,
    /// At the version it ran.
    pub entry: EntryRef,
    pub function: String,
    /// What its person had changed of its entry's defaults as it began, as
    /// JSON.
    pub changes: Option<String>,
    pub state: RunState,
    /// Which case it returned, of one that completed and returns a `result`.
    pub answered: Option<Answered>,
    pub origin: Origin,
    /// What of its person's started it while they were away.
    pub standing: Option<StandingId>,
    /// The thread of the turn it was started in, or the run that asked for it
    /// was.
    pub thread: Option<ThreadId>,
    /// The run that asked for it.
    pub parent: Option<RunId>,
    /// Everything it drew on.
    pub read_scopes: ScopeSet,
    /// In Unix milliseconds.
    pub started_at: u64,
    pub ended_at: Option<u64>,
    /// The posts it made whose effect nobody knows. They stay with the run
    /// however it ended: an outcome says what the function returned, and
    /// not that everything it asked for is known to have happened or not.
    pub uncertain_posts: Vec<UncertainPost>,
}

/// One post of a run whose effect is not known: the request may have gone
/// out, and nobody asks again.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UncertainPost {
    /// What was posted: `fetch` for a request, or the host call's name.
    pub op: String,
    /// The post's own id: a request's call id or its pin's, a call's nonce.
    pub key: String,
}

/// One thing a run said while it ran.
#[derive(Debug, Clone, PartialEq)]
pub struct RunEvent {
    pub seq: Seq,
    pub event: Value,
}

pub struct Runs<'o> {
    pub(crate) opus: &'o Opus,
}

impl Runs<'_> {
    /// Starts a run. It is on its way once this answers, and its row holds
    /// the key it was asked for under.
    pub async fn start(&self, op: Admitted<RunStart>) -> Result<RunId, Refusal> {
        match &self.opus.engine {
            Engine::Locus => self.opus.admit(op).await,
            #[cfg(feature = "testkit")]
            Engine::Scripted(script) => script.start(self.opus.sanctum.store(), op).await,
        }
    }

    /// The run this very call started when it was first made, by the key its
    /// row holds. Nothing is started.
    pub async fn started(&self, op: Repeat<RunStart>) -> Result<RunId, Refusal> {
        match &self.opus.engine {
            Engine::Locus => {
                let found = self.opus.sanctum.store().read(move |tx| {
                    let rows = op.read(tx)?;
                    let found = rows::by_key(&rows, &keyed(op.person(), op.key().key()))?;
                    found.ok_or(Repeat::<RunStart>::unanswerable())
                });
                found.await
            }
            #[cfg(feature = "testkit")]
            Engine::Scripted(script) => script.started_by(self.opus.sanctum.store(), op).await,
        }
    }

    /// The run, or none of this scope's.
    pub fn get(&self, rows: &impl ScopedRead, id: RunId) -> Result<Option<RunView>, Refusal> {
        match &self.opus.engine {
            Engine::Locus => Ok(rows::view(rows, id)?),
            #[cfg(feature = "testkit")]
            Engine::Scripted(script) => Ok(script.of(rows.scope(), id)),
        }
    }

    /// The default that `id`'s person had changed as it began, by name, where
    /// each credential it could use goes to the host of that alone. None where
    /// one goes anywhere else: which it lacked is not known then. Nor of a run
    /// whose entry was made anew since.
    pub fn moved(&self, rows: &impl ScopedRead, id: RunId) -> Result<Option<String>, Refusal> {
        let run = match &self.opus.engine {
            Engine::Locus => rows::run(rows, id)?.filter(|run| run.changes.is_some()),
            #[cfg(feature = "testkit")]
            Engine::Scripted(_) => None,
        };
        let Some(run) = run else {
            return Ok(None);
        };
        let runnable = match run.runnable(&self.opus.compendium.entries(), rows) {
            Ok(runnable) => runnable,
            Err(why) if undecided(&why) => return Err(why),
            Err(_) => return Ok(None),
        };
        let by_it = |moved: &Moved| {
            let mut needs = runnable.needs.iter();
            needs.all(|need| need.hosts == [&*moved.host] && moved.needs.contains(&need.name))
        };
        let mut moved = runnable.moved.iter();
        let moved = moved.find(|it| !it.needs.is_empty() && by_it(it));
        Ok(moved.map(|it| it.default.clone()))
    }

    /// Why `id`, which ended and returned nothing it was asked for, was not
    /// allowed what it asked last. None where that is not why.
    pub fn not_allowed(
        &self,
        rows: &impl ScopedRead,
        id: RunId,
    ) -> Result<Option<NotAllowed>, Refusal> {
        match &self.opus.engine {
            Engine::Locus => Ok(rows::not_allowed(rows, id)?),
            #[cfg(feature = "testkit")]
            Engine::Scripted(script) => Ok(script.not_allowed(id)),
        }
    }

    /// What it said after `after`, in order.
    pub fn events(
        &self,
        rows: &impl ScopedRead,
        id: RunId,
        after: Seq,
    ) -> Result<Vec<RunEvent>, Refusal> {
        match &self.opus.engine {
            Engine::Locus => {
                rows::run(rows, id)?.ok_or(NOT_FOUND)?;
                Ok(rows::events(rows, id, after, crate::host::MAX_EVENTS)?)
            }
            // A scripted run says nothing.
            #[cfg(feature = "testkit")]
            Engine::Scripted(script) => {
                let known = script.of(rows.scope(), id);
                known.map(|_| Vec::new()).ok_or(NOT_FOUND)
            }
        }
    }

    /// Ends a run in the transaction of whatever it was for. A run that has
    /// ended stays as it did. Its worker service is told once `tx` has
    /// committed: nothing leaves the home for a stop that did not.
    pub fn end(&self, tx: &AthanorTx<'_, '_>, id: RunId) -> Result<(), Refusal> {
        match &self.opus.engine {
            Engine::Locus => settle(tx, id, &RunEnd::Stopped, Ending::HERE).map(drop),
            #[cfg(feature = "testkit")]
            Engine::Scripted(script) => {
                if script.of(tx.scope(), id).is_some() {
                    script.ends(id, RunEnd::Stopped);
                }
                Ok(())
            }
        }
    }

    /// Stops a run and everything it asked for. How it had ended, if it had.
    pub async fn stop(&self, op: Admitted<RunStop>) -> Result<Stopped, Refusal> {
        let id = op.args().run;
        let stopped = self.opus.sanctum.store().write(Lane::Control, {
            let opus = self.opus.clone();
            move |tx| {
                let rows = tx.athanor(&op.enter(tx)?);
                let runs = opus.runs();
                let before = runs.get(&rows, id)?.ok_or(NOT_FOUND)?;
                // Whether it had ended, and how, is read of it either way.
                for scope in before.read_scopes.iter() {
                    op.drew_on(*scope);
                }
                if let RunState::Ended(_) = before.state {
                    return Ok(Stopped::Ended(before.state, before.answered));
                }
                runs.end(&rows, id)?;
                Ok(Stopped::Stopped)
            }
        });
        stopped.await
    }

    /// Ends the last run `person` asked for under `key`, their own text for
    /// it, if one was started, as `end` does: for whoever asked, and ends what
    /// it was for before it was answered which run that is. A start that has not committed by then is
    /// refused by whatever ended.
    pub fn end_by_key(
        &self,
        tx: &AthanorTx<'_, '_>,
        person: PersonId,
        key: &str,
    ) -> Result<(), Refusal> {
        let found = match &self.opus.engine {
            Engine::Locus => rows::last_given(tx, &keyed(person, key))?,
            #[cfg(feature = "testkit")]
            Engine::Scripted(script) => script.last_given(tx.scope(), person, key),
        };
        found.map_or(Ok(()), |run| self.end(tx, run))
    }

    /// Tells every run of the athanor of `tx` that waits at `card` that it
    /// ended, in the transaction that heard of it. The call that waited is made
    /// again, and decided then, or it was answered no, or by nobody.
    pub fn card_settled(
        &self,
        tx: &AthanorTx<'_, '_>,
        card: CardId,
        answer: CardAnswer,
    ) -> Result<(), Refusal> {
        if !matches!(self.opus.engine, Engine::Locus) {
            return Ok(());
        }
        for run in rows::settle(tx, card, answer)? {
            let next = match rows::parked(tx, run)? {
                Some(other) => rows::Told::State("parked", Some(other)),
                None => rows::Told::State("running", None),
            };
            rows::tell(tx, run, &next)?;
            tx.signal(RUN_EVENTS);
        }
        Ok(())
    }
}

/// What became of a run that was to be stopped.
#[derive(Debug, Clone, PartialEq)]
pub enum Stopped {
    Stopped,
    /// It had ended by itself, so, and had returned this case.
    Ended(RunState, Option<Answered>),
}

/// Tells the runs that wait at a card what its person answered. What they
/// are told and this consumer's place are one commit.
pub(crate) struct Settled(pub(crate) Opus);

impl Consumer for Settled {
    type Domain = OpusTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "opus.card",
        subscribes: &[CARD_SETTLED],
        cursors: CURSORS,
        parked: GIVEN_UP,
        undone: "A run was not told how the card it waited at was answered.",
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let Self(opus) = self;
        let settled: CardSettled = record.read()?;
        if let Entered::Athanor(grant) = opus.sanctum.reactions().enter(tx, record)? {
            let rows = tx.athanor(&grant);
            opus.runs()
                .card_settled(&rows, settled.card, settled.answer())?;
        }
        Ok(Reaction::Done)
    }
}

/// The key a run was asked for under, as its row holds it.
fn keyed(person: PersonId, key: &str) -> String {
    format!("{person}/{key}")
}

/// The document a runner calls a function of `runnable` with: the function,
/// its arguments, and the version's defaults as its person has them, where it
/// has any.
pub(crate) fn call_document(runnable: &Runnable, function: &str, arguments: &Value) -> String {
    let mut document = Members::from([
        ("function".to_owned(), function.into()),
        ("args".to_owned(), arguments.clone()),
    ]);
    if !runnable.defaults.is_empty() {
        let defaults = Value::Object(runnable.defaults.clone());
        document.insert("defaults".to_owned(), defaults);
    }
    json::write(&Value::Object(document))
}

/// A run, as whoever has its person's rows asks for it.
pub(crate) struct NewRun<'a> {
    pub(crate) person: PersonId,
    /// What started it, and answers for it beside its person for as long as
    /// it runs.
    pub(crate) standing: Option<StandingId>,
    /// The thread of the turn it is started in.
    pub(crate) thread: Option<ThreadId>,
    pub(crate) origin: Origin,
    pub(crate) entry: &'a EntryRef,
    pub(crate) function: &'a str,
    /// The function's arguments by name.
    pub(crate) input: &'a Value,
    /// Everything that was written from: the run may be told any of it there.
    pub(crate) drew_on: &'a ScopeSet,
    /// The key it was asked for under.
    pub(crate) key: Option<String>,
}

/// A run that is written down and not given out yet (`Opus::give_out`).
#[must_use]
pub(crate) struct Begun {
    pub(crate) id: RunId,
    scope: ScopeId,
    person: PersonId,
    runnable: Runnable,
    input: String,
}

/// An attempt as it is given out: to the worker service, or to the runner of
/// the run that asked for it.
pub(crate) struct Given<'a> {
    /// The Locus that runs it.
    pub(crate) endpoint: &'a LocusEndpoint,
    pub(crate) id: RunId,
    pub(crate) scope: ScopeId,
    pub(crate) person: PersonId,
    pub(crate) runnable: &'a Runnable,
    /// The document its runner calls its function with.
    pub(crate) input: &'a str,
    /// The start of the worker service that runs it.
    pub(crate) boot: &'a str,
    /// The run that asked for it, and the one its whole tree is counted
    /// against.
    pub(crate) parent: Option<RunId>,
    pub(crate) root: RunId,
    /// Each entry from the root's to its own, without its version.
    pub(crate) chain: &'a [String],
    pub(crate) deadline: u64,
}

/// What is handed over with an attempt.
pub(crate) struct Assigned {
    pub(crate) token: Token,
    pub(crate) attempt: worker::Attempt,
    pub(crate) keys: AttemptKeys,
}

/// By when a run that begins now, and has `timeout_ms` for its work, is over.
pub(crate) fn over_by(timeout_ms: u64) -> u64 {
    now_ms() + timeout_ms + AT_CARDS_MS
}

/// How long a runner has for a run of `runnable`.
pub(crate) fn timeout_ms(runnable: &Runnable) -> Result<u64, Refusal> {
    let timeout = parse_duration(&runnable.limits.timeout);
    let timeout = timeout.and_then(|ms| u64::try_from(ms).ok());
    timeout.ok_or(UNASSIGNABLE)
}

/// What ended a run, as whoever ends it knows it.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Ending {
    pub(crate) closed: Closed,
    /// Whether its worker service is still to be told.
    pub(crate) kill: bool,
    /// Which case it returned, of one that did.
    pub(crate) answered: Option<Answered>,
}

impl Ending {
    /// It was ended here, and its worker service does not know.
    pub(crate) const HERE: Self = Self {
        closed: Closed::Lost,
        kill: true,
        answered: None,
    };
    /// It was never given out, or whatever ran it is gone.
    pub(crate) const GONE: Self = Self {
        closed: Closed::Exited,
        kill: false,
        answered: None,
    };
}

/// Ends `run` in its athanor's rows, with every run it asked for, and lets
/// go of all they held. The first end of each stands, one that only the
/// home's own list has too: false when it had ended.
pub(crate) fn settle(
    rows: &AthanorTx<'_, '_>,
    run: RunId,
    end: &RunEnd,
    how: Ending,
) -> Result<bool, Refusal> {
    let Some(of) = rows::run(rows, run)? else {
        return Ok(false);
    };
    let kept_until = rows.now().0 + KEPT_MS;
    let mut any = false;
    for id in core::run::close(&rows::tree(rows, of.root)?, run) {
        let is_it = id == run;
        // What it asked for runs where it does, and ends there with it.
        let (end, how) = if is_it {
            (end, how)
        } else {
            let how = Ending {
                kill: false,
                ..Ending::HERE
            };
            (&RunEnd::Stopped, how)
        };
        let first = rows::first_end(rows, id)?;
        writes(rows, id, first.as_ref().unwrap_or(end), how)?;
        let leaves = rows::Leaves {
            written: true,
            kill: how.kill,
            kept_until,
        };
        if first.is_some() {
            rows::written(rows, id)?;
        } else {
            rows::end_live(rows, id, end, &leaves)?;
        }
        rows::let_go(rows, of.root, &id.to_string())?;
        any |= is_it && first.is_none();
    }
    if run == of.root {
        kept::ended(rows, run)?;
    }
    Ok(any)
}

/// Writes down in its athanor how `run` ended and its attempt closed. The end
/// is owed to whoever waits for it by the one write that has the run's row
/// say so, and by nothing else: it is owed once, whoever comes to it.
fn writes(rows: &AthanorTx<'_, '_>, run: RunId, end: &RunEnd, how: Ending) -> Result<(), Refusal> {
    if rows::end(rows, run, end, how.answered)? {
        let (state, _) = rows::spelled(end)?;
        rows::tell(rows, run, &rows::Told::State(state, None))?;
        schedules::ended(rows, run, end)?;
        feeds::ended(rows, run, end)?;
        let attempt = rows::attempt(rows, run, Generation::FIRST)?;
        // One that closed stays as it did.
        if let Some(closed) = attempt.state.step(Event::Close(how.closed)) {
            rows::set_attempt(rows, run, Generation::FIRST, closed)?;
        }
        rows.emit(OutboxRecord {
            kind: RUN_ENDS,
            source_id: run.to_string(),
            source_revision: Revision(1),
            payload: json!(RunEnded { run }),
        })?;
    }
    Ok(())
}

/// Ends `run` with nobody's rows entered: whoever answers for it is let in
/// for this alone, as its attempt's own. Of a person the home lets in no
/// more nothing is entered, and the home's own list says how it ended until
/// they are (`written_down`).
pub(crate) fn settle_anywhere(
    sanctum: &Sanctum,
    tx: &WriteTx<'_>,
    run: RunId,
    end: &RunEnd,
    how: Ending,
) -> Result<bool, Refusal> {
    let home = tx.home::<OpusTables>();
    let live = rows::live(&home, run)?.filter(|live| !live.ended);
    let Some(live) = live else {
        return Ok(false);
    };
    rows::settling(&home, run)?;
    let attempt = live.generation;
    // What it was started by may act no more, or its person's account was
    // closed since, and that is no reason to leave it open: ending it takes
    // away and gives nothing.
    match sanctum.looks_after(tx, live.person, Execution::Run { run, attempt }) {
        Ok(grant) => settle(&tx.athanor(&grant), run, end, how),
        Err(why) if undecided(&why) => Err(why),
        Err(_) => {
            let leaves = rows::Leaves {
                written: false,
                kill: how.kill,
                kept_until: tx.now().0 + KEPT_MS,
            };
            let first = rows::end_live(&home, run, end, &leaves)?;
            home.signal(RUN_ENDED);
            Ok(first)
        }
    }
}

/// Writes down some of the ends of this athanor's runs that only the home's
/// own list says, now that its person is let in again. What such a run asked
/// for ends with it, as it does with any. True where there are more: a
/// transaction has its time, and there may be any number of them.
pub(crate) fn written_down(rows: &AthanorTx<'_, '_>) -> Result<bool, Refusal> {
    let ended = rows::unwritten(rows, WRITTEN_AT_ONCE + 1)?;
    for (run, end) in ended.iter().take(WRITTEN_AT_ONCE) {
        settle(rows, *run, end, Ending::HERE)?;
    }
    Ok(ended.len() > WRITTEN_AT_ONCE)
}

/// What `f` does in a transaction of the writer, which does it again where that
/// was refused for its time: it was undone, and a machine that stood still for
/// a moment is no reason why a run cannot be. Whoever asked for the run is told
/// that once, and the same by the same key for good.
pub(crate) async fn insists<T: Send + 'static>(
    store: &Store,
    f: impl Fn(&WriteTx<'_>) -> Result<T, Refusal> + Send + Sync + 'static,
) -> Result<T, Refusal> {
    let f = Arc::new(f);
    let mut times = 1;
    loop {
        let f = f.clone();
        match store.write(Lane::Normal, move |tx| f(tx)).await {
            Err(why) if arca::ran_over(&why) && times < TIMES => times += 1,
            done => return done,
        }
        tokio::time::sleep(AGAIN_AFTER).await;
    }
}

/// Whether a refusal says the home could not decide, and not that it
/// decided against.
pub(crate) fn undecided(why: &Refusal) -> bool {
    use Class::{Cancelled, Corrupt, Internal, NotOwner, Timeout, Unavailable};
    matches!(
        why.class,
        Cancelled | Corrupt | Internal | NotOwner | Timeout | Unavailable
    )
}

impl Opus {
    /// Admits a run in one transaction, and starts it once that commits.
    async fn admit(&self, op: Admitted<RunStart>) -> Result<RunId, Refusal> {
        self.loci.run_somewhere()?;
        let opus = self.clone();
        let begun = insists(self.sanctum.store(), move |tx| {
            let rows = tx.athanor(&op.enter(tx)?);
            let (args, drew_on) = (op.args(), op.read_scopes(tx)?);
            // Whether it is run at all says something of the entry.
            let entry = opus.compendium.entries().drew_on(&rows, &args.entry)?;
            entry.iter().for_each(|scope| op.drew_on(*scope));
            opus.begin(
                &rows,
                NewRun {
                    person: op.person(),
                    standing: op.standing(),
                    thread: op.place(tx)?.map(|place| place.thread()),
                    origin: match op.standing() {
                        Some(_) => Origin::Programmatic,
                        None => Origin::Interactive,
                    },
                    entry: &args.entry,
                    function: &args.function,
                    input: args.input.value(),
                    drew_on: &drew_on,
                    key: op.key().map(|key| keyed(key.person(), key.key())),
                },
            )
        });
        let begun = begun.await?;
        let id = begun.id;
        self.give_out(begun).await?;
        Ok(id)
    }

    /// Writes down a run and its first attempt, in the transaction of
    /// whatever asks for it. Whoever does gives it out once that has
    /// committed, and not before.
    pub(crate) fn begin(
        &self,
        rows: &AthanorTx<'_, '_>,
        new: NewRun<'_>,
    ) -> Result<Begun, Refusal> {
        self.loci.run_somewhere()?;
        // Of someone who was let in no more for a while, some of what ended
        // meanwhile is written down with anything new.
        written_down(rows)?;
        if new.input.as_object().is_none() {
            return Err(NOT_ARGUMENTS);
        }
        let runnable = self.compendium.entries().runnable(rows, new.entry)?;
        let bytes = usize::try_from(runnable.artifact.size);
        if !bytes.is_ok_and(crate::host::deliverable) {
            return Err(UNDELIVERABLE);
        }
        // The document it is given in is around it.
        if new.input.depth() >= MAX_DEPTH {
            return Err(INPUT_TOO_LARGE);
        }
        let input = call_document(&runnable, new.function, new.input);
        if json::write(&Value::from(input.as_str())).len() > MAX_INPUT_BYTES {
            return Err(INPUT_TOO_LARGE);
        }
        let id = RunId::mint(now_ms(), random()?);
        // Whatever its person has of their own is theirs to give it. What it
        // starts with says what that was written from, and what it is given
        // may say anything that whoever asks for it had read.
        let mut read_scopes = runnable.sources.clone();
        read_scopes.absorb(new.drew_on);
        read_scopes.insert(rows.scope());
        rows::admit(
            rows,
            &rows::Admits {
                id,
                entry: &runnable.entry,
                manifest: runnable.code.manifest,
                artifact: runnable.artifact.digest,
                most_output: runnable.limits.max_response_size,
                changes: runnable.changes.as_deref(),
                function: new.function,
                input: new.input,
                origin: new.origin,
                person: new.person,
                standing: new.standing,
                thread: new.thread,
                under: None,
                key: new.key,
                called: None,
                read_scopes: &read_scopes,
                opening: &self.sanctum.store().activation().to_string(),
                claim_until: rows.now().0 + CLAIM_MS,
            },
        )?;
        rows.signal(RUN_STARTED);
        Ok(Begun {
            id,
            scope: rows.scope(),
            person: new.person,
            input,
            runnable,
        })
    }

    /// Gives a run that is written down to the worker service. What it is
    /// refused for is how it ends.
    pub(crate) async fn give_out(&self, begun: Begun) -> Result<(), Refusal> {
        let id = begun.id;
        let Err(end) = self.dispatch(begun).await else {
            return Ok(());
        };
        // Whoever waits for it is told it ended, as of any other end.
        let sanctum = self.sanctum.clone();
        let ended = insists(self.sanctum.store(), move |tx| {
            settle_anywhere(&sanctum, tx, id, &end, Ending::GONE).map(drop)
        });
        ended.await
    }

    /// The first attempt of a run, signed, with the keys its runner calls
    /// back with. Nothing is sent and nothing written.
    pub(crate) fn assign(&self, given: &Given<'_>) -> Result<Assigned, Refusal> {
        let endpoint = given.endpoint;
        let store = self.sanctum.store();
        let (home, runnable) = (store.home(), given.runnable);
        let fence = Generation::FIRST.get();
        let attempt = worker::Attempt {
            athanor_id: format!("{home}/{}", given.scope),
            execution_id: execution_id(home, given.id),
            attempt: attempt_id(home, given.id, fence),
            fence,
            generation: store.generation().get(),
            service: endpoint.service.clone(),
        };
        let authority = Authority {
            node: Some(runnable.entry.unversioned().to_string()),
            limits: runnable.limits.clone(),
            egress: runnable.egress.clone(),
        };
        let line = authority::Line {
            chain: given.chain,
            manifest: &runnable.code.manifest.to_string(),
            // What a tree takes is counted against its root.
            budget: &format!("bgt_{}", given.root),
        };
        let now = now_ms();
        let needs = runnable.needs.iter().map(|need| need.name.clone());
        let assignment = Assignment {
            attempt: attempt.clone(),
            boot: given.boot.to_owned(),
            member: store.activation().to_string(),
            issued_at: now,
            claim_by: now + CLAIM_MS,
            parent_execution_id: given.parent.map(|parent| execution_id(home, parent)),
            root_execution_id: execution_id(home, given.root),
            step: None,
            actor: object([
                ("authenticated", Value::Bool(true)),
                ("user_id", given.person.to_string().as_str().into()),
            ]),
            authority: authority::write(&authority, &line).map_err(|_| UNASSIGNABLE)?,
            reagent: Reagent {
                reference: runnable.entry.to_string(),
                digest: runnable.artifact.digest,
                declared_needs: needs.collect(),
                activation_digest: None,
                // Whatever holds more is refused by its runner, which says so.
                libraries: runnable.libraries.min(MAX_LIBRARIES),
            },
            input_digest: Digest::of(given.input.as_bytes()),
            timeout_ms: timeout_ms(runnable)?,
            deadline: given.deadline,
            lease_until: now + LEASE_MS,
        };
        let root = &endpoint.root;
        let token = assignment.sign(&root.assign_key());
        Ok(Assigned {
            token: token.map_err(|_| UNASSIGNABLE)?,
            keys: root.attempt_keys(&attempt).map_err(|_| UNASSIGNABLE)?,
            attempt,
        })
    }

    /// Gives the run's attempt to the worker service.
    async fn dispatch(&self, begun: Begun) -> Result<(), RunEnd> {
        let Begun {
            id,
            scope,
            person,
            runnable,
            input,
        } = begun;
        let failed = |why: Refusal| RunEnd::Failed(why);
        let ScopeId::Athanor(athanor) = scope else {
            return Err(failed(UNASSIGNABLE));
        };
        let locus = self.loci.runs_at(athanor).await.map_err(failed)?;
        let endpoint = locus.endpoint().map_err(failed)?;
        // Nobody waits for a Locus with a run that was stopped meanwhile.
        let runtime = tokio::select! {
            biased;
            runtime = locus.runtime_to_begin() => runtime.map_err(failed)?,
            () = self.is_over(id) => return Ok(()),
        };
        let deadline = over_by(timeout_ms(&runnable).map_err(failed)?);
        // Whatever it was for may have ended meanwhile, and it with that.
        let given_out = insists(self.sanctum.store(), move |tx| {
            let home = tx.home::<OpusTables>();
            let live = rows::live(&home, id)?;
            let goes = live.is_some_and(|live| !live.ended);
            if goes {
                rows::give_out(&home, id, deadline, tx.now().0 + CLAIM_MS)?;
            }
            Ok::<_, Refusal>(goes)
        });
        if !given_out.await.map_err(failed)? {
            return Ok(());
        }
        let given = Given {
            endpoint,
            id,
            scope,
            person,
            runnable: &runnable,
            input: &input,
            boot: &runtime.boot,
            parent: None,
            root: id,
            chain: &[runnable.entry.unversioned().to_string()],
            deadline,
        };
        let assigned = self.assign(&given).map_err(failed)?;
        let unassignable = |_| failed(UNASSIGNABLE);
        let worker = endpoint.root.worker_key(&endpoint.service);
        let seal = worker.map_err(unassignable)?.dispatch_seal();
        let iv = random().map_err(failed)?;
        let sealed_keys = seal_attempt_keys(&seal, &assigned.attempt, &assigned.keys, &iv);
        let start = Start {
            assignment: assigned.token,
            sealed_keys: sealed_keys.map_err(unassignable)?,
            input,
        };
        match runtime.start(&start).await {
            Some(Dispatched::Done) => Ok(()),
            Some(Dispatched::Refused(_)) => Err(failed(REFUSED_BY_LOCUS)),
            // It may be running, and nobody asks twice.
            Some(Dispatched::Lost) => Err(RunEnd::Uncertain),
            // The home is off that Locus by now, which was asked nothing.
            None => Err(failed(UNAVAILABLE)),
        }
    }

    /// Ready once `run` has ended. Of one that cannot be read nothing is said.
    async fn is_over(&self, run: RunId) {
        let store = self.sanctum.store();
        let mut ended = store.signal(RUN_ENDED);
        loop {
            ended.mark_unchanged();
            let live = store.read(move |tx| rows::live(&tx.home::<OpusTables>(), run));
            if live
                .await
                .is_ok_and(|live| live.is_none_or(|live| live.ended))
            {
                return;
            }
            if ended.changed().await.is_err() {
                return std::future::pending().await;
            }
        }
    }

    /// Ends every attempt an earlier opening gave out and left open. It only
    /// takes away, and a home whose disk is nearly full opens all the same.
    pub(crate) async fn orphans(&self) -> Result<(), Refusal> {
        let store = self.sanctum.store();
        loop {
            let (sanctum, opening) = (self.sanctum.clone(), store.activation().to_string());
            let left = store.write(Lane::Control, move |tx| {
                let left = rows::orphaned(&tx.home::<OpusTables>(), &opening)?;
                for run in &left {
                    let end = RunEnd::Failed(OPENING_GONE);
                    settle_anywhere(&sanctum, tx, *run, &end, Ending::HERE)?;
                }
                Ok::<_, Refusal>(!left.is_empty())
            });
            if !left.await? {
                return Ok(());
            }
        }
    }

    /// Ends each attempt nobody holds any more, and tells the worker
    /// service to end each run that was ended here: every time an end has
    /// committed, and every so often, until `token` is cancelled.
    pub(crate) fn upkeep(&self) -> prima::task::Work {
        let opus = self.clone();
        Box::new(move |token| {
            let opus = opus.clone();
            let mut ended = opus.sanctum.store().signal(RUN_ENDED);
            Box::pin(async move {
                let mut unreached = None;
                loop {
                    tend(&opus, &mut unreached).await;
                    tokio::select! {
                        () = token.cancelled() => return prima::task::Exit::Done,
                        () = tokio::time::sleep(TEND_EVERY) => {}
                        changed = ended.changed() => {
                            if changed.is_err() {
                                return prima::task::Exit::Done;
                            }
                        }
                    }
                }
            })
        })
    }
}

/// One round of upkeep. An attempt past its time is ended in a transaction
/// of the writer, and a worker service is told of an end only after the
/// transaction that made it has committed: what is read as owed here is
/// committed. An end stays owed until the service says it runs the run no
/// more, and is asked for again at the next round. All of it only takes
/// away, and is done though the disk is nearly full.
///
/// `unreached` is the run whose kill the service last said nothing to. A
/// round ends there, so that a service that is gone costs one wait a round,
/// and the next round begins after it, so that a run whose kill is never
/// answered keeps no other waiting.
async fn tend(opus: &Opus, unreached: &mut Option<RunId>) {
    let store = opus.sanctum.store();
    let (sanctum, waiting) = (opus.sanctum.clone(), opus.unsaid.runs());
    let looked = store.write(Lane::Control, move |tx| {
        let home = tx.home::<OpusTables>();
        for run in rows::lapsing(&home, tx.now().0)? {
            let end = RunEnd::Failed(EXPIRED);
            settle_anywhere(&sanctum, tx, run, &end, Ending::HERE)?;
        }
        rows::forget(&home, tx.now().0)?;
        let mut over = Vec::new();
        for run in waiting {
            if rows::live(&home, run)?.is_none_or(|live| live.ended) {
                over.push(run);
            }
        }
        Ok::<_, Refusal>((rows::owed(&home)?, over))
    });
    // A process that no longer holds the home tells nobody anything.
    let Ok((mut owed, over)) = looked.await else {
        return;
    };
    // What a run was about to say is nobody's once it has ended.
    for run in over {
        opus.unsaid.forget(run);
    }
    if owed.is_empty() {
        return;
    }
    // They are in the order of their ids.
    let after = unreached.take();
    let first = after.map_or(0, |after| owed.partition_point(|it| it.run <= after));
    let first = first % owed.len();
    owed.rotate_left(first);
    let home = store.home();
    let mut told = Vec::new();
    let opening = store.activation().to_string();
    for rows::Owed {
        run,
        athanor,
        opening: of,
    } in owed
    {
        let killed = match opus.loci.runs_now(athanor) {
            Some(locus) => locus.kill(&execution_id(home, run)).await,
            // What a node had of an earlier opening ended with what the home
            // was known by there.
            None if of != opening => Killed::Ended,
            None => Killed::Owed,
        };
        match killed {
            Killed::Ended => told.push(run),
            // It is owed still, and asked for again at the next round. The
            // next is asked for all the same: one the service never ends
            // keeps no other waiting.
            Killed::Owed => {}
            // A service that says nothing may not be there for the next
            // either: the next is the first to be asked for next time.
            Killed::Unreached => {
                *unreached = Some(run);
                break;
            }
        }
    }
    if told.is_empty() {
        return;
    }
    let told = store.write(Lane::Control, move |tx| {
        let home = tx.home::<OpusTables>();
        for run in told {
            rows::told(&home, run)?;
        }
        Ok::<_, Refusal>(())
    });
    drop(told.await);
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use arca::Store;
    use compendium::testkit::FakeBuilds;
    use compendium::{Compendium, Shipped};
    use prima::{Catalog, StandingId, TurnId};
    use sanctum::testing::{
        AllowGate, Fences, NoQuota, Outside, Parts, Rights, athanor_of, channel, people, person,
    };
    use sanctum::{Caller, Execution, Place, RawCall, TurnClaim};

    use super::*;
    use crate::ops::{
        RunGet, RunGetAnswer, RunGetArgs, RunHandlers, RunList, RunListAnswer, RunListArgs,
        RunStartArgs,
    };
    use crate::testkit::Hosts;
    use crate::testkit::locus::runtime::Runtime;
    use crate::testkit::locus::worker::{SERVICE, root};
    use crate::{LocusClient, LocusEndpoint};

    /// Locus is told the same (`authority_wire.json`), and ends a runner that
    /// does not keep its run's time by it.
    #[test]
    fn a_run_waits_at_cards_for_as_long_as_locus_is_told() {
        let vectors = prima::testkit::vectors("authority_wire");
        assert_eq!(vectors.section("at_cards_ms"), AT_CARDS_MS);
    }

    /// The thread of the turn.
    fn thread() -> ThreadId {
        ThreadId::mint(1, [1; 10])
    }

    struct Turned<S> {
        opus: Opus,
        sanctum: Arc<Sanctum>,
        rights: Rights,
        /// A step of the turn, by the standing it goes on.
        step: S,
    }

    /// A home whose first person holds the shipped entries, and has a turn
    /// under way that was asked beside a shared thread.
    async fn with_a_turn() -> Turned<impl Fn(Option<StandingId>) -> Caller> {
        let (me, fences) = (people().seated[0], Fences::default());
        let (turn, fence) = (TurnId::mint(1, [1; 10]), Generation::FIRST);
        let going = Execution::Turn { turn, fence };
        fences.open(me, going);
        fences.acts_at(me, going, Place::new(thread(), Some(people().thread)));
        let parts = Parts {
            catalog: crate::ops::declare(Catalog::default()),
            entries: Arc::new(compendium::ports::Facts),
            fences: Arc::new(fences),
            ..Parts::default()
        };
        let parts = parts.with_domains(&[compendium::DOMAIN, crate::DOMAIN]);
        let gate = AllowGate::default();
        let rights = gate.rights.clone();
        let sanctum = Arc::new(gate.sanctum(parts));
        let (builds, quota) = (Arc::new(FakeBuilds::default()), Arc::new(NoQuota));
        let compendium = Compendium::new(
            sanctum.clone(),
            builds,
            Arc::new(Outside::default()),
            quota,
            Vec::new(),
        );
        let compendium = Arc::new(compendium);
        let shipped = Shipped::all(&compendium::testkit::seed_folder()).unwrap();
        let filled = compendium::testkit::fill(&compendium, athanor_of(me), &shipped);
        filled.await.unwrap();
        // Nothing listens there, so that each run ends as it is started. Its
        // row stays.
        let endpoint = LocusEndpoint {
            dial: Arc::new(Runtime::nowhere()),
            service: SERVICE.to_owned(),
            root: root(),
            builds: None,
            backends: None,
        };
        let opus = Hosts::default().opus(sanctum.clone(), compendium, endpoint);
        let step = move |standing| Caller::Turn(TurnClaim::new(turn, fence, me, standing));
        Turned {
            opus,
            sanctum,
            rights,
            step,
        }
    }

    #[tokio::test]
    async fn a_run_is_answered_for_by_the_standing_that_began_whatever_asked_for_it() {
        let Turned {
            opus,
            sanctum,
            step,
            ..
        } = with_a_turn().await;
        let (me, store) = (people().seated[0], sanctum.store().clone());
        let chat = StandingId::mint(1, [1; 10]);
        for (caller, began) in [
            (person(me), None),
            (channel(chat, me), Some(chat)),
            (step(None), None),
            (step(Some(chat)), Some(chat)),
        ] {
            let run = starts(&opus, &sanctum, &caller, "{}").await;
            let kept = store.write(Lane::Normal, move |tx| {
                rows::live(&tx.home::<OpusTables>(), run)
            });
            let kept = kept.await.unwrap().unwrap();
            assert_eq!((kept.person, kept.standing), (me, began));
        }
    }

    /// A run of `caller`'s that is called with `input`.
    async fn starts(opus: &Opus, sanctum: &Sanctum, caller: &Caller, input: &str) -> RunId {
        let args = RunStartArgs {
            entry: EntryRef::parse("r:local.http").unwrap(),
            function: "api#fetch".to_owned(),
            input: json::Document::parse(input).unwrap(),
        };
        let call = RawCall::of(&args).unwrap();
        let call = sanctum.gate().admit::<RunStart>(caller, call).await;
        opus.runs().start(call.unwrap()).await.unwrap()
    }

    /// What `caller` is told `run` was called with, among the others and by
    /// its id, and the thread it came of.
    async fn told(
        opus: &Opus,
        sanctum: &Sanctum,
        caller: &Caller,
        run: RunId,
    ) -> (Option<String>, Option<String>, Option<ThreadId>) {
        let all = RunListArgs {
            before: None,
            named: None,
            open: None,
        };
        let list = RawCall::of(&all).unwrap();
        let list = sanctum.gate().admit::<RunList>(caller, list).await;
        let RunListAnswer::Runs { runs, .. } =
            RunHandlers::list(opus, list.unwrap()).await.unwrap();
        let get = RawCall::of(&RunGetArgs { run, from: None }).unwrap();
        let get = sanctum.gate().admit::<RunGet>(caller, get).await;
        let RunGetAnswer::Run {
            run: got, input, ..
        } = RunHandlers::get(opus, get.unwrap()).await.unwrap();
        let listed = runs.into_iter().find(|it| it.run == run).unwrap();
        assert_eq!((&listed.input, listed.thread), (&got.input, got.thread));
        (listed.input, input, got.thread)
    }

    #[tokio::test]
    async fn what_a_run_was_called_with_is_told_to_its_person_and_to_no_turn() {
        let Turned {
            opus,
            sanctum,
            step,
            ..
        } = with_a_turn().await;
        let me = person(people().seated[0]);
        let short = r#"{"url":"https://a.example/"}"#.to_owned();
        let long = json!({ "text": "é".repeat(5_000) }).to_string();
        for given in [&short, &long] {
            let run = starts(&opus, &sanctum, &me, given).await;
            let (listed, whole, thread) = told(&opus, &sanctum, &me, run).await;
            let (listed, whole) = (listed.unwrap(), whole.unwrap());
            assert_eq!(thread, None);
            if given == &short {
                assert_eq!((&listed, &whole), (given, given));
            } else {
                // What goes on says so, and none is cut within a character.
                assert_eq!(listed.chars().count(), 200);
                assert!((4_090..=4_096).contains(&whole.len()), "{}", whole.len());
                for cut in [listed, whole] {
                    assert!(given.starts_with(cut.strip_suffix('…').unwrap()), "{cut}");
                }
            }
            let turn = told(&opus, &sanctum, &step(None), run).await;
            assert_eq!(turn, (None, None, None));
        }
    }

    /// A page says that there is more: whoever is told that has read what the next
    /// run had.
    #[tokio::test]
    async fn whoever_is_told_that_there_are_more_runs_has_read_what_the_next_had() {
        let Turned { opus, sanctum, .. } = with_a_turn().await;
        let (me, lent) = (people().seated[0], ScopeId::Shared(people().thread));
        let of = opus.clone();
        let begun = sanctum.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me)));
            let (entry, input) = (EntryRef::parse("r:local.http").unwrap(), json::read(b"{}"));
            let (input, drew_on) = (input.unwrap(), ScopeSet::new());
            let begins = |_| {
                let new = NewRun {
                    person: me,
                    standing: None,
                    thread: None,
                    origin: Origin::Interactive,
                    entry: &entry,
                    function: "api#fetch",
                    input: &input,
                    drew_on: &drew_on,
                    key: None,
                };
                of.begin(&rows, new).map(|begun| begun.id)
            };
            (0..=50).map(begins).collect::<Result<Vec<_>, _>>()
        });
        let runs = begun.await.unwrap();
        let lists = async || {
            let (caller, opus) = (person(me), opus.clone());
            let all = RunListArgs {
                before: None,
                named: None,
                open: None,
            };
            let listed = sanctum.gate().answer::<RunList>(
                &caller,
                RawCall::of(&all).unwrap(),
                |call| Box::pin(async move { RunHandlers::list(&opus, call).await }),
                sanctum::unrepeatable,
            );
            listed.await.unwrap()
        };
        let clean = lists().await;
        assert!(!clean.read.contains(&lent));
        assert!(clean.answer.get().contains("\"next\""));
        // The last, which no more than that it is there is told of.
        let last = runs.into_iter().min().unwrap();
        assert!(!clean.answer.get().contains(&last.to_string()));
        let reads = sanctum.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me)));
            let all = ScopeSet::from_iter([rows.scope(), lent]);
            rows::reads(&rows, &rows::run(&rows, last)?.unwrap(), &all)
        });
        reads.await.unwrap();
        assert!(lists().await.read.contains(&lent));
    }

    /// A turn that was asked beside a shared thread calls a run with what
    /// others said there. When its person's seat is gone, the run says which
    /// thread of theirs it came of, and nothing of what was said.
    #[tokio::test]
    async fn a_run_of_a_turn_keeps_nothing_of_what_it_was_called_with() {
        let Turned {
            opus,
            sanctum,
            rights,
            step,
        } = with_a_turn().await;
        let me = people().seated[0];
        let said = r#"{"messages":["they said it among themselves"]}"#;
        let run = starts(&opus, &sanctum, &step(None), said).await;
        let its = (None, None, Some(thread()));
        assert_eq!(told(&opus, &sanctum, &person(me), run).await, its);
        rights.unseat(me, people().thread);
        assert_eq!(told(&opus, &sanctum, &person(me), run).await, its);
        let kept = sanctum.store().write(Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor_of(me));
            Ok::<_, Refusal>(rows::input(&tx.athanor(&grant), run)?)
        });
        assert_eq!(kept.await.unwrap(), None);
    }

    /// What a test's worker service answers a kill.
    #[derive(Clone, Copy)]
    enum Kill {
        Done,
        /// No runner of its boot holds or held the run.
        NotHeld,
        /// It did not read what it was asked.
        Unread,
        /// The word of a run it does not hold, at another status than that is
        /// said at.
        Disowned,
        /// Nothing that says.
        Lost,
        /// It says that nobody can say.
        Drops,
        /// Nothing is said for as long as the home waits.
        Stalls,
    }

    impl Kill {
        async fn says(self) -> Option<(u16, String)> {
            use prima::locus::envelope::{write_error, write_ok};
            let refused = |status, why| (status, write_error(why, &json::Members::default()));
            Some(match self {
                Self::Done => (200, write_ok(&Value::Bool(true))),
                Self::NotHeld => refused(200, "not_found"),
                Self::Unread => refused(400, "malformed"),
                Self::Disowned => refused(500, "not_found"),
                Self::Lost => refused(503, "unavailable"),
                Self::Drops => return None,
                Self::Stalls => std::future::pending().await,
            })
        }
    }

    /// A worker service that answers each kill as the test last said, and
    /// keeps what it was asked: the callback, and the run.
    struct Service {
        runtime: Runtime,
        asked: Arc<std::sync::Mutex<Vec<[String; 2]>>>,
        /// What it answers a kill.
        kill: Arc<std::sync::Mutex<Kill>>,
        /// The run whose kill it answers otherwise, and how.
        stuck: Arc<std::sync::Mutex<Option<(String, Kill)>>>,
    }

    impl Service {
        fn serve() -> Self {
            let asked = Arc::new(std::sync::Mutex::new(Vec::new()));
            let kill = Arc::new(std::sync::Mutex::new(Kill::Done));
            let stuck = Arc::new(std::sync::Mutex::new(None::<(String, Kill)>));
            let (keeps, says, sticks) = (asked.clone(), kill.clone(), stuck.clone());
            let runtime = Runtime::new(move |asked| {
                let run = asked.args.get("execution_id").and_then(Value::as_text);
                let run = run.unwrap_or_default().to_owned();
                let sticks = sticks.lock().unwrap().clone();
                let other = sticks.filter(|it| it.0 == run).map(|(_, kill)| kill);
                keeps.lock().unwrap().push([asked.op, run]);
                other.unwrap_or(*says.lock().unwrap()).says()
            });
            Self {
                runtime,
                asked,
                kill,
                stuck,
            }
        }

        /// Whether it was asked `op` since the test last looked.
        fn was_asked(&self, op: &str) -> bool {
            self.asked
                .lock()
                .unwrap()
                .iter()
                .any(|asked| asked[0] == op)
        }

        /// What it was asked since the test last looked.
        fn asked(&self) -> Vec<[String; 2]> {
            std::mem::take(&mut *self.asked.lock().unwrap())
        }

        fn answers(&self, kill: Kill) {
            *self.kill.lock().unwrap() = kill;
        }

        /// Answers the kill of `run` as `kill`, whatever it answers the rest.
        fn sticks_at(&self, run: &str, kill: Kill) {
            *self.stuck.lock().unwrap() = Some((run.to_owned(), kill));
        }
    }

    /// A home on a clock the test holds, with an Opus on the Locus whose
    /// runtime is `runtime`. This opening has started nothing.
    fn opened(runtime: &Runtime) -> (Opus, arca::testkit::Clock) {
        let clock = arca::testkit::clock();
        let parts = Parts {
            clock: clock.clone(),
            catalog: crate::ops::declare(Catalog::default()),
            ..Parts::default()
        };
        let parts = parts.with_domains(&[compendium::DOMAIN, crate::DOMAIN]);
        let sanctum = Arc::new(AllowGate::default().sanctum(parts));
        let (builds, quota) = (Arc::new(FakeBuilds::default()), Arc::new(NoQuota));
        let compendium = Compendium::new(
            sanctum.clone(),
            builds,
            Arc::new(Outside::default()),
            quota,
            Vec::new(),
        );
        let endpoint = LocusEndpoint {
            dial: Arc::new(runtime.clone()),
            service: SERVICE.to_owned(),
            root: root(),
            builds: None,
            backends: None,
        };
        let opus = Hosts::default().opus(sanctum, Arc::new(compendium), endpoint);
        (opus, clock)
    }

    /// The attempt of a run that an earlier opening gave out and left open.
    async fn left_open(store: &Store, number: u8) -> RunId {
        let run = RunId::mint(u64::from(number), [number; 10]);
        let me = people().seated[0];
        let given = store.write(Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor_of(me));
            let rows = tx.athanor(&grant);
            let new = rows::Admits {
                id: run,
                entry: &EntryRef::parse("r:local.http:2.0.4").unwrap(),
                manifest: Digest::of(b"its manifest"),
                artifact: Digest::of(b"its bytes"),
                most_output: 1,
                changes: None,
                function: "api#fetch",
                input: &json::read(b"{}").unwrap(),
                origin: Origin::Interactive,
                person: me,
                standing: None,
                thread: None,
                under: None,
                key: None,
                called: None,
                read_scopes: &ScopeSet::from_iter([rows.scope()]),
                opening: "an earlier opening",
                claim_until: tx.now().0 + CLAIM_MS,
            };
            rows::admit(&rows, &new)
        });
        given.await.unwrap();
        run
    }

    /// The runs whose end the worker service is still to be told of.
    async fn owed(store: &Store) -> Vec<RunId> {
        let owed = store.write(Lane::Control, |tx| rows::owed(&tx.home::<OpusTables>()));
        owed.await.unwrap().into_iter().map(|it| it.run).collect()
    }

    /// What settles the last opening only takes away: a home that takes on
    /// nothing more opens, ends what was left open, and has its worker
    /// service end it.
    #[tokio::test]
    async fn a_home_whose_disk_is_nearly_full_settles_what_the_last_opening_left() {
        let service = Service::serve();
        let (opus, clock) = opened(&service.runtime);
        let store = opus.sanctum.store().clone();
        let run = left_open(&store, 1).await;
        clock.leave_free(0);
        arca::testkit::look_at_disk(&store);
        assert_eq!(store.reserve(), arca::ReserveState::Depleted);
        let taken = store.write(Lane::Normal, |_| Ok::<_, Refusal>(()));
        assert_eq!(taken.await.unwrap_err().class, Class::Unavailable);

        opus.settle().await.unwrap();
        let mut unreached = None;
        let kept = store.write(Lane::Control, move |tx| {
            rows::live(&tx.home::<OpusTables>(), run)
        });
        assert!(kept.await.unwrap().unwrap().ended);
        assert_eq!(owed(&store).await, [run]);

        tend(&opus, &mut unreached).await;
        let killed = execution_id(store.home(), run);
        assert_eq!(service.asked().last().unwrap()[1], killed);
        assert_eq!(owed(&store).await, []);
        assert_eq!(store.reserve(), arca::ReserveState::Depleted);
    }

    /// Ready once `opus` is on its Locus, which it was off.
    async fn is_on(opus: &Opus) {
        while opus.locus.runtime().await.is_err() {
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
    }

    /// The run an earlier opening left is ended by the worker service; until
    /// that says it runs it no more, the end stays owed.
    #[tokio::test]
    async fn a_run_an_earlier_opening_left_is_owed_its_end_until_the_service_says_so() {
        let service = Service::serve();
        let (opus, _clock) = opened(&service.runtime);
        let store = opus.sanctum.store().clone();
        let both = [left_open(&store, 1).await, left_open(&store, 2).await];
        opus.settle().await.unwrap();
        assert_eq!(owed(&store).await, both);
        assert!(service.asked().is_empty());
        let mut unreached = None;

        let kills = |run: RunId| ["kill".to_owned(), execution_id(store.home(), run)];
        // The service is there and ends nothing: each is asked for, and both
        // are still owed. Neither is its word for a run it does not hold an
        // end at another status than its own.
        for unsettled in [Kill::Lost, Kill::Unread, Kill::Disowned] {
            service.answers(unsettled);
            tend(&opus, &mut unreached).await;
            assert_eq!(service.asked(), both.map(kills));
            assert_eq!(owed(&store).await, both);
        }
        // The home is off its Locus: no kill is asked for.
        service.answers(Kill::Done);
        service.runtime.goes_down();
        tend(&opus, &mut unreached).await;
        assert!(service.asked().is_empty());
        assert_eq!(owed(&store).await, both);
        assert_eq!(unreached, Some(both[0]));

        // It holds neither any more, as one that started again does not. The
        // one it said nothing of is the last it is asked for.
        service.answers(Kill::NotHeld);
        service.runtime.comes_up("boot_again", &[]);
        is_on(&opus).await;
        tend(&opus, &mut unreached).await;
        assert_eq!(service.asked(), [both[1], both[0]].map(kills));
        assert_eq!(owed(&store).await, []);

        // One it ends is owed no more.
        let third = left_open(&store, 3).await;
        opus.settle().await.unwrap();
        service.answers(Kill::Done);
        tend(&opus, &mut unreached).await;
        assert_eq!(service.asked(), [kills(third)]);
        assert_eq!(owed(&store).await, []);
        tend(&opus, &mut unreached).await;
        assert!(service.asked().is_empty());
    }

    /// A home that closes has no run wait for its Locus: nobody dials it any more.
    #[tokio::test]
    async fn no_run_waits_for_a_locus_once_the_home_closes() {
        let runtime = Runtime::nowhere();
        let (opus, _clock) = opened(&runtime);
        let (ends, closes) = prima::task::Token::new();
        let home = opus.sanctum.store().home();
        let endpoint = LocusEndpoint {
            dial: Arc::new(runtime.clone()),
            service: SERVICE.to_owned(),
            root: root(),
            builds: None,
            backends: None,
        };
        let locus = Arc::new(LocusClient::new(home, Some(endpoint)));
        let tasks = opus.sanctum.tasks();
        let keeps = Arc::new(opus.clone()).keeps_on_locus(
            locus.clone(),
            prima::task::Token::default(),
            tasks.clone(),
        );
        let waits = async {
            let most = Duration::from_millis(300);
            let waits = tokio::time::timeout(most, locus.runtime_to_begin());
            assert!(waits.await.is_err(), "it waits while the home is open");
            let began = tokio::time::Instant::now();
            let closes = async {
                tokio::task::yield_now().await;
                ends.cancel();
            };
            let (told, ()) = tokio::join!(locus.runtime_to_begin(), closes);
            assert!(told.is_err() && locus.runtime_to_begin().await.is_err());
            assert!(began.elapsed() < Duration::from_secs(5), "{began:?}");
        };
        tokio::join!(keeps(closes), waits);
    }

    /// One run the service never ends keeps no other waiting: the next is
    /// asked for in the same round and is owed no more, and the first is
    /// asked for again at every round after.
    #[tokio::test]
    async fn a_run_the_service_does_not_end_keeps_no_other_waiting() {
        for unsettled in [Kill::Lost, Kill::Disowned] {
            let service = Service::serve();
            let (opus, _clock) = opened(&service.runtime);
            let store = opus.sanctum.store().clone();
            let (first, second) = (left_open(&store, 1).await, left_open(&store, 2).await);
            opus.settle().await.unwrap();
            assert_eq!(owed(&store).await, [first, second]);
            let mut unreached = None;

            let of = |run: RunId| execution_id(store.home(), run);
            service.sticks_at(&of(first), unsettled);
            tend(&opus, &mut unreached).await;
            let killed: Vec<String> = service
                .asked()
                .into_iter()
                .filter(|asked| asked[0] == "kill")
                .map(|asked| asked[1].clone())
                .collect();
            assert_eq!(killed, [of(first), of(second)]);
            assert_eq!(owed(&store).await, [first]);

            tend(&opus, &mut unreached).await;
            let again = service.asked();
            assert_eq!(again.last().unwrap()[1], of(first));
            assert_eq!(owed(&store).await, [first]);
        }
    }

    /// Every kill the service was asked for since the test last looked.
    fn killed(service: &Service) -> Vec<String> {
        let asked = service.asked().into_iter();
        let kills = asked.filter(|asked| asked[0] == "kill");
        kills.map(|asked| asked[1].clone()).collect()
    }

    /// A run whose kill the service says nothing to, while it
    /// ends the others, keeps no other waiting: the round ends at it, and
    /// the next begins after it. It is asked for again once the rest were.
    #[tokio::test]
    async fn a_run_whose_kill_is_cut_off_keeps_no_other_waiting() {
        let service = Service::serve();
        let (opus, _clock) = opened(&service.runtime);
        let store = opus.sanctum.store().clone();
        let runs = [
            left_open(&store, 1).await,
            left_open(&store, 2).await,
            left_open(&store, 3).await,
        ];
        opus.settle().await.unwrap();
        assert_eq!(owed(&store).await, runs);
        let of = |run: RunId| execution_id(store.home(), run);
        service.sticks_at(&of(runs[0]), Kill::Drops);

        let mut unreached = None;
        tend(&opus, &mut unreached).await;
        assert_eq!(killed(&service), [of(runs[0])]);
        assert_eq!(
            (owed(&store).await, unreached),
            (runs.to_vec(), Some(runs[0]))
        );

        // The others first, and both are ended. Then the one it says nothing
        // to, which is still owed, and the first again the round after.
        tend(&opus, &mut unreached).await;
        assert_eq!(killed(&service), [of(runs[1]), of(runs[2]), of(runs[0])]);
        assert_eq!(
            (owed(&store).await, unreached),
            (vec![runs[0]], Some(runs[0]))
        );

        // It answers at last.
        service.sticks_at(&of(runs[0]), Kill::Done);
        tend(&opus, &mut unreached).await;
        assert_eq!(killed(&service), [of(runs[0])]);
        assert_eq!((owed(&store).await, unreached), (vec![], None));
    }

    /// A kill that is never answered is let go of after the five seconds one
    /// has, and is one that was cut off.
    #[tokio::test]
    async fn a_run_whose_kill_is_never_answered_keeps_no_other_waiting() {
        let service = Service::serve();
        let (opus, _clock) = opened(&service.runtime);
        let store = opus.sanctum.store().clone();
        let both = [left_open(&store, 1).await, left_open(&store, 2).await];
        opus.settle().await.unwrap();
        let of = |run: RunId| execution_id(store.home(), run);
        service.sticks_at(&of(both[0]), Kill::Stalls);
        let mut unreached = None;
        // Once the service has the kill, it says nothing more: its time may
        // pass at once.
        let has_it = async {
            while !service.was_asked("kill") {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
            tokio::time::pause();
            tokio::time::advance(Duration::from_secs(5)).await;
            tokio::time::resume();
        };
        tokio::join!(tend(&opus, &mut unreached), has_it);
        assert_eq!(killed(&service), [of(both[0])]);
        assert_eq!(
            (owed(&store).await, unreached),
            (both.to_vec(), Some(both[0]))
        );
        service.sticks_at(&of(both[0]), Kill::Done);
        tend(&opus, &mut unreached).await;
        assert_eq!(killed(&service), [of(both[1]), of(both[0])]);
        assert_eq!((owed(&store).await, unreached), (vec![], None));
    }

    /// Someone is let in again of whom many runs ended meanwhile. Each start
    /// writes down so many of those ends and no more, one that is ended again
    /// has the end it had, and in the end each of them has.
    #[tokio::test]
    async fn what_ended_meanwhile_is_written_down_so_many_at_a_time() {
        const MANY: usize = 150;
        let home = crate::triggers::tests::Home::open().await;
        let begins = async |many: usize| {
            let opus = home.opus.clone();
            let begun = home.among(move |rows| {
                let (entry, input) = (EntryRef::parse("r:local.http").unwrap(), object([]));
                let drew_on = ScopeSet::new();
                let new = || NewRun {
                    person: people().seated[0],
                    standing: None,
                    thread: None,
                    origin: Origin::Interactive,
                    entry: &entry,
                    function: "api#fetch",
                    input: &input,
                    drew_on: &drew_on,
                    key: None,
                };
                (0..many).map(|_| Ok(opus.begin(rows, new())?.id)).collect()
            });
            let begun: Vec<RunId> = begun.await;
            begun
        };
        let mut runs = Vec::new();
        for _ in 0..MANY / 25 {
            runs.extend(begins(25).await);
        }
        let expired = || RunEnd::Failed(EXPIRED);
        for some in runs.chunks(50).map(<[RunId]>::to_vec) {
            let leaves = |rows: &AthanorTx<'_, '_>| rows::Leaves {
                written: false,
                kill: false,
                kept_until: rows.now().0,
            };
            let ended = home.among(move |rows| {
                for run in some {
                    assert!(rows::end_live(rows, run, &expired(), &leaves(rows))?);
                }
                Ok(())
            });
            ended.await;
        }
        let unwritten = async || {
            home.among(|rows| Ok(rows::unwritten(rows, usize::MAX >> 1)?.len()))
                .await
        };
        assert_eq!(unwritten().await, MANY);
        begins(1).await;
        assert_eq!(unwritten().await, MANY - 64);
        let last = runs[MANY - 1];
        let ends = home.among(move |rows| settle(rows, last, &RunEnd::Stopped, Ending::HERE));
        assert!(!ends.await, "it had ended");
        assert_eq!(unwritten().await, MANY - 65);
        assert!(home.among(written_down).await, "there is more");
        assert!(!home.among(written_down).await);
        assert_eq!(unwritten().await, 0);
        for some in runs.chunks(50).map(<[RunId]>::to_vec) {
            let read = |rows: &AthanorTx<'_, '_>, run: &RunId| rows::view(rows, *run);
            let views = home.among(move |rows| {
                let views = some.iter().map(|run| Ok(read(rows, run)?.unwrap().state));
                views.collect::<Result<Vec<_>, Refusal>>()
            });
            for state in views.await {
                assert_eq!(state, RunState::Ended(expired()));
            }
        }
    }
}
