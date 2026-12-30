// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The run's host budget: how many posts a run has in flight, and how much
//! of the runner's memory beyond its
//! compiled reagent and its own linear memory those posts may hold.
//!
//! **Operations and posts.** A logical operation is one import call. A
//! post is one host call or fetch on the relay: a keyed retry is two posts
//! of one operation, and a child is a post from its admission until its
//! answer.
//!
//! **Permits.** Each post takes one of the run's `POSTS` permits, and a
//! fetch also one of its `FETCHES`, which are within the `POSTS`. An import
//! takes its permits in its first poll, with no await between the check and
//! the take, or is refused at once. A permit is shared between the import
//! that took it and the relay entry its post sits in (`Waiting` for a
//! call, `Owned` for a fetch, `crate::relay`): it is given back only when
//! both have let it go, so a body the guest dropped while it drains, or a
//! call the runner gave up on while its late answer is still due, keeps
//! its permit.
//!
//! **Rooms.** What a post holds is reserved as its room: its argument at
//! once, in the import's first poll, since the argument is already lifted
//! and held; then its answer's room, which waits in the line. An argument
//! that does not fit beside what the run's posts already reserve is
//! refused at once: holding it while it waited would hold memory nothing
//! counts.
//!
//! **The waiting line.** A room whose answer does not fit waits in
//! arrival order, holding its permit and its argument. The head proceeds
//! when its room fits. A room taken whole at its call, an emit's, is
//! admitted then; the call's own arguments' room, which lasts as long as
//! the call, never is. When no admitted room is left to retire and the
//! head still does not fit, the head is refused at once, and its argument
//! given back. A guest that drops a waiting call removes it, freeing its
//! argument and permit. So each waiter proceeds or is refused within the
//! time the posts ahead of it take to retire, each bounded by its own
//! timeout, and within the time the emits taken after it take: an emit
//! takes its room whole at its call, outside the line, so emits that keep
//! arriving can delay a waiter as far as the run's timeout.
//!
//! **Openings.** An answer that arrives at its import waits for the run's
//! one opening (`crate::attempt`'s lock, held from its arrival until its
//! typed value is handed to Wasmtime, never while a post waits for its
//! answer): its sealed text is opened, let go, and its value read, a large
//! answer's as raw text (`crate::wire::raw_ok`). A post's room is its
//! answer's class's ceiling: the sealed text while it waits for its turn,
//! then the typed value. What one opening holds beyond that, the opened
//! text of an answer at the largest ceiling, is one fixed term of the run
//! (`OPENING_BYTES`).
//!
//! **The derivation.** One crossing in progress, the typed lift of an
//! import's arguments before its first poll can refuse it, is at most
//! `CROSSING_BYTES`: the largest body a pinned request carries, and its
//! head at twice its fuel (a lift of tiny elements holds about twice what
//! it is charged, from the allocator). The run's host budget is
//! `HOST_BUDGET_BYTES`, and what its posts may reserve together is the
//! budget less one crossing and one opening (`RESERVE_BYTES`): raising the
//! budget by `OPENING_BYTES` gives the posts the share of a budget with no
//! opening term. The start phase (the input, its built arguments, their
//! copy and a decode) and the end phase (the result's lift and its
//! encoding) each stay within the budget, since no post is admitted before
//! the first or after the export returns.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

use prima::locus::envelope;
use prima::locus::host_api;

use crate::relay;

/// The posts a run may have in flight, fetches among them.
pub const POSTS: usize = 16;

/// The fetches a run may have in flight, within `POSTS`.
pub const FETCHES: usize = 4;

/// The size of a header's `(String, String)`, which a typed lift charges
/// for each element of a header list.
const PAIR_BYTES: u64 = 48;

/// The largest body a pinned request carries (`crate::relay::MAX_BODY_BYTES`).
pub const BODY_BYTES: u64 = relay::MAX_BODY_BYTES as u64;

