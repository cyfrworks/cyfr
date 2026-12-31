// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a process wrote, as the backends service keeps it until its reader
//! let go of it.

use std::collections::VecDeque;

use prima::mask::Forms;

pub(crate) use crate::locus::backends::MAX_BUFFER_BYTES;
use crate::locus::backends::answer::{Entry, Reported};
use crate::locus::backends::message::Mode;
use crate::locus::backends::{MAX_CHUNK_BYTES, MAX_LINE_BYTES, STDERR_END_BYTES};

pub(crate) const MAX_BUFFER_LINES: usize = 65_536;
/// What a line or a chunk is charged beside its bytes.
pub(crate) const LINE_CHARGE_BYTES: usize = 32;
pub(crate) const STDERR_TAIL_BYTES: usize = 65_536;
/// What is kept beyond the tail, so that a credential the cut went through is
/// found.
pub(crate) const STDERR_TAIL_SLACK_BYTES: usize = 4_096;
/// What an entry costs an answer beside what it says.
const ENTRY_COST_BYTES: usize = 32;

/// A line past its bound: its process is ended for it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct TooLong;

/// All that one process wrote: its lines, or its terminal's chunks, masked
/// and numbered from 1, and the end of its errors.
pub(super) struct Output {
    mode: Mode,
    /// The values its owner's environment holds, but the plain ones.
    secrets: Vec<String>,
    /// The most bytes it keeps for its reader.
    keeps: usize,
    /// A line whose end has not come.
    partial: Vec<u8>,
    /// All a terminal wrote, and how much of it is out, masked. It is masked
    /// from its beginning each time: a stand-in's terminals are short.
    raw: Vec<u8>,
    masked: usize,
    /// What its reader has not let go of, and what that is charged.
    pub(super) entries: VecDeque<(u64, Vec<u8>)>,
    pub(super) bytes: usize,
    pub(super) next: u64,
    pub(super) dropped: u64,
    pub(super) stderr: Vec<u8>,
    pub(super) stderr_bytes: u64,
}

impl Output {
    pub(super) fn new(mode: Mode, secrets: Vec<String>, keeps: usize) -> Self {
        Self {
            mode,
            secrets,
            keeps,
            partial: Vec::new(),
            raw: Vec::new(),
            masked: 0,
            entries: VecDeque::new(),
            bytes: 0,
            next: 1,
            dropped: 0,
            stderr: Vec::new(),
            stderr_bytes: 0,
        }
    }

    fn forms(&self) -> Forms {
        let secrets: Vec<&str> = self.secrets.iter().map(String::as_str).collect();
        Forms::of_session_values(&secrets)
    }

    pub(super) fn masked(&self, text: &str) -> String {
        String::from_utf8_lossy(&self.forms().whole(text.as_bytes())).into_owned()
    }

    fn push(&mut self, entry: Vec<u8>) {
        self.bytes += entry.len() + LINE_CHARGE_BYTES;
        self.entries.push_back((self.next, entry));
        self.next += 1;
        while self.bytes > self.keeps || self.entries.len() > MAX_BUFFER_LINES {
            self.let_go();
            self.dropped += 1;
        }
    }

    fn let_go(&mut self) {
        if let Some((_, entry)) = self.entries.pop_front() {
            self.bytes -= entry.len() + LINE_CHARGE_BYTES;
        }
    }

    /// The next of its standard output, or of its terminal's.
    pub(super) fn stdout(&mut self, written: &[u8]) -> Result<(), TooLong> {
        if self.mode == Mode::Terminal {
            self.raw.extend(written);
            let forms = self.forms();
            let whole = forms.stream().push(&self.raw);
            self.chunks(whole);
            return Ok(());
        }
        let mut rest = written;
        while let Some(at) = rest.iter().position(|b| *b == b'\n') {
            self.partial(&rest[..at])?;
            let line = std::mem::take(&mut self.partial);
            self.line(&line)?;
            rest = &rest[at + 1..];
        }
        self.partial(rest)
    }

    /// `whole` is all that is out by now.
    fn chunks(&mut self, whole: Vec<u8>) {
        for chunk in whole[self.masked..].chunks(MAX_CHUNK_BYTES) {
            self.push(chunk.to_vec());
        }
        self.masked = whole.len();
    }

    fn partial(&mut self, bytes: &[u8]) -> Result<(), TooLong> {
        if self.partial.len() + bytes.len() > MAX_LINE_BYTES {
            return Err(TooLong);
        }
        self.partial.extend(bytes);
        Ok(())
    }

