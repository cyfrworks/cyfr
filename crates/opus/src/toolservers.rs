// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Servers outside the home whose tools its people use.
//!
//! ```text
//! unasked ─► connected ⇄ failing      each asking anew, and each change
//! ```
//!
//! A person connects one, at an address or as a program of theirs, and from
//! then on it is asked what it offers: at once, every so often while it is
//! used, and when a call finds that it changed (`asks`). What it last said
//! is what is offered, each tool with the digest of its declaration: whoever
//! allowed one allowed that declaration of it, at that server, and no other.
//! Whoever acts for a person has them asked before a use (`allowed`).
//!
//! All of a server is a stranger's. A request to one is decided by itself
//! and leaves by the teller alone (`reach`), and what comes back is bounded
//! and given as what it said.

mod allowed;
mod asks;
mod reach;
mod rows;
#[cfg(test)]
mod tests;

use std::collections::BTreeMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use arca::{AthanorGrant, Lane, ScopedRead, StoreError, WriteTx};
use prima::answer;
use prima::json;
use prima::placement::Placement;
use prima::{Class, EntryId, Generation, OpName, Operation, Reason, Refusal, RunId};
use sanctum::cards::{self, Also, Confirmed, Defined, Defining};
use sanctum::{Admitted, Credentials, Execution, Repeat, ToolFacts};
use tokio::time::Instant;

use crate::card::{Listed, Stands, said, text};
use crate::core::tools::{self, Declared};
use crate::locus::random;
use crate::mcp::Unanswered;
use crate::mcp::client::{Client, Greeted, Use, Used};
use crate::mcp::message::{TOO_LARGE, TOO_MUCH};
use crate::ops::toolserver::{Address, At, Attached, FailingFor, Kept, ServerState};
use crate::ops::{
    ToolserverCall, ToolserverCallAnswer, ToolserverCreate, ToolserverCreateArgs, ToolserverDelete,
    ToolserverInspect, ToolserverInspectAnswer, ToolserverList, ToolserverListAnswer,
    ToolserverUpdate, ToolserverUpdateArgs, toolserver,
};
use crate::revisions;
use crate::tables::OpusTables;
use crate::{EgressPolicy, Opus, Programs};
use allowed::{LEAVE_OVER, Using};
use asks::ASKS;
use reach::Whose;
use rows::{Ask, Definition, Server};

const NAME_INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("server_name_invalid"),
    "A server's name has lowercase letters, digits and hyphens.",
);
const PATTERN_INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("server_tools_invalid"),
    "Write each tool's full name, or its beginning followed by a *.",
);
const HEADER_INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("server_header_invalid"),
    "The credential can't be sent in that header or in that form.",
);
const NAME_TAKEN: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("server_exists"),
    "You already have a server with this name.",
);
const TOO_MANY: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("server_limit"),
    "You have as many servers as you can have. Disconnect one first.",
);
const CHANGED_SINCE: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("server_changed"),
    "The server was changed in the meantime. Look at it again.",
);
const NO_SERVER: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("server_not_found"),
    "You have no server with this name.",
);
const NO_TOOL: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("tool_not_offered"),
    "The server has no such tool, or you left that tool out.",
);
const TOOL_ELSEWHERE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("tool_without_server"),
    "Say which server you mean, and either one of its tools or the tools after one.",
);
const DECLARED_UNSAID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("tool_declared_unsaid"),
    "Look at the tool first, and say which version of it you mean.",
);
const TOOL_CHANGED: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("tool_changed"),
    "The server has changed this tool. Look at it again.",
);
const NOT_ASKED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_not_asked"),
    "The server hasn't said what it offers yet. Try again shortly.",
);
const BUSY: Refusal = Refusal::new(
    Class::RateLimited,
    Reason::new("tool_server_busy"),
    "This server is still busy with several requests. Wait for one to finish.",
);
const GREETED_IN_VAIN: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_forgets"),
    "The server loses its session with CYFR between requests.",
);
const SESSION_OVER: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_session_over"),
    "The server had ended its session with CYFR, so this wasn't done. Ask for it again.",
);
const UNCERTAIN: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("tool_use_uncertain"),
    "The server may or may not have done this: its response was lost.",
);
/// It answered, with more than says anything here.
const UNREAD: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("tool_use_unread"),
    "The server may or may not have done this: its response was too large to read.",
);

