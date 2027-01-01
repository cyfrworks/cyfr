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
//!
//! A process nobody uses may be ended for somebody else's sake. Somebody uses
//! it from when they greeted it, or asked it something, until they have done
//! with it. Whoever comes to it does so under the lock it is ended under: it
//! ends before they are there, and they are told so with nothing of theirs
//! sent, or it does not end.

use std::collections::{BTreeMap, VecDeque};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use prima::json::{self, Value, object};
use prima::task::{BoxFuture, Canceller, Exit, Token};
use prima::{Class, Generation, PersonId, Reason, Refusal};
use tokio::sync::{Notify, oneshot, watch};
use tokio::time::{Instant, sleep, timeout_at};

use super::held::{Holds, Live, lock};
use super::output::{Line, Written};
use super::sessions::{Does, Enter, SESSION_OVER, Wants};
use super::{NOT_KNOWN, Programs, UNANSWERED};
use crate::Opus;
use crate::core::session::Over;
use crate::locus::backends::answer::Written as Given;
use crate::locus::backends::client::Undone;
use crate::mcp::client;
use crate::mcp::message::{
    self, Fault, METHOD_NOT_FOUND, Message, NO_ANSWER, TOO_LARGE, TOO_MUCH, unread,
};
use crate::mcp::{Greeting, Heard, Sent, Transport, Unanswered};
use crate::ops::program::Way;

/// What the one process of such a program runs under.
const KEY: &str = "mcp";
/// How long a program may take from when it is asked for to its first answer,
/// over however many calls that wait for it.
const STARTS_WITHIN: Duration = Duration::from_secs(300);
/// How often one greeting has a program started that ended meanwhile by no
/// fault of its own.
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
    "The program didn't respond in time.",
);
const STARTING: Refusal = Refusal::new(
    Class::Timeout,
    Reason::new("tool_server_program_starting"),
    "The program is still starting. Try again in a moment.",
);
const NOT_ONE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("tool_server_program_not_found"),
    "You have no program with this name that is a tool server.",
);

type Answer = Result<Value, Fault>;

/// Why a process that ended as `over` says did not answer what it was asked.
fn unanswered(over: &Over) -> Refusal {
    if *over == Over::TOO_LARGE {
        TOO_LARGE
    } else {
        STOPPED
    }
}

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
    /// What it offers, as it answered that.
    greeted: Value,
    uses: Mutex<Uses>,
    /// Who is told once nobody uses it.
    idles: Arc<Notify>,
    /// Cancelled once nothing of it is read any more: whatever it had for that
    /// is given back.
    left: Token,
}

/// Whoever uses a process just now.
#[derive(Default)]
struct Uses {
    waits: BTreeMap<u64, Waiter>,
    /// How many greeted it and are there still, each of whom may be about to
    /// ask it something.
    guests: usize,
    /// Since when nobody does. None while somebody does.
    idle_since: Option<Instant>,
}

/// One request that is waited for. Its answer is nobody's once this goes.
struct Waits<'t> {
    talk: &'t Talk,
    id: u64,
    answer: oneshot::Receiver<Result<Answer, Refusal>>,
}

impl Drop for Waits<'_> {
    fn drop(&mut self) {
        self.talk.leaves(|uses| drop(uses.waits.remove(&self.id)));
    }
}

/// One who greeted the process, for as long as they may ask it something.
struct Guest(Arc<Talk>);

impl Guest {
    /// None where it is over.
    fn of(talk: Arc<Talk>) -> Option<Self> {
        talk.comes(|uses| uses.guests += 1)?;
        Some(Self(talk))
    }
}

impl Drop for Guest {
    fn drop(&mut self) {
        self.0.leaves(|uses| uses.guests -= 1);
    }
}

