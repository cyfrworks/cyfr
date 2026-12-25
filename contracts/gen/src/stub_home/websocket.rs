// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! As much of a WebSocket (RFC 6455) as `/sync` needs, for either end: whole
//! text messages, and the control frames between them.

use std::io::{self, ErrorKind, Read, Write};

use super::session::{Closing, FRAME_BYTES};
use super::sha1;

const FIN: u8 = 0x80;
const MASKED: u8 = 0x80;
const TEXT: u8 = 0x1;
const CLOSE: u8 = 0x8;
const PING: u8 = 0x9;
const PONG: u8 = 0xa;
/// The most a control frame carries (RFC 6455 §5.5).
const MAX_CONTROL_BYTES: usize = 125;
/// What a client masks with. Nothing stands between this end and that one
/// that a mask would keep from reading.
const MASK: [u8; 4] = [0x37, 0xfa, 0x21, 0x3d];

/// Which end writes: a client masks what it sends, and a server does not.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum End {
    Client,
    Server,
}

/// What the other end sent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Incoming {
    Text(String),
    Ping(Vec<u8>),
    Pong,
    /// It closes, and why.
    Close(Option<u16>),
}

/// Why nothing more is read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Broken {
    /// The connection ended.
    Cut,
    /// Nothing came for as long as the connection waits.
    Quiet,
    /// The other end is to be told why.
    Refused(Closing),
}

impl From<io::Error> for Broken {
    fn from(why: io::Error) -> Self {
        match why.kind() {
            ErrorKind::WouldBlock | ErrorKind::TimedOut => Self::Quiet,
            _ => Self::Cut,
        }
    }
}

const PROTOCOL: Broken = Broken::Refused(Closing::Protocol);

fn base64(bytes: &[u8]) -> String {
    const LETTERS: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut text = String::new();
    for three in bytes.chunks(3) {
        let bits = (0..3).fold(0u32, |bits, at| {
            bits << 8 | u32::from(three.get(at).copied().unwrap_or(0))
        });
        for at in 0..4 {
            let letter = LETTERS[(bits >> (18 - 6 * at) & 63) as usize];
            text.push(if at > three.len() {
                '='
            } else {
                letter as char
            });
        }
    }
    text
}

/// The `Sec-WebSocket-Accept` that answers `key`.
pub fn accept(key: &str) -> String {
    const GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
    base64(&sha1::digest(format!("{key}{GUID}").as_bytes()))
}

/// Writes one frame, whose first byte is `first`.
fn write(to: &mut impl Write, end: End, first: u8, payload: &[u8]) -> io::Result<()> {
    let mut frame = vec![first];
    let masked = if end == End::Client { MASKED } else { 0 };
    match payload.len() {
        length @ 0..126 => frame.push(masked | length as u8),
        length @ 126..=0xffff => {
            frame.push(masked | 126);
            frame.extend((length as u16).to_be_bytes());
        }
        length => {
            frame.push(masked | 127);
            frame.extend((length as u64).to_be_bytes());
        }
    }
    if end == End::Client {
        frame.extend(MASK);
        frame.extend(payload.iter().zip(MASK.iter().cycle()).map(|(a, b)| a ^ b));
    } else {
        frame.extend(payload);
    }
    to.write_all(&frame)?;
    to.flush()
}

pub fn say(to: &mut impl Write, end: End, text: &str) -> io::Result<()> {
    write(to, end, FIN | TEXT, text.as_bytes())
}

/// Sends a ping back.
pub fn pong(to: &mut impl Write, end: End, ping: &[u8]) -> io::Result<()> {
    write(to, end, FIN | PONG, ping)
}

pub fn close(to: &mut impl Write, end: End, code: u16) -> io::Result<()> {
    write(to, end, FIN | CLOSE, &code.to_be_bytes())
}

/// What comes from the other end. It keeps what has come of a message whose
/// end has not, so that a control frame between two pieces loses neither.
pub struct Reader<R> {
    from: R,
    end: End,
    text: Option<Vec<u8>>,
}

impl<R: Read> Reader<R> {
    /// Reads what is sent to `end`.
    pub fn new(from: R, end: End) -> Self {
        Self {
            from,
            end,
            text: None,
        }
    }

    /// Whichever end this is, to write to the other.
    pub fn other(&mut self) -> &mut R {
        &mut self.from
    }

    fn bytes<const N: usize>(&mut self) -> Result<[u8; N], Broken> {
        let mut bytes = [0; N];
        self.from.read_exact(&mut bytes)?;
        Ok(bytes)
    }