/// A request's head at its bounds: 128 headers of the longest name and
/// value each with its pair, the longest URL, and a connection's name.
pub const HEAD_BYTES: u64 = host_api::MAX_HEADERS as u64
    * (PAIR_BYTES
        + host_api::MAX_HEADER_NAME_BYTES as u64
        + host_api::MAX_HEADER_VALUE_BYTES as u64)
    + host_api::MAX_URL_BYTES as u64
    + 256;

/// The hostcall fuel each store sets: what one crossing from the guest to
/// the host may allocate, and what the lift of the export's result may.
pub const FUEL_BYTES: u64 = BODY_BYTES + HEAD_BYTES;

/// The largest crossing in progress: a body at its bound, and a head at
/// twice its fuel.
pub const CROSSING_BYTES: u64 = BODY_BYTES + 2 * HEAD_BYTES;

/// The run's host budget.
pub const HOST_BUDGET_BYTES: u64 = 24 * 1024 * 1024;

/// The ceiling of a large answer's sealed text: a storage operation's or a
/// tool's (`crate::relay::MAX_BODY_BYTES`, the host answer's bound).
pub const LARGE_ANSWER_BYTES: u64 = relay::MAX_BODY_BYTES as u64;

/// What one opening holds beyond its post's room: the opened text of an
/// answer at the largest ceiling, its sealed text being base64url, a third
/// more.
pub const OPENING_BYTES: u64 = LARGE_ANSWER_BYTES / 4 * 3;

/// What a run's admitted posts may reserve together: the budget less one
/// crossing and one opening in progress.
pub const RESERVE_BYTES: u64 = HOST_BUDGET_BYTES - CROSSING_BYTES - OPENING_BYTES;

/// The ceiling of a child's output, a close's room, which its admission has at
/// least (`child_room`): one after the other, each read whole.
pub const CHILD_ANSWER_BYTES: u64 = envelope::MAX_BODY_BYTES as u64 + 64 * 1024;

/// A child's answer room, `embedded` being its call document as its admission has
/// it, a string of the answer: that sealed, a third more, beside what admits the
/// child, where that is more than its output may be.
pub const fn child_room(embedded: u64) -> u64 {
    let admission = (embedded + 64 * 1024 + 256).div_ceil(3) * 4;
    if admission > CHILD_ANSWER_BYTES {
        admission
    } else {
        CHILD_ANSWER_BYTES
    }
}

/// What a listed name holds as the typed value Wasmtime is handed: its
/// `String` and its text in an allocation of at least 32 bytes. A list of
/// names past its room is refused, never built.
pub const fn name_bytes(text: u64) -> u64 {
    24 + if text + 8 > 32 { text + 8 } else { 32 }
}

/// The ceiling of any other host answer: a pin, a token, a question, an
/// emit's acknowledgement.
pub const SMALL_ANSWER_BYTES: u64 = 64 * 1024;

/// A host call's argument room: what was lifted, and six times the JSON
/// text of its args, which together hold no more than that: the args, the
/// body written from them, the sealed body (base64url, a third more) and
/// the frame that carries it (its sealed text as base64 again, a third
/// more again, `crate::relay`'s encoder writing it straight into the
/// frame), with room for the header and the frame's members.
pub const fn call_room(lifted: u64, args_text: u64) -> u64 {
    lifted + 6 * args_text + 4096
}

/// A fetch's argument room: what was lifted (its body moves into the
/// frame's request, which clears it), and the frame that carries it, its
/// body as base64 written straight into it, with room for its head.
pub const fn fetch_room(lifted: u64) -> u64 {
    lifted + lifted.div_ceil(3) * 4 + 64 * 1024
}

/// A fetch's answer room: its head until the guest takes it, and the
/// inbox the relay holds at its credit while it streams.
pub const FETCH_ANSWER_BYTES: u64 = HEAD_BYTES + relay::INITIAL_CREDIT;

