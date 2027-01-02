// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How an answer hands out what is longer than one answer: a piece at a time,
//! each from where the one before ended.

use crate::{Class, Reason, Refusal};

/// The most bytes of a file, a log or a result one answer has: written as JSON,
/// no text of so many is longer than a frame of the kernel's socket.
pub const PIECE_BYTES: usize = 32 * 1024;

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

/// The piece of `bytes` that begins at `from`, and where the next one does. What
/// is a text as a whole is handed out as one.
pub fn piece(bytes: &[u8], from: Option<u64>) -> Result<(Piece<'_>, Option<u64>), Refusal> {
    if let Ok(text) = std::str::from_utf8(bytes) {
        let (text, next) = of_text(text, from)?;
        return Ok((Piece::Text(text), next));
    }
    let (bytes, next) = of_bytes(bytes, from)?;
    Ok((Piece::Bytes(bytes), next))
}

/// The same of what is handed out as a text. No piece begins or ends within a
/// character.
pub fn of_text(text: &str, from: Option<u64>) -> Result<(&str, Option<u64>), Refusal> {
    let (from, end) = span(text.len(), from)?;
    let end = text.floor_char_boundary(end);
    let held = text.get(from..end).ok_or(NO_PIECE)?;
    Ok((held, next(end, text.len())))
}

/// The same of what is handed out as bytes, whatever they are.
pub fn of_bytes(bytes: &[u8], from: Option<u64>) -> Result<(&[u8], Option<u64>), Refusal> {
    let (from, end) = span(bytes.len(), from)?;
    let held = bytes.get(from..end).ok_or(NO_PIECE)?;
    Ok((held, next(end, bytes.len())))
}

/// Where the piece that begins at `from` begins and ends in `length` bytes. None
/// begins past the end.
fn span(length: usize, from: Option<u64>) -> Result<(usize, usize), Refusal> {
    let from = usize::try_from(from.unwrap_or_default()).map_err(|_| NO_PIECE)?;
    if from > 0 && from >= length {
        return Err(NO_PIECE);
    }
    Ok((from, length.min(from.saturating_add(PIECE_BYTES))))
}

fn next(end: usize, length: usize) -> Option<u64> {
    (end < length).then_some(end as u64)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Every piece of `bytes`, each from where the one before ended.
    fn all(bytes: &[u8]) -> Vec<Piece<'_>> {
        let (mut from, mut pieces) = (None, Vec::new());
        loop {
            let (held, next) = piece(bytes, from).unwrap();
            pieces.push(held);
            match next {
                Some(_) => from = next,
                None => return pieces,
            }
        }
    }

    #[test]
    fn the_pieces_together_are_the_whole_and_no_character_is_cut() {
        // Three bytes each, which no piece ends with.
        let text = "€".repeat(PIECE_BYTES);
        let pieces = all(text.as_bytes());
        assert_eq!(pieces.len(), 4);
        let texts = pieces.iter().map(|it| match it {
            Piece::Text(text) => *text,
            Piece::Bytes(_) => panic!("a text that is handed out as bytes"),
        });
        assert_eq!(texts.collect::<String>(), text);

        let mut bytes = vec![b'a'; PIECE_BYTES + 1];
        bytes[PIECE_BYTES] = 0xff;
        let whole = [&bytes[..PIECE_BYTES], &bytes[PIECE_BYTES..]].map(Piece::Bytes);
        assert_eq!(all(&bytes), whole);
        assert_eq!(all(b""), [Piece::Text("")]);
        assert_eq!(all(&[b'a'; PIECE_BYTES]).len(), 1);
    }

    #[test]
    fn no_piece_begins_past_the_end_or_within_a_character() {
        for from in [1, 2, 3, u64::MAX] {
            assert_eq!(piece("€".as_bytes(), Some(from)), Err(NO_PIECE), "{from}");
        }
        for from in [2, u64::MAX] {
            assert_eq!(piece(b"\xff\xfe", Some(from)), Err(NO_PIECE), "{from}");
        }
        assert_eq!(piece(b"", Some(1)), Err(NO_PIECE));
        assert_eq!(piece(b"ab", Some(1)), Ok((Piece::Text("b"), None)));
    }
}
