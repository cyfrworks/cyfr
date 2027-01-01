// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The brains that wait for their thread's next turn. Each is listened to
//! meanwhile, by whoever speaks for the home's programs: it may begin
//! something by itself, or end, and one that nobody goes on with is ended in
//! its time.
//!
//! One is at nothing once it was heard out and nothing of its own runs, and
//! no turn has anything of it to read. That alone may be ended before its
//! time, for somebody else's sake. Whether it is, and its end, are one step
//! while all of them are locked, as is each change of it.

use std::collections::{BTreeMap, BTreeSet};
use std::future::{pending, poll_fn};
use std::sync::{Arc, Mutex};
use std::task::Poll;

use prima::task::{BoxFuture, Canceller, Token};
use prima::{RunId, ThreadId};
use tokio::sync::Notify;
use tokio::time::Instant;

use super::mind::{Came, Mind};
use crate::Opus;
use crate::core::session::Over;
use crate::programs::held::{Live, lock};

/// One brain that rests.
struct Rest {
    /// Its session, and what the program calls the one it has there.
    live: Arc<Live>,
    named: Option<String>,
    /// None once somebody has it.
    mind: tokio::sync::Mutex<Option<Mind>>,
    /// Cancelled when somebody goes on with it.
    takes: Canceller,
    taken: Token,
}

impl Rest {
    /// It, once nobody listens to it any more. None where somebody has it.
    async fn mind(&self) -> Option<Mind> {
        self.takes.cancel();
        self.mind.lock().await.take()
    }
}

/// One among all of them.
struct Kept {
    rest: Arc<Rest>,
    /// Since when it is at nothing. None while it is at something, or was not
    /// heard out yet.
    idle_since: Option<Instant>,
}

impl Kept {
    /// The same, unless it is over.
    fn idle_since(&self) -> Option<Instant> {
        self.idle_since.filter(|_| self.rest.live.over().is_none())
    }
}

/// What the service knows a program by, and the thread its brain is of.
type Key = (String, ThreadId);

/// All of them.
#[derive(Default)]
pub(in crate::programs) struct Rests {
    all: Mutex<BTreeMap<Key, Kept>>,
    /// Told whenever there is another.
    more: Notify,
}

impl Rests {
    pub(super) fn keeps(&self, mind: Mind) {
        let key = (mind.live.server.clone(), mind.thread);
        let (takes, taken) = Token::new();
        let rest = Arc::new(Rest {
            live: Arc::clone(&mind.live),
            named: mind.start.goes_on.as_ref().map(|it| it.name.clone()),
            mind: tokio::sync::Mutex::new(Some(mind)),
            takes,
            taken,
        });
        let kept = Kept {
            rest,
            idle_since: None,
        };
        // One of the same thread that is there still is let go of, and ends.
        drop(lock(&self.all).insert(key, kept));
        self.looks_again();
    }

    /// That of the thread `thread`, for whoever goes on with it.
    pub(super) async fn takes(&self, server: &str, thread: ThreadId) -> Option<Mind> {
        let kept = lock(&self.all).remove(&(server.to_owned(), thread))?;
        kept.rest.mind().await
    }

    /// Lets go of the one that has been at nothing for the longest of those
    /// `is_one` says. It is over then: whoever goes on with it at that very
    /// moment has it, or this does, and nothing is heard of it between.
    fn lets_go(&self, is_one: impl Fn(&Live) -> bool) -> Option<Arc<Rest>> {
        let mut all = lock(&self.all);
        let those = all.iter().filter(|(_, it)| is_one(&it.rest.live));
        let idle = those.filter_map(|(key, it)| Some((it.idle_since()?, key)));
        let (_, longest) = idle.min_by_key(|(since, _)| *since)?;
        let longest = longest.clone();
        let rest = all.remove(&longest)?.rest;
        rest.live.finds_heard_out(Over::LET_GO);
        Some(rest)
    }

    /// Ends the one that has been at nothing for the longest of those
    /// `is_one` says, and answers once what it had is given back. False where
    /// each of them is at something.
    pub(in crate::programs) async fn gives_way(
        &self,
        opus: &Opus,
        is_one: impl Fn(&Live) -> bool,
    ) -> bool {
        let Some(rest) = self.lets_go(is_one) else {
            return false;
        };
        // Its end is owed from here on, whoever stops waiting for this.
        opus.held.owes.notify_one();
        if let Some(mind) = rest.mind().await {
            mind.ends(opus, Over::LET_GO).await;
        }
        true
    }