/// Why a permit or a room was refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Refused {
    /// `POSTS` posts are in flight.
    Posts,
    /// `FETCHES` fetches are in flight.
    Fetches,
    /// The argument does not fit beside what is reserved.
    Argument,
    /// The answer's room will not come: nothing admitted is left to
    /// retire, or the room is past what the run may reserve at all.
    Answer,
}

/// One run's permits and rooms.
pub struct Budget {
    state: Mutex<State>,
    limit: u64,
}

#[derive(Default)]
struct State {
    posts: usize,
    fetches: usize,
    /// Every room's bytes, admitted or waiting.
    reserved: u64,
    /// The rooms admitted and not yet retired.
    admitted: usize,
    line: VecDeque<Waiter>,
    next: u64,
}

/// A room in the line: its number, the answer room it waits for, what the
/// room holds, and its waiter's word.
struct Waiter {
    id: u64,
    bytes: u64,
    held: Arc<Mutex<Held>>,
    wake: tokio::sync::oneshot::Sender<bool>,
}

impl Budget {
    /// A run's budget, its rooms reserving at most `RESERVE_BYTES`.
    pub fn new() -> Arc<Budget> {
        Budget::with_limit(RESERVE_BYTES)
    }

    /// A budget whose rooms reserve at most `limit` (the crate's tests).
    pub fn with_limit(limit: u64) -> Arc<Budget> {
        Arc::new(Budget {
            state: Mutex::new(State::default()),
            limit,
        })
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().expect("the run's budget")
    }

    /// A post's permit, a fetch's when `fetch`, taken now or refused.
    pub fn permit(self: &Arc<Self>, fetch: bool) -> Result<Arc<Permit>, Refused> {
        let mut state = self.lock();
        if state.posts >= POSTS {
            return Err(Refused::Posts);
        }
        if fetch && state.fetches >= FETCHES {
            return Err(Refused::Fetches);
        }
        state.posts += 1;
        if fetch {
            state.fetches += 1;
        }
        Ok(Arc::new(Permit {
            budget: self.clone(),
            fetch,
        }))
    }

    /// A room holding `argument` bytes, reserved now or refused.
    pub fn room(self: &Arc<Self>, argument: u64) -> Result<Arc<Room>, Refused> {
        self.take(argument, false)
    }

    /// A post's room taken whole at its call, its answer's room within
    /// `bytes` (an emit's), reserved now and admitted at once, or refused:
    /// the line waits for it to retire as for any admitted room.
    pub fn whole_room(self: &Arc<Self>, bytes: u64) -> Result<Arc<Room>, Refused> {
        self.take(bytes, true)
    }

    fn take(self: &Arc<Self>, bytes: u64, admitted: bool) -> Result<Arc<Room>, Refused> {
        let mut state = self.lock();
        if state.reserved.saturating_add(bytes) > self.limit {
            return Err(Refused::Argument);
        }
        state.reserved += bytes;
        if admitted {
            state.admitted += 1;
        }
        let id = state.next;
        state.next += 1;
        Ok(Arc::new(Room {
            budget: self.clone(),
            id,
            held: Arc::new(Mutex::new(Held { bytes, admitted })),
        }))
    }

    /// How many posts and fetches are in flight, and the bytes reserved.
    pub fn in_flight(&self) -> (usize, usize, u64) {
        let state = self.lock();
        (state.posts, state.fetches, state.reserved)
    }

    /// Admit the line's heads that fit, and refuse the head that cannot
    /// fit while nothing admitted is left to retire, in order. Each is
    /// settled here, under the budget's lock, whether or not its waiter is
    /// still there to read its word: an admitted room holds its answer's
    /// bytes from now, and a refused one has given its argument back.
    fn settle(&self, state: &mut State) {
        while let Some(head) = state.line.front() {
            let fits = state.reserved.saturating_add(head.bytes) <= self.limit;
            if !fits && state.admitted > 0 {
                return;
            }
            let head = state.line.pop_front().expect("the head");
            let mut held = head.held.lock().expect("a room");
            if fits {
                state.reserved += head.bytes;
                state.admitted += 1;
                held.bytes += head.bytes;
                held.admitted = true;
            } else {
                state.reserved -= held.bytes;
                held.bytes = 0;
            }
            drop(held);
            let _ = head.wake.send(fits);
        }
    }
}

