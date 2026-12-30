// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a program writes, on its way to whoever reads it.
//!
//! The service keeps a bounded end of it, and is asked for the next of it
//! only when somebody reads. Whatever a program writes that was given a
//! credential passes the teller's mask before anything else is done with it,
//! and what cannot be masked is shown to nobody. None of it is stored or
//! logged.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use prima::Refusal;
use prima::task::BoxFuture;
use sanctum::{Items, Raw, Reader, Source};

use super::errors::Errors;
use super::held::{Live, lock};
use super::sessions::over_by;
use super::yields::Yields;
use crate::Opus;
use crate::core::session::Over;
use crate::locus::backends::answer::{EndedBy, Reading, Reported};
use crate::locus::backends::client::Undone;
use crate::locus::backends::message::Mode;
use crate::locus::backends::{
    Code, MAX_BUFFER_BYTES, MAX_LINE_BYTES, MAX_RECV_WAIT_MS, STDERR_END_BYTES,
};
use crate::ops::program::Way;
use crate::places::{SESSION_WAITS, Use};

/// The longest line of a process that is read. Masked, one may be longer than
/// it was.
pub(super) const LONGEST_LINE_BYTES: usize = 2 * MAX_LINE_BYTES;

/// How long the service is asked again that says nothing, and how often.
const RETRIES: u32 = 60;
const RETRY_EVERY: Duration = Duration::from_secs(1);
/// How often a process that is said to have ended may have neither its end nor
/// anything more to show. A service that has no room for an answer just now says so
/// too, and is asked again.
const NOTHING_LEFT: u32 = 5;
/// How often in a row a mask is begun anew that came to nothing.
const MASKS: u32 = 3;
/// The most bytes of one piece of what a terminal shows, as `program.output`
/// has it, and of all that is held of it here for whoever is slow.
const PIECE_BYTES: usize = 32_000;
pub(super) const TAIL_BYTES: usize = 256 * 1024;

/// What there is next of what a process writes.
#[derive(Clone, PartialEq, Eq)]
pub(super) enum Next {
    Wrote(Vec<u8>),
    /// So many of what the service had are gone before anybody read them.
    Missed(u64),
    Over(Over),
}

/// What came of a process that is said to have ended before it was asked for: how
/// much, and how often nothing did.
#[derive(Default)]
struct Left {
    bytes: usize,
    nothing: u32,
}

impl Left {
    /// Refuses a `reading` that is of no such process. One has its end to tell, or
    /// some of what the service kept of it, of which there is so much at the most.
    fn takes(&mut self, reading: &Reading<Vec<u8>>) -> Result<(), Option<Over>> {
        let bytes: usize = reading.entries.iter().map(|it| it.of.len()).sum();
        self.bytes += bytes;
        if self.bytes > MAX_BUFFER_BYTES {
            return Err(Some(Over::UNATTESTED));
        }
        if bytes > 0 || reading.ended.is_some() {
            return Ok(());
        }
        self.nothing += 1;
        Err((self.nothing >= NOTHING_LEFT).then_some(Over::UNATTESTED))
    }
}

/// What is on its way from the service, and how far it was read there.
#[derive(Default)]
struct Came {
    after: u64,
    left: Left,
    next: VecDeque<Next>,
    /// What it wrote of its errors, as it was heard to have ended by itself,
    /// until that is held for its person.
    errors: Option<(Option<Reported>, u64)>,
}

/// What the process of one session writes, as the service has it, asked for
/// as it is wanted. Whoever stops waiting has lost nothing.
struct Pulls {
    opus: Opus,
    live: Arc<Live>,
    came: Mutex<Came>,
}

/// How the end of a process that ended reads.
pub(super) fn ended_by(cause: Option<EndedBy>, exit_code: Option<u8>) -> Over {
    match cause {
        Some(EndedBy::StdinTimeout) => Over::STDIN_TIMEOUT,
        Some(EndedBy::Cap | EndedBy::Machine | EndedBy::Either) => Over::MEMORY,
        None => Over::exited(exit_code),
    }
}

