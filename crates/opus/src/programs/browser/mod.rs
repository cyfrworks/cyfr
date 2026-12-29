// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A person's browser: one process of its driver, which every turn of
//! theirs has windows in and they see the screen of themselves.
//!
//! Whoever opens it hears all that it says (`BrowserHears`), and keeps it
//! open for as long as they do. Whoever may use it asks it something
//! (`Browser`), each for as long as they themselves may. A request is made
//! once: what is lost of its answer is asked for again, and never the
//! request, which may have been done where the browser went before it said.

mod words;

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use prima::json::Members;
use prima::{Class, Generation, Reason, Refusal, ThreadId};
use tokio::sync::Notify;
use tokio::time::{Instant, sleep_until};

pub use words::*;

use super::held::{Holds, Live, lock};
use super::output::{Next, Written};
use super::rows::{self, Session};
use super::sessions::{Enter, Wants, over};
use super::{NO_PROGRAM, ProgramUser, Programs};
use crate::Opus;
use crate::core::session::Over;
use crate::locus::backends::MAX_CHUNK_BYTES;
use crate::locus::backends::message::Size as Terminal;
use crate::locus::browser::END_MS;
use crate::locus::browser::flight::{Flight, Heard, NotAsked, NotSent};
use crate::locus::browser::message::{Size, ToDriver};
use crate::ops::program::Way;

/// What the one process of a browser runs under.
const KEY: &str = "browser";
/// Its terminal, which nobody sees: its size is the driver's own business.
const TERMINAL: Terminal = Terminal {
    rows: 50,
    cols: 200,
};
/// How long a browser may take to start.
const STARTS_WITHIN: Duration = Duration::from_secs(120);
/// How often something is written again that the service was not heard to
/// take, and may be written twice.
const RETRIES: u32 = 5;
const RETRY_EVERY: Duration = Duration::from_secs(1);

const NO_BROWSER: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("program_no_browser"),
    "The program is not a browser.",
);
const PERSON: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("browser_person_invalid"),
    "A browser takes no such language or time zone.",
);
const NOT_STARTED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("browser_not_started"),
    "The browser did not start.",
);
const TOO_LARGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("browser_message_too_large"),
    "This is more than the browser takes.",
);
const GONE: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("browser_not_waiting"),
    "The browser does not wait for this any more.",
);
const FULL: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("browser_screen_busy"),
    "The screen takes this once it took what it was sent before.",
);

fn not_sent(why: NotSent) -> Refusal {
    match why {
        NotSent::Ended => GONE,
        NotSent::TooLarge => TOO_LARGE,
        NotSent::Full => FULL,
    }
}

/// One process of the driver, for whoever asks it and for whoever hears it.
struct Process {
    opus: Opus,
    live: Arc<Live>,
    /// None once it is over.
    flight: Mutex<Option<Flight>>,
    /// Held while a frame is written: none arrives within another.
    writes: tokio::sync::Mutex<()>,
    /// What is to be written of the home's own, in its order, by the one who
    /// hears the browser. None of it does anything twice.
    owed: Mutex<VecDeque<Vec<u8>>>,
    owes: Notify,
}

/// A request on its way to the browser. Whoever stops waiting before all of
/// it is there never learns its number: nothing is waited for then.
struct Asking<'p> {
    process: &'p Process,
    request: Option<u64>,
}

impl Drop for Asking<'_> {
    fn drop(&mut self) {
        if let Some(request) = self.request.take() {
            self.process.forgets(request);
        }
    }
}

/// A piece on its way to the browser's screen, whose connection cannot miss
/// one: it is over where this is let go of first.
struct Sending<'p> {
    process: &'p Process,
    screen: Option<u64>,
}

impl Drop for Sending<'_> {
    fn drop(&mut self) {
        if let Some(screen) = self.screen.take() {
            // Of one that is over nothing is told.
            drop(self.process.owes(|flight| flight.close_screen(screen)));
        }
    }
}

impl Process {
    /// What is under way, or the refusal of whatever is asked once it is
    /// over.
    fn flies<T>(&self, does: impl FnOnce(&mut Flight) -> T) -> Result<T, Refusal> {
        let mut flight = lock(&self.flight);
        let flight = flight.as_mut().ok_or_else(|| over(self.live.over()))?;
        Ok(does(flight))
    }

    /// Waits no longer for the answer of `request`.
    fn forgets(&self, request: u64) {
        // Of a browser that is over nothing is waited for.
        drop(self.flies(|flight| flight.forget(request)));
    }

