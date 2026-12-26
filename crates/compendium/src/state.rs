// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The rules of what a frame keeps: how a key is written, how much there may
//! be, and which of two who write the same key at once is told of the other.

use prima::digest::Digest;
use prima::json::{self, Value, object};
use prima::{Class, Reason, Refusal, Revision, ScopeId};

/// The most bytes one value spans, as compact JSON.
const MAX_VALUE_BYTES: usize = 3_072;
/// The most one binding keeps.
const MAX_KEYS: u64 = 256;
const MAX_BYTES: u64 = 256 * 1024;
/// How many keys that were removed are remembered, for a reader that was
/// away.
pub(crate) const REMEMBERED: i64 = 256;

const KEY_INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("state_key_invalid"),
    "That is not a key a page can keep something under.",
);
const TOO_BIG: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("state_value_too_big"),
    "The value is too big for a page to keep.",
);
const FULL: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("state_full"),
    "This page keeps as much as it can.",
);

/// A key of a frame's state: 1 to 128 of `A-Za-z0-9_.:/-`.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct StateKey(String);

impl StateKey {
    pub fn parse(text: &str) -> Result<Self, Refusal> {
        let one =
            |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b':' | b'/' | b'-');
        ((1..=128).contains(&text.len()) && text.bytes().all(one))
            .then(|| Self(text.to_owned()))
            .ok_or(KEY_INVALID)
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// A value as it is kept, or none for `null`, which removes the key.
pub(crate) fn written(value: &Value) -> Result<Option<String>, Refusal> {
    if *value == Value::Null {
        return Ok(None);
    }
    let text = json::write(value);
    (text.len() <= MAX_VALUE_BYTES)
        .then_some(Some(text))
        .ok_or(TOO_BIG)
}

/// What a write at `at` comes to where the key stands at `stands` with
/// `held`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Met {
    Writes,
    /// It is the write that was made last, asked again.
    Repeats,
    /// Somebody wrote the key since it was read.
    Conflicts,
}

pub(crate) fn met(stands: Revision, held: Option<&str>, value: Option<&str>, at: Revision) -> Met {
    if stands == at {
        Met::Writes
    } else if stands > at && held == value {
        Met::Repeats
    } else {
        Met::Conflicts
    }
}

/// Fails when a binding that keeps `keys` others of `bytes` has no room for
/// `key` with `value`.
pub(crate) fn room(
    keys: u64,
    bytes: u64,
    key: &StateKey,
    value: Option<&str>,
) -> Result<(), Refusal> {
    let Some(value) = value else { return Ok(()) };
    let more = (key.0.len() + value.len()) as u64;
    (keys < MAX_KEYS && bytes + more <= MAX_BYTES)
        .then_some(())
        .ok_or(FULL)
}

/// Of one write into a shared thread's state, whole. A run or a turn says it
/// writes exactly this (`sanctum::Said`), and what it was cleared for is
/// written and nothing else.
pub fn digest(
    thread: ScopeId,
    key: &StateKey,
    value: &Value,
    at: Revision,
) -> Result<Digest, Refusal> {
    let write = object([
        ("what", "frame.state".into()),
        ("thread", thread.to_string().as_str().into()),
        ("key", key.as_str().into()),
        ("value", value.clone()),
        ("at", at.0.into()),
    ]);
    // A number no reader has exactly is kept by none.
    Digest::of_json(&write).map_err(|_| TOO_BIG)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_key_is_one_a_page_can_name() {
        for good in ["draft", "card:3/title", "A_b.c-9", &"k".repeat(128)] {
            assert_eq!(StateKey::parse(good).unwrap().as_str(), good);
        }
        for bad in ["", "two words", "é", "a\n", "a%2e", &"k".repeat(129)] {
            assert_eq!(StateKey::parse(bad), Err(KEY_INVALID));
        }
    }

    #[test]
    fn of_two_who_write_one_key_the_second_is_told_of_the_first() {
        let met = |stands, held, value, at| met(Revision(stands), held, value, Revision(at));
        assert_eq!(met(0, None, Some("1"), 0), Met::Writes);
        assert_eq!(met(4, Some("1"), Some("2"), 4), Met::Writes);
        assert_eq!(met(4, Some("1"), Some("2"), 3), Met::Conflicts);
        // The same write again, whose answer was lost, and so is a removal.
        assert_eq!(met(4, Some("2"), Some("2"), 3), Met::Repeats);
        assert_eq!(met(4, None, None, 3), Met::Repeats);
        // A revision nobody has read yet.
        assert_eq!(met(4, Some("2"), Some("2"), 5), Met::Conflicts);
    }

    #[test]
    fn a_binding_keeps_so_much_and_no_more() {
        let key = StateKey::parse("k").unwrap();
        assert_eq!(room(MAX_KEYS - 1, 0, &key, Some("1")), Ok(()));
        assert_eq!(room(MAX_KEYS, 0, &key, Some("1")), Err(FULL));
        assert_eq!(room(1, MAX_BYTES - 1, &key, Some("1")), Err(FULL));
        // There is always room for less.
        assert_eq!(room(MAX_KEYS, MAX_BYTES, &key, None), Ok(()));
        let long = |bytes: usize| written(&Value::Text("x".repeat(bytes)));
        assert!(long(MAX_VALUE_BYTES - 2).is_ok());
        assert_eq!(long(MAX_VALUE_BYTES - 1), Err(TOO_BIG));
        assert_eq!(written(&Value::Null), Ok(None));
    }

    #[test]
    fn a_write_is_told_from_every_other() {
        let thread = ScopeId::Shared(prima::SharedThreadId::mint(1, [1; 10]));
        let other = ScopeId::Shared(prima::SharedThreadId::mint(1, [2; 10]));
        let key = |text| StateKey::parse(text).unwrap();
        let (one, two) = (Value::from(1_u64), Value::from(2_u64));
        let writes = [
            digest(thread, &key("a"), &one, Revision(1)),
            digest(other, &key("a"), &one, Revision(1)),
            digest(thread, &key("b"), &one, Revision(1)),
            digest(thread, &key("a"), &two, Revision(1)),
            digest(thread, &key("a"), &one, Revision(2)),
        ];
        let told: std::collections::BTreeSet<_> = writes
            .into_iter()
            .map(|it| it.unwrap().to_string())
            .collect();
        assert_eq!(told.len(), 5);
    }
}
