// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What one socket still has to say, in three lanes: what is in a lower one
//! goes out before anything in a higher one, however long that has waited.
//!
//! A stream's items are only ever put here against credit its reader gave.
//! The first lane is given none and needs none. A reader that leaves too much
//! lying, of the first lane or of all three, is let go: it comes back and
//! reads its streams on from where it was.

use std::collections::VecDeque;
use std::sync::{Mutex, MutexGuard, PoisonError};

use prima::op::Lane;
use tokio::sync::Notify;

use crate::socket::{Closing, MAX_SYNC_FRAME_BYTES};

/// The most that waits in the first lane before the socket is closed.
pub(crate) const MAX_SYSTEM_PENDING: usize = 32;
/// The most bytes that wait in all three lanes before the socket is closed:
/// what the first lane holds when it is full of the largest frames.
const MAX_WAITING_BYTES: usize = MAX_SYSTEM_PENDING * (MAX_SYNC_FRAME_BYTES + size_of::<Queued>());

/// One thing to be written.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Saying {
    Text(String),
    Pong(Vec<u8>),
    /// The last thing: the socket closes, and why.
    Close(Closing),
}

struct Queued {
    /// The stream it is an item of.
    of: Option<u64>,
    saying: Saying,
}

impl Queued {
    /// What it takes of the home while it waits: the least of them is not
    /// for nothing.
    fn bytes(&self) -> usize {
        let said = match &self.saying {
            Saying::Text(text) => text.len(),
            Saying::Pong(ping) => ping.len(),
            Saying::Close(_) => 0,
        };
        size_of::<Self>() + said
    }
}

#[derive(Default)]
struct State {
    lanes: [VecDeque<Queued>; 3],
    /// What all of the lanes hold.
    bytes: usize,
    /// Nothing is added once this is set.
    closing: Option<Closing>,
    /// The stream whose item was taken last to be written, if it is one's.
    writing: Option<u64>,
    /// The right by which what was taken last was read has ended.
    is_revoked: bool,
}

#[derive(Default)]
pub(crate) struct Outbox {
    state: Mutex<State>,
    /// There is something to write.
    filled: Notify,
    /// Something was written, or never will be.
    written: Notify,
    /// What is being written is so no longer by any right.
    revoked: Notify,
}

const fn index(lane: Lane) -> usize {
    match lane {
        Lane::System => 0,
        Lane::Interactive => 1,
        Lane::Bulk => 2,
    }
}

impl State {
    fn close(&mut self, last: Option<String>, why: Closing) {
        if self.closing.is_none() {
            self.lanes = Default::default();
            self.bytes = 0;
            if let Some(text) = last {
                let (of, saying) = (None, Saying::Text(text));
                self.put(Lane::System, Queued { of, saying });
            }
            self.closing = Some(why);
        }
    }

    fn put(&mut self, lane: Lane, queued: Queued) {
        self.bytes += queued.bytes();
        self.lanes[index(lane)].push_back(queued);
    }

    fn add(&mut self, lane: Lane, queued: Queued) {
        if self.closing.is_some() {
            return;
        }
        let is_full = lane == Lane::System && self.lanes[0].len() >= MAX_SYSTEM_PENDING;
        if is_full || self.bytes + queued.bytes() > MAX_WAITING_BYTES {
            return self.close(None, Closing::Overrun);
        }
        self.put(lane, queued);
    }

    fn next(&mut self) -> Option<Saying> {
        let next = self.lanes.iter_mut().find_map(VecDeque::pop_front);
        self.bytes -= next.as_ref().map_or(0, Queued::bytes);
        self.writing = next.as_ref().and_then(|queued| queued.of);
        self.is_revoked = false;
        next.map(|queued| queued.saying)
            .or(self.closing.map(Saying::Close))
    }

    fn drop_items(&mut self, of: u64) {
        for lane in &mut self.lanes {
            lane.retain(|queued| queued.of != Some(of));
        }
        self.bytes = self.lanes.iter().flatten().map(Queued::bytes).sum();
    }
}

