// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What one socket still has to say, in three lanes: what is in a lower one
//! goes out before anything in a higher one, however long that has waited.
//!
//! A stream's items are only ever put here against credit its reader gave,
//! and only where there is room for them: it is kept before one is written
//! out, so that none waits anywhere else. What nobody gave credit for, as an
//! answer or that a stream is over, finds room or closes the socket: whoever
//! leaves so much lying is let go, comes back and reads its streams on from
//! where it was.
//!
//! An item keeps the right it was read by for as long as it is here, whether
//! or not its stream still goes on. Once that is over it is written no more,
//! and once the right its reader has the socket by is, nothing is but what
//! tells them so.

use std::collections::VecDeque;
use std::sync::{Mutex, MutexGuard, PoisonError};

use prima::op::Lane;
use sanctum::Ends;
use tokio::sync::Notify;
use tokio::sync::futures::Notified;

use crate::right::{Last, REVOKED_WITHIN, WRITE_WITHIN};
use crate::socket::{Closing, MAX_SYNC_FRAME_BYTES};

/// The most that waits in the first lane before the socket is closed.
pub(crate) const MAX_SYSTEM_PENDING: usize = 32;
/// The most bytes that wait in all three lanes: what the first holds when it
/// is full of the largest frames.
const MAX_WAITING_BYTES: usize = MAX_SYSTEM_PENDING * LARGEST;
/// What the largest frame takes of that.
const LARGEST: usize = MAX_SYNC_FRAME_BYTES + size_of::<Queued>();
/// The most of it that is for items: a largest frame's room is left to
/// whatever nobody gave credit for.
const MAX_ITEM_BYTES: usize = MAX_WAITING_BYTES - LARGEST;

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
    /// When the right it was read by is over. None for what is the socket's
    /// own to say, or was read by the right its reader has the socket by.
    by: Option<Ends>,
    /// Whether it is said though the right its reader has the socket by is
    /// over: the answer to whoever ended it, and that it is.
    is_last: bool,
    saying: Saying,
}

impl Queued {
    const fn own(saying: Saying) -> Self {
        Self {
            of: None,
            by: None,
            is_last: false,
            saying,
        }
    }

    const fn last(text: String) -> Self {
        let mut last = Self::own(Saying::Text(text));
        last.is_last = true;
        last
    }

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
    /// What is kept for items that are being asked for, and whether another
    /// found no room for it.
    kept: usize,
    is_wanted: bool,
    /// The right its reader has the socket by. None until that is known.
    had_by: Option<Ends>,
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
    /// When the socket is over, whatever it still has to say.
    last: Last,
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
                self.put(Lane::System, Queued::last(text));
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
        if is_full || self.bytes + self.kept + queued.bytes() > MAX_WAITING_BYTES {
            return self.close(None, Closing::Overrun);
        }
        self.put(lane, queued);
    }

    /// What is written next, which its reader may still have, and until when.
    fn next(&mut self) -> Option<(Saying, Option<Ends>)> {
        let is_over = |right: &Option<Ends>| right.as_ref().is_some_and(Ends::have_come);
        while let Some(next) = self.lanes.iter_mut().find_map(VecDeque::pop_front) {
            self.bytes -= next.bytes();
            if next.is_last || !is_over(&self.had_by) && !is_over(&next.by) {
                return Some((next.saying, next.by));
            }
        }
        self.closing.map(|why| (Saying::Close(why), None))
    }

    fn drop_items(&mut self, of: u64) {
        for lane in &mut self.lanes {
            lane.retain(|queued| queued.of != Some(of));
        }
        self.bytes = self.lanes.iter().flatten().map(Queued::bytes).sum();
    }
}

/// Room among what waits, for one item.
pub(crate) struct Kept<'a>(&'a Outbox);

impl Kept<'_> {
    /// Gives it back to `state`, which is held.
    fn is_given_back(self, state: &mut State) {
        state.kept -= LARGEST;
        std::mem::forget(self);
    }
}

impl Drop for Kept<'_> {
    fn drop(&mut self) {
        let mut state = self.0.state();
        state.kept -= LARGEST;
        let is_wanted = std::mem::take(&mut state.is_wanted);
        drop(state);
        if is_wanted {
            self.0.written.notify_waiters();
        }
    }
}

impl Outbox {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn change(&self, change: impl FnOnce(&mut State)) {
        change(&mut self.state());
        self.changed();
    }

    fn changed(&self) {
        self.filled.notify_one();
        self.written.notify_waiters();
    }

    /// Says `text`, which is no stream's.
    pub(crate) fn say(&self, lane: Lane, text: String) {
        self.change(|state| state.add(lane, Queued::own(Saying::Text(text))));
    }

