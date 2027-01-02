// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The programs of a home and their sessions, as their rows say.
//!
//! What a person said of a program, and each session of one, is a row of
//! their athanor and is read and written there alone. Beside those the home
//! has two lists of its own, of ids and nothing else: the sessions that go
//! on or whose process is still to be ended (`opus_attached`), and the
//! folders its programs keep (`opus_folders`).

use std::collections::BTreeSet;

use arca::{AthanorTx, HomeRead, Record, Row, ScopedRead, ScopedTx, StoreError, Value};
use prima::{AthanorId, Generation, PersonId, RunId, Seq, StandingId};
use sanctum::cards;

use crate::core::program::Definition;
use crate::core::session::{Faults, Opened, Over, Stands, State};
use crate::locus::backends::message::Mode;
use crate::ops::program::Way;
use crate::rows::{HomeLooks, HomeRows};
use crate::tables::{
    ACCOUNT, ADD_ATTACHED, ADD_FOLDER, ADD_PROGRAM, ADD_SESSION, ADD_UNHEARD, ANOTHER_ACCOUNT,
    ASK_ATTACHED, ATTACHED, ATTACHED_BEFORE, ATTACHED_NOW, ATTACHED_UNDER, CLOSED, CLOSES_OWED,
    DETACHED, DROP_FOLDER, DROP_PROGRAM, DROP_SESSION, DROP_UNHEARD, DROP_UNHEARD_OF, END_ATTACHED,
    END_SESSION, FAULTS_OF, FIRST_SESSION_END, FOLDER_OF, FOLDERS, HAS_ATHANOR, HEARD_OUT,
    HOLDS_SESSION, NEXT_VERSION, OPEN_OF_VERSION, OpusTables, PROGRAM, PROGRAM_BY_KEY, PROGRAM_OF,
    PROGRAMS, RUNS_SESSION, SESSION, SESSION_BY_KEY, SESSIONS_OF, SET_FOLDER, SET_PROGRAM,
    SHOWN_VERSION, TAKE_ATTACHED, TAKE_SESSION, UNHEARD, UNWRITTEN_ENDS, WRITTEN_END,
};

/// A row that does not read as what was written there.
pub(crate) const CORRUPT: StoreError = StoreError::Corrupt {
    statement: "opus_programs",
};

fn natural(row: &Row<'_>, name: &str) -> Result<u64, StoreError> {
    u64::try_from(row.integer(name)?).map_err(|_| CORRUPT)
}

/// What is stored of a number: every one here is far below the most a row
/// holds.
fn stored(number: u64) -> Value<'static> {
    Value::Integer(i64::try_from(number).unwrap_or(i64::MAX))
}

fn optional(row: &Row<'_>, name: &str) -> Result<Option<String>, StoreError> {
    match row.get(name)? {
        Value::Null => Ok(None),
        Value::Text(text) => Ok(Some(text.to_owned())),
        _ => Err(CORRUPT),
    }
}

fn text(value: &Option<String>) -> Value<'_> {
    value.as_deref().map_or(Value::Null, Value::Text)
}

fn id<T, E>(text: &str, read: impl FnOnce(&str) -> Result<T, E>) -> Result<T, StoreError> {
    read(text).map_err(|_| CORRUPT)
}

fn generation(row: &Row<'_>) -> Result<Generation, StoreError> {
    Generation::new(natural(row, "generation")?).ok_or(CORRUPT)
}

pub(crate) const fn way_name(way: Way) -> &'static str {
    match way {
        Way::Terminal => "terminal",
        Way::Mcp => "mcp",
        Way::Brain => "brain",
    }
}

/// None is of a row that says `browser`: no program can be used so.
fn way(row: &Row<'_>) -> Result<Option<Way>, StoreError> {
    let name = row.text("way")?;
    let all = [Way::Terminal, Way::Mcp, Way::Brain];
    let found = all.into_iter().find(|way| way_name(*way) == name);
    (found.is_some() || name == "browser")
        .then_some(found)
        .ok_or(CORRUPT)
}

struct Count(u64);

impl Record for Count {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        natural(row, "n").map(Self)
    }
}

