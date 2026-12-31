// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One WebSocket with a home, from its opening to its end.

use std::time::Duration;

use hyper::client::conn::http1;
use hyper::header::{
    CONNECTION, HeaderMap, HeaderName, HeaderValue, SEC_WEBSOCKET_ACCEPT, SEC_WEBSOCKET_EXTENSIONS,
    SEC_WEBSOCKET_KEY, SEC_WEBSOCKET_PROTOCOL, SEC_WEBSOCKET_VERSION, UPGRADE,
};
use hyper::{Method, StatusCode};
use prism_host::channel::STEP_MS;
use prism_host::outside::{Draw, SystemDraw};
use prism_host::prima::b64;
use prism_host::prima::websocket::{Closed, Incoming, Kind, Reader, accept_of, frame};
use prism_host::sync::SILENCE_MS;
use prism_host::sync::frame::MAX_FRAME_BYTES;
use prism_host::transport::Line;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::time::{Instant, sleep_until, timeout};

use crate::dial::{Stream, Unmet};
use crate::http::{As, Io, MAX_HEAD_BYTES, Way};

/// How long a home may take to answer that it is a socket.
const OPENS_WITHIN: Duration = Duration::from_secs(10);

/// How long one frame may take to be taken.
const TAKEN_WITHIN: Duration = Duration::from_secs(20);

/// How long the other end may take over the last of what is said to it.
const LEFT_WITHIN: Duration = Duration::from_secs(2);

/// How long the device's channel may be quiet before the home is asked
/// whether it is there (`Transport`).
const QUIET: Duration = Duration::from_millis(SILENCE_MS);

/// How long the home then has to say so.
const ANSWERED_WITHIN: Duration = Duration::from_millis(STEP_MS);

/// The most one read takes.
const READ_BYTES: usize = 16 * 1024;

/// What a client that is done says so by.
const DONE: u16 = 1000;

fn drawn<const N: usize>() -> [u8; N] {
    (&SystemDraw as &dyn Draw).bytes()
}

/// The one value `headers` have of `name`.
fn only<'h>(headers: &'h HeaderMap, name: &HeaderName) -> Option<&'h str> {
    let mut all = headers.get_all(name).iter();
    let (value, None) = (all.next()?, all.next()) else {
        return None;
    };
    value.to_str().ok()
}

/// Whether an answer opens the socket that was asked for with `key`, and
/// agrees to nothing beside.
fn opens(status: StatusCode, headers: &HeaderMap, key: &str) -> bool {
    status == StatusCode::SWITCHING_PROTOCOLS
        && only(headers, &UPGRADE).is_some_and(|it| it.eq_ignore_ascii_case("websocket"))
        && only(headers, &SEC_WEBSOCKET_ACCEPT) == Some(&accept_of(key))
        && !headers.contains_key(SEC_WEBSOCKET_EXTENSIONS)
        && !headers.contains_key(SEC_WEBSOCKET_PROTOCOL)
}

/// What an open socket brought.
pub(crate) enum Came {
    Text(String),
    /// To be sent back as it is.
    Ping(Vec<u8>),
    /// Nothing, for so long that the home is to be asked whether it is there.
    Quiet,
    /// It is over, by what the home said of it where it said anything.
    Over(Option<Closed>),
}

pub(crate) struct Open {
    stream: Stream,
    reader: Reader,
    /// When something came last, or the home was asked since. None for a line
    /// whose home asks.
    heard: Option<Instant>,
    /// Whether the home was asked since whether it is there.
    is_asked: bool,
}

impl Open {
    /// Opens `line` at the home `way` leads to. Whatever else is answered is
    /// nobody's to follow.
    pub(crate) async fn over(way: &Way, line: Line) -> Result<Self, Unmet> {
        let stream = way.dials().await?;
        let opened = timeout(OPENS_WITHIN, Self::asks(way, line, stream)).await;
        opened.ok().flatten().ok_or(Unmet::Silent)
    }

