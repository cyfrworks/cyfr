// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A program that is a server of tools, as the one client of such servers
//! reaches it: a message to a line, over one process that everybody who asks
//! it something shares.
//!
//! The process is started for whoever greets it first, and greeted once.
//! That can take longer than any call waits. So the start is the program's,
//! and is carried on by whoever waits for it: each for as long as they wait
//! for anything, and the next from where the last one left it. A program that
//! turns its greeting away is ended, and started again for the next.
//!
//! Whoever greets it later is answered as the first was, under the session's
//! own name, and whoever still has the name of an earlier process is told
//! that nobody knows them there. What it says to one who asks is passed on
//! to them by the number of their request, by whichever of them reads just
//! then: none waits for the answer of another.

use std::collections::{BTreeMap, VecDeque};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use prima::json::{self, Value, object};
use prima::task::BoxFuture;
use prima::{Class, Generation, PersonId, Reason, Refusal};
use tokio::sync::{OnceCell, oneshot};
use tokio::time::{Instant, timeout_at};

use super::Programs;
use super::held::{Live, lock};
use super::output::Line;
use super::sessions::{Enter, Wants, over_by};
use crate::Opus;
use crate::core::session::Over;
use crate::locus::backends::answer::{Refused, Written as Given};
use crate::locus::backends::client::Undone;
use crate::mcp::message::{self, Fault, METHOD_NOT_FOUND, Message};
use crate::mcp::{Greeting, Heard, Sent, Transport, Unanswered};
use crate::ops::program::Way;

/// What the one process of such a program runs under.
const KEY: &str = "mcp";
/// How long a program may take from when it is asked for to its first answer,
/// over however many calls that wait for it.
const STARTS_WITHIN: Duration = Duration::from_secs(300);
/// The most requests of a program's own that wait to be turned down.
const MAX_OWED: usize = 32;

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
const STARTING: Refusal = Refusal::new(
    Class::Timeout,
    Reason::new("tool_server_program_starting"),
    "The program is still starting. Try again in a moment.",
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

/// Whoever waits for the answer to one request.
struct Waiter {
    /// The most bytes they read of it.
    most: usize,
    /// It, or why it is not passed on.
    answer: oneshot::Sender<Result<Answer, Refusal>>,
    /// Whether the program may have the request.
    is_out: bool,
}

/// The one process of a program that is a server of tools, once it was
/// greeted.
pub(super) struct Talk {
    live: Arc<Live>,
    /// What it answered to that.
    greeted: Value,
    /// Set once it was told that whoever greeted it is ready.
    ready: OnceCell<()>,
    waits: Mutex<BTreeMap<u64, Waiter>>,
    /// What it is still to be told about requests of its own.
    owed: Mutex<VecDeque<String>>,
}

/// One request that is waited for. Its answer is nobody's once this goes.
struct Waits<'t> {
    talk: &'t Talk,
    id: u64,
    answer: oneshot::Receiver<Result<Answer, Refusal>>,
}

impl Drop for Waits<'_> {
    fn drop(&mut self) {
        lock(&self.talk.waits).remove(&self.id);
    }
}

/// What a request of a program's own is answered with: nothing of it is done
/// here. None for what asks for nothing.
fn turned_down(line: &[u8]) -> Option<String> {
    let said = json::read(line).ok()?;
    let asks = said.get("method").is_some();
    let id = said.get("id").filter(|id| asks && **id != Value::Null)?;
    let code = json::read(METHOD_NOT_FOUND.to_string().as_bytes()).ok()?;
    let error = object([
        ("code", code),
        ("message", "CYFR does not do this for a server.".into()),
    ]);
    Some(json::write(&object([
        ("jsonrpc", "2.0".into()),
        ("id", id.clone()),
        ("error", error),
    ])))
}

