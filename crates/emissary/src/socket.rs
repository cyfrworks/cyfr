// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A WebSocket (RFC 6455) as a home speaks it: whole text messages either
//! way, each of the client's within one bound, and no extension.

use std::io;

use hyper::HeaderMap;
use hyper::header::{
    CONNECTION, HeaderName, HeaderValue, SEC_WEBSOCKET_KEY, SEC_WEBSOCKET_VERSION, UPGRADE,
};
use prima::b64;
use sha1::{Digest as _, Sha1};
use tokio::io::{AsyncRead, AsyncReadExt as _, AsyncWrite, AsyncWriteExt as _};

use crate::site::only;

/// The most one message of a kernel's spans (`emissary.md` §4.11), as the
/// kernel itself is held to it.
pub const MAX_SYNC_FRAME_BYTES: usize = 256 * 1024;

/// The most a control frame carries.
const MAX_CONTROL_BYTES: usize = 125;

/// Why a socket is closed, as its close frame says it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Closing {
    /// There is nothing more to say.
    Done,
    /// The home is closing.
    GoingAway,
    /// What came is no WebSocket, or no message of this protocol.
    Protocol,
    TooLarge,
    /// It holds more than one socket may, or takes too little of it.
    Overrun,
}

impl Closing {
    pub(crate) const fn code(self) -> u16 {
        match self {
            Self::Done => 1000,
            Self::GoingAway => 1001,
            Self::Protocol => 1002,
            Self::TooLarge => 1009,
            Self::Overrun => 1013,
        }
    }
}

/// What a client sent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Incoming {
    Text(String),
    /// To be sent back as it is.
    Ping(Vec<u8>),
    Pong,
    /// It closes, and says nothing more.
    Close,
}

/// Why nothing more is read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Broken {
    /// The connection ended.
    Cut,
    /// The client is to be told why.
    Refused(Closing),
}

impl From<io::Error> for Broken {
    fn from(_: io::Error) -> Self {
        Self::Cut
    }
}

const PROTOCOL: Broken = Broken::Refused(Closing::Protocol);

/// The `Sec-WebSocket-Accept` of whoever read `key`.
pub(crate) fn accept_of(key: &str) -> String {
    const GUID: &[u8] = b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
    let digest = Sha1::new().chain_update(key).chain_update(GUID).finalize();
    b64::encode(&digest)
}

/// The `Sec-WebSocket-Accept` of a request that asks for a WebSocket, or
/// none for one that does not.
pub(crate) fn accepts(headers: &HeaderMap) -> Option<HeaderValue> {
    let names = |name: &HeaderName, wanted: &str| {
        let values = headers
            .get_all(name)
            .iter()
            .filter_map(|it| it.to_str().ok());
        let mut tokens = values.flat_map(|value| value.split(','));
        tokens.any(|token| token.trim().eq_ignore_ascii_case(wanted))
    };
    let asked = names(&UPGRADE, "websocket")
        && names(&CONNECTION, "upgrade")
        && only(headers, &SEC_WEBSOCKET_VERSION) == Ok(Some("13"));
    let key = only(headers, &SEC_WEBSOCKET_KEY).ok()??;
    let is_key = b64::decode(key).is_some_and(|key| key.len() == 16);
    if !asked || !is_key {
        return None;
    }
    HeaderValue::from_str(&accept_of(key)).ok()
}

/// The client's half.
pub(crate) struct Reader<R> {
    from: R,
    /// The text of a message whose end has not come.
    text: Option<Vec<u8>>,
}

const FIN: u8 = 0x80;
const MASKED: u8 = 0x80;

impl<R: AsyncRead + Unpin> Reader<R> {
    pub(crate) fn new(from: R) -> Self {
        Self { from, text: None }
    }