/// What a request of a program's own is answered with: nothing of it is done
/// here. None for what asks for nothing.
fn turned_down(line: &[u8]) -> Option<String> {
    let said = json::read_within(line, message::MAX_VALUES).ok()?;
    let asks = said.get("method").is_some();
    let id = said.get("id").filter(|id| asks && **id != Value::Null)?;
    let code = json::read(METHOD_NOT_FOUND.to_string().as_bytes()).ok()?;
    let error = object([
        ("code", code),
        ("message", "CYFR doesn't do this for a tool server.".into()),
    ]);
    Some(json::write(&object([
        ("jsonrpc", "2.0".into()),
        ("id", id.clone()),
        ("error", error),
    ])))
}

impl Talk {
    /// One that was just greeted, by the guest who has it started.
    fn begun(live: Arc<Live>, greeted: Value, idles: Arc<Notify>) -> (Guest, Canceller) {
        let (leaves, left) = Token::new();
        let uses = Uses {
            guests: 1,
            ..Uses::default()
        };
        let talk = Self {
            live,
            greeted,
            uses: Mutex::new(uses),
            idles,
            left,
        };
        (Guest(Arc::new(talk)), leaves)
    }

    /// Has somebody use it, as `does` says. None where it is over.
    fn comes(&self, does: impl FnOnce(&mut Uses)) -> Option<()> {
        let mut uses = lock(&self.uses);
        if self.live.over().is_some() {
            return None;
        }
        uses.idle_since = None;
        does(&mut uses);
        Some(())
    }

    /// Somebody uses it no more, as `does` says.
    fn leaves(&self, does: impl FnOnce(&mut Uses)) {
        let mut uses = lock(&self.uses);
        does(&mut uses);
        if uses.waits.is_empty() && uses.guests == 0 {
            uses.idle_since = Some(Instant::now());
            drop(uses);
            self.idles.notify_waiters();
        }
    }

    /// Since when nobody uses it, where nobody does.
    fn idle_since(&self) -> Option<Instant> {
        lock(&self.uses).idle_since
    }

    /// Finds that it ended as `over` says, if it may by whoever uses it.
    /// Nobody comes to it between.
    fn ends(&self, over: Over, may: impl FnOnce(&Uses) -> bool) -> bool {
        let uses = lock(&self.uses);
        let ends = self.live.over().is_none() && may(&uses);
        if ends {
            self.live.finds(over);
        }
        ends
    }

    /// Waits for the answer to the request `id`, before that is on its way.
    /// None where the process is over.
    fn waits(&self, id: u64, most: usize) -> Option<Waits<'_>> {
        let (sends, answer) = oneshot::channel();
        let waiter = Waiter {
            most,
            answer: sends,
            is_out: false,
        };
        self.comes(|uses| drop(uses.waits.insert(id, waiter)))?;
        Some(Waits {
            talk: self,
            id,
            answer,
        })
    }

    /// The program may have the request `id` from here on.
    fn hands_over(&self, id: u64) {
        if let Some(waiter) = lock(&self.uses).waits.get_mut(&id) {
            waiter.is_out = true;
        }
    }

    /// Whether it was asked for anything that it has not answered.
    fn is_asked(&self) -> bool {
        lock(&self.uses).waits.values().any(|waiter| waiter.is_out)
    }

    /// Passes `line` on to whoever waits for it. Answers what the program is
    /// to be told where it asks for something itself.
    fn hears(&self, line: &[u8]) -> Option<String> {
        let (id, answer) = match message::read(line)? {
            Message::Answer(id, answer) => (id, Ok(answer)),
            Message::Unread(id, why) => (id, Err(unread(why))),
            Message::Other => return turned_down(line),
        };
        let waiter = lock(&self.uses).waits.remove(&id)?;
        let is_long = line.len() > waiter.most;
        // Whoever stopped waiting meanwhile hears nothing.
        drop(
            waiter
                .answer
                .send(if is_long { Err(TOO_LARGE) } else { answer }),
        );
        None
    }
}

/// A process as its own task has it. It is over once this goes, and whoever
/// waits for it hears so.
struct Speaks {
    // It is over before anybody hears that, and nothing of it is read before
    // that is said: they go in this order.
    _live: Holds,
    waits: Waiting,
    written: Written,
    _left: Leaves,
}

/// Everybody who waits for a process. They wait no longer once this goes.
struct Waiting(Arc<Talk>);

