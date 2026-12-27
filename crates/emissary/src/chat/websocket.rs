// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The client's half of a WebSocket (RFC 6455), as a home speaks it to a chat
//! platform: whole text messages either way, each of the platform's within
//! one bound, and no extension. `crate::socket` is the server's half.
//!
//! It is handed bytes and hands bytes back, whatever carries them.

/// The most one message of a platform's spans.
pub(super) const MAX_MESSAGE_BYTES: usize = 1024 * 1024;

/// The most a control frame carries.
const MAX_CONTROL_BYTES: usize = 125;

const FIN: u8 = 0x80;
const MASKED: u8 = 0x80;

/// What a frame of ours is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Kind {
    Text,
    Ping,
    Pong,
    Close,
}

impl Kind {
    const fn opcode(self) -> u8 {
        match self {
            Self::Text => 0x1,
            Self::Close => 0x8,
            Self::Ping => 0x9,
            Self::Pong => 0xa,
        }
    }
}

/// What a platform sent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Incoming {
    Text(String),
    /// To be sent back as it is.
    Ping(Vec<u8>),
    Pong,
    /// It closes, with this code where it says one.
    Close(Option<u16>),
}

/// What came is no WebSocket, or none a home reads.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct Broken;

/// `payload` as one frame of a client's, under `mask`.
pub(super) fn frame(kind: Kind, payload: &[u8], mask: [u8; 4]) -> Vec<u8> {
    let mut frame = Vec::with_capacity(payload.len() + 14);
    frame.push(FIN | kind.opcode());
    match payload.len() {
        length @ 0..126 => frame.push(MASKED | length as u8),
        length @ 126..=0xffff => {
            frame.push(MASKED | 126);
            frame.extend((length as u16).to_be_bytes());
        }
        length => {
            frame.push(MASKED | 127);
            frame.extend((length as u64).to_be_bytes());
        }
    }
    frame.extend(mask);
    let masked = payload.iter().zip(mask.iter().cycle());
    frame.extend(masked.map(|(byte, mask)| byte ^ mask));
    frame
}

/// The platform's half, as far as its bytes have come.
#[derive(Default)]
pub(super) struct Reader {
    bytes: Vec<u8>,
    /// How many of those were read.
    at: usize,
    /// The text of a message whose end has not come.
    text: Option<Vec<u8>>,
}

impl Reader {
    /// Puts `bytes` behind what came before.
    pub(super) fn push(&mut self, bytes: &[u8]) {
        self.bytes.drain(..self.at);
        self.at = 0;
        self.bytes.extend_from_slice(bytes);
    }