    /// The next message, or control frame between two pieces of one. Whoever
    /// gives up waiting for it has lost its place, and reads no more.
    pub(crate) async fn next(&mut self) -> Result<Incoming, Broken> {
        loop {
            let mut head = [0; 2];
            self.from.read_exact(&mut head).await?;
            let [first, second] = head;
            let (last, opcode) = (first & FIN != 0, first & 0x0f);
            // No extension was agreed, and a client masks all it sends.
            if first & 0x70 != 0 || second & MASKED == 0 {
                return Err(PROTOCOL);
            }
            let control = opcode & 0x08 != 0;
            let length = match second & !MASKED {
                126 => u64::from(self.from.read_u16().await?),
                127 => self.from.read_u64().await?,
                length => u64::from(length),
            };
            let held = self.text.as_ref().map_or(0, Vec::len);
            let length = usize::try_from(length).unwrap_or(usize::MAX);
            if control && (!last || length > MAX_CONTROL_BYTES) {
                return Err(PROTOCOL);
            }
            // Before any room is made for it. A control frame between two
            // pieces of a message is no part of it.
            if !control && length > MAX_SYNC_FRAME_BYTES - held {
                return Err(Broken::Refused(Closing::TooLarge));
            }
            let mut mask = [0; 4];
            self.from.read_exact(&mut mask).await?;
            let mut payload = vec![0; length];
            self.from.read_exact(&mut payload).await?;
            for (byte, mask) in payload.iter_mut().zip(mask.iter().cycle()) {
                *byte ^= mask;
            }
            match (opcode, &mut self.text) {
                (0x1, held @ None) => *held = Some(payload),
                (0x0, Some(text)) => text.extend(payload),
                (0x8, _) => return Ok(Incoming::Close),
                (0x9, _) => return Ok(Incoming::Ping(payload)),
                (0xa, _) => return Ok(Incoming::Pong),
                // Bytes that are no text, a piece of nothing, and a message
                // in the middle of another.
                _ => return Err(PROTOCOL),
            }
            if last && let Some(text) = self.text.take() {
                let text = String::from_utf8(text).map_err(|_| PROTOCOL)?;
                return Ok(Incoming::Text(text));
            }
        }
    }
}

/// `payload` as one frame of a server's.
fn frame(opcode: u8, payload: &[u8]) -> Vec<u8> {
    let mut frame = Vec::with_capacity(payload.len() + 10);
    frame.push(FIN | opcode);
    match payload.len() {
        length @ 0..126 => frame.push(length as u8),
        length @ 126..=0xffff => {
            frame.push(126);
            frame.extend((length as u16).to_be_bytes());
        }
        length => {
            frame.push(127);
            frame.extend((length as u64).to_be_bytes());
        }
    }
    frame.extend(payload);
    frame
}

async fn write<W: AsyncWrite + Unpin>(to: &mut W, frame: Vec<u8>) -> io::Result<()> {
    to.write_all(&frame).await?;
    to.flush().await
}

pub(crate) async fn say<W: AsyncWrite + Unpin>(to: &mut W, text: &str) -> io::Result<()> {
    write(to, frame(0x1, text.as_bytes())).await
}

/// Sends a client's ping back.
pub(crate) async fn pong<W: AsyncWrite + Unpin>(to: &mut W, ping: &[u8]) -> io::Result<()> {
    write(to, frame(0xa, ping)).await
}

/// Asks whoever is at the other end whether they are there.
pub(crate) async fn ping<W: AsyncWrite + Unpin>(to: &mut W) -> io::Result<()> {
    write(to, frame(0x9, &[])).await
}

pub(crate) async fn close<W: AsyncWrite + Unpin>(to: &mut W, why: Closing) -> io::Result<()> {
    close_with(to, why.code(), "").await
}

/// Closes with a code of the protocol the socket carries, and `reason`
/// for whoever reads one: a few words, or none.
pub(crate) async fn close_with<W: AsyncWrite + Unpin>(
    to: &mut W,
    code: u16,
    reason: &str,
) -> io::Result<()> {
    let mut said = code.to_be_bytes().to_vec();
    said.extend(reason.bytes().take(MAX_CONTROL_BYTES - 2));
    write(to, frame(0x8, &said)).await?;
    to.shutdown().await
}

#[cfg(test)]
mod tests {
    use super::*;
    use prima::websocket::{self, Kind};

    /// A frame as a client sends it, masked.
    fn sent(first: u8, payload: &[u8]) -> Vec<u8> {
        let mask = [0x37, 0xfa, 0x21, 0x3d];
        let mut frame = frame(0, payload);
        frame[0] = first;
        frame[1] |= MASKED;
        let head = frame.len() - payload.len();
        frame.splice(head..head, mask);
        for (at, byte) in frame[head + 4..].iter_mut().enumerate() {
            *byte ^= mask[at % 4];
        }
        frame
    }

