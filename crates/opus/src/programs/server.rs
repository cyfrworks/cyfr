// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A program that is a server of tools, as the one client of such servers
//! reaches it: a message to a line, over one process that everybody who asks
//! it something shares.
//!
//! The process has a task of its own, from its start to its end. It starts
//! the program, greets it once, reads all that it says, passes each answer on
//! to whoever waits for it by the number of their request, and tells it that
//! nothing of what it asks for itself is done here. Whoever asks it something
//! only waits: none of them holds what another needs, wherever they stop, and
//! none waits for the answer of another.
//!
//! A start can take longer than any call waits. It goes on all the same, and
//! whoever comes next finds it as far as it came. A program that turns its
//! greeting away is ended, and started again for the next. It is greeted, and
//! told that whoever did so is ready, once: whoever greets it later is
//! answered as the first was, under the session's own name. Whoever still has
//! the name of an earlier process is told that nobody knows them there.

use std::collections::{BTreeMap, VecDeque};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use prima::json::{self, Value, object};
use prima::task::{BoxFuture, Exit};
use prima::{Class, Generation, PersonId, Reason, Refusal, RunId};
use tokio::sync::{oneshot, watch};
use tokio::time::{Instant, sleep, timeout_at};

use super::held::{Holds, Live, lock};
use super::output::{Line, Written};
use super::sessions::{Enter, SESSION_OVER, Wants};
use super::{NOT_KNOWN, Programs, UNANSWERED};
use crate::Opus;
use crate::core::session::Over;
use crate::locus::backends::answer::Written as Given;
use crate::locus::backends::client::Undone;
use crate::mcp::message::{self, Fault, METHOD_NOT_FOUND, Message};
use crate::mcp::{Greeting, Heard, Sent, Transport, Unanswered};
use crate::ops::program::Way;

/// What the one process of such a program runs under.
const KEY: &str = "mcp";
/// How long a program may take from when it is asked for to its first answer,
/// over however many calls that wait for it.
const STARTS_WITHIN: Duration = Duration::from_secs(300);
/// How often one call has a program started that ended meanwhile by no fault
/// of its own.
const STARTS: usize = 3;
/// The most requests of a program's own that wait to be turned down. Nothing
/// more is read of what it says until one of them was.
const MAX_OWED: usize = 32;
/// How long after a line that was not heard to arrive it is told that again.
const RETRY_EVERY: Duration = Duration::from_secs(1);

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
    waits: Mutex<BTreeMap<u64, Waiter>>,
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
    fn others_wait(&self, id: u64) -> bool {
        lock(&self.waits).keys().any(|it| *it != id)
    }

    /// The program may have the request `id` from here on.
    fn hands_over(&self, id: u64) {
        if let Some(waiter) = lock(&self.waits).get_mut(&id) {
            waiter.is_out = true;
        }
    }

    /// Whether it was asked for anything that it has not answered.
    fn is_asked(&self) -> bool {
        lock(&self.waits).values().any(|waiter| waiter.is_out)
    }

    /// Passes `line` on to whoever waits for it. Answers what the program is
    /// to be told where it asks for something itself.
    fn hears(&self, line: &[u8]) -> Option<String> {
        match message::read(line)? {
            Message::Answer(id, answer) => {
                let waiter = lock(&self.waits).remove(&id)?;
                let answer = if line.len() > waiter.most {
                    Err(UNREADABLE)
                } else {
                    Ok(answer)
                };
                // Whoever stopped waiting meanwhile hears nothing.
                drop(waiter.answer.send(answer));
                None
            }
            Message::Other => turned_down(line),
        }
    }
}

/// A process as its own task has it. It is over once this goes, and whoever
/// waits for it hears so.
struct Speaks {
    // It is over before anybody hears that: they go in this order.
    _live: Holds,
    waits: Waiting,
    written: Written,
}

/// Everybody who waits for a process. They wait no longer once this goes.
struct Waiting(Arc<Talk>);

impl Drop for Waiting {
    fn drop(&mut self) {
        lock(&self.0.waits).clear();
    }
}

/// Why a program that is a server of tools is not one just now.
#[derive(Clone)]
enum Unstarted {
    /// Whoever had it started may not, or it may not be started now.
    Unopened(Refusal),
    /// Its process ended as it started, by no fault of the program's.
    Ended,
    /// It did not answer its greeting.
    Refused(Refusal),
    /// It turned its greeting away.
    Fault(Fault),
}

type Started = Result<Arc<Talk>, Unstarted>;

/// The place of a program's one process.
#[derive(Default)]
pub(super) struct Slot(Mutex<Place>);