    /// Ends each of the program `server` that rests, whether or not it is at
    /// something by itself, unless `may_not` says why nothing of it is to be ended,
    /// by which of its sessions rest. None of them is gone on with in between.
    pub(in crate::programs) fn lets_all_go<E>(
        &self,
        server: &str,
        may_not: impl FnOnce(&BTreeSet<RunId>) -> Option<E>,
    ) -> Result<(), E> {
        let mut all = lock(&self.all);
        let its = all.iter().filter(|((of, _), _)| of == server);
        if let Some(why) = may_not(&its.map(|(_, it)| it.rest.live.id).collect()) {
            return Err(why);
        }
        all.retain(|(of, _), kept| {
            let stays = of != server;
            if !stays {
                // Whoever listens to it stops, and it ends with that.
                match kept.idle_since() {
                    Some(_) => kept.rest.live.finds_heard_out(Over::CLOSED),
                    None => kept.rest.live.finds(Over::CLOSED),
                }
                kept.rest.takes.cancel();
            }
            stays
        });
        Ok(())
    }

    /// Does `what` with the sessions of the program `server` that are at
    /// nothing. None of them comes to be at anything before that is done.
    pub(in crate::programs) fn with_idle<T>(
        &self,
        server: &str,
        what: impl FnOnce(BTreeMap<RunId, Arc<Live>>) -> T,
    ) -> T {
        let all = lock(&self.all);
        let its = all.iter().filter(|((of, _), _)| of == server);
        let idle = its.filter(|(_, it)| it.idle_since().is_some());
        let idle = idle.map(|(_, it)| (it.rest.live.id, Arc::clone(&it.rest.live)));
        what(idle.collect())
    }

    /// Notes that `rest` is at nothing, or at something. True where it comes to
    /// be at nothing by that.
    fn notes(&self, key: &Key, rest: &Arc<Rest>, is_idle: bool) -> bool {
        let mut all = lock(&self.all);
        // Somebody may have it by now.
        let Some(kept) = all.get_mut(key).filter(|it| Arc::ptr_eq(&it.rest, rest)) else {
            return false;
        };
        let since = kept.idle_since;
        kept.idle_since = is_idle.then(|| since.unwrap_or_else(Instant::now));
        is_idle && since.is_none()
    }