impl Talk {
    fn waits(&self, id: u64, most: usize) -> Waits<'_> {
        let (sends, answer) = oneshot::channel();
        let waiter = Waiter {
            most,
            answer: sends,
            is_out: false,
        };
        lock(&self.waits).insert(id, waiter);
        Waits {
            talk: self,
            id,
            answer,
        }
    }

    /// Whether anybody but whoever asked `id` waits for an answer.
    fn others_wait(&self, id: Option<u64>) -> bool {
        lock(&self.waits).keys().any(|it| Some(*it) != id)
    }

    /// The program may have the request `id` from here on.
    fn hands_over(&self, id: Option<u64>) {
        let mut waits = lock(&self.waits);
        if let Some(waiter) = id.and_then(|id| waits.get_mut(&id)) {
            waiter.is_out = true;
        }
    }

    /// Whether it was asked for anything that it has not answered.
    fn is_asked(&self) -> bool {
        lock(&self.waits).values().any(|waiter| waiter.is_out)
    }

    /// Passes `line` on to whoever waits for it.
    fn hears(&self, line: &[u8]) {
        match message::read(line) {
            Some(Message::Answer(id, answer)) => {
                let Some(waiter) = lock(&self.waits).remove(&id) else {
                    return;
                };
                let answer = if line.len() > waiter.most {
                    Err(UNREADABLE)
                } else {
                    Ok(answer)
                };
                // Whoever stopped waiting meanwhile hears nothing.
                drop(waiter.answer.send(answer));
            }
            Some(Message::Other) => {
                let mut owed = lock(&self.owed);
                if owed.len() < MAX_OWED {
                    owed.extend(turned_down(line));
                }
            }
            None => {}
        }
    }
}

/// Why a program that is a server of tools is not one just now.
enum Unstarted {
    Refused(Refusal),
    /// It turned its greeting away.
    Fault(Fault),
}

impl From<Refusal> for Unstarted {
    fn from(why: Refusal) -> Self {
        Self::Refused(why)
    }
}

type Starting = BoxFuture<'static, Result<Arc<Talk>, Unstarted>>;

/// The place of a program's one process.
#[derive(Default)]
pub(super) struct Slot {
    talk: Mutex<Option<Arc<Talk>>>,
    /// Its start, while that goes on, and when it is given up. It is kept
    /// where whoever carried it on stopped waiting.
    starting: tokio::sync::Mutex<Option<(Instant, Starting)>>,
}

impl Slot {
    /// The process, if one goes on that was greeted.
    fn talk(&self) -> Option<Arc<Talk>> {
        let talk = lock(&self.talk).clone();
        talk.filter(|talk| talk.live.over().is_none())
    }
}

/// What speaks to the program `name` of `person`, for whoever `enter`s their
/// rows while they may.
pub(crate) struct AsServer {
    opus: Opus,
    name: String,
    person: PersonId,
    enter: Enter,
    /// How they do in the last transaction before a tool is used.
    uses: Enter,
}

/// One line on its way to the process.
struct Says {
    /// The number of the request it is, for one that is waited for.
    id: Option<u64>,
    text: String,
    /// Whether it uses a tool.
    is_use: bool,
}

impl Programs<'_> {
    pub(crate) fn as_server(
        &self,
        name: String,
        person: PersonId,
        enter: Enter,
        uses: Enter,
    ) -> AsServer {
        AsServer {
            opus: self.opus.clone(),
            name,
            person,
            enter,
            uses,
        }
    }

    /// Refuses a name that is no program of `rows` that is a server of tools.
    pub(crate) fn is_a_server(rows: &impl arca::ScopedRead, name: &str) -> Result<(), Refusal> {
        let program = super::rows::program(rows, name)?;
        let is_one = program.is_some_and(|it| it.way == Way::Mcp);
        is_one.then_some(()).ok_or(NOT_ONE)
    }
}

