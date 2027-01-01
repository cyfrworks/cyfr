// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Asking a server what it offers: when, and what is kept of it.
//!
//! Nobody need be there. Each asking goes on for whoever connected the
//! server, as an attempt of theirs whose run is the server's own ask and
//! whose fence is the server's revision (`ports::Fences`): one of a server
//! that was changed or disconnected meanwhile enters nothing, and neither
//! does one of somebody the home lets in no more.

use std::pin::pin;
use std::sync::Arc;
use std::time::Duration;

use arca::{AthanorGrant, Head, Lane, ScopedRead, ScopedTx, Tx, WriteTx};
use prima::json::Value;
use prima::task::{Exit, Work};
use prima::{Class, Generation, PersonId, Reason, Refusal, RunId};
use sanctum::{Admitted, Execution};
use tokio::time::Instant;

use super::reach::Whose;
use super::rows::{self, Server};
use super::{ASK_WITHIN, NO_SERVER, NOT_ASKED, ToolServers, is_a_program, unanswered};
use crate::Opus;
use crate::core::tools::{self, Declared, Taking};
use crate::mcp::client::{Client, Greeted, schema_of};
use crate::ops::toolserver::{At, FailingFor, ServerState};
use crate::ops::{ToolserverCheck, ToolserverCheckAnswer};
use crate::programs::Programs;
use crate::runs::undecided;
use crate::tables::OpusTables;

/// Rises when a server is due to be asked.
pub(super) const ASKS: Head = Head::new("opus.toolserver.asks");

/// How long an asking is its own that has begun: one that was cut off with
/// the home is due again after it.
const HELD_MS: u64 = 60_000;
/// How many are begun at once, how soon more are looked for, and how often
/// it is looked where none is due.
const AT_ONCE: u64 = 16;
const SOON: Duration = Duration::from_secs(1);
const LOOKED_FOR_EVERY: Duration = Duration::from_secs(60);

const GONE: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("server_changed"),
    "The server was changed in the meantime.",
);

/// What `why`, which a server at `at` was found to fail by, is to its person:
/// each is something else for them to do.
fn failing_for(why: &Refusal, at: &At) -> FailingFor {
    match why.reason.as_str() {
        "tool_server_not_let_in" => FailingFor::Credential,
        "tool_server_address_refused" | "tool_server_in_the_clear" => FailingFor::Address,
        "tool_server_sends_elsewhere" => FailingFor::Moved,
        "tool_server_troubled" | "tool_server_turned_away" | "tool_server_asked_too_often" => {
            FailingFor::Troubled
        }
        "tool_server_too_many_tools" => FailingFor::TooMany,
        // Whichever of them its person names, all are read first.
        "tool_server_list_too_long" => FailingFor::TooLong,
        "tool_server_program_starting" => FailingFor::Starting,
        "tool_server_not_spoken"
        | "tool_server_not_greeted"
        | "tool_server_session_unknown"
        | "tool_server_not_listed"
        | "tool_server_asked_back"
        | "tool_server_answer_unknown"
        | "tool_server_answer_too_large"
        | "tool_server_answer_too_long" => FailingFor::Unreadable,
        _ if matches!(at, At::Program(_)) => FailingFor::Program,
        _ => match why.class {
            Class::Timeout | Class::Unavailable | Class::Uncertain | Class::RateLimited => {
                FailingFor::Unreachable
            }
            // What is left is that its credential cannot be used.
            _ => FailingFor::Credential,
        },
    }
}

/// The same, by what `rows` have of a server that is a program: one that was
/// given up as it started does not run, and is not said to be starting again
/// each time it is asked.
fn fails(rows: &impl ScopedRead, why: &Refusal, at: &At) -> Result<FailingFor, Refusal> {
    let reason = failing_for(why, at);
    if let (FailingFor::Starting, At::Program(name)) = (reason, at)
        && Programs::was_given_up(rows, name)?
    {
        return Ok(FailingFor::Program);
    }
    Ok(reason)
}

/// Enters the rows of `person` for as long as the server asked by `ask` is as
/// it was at `revision`.
pub(super) fn entered<'x>(
    opus: &Opus,
    tx: &impl Tx<'x>,
    person: PersonId,
    ask: RunId,
    revision: u64,
) -> Result<AthanorGrant<'x>, Refusal> {
    let claim = Execution::Run {
        run: ask,
        attempt: Generation::new(revision).ok_or(GONE)?,
    };
    // Whoever connected it did so themselves, and no standing of theirs.
    opus.sanctum.enter_execution(tx, person, claim, None)
}

