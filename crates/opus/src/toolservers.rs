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
use std::sync::atomic::AtomicU64;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use arca::{AthanorGrant, Lane, ScopedRead, WriteTx};
use prima::dest::{Method, Scheme, Target};
use prima::json;
use prima::placement::Placement;
use prima::task::{Canceller, Token};
use prima::{Class, EntryId, Generation, OpName, Operation, Reason, Refusal, RunId};
use sanctum::cards::{self, Confirmed, Defined, Defining};
use sanctum::{Admitted, Execution, Repeat, ToolFacts};
use tokio::time::{Instant, timeout};

use crate::card::{Listed, Stands, said, text};
use crate::core::Url;
use crate::core::tools::{self, Declared};
use crate::locus::random;
use crate::mcp::Unanswered;
use crate::mcp::client::{Client, Greeted, Use, Used};
use crate::mcp::message::TOO_LONG;
use crate::ops::toolserver::{Address, At, Attached, FailingFor, Kept, ServerState};
use crate::ops::{
    ToolserverCall, ToolserverCallAnswer, ToolserverCreate, ToolserverCreateArgs, ToolserverDelete,
    ToolserverInspect, ToolserverInspectAnswer, ToolserverList, ToolserverListAnswer,
    ToolserverUpdate, ToolserverUpdateArgs, toolserver,
};
use crate::revisions;
use crate::tables::OpusTables;
use crate::{Opus, Programs};
use allowed::{LEAVE_OVER, Using};
use asks::ASKS;
use reach::Whose;
use rows::{Ask, Definition, Server};

const NAME_INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("server_name_invalid"),
    "A server is called by lowercase letters, digits and hyphens.",
);
const PATTERN_INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("server_tools_invalid"),
    "Each tool is named whole, or by its beginning with a * behind it.",
);
const HEADER_INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("server_header_invalid"),
    "The credential cannot be sent in that header, or as that is written.",
);
const CREDENTIAL_ELSEWHERE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("server_credential_elsewhere"),
    "No credential of your vault that you can use is that one and may be sent to this address.",
);
const NAME_TAKEN: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("server_exists"),
    "You have a server of this name already.",
);
const TOO_MANY: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("server_limit"),
    "You have as many servers as you may. Disconnect one first.",
);
const CHANGED_SINCE: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("server_changed"),
    "The server was changed meanwhile. Look at it again.",
);
const NO_SERVER: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("server_not_found"),
    "You have no server of this name.",
);
const NO_TOOL: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("tool_not_offered"),
    "The server offers no such tool, or not to you.",
);
const TOOL_ELSEWHERE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("tool_without_server"),
    "Say which server's tools you mean, and one of them or those after one.",
);
const DECLARED_UNSAID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("tool_declared_unsaid"),
    "Look at the tool first, and say which declaration of it you mean.",
);
const TOOL_CHANGED: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("tool_changed"),
    "The tool is no longer as its server declared it. Look at it again.",
);
const NOT_ASKED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_not_asked"),
    "The server has not said yet what it offers. Try again shortly.",
);
const BUSY: Refusal = Refusal::new(
    Class::RateLimited,
    Reason::new("tool_server_busy"),
    "Several uses of this server are still under way. Wait for one to end.",
);
const GREETED_IN_VAIN: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_forgets"),
    "The server does not know CYFR from one request to the next.",
);
const SESSION_OVER: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_session_over"),
    "The server had ended its session with CYFR, and did not do this. Ask for it again.",
);
const UNCERTAIN: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("tool_use_uncertain"),
    "The server may or may not have done this: its answer was lost.",
);
/// It answered, with more than says anything here.
const UNREAD: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("tool_use_unread"),
    "The server may or may not have done this: it answered more than CYFR reads.",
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
    greeted: Mutex<BTreeMap<RunId, (u64, Greeted)>>,
    at_work: Mutex<BTreeMap<RunId, usize>>,
    looks: Mutex<BTreeMap<RunId, Looks>>,
    numbers: AtomicU64,
}

