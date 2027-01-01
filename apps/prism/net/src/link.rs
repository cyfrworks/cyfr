// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The way to a home by its private link: `cyfr-dial`, which lies beside this
//! program and runs once for each such home.
//!
//! It is spoken with over its standard input and output and by nothing else
//! (`apps/codex/internal/dial/carry.go`): one line with the link and this
//! installation's key, one line back, and then HTTP/2, in which each `CONNECT`
//! is one connection to the home. It runs from the first connection that is
//! asked for until the way is let go of, and ends with its input: so it does
//! too where this program ends, however it does. Where one ends by itself, the
//! next connection starts another. One that hangs answers no ping of HTTP/2's,
//! and is ended for that.
//!
//! For one home no second runs before the first has ended. A relay knows who is
//! there by the key alone: two that have the same take the place from each other,
//! and the one that is left finds out only by waiting in vain.

use std::io;
use std::path::PathBuf;
use std::pin::Pin;
use std::process::Stdio;
use std::sync::Arc;
use std::task::{Context, Poll, ready};
use std::time::{Duration, Instant};

use hyper::client::conn::http2;
use hyper::rt::{Executor, Read as _, Write as _};
use hyper::upgrade::Upgraded;
use hyper::{Method, Request, StatusCode, Uri};
use prism_host::by_link::{ByLink, TunnelKey, Unled};
use prism_host::prima::identity::grammar::Home;
use prism_host::prima::json::{self, object};
use prism_host::prima::link::{PeerKey, PlainLink};
use prism_host::prima::task::BoxFuture;
use tokio::io::{AsyncRead, AsyncReadExt as _, AsyncWrite, AsyncWriteExt as _, ReadBuf, join};
use tokio::process::{Child, Command};
use tokio::runtime::Handle;
use tokio::sync::{Mutex, oneshot};
use tokio::time::{sleep, sleep_until, timeout};
use zeroize::Zeroizing;

use crate::dial::{Stream, Unmet};
use crate::http::{Io, Whole};

/// How long the program may take to start and to say where a link leads, for
/// which it goes nowhere.
const SAID_WITHIN: Duration = Duration::from_secs(8);

/// How long a connection may take to be made, or not to be: the program gives
/// up sooner by itself, and says why.
const CONNECTED_WITHIN: Duration = Duration::from_secs(18);

/// How often the program is asked whether it is there, and how long it may take
/// to answer. One that runs answers that at once, whatever else it waits for.
const ASKED_EVERY: Duration = Duration::from_secs(15);
const THERE_WITHIN: Duration = Duration::from_secs(15);

/// How long the program may take to end by itself.
const LEFT_WITHIN: Duration = Duration::from_secs(2);

/// The most bytes of the line it says.
const MAX_LINE_BYTES: usize = 1_024;

/// What it is given of this program's environment: the way out that its person
/// has set, and what Windows needs to start anything.
const GIVEN: [&str; 9] = [
    "ALL_PROXY",
    "HTTPS_PROXY",
    "HTTP_PROXY",
    "NO_PROXY",
    "all_proxy",
    "https_proxy",
    "http_proxy",
    "no_proxy",
    "SystemRoot",
];

/// The program that opens private links.
pub struct Dial {
    /// Where it is, from the root on. What is a name alone is not started: the
    /// system would look for it on its path, and whatever has that name there
    /// would be handed the link and the key.
    pub program: PathBuf,
    /// Has the system end the process of this number once this one is gone,
    /// where the end of its input is not enough to go by.
    pub ties: fn(u32) -> io::Result<()>,
}

/// One that runs: its two ends as one stream, and what has it end once that is
/// let go of, and comes to its end.
pub(crate) struct Running {
    pub(crate) pipe: Stream,
    pub(crate) ends: BoxFuture<'static, ()>,
}

pub(crate) trait Starts: Send + Sync {
    /// Starts one, on a thread of the runtime's.
    fn starts(&self) -> io::Result<Running>;
}

impl Starts for Dial {
    fn starts(&self) -> io::Result<Running> {
        if !self.program.is_absolute() {
            return Err(io::ErrorKind::NotFound.into());
        }
        let mut command = Command::new(&self.program);
        command
            .env_clear()
            .envs(
                GIVEN
                    .iter()
                    .filter_map(|it| Some((it, std::env::var_os(it)?))),
            )
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .kill_on_drop(true);
        // It is a program of the console, and would bring a window of that.
        #[cfg(windows)]
        command.creation_flags(0x0800_0000);
        let mut process = command.spawn()?;
        if let Some(number) = process.id() {
            (self.ties)(number)?;
        }
        let both = process.stdout.take().zip(process.stdin.take());
        let (says, hears) = both.ok_or(io::ErrorKind::BrokenPipe)?;
        Ok(Running {
            pipe: Box::new(join(says, hears)),
            ends: Box::pin(ends(process)),
        })
    }
}

