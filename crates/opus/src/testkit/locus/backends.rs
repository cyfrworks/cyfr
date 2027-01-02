// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The backends service as a home meets it, on a loopback listener in the
//! test's own process. It hears what the service hears and refuses what the
//! service refuses, and a test plays each program's part. What it has of one
//! home it has of that one alone.
//!
//! ```
//! # #[tokio::main(flavor = "current_thread")]
//! # async fn main() {
//! use opus::testkit::locus::backends::{Does, FakeBackends, Heard};
//!
//! let backends = FakeBackends::serve().await;
//! backends.plays("echo-server", || {
//!     |heard: Heard<'_>| match heard {
//!         Heard::Line("bye") => vec![Does::Exits(0)],
//!         Heard::Line(line) => vec![Does::line(line)],
//!         _ => Vec::new(),
//!     }
//! });
//! # }
//! ```

pub(crate) mod answers;
mod buffer;
mod service;
#[cfg(test)]
mod tests;

use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use prima::digest::Digest;
use prima::locus::attested::Vm;
use prima::locus::envelope::AUTH_HEADER;
use prima::locus::worker::Root;
use prima::{HomeId, Refusal};
use tokio::io::{AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::task::AbortHandle;

pub use crate::locus::backends::{
    Code, Lifetime, MAX_CHUNK_BYTES, Operation, OwnerVersion, answer, client, message,
};

use self::service::{Answered, Began, Parts, Says, Service, home_of, lock};
use super::homes::{Homes, Known, Unheard, home};
use super::http::{Head, read_head};
use super::pool::Pool;
use crate::LocusClient;
use crate::locus::backends::answer::{Disk, EndedBy, Refused, Uids};
use crate::locus::backends::client::Backends;
use crate::locus::backends::message::{Process, Size};
use crate::locus::backends::{BOOT_HEADER, BackendsKey, VERSION};
use crate::locus::http::read_exactly;
use crate::locus::now_ms;
use crate::locus::pool::ROUTE;

/// The bounds the service alone is held to, as the stand-in has them.
#[cfg(test)]
pub(crate) mod bounds {
    pub(crate) use super::buffer::{
        LINE_CHARGE_BYTES, MAX_BUFFER_BYTES, MAX_BUFFER_LINES, STDERR_TAIL_BYTES,
        STDERR_TAIL_SLACK_BYTES,
    };
    pub(crate) use super::service::{
        CRASH_WINDOW_MS, MAX_NONCES, MAX_SESSIONS, RESTART_BACKOFF_MS,
    };
}

/// The client that Opus speaks to a home's backends service with.
pub fn client_of(locus: &LocusClient) -> Result<&Backends, Refusal> {
    locus.backends()
}

/// A process as it is started.
#[derive(Clone, PartialEq, Eq)]
pub struct Start {
    pub of: OwnerVersion,
    pub process: Process,
    pub command: String,
    pub argv: Vec<String>,
    /// Its program's variables, opened.
    pub environment: BTreeMap<String, String>,
    /// Its terminal's size, as it was last set.
    pub size: Option<Size>,
    pub packs: Option<Digest>,
    /// Whether it has its folder and nothing else of its person's.
    pub apart: bool,
}

/// Which it is, and never what it was given.
impl std::fmt::Debug for Start {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{:?} of {:?}", self.process, self.of)
    }
}

