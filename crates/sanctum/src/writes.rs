// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a write would leave in a file, as the person who is asked about it
//! reads it on the card: a text line by line, and beside a file that is there
//! already what changes in that. What is no text, what there is no room for and
//! what nobody would see is said, and never left out in silence.
//!
//! It is made of the very bytes that would be written, by whoever holds them as
//! they ask. It is for reading alone: what is asked about, compared and written
//! is those bytes, which the digest of the line is of.

use std::borrow::Cow;
use std::collections::BTreeSet;
use std::fmt;
use std::mem::discriminant;
use std::ops::Range;

use icu_normalizer::ComposingNormalizerBorrowed;
use prima::json::Document;
use serde::{Deserialize, Serialize};

use crate::cards::{has_a_sign, spelled_out};

/// The most bytes of all of it as JSON writes them, and the most parts. A card has
/// room for no more in the frame that brings it (`system.yaml`, `writes`).
pub const MAX_BYTES: usize = 65_536;
pub const MAX_PARTS: usize = 600;
/// The most characters of what is said beside the parts.
pub const MAX_BESIDE: usize = 600;
/// What is kept of the bytes for that, and what stands around each part's text.
const BESIDE: usize = MAX_BESIDE + 40;
const ROOM: usize = MAX_BYTES - BESIDE;
const AROUND_A_PART: usize = r#"{"is":"left_out","text":""},"#.len();
/// The most bytes of a file that is compared with what takes its place.
pub const MAX_COMPARED: usize = 256 * 1024;
/// How many lines that stay are shown around what changes, at most.
const AROUND: usize = 3;
/// The most work it is to find which lines two texts have in common: as many
/// pairs as this are looked at. Past it all of one goes, and the other is new.
const MAX_PAIRS: usize = 1_000_000;

/// What is not spelled out though nobody sees it: a space and a tab are where a text
/// has them.
const KEPT: [char; 2] = [' ', '\t'];

/// What is at the place that is written to.
#[derive(Clone, Copy)]
pub enum There<'t> {
    Nothing,
    Bytes(&'t [u8]),
    /// More than is compared.
    TooLarge,
    /// A file that could not be read.
    Unread,
    /// One that was another each time it was read.
    Changes,
}

/// What a card shows of a write.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Writes {
    /// What is not shown of it, and what nobody would see.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    beside: Option<String>,
    parts: Vec<Part>,
}

/// Lines that stand together, and what becomes of them.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Part {
    is: Is,
    text: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Is {
    New,
    Gone,
    Same,
    /// So many lines that stay are not shown, which the home says itself.
    LeftOut,
}

/// How much it shows, and never what.
impl fmt::Debug for Writes {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{} parts of a text", self.parts.len())
    }
}

impl Writes {
    /// `bytes` in the place of what is `there`. `other` says what they are
    /// where they are no text, as "a picture of 640 by 480".
    pub fn all(bytes: &[u8], there: There<'_>, other: &str) -> Self {
        let old = match there {
            There::Bytes(old) => Text::of(old),
            There::Nothing | There::TooLarge | There::Unread | There::Changes => None,
        };
        let why = match there {
            There::Nothing => None,
            There::Bytes(_) => old.is_none().then_some("is not text"),
            There::TooLarge => Some("is too large to be compared"),
            There::Unread => Some("could not be read"),
            There::Changes => Some("keeps changing"),
        };
        let why = why.map(|why| format!("The file there now {why}, so it is not shown."));
        let mut card = OnCard::default();
        let Some(new) = Text::of(bytes) else {
            card.is_no_text("What is written", other);
            if let Some(why) = why {
                card.says(why);
            }
            // How much goes is said of what somebody could have read there.
            match old.map_or(0, |old| old.chars()) {
                0 => {}
                1 => card.says("It replaces a text of 1 character, which is not shown either."),
                many => card.says(format!(
                    "It replaces a text of {} characters, which is not shown either.",
                    grouped(many)
                )),
            }
            return card.done();
        };
        match &old {
            Some(old) if bytes.len() <= MAX_COMPARED => {
                card.changes(old, &new, between);
                if card.is_short() {
                    card = OnCard::default();
                    card.changes(old, &new, replaced);
                }
            }
            Some(old) => {
                card.says("The new text is too large to be compared with the file there now.");
                card.adds(&new);
                card.missing_old = old.chars();
            }
            None => {
                if let Some(why) = why {
                    card.says(why);
                }
                card.adds(&new);
            }
        }
        card.said(&new, old.as_ref());
        card.done()
    }

