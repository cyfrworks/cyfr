// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the ids and the texts of the wire's messages are.

use prima::json::{self, Members, Unreadable, Value};
use prima::mask::MASK;

use super::{
    MAX_DETAIL_BYTES, MAX_ID_BYTES, MAX_LINE_BYTES, MAX_LINE_VALUES, MAX_QUESTION_BYTES, Unread,
};
use crate::locus::members::{Taken, Typed, texts};

/// The most bytes of a program's version.
pub(crate) const MAX_VERSION_BYTES: usize = 64;
/// The most bytes of a plan's name.
const MAX_PLAN_BYTES: usize = 32;

texts! {
    /// An id either side chose. The driver's can be any words of its
    /// program's, a newline among them.
    Id: |text| (1..=MAX_ID_BYTES).contains(&text.len());

    /// What one run of a program's own tool does or changed.
    Detail: |text| written(text) <= MAX_DETAIL_BYTES;

    /// A program's words for its person, in a question.
    Text: |text| written(text) <= MAX_QUESTION_BYTES;

    /// An account's plan. No email and no address is spelled so.
    Plan: |text| {
        let is_letter = |byte: u8| byte.is_ascii_alphanumeric() || b" _-".contains(&byte);
        (1..=MAX_PLAN_BYTES).contains(&text.len()) && text.bytes().all(is_letter)
    };
}

/// How long `text` was at the least as its driver wrote it. A credential in it
/// is masked on the way here, which makes a short one longer.
fn written(text: &str) -> usize {
    text.len() - text.matches(MASK).count() * (MASK.len() - 1)
}

/// What a driver says its program's version is: the program's word, which
/// tells a person something and proves nothing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Version(Id);

impl Version {
    /// The version, where the word is one. No other word of it is shown or
    /// kept, since it could be anything.
    pub(crate) fn number(&self) -> Option<&str> {
        program_version(self.0.as_str())
    }
}

impl Typed for Version {
    fn read(value: Value) -> Option<Self> {
        Id::read(value).map(Self)
    }

    fn write(&self) -> Value {
        self.0.write()
    }
}

/// `word`, where it is a program's version: three dotted numbers, then
/// letters, digits, `.`, `+` and `-` alone, so that no address and no
/// credential is one.
pub(crate) fn program_version(word: &str) -> Option<&str> {
    let mut rest = word;
    for dotted in [true, true, false] {
        let digits = rest.bytes().take_while(u8::is_ascii_digit).count();
        rest = rest.get(digits..).filter(|_| digits > 0)?;
        rest = if dotted {
            rest.strip_prefix('.')?
        } else {
            rest
        };
    }
    let follows = |byte: u8| byte.is_ascii_alphanumeric() || b".+-".contains(&byte);
    (word.len() <= MAX_VERSION_BYTES && rest.bytes().all(follows)).then_some(word)
}

/// The message a line spells: its name, and its members beside it.
pub(super) fn message(line: &[u8]) -> Result<(String, Taken), Unread> {
    if line.len() > MAX_LINE_BYTES {
        return Err(Unread::TooLarge);
    }
    let read = match json::read_within(line, MAX_LINE_VALUES) {
        Err(Unreadable::TooMany | Unreadable::TooDeep) => return Err(Unread::TooLarge),
        read => read.ok().and_then(Members::read),
    };
    let mut members = read.map(Taken::of).ok_or(Unread::Unreadable)?;
    let name = members.take("t").ok_or(Unread::Unreadable)?;
    Ok((name, members))
}