impl Outbox {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn change(&self, change: impl FnOnce(&mut State)) {
        change(&mut self.state());
        self.filled.notify_one();
        self.written.notify_waiters();
    }

    /// Says `text`, which is no stream's.
    pub(crate) fn say(&self, lane: Lane, text: String) {
        let (of, saying) = (None, Saying::Text(text));
        self.change(|state| state.add(lane, Queued { of, saying }));
    }

    /// Sends a client's ping back.
    pub(crate) fn pong(&self, ping: Vec<u8>) {
        let (of, saying) = (None, Saying::Pong(ping));
        self.change(|state| state.add(Lane::System, Queued { of, saying }));
    }

    /// Says an item of the stream `of`.
    pub(crate) fn item(&self, lane: Lane, of: u64, text: String) {
        let (of, saying) = (Some(of), Saying::Text(text));
        self.change(|state| state.add(lane, Queued { of, saying }));
    }

    /// Takes back every item of the stream `of` that was not written.
    pub(crate) fn drop_items(&self, of: u64) {
        self.change(|state| state.drop_items(of));
    }

    /// Takes back every item of the stream `of`, whose right has ended. One
    /// that is being written may not be read much longer.
    pub(crate) fn revoke_items(&self, of: u64) {
        self.change(|state| {
            state.drop_items(of);
            state.is_revoked |= state.writing == Some(of);
        });
        self.revoked.notify_one();
    }

    /// The same of all there is: the right its reader has the socket by has
    /// ended. They are told `last`, and it closes.
    pub(crate) fn revoke(&self, last: String) {
        self.change(|state| {
            state.is_revoked = true;
            state.close(Some(last), Closing::Done);
        });
        self.revoked.notify_one();
    }

    /// Ready once what was taken last is written by a right that has ended.
    pub(crate) async fn is_revoked(&self) {
        loop {
            // One that is revoked meanwhile is ready at once.
            let revoked = self.revoked.notified();
            if self.state().is_revoked {
                return;
            }
            revoked.await;
        }
    }

    /// Says `last` and closes the socket. Nothing that waited is written, and
    /// nothing is added. Only the first closing counts.
    pub(crate) fn close(&self, last: Option<String>, why: Closing) {
        self.change(|state| state.close(last, why));
    }

    /// What is written next. It answers `Close` last, again and again.
    pub(crate) async fn next(&self) -> Saying {
        loop {
            // One that is filled meanwhile is ready at once.
            let filled = self.filled.notified();
            if let Some(next) = self.state().next() {
                self.written.notify_waiters();
                return next;
            }
            filled.await;
        }
    }

    /// Ready once nothing waits in the first lane any more: all of it was
    /// taken to be written, or the socket closes.
    pub(crate) async fn settled(&self) {
        loop {
            let mut written = std::pin::pin!(self.written.notified());
            written.as_mut().enable();
            {
                let state = self.state();
                if state.closing.is_some() || state.lanes[0].is_empty() {
                    return;
                }
            }
            written.await;
        }
    }
}

#[cfg(test)]
mod tests {
    use std::pin::pin;
    use std::task::{Context, Poll, Waker};

    use super::*;

    fn ready<T>(work: impl Future<Output = T>) -> Option<T> {
        match pin!(work).poll(&mut Context::from_waker(Waker::noop())) {
            Poll::Ready(done) => Some(done),
            Poll::Pending => None,
        }
    }

    fn text(text: &str) -> Saying {
        Saying::Text(text.to_owned())
    }

    /// Everything that would be written now, in its order.
    fn all(outbox: &Outbox) -> Vec<Saying> {
        let mut all = Vec::new();
        while let Some(next) = ready(outbox.next()) {
            let over = matches!(next, Saying::Close(_));
            all.push(next);
            if over {
                break;
            }
        }
        all
    }