    /// `bytes` at the end of a file. None of what stands before them is shown: it
    /// is no part of what is asked, and may be another by then.
    pub fn added(bytes: &[u8], other: &str) -> Self {
        let mut card = OnCard::default();
        if bytes.is_empty() {
            card.says("Nothing is added to the file.");
            return card.done();
        }
        card.says("Added at the end of the file, whatever it holds by then.");
        match Text::of(bytes) {
            None => card.is_no_text("What is added", other),
            Some(new) => {
                card.adds(&new);
                card.said(&new, None);
            }
        }
        card.done()
    }

    /// As a card brings it.
    pub(crate) fn wire(&self) -> Option<Document> {
        Document::parse(&serde_json::to_string(self).ok()?).ok()
    }
}

/// A text that somebody can read.
struct Text<'t> {
    own: &'t str,
    /// Whether each of its lines ends as Windows ends one. None where none is ended.
    is_windows: Option<bool>,
    /// Whether its last one is ended too.
    is_ended: bool,
}

impl<'t> Text<'t> {
    /// `bytes` as one, where they are.
    fn of(bytes: &'t [u8]) -> Option<Self> {
        let own = std::str::from_utf8(bytes).ok()?;
        if own.contains('\0') {
            return None;
        }
        let ends = own.matches('\n').count();
        Some(Self {
            own,
            is_windows: (ends > 0).then(|| own.matches("\r\n").count() == ends),
            is_ended: own.ends_with('\n'),
        })
    }

    const fn is_empty(&self) -> bool {
        self.own.is_empty()
    }

    /// How many characters it has, and what ends a line is one.
    fn chars(&self) -> usize {
        let of_one = |line: Line<'_>| line.text.chars().count() + usize::from(line.is_ended);
        self.lines().map(of_one).sum()
    }

    /// Its lines, each without what ends it.
    fn lines(&self) -> impl Iterator<Item = Line<'_>> {
        let end = if self.is_windows == Some(true) {
            "\r\n"
        } else {
            "\n"
        };
        self.own.split_inclusive('\n').map(move |line| {
            let text = line.strip_suffix(end);
            Line {
                text: text.unwrap_or(line),
                is_ended: text.is_some(),
            }
        })
    }
}

#[derive(Clone, Copy)]
struct Line<'t> {
    text: &'t str,
    is_ended: bool,
}

/// Two lines are one by what they say. Only the last may not be ended, and of that
/// it is said for itself.
impl PartialEq for Line<'_> {
    fn eq(&self, other: &Self) -> bool {
        self.text == other.text
    }
}

/// What becomes of one line.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Step {
    /// The line at this place of each stays.
    Stays(usize),
    /// The line at this place of what is there goes.
    Goes(usize),
    /// The line at this place of what is written is new.
    Comes(usize),
}

/// How the lines between those that two texts begin and end with alike come to stand
/// in each other's place. `Stays` names a line by its place among the new ones.
type Middle = fn(&[Line<'_>], &[Line<'_>]) -> Vec<Step>;