/// The most servers of one person: a list of them is one answer.
const MAX_SERVERS: usize = 64;
/// How many tools one answer lists, and how much each says of itself there.
const AT_ONCE: u64 = 64;
const MAX_LINE_CHARS: usize = 512;
/// How long a server has to say what it offers.
const ASK_WITHIN: Duration = Duration::from_secs(15);
/// How long a tool may take.
const USE_WITHIN: Duration = Duration::from_secs(110);
/// How often one use greets a program that was started again since.
const GREETS_AGAIN: usize = 3;
/// How many uses of one server may be under way.
const AT_WORK: usize = 8;
/// How long after a server was asked it is not asked again because of a
/// call: one that fails, and one that answered.
const ASKED_JUST_NOW_MS: u64 = 5_000;
const ASKED_OF_LATE_MS: u64 = 60_000;

/// What this opening knows of the servers it speaks with, by what each is
/// asked by. None of it is kept: a server is greeted anew.
#[derive(Default)]
pub(crate) struct Links {
    greeted: Mutex<BTreeMap<RunId, Greeting>>,
    at_work: Mutex<BTreeMap<RunId, usize>>,
    /// How many greetings began.
    begun: AtomicU64,
    numbers: AtomicU64,
}

/// When somebody began to greet a server, of all who did: as it was at which
/// revision, by which look at it or since which, and which of all greetings of
/// this opening it is.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
struct Began {
    revision: u64,
    look: u64,
    number: u64,
}

/// How a server was greeted by whoever began that last.
struct Greeting {
    began: Began,
    /// None where whoever is next greets it anew.
    greeted: Option<Greeted>,
}

fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Links {
    /// How `server` was greeted, and when that began.
    fn greeted(&self, server: &Server) -> Option<(Began, Greeted)> {
        let held = lock(&self.greeted);
        let last = held.get(&server.ask)?;
        let greeted = last.greeted.clone()?;
        (last.began.revision == server.revision).then_some((last.began, greeted))
    }

    /// Whoever is about to use `server` greets it from here on.
    fn begins_to_greet(&self, server: &Server) -> Began {
        let held = lock(&self.greeted);
        let last = held.get(&server.ask).map(|last| last.began);
        let last = last.filter(|last| last.revision == server.revision);
        self.began(server, last.map_or(0, |last| last.look))
    }

    /// The look `look` at `server` begins, which greets it anew: how it was
    /// greeted before that is good for nobody.
    fn looks(&self, server: &Server, look: u64) -> Began {
        let began = self.began(server, look);
        self.greets(server, began, None);
        began
    }

    fn began(&self, server: &Server, look: u64) -> Began {
        Began {
            revision: server.revision,
            look,
            number: self.begun.fetch_add(1, Ordering::Relaxed) + 1,
        }
    }

    /// `server` was `greeted` so by whoever `began` it then, or not at all.
    /// Whoever comes late changes nothing of what began after that.
    fn greets(&self, server: &Server, began: Began, greeted: Option<Greeted>) {
        let mut held = lock(&self.greeted);
        let last = held.get(&server.ask);
        if last.is_none_or(|last| last.began <= began) {
            held.insert(server.ask, Greeting { began, greeted });
        }
    }

    /// Nobody has this server any more.
    fn drops(&self, ask: RunId) {
        lock(&self.greeted).remove(&ask);
    }

    fn begins(self: &Arc<Self>, ask: RunId) -> Result<AtWork, Refusal> {
        let mut held = lock(&self.at_work);
        let uses = held.entry(ask).or_default();
        if *uses >= AT_WORK {
            return Err(BUSY);
        }
        *uses += 1;
        let links = self.clone();
        Ok(AtWork { links, ask })
    }
}

/// One use of a server that is under way. It is no longer once this goes.
struct AtWork {
    links: Arc<Links>,
    ask: RunId,
}

impl Drop for AtWork {
    fn drop(&mut self) {
        let mut held = lock(&self.links.at_work);
        if let Some(uses) = held.get_mut(&self.ask) {
            *uses -= 1;
            if *uses == 0 {
                held.remove(&self.ask);
            }
        }
    }
}

/// Whether what the home does by itself as `run` at `attempt` is to ask a
/// server of these rows what it offers.
pub(crate) fn holds(
    rows: &impl ScopedRead,
    run: RunId,
    attempt: Generation,
) -> Result<bool, Refusal> {
    Ok(rows::holds(rows, run, attempt)?)
}

/// The tool `tool` of `server` as it was last declared, or none for one the
/// server does not offer.
pub(crate) fn declared(
    rows: &impl ScopedRead,
    server: &str,
    tool: &str,
) -> Result<Option<ToolFacts>, Refusal> {
    let Some(server) = rows::server(rows, server)? else {
        return Ok(None);
    };
    let found = rows::tool(rows, &server, tool)?;
    Ok(found.map(|found| ToolFacts {
        digest: found.digest,
        input_schema: found.input_schema,
    }))
}

/// The server `name` as its person signed for it, if it is given any credential.
pub(crate) fn signed(
    rows: &impl ScopedRead,
    name: &str,
) -> Result<Option<cards::ToolServer>, StoreError> {
    let server = rows::server(rows, name)?;
    Ok(server.map(|it| it.as_signed()).transpose()?.flatten())
}