/// A program as its person has it.
#[derive(Clone)]
pub(crate) struct Program {
    pub(crate) name: String,
    /// What the backends service knows it by, for as long as it is there.
    pub(crate) server: String,
    /// None of one that can no longer be used: it is there to be removed.
    pub(crate) way: Option<Way>,
    pub(crate) definition: Definition,
    pub(crate) revision: u64,
    /// Of its definition as the service is told it: each change is another.
    pub(crate) epoch: u64,
    /// The folder it keeps, by the name the service knows it by.
    pub(crate) folder: Option<String>,
    /// What the service was given of its person's vault for a version of it,
    /// and which that was, as `environment` writes it. None until one was.
    pub(crate) shown: Option<String>,
    pub(crate) faults: Faults,
}

impl Record for Program {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let definition = serde_json::from_str(row.text("definition")?);
        Ok(Self {
            name: row.text("name")?.to_owned(),
            server: row.text("server_id")?.to_owned(),
            way: way(row)?,
            definition: definition.map_err(|_| CORRUPT)?,
            revision: natural(row, "revision")?,
            epoch: natural(row, "epoch")?,
            folder: optional(row, "folder_id")?,
            shown: optional(row, "shown")?,
            faults: Faults {
                count: natural(row, "faults")?,
                last_at: natural(row, "faulted_at")?,
                ever: natural(row, "fault_no")?,
            },
        })
    }
}

/// The program `name` as its person signed for it, for one that is given a
/// credential: in its environment, or on what it asks a provider. `server` is
/// what it is known by at the service.
pub(super) fn as_signed(
    (name, server): (&str, &str),
    way: Option<Way>,
    definition: &Definition,
) -> Result<Option<cards::Program>, StoreError> {
    let shown = definition.shown().map(|(variable, entry, named)| {
        let (variable, named) = (variable.to_owned(), named.map(str::to_owned));
        cards::EntryField {
            variable,
            entry,
            named,
        }
    });
    let environment: Vec<_> = shown.collect();
    let keys = definition.keys.iter().map(|key| cards::ProgramKey {
        provider: key.provider.said(),
        entry: key.entry,
        url: key.url.clone(),
        placement: key.provider.placed(),
        asks: key.provider.asks(),
    });
    let keys: Vec<_> = keys.collect();
    if environment.is_empty() && keys.is_empty() {
        return Ok(None);
    }
    let digest = definition.digest(way);
    Ok(Some(cards::Program {
        name: name.to_owned(),
        server: server.to_owned(),
        definition: digest.map_err(|_| StoreError::Internal)?,
        environment,
        keys,
    }))
}

impl Program {
    /// The same of this one.
    pub(crate) fn as_signed(&self) -> Result<Option<cards::Program>, StoreError> {
        as_signed((&self.name, &self.server), self.way, &self.definition)
    }
}

pub(crate) fn program(rows: &impl ScopedRead, name: &str) -> Result<Option<Program>, StoreError> {
    rows.one(PROGRAM, [("name", Value::Text(name))])
}

/// The program the backends service knows by `server`.
pub(crate) fn program_of(
    rows: &impl ScopedRead,
    server: &str,
) -> Result<Option<Program>, StoreError> {
    rows.one(PROGRAM_OF, [("server_id", Value::Text(server))])
}

pub(crate) fn programs(rows: &impl ScopedRead) -> Result<Vec<Program>, StoreError> {
    rows.many(PROGRAMS, ())
}

/// The program that was made, or last changed, under `key`.
pub(crate) fn program_by_key(
    rows: &impl ScopedRead,
    key: &str,
) -> Result<Option<Program>, StoreError> {
    rows.one(PROGRAM_BY_KEY, [("call_key", Value::Text(key))])
}

fn written(definition: &Definition) -> Result<String, StoreError> {
    serde_json::to_string(definition).map_err(|_| StoreError::Internal)
}