impl Opus {
    /// Starts the program `wants` names, greets it with `text`, whose number
    /// is `id`, and answers it once it said hello.
    async fn starts_talking(
        self,
        wants: Wants,
        enter: Enter,
        (id, text): (u64, String),
        until: Instant,
    ) -> Result<Arc<Talk>, Unstarted> {
        let live = timeout_at(until, self.opens(wants, enter));
        let live = live.await.unwrap_or(Err(SILENT))?;
        let greeted = timeout_at(until, async {
            self.process(&live).await?;
            self.tells(&live, text).await?;
            let mut written = live.reads(&self).await;
            loop {
                match written.line().await {
                    Line::Said(line) => {
                        if let Some(Message::Answer(of, answer)) = message::read(&line)
                            && of == id
                        {
                            return answer.map_err(Unstarted::Fault);
                        }
                        // It may ask for something of its own first.
                        if let Some(own) = turned_down(&line) {
                            self.tells(&live, own).await?;
                        }
                    }
                    Line::Over(ended) => {
                        self.ends(&live, ended.while_asked()).await;
                        return Err(STOPPED.into());
                    }
                }
            }
        });
        let why = match greeted.await {
            Ok(Ok(greeted)) => {
                return Ok(Arc::new(Talk {
                    live: live.goes_on(),
                    greeted,
                    ready: OnceCell::new(),
                    waits: Mutex::default(),
                    owed: Mutex::default(),
                }));
            }
            Ok(Err(why)) => why,
            Err(_) => {
                self.ends(&live, Over::SILENT).await;
                return Err(SILENT.into());
            }
        };
        let ended = match why {
            Unstarted::Fault(_) => Over::UNREADY,
            Unstarted::Refused(_) => Over::UNREACHED,
        };
        // One that was found to have ended otherwise stays so.
        self.ends(&live, ended).await;
        Err(why)
    }

    /// Hands one line to the process of `live`, for its own session.
    async fn tells(&self, live: &Live, line: String) -> Result<(), Refusal> {
        let (named, of) = self.runs_as(live).await?;
        let backends = self.locus.backends()?;
        match backends.send(&of, &named, vec![line], false).await {
            // It may have ended by what it read, and have answered first:
            // whoever reads on finds which.
            Ok(_) => Ok(()),
            Err(undone) => Err(self.meets(live, undone).await),
        }
    }
}

impl AsServer {
    /// What the backends service knows the program by, if whoever asks may
    /// still ask it something.
    async fn server(&self) -> Result<String, Refusal> {
        let (enter, name) = (self.enter.clone(), self.name.clone());
        let store = self.opus.sanctum.store();
        let found = store.write(arca::Lane::Normal, move |tx| {
            let rows = tx.athanor(&enter(tx)?);
            Programs::is_a_server(&rows, &name)?;
            Ok::<_, Refusal>(super::rows::program(&rows, &name)?.ok_or(NOT_ONE)?.server)
        });
        found.await
    }