/// What a confirmation of a server shows first, and the credential the server
/// is given. Each tool the change lets in is named whole, apart from those that
/// were let in before it, and every tool is said where none is named. Of each
/// part that is another than it was, what it was stands beside it. A credential
/// that its person took back is given again by a change that names it
/// (`Credentials::lost`). It is the server they looked at, and `update` changes
/// no other. What would be refused once they had signed is refused here, by the
/// same rules: how it is said, an address that `egress` lets nothing go to, and
/// a credential that it cannot be given.
pub(crate) fn shows(
    egress: &EgressPolicy,
    rows: &impl ScopedRead,
    operation: &OpName,
    args: &str,
    credentials: &Credentials<'_>,
) -> Result<Option<Defining>, Refusal> {
    let Credentials {
        lost,
        fits,
        named: credential,
    } = credentials;
    let named = Listed {
        name: "tools",
        label: "Tool",
        new: ("new_tools", "New tool"),
        again: None,
    };
    let tools = |patterns: &[String], let_in: &dyn Fn(&String) -> bool| -> Vec<_> {
        let stands = |it: &String| match let_in(it) {
            true => Stands::Before,
            false => Stands::New,
        };
        let shown = named.apart(patterns, stands, |it| tools::quoted(it));
        shown.into_iter().map(|(_, also)| also).collect()
    };
    let gives = |at: &At, first| Defining {
        first,
        given: reached(at).1.map(|it| it.entry).into_iter().collect(),
        kept: None,
    };
    let may_be = |name: &str, at: &At, patterns: Option<&Vec<String>>| {
        is_said_as_one(name, patterns)?;
        is_a_program(rows, at)?;
        if let At::Url(Address { url, attached }) = at {
            is_reached(egress, url)?;
            attached.as_ref().map(placed).transpose()?;
        }
        match rows::as_signed(name, at, patterns)? {
            Some(server) => fits(&cards::Definition::ToolServer(server)).map(drop),
            None => Ok(()),
        }
    };
    let every = || text("tools", "Tools", "Every tool it offers");
    if *operation == ToolserverCreate::NAME {
        let args: ToolserverCreateArgs = said(args)?;
        may_be(&args.server, &args.at, args.tools.as_ref())?;
        is_one_more(rows, &args.server)?;
        let mut shown = match &args.tools {
            None => vec![every()],
            Some(patterns) => tools(patterns, &|_| true),
        };
        shown.extend(place(&args.at, credential));
        return Ok(Some(gives(&args.at, shown)));
    }
    if *operation != ToolserverUpdate::NAME {
        return Ok(None);
    }
    let args: ToolserverUpdateArgs = said(args)?;
    may_be(&args.server, &args.at, args.tools.as_ref())?;
    let was = rows::server(rows, &args.server)?.ok_or(NO_SERVER)?;
    if was.revision != args.seen {
        return Err(CHANGED_SINCE);
    }
    let let_in =
        |it: &String| tools::are_offered(was.patterns.as_deref(), Some(std::slice::from_ref(it)));
    let mut shown = match &args.tools {
        None => vec![every()],
        Some(patterns) => tools(patterns, &let_in),
    };
    if args.tools != was.patterns {
        let was = was.patterns.as_deref();
        let was = was.map_or("Every tool it offered".to_owned(), tools::shortened);
        shown.push(text("until_now_tools", "Until now: tools", &was));
    }
    shown.extend(place(&args.at, credential));
    let ((at, attached), (at_was, attached_was)) = (reached(&args.at), reached(&was.at));
    if at != at_was {
        shown.push(text("until_now_at", at_was.until_now, at_was.named));
    }
    let (is, before) = (
        placement(attached, credential),
        placement(attached_was, credential),
    );
    let again = match (attached, attached_was, was.as_signed()?) {
        (Some(now), Some(then), Some(server)) if now.entry == then.entry => {
            !lost(&cards::Definition::ToolServer(server))?.is_empty()
        }
        _ => false,
    };
    if again {
        let before =
            format!("{before}. You took it back or changed it since. This gives it again.");
        shown.push(text("until_now_sent", "Until now: credential", &before));
    } else if is != before {
        shown.push(text("until_now_sent", "Until now: credential", &before));
    }
    if attached.is_none() && attached_was.is_some() {
        shown.push(text("sent", "Credential", "None"));
    }
    Ok(Some(gives(&args.at, shown)))
}

