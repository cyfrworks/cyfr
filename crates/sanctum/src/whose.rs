// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which home this is, as it shows every device on each connection
//! (`prima::device::whose`).
//!
//! The key a home is known by is its teller's, and never here. What is here is
//! a key drawn for this opening, which answers devices, and the teller's word
//! that it does. That word lasts a day, and the next is asked for within hours:
//! whoever took this key could answer for the home until the last one is over.

use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError};

use ed25519_dalek::SigningKey;
use prima::Refusal;
use prima::device::came::READS;
use prima::device::whose::{Answer, HomeKey, MOST_MS, Question, Statement, TOLERANCE_MS};

use crate::people::Signs;
use crate::{Core, entropy};

/// How long one word of the teller's is used before the next is asked for.
const ASKS_AFTER_MS: u64 = 6 * 60 * 60 * 1_000;
/// How long it is left in peace that did not answer, while its last word holds.
const ASKS_AGAIN_MS: u64 = 60 * 1_000;

/// The teller's word.
#[derive(Clone)]
pub(crate) struct Vouched {
    /// The key the home is known by.
    pub(crate) home_key: HomeKey,
    pub(crate) statement: Statement,
}

impl Vouched {
    /// How long it holds from `now` on. None for one that is over, and for one
    /// that ends further off than any is made for: this clock was put back since,
    /// and no device would take it once its own is right.
    fn left(&self, now: u64) -> Option<u64> {
        let left = self.statement.until().checked_sub(now)?;
        (left > 0 && left <= MOST_MS + TOLERANCE_MS).then_some(left)
    }
}

#[derive(Default)]
struct Held {
    vouched: Option<Vouched>,
    /// When the teller was last asked and did not answer.
    unanswered: Option<u64>,
}

impl Held {
    /// The word there is, where no other is to be asked for at `now`.
    fn good(&self, now: u64) -> Option<Vouched> {
        let vouched = self.vouched.as_ref()?;
        let left = vouched.left(now)?;
        let is_new = left > MOST_MS - ASKS_AFTER_MS;
        let is_waited_for = self
            .unanswered
            .is_some_and(|at| now.abs_diff(at) < ASKS_AGAIN_MS);
        (is_new || is_waited_for).then(|| vouched.clone())
    }
}

/// What this opening answers by.
#[derive(Default)]
pub(crate) struct Answering {
    /// Kept nowhere else, and gone with the opening.
    key: OnceLock<SigningKey>,
    held: Mutex<Held>,
    /// One asks the teller at a time, and the others take what it brings.
    asks: tokio::sync::Mutex<()>,
}

impl Answering {
    fn key(&self) -> Result<&SigningKey, Refusal> {
        if let Some(key) = self.key.get() {
            return Ok(key);
        }
        let mut drawn = entropy::bytes()?;
        let key = SigningKey::from_bytes(&drawn);
        drawn.fill(0);
        Ok(self.key.get_or_init(|| key))
    }

    fn held(&self) -> MutexGuard<'_, Held> {
        self.held.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

impl Core {
    /// The teller's word for the key that answers now.
    pub(crate) async fn vouched(&self) -> Result<Vouched, Refusal> {
        let answering = &self.answering;
        if let Some(good) = answering.held().good(self.store.now().0) {
            return Ok(good);
        }
        let _one = answering.asks.lock().await;
        let now = self.store.now().0;
        if let Some(good) = answering.held().good(now) {
            return Ok(good);
        }
        let key = answering.key()?.verifying_key().to_bytes();
        let (home, generation) = (self.store.home(), self.store.generation());
        let asked = self.custody.vouch(home, generation, key).await;
        let mut held = answering.held();
        match asked {
            Ok(vouched) => {
                *held = Held {
                    vouched: Some(vouched.clone()),
                    unanswered: None,
                };
                Ok(vouched)
            }
            Err(why) => {
                held.unanswered = Some(now);
                let last = held.vouched.clone();
                last.filter(|it| it.left(now).is_some()).ok_or(why)
            }
        }
    }
}

/// How the home shows which one it is, for whoever answers its devices.
pub struct Whose {
    core: Arc<Core>,
}

impl Whose {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// The key the home is known by, at every address and for life.
    pub async fn home_key(&self) -> Result<HomeKey, Refusal> {
        Ok(self.core.vouched().await?.home_key)
    }

    /// What the home answers `question`.
    pub async fn answer(&self, question: &Question) -> Result<Answer, Refusal> {
        let statement = self.core.vouched().await?.statement;
        let key = Signs(self.core.answering.key()?);
        Ok(question.answer(statement, READS, &key))
    }
}
