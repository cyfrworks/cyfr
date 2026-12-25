// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Starting work, and calling through `dyn`, without a runtime.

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

/// How a domain starts work it does not wait for. `cyfrd`'s `Scope`
/// implements it, and no crate below names that.
pub trait Tasks: Send + Sync {
    /// Finishes even if nobody waits for it.
    fn effect(&self, name: &'static str, work: BoxFuture<'static, ()>);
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
    waiting: Vec<Waker>,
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
    waiting.into_iter().for_each(Waker::wake);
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
        Cancelled(self)
    }
}

impl Canceller {
    pub fn cancel(&self) {
        cancel(&self.0);
    }
}

/// `Token::cancelled`'s future.
pub struct Cancelled<'a>(&'a Token);

impl Future for Cancelled<'_> {
    type Output = ();

    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<()> {
        let mut shared = lock(&self.0.0);
        if shared.cancelled {
            return Poll::Ready(());
        }
        if !shared
            .waiting
            .iter()
            .any(|waker| waker.will_wake(cx.waker()))
        {
            shared.waiting.push(cx.waker().clone());
        }
        Poll::Pending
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