/// Refuses a server that cannot be called `name`, or have its tools named as
/// `patterns` do.
fn is_said_as_one(name: &str, patterns: Option<&Vec<String>>) -> Result<(), Refusal> {
    if !tools::is_server_name(name) {
        return Err(NAME_INVALID);
    }
    let mut patterns = patterns.into_iter().flatten();
    let named = patterns.all(|it| tools::is_pattern(it));
    named.then_some(()).ok_or(PATTERN_INVALID)
}

/// Refuses one more server where there is one called `name`, or as many as
/// there may be.
fn is_one_more(rows: &impl ScopedRead, name: &str) -> Result<(), Refusal> {
    if rows::server(rows, name)?.is_some() {
        return Err(NAME_TAKEN);
    }
    if rows::servers(rows)?.len() >= MAX_SERVERS {
        return Err(TOO_MANY);
    }
    Ok(())
}

/// Refuses `address` where nothing is ever sent to a server there, as far as
/// that is known by how it is written. A name is looked up before each
/// request, and judged then.
fn is_reached(egress: &EgressPolicy, address: &str) -> Result<(), Refusal> {
    let url = tools::address(address, |host| egress.is_listed(host))?;
    match egress.known(url.name()) {
        Some(at) => reach::picked(egress, &url, &at).map(drop),
        None => Ok(()),
    }
}

/// Where a server is, for its person to read.
#[derive(PartialEq, Eq)]
struct Reached<'a> {
    label: &'static str,
    until_now: &'static str,
    named: &'a str,
}

/// Where the server at `at` is, and what it is given.
fn reached(at: &At) -> (Reached<'_>, Option<&Attached>) {
    match at {
        At::Program(program) => {
            let at = Reached {
                label: "Program",
                until_now: "Until now: program",
                named: program,
            };
            (at, None)
        }
        At::Url(Address { url, attached }) => {
            let at = Reached {
                label: "Address",
                until_now: "Until now: address",
                named: url,
            };
            (at, attached.as_ref())
        }
    }
}

/// All that the argument `at` says, each part of it under a name of its own
/// that begins with the argument's.
fn place(at: &At, credential: &dyn Fn(EntryId) -> String) -> Vec<Also> {
    let (reached, attached) = reached(at);
    let mut shown = vec![text("at", reached.label, reached.named)];
    if let Some(it) = attached {
        // The argument is said here alone, so nothing it has is left out.
        let Attached {
            entry,
            header,
            template: _,
        } = it;
        let around = surrounds(it).unwrap_or("On its own, with nothing added");
        shown.push(text("at_entry", "Credential", &credential(*entry)));
        shown.push(text("at_header", "Sent in the header", header));
        shown.push(text("at_template", "Sent as", around));
    }
    shown
}

/// What stands around a credential in its header. None where nothing does.
fn surrounds(attached: &Attached) -> Option<&str> {
    attached.template.as_deref().filter(|it| *it != "{}")
}

/// Which credential a server is given, and how, for its person to read.
fn placement(attached: Option<&Attached>, credential: &dyn Fn(EntryId) -> String) -> String {
    let Some(it) = attached else {
        return "None".to_owned();
    };
    let (header, entry) = (it.header.to_ascii_lowercase(), credential(it.entry));
    match surrounds(it) {
        Some(around) => format!("{entry} in {header}, as \"{around}\""),
        None => format!("{entry} in {header}, on its own"),
    }
}

pub struct ToolServers<'o> {
    pub(crate) opus: &'o Opus,
}