impl Drop for Waiting {
    fn drop(&mut self) {
        lock(&self.0.uses).waits.clear();
    }
}

/// Says that a process is read no more once this goes.
struct Leaves(Canceller);

impl Drop for Leaves {
    fn drop(&mut self) {
        self.0.cancel();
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

impl Unstarted {
    /// Why a start came to nothing, where its process `ended` and `why` was found
    /// of it: by no fault of the program's it is made again.
    fn by(why: Self, ended: &Over) -> Self {
        match why {
            Self::Refused(_) if ended.is_exit() => Self::Refused(STOPPED),
            Self::Refused(why)
                if [SESSION_OVER.reason, STOPPED.reason].contains(&why.reason)
                    && !ended.is_fault() =>
            {
                Self::Ended
            }
            why => why,
        }
    }

    /// The same where nothing is known but that it `ended`.
    fn of(ended: &Over) -> Self {
        Self::by(Self::Refused(unanswered(ended)), ended)
    }
}

/// Everybody who waits for a start is a guest of what it comes to, from its
/// very beginning.
type Started = Result<Arc<Guest>, Unstarted>;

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
    /// The process they greeted last, which has them for a guest until they
    /// are done.
    guest: Mutex<Option<Arc<Guest>>>,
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
            guest: Mutex::default(),
        }
    }

    /// Refuses a name that is no program of `rows` that is a server of tools.
    pub(crate) fn is_a_server(rows: &impl arca::ScopedRead, name: &str) -> Result<(), Refusal> {
        let program = super::rows::program(rows, name)?;
        let is_one = program.is_some_and(|it| it.way == Some(Way::Mcp));
        is_one.then_some(()).ok_or(NOT_ONE)
    }

    /// Whether the program `name` was given up when it was last started and
    /// ended, since it never answered its greeting, and that is held against it
    /// still: its person changed nothing of it since. A start of it now says
    /// nothing else before it has answered.
    pub(crate) fn was_given_up(rows: &impl arca::ScopedRead, name: &str) -> Result<bool, Refusal> {
        let program = super::rows::program(rows, name)?;
        let Some(program) = program.filter(|it| it.faults.count > 0) else {
            return Ok(false);
        };
        let sessions = super::rows::sessions_of(rows, &program.server)?;
        let served = sessions.iter().filter(|it| it.way == Way::Mcp);
        let last = served.filter_map(|it| it.reason.as_ref()).next();
        Ok(last == Some(&Over::SILENT))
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
        let (mut told, speaks) = match started {
            Ok((guest, speaks)) => (Ok(Arc::new(guest)), Some(speaks)),
            Err(why) => (Err(why), None),
        };
        {
            let mut place = lock(&slot.0);
            place.starting = None;
            place.talk = speaks.as_ref().map(|speaks| speaks.waits.0.clone());
            // Whoever waits for it may have come once it was over: nobody comes
            // from here on.
            told = told.and_then(|guest: Arc<Guest>| match guest.0.live.over() {
                Some(ended) => Err(Unstarted::of(ended)),
                None => Ok(guest),
            });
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

    /// Starts a program, greets it, and answers it once it said hello, was told
    /// that all is ready, and goes on, with its first guest.
    async fn starts_talking(&self, greets: Greets) -> Result<(Guest, Speaks), Unstarted> {
        let until = Instant::now() + STARTS_WITHIN;
        let Greets {
            wants,
            enter,
            greeting: (id, text),
        } = greets;
        let live = timeout_at(until, self.opens(wants, enter)).await;
        let live = live.unwrap_or(Err(SILENT.into())).map_err(|not| {
            if not.why.reason != SESSION_OVER.reason {
                return Unstarted::Unopened(not.why);
            }
            // Where nobody found what it ended by it is made again.
            let ended = not.ended.as_ref().map(Unstarted::of);
            ended.unwrap_or(Unstarted::Ended)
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
                        match message::read(&line) {
                            Some(Message::Answer(of, answer)) if of == id => {
                                break answer.map_err(Unstarted::Fault)?;
                            }
                            Some(Message::Unread(of, why)) if of == id => {
                                return Err(Unstarted::Refused(unread(why)));
                            }
                            _ => {}
                        }
                        // It may ask for something of its own first.
                        if let Some(own) = turned_down(&line) {
                            self.has_told(&live, &own).await;
                        }
                    }
                    Line::Over(ended) => return Err(self.cut_short(&live, ended).await),
                }
            };
            if self.has_told(&live, &message::ready()).await {
                return Ok(greeted);
            }
            // What it ended by may be behind what it said before.
            loop {
                if let Line::Over(ended) = written.line().await {
                    return Err(self.cut_short(&live, ended).await);
                }
            }
        });
        let greeted = greeted.await;
        let why = match greeted {
            Ok(Ok(greeted)) => {
                let idles = self.held.idles.clone();
                let offer = client::offer(&greeted);
                let (guest, leaves) = Talk::begun(Arc::clone(&live), offer, idles);
                let speaks = Speaks {
                    _live: live,
                    waits: Waiting(guest.0.clone()),
                    written,
                    _left: Leaves(leaves),
                };
                return Ok((guest, speaks));
            }
            Ok(Err(why)) => why,
            Err(_) => Unstarted::Refused(SILENT),
        };
        let ended = match &why {
            Unstarted::Fault(_) => Over::UNREADY,
            Unstarted::Refused(why) if [TOO_LARGE, TOO_MUCH, NO_ANSWER].contains(why) => {
                Over::UNREADY
            }
            Unstarted::Refused(why) if *why == SILENT => Over::SILENT,
            _ => Over::UNREACHED,
        };
        // One that was found to have ended otherwise stays so.
        self.ends(&live, ended).await;
        Err(match live.over() {
            Some(ended) => Unstarted::by(why, ended),
            None => why,
        })
    }

    /// Ends the session of a process that ended as `ended` says before it was
    /// started.
    async fn cut_short(&self, live: &Live, ended: Over) -> Unstarted {
        let why = unanswered(&ended);
        self.ends(live, ended.while_asked()).await;
        Unstarted::Refused(why)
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
    /// heard to arrive or the process is over, and says whether it goes on by
    /// then. It may hear it twice, which says no more than once does.
    async fn has_told(&self, live: &Live, line: &str) -> bool {
        let told = async {
            loop {
                match self.tells(live, line.to_owned()).await {
                    Ok(goes_on) => return goes_on,
                    Err(_) if live.over().is_some() => return false,
                    Err(_) => sleep(RETRY_EVERY).await,
                }
            }
        };
        tokio::select! {
            biased;
            () = live.ended.cancelled() => false,
            goes_on = told => goes_on,
        }
    }

    /// Hands one line to the process of `live`, for its own session, and says
    /// whether it goes on.
    async fn tells(&self, live: &Live, line: String) -> Result<bool, Refusal> {
        let reached = self.gives_to(live).await?;
        match reached.send(vec![line], false).await {
            // It may have ended by what it read, and have answered first:
            // whoever reads on finds which.
            Ok(given) => Ok(matches!(given, Given::Running)),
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

    /// The program's process as whoever asks is a guest there, started and
    /// greeted with `greeting` where none goes on.
    async fn talks(&self, greeting: (u64, String)) -> Started {
        let server = self.server().await.map_err(Unstarted::Unopened)?;
        let slot = self.opus.held.talk(&server);
        let mut ended = 0;
        loop {
            let (mut started, is_own) = {
                let mut place = lock(&slot.0);
                if let Some(guest) = place.talk().and_then(Guest::of) {
                    return Ok(Arc::new(guest));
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
                does: Does::Work,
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
            program.name == name && program.way == Some(Way::Mcp)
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
        // with that as soon as nobody else waits for it.
        let waits_alone = |uses: &Uses| uses.waits.keys().all(|it| *it == asks.id);
        if live.is_outdated.load(Ordering::Relaxed) && talk.ends(Over::RENEWED, waits_alone) {
            self.opus.ends(live, Over::RENEWED).await;
            return Err(Unanswered::Forgotten);
        }
        let reached = self.opus.gives_to(live).await.map_err(not_left)?;
        match reached.send(Vec::new(), false).await {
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
        match reached.send(vec![asks.text], false).await {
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
        let mut waits = talk.waits(asks.id, most).ok_or(Unanswered::Forgotten)?;
        self.says(talk, asks, is_out).await?;
        // The process is over where nobody is there to pass it on.
        let over = || talk.live.over().map_or(STOPPED, unanswered);
        let heard = (&mut waits.answer).await.unwrap_or_else(|_| Err(over()));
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
                Ok(guest) => {
                    let talk = &guest.0;
                    let answer = (Ok(talk.greeted.clone()), Some(talk.live.id.to_string()));
                    *lock(&self.guest) = Some(guest);
                    answer
                }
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
    /// Does `what` with the session of the program `server`'s process, if it
    /// was greeted and nobody uses it. Nobody comes to it before that is done.
    pub(super) fn with_idle<T>(
        &self,
        server: &str,
        what: impl FnOnce(Option<&Arc<Live>>) -> T,
    ) -> T {
        let talk = lock(&self.0).get(server).and_then(|slot| slot.talk());
        let uses = talk.as_ref().map(|talk| (lock(&talk.uses), &talk.live));
        let idle = uses.as_ref().filter(|(uses, _)| uses.idle_since.is_some());
        what(idle.map(|(_, live)| *live))
    }

    /// Ends the process nobody has used for the longest of those `is_one`
    /// says, and answers once what it had is given back. False where each of
    /// them is used. It is started again for whoever uses it next.
    pub(super) async fn gives_way(&self, is_one: impl Fn(&Live) -> bool) -> bool {
        loop {
            let talks: Vec<_> = {
                let all = lock(&self.0);
                all.values().filter_map(|slot| slot.talk()).collect()
            };
            let those = talks.into_iter().filter(|talk| is_one(&talk.live));
            let idle = those.filter_map(|talk| Some((talk.idle_since()?, talk)));
            let Some((_, talk)) = idle.min_by_key(|(since, _)| *since) else {
                return false;
            };
            // Somebody may have come to it since.
            if talk.ends(Over::LET_GO, |uses| uses.idle_since.is_some()) {
                talk.left.cancelled().await;
                return true;
            }
        }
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

#[cfg(test)]
pub(super) mod tests {
    use super::*;
    use crate::programs::held::Held;
    use crate::programs::held::tests::{live, person};

    /// Has `live` be the greeted process of its program, which nobody uses
    /// from now on. What it answers is cancelled once it is read no more.
    pub(in crate::programs) fn greeted(held: &Held, live: Arc<Live>) -> Canceller {
        let slot = held.talk(&live.server);
        let (guest, leaves) = Talk::begun(live, Value::Null, held.idles.clone());
        lock(&slot.0).talk = Some(guest.0.clone());
        leaves
    }

    /// None ends that somebody uses: who greeted it and is there still, or who
    /// waits for an answer, whoever else has done with it. Nobody comes to one
    /// that ended, so that nothing is on its way there.
    #[test]
    fn a_process_ends_only_while_nobody_uses_it() {
        let live = live(1, person(1), Way::Mcp, true);
        let (first, _) = Talk::begun(live.clone(), Value::Null, Arc::default());
        let talk = first.0.clone();
        let ends = || talk.ends(Over::LET_GO, |uses| uses.idle_since.is_some());
        assert!(!ends(), "it was started for somebody");
        let waits = talk.waits(1, 9).unwrap();
        drop(first);
        assert!(!ends());
        let other = talk.waits(2, 9).unwrap();
        let guest = Guest::of(talk.clone()).unwrap();
        drop(waits);
        assert!(!ends());
        drop(other);
        assert!(!ends());
        drop(guest);
        assert!(ends());
        assert_eq!(live.over(), Some(&Over::LET_GO));
        assert!(talk.waits(3, 9).is_none() && Guest::of(talk.clone()).is_none());
        assert!(!ends(), "it is over already");
    }
}