pub(crate) fn add_program(
    rows: &impl ScopedTx,
    program: &Program,
    key: &Option<String>,
) -> Result<(), StoreError> {
    let way = program.way.ok_or(StoreError::Internal)?;
    let definition = written(&program.definition)?;
    let row = [
        ("name", Value::Text(&program.name)),
        ("server_id", Value::Text(&program.server)),
        ("way", Value::Text(way_name(way))),
        ("definition", Value::Text(&definition)),
        ("revision", stored(program.revision)),
        ("epoch", stored(program.epoch)),
        ("folder_id", text(&program.folder)),
        ("shown", text(&program.shown)),
        ("faults", stored(program.faults.count)),
        ("faulted_at", stored(program.faults.last_at)),
        ("fault_no", stored(program.faults.ever)),
        ("call_key", text(key)),
    ];
    rows.run(ADD_PROGRAM, row).map(drop)
}

/// Has `program` be as it says from here on, if it is still at the revision
/// `seen`. True when it was.
pub(crate) fn set_program(
    rows: &impl ScopedTx,
    program: &Program,
    seen: u64,
    key: &Option<String>,
) -> Result<bool, StoreError> {
    let definition = written(&program.definition)?;
    let now = [
        ("definition", Value::Text(&definition)),
        ("folder_id", text(&program.folder)),
        ("call_key", text(key)),
        ("name", Value::Text(&program.name)),
        ("revision", stored(program.revision)),
        ("seen", stored(seen)),
    ];
    Ok(rows.run(SET_PROGRAM, now)?.0 > 0)
}

/// The program `name` keeps `folder` from here on, in the place of the one it
/// had.
pub(crate) fn set_folder(rows: &impl ScopedTx, name: &str, folder: &str) -> Result<(), StoreError> {
    let now = [
        ("folder_id", Value::Text(folder)),
        ("name", Value::Text(name)),
    ];
    rows.run(SET_FOLDER, now).map(drop)
}

struct Account(String);

impl Record for Account {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self(row.text("account")?.to_owned()))
    }
}

/// Which of its accounts the program `name` may be signed in to, by the program
/// itself and how often that may have become another (`another_account`).
pub(crate) fn account(rows: &impl ScopedRead, name: &str) -> Result<Option<String>, StoreError> {
    let account: Option<Account> = rows.one(ACCOUNT, [("name", Value::Text(name))])?;
    Ok(account.map(|account| account.0))
}

/// Whom the program `server` is signed in as may be another from here on. One
/// that is changed is so by that (`set_program`).
pub(crate) fn another_account(rows: &impl ScopedTx, server: &str) -> Result<(), StoreError> {
    rows.run(ANOTHER_ACCOUNT, [("server_id", Value::Text(server))])
        .map(drop)
}

/// Forgets `program`, and which processes of it were not heard out.
pub(crate) fn drop_program(rows: &impl ScopedTx, program: &Program) -> Result<(), StoreError> {
    rows.run(
        DROP_UNHEARD_OF,
        [("server_id", Value::Text(&program.server))],
    )?;
    rows.run(DROP_PROGRAM, [("name", Value::Text(&program.name))])
        .map(drop)
}

/// `session` goes on with what ran under `key` of the program `server`, and is
/// not heard out. True where that before it was not either.
pub(crate) fn goes_on_with(
    rows: &impl ScopedTx,
    (server, key): (&str, &str),
    session: RunId,
) -> Result<bool, StoreError> {
    let (session, of) = (session.to_string(), || {
        [
            ("server_id", Value::Text(server)),
            ("process_key", Value::Text(key)),
        ]
    });
    let before: Option<Named> = rows.one(UNHEARD, of())?;
    rows.run(DROP_UNHEARD, of())?;
    let [server, key] = of();
    rows.run(
        ADD_UNHEARD,
        [server, key, ("session_id", Value::Text(&session))],
    )?;
    Ok(before.is_some())
}

/// All of what `session` said that ran under `key` of the program `server` was
/// heard.
pub(crate) fn heard_out(
    rows: &impl ScopedTx,
    (server, key): (&str, &str),
    session: RunId,
) -> Result<(), StoreError> {
    let session = session.to_string();
    let of = [
        ("server_id", Value::Text(server)),
        ("process_key", Value::Text(key)),
        ("session_id", Value::Text(&session)),
    ];
    rows.run(HEARD_OUT, of).map(drop)
}