/// The servers of a person, what each of them offers and what it does.
impl ToolServers<'_> {
    /// Connects a server.
    pub async fn create(&self, op: Admitted<ToolserverCreate>) -> Result<Kept, Refusal> {
        let args = op.args();
        let key = op.key().map(|key| key.key().to_owned());
        let definition = self.defined(&args.server, &args.at, args.tools.as_ref(), key)?;
        let ask = RunId::mint(self.opus.sanctum.store().now().0, random()?);
        let opus = self.opus.clone();
        let connected = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
            let owner = op.enter(tx)?;
            let signed = op.consume_confirmation(tx)?;
            let servers = opus.tool_servers();
            let rows = tx.athanor(&owner);
            is_a_program(&rows, &definition.at)?;
            is_one_more(&rows, &definition.name)?;
            let revision = revisions::next(&rows)?;
            rows::add(&rows, &definition, revision, ask)?;
            servers.gives(tx, &op, (&owner, signed), &definition)?;
            let now = tx.now().0;
            let home = tx.home::<OpusTables>();
            let ask = Ask {
                id: ask,
                person: op.person(),
                revision,
                used_at: now,
                asked_at: None,
                due_at: Some(now),
                failed: 0,
                looks: 0,
                heard: 0,
            };
            rows::add_ask(&home, owner.athanor(), &ask)?;
            home.signal(ASKS);
            Ok(Kept {
                server: definition.name,
                revision,
            })
        });
        connected.await
    }

    /// Has a server be reached, and offer, as is said now, if it is as it
    /// was when its person looked.
    pub async fn update(&self, op: Admitted<ToolserverUpdate>) -> Result<Kept, Refusal> {
        let (args, seen) = (op.args(), op.args().seen);
        let key = op.key().map(|key| key.key().to_owned());
        let definition = self.defined(&args.server, &args.at, args.tools.as_ref(), key)?;
        let opus = self.opus.clone();
        let changed = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
            let owner = op.enter(tx)?;
            let signed = op.consume_confirmation(tx)?;
            let servers = opus.tool_servers();
            let rows = tx.athanor(&owner);
            is_a_program(&rows, &definition.at)?;
            let server = rows::server(&rows, &definition.name)?.ok_or(NO_SERVER)?;
            let revision = revisions::next(&rows)?;
            if !rows::set(&rows, &definition, revision, seen)? {
                return Err(CHANGED_SINCE);
            }
            let offers =
                tools::are_offered(definition.patterns.as_deref(), server.patterns.as_deref());
            if !offers || definition.at != server.at {
                op.takes_away(tx)?;
            }
            servers.gives(tx, &op, (&owner, signed), &definition)?;
            if definition.at != server.at {
                servers.leaves(tx, &rows, &server.at)?;
            }
            let now = tx.now().0;
            let home = tx.home::<OpusTables>();
            rows::change_ask(&home, server.ask, |ask| {
                (ask.revision, ask.used_at) = (revision, now);
                (ask.asked_at, ask.due_at, ask.failed) = (None, Some(now), 0);
            })?;
            home.signal(ASKS);
            Ok(Kept {
                server: definition.name,
                revision,
            })
        });
        changed.await
    }

    /// A server is at `at` no more: a program that no other server is any more
    /// is used by nobody as one.
    fn leaves(
        &self,
        tx: &WriteTx<'_>,
        rows: &arca::AthanorTx<'_, '_>,
        at: &At,
    ) -> Result<(), Refusal> {
        let At::Program(program) = at else {
            return Ok(());
        };
        if rows::servers(rows)?.iter().all(|other| other.at != *at) {
            self.opus.programs().serves_nobody(tx, rows, program)?;
        }
        Ok(())
    }

    /// Disconnects a server, if it is as it was when its person looked: what
    /// it offered is offered no more.
    pub async fn delete(&self, op: Admitted<ToolserverDelete>) -> Result<String, Refusal> {
        // It only takes away, and is done though the disk is nearly full.
        let opus = self.opus.clone();
        let gone = self.opus.sanctum.store().write(Lane::Control, move |tx| {
            let owner = op.enter(tx)?;
            let rows = tx.athanor(&owner);
            let server = rows::server(&rows, &op.args().server)?.ok_or(NO_SERVER)?;
            if server.revision != op.args().seen {
                return Err(CHANGED_SINCE);
            }
            rows::remove(&rows, &server.name)?;
            let given = Defined::ToolServer(&server.name);
            opus.sanctum
                .cards()
                .removed(tx, &owner, given, &server.name)?;
            opus.tool_servers().leaves(tx, &rows, &server.at)?;
            rows::remove_ask(&tx.home::<OpusTables>(), server.ask)?;
            Ok::<_, Refusal>(server)
        });
        let gone = gone.await?;
        self.opus.links.drops(gone.ask);
        Ok(gone.name)
    }

    /// What `op` made, asked for again.
    pub(crate) fn changed<O: Operation>(
        rows: &impl ScopedRead,
        op: &Repeat<O>,
    ) -> Result<Kept, Refusal> {
        let changed = rows::called(rows, op.key().key())?;
        let changed = changed.ok_or(Repeat::<O>::unanswerable())?;
        Ok(Kept {
            server: changed.name,
            revision: changed.revision,
        })
    }

    /// One server of `rows` as `update` takes it.
    pub(crate) fn inspected(
        rows: &impl ScopedRead,
        op: &Admitted<ToolserverInspect>,
    ) -> Result<ToolserverInspectAnswer, Refusal> {
        let server = rows::server(rows, &op.args().server)?.ok_or(NO_SERVER)?;
        Ok(ToolserverInspectAnswer::Server {
            server: server.name,
            revision: server.revision,
            at: server.at,
            tools: server.patterns,
        })
    }

    /// The servers of `rows`, what one of them offers, or one of its tools.
    pub(crate) fn listed(
        rows: &impl ScopedRead,
        op: &Admitted<ToolserverList>,
    ) -> Result<ToolserverListAnswer, Refusal> {
        let args = op.args();
        let Some(name) = &args.server else {
            if args.tool.is_some() || args.after.is_some() {
                return Err(TOOL_ELSEWHERE);
            }
            let servers = rows::servers(rows)?.into_iter();
            let servers = servers.take(MAX_SERVERS).map(toolserver::Server::from);
            return Ok(ToolserverListAnswer::Servers {
                servers: servers.collect(),
            });
        };
        let server = rows::server(rows, name)?.ok_or(NO_SERVER)?;
        if let Some(tool) = &args.tool {
            if args.after.is_some() {
                return Err(TOOL_ELSEWHERE);
            }
            let found = rows::tool(rows, &server, tool)?.ok_or(NO_TOOL)?;
            let schema = json::Document::parse(&found.input_schema);
            return Ok(ToolserverListAnswer::Tool {
                tool: found.tool,
                declared: found.digest.to_string(),
                description: found.description,
                input_schema: schema.map_err(|_| rows::CORRUPT)?,
            });
        }
        let after = args.after.as_deref().unwrap_or_default();
        let tools = rows::tools_after(rows, &server, after, AT_ONCE + 1)?;
        let tools = tools.into_iter().map(|tool| toolserver::Offered {
            tool: tool.tool,
            description: tool.description.map(|it| tools::line(&it, MAX_LINE_CHARS)),
        });
        let room = answer::room(op.execution().is_some());
        let (tools, more) = answer::page(tools.collect(), AT_ONCE as usize, room);
        let next = tools.last().filter(|_| more).map(|last| last.tool.clone());
        Ok(ToolserverListAnswer::Tools {
            tools,
            next,
            count: server.tools,
            of: server.offers.map(|digest| digest.to_string()),
            state: server.state,
            reason: server.reason,
        })
    }

    /// Uses a tool of a server its caller connected, once. Nothing is sent to
    /// a server that is no longer as it was found here, and what came of one
    /// whose answer was lost is not known. Nothing is sent either while a
    /// person is asked whether whoever acts for them may.
    pub async fn call(
        &self,
        op: Admitted<ToolserverCall>,
    ) -> Result<ToolserverCallAnswer, Refusal> {
        // The catalog cannot ask an argument of one plane alone.
        let by_turn = matches!(op.execution(), Some(Execution::Turn { .. }));
        if by_turn && op.args().declared.is_none() {
            return Err(DECLARED_UNSAID);
        }
        let op = Arc::new(op);
        let mut found = self.finds(&op).await?;
        // Whoever comes to a server that did not answer has it asked once
        // more, unless it was only just.
        if !matches!(found.server.state, ServerState::Connected) && !found.just_asked {
            let (ask, revision) = (found.server.ask, found.server.revision);
            // What came of it stands in its rows, and is read there next.
            drop(self.asks(ask, op.person(), revision).await);
            found = self.finds(&op).await?;
        }
        let server = found.server;
        let (tool, _at_work) = match found.goes {
            Goes::Out(tool, at_work) => (tool, at_work),
            Goes::Refused(why) => return Err(why),
        };
        // Its person is asked last, and so of nothing that would not go out.
        let using = Arc::new(Using::new(op.clone(), tool));
        if let Some(card) = using.asks(self.opus, &server).await? {
            return Ok(ToolserverCallAnswer::Asked { card });
        }
        let used = self.uses(&using, &server).await;
        // They may have taken back meanwhile what let it go out.
        if used.as_ref().is_err_and(|why| *why == LEAVE_OVER)
            && let Some(card) = using.asks(self.opus, &server).await?
        {
            return Ok(ToolserverCallAnswer::Asked { card });
        }
        // A server that says it has no such tool, or does not answer, is
        // asked what it has.
        let unlike = match &used {
            Ok(used) => used.unlike,
            Err(why) => crate::runs::undecided(why) || why.class == Class::Uncertain,
        };
        if unlike {
            self.is_due(&op, server.ask).await;
        }
        let Used {
            content,
            failed,
            cut,
            ..
        } = used?;
        Ok(ToolserverCallAnswer::Returned {
            content,
            failed,
            cut,
        })
    }
}

