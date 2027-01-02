// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How an answer hands out what is longer than one answer: a piece at a time,
//! each from where the one before ended.

use crate::answer::begins;
use crate::{Class, Reason, Refusal};

pub const NO_PIECE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("piece_invalid"),
    "You can't read from there. Continue from the point the last piece gave.",
);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Piece<'b> {
    Text(&'b str),
    Bytes(&'b [u8]),
}

/// The longest piece of `bytes` that begins at `from` and is written in `room`
/// bytes, and where the next one begins. What is a text as a whole is handed out
/// as one, and anything else is to be written in base64. However little room
/// there is, a piece has a character or three bytes, so that the next moves on.
pub fn piece(
    bytes: &[u8],
    from: Option<u64>,
    room: usize,
) -> Result<(Piece<'_>, Option<u64>), Refusal> {
    if let Ok(text) = std::str::from_utf8(bytes) {
        let (text, next) = of_text(text, from, room)?;
        return Ok((Piece::Text(text), next));
    }
    let (bytes, next) = of_bytes(bytes, from, (room / 4 * 3).max(3))?;
    Ok((Piece::Bytes(bytes), next))
}

/// The same of what is handed out as a text. No piece begins or ends within a
/// character.
pub fn of_text(text: &str, from: Option<u64>, room: usize) -> Result<(&str, Option<u64>), Refusal> {
    let from = begins_at(text.len(), from)?;
    let rest = text.get(from..).ok_or(NO_PIECE)?;
    let first = rest.chars().next().map_or(0, char::len_utf8);
    let held = &rest[..begins(rest, room).len().max(first)];
    Ok((held, next(from + held.len(), text.len())))
}

/// The same of what is handed out as bytes, whatever they are, `most` at a time.
pub fn of_bytes(
    bytes: &[u8],
    from: Option<u64>,
    most: usize,
) -> Result<(&[u8], Option<u64>), Refusal> {
    let from = begins_at(bytes.len(), from)?;
    let end = bytes.len().min(from.saturating_add(most));
    Ok((&bytes[from..end], next(end, bytes.len())))
}

/// Where a piece of `length` bytes begins. None begins past the end.
fn begins_at(length: usize, from: Option<u64>) -> Result<usize, Refusal> {
    let from = usize::try_from(from.unwrap_or_default()).map_err(|_| NO_PIECE)?;
    (from == 0 || from < length).then_some(from).ok_or(NO_PIECE)
}

fn next(end: usize, length: usize) -> Option<u64> {
    (end < length).then_some(end as u64)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::b64;
    use crate::json::text_len;

    const ROOM: usize = 100;

    /// Every piece of `bytes` together, each from where the one before ended,
    /// and the longest that any is written in.
    fn all(bytes: &[u8]) -> (Vec<u8>, usize) {
        let (mut whole, mut longest, mut from) = (Vec::new(), 0, None);
        loop {
            let (held, next) = piece(bytes, from, ROOM).unwrap();
            let written = match held {
                Piece::Text(text) => {
                    whole.extend(text.as_bytes());
                    text_len(text) - 2
                }
                Piece::Bytes(bytes) => {
                    whole.extend(bytes);
                    b64::encode(bytes).len()
                }
            };
            longest = longest.max(written);
            match next {
                Some(_) => from = next,
                None => return (whole, longest),
            }
        }
    }

    #[test]
    fn the_pieces_together_are_the_whole_and_each_is_written_in_the_room_there_is() {
        for whole in [
            b"plain ".repeat(90),
            "\"quoted\"\n".repeat(60).into_bytes(),
            "\u{1}".repeat(300).into_bytes(),
            "€".repeat(400).into_bytes(),
            (0..=255).collect(),
        ] {
            let (read, longest) = all(&whole);
            assert_eq!(read, whole);
            assert!((ROOM - 6..=ROOM).contains(&longest), "{longest}");
        }
        assert_eq!(all(b""), (Vec::new(), 0));
        assert_eq!(piece(&[b'a'; ROOM], None, ROOM).unwrap().1, None);
    }

    #[test]
    fn a_piece_moves_on_however_little_room_there_is() {
        for room in 0..8 {
            for whole in ["€\u{1}\"a".as_bytes(), b"\xff\xfe\xfd\xfc"] {
                let (mut read, mut from) = (0, None);
                while let (held, Some(next)) = piece(whole, from, room).unwrap() {
                    assert!(next > read, "{room} {held:?}");
                    (read, from) = (next, Some(next));
                }
            }
        }
    }

    #[test]
    fn no_piece_begins_past_the_end_or_within_a_character() {
        for from in [1, 2, 3, u64::MAX] {
            let refused = piece("€".as_bytes(), Some(from), ROOM);
            assert_eq!(refused, Err(NO_PIECE), "{from}");
        }
        for from in [2, u64::MAX] {
            let refused = piece(b"\xff\xfe", Some(from), ROOM);
            assert_eq!(refused, Err(NO_PIECE), "{from}");
        }
        assert_eq!(piece(b"", Some(1), ROOM), Err(NO_PIECE));
        let last = Ok((Piece::Text("b"), None));
        assert_eq!(piece(b"ab", Some(1), ROOM), last);
    }
}