    /// Has the frame that `made` answers, if any, be written after whatever
    /// is owed already.
    fn owes(&self, made: impl FnOnce(&mut Flight) -> Option<Vec<u8>>) -> Result<(), Refusal> {
        let frame = self.flies(made)?;
        lock(&self.owed).extend(frame);
        self.owes.notify_one();
        Ok(())
    }

    /// Whether whoever `enter`s their rows may use the browser now.
    async fn admits(&self, enter: &Enter) -> Result<(), Refusal> {
        let is_browser = |_: &_, session: &Session| session.way == Way::Browser;
        let (id, by) = (self.live.id, Some(Generation::FIRST));
        let admitted = self.opus.admits(id, by, enter.clone(), is_browser);
        admitted.await.map(drop)
    }

    /// Writes `frame` whole. One that is cut is none to the driver.
    async fn writes(&self, frame: &[u8]) -> Result<(), Refusal> {
        let (named, of) = self.opus.runs_as(&self.live).await?;
        let locus = self.opus.loci.programs_now(self.live.athanor)?;
        let backends = locus.backends()?;
        for piece in frame.chunks(MAX_CHUNK_BYTES) {
            let given = backends.input(&of, &named, piece.to_vec()).await;
            self.opus.given(&self.live, given).await?;
        }
        Ok(())
    }
}

/// A browser that is open, for whoever asks it something. Clones are the
/// same one.
#[derive(Clone)]
pub struct Browser(Arc<Process>);

/// It alone: what it shows is its person's.
impl std::fmt::Debug for Browser {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "the browser {}", self.0.live.id)
    }
}

impl Browser {
    /// Asks the window of `thread` something, if `by` may have it done as it
    /// is asked, and answers what the request is numbered. What came of it is
    /// among what the browser says.
    ///
    /// Where the refusal is of class `uncertain` it may have been done, and
    /// no answer to it is told.
    pub async fn ask(
        &self,
        by: &ProgramUser,
        thread: ThreadId,
        ask: BrowserAsk,
    ) -> Result<u64, Refusal> {
        let (process, ask) = (&*self.0, ask.wire()?);
        let writes = process.writes.lock().await;
        process.admits(&by.enter).await?;
        let sent = process.flies(|flight| flight.ask(window(thread), ask))?;
        let sent = sent.map_err(|why| match why {
            NotAsked::NotReady => over(process.live.over()),
            NotAsked::TooLarge => TOO_LARGE,
        })?;
        let mut asking = Asking {
            process,
            request: Some(sent.id),
        };
        // Others may write between the parts of a page.
        let mut first = Some(writes);
        for frame in sent.frames {
            let writes = match first.take() {
                Some(writes) => writes,
                None => process.writes.lock().await,
            };
            process.writes(&frame).await?;
            drop(writes);
        }
        asking.request = None;
        Ok(sent.id)
    }

    /// Waits no longer for the answer of `request`. It may have been done.
    pub fn forget(&self, request: u64) {
        self.0.forgets(request);
    }

    /// Answers a page's call `call`, once.
    pub async fn respond(&self, call: u64, status: u16, body: String) -> Result<(), Refusal> {
        self.tells(|flight| flight.respond(call, status, body))
            .await
    }

    /// Hands the page that made `call` one event of the run it started, under
    /// the token its page minted. It reaches the page before the answer that
    /// follows it.
    pub async fn tell(&self, call: u64, token: &str, event: Members) -> Result<(), Refusal> {
        self.tells(|flight| flight.tell(call, token, event)).await
    }

    /// Whoever sees the screen `screen` took its first `messages`, so that it
    /// may send more.
    pub fn seen(&self, screen: u64, messages: u64) -> Result<(), Refusal> {
        self.0.owes(|flight| flight.seen(screen, messages))
    }

    /// Sends the screen what its person types and points at there. One that
    /// did not arrive ends the connection, which cannot miss a piece.
    pub async fn send(&self, by: &ProgramUser, screen: u64, bytes: Vec<u8>) -> Result<(), Refusal> {
        let process = &*self.0;
        let _writes = process.writes.lock().await;
        process.admits(&by.enter).await?;
        let frame = process.flies(|flight| flight.send(screen, bytes))?;
        let frame = frame.map_err(not_sent)?;
        let mut sending = Sending {
            process,
            screen: Some(screen),
        };
        process.writes(&frame).await?;
        sending.screen = None;
        Ok(())
    }