impl ToolServers<'_> {
    /// How a server is reached and what it may offer, as it is kept, if that
    /// is said as it may be.
    fn defined(
        &self,
        name: &str,
        at: &At,
        patterns: Option<&Vec<String>>,
        call_key: Option<String>,
    ) -> Result<Definition, Refusal> {
        is_said_as_one(name, patterns)?;
        let at = match at {
            At::Program(program) => At::Program(program.clone()),
            At::Url(address) => {
                is_reached(&self.opus.egress, &address.url)?;
                let attached = address.attached.as_ref().map(|attached| {
                    let header = attached.header.to_ascii_lowercase();
                    placed(attached)?;
                    Ok::<_, Refusal>(Attached {
                        header,
                        ..attached.clone()
                    })
                });
                At::Url(Address {
                    url: address.url.clone(),
                    attached: attached.transpose()?,
                })
            }
        };
        Ok(Definition {
            name: name.to_owned(),
            at,
            patterns: patterns.cloned(),
            call_key,
        })
    }

    /// Has the server that is as `definition` says from here on be given the
    /// credential its person attached to it and `signed` for with `op`, in
    /// the place of any it had.
    fn gives<'x, O: Operation>(
        &self,
        tx: &WriteTx<'x>,
        op: &Admitted<O>,
        (owner, signed): (&AthanorGrant<'x>, Confirmed<'x>),
        definition: &Definition,
    ) -> Result<(), Refusal> {
        let cards = self.opus.sanctum.cards();
        match definition.as_signed()? {
            Some(server) => cards.define(tx, op, signed, &cards::Definition::ToolServer(server)),
            None => cards.undefine(tx, owner, Defined::ToolServer(&definition.name)),
        }
    }

    /// The server `op` names, and what becomes of the call by it and its tool.
    /// The server is one in use from here on, and is asked what it offers
    /// where a tool it had is gone, or where nobody has used it for so long
    /// that nobody asked it.
    async fn finds(&self, op: &Arc<Admitted<ToolserverCall>>) -> Result<Found, Refusal> {
        let (op, opus) = (op.clone(), self.opus.clone());
        let found = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
            let args = op.args();
            let rows = tx.athanor(&op.enter(tx)?);
            let server = rows::server(&rows, &args.server)?.ok_or(NO_SERVER)?;
            is_a_program(&rows, &server.at)?;
            let tool = rows::tool(&rows, &server, &args.tool)?;
            let (now, home) = (tx.now().0, tx.home::<OpusTables>());
            let connected = matches!(server.state, ServerState::Connected);
            let (mut just_asked, mut wanted) = (false, false);
            rows::change_ask(&home, server.ask, |ask| {
                let within = |ms| ask.asked_at.is_some_and(|at| now.saturating_sub(at) < ms);
                just_asked = within(ASKED_JUST_NOW_MS);
                let gone = tool.is_none() && !within(ASKED_OF_LATE_MS);
                wanted = connected && (gone || ask.due_at.is_none());
                ask.used_at = now;
                if wanted {
                    ask.due_at = Some(now);
                }
            })?;
            if wanted {
                home.signal(ASKS);
            }
            let goes = match server.state {
                ServerState::Connected => goes(&opus, &op, (&server, tool)),
                ServerState::Unasked => Goes::Refused(NOT_ASKED),
                ServerState::Failing => Goes::Refused(not_now(server.reason)),
            };
            Ok::<_, Refusal>(Found {
                server,
                goes,
                just_asked,
            })
        });
        found.await
    }

    /// Has the server that is asked by `ask` be asked now what it offers,
    /// unless it was of late.
    async fn is_due(&self, op: &Arc<Admitted<ToolserverCall>>, ask: RunId) {
        let op = op.clone();
        let due = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
            drop(op.enter(tx)?);
            let (now, home) = (tx.now().0, tx.home::<OpusTables>());
            rows::change_ask(&home, ask, |ask| {
                let of_late = |at| now.saturating_sub(at) < ASKED_OF_LATE_MS;
                if !ask.asked_at.is_some_and(of_late) {
                    ask.due_at = Some(now);
                }
            })?;
            home.signal(ASKS);
            Ok::<_, Refusal>(())
        });
        // One that is not written down is asked when it would have been.
        drop(due.await);
    }

    /// Uses `tool` of `server`: what asks for it is sent once, and after any
    /// answer not again, whatever that says. A server that ended the session
    /// it was asked in is greeted anew by whoever asks next. A program that
    /// was started again was sent nothing, and is greeted and asked here.
    async fn uses(&self, using: &Arc<Using>, server: &Server) -> Result<Used, Refusal> {
        let (op, tool) = (&using.op, &using.tool);
        let until = Instant::now() + USE_WITHIN;
        let schema = json::read(tool.input_schema.as_bytes());
        let schema = schema.map_err(|_| rows::CORRUPT)?;
        let transport = self.opus.reaches(server, Whose::Call(using.clone()))?;
        let links = &self.opus.links;
        let client = Client {
            transport: &*transport,
            numbers: &links.numbers,
        };
        let what = Use {
            tool: &tool.tool,
            schema: &schema,
            arguments: op.args().arguments.value(),
        };
        let (mut began, greeted) = match links.greeted(server) {
            Some(last) => last,
            None => {
                let began = links.begins_to_greet(server);
                // Its tool was asked for nothing yet, whatever came of this.
                let greeted = client.greets(until).await.map_err(unanswered)?.0;
                links.greets(server, began, Some(greeted.clone()));
                (began, greeted)
            }
        };
        let mut used = client.uses(&greeted, &what, until).await;
        for _ in 0..GREETS_AGAIN {
            if used != Err(Unanswered::Forgotten) {
                break;
            }
            // That one is over, and none that began since.
            links.greets(server, began, None);
            if let At::Url(_) = server.at {
                return Err(SESSION_OVER);
            }
            began = links.begins_to_greet(server);
            let greeted = client.shakes_hands(until).await.map_err(unanswered)?.0;
            links.greets(server, began, Some(greeted.clone()));
            used = client.uses(&greeted, &what, until).await;
        }
        used.map_err(|why| match why {
            Unanswered::Lost(why) if [TOO_LARGE, TOO_MUCH].contains(&why) => UNREAD,
            Unanswered::Lost(_) => UNCERTAIN,
            why => unanswered(why),
        })
    }
}

