// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A program that is a server of tools, as the one client of such servers
//! reaches it: a message to a line, over one process that everybody who asks
//! it something shares.
//!
//! The process is started when it is first greeted, and greeted once.
//! Whoever greets it later is answered as the first was, under the session's
//! own name, and whoever still has the name of an earlier process is told
//! that nobody knows them there. What it says to one who asks is found among
//! all it writes by the number of the request, by whichever of them reads.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use prima::json::{self, Value, object};
use prima::task::BoxFuture;
use prima::{Class, Generation, PersonId, Reason, Refusal, RunId};
use tokio::sync::OnceCell;
use tokio::time::{Instant, sleep_until};

use super::Programs;
use super::held::{Live, lock};
use super::output::{Line, Written};
use super::sessions::{Enter, Wants, over_by};
use crate::Opus;
use crate::core::session::{Act, Over};
use crate::locus::backends::answer::Written as Given;
use crate::locus::backends::client::Undone;
use crate::mcp::message::{self, Fault, METHOD_NOT_FOUND, Message};
use crate::mcp::{Greeting, Heard, Sent, Transport, Unanswered};
use crate::ops::program::Way;

/// What the one process of such a program runs under.
const KEY: &str = "mcp";

const STOPPED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_program_ended"),
    "The program stopped before it answered.",
);
const SILENT: Refusal = Refusal::new(
    Class::Timeout,
    Reason::new("tool_server_program_silent"),
    "The program did not answer in time.",
);
const UNREADABLE: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_answer_too_large"),
    "The program answered more than CYFR reads.",
);
const NOT_ONE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("tool_server_program_not_found"),
    "You have no program of this name that is a server of tools.",
);

type Answer = Result<Value, Fault>;

/// The one process of a program that is a server of tools.
pub(super) struct Talk {
    live: Arc<Live>,
    /// What it answered when it was greeted, and whether it was told that
    /// whoever did is ready.
    greeted: OnceCell<Answer>,
    ready: OnceCell<()>,
    /// The requests that are waited for, each with its answer once somebody
    /// read it.
    waits: Mutex<BTreeMap<u64, Option<Answer>>>,
}

/// One request that is waited for. Its answer is nobody's once this goes.
struct Waits<'t> {
    talk: &'t Talk,
    id: u64,
}

impl Drop for Waits<'_> {
    fn drop(&mut self) {
        lock(&self.talk.waits).remove(&self.id);
    }
}

impl Talk {
    fn waits(&self, id: u64) -> Waits<'_> {
        lock(&self.waits).insert(id, None);
        Waits { talk: self, id }
    }

    /// Finds whose answer `line` is. A request of the program's own is
    /// answered with this: nothing of it is done here.
    fn hears(&self, line: &[u8]) -> Option<String> {
        match message::read(line)? {
            Message::Answer(id, answer) => {
                if let Some(waits) = lock(&self.waits).get_mut(&id) {
                    waits.get_or_insert(answer);
                }
                None
            }
            Message::Other => {
                let said = json::read(line).ok()?;
                let asks = said.get("method").is_some();
                let id = said.get("id").filter(|id| asks && **id != Value::Null)?;
                let error = object([
                    (
                        "code",
                        json::read(METHOD_NOT_FOUND.to_string().as_bytes()).ok()?,
                    ),
                    ("message", "CYFR does not do this for a server.".into()),
                ]);
                Some(json::write(&object([
                    ("jsonrpc", "2.0".into()),
                    ("id", id.clone()),
                    ("error", error),
                ])))
            }
        }
    }
}

/// What speaks to the program `name` of `person`, for whoever `enter`s their
/// rows while they may.
pub(crate) struct AsServer {
    opus: Opus,
    name: String,
    person: PersonId,
    enter: Enter,
}

