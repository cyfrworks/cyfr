// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How long a run works. A run has the time its manifest gives it, and the
//! time a person takes to answer is none of that: while a question of its
//! waits (`crate::imports::ask`), its own time stands still, and so does that
//! of the run that called it, up to the root. What runs beside it goes on.
//!
//! It is what a guest measures and waits by, too (`crate::imports::clock`): a
//! deadline that a reagent sets itself does not give up on a person who has
//! still to answer.
//!
//! A run is over at its assignment's `deadline` all the same, however long it
//! waited: CYFR sets that so much later than the run's own time as it may wait
//! at cards altogether. And it is over with the run that called it.

use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;

use tokio::sync::watch;
use tokio::time::{Instant, sleep_until};

/// What a run was over by.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Over {
    /// Its own time: that is used up, or its `deadline` came and it had waited
    /// for nobody.
    Own,
    /// Its `deadline`, once it had waited, itself or for one it called.
    Deadline,
    /// The run that called it is over.
    Caller,
}

/// A run's own time. It has none until it `begins`.
pub struct OwnTime {
    kept: watch::Sender<Kept>,
    /// Of the run that called this one, and waits for it.
    caller: Option<Arc<OwnTime>>,
}

#[derive(Clone, Copy)]
struct Kept {
    /// How long it has in all, and what of that was left at `from`.
    whole: Duration,
    left: Duration,
    from: Instant,
    /// How many questions wait, its own and those of what it called: while
    /// there is one, nothing goes from what is left.
    waits: usize,
    /// Whether one ever did.
    waited: bool,
    /// Its assignment's, and when that is: it is over then, whatever is left.
    deadline: u64,
    latest: Instant,
}

impl Kept {
    fn left(&self, now: Instant) -> Duration {
        if self.waits > 0 {
            return self.left;
        }
        self.left
            .saturating_sub(now.saturating_duration_since(self.from))
    }
}

impl Default for OwnTime {
    fn default() -> OwnTime {
        let now = Instant::now();
        OwnTime {
            kept: watch::Sender::new(Kept {
                whole: Duration::ZERO,
                left: Duration::ZERO,
                from: now,
                waits: 0,
                waited: false,
                deadline: 0,
                latest: now,
            }),
            caller: None,
        }
    }
}

impl OwnTime {
    /// That of a run which the run of `caller` calls.
    pub fn called_by(caller: &Arc<OwnTime>) -> OwnTime {
        OwnTime {
            caller: Some(caller.clone()),
            ..OwnTime::default()
        }
    }

    /// The run begins its work `now`: it has `whole` for it, and is over by
    /// `deadline`. Both are the wall clock's, in milliseconds.
    pub fn begins(&self, whole: Duration, deadline: u64, now: u64) {
        let latest = Duration::from_millis(deadline.saturating_sub(now));
        let now = Instant::now();
        self.kept.send_modify(|kept| {
            (kept.whole, kept.left, kept.from) = (whole, whole, now);
            (kept.deadline, kept.latest) = (deadline, now + latest);
        });
    }

    /// How long it was at work by now.
    pub fn worked(&self) -> Duration {
        let kept = *self.kept.borrow();
        kept.whole - kept.left(Instant::now())
    }

    /// Ends once the run was at work for `long`, which it never is where that is
    /// more than it has.
    pub async fn worked_for(&self, long: Duration) {
        let mut kept = self.kept.subscribe();
        loop {
            let now = *kept.borrow_and_update();
            let Some(more) = long
                .checked_sub(now.whole - now.left)
                .filter(|it| !it.is_zero())
            else {
                return;
            };
            let ends = async {
                match now.waits {
                    0 if more <= now.left => sleep_until(now.from + more).await,
                    _ => std::future::pending().await,
                }
            };
            tokio::select! {
                () = ends => return,
                // The sender is this very time.
                _ = kept.changed() => {}
            }
        }
    }

    /// Ends once the run is over, and says by what.
    pub fn over(&self) -> Pin<Box<dyn Future<Output = Over> + Send + '_>> {
        Box::pin(async {
            let mut kept = self.kept.subscribe();
            let own = async {
                loop {
                    let now = *kept.borrow_and_update();
                    let own = (now.waits == 0).then(|| now.from + now.left);
                    let own = own.filter(|own| *own <= now.latest);
                    tokio::select! {
                        () = sleep_until(own.unwrap_or(now.latest)) => {
                            return own.map_or_else(|| self.by_deadline(), |_| Over::Own);
                        }
                        // The sender is this very time.
                        _ = kept.changed() => {}
                    }
                }
            };
            match &self.caller {
                Some(caller) => tokio::select! {
                    biased;
                    over = own => over,
                    _ = caller.over() => Over::Caller,
                },
                None => own.await,
            }
        })
    }

    /// What the run was over by, as its `deadline` came first. CYFR gives a run
    /// none later than its caller's, so the two are often the same one: what
    /// CYFR gave is compared, as either may come a moment before the other here.
    fn by_deadline(&self) -> Over {
        let kept = *self.kept.borrow();
        let callers = self.caller.as_ref().map(|it| it.kept.borrow().deadline);
        match callers {
            Some(callers) if callers <= kept.deadline => Over::Caller,
            _ if kept.waited => Over::Deadline,
            _ => Over::Own,
        }
    }

    /// A question of the run waits for its person, until what is answered is
    /// dropped.
    pub fn stands_still(self: &Arc<OwnTime>) -> StandsStill {
        let now = Instant::now();
        for time in self.up_to_the_root() {
            time.kept.send_modify(|kept| {
                kept.left = kept.left(now);
                kept.waits += 1;
                kept.waited = true;
            });
        }
        StandsStill(self.clone())
    }

    fn up_to_the_root(&self) -> impl Iterator<Item = &OwnTime> {
        std::iter::successors(Some(self), |time| time.caller.as_deref())
    }
}

