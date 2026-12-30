// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The servers of a person's athanor and what each offers, as their rows say
//! it, and the home's own list of when each is asked again.

use std::collections::BTreeMap;

use arca::{HomeRead, HomeTx, Record, Row, ScopedRead, ScopedTx, StoreError, Value};
use prima::digest::Digest;
use prima::{AthanorId, Generation, PersonId, RunId};
use sanctum::cards::ToolServer;

use crate::core::tools::Declared;
use crate::ops::toolserver::{Address, At, FailingFor, ServerState};
use crate::programs::rows::{Program, program};
use crate::tables::{
    ADD_TOOL, ADD_TOOL_ASK, ADD_TOOL_SERVER, DROP_TOOL, DROP_TOOL_ASK, DROP_TOOL_SERVER,
    DROP_TOOLS, DUE_TOOL_ASKS, NEXT_TOOL_ASK, OpusTables, SET_TOOL_ASK, SET_TOOL_SERVER,
    SET_TOOL_SERVER_STATE, TOOL, TOOL_ASK, TOOL_DIGESTS, TOOL_SERVER, TOOL_SERVER_ASKED,
    TOOL_SERVER_CALLED, TOOL_SERVERS, TOOLS_AFTER,
};

/// A row that does not read as what was written there.
pub(super) const CORRUPT: StoreError = StoreError::Corrupt {
    statement: "opus_tool_servers",
};

/// A column that may hold nothing.
fn maybe<'r>(row: &Row<'r>, name: &str) -> Result<Option<&'r str>, StoreError> {
    match row.get(name)? {
        Value::Null => Ok(None),
        Value::Text(text) => Ok(Some(text)),
        _ => Err(CORRUPT),
    }
}

fn count(row: &Row<'_>, name: &str) -> Result<u64, StoreError> {
    u64::try_from(row.integer(name)?).map_err(|_| CORRUPT)
}

/// A time that may not have come.
fn time(row: &Row<'_>, name: &str) -> Result<Option<u64>, StoreError> {
    match row.get(name)? {
        Value::Null => Ok(None),
        _ => count(row, name).map(Some),
    }
}

/// What is stored of a number: every one here is far below the most a row
/// holds.
fn number(number: u64) -> Value<'static> {
    Value::Integer(i64::try_from(number).unwrap_or(i64::MAX))
}

fn or_null(text: Option<&str>) -> Value<'_> {
    text.map_or(Value::Null, Value::Text)
}

/// The reason a row names. One it has no more is none that is known.
fn named(reason: &str) -> Option<FailingFor> {
    serde_json::from_value(reason.into()).ok()
}

fn digest(text: &str) -> Result<Digest, StoreError> {
    Digest::parse(text).map_err(|_| CORRUPT)
}

pub(super) fn json<T: serde::Serialize>(value: &T) -> Result<String, StoreError> {
    serde_json::to_string(value).map_err(|_| StoreError::Internal)
}

/// The server `name` as its person signed for it, by which the vault gives it
/// the credential they attached, or none where none is attached.
pub(super) fn as_signed(
    name: &str,
    at: &At,
    patterns: Option<&Vec<String>>,
) -> Result<Option<ToolServer>, StoreError> {
    let At::Url(Address {
        url,
        attached: Some(attached),
    }) = at
    else {
        return Ok(None);
    };
    Ok(Some(ToolServer {
        name: name.to_owned(),
        definition: Digest::of(json(&(name, at, patterns))?.as_bytes()),
        url: url.clone(),
        entry: attached.entry,
        placement: super::placed(attached).map_err(|_| CORRUPT)?,
    }))
}

/// A server its person connected.
#[derive(Clone)]
pub(super) struct Server {
    pub(super) name: String,
    /// What it is asked by with nobody there. A call finds how it is spoken
    /// to by it too.
    pub(super) ask: RunId,
    pub(super) at: At,
    /// The same as its row has it.
    pub(super) reached: String,
    pub(super) patterns: Option<Vec<String>>,
    pub(super) revision: u64,
    pub(super) state: ServerState,
    pub(super) reason: Option<FailingFor>,
    /// Of all it last said it offers.
    pub(super) offers: Option<Digest>,
    pub(super) tools: u64,
    /// The program it is now, for one that is a program which is there.
    pub(super) runs: Option<Runs>,
    /// The program that last answered, or did not.
    answered_by: Option<Digest>,
}

