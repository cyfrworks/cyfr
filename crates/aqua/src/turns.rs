// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The turns of a person's own threads, and their steps. What a turn does
//! next is decided in the transaction that says what happened to it, so the
//! first end that is committed is its end.

use std::collections::{BTreeMap, VecDeque};
use std::sync::atomic::AtomicU64;
use std::sync::{Arc, OnceLock};

use aqua_core::{
    Board, BrainEnd, BrainRequest, CallId, Decision, Delta, EndReason, Inside, Message, NewMessage,
    OwnThreadKind, Phase, Picture, Place, Pointed, ScheduleNote, Settlement, StepRecord,
    StopReason, TURN_ENDED, TileEdit, TileLink, TileOf, TilesSpec, TimerId, ToolCall, ToolOutcome,
    Transcript, TurnEnded, TurnEvent, TurnState, step,
};
use arca::{
    AthanorTx, OutboxRecord, RecordKind, ScopedRead, ScopedTx, SeatCheck, Value, WallTime, WriteTx,
};
use opus::{BrainBegan, Opus, Programs};
use prima::digest::Digest;
use prima::json;
use prima::op::Replay;
use prima::words::{between_marks, in_words, quoted};
use prima::{
    Actor, CardId, Class, Generation, OpDecl, OpName, PersonId, Reason, Refusal, Revision, RunId,
    ScopeId, ScopeSet, Seq, SharedThreadId, StandingId, ThreadId, ThreadRef, TurnId,
};
use sanctum::cards::{Checked, Fact, Line, LineKind};
use sanctum::{Execution, GoOn, Sanctum, TurnClaim, Widening, asking};
use tokio::sync::watch;

use crate::aloud::{Aloud, OpenStep};
use crate::brain;
use crate::consumers::card::{Settled, outcome};
use crate::consumers::standing::Changes;
use crate::crew::{Crew, thinks_with};
use crate::engine::may_pass;
use crate::hand::{Doing, Hand, Held};
use crate::messages::{self, By};
use crate::ops::crew::Brain as Thinks;
use crate::ops::thread::Unanswered;
use crate::tables::{
    ADD_LIVE, ADD_SETTLED, ADD_STEP, ADD_TURN, ANSWERED, Author, BEING_CALLED, BeganRow, ByRow,
    CARDS_OF_CALL, DROP_ALL_SETTLED, DROP_LIVE, DROP_SETTLED, ENDED_AT_CARDS, EVENTS,
    FIRST_WAITING, GOING_TURNS, GONE, HAND_OUT, HOLD_MESSAGE, LAST_ASKED, LAST_STEP, LAST_TURN,
    LATEST_TURN, LISTED, LIVE_TURN, LIVE_TURNS, LOST_MESSAGES, LOST_TURNS, MESSAGES_AFTER,
    MessageRow, NAME_TAKEN, NOTE_CARD, NOTE_PICTURE, NOTE_RUN, NamedRow, PAUSED, PENDING_STEPS,
    Pinned, READ_BY_PROGRAMS, READ_IN_SESSION, ReadRow, SAID_SINCE, SAVE_TURN, SESSION_NAMED,
    SESSION_OVER, SET_LIVE, SETTLE_STEP, SETTLED, SETTLED_TURNS, STEP_OF_CARD, STEP_OF_RUN,
    SettledRow, StepRow, TOLD_IN_SESSION, TURN, TURNED_BY, TURNS_AT_CARDS, ThreadKind, ThreadRow,
    ToldRow, TurnRow, UNANSWERED, Via, Who, integer, json as written, maybe, settled_as, stored,
};
use crate::threads::{self, Threads};
use crate::unanswered::{self, Unexplained};

/// What whoever asked is told where nothing can begin for it.
const NOT_BEGUN: &str = "This isn't answered yet: something it needs to start couldn't be read. \
    Your message is kept. Ask in another thread for now, and if that doesn't help, tell an \
    administrator of this CYFR.";

/// The same while their Aqua is nobody of their crew.
const NOBODY_YET: &str = "Your Aqua isn't set up yet. Set it up under Settings → Your Aqua. Your \
    message is kept, and is answered then.";

/// What was said that a turn answers next: what it passes over, which has to
/// wait, what it answers, and whether that may be.
type Asked = (Vec<MessageRow>, Vec<MessageRow>, GoOn);

/// A turn ended, in its person's athanor.
pub const ENDED: RecordKind = RecordKind::new(TURN_ENDED);

/// A turn that is carried on, and what it goes on under: its person's place
/// in the home, whatever became of the session they asked in, and the
/// standing that asked for them, if one did.
///
/// A live turn nobody carries on waits for its person at a card, or was left
/// so by a home that closed or could not write its end. The home that opens
/// again takes it over, at the next fence.
///
/// The fence is its carrier's, and every step of one carrier is made under
/// it. So a call an earlier step of the same carrier made, and that comes to
/// the Gate late, is let in while the turn goes on: what keeps a step from
/// being done twice is its own row, which only the first to land marks, and
/// the key each call is made under.
pub(crate) struct Carrying {
    pub(crate) turn: TurnId,
    pub(crate) thread: ThreadId,
    pub(crate) person: PersonId,
    pub(crate) standing: Option<StandingId>,
    /// Of this carrying of it. Whoever takes the turn over has the next.
    pub(crate) fence: Generation,
    /// How many steps this carrying has landed.
    pub(crate) landed: AtomicU64,
    /// The kinds of picture the turn's model takes, once its reagent was
    /// asked.
    pub(crate) takes: OnceLock<Vec<String>>,
}

/// A turn that has begun, and what keeps it somebody's until it is carried
/// on. Only what carries it on keeps that: a transaction that is still to
/// be done, or is being done, may outlive whoever asked for it.
pub(crate) struct Begun {
    pub(crate) carrying: Arc<Carrying>,
    pub(crate) held: Held,
}

impl Carrying {
    /// One that begins `turn` as it is now.
    pub(crate) fn of(turn: &TurnRow) -> Arc<Self> {
        Arc::new(Self {
            turn: turn.id,
            thread: turn.thread,
            person: turn.person,
            standing: turn.standing(),
            fence: turn.fence,
            landed: AtomicU64::new(0),
            takes: OnceLock::new(),
        })
    }

    /// This carrying, as Sanctum asks who holds the turn.
    pub(crate) fn execution(&self) -> Execution {
        Execution::Turn {
            turn: self.turn,
            fence: self.fence,
        }
    }

    pub(crate) fn claim(&self) -> TurnClaim {
        TurnClaim::new(self.turn, self.fence, self.person, self.standing)
    }
}

/// How many messages of a thread a turn begins with, and how many of the
/// shared thread it was asked beside.
const HISTORY: u64 = 40;
const BESIDE: u64 = 20;

/// How many of the turns that wait at a card a turn of their thread is told
/// of, and how much of what each was asked is said of it anywhere.
const UNFINISHED: u64 = 20;
const UNFINISHED_CHARS: usize = 300;
/// Of each of several that were asked together, it is at least this much.
const TOGETHER_CHARS: usize = 60;
const IS_UNFINISHED: &str = "What is named here was asked before and is not finished: what `waits` \
    does so for your person's yes or no on a card of CYFR's, and goes on by itself once they have \
    answered. Do nothing of it now, and do not ask for it again. If they ask about it, say that the \
    card waits for them. Each is a line of JSON, with all that was `asked` in the messages it came \
    of:";
const MORE_UNFINISHED: &str = "More than is named here waits for them like this.";

/// What a turn is told of the shared thread it was asked beside.
const BESIDE_THREAD: &str = "This is asked beside a shared thread. Only your person reads your \
    answer, and everyone in that thread reads what you say there. The others know you as your \
    person's Aqua and not by your name.";
const SAID_BESIDE: &str = "Here are the latest messages of it, each a line of JSON that names who \
    wrote it, and what they pointed at on that thread's canvas if they did:";
const LEFT_OUT_BESIDE: &str = "Not all of its latest messages are here, as they are more than you can \
    be told at once. If your person asks about the rest, say that you were not given it.";

const NOT_DECIDED: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("turn_decision_unknown"),
    prima::FAULT,
);
/// The step was landed by another, or its turn is at it no more.
const LANDED: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("step_landed"),
    "This was already done.",
);
/// While the program was started on the session its turn had, it called
/// another one the same.
pub(crate) const SESSION_LOST: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_session_lost"),
    "The program lost its place in this thread. Ask again, and it starts over.",
);
const NOT_CLEARED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("not_cleared_to_say"),
    "This isn't allowed to be said there.",
);
/// What would be said to people who could not read all it draws on is shown to
/// its person whole, or they are not asked.
const DISCLOSURE_TOO_LONG: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("disclosure_too_long"),
    "This is more than a card can show, so your person was not asked and nothing was said or put \
     there. Say or put less at once.",
);

/// Nothing lands while a stop waits. It is tried again once that is
/// written, or was refused.
pub(crate) const BEING_STOPPED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("turn_being_stopped"),
    "This is being stopped.",
);

/// What a turn waits to have done, and what it is done under.
pub(crate) struct Open {
    pub(crate) turn: TurnId,
    pub(crate) seq: u64,
    pub(crate) idem: String,
    /// The run that does it, once one was started.
    pub(crate) run: Option<RunId>,
    /// Whether its call was handed out before this, and so may have been made.
    pub(crate) handed_out: bool,
    pub(crate) work: Work,
    /// Who of the crew answers, as themselves or as the person's Aqua.
    pub(crate) by: Option<Who>,
    /// The shared thread the turn was asked beside.
    pub(crate) beside: Option<SharedThreadId>,
    /// The session of the program that thinks for the turn, once it has one,
    /// and the posts of it nobody knows the program to have answered.
    pub(crate) session: Option<String>,
    pub(crate) posts: Vec<String>,
    /// Which of what the turn began with is the first that session was not
    /// told. None once this turn has told it all of that.
    pub(crate) unheard: Option<usize>,
    /// Which of it from before that session was not told either, since it was
    /// too long to be told at once.
    pub(crate) missed: Vec<usize>,
    /// Which of it this step tells the session, and which it leaves out, once
    /// that is known.
    pub(crate) given: OnceLock<brain::Given>,
    /// The revisions of the crew the turn began with.
    pub(crate) crew: Pinned,
    /// When the turn began, or was last taken up.
    pub(crate) since: u64,
    /// When this was written down, and so not done before.
    pub(crate) at: WallTime,
}

/// Where a turn is once a step of it has landed.
pub(crate) enum Landed {
    /// It goes on.
    On,
    /// It ended, answered or not, and the turn that answers what was said
    /// meanwhile began.
    Ended(bool, Option<Begun>),
}

pub(crate) enum Work {
    Brain(BrainRequest),
    Tool(ToolCall),
    Say {
        call: CallId,
        thread: SharedThreadId,
        line: NewMessage,
    },
    Put(TilesSpec),
}

impl Work {
    /// Whether doing it asks something of the Gate, which may start a run.
    fn calls(&self) -> bool {
        matches!(self, Self::Brain(_) | Self::Tool(_))
    }

    /// The call that asked for it, of what a call asks for.
    fn call(&self) -> Option<&CallId> {
        match self {
            Self::Brain(_) => None,
            Self::Tool(call) => Some(&call.id),
            Self::Say { call, .. } => Some(call),
            Self::Put(spec) => Some(&spec.call),
        }
    }
}

/// What a decision that is done later is done as.
fn work(decision: Decision) -> Option<Work> {
    Some(match decision {
        Decision::CallBrain(request) => Work::Brain(request),
        Decision::CallTool(call) => Work::Tool(call),
        Decision::SayAloud { call, thread, line } => Work::Say { call, thread, line },
        Decision::PutTiles(spec) => Work::Put(spec),
        Decision::PostMessage(_)
        | Decision::RequestScopeCard(_)
        | Decision::Wait(_)
        | Decision::EndTurn(_) => return None,
    })
}

/// What the step `row` of the turn at `state` decided.
fn decided(state: &TurnState, row: &StepRow) -> Option<Decision> {
    match &row.call {
        None => state.asks(),
        Some(call) => state.decides(&CallId(call.clone())),
    }
}

/// Who of the crew answers the turn `turn`.
pub(crate) fn by(rows: &impl ScopedRead, turn: TurnId) -> Result<Option<Who>, Refusal> {
    let id = turn.to_string();
    let by: Option<ByRow> = rows.one(TURNED_BY, [("turn", Value::Text(&id))])?;
    Ok(by.and_then(|ByRow(by)| by))
}