/// How `new` comes to stand in the place of `old`, line by line.
fn steps(old: &[Line<'_>], new: &[Line<'_>], middle: Middle) -> Vec<Step> {
    let alike = |(a, b): &(&Line<'_>, &Line<'_>)| a == b;
    let before = old.iter().zip(new).take_while(alike).count();
    let (old_left, new_left) = (&old[before..], &new[before..]);
    let after = old_left.iter().rev().zip(new_left.iter().rev());
    let after = after.take_while(alike).count();
    let (gone, come) = (
        &old_left[..old_left.len() - after],
        &new_left[..new_left.len() - after],
    );
    let mut steps: Vec<Step> = (0..before).map(Step::Stays).collect();
    steps.extend(middle(gone, come).into_iter().map(|step| match step {
        Step::Stays(at) => Step::Stays(before + at),
        Step::Goes(at) => Step::Goes(before + at),
        Step::Comes(at) => Step::Comes(before + at),
    }));
    let end = new.len() - after;
    steps.extend((end..new.len()).map(Step::Stays));
    steps
}

/// All of one in the place of all of the other, what is new first: what is written
/// goes before what it replaces.
fn replaced(old: &[Line<'_>], new: &[Line<'_>]) -> Vec<Step> {
    let comes = (0..new.len()).map(Step::Comes);
    comes.chain((0..old.len()).map(Step::Goes)).collect()
}

/// Line by line, by the longest run of lines that both have in one order.
fn between(old: &[Line<'_>], new: &[Line<'_>]) -> Vec<Step> {
    if old.len().saturating_mul(new.len()) > MAX_PAIRS {
        return replaced(old, new);
    }
    let wide = new.len() + 1;
    // How many lines each pair of ends has in common still.
    let mut common = vec![0_u32; (old.len() + 1) * wide];
    for (i, was) in old.iter().enumerate().rev() {
        for (j, is) in new.iter().enumerate().rev() {
            common[i * wide + j] = if was == is {
                common[(i + 1) * wide + j + 1] + 1
            } else {
                common[(i + 1) * wide + j].max(common[i * wide + j + 1])
            };
        }
    }
    let (mut i, mut j, mut steps) = (0, 0, Vec::with_capacity(old.len() + new.len()));
    while i < old.len() && j < new.len() {
        if old[i] == new[j] {
            steps.push(Step::Stays(j));
            (i, j) = (i + 1, j + 1);
        } else if common[(i + 1) * wide + j] >= common[i * wide + j + 1] {
            steps.push(Step::Goes(i));
            i += 1;
        } else {
            steps.push(Step::Comes(j));
            j += 1;
        }
    }
    steps.extend((i..old.len()).map(Step::Goes));
    steps.extend((j..new.len()).map(Step::Comes));
    steps
}

/// What stands on the card so far.
#[derive(Default)]
struct OnCard {
    parts: Vec<Part>,
    /// How many bytes JSON writes them in.
    bytes: usize,
    /// How many of their characters nobody would see.
    unseen: usize,
    /// Whether some letter of them is written otherwise than it reads.
    is_otherwise: bool,
    /// How many characters there is no room for: of what is new, and of what goes.
    missing_new: usize,
    missing_old: usize,
    /// Whether some line goes and comes again with other spaces alone.
    is_spaced: bool,
    /// Nothing more is shown: what comes after a gap would read as if it stood
    /// beside what is before it.
    is_full: bool,
    /// Whether anything of it is new or goes.
    is_changed: bool,
    beside: Vec<Cow<'static, str>>,
}

impl OnCard {
    fn says(&mut self, what: impl Into<Cow<'static, str>>) {
        self.beside.push(what.into());
    }

    /// Whether there was no room for all that changes.
    const fn is_short(&self) -> bool {
        self.missing_new + self.missing_old > 0
    }

