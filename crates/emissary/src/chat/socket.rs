// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! An open socket to a chat platform: over the teller's relay, where a token
//! goes into it, or over a connection of the home's own.

use std::future::poll_fn;
use std::time::Duration;

use hyper::client::conn::http1;
use hyper::header::{
    CONNECTION, HOST, HeaderName, HeaderValue, SEC_WEBSOCKET_ACCEPT, SEC_WEBSOCKET_EXTENSIONS,
    SEC_WEBSOCKET_KEY, SEC_WEBSOCKET_PROTOCOL, SEC_WEBSOCKET_VERSION, UPGRADE,
};
use hyper::{HeaderMap, Request, StatusCode, Uri};
use prima::b64;
use prima::chat::{Base, BridgeError, Came, Socket};
use prima::task::BoxFuture;
use prima::websocket::{Closed, Incoming, Kind, Reader, frame};
use sanctum::Relayed;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::time::{Instant, Interval, MissedTickBehavior, interval_at, sleep_until};

use crate::AsyncConn;
use crate::io::{Io, Whole};
use crate::site::only;
use crate::socket::accept_of;

/// How long a platform may say nothing before it is asked whether it is
/// there, and how long it then has to answer.
const QUIET: Duration = Duration::from_secs(30);

/// The most one message of a platform's spans.
const MAX_MESSAGE_BYTES: usize = 1024 * 1024;

/// The most the head of a platform's answer spans.
const MAX_HEAD_BYTES: usize = 64 * 1024;

/// The most one read takes.
const READ_BYTES: usize = 16 * 1024;

/// The code a home closes with. A platform that keeps a session for its bots
/// ends it with RFC 6455's own code for a socket that is done with, and lets
/// whoever closes with any other come back to it.
const COMES_BACK: u16 = 4000;

fn drawn<const N: usize>() -> Result<[u8; N], BridgeError> {
    let mut drawn = [0; N];
    getrandom::fill(&mut drawn).map_err(|_| BridgeError::Unavailable)?;
    Ok(drawn)
}

/// A new `Sec-WebSocket-Key`.
pub(super) fn key() -> Result<String, BridgeError> {
    drawn::<16>().map(|key| b64::encode(&key))
}

/// The headers of a WebSocket's own that ask for one with `key`.
pub(super) fn asks(key: &str) -> Vec<(String, String)> {
    let header = |name: HeaderName, value: &str| (name.as_str().to_owned(), value.to_owned());
    vec![
        header(SEC_WEBSOCKET_KEY, key),
        header(SEC_WEBSOCKET_VERSION, "13"),
    ]
}

/// The host, the port and the target of `url`, which a platform made for one
/// socket: over TLS, at the host of `near` or one below it, at the same
/// port, and with nobody's name in it. None for any other: it is not dialed.
pub(super) fn address(url: &str, near: &Base) -> Option<(String, u16, Uri)> {
    let rest = url.strip_prefix("wss://")?;
    let own = near.as_str().strip_prefix("https://")?.strip_suffix('/')?;
    let split = |authority: &str| match authority.rsplit_once(':') {
        Some((host, port)) => Some((host.to_ascii_lowercase(), port.parse::<u16>().ok()?)),
        None => Some((authority.to_ascii_lowercase(), 443)),
    };
    let at = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let (authority, target) = rest.split_at(at);
    let ((host, port), (own_host, own_port)) = (split(authority)?, split(own)?);
    let named = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-');
    let below = host.strip_suffix(&own_host).is_some_and(|sub| {
        // A label of its own, and nothing that only ends alike.
        sub.is_empty() || sub.len() > 1 && sub.ends_with('.') && !sub.starts_with('.')
    });
    if !below || !host.bytes().all(named) || port != own_port || target.contains('#') {
        return None;
    }
    let target = if target.starts_with('/') {
        target.to_owned()
    } else {
        format!("/{target}")
    };
    Some((host, port, target.parse().ok()?))
}

