// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Waiting for a time, or for the first of several things, on no runtime.

use std::future::poll_fn;
use std::pin::{Pin, pin};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::{Mutex, PoisonError};
use std::task::Poll;
use std::thread;
use std::time::{Duration, Instant};

use prima::task::BoxFuture;
use tokio::sync::oneshot;

struct Alarm {
    at: Instant,
    wake: oneshot::Sender<()>,
}

/// Wakes whoever asked, once their time has come. It has a thread of its
/// own, from the first alarm on: a transaction that does not end holds up
/// the writer, and whoever keeps the lease must learn of that.
#[derive(Default)]
pub(crate) struct Alarms(Mutex<Option<mpsc::Sender<Alarm>>>);

impl Alarms {
    /// Answers after `wait`.
    pub(crate) async fn after(&self, wait: Duration) {
        let (wake, woken) = oneshot::channel();
        let at = Instant::now() + wait;
        self.set(Alarm { at, wake });
        let _ = woken.await;
    }

    /// Gives `alarm` to the thread. Where none can be started it is dropped,
    /// and whoever waits is woken too soon and not too late.
    fn set(&self, alarm: Alarm) {
        // Nothing panics while it holds this lock.
        let mut to = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        if to.is_none() {
            let (sender, asked) = mpsc::channel();
            let thread = thread::Builder::new().name("arca-alarms".to_owned());
            *to = thread.spawn(move || ring(&asked)).ok().map(|_| sender);
        }
        if let Some(to) = &*to {
            let _ = to.send(alarm);
        }
    }
}

/// Rings each alarm at its time, until there is nobody to ask for one.
fn ring(asked: &mpsc::Receiver<Alarm>) {
    let mut alarms: Vec<Alarm> = Vec::new();
    loop {
        let now = Instant::now();
        let over = |alarm: &mut Alarm| alarm.at <= now || alarm.wake.is_closed();
        for alarm in alarms.extract_if(.., over) {
            let _ = alarm.wake.send(());
        }
        let next = match alarms.iter().map(|alarm| alarm.at).min() {
            None => asked.recv().map_err(|_| RecvTimeoutError::Disconnected),
            Some(first) => asked.recv_timeout(first.saturating_duration_since(now)),
        };
        match next {
            Ok(alarm) => alarms.push(alarm),
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => return,
        }
    }
}

/// Ready once one of `waits` is.
pub(crate) async fn first(mut waits: Vec<BoxFuture<'_, ()>>) {
    poll_fn(|cx| {
        let mut ready = waits.iter_mut().map(|wait| wait.as_mut().poll(cx));
        if ready.any(|it| it.is_ready()) {
            Poll::Ready(())
        } else {
            Poll::Pending
        }
    })
    .await;
}

/// What `work` comes to, unless `wait` is over before. It can be asked for
/// again: `work` goes on where it was.
pub(crate) async fn within<T>(
    mut work: Pin<&mut impl Future<Output = T>>,
    wait: impl Future<Output = ()>,
) -> Option<T> {
    let mut wait = pin!(wait);
    poll_fn(|cx| {
        if let Poll::Ready(done) = work.as_mut().poll(cx) {
            return Poll::Ready(Some(done));
        }
        wait.as_mut().poll(cx).map(|()| None)
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn an_alarm_rings_at_its_time_whenever_it_was_asked_for() {
        let alarms = Alarms::default();
        let long = Duration::from_secs(3_600);
        let mut late = pin!(alarms.after(long));
        // The later one was asked for first, and does not hold up the other.
        assert_eq!(within(late.as_mut(), async {}).await, None);
        let began = Instant::now();
        let soon = Duration::from_millis(20);
        assert_eq!(within(late.as_mut(), alarms.after(soon)).await, None);
        assert!(began.elapsed() >= soon);
        assert_eq!(
            within(late.as_mut(), alarms.after(Duration::ZERO)).await,
            None
        );
    }

    #[test]
    fn the_thread_ends_with_whoever_could_ask_it() {
        let (to, asked) = mpsc::channel();
        let (wake, woken) = oneshot::channel();
        let at = Instant::now() + Duration::from_secs(3_600);
        to.send(Alarm { at, wake }).unwrap();
        drop(to);
        ring(&asked);
        assert!(woken.blocking_recv().is_err());
    }

    #[tokio::test]
    async fn the_first_of_several_is_enough() {
        first(vec![
            Box::pin(std::future::pending()),
            Box::pin(async {}),
            Box::pin(std::future::pending()),
        ])
        .await;
    }
}
