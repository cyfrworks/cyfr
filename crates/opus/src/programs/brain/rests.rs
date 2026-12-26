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
use crate::places::Rested;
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
    /// Whose it is, and whether it has a place at the teller: whatever is
    /// given a credential has one while it is read.
    person: PersonId,
    is_masked: bool,
    /// None once somebody has it.
    mind: tokio::sync::Mutex<Option<Mind>>,
    since: Instant,
    /// Cancelled when somebody goes on with it.
    takes: Canceller,
    taken: Token,
}

impl Rest {
    /// Whether it has a place at the teller to give, and is one of `whose` or
    /// may be anybody's.
    fn yields(&self, whose: Option<PersonId>) -> bool {
        self.is_masked && whose.is_none_or(|whose| self.person == whose)
    }
}

/// What the service knows a program by, and the thread its brain is of.
type Key = (String, ThreadId);

/// All of them.
#[derive(Default)]
pub(in crate::programs) struct Rests {
    all: Mutex<BTreeMap<Key, Arc<Rest>>>,
    /// Told whenever there is another,
    more: Notify,
    /// as is everybody who waits for one to give way,
    another: Notify,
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
            person: mind.live.person,
            is_masked: mind.live.is_shown,
            named: mind.start.goes_on.as_ref().map(|it| it.name.clone()),
            mind: tokio::sync::Mutex::new(Some(mind)),
            since: Instant::now(),
            takes,
            taken,
        });
        // One of the same thread that is there still is let go of, and ends.
        drop(lock(&self.all).insert(key, rest));
        self.looks_again();
        self.another.notify_waiters();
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
        self.longest_of(|of, _| of == server).await
    }

    /// The one that has rested the longest of those `is_one` says. Whoever
    /// goes on with it at that very moment has it, or this does.
    async fn longest_of(&self, is_one: impl Fn(&str, &Rest) -> bool) -> Option<Mind> {
        loop {
            let (server, thread) = {
                let all = lock(&self.all);
                let those = all.iter().filter(|((of, _), rest)| is_one(of, rest));
                those.min_by_key(|(_, rest)| rest.since)?.0.clone()
            };
            if let Some(mind) = self.takes(&server, thread).await {
                return Some(mind);
            }
        }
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

/// The brains that rest with a place at the teller. Each gives it up by its
/// end: its thread has another begun when it is next used.
pub(in crate::programs) struct Yields<'o>(pub(in crate::programs) &'o Opus);

impl Rested for Yields<'_> {
    fn gives_way(&self, whose: Option<PersonId>) -> BoxFuture<'_, bool> {
        Box::pin(async move {
            let rests = &self.0.held.rests;
            let yields = rests.longest_of(|_, rest| rest.yields(whose));
            let Some(mind) = yields.await else {
                return false;
            };
            mind.ends(self.0, Over::LET_GO).await;
            true
        })
    }

    fn another(&self) -> BoxFuture<'_, ()> {
        Box::pin(self.0.held.rests.another.notified())
    }
}

#[cfg(test)]
mod tests {
    use prima::AthanorId;

    use super::super::words::BrainStart;
    use super::*;
    use crate::ops::program::Way;
    use crate::programs::held::{Held, Holds, Live, New, Wanted};

    fn person(n: u8) -> PersonId {
        PersonId::mint(1, [n; 10])
    }

    /// The brain of the thread `n`, of `whose`.
    fn mind(held: &Arc<Held>, n: u8, whose: PersonId, is_shown: bool) -> Mind {
        let id = RunId::mint(1, [n; 10]);
        let live = Arc::new(Live::new(New {
            id,
            athanor: AthanorId::mint(1, [n; 10]),
            person: whose,
            server: format!("prg_{n}"),
            epoch: 1,
            way: Way::Brain,
            is_shown,
            loads_packs: false,
            folder: None,
            process_key: "one".to_owned(),
            argv: Vec::new(),
            size: None,
            now: 1,
            right: Token::default(),
        }));
        let start = BrainStart {
            program: "thinker".to_owned(),
            thread: ThreadId::mint(1, [n; 10]),
            model: None,
            effort: None,
            access: None,
            goes_on: None,
            instructions: None,
            tools: Vec::new(),
        };
        let holds = Holds::new(live, Wanted::new(held, id).0);
        Mind::new(holds, None, start, Vec::new(), 0)
    }

    /// The one that has rested the longest gives way: of those that have a
    /// place, and of whoever's places are all taken where they are.
    #[tokio::test(start_paused = true)]
    async fn the_one_that_has_rested_longest_with_a_place_gives_way() {
        let (held, rests) = (Arc::new(Held::default()), Rests::default());
        let (me, other) = (person(1), person(2));
        for (n, whose, is_shown) in [
            (1, me, false),
            (2, other, true),
            (4, me, true),
            (3, me, true),
        ] {
            rests.keeps(mind(&held, n, whose, is_shown));
            tokio::time::advance(std::time::Duration::from_secs(1)).await;
        }
        let gives_way = async |whose| {
            let mind = rests.longest_of(|_, rest| rest.yields(whose)).await;
            mind.map(|mind| mind.live.server.clone())
        };
        assert_eq!(gives_way(Some(me)).await.as_deref(), Some("prg_4"));
        assert_eq!(gives_way(None).await.as_deref(), Some("prg_2"));
        assert_eq!(gives_way(Some(other)).await, None);
        assert_eq!(gives_way(None).await.as_deref(), Some("prg_3"));
        assert_eq!(gives_way(None).await, None);
        assert_eq!(rests.of("prg_1").len(), 1);
    }
}
