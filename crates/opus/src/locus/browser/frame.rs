// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The driver's framing.
//!
//! A frame is `0x1E`, `B1`, its body's length as 8 lowercase hexadecimal
//! digits, the first 8 bytes of the body's SHA-256 as 16, the body, and a
//! newline. The body is JSON, which holds no byte below `0x20`, so a `0x1E`
//! is never in one: a stream cut anywhere is taken up again at the next.

use prima::digest::{Digest, encode_hex};

const START: u8 = 0x1e;
const MARK: &[u8] = b"B1";
const END: u8 = b'\n';
const LENGTH_DIGITS: usize = 8;
const DIGEST_BYTES: usize = 8;
const HEADER_BYTES: usize = 1 + MARK.len() + LENGTH_DIGITS + 2 * DIGEST_BYTES;

/// The frame of one body.
pub(crate) fn encode(body: &str) -> Vec<u8> {
    let mut frame = Vec::with_capacity(HEADER_BYTES + body.len() + 1);
    frame.push(START);
    frame.extend(MARK);
    frame.extend(format!("{:08x}", body.len()).as_bytes());
    frame.extend(digest(body.as_bytes()).as_bytes());
    frame.extend(body.as_bytes());
    frame.push(END);
    frame
}

fn digest(body: &[u8]) -> String {
    encode_hex(&Digest::of(body).as_bytes()[..DIGEST_BYTES])
}

/// What reads frames out of a stream, wherever its pieces were cut. It
/// takes none it cannot prove whole, and holds what may yet be one: never
/// more than a frame of the most bytes and the piece that came last.
pub(crate) struct Decoder {
    /// The most bytes of a body.
    max: usize,
    held: Vec<u8>,
    /// How far into the frame it holds there is surely no other's start, so
    /// that a long one in many pieces is looked through once.
    looked: usize,
}

/// What the bytes from a `0x1E` on are.
enum Begun {
    /// A frame, and where its body ends.
    Whole(usize),
    /// What may yet be one.
    Part,
    /// None.
    Broken,
}

impl Decoder {
    /// One that takes bodies of at most `max` bytes.
    pub(crate) fn new(max: usize) -> Self {
        Self {
            max,
            held: Vec::new(),
            looked: HEADER_BYTES,
        }
    }

    /// The bodies that are whole now that `piece` came, in order. A body is
    /// whole as its digest says, and its bytes are nobody's to trust yet.
    pub(crate) fn feed(&mut self, piece: &[u8]) -> Vec<Vec<u8>> {
        self.held.extend(piece);
        let mut bodies = Vec::new();
        let mut at = 0;
        while let Some(start) = self.held[at..].iter().position(|byte| *byte == START) {
            at += start;
            match self.begun(at) {
                Begun::Whole(end) => {
                    bodies.push(self.held[at + HEADER_BYTES..end].to_vec());
                    at = end + 1;
                }
                Begun::Broken => at += 1,
                Begun::Part => {
                    self.held.drain(..at);
                    return bodies;
                }
            }
            self.looked = HEADER_BYTES;
        }
        self.held.clear();
        bodies
    }

    /// Forgets what it holds: what comes next is not what came after it.
    pub(crate) fn restart(&mut self) {
        self.held.clear();
        self.looked = HEADER_BYTES;
    }

    /// The bytes that wait for more.
    #[cfg(test)]
    pub(super) fn held(&self) -> &[u8] {
        &self.held
    }

    fn begun(&mut self, at: usize) -> Begun {
        let bytes = &self.held[at..];
        let header = &bytes[..bytes.len().min(HEADER_BYTES)];
        let is_digit = |byte: &u8| matches!(byte, b'0'..=b'9' | b'a'..=b'f');
        let stands = |(at, byte): (usize, &u8)| match at {
            0 => true,
            1 | 2 => *byte == MARK[at - 1],
            _ => is_digit(byte),
        };
        if !header.iter().enumerate().all(stands) {
            return Begun::Broken;
        }
        if header.len() < HEADER_BYTES {
            return Begun::Part;
        }
        let digit = |byte: &u8| (*byte as char).to_digit(16).unwrap_or_default() as usize;
        let (length, claimed) = header[1 + MARK.len()..].split_at(LENGTH_DIGITS);
        let length = length
            .iter()
            .fold(0, |length, byte| length << 4 | digit(byte));
        if length == 0 || length > self.max {
            return Begun::Broken;
        }
        let end = HEADER_BYTES + length;
        // The start of another in what this one claims proves it cut: that
        // one is read at once, and not once as many bytes came.
        let there = bytes.len().min(end);
        if bytes[self.looked.min(there)..there].contains(&START) {
            return Begun::Broken;
        }
        self.looked = there;
        match bytes.get(end) {
            None => Begun::Part,
            Some(&END) if digest(&bytes[HEADER_BYTES..end]).as_bytes() == claimed => {
                Begun::Whole(at + end)
            }
            Some(_) => Begun::Broken,
        }
    }
}
