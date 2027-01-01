// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whose the other end of a connection is (`prima::device::whose`).
//!
//! Every connection to a home begins with that question, before anything else
//! is said there. Where the host knows the home's key, the network holds the
//! answer to it, and a connection that is another's never opens. Where it knows
//! none yet, as at an address that somebody typed, it holds the answer to what
//! needs no such key. The answer comes with the device's channel then (`Met`), and is held to the key that the home names as it
//! lets the device in.

use prima::device::came::Came;
use prima::device::whose::{Answer, HomeKey, NotIts, Question};

use crate::curves::Curves;

/// What a home answered that the host knows no key of yet.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Shown {
    pub question: Question,
    pub answer: Answer,
    /// When that was, by the device's clock.
    pub at: u64,
}

impl Shown {
    /// Whether the home whose lasting key is `key` answered so.
    pub fn is_of(&self, key: &HomeKey) -> Result<(), NotIts> {
        self.answer.is_of(key, &self.question, self.at, &Curves)
    }

    /// Whether it answers the question at all, whichever home that is. Nothing is
    /// said to whoever does not.
    pub fn is_one(&self) -> Result<(), NotIts> {
        self.answer.is_to(&self.question, self.at, &Curves)
    }
}

/// How a connection that is open was come by, and what was shown on it where
/// that is still to be held to a key.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Met {
    pub came: Came,
    pub shown: Option<Shown>,
}