    /// One line, as far as there is room for it, with what nobody would see in it
    /// spelled out. Nothing is looked at of what does not come on the card.
    fn line(&mut self, is: Is, line: Line<'_>) {
        self.is_changed |= matches!(is, Is::New | Is::Gone);
        let goes_on = self.parts.last().is_some_and(|last| last.is == is);
        let joins = if goes_on {
            bytes_of("\n")
        } else {
            AROUND_A_PART
        };
        let is_out = self.is_full || !goes_on && self.parts.len() == MAX_PARTS;
        let room = ROOM.checked_sub(self.bytes + joins);
        let fits = room.filter(|_| !is_out).map(|room| cut(line.text, room));
        let fits = fits.filter(|fits| line.text.is_empty() || !fits.is_empty());
        // Of a line that is not there whole, its end is missing too.
        let missing = match fits.map(|fits| line.text[fits.len()..].chars().count()) {
            Some(0) => 0,
            rest => rest.unwrap_or_else(|| line.text.chars().count()) + usize::from(line.is_ended),
        };
        if missing > 0 {
            self.is_full = true;
            match is {
                Is::New => self.missing_new += missing,
                Is::Gone => self.missing_old += missing,
                // There is room for what surrounds a change, or some of that is missing.
                Is::Same | Is::LeftOut => {}
            }
        }
        let Some(fits) = fits else {
            return;
        };
        let is_unseen = |c: &char| !KEPT.contains(c) && !has_a_sign(*c);
        self.unseen += fits.chars().filter(is_unseen).count();
        self.is_otherwise |= !ComposingNormalizerBorrowed::new_nfc().is_normalized(fits);
        let shown = spelled_out(fits, &KEPT);
        self.bytes += joins + bytes_of(&shown);
        match self.parts.last_mut() {
            Some(last) if goes_on => {
                last.text.push('\n');
                last.text.push_str(&shown);
            }
            _ => self.parts.push(Part { is, text: shown }),
        }
    }

    /// Says that so many lines that stay are not shown.
    fn leaves_out(&mut self, lines: usize) {
        if lines == 0 || self.is_full {
            return;
        }
        let line = Line {
            text: &unchanged(lines),
            is_ended: true,
        };
        self.line(Is::LeftOut, line);
    }

    /// Every line of `new`.
    fn adds(&mut self, new: &Text<'_>) {
        for line in new.lines() {
            self.line(Is::New, line);
        }
    }

    /// What changes as `new` takes the place of `old`, and around it what there is
    /// room for of the lines that stay.
    fn changes(&mut self, old: &Text<'_>, new: &Text<'_>, middle: Middle) {
        let (old, new): (Vec<Line<'_>>, Vec<Line<'_>>) =
            (old.lines().collect(), new.lines().collect());
        let steps = steps(&old, &new, middle);
        let shown = shown(&steps, &old, &new);
        self.is_spaced = is_spaced(&steps, &old, &new);
        let mut left_out = 0;
        for (at, step) in steps.iter().enumerate() {
            let (is, line) = match *step {
                Step::Stays(_) if !shown[at] => {
                    left_out += 1;
                    continue;
                }
                Step::Stays(line) => (Is::Same, new[line]),
                Step::Goes(line) => (Is::Gone, old[line]),
                Step::Comes(line) => (Is::New, new[line]),
            };
            self.leaves_out(std::mem::take(&mut left_out));
            self.line(is, line);
        }
        if self.is_changed {
            self.leaves_out(left_out);
        }
    }

    /// What is brought is no text, and is said by what it is.
    fn is_no_text(&mut self, what: &str, other: &str) {
        self.says(format!("{what} is {other}. It is not shown here."));
    }

