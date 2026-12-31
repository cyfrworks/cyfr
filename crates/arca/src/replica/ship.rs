// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Sends what is committed, and has the claim say that it is there. While
//! there is nothing to send the claim is written all the same, so that
//! whoever stands by sees that its owner is alive.
//!
//! It is one thread, and nothing it does waits for a copy that is being made.

use std::sync::{Arc, mpsc};
use std::time::{Duration, Instant};

use prima::Generation;

use crate::db::failed;
use crate::engine::Engine;
use crate::error::StoreError;
use crate::queue::Slot;
use crate::replica::bucket::{Got, If, Put, segment_key};
use crate::replica::claim::{Held, Place, Unwritten};
use crate::replica::journal::Changes;
use crate::replica::segment::{PAGES_BYTES, Segment, chained, no_chain};
use crate::replica::{Home, SETTLES_WITHIN, Shared, Signals};
use crate::store::LeaseLost;

/// How long the journal grows before the writer waits for a moment at which
/// all of it is acknowledged, where none came by itself.
const PRESSING_JOURNAL: u64 = 64 * 1024 * 1024;
/// How long it waits at the most: no longer than one long transaction.
const PRESSED: Duration = Duration::from_secs(2);

/// What the writer read of its journal, and where the lease is by it.
pub(crate) struct Read {
    pub(crate) changes: Option<Changes>,
    pub(crate) generation: Generation,
    pub(crate) fence: u64,
}

/// What was read and is not acknowledged yet. It stays as it is until it is:
/// what is committed meanwhile is of the next.
struct Pending {
    changes: Option<Changes>,
    /// The pages of each segment, and how many segments are there.
    parts: Vec<Vec<u32>>,
    sent: usize,
    /// Where the log is after the last of those.
    at: Place,
    /// Whether it was read once nobody commits any more: nothing comes after.
    is_last: bool,
}

pub(crate) struct Shipper {
    shared: Arc<Shared>,
    held: Held,
    pending: Option<Pending>,
    /// When the claim was written last.
    beaten: Instant,
}

/// However whoever sends ends, nobody waits for them after.
struct Over(Arc<Shared>);

impl Drop for Over {
    fn drop(&mut self) {
        let over = |signals: &mut Signals| (signals.is_over, signals.closes) = (true, None);
        self.0.signals(over);
    }
}

impl Shipper {
    pub(crate) fn new(shared: Arc<Shared>, held: Held) -> Self {
        Self {
            shared,
            held,
            pending: None,
            beaten: Instant::now(),
        }
    }

    pub(crate) fn run(mut self) {
        let _over = Over(self.shared.clone());
        self.goes_on();
    }

    fn goes_on(&mut self) {
        let shared = self.shared.clone();
        let pace = shared.pace;
        let mut came = Ok(());
        loop {
            // What is there to send waits for its turn and no longer, and what
            // failed is tried again soon.
            let wait = if came.is_ok() { pace.ship } else { pace.again };
            shared.waits(wait, |signals| signals.closes.is_some());
            if came.is_ok() {
                shared.waits(pace.beat.saturating_sub(wait), |signals| {
                    let asked = signals.closes.is_some() || signals.sends || signals.folds;
                    asked || signals.base.is_some() || shared.standing.owes()
                });
            }
            if shared.has_ended() {
                return;
            }
            if let Some(closes) = shared.signals(|signals| signals.closes.take()) {
                let _ = closes.send(self.closes());
                return;
            }
            came = self.turn(false).and_then(|()| self.folds());
            if came == Err(Unwritten::Unsettled) && self.beaten.elapsed() >= pace.beat {
                // What cannot be sent says nothing of whether the claim can be
                // written, and has no more time by that.
                came = self.beats().and(came);
            }
            match came {
                Err(Unwritten::Lost) => shared.standing.loses(LeaseLost::Claimed),
                Err(Unwritten::TooLarge) => shared.standing.loses(LeaseLost::Unshipped),
                Ok(()) | Err(Unwritten::Unsettled) => continue,
            }
            return;
        }
    }