    /// Everything read of `bytes`, and why no more is.
    async fn reads(bytes: &[u8]) -> (Vec<Incoming>, Broken) {
        let mut reader = Reader::new(bytes);
        let mut all = Vec::new();
        loop {
            match reader.next().await {
                Ok(incoming) => all.push(incoming),
                Err(why) => return (all, why),
            }
        }
    }

    #[tokio::test]
    async fn a_message_is_read_whole_however_it_is_cut() {
        let long = "ü".repeat(40_000);
        let split = long.as_bytes().split_at(30_001);
        let bytes = [
            // RFC 6455's own example.
            vec![
                0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58,
            ],
            sent(0x81, &[b'x'; 126]),
            sent(0x81, b""),
            // In three pieces, with a ping between two of them.
            sent(0x01, split.0),
            sent(0x89, b"are you there"),
            sent(0x00, b""),
            sent(0x80, split.1),
            sent(0x8a, b""),
            sent(0x88, &[]),
        ];
        let (read, ended) = reads(&bytes.concat()).await;
        assert_eq!(
            read,
            [
                Incoming::Text("Hello".to_owned()),
                Incoming::Text("x".repeat(126)),
                Incoming::Text(String::new()),
                Incoming::Ping(b"are you there".to_vec()),
                Incoming::Text(long),
                Incoming::Pong,
                Incoming::Close,
            ]
        );
        assert_eq!(ended, Broken::Cut);
    }

    #[tokio::test]
    async fn what_is_no_message_is_refused_where_it_begins() {
        let whole = |bytes: &[u8]| bytes.to_vec();
        for (what, bytes) in [
            ("unmasked", whole(b"\x81\x02hi")),
            ("an extension's bit", sent(0xc1, b"hi")),
            ("bytes", sent(0x82, b"hi")),
            ("no opcode", sent(0x83, b"hi")),
            ("a piece of nothing", sent(0x80, b"hi")),
            ("no text", sent(0x81, b"\xff\xfe")),
            ("a ping in pieces", sent(0x09, b"hi")),
            ("a ping too long", sent(0x89, &[0; 126])),
            (
                "one in another",
                [sent(0x01, b"a"), sent(0x81, b"b")].concat(),
            ),
        ] {
            assert_eq!(reads(&bytes).await, (vec![], PROTOCOL), "{what}");
        }
    }

    #[tokio::test]
    async fn a_message_past_its_bound_is_refused_before_it_is_read() {
        let most = vec![b'x'; MAX_SYNC_FRAME_BYTES];
        let (read, _) = reads(&sent(0x81, &most)).await;
        assert!(matches!(&read[..], [Incoming::Text(text)] if text.len() == most.len()));
        let too_large = Broken::Refused(Closing::TooLarge);
        // Its head alone, which says how long the rest is.
        let past = sent(0x81, &[most.clone(), vec![b'x']].concat());
        assert_eq!(reads(&past[..14]).await, (vec![], too_large));
        let endless = [&[0x81, 0xff][..], &u64::MAX.to_be_bytes()].concat();
        assert_eq!(reads(&endless).await, (vec![], too_large));
        // In pieces that are each within it.
        let pieces = [sent(0x01, &most[..most.len() - 1]), sent(0x80, b"xx")];
        assert_eq!(reads(&pieces.concat()).await, (vec![], too_large));
    }

    /// A control frame between two pieces counts by itself: one is read where
    /// the message has all the room there is.
    #[tokio::test]
    async fn a_ping_takes_no_room_from_the_message_around_it() {
        let most = vec![b'x'; MAX_SYNC_FRAME_BYTES];
        let pieces = [sent(0x01, &most), sent(0x89, b"there?"), sent(0x80, b"")];
        let (read, ended) = reads(&pieces.concat()).await;
        assert_eq!(ended, Broken::Cut);
        let [Incoming::Ping(pinged), Incoming::Text(text)] = &read[..] else {
            panic!("a ping, and then the message")
        };
        assert_eq!((&pinged[..], text.len()), (&b"there?"[..], most.len()));
    }