    /// Sends a client's ping back.
    pub(crate) fn pong(&self, ping: Vec<u8>) {
        self.change(|state| state.add(Lane::System, Queued::own(Saying::Pong(ping))));
    }

    /// Says what is to go out though its reader's right to the socket is over
    /// by then: what they are answered who ended it.
    pub(crate) fn answers_last(&self, text: String) {
        self.change(|state| state.add(Lane::System, Queued::last(text)));
    }

    /// The right its reader has the socket by. Once that is over nothing that
    /// waits is written.
    pub(crate) fn is_had_by(&self, right: Ends) {
        self.change(|state| state.had_by = Some(right));
    }

    /// Room for the largest item there is, until it is said or this is let go
    /// of. None where there is not so much: `room` says when to ask again.
    pub(crate) fn keeps_room(&self) -> Option<Kept<'_>> {
        let mut state = self.state();
        if state.closing.is_none() && state.bytes + state.kept + LARGEST > MAX_ITEM_BYTES {
            state.is_wanted = true;
            return None;
        }
        state.kept += LARGEST;
        Some(Kept(self))
    }

    /// Says an item of the stream `of`, which was read by the right that ends
    /// with `by`, in the room that was kept for it. One of the first lane has
    /// none.
    pub(crate) fn item(
        &self,
        lane: Lane,
        of: u64,
        by: &Ends,
        (text, kept): (String, Option<Kept<'_>>),
    ) {
        let queued = Queued {
            of: Some(of),
            by: Some(by.clone()),
            ..Queued::own(Saying::Text(text))
        };
        self.change(|state| {
            if let Some(kept) = kept {
                kept.is_given_back(state);
            }
            state.add(lane, queued);
        });
    }

    /// Ready once something was written or taken back since this was asked,
    /// or never will be: there may be room.
    pub(crate) fn room(&self) -> Notified<'_> {
        self.written.notified()
    }

    /// Until when any of it may still be written.
    pub(crate) fn last(&self) -> &Last {
        &self.last
    }

    /// Takes back every item of the stream `of` that was not written.
    pub(crate) fn drop_items(&self, of: u64) {
        self.change(|state| state.drop_items(of));
    }

    /// The right its reader has the socket by is over: they are told `last`,
    /// and it closes. They have one moment for all of it, from when this was
    /// first known.
    pub(crate) fn revoke(&self, last: String) {
        self.last.leaves(REVOKED_WITHIN);
        self.close(Some(last), Closing::Done);
    }

    /// Says `last` and closes the socket. Nothing that waited is written, and
    /// nothing is added. Only the first closing counts.
    pub(crate) fn close(&self, last: Option<String>, why: Closing) {
        self.last.leaves(WRITE_WITHIN);
        self.change(|state| state.close(last, why));
    }

    /// What is written next, and when the right it was read by is over, where
    /// that is another than the socket's own. It answers `Close` last, again
    /// and again.
    pub(crate) async fn next(&self) -> (Saying, Option<Ends>) {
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

    /// What would be written next, if there is anything.
    fn next(outbox: &Outbox) -> Option<Saying> {
        ready(outbox.next()).map(|(saying, _)| saying)
    }

    /// Says an item in room that is kept for it.
    fn says(outbox: &Outbox, lane: Lane, (of, by): (u64, &Ends), said: String) {
        let kept = outbox.keeps_room();
        assert!(kept.is_some());
        outbox.item(lane, of, by, (said, kept));
    }

    fn item(outbox: &Outbox, lane: Lane, of: u64, said: &str) {
        says(outbox, lane, (of, &Ends::default()), said.to_owned());
    }

    /// Everything that would be written now, in its order.
    fn all(outbox: &Outbox) -> Vec<Saying> {
        let mut all = Vec::new();
        while let Some(next) = next(outbox) {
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
                        && let Some(saying) = next(&outbox)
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
            item(&outbox, Lane::Interactive, of, said);
        }
        item(&outbox, Lane::Bulk, 3, "d");
        outbox.drop_items(1);
        outbox.say(Lane::Interactive, "1 is over".to_owned());
        assert_eq!(all(&outbox), ["b", "1 is over", "d"].map(text));
    }

    #[test]
    fn once_it_closes_it_says_one_last_thing() {
        let outbox = Outbox::default();
        outbox.say(Lane::System, "a".to_owned());
        item(&outbox, Lane::Bulk, 1, "b");
        outbox.close(Some("over".to_owned()), Closing::Done);
        // Whatever else comes is too late, another ending too.
        outbox.say(Lane::System, "c".to_owned());
        outbox.pong(vec![1]);
        outbox.close(Some("again".to_owned()), Closing::Protocol);
        let last = [text("over"), Saying::Close(Closing::Done)];
        assert_eq!(all(&outbox), last);
        assert_eq!(all(&outbox), last[1..]);
    }

    /// The right an item was read by ends it wherever it stands, whatever
    /// became of its stream, and nothing that was read by another.
    #[test]
    fn what_was_read_by_a_right_that_is_over_is_not_written() {
        let outbox = Outbox::default();
        let (over, revoked) = prima::task::Token::new();
        let seat = Ends::by(revoked);
        for said in ["a", "b"] {
            says(&outbox, Lane::Interactive, (1, &seat), said.to_owned());
        }
        item(&outbox, Lane::Interactive, 2, "c");
        let (saying, by) = ready(outbox.next()).unwrap();
        assert_eq!(saying, text("a"));
        assert!(!by.as_ref().unwrap().have_come());
        over.cancel();
        // It is what is being written that is let go of.
        assert!(by.unwrap().have_come());
        outbox.say(Lane::Interactive, "1 is over".to_owned());
        assert_eq!(all(&outbox), ["c", "1 is over"].map(text));
        assert_eq!(outbox.state().bytes, 0);
    }

    #[test]
    fn the_first_lane_is_settled_once_all_of_it_was_taken_or_it_closes() {
        let outbox = Outbox::default();
        assert_eq!(ready(outbox.settled()), Some(()));
        outbox.say(Lane::Interactive, "an item".to_owned());
        assert_eq!(ready(outbox.settled()), Some(()));
        outbox.say(Lane::System, "an answer".to_owned());
        assert_eq!(ready(outbox.settled()), None);
        assert_eq!(next(&outbox), Some(text("an answer")));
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
        assert_eq!(next(&outbox), Some(text("0")));
        outbox.say(Lane::System, "one more".to_owned());
        assert_eq!(next(&outbox), Some(text("1")));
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

    /// Once the right its reader has the socket by is over they are written
    /// nothing that waited, but the answer to whoever ended it and that it is.
    #[test]
    fn what_waits_is_dropped_with_the_right_the_socket_is_had_by() {
        let outbox = Outbox::default();
        outbox.say(Lane::System, "ready".to_owned());
        let (over, revoked) = prima::task::Token::new();
        outbox.is_had_by(Ends::by(revoked));
        outbox.say(Lane::System, "an answer".to_owned());
        assert_eq!(next(&outbox), Some(text("ready")));
        item(&outbox, Lane::Interactive, 1, "an item");
        outbox.pong(vec![1]);
        over.cancel();
        outbox.say(Lane::System, "another answer".to_owned());
        assert_eq!(next(&outbox), None);
        assert_eq!(outbox.state().bytes, 0);
        outbox.say(Lane::System, "one more".to_owned());
        outbox.answers_last("it is ended".to_owned());
        assert_eq!(next(&outbox), Some(text("it is ended")));
        outbox.revoke("over".to_owned());
        let last = [text("over"), Saying::Close(Closing::Done)];
        assert_eq!(all(&outbox), last);
    }

    /// Room is kept for the largest item before one is asked for, and what
    /// waits is never more than its bound, with that. What nobody gave room
    /// for finds what is left to it, or closes the socket.
    #[test]
    fn room_is_kept_for_an_item_and_an_answer_has_its_own() {
        let outbox = Outbox::default();
        let by = Ends::default();
        let largest = || "x".repeat(MAX_SYNC_FRAME_BYTES);
        let fills = || {
            while let Some(kept) = outbox.keeps_room() {
                outbox.item(Lane::Bulk, 1, &by, (largest(), Some(kept)));
            }
        };
        let holds = || {
            let state = outbox.state();
            state.bytes + state.kept
        };
        fills();
        assert_eq!(holds(), MAX_ITEM_BYTES);
        let mut room = pin!(outbox.room());
        room.as_mut().enable();
        assert_eq!(ready(room.as_mut()), None);
        assert_eq!(next(&outbox), Some(text(&largest())));
        assert_eq!(ready(room), Some(()));

        // What is kept is nobody else's, and is there again once it is let
        // go of: whoever found none is told.
        let kept = outbox.keeps_room().unwrap();
        assert_eq!(holds(), MAX_ITEM_BYTES);
        let mut room = pin!(outbox.room());
        room.as_mut().enable();
        assert!(outbox.keeps_room().is_none());
        drop(kept);
        assert_eq!(ready(room), Some(()));
        fills();
        assert_eq!(holds(), MAX_ITEM_BYTES);

        outbox.say(Lane::Interactive, largest());
        assert!(outbox.state().closing.is_none());
        assert_eq!(holds(), MAX_WAITING_BYTES);
        outbox.say(Lane::Interactive, "1 is over".to_owned());
        assert_eq!(all(&outbox), [Saying::Close(Closing::Overrun)]);
        // Nothing waits for a socket that closes.
        assert!(outbox.keeps_room().is_some());
    }
}
