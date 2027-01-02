// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the home asked to have signed with a passkey, and what waits for its
//! answer still: who signs in at a browser, and whose a device is that is not let
//! in.
//!
//! It is this opening's own memory. An answer is held to the question it answers,
//! which is good for its time and once. A device has one question, the last it asked
//! for. None lets anybody in by a key that the home has learned since was taken off
//! its account, also where the account lists that key again: whoever had it may have
//! had it sign before.

use std::sync::{Mutex, MutexGuard, PoisonError};

use prima::digest::Digest;
use prima::identity::sign_in::{CHALLENGE_BYTES, LIFETIME_MS, Purpose, Request};
use prima::secret::eq_ct;

use crate::clock::holds;

/// The most that wait at once. The oldest gives way to the next.
const MOST: usize = 1_024;

#[derive(Default)]
pub(crate) struct Questions(Mutex<Open>);

#[derive(Default)]
struct Open {
    /// The number of the last that was asked.
    last: u64,
    asked: Vec<Question>,
    gone: Vec<Gone>,
}

/// One that the home asked.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Question {
    nth: u64,
    pub(crate) request: Request,
    /// Whoever was asked says that the computer they are at isn't theirs.
    pub(crate) borrowed: bool,
}

impl Question {
    fn is_open(&self, now: u64) -> bool {
        holds(now, self.request.expires_at, LIFETIME_MS)
    }
}

/// What the home learned is gone.
struct Gone {
    account: String,
    /// The key that was taken off the account. None where whoever it is of was let in
    /// no more.
    kid: Option<Digest>,
    /// The number of the last question that was asked before.
    after: u64,
}

impl Questions {
    fn open(&self) -> MutexGuard<'_, Open> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Keeps `request` at `now`, in the place of any other of the same device, and
    /// whether it was asked at a `borrowed` computer.
    pub(crate) fn asks(&self, request: Request, borrowed: bool, now: u64) {
        let of = |request: &Request| match &request.purpose {
            Purpose::LetIn { kid, .. } => Some(*kid),
            Purpose::SignIn | Purpose::Confirm { .. } => None,
        };
        let device = of(&request);
        let mut open = self.open();
        open.asked
            .retain(|it| it.is_open(now) && (device.is_none() || of(&it.request) != device));
        if open.asked.len() >= MOST {
            open.asked.remove(0);
        }
        let Open { asked, gone, .. } = &mut *open;
        let oldest = asked.first().map(|it| it.nth);
        gone.retain(|it| oldest.is_some_and(|oldest| oldest <= it.after));
        open.last += 1;
        let nth = open.last;
        open.asked.push(Question {
            nth,
            request,
            borrowed,
        });
    }

    /// What `challenge` answers at `now`, which waits on until it is taken. What is over by
    /// then is so for good, though the clock is put back.
    pub(crate) fn asked(&self, challenge: &[u8; CHALLENGE_BYTES], now: u64) -> Option<Question> {
        let mut open = self.open();
        open.asked.retain(|it| it.is_open(now));
        // Every one is compared, so that how long it takes says nothing of
        // which one it was.
        let mut found = None;
        for it in &open.asked {
            if eq_ct(challenge, &it.request.challenge) {
                found = Some(it.clone());
            }
        }
        found
    }

    /// Hears that `keys` were taken off `account`, also where it lists some again.
    pub(crate) fn hears_gone(&self, account: &str, keys: &[Digest]) {
        for kid in keys {
            self.hears(account, Some(*kid));
        }
    }

    /// Hears that whoever `account` is of is let in no more.
    pub(crate) fn hears_left(&self, account: &str) {
        self.hears(account, None);
    }

    fn hears(&self, account: &str, kid: Option<Digest>) {
        let mut open = self.open();
        // It is of what was asked before it alone.
        if !open.asked.is_empty() {
            let after = open.last;
            open.gone.push(Gone {
                account: account.to_owned(),
                kid,
                after,
            });
        }
    }

