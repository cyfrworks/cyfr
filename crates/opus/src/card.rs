// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a card of a program or of a server of tools is made of, beside the
//! arguments its person is asked to sign for (`sanctum::Definitions`).

use arca::StoreError;
use prima::confirm::Detail;
use prima::json::{self, Value};
use prima::op::Bounded;
use sanctum::cards::Also;
use serde::de::DeserializeOwned;

/// The most one line of a card holds.
pub(crate) const MAX_LINE_CHARS: usize = 512;

/// The arguments the Gate read already, as it wrote them down.
pub(crate) fn said<A: DeserializeOwned + Bounded>(args: &str) -> Result<A, StoreError> {
    prima::op::read(args).map_err(|_| StoreError::Internal)
}

pub(crate) fn text(name: &'static str, label: &'static str, value: &str) -> Also {
    let value = Detail::Text(value.to_owned());
    Also { name, label, value }
}

/// The same of several, each by itself.
pub(crate) fn several(name: &'static str, label: &'static str, items: Vec<String>) -> Also {
    let value = Detail::List(items);
    Also { name, label, value }
}

/// How a part of a change stands to what was there before, in the order in
/// which a card shows them: what is allowed anew comes first.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum Stands {
    New,
    /// A credential its person took back, or changed, and gives again.
    Again,
    Before,
}

/// An argument that is a list, and what its items are called: those that
/// stay, those that are new, and those that are given again, for one that can
/// hold any. The first of each pair is what the record of the card calls them.
pub(crate) struct Listed {
    pub(crate) name: &'static str,
    pub(crate) label: &'static str,
    pub(crate) new: (&'static str, &'static str),
    pub(crate) again: Option<(&'static str, &'static str)>,
}

impl Listed {
    /// `items`, each once, under what it is by how it `stands`. Together they
    /// stand for the whole argument, whatever is new of it. Where there are
    /// none that is said.
    pub(crate) fn apart<T>(
        &self,
        items: &[T],
        stands: impl Fn(&T) -> Stands,
        written: impl Fn(&T) -> String,
    ) -> Vec<(Stands, Also)> {
        let groups = [
            (Stands::New, self.new),
            (Stands::Again, self.again.unwrap_or(self.new)),
            (Stands::Before, (self.name, self.label)),
        ];
        let shown = groups.into_iter().map(|(how, (name, label))| {
            let of_these = items.iter().filter(|it| stands(it) == how);
            let value = Detail::List(of_these.map(&written).collect());
            (how, Also { name, label, value })
        });
        let is_any = |also: &Also| !matches!(&also.value, Detail::List(items) if items.is_empty());
        let mut shown: Vec<_> = shown.filter(|(_, also)| is_any(also)).collect();
        // The argument is said here, and not once more among the others.
        match shown.last_mut() {
            Some((_, last)) => last.name = self.name,
            None => shown.push((Stands::Before, text(self.name, self.label, "None"))),
        }
        shown
    }
}

/// How one part of a definition was until now: what it is called, what is
/// said of it in words of this home's, and what its person wrote there, if
/// anything. That stands between quotes and is escaped, so that no text of
/// one part reads as another.
pub(crate) struct Was {
    pub(crate) label: String,
    pub(crate) said: String,
    pub(crate) wrote: Option<String>,
}

impl Was {
    /// It in `most` characters. What is left out of it is seen to be.
    fn line(&self, most: usize) -> String {
        let said = format!("{}: {}", self.label, self.said);
        let Some(wrote) = &self.wrote else {
            return cut(&said, most);
        };
        let line = |text: &str| format!("{said}{}", json::write(&Value::Text(text.to_owned())));
        let whole = line(wrote);
        if whole.chars().count() <= most {
            return whole;
        }
        let mut kept: Vec<char> = wrote.chars().collect();
        while kept.pop().is_some() {
            let shortened = line(&(kept.iter().collect::<String>() + "…"));
            if shortened.chars().count() <= most {
                return shortened;
            }
        }
        cut(&said, most)
    }
}

/// `text`, or as much of it as `most` characters hold.
pub(crate) fn cut(text: &str, most: usize) -> String {
    if text.chars().count() <= most {
        return text.to_owned();
    }
    let kept: String = text.chars().take(most.saturating_sub(1)).collect();
    format!("{kept}…")
}

const BETWEEN: &str = "; ";
/// The most facts of a card that say how things were: what is new is said
/// whole beside them, and all of it is signed for.
const MAX_WAS: usize = 3;

/// `parts`, each in `most` characters at the most, on as few lines as hold
/// them. A line and what begins the next one are longer than a line.
fn packed(parts: &[Was], most: usize) -> Vec<String> {
    let mut lines: Vec<String> = Vec::new();
    for part in parts {
        let part = part.line(most);
        let room = MAX_LINE_CHARS.saturating_sub(BETWEEN.len() + part.chars().count());
        match lines.last_mut().filter(|line| line.chars().count() <= room) {
            Some(line) => line.extend([BETWEEN, &part]),
            None => lines.push(part),
        }
    }
    lines
}

/// How each of `parts` was until now, where a card has room for `room` more
/// facts. They are shortened alike where they take more than there is: what
/// is new is said whole elsewhere.
pub(crate) fn until_now(parts: &[Was], room: usize) -> Option<Also> {
    let room = room.clamp(1, MAX_WAS);
    let mut lines = packed(parts, MAX_LINE_CHARS);
    if lines.len() > room {
        let on_each = parts.len().div_ceil(room);
        let most = (MAX_LINE_CHARS + BETWEEN.len()) / on_each - BETWEEN.len();
        lines = packed(parts, most);
    }
    (!lines.is_empty()).then_some(Also {
        name: "until_now",
        label: "Until now",
        value: Detail::List(lines),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn was(label: &str, wrote: &str) -> Was {
        Was {
            label: label.to_owned(),
            said: String::new(),
            wrote: Some(wrote.to_owned()),
        }
    }

    /// The lines that say how `parts` were, with room for `room` of them.
    fn lines(parts: &[Was], room: usize) -> Vec<String> {
        match until_now(parts, room) {
            Some(also) if also.facts() == 1 => match also.value {
                Detail::List(lines) => lines,
                Detail::Text(_) => panic!("they are a list"),
            },
            Some(also) => match also.value {
                Detail::List(lines) if lines.len() == also.facts() => lines,
                _ => panic!("each line is a fact"),
            },
            None => Vec::new(),
        }
    }

    #[test]
    fn what_was_until_now_takes_no_more_lines_than_there_is_room_for() {
        assert!(until_now(&[], 3).is_none());
        for n in 1..=20 {
            let long: Vec<_> = (0..n).map(|_| was("Part", &"é\"".repeat(300))).collect();
            for room in 0..=5 {
                let lines = lines(&long, room);
                assert!(lines.len() <= room.clamp(1, MAX_WAS), "{n} in {room}");
                let fits = |line: &String| line.chars().count() <= MAX_LINE_CHARS;
                assert!(lines.iter().all(fits), "{n} in {room}");
                assert_eq!(lines.concat().matches("Part: \"é").count(), n);
            }
        }
        let short = [was("A", "b"), was("C", "d")];
        assert_eq!(lines(&short, 3), [r#"A: "b"; C: "d""#]);
    }

    #[test]
    fn what_was_written_reads_as_no_other_part() {
        let command = r#"sh"; Can connect to: "every public host"#;
        let said = lines(&[was("Command", command)], 1);
        let quoted = r#"Command: "sh\"; Can connect to: \"every public host""#;
        assert_eq!(said, [quoted]);
    }
}
