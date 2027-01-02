// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How much one answer holds, by the bytes it is written in.

use serde::Serialize;

use crate::json;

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

/// The bytes `value` is written in.
pub fn bytes(value: &(impl Serialize + ?Sized)) -> usize {
    json::text(value).map_or(usize::MAX, |text| text.len())
}

/// The first of `rows` that one answer lists, as many as are written in `room`
/// bytes together and `most` at most, and whether there are more. The first is
/// listed however long it is, so that the next is reached.
pub fn page<T: Serialize>(mut rows: Vec<T>, most: usize, room: usize) -> (Vec<T>, bool) {
    let mut left = room;
    let fits = |row: &&T| {
        // With the comma after it.
        let rest = left.checked_sub(bytes(row).saturating_add(1));
        left = rest.unwrap_or_default();
        rest.is_some()
    };
    let held = rows.iter().take(most).take_while(fits).count().max(1);
    let more = rows.len() > held;
    rows.truncate(held);
    (rows, more)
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_page_has_what_fits_and_always_one() {
        // Each is written in four bytes, with its comma in five.
        let items = ["ab"; 6];
        for (most, room, held) in [(9, 100, 6), (4, 100, 4), (9, 15, 3), (9, 14, 2), (9, 1, 1)] {
            let (rows, more) = page(items.to_vec(), most, room);
            assert_eq!((rows.len(), more), (held, held < 6), "{most} {room}");
        }
        assert_eq!(page(Vec::<&str>::new(), 9, 100), (vec![], false));
        // One that fits after one that does not is not listed before it.
        assert_eq!(
            page(vec!["a", "much too long", "b"], 9, 10),
            (vec!["a"], true)
        );
    }
}