/// A program, as one transaction found it.
#[derive(Clone, PartialEq, Eq)]
pub(super) struct Runs {
    /// Of which program it is and how it is defined: another of its name is
    /// another, and so is this one defined otherwise.
    digest: Digest,
    /// Of its row: it may have been another in between and be as it was.
    revision: u64,
}

impl Runs {
    fn of(program: &Program) -> Result<Self, StoreError> {
        let defined = program.definition.digest(program.way);
        let defined = defined.map_err(|_| StoreError::Internal)?.to_string();
        Ok(Self {
            digest: Digest::of(json(&(&program.server, defined))?.as_bytes()),
            revision: program.revision,
        })
    }
}

impl Server {
    /// It as it is while its program is the one `rows` has now. What another
    /// said or did is not its own: nobody has asked this one anything.
    fn now(mut self, rows: &impl ScopedRead) -> Result<Self, StoreError> {
        if let At::Program(name) = &self.at {
            let program = program(rows, name)?;
            self.runs = program.as_ref().map(Runs::of).transpose()?;
        }
        if self.answered_by != self.runs.as_ref().map(|it| it.digest) {
            self.state = ServerState::Unasked;
            (self.reason, self.offers, self.tools) = (None, None, 0);
        }
        Ok(self)
    }

    /// What its tools are declared at: where it is reached, and as which
    /// program.
    pub(super) fn place(&self) -> String {
        match &self.runs {
            Some(runs) => format!("{}\n{}", self.reached, runs.digest),
            None => self.reached.clone(),
        }
    }

    pub(super) fn as_signed(&self) -> Result<Option<ToolServer>, StoreError> {
        as_signed(&self.name, &self.at, self.patterns.as_ref())
    }
}

impl Record for Server {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        let reached = row.text("reached")?.to_owned();
        let patterns = maybe(row, "patterns")?.map(serde_json::from_str);
        Ok(Self {
            name: row.text("name")?.to_owned(),
            ask: RunId::parse(row.text("ask_id")?).map_err(|_| CORRUPT)?,
            at: serde_json::from_str(&reached).map_err(|_| CORRUPT)?,
            reached,
            patterns: patterns.transpose().map_err(|_| CORRUPT)?,
            revision: count(row, "revision")?,
            state: match row.text("state")? {
                "unasked" => ServerState::Unasked,
                "connected" => ServerState::Connected,
                "failing" => ServerState::Failing,
                _ => return Err(CORRUPT),
            },
            reason: maybe(row, "reason")?.and_then(named),
            offers: maybe(row, "tools_digest")?.map(digest).transpose()?,
            tools: count(row, "tools")?,
            runs: None,
            answered_by: maybe(row, "answered_by")?.map(digest).transpose()?,
        })
    }
}

/// How one is reached and what it may offer, as its person says it.
pub(super) struct Definition {
    pub(super) name: String,
    pub(super) at: At,
    pub(super) patterns: Option<Vec<String>>,
    /// The key of the call that says so.
    pub(super) call_key: Option<String>,
}

impl Definition {
    pub(super) fn as_signed(&self) -> Result<Option<ToolServer>, StoreError> {
        as_signed(&self.name, &self.at, self.patterns.as_ref())
    }
}

/// A change a call made: the server it is of, and the revision it made.
pub(super) struct Changed {
    pub(super) name: String,
    pub(super) revision: u64,
}

impl Record for Changed {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            name: row.text("name")?.to_owned(),
            revision: count(row, "revision")?,
        })
    }
}

impl Record for Declared {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            tool: row.text("tool")?.to_owned(),
            description: maybe(row, "description")?.map(str::to_owned),
            input_schema: row.text("input_schema")?.to_owned(),
            digest: digest(row.text("digest")?)?,
        })
    }
}

/// A tool by its name and its declaration alone.
struct Listed(String, Digest);

impl Record for Listed {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self(
            row.text("tool")?.to_owned(),
            digest(row.text("digest")?)?,
        ))
    }
}

