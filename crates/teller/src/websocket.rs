// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A WebSocket passed through: the platform's bytes to the home and the
//! home's to the platform, and among them, once, the one message that has
//! the bot's token in it.
//!
//! The home speaks the protocol and the teller none of it. It reads frames'
//! heads alone (RFC 6455 §5.2), to look for the token in what a message
//! says and not in what lies between its frames, and to know where a
//! message ends: what a message says is passed on a set length behind where
//! it has come to, by when a token that began there has come whole, and all
//! of it once it has ended.

use std::collections::VecDeque;

use prima::dest::Method;
use prima::json::{self, Value};
use prima::mask::{Forms, Lagging};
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

/// Whether what stands between `before` and `after` is the whole of the text
/// that `member` points to in the message they are: whoever says the message
/// chooses no other, which a platform might show. It is asked with a word in
/// that place that nobody could have spelled beside it.
fn is_whole_of(member: &str, (before, after): (&str, &str)) -> bool {
    let word = format!("cyfr{}", prima::b64::encode_url(random::<16>().as_slice()));
    let message = json::read([before, &word, after].concat().as_bytes());
    message.is_ok_and(|message| {
        let mut names = member.split('/').skip(1);
        let found = names.try_fold(&message, |value: &Value, name| value.get(name));
        found.and_then(Value::as_text) == Some(&*word)
    })
}

/// `template` with `token` as its `member`, as the text frame a client sends:
/// masked, under a key drawn for it. The token's characters are ones no JSON
/// escapes.
pub(crate) fn message(
    template: &Template,
    member: &str,
    token: &str,
) -> Result<Zeroizing<Vec<u8>>, TellerRefusal> {
    let (before, after) = template.halves();
    if is_whole_of(member, (before, after)) {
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

/// What a byte that waits is part of: a frame's head, or what a message or
/// a control frame says.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Part {
    Head,
    Message,
    Control,
}

/// The most that waits: far past what is kept back of a message for the
/// longest form a token has, with the heads and control frames that came
/// meanwhile.
const MAX_WAITING: usize = 256 * 1024;

/// The most runs that wait: far past the control frames any platform sends
/// in the time a message takes. A run of a byte is noted in many times that.
const MAX_RUNS: usize = 4 * 1024;

/// What a message or a control frame says, looked through as it comes.
/// How much of it is let go of follows from how much of it came, where its
/// lines end and how long the token's longest form is: whoever has the
/// platform say what they choose learns nothing of the token by it.
struct Look<'a> {
    lagging: Lagging<'a>,
    /// How many bytes of it came that the search has not let go of.
    unclear: usize,
    /// How many it has let go of that still wait behind others.
    clear: usize,
}

impl<'a> Look<'a> {
    fn new(mask: &'a Forms) -> Self {
        Self {
            lagging: mask.lagging(),
            unclear: 0,
            clear: 0,
        }
    }

    fn take(&mut self, piece: &[u8]) -> Result<(), TellerRefusal> {
        self.unclear += piece.len();
        let let_go = self.lagging.push(piece);
        self.clears(&let_go)
    }

    /// It is over: what was kept back of it is looked through to its end,
    /// where what began a form is none.
    fn end(&mut self) -> Result<(), TellerRefusal> {
        let let_go = self.lagging.finish();
        self.clears(&let_go)
    }

    /// Counts what the search let go of. While it found nothing, that is as
    /// many bytes as came.
    fn clears(&mut self, let_go: &[u8]) -> Result<(), TellerRefusal> {
        if self.lagging.has_found() {
            return Err(TellerRefusal::CredentialEchoed);
        }
        self.unclear -= let_go.len();
        self.clear += let_go.len();
        Ok(())
    }
}