    /// It reads what the client's half writes, at every length a head is
    /// written another way for.
    #[tokio::test]
    async fn what_a_client_says_is_read() {
        let mask = [0x37, 0xfa, 0x21, 0x3d];
        let texts = [0, 1, 125, 126, 65_535, 65_536].map(|length| "x".repeat(length));
        let mut bytes: Vec<u8> = Vec::new();
        for text in &texts {
            bytes.extend(websocket::frame(Kind::Text, text.as_bytes(), mask));
        }
        bytes.extend(websocket::frame(Kind::Ping, b"", mask));
        bytes.extend(websocket::frame(Kind::Pong, b"yes", mask));
        let done = Closing::Done.code().to_be_bytes();
        bytes.extend(websocket::frame(Kind::Close, &done, mask));
        let (read, ended) = reads(&bytes).await;
        let texts = texts.into_iter().map(Incoming::Text);
        let rest = [Incoming::Ping(vec![]), Incoming::Pong, Incoming::Close];
        assert_eq!(read, texts.chain(rest).collect::<Vec<_>>());
        assert_eq!(ended, Broken::Cut);
    }

    #[tokio::test]
    async fn what_a_home_says_is_whole_and_unmasked() {
        let mut out = Vec::new();
        say(&mut out, "Hello").await.unwrap();
        assert_eq!(out, b"\x81\x05Hello");
        for (length, head) in [
            (125, vec![0x81, 125]),
            (126, vec![0x81, 126, 0, 126]),
            (65_535, vec![0x81, 126, 0xff, 0xff]),
            (65_536, vec![0x81, 127, 0, 0, 0, 0, 0, 1, 0, 0]),
        ] {
            let mut out = Vec::new();
            say(&mut out, &"x".repeat(length)).await.unwrap();
            assert_eq!(out[..head.len()], head);
            assert_eq!(out.len(), head.len() + length);
        }
        let mut out = Vec::new();
        pong(&mut out, b"hi").await.unwrap();
        ping(&mut out).await.unwrap();
        close(&mut out, Closing::GoingAway).await.unwrap();
        assert_eq!(out, b"\x8a\x02hi\x89\x00\x88\x02\x03\xe9");
        let mut out = Vec::new();
        close_with(&mut out, 4403, "").await.unwrap();
        assert_eq!(out, b"\x88\x02\x11\x33");
        // A reason goes after the code, within what a control frame holds.
        let mut out = Vec::new();
        close_with(&mut out, 1013, "later").await.unwrap();
        assert_eq!(out, b"\x88\x07\x03\xf5later");
        let mut out = Vec::new();
        close_with(&mut out, 1013, &"x".repeat(200)).await.unwrap();
        assert_eq!(out.len(), 2 + 125);
    }

    #[test]
    fn a_socket_closes_with_the_wires_codes() {
        let closes = prima::testkit::own_vectors("sync_wire").section("closes");
        let own = [
            ("done", Closing::Done),
            ("going_away", Closing::GoingAway),
            ("protocol", Closing::Protocol),
            ("too_large", Closing::TooLarge),
            ("overrun", Closing::Overrun),
        ];
        let own: serde_json::Map<_, _> = own
            .into_iter()
            .map(|(name, why)| (name.to_owned(), why.code().into()))
            .collect();
        assert_eq!(closes.as_object(), Some(&own));
    }

    #[test]
    fn a_request_for_a_websocket_is_told_from_any_other() {
        let asks = [
            ("upgrade", "websocket"),
            ("connection", "keep-alive, Upgrade"),
            ("sec-websocket-version", "13"),
            ("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="),
        ];
        let headers = |pairs: &[(&str, &str)]| {
            let mut headers = HeaderMap::new();
            for (name, value) in pairs {
                let name = HeaderName::from_bytes(name.as_bytes()).unwrap();
                headers.append(name, HeaderValue::from_str(value).unwrap());
            }
            headers
        };
        // RFC 6455's own example.
        let accepted = accepts(&headers(&asks)).unwrap();
        assert_eq!(accepted, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=");
        for without in 0..asks.len() {
            let mut asks = asks.to_vec();
            asks.remove(without);
            assert!(accepts(&headers(&asks)).is_none());
        }
        for (at, other) in [(0, "h2c"), (2, "8"), (3, "short"), (3, "")] {
            let mut asks = asks.to_vec();
            asks[at].1 = other;
            assert!(accepts(&headers(&asks)).is_none(), "{other}");
        }
    }
}