/// Whether a platform's answer opens the socket that was asked for with
/// `key`, and agrees to nothing beside. That it is a socket at all is held by
/// whoever asked the platform: the teller does not hand on what says so.
fn opens(status: u16, headers: &HeaderMap, key: &str) -> bool {
    status == StatusCode::SWITCHING_PROTOCOLS.as_u16()
        && only(headers, &SEC_WEBSOCKET_ACCEPT) == Ok(Some(&accept_of(key)))
        && !headers.contains_key(SEC_WEBSOCKET_EXTENSIONS)
        && !headers.contains_key(SEC_WEBSOCKET_PROTOCOL)
}

/// What carries a socket's bytes.
enum Wire {
    Relayed(Relayed),
    Own(Box<dyn AsyncConn>),
}

impl Wire {
    /// The next bytes, or none once there are no more. One that is given up
    /// on loses nothing.
    async fn next(&mut self) -> Option<Vec<u8>> {
        match self {
            Self::Relayed(relayed) => relayed.next().await?.ok(),
            Self::Own(stream) => {
                let mut bytes = vec![0; READ_BYTES];
                let read = stream
                    .read(&mut bytes)
                    .await
                    .ok()
                    .filter(|read| *read > 0)?;
                bytes.truncate(read);
                Some(bytes)
            }
        }
    }

    async fn send(&mut self, bytes: Vec<u8>) -> Result<(), BridgeError> {
        let sent = match self {
            Self::Relayed(relayed) => relayed.send(bytes).await.is_ok(),
            Self::Own(stream) => {
                stream.write_all(&bytes).await.is_ok() && stream.flush().await.is_ok()
            }
        };
        sent.then_some(()).ok_or(BridgeError::Unavailable)
    }
}

/// The most that waits for the message with the token to go first: some
/// answers to a platform that asks early whether anybody is there.
const MAX_HELD_BYTES: usize = 4 * 1024;

/// An open socket.
pub(super) struct Open {
    wire: Wire,
    /// What was written before the message with the token went, which nothing
    /// goes before. None once it went, and where there is none.
    held: Option<Vec<u8>>,
    reader: Reader,
    beat: Option<Interval>,
    /// When something came last, and whether the platform was asked since
    /// whether it is there.
    heard: Instant,
    is_asked: bool,
}

impl Open {
    fn new(wire: Wire) -> Self {
        Self {
            held: matches!(wire, Wire::Relayed(_)).then(Vec::new),
            wire,
            reader: Reader::new(MAX_MESSAGE_BYTES),
            beat: None,
            heard: Instant::now(),
            is_asked: false,
        }
    }

    /// The socket that was asked for with `key`, over the teller's relay.
    pub(super) fn relayed(relayed: Relayed, key: &str) -> Result<Self, BridgeError> {
        let headers = relayed.headers.iter().map(|(name, value)| {
            let name = HeaderName::from_bytes(name.as_bytes()).ok()?;
            Some((name, HeaderValue::from_str(value).ok()?))
        });
        let headers: Option<Vec<_>> = headers.collect();
        let mut map = HeaderMap::new();
        for (name, value) in headers.ok_or(BridgeError::Unavailable)? {
            map.append(name, value);
        }
        match relayed.status {
            status if opens(status, &map, key) => Ok(Self::new(Wire::Relayed(relayed))),
            _ => Err(BridgeError::Unavailable),
        }
    }

    /// Asks `host` for a socket at `target` over `stream`. It goes nowhere
    /// else, whatever is answered.
    pub(super) async fn over(
        stream: Box<dyn AsyncConn>,
        (host, port): (&str, u16),
        target: Uri,
    ) -> Result<Self, BridgeError> {
        let key = key()?;
        let host = match port {
            443 => host.to_owned(),
            port => format!("{host}:{port}"),
        };
        let mut request = Request::get(target).header(HOST, host);
        request = request.header(CONNECTION, "Upgrade");
        request = request.header(UPGRADE, "websocket");
        for (name, value) in asks(&key) {
            request = request.header(name, value);
        }
        let request = request.body(Whole::default());
        let request = request.map_err(|_| BridgeError::Malformed)?;
        let gone = |_| BridgeError::Unavailable;
        let mut speaks = http1::Builder::new();
        let speaks = speaks.max_buf_size(MAX_HEAD_BYTES).handshake(Io(stream));
        let (mut sender, mut connection) = speaks.await.map_err(gone)?;
        let mut asked = std::pin::pin!(sender.send_request(request));
        // The connection is driven here and not by a task: once it is a
        // socket, its stream is taken back out of it.
        let mut is_driven = true;
        let response = loop {
            tokio::select! {
                response = &mut asked => break response.map_err(gone)?,
                _ = poll_fn(|cx| connection.poll_without_shutdown(cx)), if is_driven => {
                    is_driven = false;
                }
            }
        };
        let headers = response.headers();
        let is_socket = only(headers, &UPGRADE)
            .is_ok_and(|it| it.is_some_and(|it| it.eq_ignore_ascii_case("websocket")));
        if !is_socket || !opens(response.status().as_u16(), headers, &key) {
            return Err(BridgeError::Unavailable);
        }
        if is_driven {
            let ends = poll_fn(|cx| connection.poll_without_shutdown(cx));
            ends.await.map_err(gone)?;
        }
        let parts = connection.into_parts();
        let mut open = Self::new(Wire::Own(parts.io.0));
        open.reader.push(&parts.read_buf);
        Ok(open)
    }