/// The thread the turn `turn` answers in.
pub(crate) fn thread(rows: &impl ScopedRead, turn: TurnId) -> Result<ThreadId, Refusal> {
    let id = turn.to_string();
    let row: Option<TurnRow> = rows.one(TURN, [("turn", Value::Text(&id))])?;
    Ok(row.ok_or(NOT_DECIDED)?.thread)
}

/// The first step of `turn` that is not done, or none when it has ended or
/// waits for something that is not its to do.
pub(crate) fn open(rows: &impl ScopedRead, turn: TurnId) -> Result<Option<Open>, Refusal> {
    let id = turn.to_string();
    let of = [("turn", Value::Text(&id))];
    let Some(row) = rows.one::<_, TurnRow>(TURN, of)?.filter(|row| row.live) else {
        return Ok(None);
    };
    let pending: Vec<StepRow> = rows.many(PENDING_STEPS, of)?;
    let Some(step) = pending.into_iter().next() else {
        return Ok(None);
    };
    let work = decided(&row.state, &step)
        .and_then(work)
        .ok_or(NOT_DECIDED)?;
    let missed = places(&row, &row.missed);
    Ok(Some(Open {
        turn,
        seq: step.seq,
        idem: step.idem,
        run: step.run,
        handed_out: step.handed_out,
        work,
        by: row.by,
        beside: row.state.beside,
        session: row.brain_session,
        posts: row.posts,
        unheard: (row.heard < row.asked)
            .then(|| usize::try_from(row.unheard).unwrap_or(usize::MAX)),
        missed,
        given: OnceLock::new(),
        crew: row.crew,
        since: row.since,
        at: step.at,
    }))
}

/// Which of what `turn` began with, counted from the oldest, were said at the
/// places `at` of its thread.
fn places(turn: &TurnRow, at: &[Seq]) -> Vec<usize> {
    let all = turn.began_with.iter().flatten().enumerate();
    all.filter(|(_, seq)| at.contains(seq))
        .map(|(place, _)| place)
        .collect()
}

/// The session of `turn` was told what the step `of` tells it: all that the turn
/// began with and it was not told yet, but for what was left out. That stays to
/// be told.
fn heard(turn: &mut TurnRow, of: &Open) {
    let began_with = turn.began_with.clone().unwrap_or_default();
    let said_at = |places: &[usize]| -> Vec<Seq> {
        let places = places.iter().filter_map(|place| began_with.get(*place));
        places.copied().collect()
    };
    if let Some(given) = of.given.get() {
        let told = said_at(&given.told);
        turn.missed.retain(|at| !told.contains(at));
        turn.missed.extend(said_at(&given.left_out));
        turn.missed.sort_unstable();
        turn.missed.dedup();
    }
    turn.heard = turn.heard.max(turn.asked);
}

/// Whether `event` says that nobody knows if the step it is of was done.
fn is_unknown(event: &TurnEvent) -> bool {
    match event {
        TurnEvent::ToolResult { result, .. } => *result == ToolOutcome::Uncertain,
        TurnEvent::BrainDone(BrainEnd::Failed(why)) => why.class == Class::Uncertain,
        _ => false,
    }
}

/// What is shown of a turn at `state`. One that waits at a card and does
/// something else meanwhile works.
fn shown(state: &TurnState) -> &'static str {
    match &state.phase {
        Phase::AwaitCard if state.only_waits() => "waiting",
        Phase::Idle | Phase::AwaitBrain | Phase::AwaitTool | Phase::AwaitCard => "working",
        Phase::Ended(EndReason::Waiting) => PAUSED,
        Phase::Ended(EndReason::Answered) => "answered",
        Phase::Ended(EndReason::Stopped) => "stopped",
        Phase::Ended(EndReason::Budget | EndReason::Timeout | EndReason::Failed(_)) => "failed",
    }
}

/// Why a turn ended, as its row says it.
pub(crate) fn ended(phase: &Phase) -> Option<&'static str> {
    Some(match phase {
        Phase::Idle | Phase::AwaitBrain | Phase::AwaitTool | Phase::AwaitCard => return None,
        Phase::Ended(EndReason::Answered) => "answered",
        Phase::Ended(EndReason::Stopped) => "stopped",
        Phase::Ended(EndReason::Waiting) => "waiting",
        Phase::Ended(EndReason::Budget) => "budget",
        Phase::Ended(EndReason::Timeout) => "timeout",
        Phase::Ended(EndReason::Failed(_)) => "failed",
    })
}

/// All that `edit`, one of `tiles`, writes on a tile. What its Aqua wrote
/// stands between quotes, so that none of it reads as another part, and a tile
/// that the same call makes is the one of that number here.
fn shows(tiles: &[TileEdit], edit: &TileEdit) -> String {
    let quoted = |text: &String| json::write(&text.as_str().into());
    let link = |link: &TileLink| match link {
        TileLink::Tile(tile) => tile.to_string(),
        TileLink::New(name) => {
            let is_it =
                |it: &TileEdit| matches!(&it.of, TileOf::New { name: Some(its) } if its == name);
            match tiles.iter().position(is_it) {
                Some(at) => format!("tile {} on this card", at + 1),
                None => format!("a tile that is not on this card, {}", quoted(name)),
            }
        }
    };
    let after = edit.after.as_ref();
    let set = [
        ("Title", edit.title.as_ref().map(quoted)),
        ("Kind", edit.kind.as_ref().map(quoted)),
        ("Text", edit.text.as_ref().map(quoted)),
        ("Marked", edit.mark.map(|it| it.name().to_owned())),
        ("Asks for", edit.asks.map(|it| it.said().to_owned())),
        (
            "Choices",
            edit.choices.as_ref().map(|it| match &it[..] {
                [] => "none".to_owned(),
                choices => choices.iter().map(quoted).collect::<Vec<_>>().join(", "),
            }),
        ),
        (
            "Inside",
            match &edit.inside {
                Inside::Keep => None,
                Inside::Clear => Some("no tile".to_owned()),
                Inside::Set(of) => Some(link(of)),
            },
        ),
        (
            "After",
            after.map(|it| match &it[..] {
                [] => "no tile".to_owned(),
                links => links.iter().map(link).collect::<Vec<_>>().join(", "),
            }),
        ),
        ("Data", edit.params.as_ref().map(|it| in_words(it.value()))),
    ];
    let set = set.into_iter();
    let set = set.filter_map(|(name, to)| Some(format!("{name}: {}", to?)));
    set.collect::<Vec<_>>().join("; ")
}

/// What a write that was held is asked about with: the digest of exactly
/// what is written, and what its person is shown of it.
fn asked_about(write: &Decision) -> Result<(Digest, Vec<Fact>), Refusal> {
    Ok(match write {
        Decision::SayAloud { thread, line, .. } => (
            Aloud::said(*thread, line),
            Fact::whole("Message", &line.body),
        ),
        Decision::PutTiles(spec) => {
            let Place::Beside(thread) = spec.place else {
                return Err(NOT_DECIDED);
            };
            let mut facts = Vec::new();
            for (at, edit) in spec.tiles.iter().enumerate() {
                let nth = at + 1;
                facts.push(match &edit.of {
                    TileOf::New { .. } => Fact::said("Tile", format!("{nth}, a new tile")),
                    TileOf::Known { tile, base } => Fact::said(
                        "Tile",
                        format!("{nth}, a change of {tile} as it was at revision {base}"),
                    ),
                });
                facts.extend(Fact::whole("Content", &shows(&spec.tiles, edit)));
            }
            (Aloud::put(thread, &spec.tiles)?, facts)
        }
        Decision::CallBrain(_)
        | Decision::CallTool(_)
        | Decision::PostMessage(_)
        | Decision::RequestScopeCard(_)
        | Decision::Wait(_)
        | Decision::EndTurn(_) => return Err(NOT_DECIDED),
    })
}

/// The turns of one person's own rows, in one transaction. It alone writes
/// `aqua_turns` and `aqua_steps`.
pub(crate) struct Turns<'r, 't, 'x> {
    pub(crate) tx: &'r WriteTx<'x>,
    pub(crate) rows: &'r AthanorTx<'t, 'x>,
    pub(crate) sanctum: &'r Sanctum,
    pub(crate) opus: &'r Opus,
    pub(crate) hand: &'r Hand,
    pub(crate) unexplained: &'r watch::Sender<Unexplained>,
}

impl<'x> Turns<'_, '_, 'x> {
    /// Begins the turn that answers what its person has just said in
    /// `thread`. One that only waits for them at a card is set aside there.
    /// One that is carried on goes on, and makes way as soon as it does no
    /// more than that, or ends. What they say ends one that nobody carries
    /// on.
    pub(crate) fn answer(&self, thread: ThreadId) -> Result<Option<Begun>, Refusal> {
        let Some(turn) = self.live(thread)? else {
            return self.begin(thread);
        };
        if turn.state.only_waits() {
            self.sets_aside(turn)?;
        } else if self.hand.has(Doing::Carrying(turn.id)) {
            return Ok(None);
        } else {
            self.ends(turn, StopReason::Abandoned)?;
        }
        self.begin(thread)
    }

    /// Leaves `turn` at its cards, as one is left that nobody watches: it has
    /// ended there, its thread is free, and it goes on once one of them is
    /// settled. Each card keeps the time it has.
    fn sets_aside(&self, turn: TurnRow) -> Result<TurnRow, Refusal> {
        self.take(turn, None, vec![TurnEvent::SetAside])
    }

    /// Whether something waits in `thread` that its person has said, or that
    /// they have answered on a card: a turn that only waits for them makes way
    /// for either.
    fn is_due(&self, thread: ThreadId) -> Result<bool, Refusal> {
        let of = thread.to_string();
        let settled: Vec<TurnRow> = self
            .rows
            .many(SETTLED_TURNS, [("thread", Value::Text(&of))])?;
        if !settled.is_empty() {
            return Ok(true);
        }
        let answered = self.answered(&Threads::get(self.rows, thread)?)?;
        let since = [
            ("thread", Value::Text(&of)),
            ("answered", integer(answered.0)),
        ];
        let said: Option<MessageRow> = self.rows.one(SAID_SINCE, since)?;
        Ok(said.is_some())
    }

    /// Ends `turn`. What its thread holds next is begun by whoever ended it
    /// to that end, or by `aqua.next`, which hears of every end.
    fn ends(&self, turn: TurnRow, why: StopReason) -> Result<TurnRow, Refusal> {
        self.take(turn, None, vec![TurnEvent::Stop(why)])
    }