impl Programs<'_> {
    pub(crate) fn as_server(&self, name: String, person: PersonId, enter: Enter) -> AsServer {
        AsServer {
            opus: self.opus.clone(),
            name,
            person,
            enter,
        }
    }

    /// Refuses a name that is no program of `rows` that is a server of tools.
    pub(crate) fn is_a_server(rows: &impl arca::ScopedRead, name: &str) -> Result<(), Refusal> {
        let program = super::rows::program(rows, name)?;
        let is_one = program.is_some_and(|it| it.way == Way::Mcp);
        is_one.then_some(()).ok_or(NOT_ONE)
    }
}

impl AsServer {
    /// What the backends service knows the program by, if whoever asks may
    /// still ask it something.
    async fn server(&self) -> Result<String, Refusal> {
        let (enter, name) = (self.enter.clone(), self.name.clone());
        let found = self
            .opus
            .sanctum
            .store()
            .write(arca::Lane::Normal, move |tx| {
                let rows = tx.athanor(&enter(tx)?);
                Programs::is_a_server(&rows, &name)?;
                Ok::<_, Refusal>(super::rows::program(&rows, &name)?.ok_or(NOT_ONE)?.server)
            });
        found.await
    }

    /// The program's process, started where none goes on.
    async fn talks(&self) -> Result<Arc<Talk>, Refusal> {
        let server = self.server().await?;
        let talk = self.opus.held.talk(&server);
        let started = talk.get_or_try_init(|| async {
            let wants = Wants {
                program: self.name.clone(),
                way: Way::Mcp,
                key: Some(KEY.to_owned()),
                argv: Vec::new(),
                size: None,
                call_key: None,
                person: self.person,
                // It is its person's, whoever asks it something first.
                standing: None,
            };
            let live = self.opus.opens(wants, self.enter.clone()).await?;
            // It is spoken to at once: one whose answer was lost is asked for
            // once more, and makes room for the next where that is too.
            if let Err(why) = self.opus.process(&live).await {
                self.opus.ends(&live, Over::UNREACHED).await;
                return Err(why);
            }
            Ok::<_, Refusal>(Arc::new(Talk {
                live,
                greeted: OnceCell::new(),
                ready: OnceCell::new(),
                waits: Mutex::default(),
            }))
        });
        started.await.cloned()
    }

    /// Says one line to the process, if whoever asks may still do so as it
    /// leaves.
    async fn says(&self, talk: &Talk, line: String) -> Result<(), Unanswered> {
        let live = &talk.live;
        let first = Some(Generation::FIRST);
        let name = self.name.clone();
        let of = move |program: &super::rows::Program, _: &super::rows::Session| {
            program.name == name && program.way == Way::Mcp
        };
        let admitted = self
            .opus
            .admits(live.id, Act::Speak, first, self.enter.clone(), of);
        admitted.await.map_err(|why| match live.over() {
            Some(_) => Unanswered::Forgotten,
            None => Unanswered::Refused(why),
        })?;
        let (named, of) = self.opus.runs_as(live).await.map_err(Unanswered::Refused)?;
        let backends = self.opus.locus.backends().map_err(Unanswered::Refused)?;
        // One that ended while nobody asked it anything is given nothing.
        if let Ok(Given::Ended(_)) = backends.send(&of, &named, Vec::new(), false).await {
            self.opus.ends(live, Over::exited(None)).await;
            return Err(Unanswered::Forgotten);
        }
        match backends.send(&of, &named, vec![line], false).await {
            // It may have ended by what it read, and have answered first:
            // whoever reads on finds which.
            Ok(Given::Running | Given::Ended(_)) => Ok(()),
            Err(Undone::Lost) => Err(Unanswered::Lost(STOPPED)),
            Err(Undone::Refused(refused)) => {
                let is_over = over_by(refused.code).is_some();
                let why = self.opus.meets(live, Undone::Refused(refused)).await;
                Err(if is_over {
                    Unanswered::Forgotten
                } else {
                    Unanswered::Refused(why)
                })
            }
        }
    }