/// A session as its athanor's rows have it.
#[derive(Clone)]
pub(crate) struct Session {
    pub(crate) id: RunId,
    pub(crate) server: String,
    /// How it is used, whatever its program is used as.
    pub(crate) way: Way,
    pub(crate) generation: Generation,
    pub(crate) epoch: u64,
    pub(crate) state: State,
    pub(crate) reason: Option<Over>,
    pub(crate) opened: Opened,
    /// Whether it is there for one question alone, and for nobody to look at.
    pub(crate) once: bool,
}

impl Record for Session {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            id: id(row.text("session_id")?, RunId::parse)?,
            server: row.text("server_id")?.to_owned(),
            way: way(row)?.ok_or(CORRUPT)?,
            generation: generation(row)?,
            epoch: natural(row, "epoch")?,
            state: State::from_name(row.text("state")?).ok_or(CORRUPT)?,
            reason: optional(row, "reason")?.map(Over::written),
            opened: Opened {
                at: natural(row, "opened_at")?,
                after: natural(row, "fault_no")?,
            },
            once: natural(row, "once")? != 0,
        })
    }
}

impl Session {
    /// It as whoever asks something of it finds it, beside its program.
    pub(crate) fn stands(&self, program: &Program) -> Stands {
        Stands {
            state: self.state,
            generation: self.generation,
            epoch: self.epoch,
            program_epoch: program.epoch,
        }
    }
}

pub(crate) fn session(rows: &impl ScopedRead, id: RunId) -> Result<Option<Session>, StoreError> {
    let id = id.to_string();
    rows.one(SESSION, [("session_id", Value::Text(&id))])
}

/// The session that was opened under `key`.
pub(crate) fn session_by_key(
    rows: &impl ScopedRead,
    key: &str,
) -> Result<Option<Session>, StoreError> {
    rows.one(SESSION_BY_KEY, [("call_key", Value::Text(key))])
}

/// The sessions of a program: those that go on, the last one opened first,
/// and then the others, the last one that ended first.
pub(crate) fn sessions_of(
    rows: &impl ScopedRead,
    server: &str,
) -> Result<Vec<Session>, StoreError> {
    rows.many(SESSIONS_OF, [("server_id", Value::Text(server))])
}

/// Whether `session` is one of this athanor's that is open, and is held at
/// `generation`.
pub(crate) fn holds(
    rows: &impl ScopedRead,
    session: RunId,
    generation: Generation,
) -> Result<bool, StoreError> {
    let session = session.to_string();
    let held = [
        ("session_id", Value::Text(&session)),
        ("generation", stored(generation.get())),
    ];
    let held: Option<Count> = rows.one(HOLDS_SESSION, held)?;
    Ok(held.is_some_and(|held| held.0 > 0))
}

/// What is written down of a session before its process is asked for.
pub(crate) struct Opens<'a> {
    pub(crate) id: RunId,
    pub(crate) person: PersonId,
    pub(crate) standing: Option<StandingId>,
    pub(crate) program: &'a Program,
    pub(crate) way: Way,
    pub(crate) call_key: Option<String>,
    /// The generation of the home that opens it.
    pub(crate) opening: u64,
    /// What its process runs under. One runs under each at a time.
    pub(crate) process_key: &'a str,
    /// As it is in `Session`.
    pub(crate) once: bool,
}

/// How the process of a session used as `way` is spoken to.
pub(crate) const fn mode(way: Way) -> Mode {
    match way {
        Way::Mcp | Way::Brain => Mode::Run,
        Way::Terminal => Mode::Terminal,
    }
}