    /// What is said of `new` beside the parts, as far as they do not say it. `old` is
    /// what it takes the place of, where that is text.
    fn said(&mut self, new: &Text<'_>, old: Option<&Text<'_>>) {
        let old = old.filter(|old| !old.is_empty());
        if new.is_empty() {
            self.says(match old {
                Some(_) => "The file is emptied.",
                None => "The file is empty.",
            });
        }
        let (of_new, of_old) = match old {
            Some(_) => (" of the new text", " of the old text"),
            None => ("", ""),
        };
        for (many, of) in [(self.missing_new, of_new), (self.missing_old, of_old)] {
            if many > 0 {
                self.says(format!("{} not shown here.", characters(many, of)));
            }
        }
        if self.is_spaced {
            self.says("Some lines change only in their spaces or tabs.");
        }
        match self.unseen {
            0 => {}
            1 => self.says("1 character here is invisible. Its code is shown instead."),
            many => self.says(format!(
                "{} characters here are invisible. Their codes are shown instead.",
                grouped(many)
            )),
        }
        if self.is_otherwise {
            self.says("Some letters here are stored in an unusual form, which looks the same.");
        }
        if new.is_empty() {
            return;
        }
        // What ends a line is not seen either.
        let was = old.and_then(|old| old.is_windows);
        match (was, new.is_windows) {
            (None, Some(true)) => self.says("It uses Windows line endings."),
            (Some(false), Some(true)) => self.says("Its line endings change to those of Windows."),
            (Some(true), Some(false)) => {
                self.says("Its line endings change from those of Windows.");
            }
            _ if old.is_some_and(|old| old.is_ended == new.is_ended) && !self.is_changed => {
                self.says("Nothing in the file changes.");
            }
            _ => {}
        }
        match (old.map(|old| old.is_ended), new.is_ended) {
            (Some(true), false) => self.says("The line break at its end is removed."),
            (Some(false), true) => self.says("A line break is added at its end."),
            (_, false) => self.says("There is no line break at its end."),
            (_, true) => {}
        }
    }

    fn done(self) -> Writes {
        Writes {
            beside: (!self.beside.is_empty()).then(|| self.beside.join(" ")),
            parts: self.parts,
        }
    }
}

/// How much of a card is taken by some of its lines.
#[derive(Clone, Copy, Default)]
struct Taken {
    bytes: usize,
    parts: usize,
}

impl Taken {
    /// One line more of so many bytes, which goes on the part before it or begins one.
    fn line(&mut self, goes_on: bool, bytes: usize) {
        self.parts += usize::from(!goes_on);
        self.bytes += bytes
            + if goes_on {
                bytes_of("\n")
            } else {
                AROUND_A_PART
            };
    }

    /// A run of lines that stay, of which those `own` stand there, each by its place
    /// and its bytes, and all between them is folded to its count.
    fn of(run: &Range<usize>, own: &[(usize, usize)]) -> Self {
        let (mut taken, mut next) = (Self::default(), run.start);
        for &(at, bytes) in own {
            if at > next {
                taken.line(false, unchanged(at - next).len());
            }
            taken.line(at == next && at > run.start, bytes);
            next = at + 1;
        }
        if run.end > next {
            taken.line(false, unchanged(run.end - next).len());
        }
        taken
    }

    /// The same with `new` in the place of `old`.
    const fn with(self, new: Self, old: Self) -> Self {
        Self {
            bytes: self.bytes + new.bytes - old.bytes,
            parts: self.parts + new.parts - old.parts,
        }
    }

    const fn fits(self) -> bool {
        self.bytes <= ROOM && self.parts <= MAX_PARTS
    }
}

/// Which of the steps stand on the card as lines of their own. All that changes does.
/// Of the lines that stay, up to `AROUND` on either side of a change have what room is
/// left by that, the nearest first. Whatever does not fit is folded to its count, so no
/// line that stays takes the place of one that changes.
fn shown(steps: &[Step], old: &[Line<'_>], new: &[Line<'_>]) -> Vec<bool> {
    let bytes_at = |at: usize| {
        let line = match steps[at] {
            Step::Stays(line) | Step::Comes(line) => new[line],
            Step::Goes(line) => old[line],
        };
        bytes_of(&spelled_out(line.text, &KEPT))
    };
    let (mut taken, mut runs, mut next) = (Taken::default(), Vec::new(), 0);
    for run in steps.chunk_by(|a, b| discriminant(a) == discriminant(b)) {
        let at = next..next + run.len();
        next = at.end;
        if matches!(run[0], Step::Stays(_)) {
            taken = taken.with(Taken::of(&at, &[]), Taken::default());
            runs.push((at, Vec::new()));
        } else {
            at.clone()
                .for_each(|it| taken.line(it > at.start, bytes_at(it)));
        }
    }
    for off in 0..AROUND {
        for (run, own) in &mut runs {
            let behind = (run.start > 0).then_some(run.start + off);
            let ahead = run.end.checked_sub(off + 1);
            let ahead = ahead.filter(|_| run.end < steps.len());
            for at in [behind, ahead].into_iter().flatten() {
                if !taken.fits() || !run.contains(&at) || own.iter().any(|(it, _)| *it == at) {
                    continue;
                }
                let mut more = own.clone();
                more.push((at, bytes_at(at)));
                more.sort_unstable();
                let with = taken.with(Taken::of(run, &more), Taken::of(run, own));
                if with.fits() {
                    (taken, *own) = (with, more);
                }
            }
        }
    }
    let mut shown: Vec<bool> = steps
        .iter()
        .map(|step| !matches!(step, Step::Stays(_)))
        .collect();
    for (at, _) in runs.into_iter().flat_map(|(_, own)| own) {
        shown[at] = true;
    }
    shown
}