    /// Ends that of the program `server` which rests on its session `named`.
    pub(super) async fn clears(&self, opus: &Opus, server: &str, named: &str) {
        let threads: Vec<_> = {
            let all = lock(&self.all);
            let its = all
                .iter()
                .filter(|((of, _), it)| of == server && it.rest.named.as_deref() == Some(named));
            its.map(|((_, thread), _)| *thread).collect()
        };
        for thread in threads {
            if let Some(mind) = self.takes(server, thread).await {
                mind.ends(opus, Over::CLOSED).await;
            }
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
                    .map(|(of, it)| (of.clone(), it.rest.clone()))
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
        let is_it = |it: &Kept| Arc::ptr_eq(&it.rest, &rest);
        let heard = async {
            let mut mind = rest.mind.lock().await;
            let Some(mind) = mind.as_mut() else {
                return;
            };
            loop {
                mind.rests_no_more(opus).await;
                let is_busy = mind.is_busy();
                if !is_busy {
                    rest.live.stirs(false);
                }
                let heard_out = async {
                    if !is_busy && self.notes(&key, &rest, true) {
                        opus.held.idles.notify_waiters();
                    }
                    pending::<()>().await;
                };
                // All that came of it is heard before it is at nothing.
                let came = tokio::select! {
                    biased;
                    came = mind.hears(opus) => came,
                    () = heard_out => return,
                };
                match came {
                    Came::Event(event) => {
                        mind.keeps(opus, event).await;
                        if mind.is_busy() {
                            self.notes(&key, &rest, false);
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

#[cfg(test)]
pub(in crate::programs) mod tests {
    use std::sync::atomic::Ordering;

    use prima::PersonId;

    use super::super::words::BrainStart;
    use super::*;
    use crate::ops::program::Way;
    use crate::programs::held::tests::{live, person};
    use crate::programs::held::{Held, Holds, Wanted};

    /// The brain of the thread `n`, of `whose`.
    pub(in crate::programs::brain) fn mind(
        held: &Arc<Held>,
        n: u8,
        whose: PersonId,
        is_shown: bool,
    ) -> Mind {
        let live = live(n, whose, Way::Brain, is_shown);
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
        let wanted = Wanted::new(held, live.id).0;
        Mind::new(Holds::new(live, wanted), None, start, Vec::new(), 0)
    }

    impl Rests {
        /// Keeps a brain of the thread `n`, of `whose`, which has a place at
        /// the teller, and answers its session.
        pub(in crate::programs) fn has_one(
            &self,
            held: &Arc<Held>,
            n: u8,
            whose: PersonId,
        ) -> Arc<Live> {
            let mind = mind(held, n, whose, true);
            let live = Arc::clone(&mind.live);
            self.keeps(mind);
            live
        }

        /// Has the brain of the thread `n` be at nothing, or at something, as
        /// if that was heard of it. True where it comes to be at nothing.
        pub(in crate::programs) fn hears_of(&self, n: u8, is_idle: bool) -> bool {
            let key = (format!("prg_{n}"), ThreadId::mint(1, [n; 10]));
            let rest = lock(&self.all)[&key].rest.clone();
            self.notes(&key, &rest, is_idle)
        }
    }

    /// The one that has been at nothing for the longest is let go of, and no
    /// other: not one that was not heard out yet, nor one that is at something
    /// since, which is at nothing only from when that is done.
    #[tokio::test(start_paused = true)]
    async fn the_one_that_has_been_at_nothing_for_the_longest_is_let_go_of() {
        let (held, rests) = (Arc::new(Held::default()), Rests::default());
        let me = person(1);
        for n in 1..=5 {
            rests.has_one(&held, n, me);
        }
        let lets_go = |most: u8| {
            let is_one = |live: &Live| live.server <= format!("prg_{most}");
            let rest = rests.lets_go(is_one)?;
            assert_eq!(rest.live.over(), Some(&Over::LET_GO), "it is over by then");
            Some(rest.live.server.clone())
        };
        let next = || tokio::time::advance(std::time::Duration::from_secs(1));
        assert_eq!(lets_go(9), None, "none was heard out");
        for n in [2, 1, 4, 3] {
            assert!(rests.hears_of(n, true));
            assert!(!rests.hears_of(n, true), "it was already");
            next().await;
        }
        // It begins something, and is done with it.
        assert!(!rests.hears_of(2, false));
        assert_eq!(lets_go(9).as_deref(), Some("prg_1"));
        next().await;
        assert!(rests.hears_of(2, true));
        assert_eq!(lets_go(3).as_deref(), Some("prg_3"));
        assert_eq!(lets_go(9).as_deref(), Some("prg_4"));
        assert_eq!(lets_go(9).as_deref(), Some("prg_2"));
        assert_eq!(lets_go(9), None);
        // One that ended is nobody's to end.
        assert!(rests.hears_of(5, true));
        let its = |live: &BTreeMap<RunId, Arc<Live>>| live.values().next().cloned();
        let last = rests.with_idle("prg_5", |idle| its(&idle)).unwrap();
        last.finds(Over::GONE);
        assert_eq!(lets_go(9), None);
        assert!(rests.with_idle("prg_5", |idle| idle.is_empty()));
    }

    /// One that was at nothing begins something, and is let go of before whoever
    /// listens has noted that: it was not heard out.
    #[tokio::test]
    async fn one_that_begins_something_as_it_is_let_go_of_was_not_heard_out() {
        for stirs in [false, true] {
            let (held, rests) = (Arc::new(Held::default()), Rests::default());
            let live = rests.has_one(&held, 1, person(1));
            live.has_begun.store(true, Ordering::Relaxed);
            assert!(rests.hears_of(1, true));
            live.stirs(stirs);
            rests.lets_go(|_| true).unwrap();
            assert_eq!(live.is_heard_out(), !stirs);
        }
    }
}