/// The number of a look at `server`, which begins in the transaction that found
/// it as it is, and is of that and of nothing it is made later. It is due again
/// should this be cut off.
fn begins(tx: &WriteTx<'_>, server: &Server) -> Result<u64, Refusal> {
    let (now, mut look) = (tx.now().0, None);
    rows::change_ask(&tx.home::<OpusTables>(), server.ask, |ask| {
        (ask.asked_at, ask.due_at) = (Some(now), Some(now + HELD_MS));
        ask.looks += 1;
        look = Some(ask.looks);
    })?;
    look.ok_or(GONE)
}

impl ToolServers<'_> {
    /// Asks the server of `ask` what it offers, for `person`, and keeps it.
    /// It fails where nothing was asked, or where nothing of it could be kept.
    pub(super) async fn asks(
        &self,
        ask: RunId,
        person: PersonId,
        revision: u64,
    ) -> Result<(), Refusal> {
        let opus = self.opus.clone();
        let begun = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&entered(&opus, tx, person, ask, revision)?);
            let server = rows::asked(&rows, ask, revision)?.ok_or(GONE)?;
            let look = begins(tx, &server)?;
            Ok::<_, Refusal>((server, look))
        });
        let (server, look) = match begun.await {
            Ok(begun) => begun,
            Err(why) => {
                if !undecided(&why) {
                    self.rests(ask, revision).await;
                }
                return Err(why);
            }
        };
        self.hears(&server, person, look).await
    }

    /// Asks `server`, and keeps what comes of the look `look` at it, unless
    /// something of a later one is kept already: of several at once the one
    /// that began last is what stays, and one that comes to nothing takes
    /// nothing from another. Why it does not answer as it should is kept too,
    /// and what it offered before stays.
    async fn hears(&self, server: &Server, person: PersonId, look: u64) -> Result<(), Refusal> {
        let began = self.opus.links.looks(server, look);
        let (offers, greeted) = match self.offers(server, person).await {
            Ok((tools, greeted)) => (Ok(tools), Some(greeted)),
            Err(why) => (Err(why), None),
        };
        let (opus, runs) = (self.opus.clone(), server.runs.clone());
        let (ask, revision) = (server.ask, server.revision);
        let kept = self.opus.sanctum.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&entered(&opus, tx, person, ask, revision)?);
            let found = rows::asked(&rows, ask, revision)?.ok_or(GONE)?;
            // What a program said, or did, is not of the one it is by now.
            if found.runs != runs {
                return Err(GONE);
            }
            let home = tx.home::<OpusTables>();
            if rows::ask(&home, ask)?.is_none_or(|ask| ask.heard > look) {
                return Ok(false);
            }
            match &offers {
                Ok(tools) => rows::connected(&rows, &found, tools, tools::digest_of(tools))?,
                Err(why) => rows::failing(&rows, &found, fails(&rows, why, &found.at)?)?,
            }
            let now = tx.now().0;
            rows::change_ask(&home, ask, |ask| {
                ask.failed = match &offers {
                    Ok(_) => 0,
                    Err(_) => ask.failed.saturating_add(1),
                };
                ask.due_at = tools::asked_next(now, ask.used_at, ask.failed);
                ask.heard = look;
            })?;
            Ok::<_, Refusal>(true)
        });
        let kept = kept.await;
        match (&kept, greeted) {
            // It is greeted anew where it does not answer.
            (Ok(true), greeted) => self.opus.links.greets(server, began, greeted),
            (Ok(false), _) => {}
            // It, or the program it is, was changed or removed meanwhile, or the
            // home let go of whoever it was asked for.
            (Err(_), _) => self.opus.links.greets(server, began, None),
        }
        kept.map(drop)
    }

    /// Asks a server what it offers, at once and however long nobody used it,
    /// and answers how it stands by then: that very server, and no other that
    /// it was made meanwhile, which nobody asked. What is kept says whether
    /// it was heard, and is read again until then, and before any refusal: of
    /// this look or a later one, whoever began that and whatever became of
    /// them. A look is over within `ASK_WITHIN`, and whoever waits for it is
    /// answered as soon as what came of it is kept.
    pub async fn check(
        &self,
        op: Admitted<ToolserverCheck>,
    ) -> Result<ToolserverCheckAnswer, Refusal> {
        let op = Arc::new(op);
        let (store, by) = (self.opus.sanctum.store(), op.clone());
        let begun = store.write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&by.enter(tx)?);
            let server = rows::server(&rows, &by.args().server)?.ok_or(NO_SERVER)?;
            is_a_program(&rows, &server.at)?;
            // It is used from here on.
            let (now, home) = (tx.now().0, tx.home::<OpusTables>());
            rows::change_ask(&home, server.ask, |ask| ask.used_at = now)?;
            let look = begins(tx, &server)?;
            Ok::<_, Refusal>((server, look))
        });
        let (server, look) = begun.await?;
        let mut hears = pin!(self.hears(&server, op.person(), look));
        loop {
            let ended = tokio::select! {
                heard = &mut hears => Some(heard),
                () = tokio::time::sleep(SOON) => None,
            };
            let (heard, answer) = self.stands(&op, &server).await?;
            if heard >= look {
                return Ok(answer);
            }
            if let Some(heard) = ended {
                return Err(heard.err().unwrap_or(NOT_ASKED));
            }
        }
    }

    /// How the server that `op` checks stands, and the number of the last look
    /// at it of which anything was kept, if it is the one it was `before`.
    async fn stands(
        &self,
        op: &Arc<Admitted<ToolserverCheck>>,
        before: &Server,
    ) -> Result<(u64, ToolserverCheckAnswer), Refusal> {
        let as_it_is = |it: &Server| (it.ask, it.revision, it.runs.clone());
        let (op, was) = (op.clone(), as_it_is(before));
        let stands = self.opus.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&op.enter(tx)?);
            let server = rows::server(&rows, &op.args().server)?.ok_or(NO_SERVER)?;
            if as_it_is(&server) != was {
                return Err(GONE);
            }
            let heard = rows::heard(&tx.home::<OpusTables>(), server.ask)?;
            let answer = ToolserverCheckAnswer::Checked {
                server: server.name,
                state: server.state,
                reason: server.reason,
            };
            Ok::<_, Refusal>((heard, answer))
        });
        stands.await
    }

    /// Has each server of `rows` that is the program `name` be asked now,
    /// where nobody has asked that program yet: whoever adds, changes or
    /// removes one does so in the same commit. A program that is defined as
    /// it was is asked nothing anew.
    pub(crate) fn asks_anew(
        tx: &WriteTx<'_>,
        rows: &impl ScopedRead,
        name: &str,
    ) -> Result<(), Refusal> {
        let (now, home) = (tx.now().0, tx.home::<OpusTables>());
        for server in rows::servers(rows)? {
            let is_it = matches!(&server.at, At::Program(program) if program == name);
            if is_it && matches!(server.state, ServerState::Unasked) {
                rows::change_ask(&home, server.ask, |ask| {
                    (ask.asked_at, ask.due_at, ask.failed) = (None, Some(now), 0);
                })?;
                home.signal(ASKS);
            }
        }
        Ok(())
    }

    /// The program `name` ended by its own fault. Each server of `rows` that is
    /// this program and was last found to be starting does not run, whether or
    /// not anybody waits for it or asks it again.
    pub(crate) fn ends_starting(rows: &impl ScopedTx, name: &str) -> Result<(), Refusal> {
        for server in rows::servers(rows)? {
            let is_it = matches!(&server.at, At::Program(program) if program == name);
            if is_it && matches!(server.reason, Some(FailingFor::Starting)) {
                rows::failing(rows, &server, FailingFor::Program)?;
            }
        }
        Ok(())
    }

    /// What `server` says it offers, and how it greeted CYFR.
    async fn offers(
        &self,
        server: &Server,
        person: PersonId,
    ) -> Result<(Vec<Declared>, Greeted), Refusal> {
        let until = Instant::now() + ASK_WITHIN;
        let transport = self.opus.reaches(server, Whose::Asking(person))?;
        let client = Client {
            transport: &*transport,
            numbers: &self.opus.links.numbers,
        };
        let (greeted, has_tools) = client.greets(until).await.map_err(unanswered)?;
        let place = server.place();
        let mut taking = Taking::of(server.patterns.as_deref(), &place);
        if has_tools {
            let mut takes = |tool: &Value| taking.takes(tool, schema_of(tool));
            let listed = client.tools(&greeted, until, &mut takes);
            listed.await.map_err(unanswered)?;
        }
        Ok((taking.kept(), greeted))
    }

    /// Has the server of `ask` be asked no more until somebody uses it, if
    /// it is as it was: whoever it is asked for may do nothing here now.
    async fn rests(&self, ask: RunId, revision: u64) {
        let rested = self.opus.sanctum.store().write(Lane::Control, move |tx| {
            rows::change_ask(&tx.home::<OpusTables>(), ask, |ask| {
                if ask.revision == revision {
                    ask.due_at = None;
                }
            })
        });
        drop(rested.await);
    }

    /// Asks every server that is due, for as long as the home is open.
    pub(crate) fn rounds(&self) -> Work {
        let opus = self.opus.clone();
        Box::new(move |token| {
            let opus = opus.clone();
            let mut due = opus.sanctum.store().signal(ASKS);
            Box::pin(async move {
                loop {
                    due.mark_unchanged();
                    let next = round(&opus).await;
                    tokio::select! {
                        biased;
                        () = token.cancelled() => return Exit::Done,
                        () = tokio::time::sleep(next) => {}
                        changed = due.changed() => {
                            if changed.is_err() {
                                return Exit::Done;
                            }
                        }
                    }
                }
            })
        })
    }
}