    /// One line, as it is answered: what was written and what it reads as
    /// are both held to a line's bound.
    fn line(&mut self, written: &[u8]) -> Result<(), TooLong> {
        let kept = written.iter().rev().skip_while(|b| **b == b'\r').count();
        let line = self.masked(&String::from_utf8_lossy(&written[..kept]));
        if line.len() > MAX_LINE_BYTES {
            return Err(TooLong);
        }
        self.push(line.into_bytes());
        Ok(())
    }

    /// The process is gone: what it had begun is all of it.
    pub(super) fn end(&mut self) -> Result<(), TooLong> {
        if self.mode == Mode::Terminal {
            let forms = self.forms();
            let mut stream = forms.stream();
            let mut whole = stream.push(&self.raw);
            whole.extend(stream.cut());
            self.chunks(whole);
            return Ok(());
        }
        match std::mem::take(&mut self.partial) {
            line if line.is_empty() => Ok(()),
            line => self.line(&line),
        }
    }

    pub(super) fn complains(&mut self, written: &[u8]) {
        self.stderr_bytes += written.len() as u64;
        self.stderr.extend(written);
        let kept = STDERR_TAIL_BYTES + STDERR_TAIL_SLACK_BYTES;
        self.stderr.drain(..self.stderr.len().saturating_sub(kept));
    }

    /// The end of its errors, with no part of a credential that was cut.
    pub(super) fn stderr_tail(&self) -> String {
        let mut masked = self.forms().whole_before_unfinished(&self.stderr);
        if self.stderr_bytes > self.stderr.len() as u64 {
            let grown = |secret: &String| (secret.len() * 10).div_ceil(8);
            let longest = self.secrets.iter().map(grown).max().unwrap_or_default();
            let cut = longest.max(STDERR_TAIL_SLACK_BYTES).min(masked.len());
            masked.drain(..cut);
        }
        masked.drain(..masked.len().saturating_sub(STDERR_TAIL_BYTES));
        String::from_utf8_lossy(&masked).into_owned()
    }

    /// What the answer that says how the process ended says of them, of one that
    /// keeps its home or does not.
    pub(super) fn errors(&self, keeps: bool) -> Option<Reported> {
        if self.mode == Mode::Terminal || self.stderr_bytes == 0 {
            return None;
        }
        if keeps {
            let stderr_bytes = self.stderr_bytes;
            return Some(Reported::Kept { stderr_bytes });
        }
        let tail = self.stderr_tail();
        let mut cut = tail.len().saturating_sub(STDERR_END_BYTES);
        while !tail.is_char_boundary(cut) {
            cut += 1;
        }
        let stderr_tail = tail[cut..].to_owned();
        Some(Reported::Scratch { stderr_tail })
    }

    pub(super) fn is_past(&self, after: u64) -> bool {
        self.entries.back().is_some_and(|(seq, _)| *seq > after)
    }

    /// What an entry costs an answer of its kind.
    fn cost(&self, entry: &[u8]) -> usize {
        let written = match self.mode {
            Mode::Terminal => entry.len().div_ceil(3) * 4,
            Mode::Run => {
                let one = |b: &u8| match b {
                    b'"' | b'\\' | 8 | b'\t' | b'\n' | 12 | b'\r' => 2,
                    0..0x20 => 6,
                    _ => 1,
                };
                2 + entry.iter().map(one).sum::<usize>()
            }
        };
        written + ENTRY_COST_BYTES
    }

    /// Lets go of all up to `after`, and answers what is past it: the first,
    /// and each next one that `most` has room for with those before; what
    /// they cost; and how many before the first are gone.
    pub(super) fn take(&mut self, after: u64, most: usize) -> (Vec<Entry<Vec<u8>>>, usize, u64) {
        while self.entries.front().is_some_and(|(seq, _)| *seq <= after) {
            self.let_go();
        }
        let first = self.entries.front().map_or(self.next, |(seq, _)| *seq);
        let (mut taken, mut cost) = (Vec::new(), 0);
        for (seq, entry) in &self.entries {
            let next = self.cost(entry);
            if !taken.is_empty() && cost + next > most {
                break;
            }
            cost += next;
            taken.push(Entry {
                seq: *seq,
                of: entry.clone(),
            });
        }
        (taken, cost, first.saturating_sub(after + 1))
    }
}