/// What reaches a process.
#[derive(Debug, Clone, Copy)]
pub enum Heard<'h> {
    Started(&'h Start),
    Line(&'h str),
    Bytes(&'h [u8]),
    Resized(Size),
}

/// What a process does.
#[derive(Clone, PartialEq, Eq)]
pub enum Does {
    /// It writes to its standard output, or to its terminal.
    Writes(Vec<u8>),
    /// It writes to its standard error.
    Complains(Vec<u8>),
    /// It asks for a host it is not let reach.
    IsRefused(&'static str),
    Exits(u8),
    /// It is ended by a signal, and nobody of the service's sent it.
    Dies,
    /// It is ended for memory.
    Starves(EndedBy),
}

impl Does {
    /// It writes one whole line.
    pub fn line(line: &str) -> Self {
        Self::Writes(format!("{line}\n").into_bytes())
    }
}

/// How much it writes, and never what.
impl std::fmt::Debug for Does {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Writes(bytes) => write!(f, "writes {} bytes", bytes.len()),
            Self::Complains(bytes) => write!(f, "complains in {} bytes", bytes.len()),
            Self::IsRefused(host) => write!(f, "is refused {host}"),
            Self::Exits(code) => write!(f, "exits with {code}"),
            Self::Dies => f.write_str("dies"),
            Self::Starves(by) => write!(f, "is ended for memory: {}", by.name()),
        }
    }
}

/// One process's part, from its start to its end.
pub trait Plays: Send {
    fn hears(&mut self, heard: Heard<'_>) -> Vec<Does>;
}

impl<F: FnMut(Heard<'_>) -> Vec<Does> + Send> Plays for F {
    fn hears(&mut self, heard: Heard<'_>) -> Vec<Does> {
        self(heard)
    }
}

/// The service's process, which is one for all its homes.
struct Serving {
    homes: Homes,
    /// What it counted of its programs.
    pool: Pool,
    parts: Arc<Mutex<Parts>>,
    /// What it has of each home, and what it knew that home by as it came to.
    of: Mutex<BTreeMap<HomeId, (Known, Arc<Service>)>>,
    /// The start it is at.
    began: Mutex<Arc<Began>>,
    is_down: AtomicBool,
    is_another_release: AtomicBool,
    /// Whether each person has a VM of their own.
    gives_vms: AtomicBool,
}

impl Serving {
    /// Starts it, by a name that no other start has, of this service or another.
    fn starts() -> Arc<Began> {
        static STARTS: AtomicU64 = AtomicU64::new(1);
        let nth = STARTS.fetch_add(1, Ordering::Relaxed);
        Arc::new(Began::new(format!("bb_{nth:032x}")))
    }

    /// The start it is at.
    fn began(&self) -> Arc<Began> {
        lock(&self.began).clone()
    }

    fn made(&self, known: Option<Known>) -> Arc<Service> {
        let key = known.map(|known| BackendsKey::new(known.root().backends_key()));
        let made = Service::new(key, self.began(), now_ms(), self.parts.clone());
        made.state().gives_vms = self.gives_vms.load(Ordering::Relaxed);
        Arc::new(made)
    }

    /// What it has of `home`. Of one it does not know, or knows by something
    /// else than it did, nothing is left.
    fn of(&self, home: HomeId) -> Result<Arc<Service>, Unheard> {
        let known = self.homes.known(home);
        let mut of = lock(&self.of);
        if let Some((by, service)) = of.get(&home)
            && known == Ok(*by)
        {
            return Ok(service.clone());
        }
        of.remove(&home);
        let known = known?;
        let service = self.made(Some(known));
        of.insert(home, (known, service.clone()));
        Ok(service)
    }

    /// What answers a request to `path` under the header `auth`: all it has of
    /// the home this names, or what has no home, and takes only what nobody has
    /// to sign.
    fn asked(&self, path: &str, auth: Option<&str>) -> Result<Arc<Service>, Code> {
        let named = auth.and_then(|header| home_of(path, header));
        match named.map(|home| self.of(home)) {
            Some(Ok(service)) => Ok(service),
            Some(Err(Unheard::Unsaid)) => Err(Code::Unavailable),
            Some(Err(Unheard::UnknownHome | Unheard::Unverified(_))) | None => Ok(self.made(None)),
        }
    }
}

/// Ends the service with the last that has it.
struct Listening(AbortHandle);

impl Drop for Listening {
    fn drop(&mut self) {
        self.0.abort();
    }
}

/// The backends service, for a test, and all it has of one home. It ends with
/// the last value of it.
pub struct FakeBackends {
    serving: Arc<Serving>,
    home: HomeId,
    at: SocketAddr,
    listening: Arc<Listening>,
}

impl FakeBackends {
    /// One that has the usual home.
    pub async fn serve() -> Self {
        Self::serving(Homes::default()).await
    }

    /// One that has these homes. A test asks it of the usual one, and of each
    /// other by `of`.
    #[expect(
        clippy::disallowed_methods,
        reason = "a stand-in listens beside its test, under no home's scope"
    )]
    pub async fn serving(homes: Homes) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await;
        let listener = listener.expect("a loopback port is free");
        let at = listener.local_addr().expect("a listener has an address");
        let serving = Arc::new(Serving {
            pool: Pool::backends(homes.clone()),
            homes,
            parts: Arc::default(),
            of: Mutex::default(),
            began: Mutex::new(Serving::starts()),
            is_down: AtomicBool::new(false),
            is_another_release: AtomicBool::new(false),
            gives_vms: AtomicBool::new(false),
        });
        let serves = serving.clone();
        let listening = tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let serving = serves.clone();
                tokio::spawn(async move { serve(&serving, stream).await });
            }
        });
        Self {
            serving,
            home: home(),
            at,
            listening: Arc::new(Listening(listening.abort_handle())),
        }
    }

    /// The same service, and what it has of `home`.
    pub fn of(&self, home: HomeId) -> Self {
        Self {
            serving: self.serving.clone(),
            home,
            at: self.at,
            listening: self.listening.clone(),
        }
    }

    /// The home it is asked of.
    pub fn home(&self) -> HomeId {
        self.home
    }

    /// What it knows that home by just now, as the home has it.
    pub fn root(&self) -> Root {
        self.serving.homes.root(self.home)
    }

    /// What it has of the home, which is nothing of one it does not know.
    fn service(&self) -> Arc<Service> {
        let known = self.serving.of(self.home);
        known.unwrap_or_else(|_| self.serving.made(None))
    }

    /// Where it listens: a host and a port.
    pub fn address(&self) -> String {
        self.at.to_string()
    }

    /// What it counted of its programs.
    pub fn pool(&self) -> &Pool {
        &self.serving.pool
    }

    /// Its own start, as it greets whoever asks.
    pub fn boot(&self) -> String {
        self.serving.began().boot.clone()
    }

    /// Each process of a program with this command plays the part `part`
    /// makes. One nobody gave a part says nothing until it is ended.
    pub fn plays<P: Plays + 'static>(
        &self,
        command: &str,
        part: impl Fn() -> P + Send + Sync + 'static,
    ) {
        let part = Arc::new(move || Box::new(part()) as Box<dyn Plays>);
        lock(&self.serving.parts).insert(command.to_owned(), part);
    }

    /// Each process that runs, by its session's name, the oldest first.
    pub fn running(&self) -> Vec<(String, Start)> {
        self.service().state().starts()
    }

    /// Waits until `count` processes run, and answers them.
    pub async fn until_running(&self, count: usize) -> Vec<(String, Start)> {
        let service = self.service();
        let running = service.until(None, |state, _| {
            let running = state.starts();
            (running.len() == count).then_some(running)
        });
        match running.await {
            Some(Ok(running)) => running,
            _ => panic!("the service started again meanwhile"),
        }
    }

    /// Whether the program of the process `session` is said to wait for its next
    /// work, and so to go first where there is no room.
    pub fn waits(&self, session: &str) -> bool {
        self.service().state().waits(session)
    }

    /// Waits until that of the process `session` is said not to any more.
    pub async fn until_at_work(&self, session: &str) {
        let service = self.service();
        let is_so = service.until(None, |state, _| (!state.waits(session)).then_some(()));
        assert!(is_so.await.is_some(), "the service started again meanwhile");
    }

    /// Waits until whoever reads the process `session` has all it wrote, and asks
    /// for what comes after that.
    pub async fn until_heard_out(&self, session: &str) {
        let service = self.service();
        let is_so = service.until(None, |state, _| state.is_heard_out(session).then_some(()));
        assert!(is_so.await.is_some(), "the service started again meanwhile");
    }

    /// Waits until an `operation` is heard that is not answered yet.
    pub async fn until_heard(&self, operation: Operation) {
        let service = self.service();
        let heard = service.until(None, |state, _| {
            state.under_way.contains(&operation).then_some(())
        });
        assert!(heard.await.is_some(), "the service started again meanwhile");
    }

    /// Waits until every `operation` that was heard is answered.
    pub async fn until_answered(&self, operation: Operation) {
        let service = self.service();
        let answered = service.until(None, |state, _| {
            (!state.under_way.contains(&operation)).then_some(())
        });
        assert!(
            answered.await.is_some(),
            "the service started again meanwhile"
        );
    }

    /// All that was handed to the process `session`: each line, or each
    /// input of its terminal's, in order.
    pub fn told(&self, session: &str) -> Vec<Vec<u8>> {
        self.service().state().told(session)
    }

    /// The process `session` does something nobody asked it for.
    pub fn has(&self, session: &str, does: Vec<Does>) {
        self.service().has(session, does);
    }

    /// Each disk it has of the home's people.
    pub fn disks(&self) -> Vec<Disk> {
        self.service().state().disks()
    }

    /// It has a disk by the name `athanor` too, with the kept homes `home_ids`.
    pub fn has_disk(&self, athanor: &str, home_ids: &[&str]) {
        let (athanor, home_ids) = (athanor.to_owned(), home_ids.iter());
        let home_ids = home_ids.map(|it| (*it).to_owned()).collect();
        let disk = Disk { athanor, home_ids };
        self.service().state().disks_are([disk].into_iter());
    }

    /// Each kept home on them.
    pub fn kept(&self) -> Vec<String> {
        let disks = self.disks().into_iter();
        disks.flat_map(|disk| disk.home_ids).collect()
    }

    /// The packs `digest` names, if they were handed over whole for
    /// `athanor`.
    pub fn packs(&self, athanor: &str, digest: Digest) -> Option<Vec<u8>> {
        self.service().state().packs_of(athanor, digest)
    }

    /// The kept home `home_id` holds so many bytes, as it is measured.
    pub fn measures(&self, home_id: &str, bytes: u64) {
        self.service().state().measures(home_id, bytes);
    }

    /// The programs of `athanor` run in this VM from here on, as its Locus says
    /// wherever a process is started or found again. Without one they run in
    /// none.
    pub fn has_vm(&self, athanor: &str, vm: Option<Vm>) {
        let service = self.service();
        let mut state = service.state();
        match vm {
            Some(vm) => drop(state.vms.insert(athanor.to_owned(), vm)),
            None => drop(state.vms.remove(athanor)),
        }
    }

    /// Everybody's programs run in a VM of their own from here on, as on a node
    /// that is there for that.
    pub fn gives_vms(&self) {
        self.serving.gives_vms.store(true, Ordering::Relaxed);
        for (_, service) in lock(&self.serving.of).values() {
            service.state().gives_vms = true;
        }
    }

    /// What it says of a VM from here on is what it said of that athanor's first,
    /// whatever it is asked.
    pub fn repeats_itself(&self) {
        self.service().state().repeats = true;
    }

    /// It leaves out what is said of a VM from here on, and says that each process
    /// has ended where `as_ended`, though it runs.
    pub fn hides_vms(&self, as_ended: bool) {
        self.service().state().hides = Some(as_ended);
    }

    /// What it says of a VM from here on is somebody else's word than its
    /// Locus's.
    pub fn is_forged(&self) {
        self.service().state().signs = 9;
    }

    /// How often a process that runs was asked for again.
    pub fn found_again(&self) -> usize {
        self.service().state().found_again
    }

    /// How often it was asked how an owner of its fares.
    pub fn seen_again(&self) -> usize {
        self.service().state().seen_again
    }

    /// How many identities it has for processes that keep no home.
    pub fn has_uids(&self, size: u64) {
        self.service().state().uids = Uids { size, free: size };
    }

    fn says(&self, operation: Operation, says: Says) {
        let service = self.service();
        let mut state = service.state();
        state.says.entry(operation).or_default().push_back(says);
    }

    /// The next `operation` that is heard goes on by itself, and what is said
    /// of the next one after this is said of the one after it.
    pub fn passes(&self, operation: Operation) {
        self.says(operation, Says::Goes);
    }

    /// The next `operation` that is heard is refused so, whatever it would
    /// have come to.
    pub fn refuses(&self, operation: Operation, refused: impl Into<Refused>) {
        self.says(operation, Says::Refuses(refused.into()));
    }

    /// The next `operation` that is heard is not answered until it is let
    /// go.
    pub fn holds(&self, operation: Operation) {
        self.says(operation, Says::Waits);
    }

    /// Lets one `operation` that is held, or the next one, go on.
    pub fn lets_go(&self, operation: Operation) {
        self.service().lets_go(operation, Ok(()));
    }

    /// Holds the next `operation`, and answers what lets it go, whatever the
    /// home is known by then.
    pub fn holds_until(&self, operation: Operation) -> impl FnOnce() + use<> {
        self.holds(operation);
        let service = self.service();
        move || service.lets_go(operation, Ok(()))
    }

    /// Answers a held operation with the named refusal.
    pub fn refuses_held(&self, operation: Operation, code: Code) {
        self.service().lets_go(operation, Err(code.into()));
    }

    /// The next `operation` is done, and its answer never comes.
    pub fn loses(&self, operation: Operation) {
        self.service().state().loses.push(operation);
    }

    /// Whether whoever connects is hung up on, with nothing heard.
    pub fn is_down(&self, is_down: bool) {
        self.serving.is_down.store(is_down, Ordering::Relaxed);
    }

    /// Whether it is one of another release, which takes nothing the home says.
    pub fn is_another_release(&self, is_another: bool) {
        let its = &self.serving.is_another_release;
        its.store(is_another, Ordering::Relaxed);
    }

    /// The most bytes it keeps of what each process that starts from here on
    /// writes, for a test of what nobody was in time for.
    pub fn keeps(&self, bytes: usize) {
        self.service().state().keeps = bytes;
    }

    /// Starts again: another boot, which knows no owner of any home's and has
    /// no process. What was asked of it and not answered yet never is.
    pub fn starts_again(&self) {
        self.begins(Serving::starts());
    }

    /// The same, and it calls its start `boot`, as another service may have by
    /// then.
    pub fn starts_again_as(&self, boot: String) {
        self.begins(Arc::new(Began::new(boot)));
    }

    fn begins(&self, began: Arc<Began>) {
        *lock(&self.serving.began) = began;
        for (_, service) in lock(&self.serving.of).values() {
            service.restart(self.serving.began());
        }
    }

    /// Its clock goes on by so much at once: what a lease, an idle process
    /// and a wait are measured by. A signature's time is not.
    pub fn advance(&self, by: Duration) {
        self.service().advance(by);
    }
}