pub(super) fn server(rows: &impl ScopedRead, name: &str) -> Result<Option<Server>, StoreError> {
    let found: Option<Server> = rows.one(TOOL_SERVER, [("name", Value::Text(name))])?;
    found.map(|it| it.now(rows)).transpose()
}

/// Every server of the athanor, by name.
pub(super) fn servers(rows: &impl ScopedRead) -> Result<Vec<Server>, StoreError> {
    let found: Vec<Server> = rows.many(TOOL_SERVERS, ())?;
    found.into_iter().map(|it| it.now(rows)).collect()
}

/// The server that is asked by `ask`, if it is still as it was at
/// `revision`.
pub(super) fn asked(
    rows: &impl ScopedRead,
    ask: RunId,
    revision: u64,
) -> Result<Option<Server>, StoreError> {
    let ask = ask.to_string();
    let at = [
        ("ask_id", Value::Text(&ask)),
        ("revision", number(revision)),
    ];
    let found: Option<Server> = rows.one(TOOL_SERVER_ASKED, at)?;
    found.map(|it| it.now(rows)).transpose()
}

/// Whether what the home does by itself as `run` at `attempt` is to ask a
/// server of these rows, as that server is now.
pub(super) fn holds(
    rows: &impl ScopedRead,
    run: RunId,
    attempt: Generation,
) -> Result<bool, StoreError> {
    Ok(asked(rows, run, attempt.get())?.is_some())
}

/// The change the call under `key` made, while no other was made after it.
pub(super) fn called(rows: &impl ScopedRead, key: &str) -> Result<Option<Changed>, StoreError> {
    rows.one(TOOL_SERVER_CALLED, [("call_key", Value::Text(key))])
}

/// Adds a server nobody has asked anything yet.
pub(super) fn add(
    rows: &impl ScopedTx,
    definition: &Definition,
    revision: u64,
    ask: RunId,
) -> Result<(), StoreError> {
    let (ask, reached) = (ask.to_string(), json(&definition.at)?);
    let patterns = definition.patterns.as_ref().map(json).transpose()?;
    let row = [
        ("name", Value::Text(&definition.name)),
        ("ask_id", Value::Text(&ask)),
        ("reached", Value::Text(&reached)),
        ("patterns", or_null(patterns.as_deref())),
        ("revision", number(revision)),
        ("state", Value::Text("unasked")),
        ("reason", Value::Null),
        ("tools_digest", Value::Null),
        ("answered_by", Value::Null),
        ("call_key", or_null(definition.call_key.as_deref())),
    ];
    rows.run(ADD_TOOL_SERVER, row).map(drop)
}

/// Has the server be as it is defined now, at `revision`, if it is as it was
/// at `seen`.
/// Nobody has asked the server it is now anything, and what the one before
/// offered is not its own. True when this did.
pub(super) fn set(
    rows: &impl ScopedTx,
    definition: &Definition,
    revision: u64,
    seen: u64,
) -> Result<bool, StoreError> {
    let reached = json(&definition.at)?;
    let patterns = definition.patterns.as_ref().map(json).transpose()?;
    let row = [
        ("name", Value::Text(&definition.name)),
        ("reached", Value::Text(&reached)),
        ("patterns", or_null(patterns.as_deref())),
        ("call_key", or_null(definition.call_key.as_deref())),
        ("revision", number(revision)),
        ("seen", number(seen)),
    ];
    let set = rows.run(SET_TOOL_SERVER, row)?.0 > 0;
    if set {
        rows.run(DROP_TOOLS, [("server", Value::Text(&definition.name))])?;
    }
    Ok(set)
}

pub(super) fn remove(rows: &impl ScopedTx, name: &str) -> Result<(), StoreError> {
    rows.run(DROP_TOOLS, [("server", Value::Text(name))])?;
    rows.run(DROP_TOOL_SERVER, [("name", Value::Text(name))])
        .map(drop)
}