    /// Every order of putting two things in each lane: what is written is
    /// always the lowest lane's, and each lane's own in the order it came.
    #[test]
    fn no_lane_is_written_before_one_below_it() {
        fn orders(left: [usize; 3], so_far: Vec<Lane>, each: &mut impl FnMut(&[Lane])) {
            if left == [0; 3] {
                return each(&so_far);
            }
            for lane in [Lane::System, Lane::Interactive, Lane::Bulk] {
                let mut left = left;
                if left[index(lane)] > 0 {
                    left[index(lane)] -= 1;
                    orders(left, [so_far.clone(), vec![lane]].concat(), each);
                }
            }
        }
        let mut seen = 0;
        orders([2; 3], Vec::new(), &mut |order| {
            // Taken as they come at every place there is, too.
            for taken_after in 0..=order.len() {
                let (outbox, mut waiting) = (Outbox::default(), Vec::new());
                for (at, lane) in order.iter().enumerate() {
                    if at == taken_after
                        && let Some(saying) = ready(outbox.next())
                    {
                        let least = *waiting.iter().min().unwrap();
                        assert_eq!(saying, text(&format!("{least:?}")));
                        let at = waiting.iter().position(|it| *it == least).unwrap();
                        waiting.remove(at);
                    }
                    outbox.say(*lane, format!("{:?}", (*lane, at)));
                    waiting.push((*lane, at));
                }
                waiting.sort_unstable();
                let written: Vec<_> = waiting.iter().map(|it| text(&format!("{it:?}"))).collect();
                assert_eq!(all(&outbox), written, "{order:?}");
                seen += 1;
            }
        });
        assert_eq!(seen, 90 * 7);
    }

    /// What waits is written as `contracts/vectors/sync_wire.json` orders
    /// it.
    #[test]
    fn what_waits_goes_out_in_the_wires_order() {
        use prima::testkit::{own_vectors, text as said};
        for case in own_vectors("sync_wire").cases("order") {
            let outbox = Outbox::default();
            for waiting in case["waiting"].as_array().unwrap() {
                let lane = match said(&waiting["lane"]) {
                    "system" => Lane::System,
                    "interactive" => Lane::Interactive,
                    "bulk" => Lane::Bulk,
                    other => panic!("{other}"),
                };
                outbox.say(lane, said(&waiting["frame"]).to_owned());
            }
            let written = case["written"].as_array().unwrap().iter();
            let written: Vec<_> = written.map(|frame| text(said(frame))).collect();
            assert_eq!(all(&outbox), written, "{}", case["why"]);
        }
    }

    #[test]
    fn a_stream_that_is_over_says_so_and_nothing_it_had_left() {
        let outbox = Outbox::default();
        for (of, said) in [(1, "a"), (2, "b"), (1, "c")] {
            outbox.item(Lane::Interactive, of, said.to_owned());
        }
        outbox.item(Lane::Bulk, 3, "d".to_owned());
        outbox.drop_items(1);
        outbox.say(Lane::Interactive, "1 is over".to_owned());
        assert_eq!(all(&outbox), ["b", "1 is over", "d"].map(text));
    }

    #[test]
    fn once_it_closes_it_says_one_last_thing() {
        let outbox = Outbox::default();
        outbox.say(Lane::System, "a".to_owned());
        outbox.item(Lane::Bulk, 1, "b".to_owned());
        outbox.close(Some("over".to_owned()), Closing::Done);
        // Whatever else comes is too late, another ending too.
        outbox.say(Lane::System, "c".to_owned());
        outbox.pong(vec![1]);
        outbox.close(Some("again".to_owned()), Closing::Protocol);
        let last = [text("over"), Saying::Close(Closing::Done)];
        assert_eq!(all(&outbox), last);
        assert_eq!(all(&outbox), last[1..]);
    }

