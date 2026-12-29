// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The backends service as a home meets it, on a loopback listener in the
//! test's own process. It hears what the service hears and refuses what the
//! service refuses, and a test plays each program's part.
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
use std::sync::Arc;
use std::time::Duration;

use prima::Refusal;
use prima::digest::Digest;
use prima::locus::envelope::AUTH_HEADER;
use prima::mac::Key;
use prima::secret::Secret;
use tokio::io::{AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::task::AbortHandle;

pub use crate::locus::backends::{
    BackendsKey, Code, Lifetime, MAX_CHUNK_BYTES, Operation, OwnerVersion, answer, client, message,
};

use self::service::{Answered, Says, Service};
use super::http::read_head;
use crate::LocusClient;
use crate::locus::backends::BOOT_HEADER;
use crate::locus::backends::answer::{EndedBy, Refused, Uids};
use crate::locus::backends::client::{Backends, BackendsEndpoint};
use crate::locus::backends::message::{Process, Size};
use crate::locus::http::read_exactly;
use crate::locus::now_ms;

/// The bounds the service alone is held to, as the stand-in has them.
#[cfg(test)]
pub(crate) mod bounds {
    pub(crate) use super::buffer::{
        LINE_CHARGE_BYTES, MAX_BUFFER_BYTES, MAX_BUFFER_LINES, STDERR_TAIL_BYTES,
        STDERR_TAIL_SLACK_BYTES,
    };
    pub(crate) use super::service::{
        CRASH_WINDOW_MS, MAX_CRASHES, MAX_NONCES, MAX_SESSIONS, RESTART_BACKOFF_MS,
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

/// The backends service, for a test. It ends with the value.
pub struct FakeBackends {
    service: Arc<Service>,
    at: SocketAddr,
    listening: AbortHandle,
}

impl Drop for FakeBackends {
    fn drop(&mut self) {
        self.listening.abort();
    }
}

const KEY: [u8; 32] = [11; 32];

impl FakeBackends {
    #[expect(
        clippy::disallowed_methods,
        reason = "a stand-in listens beside its test, under no home's scope"
    )]
    pub async fn serve() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await;
        let listener = listener.expect("a loopback port is free");
        let at = listener.local_addr().expect("a listener has an address");
        let key = BackendsKey::new(Key::new(KEY));
        let service = Arc::new(Service::new(Some(key), boot(1), now_ms()));
        let serving = service.clone();
        let listening = tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let service = serving.clone();
                tokio::spawn(async move { serve(&service, stream).await });
            }
        });
        Self {
            service,
            at,
            listening: listening.abort_handle(),
        }
    }

    /// Where it answers, and the secret it knows its home by.
    pub fn endpoint(&self) -> BackendsEndpoint {
        BackendsEndpoint {
            url: format!("http://{}", self.at),
            key: BackendsKey::new(Secret::new(KEY)),
        }
    }

    /// Its own start, as it greets whoever asks.
    pub fn boot(&self) -> String {
        self.service.state().boot.clone()
    }

    /// Each process of a program with this command plays the part `part`
    /// makes. One nobody gave a part says nothing until it is ended.
    pub fn plays<P: Plays + 'static>(
        &self,
        command: &str,
        part: impl Fn() -> P + Send + Sync + 'static,
    ) {
        let part = Arc::new(move || Box::new(part()) as Box<dyn Plays>);
        self.service.parts().insert(command.to_owned(), part);
    }

    /// Each process that runs, by its session's name, the oldest first.
    pub fn running(&self) -> Vec<(String, Start)> {
        self.service.state().starts()
    }

    /// Waits until `count` processes run, and answers them.
    pub async fn until_running(&self, count: usize) -> Vec<(String, Start)> {
        let running = self.service.until(None, |state, _| {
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
        self.service.state().waits(session)
    }

    /// Waits until that of the process `session` is said not to any more.
    pub async fn until_at_work(&self, session: &str) {
        let is_so = self
            .service
            .until(None, |state, _| (!state.waits(session)).then_some(()));
        assert!(is_so.await.is_some(), "the service started again meanwhile");
    }

    /// Waits until an `operation` is heard that is not answered yet.
    pub async fn until_heard(&self, operation: Operation) {
        let heard = self.service.until(None, |state, _| {
            state.under_way.contains(&operation).then_some(())
        });
        assert!(heard.await.is_some(), "the service started again meanwhile");
    }

    /// All that was handed to the process `session`: each line, or each
    /// input of its terminal's, in order.
    pub fn told(&self, session: &str) -> Vec<Vec<u8>> {
        self.service.state().told(session)
    }

    /// The process `session` does something nobody asked it for.
    pub fn has(&self, session: &str, does: Vec<Does>) {
        self.service.has(session, does);
    }

    /// The packs `digest` names, if they were handed over whole for
    /// `athanor`.
    pub fn packs(&self, athanor: &str, digest: Digest) -> Option<Vec<u8>> {
        self.service.state().packs_of(athanor, digest)
    }

    /// The kept home `home_id` holds so many bytes, as it is measured.
    pub fn measures(&self, home_id: &str, bytes: u64) {
        self.service.state().measures(home_id, bytes);
    }

    /// How many identities it has for processes that keep no home.
    pub fn has_uids(&self, size: u64) {
        self.service.state().uids = Uids { size, free: size };
    }

    fn says(&self, operation: Operation, says: Says) {
        let mut state = self.service.state();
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
        self.service.lets_go(operation, Ok(()));
    }

    /// The next `operation` is done, and its answer never comes.
    pub fn loses(&self, operation: Operation) {
        self.service.state().loses.push(operation);
    }

    /// Whether whoever connects is hung up on, with nothing heard.
    pub fn is_down(&self, is_down: bool) {
        self.service.state().is_down = is_down;
    }

    /// The most bytes it keeps of what each process that starts from here on
    /// writes, for a test of what nobody was in time for.
    pub fn keeps(&self, bytes: usize) {
        self.service.state().keeps = bytes;
    }

    /// Starts again: another boot, which knows no owner and has no process.
    /// What was asked of it and not answered yet never is.
    pub fn starts_again(&self) {
        let boot = boot(1 + self.service.starts());
        self.service.restart(boot);
    }

    /// Its clock goes on by so much at once: what a lease, an idle process
    /// and a wait are measured by. A signature's time is not.
    pub fn advance(&self, by: Duration) {
        self.service.advance(by);
    }
}

/// What the service calls its start of this number.
fn boot(start: u64) -> String {
    format!("bb_{start:032x}")
}

/// Answers the one request of a connection, as the client makes them.
async fn serve(service: &Service, stream: TcpStream) {
    let mut stream = BufReader::new(stream);
    if service.state().is_down {
        return;
    }
    let Ok(Some(head)) = read_head(&mut stream).await else {
        return;
    };
    let auth: Vec<&str> = head.header(AUTH_HEADER).into_iter().collect();
    let answered = match service.admits(now_ms(), &head.method, &head.path, &auth) {
        Err(code) => Some(Answered::refused(&code.into(), true)),
        Ok(admitted) => match head.body_bytes() {
            None => {
                service.withdraw(&admitted);
                Some(Answered::refused(&Code::BadRequest.into(), true))
            }
            Some(bytes) if bytes > admitted.most() => {
                service.withdraw(&admitted);
                Some(Answered::refused(&Code::TooLarge.into(), true))
            }
            Some(bytes) => {
                let Ok(body) = read_exactly(&mut stream, bytes).await else {
                    service.withdraw(&admitted);
                    return;
                };
                service.answers(admitted, &body).await
            }
        },
    };
    // One that is lost ends the connection with nothing said.
    let Some(Answered { status, body, .. }) = answered else {
        return;
    };
    let boot = service.state().boot.clone();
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
