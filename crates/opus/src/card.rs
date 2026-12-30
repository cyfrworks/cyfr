// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a card of a program or of a server of tools is made of, beside the
//! arguments its person is asked to sign for (`sanctum::Definitions`).

use arca::StoreError;
use prima::confirm::Detail;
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

/// An argument that is a list, and what those of it that are new are called.
pub(crate) struct Listed {
    pub(crate) name: &'static str,
    pub(crate) label: &'static str,
    pub(crate) new_name: &'static str,
    pub(crate) new_label: &'static str,
}

impl Listed {
    /// `items`, those that were not `there` before first and apart from the
    /// others. It stands for the whole argument, whatever is new of it.
    pub(crate) fn apart<T>(
        &self,
        items: &[T],
        there: impl Fn(&T) -> bool,
        written: impl Fn(&T) -> String,
    ) -> Vec<Also> {
        let (before, new): (Vec<_>, Vec<_>) = items.iter().partition(|it| there(it));
        let list = |name, label, items: Vec<&T>| Also {
            name,
            label,
            value: Detail::List(items.into_iter().map(&written).collect()),
        };
        match (before.is_empty(), new.is_empty()) {
            (true, true) => Vec::new(),
            (true, false) => vec![list(self.name, self.new_label, new)],
            (false, true) => vec![list(self.name, self.label, before)],
            (false, false) => vec![
                list(self.new_name, self.new_label, new),
                list(self.name, self.label, before),
            ],
        }
    }
}

/// `text`, or as much of it as `most` characters hold.
fn cut(text: &str, most: usize) -> String {
    if text.chars().count() <= most {
        return text.to_owned();
    }
    let kept: String = text.chars().take(most.saturating_sub(1)).collect();
    format!("{kept}…")
}

/// How each of `parts` was until now, all on one line, however many there
/// are: what is new is said whole elsewhere.
pub(crate) fn until_now(parts: &[(&str, String)]) -> Option<Also> {
    const BETWEEN: &str = "; ";
    let most = (MAX_LINE_CHARS + BETWEEN.len()) / parts.len().max(1) - BETWEEN.len();
    let parts = parts.iter();
    let lines: Vec<_> = parts
        .map(|(label, was)| cut(&format!("{label}: {was}"), most))
        .collect();
    (!lines.is_empty()).then(|| text("until_now", "Until now", &lines.join(BETWEEN)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_was_until_now_is_one_line_however_much_it_was() {
        let long = |n: usize| -> Vec<(&str, String)> { vec![("Part", "é".repeat(600)); n] };
        assert!(until_now(&[]).is_none());
        for n in 1..=5 {
            let Some(Also {
                value: Detail::Text(line),
                ..
            }) = until_now(&long(n))
            else {
                panic!("it is a line");
            };
            assert!(line.chars().count() <= MAX_LINE_CHARS, "{n}");
            assert_eq!(line.matches("Part: ").count(), n);
        }
        let short = until_now(&[("A", "b".to_owned()), ("C", "d".to_owned())]).unwrap();
        assert!(short.value == Detail::Text("A: b; C: d".to_owned()));
    }
}