    async fn writes(&mut self, kind: Kind, payload: &[u8]) -> Result<(), BridgeError> {
        let frame = frame(kind, payload, drawn()?);
        let Some(held) = &mut self.held else {
            return self.wire.send(frame).await;
        };
        if held.len() + frame.len() > MAX_HELD_BYTES {
            return Err(BridgeError::Unavailable);
        }
        held.extend(frame);
        Ok(())
    }

    /// Closes it, with leave to come back to where it was.
    pub(super) async fn leaves(&mut self) {
        let _ = self.writes(Kind::Close, &COMES_BACK.to_be_bytes()).await;
    }

    async fn came(&mut self) -> Result<Came, BridgeError> {
        loop {
            match self.reader.read() {
                Ok(Some(Incoming::Text(text))) => return Ok(Came::Text(text)),
                Ok(Some(Incoming::Ping(ping))) => {
                    self.writes(Kind::Pong, &ping).await?;
                    continue;
                }
                Ok(Some(Incoming::Pong)) => continue,
                Ok(Some(Incoming::Close(why))) => {
                    self.leaves().await;
                    return Ok(Came::Closed(why.map(|Closed { code, .. }| code)));
                }
                Ok(None) => {}
                // What it speaks is no WebSocket: it is left as it is.
                Err(_) => {
                    self.leaves().await;
                    return Ok(Came::Closed(None));
                }
            }
            let beat = async {
                match &mut self.beat {
                    Some(beat) => drop(beat.tick().await),
                    None => std::future::pending().await,
                }
            };
            tokio::select! {
                () = beat => return Ok(Came::Beat),
                bytes = self.wire.next() => {
                    let Some(bytes) = bytes else {
                        return Ok(Came::Closed(None));
                    };
                    self.reader.push(&bytes);
                    (self.heard, self.is_asked) = (Instant::now(), false);
                }
                () = sleep_until(self.heard + QUIET) => {
                    if self.is_asked {
                        return Ok(Came::Closed(None));
                    }
                    self.writes(Kind::Ping, &[]).await?;
                    (self.heard, self.is_asked) = (Instant::now(), true);
                }
            }
        }
    }
}

impl Socket for Open {
    fn next(&mut self) -> BoxFuture<'_, Result<Came, BridgeError>> {
        Box::pin(self.came())
    }

    fn say(&mut self, text: String) -> BoxFuture<'_, Result<(), BridgeError>> {
        Box::pin(async move { self.writes(Kind::Text, text.as_bytes()).await })
    }

    fn identifies(&mut self) -> BoxFuture<'_, Result<(), BridgeError>> {
        Box::pin(async move {
            match &mut self.wire {
                Wire::Relayed(relayed) => {
                    let injected = relayed.inject().await;
                    injected.map_err(|_| BridgeError::Unavailable)?;
                    match self.held.take().filter(|held| !held.is_empty()) {
                        Some(held) => self.wire.send(held).await,
                        None => Ok(()),
                    }
                }
                // Nothing of a token's is anywhere near it.
                Wire::Own(_) => Err(BridgeError::Malformed),
            }
        })
    }

    fn beats(&mut self, every: Duration) {
        // One of no length at all is none a clock can keep.
        let every = every.max(Duration::from_millis(1));
        // Without a number drawn, the first is simply halfway.
        let part = drawn::<1>().map_or(128, |[part]| part);
        let first = every * u32::from(part) / 256;
        let mut beat = interval_at(Instant::now() + first, every);
        beat.set_missed_tick_behavior(MissedTickBehavior::Delay);
        self.beat = Some(beat);
    }
}