    /// Waits for the answer `waits` is for, and reads for everybody while
    /// nobody else does.
    async fn hears(
        &self,
        talk: &Talk,
        waits: &Waits<'_>,
        most: usize,
    ) -> Result<Answer, Unanswered> {
        let answered = || {
            let mut waiting = lock(&talk.waits);
            waiting.get_mut(&waits.id).and_then(Option::take)
        };
        loop {
            if let Some(answer) = answered() {
                return Ok(answer);
            }
            let mut reader = talk.live.reader.lock().await;
            if let Some(answer) = answered() {
                return Ok(answer);
            }
            let written = reader.get_or_insert_with(|| Written::of(&self.opus, &talk.live));
            match written.line().await {
                Line::Said(line) => {
                    let own = talk.hears(&line);
                    if line.len() > most && lock(&talk.waits).get(&waits.id) != Some(&None) {
                        return Err(Unanswered::Lost(UNREADABLE));
                    }
                    if let Some(own) = own {
                        // One that is not told so goes without: it is the
                        // program's own to give up.
                        drop(self.says(talk, own).await);
                    }
                }
                Line::Over(ended) => {
                    self.opus.ends(&talk.live, ended).await;
                    return Err(Unanswered::Lost(STOPPED));
                }
            }
        }
    }

    /// Asks `text`, whose number is `id`, once.
    async fn asks(
        &self,
        talk: &Talk,
        (id, text): (u64, String),
        most: usize,
        until: Instant,
    ) -> Result<Answer, Unanswered> {
        let waits = talk.waits(id);
        self.says(talk, text).await?;
        tokio::select! {
            biased;
            heard = self.hears(talk, &waits, most) => heard,
            () = sleep_until(until) => Err(Unanswered::Lost(SILENT)),
        }
    }

    async fn carries(&self, sent: Sent<'_>) -> Result<Heard, Unanswered> {
        let talk = match sent.session {
            None => self.talks().await.map_err(Unanswered::Refused)?,
            Some(name) => {
                let server = self.server().await.map_err(Unanswered::Refused)?;
                let talk = self.opus.held.talk(&server);
                let is_it = |talk: &&Arc<Talk>| {
                    talk.live.id.to_string() == name && talk.live.over().is_none()
                };
                let talk = talk.get().filter(is_it).cloned();
                talk.ok_or(Unanswered::Forgotten)?
            }
        };
        let session = Some(talk.live.id.to_string());
        let Some(id) = sent.id else {
            let told = talk.ready.get_or_try_init(|| self.says(&talk, sent.text));
            told.await?;
            return Ok(Heard {
                answer: None,
                session,
            });
        };
        let asked = self.asks(&talk, (id, sent.text), sent.most, sent.until);
        let answer = if sent.session.is_none() {
            talk.greeted.get_or_try_init(|| asked).await?.clone()
        } else {
            asked.await?
        };
        Ok(Heard {
            answer: Some(answer),
            session,
        })
    }
}

impl Transport for AsServer {
    fn greeting(&self) -> Greeting {
        Greeting::Handshake
    }

    fn ask<'a>(&'a self, sent: Sent<'a>) -> BoxFuture<'a, Result<Heard, Unanswered>> {
        Box::pin(self.carries(sent))
    }
}

/// The process of each program that is a server of tools, by what the
/// service knows the program by. Whoever comes first starts it.
#[derive(Default)]
pub(super) struct Talks(Mutex<BTreeMap<String, Arc<OnceCell<Arc<Talk>>>>>);

impl Talks {
    /// That of `server`. One that is over makes room for the next.
    pub(super) fn of(&self, server: &str) -> Arc<OnceCell<Arc<Talk>>> {
        let mut talks = lock(&self.0);
        let talk = talks.entry(server.to_owned()).or_default();
        let is_over = |talk: &Arc<Talk>| talk.live.over().is_some();
        if talk.get().is_some_and(is_over) {
            *talk = Arc::default();
        }
        talk.clone()
    }

    /// The session `id` is over.
    pub(super) fn ends(&self, id: RunId) {
        let is_it =
            |talk: &Arc<OnceCell<Arc<Talk>>>| talk.get().is_some_and(|talk| talk.live.id == id);
        lock(&self.0).retain(|_, talk| !is_it(talk));
    }
}