/// The platform's bytes, held to what may be passed on: every one of them
/// as it came and in its order, and none of the token once it is among
/// them. A message's frames are looked through as one text, so its end
/// waits past the end of a frame, and all that came after it waits behind
/// it.
pub(crate) struct Guard<'a> {
    /// The frame head that is coming.
    head: Vec<u8>,
    /// How much of the frame is still to come, once its head is whole.
    left: Option<u64>,
    first: u8,
    message: Look<'a>,
    control: Look<'a>,
    /// The bytes that wait, and what each run of them is part of.
    waiting: VecDeque<u8>,
    runs: VecDeque<(Part, usize)>,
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
            head: Vec::new(),
            left: None,
            first: 0,
            message: Look::new(mask),
            control: Look::new(mask),
            waiting: VecDeque::new(),
            runs: VecDeque::new(),
        }
    }

    /// What of the bytes so far goes on to the home.
    pub(crate) fn push(&mut self, mut bytes: &[u8]) -> Result<Vec<u8>, TellerRefusal> {
        while !bytes.is_empty() || self.left == Some(0) {
            let Some(left) = self.left else {
                let (byte, rest) = bytes.split_at(1);
                self.head.extend(byte);
                bytes = rest;
                if head_bytes(&self.head) == Some(self.head.len()) {
                    self.begin()?;
                    let head = std::mem::take(&mut self.head);
                    self.wait(Part::Head, &head);
                }
                continue;
            };
            let next = usize::try_from(left).unwrap_or(usize::MAX).min(bytes.len());
            let (piece, rest) = bytes.split_at(next);
            bytes = rest;
            let is_control = self.first & IS_CONTROL != 0;
            let (part, look) = if is_control {
                (Part::Control, &mut self.control)
            } else {
                (Part::Message, &mut self.message)
            };
            look.take(piece)?;
            let left = left - next as u64;
            self.left = Some(left).filter(|left| *left > 0);
            if left == 0 && self.first & IS_LAST != 0 {
                look.end()?;
            }
            self.wait(part, piece);
        }
        let cleared = self.cleared();
        if self.waiting.len() > MAX_WAITING || self.runs.len() > MAX_RUNS {
            return Err(TellerRefusal::TooLarge);
        }
        Ok(cleared)
    }

    /// Puts `bytes` behind what waits.
    fn wait(&mut self, part: Part, bytes: &[u8]) {
        self.waiting.extend(bytes);
        match self.runs.back_mut() {
            Some((last, length)) if *last == part => *length += bytes.len(),
            _ => self.runs.push_back((part, bytes.len())),
        }
    }

    /// Takes what no longer waits: everything before the first byte that is
    /// kept back still.
    fn cleared(&mut self) -> Vec<u8> {
        let mut cleared = 0;
        while let Some((part, length)) = self.runs.front_mut() {
            let clear = match part {
                Part::Head => &mut { *length },
                Part::Message => &mut self.message.clear,
                Part::Control => &mut self.control.clear,
            };
            let goes = (*clear).min(*length);
            *clear -= goes;
            *length -= goes;
            cleared += goes;
            if *length > 0 {
                break;
            }
            self.runs.pop_front();
        }
        self.waiting.drain(..cleared).collect()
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
    use std::time::Instant;

    use super::*;

    const TOKEN: &str = "MTk4.Cl2FMQ.token";
    const MEMBER: &str = "/d/token";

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
            let frame = message(&template(&text), MEMBER, TOKEN).unwrap();
            assert_eq!(unframed(&frame), (text.replace("{}", TOKEN), 0));
            assert!(
                !frame
                    .windows(TOKEN.len())
                    .any(|part| part == TOKEN.as_bytes())
            );
        }
    }

    #[test]
    fn the_token_goes_where_it_is_sealed_to_be_in_a_message_and_nowhere_else() {
        for text in [
            "{}",
            "token {}",
            r#"{"d":{}}"#,
            r#"{"d":{"token":{}}}"#,
            r#"{"d":{"token":"{}""#,
            r#"{"d":{"{}":"token"}}"#,
            r#"{"d":["{}"]}"#,
            r#"{"token":"{}"}"#,
            r#"{"d":{"x":{"token":"{}"}}}"#,
            // Beside a token of the caller's own, where others read it.
            r#"{"d":{"token":"a","presence":{"activities":[{"name":"{}"}]}}}"#,
            r#"{"d":{"token":"a","token":"{}"}}"#,
            r#"{"d":{"token":"\u007b}","x":"{}"}}"#,
            // With anything beside it.
            r#"{"d":{"token":"Bot {}"}}"#,
            r#"{"d":{"token":"\{}"}}"#,
            r#"{"d":{"token":"\u00{}"}}"#,
        ] {
            assert_eq!(
                message(&template(text), MEMBER, TOKEN).err(),
                Some(TellerRefusal::TemplateRefused),
                "{text}"
            );
        }
        // Another place is another member, however deep.
        for (member, text) in [
            ("/token", r#"{"token":"{}"}"#),
            ("/a/b-c/d_1", r#"{"a":{"b-c":{"d_1":"{}"}}}"#),
        ] {
            assert!(message(&template(text), member, TOKEN).is_ok(), "{text}");
            let elsewhere = message(&template(text), MEMBER, TOKEN);
            assert_eq!(elsewhere.err(), Some(TellerRefusal::TemplateRefused));
        }
        let long =
            |bytes: usize| format!(r#"{{"d":{{"token":"{{}}"}},"x":"{}"}}"#, "a".repeat(bytes));
        let most = MAX_MESSAGE_BYTES - (long(0).len() - 2) - TOKEN.len();
        assert!(message(&template(&long(most)), MEMBER, TOKEN).is_ok());
        assert_eq!(
            message(&template(&long(most + 1)), MEMBER, TOKEN).err(),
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
    fn what_holds_no_token_passes_whole() {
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

    /// Its frames each come in a read of their own, and the last one brings
    /// the token's last byte: nothing of the token was passed on by then.
    #[test]
    fn a_token_cut_by_frames_is_held_back_whole() {
        // As long as a Discord bot's, and spelled as none is.
        let token = "a-token-as-long-as-a-bots-and-spelled-as-none-of-them-is-59";
        assert_eq!(token.len(), 59);
        let mask = Forms::of_credentials(&[token]);
        for cut in 1..token.len() {
            let (one, two) = token.as_bytes().split_at(cut);
            let mut guard = Guard::new(&mask);
            let head = [0x01, 8];
            let said = [&head[..], b"you are ", &[0x00, one.len() as u8], one].concat();
            // Of a message this short, nothing is passed on before its end.
            assert_eq!(guard.push(&said), Ok(head.to_vec()), "cut at {cut}");
            // What comes between waits in its order behind it.
            assert_eq!(guard.push(&frame(0x89, b"ping")), Ok(vec![]));
            let mut other = Guard::new(&mask);
            other.push(&said).unwrap();
            let rest = [frame(0x89, b"ping"), frame(0x80, b"!")].concat();
            let waited = [&said[head.len()..], &rest].concat();
            assert_eq!(other.push(&rest), Ok(waited), "cut at {cut}");
            assert_eq!(
                guard.push(&frame(0x80, two)),
                Err(TellerRefusal::CredentialEchoed),
                "cut at {cut}"
            );
        }
    }

    /// Whoever has the platform say what they choose guesses at the token's
    /// next byte, in a message that goes on behind the guess. However the
    /// message is read, as much of it is passed on for a right guess as for
    /// a wrong one: all that came but a set length of its end, and that once
    /// it has ended.
    #[test]
    fn how_much_of_a_message_is_passed_on_says_nothing_of_the_token() {
        use prima::mask::MIN_LAG_BYTES;
        let mask = Forms::of_credentials(&[TOKEN]);
        let before = vec![b'x'; 2 * MIN_LAG_BYTES];
        for known in 1..TOKEN.len() - 1 {
            let passed = [TOKEN.as_bytes()[known], b'?'].map(|guess| {
                let said = [&before[..], &TOKEN.as_bytes()[..known], &[guess]].concat();
                // The message is longer than what came of it.
                let mut wire = frame(0x81, &[&said[..], &[b'x'; 40][..]].concat());
                let rest = wire.split_off(wire.len() - 40);
                let mut guard = Guard::new(&mask);
                let first = guard.push(&wire).unwrap();
                assert_eq!(first, wire[..wire.len() - MIN_LAG_BYTES]);
                let then = guard.push(&rest).unwrap();
                assert_eq!([&first[..], &then].concat(), [&wire[..], &rest].concat());
                first.len()
            });
            assert_eq!(passed[0], passed[1], "{known} bytes of it known");
        }
    }

    /// A platform that never ends a message whose end could begin the token
    /// is not kept waiting for without end.
    #[test]
    fn what_waits_is_bounded() {
        let mask = Forms::of_credentials(&[TOKEN]);
        let mut guard = Guard::new(&mask);
        guard.push(&frame(0x01, &TOKEN.as_bytes()[..3])).unwrap();
        let pings = frame(0x89, &[0; 125]).repeat(100);
        let passed = (0..)
            .map(|_| guard.push(&pings))
            .take_while(|it| *it == Ok(vec![]));
        assert_eq!(passed.count(), MAX_WAITING / pings.len());
        assert_eq!(guard.push(&pings), Err(TellerRefusal::TooLarge));
    }

    /// Nor in how many parts it is: a frame of a byte waits as one byte,
    /// and is noted in many more.
    #[test]
    fn what_waits_is_bounded_in_its_parts_too() {
        let mask = Forms::of_credentials(&[TOKEN]);
        let mut guard = Guard::new(&mask);
        guard.push(&frame(0x01, &TOKEN.as_bytes()[..3])).unwrap();
        let ping = frame(0x89, &[0]);
        let passed = (0..MAX_RUNS)
            .map(|_| guard.push(&ping))
            .take_while(|it| *it == Ok(vec![]));
        // The message's head and its text, and two for each.
        assert_eq!(passed.count(), (MAX_RUNS - 2) / 2);
        assert!(guard.waiting.len() < MAX_WAITING / 8);
        // Parts that need not wait are as many as they come.
        let mut guard = Guard::new(&mask);
        let pings = ping.repeat(2 * MAX_RUNS);
        assert!(guard.push(&pings) == Ok(pings));
    }

    /// A message that goes on beginning the token, a byte at a time, takes no
    /// longer by the byte where the token is a thousand times longer: what
    /// waits is not gone through again.
    #[test]
    fn a_beginning_that_waits_costs_nothing_by_its_length() {
        const BYTES: usize = 50_000;
        let took = |bytes: usize| {
            let mask = Forms::of_credentials(&[&format!("{}b", "a".repeat(bytes))]);
            let mut guard = Guard::new(&mask);
            let message = frame(0x81, &[b'a'; BYTES]);
            let (head, said) = message.split_at(message.len() - BYTES);
            guard.push(head).unwrap();
            let began = Instant::now();
            let passed = said.chunks(1).map(|byte| guard.push(byte).unwrap().len());
            // All but the end of it, which its own last byte lets go of.
            assert_eq!(passed.sum::<usize>(), BYTES);
            began.elapsed()
        };
        // The least of some, since the machine has others to run.
        let least = |bytes| (0..5).map(|_| took(bytes)).min().unwrap();
        let (short, long) = (least(8), least(8_000));
        assert!(long < 20 * short, "{long:?} for {short:?}");
    }

    #[test]
    fn a_token_in_any_form_and_any_frames_ends_it() {
        let encoded = prima::b64::encode(TOKEN.as_bytes());
        // Its base64 without the padding, which begins the one with it: at a
        // message's end nothing more comes to say which of the two it is.
        let unpadded = encoded.trim_end_matches('=');
        assert_ne!(unpadded, encoded);
        let hex = prima::testkit::hex(TOKEN.as_bytes());
        for form in [TOKEN, encoded.as_str(), unpadded, hex.as_str()] {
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