#[cfg(test)]
mod tests {
    use tokio::io::{DuplexStream, duplex};
    use tokio::time::advance;

    use super::*;

    fn near(base: &str) -> Base {
        Base::parse(base.to_owned()).unwrap()
    }

    #[test]
    fn an_address_is_at_the_platforms_host_or_below_it() {
        let slack = near("https://slack.com/");
        for (url, host, target) in [
            (
                "wss://wss.slack.com/link/?ticket=1-2&app_id=5",
                "wss.slack.com",
                "/link/?ticket=1-2&app_id=5",
            ),
            ("wss://a.b.slack.com:443/x", "a.b.slack.com", "/x"),
            ("wss://WSS.Slack.com", "wss.slack.com", "/"),
            ("wss://slack.com?ticket=1", "slack.com", "/?ticket=1"),
        ] {
            let (at, port, asked) = address(url, &slack).unwrap();
            assert_eq!(
                (&*at, port, asked.to_string().as_str()),
                (host, 443, target)
            );
        }
        for url in [
            "wss://slack.com.evil.example/",
            "wss://evilslack.com/",
            "wss://.slack.com/",
            "wss://wss.slack.com:8443/",
            "wss://wss.slack.com:/",
            "wss://wss.slack.com:443:443/",
            "wss://a@wss.slack.com/",
            "wss://evil.example/@wss.slack.com/",
            "wss://evil.example\\@wss.slack.com/",
            "wss://wss.slack.com/#x",
            "wss://wss.slack.com/a b",
            "wss://[::1]/",
            "https://wss.slack.com/",
            "ws://wss.slack.com/",
            "WSS://wss.slack.com/",
            "",
        ] {
            assert_eq!(address(url, &slack), None, "{url}");
        }
        // A server of one's own, at the port it is known at.
        let own = near("https://127.0.0.1:8443/");
        let (host, port, _) = address("wss://127.0.0.1:8443/link/", &own).unwrap();
        assert_eq!((&*host, port), ("127.0.0.1", 8443));
        assert_eq!(address("wss://127.0.0.1/link/", &own), None);
    }

    /// An open socket, and the platform's end of it.
    fn open() -> (Open, DuplexStream) {
        let (ours, theirs) = duplex(4_096);
        (Open::new(Wire::Own(Box::new(ours))), theirs)
    }

    /// Whoever answers anything but that it is a socket, asked for with this
    /// very key, is none, and nor is one that agrees to what nobody asked.
    #[tokio::test]
    async fn what_opens_no_socket_is_none() {
        let switches = "HTTP/1.1 101 Switching Protocols\r\nconnection: Upgrade\r\n";
        for (answer, opens) in [
            ("upgrade: websocket\r\nsec-websocket-accept: {}\r\n", true),
            ("Upgrade: WebSocket\r\nSec-WebSocket-Accept: {}\r\n", true),
            ("upgrade: websocket\r\n", false),
            ("sec-websocket-accept: {}\r\n", false),
            ("upgrade: h2c\r\nsec-websocket-accept: {}\r\n", false),
            (
                "upgrade: websocket\r\nsec-websocket-accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n",
                false,
            ),
            (
                "upgrade: websocket\r\nsec-websocket-accept: {}\r\n\
                 sec-websocket-extensions: permessage-deflate\r\n",
                false,
            ),
            (
                "upgrade: websocket\r\nsec-websocket-accept: {}\r\n\
                 sec-websocket-protocol: chat\r\n",
                false,
            ),
        ] {
            let (ours, mut theirs) = duplex(4_096);
            let asks = Open::over(Box::new(ours), ("a.example", 443), "/x".parse().unwrap());
            let answers = async {
                let mut head = Vec::new();
                while !head.ends_with(b"\r\n\r\n") {
                    head.push(theirs.read_u8().await.unwrap());
                }
                let head = String::from_utf8(head).unwrap();
                let mut lines = head.lines();
                let key = lines.find_map(|line| line.strip_prefix("sec-websocket-key: "));
                let answer = answer.replace("{}", &accept_of(key.unwrap()));
                let whole = format!("{switches}{answer}\r\n");
                theirs.write_all(whole.as_bytes()).await.unwrap();
                theirs
            };
            let (opened, _theirs) = tokio::join!(asks, answers);
            let opened = opened.map(drop);
            let wanted = opens.then_some(()).ok_or(BridgeError::Unavailable);
            assert_eq!(opened, wanted, "{answer}");
        }
        // What speaks no HTTP at all.
        let (ours, mut theirs) = duplex(4_096);
        theirs
            .write_all(b"nothing of the kind\r\n\r\n")
            .await
            .unwrap();
        let asks = Open::over(Box::new(ours), ("a.example", 443), "/x".parse().unwrap());
        assert_eq!(asks.await.map(drop), Err(BridgeError::Unavailable));
    }