    /// Begins what `thread` holds to be done, unless a turn goes on there:
    /// whatever ends that one begins the next. A turn that ended at a card
    /// its person has settled since goes on first, and then what was said
    /// and is not answered. Whatever else happens in a thread waits so: a
    /// schedule that fires, a build that ends and a tile that is pressed
    /// end no turn, and set none aside.
    ///
    /// A turn answers what was said from one place, of one thing, by one right. What was said
    /// since in CYFR and not in the chat that asked first, or beside a shared
    /// thread and not of the day, begins the turn after it: each is answered
    /// where it was asked, with what it was asked beside, and tells the other
    /// nothing. More than a turn begins with is for the turn after it as well,
    /// so that nobody's is left unread.
    ///
    /// What was said before its person's stop begins none: they stopped what
    /// goes on there. It is told to the turn that answers what they say next.
    ///
    /// Whether it may go on is asked here, of whoever each is for and of what
    /// asked for them, in the transaction that begins it, and by no right that
    /// was given back since (`Sanctum::may_go_on`). What may not for now stays
    /// as it is, holds up nobody else's, and is begun once it may
    /// (`aqua.next`). What may never ends unanswered, and what comes after it
    /// is next.
    pub(crate) fn begin(&self, thread: ThreadId) -> Result<Option<Begun>, Refusal> {
        if self.live(thread)?.is_some() {
            return Ok(None);
        }
        self.learns(thread)?;
        let of = thread.to_string();
        let settled: Vec<TurnRow> = self
            .rows
            .many(SETTLED_TURNS, [("thread", Value::Text(&of))])?;
        for waited in settled {
            match self.may_go_on(&waited)? {
                GoOn::Now if self.is_left_off(&waited)? => {
                    self.leaves_off(waited)?;
                    return self.begin(thread);
                }
                GoOn::Now => {
                    let begun = self.goes_on(waited)?;
                    return begun.map_or_else(|| self.begin(thread), |begun| Ok(Some(begun)));
                }
                // What comes after it may be for one who may.
                GoOn::Later => {}
                GoOn::Never => {
                    let turn = self.taken_up(waited)?;
                    self.ends(turn, StopReason::StandingEnded)?;
                    return self.begin(thread);
                }
            }
        }
        let place = Threads::get(self.rows, thread)?;
        let answered = self.answered(&place)?;
        let Some((passed, mut asks, goes)) = self.next_asked(thread)? else {
            return Ok(None);
        };
        for message in &passed {
            self.waits(message, true)?;
        }
        let oldest = asks.first().map_or(Seq(0), |message| message.seq);
        let Some(last_ask) = asks.last() else {
            return Ok(None);
        };
        let beside = last_ask.beside;
        let Some((who, crew)) = Crew::answers(self.rows, place.member.as_deref())? else {
            self.not_begun(thread, Unanswered::Nobody)?;
            return Ok(None);
        };
        // Only a program keeps a session, and only it goes on with one. A
        // turn a model thinks for has none, and a program that thinks after
        // it, or after another program, begins one anew, which is told all
        // that was said.
        let program = match &who.brain {
            Thinks::Program(program) => Some(program.name.clone()),
            Thinks::Model(_) => None,
        };
        let is_its = |turn: &TurnRow| program.is_some() && turn.brain_program == program;
        // It is in the session, and has heard, what the turn left it that went
        // on last: that need not be the one that answers what was said last.
        let last = self.latest(thread)?;
        let speaks_so = |turn: &TurnRow| turn.by.as_ref().is_some_and(|by| by.speaks_as(&who.by));
        let last = last.filter(|turn| is_its(turn) && speaks_so(turn));
        let began = match &last {
            Some(turn) => self.session_of(turn)?,
            None => None,
        };
        let (session, posts, heard, missed) = last.map_or_else(Default::default, |turn| {
            // What waited while others were answered it was not told.
            let heard = turn.heard.min(Seq(oldest.0.saturating_sub(1)));
            (turn.brain_session, turn.posts, heard, turn.missed)
        });
        let catalog = self.sanctum.gate().catalog();
        let mut turn = TurnRow {
            id: TurnId::mint(self.rows.now().0, threads::random()?),
            thread,
            person: last_ask.person,
            seq: threads::next(self.rows, ThreadRef::Own(thread))?,
            asked: last_ask.seq,
            began_with: Some(Vec::new()),
            fence: Generation::FIRST,
            live: true,
            shown: "working".to_owned(),
            state: TurnState {
                phase: Phase::Idle,
                thread,
                thread_kind: match place.kind {
                    ThreadKind::Daily => OwnThreadKind::Daily,
                    ThreadKind::Workspace => OwnThreadKind::Workspace,
                    ThreadKind::Crew => OwnThreadKind::Crew,
                },
                beside,
                watched: !matches!(last_ask.surface.as_str(), "schedule" | "webhook"),
                offered: brain::offered(catalog, &who.tools, beside.is_some()),
                read_scopes: ScopeSet::from_iter([self.rows.scope()]),
                pending: Vec::new(),
                seconds: Vec::new(),
                held: None,
                budget: brain::BUDGET,
                transcript: Transcript::default(),
                history: 0,
                omitted_history: false,
                saying: Delta::default(),
                answering: false,
            },
            by: Some(who.by.clone()),
            via: last_ask.via,
            brain_program: program,
            brain_session: session,
            brain_began: None,
            posts,
            heard,
            unheard: 0,
            missed,
            crew,
            stopped_by: None,
            since: self.rows.now().0,
            record: last_ask.record,
            began_after: self.rows.last_record()?,
        };
        // The fence lets the turn read the context its batch has to fit with.
        self.add(&turn, thinks_with(self.rows, &who.brain)?)?;
        let pending = asks.iter().map(|it| told(self.rows, it, beside));
        let pending = pending.collect::<Result<Vec<_>, _>>()?;
        let tools = brain::told(catalog, &turn.state.offered, beside.is_some());
        let takes = brain::Takes::of(&who, &tools);
        // What is taken along has what the first of them leaves.
        let mut room = takes.room(&pending[0])?;
        let left = [
            ("thread", Value::Text(&of)),
            ("answered", integer(answered.0)),
            ("limit", integer(HISTORY)),
        ];
        let mut before: Vec<MessageRow> = self.rows.many(ANSWERED, left)?;
        before.reverse();
        let others = by_others(&before, &who.by, &mut room);
        let unfinished = self.unfinished(&mut turn, &mut room)?;
        let (mut context, over) = match (goes, beside) {
            (GoOn::Never, _) => (Vec::new(), Some(StopReason::StandingEnded)),
            (_, Some(beside)) => match self.hears(&mut turn, beside, &mut room)? {
                Ok(context) => (vec![context], None),
                Err(why) => (Vec::new(), Some(why)),
            },
            (_, None) => (Vec::new(), None),
        };
        context.extend(others);
        context.extend(unfinished);
        if over.is_none() {
            // The rest is the next turn's: what this one answers, it is told.
            asks.truncate(takes.count(&pending, &context)?);
        }
        before.drain(..(before.len() + asks.len()).saturating_sub(HISTORY as usize));
        turn.state.history = before.len();
        for message in &asks {
            self.waits(message, false)?;
        }
        let question = asks.pop().ok_or(NOT_DECIDED)?;
        turn.asked = question.seq;
        turn.record = question.record;
        turn.state.watched = !matches!(question.surface.as_str(), "schedule" | "webhook");
        turn.state.read_scopes.absorb(&question.source_scopes);
        before.append(&mut asks);
        turn.began_with = Some(before.iter().map(|it| it.seq).collect());
        turn.unheard = match (&turn.brain_session, began) {
            (Some(_), Some(began)) => self.unheard(&before, &began, heard)?,
            _ => 0,
        };
        for message in before {
            turn.state.read_scopes.absorb(&message.source_scopes);
            turn.state
                .transcript
                .0
                .push(told(self.rows, &message, beside)?);
        }
        turn.state.transcript.0.extend(context);
        if let Some(why) = over {
            // Nothing is asked beside a thread its asker does not read, or by
            // a chat that acts no more: it ends unanswered, and what was said
            // after it is next. What was done before it stands.
            self.ends(turn, why)?;
            return self.begin(thread);
        }
        let held = self.hand.take(Doing::Carrying(turn.id));
        let carrying = Carrying::of(&turn);
        self.take(turn, None, vec![asked(self.rows, question)?])?;
        Ok(Some(Begun { carrying, held }))
    }

    /// Has each turn of `thread` that ended at its cards know how they were
    /// settled, where it was told of that and its row does not say so: a home
    /// that was updated since kept one answer of them all. What it is still to be
    /// told is left to that.
    fn learns(&self, thread: ThreadId) -> Result<(), Refusal> {
        let of = thread.to_string();
        let ended: Vec<TurnRow> = self
            .rows
            .many(ENDED_AT_CARDS, [("thread", Value::Text(&of))])?;
        for mut turn in ended {
            let mut learnt = Vec::new();
            for it in turn.state.pending.iter().filter(|it| it.settled.is_none()) {
                let Some(card) = it.card else { continue };
                let told = self.tx.last_told::<Settled>(&card.to_string())?;
                if !told.is_none_or(|told| told.is_passed) {
                    continue;
                }
                if let Some(settled) = self.sanctum.cards().settled(self.tx, card)? {
                    learnt.push((it.call.id.clone(), outcome(&settled)));
                }
            }
            if learnt.is_empty() {
                continue;
            }
            for (call, outcome) in learnt {
                turn.state = step(&turn.state, TurnEvent::CardSettled { call, outcome }).0;
            }
            self.save(&turn)?;
        }
        Ok(())
    }

    /// The same, after something of these rows that stands whether or not this
    /// can begin. Whatever goes wrong in it is undone by itself: what was said
    /// in `thread` stays to be answered, its person is told so where they asked
    /// it, and nothing begins (`Crew::set` looks again). It fails only where
    /// the home cannot do it just now, for whoever asks again.
    pub(crate) fn begins_next(&self, thread: ThreadId) -> Result<Option<Begun>, Refusal> {
        match self.tx.apart(|| self.begin(thread)) {
            Err(why) if may_pass(&why) => Err(why),
            Err(_) => {
                // What waits may be what does not read, and is told to nobody.
                let _: Result<(), Refusal> = self
                    .tx
                    .apart(|| self.not_begun(thread, Unanswered::NotBegun));
                Ok(None)
            }
            begun => begun,
        }
    }

    /// Tells whoever waits for an answer in `thread` `why` none can begin there, in
    /// every place where something may be answered that was asked there: in each
    /// chat, and in CYFR. It is said of what was asked there last, once of each
    /// reason however often that is tried, by the turn that would have answered, which there is
    /// none of, and asks for nothing. It says of what was asked that it is there,
    /// and is from what that was written from.
    fn not_begun(&self, thread: ThreadId, why: Unanswered) -> Result<(), Refusal> {
        let of = thread.to_string();
        let answered = self.answered(&Threads::get(self.rows, thread)?)?;
        let asked = [
            ("thread", Value::Text(&of)),
            ("answered", integer(answered.0)),
        ];
        let asked: Vec<MessageRow> = self.rows.many(LAST_ASKED, asked)?;
        let (says, reason) = match why {
            Unanswered::Nobody => (NOBODY_YET, "nobody"),
            _ => (NOT_BEGUN, "not_begun"),
        };
        for question in asked {
            if self.may_be_answered(&question)? != GoOn::Now {
                continue;
            }
            let by = By::Aqua {
                person: question.person,
                turn: TurnId::mint(self.rows.now().0, threads::random()?),
                via: question.via,
                by: None,
                unbegun: Some(why),
                read: &question.source_scopes,
                key: Some(&format!("{}:{reason}", question.id)),
            };
            messages::note(self.rows, ThreadRef::Own(thread), &by, says)?;
        }
        Ok(())
    }

    /// Whether `asked` may be answered: what may not for now is once it may.
    fn may_be_answered(&self, asked: &MessageRow) -> Result<GoOn, Refusal> {
        let via = self.right(asked.via)?;
        self.sanctum
            .may_go_on(self.tx, asked.person, via, asked.record)
    }

    /// What the next turn of `thread` answers, of all that was said there and
    /// was not answered yet, and before it what is passed over: the first that was said from one
    /// place, of one thing, by whoever does not have to wait for now, the
    /// oldest first. What has to wait is left in its place, to be answered
    /// once it may. What may never be answered is by itself, so that nobody
    /// who may is told it as something to be done.
    fn next_asked(&self, thread: ThreadId) -> Result<Option<Asked>, Refusal> {
        let of = thread.to_string();
        let answered = self.answered(&Threads::get(self.rows, thread)?)?;
        let (mut after, mut left) = (Seq(0), Vec::new());
        loop {
            let next = [
                ("thread", Value::Text(&of)),
                ("after", integer(after.0)),
                ("answered", integer(answered.0)),
                ("limit", integer(HISTORY)),
            ];
            let mut asks: Vec<MessageRow> = self.rows.many(UNANSWERED, next)?;
            let Some(first) = asks.first() else {
                return Ok(None);
            };
            let (from, may) = ((first.via, first.beside), self.may_be_answered(first)?);
            let mut together = 1;
            for next in asks.iter().skip(1) {
                if (next.via, next.beside) != from || self.may_be_answered(next)? != may {
                    break;
                }
                together += 1;
            }
            asks.truncate(together);
            if may == GoOn::Later {
                after = asks.last().map_or(after, |it| it.seq);
                left.append(&mut asks);
                continue;
            }
            return Ok(Some((left, asks, may)));
        }
    }

    /// Keeps whether `message` is to be answered still, though what was said
    /// after it is.
    fn waits(&self, message: &MessageRow, waits: bool) -> Result<(), Refusal> {
        let thread = message.thread.to_string();
        let held = [
            ("thread", Value::Text(&thread)),
            ("seq", integer(message.seq.0)),
            ("waits", integer(waits.into())),
        ];
        self.rows.run(HOLD_MESSAGE, held)?;
        Ok(())
    }

    /// Which of `said`, the oldest first, is the first that the session
    /// `began` was not told: it was told what was said up to `heard`, and
    /// what the turns in it said since it said itself. Whatever else was said
    /// since, it did not hear, whoever spoke after: another program's session
    /// may be called the same.
    fn unheard(&self, said: &[MessageRow], began: &str, heard: Seq) -> Result<u64, Refusal> {
        for (place, message) in (0..).zip(said) {
            if message.seq <= heard {
                continue;
            }
            let its_own = match (message.author, message.turn) {
                (Author::Aqua, Some(turn)) => {
                    // What told that a turn could not begin is of none.
                    let turn = self.find(turn)?;
                    turn.is_some_and(|turn| turn.brain_began.as_deref() == Some(began))
                }
                _ => false,
            };
            if !its_own {
                return Ok(place);
            }
        }
        Ok(said.len() as u64)
    }

