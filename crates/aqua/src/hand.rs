// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What this opening has in hand of its turns: who carries which on, where a
//! stop waits, and where what a step came to is being committed. It is no right and no
//! record. A home that opens has nothing in hand.

use std::collections::BTreeMap;
use std::sync::Arc;

use prima::{PersonId, ThreadId, TurnId};
use tokio::sync::watch;

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum Doing {
    /// Somebody carries the turn on.
    Carrying(TurnId),
    /// This person has asked that the turn in this thread stop, and that is
    /// not written yet.
    Stopping(PersonId, ThreadId),
    /// What a step of the turn in this thread came to is decided and being
    /// committed.
    Committing(PersonId, ThreadId),
    /// The program that thinks for the turn was written to by another session
    /// of its own, or may have been, since whoever listened to it left. What
    /// the turn has read by that is not written yet.
    WrittenTo(TurnId),
}

/// Each thing in hand, and how many do it.
#[derive(Clone)]
pub(crate) struct Hand(Arc<watch::Sender<BTreeMap<Doing, usize>>>);

impl Default for Hand {
    fn default() -> Self {
        Self(Arc::new(watch::Sender::new(BTreeMap::new())))
    }
}

/// One who does it, for as long as this is kept.
pub(crate) struct Held {
    doing: Doing,
    of: Hand,
}

impl Hand {
    pub(crate) fn take(&self, doing: Doing) -> Held {
        self.0
            .send_modify(|held| *held.entry(doing).or_default() += 1);
        Held {
            doing,
            of: self.clone(),
        }
    }

    /// Takes it, unless somebody does it already.
    pub(crate) fn take_alone(&self, doing: Doing) -> Option<Held> {
        self.take_unless(doing, doing)
    }

    /// Takes it, unless `other` is being done. Two that each ask for the
    /// other are never both done.
    pub(crate) fn take_unless(&self, doing: Doing, other: Doing) -> Option<Held> {
        let taken = self.0.send_if_modified(|held| {
            let free = !held.contains_key(&other);
            if free {
                *held.entry(doing).or_default() += 1;
            }
            free
        });
        taken.then(|| Held {
            doing,
            of: self.clone(),
        })
    }

    /// Takes it, once `other` is not being done.
    pub(crate) async fn take_after(&self, doing: Doing, other: Doing) -> Held {
        loop {
            if let Some(held) = self.take_unless(doing, other) {
                return held;
            }
            self.done(other).await;
        }
    }

    pub(crate) fn has(&self, doing: Doing) -> bool {
        self.0.borrow().contains_key(&doing)
    }

    /// Which of these are being done, all as of one moment: whoever asks for
    /// one after the other may be told of two that never were together.
    pub(crate) fn has_each<const N: usize>(&self, doings: [Doing; N]) -> [bool; N] {
        let held = self.0.borrow();
        doings.map(|doing| held.contains_key(&doing))
    }

    /// Ready once nobody does it.
    pub(crate) async fn done(&self, doing: Doing) {
        let mut held = self.0.subscribe();
        // The hand itself keeps the other end.
        let _ = held.wait_for(|held| !held.contains_key(&doing)).await;
    }
}