    /// `question` waits no more: what came for it was no answer.
    pub(crate) fn forgets(&self, question: &Question) {
        self.open().asked.retain(|it| it != question);
    }

    /// Takes `question`, which waits no more from then on, for the key `kid` of
    /// `account`, and says whether its answer counts: it waited still, and the home
    /// has not learned since it was asked that the key was taken off.
    pub(crate) fn takes(&self, question: &Question, account: &str, kid: &Digest) -> bool {
        let mut open = self.open();
        let all = open.asked.len();
        open.asked.retain(|it| it != question);
        let is_outdated = open.gone.iter().any(|it| {
            question.nth <= it.after
                && it.account == account
                && it.kid.is_none_or(|gone| gone == *kid)
        });
        open.asked.len() < all && !is_outdated
    }
}

#[cfg(test)]
mod tests {
    use prima::identity::grammar::Home;

    use super::*;

    fn request(n: u16, device: Option<u8>) -> Request {
        let mut challenge = [0; CHALLENGE_BYTES];
        challenge[..2].copy_from_slice(&n.to_be_bytes());
        let purpose = match device {
            Some(of) => Purpose::LetIn {
                kid: Digest::of(&[of]),
                attempt: [0; CHALLENGE_BYTES],
                removed: false,
            },
            None => Purpose::SignIn,
        };
        Request {
            audience: Home::parse("https://alice.example").unwrap(),
            challenge,
            expires_at: 100,
            return_to: None,
            purpose,
        }
    }

    fn of(questions: &Questions, n: u16) -> Option<Question> {
        questions.asked(&request(n, None).challenge, 1)
    }

    /// A device has the last that it asked for, and nobody else's goes with it.
    #[test]
    fn a_device_has_one_question_and_a_browser_as_many_as_it_asked() {
        let questions = Questions::default();
        for (n, device) in [
            (1, None),
            (2, Some(1)),
            (3, Some(2)),
            (4, None),
            (5, Some(1)),
        ] {
            questions.asks(request(n, device), false, 1);
        }
        let open: Vec<_> = (1..=5).filter(|n| of(&questions, *n).is_some()).collect();
        assert_eq!(open, [1, 3, 4, 5]);
        assert_eq!(questions.asked(&request(1, None).challenge, 100), None);
    }

    #[test]
    fn the_oldest_gives_way_where_too_many_wait() {
        let questions = Questions::default();
        let most = u16::try_from(MOST).unwrap();
        for n in 0..=most {
            questions.asks(request(n, None), false, 1);
        }
        assert_eq!(of(&questions, 0), None);
        assert!(of(&questions, 1).is_some() && of(&questions, most).is_some());
    }

    /// Each counts once, and none that was asked before its key was taken off. What
    /// is learned is forgotten once nothing waits that was asked before it.
    #[test]
    fn an_answer_counts_once_and_not_by_a_key_that_is_gone_since() {
        let questions = Questions::default();
        let [gone, other] = [b"gone", b"here"].map(|it| Digest::of(it));
        questions.asks(request(1, None), false, 1);
        let first = of(&questions, 1).unwrap();
        assert!(questions.takes(&first, "ada", &gone));
        assert!(!questions.takes(&first, "ada", &gone));

        for (kid, by, account, counts) in [
            (Some(gone), gone, "ada", false),
            (Some(gone), other, "ada", true),
            (Some(gone), gone, "bea", true),
            (None, other, "ada", false),
        ] {
            questions.asks(request(2, None), false, 1);
            let before = of(&questions, 2).unwrap();
            match kid {
                Some(kid) => questions.hears_gone("ada", &[kid]),
                None => questions.hears_left("ada"),
            }
            questions.asks(request(3, None), false, 1);
            let after = of(&questions, 3).unwrap();
            assert!(questions.takes(&after, "ada", &by));
            assert_eq!(questions.takes(&before, account, &by), counts);
            questions.asks(request(4, None), false, 1);
            assert_eq!(questions.open().gone.len(), 0);
            let last = of(&questions, 4).unwrap();
            assert!(questions.takes(&last, "ada", &by));
        }
    }
}