    /// Sends what is committed, if anything is, and writes the claim. `last`
    /// is whether it is to be let go of, which it is with what was read since
    /// that was asked for. What was on its way before is not all there is.
    fn turn(&mut self, last: bool) -> Result<(), Unwritten> {
        let shared = self.shared.clone();
        // An opening that is past its time does not go on, though it may have
        // the claim still. The last of what it committed is sent all the same:
        // where the claim can be written nobody has it since.
        if !last && shared.holds().is_err() {
            return Err(Unwritten::Lost);
        }
        let home = shared.home();
        // What is to be folded is sent first, the lease's own among it.
        let sends = shared.signals(|signals| std::mem::take(&mut signals.sends) || signals.folds);
        let sends = sends || last;
        if let Some(home) = &home
            && self.pending.is_none()
            && (sends || shared.standing.owes())
        {
            let read = || home.workers.ask_now(Slot::Ships, false, Engine::changes);
            self.reads(last, read)?;
        }
        if let Some(home) = &home {
            self.sends(home)?;
        }
        let is_last = |pending: &Pending| pending.is_last;
        self.acknowledges(last && self.pending.as_ref().is_none_or(is_last))
    }

    /// Takes what `read` finds for what is to be sent next, and is the last
    /// there is if it says so.
    fn reads(
        &mut self,
        is_last: bool,
        read: impl FnOnce() -> Result<Read, StoreError>,
    ) -> Result<(), Unwritten> {
        let read = read().map_err(|_| Unwritten::Unsettled)?;
        let last = self.held.record.at;
        self.pending = Some(Pending {
            parts: read
                .changes
                .as_ref()
                .map(|changes| changes.parts(PAGES_BYTES))
                .unwrap_or_default(),
            changes: read.changes,
            sent: 0,
            at: Place {
                seq: last.map_or(0, |at| at.seq),
                chain: last.map_or_else(no_chain, |at| at.chain),
                bytes: last.map_or(0, |at| at.bytes),
                generation: read.generation,
                fence: read.fence,
            },
            is_last,
        });
        Ok(())
    }

    /// Sends what is not there yet of what was read.
    fn sends(&mut self, home: &Home) -> Result<(), Unwritten> {
        let generation = self.held.record.generation.get();
        let Some(pending) = &mut self.pending else {
            return Ok(());
        };
        let Some(changes) = &pending.changes else {
            return Ok(());
        };
        for numbers in &pending.parts[pending.sent..] {
            let images = changes.images(&home.journal, numbers);
            let Some(changed) = images.map_err(|_| Unwritten::Unsettled)? else {
                // What was committed is not there any more, and nothing else is
                // sent for it. The next opening begins from what is.
                self.shared.standing.loses(LeaseLost::Unshipped);
                return Err(Unwritten::Unsettled);
            };
            let segment = Segment {
                generation,
                seq: pending.at.seq + 1,
                page_size: changes.page_size,
                pages: changes.pages,
                changed,
            };
            let bytes = segment.write();
            let (bucket, key) = (&self.held.bucket, segment_key(generation, segment.seq));
            let is_there = match bucket.put(&key, &bytes, If::Absent) {
                Put::Done(_) => true,
                // Nobody else ever writes under this generation, so it is this
                // same one, of a try that nobody heard of. That is looked at:
                // what is acknowledged is what is there.
                Put::Unmet => {
                    let there = bucket.get(&key, bytes.len() as u64);
                    matches!(there, Got::Is { bytes: there, .. } if there == bytes)
                }
                Put::Unknown => false,
            };
            if !is_there {
                return Err(Unwritten::Unsettled);
            }
            pending.sent += 1;
            pending.at = Place {
                seq: segment.seq,
                chain: chained(&pending.at.chain, &bytes),
                bytes: pending.at.bytes + bytes.len() as u64,
                ..pending.at
            };
        }
        Ok(())
    }

    /// Writes the claim as it is, so that whoever looks at it sees that this
    /// opening is alive.
    fn beats(&mut self) -> Result<(), Unwritten> {
        let asked = self.shared.machine.boot_ms();
        let began = self.held.write(self.held.record.clone(), asked)?;
        self.beaten = Instant::now();
        let now = self.shared.machine.boot_ms();
        self.shared.standing.written(now, began, false);
        Ok(())
    }

