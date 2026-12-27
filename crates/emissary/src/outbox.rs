// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What one socket still has to say, in three lanes: what is in a lower one
//! goes out before anything in a higher one, however long that has waited.
//!
//! A stream's items are only ever put here against credit its reader gave,
//! so the two higher lanes hold no more than was asked for. The first is
//! given none and needs none: a reader that leaves too much of it lying is
//! let go.

use std::collections::VecDeque;
use std::sync::{Mutex, MutexGuard, PoisonError};

use prima::op::Lane;
use tokio::sync::Notify;

use crate::socket::Closing;

/// The most that waits in the first lane before the socket is closed.
pub(crate) const MAX_SYSTEM_PENDING: usize = 32;
/// How much waits in a higher lane before whoever fills it by the item, and
/// not against credit, waits too (`Outbox::room`).
const ROOM: usize = 32;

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

#[derive(Default)]
struct State {
    lanes: [VecDeque<Queued>; 3],
    /// Nothing is added once this is set.
    closing: Option<Closing>,
}

#[derive(Default)]
pub(crate) struct Outbox {
    state: Mutex<State>,
    /// There is something to write.
    filled: Notify,
    /// Something was written, or never will be.
    written: Notify,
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
            self.lanes.iter_mut().for_each(VecDeque::clear);
            let last = last.map(|text| Queued {
                of: None,
                saying: Saying::Text(text),
            });
            self.lanes[0].extend(last);
            self.closing = Some(why);
        }
    }

    fn add(&mut self, lane: Lane, queued: Queued) {
        if self.closing.is_some() {
            return;
        }
        let system = &self.lanes[0];
        if lane == Lane::System && system.len() >= MAX_SYSTEM_PENDING {
            return self.close(None, Closing::Overrun);
        }
        self.lanes[index(lane)].push_back(queued);
    }

    fn next(&mut self) -> Option<Saying> {
        let next = self.lanes.iter_mut().find_map(VecDeque::pop_front);
        next.map(|queued| queued.saying)
            .or(self.closing.map(Saying::Close))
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

    /// Says `text` unless `lane` has no room for it: what nobody was promised
    /// is not kept for a reader that falls behind. Whether it was said.
    pub(crate) fn say_if_room(&self, lane: Lane, text: String) -> bool {
        let has_room = self.state().lanes[index(lane)].len() < ROOM;
        if has_room {
            self.say(lane, text);
        }
        has_room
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
        self.change(|state| {
            for lane in &mut state.lanes {
                lane.retain(|queued| queued.of != Some(of));
            }
        });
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

    /// Ready once `lane` has room for one more by somebody who was given no
    /// credit for it.
    pub(crate) async fn room(&self, lane: Lane) {
        loop {
            let mut written = std::pin::pin!(self.written.notified());
            written.as_mut().enable();
            {
                let state = self.state();
                if state.closing.is_some() || state.lanes[index(lane)].len() < ROOM {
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

    #[test]
    fn whoever_has_no_credit_waits_for_room() {
        let outbox = Outbox::default();
        for n in 0..ROOM {
            assert!(ready(outbox.room(Lane::Interactive)).is_some());
            outbox.say(Lane::Interactive, n.to_string());
        }
        let mut waits = pin!(outbox.room(Lane::Interactive));
        let mut cx = Context::from_waker(Waker::noop());
        assert!(waits.as_mut().poll(&mut cx).is_pending());
        assert!(ready(outbox.room(Lane::Bulk)).is_some());
        ready(outbox.next()).unwrap();
        assert!(waits.as_mut().poll(&mut cx).is_ready());
        // What nobody was promised is not put where there is no room.
        outbox.say(Lane::Interactive, "full again".to_owned());
        assert!(!outbox.say_if_room(Lane::Interactive, "one more".to_owned()));
        assert!(outbox.say_if_room(Lane::Bulk, "elsewhere".to_owned()));
        // Nobody waits for a socket that closes.
        assert!(ready(outbox.room(Lane::Interactive)).is_none());
        outbox.close(None, Closing::GoingAway);
        assert!(ready(outbox.room(Lane::Interactive)).is_some());
    }
}