/// Has the program end, whose input ended with its pipe.
async fn ends(mut process: Child) {
    if timeout(LEFT_WITHIN, process.wait()).await.is_err() {
        let _ = process.kill().await;
    }
}

/// The one line that the program says first.
async fn line(pipe: &mut Stream) -> io::Result<Vec<u8>> {
    // By the byte: what comes after it is of another protocol.
    let mut line = Vec::new();
    while line.len() < MAX_LINE_BYTES {
        match pipe.read_u8().await? {
            b'\n' => return Ok(line),
            byte => line.push(byte),
        }
    }
    Err(io::ErrorKind::InvalidData.into())
}

/// By which key the program says that `link` is gone by, or why it is by none.
fn read(line: &[u8], link: &PlainLink) -> Result<PeerKey, Unled> {
    let said = json::read(line).map_err(|_| Unled::NotStarted)?;
    let text = |name: &str| said.get(name).and_then(json::Value::as_text);
    match (text("home"), text("own"), text("refused")) {
        // It goes where the link leads, and nowhere else.
        (Some(home), Some(own), None) if home == link.home() => {
            PeerKey::parse(own).ok_or(Unled::NotStarted)
        }
        (None, None, Some("newer")) => Err(Unled::Newer),
        (None, None, Some("link")) => Err(Unled::Broken),
        (None, None, Some("relay")) => Err(Unled::Relay),
        _ => Err(Unled::NotStarted),
    }
}

/// Tells the program the link and the key, and hears the public half of that.
async fn told(pipe: &mut Stream, link: &PlainLink, key: &TunnelKey) -> Result<PeerKey, Unled> {
    let says = object([("key", key.hex().into()), ("link", link.as_str().into())]);
    let says = Zeroizing::new(json::write(&says) + "\n");
    let asks = async {
        pipe.write_all(says.as_bytes()).await?;
        pipe.flush().await?;
        line(pipe).await
    };
    match timeout(SAID_WITHIN, asks).await {
        Ok(Ok(line)) => read(&line, link),
        Ok(Err(_)) | Err(_) => Err(Unled::NotStarted),
    }
}

/// Starts one for `link` by `key`, and hears the public half of that. Where it
/// goes nowhere by them, it has ended.
async fn begins(
    starts: &dyn Starts,
    link: &PlainLink,
    key: &TunnelKey,
) -> Result<(Running, PeerKey), Unled> {
    let mut running = starts.starts().map_err(|why| {
        eprintln!("cyfr-dial could not be started: {why}");
        Unled::NotStarted
    })?;
    match told(&mut running.pipe, link, key).await {
        Ok(own) => Ok((running, own)),
        Err(why) => {
            drop(running.pipe);
            running.ends.await;
            Err(why)
        }
    }
}

/// By which key the link is gone by, by a program that goes nowhere and ends.
pub(crate) async fn leads(
    starts: &dyn Starts,
    link: &PlainLink,
    key: &TunnelKey,
) -> Result<PeerKey, Unled> {
    let (running, own) = begins(starts, link, key).await?;
    drop(running.pipe);
    running.ends.await;
    Ok(own)
}

/// Runs what a connection of HTTP/2 has to have run beside it.
#[derive(Clone)]
struct Runs(Handle);

impl<F: Future<Output: Send> + Send + 'static> Executor<F> for Runs {
    fn execute(&self, runs: F) {
        self.0.spawn(runs);
    }
}

/// The clock of this runtime, as hyper goes by one.
struct Clock;

struct Sleeps(Pin<Box<tokio::time::Sleep>>);

impl Future for Sleeps {
    type Output = ();

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<()> {
        self.0.as_mut().poll(cx)
    }
}

impl hyper::rt::Sleep for Sleeps {}

impl hyper::rt::Timer for Clock {
    fn now(&self) -> Instant {
        tokio::time::Instant::now().into_std()
    }

    fn sleep(&self, duration: Duration) -> Pin<Box<dyn hyper::rt::Sleep>> {
        Box::pin(Sleeps(Box::pin(sleep(duration))))
    }

