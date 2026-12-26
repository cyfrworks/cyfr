// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A WebSocket passed through: the platform's bytes to the home and the
//! home's to the platform, and among them, once, the one message that has
//! the bot's token in it.
//!
//! The home speaks the protocol and the teller none of it. It reads frames'
//! heads alone (RFC 6455 §5.2), to look for the token in what a message
//! says and not in what lies between its frames, and to know where a
//! message ends: what could begin the token is held back until the next
//! bytes say what it is, and at the end of a frame there are none.

use prima::dest::Method;
use prima::json::{self, Value};
use prima::mask::{Forms, Stream};
use prima::teller::{MAX_MESSAGE_BYTES, TellerRefusal, Template};
use zeroize::Zeroizing;

use crate::keyring::random;

/// Only a `GET` opens a socket.
pub(crate) const METHOD: Method = Method::Get;

/// A frame that is a whole text message.
const WHOLE_TEXT: u8 = 0x81;
const IS_LAST: u8 = 0x80;
const RESERVED: u8 = 0x70;
/// An operation of the connection's own, a ping or its close, which may
/// come among the frames of a message.
const IS_CONTROL: u8 = 0x08;
const IS_MASKED: u8 = 0x80;

/// The shortest lengths that are written in two and in eight bytes.
const IN_TWO: u8 = 126;
const IN_EIGHT: u8 = 127;

/// How many string values of `value` hold the token's place.
fn places(value: &Value) -> usize {
    match value {
        Value::Text(text) => text.matches("{}").count(),
        Value::List(items) => items.iter().map(places).sum(),
        Value::Object(members) => members.iter().map(|(_, value)| places(value)).sum(),
        _ => 0,
    }
}

/// `template` with `token` in it, as the text frame a client sends: masked,
/// under a key drawn for it. The token's characters are ones no JSON
/// escapes.
pub(crate) fn message(
    template: &Template,
    token: &str,
) -> Result<Zeroizing<Vec<u8>>, TellerRefusal> {
    let (before, after) = template.halves();
    let whole = [before, "{}", after].concat();
    if json::read(whole.as_bytes()).is_ok_and(|value| places(&value) == 1) {
        let length = before.len() + token.len() + after.len();
        if length > MAX_MESSAGE_BYTES {
            return Err(TellerRefusal::TooLarge);
        }
        let key = random::<4>();
        // Its head, the key and the text.
        let mut frame = Zeroizing::new(Vec::with_capacity(8 + length));
        match u8::try_from(length) {
            Ok(short) if short < IN_TWO => frame.extend([WHOLE_TEXT, IS_MASKED | short]),
            _ => {
                let length = u16::try_from(length).map_err(|_| TellerRefusal::TooLarge)?;
                frame.extend([WHOLE_TEXT, IS_MASKED | IN_TWO]);
                frame.extend(length.to_be_bytes());
            }
        }
        frame.extend(key.as_slice());
        let text = [before, token, after];
        let text = text.iter().flat_map(|part| part.bytes());
        frame.extend(text.zip(key.iter().cycle()).map(|(byte, key)| byte ^ key));
        Ok(frame)
    } else {
        Err(TellerRefusal::TemplateRefused)
    }
}

/// What one message says, looked through as it comes.
struct Look<'a> {
    stream: Stream<'a>,
    /// How many bytes the search has let go of, and how many went out: a
    /// frame's last ones go with it, whatever the next frame brings.
    cleared: usize,
    sent: usize,
    held: Vec<u8>,
}

impl<'a> Look<'a> {
    fn new(mask: &'a Forms) -> Self {
        Self {
            stream: mask.stream(),
            cleared: 0,
            sent: 0,
            held: Vec::new(),
        }
    }

    /// Takes `piece`, and lets out into `out` what is clear of the token.
    fn take(&mut self, piece: &[u8], out: &mut Vec<u8>) -> Result<(), TellerRefusal> {
        self.held.extend(piece);
        self.cleared += self.stream.push(piece).len();
        if self.stream.has_found() {
            return Err(TellerRefusal::CredentialEchoed);
        }
        let clear = self.cleared.saturating_sub(self.sent);
        self.sent += clear;
        out.extend(self.held.drain(..clear));
        Ok(())
    }