impl Pulls {
    async fn pull(&self) -> Next {
        let mut unheard = 0;
        loop {
            let after = {
                let mut came = lock(&self.came);
                if let Some(next) = came.next.pop_front() {
                    return next;
                }
                came.after
            };
            let asked = tokio::select! {
                biased;
                over = self.live.is_done() => return Next::Over(over),
                asked = self.ask(after) => asked,
            };
            match asked {
                Ok(()) => unheard = 0,
                Err(Some(over)) => return Next::Over(over),
                Err(None) if unheard < RETRIES => {
                    unheard += 1;
                    tokio::time::sleep(RETRY_EVERY).await;
                }
                Err(None) => return Next::Over(Over::UNREACHED),
            }
        }
    }

    /// Asks the service once for what there is past `after`. None is where
    /// it did not say, and may if it is asked again.
    async fn ask(&self, after: u64) -> Result<(), Option<Over>> {
        let named = self.opus.process(&self.live).await;
        let Ok(named) = named else {
            return Err(self.live.over().cloned());
        };
        let locus = self.opus.loci.programs_now(self.live.athanor);
        let locus = locus.map_err(|_| None)?;
        let undone = |undone| match undone {
            Undone::Lost => None,
            // One it has no room to hear now is asked again as well.
            Undone::Refused(refused) => {
                if refused.code == Code::StaleBoot
                    && let Some(asked) = self.live.asked()
                {
                    self.opus.restarted(&locus, &asked.owner.of.boot);
                }
                over_by(refused.code)
            }
        };
        let backends = locus.backends().map_err(|_| None)?;
        let asked = self.live.asked().ok_or(None)?;
        let of = &asked.owner.of;
        // One that is said to have ended writes nothing more: what there is of it
        // is there now.
        let has_ended = self.opus.held.resumes.has_ended(self.live.id);
        let wait = if has_ended { 0 } else { MAX_RECV_WAIT_MS };
        match super::rows::mode(self.live.way) {
            Mode::Terminal => {
                let reading = backends.output(of, &named, after, wait).await;
                let reading = reading.map_err(undone)?;
                if has_ended {
                    lock(&self.came).left.takes(&reading)?;
                }
                self.comes(after, reading, |bytes| bytes);
            }
            Mode::Run => {
                let reading = backends.recv(of, &named, after, wait).await;
                self.comes(after, reading.map_err(undone)?, |line| {
                    let mut line = line.into_bytes();
                    line.push(b'\n');
                    line
                });
            }
        }
        Ok(())
    }

    /// What is to be known of its errors is held by the time that its end is
    /// told. Whoever stops waiting for it before finds both again.
    async fn stops(&self, next: Next) -> Next {
        let next = self.keeps(next);
        let Next::Over(over) = &next else {
            return next;
        };
        let errors = lock(&self.came).errors.clone();
        if let Some((errors, at)) = errors {
            let wrote = match errors {
                None => Errors::Nothing,
                Some(Reported::Kept { stderr_bytes }) => Errors::Kept(stderr_bytes),
                Some(Reported::Scratch { stderr_tail }) => {
                    let said = self.masks_errors(stderr_tail, over).await;
                    said.map_or(Errors::Unshown, Errors::Said)
                }
            };
            if lock(&self.came).errors.take().is_some() {
                self.opus.held.errors.wrote(&self.live, wrote, at);
            }
        }
        next
    }