    /// The next message, or control frame between two pieces of one.
    pub fn hears(&mut self) -> Result<Incoming, Broken> {
        loop {
            let [first, second] = self.bytes()?;
            let (last, opcode, is_masked) = (first & FIN != 0, first & 0x0f, second & MASKED != 0);
            if first & 0x70 != 0 || is_masked == (self.end == End::Client) {
                return Err(PROTOCOL);
            }
            let length = match second & !MASKED {
                126 => u64::from(u16::from_be_bytes(self.bytes()?)),
                127 => u64::from_be_bytes(self.bytes()?),
                length => u64::from(length),
            };
            let is_control = opcode & 0x8 != 0;
            let length = usize::try_from(length).unwrap_or(usize::MAX);
            // Each is held to its bound before any room is made for it. What
            // comes between the pieces of a message is no piece of it, and
            // takes none of its room.
            if is_control {
                if !last || length > MAX_CONTROL_BYTES {
                    return Err(PROTOCOL);
                }
            } else if length > FRAME_BYTES - self.text.as_ref().map_or(0, Vec::len) {
                return Err(Broken::Refused(Closing::TooLarge));
            }
            let mask = if is_masked { self.bytes()? } else { [0; 4] };
            let mut payload = vec![0; length];
            self.from.read_exact(&mut payload)?;
            for (byte, mask) in payload.iter_mut().zip(mask.iter().cycle()) {
                *byte ^= mask;
            }
            match (opcode, &mut self.text) {
                (TEXT, held @ None) => *held = Some(payload),
                (0, Some(text)) => text.extend(payload),
                (CLOSE, _) => {
                    let code = payload.first_chunk().copied().map(u16::from_be_bytes);
                    return Ok(Incoming::Close(code));
                }
                (PING, _) => return Ok(Incoming::Ping(payload)),
                (PONG, _) => return Ok(Incoming::Pong),
                _ => return Err(PROTOCOL),
            }
            if last && let Some(text) = self.text.take() {
                let text = String::from_utf8(text).map_err(|_| PROTOCOL)?;
                return Ok(Incoming::Text(text));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_handshake_is_answered_as_the_standard_does() {
        assert_eq!(
            accept("dGhlIHNhbXBsZSBub25jZQ=="),
            "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        );
        for (bytes, text) in [("", ""), ("f", "Zg=="), ("fo", "Zm8="), ("foo", "Zm9v")] {
            assert_eq!(base64(bytes.as_bytes()), text);
        }
    }

    #[test]
    fn each_end_reads_what_the_other_writes() {
        for length in [0, 5, 125, 126, 65_535, 65_536, FRAME_BYTES] {
            let text = "x".repeat(length);
            for (writes, reads) in [(End::Client, End::Server), (End::Server, End::Client)] {
                let mut wire = Vec::new();
                say(&mut wire, writes, &text).unwrap();
                close(&mut wire, writes, 1001).unwrap();
                let mut wire = Reader::new(&wire[..], reads);
                assert_eq!(wire.hears(), Ok(Incoming::Text(text.clone())));
                assert_eq!(wire.hears(), Ok(Incoming::Close(Some(1001))));
                assert_eq!(wire.hears(), Err(Broken::Cut));
            }
        }
    }

    #[test]
    fn what_is_no_message_of_a_kernels_is_refused() {
        let mut long = Vec::new();
        say(&mut long, End::Client, &"x".repeat(FRAME_BYTES + 1)).unwrap();
        // Its head alone says how long the rest is.
        let refused = Reader::new(&long[..10], End::Server).hears();
        assert_eq!(refused, Err(Broken::Refused(Closing::TooLarge)));
        for (why, wire) in [
            ("unmasked", &b"\x81\x02hi"[..]),
            ("bytes", &b"\x82\x80\0\0\0\0"[..]),
            ("a piece of nothing", &b"\x80\x80\0\0\0\0"[..]),
            ("no text", &b"\x81\x81\0\0\0\0\xff"[..]),
        ] {
            assert_eq!(
                Reader::new(wire, End::Server).hears(),
                Err(PROTOCOL),
                "{why}"
            );
        }
    }

    /// A message in pieces, with a ping and a pong between them.
    #[test]
    fn a_message_is_read_whole_however_it_is_cut() {
        let (text, mut wire) = ("a kernel’s own words", Vec::new());
        let (first, rest) = text.as_bytes().split_at(10);
        let (second, third) = rest.split_at(1);
        for (opcode, piece) in [
            (TEXT, first),
            (FIN | PING, &b"there?"[..]),
            (0, second),
            (FIN | PONG, &[]),
            (FIN, third),
            (FIN | TEXT, b"next"),
        ] {
            write(&mut wire, End::Client, opcode, piece).unwrap();
        }
        let mut wire = Reader::new(&wire[..], End::Server);
        for expected in [
            Incoming::Ping(b"there?".to_vec()),
            Incoming::Pong,
            Incoming::Text(text.to_owned()),
            Incoming::Text("next".to_owned()),
        ] {
            assert_eq!(wire.hears(), Ok(expected));
        }
        // Whatever comes between them, up to the most a control frame has.
        for (between, text) in [(0, FRAME_BYTES), (2, FRAME_BYTES), (125, FRAME_BYTES)] {
            for opcode in [PING, PONG] {
                let mut wire = Vec::new();
                write(&mut wire, End::Client, TEXT, &vec![b'x'; text - 1]).unwrap();
                write(&mut wire, End::Client, FIN | opcode, &vec![b'p'; between]).unwrap();
                write(&mut wire, End::Client, FIN, b"x").unwrap();
                let mut wire = Reader::new(&wire[..], End::Server);
                assert!(matches!(
                    wire.hears(),
                    Ok(Incoming::Ping(_) | Incoming::Pong)
                ));
                assert_eq!(wire.hears(), Ok(Incoming::Text("x".repeat(text))));
            }
        }
        let mut long = Vec::new();
        write(&mut long, End::Client, FIN | PING, &[b'p'; 126]).unwrap();
        assert_eq!(Reader::new(&long[..], End::Server).hears(), Err(PROTOCOL));
        // The pieces of one are held to its bound together.
        let mut wire = Vec::new();
        write(&mut wire, End::Client, TEXT, &[b'x'; FRAME_BYTES]).unwrap();
        write(&mut wire, End::Client, FIN, b"x").unwrap();
        let refused = Reader::new(&wire[..], End::Server).hears();
        assert_eq!(refused, Err(Broken::Refused(Closing::TooLarge)));
    }
}
