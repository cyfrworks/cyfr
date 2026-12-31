// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use prima::task::BoxFuture;
use prima::{Class, Reason, Refusal};
use tokio::sync::oneshot::{Receiver, Sender, channel};

use crate::ANSWER_TOO_LARGE;
use crate::custody::Attached;
use crate::outward::{CUT, OutwardHttp, Unattached};
use crate::source::{Items, Source};

/// What one request is answered: a status, its headers, its body in pieces,
/// and whether that breaks off behind them.
type Answer = (u16, Vec<(String, String)>, Vec<Vec<u8>>, bool);

/// What becomes of one request.
enum Came {
    At(Result<Answer, Refusal>),
    /// It is answered once a test lets it be.
    Once(Receiver<()>, Answer),
    Never,
}

#[derive(Default)]
struct Script {
    answers: VecDeque<Came>,
    sent: Vec<Unattached>,
}

/// Whoever is outside a test's home and is asked with no credential. Each
/// request takes the next answer there is, and reaches nobody once there is
/// none. Clones are the same.
#[derive(Clone, Default)]
pub struct Outside(Arc<Mutex<Script>>);

/// The pieces of a body that are still to come, how much more of one is read,
/// and whether it breaks off behind them.
struct Pieces {
    to_come: VecDeque<Vec<u8>>,
    left: u64,
    breaks_off: bool,
}

impl Items<Result<Vec<u8>, Refusal>> for Pieces {
    fn next(&mut self) -> BoxFuture<'_, Option<Result<Vec<u8>, Refusal>>> {
        let next = match self.to_come.pop_front() {
            None => std::mem::take(&mut self.breaks_off).then_some(Err(CUT)),
            Some(piece) => Some(match self.left.checked_sub(piece.len() as u64) {
                None => {
                    self.to_come.clear();
                    self.breaks_off = false;
                    Err(ANSWER_TOO_LARGE)
                }
                Some(left) => {
                    self.left = left;
                    Ok(piece)
                }
            }),
        };
        Box::pin(std::future::ready(next))
    }
}

const NOBODY: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("outside_unreachable"),
    "Nobody is there.",
);

impl Outside {
    fn script(&self) -> MutexGuard<'_, Script> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The next request is answered so.
    pub fn answers(&self, status: u16, headers: Vec<(String, String)>, body: Vec<Vec<u8>>) {
        let answer = Ok((status, headers, body, false));
        self.script().answers.push_back(Came::At(answer));
    }

    /// The next request is answered with `body` and no end of it.
    pub fn breaks_off(&self, status: u16, body: Vec<Vec<u8>>) {
        let answer = Ok((status, Vec::new(), body, true));
        self.script().answers.push_back(Came::At(answer));
    }

    /// The next request is answered so once that is told.
    pub fn answers_once(&self, status: u16, headers: Vec<(String, String)>) -> Sender<()> {
        self.answers_once_with(status, headers, Vec::new())
    }

    /// The same, with a body behind the answer.
    pub fn answers_once_with(
        &self,
        status: u16,
        headers: Vec<(String, String)>,
        body: Vec<Vec<u8>>,
    ) -> Sender<()> {
        let (tells, comes) = channel();
        let answer = (status, headers, body, false);
        self.script().answers.push_back(Came::Once(comes, answer));
        tells
    }

    /// The next request comes to `why`.
    pub fn refuses(&self, why: Refusal) {
        self.script().answers.push_back(Came::At(Err(why)));
    }

    /// The next request is on its way for as long as it is waited for.
    pub fn keeps_silent(&self) {
        self.script().answers.push_back(Came::Never);
    }

    /// Every request that left so far, in order.
    pub fn sent(&self) -> Vec<Unattached> {
        self.script().sent.clone()
    }
}

impl OutwardHttp for Outside {
    fn send(&self, request: Unattached) -> BoxFuture<'_, Result<Attached, Refusal>> {
        let left = request.limits.response_bytes;
        let answer = {
            let mut script = self.script();
            script.sent.push(request);
            script.answers.pop_front().unwrap_or(Came::At(Err(NOBODY)))
        };
        Box::pin(async move {
            let answer = match answer {
                Came::At(answer) => answer,
                Came::Once(comes, answer) => {
                    comes.await.map_err(|_| NOBODY)?;
                    Ok(answer)
                }
                Came::Never => std::future::pending().await,
            };
            let (status, headers, pieces, breaks_off) = answer?;
            Ok(Attached {
                status,
                headers,
                body: Source::new(Pieces {
                    to_come: pieces.into(),
                    left,
                    breaks_off,
                }),
            })
        })
    }
}