/// Refuses a server that is said to be a program its person does not have.
fn is_a_program(rows: &impl ScopedRead, at: &At) -> Result<(), Refusal> {
    match at {
        At::Program(name) => Programs::is_a_server(rows, name),
        At::Url(_) => Ok(()),
    }
}

/// Why a server that was asked for nothing but itself is not spoken to.
fn unanswered(why: Unanswered) -> Refusal {
    match why {
        Unanswered::Refused(why) | Unanswered::Unread(why) | Unanswered::Lost(why) => why,
        Unanswered::Forgotten => GREETED_IN_VAIN,
    }
}

/// What becomes of a call, as the transaction that found its server decided
/// it.
enum Goes {
    /// This tool is used, as one of the uses that are under way there.
    Out(Declared, AtWork),
    Refused(Refusal),
}

/// What becomes of `op` by `tool` of `server`, which answers, before its
/// person is asked.
fn goes(
    opus: &Opus,
    op: &Admitted<ToolserverCall>,
    (server, tool): (&Server, Option<Declared>),
) -> Goes {
    let Some(tool) = tool else {
        return Goes::Refused(NO_TOOL);
    };
    let declared = op.args().declared.as_ref();
    if declared.is_some_and(|declared| *declared != tool.digest.to_string()) {
        return Goes::Refused(TOOL_CHANGED);
    }
    match opus.links.begins(server.ask) {
        Ok(at_work) => Goes::Out(tool, at_work),
        Err(busy) => Goes::Refused(busy),
    }
}