    /// `tail`, the end of the errors of a process that ended as `over` says, as
    /// it may be shown. None where nobody can say that of it.
    async fn masks_errors(&self, tail: String, over: &Over) -> Option<String> {
        if !self.live.is_shown {
            return Some(tail);
        }
        // What is as long as it may be was cut, maybe within a credential, and
        // no mask knows the rest of one: it begins with the next line.
        let is_whole = tail.len() + char::MAX.len_utf8() <= STDERR_END_BYTES;
        let from = if is_whole { 0 } else { tail.find('\n')? + 1 };
        let raw = || {
            let cut = (!over.is_exit()).then_some(Raw::Cut);
            let data = Raw::Data(tail.as_bytes()[from..].to_vec());
            Source::new(Errs(std::iter::once(data).chain(cut).collect()))
        };
        let mut masked = masks(self, raw).await.ok()?;
        let mut said = Vec::new();
        while let Some(piece) = masked.next().await {
            said.extend(piece.ok()?);
        }
        let said = String::from_utf8_lossy(&said).into_owned();
        // Masked, it may be longer than it was.
        let past = said.chars().count().saturating_sub(STDERR_END_BYTES);
        Some(said.chars().skip(past).collect())
    }

    /// The end is there for whoever asks again.
    fn keeps(&self, next: Next) -> Next {
        if let Next::Over(_) = &next {
            let mut came = lock(&self.came);
            came.next.clear();
            came.next.push_front(next.clone());
        }
        next
    }

    fn comes<T>(&self, after: u64, mut reading: Reading<T>, bytes: impl Fn(T) -> Vec<u8>) {
        let now = self.opus.sanctum.store().now().0;
        let refused = std::mem::take(&mut reading.refused_hosts);
        self.opus.held.refuses(&self.live, refused, now);
        let mut came = lock(&self.came);
        came.after = reading.past(after);
        if reading.dropped > 0 {
            came.next.push_back(Next::Missed(reading.dropped));
        }
        let entries = reading.entries.into_iter();
        came.next
            .extend(entries.map(|entry| Next::Wrote(bytes(entry.of))));
        if let Some(mut ended) = reading.ended {
            let errors = ended.errors.take();
            // Whoever ends a session finds that first. At its terminal its
            // person sees what a program writes, and a brain's driver says why
            // it ended.
            if self.live.way == Way::Mcp && self.live.over().is_none() {
                came.errors = Some((errors, now));
            }
            let over = ended_by(ended.ended_by, ended.exit_code);
            came.next.push_back(Next::Over(over));
        }
    }
}

/// One unbroken run of it, on its way through the teller's mask. It stops
/// before what is no part of it, and leaves that where it is.
struct Unbroken {
    pulls: Arc<Pulls>,
    is_cut: bool,
}

impl Items<Raw> for Unbroken {
    fn next(&mut self) -> BoxFuture<'_, Option<Raw>> {
        Box::pin(async move {
            if self.is_cut {
                return None;
            }
            match self.pulls.pull().await {
                Next::Wrote(bytes) => Some(Raw::Data(bytes)),
                stop => {
                    // What a program wrote that ended by itself is whole.
                    // Anything else may stop within a credential.
                    let whole = matches!(&stop, Next::Over(over) if over.is_exit());
                    lock(&self.pulls.came).next.push_front(stop);
                    self.is_cut = true;
                    (!whole).then_some(Raw::Cut)
                }
            }
        })
    }
}

/// What a process wrote of its errors, on its way through the same mask.
struct Errs(VecDeque<Raw>);

impl Items<Raw> for Errs {
    fn next(&mut self) -> BoxFuture<'_, Option<Raw>> {
        let next = self.0.pop_front();
        Box::pin(async move { next })
    }
}

/// What there is next of what a process writes in lines.
#[derive(Clone, PartialEq, Eq)]
pub(super) enum Line {
    /// One line, whole and without its end.
    Said(Vec<u8>),
    Over(Over),
}

/// What one process writes, as it may be shown.
pub(super) struct Written {
    pulls: Arc<Pulls>,
    /// What came of a line that is not whole yet.
    begun: Vec<u8>,
    /// Up to where no line ends in it.
    looked: usize,
    /// The mask it goes through now, for one that is given a credential.
    masked: Option<Source<Result<Vec<u8>, Refusal>>>,
    /// How many masks in a row came to nothing.
    failed: u32,
}