/// The times that a server was asked what it offers, of the one it is at one
/// revision.
struct Looks {
    revision: u64,
    /// The number of the last, and what is cancelled as that is over.
    last: u64,
    over: Token,
    /// The number of the last that something came of which was kept.
    kept: u64,
}

fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Links {
    fn greeted(&self, server: &Server) -> Option<Greeted> {
        let held = lock(&self.greeted);
        let (revision, greeted) = held.get(&server.ask)?;
        (*revision == server.revision).then(|| greeted.clone())
    }

    fn greets(&self, server: &Server, greeted: Greeted) {
        lock(&self.greeted).insert(server.ask, (server.revision, greeted));
    }

    fn forgets(&self, ask: RunId) {
        lock(&self.greeted).remove(&ask);
    }

    /// Nobody has this server any more.
    fn drops(&self, ask: RunId) {
        self.forgets(ask);
        lock(&self.looks).remove(&ask);
    }

    /// The server that is asked by `ask` is asked what it offers as it is at
    /// `revision`, from here on and for as long as this is held. None where it
    /// was asked at a later one: whoever comes for what it was takes the place
    /// of nobody who asks what it is.
    fn looks(self: &Arc<Self>, ask: RunId, revision: u64) -> Option<Look> {
        let (ends, over) = Token::new();
        let mut looks = lock(&self.looks);
        let before = looks.get(&ask);
        if before.is_some_and(|before| before.revision > revision) {
            return None;
        }
        let (last, kept) = before.map_or((0, 0), |before| (before.last, before.kept));
        let number = last + 1;
        let now = Looks {
            revision,
            last: number,
            over,
            kept,
        };
        looks.insert(ask, now);
        Some(Look {
            links: self.clone(),
            ask,
            number,
            ends,
        })
    }

    /// Whether what came of the look `number` of the server that is asked by
    /// `ask`, as it is at `revision`, or of a later one of the same, is kept.
    /// Where neither is yet, and another took its place, that one is waited for
    /// as long as a server has to answer. What is asked of the server at another
    /// revision is waited for by nobody here.
    async fn is_known(&self, ask: RunId, revision: u64, number: u64) -> bool {
        let known = async {
            loop {
                let over = {
                    let looks = lock(&self.looks);
                    let looks = looks.get(&ask).filter(|looks| looks.revision == revision);
                    match looks {
                        None => return false,
                        Some(looks) if looks.kept >= number => return true,
                        Some(looks) => looks.over.clone(),
                    }
                };
                if over.is_cancelled() {
                    return false;
                }
                over.cancelled().await;
            }
        };
        timeout(ASK_WITHIN, known).await.unwrap_or(false)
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

/// One time that a server is asked what it offers. Of several at once the one
/// that began last is heard, and what came of any other changes nothing.
struct Look {
    links: Arc<Links>,
    ask: RunId,
    number: u64,
    ends: Canceller,
}

impl Look {
    fn is_last(&self) -> bool {
        let looks = lock(&self.links.looks);
        let last = looks.get(&self.ask).map(|looks| looks.last);
        last == Some(self.number)
    }

    /// What came of it was kept.
    fn is_kept(&self) {
        if let Some(looks) = lock(&self.links.looks).get_mut(&self.ask) {
            looks.kept = looks.kept.max(self.number);
        }
    }
}

impl Drop for Look {
    fn drop(&mut self) {
        self.ends.cancel();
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

/// What a confirmation of a server shows first, and the credential the server
/// is given. Each tool the change lets in is named whole, apart from those that
/// were let in before it, and every tool is said where none is named. Of each
/// part that is another than it was, what it was stands beside it. `lost` says
/// whether the server is not given its credential any more: one that its person
/// took back is given again by a change that names it. It is the server they
/// looked at, and `update` changes no other.
pub(crate) fn shows(
    rows: &impl ScopedRead,
    operation: &OpName,
    args: &str,
    lost: &dyn Fn(&cards::Definition) -> Result<Vec<EntryId>, Refusal>,
) -> Result<Option<Defining>, Refusal> {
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
    };
    let every = || text("tools", "Tools", "Every tool it offers");
    // One that is written as it stands is shown so with the other arguments.
    let alone = |at: &At| {
        let (_, attached) = reached(at);
        let alone = attached.is_some_and(|it| it.template.is_none());
        alone.then(|| {
            text(
                "sent",
                "The credential is sent",
                "Alone, with nothing around it",
            )
        })
    };
    if *operation == ToolserverCreate::NAME {
        let args: ToolserverCreateArgs = said(args)?;
        let mut shown = match &args.tools {
            None => vec![every()],
            Some(patterns) => tools(patterns, &|_| true),
        };
        shown.extend(alone(&args.at));
        return Ok(Some(gives(&args.at, shown)));
    }
    if *operation != ToolserverUpdate::NAME {
        return Ok(None);
    }
    let args: ToolserverUpdateArgs = said(args)?;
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
        shown.push(text("until_now_tools", "Tools until now", &was));
    }
    let ((place, attached), (place_was, attached_was)) = (reached(&args.at), reached(&was.at));
    if place != place_was {
        shown.push(text("until_now_at", "At until now", &place_was));
    }
    let (is, before) = (placement(attached), placement(attached_was));
    let again = match (attached, attached_was, was.as_signed()?) {
        (Some(now), Some(then), Some(server)) if now.entry == then.entry => {
            !lost(&cards::Definition::ToolServer(server))?.is_empty()
        }
        _ => false,
    };
    if again {
        let before =
            format!("{before}. You took it back, or changed it, since: this gives it again");
        shown.push(text("until_now_sent", "Credential until now", &before));
    } else if is != before {
        shown.push(text("until_now_sent", "Credential until now", &before));
    }
    if attached.is_none() && attached_was.is_some() {
        shown.push(text("sent", "Credential", "None"));
    }
    shown.extend(alone(&args.at));
    Ok(Some(gives(&args.at, shown)))
}

/// Where a server is, for its person to read, and what it is given.
fn reached(at: &At) -> (String, Option<&Attached>) {
    match at {
        At::Program(program) => (format!("The program {program}"), None),
        At::Url(Address { url, attached }) => (url.clone(), attached.as_ref()),
    }
}

/// What stands around a credential in its header. None where nothing does.
fn surrounds(attached: &Attached) -> Option<&str> {
    attached.template.as_deref().filter(|it| *it != "{}")
}

/// Which credential a server is given, and how, for its person to read.
fn placement(attached: Option<&Attached>) -> String {
    let Some(it) = attached else {
        return "None".to_owned();
    };
    let header = it.header.to_ascii_lowercase();
    match surrounds(it) {
        Some(around) => format!("{} in {header}, as \"{around}\"", it.entry),
        None => format!("{} in {header}, alone", it.entry),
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
            servers.is_sent_there(tx, &owner, &definition.at)?;
            let rows = tx.athanor(&owner);
            is_a_program(&rows, &definition.at)?;
            if rows::server(&rows, &definition.name)?.is_some() {
                return Err(NAME_TAKEN);
            }
            if rows::servers(&rows)?.len() >= MAX_SERVERS {
                return Err(TOO_MANY);
            }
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
            servers.is_sent_there(tx, &owner, &definition.at)?;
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

    /// Disconnects a server: what it offered is offered no more.
    pub async fn delete(&self, op: Admitted<ToolserverDelete>) -> Result<String, Refusal> {
        // It only takes away, and is done though the disk is nearly full.
        let opus = self.opus.clone();
        let gone = self.opus.sanctum.store().write(Lane::Control, move |tx| {
            let owner = op.enter(tx)?;
            let rows = tx.athanor(&owner);
            let server = rows::server(&rows, &op.args().server)?.ok_or(NO_SERVER)?;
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
        let mut tools = rows::tools_after(rows, &server, after, AT_ONCE + 1)?;
        let more = tools.len() as u64 > AT_ONCE;
        tools.truncate(AT_ONCE as usize);
        let next = tools.last().filter(|_| more).map(|last| last.tool.clone());
        let tools = tools.into_iter().map(|tool| toolserver::Offered {
            tool: tool.tool,
            description: tool.description.map(|it| tools::line(&it, MAX_LINE_CHARS)),
        });
        Ok(ToolserverListAnswer::Tools {
            tools: tools.collect(),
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
        if !tools::is_server_name(name) {
            return Err(NAME_INVALID);
        }
        let named = |patterns: &&Vec<String>| patterns.iter().all(|it| tools::is_pattern(it));
        if !patterns.iter().all(named) {
            return Err(PATTERN_INVALID);
        }
        let at = match at {
            At::Program(program) => At::Program(program.clone()),
            At::Url(address) => {
                let egress = &self.opus.egress;
                let listed = |host: &str| {
                    let private = |it: &String| it.eq_ignore_ascii_case(host);
                    egress.private_hosts.iter().any(private)
                };
                let url = tools::address(&address.url, listed)?;
                // A name is looked up before each request. What is an
                // address already is refused here.
                if let Some(literal) = url.literal() {
                    reach::picked(egress, &url, &[literal])?;
                }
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

    /// Refuses a server whose credential is not one of `owner`'s own that
    /// may be used now and be sent there. Which of these it is not is not
    /// said.
    fn is_sent_there<'x>(
        &self,
        tx: &WriteTx<'x>,
        owner: &AthanorGrant<'x>,
        at: &At,
    ) -> Result<(), Refusal> {
        let At::Url(address) = at else {
            return Ok(());
        };
        let Some(attached) = &address.attached else {
            return Ok(());
        };
        let url = Url::parse(&address.url).ok_or(CREDENTIAL_ELSEWHERE)?;
        let kept = self.opus.sanctum.vault().entry(tx, owner, attached.entry)?;
        let target = Target {
            scheme: match url.scheme {
                "https" => Scheme::Https,
                _ => Scheme::Http,
            },
            host: url.name(),
            port: url.port,
            method: Method::Post,
            path: url.path(),
        };
        let kept = kept.filter(|it| it.live && it.destination.covers(&target));
        kept.map(drop).ok_or(CREDENTIAL_ELSEWHERE)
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
        let greeted = match links.greeted(server) {
            Some(greeted) => greeted,
            None => {
                // Its tool was asked for nothing yet, whatever came of this.
                let greeted = client.greets(until).await.map_err(unanswered)?.0;
                links.greets(server, greeted.clone());
                greeted
            }
        };
        let mut used = client.uses(&greeted, &what, until).await;
        for _ in 0..GREETS_AGAIN {
            if used != Err(Unanswered::Forgotten) {
                break;
            }
            links.forgets(server.ask);
            if let At::Url(_) = server.at {
                return Err(SESSION_OVER);
            }
            let greeted = client.shakes_hands(until).await.map_err(unanswered)?.0;
            links.greets(server, greeted.clone());
            used = client.uses(&greeted, &what, until).await;
        }
        used.map_err(|why| match why {
            Unanswered::Lost(why) if why == TOO_LONG => UNREAD,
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
        Some(FailingFor::Unreachable) => "Nothing answers at the server's address.",
        Some(FailingFor::Troubled) => "The server says that it cannot answer now.",
        Some(FailingFor::Credential) => "The server does not take the credential it is sent.",
        Some(FailingFor::Address) => "The server is at an address CYFR does not send to.",
        Some(FailingFor::Moved) => "The server sends whoever asks it to another address.",
        Some(FailingFor::Unreadable) => "The server answers something CYFR does not read.",
        Some(FailingFor::TooMany) => "The server offers more tools than CYFR keeps of one.",
        Some(FailingFor::Program) => "The program that the server is does not run.",
        None => "The server does not answer as it should.",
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
