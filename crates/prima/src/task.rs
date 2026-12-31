// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Starting work, and calling through `dyn`, without a runtime.

use std::collections::BTreeMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex, PoisonError, Weak};
use std::task::{Context, Poll, Waker};

use crate::refusal::Reason;

/// What an asynchronous method of a port returns: `async fn` in a trait is
/// not callable through `dyn`.
pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Work a task may be asked to do again: once for every start its scope
/// gives it.
pub type Work = Box<dyn Fn(Token) -> BoxFuture<'static, Exit> + Send + Sync>;

/// Work that keeps whatever thread it is on from anything else until it is
/// done.
pub type Computing = Box<dyn FnOnce() + Send>;

/// How a domain starts work that is not its caller's to carry. `cyfrd`'s
/// `Scope` implements it, and no crate below names that.
pub trait Tasks: Send + Sync {
    /// Finishes even if nobody waits for it.
    fn effect(&self, name: &'static str, work: BoxFuture<'static, ()>);
    /// Finishes even if nobody waits for it, and holds up nothing that does:
    /// for what takes a processor for more than a moment. How many of its own
    /// go on at once is for whoever starts them to say.
    fn computes(&self, name: &'static str, work: Computing);
    /// Lives until its token is cancelled, under the policy its scope gives
    /// it.
    fn run(&self, name: &'static str, work: Work);
}

/// How a long-lived task ended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Exit {
    /// Its token was cancelled, or it has nothing left to do.
    Done,
    /// It cannot go on. Its scope's policy decides whether it starts again.
    Fault(Reason),
}

#[derive(Default)]
struct Shared {
    cancelled: bool,
    /// Who waits, each under a number of its own until it stops waiting.
    waiting: BTreeMap<u64, Waker>,
    /// Past every number given.
    next: u64,
    /// The tokens that are cancelled with this one, while anyone has them.
    with: Vec<Weak<Mutex<Shared>>>,
    /// Those that cancel this one. They are kept: nobody else may have one
    /// that itself is cancelled with another.
    of: Vec<Token>,
}

fn lock(shared: &Mutex<Shared>) -> std::sync::MutexGuard<'_, Shared> {
    // Nothing panics while it holds this lock.
    shared.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Cancels a token, wakes who waits for it and does the same for every token
/// cancelled with it.
fn cancel(shared: &Mutex<Shared>) {
    let (waiting, with) = {
        let mut shared = lock(shared);
        shared.cancelled = true;
        (
            std::mem::take(&mut shared.waiting),
            std::mem::take(&mut shared.with),
        )
    };
    waiting.into_values().for_each(Waker::wake);
    with.iter()
        .filter_map(Weak::upgrade)
        .for_each(|shared| cancel(&shared));
}

/// Tells a task to stop. Whoever holds the `Canceller` says when.
#[derive(Clone, Default)]
pub struct Token(Arc<Mutex<Shared>>);

/// The other half of a `Token`. Dropping it cancels nothing.
pub struct Canceller(Arc<Mutex<Shared>>);

impl Token {
    pub fn new() -> (Canceller, Token) {
        let token = Token::default();
        (Canceller(token.0.clone()), token)
    }

    /// A token that is cancelled as soon as this one or `other` is.
    pub fn or(&self, other: &Self) -> Self {
        let either = Self::default();
        lock(&either.0).of = vec![self.clone(), other.clone()];
        for of in [self, other] {
            let mut shared = lock(&of.0);
            if shared.cancelled {
                drop(shared);
                cancel(&either.0);
            } else {
                // Those nobody has any more are let go of here.
                shared.with.retain(|with| with.strong_count() > 0);
                shared.with.push(Arc::downgrade(&either.0));
            }
        }
        either
    }

    pub fn is_cancelled(&self) -> bool {
        lock(&self.0).cancelled
    }

    /// Ready once the token is cancelled.
    pub fn cancelled(&self) -> Cancelled<'_> {
        Cancelled {
            token: self,
            place: None,
        }
    }
}

impl Canceller {
    pub fn cancel(&self) {
        cancel(&self.0);
    }

    /// Another of the tokens it cancels.
    pub fn token(&self) -> Token {
        Token(self.0.clone())
    }

    /// Whether anyone has a token it would cancel, or one made of such.
    pub fn is_waited_for(&self) -> bool {
        Arc::strong_count(&self.0) > 1
    }
}

/// `Token::cancelled`'s future. Dropping it leaves nothing of it with the
/// token, which may live as long as the home does.
pub struct Cancelled<'a> {
    token: &'a Token,
    /// Its number among those waiting, once it has been polled.
    place: Option<u64>,
}

impl Future for Cancelled<'_> {
    type Output = ();

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<()> {
        let mut shared = lock(&self.token.0);
        if shared.cancelled {
            return Poll::Ready(());
        }
        let place = self.place.unwrap_or(shared.next);
        let held = shared.waiting.get(&place);
        if held.is_some_and(|waker| waker.will_wake(cx.waker())) {
            return Poll::Pending;
        }
        let replaced = shared.waiting.insert(place, cx.waker().clone());
        if replaced.is_none() {
            shared.next += 1;
        }
        // A waker may be the last to hold a task, whose own waits end with
        // it and take this lock.
        drop(shared);
        drop(replaced);
        self.place = Some(place);
        Poll::Pending
    }
}

