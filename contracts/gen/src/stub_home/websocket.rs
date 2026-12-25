// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! As much of a WebSocket (RFC 6455) as `/sync` needs, for either end: whole
//! text messages, and the control frames between them.

use std::io::{self, Read, Write};

use super::session::{Closing, FRAME_BYTES};
use super::sha1;

const FIN: u8 = 0x80;
const MASKED: u8 = 0x80;
const TEXT: u8 = 0x1;
const CLOSE: u8 = 0x8;
const PING: u8 = 0x9;
const PONG: u8 = 0xa;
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
    Cut,
    Refused(Closing),
}

impl From<io::Error> for Broken {
    fn from(_: io::Error) -> Self {
        Self::Cut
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

fn write(to: &mut impl Write, end: End, opcode: u8, payload: &[u8]) -> io::Result<()> {
    let mut frame = vec![FIN | opcode];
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
    write(to, end, TEXT, text.as_bytes())
}

/// Sends a ping back.
pub fn pong(to: &mut impl Write, end: End, ping: &[u8]) -> io::Result<()> {
    write(to, end, PONG, ping)
}

pub fn close(to: &mut impl Write, end: End, code: u16) -> io::Result<()> {
    write(to, end, CLOSE, &code.to_be_bytes())
}

/// The next message from the other end, which is not `end`.
pub fn next(from: &mut impl Read, end: End) -> Result<Incoming, Broken> {
    let mut held: Option<Vec<u8>> = None;
    loop {
        let mut head = [0; 2];
        from.read_exact(&mut head)?;
        let [first, second] = head;
        let (last, opcode, is_masked) = (first & FIN != 0, first & 0x0f, second & MASKED != 0);
        if first & 0x70 != 0 || is_masked == (end == End::Client) {
            return Err(PROTOCOL);
        }
        let length = match second & !MASKED {
            126 => {
                let mut length = [0; 2];
                from.read_exact(&mut length)?;
                u64::from(u16::from_be_bytes(length))
            }
            127 => {
                let mut length = [0; 8];
                from.read_exact(&mut length)?;
                u64::from_be_bytes(length)
            }
            length => u64::from(length),
        };
        let is_control = opcode & 0x8 != 0;
        if is_control && (!last || length > 125) {
            return Err(PROTOCOL);
        }
        // Before any room is made for it. What a kernel is sent has no bound
        // here: it is this home's to keep.
        let room = FRAME_BYTES.saturating_sub(held.as_ref().map_or(0, Vec::len));
        let length = usize::try_from(length).unwrap_or(usize::MAX);
        if end == End::Server && length > room {
            return Err(Broken::Refused(Closing::TooLarge));
        }
        let mut mask = [0; 4];
        if is_masked {
            from.read_exact(&mut mask)?;
        }
        let mut payload = vec![0; length];
        from.read_exact(&mut payload)?;
        for (byte, mask) in payload.iter_mut().zip(mask.iter().cycle()) {
            *byte ^= mask;
        }
        match (opcode, &mut held) {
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
        if last && let Some(text) = held.take() {
            let text = String::from_utf8(text).map_err(|_| PROTOCOL)?;
            return Ok(Incoming::Text(text));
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
                let mut wire = &wire[..];
                assert_eq!(next(&mut wire, reads), Ok(Incoming::Text(text.clone())));
                assert_eq!(next(&mut wire, reads), Ok(Incoming::Close(Some(1001))));
                assert_eq!(next(&mut wire, reads), Err(Broken::Cut));
            }
        }
    }

    #[test]
    fn what_is_no_message_of_a_kernels_is_refused() {
        let mut long = Vec::new();
        say(&mut long, End::Client, &"x".repeat(FRAME_BYTES + 1)).unwrap();
        // Its head alone says how long the rest is.
        let refused = next(&mut &long[..10], End::Server);
        assert_eq!(refused, Err(Broken::Refused(Closing::TooLarge)));
        for (why, wire) in [
            ("unmasked", &b"\x81\x02hi"[..]),
            ("bytes", &b"\x82\x80\0\0\0\0"[..]),
            ("a piece of nothing", &b"\x80\x80\0\0\0\0"[..]),
            ("no text", &b"\x81\x81\0\0\0\0\xff"[..]),
        ] {
            assert_eq!(next(&mut &*wire, End::Server), Err(PROTOCOL), "{why}");
        }
    }
}