    /// Has the claim name all that is there, and a copy that is whole.
    /// `lets_go` is whether nobody has the home after.
    fn acknowledges(&mut self, lets_go: bool) -> Result<(), Unwritten> {
        let shared = &self.shared;
        let base = shared.signals(|signals| signals.base);
        let at = self
            .pending
            .as_ref()
            .map(|pending| pending.at)
            .or(base.and_then(|made| made.at));
        let asked = shared.machine.boot_ms();
        let next = self.held.record.shipped(at, base.map(|made| made.base));
        let next = if lets_go { next.closed() } else { next };
        let began = self.held.write(next, asked)?;
        self.beaten = Instant::now();
        *super::lock(&shared.record) = self.held.record.clone();
        let (now, sent) = (shared.machine.boot_ms(), self.pending.take().is_some());
        shared.standing.written(now, began, sent);
        shared.signals(|signals| signals.base = signals.base.filter(|made| Some(*made) != base));
        Ok(())
    }

    /// Has the journal be folded where that is due. All of it is to be
    /// acknowledged then, and where whoever writes leaves no such moment the
    /// writer waits for one.
    fn folds(&mut self) -> Result<(), Unwritten> {
        let shared = self.shared.clone();
        let (folds, presses) = shared.signals(|signals| (signals.folds, signals.presses));
        let Some(home) = shared.home().filter(|_| folds || presses) else {
            return Ok(());
        };
        let journal = home.journal.metadata().map_or(0, |journal| journal.len());
        if !shared.standing.is_whole() && (presses || journal >= PRESSING_JOURNAL) {
            return self.presses(&home);
        }
        let folds = |engine: &Engine| {
            engine.fold();
            Ok(())
        };
        let _ = home.workers.ask_now(Slot::Ships, false, folds);
        Ok(())
    }

    /// Sends the end of the journal while the writer waits, and has it fold
    /// the whole.
    fn presses(&mut self, home: &Home) -> Result<(), Unwritten> {
        let (to, read) = mpsc::channel();
        let (done, is_done) = mpsc::channel();
        let job = move |engine: &Engine| {
            let _ = to.send(engine.changes());
            // Whether it is acknowledged is asked again before it is folded.
            let _ = is_done.recv_timeout(PRESSED);
            engine.fold();
        };
        let asked = home.workers.ask(Slot::Ships, false, Box::new(job));
        asked.map_err(|_| Unwritten::Unsettled)?;
        self.reads(false, || read.recv().unwrap_or(Err(StoreError::NotOwner)))?;
        self.sends(home)?;
        self.acknowledges(false)?;
        let _ = done.send(());
        Ok(())
    }

    /// Sends the last there is, once nobody commits any more, and lets go of
    /// the claim with it. The journal is not folded where that fails: whoever
    /// opens the home next sends it from there.
    fn closes(&mut self) -> Result<(), LeaseLost> {
        let until = Instant::now() + SETTLES_WITHIN;
        loop {
            match self.turn(true) {
                Ok(()) if !self.held.record.open => break,
                // That was what was on its way before. The rest is next.
                Ok(()) => {}
                Err(Unwritten::Lost) => return Err(LeaseLost::Claimed),
                Err(Unwritten::TooLarge) => return Err(LeaseLost::Unshipped),
                Err(Unwritten::Unsettled) if Instant::now() < until => {
                    self.shared.waits(self.shared.pace.again, |_| false);
                }
                Err(Unwritten::Unsettled) => return Err(LeaseLost::Unshipped),
            }
        }
        if let Some(home) = self.shared.home() {
            // The whole journal is acknowledged, and is folded as the file is
            // closed.
            let folds = |engine: &Engine| {
                let folds = engine.db.folds_as_it_closes(true);
                folds.map_err(|why| failed("journal", &why))
            };
            let _ = home.workers.ask_now(Slot::Ships, false, folds);
        }
        Ok(())
    }
}