impl Drop for Cancelled<'_> {
    fn drop(&mut self) {
        if let Some(place) = self.place {
            // Let go of once the lock is, as in `poll`.
            let waker = lock(&self.token.0).waiting.remove(&place);
            drop(waker);
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::task::Wake;

    use super::*;

    struct Count(AtomicUsize);

    impl Wake for Count {
        fn wake(self: Arc<Self>) {
            self.0.fetch_add(1, Ordering::Relaxed);
        }
    }

    #[test]
    fn a_cancelled_token_wakes_who_waits_and_stays_cancelled() {
        let (canceller, token) = Token::new();
        let count = Arc::new(Count(AtomicUsize::new(0)));
        let waker = Waker::from(count.clone());
        let mut cx = Context::from_waker(&waker);
        let mut waiting = Box::pin(token.cancelled());
        assert!(waiting.as_mut().poll(&mut cx).is_pending());
        assert!(waiting.as_mut().poll(&mut cx).is_pending());
        assert!(!token.is_cancelled());

        canceller.cancel();
        assert_eq!(count.0.load(Ordering::Relaxed), 1);
        assert!(waiting.as_mut().poll(&mut cx).is_ready());
        assert!(token.clone().is_cancelled());
    }

    /// Whether `waiting` is ready, asked by a task whose wakes `count` counts.
    fn ready(waiting: &mut Pin<Box<Cancelled<'_>>>, count: &Arc<Count>) -> bool {
        let waker = Waker::from(count.clone());
        let mut cx = Context::from_waker(&waker);
        waiting.as_mut().poll(&mut cx).is_ready()
    }

    #[test]
    fn who_stops_waiting_leaves_nothing_with_the_token() {
        let (_canceller, home) = Token::new();
        // And with a token made of it, which is another's to keep.
        let either = home.or(&Token::default());
        let count = || Arc::new(Count(AtomicUsize::new(0)));
        for token in [&home, &either] {
            let mut staying = Box::pin(token.cancelled());
            assert!(!ready(&mut staying, &count()));
            for _ in 0..1_000 {
                let gone = count();
                let mut waiting = Box::pin(token.cancelled());
                assert!(!ready(&mut waiting, &gone));
                drop(waiting);
                assert_eq!(Arc::strong_count(&gone), 1);
            }
            assert_eq!(lock(&token.0).waiting.len(), 1);
            drop(staying);
            assert!(lock(&token.0).waiting.is_empty());
        }
    }

    #[test]
    fn a_canceller_knows_whether_anyone_waits_for_it() {
        let (canceller, token) = Token::new();
        let either = token.or(&Token::default());
        assert!(canceller.is_waited_for());
        drop(token);
        assert!(canceller.is_waited_for());
        drop(either);
        assert!(!canceller.is_waited_for());
        let again = canceller.token();
        assert!(canceller.is_waited_for());
        canceller.cancel();
        assert!(again.is_cancelled());
    }

    #[test]
    fn a_wait_is_woken_by_the_last_waker_it_was_polled_with() {
        let (canceller, token) = Token::new();
        let [first, last, other] = [(); 3].map(|()| Arc::new(Count(AtomicUsize::new(0))));
        let (mut moved, mut stayed) = (Box::pin(token.cancelled()), Box::pin(token.cancelled()));
        assert!(!ready(&mut moved, &first));
        assert!(!ready(&mut stayed, &other));
        assert!(!ready(&mut moved, &last));
        assert_eq!(lock(&token.0).waiting.len(), 2);
        canceller.cancel();
        let woken = [&first, &last, &other].map(|count| count.0.load(Ordering::Relaxed));
        assert_eq!(woken, [0, 1, 1]);
        assert!(ready(&mut moved, &last));
    }

    #[test]
    fn a_token_of_two_ends_with_the_first_of_them() {
        for first in [true, false] {
            let ((one, of_one), (two, of_two)) = (Token::new(), Token::new());
            let either = of_one.or(&of_two);
            // And one made of it, as far as it goes.
            let further = either.or(&Token::default());
            let count = Arc::new(Count(AtomicUsize::new(0)));
            let waker = Waker::from(count.clone());
            let mut waiting = Box::pin(further.cancelled());
            assert!(
                waiting
                    .as_mut()
                    .poll(&mut Context::from_waker(&waker))
                    .is_pending()
            );
            assert!(!either.is_cancelled());
            if first {
                one.cancel()
            } else {
                two.cancel()
            }
            assert!(either.is_cancelled() && further.is_cancelled());
            assert_eq!(count.0.load(Ordering::Relaxed), 1);
            // The other one is not cancelled by it.
            assert_ne!(of_one.is_cancelled(), of_two.is_cancelled());
        }
        let (canceller, over) = Token::new();
        canceller.cancel();
        assert!(Token::default().or(&over).is_cancelled());
    }

    #[test]
    fn a_token_of_one_nobody_has_any_more_is_cancelled_all_the_same() {
        let ((canceller, first), (_other, second)) = (Token::new(), Token::new());
        let further = first.or(&second).or(&Token::default());
        drop((first, second));
        assert!(!further.is_cancelled());
        canceller.cancel();
        assert!(further.is_cancelled());
    }

    #[test]
    fn a_long_lived_token_keeps_none_of_those_that_are_gone() {
        let (_canceller, session) = Token::new();
        for _ in 0..100 {
            drop(session.or(&Token::default()));
        }
        assert!(lock(&session.0).with.len() <= 1);
    }

    #[test]
    fn a_dropped_canceller_cancels_nothing() {
        let (canceller, token) = Token::new();
        drop(canceller);
        assert!(!token.is_cancelled());
    }
}
