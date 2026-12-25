// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Starting work, and calling through `dyn`, without a runtime.

use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex, PoisonError};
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
}

fn lock(shared: &Mutex<Shared>) -> std::sync::MutexGuard<'_, Shared> {
    // Nothing panics while it holds this lock.
    shared.lock().unwrap_or_else(PoisonError::into_inner)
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
        let waiting = {
            let mut shared = lock(&self.0);
            shared.cancelled = true;
            std::mem::take(&mut shared.waiting)
        };
        waiting.into_iter().for_each(Waker::wake);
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
    fn a_dropped_canceller_cancels_nothing() {
        let (canceller, token) = Token::new();
        drop(canceller);
        assert!(!token.is_cancelled());
    }
}
