// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A prompt of the system's, waited for (`swift/Prompt.swift`). Whoever waits
//! for it no more has it taken away.

use std::collections::BTreeMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::task::{Context, Poll, Waker};

use zeroize::Zeroizing;

#[expect(unsafe_code, reason = "the prompts are Swift's")]
unsafe extern "C" {
    safe fn prism_prompt_end(number: u64);
}

/// Whom a prompt tells what came of it, by its number: a word for the answer,
/// and the bytes that came with it.
pub type Answered = unsafe extern "C" fn(u64, i32, *const u8, usize);

/// What a prompt's person did. What came with it may be a secret.
#[derive(Clone, PartialEq, Eq)]
pub struct Answer {
    pub word: i32,
    pub with: Zeroizing<Vec<u8>>,
}

impl std::fmt::Debug for Answer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "an answer: {}", self.word)
    }
}

enum Asked {
    Waits(Option<Waker>),
    Came(Answer),
}

static LAST: AtomicU64 = AtomicU64::new(0);

/// The prompts that somebody waits for, each by its number.
static ASKED: Mutex<BTreeMap<u64, Asked>> = Mutex::new(BTreeMap::new());

fn asked() -> MutexGuard<'static, BTreeMap<u64, Asked>> {
    ASKED.lock().unwrap_or_else(PoisonError::into_inner)
}

/// # Safety
/// `with` is the address of `length` bytes, or null where there is none.
#[expect(unsafe_code, reason = "the bytes are Swift's")]
unsafe extern "C" fn answered(number: u64, word: i32, with: *const u8, length: usize) {
    let mut came = Answer {
        word,
        with: Zeroizing::default(),
    };
    if !with.is_null() {
        // SAFETY: the caller says so, and they are copied before it goes on.
        came.with = Zeroizing::new(unsafe { std::slice::from_raw_parts(with, length) }.to_vec());
    }
    let before = asked()
        .get_mut(&number)
        .map(|it| std::mem::replace(it, Asked::Came(came)));
    if let Some(Asked::Waits(Some(waker))) = before {
        waker.wake();
    }
}

/// One prompt, which comes to what its person did.
pub struct Prompt(u64);

impl Prompt {
    /// The prompt that `asks` puts up under the number it is given.
    pub fn up(asks: impl FnOnce(u64, Answered)) -> Self {
        let number = LAST.fetch_add(1, Ordering::Relaxed);
        asked().insert(number, Asked::Waits(None));
        asks(number, answered);
        Self(number)
    }
}

impl Future for Prompt {
    type Output = Answer;

    fn poll(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Answer> {
        match asked().get_mut(&self.0) {
            Some(Asked::Came(came)) => Poll::Ready(came.clone()),
            Some(Asked::Waits(waker)) => {
                *waker = Some(context.waker().clone());
                Poll::Pending
            }
            None => unreachable!("it is there until this is dropped"),
        }
    }
}

impl Drop for Prompt {
    fn drop(&mut self) {
        asked().remove(&self.0);
        prism_prompt_end(self.0);
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;
    use std::task::Wake;

    use super::*;

    #[derive(Default)]
    struct Woken(AtomicU64);

    impl Wake for Woken {
        fn wake(self: Arc<Self>) {
            self.0.fetch_add(1, Ordering::Relaxed);
        }
    }

    /// Up, and who tells what became of it.
    #[expect(unsafe_code, reason = "Swift tells it so")]
    fn put_up() -> (Prompt, impl Fn(i32)) {
        let mut told = None;
        let prompt = Prompt::up(|number, answered| told = Some((number, answered)));
        let (number, answered) = told.unwrap();
        let tell = move |word: i32| {
            let with = [word as u8; 3];
            // SAFETY: these are the three bytes of `with`.
            unsafe { answered(number, word, with.as_ptr(), with.len()) }
        };
        (prompt, tell)
    }

    fn ready(word: i32) -> Poll<Answer> {
        let with = Zeroizing::new(vec![word as u8; 3]);
        Poll::Ready(Answer { word, with })
    }

    #[test]
    fn each_prompt_comes_to_its_own_answer() {
        let woken = Arc::new(Woken::default());
        let waker = Waker::from(woken.clone());
        let mut context = Context::from_waker(&waker);
        let mut looks = |prompt: &mut Prompt| Pin::new(prompt).poll(&mut context);

        let ((mut one, tell_one), (mut other, tell_other)) = (put_up(), put_up());
        assert_eq!(looks(&mut one), Poll::Pending);
        tell_other(2);
        assert_eq!(woken.0.load(Ordering::Relaxed), 0);
        assert_eq!(looks(&mut other), ready(2));
        assert_eq!(looks(&mut one), Poll::Pending);
        tell_one(1);
        assert_eq!(woken.0.load(Ordering::Relaxed), 1);
        assert_eq!(looks(&mut one), ready(1));

        // An answer that comes once nobody waits is nobody's.
        let number = one.0;
        drop(one);
        tell_one(0);
        assert!(!asked().contains_key(&number));
    }
}