/// A server a call names, as a transaction found it, and what becomes of the
/// call.
struct Found {
    server: Server,
    goes: Goes,
    /// Whether the server was asked what it offers a moment ago.
    just_asked: bool,
}

/// Why a server is not used now, for whoever would use it.
fn not_now(reason: Option<FailingFor>) -> Refusal {
    let message = match reason {
        Some(FailingFor::Unreachable) => "Nothing responds at the server's address.",
        Some(FailingFor::Troubled) => "The server says it can't respond right now.",
        Some(FailingFor::Credential) => "The server doesn't accept the credential.",
        Some(FailingFor::Address) => "CYFR doesn't send anything to the server's address.",
        Some(FailingFor::Moved) => "The server redirects to another address.",
        Some(FailingFor::Unreadable) => "The server sends responses CYFR can't read.",
        Some(FailingFor::TooMany) => "The server offers more tools than CYFR can keep.",
        Some(FailingFor::TooLong) => "The server's list of tools is too long for CYFR.",
        Some(FailingFor::Starting) => "The program behind this server hasn't started yet.",
        Some(FailingFor::Program) => "The program behind this server isn't running.",
        None => "The server gives unexpected responses.",
    };
    let reason = Reason::new("tool_server_failing");
    Refusal::new(Class::Unavailable, reason, message)
}

impl From<Server> for toolserver::Server {
    fn from(server: Server) -> Self {
        Self {
            server: server.name,
            revision: server.revision,
            reached: match server.at {
                At::Url(address) => toolserver::ServerReached::Url(address.url),
                At::Program(program) => toolserver::ServerReached::Program(program),
            },
            state: server.state,
            reason: server.reason,
            tools: server.tools,
        }
    }
}

/// Where in a request the server reads what is `attached`: a header, with
/// the credential alone where nothing is said beside it. It is one that
/// nothing else of a request says.
fn placed(attached: &Attached) -> Result<Placement, Refusal> {
    let header = attached.header.to_ascii_lowercase();
    // What the protocol says itself, and what says how a body is written.
    let taken = header.starts_with("mcp-")
        || matches!(
            header.as_str(),
            "accept" | "accept-encoding" | "content-type"
        );
    let template = attached.template.as_deref().unwrap_or("{}");
    let placement = Placement::header(&header, template).ok();
    placement.filter(|_| !taken).ok_or(HEADER_INVALID)
}
