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

use icu_normalizer::ComposingNormalizerBorrowed;
use prima::json::Document;
use serde::{Deserialize, Serialize};

use crate::cards::{has_a_sign, spelled_out};

/// The most bytes of all of it as JSON writes them, and the most parts. A card has
/// room for no more in the frame that brings it (`system.yaml`, `writes`).
pub const MAX_BYTES: usize = 65_536;
pub const MAX_PARTS: usize = 600;
/// What is kept of them for what is said beside the parts, and what stands around
/// each part's text.
const BESIDE: usize = 640;
const AROUND_A_PART: usize = r#"{"is":"left_out","text":""},"#.len();
/// The most bytes of a file that is compared with what takes its place.
pub const MAX_COMPARED: usize = 256 * 1024;
/// How many lines that stay are shown around what changes.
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
        let Some(new) = Text::of(bytes) else {
            return Self::unshown(other);
        };
        let mut card = OnCard::default();
        match there {
            There::Bytes(old) if old.len().max(bytes.len()) <= MAX_COMPARED => {
                match Text::of(old) {
                    Some(old) => {
                        card.changes(&old, &new);
                        return match card.missing {
                            0 => card.said(&new, Some(&old)),
                            _ => card.or_what_is_new(&new, &old),
                        };
                    }
                    None => card
                        .beside
                        .push("The file there now is not text, so it is not shown.".into()),
                }
            }
            There::Bytes(_) | There::TooLarge => card
                .beside
                .push("The file there now is too large to compare, so it is not shown.".into()),
            There::Unread => card
                .beside
                .push("The file there now could not be read, so it is not shown.".into()),
            There::Nothing => {}
        }
        card.adds(&new);
        card.said(&new, None)
    }

    /// `bytes` behind what is `there`, whose last lines are shown before them.
    pub fn behind(bytes: &[u8], there: There<'_>, other: &str) -> Self {
        let Some(new) = Text::of(bytes) else {
            return Self::unshown(other);
        };
        let mut card = OnCard::default();
        if let There::Bytes(old) = there
            && let Some(old) = Text::of(old)
        {
            let lines: Vec<&str> = old.lines().collect();
            let last = lines.len().saturating_sub(AROUND);
            card.leaves_out(last);
            for line in &lines[last..] {
                card.line(Is::Same, line);
            }
            // What is added goes on the line that is there.
            if !old.is_ended && !lines.is_empty() {
                card.beside
                    .push("It continues the last line of the file.".into());
            }
        }
        card.adds(&new);
        card.said(&new, None)
    }

    /// What is no text is said by what it is.
    fn unshown(other: &str) -> Self {
        Self {
            parts: Vec::new(),
            beside: Some(format!("What is written is {other}. It is not shown here.")),
        }
    }

    /// As a card brings it.
    pub(crate) fn wire(&self) -> Option<Document> {
        Document::parse(&serde_json::to_string(self).ok()?).ok()
    }
}

/// A text that somebody can read, by its lines.
struct Text<'t> {
    /// With each line ended by `\n` alone.
    plain: Cow<'t, str>,
    /// Whether each ends as Windows ends one.
    is_windows: bool,
    /// Whether its last one is ended too.
    is_ended: bool,
}

impl<'t> Text<'t> {
    /// `bytes` as one, where they are.
    fn of(bytes: &'t [u8]) -> Option<Self> {
        let text = std::str::from_utf8(bytes).ok()?;
        if text.contains('\0') {
            return None;
        }
        let ends = text.matches('\n').count();
        let is_windows = ends > 0 && text.matches("\r\n").count() == ends;
        Some(Self {
            plain: if is_windows {
                text.replace("\r\n", "\n").into()
            } else {
                text.into()
            },
            is_windows,
            is_ended: text.ends_with('\n'),
        })
    }

    fn is_empty(&self) -> bool {
        self.plain.is_empty()
    }