/// How lines that stay and are not shown are said.
fn unchanged(lines: usize) -> String {
    match lines {
        1 => "1 unchanged line".to_owned(),
        lines => format!("{} unchanged lines", grouped(lines)),
    }
}

/// Whether some line comes that reads as one that goes, and is another by its spaces
/// alone.
fn is_spaced(steps: &[Step], old: &[Line<'_>], new: &[Line<'_>]) -> bool {
    let words = |line: Line<'_>| line.text.split_whitespace().collect::<Vec<_>>().join(" ");
    let gone = steps.iter().filter_map(|step| match *step {
        Step::Goes(line) => Some(old[line]),
        Step::Stays(_) | Step::Comes(_) => None,
    });
    let (own, read): (BTreeSet<&str>, BTreeSet<String>) =
        gone.map(|line| (line.text, words(line))).unzip();
    steps.iter().any(|step| match *step {
        Step::Comes(line) => {
            let (line, words) = (new[line], words(new[line]));
            !words.is_empty() && read.contains(&words) && !own.contains(line.text)
        }
        Step::Stays(_) | Step::Goes(_) => false,
    })
}

/// How many bytes JSON writes `shown` in, between its quotes. What takes it more
/// than two is spelled out by now.
fn bytes_of(shown: &str) -> usize {
    let is_escaped = |byte: &u8| matches!(byte, b'"' | b'\\' | b'\n' | b'\t');
    shown.len() + shown.bytes().filter(|byte| is_escaped(byte)).count()
}

/// As much of the beginning of `line` as takes no more than `room` bytes as it is
/// shown: it ends within nothing that is spelled out.
fn cut(line: &str, room: usize) -> &str {
    let first = |chars: usize| {
        let ends = line.char_indices().nth(chars);
        &line[..ends.map_or(line.len(), |(at, _)| at)]
    };
    let has_room = |it: &str| bytes_of(&spelled_out(it, &KEPT)) <= room;
    let most = first(room);
    if has_room(most) {
        return most;
    }
    // One character more never takes less.
    let (mut fits, mut over) = (0, most.chars().count());
    while over - fits > 1 {
        let tried = fits.midpoint(over);
        if has_room(first(tried)) {
            fits = tried;
        } else {
            over = tried;
        }
    }
    first(fits)
}

/// So many characters more, `of` something, that are not there.
fn characters(many: usize, of: &str) -> String {
    match many {
        1 => format!("1 more character{of} is"),
        many => format!("{} more characters{of} are", grouped(many)),
    }
}

/// A number as it is read, in groups of three digits.
fn grouped(number: usize) -> String {
    let digits = number.to_string();
    let mut read = String::new();
    for (at, digit) in digits.chars().enumerate() {
        if at > 0 && (digits.len() - at).is_multiple_of(3) {
            read.push(',');
        }
        read.push(digit);
    }
    read
}

#[cfg(test)]
mod tests;