pub(crate) fn add_session(rows: &AthanorTx<'_, '_>, new: &Opens<'_>) -> Result<(), StoreError> {
    let (id, person) = (new.id.to_string(), new.person.to_string());
    let athanor = rows.scope().to_string();
    let standing = new.standing.map(|standing| standing.to_string());
    let first = stored(Generation::FIRST.get());
    let row = [
        ("session_id", Value::Text(&id)),
        ("server_id", Value::Text(&new.program.server)),
        ("way", Value::Text(way_name(new.way))),
        ("generation", first),
        ("epoch", stored(new.program.epoch)),
        ("folder_id", text(&new.program.folder)),
        ("state", Value::Text(State::Opening.name())),
        ("reason", Value::Null),
        ("call_key", text(&new.call_key)),
        ("opened_at", stored(rows.now().0)),
        ("fault_no", stored(new.program.faults.ever)),
        ("ended_no", Value::Null),
        ("once", Value::Integer(i64::from(new.once))),
    ];
    ScopedTx::run(rows, ADD_SESSION, row)?;
    let attached = [
        ("session_id", Value::Text(&id)),
        ("athanor_id", Value::Text(&athanor)),
        ("person_id", Value::Text(&person)),
        ("standing_id", text(&standing)),
        ("server_id", Value::Text(&new.program.server)),
        ("generation", first),
        ("epoch", stored(new.program.epoch)),
        ("opening", stored(new.opening)),
        ("folder_id", text(&new.program.folder)),
        ("process_key", Value::Text(new.process_key)),
        ("mode", Value::Text(mode(new.way).name())),
        ("lifetime", Value::Null),
        ("ended", Value::Null),
        ("written", Value::Integer(0)),
        ("close_owed", Value::Integer(0)),
        ("record", stored(rows.last_record()?.0)),
    ];
    HomeRows::run(rows, ADD_ATTACHED, attached).map(drop)
}

/// The process of `session` is about to be asked for as `lifetime`. False
/// when it has ended.
pub(crate) fn asks(
    home: &impl HomeRows,
    session: RunId,
    lifetime: &str,
) -> Result<bool, StoreError> {
    let session = session.to_string();
    let asked = [
        ("lifetime", Value::Text(lifetime)),
        ("session_id", Value::Text(&session)),
    ];
    Ok(home.run(ASK_ATTACHED, asked)?.0 > 0)
}

/// The service said that the process of `session` runs.
pub(crate) fn runs(rows: &impl ScopedTx, session: RunId) -> Result<(), StoreError> {
    let session = session.to_string();
    rows.run(RUNS_SESSION, [("session_id", Value::Text(&session))])
        .map(drop)
}

/// `session` is held at `generation` from here on.
pub(crate) fn takes(
    rows: &AthanorTx<'_, '_>,
    session: RunId,
    generation: Generation,
) -> Result<(), StoreError> {
    let session = session.to_string();
    let taken = || {
        [
            ("generation", stored(generation.get())),
            ("session_id", Value::Text(&session)),
        ]
    };
    ScopedTx::run(rows, TAKE_SESSION, taken())?;
    HomeRows::run(rows, TAKE_ATTACHED, taken()).map(drop)
}

/// Writes down in its athanor how a session ended, unless its rows say so
/// already. True when they did not.
pub(crate) fn end(rows: &impl ScopedTx, session: RunId, over: &Over) -> Result<bool, StoreError> {
    let session = session.to_string();
    let ended = [
        ("reason", Value::Text(over.word())),
        ("session_id", Value::Text(&session)),
    ];
    Ok(rows.run(END_SESSION, ended)?.0 > 0)
}

/// The sessions of the program `server` that go on and are of its version
/// `epoch`.
pub(crate) fn open_of_version(
    rows: &impl ScopedRead,
    server: &str,
    epoch: u64,
) -> Result<Vec<RunId>, StoreError> {
    let version = [("server_id", Value::Text(server)), ("epoch", stored(epoch))];
    rows.many(OPEN_OF_VERSION, version).map(named)
}

/// Whether no session of the program `server` goes on that is of its version
/// `epoch`. That version is over then, and the next session of the program
/// is of another: nothing that is still to be done about the last ones can
/// be about that one.
pub(crate) fn version_over(
    rows: &impl ScopedTx,
    server: &str,
    epoch: u64,
) -> Result<bool, StoreError> {
    let is_over = open_of_version(rows, server, epoch)?.is_empty();
    if is_over {
        // One that was changed since, or is gone, has no more of it.
        let version = [("server_id", Value::Text(server)), ("epoch", stored(epoch))];
        rows.run(NEXT_VERSION, version)?;
    }
    Ok(is_over)
}

/// What the service was given for the version of the program `server` is
/// `shown` from here on.
pub(crate) fn is_shown(rows: &impl ScopedTx, server: &str, shown: &str) -> Result<(), StoreError> {
    let now = [
        ("shown", Value::Text(shown)),
        ("server_id", Value::Text(server)),
    ];
    rows.run(SHOWN_VERSION, now).map(drop)
}