impl Written {
    pub(super) fn of(opus: &Opus, live: &Arc<Live>) -> Self {
        Self {
            pulls: Arc::new(Pulls {
                opus: opus.clone(),
                live: live.clone(),
                came: Mutex::default(),
            }),
            begun: Vec::new(),
            looked: 0,
            masked: None,
            failed: 0,
        }
    }

    /// The next line of a process that is spoken to in lines. Whoever speaks
    /// with it counts on every one: with one that was lost it is over.
    pub(super) async fn line(&mut self) -> Line {
        loop {
            let ends = self.begun[self.looked..].iter().position(|b| *b == b'\n');
            if ends.map_or(self.begun.len(), |at| self.looked + at) > LONGEST_LINE_BYTES {
                return self.breaks(Over::TOO_LARGE);
            }
            if let Some(at) = ends {
                let rest = self.begun.split_off(self.looked + at + 1);
                let mut line = std::mem::replace(&mut self.begun, rest);
                line.pop();
                self.looked = 0;
                return Line::Said(line);
            }
            self.looked = self.begun.len();
            match self.next().await {
                Next::Wrote(bytes) => self.begun.extend(bytes),
                Next::Missed(_) => return self.breaks(Over::driver("dropped")),
                Next::Over(over) => return Line::Over(over),
            }
        }
    }

    fn breaks(&self, over: Over) -> Line {
        self.pulls.keeps(Next::Over(over.clone()));
        Line::Over(over)
    }

    /// The next of it. Once it is over it says so each time.
    pub(super) async fn next(&mut self) -> Next {
        if !self.pulls.live.is_shown {
            let next = self.pulls.pull().await;
            return self.pulls.stops(next).await;
        }
        loop {
            if self.masked.is_none() {
                let stop = {
                    let mut came = lock(&self.pulls.came);
                    let is_stop = |next: &Next| !matches!(next, Next::Wrote(_));
                    let stops = came.next.front().is_some_and(is_stop);
                    stops.then(|| came.next.pop_front()).flatten()
                };
                if let Some(stop) = stop {
                    return self.pulls.stops(stop).await;
                }
                let raw = || {
                    Source::new(Unbroken {
                        pulls: self.pulls.clone(),
                        is_cut: false,
                    })
                };
                match masks(&self.pulls, raw).await {
                    Ok(masked) => self.masked = Some(masked),
                    Err(over) => return self.pulls.stops(Next::Over(over)).await,
                }
            }
            let Some(masked) = &mut self.masked else {
                continue;
            };
            match masked.next().await {
                Some(Ok(bytes)) => {
                    self.failed = 0;
                    if !bytes.is_empty() {
                        return Next::Wrote(bytes);
                    }
                }
                None => self.masked = None,
                // What was on its way through it is shown to nobody.
                Some(Err(_)) => {
                    self.masked = None;
                    self.failed += 1;
                    if self.failed >= MASKS {
                        return self.pulls.stops(Next::Over(Over::UNSHOWN)).await;
                    }
                    return Next::Missed(1);
                }
            }
        }
    }
}

/// Begins to mask what is `raw`, once the process runs: whom it was shown to is
/// written down by then.
async fn masks(
    pulls: &Pulls,
    raw: impl Fn() -> Source<Raw>,
) -> Result<Source<Result<Vec<u8>, Refusal>>, Over> {
    let live = &pulls.live;
    for tried in 0..MASKS {
        if tried > 0 {
            tokio::time::sleep(RETRY_EVERY).await;
        }
        if let Some(over) = live.over() {
            return Err(over.clone());
        }
        let ready = pulls.opus.process(live).await;
        if let (Ok(_), Some(asked)) = (ready, live.asked()) {
            let of = Reader::Session(asked.owner.of.clone());
            // What is at nothing gives its own up to whoever has work.
            let (opus, rested) = (&pulls.opus, Yields(&pulls.opus));
            let place = opus.place_beside(live.person, Use::Stream, SESSION_WAITS, &rested);
            let place = place.await.map_err(|_| Over::BUSY)?;
            let masked = place.masks(of, raw()).await;
            // What it was shown is forgotten once its session is over. A mask
            // that was begun after may know nothing of it.
            if let (Ok(masked), None) = (masked, live.over()) {
                return Ok(masked.masked);
            }
        }
        if let Some(over) = live.over() {
            return Err(over.clone());
        }
    }
    Err(Over::UNSHOWN)
}