/// Begins to ask every server that is due, each by itself: one that does not
/// answer keeps no other waiting. It answers how long after this the next
/// round is.
async fn round(opus: &Opus) -> Duration {
    let store = opus.sanctum.store();
    let next = store.read(|tx| {
        let next = rows::next_due(&tx.home::<OpusTables>())?;
        Ok::<_, Refusal>((next, tx.now().0))
    });
    let Ok((Some(next), now)) = next.await else {
        return LOOKED_FOR_EVERY;
    };
    if next > now {
        return Duration::from_millis(next - now).min(LOOKED_FOR_EVERY);
    }
    let begun = store.write(Lane::Normal, |tx| {
        let (home, now) = (tx.home::<OpusTables>(), tx.now().0);
        let due = rows::due(&home, now, AT_ONCE)?;
        for ask in &due {
            rows::change_ask(&home, ask.id, |ask| ask.due_at = Some(now + HELD_MS))?;
        }
        Ok::<_, Refusal>(due)
    });
    let Ok(begun) = begun.await else {
        return LOOKED_FOR_EVERY;
    };
    for ask in begun {
        let of = opus.clone();
        let asks = async move {
            let servers = of.tool_servers();
            // Whatever became of it stands in its rows, and it is due again.
            drop(servers.asks(ask.id, ask.person, ask.revision).await);
        };
        let tasks = opus.sanctum.tasks();
        tasks.effect("opus.tool_server", Box::pin(asks));
    }
    SOON
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn why_a_server_fails_is_something_its_person_can_act_on() {
        let program = At::Program("tools".to_owned());
        let url = serde_json::from_str(r#"{"url":{"url":"https://mcp.example/"}}"#).unwrap();
        let refusal = |class, reason| Refusal::new(class, Reason::new(reason), "");
        for (why, there, here) in [
            // What says itself what it is is so wherever the server is.
            (
                refusal(Class::Unavailable, "tool_server_answer_unknown"),
                FailingFor::Unreadable,
                FailingFor::Unreadable,
            ),
            // More than are kept is less once some are named, and a list that is
            // not read to its end is not.
            (
                refusal(Class::Unavailable, "tool_server_too_many_tools"),
                FailingFor::TooMany,
                FailingFor::TooMany,
            ),
            (
                refusal(Class::Unavailable, "tool_server_list_too_long"),
                FailingFor::TooLong,
                FailingFor::TooLong,
            ),
            (
                refusal(Class::Unavailable, "tool_server_answer_too_large"),
                FailingFor::Unreadable,
                FailingFor::Unreadable,
            ),
            (
                refusal(Class::Unavailable, "tool_server_answer_too_long"),
                FailingFor::Unreadable,
                FailingFor::Unreadable,
            ),
            // One that starts slowly is no program that does not run.
            (
                refusal(Class::Timeout, "tool_server_program_starting"),
                FailingFor::Starting,
                FailingFor::Starting,
            ),
            (
                refusal(Class::Timeout, "tool_server_program_silent"),
                FailingFor::Unreachable,
                FailingFor::Program,
            ),
            // Anything else is that a program does not run, and of an address
            // that nobody answers, or that its credential cannot be used.
            (
                refusal(Class::Timeout, "tool_server_late"),
                FailingFor::Unreachable,
                FailingFor::Program,
            ),
            (
                refusal(Class::Conflict, "confirmation_not_signed"),
                FailingFor::Credential,
                FailingFor::Program,
            ),
        ] {
            assert_eq!(failing_for(&why, &url), there, "{why}");
            assert_eq!(failing_for(&why, &program), here, "{why}");
        }
    }
}