    /// Tells `turn` what was last said in the shared thread it was asked
    /// beside, as much of it as there is `room` for, or answers why it is told
    /// nothing: its person sits there no more, or what asked for them has
    /// ended. Once told, it has read that thread, and all that was drawn on by
    /// what it was told of it.
    ///
    /// Each message is a line of JSON, so that nothing said there reads as
    /// another's line.
    fn hears(
        &self,
        turn: &mut TurnRow,
        beside: SharedThreadId,
        room: &mut usize,
    ) -> Result<Result<Message, StopReason>, Refusal> {
        let seat = match self.seat(turn, beside)? {
            Ok(seat) => seat,
            Err(why) => return Ok(Err(why)),
        };
        let rows = self.tx.shared(&seat);
        let mut lines = Vec::new();
        // One more than is told says whether there is more.
        let mut last = messages::latest(&rows, ThreadRef::Shared(beside), BESIDE + 1)?;
        let is_more = last.len() as u64 > BESIDE;
        last.truncate(BESIDE as usize);
        for message in last {
            let who = match message.author {
                Author::Person => message.person.to_string(),
                Author::Aqua => format!("the Aqua of {}", message.person),
                Author::Home => "CYFR".to_owned(),
            };
            let body = model_body(&rows, message.id, message.body)?;
            let mut line = serde_json::json!({ "by": who, "said": body });
            if let Some(pointing) = message.pointing {
                line["pointing"] = serde_json::json!(pointing);
            }
            lines.push((line.to_string(), message.source_scopes));
        }
        let (said, left_out) = brain::newest(lines, room);
        turn.state.read_scopes.insert(ScopeId::Shared(beside));
        let mut note = BESIDE_THREAD.to_owned();
        if left_out || is_more {
            note.push_str(&format!("\n{LEFT_OUT_BESIDE}"));
        }
        if !said.is_empty() {
            note.push_str(&format!("\n{SAID_BESIDE}"));
        }
        for (line, drew_on) in said {
            turn.state.read_scopes.absorb(&drew_on);
            note.push_str(&format!("\n{line}"));
        }
        Ok(Ok(Message::Context { body: note }))
    }