    /// The person sees the screen `screen` at this size from now on.
    pub async fn resize(&self, screen: u64, width: u64, height: u64) -> Result<(), Refusal> {
        let size = Size { width, height };
        self.tells(|flight| flight.resize(screen, size).ok_or(NotSent::Ended))
            .await
    }

    /// Nobody sees the screen `screen` any more. The browser and what it
    /// shows stay as they are.
    pub async fn close_screen(&self, screen: u64) -> Result<(), Refusal> {
        self.tells(|flight| flight.close_screen(screen).ok_or(NotSent::Ended))
            .await
    }

    /// Has the frame that `made` answers be written by the one who hears the
    /// browser. It is its person's, for as long as they are let in.
    async fn tells(
        &self,
        made: impl FnOnce(&mut Flight) -> Result<Vec<u8>, NotSent>,
    ) -> Result<(), Refusal> {
        let process = &*self.0;
        let own = process.opus.as_session(&process.live);
        process.admits(&own).await?;
        let mut why = None;
        process.owes(|flight| made(flight).map_err(|it| why = Some(it)).ok())?;
        why.map_or(Ok(()), |why| Err(not_sent(why)))
    }
}

/// All that a browser says, for the one who keeps it open: it ends with
/// this. Whatever the browser is told is written as this is asked for more.
pub struct BrowserHears {
    process: Arc<Process>,
    live: Holds,
    written: Written,
    said: VecDeque<Heard>,
    /// Whether it said that it runs.
    is_ready: bool,
    unheard: u32,
    over: Option<BrowserOver>,
    is_told: bool,
}

impl std::fmt::Debug for BrowserHears {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "what the browser {} says", self.live.id)
    }
}

impl BrowserHears {
    async fn breaks(&mut self, ended: Over) {
        self.live.finds(ended.clone());
        let ended = self.live.over().cloned().unwrap_or(ended);
        if let Some(flight) = lock(&self.process.flight).take() {
            self.over = Some(BrowserOver {
                reason: ended.says().into_owned(),
                left: flight.cut().into(),
            });
        }
        self.process.opus.ends(&self.live, ended).await;
    }

    /// Writes what is owed, and takes the next of what the browser writes.
    /// Whoever stops waiting has lost nothing.
    async fn hears(&mut self) {
        let process = self.process.clone();
        loop {
            let frame = lock(&process.owed).front().cloned();
            let Some(frame) = frame else {
                break;
            };
            let writes = process.writes.lock().await;
            let written = process.writes(&frame).await;
            drop(writes);
            match written {
                Ok(()) => {
                    // Nobody else takes any.
                    lock(&process.owed).pop_front();
                    self.unheard = 0;
                }
                // How it ended is with what it wrote last.
                Err(_) if process.live.over().is_some() => lock(&process.owed).clear(),
                Err(why) if why.reason == over(None).reason => lock(&process.owed).clear(),
                Err(_) if self.unheard < RETRIES => {
                    self.unheard += 1;
                    tokio::time::sleep(RETRY_EVERY).await;
                }
                Err(_) => return self.breaks(Over::UNREACHED).await,
            }
        }
        let next = tokio::select! {
            biased;
            () = process.owes.notified() => return,
            next = self.written.next() => next,
        };
        let taken = match next {
            Next::Wrote(bytes) => process.flies(|flight| flight.take(&bytes)),
            Next::Missed(_) => process.flies(|flight| flight.take_tail(&[])),
            Next::Over(ended) if self.is_ready => return self.breaks(ended).await,
            Next::Over(ended) => return self.breaks(ended.while_asked()).await,
        };
        let Ok(taken) = taken else {
            return;
        };
        lock(&process.owed).extend(taken.write);
        for heard in taken.heard {
            if let Heard::CalledAmiss { call, reads } = heard {
                // It is of no page that was handed over, or none at all.
                let (status, body) = if reads { (403, "{}") } else { (400, "{}") };
                let refused = |flight: &mut Flight| flight.respond(call, status, body.to_owned());
                // It is written as this goes on.
                drop(process.owes(|flight| refused(flight).ok()));
            } else {
                self.said.push_back(heard);
            }
        }
    }