    /// Its lines, of which the end of the last is none.
    fn lines(&self) -> impl Iterator<Item = &str> {
        let text = &*self.plain;
        let all = (!text.is_empty()).then(|| text.strip_suffix('\n').unwrap_or(text).split('\n'));
        all.into_iter().flatten()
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

/// How `new` comes to stand in the place of `old`, line by line.
fn steps(old: &[&str], new: &[&str]) -> Vec<Step> {
    let alike = |(a, b): &(&&str, &&str)| a == b;
    let before = old.iter().zip(new).take_while(alike).count();
    let (old_left, new_left) = (&old[before..], &new[before..]);
    let after = old_left.iter().rev().zip(new_left.iter().rev());
    let after = after.take_while(alike).count();
    let (gone, come) = (
        &old_left[..old_left.len() - after],
        &new_left[..new_left.len() - after],
    );
    let mut steps: Vec<Step> = (0..before).map(Step::Stays).collect();
    steps.extend(between(gone, come).into_iter().map(|step| match step {
        Step::Stays(at) => Step::Stays(before + at),
        Step::Goes(at) => Step::Goes(before + at),
        Step::Comes(at) => Step::Comes(before + at),
    }));
    let end = new.len() - after;
    steps.extend((end..new.len()).map(Step::Stays));
    steps
}

/// The same of the lines between those that both begin and end with: by the
/// longest run of lines that both have in one order. `Stays` names a line by its
/// place in `new`.
fn between(old: &[&str], new: &[&str]) -> Vec<Step> {
    let all = || {
        let goes = (0..old.len()).map(Step::Goes);
        goes.chain((0..new.len()).map(Step::Comes)).collect()
    };
    let wide = new.len() + 1;
    if old.is_empty() || new.is_empty() || old.len().saturating_mul(new.len()) > MAX_PAIRS {
        return all();
    }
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
    /// Of what is new or goes, how many characters there is no room for.
    missing: usize,
    /// Whether there was no room for all that stays around it.
    is_cut: bool,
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
    /// One line, as far as there is room for it, with what nobody would see in it
    /// spelled out. Nothing is looked at of what does not come on the card.
    fn line(&mut self, is: Is, line: &str) {
        self.is_changed |= matches!(is, Is::New | Is::Gone);
        let goes_on = self.parts.last().is_some_and(|last| last.is == is);
        let joins = if goes_on {
            bytes_of("\n")
        } else {
            AROUND_A_PART
        };
        let is_out = self.is_full || !goes_on && self.parts.len() == MAX_PARTS;
        let room = (MAX_BYTES - BESIDE).checked_sub(self.bytes + joins);
        let fits = room.filter(|_| !is_out).map(|room| cut(line, room));
        let fits = fits.filter(|fits| line.is_empty() || !fits.is_empty());
        // Of one that is not there at all its end is missing too.
        let missing = match fits {
            Some(fits) => line[fits.len()..].chars().count(),
            None => line.chars().count() + 1,
        };
        if missing > 0 {
            self.is_full = true;
            match is {
                Is::New | Is::Gone => self.missing += missing,
                Is::Same | Is::LeftOut => self.is_cut = true,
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
            self.is_cut |= lines > 0;
            return;
        }
        let lines = match lines {
            1 => "1 unchanged line".to_owned(),
            lines => format!("{} unchanged lines", grouped(lines)),
        };
        self.line(Is::LeftOut, &lines);
    }

    /// Every line of `new`.
    fn adds(&mut self, new: &Text<'_>) {
        for line in new.lines() {
            self.line(Is::New, line);
        }
    }

    /// What changes as `new` takes the place of `old`, with a few lines around
    /// it that stay.
    fn changes(&mut self, old: &Text<'_>, new: &Text<'_>) {
        let (old, new): (Vec<&str>, Vec<&str>) = (old.lines().collect(), new.lines().collect());
        let steps = steps(&old, &new);
        let is_near = |at: usize| {
            let around = at.saturating_sub(AROUND)..steps.len().min(at + AROUND + 1);
            let changes = |step: &Step| !matches!(step, Step::Stays(_));
            steps[around].iter().any(changes)
        };
        let words = |line: &str| line.split_whitespace().collect::<Vec<_>>().join(" ");
        let gone = steps.iter().filter_map(|step| match *step {
            Step::Goes(line) => Some(words(old[line])),
            _ => None,
        });
        let gone: BTreeSet<String> = gone.filter(|it| !it.is_empty()).collect();
        self.is_spaced = steps
            .iter()
            .any(|step| matches!(*step, Step::Comes(line) if gone.contains(&words(new[line]))));
        let mut left_out = 0;
        for (at, step) in steps.iter().enumerate() {
            let (is, line) = match *step {
                Step::Stays(_) if !is_near(at) => {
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

    /// Not all of what changes has room. What is written goes before what it
    /// replaces: where that has room alone, it stands there whole.
    fn or_what_is_new(self, new: &Text<'_>, old: &Text<'_>) -> Writes {
        let mut whole = Self::default();
        whole.adds(new);
        if whole.missing > 0 {
            return self.said(new, Some(old));
        }
        let says = "Only the new text is shown. There is no room here for the old one too.";
        whole.beside.push(says.into());
        whole.said(new, None)
    }

    /// What a card shows, with what is said beside it. `old` is what `new` was
    /// compared with.
    fn said(mut self, new: &Text<'_>, old: Option<&Text<'_>>) -> Writes {
        let mut says = |what: Cow<'static, str>| self.beside.push(what);
        if new.is_empty() {
            says(if old.is_some_and(|old| !old.is_empty()) {
                "The file is emptied.".into()
            } else {
                "The file is empty.".into()
            });
        }
        match (self.missing, old) {
            (0, _) => {}
            (more, None) => {
                says(format!("{} not shown here.", characters(more, "")).into());
            }
            (more, Some(_)) => {
                says(format!("{} not shown here.", characters(more, " of what changes")).into())
            }
        }
        // Where not all that changes is there, that is said already.
        if self.is_cut && self.missing == 0 {
            says("Not all of the unchanged text around it is shown.".into());
        }
        if self.is_spaced {
            says("Some lines change only in their spaces or tabs.".into());
        }
        match self.unseen {
            0 => {}
            1 => says("1 character here is invisible. Its code is shown instead.".into()),
            many => says(
                format!(
                    "{} characters here are invisible. Their codes are shown instead.",
                    grouped(many)
                )
                .into(),
            ),
        }
        if self.is_otherwise {
            says("Some letters here are stored in an unusual form, which looks the same.".into());
        }
        // What ends a line is not seen either.
        match old.filter(|old| !old.is_empty() && !new.is_empty()) {
            None if new.is_windows => {
                says("It uses Windows line endings.".into());
            }
            Some(old) if old.is_windows != new.is_windows => {
                says(if new.is_windows {
                    "Its line endings change to those of Windows.".into()
                } else {
                    "Its line endings change from those of Windows.".into()
                });
            }
            Some(old) if old.is_ended != new.is_ended => {
                says(if new.is_ended {
                    "A line break is added at its end.".into()
                } else {
                    "The line break at its end is removed.".into()
                });
            }
            Some(_) if !self.is_changed => says("Nothing in the file changes.".into()),
            _ => {}
        }
        let beside = (!self.beside.is_empty()).then(|| self.beside.join(" "));
        Writes {
            parts: self.parts,
            beside,
        }
    }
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