/// The program `server` has these faults from here on. One that is gone has
/// none.
pub(crate) fn has_faults(
    rows: &impl ScopedTx,
    server: &str,
    faults: Faults,
) -> Result<(), StoreError> {
    let now = [
        ("faults", stored(faults.count)),
        ("faulted_at", stored(faults.last_at)),
        ("fault_no", stored(faults.ever)),
        ("server_id", Value::Text(server)),
    ];
    rows.run(FAULTS_OF, now).map(drop)
}

/// Ends a session in the home's own list, unless it has ended. `written` is
/// whether its athanor's rows say so too. True when this ended it.
pub(crate) fn end_attached(
    home: &impl HomeRows,
    session: RunId,
    over: &Over,
    written: bool,
) -> Result<bool, StoreError> {
    let session = session.to_string();
    let ended = [
        ("ended", Value::Text(over.word())),
        ("written", Value::Integer(i64::from(written))),
        ("session_id", Value::Text(&session)),
    ];
    let ended = home.run(END_ATTACHED, ended)?.0 > 0;
    // One whose process was never asked for is owed nothing.
    home.run(DETACHED, ())?;
    Ok(ended)
}

/// Forgets a session that has ended.
pub(crate) fn drop_session(rows: &impl ScopedTx, session: RunId) -> Result<(), StoreError> {
    let session = session.to_string();
    rows.run(DROP_SESSION, [("session_id", Value::Text(&session))])
        .map(drop)
}

/// A session of the home's own list, and the process it was asked for as.
#[derive(Clone)]
pub(crate) struct Attached {
    pub(crate) id: RunId,
    pub(crate) athanor: AthanorId,
    pub(crate) person: PersonId,
    pub(crate) generation: Generation,
    pub(crate) server: String,
    pub(crate) epoch: u64,
    /// The generation of the home that asked for it.
    pub(crate) opening: u64,
    pub(crate) folder: Option<String>,
    pub(crate) process_key: String,
    pub(crate) mode: Mode,
    pub(crate) lifetime: Option<String>,
}

impl Record for Attached {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let mode = row.text("mode")?;
        let mode = Mode::ALL.iter().copied().find(|it| it.name() == mode);
        Ok(Self {
            id: id(row.text("session_id")?, RunId::parse)?,
            athanor: id(row.text("athanor_id")?, AthanorId::parse)?,
            person: id(row.text("person_id")?, PersonId::parse)?,
            generation: generation(row)?,
            server: row.text("server_id")?.to_owned(),
            epoch: natural(row, "epoch")?,
            opening: natural(row, "opening")?,
            folder: optional(row, "folder_id")?,
            process_key: row.text("process_key")?.to_owned(),
            mode: mode.ok_or(CORRUPT)?,
            lifetime: optional(row, "lifetime")?,
        })
    }
}

struct Named(RunId);

impl Record for Named {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        id(row.text("session_id")?, RunId::parse).map(Self)
    }
}

fn named(found: Vec<Named>) -> Vec<RunId> {
    found.into_iter().map(|session| session.0).collect()
}

/// A session that has not ended, whoever's it is.
pub(crate) fn attached(
    home: &impl HomeRows,
    session: RunId,
) -> Result<Option<Attached>, StoreError> {
    let session = session.to_string();
    home.one(ATTACHED, [("session_id", Value::Text(&session))])
}

/// Some of the sessions another opening of the home than `opening` left.
pub(crate) fn attached_before(
    home: &impl HomeRows,
    opening: u64,
) -> Result<Vec<RunId>, StoreError> {
    home.many(ATTACHED_BEFORE, [("opening", stored(opening))])
        .map(named)
}

/// Every session that has not ended.
pub(crate) fn attached_now(home: &HomeRead<'_, '_, OpusTables>) -> Result<Vec<RunId>, StoreError> {
    home.many(ATTACHED_NOW, ()).map(named)
}