/// The server answered, and offers `tools`, whose digest is `offers`. Those
/// it declares as it did before stay as they are.
pub(super) fn connected(
    rows: &impl ScopedTx,
    server: &Server,
    tools: &[Declared],
    offers: Digest,
) -> Result<(), StoreError> {
    if server.offers != Some(offers) {
        let name = Value::Text(&server.name);
        let before: Vec<Listed> = rows.many(TOOL_DIGESTS, [("server", name)])?;
        let before: BTreeMap<_, _> = before.into_iter().map(|it| (it.0, it.1)).collect();
        let now: BTreeMap<_, _> = tools.iter().map(|it| (&it.tool, it.digest)).collect();
        for (tool, _) in before
            .iter()
            .filter(|(tool, it)| now.get(tool) != Some(*it))
        {
            rows.run(DROP_TOOL, [("server", name), ("tool", Value::Text(tool))])?;
        }
        let anew = tools
            .iter()
            .filter(|it| before.get(&it.tool) != Some(&it.digest));
        for tool in anew {
            let digest = tool.digest.to_string();
            let row = [
                ("server", name),
                ("tool", Value::Text(&tool.tool)),
                ("description", or_null(tool.description.as_deref())),
                ("input_schema", Value::Text(&tool.input_schema)),
                ("digest", Value::Text(&digest)),
            ];
            rows.run(ADD_TOOL, row)?;
        }
    }
    state(rows, server, "connected", None, Some(offers))
}

/// The server did not answer as it should, for this reason. What it offers stays as it last said it: one that never did offers
/// nothing, whatever another in its place said.
pub(super) fn failing(
    rows: &impl ScopedTx,
    server: &Server,
    reason: FailingFor,
) -> Result<(), StoreError> {
    if server.offers.is_none() {
        rows.run(DROP_TOOLS, [("server", Value::Text(&server.name))])?;
    }
    let reason = json(&reason)?;
    state(
        rows,
        server,
        "failing",
        Some(reason.trim_matches('"')),
        server.offers,
    )
}

fn state(
    rows: &impl ScopedTx,
    server: &Server,
    state: &str,
    reason: Option<&str>,
    offers: Option<Digest>,
) -> Result<(), StoreError> {
    let offers = offers.map(|digest| digest.to_string());
    let by = server.runs.as_ref().map(|it| it.digest.to_string());
    let row = [
        ("name", Value::Text(&server.name)),
        ("state", Value::Text(state)),
        ("reason", or_null(reason)),
        ("tools_digest", or_null(offers.as_deref())),
        ("answered_by", or_null(by.as_deref())),
    ];
    rows.run(SET_TOOL_SERVER_STATE, row).map(drop)
}

/// A tool as `server` last declared it, if it is one it may offer.
pub(super) fn tool(
    rows: &impl ScopedRead,
    server: &Server,
    tool: &str,
) -> Result<Option<Declared>, StoreError> {
    if server.offers.is_none() {
        return Ok(None);
    }
    let server = Value::Text(&server.name);
    rows.one(TOOL, [("server", server), ("tool", Value::Text(tool))])
}

/// Up to `most` tools of a server, in the order of their names, after the
/// one of the name `after`.
pub(super) fn tools_after(
    rows: &impl ScopedRead,
    server: &Server,
    after: &str,
    most: u64,
) -> Result<Vec<Declared>, StoreError> {
    if server.offers.is_none() {
        return Ok(Vec::new());
    }
    let from = [
        ("server", Value::Text(&server.name)),
        ("after", Value::Text(after)),
        ("most", number(most)),
    ];
    rows.many(TOOLS_AFTER, from)
}

/// When a server is asked what it offers. Every time is the store's.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Ask {
    pub(super) id: RunId,
    /// Who connected the server, for whom it is asked.
    pub(super) person: PersonId,
    /// The server's when it is to be asked. One that changed since is
    /// another server.
    pub(super) revision: u64,
    pub(super) used_at: u64,
    /// When it was last asked, or that is under way.
    pub(super) asked_at: Option<u64>,
    /// None while nobody uses it.
    pub(super) due_at: Option<u64>,
    /// How often in a row it did not answer as it should.
    pub(super) failed: u32,
    /// The number of the last time it was asked, or that is under way.
    pub(super) looks: u64,
    /// The number of the last time of which anything was kept.
    pub(super) heard: u64,
}