/// A question that waits (`OwnTime::stands_still`).
pub struct StandsStill(Arc<OwnTime>);

impl Drop for StandsStill {
    fn drop(&mut self) {
        let now = Instant::now();
        for time in self.0.up_to_the_root() {
            time.kept.send_modify(|kept| {
                kept.waits -= 1;
                if kept.waits == 0 {
                    kept.from = now;
                }
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use tokio::time::{advance, timeout};

    use super::*;

    const S: Duration = Duration::from_secs(1);
    const FAR: u64 = 1_830_000;

    fn begun(whole: Duration) -> Arc<OwnTime> {
        let time = Arc::new(OwnTime::default());
        time.begins(whole, FAR, 0);
        time
    }

    /// How long from now until `time` is over, and by what.
    async fn left(time: &OwnTime) -> (Duration, Over) {
        let now = Instant::now();
        let over = time.over().await;
        (now.elapsed(), over)
    }

    #[tokio::test(start_paused = true)]
    async fn a_run_has_what_was_left_of_its_time_once_it_is_answered() {
        let time = begun(30 * S);
        advance(10 * S).await;
        let waits = time.stands_still();
        // Four minutes and a half, and it is not over.
        assert!(timeout(270 * S, time.over()).await.is_err());
        assert_eq!(time.worked(), 10 * S);
        drop(waits);
        assert_eq!(left(&time).await, (20 * S, Over::Own));
        assert_eq!(time.worked(), 30 * S);
    }

    #[tokio::test(start_paused = true)]
    async fn two_questions_at_once_are_one_wait() {
        let time = begun(30 * S);
        let first = time.stands_still();
        advance(60 * S).await;
        let second = time.stands_still();
        advance(60 * S).await;
        drop(first);
        advance(60 * S).await;
        assert_eq!(time.worked(), Duration::ZERO);
        drop(second);
        assert_eq!(left(&time).await, (30 * S, Over::Own));
    }

    #[tokio::test(start_paused = true)]
    async fn whoever_waits_for_the_run_that_asks_stands_still_and_nobody_beside_it() {
        let root = begun(30 * S);
        let [asks, beside] = [(); 2].map(|()| {
            let called = Arc::new(OwnTime::called_by(&root));
            called.begins(20 * S, FAR, 0);
            called
        });
        let waits = asks.stands_still();
        advance(15 * S).await;
        assert_eq!(root.worked(), Duration::ZERO);
        assert_eq!(asks.worked(), Duration::ZERO);
        assert_eq!(beside.worked(), 15 * S);
        assert_eq!(left(&beside).await, (5 * S, Over::Own));
        drop(waits);
        assert_eq!(left(&asks).await, (20 * S, Over::Own));
        assert_eq!(left(&root).await, (10 * S, Over::Own));
    }

    #[tokio::test(start_paused = true)]
    async fn a_run_is_over_with_the_one_that_called_it() {
        let root = begun(10 * S);
        advance(4 * S).await;
        let called = OwnTime::called_by(&root);
        called.begins(30 * S, FAR, 4_000);
        assert_eq!(left(&called).await, (6 * S, Over::Caller));
        assert_eq!(called.worked(), 6 * S);
    }

    #[tokio::test(start_paused = true)]
    async fn what_is_waited_for_by_a_runs_own_time_stands_still_with_it() {
        let time = begun(30 * S);
        advance(4 * S).await;
        let waits = time.stands_still();
        // By the clock on the wall it is long over.
        assert!(timeout(60 * S, time.worked_for(10 * S)).await.is_err());
        drop(waits);
        let now = Instant::now();
        time.worked_for(10 * S).await;
        assert_eq!(now.elapsed(), 6 * S);
        // What was so already is not waited for, and what it has no time for
        // never is.
        time.worked_for(10 * S).await;
        assert_eq!(now.elapsed(), 6 * S);
        assert!(timeout(60 * S, time.worked_for(31 * S)).await.is_err());
    }

    #[tokio::test(start_paused = true)]
    async fn nobody_waits_past_the_latest_there_is() {
        let time = Arc::new(OwnTime::default());
        time.begins(30 * S, 90_000, 0);
        advance(10 * S).await;
        let _waits = time.stands_still();
        assert_eq!(left(&time).await, (80 * S, Over::Deadline));
        assert_eq!(time.worked(), 10 * S);
    }

    #[tokio::test(start_paused = true)]
    async fn a_run_that_is_over_at_its_deadline_names_its_waits_only_where_it_had_some() {
        // It waited for nobody, though it had still time of its own.
        let time = OwnTime::default();
        time.begins(30 * S, 20_000, 0);
        assert_eq!(left(&time).await, (20 * S, Over::Own));

        // A run it called did, and is answered by then.
        let root = Arc::new(OwnTime::default());
        root.begins(30 * S, 32_000, 0);
        let [asks, beside] = [(); 2].map(|()| {
            let called = Arc::new(OwnTime::called_by(&root));
            // They have their caller's deadline, and theirs comes first.
            called.begins(60 * S, 32_000, 1);
            called
        });
        let waits = asks.stands_still();
        advance(5 * S).await;
        drop(waits);
        let (root, asks, beside) = tokio::join!(left(&root), left(&asks), left(&beside));
        assert_eq!(root, (27 * S, Over::Deadline));
        assert_eq!((asks.1, beside.1), (Over::Caller, Over::Caller));

        // One whose own deadline is the earlier is over by that.
        let root = begun(60 * S);
        let called = OwnTime::called_by(&root);
        called.begins(30 * S, 20_000, 0);
        assert_eq!(left(&called).await, (20 * S, Over::Own));
    }
}