    /// The seat by which `turn`, which is live, reads `beside`, or why it goes
    /// on no more: its person sits there no more, or what asked for them has
    /// ended.
    fn seat(
        &self,
        turn: &TurnRow,
        beside: SharedThreadId,
    ) -> Result<Result<SeatCheck<'x>, StopReason>, Refusal> {
        let claim = Execution::Turn {
            turn: turn.id,
            fence: turn.fence,
        };
        let seat =
            self.sanctum
                .seat_execution(self.tx, turn.person, claim, turn.standing(), beside);
        match seat {
            Ok(seat) => Ok(Ok(seat)),
            Err(why) => match why.class {
                Class::NotFound => Ok(Err(StopReason::SeatLost)),
                Class::Unauthenticated => Ok(Err(StopReason::StandingEnded)),
                _ => Err(why),
            },
        }
    }

    /// Tells `turn` what was asked in its thread before and waits for its
    /// person at a card they were there to be asked on, as much of it as there
    /// is `room` for: it goes on by itself once they answer, and would be asked
    /// for twice.
    fn unfinished(&self, turn: &mut TurnRow, room: &mut usize) -> Result<Option<Message>, Refusal> {
        let of = turn.thread.to_string();
        let last = [
            ("thread", Value::Text(&of)),
            ("limit", integer(UNFINISHED + 1)),
        ];
        let mut waits: Vec<TurnRow> = self.rows.many(TURNS_AT_CARDS, last)?;
        let is_more = waits.len() as u64 > UNFINISHED;
        waits.truncate(UNFINISHED as usize);
        let mut lines = Vec::new();
        for waits in waits.iter().filter(|it| it.state.watched) {
            // What waits is what that turn chose, by all it had read by then.
            let (mut asked, mut read) = (Vec::new(), waits.state.read_scopes.clone());
            for (begins, drew_on) in self.was_asked(waits)? {
                asked.push(begins);
                read.absorb(&drew_on);
            }
            let calls = waits.state.pending.iter();
            let calls: Vec<_> = calls.map(|it| self.title(&it.call)).collect();
            let line = serde_json::json!({ "waits": calls, "asked": asked });
            lines.push((line.to_string(), read));
        }
        if lines.is_empty() {
            return Ok(None);
        }
        let (lines, left_out) = brain::newest(lines, room);
        let mut body = IS_UNFINISHED.to_owned();
        for (line, read) in lines {
            turn.state.read_scopes.absorb(&read);
            body.push_str(&format!("\n{line}"));
        }
        if left_out || is_more {
            body.push_str(&format!("\n{MORE_UNFINISHED}"));
        }
        Ok(Some(Message::Context { body }))
    }

    /// Whether `turn`, of whose cards one is settled, goes on no more: its
    /// person stopped its thread since it came to wait there. Nothing goes on
    /// there by itself from then on, and only their yes has it go on.
    fn is_left_off(&self, turn: &TurnRow) -> Result<bool, Refusal> {
        let said_yes = turn
            .state
            .settled()
            .any(|(_, how)| how == Settlement::Allowed);
        let stopped_at = Threads::get(self.rows, turn.thread)?.stopped_at;
        Ok(!said_yes && stopped_at.is_some_and(|at| at >= turn.seq))
    }

    /// Says in the thread of `turn`, in the home's own words, what its person
    /// was asked and did not allow, that it was not done, and why each was not.
    /// Its brain is not asked, and it is over. Where another of its cards waits
    /// still, or nobody has heard yet how that was settled, it waits there.
    fn leaves_off(&self, mut turn: TurnRow) -> Result<(), Refusal> {
        let mut undone: Vec<(Settlement, Vec<String>)> = Vec::new();
        for (call, outcome) in turn.state.settled() {
            let what = self.named(call);
            match undone.iter_mut().find(|(how, _)| *how == outcome) {
                Some((_, all)) if all.contains(&what) => {}
                Some((_, all)) => all.push(what),
                None => undone.push((outcome, vec![what])),
            }
        }
        let first = turn.state.settled().next().ok_or(NOT_DECIDED)?.0;
        let key = format!("{}:{}:undone:{}", turn.id, turn.fence.get(), first.id.0);
        let says = undone.iter().map(|(how, what)| was_not_done(*how, what));
        let mut body = says.collect::<Vec<_>>().join(" ");
        // Which of several that were asked together it was for, nobody knows.
        if turn.asked_with().is_some_and(<[Seq]>::is_empty)
            && let Some((asked, _)) = self.was_asked(&turn)?.pop()
            // The note is said as the Aqua's own, and is told its brain as that:
            // what was asked, whoever wrote it, is no words of either.
            && let Some(asked) = between_marks(&asked, UNFINISHED_CHARS)
        {
            let is_one = undone.iter().map(|(_, what)| what.len()).sum::<usize>() == 1;
            let was = if is_one { "It was" } else { "They were" };
            body.push_str(&format!(" {was} for {asked}."));
        }
        // It is said by no turn, so that a program is told it as well: nothing
        // that its session heard says so.
        let by = By::Aqua {
            person: turn.person,
            turn: TurnId::mint(self.rows.now().0, threads::random()?),
            via: turn.via,
            by: turn.by.as_ref(),
            unbegun: None,
            read: &turn.state.read_scopes,
            key: Some(&key),
        };
        messages::note(self.rows, ThreadRef::Own(turn.thread), &by, &body)?;
        // It is at no fence, and is only written as over.
        (turn.live, turn.state.phase) = (true, Phase::Idle);
        self.take(turn, None, vec![TurnEvent::LeftUndone])?;
        Ok(())
    }

    /// What `call` does, as its catalog file has it for a person.
    fn title(&self, call: &ToolCall) -> &'static str {
        self.decl(call)
            .map_or("A call of a tool", |decl| decl.title)
    }

    /// The same, among other words, and the file it is of where it is of one:
    /// two of a kind are told apart by that.
    fn named(&self, call: &ToolCall) -> String {
        let of = self.decl(call).and_then(|decl| decl.resource);
        let file = of.filter(|of| of.kind == "file").and_then(|of| {
            let args = call.document().ok()?;
            between_marks(args.value().get(of.arg)?.as_text()?, UNFINISHED_CHARS)
        });
        let title = quoted(self.title(call));
        file.map_or(title.clone(), |file| format!("{title} ({file})"))
    }

    fn decl(&self, call: &ToolCall) -> Option<&'static OpDecl> {
        let catalog = self.sanctum.gate().catalog();
        catalog.operation(&OpName::parse(&call.operation)?)
    }

    /// How each message begins that `turn` answers, the oldest first, and what
    /// each was written from.
    fn was_asked(&self, turn: &TurnRow) -> Result<Vec<(String, ScopeSet)>, Refusal> {
        let with = turn.asked_with().into_iter().flatten().copied();
        let all: Vec<Seq> = with.chain([turn.asked]).collect();
        let most = (UNFINISHED_CHARS / all.len()).max(TOGETHER_CHARS);
        let mut asked = Vec::new();
        for at in all {
            if let Some(message) = self.message_at(turn.thread, at)? {
                let body = model_body(self.rows, message.id, message.body)?;
                asked.push((body.chars().take(most).collect(), message.source_scopes));
            }
        }
        Ok(asked)
    }

    /// Carries on the turn that ended at a card its person has settled
    /// since, from what was said in it: the same turn, at the next fence, so
    /// what they allowed it once is allowed to it. None where it was asked
    /// beside a thread they sit in no more, and ends there.
    fn goes_on(&self, turn: TurnRow) -> Result<Option<Begun>, Refusal> {
        let mut turn = self.taken_up(turn)?;
        if let Some(beside) = turn.state.beside
            && let Err(why) = self.seat(&turn, beside)?
        {
            self.ends(turn, why)?;
            return Ok(None);
        }
        // Their person has just answered it.
        turn.state.watched = true;
        let held = self.hand.take(Doing::Carrying(turn.id));
        let carrying = Carrying::of(&turn);
        self.take(turn, None, vec![TurnEvent::TakenUp])?;
        Ok(Some(Begun { carrying, held }))
    }

    /// `turn`, which had ended at a card, live again at the next fence with
    /// nothing under way but what waits at one.
    fn taken_up(&self, mut turn: TurnRow) -> Result<TurnRow, Refusal> {
        turn.state = TurnState {
            phase: Phase::Idle,
            held: None,
            budget: brain::BUDGET,
            saying: Delta::default(),
            answering: false,
            ..turn.state
        };
        // Others may have gone on with its session meanwhile: what the program was
        // told is as the last of them left it.
        if let Some(began) = &turn.brain_began {
            let of = [("began", Value::Text(began))];
            let told: Option<ToldRow> = self.rows.one(TOLD_IN_SESSION, of)?;
            if let Some(told) = told {
                (turn.heard, turn.missed) = (told.heard, told.missed);
            }
        }
        turn.fence = turn.fence.next().ok_or(NOT_DECIDED)?;
        turn.live = true;
        turn.since = self.rows.now().0;
        turn.began_after = self.rows.last_record()?;
        // Whoever asks what it may do now asks its row.
        self.save(&turn)?;
        self.lives(&turn)?;
        Ok(turn)
    }

    /// What `via` is held to. Where it asked before that was kept, its right is
    /// the one that acts now, unless `aqua.standing` is still to hear of
    /// anything that became of it: what that hears of marks it as gone.
    fn right(&self, via: Option<Via>) -> Result<Option<(StandingId, Revision)>, Refusal> {
        let Some((id, by)) = via else {
            return Ok(None);
        };
        if let Some(by) = by {
            return Ok(Some((id, by)));
        }
        let told = self.tx.last_told::<Changes>(&id.to_string())?;
        let is_told = told.is_none_or(|told| told.is_passed);
        let acting = self.sanctum.standings().acting(self.tx, id)?;
        Ok(Some((id, acting.filter(|_| is_told).unwrap_or(GONE))))
    }

    /// Takes the right away from what `standing` asked for before it was kept
    /// by which revision it did, now that something became of it.
    pub(crate) fn loses(&self, standing: StandingId) -> Result<(), Refusal> {
        let id = standing.to_string();
        let of = [("standing", Value::Text(&id)), ("gone", integer(GONE.0))];
        for lost in [LOST_MESSAGES, LOST_TURNS] {
            self.rows.run(lost, of)?;
        }
        Ok(())
    }

    /// Whether `turn` may go on just now, for its person and what asked for
    /// them.
    fn may_go_on(&self, turn: &TurnRow) -> Result<GoOn, Refusal> {
        let via = self.right(turn.via)?;
        self.sanctum
            .may_go_on(self.tx, turn.person, via, turn.record)
    }

    /// Says what the step `of` came to, and begins the next turn if this
    /// one's end leaves something unanswered. The turn is at that step, by
    /// which these rows were entered.
    pub(crate) fn land(
        &self,
        mut turn: TurnRow,
        of: &Open,
        events: Vec<TurnEvent>,
    ) -> Result<Landed, Refusal> {
        for event in &events {
            match event {
                // A program that answers, or calls for something, has heard
                // what its turn told it. A model has no session that hears
                // anything.
                TurnEvent::BrainDone(end @ (BrainEnd::Said(_) | BrainEnd::Asked))
                    if turn.brain_session.is_some() =>
                {
                    heard(&mut turn, of);
                    // And one that answered has answered what it was told.
                    if matches!(end, BrainEnd::Said(_)) {
                        turn.posts.clear();
                    }
                }
                // Nobody knows whether it was told this, and that is said
                // by now: the step that would have told it is over.
                TurnEvent::BrainDone(BrainEnd::Failed(why)) if *why == brain::NOT_KNOWN_TOLD => {
                    turn.posts.retain(|post| *post != of.idem);
                }
                TurnEvent::ToolResult {
                    result: ToolOutcome::Uncertain,
                    read,
                    ..
                } => {
                    // Its person is told before the turn is, from the same: all
                    // it has read by then, and what this comes from.
                    turn.state.read_scopes.absorb(read);
                    if let Work::Tool(call) = &of.work {
                        self.unsure(&turn, of.seq, call)?;
                    }
                }
                _ => {}
            }
        }
        let turn = self.take(turn, Some(of), events)?;
        self.landed(turn)
    }

    /// Ends the turn without settling the open step, so its run is stopped.
    pub(crate) fn time_out(&self, turn: TurnRow) -> Result<Landed, Refusal> {
        let turn = self.take(turn, None, vec![TurnEvent::Timeout(TimerId::Turn)])?;
        self.landed(turn)
    }

    fn landed(&self, mut turn: TurnRow) -> Result<Landed, Refusal> {
        if turn.live && turn.state.only_waits() && self.is_due(turn.thread)? {
            turn = self.sets_aside(turn)?;
        }
        let landed = if turn.live {
            Landed::On
        } else {
            let answered = turn.state.phase == Phase::Ended(EndReason::Answered);
            // Its answer stands, whatever goes wrong with the next, but for
            // the time this transaction has: past that nothing is written, and
            // the step lands again. What cannot begin just now does as
            // `aqua.next` hears of this end. Nobody hears of one that was set
            // aside, and it begins with what comes in the thread next: that is
            // the end of its card at the latest.
            Landed::Ended(answered, self.begins_next(turn.thread).unwrap_or(None))
        };
        // The last thing before it commits: a stop that waits by now is
        // first, and nothing of this is. One that comes later waits until
        // this has committed, or has come to nothing.
        let committing = Doing::Committing(turn.person, turn.thread);
        let stopping = Doing::Stopping(turn.person, turn.thread);
        let committing = self.hand.take_unless(committing, stopping);
        let committing = committing.ok_or(BEING_STOPPED)?;
        self.tx.after_commit(move || drop(committing));
        Ok(landed)
    }

    /// The step of `of`'s turn that speaks, with all the turn has drawn on.
    pub(crate) fn speaking(of: &Open, turn: &TurnRow, fence: Generation) -> OpenStep {
        OpenStep {
            turn: turn.id,
            fence,
            seq: of.seq,
            person: turn.person,
            via: turn.via,
            read: turn.state.read_scopes.clone(),
        }
    }

    /// Tells the person of `turn` that nobody knows whether its step `seq`,
    /// which made `call`, was done. The brain is told too, and says of it what
    /// it likes, or nothing.
    fn unsure(&self, turn: &TurnRow, seq: u64, call: &ToolCall) -> Result<(), Refusal> {
        let what = quoted(self.title(call));
        let body =
            format!("It isn't known whether {what} was done. Check before you ask for it again.");
        self.notice(turn, &format!("{}:{seq}:unsure", turn.id), &body)
    }

    /// Says `body` in the thread of `turn`, once under `key`. It is the home's
    /// own words, said as the turn's.
    pub(crate) fn notice(&self, turn: &TurnRow, key: &str, body: &str) -> Result<(), Refusal> {
        let by = By::Aqua {
            person: turn.person,
            turn: turn.id,
            via: turn.via,
            by: turn.by.as_ref(),
            unbegun: None,
            read: &turn.state.read_scopes,
            key: Some(key),
        };
        messages::note(self.rows, ThreadRef::Own(turn.thread), &by, body)?;
        Ok(())
    }

    /// Ends what goes on in `thread` because its person said so, from the chat
    /// `by` where they said it in one, and says which turn it was: none when
    /// nothing goes on, or its answer landed first. What was said in the
    /// thread by now is held back either way, and begins no turn. One they had
    /// said yes to, and that waits for the thread to be free, goes on after it
    /// (`aqua.next`), and one that was set aside waits at its card still.
    pub(crate) fn stop(
        &self,
        thread: ThreadId,
        by: Option<StandingId>,
    ) -> Result<Option<TurnId>, Refusal> {
        let stopped = match self.live(thread)? {
            Some(turn) => {
                let mut turn = self.ends(turn, StopReason::Person)?;
                turn.stopped_by = by;
                self.save(&turn)?;
                Some(turn.id)
            }
            None => None,
        };
        self.unhears(thread)?;
        // Where it is shown as stopped is after all that was said by then.
        Threads::stops(self.rows, thread)?;
        Ok(stopped)
    }

    /// Has the program that answered last in `thread` count what waits there as
    /// not heard: it was told what was said after it, and this is told to
    /// the turn that comes next, with the rest its person's stop holds back.
    fn unhears(&self, id: ThreadId) -> Result<(), Refusal> {
        let of = id.to_string();
        let thread = ("thread", Value::Text(&of));
        let waits: Option<MessageRow> = self.rows.one(FIRST_WAITING, [thread])?;
        if let (Some(waits), Some(mut turn)) = (waits, self.latest(id)?) {
            turn.heard = turn.heard.min(Seq(waits.seq.0.saturating_sub(1)));
            self.save(&turn)?;
        }
        Ok(())
    }

    /// Begins all that waited until its person's account was read again: each
    /// turn that nobody could carry on, and what each thread holds next.
    pub(crate) fn resumes(&self) -> Result<Vec<Begun>, Refusal> {
        let going: Vec<NamedRow<TurnId>> = self.rows.many(GOING_TURNS, ())?;
        let mut begun = Vec::new();
        for NamedRow(turn) in going {
            match self.tx.apart(|| self.recover(turn)) {
                Err(why) if may_pass(&why) => return Err(why),
                // It is as it was, and keeps no other from going on.
                Err(_) => {}
                Ok(taken_up) => begun.extend(taken_up),
            }
        }
        begun.extend(self.looks_again()?);
        Ok(begun)
    }

    /// Begins what may begin of all that waits in a thread where no turn goes
    /// on: what stood before it may have lost its right for good.
    pub(crate) fn looks_again(&self) -> Result<Vec<Begun>, Refusal> {
        let mut begun = Vec::new();
        for thread in Threads::waiting(self.rows)? {
            begun.extend(self.begins_next(thread)?);
        }
        Ok(begun)
    }

    /// Ends the turn `id`, which these rows were entered by, for what `why`
    /// says of it.
    pub(crate) fn give_up(&self, id: TurnId, why: TurnEvent) -> Result<(), Refusal> {
        self.take(self.turn(id)?, None, vec![why])?;
        Ok(())
    }

    /// Ends every turn of these rows that goes on, that `which` names and that
    /// had begun by the record at `before`, which says that a right is gone:
    /// it may have been given back since, and what began by it then goes on.
    pub(crate) fn end_where(
        &self,
        why: StopReason,
        before: Seq,
        which: impl Fn(&TurnRow) -> bool,
    ) -> Result<(), Refusal> {
        let going: Vec<TurnRow> = self.rows.many(LIVE_TURNS, ())?;
        let going = going.into_iter().filter(|turn| turn.began_after < before);
        for turn in going.filter(which) {
            self.ends(turn, why)?;
        }
        Ok(())
    }

    /// Tells the turn that waits at `card` how it was settled, which says
    /// nothing of any other card of it. One that goes on is carried on from it,
    /// with all its time again: what its person took is none of it. One that
    /// ended there, with nobody to ask or set aside, goes on as soon as its
    /// thread is free, before one that only waits for them there. A card of a
    /// turn that ended otherwise says nothing to anyone.
    ///
    /// Their yes is a new asking, with the place it has among the home's
    /// records, where they `said_yes`: one from before their account was closed takes up nothing,
    /// however late it is heard. Their no is none, nor is a card that was
    /// withdrawn or ran out, though what it asked is asked again: the turn is
    /// told what became of it (`outcome`), and is as old as it was.
    pub(crate) fn card_settled(
        &self,
        card: CardId,
        outcome: Settlement,
        said_yes: Option<Seq>,
    ) -> Result<Option<Begun>, Refusal> {
        let id = card.to_string();
        let asked: Option<StepRow> = self.rows.one(STEP_OF_CARD, [("card", Value::Text(&id))])?;
        let Some((turn, Some(call))) = asked.map(|step| (step.turn, step.call)) else {
            self.settled_early(card, outcome, said_yes)?;
            return Ok(None);
        };
        let (mut turn, call) = (self.turn(turn)?, CallId(call));
        let was_live = turn.live;
        if !turn.state.waits_at(&call, card) {
            // The call that waited there may be being made again.
            if was_live {
                self.settled_early(card, outcome, said_yes)?;
            }
            return Ok(None);
        }
        // Asked before the answer has it count as taken up again.
        if was_live && self.may_go_on(&turn)? == GoOn::Never {
            return self.never(turn);
        }
        self.renews(&mut turn, said_yes);
        let settled = TurnEvent::CardSettled { call, outcome };
        let turn = self.take(turn, None, vec![settled])?;
        if was_live {
            return self.carried_on(turn);
        }
        if let Some(other) = self.live(turn.thread)?
            && other.state.only_waits()
        {
            self.sets_aside(other)?;
        }
        self.begins_next(turn.thread)
    }

    /// Has `turn` go on from what its person said on a card of it: with all its
    /// time again, and from the place their yes has among the home's records
    /// where it was one.
    fn renews(&self, turn: &mut TurnRow, said_yes: Option<Seq>) {
        turn.since = self.rows.now().0;
        turn.record = said_yes.unwrap_or(turn.record);
    }

    /// Keeps how `card` was settled, of which no step says that it waits
    /// there, while a call is being made that may yet say so: the card was
    /// raised for it, and its answer is on its way.
    fn settled_early(
        &self,
        card: CardId,
        outcome: Settlement,
        said_yes: Option<Seq>,
    ) -> Result<(), Refusal> {
        if !self.is_calling()? {
            return Ok(());
        }
        let id = card.to_string();
        let kept: Option<SettledRow> = self.rows.one(SETTLED, [("card", Value::Text(&id))])?;
        if kept.is_none() {
            let row = [
                ("card_id", Value::Text(&id)),
                ("settled_as", Value::Text(settled_as(outcome))),
                ("record", said_yes.map_or(Value::Null, |at| integer(at.0))),
                ("at", integer(self.rows.now().0)),
            ];
            self.rows.run(ADD_SETTLED, row)?;
        }
        Ok(())
    }

    /// Whether a call is being made that may yet say it was asked on a
    /// card. While none is, no card that was settled early is anybody's
    /// here, and none is kept.
    fn is_calling(&self) -> Result<bool, Refusal> {
        let called: Option<StepRow> = self.rows.one(BEING_CALLED, ())?;
        if called.is_none() {
            self.rows.run(DROP_ALL_SETTLED, ())?;
        }
        Ok(called.is_some())
    }

    /// How `card` was settled before now, if it was: it is taken from where
    /// it was kept.
    fn settled_before(&self, card: CardId) -> Result<Option<SettledRow>, Refusal> {
        let id = card.to_string();
        let of = [("card", Value::Text(&id))];
        let kept: Option<SettledRow> = self.rows.one(SETTLED, of)?;
        if kept.is_some() {
            self.rows.run(DROP_SETTLED, of)?;
        }
        Ok(kept)
    }

    /// Whoever carries `turn` on from here, if nobody does yet: it goes on,
    /// or, where it has ended or never may, what its thread holds next is
    /// begun.
    fn carried_on(&self, turn: TurnRow) -> Result<Option<Begun>, Refusal> {
        if !turn.live {
            return self.begins_next(turn.thread);
        }
        match self.may_go_on(&turn)? {
            GoOn::Now => {}
            // It is taken up once its person's account is read.
            GoOn::Later => return Ok(None),
            GoOn::Never => return self.never(turn),
        }
        let held = self.hand.take_alone(Doing::Carrying(turn.id));
        Ok(held.map(|held| Begun {
            carrying: Carrying::of(&turn),
            held,
        }))
    }

    /// Ends `turn`, which may go on no more, and begins what comes after.
    fn never(&self, turn: TurnRow) -> Result<Option<Begun>, Refusal> {
        let turn = self.ends(turn, StopReason::StandingEnded)?;
        self.begins_next(turn.thread)
    }

    /// Takes over the turn `id` that the home was closed on: whoever
    /// carried it is gone, and it goes on at the next fence. What a step of
    /// it came to and nobody heard is done again where that does it once,
    /// and is told as not known where it does not. One that waits for its
    /// person's account stays as it is, and one whose right is gone ends.
    pub(crate) fn recover(&self, id: TurnId) -> Result<Option<Begun>, Refusal> {
        let mut turn = self.turn(id)?;
        if !turn.live {
            return Ok(None);
        }
        let Some(held) = self.hand.take_alone(Doing::Carrying(turn.id)) else {
            return Ok(None);
        };
        match self.may_go_on(&turn)? {
            GoOn::Now => {}
            GoOn::Later => return Ok(None),
            GoOn::Never => return self.never(turn),
        }
        turn.fence = turn.fence.next().ok_or(NOT_DECIDED)?;
        turn.since = self.rows.now().0;
        self.lives(&turn)?;
        let pending = self.undone(id)?;
        let catalog = self.sanctum.gate().catalog();
        let mut steps = Vec::new();
        for row in &pending {
            let decision = decided(&turn.state, row).ok_or(NOT_DECIDED)?;
            let repeatable = match &decision {
                // What it started is known, and is waited for.
                Decision::CallTool(_) if row.run.is_some() => true,
                // One that is known again by its key is made again. The Gate
                // does not, once it keeps the key no more (`RawCall::first_at`).
                Decision::CallTool(call) => OpName::parse(&call.operation)
                    .and_then(|name| catalog.operation(&name))
                    .is_none_or(|decl| decl.replay != Replay::Never),
                _ => true,
            };
            steps.push(StepRecord {
                decision,
                outcome: None,
                repeatable,
            });
        }
        let (state, again) = step(&turn.state, TurnEvent::Recovered(steps.clone()));
        turn.state = state;
        // What is done again is the step it was, under the key it had.
        for (row, record) in pending.iter().zip(&steps) {
            if !again.contains(&record.decision) {
                self.settle(turn.id, row.seq, "uncertain")?;
                if let Decision::CallTool(call) = &record.decision {
                    self.unsure(&turn, row.seq, call)?;
                    self.made(turn.id, &call.id, None)?;
                }
            }
        }
        let kept = |decision: &Decision| steps.iter().any(|it| it.decision == *decision);
        for decision in again.into_iter().filter(|it| !kept(it)) {
            self.commit(&turn, decision, None)?;
        }
        let turn = self.finish(turn, true)?;
        if !turn.live {
            return self.begins_next(turn.thread);
        }
        Ok(Some(Begun {
            carrying: Carrying::of(&turn),
            held,
        }))
    }

    /// Carries on the turn that waits for `run`, if nobody does: whoever
    /// did was gone before the run ended.
    pub(crate) fn run_ended(&self, run: RunId) -> Result<Option<Begun>, Refusal> {
        let id = run.to_string();
        let waits: Option<StepRow> = self.rows.one(STEP_OF_RUN, [("run", Value::Text(&id))])?;
        let Some(step) = waits else {
            return Ok(None);
        };
        let turn = self.turn(step.turn)?;
        if turn.live {
            self.carried_on(turn)
        } else {
            Ok(None)
        }
    }

    /// Writes down that the call of the step `of` is about to be handed out.
    /// From here on it may have been made, whatever becomes of who makes it.
    pub(crate) fn hand_out(&self, of: &Open) -> Result<(), Refusal> {
        let turn = of.turn.to_string();
        let step = [("turn", Value::Text(&turn)), ("seq", integer(of.seq))];
        self.rows.run(HAND_OUT, step)?;
        Ok(())
    }

    /// Writes down the run that does the step and what was left out of its
    /// model request, so either is known once the step is taken up again.
    pub(crate) fn note(&self, of: &Open, run: RunId, omitted_history: bool) -> Result<(), Refusal> {
        let (turn, run) = (of.turn.to_string(), run.to_string());
        let noted = [
            ("turn", Value::Text(&turn)),
            ("seq", integer(of.seq)),
            ("run_id", Value::Text(&run)),
        ];
        if self.rows.run(NOTE_RUN, noted)?.0 != 0 && omitted_history {
            let mut turn = self.turn(of.turn)?;
            if !turn.state.omitted_history {
                turn.state.omitted_history = true;
                self.save(&turn)?;
            }
        }
        // It is no call that may yet say it was asked on a card.
        self.is_calling()?;
        Ok(())
    }

    /// Writes down how the `program` that thinks for `of`'s turn began, and the
    /// posts of its session that it has and may not have answered.
    ///
    /// One that is `fresh` was told nothing of what was said in the thread.
    /// If the turn was to go on with another, that one is gone, and is for
    /// every turn that would go on with it later. So is any other that the
    /// program called by this one's name: it can be asked for none of them by
    /// that from here on.
    ///
    /// One that is not fresh knows what it was told in each turn that was in
    /// it, also where no message says so. Before the turn hears a word of it,
    /// the turn has read all that those had, and what the program was `given`
    /// was written from. Where the last process of it was `unheard`, another
    /// session of the program's may have written to it: the turn has read what
    /// every turn had that a program thought for. If the program gave its name
    /// to another since the turn asked for it, the program may be in that one,
    /// and the turn does not go on with it.
    pub(crate) fn note_session(
        &self,
        of: &Open,
        program: &BrainBegan,
        posts: Vec<String>,
        given: &ScopeSet,
    ) -> Result<(), Refusal> {
        let mut turn = self.turn(of.turn)?;
        let had = self.session_of(&turn)?;
        let session = program.session.as_str();
        let began = if program.fresh {
            if let Some(gone) = had {
                self.rows
                    .run(SESSION_OVER, [("began", Value::Text(&gone))])?;
            }
            if let Some(program) = &turn.brain_program {
                let named = [
                    ("program", Value::Text(program)),
                    ("session", Value::Text(session)),
                ];
                self.rows.run(NAME_TAKEN, named)?;
            }
            (turn.heard, turn.unheard) = (Seq(0), 0);
            turn.missed.clear();
            of.idem.clone()
        } else if turn.brain_session.as_deref() == Some(session) {
            had.ok_or(NOT_DECIDED)?
        } else {
            return Err(SESSION_LOST);
        };
        for ReadRow(read) in self
            .rows
            .many(READ_IN_SESSION, [("began", Value::Text(&began))])?
        {
            turn.state.read_scopes.absorb(&read);
        }
        if program.unheard {
            turn.state.read_scopes.absorb(&self.read_by_programs()?);
        }
        turn.state.read_scopes.absorb(given);
        turn.brain_session = Some(session.to_owned());
        turn.brain_began = Some(began);
        turn.posts = posts;
        self.save(&turn)
    }

    /// Which session `turn` is in, or is to go on with.
    fn session_of(&self, turn: &TurnRow) -> Result<Option<String>, Refusal> {
        let (None, Some(session)) = (&turn.brain_began, &turn.brain_session) else {
            return Ok(turn.brain_began.clone());
        };
        let thread = turn.thread.to_string();
        let named = [
            ("thread", Value::Text(&thread)),
            ("program", maybe(turn.brain_program.as_deref())),
            ("session", Value::Text(session)),
        ];
        let began: Option<BeganRow> = self.rows.one(SESSION_NAMED, named)?;
        Ok(began.map(|BeganRow(began)| began))
    }

    /// Writes down that another session of its program's wrote to the one that
    /// thinks for the turn `id`, or may have. The home does not know which, so
    /// the turn has read what every turn had that a program thought for.
    pub(crate) fn note_written_to(&self, id: TurnId) -> Result<(), Refusal> {
        self.has_read(id, &self.read_by_programs()?)
    }

    /// Adds to what `turn` has read what another session of its program's may
    /// have written to it, where the program was asked and `landed` is not what
    /// it said: its person stops the turn, or its time is over. What the program
    /// said last is not known then, nor what it was told. It is written with
    /// what is done to the turn, since that may be its end.
    fn catches_up(&self, turn: &mut TurnRow, landed: Option<&Open>) -> Result<(), Refusal> {
        if !turn.live || turn.brain_began.is_none() {
            return Ok(());
        }
        let landed = landed.map(|of| of.seq);
        // The step of a brain is of no call.
        let is_asked = |step: &StepRow| step.call.is_none() && Some(step.seq) != landed;
        if self.undone(turn.id)?.iter().any(is_asked) {
            turn.state.read_scopes.absorb(&self.read_by_programs()?);
        }
        Ok(())
    }

    /// What every turn has read that a program thought for.
    fn read_by_programs(&self) -> Result<ScopeSet, Refusal> {
        let mut read = ScopeSet::new();
        for ReadRow(one) in self.rows.many(READ_BY_PROGRAMS, ())? {
            read.absorb(&one);
        }
        Ok(read)
    }

    /// Writes down that the turn of `of` has read `read`, before anything is
    /// done with it.
    pub(crate) fn note_read(&self, of: &Open, read: &ScopeSet) -> Result<(), Refusal> {
        self.has_read(of.turn, read)
    }

    fn has_read(&self, id: TurnId, read: &ScopeSet) -> Result<(), Refusal> {
        let mut turn = self.turn(id)?;
        let had = turn.state.read_scopes.clone();
        turn.state.read_scopes.absorb(read);
        if turn.state.read_scopes == had {
            return Ok(());
        }
        self.save(&turn)
    }

    /// Writes down that `post`, one of the step `of`, is about to be posted
    /// to the program that thinks for its turn. From here on nobody knows
    /// that the program does not have it, and it is never posted again.
    pub(crate) fn note_post(&self, of: &Open, post: &str) -> Result<(), Refusal> {
        let mut turn = self.turn(of.turn)?;
        if !turn.posts.iter().any(|it| it == post) {
            turn.posts.push(post.to_owned());
        }
        self.save(&turn)
    }

    /// Writes down that the program that thinks for `of`'s turn took what
    /// the turn posted to it, and with it all that this held. A post
    /// it did not take told it nothing, and one it is to take later, or
    /// holds from before, may yet not be taken: of those it is written once
    /// the program answers or calls for something (`land`).
    pub(crate) fn note_heard(&self, of: &Open) -> Result<(), Refusal> {
        let mut turn = self.turn(of.turn)?;
        heard(&mut turn, of);
        self.save(&turn)
    }

    /// The message `turn` began to answer.
    pub(crate) fn question(&self, turn: &TurnRow) -> Result<Option<MessageRow>, Refusal> {
        self.message_at(turn.thread, turn.asked)
    }

    /// The message at the place `at` of `thread`.
    fn message_at(&self, thread: ThreadId, at: Seq) -> Result<Option<MessageRow>, Refusal> {
        let thread = ThreadRef::Own(thread).to_string();
        let of = [
            ("thread", Value::Text(&thread)),
            ("after", integer(at.0.saturating_sub(1))),
            ("limit", integer(1)),
        ];
        Ok(self.rows.one(MESSAGES_AFTER, of)?)
    }

    /// The place in `thread` up to which what was said there is answered or
    /// held back by its person's stop, but for what waits.
    fn answered(&self, thread: &ThreadRow) -> Result<Seq, Refusal> {
        let asked = self.asked(thread.id)?;
        Ok(asked.max(thread.stopped_at.unwrap_or_default()))
    }

    /// The place in `thread` up to which a turn began for what was said there.
    fn asked(&self, thread: ThreadId) -> Result<Seq, Refusal> {
        let id = thread.to_string();
        let last: Option<TurnRow> = self.rows.one(LAST_TURN, [("thread", Value::Text(&id))])?;
        Ok(last.map_or(Seq(0), |turn| turn.asked))
    }

    /// The turn of `thread` that went on last.
    fn latest(&self, thread: ThreadId) -> Result<Option<TurnRow>, Refusal> {
        let id = thread.to_string();
        Ok(self.rows.one(LATEST_TURN, [("thread", Value::Text(&id))])?)
    }

    fn live(&self, thread: ThreadId) -> Result<Option<TurnRow>, Refusal> {
        let id = thread.to_string();
        Ok(self.rows.one(LIVE_TURN, [("thread", Value::Text(&id))])?)
    }

    pub(crate) fn turn(&self, id: TurnId) -> Result<TurnRow, Refusal> {
        self.find(id)?.ok_or(NOT_DECIDED)
    }

    /// The turn `id` of the person these rows are of, if there is one.
    pub(crate) fn find(&self, id: TurnId) -> Result<Option<TurnRow>, Refusal> {
        let id = id.to_string();
        Ok(self.rows.one(TURN, [("turn", Value::Text(&id))])?)
    }

    /// Everything `events` do to `turn`: what is decided is written, and
    /// what others read of it is said. `landed` is the step they came of.
    fn take(
        &self,
        mut turn: TurnRow,
        landed: Option<&Open>,
        events: Vec<TurnEvent>,
    ) -> Result<TurnRow, Refusal> {
        let was_live = turn.live;
        self.catches_up(&mut turn, landed)?;
        if let Some(of) = landed {
            if of.run.is_none() && of.work.calls() {
                // It may have started one all the same, and been refused the
                // answer.
                self.ends_started(&turn, &of.idem)?;
            }
            let outcome = if events.iter().any(is_unknown) {
                "uncertain"
            } else {
                "done"
            };
            // Whoever is first has done it.
            if self.settle(turn.id, of.seq, outcome)? == 0 {
                return Err(LANDED);
            }
            let raised = events.iter().find_map(|event| match event {
                TurnEvent::CardRaised { card, .. } => Some(*card),
                _ => None,
            });
            if let Some(call) = of.work.call() {
                self.made(turn.id, call, raised)?;
            }
        }
        let from = landed.map(|of| of.seq);
        let mut waiting: VecDeque<_> = events.into_iter().map(|event| (event, from)).collect();
        while let Some((event, from)) = waiting.pop_front() {
            let event = self.shared(turn.id, event)?;
            let raised = match &event {
                TurnEvent::CardRaised { call, card, .. } => Some((call.clone(), *card)),
                _ => None,
            };
            let mut early = None;
            if let (Some((_, card)), Some(seq)) = (&raised, from) {
                self.note_card(turn.id, seq, *card)?;
                early = self.settled_before(*card)?;
            }
            if let (Some(picture), Some(seq)) = (looked(&event), from) {
                self.note_picture(turn.id, seq, picture)?;
            }
            let (state, decided) = step(&turn.state, event);
            turn.state = state;
            let card = raised.as_ref().map(|(_, card)| *card);
            for decision in decided {
                waiting.extend(self.commit(&turn, decision, card)?);
            }
            // Its person was quicker than the answer that says it waits.
            // That does to the turn what a later answer does.
            if let (Some((call, _)), Some(SettledRow { outcome, said_yes })) = (raised, early) {
                let has_ended = matches!(turn.state.phase, Phase::Ended(_));
                if has_ended || self.may_go_on(&turn)? != GoOn::Never {
                    self.renews(&mut turn, said_yes);
                }
                let settled = TurnEvent::CardSettled { call, outcome };
                waiting.push_front((settled, None));
            }
        }
        self.finish(turn, was_live)
    }

    /// `event` as it is where it says that a call of `turn` came to a card which
    /// another call of it came to before: whoever is to do both says by that that they
    /// are the same, and that one is the first, whatever became of it by now.
    fn shared(&self, turn: TurnId, event: TurnEvent) -> Result<TurnEvent, Refusal> {
        let TurnEvent::CardRaised { call, card, read } = event else {
            return Ok(event);
        };
        let id = card.to_string();
        let asked: Option<StepRow> = self.rows.one(STEP_OF_CARD, [("card", Value::Text(&id))])?;
        let first = asked
            .filter(|step| step.turn == turn)
            .and_then(|it| it.call);
        Ok(match first.map(CallId).filter(|of| *of != call) {
            Some(of) => TurnEvent::CardShared { call, of, read },
            None => TurnEvent::CardRaised { call, card, read },
        })
    }

    /// Writes `turn` as it is now, and lets go of all it had if it ended.
    fn finish(&self, mut turn: TurnRow, was_live: bool) -> Result<TurnRow, Refusal> {
        turn.live = !matches!(turn.state.phase, Phase::Ended(_));
        if was_live && !turn.live {
            self.let_go(&turn)?;
        }
        let shown = shown(&turn.state);
        if turn.shown != shown {
            turn.seq = threads::next(self.rows, ThreadRef::Own(turn.thread))?;
            shown.clone_into(&mut turn.shown);
        }
        self.save(&turn)?;
        if was_live && !turn.live {
            if let Phase::Ended(EndReason::Failed(why)) = &turn.state.phase
                && why.reason == brain::SIGNED_OUT.reason
                && let Some(program) = &turn.brain_program
            {
                Programs::is_signed_out(self.rows, program)?;
            }
            // What it said and put there stands from here on.
            self.rows.signal(LISTED.within(self.rows.scope()));
            if let Some(why) = unanswered::unexplained(&turn.state.phase) {
                let (why, told) = (why.to_owned(), self.unexplained.clone());
                let counts = move |all: &mut Unexplained| *all.entry(why).or_default() += 1;
                self.tx.after_commit(move || told.send_modify(counts));
            }
        }
        // Whatever this did to its calls, none may be left that waits.
        self.is_calling()?;
        Ok(turn)
    }

    /// Writes one decision down, and does what is done with it at once: a
    /// message is posted, a held write's person is asked. What comes of
    /// that is answered, with the step it came of. A brain or a tool is
    /// called, and a write where others read is made, once this has
    /// committed.
    fn commit(
        &self,
        turn: &TurnRow,
        decision: Decision,
        raised: Option<CardId>,
    ) -> Result<Option<(TurnEvent, Option<u64>)>, Refusal> {
        let held = turn.state.held.as_ref().map(|held| held.call.0.as_str());
        let (name, call, outcome) = match &decision {
            Decision::CallBrain(_) => ("call_brain", None, "pending"),
            Decision::CallTool(call) => ("call_tool", Some(call.id.0.as_str()), "pending"),
            Decision::SayAloud { call, .. } => ("say_aloud", Some(call.0.as_str()), "pending"),
            Decision::PutTiles(spec) => ("put_tiles", Some(spec.call.0.as_str()), "pending"),
            Decision::PostMessage(message) => {
                if turn.state.omitted_history {
                    let body = "I left out some of your earlier messages to fit this request.";
                    let key = format!("{}:history:{}", turn.id, Digest::of(body.as_bytes()));
                    self.notice(turn, &key, body)?;
                }
                let by = By::Aqua {
                    person: turn.person,
                    turn: turn.id,
                    via: turn.via,
                    by: turn.by.as_ref(),
                    unbegun: None,
                    read: &turn.state.read_scopes,
                    key: None,
                };
                messages::add(self.rows, ThreadRef::Own(turn.thread), &by, message)?;
                ("post_message", None, "done")
            }
            Decision::RequestScopeCard(_) => ("request_scope_card", held, "done"),
            Decision::Wait(_) => ("wait", None, "done"),
            Decision::EndTurn(why) => {
                // The card waits for its person, whom nobody is there to
                // ask, and outlasts the turn. One that they were asked on, and
                // set aside, keeps its time.
                if let (EndReason::Waiting, Some(card)) = (why, raised) {
                    self.sanctum.cards().leave(self.tx, card)?;
                }
                ("end_turn", None, "done")
            }
        };
        let id = turn.id.to_string();
        let last: Option<StepRow> = self.rows.one(LAST_STEP, [("turn", Value::Text(&id))])?;
        let seq = last.map_or(1, |step| step.seq + 1);
        let idem = format!("{id}:{seq}");
        let row = [
            ("turn_id", Value::Text(&id)),
            ("seq", integer(seq)),
            ("decision", Value::Text(name)),
            ("call_id", maybe(call)),
            ("idem", Value::Text(&idem)),
            ("run_id", Value::Null),
            ("card_id", Value::Null),
            ("outcome", Value::Text(outcome)),
            ("at", integer(self.rows.now().0)),
        ];
        self.rows.run(ADD_STEP, row)?;
        match decision {
            Decision::RequestScopeCard(widening) => {
                Ok(Some((self.asks(turn, widening)?, Some(seq))))
            }
            _ => Ok(None),
        }
    }

    /// Asks the person of `turn` whether its held write may be made after
    /// all, and answers what that came to: the card they are asked on, or
    /// why they are not.
    fn asks(&self, turn: &TurnRow, widening: Widening) -> Result<TurnEvent, Refusal> {
        let held = turn.state.held.as_ref().ok_or(NOT_DECIDED)?;
        let (digest, facts) = asked_about(&held.write)?;
        let by = Actor::Turn {
            id: turn.id,
            person: turn.person,
        };
        // The same words to other readers are another question.
        let question = format!("{digest}\n{}", widening.audience_rev.0);
        let question = Digest::of(question.as_bytes());
        let cards = self.sanctum.cards();
        let fence = turn.fence;
        let number = asking::number(question, |it| cards.is_used_up(self.tx, by, fence, it))?;
        let line = Line {
            by,
            fence,
            number,
            code: asking::aqua(self.rows.scope()),
            entry: None,
            digest,
            kind: LineKind::Aloud { widening },
            facts,
            until: None,
        };
        let call = held.call.clone();
        let refused = |why| TurnEvent::ToolResult {
            call: call.clone(),
            result: ToolOutcome::Refused(why),
            read: ScopeSet::new(),
        };
        Ok(match cards.check(self.tx, line)? {
            // It was raised for what the turn wrote, from all the turn read.
            Checked::Asked(card) => TurnEvent::CardRaised {
                call,
                card,
                read: turn.state.read_scopes.clone(),
            },
            // What was cleared a moment ago was not, so nothing says it is.
            Checked::Allowed(_) => refused(NOT_CLEARED),
            // Sanctum's own facts stand first, and what is left of the card did
            // not hold the rest.
            Checked::Refused(why) if why.reason.as_str() == "line_not_shown" => {
                refused(DISCLOSURE_TOO_LONG)
            }
            Checked::Refused(why) => refused(why),
        })
    }

    /// Ends whatever an ended turn still had going, and says that it ended
    /// once it has for good: one that waits for its person at a card goes
    /// on as the same turn, and whoever hears that a turn ended takes back
    /// all that turn asked. A run that was started and never written down
    /// is found by the key of its step; one that was not started by now is
    /// refused, since the turn has no step open.
    fn let_go(&self, turn: &TurnRow) -> Result<(), Refusal> {
        let id = turn.id.to_string();
        for step in self.undone(turn.id)? {
            match step.run {
                Some(run) => self.opus.runs().end(self.rows, run)?,
                None => self.ends_started(turn, &step.idem)?,
            }
            self.settle(turn.id, step.seq, "dropped")?;
        }
        self.rows.run(DROP_LIVE, [("turn_id", Value::Text(&id))])?;
        if turn.state.phase == Phase::Ended(EndReason::Waiting) {
            return Ok(());
        }
        self.rows.emit(OutboxRecord {
            kind: ENDED,
            source_id: id,
            source_revision: Revision(turn.fence.get()),
            payload: serde_json::json!(TurnEnded { turn: turn.id }),
        })?;
        Ok(())
    }

    /// Ends whatever run of `turn`'s the step of the key `idem` started, and
    /// nobody has written down: the one that does it, and the one that asked
    /// first what its model takes.
    fn ends_started(&self, turn: &TurnRow, idem: &str) -> Result<(), Refusal> {
        let runs = self.opus.runs();
        for key in [idem, &brain::describing(idem)] {
            runs.end_by_key(self.rows, turn.person, key)?;
        }
        Ok(())
    }

    /// `call` of `turn` was made: what its person allowed it once on a card
    /// before is for no later call. But for `raised`, the card it waits at now,
    /// which they may have answered by then.
    fn made(&self, turn: TurnId, call: &CallId, raised: Option<CardId>) -> Result<(), Refusal> {
        let id = turn.to_string();
        let of = [("turn", Value::Text(&id)), ("call", Value::Text(&call.0))];
        let cards: Vec<NamedRow<CardId>> = self.rows.many(CARDS_OF_CALL, of)?;
        for NamedRow(card) in cards {
            if raised != Some(card) {
                self.sanctum.cards().made(self.tx, card)?;
            }
        }
        Ok(())
    }

    /// The steps of `turn` that are still to be done.
    fn undone(&self, turn: TurnId) -> Result<Vec<StepRow>, Refusal> {
        let id = turn.to_string();
        Ok(self
            .rows
            .many(PENDING_STEPS, [("turn", Value::Text(&id))])?)
    }

    /// Marks the step as `outcome` if it is not done, and answers how many
    /// it marked.
    fn settle(&self, turn: TurnId, seq: u64, outcome: &str) -> Result<u64, Refusal> {
        let id = turn.to_string();
        let row = [
            ("turn", Value::Text(&id)),
            ("seq", integer(seq)),
            ("outcome", Value::Text(outcome)),
        ];
        Ok(self.rows.run(SETTLE_STEP, row)?.0)
    }

    fn note_card(&self, turn: TurnId, seq: u64, card: CardId) -> Result<(), Refusal> {
        let (id, card) = (turn.to_string(), card.to_string());
        let row = [
            ("turn", Value::Text(&id)),
            ("seq", integer(seq)),
            ("card_id", Value::Text(&card)),
        ];
        self.rows.run(NOTE_CARD, row)?;
        Ok(())
    }

    fn note_picture(&self, turn: TurnId, seq: u64, picture: &Picture) -> Result<(), Refusal> {
        let (id, picture) = (turn.to_string(), written(picture)?);
        let row = [
            ("turn", Value::Text(&id)),
            ("seq", integer(seq)),
            ("picture", Value::Text(&picture)),
        ];
        self.rows.run(NOTE_PICTURE, row)?;
        Ok(())
    }

    /// Keeps `turn` where the home that opens again finds it, at the fence
    /// it has now.
    fn lives(&self, turn: &TurnRow) -> Result<(), Refusal> {
        let id = turn.id.to_string();
        let at = [
            ("turn_id", Value::Text(&id)),
            ("fence", integer(turn.fence.get())),
        ];
        if self.rows.run(SET_LIVE, at)?.0 > 0 {
            return Ok(());
        }
        let ScopeId::Athanor(athanor) = self.rows.scope() else {
            return Err(NOT_DECIDED);
        };
        let (athanor, person) = (athanor.to_string(), turn.person.to_string());
        let thread = turn.thread.to_string();
        let beside = turn.state.beside.map(|id| id.to_string());
        let [turn_id, fence] = at;
        let row = [
            turn_id,
            ("athanor_id", Value::Text(&athanor)),
            ("person_id", Value::Text(&person)),
            ("thread_id", Value::Text(&thread)),
            ("beside", maybe(beside.as_deref())),
            fence,
        ];
        self.rows.run(ADD_LIVE, row)?;
        Ok(())
    }

    /// Writes `turn` down, which `with` thinks for (`crew::thinks_with`).
    fn add(&self, turn: &TurnRow, with: Option<String>) -> Result<(), Refusal> {
        let (id, thread, person) = (
            turn.id.to_string(),
            turn.thread.to_string(),
            turn.person.to_string(),
        );
        let (state, read) = (written(&turn.state)?, written(&turn.state.read_scopes)?);
        let (posts, crew) = (written(&turn.posts)?, written(&turn.crew)?);
        let (began_with, missed) = (
            turn.began_with.as_ref().map(written).transpose()?,
            written(&turn.missed)?,
        );
        let standing = turn.standing().map(|id| id.to_string());
        let standing_rev = turn.via.and_then(|(_, by)| by);
        let standing_rev = standing_rev.map_or(Value::Null, |by| integer(by.0));
        let beside = turn.state.beside.map(|id| id.to_string());
        let by = turn.by.as_ref();
        let row = [
            ("turn_id", Value::Text(&id)),
            ("thread_id", Value::Text(&thread)),
            ("person_id", Value::Text(&person)),
            ("seq", integer(turn.seq.0)),
            ("asked", integer(turn.asked.0)),
            ("fence", integer(turn.fence.get())),
            ("live", integer(turn.live.into())),
            ("shown", Value::Text(stored(&turn.shown))),
            ("state", Value::Text(&state)),
            ("member", maybe(by.map(|by| by.name.as_str()))),
            ("called", maybe(by.map(|by| by.title.as_str()))),
            ("as_aqua", integer(by.is_some_and(|by| by.as_aqua).into())),
            ("standing_id", maybe(standing.as_deref())),
            ("standing_rev", standing_rev),
            ("beside", maybe(beside.as_deref())),
            ("read_scopes", Value::Text(&read)),
            ("ended", Value::Null),
            ("brain_program", maybe(turn.brain_program.as_deref())),
            ("brain_session", maybe(turn.brain_session.as_deref())),
            ("brain_began", maybe(turn.brain_began.as_deref())),
            ("brain_posts", Value::Text(&posts)),
            ("brain_heard", integer(turn.heard.0)),
            ("brain_unheard", integer(turn.unheard)),
            ("crew_revisions", Value::Text(&crew)),
            ("is_settled", integer(0)),
            ("began_with", maybe(began_with.as_deref())),
            ("brain_missed", Value::Text(&missed)),
            ("stopped_by", Value::Null),
            ("at", integer(turn.since)),
            ("record", integer(turn.record.0)),
            ("began_after", integer(turn.began_after.0)),
            ("thinks_with", maybe(with.as_deref())),
        ];
        self.rows.run(ADD_TURN, row)?;
        self.lives(turn)
    }

    fn save(&self, turn: &TurnRow) -> Result<(), Refusal> {
        let (id, state) = (turn.id.to_string(), written(&turn.state)?);
        let (read, posts) = (written(&turn.state.read_scopes)?, written(&turn.posts)?);
        let (with, missed) = (
            turn.began_with.as_ref().map(written).transpose()?,
            written(&turn.missed)?,
        );
        let is_settled = turn.state.settled().next().is_some();
        let stopped_by = turn.stopped_by.map(|id| id.to_string());
        let row = [
            ("turn", Value::Text(&id)),
            ("seq", integer(turn.seq.0)),
            ("asked", integer(turn.asked.0)),
            ("fence", integer(turn.fence.get())),
            ("live", integer(turn.live.into())),
            ("shown", Value::Text(stored(&turn.shown))),
            ("state", Value::Text(&state)),
            ("read_scopes", Value::Text(&read)),
            ("ended", maybe(ended(&turn.state.phase))),
            ("brain_session", maybe(turn.brain_session.as_deref())),
            ("brain_began", maybe(turn.brain_began.as_deref())),
            ("brain_posts", Value::Text(&posts)),
            ("brain_heard", integer(turn.heard.0)),
            ("brain_unheard", integer(turn.unheard)),
            ("is_settled", integer(is_settled.into())),
            ("began_with", maybe(with.as_deref())),
            ("brain_missed", Value::Text(&missed)),
            ("stopped_by", maybe(stopped_by.as_deref())),
            ("at", integer(turn.since)),
            ("record", integer(turn.record.0)),
            ("began_after", integer(turn.began_after.0)),
        ];
        self.rows.run(SAVE_TURN, row)?;
        self.rows.signal(EVENTS);
        Ok(())
    }
}