    #[test]
    fn what_is_being_written_is_revoked_with_its_own_stream_or_with_all() {
        let outbox = Outbox::default();
        for of in [1, 2] {
            outbox.item(Lane::Interactive, of, of.to_string());
        }
        assert_eq!(ready(outbox.next()), Some(text("1")));
        outbox.revoke_items(2);
        assert_eq!(ready(outbox.is_revoked()), None);
        outbox.revoke_items(1);
        assert_eq!(ready(outbox.is_revoked()), Some(()));
        // What is written after it is another's, and nobody's.
        outbox.say(Lane::Interactive, "1 is over".to_owned());
        assert_eq!(ready(outbox.next()), Some(text("1 is over")));
        assert_eq!(ready(outbox.is_revoked()), None);
        outbox.revoke("over".to_owned());
        assert_eq!(ready(outbox.is_revoked()), Some(()));
        assert_eq!(all(&outbox), [text("over"), Saying::Close(Closing::Done)]);
    }

    #[test]
    fn the_first_lane_is_settled_once_all_of_it_was_taken_or_it_closes() {
        let outbox = Outbox::default();
        assert_eq!(ready(outbox.settled()), Some(()));
        outbox.say(Lane::Interactive, "an item".to_owned());
        assert_eq!(ready(outbox.settled()), Some(()));
        outbox.say(Lane::System, "an answer".to_owned());
        assert_eq!(ready(outbox.settled()), None);
        assert_eq!(ready(outbox.next()), Some(text("an answer")));
        assert_eq!(ready(outbox.settled()), Some(()));
        // What waits when it closes is never written: nobody waits for it.
        outbox.say(Lane::System, "another".to_owned());
        outbox.close(Some("over".to_owned()), Closing::Done);
        assert_eq!(ready(outbox.settled()), Some(()));
    }

    #[test]
    fn a_reader_that_takes_nothing_of_the_first_lane_is_let_go() {
        let outbox = Outbox::default();
        for n in 0..MAX_SYSTEM_PENDING {
            outbox.say(Lane::System, n.to_string());
        }
        assert_eq!(ready(outbox.next()), Some(text("0")));
        outbox.say(Lane::System, "one more".to_owned());
        assert_eq!(ready(outbox.next()), Some(text("1")));
        outbox.say(Lane::System, "and another".to_owned());
        outbox.say(Lane::System, "and one too many".to_owned());
        assert_eq!(all(&outbox), [Saying::Close(Closing::Overrun)]);
    }

    /// A stream that is over says so without any credit. A client may have as
    /// many end as it likes and read none of it.
    #[test]
    fn a_reader_that_takes_nothing_of_any_lane_is_let_go() {
        let outbox = Outbox::default();
        let end = crate::sync::end(1, crate::sync::REFUSED);
        let mut said = 0;
        while outbox.state().closing.is_none() {
            outbox.say(Lane::Interactive, end.clone());
            said += 1;
        }
        assert!(said * end.len() < MAX_WAITING_BYTES, "{said}");
        assert_eq!(all(&outbox), [Saying::Close(Closing::Overrun)]);
    }

    #[test]
    fn what_was_taken_or_taken_back_leaves_its_room() {
        let outbox = Outbox::default();
        let largest = || "x".repeat(MAX_SYNC_FRAME_BYTES);
        let fills = |of: u64| {
            for _ in 1..MAX_SYSTEM_PENDING {
                outbox.item(Lane::Bulk, of, largest());
            }
        };
        fills(1);
        assert_eq!(ready(outbox.next()), Some(text(&largest())));
        outbox.item(Lane::Interactive, 2, largest());
        outbox.drop_items(1);
        assert_eq!(ready(outbox.next()), Some(text(&largest())));
        assert_eq!(outbox.state().bytes, 0);
        // As many as the first lane may hold are not too many.
        fills(3);
        outbox.say(Lane::Interactive, largest());
        assert!(outbox.state().closing.is_none());
        outbox.say(Lane::Bulk, "x".to_owned());
        assert_eq!(all(&outbox), [Saying::Close(Closing::Overrun)]);
    }
}