/// Answers the one request of a connection, as the client makes them.
async fn serve(serving: &Serving, stream: TcpStream) {
    let mut stream = BufReader::new(stream);
    if serving.is_down.load(Ordering::Relaxed) {
        return;
    }
    let Ok(Some(head)) = read_head(&mut stream).await else {
        return;
    };
    // One that is lost ends the connection with nothing said.
    let Some((status, body)) = answered(serving, &head, &mut stream).await else {
        return;
    };
    let began = serving.began();
    let boot = &began.boot;
    let head = format!(
        "HTTP/1.1 {status} Said\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\
         {BOOT_HEADER}: {boot}\r\nconnection: close\r\n\r\n",
        body.len()
    );
    // Whoever left hears nothing.
    let _ = stream.write_all(head.as_bytes()).await;
    let _ = stream.write_all(body.as_bytes()).await;
    let _ = stream.flush().await;
}

/// The status and the body that the request `head` begins is answered, whose
/// own body is still in `stream`. None for one that hears nothing.
async fn answered(
    serving: &Serving,
    head: &Head,
    stream: &mut BufReader<TcpStream>,
) -> Option<(u16, String)> {
    let auth = head.header(AUTH_HEADER);
    let (method, path) = (head.method.as_str(), head.path.as_str());
    if (method, path) == ("POST", ROUTE) {
        let bytes = head.body_bytes().unwrap_or_default();
        let body = read_exactly(stream, bytes).await.ok()?;
        return Some(serving.pool.answers(auth, &body));
    }
    if serving.is_another_release.load(Ordering::Relaxed) {
        let body = format!(r#"{{"error":"version","version":{}}}"#, VERSION - 1);
        return Some((Code::Version.status(), body));
    }
    let refused = |code: Code| {
        let Answered { status, body, .. } = Answered::refused(&code.into(), true);
        Some((status, body))
    };
    let service = match serving.asked(path, auth) {
        Ok(service) => service,
        Err(code) => return refused(code),
    };
    let auth: Vec<&str> = auth.into_iter().collect();
    let admitted = match service.admits(now_ms(), method, path, &auth) {
        Ok(admitted) => admitted,
        Err(code) => return refused(code),
    };
    let code = match head.body_bytes() {
        None => Code::BadRequest,
        Some(bytes) if bytes > admitted.most() => Code::TooLarge,
        Some(bytes) => {
            let Ok(body) = read_exactly(stream, bytes).await else {
                service.withdraw(&admitted);
                return None;
            };
            let Answered { status, body, .. } = service.answers(admitted, &body).await?;
            return Some((status, body));
        }
    };
    service.withdraw(&admitted);
    refused(code)
}
