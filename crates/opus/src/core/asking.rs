// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a person is asked about something an operation of Opus is about to do
//! for them: under which number, and in whose name.

use prima::digest::Digest;
use prima::{Class, Reason, Refusal, ScopeId};

/// How often one turn, or one attempt of a run, may have done the same once
/// and ask for it again.
const AT_MOST: u64 = 100;

const TOO_OFTEN: Refusal = Refusal::new(
    Class::RateLimited,
    Reason::new("asked_too_often"),
    "This was asked for too often. Say it another way, or allow it for good.",
);

/// The manifest that names the Aqua of the person whose athanor is `own`:
/// each has the one, and what is allowed to it is known by this name.
pub(crate) fn aqua(own: ScopeId) -> Digest {
    Digest::of(own.to_string().as_bytes())
}

/// The number `question` is asked under: the same question is asked under
/// the same one for as long as its answer may be used. What was allowed once
/// is over once `is_used_up` says so of its number, and the same thing again
/// is another question. Whoever asks counts their own questions from 1, and
/// never as far as any of these.
pub(crate) fn number(
    question: Digest,
    is_used_up: impl Fn(u64) -> Result<bool, Refusal>,
) -> Result<u64, Refusal> {
    for before in 0..AT_MOST {
        let number = drawn(question, before);
        if !is_used_up(number)? {
            return Ok(number);
        }
    }
    Err(TOO_OFTEN)
}

/// The number of `question` once it was asked and done `before` times.
fn drawn(question: Digest, before: u64) -> u64 {
    let asked = Digest::of(format!("{question} {before}").as_bytes());
    let drawn = asked.as_bytes().iter().take(8);
    drawn.fold(0, |number, byte| number << 8 | u64::from(*byte)) >> 2 | 1 << 62
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;

    use prima::AthanorId;

    use super::*;

    /// A use of a tool, and an offer of files to those who read there at a
    /// revision: what each is asked under.
    fn questions() -> [Digest; 3] {
        let offer = Digest::of(b"an offer");
        let read_by = |revision: u64| Digest::of(format!("{offer} {revision}").as_bytes());
        [Digest::of(b"a use of a tool"), read_by(1), read_by(2)]
    }

    #[test]
    fn a_question_is_asked_under_one_number_until_its_yes_is_used_up() {
        let mut all = Vec::new();
        for question in questions() {
            let used = RefCell::new(Vec::new());
            let number = || number(question, |it| Ok(used.borrow().contains(&it)));
            for _ in 0..3 {
                let asked = number().unwrap();
                assert_eq!(number().unwrap(), asked, "the same question");
                // Past whatever a turn counts itself, and one a row holds.
                assert!((1 << 62..=i64::MAX as u64).contains(&asked));
                used.borrow_mut().push(asked);
            }
            all.extend(used.into_inner());
        }
        all.sort_unstable();
        all.dedup();
        assert_eq!(all.len(), 9, "no two are one question");
    }

    #[test]
    fn the_same_is_asked_so_often_and_no_more() {
        for question in questions() {
            let looked = RefCell::new(0);
            let refused = number(question, |_| {
                *looked.borrow_mut() += 1;
                Ok(true)
            });
            assert_eq!(refused, Err(TOO_OFTEN));
            assert_eq!(looked.into_inner(), AT_MOST);
        }
        // Whatever cannot be read is no question that was asked before.
        let unread = Refusal::new(Class::Unavailable, Reason::new("busy"), "Not now.");
        let of = number(questions()[0], |_| Err(unread.clone()));
        assert_eq!(of, Err(unread));
    }

    #[test]
    fn the_aqua_of_each_athanor_is_one_and_no_other_s() {
        let [one, other] = [1, 2].map(|n| ScopeId::Athanor(AthanorId::mint(1, [n; 10])));
        assert_eq!(aqua(one), aqua(one));
        assert_ne!(aqua(one), aqua(other));
    }
}
