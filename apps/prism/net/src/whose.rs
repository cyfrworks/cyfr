// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whose the other end of a connection is: the question that each connection to
//! a home begins with (`prism_host::whose`). Nothing else goes over one before
//! it is answered, and nothing at all over one that is another's.

use std::sync::Mutex;

use prism_host::by_link::ByLink;
use prism_host::outside::{Clock as _, Draw, SystemClock, SystemDraw};
use prism_host::prima::device::came::{READS, TooOld, spoken};
use prism_host::prima::device::whose::{Answer, HomeKey, Question};
use prism_host::prima::identity::grammar::Home;
use prism_host::prima::json;
use prism_host::prima::link::PeerKey;
use prism_host::whose::{Met, Shown};

use crate::dial::Unmet;
use crate::http::held;

/// Which home is gone to, and by which tunnel key where that is by its link.
pub(crate) struct Whose {
    home: Home,
    peer: Option<PeerKey>,
    /// The key that it is known by, once that is known.
    key: Mutex<Option<HomeKey>>,
}

impl Whose {
    pub(crate) fn of(home: &Home, by: Option<&ByLink>) -> Self {
        Self {
            home: home.clone(),
            peer: by.map(|by| by.own),
            key: Mutex::default(),
        }
    }

    /// The home is known by `key`. Whether it was not known by that before.
    pub(crate) fn knows(&self, key: HomeKey) -> bool {
        held(&self.key).replace(key) != Some(key)
    }

    /// The question for one connection, and for no other.
    pub(crate) fn question(&self) -> Option<Question> {
        let nonce = (&SystemDraw as &dyn Draw).bytes();
        Question::new(self.home.clone(), self.peer, nonce, READS)
    }

    /// Holds what was answered to the home's key. Where none is known yet the
    /// host does so once the home names it, and it is held to all else here.
    pub(crate) fn holds(&self, question: Question, answer: &[u8]) -> Result<Met, Unmet> {
        let answer = json::read(answer).ok();
        let answer = answer.and_then(|it| Answer::read(&it).ok());
        let answer = answer.ok_or(Unmet::NoHome)?;
        let (came, reads) = (*question.came(), answer.reads());
        let shown = Shown {
            question,
            answer,
            at: SystemClock::start().now().wall,
        };
        let known = *held(&self.key);
        let held = known.map_or_else(|| shown.is_one(), |key| shown.is_of(&key));
        held.map_err(|_| Unmet::Another)?;
        spoken(reads).map_err(|TooOld| Unmet::TooOld)?;
        Ok(Met {
            came,
            shown: known.is_none().then_some(shown),
        })
    }
}