/// The end of what a terminal showed, for whoever reads it, each at their
/// own pace. Its pieces are numbered from 1 over all there ever were, with
/// those nobody was in time for.
#[derive(Default)]
pub(super) struct Tail(Mutex<Shown>);

#[derive(Default)]
struct Shown {
    pieces: VecDeque<Vec<u8>>,
    bytes: usize,
    /// The number of the last piece there was.
    last: u64,
    over: Option<Over>,
}

/// What a reader at one place of a terminal is given next.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Told {
    Piece(Vec<u8>),
    Missed(u64),
    Over(Over),
}

impl Tail {
    pub(super) fn takes(&self, next: Next) {
        let mut shown = lock(&self.0);
        match next {
            Next::Wrote(bytes) => {
                for piece in bytes.chunks(PIECE_BYTES) {
                    shown.bytes += piece.len();
                    shown.pieces.push_back(piece.to_vec());
                    shown.last += 1;
                }
                while shown.bytes > TAIL_BYTES
                    && let Some(oldest) = shown.pieces.pop_front()
                {
                    shown.bytes -= oldest.len();
                }
            }
            // What is held no longer leads to what comes next. A reader is
            // told of all of it that was not in time.
            Next::Missed(missed) => {
                shown.pieces.clear();
                shown.bytes = 0;
                shown.last += missed;
            }
            Next::Over(over) => {
                shown.over.get_or_insert(over);
            }
        }
    }

    /// The place of whoever reads from the oldest piece there is, or goes on
    /// after the piece `after`.
    pub(super) fn begins(&self, after: Option<u64>) -> u64 {
        let shown = lock(&self.0);
        let oldest = shown.last - shown.pieces.len() as u64;
        after.map_or(oldest, |after| after.min(shown.last))
    }

    /// What comes after `place`, with the place it leads to. None where that
    /// is still to be written.
    pub(super) fn after(&self, place: u64) -> Option<(u64, Told)> {
        let shown = lock(&self.0);
        let before = shown.last - shown.pieces.len() as u64;
        if place < before {
            return Some((before, Told::Missed(before - place)));
        }
        let at = usize::try_from(place - before).ok()?;
        match shown.pieces.get(at) {
            Some(piece) => Some((place + 1, Told::Piece(piece.clone()))),
            None => {
                let over = shown.over.clone()?;
                Some((place + 1, Told::Over(over)))
            }
        }
    }
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;
    use crate::locus::backends::answer::{Ended, Entry};
    use crate::places::Place;

    /// A mask that says nothing, at its place.
    struct Quiet(#[expect(dead_code, reason = "it is had")] Place);

    impl Items<Result<Vec<u8>, Refusal>> for Quiet {
        fn next(&mut self) -> BoxFuture<'_, Option<Result<Vec<u8>, Refusal>>> {
            Box::pin(std::future::pending())
        }
    }

    /// What `live` writes, which is nothing, masked at `place`.
    pub(in crate::programs) fn quiet(opus: &Opus, live: &Arc<Live>, place: Place) -> Written {
        Written {
            masked: Some(Source::new(Quiet(place))),
            ..Written::of(opus, live)
        }
    }