impl Drop for Held {
    fn drop(&mut self) {
        self.of.0.send_modify(|held| {
            // The others who do the same go on doing it.
            if let Some(others) = held.get_mut(&self.doing).filter(|count| **count > 1) {
                *others -= 1;
            } else {
                held.remove(&self.doing);
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use std::sync::mpsc;
    use std::task::{Context, Poll, Waker};

    use arca::testkit::{clock, opening_in};
    use arca::{Lane, StoreError};

    use super::*;

    fn doing() -> (Doing, Doing) {
        let person = PersonId::mint(1, [1; 10]);
        let thread = ThreadId::mint(1, [1; 10]);
        (
            Doing::Stopping(person, thread),
            Doing::Committing(person, thread),
        )
    }

    fn waits<T>(work: &mut (impl Future<Output = T> + Unpin)) -> bool {
        let mut cx = Context::from_waker(Waker::noop());
        std::pin::Pin::new(work).poll(&mut cx).is_pending()
    }

    #[test]
    fn neither_of_two_that_exclude_each_other_begins_while_the_other_goes_on() {
        let ((stopping, committing), hand) = (doing(), Hand::default());
        let stops = [(); 2].map(|()| hand.take_unless(stopping, committing).unwrap());
        for stop in stops {
            assert!(hand.take_unless(committing, stopping).is_none());
            drop(stop);
        }
        let commits = hand.take_unless(committing, stopping).unwrap();
        let mut stops = Box::pin(hand.take_after(stopping, committing));
        assert!(waits(&mut stops));
        drop(commits);
        let mut cx = Context::from_waker(Waker::noop());
        let Poll::Ready(_stops) = stops.as_mut().poll(&mut cx) else {
            panic!("nothing is being committed")
        };
        assert!(hand.take_unless(committing, stopping).is_none());
        // The same person's other thread is another matter.
        let (person, other) = (PersonId::mint(1, [1; 10]), ThreadId::mint(1, [2; 10]));
        let elsewhere = Doing::Stopping(person, other);
        let commits = hand.take_unless(Doing::Committing(person, other), elsewhere);
        assert!(commits.is_some());
    }

    /// One who carries a turn leaves it while something of it is not written
    /// yet, and lets go of the turn first. Whoever asks for both never finds it
    /// carried with nothing left to be written, whenever they ask.
    #[test]
    fn what_is_asked_for_together_is_of_one_moment() {
        let hand = Hand::default();
        let turn = TurnId::mint(1, [1; 10]);
        let (carrying, behind) = (Doing::Carrying(turn), Doing::WrittenTo(turn));
        std::thread::scope(|scope| {
            let leaves = scope.spawn(|| {
                for _ in 0..200_000 {
                    let is_behind = hand.take(behind);
                    let carries = hand.take(carrying);
                    drop(carries);
                    drop(is_behind);
                }
            });
            while !leaves.is_finished() {
                assert_ne!(hand.has_each([carrying, behind]), [true, false]);
            }
        });
        assert_eq!(hand.has_each([carrying, behind]), [false, false]);
    }

    /// How a transaction that has begun to commit goes on.
    #[derive(Clone, Copy, PartialEq, Eq)]
    enum Goes {
        Through,
        Back,
        Down,
    }

    #[tokio::test]
    async fn a_stop_waits_for_a_commit_and_no_longer_however_that_ends() {
        let folder = std::env::temp_dir().join(format!("aqua-hand-{}", std::process::id()));
        let opening = opening_in(&folder, None, &[], &clock()).unwrap();
        let ((stopping, committing), hand) = (doing(), Hand::default());
        for goes in [Goes::Through, Goes::Back, Goes::Down] {
            let (is_there, there) = tokio::sync::oneshot::channel();
            let (go_on, goes_on) = mpsc::channel::<()>();
            let of = hand.clone();
            let written = opening.store.write(Lane::Normal, move |tx| {
                let commits = of.take_unless(committing, stopping);
                let commits = commits.ok_or(StoreError::Internal)?;
                tx.after_commit(move || drop(commits));
                is_there.send(()).unwrap();
                goes_on.recv().unwrap();
                match goes {
                    Goes::Through => Ok(()),
                    Goes::Back => Err(StoreError::Unavailable),
                    // A panic that says nothing.
                    Goes::Down => std::panic::resume_unwind(Box::new(())),
                }
            });
            let mut written = Box::pin(written);
            assert!(waits(&mut written));
            there.await.unwrap();
            let mut stops = Box::pin(hand.take_after(stopping, committing));
            assert!(waits(&mut stops));
            go_on.send(()).unwrap();
            let (written, _stops) = tokio::join!(written, stops);
            assert_eq!(written.is_ok(), goes == Goes::Through);
        }
        opening.lease.release().await.unwrap();
        std::fs::remove_dir_all(&folder).unwrap();
    }
}