    /// Lets out the rest of a frame that is over.
    fn end_frame(&mut self, out: &mut Vec<u8>) {
        self.sent += self.held.len();
        out.append(&mut self.held);
    }
}

/// The platform's bytes, held to what may be passed on: every one of them
/// as it came, and none once the token is among them.
pub(crate) struct Guard<'a> {
    mask: &'a Forms,
    /// The frame head that is coming.
    head: Vec<u8>,
    /// How much of the frame is still to come, once its head is whole.
    left: Option<u64>,
    first: u8,
    /// A message's frames may be many, and a control frame is one.
    message: Look<'a>,
    control: Look<'a>,
}

/// How long the head beginning with `head` is, or none before that shows.
fn head_bytes(head: &[u8]) -> Option<usize> {
    match head.get(1)? & !IS_MASKED {
        IN_TWO => Some(4),
        IN_EIGHT => Some(10),
        _ => Some(2),
    }
}

impl<'a> Guard<'a> {
    pub(crate) fn new(mask: &'a Forms) -> Self {
        Self {
            mask,
            head: Vec::new(),
            left: None,
            first: 0,
            message: Look::new(mask),
            control: Look::new(mask),
        }
    }

    /// What of the bytes so far goes on to the home.
    pub(crate) fn push(&mut self, mut bytes: &[u8]) -> Result<Vec<u8>, TellerRefusal> {
        let mut out = Vec::with_capacity(bytes.len());
        loop {
            let Some(left) = self.left else {
                let Some((byte, rest)) = bytes.split_first() else {
                    return Ok(out);
                };
                self.head.push(*byte);
                bytes = rest;
                if head_bytes(&self.head) == Some(self.head.len()) {
                    self.begin()?;
                    out.append(&mut self.head);
                }
                continue;
            };
            let next = usize::try_from(left).unwrap_or(usize::MAX).min(bytes.len());
            let (piece, rest) = bytes.split_at(next);
            let look = if self.first & IS_CONTROL == 0 {
                &mut self.message
            } else {
                &mut self.control
            };
            look.take(piece, &mut out)?;
            bytes = rest;
            let left = left - next as u64;
            if left > 0 {
                self.left = Some(left);
                return Ok(out);
            }
            self.left = None;
            look.end_frame(&mut out);
            if self.first & IS_LAST != 0 {
                *look = Look::new(self.mask);
            }
        }
    }