    /// A process that ended has no more left than a service keeps, and has either
    /// that or its end to tell, but for the few times that there is no room to.
    #[test]
    fn what_was_left_of_a_process_comes_to_an_end() {
        let reading = |bytes: usize, has_ended: bool| Reading {
            entries: (bytes > 0)
                .then(|| Entry {
                    seq: 1,
                    of: vec![b'x'; bytes],
                })
                .into_iter()
                .collect(),
            dropped: 0,
            refused_hosts: Vec::new(),
            ended: has_ended.then_some(Ended {
                exit_code: Some(0),
                ended_by: None,
                errors: None,
            }),
        };
        let no = Err(Some(Over::UNATTESTED));
        let mut left = Left::default();
        assert_eq!(left.takes(&reading(MAX_BUFFER_BYTES - 1, false)), Ok(()));
        assert_eq!(left.takes(&reading(1, false)), Ok(()));
        assert_eq!(left.takes(&reading(0, true)), Ok(()));
        assert_eq!(left.takes(&reading(1, true)), no);
        let mut left = Left::default();
        for _ in 1..NOTHING_LEFT {
            assert_eq!(left.takes(&reading(0, false)), Err(None));
            // However little comes between them, they are counted.
            assert_eq!(left.takes(&reading(1, false)), Ok(()));
        }
        assert_eq!(left.takes(&reading(0, false)), no);
    }

    fn wrote(tail: &Tail, bytes: usize) {
        tail.takes(Next::Wrote(vec![b'x'; bytes]));
    }

    /// Everything after `place` that is there.
    fn read(tail: &Tail, mut place: u64) -> Vec<(u64, Told)> {
        let mut read = Vec::new();
        while let Some((next, told)) = tail.after(place) {
            let is_over = matches!(told, Told::Over(_));
            read.push((next, told));
            place = next;
            if is_over {
                break;
            }
        }
        read
    }

    fn sizes(read: &[(u64, Told)]) -> Vec<(u64, i64)> {
        let size = |told: &Told| match told {
            Told::Piece(bytes) => bytes.len() as i64,
            Told::Missed(missed) => -(*missed as i64),
            Told::Over(_) => 0,
        };
        read.iter().map(|(at, told)| (*at, size(told))).collect()
    }

    #[test]
    fn each_reader_of_a_terminal_goes_at_its_own_pace() {
        let tail = Tail::default();
        assert_eq!((tail.begins(None), tail.after(0)), (0, None));
        wrote(&tail, 3);
        wrote(&tail, PIECE_BYTES + 5);
        let all = [(1, 3), (2, PIECE_BYTES as i64), (3, 5)];
        assert_eq!(sizes(&read(&tail, tail.begins(None))), all);
        assert_eq!(sizes(&read(&tail, tail.begins(Some(2)))), all[2..]);
        // One that names a place there is not begins at the last there is.
        assert_eq!(tail.begins(Some(9)), 3);
        tail.takes(Next::Over(Over::exited(Some(0))));
        assert_eq!(read(&tail, 3), [(4, Told::Over(Over::exited(Some(0))))]);
    }

    #[test]
    fn whoever_is_slow_loses_the_oldest_and_is_told_how_much() {
        let tail = Tail::default();
        let whole = TAIL_BYTES / PIECE_BYTES;
        for _ in 0..whole + 3 {
            wrote(&tail, PIECE_BYTES);
        }
        let first = sizes(&read(&tail, 0))[0];
        assert_eq!(first, (3, -3));
        assert_eq!(read(&tail, 0).len(), 1 + whole);
        // A new reader begins at the oldest, and has missed nothing.
        assert_eq!(tail.begins(None), 3);
        // The service had some that nobody was in time for.
        tail.takes(Next::Missed(7));
        wrote(&tail, 1);
        let last = whole as u64 + 3;
        assert_eq!(sizes(&read(&tail, last)), [(last + 7, -7), (last + 8, 1)]);
        let from_first = sizes(&read(&tail, 3));
        assert_eq!(from_first, [(last + 7, 3 - last as i64 - 7), (last + 8, 1)]);
    }
}