impl Record for Ask {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        Ok(Self {
            id: RunId::parse(row.text("ask_id")?).map_err(|_| CORRUPT)?,
            person: PersonId::parse(row.text("person_id")?).map_err(|_| CORRUPT)?,
            revision: count(row, "revision")?,
            used_at: count(row, "used_at")?,
            asked_at: time(row, "asked_at")?,
            due_at: time(row, "due_at")?,
            failed: u32::try_from(count(row, "failed")?).map_err(|_| CORRUPT)?,
            looks: count(row, "looks")?,
            heard: count(row, "heard")?,
        })
    }
}

/// When the next is due, if any is.
struct Next(Option<u64>);

impl Record for Next {
    fn read(row: &Row<'_>) -> Result<Self, StoreError> {
        time(row, "due_at").map(Self)
    }
}

type Home<'t, 'x> = HomeTx<'t, 'x, OpusTables>;

fn times(ask: &Ask) -> [(&'static str, Value<'static>); 7] {
    [
        ("revision", number(ask.revision)),
        ("used_at", number(ask.used_at)),
        ("asked_at", ask.asked_at.map_or(Value::Null, number)),
        ("due_at", ask.due_at.map_or(Value::Null, number)),
        ("failed", number(ask.failed.into())),
        ("looks", number(ask.looks)),
        ("heard", number(ask.heard)),
    ]
}

pub(super) fn add_ask(home: &Home<'_, '_>, of: AthanorId, ask: &Ask) -> Result<(), StoreError> {
    let (id, of, person) = (ask.id.to_string(), of.to_string(), ask.person.to_string());
    let [revision, used_at, asked_at, due_at, failed, looks, heard] = times(ask);
    let row = [
        ("ask_id", Value::Text(&id)),
        ("athanor_id", Value::Text(&of)),
        ("person_id", Value::Text(&person)),
        revision,
        used_at,
        asked_at,
        due_at,
        failed,
        looks,
        heard,
    ];
    home.run(ADD_TOOL_ASK, row).map(drop)
}

pub(super) fn ask(home: &Home<'_, '_>, id: RunId) -> Result<Option<Ask>, StoreError> {
    home.one(TOOL_ASK, [("ask_id", Value::Text(&id.to_string()))])
}

/// The number of the last time that the server asked by `id` was asked and
/// anything of it was kept.
pub(super) fn heard(home: &HomeRead<'_, '_, OpusTables>, id: RunId) -> Result<u64, StoreError> {
    let ask: Option<Ask> = home.one(TOOL_ASK, [("ask_id", Value::Text(&id.to_string()))])?;
    Ok(ask.map_or(0, |ask| ask.heard))
}

/// Changes when a server is asked, if it is there still.
pub(super) fn change_ask(
    home: &Home<'_, '_>,
    id: RunId,
    change: impl FnOnce(&mut Ask),
) -> Result<(), StoreError> {
    let Some(mut ask) = ask(home, id)? else {
        return Ok(());
    };
    change(&mut ask);
    let id = id.to_string();
    let [revision, used_at, asked_at, due_at, failed, looks, heard] = times(&ask);
    let row = [
        ("ask_id", Value::Text(&id)),
        revision,
        used_at,
        asked_at,
        due_at,
        failed,
        looks,
        heard,
    ];
    home.run(SET_TOOL_ASK, row).map(drop)
}

pub(super) fn remove_ask(home: &Home<'_, '_>, id: RunId) -> Result<(), StoreError> {
    home.run(DROP_TOOL_ASK, [("ask_id", Value::Text(&id.to_string()))])
        .map(drop)
}

/// Up to `most` that are due at `now`, whoever's they are.
pub(super) fn due(home: &Home<'_, '_>, now: u64, most: u64) -> Result<Vec<Ask>, StoreError> {
    home.many(
        DUE_TOOL_ASKS,
        [("now", number(now)), ("most", number(most))],
    )
}

/// When the next is due.
pub(super) fn next_due(home: &HomeRead<'_, '_, OpusTables>) -> Result<Option<u64>, StoreError> {
    let next: Option<Next> = home.one(NEXT_TOOL_ASK, ())?;
    Ok(next.and_then(|next| next.0))
}