    /// Reads the head that is whole. A frame that is changed by an extension
    /// or masked, as none from a server is, hides what it says.
    fn begin(&mut self) -> Result<(), TellerRefusal> {
        let [first, second, length @ ..] = self.head.as_slice() else {
            return Ok(());
        };
        if first & RESERVED != 0 || second & IS_MASKED != 0 {
            return Err(TellerRefusal::Unmaskable);
        }
        self.first = *first;
        self.left = Some(if length.is_empty() {
            u64::from(*second)
        } else {
            let one = |length, byte: &u8| length << 8 | u64::from(*byte);
            length.iter().fold(0, one)
        });
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const TOKEN: &str = "MTk4.Cl2FMQ.token";

    fn template(text: &str) -> Template {
        Template::parse(text).unwrap()
    }

    /// The text a client's frame carries, and what is after it.
    fn unframed(frame: &[u8]) -> (String, usize) {
        assert_eq!(frame[0], 0x81);
        let (length, at) = match frame[1] & 0x7f {
            126 => (usize::from(u16::from_be_bytes([frame[2], frame[3]])), 4),
            length => (usize::from(length), 2),
        };
        assert_eq!(frame[1] & 0x80, 0x80);
        let key = &frame[at..at + 4];
        let text = frame[at + 4..at + 4 + length]
            .iter()
            .zip(key.iter().cycle());
        let text = text.map(|(byte, key)| byte ^ key).collect();
        (
            String::from_utf8(text).unwrap(),
            frame.len() - at - 4 - length,
        )
    }

    #[test]
    fn a_message_is_one_masked_text_frame_with_the_token_in_it() {
        for padding in [0, 60, 200] {
            let text = format!(
                r#"{{"op":2,"d":{{"token":"{{}}","x":"{}"}}}}"#,
                "a".repeat(padding)
            );
            let frame = message(&template(&text), TOKEN).unwrap();
            assert_eq!(unframed(&frame), (text.replace("{}", TOKEN), 0));
            assert!(
                !frame
                    .windows(TOKEN.len())
                    .any(|part| part == TOKEN.as_bytes())
            );
        }
    }

    #[test]
    fn the_token_goes_inside_one_string_value() {
        for text in [
            "{}",
            r#"{"d":{}}"#,
            r#"{"{}":"x"}"#,
            r#"{"token":"{}""#,
            r#"{"token":{}}"#,
            r#"["a",{}]"#,
            "token {}",
        ] {
            assert_eq!(
                message(&template(text), TOKEN).err(),
                Some(TellerRefusal::TemplateRefused),
                "{text}"
            );
        }
        assert!(message(&template(r#"["a","Bot {}"]"#), TOKEN).is_ok());
        let long = |bytes: usize| format!(r#"["{}{{}}"]"#, "a".repeat(bytes));
        let most = MAX_MESSAGE_BYTES - 4 - TOKEN.len();
        assert!(message(&template(&long(most)), TOKEN).is_ok());
        assert_eq!(
            message(&template(&long(most + 1)), TOKEN).err(),
            Some(TellerRefusal::TooLarge)
        );
    }

    /// A server's frame of `payload`.
    fn frame(first: u8, payload: &[u8]) -> Vec<u8> {
        let mut frame = vec![first];
        match payload.len() {
            length @ 0..126 => frame.push(length as u8),
            length @ 126..0x1_0000 => {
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

    fn passed(wire: &[u8], pieces: usize) -> Result<Vec<u8>, TellerRefusal> {
        let mask = Forms::of_credentials(&[TOKEN]);
        let mut guard = Guard::new(&mask);
        let mut out = Vec::new();
        for piece in wire.chunks(pieces) {
            out.extend(guard.push(piece)?);
        }
        Ok(out)
    }

    #[test]
    fn what_holds_no_token_passes_whole_and_at_once() {
        let begins = &TOKEN[..9];
        let wire = [
            frame(0x81, b"{\"op\":10}"),
            // A message that ends in what begins the token, and one that is
            // in three frames with a ping among them.
            frame(0x82, begins.as_bytes()),
            frame(0x01, begins.as_bytes()),
            frame(0x89, b"MTk4"),
            frame(0x00, b""),
            frame(0x80, b" and no more"),
            frame(0x82, &vec![b'M'; 70_000]),
            frame(0x88, &[3, 232]),
        ]
        .concat();
        for pieces in [1, 2, 3, 7, 1000, wire.len()] {
            assert!(
                passed(&wire, pieces).unwrap() == wire,
                "in pieces of {pieces}"
            );
        }
    }

    #[test]
    fn a_token_in_any_form_and_any_frames_ends_it() {
        let encoded = prima::b64::encode(TOKEN.as_bytes());
        let hex = prima::testkit::hex(TOKEN.as_bytes());
        for form in [TOKEN, encoded.as_str(), hex.as_str()] {
            let (one, two) = form.split_at(form.len() / 2);
            let whole = frame(0x81, format!("you said {form}.").as_bytes());
            let apart = [
                frame(0x01, one.as_bytes()),
                frame(0x89, b"ping"),
                frame(0x80, two.as_bytes()),
            ]
            .concat();
            for wire in [whole, apart, frame(0x89, TOKEN.as_bytes())] {
                for pieces in [1, 5, wire.len()] {
                    assert_eq!(
                        passed(&wire, pieces),
                        Err(TellerRefusal::CredentialEchoed),
                        "{form} in pieces of {pieces}"
                    );
                }
            }
        }
    }

    #[test]
    fn a_frame_that_hides_what_it_says_ends_it() {
        for (first, second) in [(0xc1, 0), (0xa1, 0), (0x91, 0), (0x81, 0x80)] {
            assert_eq!(
                passed(&[first, second], 2),
                Err(TellerRefusal::Unmaskable),
                "{first:x} {second:x}"
            );
        }
    }
}