/// That `what` was not done, and why: what became of the card it waited at.
fn was_not_done(outcome: Settlement, what: &[String]) -> String {
    let (is_one, what) = (what.len() == 1, what.join(" and "));
    let was = if is_one { "was" } else { "were" };
    match outcome {
        Settlement::Unanswered => {
            format!("Nobody answered the card in time, so {what} {was} not done.")
        }
        Settlement::Gone => {
            let (needs, it) = if is_one {
                ("needs", "it")
            } else {
                ("need", "they")
            };
            format!("What {what} {needs} is no longer there, so {it} {was} not done.")
        }
        Settlement::Allowed | Settlement::Denied => {
            format!("{what} {was} not allowed, and {was} not done.")
        }
    }
}

/// The picture `event` says was looked at.
fn looked(event: &TurnEvent) -> Option<&Picture> {
    match event {
        TurnEvent::ToolResult {
            result: ToolOutcome::Looked { picture, .. },
            ..
        } => Some(picture),
        _ => None,
    }
}

/// Whose the answers in `before` are that `who` did not give, each by what they were
/// called then: a brain is told all of them as its own. It is taken from `room`.
fn by_others(before: &[MessageRow], who: &Who, room: &mut usize) -> Option<Message> {
    let others = before.iter().filter_map(|it| it.by.as_ref());
    let others: BTreeMap<_, _> = others
        .filter(|by| by.name != who.name)
        .map(|by| (&by.name, by))
        .collect();
    let says = others.into_values().map(|by| {
        let was = if by.as_aqua {
            "who was this person's Aqua then"
        } else {
            "another of this person's crew"
        };
        let title = quoted(&by.title);
        format!("Some earlier answers here are by {title}, {was}, and not by you.")
    });
    let body = says.collect::<Vec<_>>().join("\n");
    *room = room.saturating_sub(body.len());
    (!body.is_empty()).then_some(Message::Context { body })
}