    async fn asks(way: &Way, line: Line, stream: Stream) -> Option<Self> {
        // A device's channel knows it by its key alone, and reads no cookie.
        let by = match line {
            Line::Device => As::Nobody,
            Line::Sync => As::Session,
        };
        let mut request = way.request(Method::GET, line.path(), by)?;
        let key = b64::encode(&drawn::<16>());
        let headers = request.headers_mut();
        headers.insert(CONNECTION, HeaderValue::from_static("Upgrade"));
        headers.insert(UPGRADE, HeaderValue::from_static("websocket"));
        headers.insert(SEC_WEBSOCKET_VERSION, HeaderValue::from_static("13"));
        headers.insert(SEC_WEBSOCKET_KEY, HeaderValue::from_str(&key).ok()?);
        let mut speaks = http1::Builder::new();
        let speaks = speaks.max_buf_size(MAX_HEAD_BYTES).handshake(Io(stream));
        let (mut sender, connection) = speaks.await.ok()?;
        let mut connection = std::pin::pin!(connection.with_upgrades());
        let mut answers = std::pin::pin!(sender.send_request(request));
        // The connection is over once it became a socket, which may be before
        // the answer that says so is read here.
        let mut is_over = false;
        let mut response = loop {
            tokio::select! {
                biased;
                response = &mut answers => break response.ok()?,
                _ = &mut connection, if !is_over => is_over = true,
            }
        };
        if !opens(response.status(), response.headers(), &key) {
            return None;
        }
        let mut upgrades = std::pin::pin!(hyper::upgrade::on(&mut response));
        let upgraded = loop {
            tokio::select! {
                biased;
                upgraded = &mut upgrades => break upgraded.ok()?,
                _ = &mut connection, if !is_over => is_over = true,
            }
        };
        let parts = upgraded.downcast::<Io>().ok()?;
        let mut open = Self::of(parts.io.0, line);
        open.reader.push(&parts.read_buf);
        Some(open)
    }

    pub(crate) fn of(stream: Stream, line: Line) -> Self {
        Self {
            stream,
            reader: Reader::new(MAX_FRAME_BYTES),
            heard: (line == Line::Device).then(Instant::now),
            is_asked: false,
        }
    }

    async fn writes(&mut self, kind: Kind, payload: &[u8], within: Duration) -> Option<()> {
        let frame = frame(kind, payload, drawn());
        let writes = async {
            self.stream.write_all(&frame).await?;
            self.stream.flush().await
        };
        timeout(within, writes).await.ok()?.ok()
    }

    /// Sends `text` whole, or none where the home takes no more.
    pub(crate) async fn says(&mut self, text: &str) -> Option<()> {
        self.writes(Kind::Text, text.as_bytes(), TAKEN_WITHIN).await
    }

    /// Closes it, once what was said is on its way, and waits a moment for the
    /// home to close in turn, as RFC 6455 has it: a home that answers somebody
    /// who is gone finds the connection broken off, and not closed.
    pub(crate) async fn leaves(mut self) {
        let done = DONE.to_be_bytes();
        let closes = async {
            self.writes(Kind::Close, &done, LEFT_WITHIN).await?;
            self.stream.shutdown().await.ok()?;
            let mut bytes = [0; READ_BYTES];
            while self.stream.read(&mut bytes).await.ok()? > 0 {}
            Some(())
        };
        let _ = timeout(LEFT_WITHIN, closes).await;
    }

    /// Sends the home's ping back.
    pub(crate) async fn pongs(&mut self, ping: &[u8]) -> Option<()> {
        self.writes(Kind::Pong, ping, TAKEN_WITHIN).await
    }

    /// Asks the home whether it is there, or none where it was asked before
    /// and has not said so.
    pub(crate) async fn pings(&mut self) -> Option<()> {
        if self.is_asked {
            return None;
        }
        (self.heard, self.is_asked) = (Some(Instant::now()), true);
        self.writes(Kind::Ping, &[], TAKEN_WITHIN).await
    }

    /// The next that comes. It writes nothing, so whoever gives up waiting
    /// for it loses nothing and leaves nothing half said.
    pub(crate) async fn next(&mut self) -> Came {
        loop {
            match self.reader.read() {
                Ok(Some(Incoming::Text(text))) => return Came::Text(text),
                Ok(Some(Incoming::Ping(ping))) => return Came::Ping(ping),
                Ok(Some(Incoming::Pong)) => continue,
                Ok(Some(Incoming::Close(why))) => return Came::Over(why),
                Ok(None) => {}
                // What it speaks is no WebSocket, or past what one says.
                Err(_) => return Came::Over(None),
            }
            let mut bytes = [0; READ_BYTES];
            let quiet = async {
                let within = if self.is_asked {
                    ANSWERED_WITHIN
                } else {
                    QUIET
                };
                match self.heard {
                    Some(heard) => sleep_until(heard + within).await,
                    None => std::future::pending().await,
                }
            };
            tokio::select! {
                read = self.stream.read(&mut bytes) => match read {
                    Ok(read) if read > 0 => {
                        self.reader.push(&bytes[..read]);
                        self.heard = self.heard.map(|_| Instant::now());
                        self.is_asked = false;
                    }
                    _ => return Came::Over(None),
                },
                () = quiet => return Came::Quiet,
            }
        }
    }
}