    /// Waits until the browser runs, or answers how it ended instead.
    async fn starts(&mut self) -> Result<(), (Over, Refusal)> {
        loop {
            match self.said.pop_front() {
                Some(Heard::Ready) => {
                    self.is_ready = true;
                    return Ok(());
                }
                Some(Heard::NotStarted(why)) => {
                    let why = Refusal {
                        message: says(&why).into(),
                        ..NOT_STARTED
                    };
                    return Err((Over::driver("unrunnable"), why));
                }
                Some(Heard::OtherVersion) => {
                    let ended = Over::driver("old_driver");
                    let why = over(Some(&ended));
                    return Err((ended, why));
                }
                Some(_) => {}
                None if self.over.is_some() => {
                    let ended = self.live.over().cloned().unwrap_or(Over::CLOSED);
                    let why = over(Some(&ended));
                    return Err((ended, why));
                }
                None => self.hears().await,
            }
        }
    }

    /// The next the browser says, and none after its end. Whoever stops
    /// waiting has lost nothing.
    pub async fn next(&mut self) -> Option<BrowserSaid> {
        loop {
            match self.said.pop_front() {
                // It ended by itself, and wrote what it holds.
                Some(Heard::Bye) => self.breaks(Over::exited(Some(0))).await,
                Some(heard) => {
                    if let Some(said) = BrowserSaid::of(heard) {
                        return Some(said);
                    }
                }
                None => match &self.over {
                    Some(over) => {
                        let is_first = !std::mem::replace(&mut self.is_told, true);
                        return is_first.then(|| BrowserSaid::Over(over.clone()));
                    }
                    None => self.hears().await,
                },
            }
        }
    }

    /// Ends the browser, which has a moment to write what it holds, a sign-in
    /// just made among it. Answers all that it said until then and nobody
    /// heard: the tabs of its windows as they were last, and its end.
    pub async fn end(mut self) -> Vec<BrowserSaid> {
        let until = Instant::now() + Duration::from_millis(END_MS);
        lock(&self.process.owed).extend(ToDriver::End.frame());
        let mut said = Vec::new();
        loop {
            while let Some(heard) = self.said.pop_front() {
                if heard == Heard::Bye {
                    self.breaks(Over::CLOSED).await;
                }
                said.extend(BrowserSaid::of(heard));
            }
            if let Some(over) = &self.over {
                said.push(BrowserSaid::Over(over.clone()));
                return said;
            }
            let is_late = tokio::select! {
                biased;
                () = self.hears() => false,
                () = sleep_until(until) => true,
            };
            if is_late {
                self.breaks(Over::CLOSED).await;
            }
        }
    }
}

impl Programs<'_> {
    /// Opens the browser `name` of whoever is `by`, and answers it once it
    /// runs. It is its person's, whoever of theirs asked for it first, and
    /// one at a time.
    pub async fn browser(
        &self,
        by: &ProgramUser,
        name: &str,
        person: &BrowserPerson,
    ) -> Result<(Browser, BrowserHears), Refusal> {
        let opus = self.opus;
        let argv = person.argv().ok_or(PERSON)?;
        self.browses(name, &by.enter).await?;
        let wants = Wants {
            program: name.to_owned(),
            way: Way::Browser,
            key: Some(KEY.to_owned()),
            argv,
            size: Some(TERMINAL),
            call_key: None,
            person: by.person,
            standing: None,
            repairs: false,
        };
        let holds = opus.opens(wants, by.enter.clone()).await?;
        let live = holds.clone();
        let process = Arc::new(Process {
            opus: opus.clone(),
            live: live.clone(),
            flight: Mutex::new(Some(Flight::begun())),
            writes: tokio::sync::Mutex::default(),
            owed: Mutex::default(),
            owes: Notify::new(),
        });
        let mut hears = BrowserHears {
            process: process.clone(),
            live: holds,
            written: Written::of(opus, &live),
            said: VecDeque::new(),
            is_ready: false,
            unheard: 0,
            over: None,
            is_told: false,
        };
        let started = tokio::select! {
            biased;
            started = hears.starts() => started,
            () = tokio::time::sleep(STARTS_WITHIN) => Err((Over::SILENT, NOT_STARTED)),
        };
        if let Err((ended, why)) = started {
            hears.breaks(ended).await;
            return Err(why);
        }
        Ok((Browser(process), hears))
    }

    /// Refuses a program `name` that is no browser of whoever `enter`s their
    /// rows.
    async fn browses(&self, name: &str, enter: &Enter) -> Result<(), Refusal> {
        let (enter, name) = (enter.clone(), name.to_owned());
        let store = self.opus.sanctum.store();
        let found = store.write(arca::Lane::Normal, move |tx| {
            let program = rows::program(&tx.athanor(&enter(tx)?), &name)?;
            let program = program.ok_or(NO_PROGRAM)?;
            (program.way == Way::Browser)
                .then_some(())
                .ok_or(NO_BROWSER)
        });
        found.await
    }
}