    /// The next message, or control frame between two pieces of one. None
    /// where more bytes have to come first.
    pub(super) fn next(&mut self) -> Result<Option<Incoming>, Broken> {
        loop {
            let left = &self.bytes[self.at..];
            let [first, second, rest @ ..] = left else {
                return Ok(None);
            };
            let (last, opcode) = (first & FIN != 0, first & 0x0f);
            // No extension was agreed, and a server masks nothing it sends.
            if first & 0x70 != 0 || second & MASKED != 0 {
                return Err(Broken);
            }
            let (length, wide) = match second {
                126 => match rest.first_chunk::<2>() {
                    Some(length) => (u64::from(u16::from_be_bytes(*length)), 2),
                    None => return Ok(None),
                },
                127 => match rest.first_chunk::<8>() {
                    Some(length) => (u64::from_be_bytes(*length), 8),
                    None => return Ok(None),
                },
                length => (u64::from(*length), 0),
            };
            let held = self.text.as_ref().map_or(0, Vec::len);
            let length = usize::try_from(length).unwrap_or(usize::MAX);
            let control = opcode & 0x08 != 0;
            // Before any more of it is waited for. One between two pieces of
            // a message is no part of it, however long that is by now.
            let is_too_long = if control {
                !last || length > MAX_CONTROL_BYTES
            } else {
                length > MAX_MESSAGE_BYTES - held
            };
            if is_too_long {
                return Err(Broken);
            }
            let Some(payload) = rest.get(wide..wide + length) else {
                return Ok(None);
            };
            let payload = payload.to_vec();
            self.at += 2 + wide + length;
            match (opcode, &mut self.text) {
                (0x1, held @ None) => *held = Some(payload),
                (0x0, Some(text)) => text.extend(payload),
                (0x8, _) => {
                    let code = payload.first_chunk().map(|code| u16::from_be_bytes(*code));
                    return Ok(Some(Incoming::Close(code)));
                }
                (0x9, _) => return Ok(Some(Incoming::Ping(payload))),
                (0xa, _) => return Ok(Some(Incoming::Pong)),
                // Bytes that are no text, a piece of nothing, and a message
                // in the middle of another.
                _ => return Err(Broken),
            }
            if last && let Some(text) = self.text.take() {
                let text = String::from_utf8(text).map_err(|_| Broken)?;
                return Ok(Some(Incoming::Text(text)));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::socket;

    /// A frame as a server sends it, with this first byte.
    fn sent(first: u8, payload: &[u8]) -> Vec<u8> {
        let mut head = vec![first];
        match payload.len() {
            length @ 0..126 => head.push(length as u8),
            length @ 126..=0xffff => {
                head.push(126);
                head.extend((length as u16).to_be_bytes());
            }
            length => {
                head.push(127);
                head.extend((length as u64).to_be_bytes());
            }
        }
        [&head, payload].concat()
    }

    /// Everything read of `bytes` that came `at` a time, and whether it broke.
    fn reads(bytes: &[u8], at: usize) -> (Vec<Incoming>, bool) {
        let mut reader = Reader::default();
        let mut all = Vec::new();
        for piece in bytes.chunks(at) {
            reader.push(piece);
            loop {
                match reader.next() {
                    Ok(Some(incoming)) => all.push(incoming),
                    Ok(None) => break,
                    Err(Broken) => return (all, true),
                }
            }
        }
        (all, false)
    }

    #[test]
    fn a_message_is_read_whole_however_it_is_cut() {
        let long = "ü".repeat(40_000);
        let split = long.as_bytes().split_at(30_001);
        let bytes = [
            // RFC 6455's own example of a server's.
            vec![0x81, 0x05, 0x48, 0x65, 0x6c, 0x6c, 0x6f],
            sent(0x81, &[b'x'; 126]),
            sent(0x81, b""),
            // In three pieces, with a ping between two of them.
            sent(0x01, split.0),
            sent(0x89, b"are you there"),
            sent(0x00, b""),
            sent(0x80, split.1),
            sent(0x8a, b""),
            sent(0x88, &[]),
            sent(0x88, &[0x0f, 0xa4, b'n', b'o']),
        ]
        .concat();
        let whole = [
            Incoming::Text("Hello".to_owned()),
            Incoming::Text("x".repeat(126)),
            Incoming::Text(String::new()),
            Incoming::Ping(b"are you there".to_vec()),
            Incoming::Text(long),
            Incoming::Pong,
            Incoming::Close(None),
            Incoming::Close(Some(4004)),
        ];
        for at in [1, 7, 4_096, bytes.len()] {
            assert_eq!(reads(&bytes, at), (whole.to_vec(), false), "{at}");
        }
    }

    #[test]
    fn what_is_no_message_is_refused_where_it_begins() {
        for (what, bytes) in [
            ("masked", vec![0x81, 0x82, 1, 2, 3, 4, 5, 6]),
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
            assert_eq!(reads(&bytes, 3), (vec![], true), "{what}");
        }
    }

    #[test]
    fn a_message_past_its_bound_is_refused_by_its_head() {
        let most = vec![b'x'; MAX_MESSAGE_BYTES];
        let (read, broken) = reads(&sent(0x81, &most), 64 * 1024);
        assert!(!broken);
        assert!(matches!(&read[..], [Incoming::Text(text)] if text.len() == most.len()));
        let past = sent(0x81, &[most.clone(), vec![b'x']].concat());
        assert_eq!(reads(&past[..10], 10), (vec![], true));
        let endless = [&[0x81, 0x7f][..], &u64::MAX.to_be_bytes()].concat();
        assert_eq!(reads(&endless, 10), (vec![], true));
        // In pieces that are each within it.
        let pieces = [sent(0x01, &most[..most.len() - 1]), sent(0x80, b"xx")];
        assert_eq!(reads(&pieces.concat(), 64 * 1024), (vec![], true));
    }

    /// A control frame between two pieces counts by itself: one is read where
    /// the message has all the room there is, and none is longer for it.
    #[test]
    fn a_ping_takes_no_room_from_the_message_around_it() {
        let most = vec![b'x'; MAX_MESSAGE_BYTES];
        let ping = [b'p'; MAX_CONTROL_BYTES];
        let pieces = [sent(0x01, &most), sent(0x89, &ping), sent(0x80, b"")].concat();
        let (read, broken) = reads(&pieces, 64 * 1024);
        assert!(!broken);
        let [Incoming::Ping(pinged), Incoming::Text(text)] = &read[..] else {
            panic!("a ping, and then the message")
        };
        assert_eq!((&pinged[..], text.len()), (&ping[..], most.len()));
        for control in [0x88, 0x89, 0x8a] {
            let pieces = [sent(0x01, b"x"), sent(control, &[0; 126])].concat();
            assert_eq!(reads(&pieces, 64), (vec![], true), "{control:x}");
        }
    }

    /// The server's half reads what this one writes, at every length its head
    /// is written another way for.
    #[tokio::test]
    async fn a_server_reads_what_is_said() {
        let mask = [0x37, 0xfa, 0x21, 0x3d];
        // RFC 6455's own example of a client's.
        assert_eq!(
            frame(Kind::Text, b"Hello", mask),
            [
                0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58
            ]
        );
        let texts = [0, 1, 125, 126, 65_535, 65_536].map(|length| "x".repeat(length));
        let mut bytes: Vec<u8> = Vec::new();
        for text in &texts {
            bytes.extend(frame(Kind::Text, text.as_bytes(), mask));
        }
        bytes.extend(frame(Kind::Ping, b"", mask));
        bytes.extend(frame(Kind::Pong, b"yes", mask));
        bytes.extend(frame(Kind::Close, &1000_u16.to_be_bytes(), mask));
        let mut server = socket::Reader::new(&*bytes);
        for text in texts {
            assert_eq!(server.next().await, Ok(socket::Incoming::Text(text)));
        }
        assert_eq!(server.next().await, Ok(socket::Incoming::Ping(vec![])));
        assert_eq!(server.next().await, Ok(socket::Incoming::Pong));
        assert_eq!(server.next().await, Ok(socket::Incoming::Close));
    }
}