#[derive(Default)]
struct Place {
    talk: Option<Arc<Talk>>,
    /// What its start comes to, while that goes on.
    starting: Option<watch::Receiver<Option<Started>>>,
}

impl Place {
    /// The process, if one goes on that was greeted.
    fn talk(&self) -> Option<Arc<Talk>> {
        self.talk.clone().filter(|talk| talk.live.over().is_none())
    }

    /// The start that goes on. One that was cut off comes to nothing.
    fn starting(&self) -> Option<watch::Receiver<Option<Started>>> {
        let goes_on = |it: &watch::Receiver<_>| it.has_changed().is_ok();
        self.starting.clone().filter(goes_on)
    }
}

impl Slot {
    fn talk(&self) -> Option<Arc<Talk>> {
        lock(&self.0).talk()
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

/// One request on its way to the process.
struct Says {
    id: u64,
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

/// What a program is started for: the session that is wanted, by whom, and
/// what it is greeted with, whose number is the first of that.
struct Greets {
    wants: Wants,
    enter: Enter,
    greeting: (u64, String),
}

impl Opus {
    /// Starts a program in the place `slot`, says what that came to by
    /// `tells`, and speaks with it for as long as it goes on.
    async fn speaks_with(
        self,
        slot: Arc<Slot>,
        greets: Greets,
        tells: watch::Sender<Option<Started>>,
    ) {
        let started = self.starts_talking(greets).await;
        let (told, speaks) = match started {
            Ok(speaks) => (Ok(speaks.waits.0.clone()), Some(speaks)),
            Err(why) => (Err(why), None),
        };
        {
            let mut place = lock(&slot.0);
            place.starting = None;
            place.talk = told.clone().ok();
        }
        drop(slot);
        tells.send_replace(Some(told));
        drop(tells);
        if let Some(mut speaks) = speaks {
            let live = speaks.waits.0.live.clone();
            let ended = self.passes_on(&mut speaks).await;
            live.finds(ended.clone());
            // Nobody waits any longer than for that.
            drop(speaks);
            self.ends(&live, ended).await;
        }
    }

    /// Starts a program, greets it, and answers it once it said hello and was
    /// told that all is ready.
    async fn starts_talking(&self, greets: Greets) -> Result<Speaks, Unstarted> {
        let until = Instant::now() + STARTS_WITHIN;
        let Greets {
            wants,
            enter,
            greeting: (id, text),
        } = greets;
        let live = timeout_at(until, self.opens(wants, enter)).await;
        let live =
            live.unwrap_or(Err(SILENT))
                .map_err(|why| match why.reason == SESSION_OVER.reason {
                    true => Unstarted::Ended,
                    false => Unstarted::Unopened(why),
                })?;
        let mut written = Written::of(self, &live);
        let greeted = timeout_at(until, async {
            self.process(&live).await.map_err(Unstarted::Refused)?;
            // Whoever asks something of it is not told that nobody knows what
            // became of that: it is not asked yet.
            let unheard = |why| Unstarted::Refused(if why == NOT_KNOWN { UNANSWERED } else { why });
            self.tells(&live, text).await.map_err(unheard)?;
            let greeted = loop {
                match written.line().await {
                    Line::Said(line) => {
                        if let Some(Message::Answer(of, answer)) = message::read(&line)
                            && of == id
                        {
                            break answer.map_err(Unstarted::Fault)?;
                        }
                        // It may ask for something of its own first.
                        if let Some(own) = turned_down(&line) {
                            self.has_told(&live, &own).await;
                        }
                    }
                    Line::Over(ended) => {
                        self.ends(&live, ended.while_asked()).await;
                        return Err(Unstarted::Refused(STOPPED));
                    }
                }
            };
            self.has_told(&live, &message::ready()).await;
            Ok(greeted)
        });
        let greeted = greeted.await;
        let why = match greeted {
            Ok(Ok(greeted)) => {
                let talk = Talk {
                    live: Arc::clone(&live),
                    greeted,
                    waits: Mutex::default(),
                };
                return Ok(Speaks {
                    _live: live,
                    waits: Waiting(Arc::new(talk)),
                    written,
                });
            }
            Ok(Err(why)) => why,
            Err(_) => Unstarted::Refused(SILENT),
        };
        let ended = match &why {
            Unstarted::Fault(_) => Over::UNREADY,
            Unstarted::Refused(why) if *why == SILENT => Over::SILENT,
            _ => Over::UNREACHED,
        };
        // One that was found to have ended otherwise stays so.
        self.ends(&live, ended).await;
        Err(match (why, live.over()) {
            (Unstarted::Refused(_), Some(ended)) if ended.is_exit() => Unstarted::Refused(STOPPED),
            (Unstarted::Refused(why), Some(ended))
                if why.reason == SESSION_OVER.reason && !ended.is_fault() =>
            {
                Unstarted::Ended
            }
            (why, _) => why,
        })
    }

    /// Passes on all that a program says, and answers how it ended. What it
    /// asks for itself it is told in its order, beside whatever it says
    /// meanwhile.
    async fn passes_on(&self, speaks: &mut Speaks) -> Over {
        let (talk, written) = (&*speaks.waits.0, &mut speaks.written);
        let mut owed: VecDeque<String> = VecDeque::new();
        let mut telling: Option<BoxFuture<'_, ()>> = None;
        loop {
            if telling.is_none()
                && let Some(own) = owed.pop_front()
            {
                telling = Some(Box::pin(async move {
                    self.has_told(&talk.live, &own).await;
                }));
            }
            let is_told = async {
                match &mut telling {
                    Some(telling) => telling.await,
                    None => std::future::pending().await,
                }
            };
            let line = tokio::select! {
                biased;
                () = is_told => None,
                line = written.line(), if owed.len() < MAX_OWED => Some(line),
            };
            match line {
                None => telling = None,
                Some(Line::Said(line)) => owed.extend(talk.hears(&line)),
                Some(Line::Over(ended)) if talk.is_asked() => return ended.while_asked(),
                Some(Line::Over(ended)) => return ended,
            }
        }
    }

    /// Tells the process of `live` something it waits for, until that was
    /// heard to arrive or the process is over. It may hear it twice, which
    /// says no more than once does.
    async fn has_told(&self, live: &Live, line: &str) {
        while self.tells(live, line.to_owned()).await.is_err() && live.over().is_none() {
            sleep(RETRY_EVERY).await;
        }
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

/// Why nothing left for the process of `live`. Where that is over by then
/// whoever asks finds the next one.
fn not_left(live: &Live, why: Refusal) -> Unanswered {
    if live.over().is_some() || why.reason == SESSION_OVER.reason {
        Unanswered::Forgotten
    } else {
        Unanswered::Refused(why)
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
    async fn talks(&self, greeting: (u64, String)) -> Started {
        let server = self.server().await.map_err(Unstarted::Unopened)?;
        let slot = self.opus.held.talk(&server);
        let mut ended = 0;
        loop {
            let (mut started, is_own) = {
                let mut place = lock(&slot.0);
                if let Some(talk) = place.talk() {
                    return Ok(talk);
                }
                match place.starting() {
                    Some(started) => (started, false),
                    None => {
                        let (tells, started) = watch::channel(None);
                        place.starting = Some(started.clone());
                        drop(place);
                        self.starts(slot.clone(), greeting.clone(), tells);
                        (started, true)
                    }
                }
            };
            let came = started.wait_for(Option::is_some).await;
            match came.ok().and_then(|came| came.clone()) {
                Some(Err(Unstarted::Ended)) if ended + 1 < STARTS => ended += 1,
                // It was another's to have it started, and they might not.
                Some(Err(Unstarted::Unopened(_))) if !is_own => {}
                Some(came) => return came,
                // The home closes.
                None => return Err(Unstarted::Refused(UNANSWERED)),
            }
        }
    }

    /// Has the program be started in the place `slot`, in a task of its own:
    /// it is nobody's who waits for it.
    fn starts(
        &self,
        slot: Arc<Slot>,
        greeting: (u64, String),
        tells: watch::Sender<Option<Started>>,
    ) {
        let greets = Greets {
            wants: Wants {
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
            },
            enter: self.enter.clone(),
            greeting,
        };
        let speaks = self.opus.clone().speaks_with(slot, greets, tells);
        // It is done once. Begun again after a fault it has nothing to do.
        let once = Mutex::new(Some(speaks));
        let work = move |token: prima::task::Token| -> BoxFuture<'static, Exit> {
            let speaks = lock(&once).take();
            Box::pin(async move {
                if let Some(speaks) = speaks {
                    tokio::select! {
                        () = token.cancelled() => {}
                        () = speaks => {}
                    }
                }
                Exit::Done
            })
        };
        let tasks = self.opus.sanctum.tasks();
        tasks.run("opus.tools_program", Box::new(work));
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
        let admitted = admitted.await.map(drop);
        admitted.map_err(|why| not_left(live, why))
    }

    /// Asks the process one thing, if whoever does may still do so as it
    /// leaves. `is_out` is whether any of it may have left.
    async fn says(&self, talk: &Talk, asks: Says, is_out: &AtomicBool) -> Result<(), Unanswered> {
        let live = &talk.live;
        let not_left = |why| not_left(live, why);
        self.is_let(live, &self.enter).await?;
        // Its person's vault has something newer for it: it is started again
        // with that as soon as nobody waits for it.
        if live.is_outdated.load(Ordering::Relaxed) && !talk.others_wait(asks.id) {
            self.opus.ends(live, Over::RENEWED).await;
            return Err(Unanswered::Forgotten);
        }
        let (named, of) = self.opus.runs_as(live).await.map_err(not_left)?;
        let backends = self.opus.locus.backends().map_err(Unanswered::Refused)?;
        match backends.send(&of, &named, Vec::new(), false).await {
            // One that ended while nobody asked it anything is given nothing.
            // How it did is with what it wrote last, and found by whoever
            // reads that.
            Ok(Given::Ended(_)) => {
                live.ended.cancelled().await;
                return Err(Unanswered::Forgotten);
            }
            Err(Undone::Refused(refused)) => {
                let why = self.opus.meets(live, Undone::Refused(refused)).await;
                return Err(not_left(why));
            }
            Ok(Given::Running) | Err(Undone::Lost) => {}
        }
        // Whatever could keep it from going out is behind it by now.
        if asks.is_use {
            self.is_let(live, &self.uses).await?;
        }
        is_out.store(true, Ordering::Relaxed);
        talk.hands_over(asks.id);
        match backends.send(&of, &named, vec![asks.text], false).await {
            // It may have ended by what it read, and have answered first:
            // whoever reads on finds which.
            Ok(Given::Running | Given::Ended(_)) => Ok(()),
            Err(Undone::Lost) => Err(Unanswered::Lost(STOPPED)),
            Err(Undone::Refused(refused)) => {
                is_out.store(false, Ordering::Relaxed);
                let why = self.opus.meets(live, Undone::Refused(refused)).await;
                Err(not_left(why))
            }
        }
    }

    /// Asks the process one thing, once, and waits for its answer.
    async fn asks(
        &self,
        talk: &Talk,
        asks: Says,
        most: usize,
        is_out: &AtomicBool,
    ) -> Result<Answer, Unanswered> {
        let mut waits = talk.waits(asks.id, most);
        self.says(talk, asks, is_out).await?;
        // The process is over where nobody is there to pass it on.
        let heard = (&mut waits.answer).await.unwrap_or(Err(STOPPED));
        heard.map_err(Unanswered::Lost)
    }

    /// Has `sent` be answered. Whatever is only told, which is that whoever
    /// greeted the program is ready, was told it with its greeting.
    async fn carries(&self, sent: Sent<'_>, is_out: &AtomicBool) -> Result<Heard, Unanswered> {
        let Some(id) = sent.id else {
            return Ok(Heard {
                answer: None,
                session: sent.session.map(str::to_owned),
            });
        };
        let Some(name) = sent.session else {
            let answer = match self.talks((id, sent.text)).await {
                Ok(talk) => (Ok(talk.greeted.clone()), Some(talk.live.id.to_string())),
                Err(Unstarted::Fault(fault)) => (Err(fault), None),
                Err(Unstarted::Refused(why) | Unstarted::Unopened(why)) => {
                    return Err(Unanswered::Refused(why));
                }
                Err(Unstarted::Ended) => return Err(Unanswered::Refused(STOPPED)),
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
        let asks = Says {
            id,
            text: sent.text,
            is_use: sent.is_use,
        };
        let answer = self.asks(&talk, asks, sent.most, is_out);
        Ok(Heard {
            answer: Some(answer.await?),
            session: Some(name.to_owned()),
        })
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
    /// The session of the program `server`'s process, if it was greeted and
    /// nobody waits for anything of it.
    pub(super) fn idle(&self, server: &str) -> Option<RunId> {
        let slot = lock(&self.0).get(server).cloned()?;
        let talk = slot.talk()?;
        let is_idle = lock(&talk.waits).is_empty();
        is_idle.then_some(talk.live.id)
    }

    /// That of the program `server`. Each that nothing is in and nobody looks
    /// at is forgotten.
    pub(super) fn of(&self, server: &str) -> Arc<Slot> {
        let mut all = lock(&self.0);
        all.retain(|_, slot| {
            let is_used = {
                let place = lock(&slot.0);
                place.talk().is_some() || place.starting().is_some()
            };
            is_used || Arc::strong_count(slot) > 1
        });
        all.entry(server.to_owned()).or_default().clone()
    }
}