/// A post's permit, and a fetch's: given back when the last of the import
/// and the relay entry that hold it lets it go.
pub struct Permit {
    budget: Arc<Budget>,
    fetch: bool,
}

impl Permit {
    /// The budget this permit is of: a retry takes another from it.
    pub fn budget(&self) -> &Arc<Budget> {
        &self.budget
    }
}

impl Drop for Permit {
    fn drop(&mut self) {
        let mut state = self.budget.lock();
        state.posts -= 1;
        if self.fetch {
            state.fetches -= 1;
        }
    }
}

/// A post's room: its argument, and once admitted its answer's room;
/// given back when the last of the import and the relay entry that hold
/// it lets it go.
pub struct Room {
    budget: Arc<Budget>,
    id: u64,
    held: Arc<Mutex<Held>>,
}

struct Held {
    bytes: u64,
    admitted: bool,
}

impl Room {
    /// Wait in the line for `answer` bytes more, in arrival order: whether
    /// they came. A room past what the run may reserve at all, beside its
    /// argument, is refused at once. Dropped while it waits, the call
    /// leaves the line, and the room gives its argument back as it drops.
    pub async fn admit(&self, answer: u64) -> Result<(), Refused> {
        let waiting = {
            let mut state = self.budget.lock();
            let argument = self.held.lock().expect("a room").bytes;
            if argument.saturating_add(answer) > self.budget.limit {
                return Err(Refused::Answer);
            }
            let (wake, waiting) = tokio::sync::oneshot::channel();
            state.line.push_back(Waiter {
                id: self.id,
                bytes: answer,
                held: self.held.clone(),
                wake,
            });
            self.budget.settle(&mut state);
            waiting
        };
        // The line's own wake: `settle` sends it, under the lock, once
        // this room is admitted or refused. A wake that is lost leaves the
        // room refused.
        let leave = Leave {
            budget: &self.budget,
            id: self.id,
        };
        let admitted = waiting.await.unwrap_or(false);
        leave.done();
        if admitted {
            Ok(())
        } else {
            Err(Refused::Answer)
        }
    }

    /// Give back all but `bytes` of the room: what the post holds has
    /// shrunk (a fetch whose head the guest took holds its inbox alone).
    pub fn shrink_to(&self, bytes: u64) {
        let mut state = self.budget.lock();
        let mut held = self.held.lock().expect("a room");
        if bytes < held.bytes {
            state.reserved -= held.bytes - bytes;
            held.bytes = bytes;
            self.budget.settle(&mut state);
        }
    }

    /// The bytes the room holds.
    pub fn bytes(&self) -> u64 {
        self.held.lock().expect("a room").bytes
    }
}

impl Drop for Room {
    fn drop(&mut self) {
        let mut state = self.budget.lock();
        let held = self.held.lock().expect("a room");
        state.reserved -= held.bytes;
        if held.admitted {
            state.admitted -= 1;
        }
        drop(held);
        self.budget.settle(&mut state);
    }
}

/// A room's place in the line while its waiter waits: a waiter that goes
/// before its wake leaves the line, and the line is settled again, since
/// it may have been the head.
struct Leave<'a> {
    budget: &'a Arc<Budget>,
    id: u64,
}

impl Leave<'_> {
    fn done(self) {
        std::mem::forget(self);
    }
}

impl Drop for Leave<'_> {
    fn drop(&mut self) {
        let mut state = self.budget.lock();
        if let Some(at) = state.line.iter().position(|waiter| waiter.id == self.id) {
            state.line.remove(at);
            self.budget.settle(&mut state);
        }
    }
}