/// A stored message as the brain of a turn asked beside `beside` is told it.
/// What its person points at is on the canvas of the thread they named: one
/// said aside may have been said beside another than the turn is.
fn told(
    rows: &impl ScopedRead,
    message: &MessageRow,
    beside: Option<SharedThreadId>,
) -> Result<Message, Refusal> {
    Ok(match message.author {
        Author::Aqua => Message::Aqua {
            body: message.body.clone(),
            calls: Vec::new(),
        },
        Author::Person => Message::Person {
            id: message.id,
            body: model_body(rows, message.id, message.body.clone())?,
            points: message.pointing.clone().map(|at| Pointed {
                at,
                on: match message.beside {
                    None => Board::Own,
                    there if there == beside => Board::Beside,
                    Some(_) => Board::Elsewhere,
                },
            }),
            sent: Some(sent(message)),
        },
        Author::Home => Message::Note {
            body: message.body.clone(),
            sent: Some(sent(message)),
        },
    })
}

/// When `message` was sent, as a brain is told it, and whose clock that is by:
/// its person's, the one a schedule goes by, or none that is known, in UTC.
fn sent(message: &MessageRow) -> String {
    const UNKNOWN: &str = "Your person's own clock is not known here.";
    let at = opus::by_clock(message.at.0, message.zone.unwrap_or(0));
    match (message.zone, message.author) {
        (Some(_), Author::Person) => format!("Sent on {at}, by your person's clock."),
        (Some(_), Author::Home | Author::Aqua) => {
            format!("Sent on {at}, by the clock that this schedule goes by. {UNKNOWN}")
        }
        (None, _) => format!("Sent on {at}. {UNKNOWN}"),
    }
}

/// An attachment-only message has a description for a brain that reads text.
fn model_body(
    rows: &impl ScopedRead,
    message: prima::MessageId,
    body: String,
) -> Result<String, Refusal> {
    if crate::ops::MessageSendArgs::has_words(&body) {
        return Ok(body);
    }
    let files = messages::attached(rows, message)?;
    if files.is_empty() {
        return Ok(body);
    }
    Ok(files
        .iter()
        .map(|file| format!("Attached file: {:?}.", file.name))
        .collect::<Vec<_>>()
        .join("\n"))
}

/// What a turn is begun by: the message it answers.
fn asked(rows: &impl ScopedRead, question: MessageRow) -> Result<TurnEvent, Refusal> {
    Ok(match (question.author, question.surface.as_str()) {
        (Author::Home, "schedule" | "webhook") => TurnEvent::ScheduleFired(ScheduleNote {
            schedule: question
                .via
                .map_or_else(String::new, |(id, _)| id.to_string()),
            sent: Some(sent(&question)),
            body: question.body,
        }),
        _ => {
            let beside = question.beside;
            TurnEvent::UserMessage(told(rows, &question, beside)?)
        }
    })
}