    /// The program's process, started and greeted with `greeting` where none
    /// goes on.
    async fn talks(&self, greeting: (u64, String)) -> Result<Arc<Talk>, Unstarted> {
        let slot = self.opus.held.talk(&self.server().await?);
        loop {
            if let Some(talk) = slot.talk() {
                return Ok(talk);
            }
            let mut starting = slot.starting.lock().await;
            if let Some(talk) = slot.talk() {
                return Ok(talk);
            }
            let is_own = starting.is_none();
            let (_, start) = starting.get_or_insert_with(|| {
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
                    repairs: false,
                };
                let until = Instant::now() + STARTS_WITHIN;
                let (opus, enter) = (self.opus.clone(), self.enter.clone());
                let start = opus.starts_talking(wants, enter, greeting.clone(), until);
                (until, Box::pin(start) as Starting)
            });
            let started = start.as_mut().await;
            *starting = None;
            match started {
                Ok(talk) => {
                    *lock(&slot.talk) = Some(talk.clone());
                    return Ok(talk);
                }
                Err(why) if is_own => return Err(why),
                // It was another's to begin, and came to nothing by what they
                // may do or because nobody carried it on.
                Err(_) => {}
            }
        }
    }

    /// Lets whoever `enter`s their rows say something to the process of `live`
    /// now.
    async fn is_let(&self, live: &Live, enter: &Enter) -> Result<(), Unanswered> {
        let name = self.name.clone();
        let of = move |program: &super::rows::Program, _: &super::rows::Session| {
            program.name == name && program.way == Way::Mcp
        };
        let first = Some(Generation::FIRST);
        let admitted = self.opus.admits(live.id, first, enter.clone(), of);
        admitted.await.map(drop).map_err(|why| match live.over() {
            Some(_) => Unanswered::Forgotten,
            None => Unanswered::Refused(why),
        })
    }

    /// Why the service did not hand the process of `live` a line.
    async fn not_given(&self, live: &Live, refused: Refused) -> Unanswered {
        let is_over = over_by(refused.code).is_some();
        let why = self.opus.meets(live, Undone::Refused(refused)).await;
        if is_over {
            Unanswered::Forgotten
        } else {
            Unanswered::Refused(why)
        }
    }

    /// Says one line to the process, if whoever asks may still do so as it
    /// leaves. `is_out` is whether any of it may have left.
    async fn says(&self, talk: &Talk, line: Says, is_out: &AtomicBool) -> Result<(), Unanswered> {
        let (live, id) = (&talk.live, line.id);
        self.is_let(live, &self.enter).await?;
        // Its person's vault has something newer for it: it is started again
        // with that as soon as nobody waits for it.
        if live.is_outdated.load(Ordering::Relaxed) && !talk.others_wait(id) {
            self.opus.ends(live, Over::RENEWED).await;
            return Err(Unanswered::Forgotten);
        }
        let (named, of) = self.opus.runs_as(live).await.map_err(Unanswered::Refused)?;
        let backends = self.opus.locus.backends().map_err(Unanswered::Refused)?;
        match backends.send(&of, &named, Vec::new(), false).await {
            // One that ended while nobody asked it anything is given nothing.
            // How it did is with what it wrote last.
            Ok(Given::Ended(_)) => {
                while !self.reads(talk).await {}
                return Err(Unanswered::Forgotten);
            }
            Err(Undone::Refused(refused)) => return Err(self.not_given(live, refused).await),
            Ok(Given::Running) | Err(Undone::Lost) => {}
        }
        // Whatever could keep it from going out is behind it by now.
        if line.is_use {
            self.is_let(live, &self.uses).await?;
        }
        is_out.store(true, Ordering::Relaxed);
        talk.hands_over(id);
        match backends.send(&of, &named, vec![line.text], false).await {
            // It may have ended by what it read, and have answered first:
            // whoever reads on finds which.
            Ok(Given::Running | Given::Ended(_)) => Ok(()),
            Err(Undone::Lost) => Err(Unanswered::Lost(STOPPED)),
            Err(Undone::Refused(refused)) => {
                is_out.store(false, Ordering::Relaxed);
                Err(self.not_given(live, refused).await)
            }
        }
    }

    /// Reads the next line for everybody, each their turn, and passes it on.
    /// True once there is none any more. Whoever stops waiting has lost
    /// nothing of anybody's.
    async fn reads(&self, talk: &Talk) -> bool {
        let own = lock(&talk.owed).pop_front();
        if let Some(own) = own {
            // One that is not told so goes without: it is the program's own
            // to give up.
            drop(self.opus.tells(&talk.live, own).await);
        }
        let mut written = talk.live.reads(&self.opus).await;
        match written.line().await {
            Line::Said(line) => {
                talk.hears(&line);
                false
            }
            Line::Over(ended) => {
                drop(written);
                let ended = if talk.is_asked() {
                    ended.while_asked()
                } else {
                    ended
                };
                self.opus.ends(&talk.live, ended).await;
                true
            }
        }
    }

    /// Asks `line`, whose number is `id`, once, and waits for its answer. It
    /// is there as soon as anybody read it.
    async fn asks(
        &self,
        talk: &Talk,
        (id, line): (u64, Says),
        most: usize,
        is_out: &AtomicBool,
    ) -> Result<Answer, Unanswered> {
        let mut waits = talk.waits(id, most);
        self.says(talk, line, is_out).await?;
        loop {
            let is_over = tokio::select! {
                biased;
                heard = &mut waits.answer => {
                    let heard = heard.unwrap_or(Err(STOPPED));
                    return heard.map_err(Unanswered::Lost);
                }
                is_over = self.reads(talk) => is_over,
            };
            if is_over {
                // It may have been the last the program said.
                let heard = waits.answer.try_recv().unwrap_or(Err(STOPPED));
                return heard.map_err(Unanswered::Lost);
            }
        }
    }

    async fn carries(&self, sent: Sent<'_>, is_out: &AtomicBool) -> Result<Heard, Unanswered> {
        let Some(name) = sent.session else {
            let id = sent.id.unwrap_or_default();
            let answer = match self.talks((id, sent.text)).await {
                Ok(talk) => (Ok(talk.greeted.clone()), Some(talk.live.id.to_string())),
                Err(Unstarted::Fault(fault)) => (Err(fault), None),
                Err(Unstarted::Refused(why)) => return Err(Unanswered::Refused(why)),
            };
            return Ok(Heard {
                answer: Some(answer.0),
                session: answer.1,
            });
        };
        let server = self.server().await.map_err(Unanswered::Refused)?;
        let talk = self.opus.held.talk(&server).talk();
        let talk = talk.filter(|talk| talk.live.id.to_string() == name);
        let talk = talk.ok_or(Unanswered::Forgotten)?;
        let line = Says {
            id: sent.id,
            text: sent.text,
            is_use: sent.is_use,
        };
        let answer = match sent.id {
            Some(id) => {
                let asked = self.asks(&talk, (id, line), sent.most, is_out);
                Some(asked.await?)
            }
            None => {
                let told = || self.says(&talk, line, is_out);
                talk.ready.get_or_try_init(told).await?;
                None
            }
        };
        let session = Some(talk.live.id.to_string());
        Ok(Heard { answer, session })
    }
}