/// The sessions of `athanor` that have not ended and began before the record
/// at `before`: those `standing` started, or every one.
pub(crate) fn attached_under(
    home: &impl HomeRows,
    athanor: AthanorId,
    standing: Option<StandingId>,
    before: Seq,
) -> Result<Vec<RunId>, StoreError> {
    let (athanor, standing) = (athanor.to_string(), standing.map(|it| it.to_string()));
    let under = [
        ("athanor_id", Value::Text(&athanor)),
        ("standing_id", text(&standing)),
        ("before", stored(before.0)),
    ];
    home.many(ATTACHED_UNDER, under).map(named)
}

/// The sessions whose process the service is still to be told to end.
pub(crate) fn closes_owed(
    home: &HomeRead<'_, '_, OpusTables>,
) -> Result<Vec<Attached>, StoreError> {
    home.many(CLOSES_OWED, ())
}

/// The service holds nothing of the process of `session` any more.
pub(crate) fn closed(home: &impl HomeRows, session: RunId) -> Result<(), StoreError> {
    let session = session.to_string();
    home.run(CLOSED, [("session_id", Value::Text(&session))])?;
    home.run(DETACHED, ()).map(drop)
}

struct Unwritten(RunId, Over);

impl Record for Unwritten {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let over = Over::written(row.text("ended")?.to_owned());
        Ok(Self(Named::read(row)?.0, over))
    }
}

/// The ends of this athanor's sessions that its own rows do not say yet.
pub(crate) fn unwritten(rows: &impl ScopedRead) -> Result<Vec<(RunId, Over)>, StoreError> {
    let found: Vec<Unwritten> = rows.many(UNWRITTEN_ENDS, ())?;
    Ok(found.into_iter().map(|it| (it.0, it.1)).collect())
}

/// How `session` ended, where only the home's own list says it.
pub(crate) fn first_end(home: &impl HomeRows, session: RunId) -> Result<Option<Over>, StoreError> {
    let session = session.to_string();
    let found: Option<Unwritten> =
        home.one(FIRST_SESSION_END, [("session_id", Value::Text(&session))])?;
    Ok(found.map(|it| it.1))
}

/// Its athanor's rows say how `session` ended.
pub(crate) fn written_end(home: &impl HomeRows, session: RunId) -> Result<(), StoreError> {
    let session = session.to_string();
    home.run(WRITTEN_END, [("session_id", Value::Text(&session))])?;
    home.run(DETACHED, ()).map(drop)
}

/// A program of `athanor` keeps the folder `folder` from here on.
pub(crate) fn add_folder(
    home: &impl HomeRows,
    folder: &str,
    athanor: AthanorId,
) -> Result<(), StoreError> {
    let athanor = athanor.to_string();
    let kept = [
        ("folder_id", Value::Text(folder)),
        ("athanor_id", Value::Text(&athanor)),
    ];
    home.run(ADD_FOLDER, kept).map(drop)
}

/// No program keeps `folder` any more. What there is of it is owed its removal
/// by whichever Locus has it.
pub(crate) fn drop_folder(home: &impl HomeRows, folder: &str) -> Result<(), StoreError> {
    let of: Option<OfAthanor> = home.one(FOLDER_OF, [("folder_id", Value::Text(folder))])?;
    if let Some(OfAthanor(athanor)) = of {
        crate::loci::rows::leaves(home, athanor)?;
    }
    home.run(DROP_FOLDER, [("folder_id", Value::Text(folder))])
        .map(drop)
}

struct OfAthanor(AthanorId);

impl Record for OfAthanor {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        id(row.text("athanor_id")?, AthanorId::parse).map(Self)
    }
}

struct Folder(String);

impl Record for Folder {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self(row.text("folder_id")?.to_owned()))
    }
}

/// Every folder a program of the home keeps.
pub(crate) fn folders(home: &impl HomeLooks) -> Result<BTreeSet<String>, StoreError> {
    let found: Vec<Folder> = home.looks(FOLDERS, ())?;
    Ok(found.into_iter().map(|folder| folder.0).collect())
}

/// Whether anything is counted for an athanor `athanor`, by the id the service has
/// it under: from soon after it was made until it is erased.
pub(crate) fn has_athanor(home: &impl HomeLooks, athanor: &str) -> Result<bool, StoreError> {
    let found: Option<Count> = home.look(HAS_ATHANOR, [("athanor_id", Value::Text(athanor))])?;
    Ok(found.is_some_and(|found| found.0 > 0))
}