    fn sleep_until(&self, deadline: Instant) -> Pin<Box<dyn hyper::rt::Sleep>> {
        Box::pin(Sleeps(Box::pin(sleep_until(deadline.into()))))
    }
}

/// Whose turn it is to run for one home. Whoever runs has it until it has ended.
pub(crate) type Turn = Arc<Mutex<()>>;

/// A program that is spoken with. It ends once this is let go of.
struct Standing {
    sender: http2::SendRequest<Whole>,
    _ends: oneshot::Sender<()>,
}

/// The way to one home by its link.
pub(crate) struct Dialer {
    starts: Arc<dyn Starts>,
    /// The host and the port that a connection is asked for to.
    at: Uri,
    pub(crate) by: ByLink,
    turn: Turn,
    runtime: Handle,
    standing: Mutex<Option<Standing>>,
}

impl Dialer {
    pub(crate) fn to(
        home: &Home,
        by: ByLink,
        starts: Arc<dyn Starts>,
        turn: Turn,
        runtime: Handle,
    ) -> Option<Self> {
        let address: Uri = home.as_str().parse().ok()?;
        let port = address.port_u16().unwrap_or(80);
        Some(Self {
            starts,
            at: format!("{}:{port}", home.host()).parse().ok()?,
            by,
            turn,
            runtime,
            standing: Mutex::default(),
        })
    }

    /// What asks the program for connections. It is started where none runs.
    async fn sender(&self) -> Result<http2::SendRequest<Whole>, Unmet> {
        let mut standing = self.standing.lock().await;
        if let Some(there) = standing.as_ref().filter(|it| !it.sender.is_closed()) {
            return Ok(there.sender.clone());
        }
        *standing = None;
        let turn = self.turn.clone().lock_owned().await;
        let begun = begins(&*self.starts, &self.by.link, &self.by.key).await;
        let (running, own) = begun.map_err(|_| Unmet::Silent)?;
        let Running { pipe, ends } = running;
        // The key has another half than it had before: whatever this is, the
        // home would see somebody else come.
        let speaks = if own == self.by.own {
            // One that hangs is ended as one that is gone is missed.
            let speaks = http2::Builder::new(Runs(self.runtime.clone()))
                .timer(Clock)
                .keep_alive_interval(ASKED_EVERY)
                .keep_alive_timeout(THERE_WITHIN)
                .keep_alive_while_idle(true)
                .handshake(Io(pipe))
                .await;
            speaks.ok()
        } else {
            drop(pipe);
            None
        };
        let Some((sender, connection)) = speaks else {
            ends.await;
            return Err(Unmet::Silent);
        };
        let (_ends, is_ended) = oneshot::channel();
        self.runtime.spawn(async move {
            tokio::select! {
                _ = connection => {}
                _ = is_ended => {}
            }
            ends.await;
            drop(turn);
        });
        let begun = Standing { sender, _ends };
        Ok(standing.insert(begun).sender.clone())
    }

    async fn asks(&self) -> Result<Stream, Unmet> {
        let mut sender = self.sender().await?;
        let mut request = Request::new(Whole::default());
        *request.method_mut() = Method::CONNECT;
        *request.uri_mut() = self.at.clone();
        let asks = async {
            sender.ready().await.ok()?;
            sender.send_request(request).await.ok()
        };
        let answer = asks.await.ok_or(Unmet::Silent)?;
        match answer.status() {
            StatusCode::OK => {
                let opened = hyper::upgrade::on(answer).await;
                Ok(Box::new(Through(opened.map_err(|_| Unmet::Silent)?)))
            }
            StatusCode::SERVICE_UNAVAILABLE => Err(Unmet::Unrelayed),
            _ => Err(Unmet::Silent),
        }
    }

    /// A connection to the home.
    pub(crate) async fn dials(&self) -> Result<Stream, Unmet> {
        let asked = timeout(CONNECTED_WITHIN, self.asks()).await;
        asked.unwrap_or(Err(Unmet::Silent))
    }
}

/// A connection through the program, as the rest of this reads and writes one.
pub(crate) struct Through(pub(crate) Upgraded);

impl AsyncRead for Through {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        into: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let mut read = hyper::rt::ReadBuf::new(into.initialize_unfilled());
        ready!(Pin::new(&mut self.0).poll_read(cx, read.unfilled()))?;
        let came = read.filled().len();
        into.advance(came);
        Poll::Ready(Ok(()))
    }
}

impl AsyncWrite for Through {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bytes: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.0).poll_write(cx, bytes)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.0).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.0).poll_shutdown(cx)
    }
}