impl Transport for AsServer {
    fn greeting(&self) -> Greeting {
        Greeting::Handshake
    }

    /// Everything of it is within the time the message has, its program's
    /// start among it.
    fn ask<'a>(&'a self, sent: Sent<'a>) -> BoxFuture<'a, Result<Heard, Unanswered>> {
        Box::pin(async move {
            let (is_out, until) = (AtomicBool::new(false), sent.until);
            let carried = timeout_at(until, self.carries(sent, &is_out)).await;
            carried.unwrap_or_else(|_| {
                Err(if is_out.load(Ordering::Relaxed) {
                    Unanswered::Lost(SILENT)
                } else {
                    Unanswered::Refused(STARTING)
                })
            })
        })
    }
}

/// The place of each program's process, by what the service knows the program
/// by.
#[derive(Default)]
pub(super) struct Talks(Mutex<BTreeMap<String, Arc<Slot>>>);

impl Talks {
    pub(super) fn of(&self, server: &str) -> Arc<Slot> {
        lock(&self.0).entry(server.to_owned()).or_default().clone()
    }

    /// Gives up each start whose time is over with nobody there to see it,
    /// and forgets each place that nothing is in.
    pub(super) fn tends(&self) {
        let is_used = |slot: &Arc<Slot>| {
            // Whoever carries a start on has it, and gives it up themselves.
            let Ok(mut starting) = slot.starting.try_lock() else {
                return true;
            };
            starting.take_if(|(until, _)| *until <= Instant::now());
            starting.is_some() || slot.talk().is_some() || Arc::strong_count(slot) > 1
        };
        lock(&self.0).retain(|_, slot| is_used(slot));
    }
}
