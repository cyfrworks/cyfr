// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The brains that wait for their thread's next turn. Each is listened to
//! meanwhile, by whoever speaks for the home's programs: it may begin
//! something by itself, or end, and one that nobody goes on with is ended in
//! its time.

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::future::poll_fn;
use std::sync::{Arc, Mutex};
use std::task::Poll;

use prima::task::{BoxFuture, Canceller, Token};
use prima::{PersonId, RunId, ThreadId};
use tokio::sync::Notify;
use tokio::time::Instant;

use super::mind::{Came, Mind};
use crate::Opus;
use crate::core::session::Over;
use crate::locus::brain::event::Event;
use crate::programs::held::lock;

/// A brain that began something by itself while it rested.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BrainWoke {
    pub person: PersonId,
    /// Its program, as its person calls it.
    pub program: String,
    pub thread: ThreadId,
}

/// One brain that rests.
struct Rest {
    /// Its session, and what the program calls the one it has there.
    id: RunId,
    named: Option<String>,
    /// None once somebody has it.
    mind: tokio::sync::Mutex<Option<Mind>>,
    since: Instant,
    /// Cancelled when somebody goes on with it.
    takes: Canceller,
    taken: Token,
}

/// What the service knows a program by, and the thread its brain is of.
type Key = (String, ThreadId);

/// All of them.
#[derive(Default)]
pub(in crate::programs) struct Rests {
    all: Mutex<BTreeMap<Key, Arc<Rest>>>,
    /// Told whenever there is another,
    more: Notify,
    /// and whenever one wakes.
    is_awake: Notify,
    woken: Mutex<VecDeque<BrainWoke>>,
}

impl Rests {
    pub(super) fn keeps(&self, mind: Mind) {
        let key = (mind.live.server.clone(), mind.thread);
        if mind.has_woken() {
            self.wakes(&mind);
        }
        let (takes, taken) = Token::new();
        let rest = Arc::new(Rest {
            id: mind.live.id,
            named: mind.start.goes_on.as_ref().map(|it| it.name.clone()),
            mind: tokio::sync::Mutex::new(Some(mind)),
            since: Instant::now(),
            takes,
            taken,
        });
        // One of the same thread that is there still is let go of, and ends.
        drop(lock(&self.all).insert(key, rest));
        self.looks_again();
    }

    /// Has it be told that `mind` woke.
    fn wakes(&self, mind: &Mind) {
        lock(&self.woken).push_back(BrainWoke {
            person: mind.live.person,
            program: mind.start.program.clone(),
            thread: mind.thread,
        });
        self.is_awake.notify_one();
    }

    /// That of the thread `thread`, for whoever goes on with it.
    pub(super) async fn takes(&self, server: &str, thread: ThreadId) -> Option<Mind> {
        let rest = lock(&self.all).remove(&(server.to_owned(), thread))?;
        rest.takes.cancel();
        rest.mind.lock().await.take()
    }

    /// That of the program `server` which has rested the longest.
    pub(super) async fn longest(&self, server: &str) -> Option<Mind> {
        let thread = {
            let all = lock(&self.all);
            let its = all.iter().filter(|((of, _), _)| of == server);
            its.min_by_key(|(_, rest)| rest.since)?.0.1
        };
        self.takes(server, thread).await
    }

    /// The sessions of the program `server` that rest.
    pub(in crate::programs) fn of(&self, server: &str) -> BTreeSet<RunId> {
        let all = lock(&self.all);
        let its = all.iter().filter(|((of, _), _)| of == server);
        its.map(|(_, rest)| rest.id).collect()
    }

    /// Ends those of the program `server` that rest: every one, or that on
    /// its session `named`.
    pub(super) async fn clears(&self, opus: &Opus, server: &str, named: Option<&str>) {
        let threads: Vec<_> = {
            let all = lock(&self.all);
            let its = all.iter().filter(|((of, _), rest)| {
                of == server && (named.is_none() || rest.named.as_deref() == named)
            });
            its.map(|((_, thread), _)| *thread).collect()
        };
        for thread in threads {
            if let Some(mind) = self.takes(server, thread).await {
                mind.ends(opus, Over::CLOSED).await;
            }
        }
    }

    pub(super) async fn woke(&self) -> BrainWoke {
        loop {
            if let Some(woke) = lock(&self.woken).pop_front() {
                return woke;
            }
            self.is_awake.notified().await;
        }
    }

    /// Has whoever listens look again at which there are.
    pub(in crate::programs) fn looks_again(&self) {
        self.more.notify_one();
    }

    /// Listens to each that rests, for as long as this opening of the home
    /// speaks for its programs.
    pub(in crate::programs) async fn listens(&self, opus: &Opus) {
        while !opus.held.is_over() {
            let resting: Vec<_> = {
                let all = lock(&self.all);
                all.iter()
                    .map(|(of, it)| (of.clone(), it.clone()))
                    .collect()
            };
            let each = resting.into_iter();
            let mut each: Vec<BoxFuture<'_, ()>> = each
                .map(|(key, rest)| Box::pin(self.hears(opus, key, rest)) as BoxFuture<'_, ()>)
                .collect();
            // Whoever is stopped here loses nothing, and all begin anew once
            // one is done.
            let any = poll_fn(|cx| {
                let is_done = |it: &mut BoxFuture<'_, ()>| it.as_mut().poll(cx).is_ready();
                if each.iter_mut().any(is_done) {
                    Poll::Ready(())
                } else {
                    Poll::Pending
                }
            });
            tokio::select! {
                () = self.more.notified() => {}
                () = any => {}
            }
        }
    }

    /// Hears one until somebody goes on with it or it is over.
    async fn hears(&self, opus: &Opus, key: Key, rest: Arc<Rest>) {
        let is_it = |it: &Arc<Rest>| Arc::ptr_eq(it, &rest);
        let heard = async {
            let mut mind = rest.mind.lock().await;
            let Some(mind) = mind.as_mut() else {
                return;
            };
            loop {
                match mind.hears(opus).await {
                    Came::Event(event) => {
                        let is_woken = matches!(event, Event::Woke);
                        mind.keeps(opus, event).await;
                        if is_woken {
                            self.wakes(mind);
                        }
                    }
                    Came::Answered(..) => {}
                    Came::Over => return,
                }
            }
        };
        tokio::select! {
            biased;
            () = rest.taken.cancelled() => {}
            () = heard => {
                let mut all = lock(&self.all);
                if all.get(&key).is_some_and(is_it) {
                    all.remove(&key);
                }
            }
        }
    }
}