    /// The first byte of the next frame of the home's, if one came.
    async fn first(theirs: &mut DuplexStream) -> u8 {
        let first = theirs.read_u8().await.unwrap();
        let length = theirs.read_u8().await.unwrap() & 0x7f;
        let mut rest = vec![0; usize::from(length) + 4];
        theirs.read_exact(&mut rest).await.unwrap();
        first
    }

    /// A platform that says nothing is asked whether it is there, and is
    /// taken for gone when it does not say so.
    #[tokio::test(start_paused = true)]
    async fn a_socket_that_leads_nowhere_is_found_out() {
        let (mut open, mut theirs) = open();
        let began = Instant::now();
        let answers = async {
            assert_eq!(first(&mut theirs).await, 0x89);
            assert_eq!(began.elapsed(), QUIET);
            // It is there.
            theirs.write_all(&[0x8a, 0]).await.unwrap();
            assert_eq!(first(&mut theirs).await, 0x89);
            theirs
        };
        let (came, _theirs) = tokio::join!(open.next(), answers);
        assert_eq!(came, Ok(Came::Closed(None)));
        assert_eq!(began.elapsed(), QUIET * 3);
    }

    #[tokio::test(start_paused = true)]
    async fn a_beat_comes_as_often_as_was_asked_and_loses_nothing() {
        let (mut open, mut theirs) = open();
        let every = Duration::from_secs(10);
        open.beats(every);
        let began = Instant::now();
        assert_eq!(open.next().await, Ok(Came::Beat));
        assert!(began.elapsed() < every, "the first is not a whole one away");
        for _ in 0..2 {
            let last = Instant::now();
            theirs.write_all(b"\x81\x05Hello").await.unwrap();
            assert_eq!(open.next().await, Ok(Came::Text("Hello".to_owned())));
            assert_eq!(open.next().await, Ok(Came::Beat));
            assert_eq!(last.elapsed(), every);
        }
        // Whoever gives up waiting has lost nothing of what comes.
        theirs.write_all(b"\x81").await.unwrap();
        let gives_up = tokio::time::timeout(Duration::from_millis(1), open.next()).await;
        assert!(gives_up.is_err());
        theirs.write_all(b"\x02Hi").await.unwrap();
        assert_eq!(open.next().await, Ok(Came::Text("Hi".to_owned())));
        advance(Duration::ZERO).await;
    }

    /// A platform's close is told with its code, and answered with one that
    /// ends no session it keeps.
    #[tokio::test]
    async fn a_close_is_told_with_its_code() {
        for (sent, code) in [
            (&b"\x88\x02\x0f\xa4"[..], Some(4004)),
            (b"\x88\x00", None),
            // What is no WebSocket is no more use than one that closed.
            (b"\x81\x85abcdhello", None),
        ] {
            let (mut open, mut theirs) = open();
            theirs.write_all(sent).await.unwrap();
            assert_eq!(open.next().await, Ok(Came::Closed(code)));
            assert_eq!(first(&mut theirs).await, 0x88);
        }
        let (mut open, theirs) = open();
        drop(theirs);
        assert_eq!(open.next().await, Ok(Came::Closed(None)));
    }

    #[tokio::test]
    async fn no_token_goes_over_a_connection_of_the_homes_own() {
        let (mut open, _theirs) = open();
        assert_eq!(open.identifies().await, Err(BridgeError::Malformed));
    }
}
