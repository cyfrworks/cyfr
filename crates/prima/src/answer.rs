// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How much one answer holds, by the bytes it is written in, and where what
//! is longer goes on.

use serde::Serialize;

use crate::refusal::{Class, Reason, Refusal};
use crate::{b64, json};

/// The most bytes of one result that a turn keeps and its brain is told.
pub const MAX_RESULT_BYTES: usize = 32 * 1024;
/// The most bytes of one answer to a turn, and of one to anybody else, which
/// one frame of their socket carries. What is said around what is listed or
/// read is well within what either leaves.
pub const TO_A_TURN: usize = MAX_RESULT_BYTES - 1024;
pub const TO_A_PERSON: usize = 240 * 1024;

/// The most bytes of one answer to a turn, or to anybody else.
pub const fn room(is_turn: bool) -> usize {
    if is_turn { TO_A_TURN } else { TO_A_PERSON }
}

/// Of a place where no piece or page begins.
pub const NO_PIECE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("piece_invalid"),
    "You can't read from there. Continue from the point the last piece gave.",
);

/// The bytes `value` is written in.
pub fn bytes(value: &(impl Serialize + ?Sized)) -> usize {
    json::text(value).map_or(usize::MAX, |text| text.len())
}

/// How many of `items` one answer lists: the first of them that are written in
/// `room` bytes together, at most `most`. The first is listed however long it
/// is, so that the next is reached.
pub fn listed(items: &[impl Serialize], most: usize, room: usize) -> usize {
    let mut left = room;
    let fits = |item: &&_| {
        // With the comma after it.
        let rest = left.checked_sub(bytes(item).saturating_add(1));
        left = rest.unwrap_or_default();
        rest.is_some()
    };
    let fitting = items.iter().take(most).take_while(fits);
    fitting.count().max(1).min(items.len())
}

/// As much of the beginning of `text` as is written in `room` bytes, without
/// the quotes around it.
pub fn begins(text: &str, room: usize) -> &str {
    let mut written = 0;
    let is_past = |c: char| {
        written += json::text_len(c.encode_utf8(&mut [0; 4])) - 2;
        written > room
    };
    text.find(is_past).map_or(text, |end| &text[..end])
}

/// A piece of something that is read a piece at a time.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Piece {
    Text(String),
    /// Of what is no text, in base64.
    Base64(String),
}

/// The longest piece of `bytes` that begins at `from` and is written in `room`
/// bytes, and where the next one begins. None begins past the end, nor within a
/// character of a text.
pub fn piece(
    bytes: &[u8],
    from: Option<u64>,
    room: usize,
) -> Result<(Piece, Option<u64>), Refusal> {
    let from = usize::try_from(from.unwrap_or_default()).map_err(|_| NO_PIECE)?;
    if from > 0 && from >= bytes.len() {
        return Err(NO_PIECE);
    }
    let (piece, end) = match std::str::from_utf8(bytes) {
        Ok(text) => {
            let held = begins(text.get(from..).ok_or(NO_PIECE)?, room);
            (Piece::Text(held.to_owned()), from + held.len())
        }
        Err(_) => {
            let end = bytes.len().min(from + room / 4 * 3);
            (Piece::Base64(b64::encode(&bytes[from..end])), end)
        }
    };
    Ok((piece, (end < bytes.len()).then_some(end as u64)))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Every piece after the one before, and the longest any is written in.
    fn read(bytes: &[u8], room: usize) -> (Vec<u8>, usize) {
        let (mut all, mut longest, mut from) = (Vec::new(), 0, None);
        loop {
            let (piece, next) = piece(bytes, from, room).unwrap();
            let text = match piece {
                Piece::Text(text) => {
                    all.extend(text.as_bytes());
                    text
                }
                Piece::Base64(text) => {
                    all.extend(b64::decode(&text).unwrap());
                    text
                }
            };
            longest = longest.max(json::text_len(&text) - 2);
            match next {
                Some(next) => from = Some(next),
                None => return (all, longest),
            }
        }
    }

    #[test]
    fn pieces_come_to_the_whole_and_each_is_written_in_the_room_there_is() {
        let room = 100;
        for whole in [
            b"plain ".repeat(90),
            "\"quoted\"\n".repeat(60).into_bytes(),
            "\u{1}".repeat(300).into_bytes(),
            "說明書".repeat(70).into_bytes(),
            (0..=255).collect(),
        ] {
            let (read, longest) = read(&whole, room);
            assert_eq!(read, whole);
            assert!((room - 6..=room).contains(&longest), "{longest}");
        }
        assert_eq!(read(b"", room), (Vec::new(), 0));
    }

    #[test]
    fn a_piece_begins_where_one_ended_and_nowhere_else() {
        let text = "é".repeat(10);
        for from in [1, 20, 21, u64::MAX] {
            let why = piece(text.as_bytes(), Some(from), 8).unwrap_err();
            assert_eq!(why.reason.as_str(), "piece_invalid", "{from}");
        }
        let (held, next) = piece(text.as_bytes(), Some(18), 8).unwrap();
        assert_eq!((held, next), (Piece::Text("é".to_owned()), None));
    }

    #[test]
    fn a_page_has_what_fits_and_always_one() {
        // Each is written in four bytes, with its comma in five.
        let items = ["ab"; 6];
        for (most, room, held) in [(9, 100, 6), (4, 100, 4), (9, 15, 3), (9, 14, 2), (9, 1, 1)] {
            assert_eq!(listed(&items, most, room), held, "{most} {room}");
        }
        assert_eq!(listed(&[""; 0], 9, 100), 0);
        // One that fits after one that does not is not listed before it.
        assert_eq!(listed(&["a", "much too long", "b"], 9, 10), 1);
    }
}
