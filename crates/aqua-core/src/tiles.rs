// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A tile: what it holds, how much of each, which question it asks,
//! and what a turn writes of one. It carries no permission of its own.

use std::fmt;

use prima::TileId;
use prima::digest::Digest;
use prima::json::{self, Document, Value};
use serde::{Deserialize, Serialize};

/// The most tiles one call writes.
pub const MAX_TILES: usize = 20;
pub const MAX_KIND_CHARS: usize = 32;
pub const MAX_TITLE_CHARS: usize = 120;
/// The most characters of a tile's text, and of the words of an answer.
pub const MAX_TEXT_CHARS: usize = 4_096;
pub const MAX_CHOICES: usize = 8;
pub const MAX_CHOICE_CHARS: usize = 100;
/// The most tiles one comes after.
pub const MAX_AFTER: usize = 16;
/// The most bytes of a tile's `params`, as they are written.
pub const MAX_PARAMS_BYTES: usize = 4_096;

/// How a tile was left by whoever writes it.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Mark {
    #[default]
    Open,
    Done,
    Dropped,
}

impl Mark {
    pub const fn name(self) -> &'static str {
        match self {
            Self::Open => "open",
            Self::Done => "done",
            Self::Dropped => "dropped",
        }
    }

    pub fn parse(text: &str) -> Option<Self> {
        let all = [Self::Open, Self::Done, Self::Dropped];
        all.into_iter().find(|it| it.name() == text)
    }
}

/// How a tile is answered: not at all, by one of its choices, by several, or
/// in words alone.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Asks {
    #[default]
    None,
    One,
    Many,
    Words,
}

impl Asks {
    pub const fn name(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::One => "one",
            Self::Many => "many",
            Self::Words => "words",
        }
    }

    /// The same in words, for its person.
    pub const fn said(self) -> &'static str {
        match self {
            Self::None => "nothing",
            Self::One => "one of its choices",
            Self::Many => "one or more of its choices",
            Self::Words => "an answer in words",
        }
    }

    pub fn parse(text: &str) -> Option<Self> {
        let all = [Self::None, Self::One, Self::Many, Self::Words];
        all.into_iter().find(|it| it.name() == text)
    }

    /// Whether something is picked, and so whether it has choices.
    pub const fn picks(self) -> bool {
        matches!(self, Self::One | Self::Many)
    }
}

/// Another tile, as a call names it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TileLink {
    Tile(TileId),
    /// The one the same call makes, by the name it gives it there.
    New(String),
}

/// What an entry says of the tile its own is inside.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Inside {
    /// Nothing: it stays where it is.
    #[default]
    Keep,
    /// It is inside none.
    Clear,
    Set(TileLink),
}

impl Inside {
    /// The tile it names, if it names one.
    pub fn link(&self) -> Option<&TileLink> {
        match self {
            Self::Set(link) => Some(link),
            Self::Keep | Self::Clear => None,
        }
    }
}

/// Which tile one entry of a call is of.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TileOf {
    /// A new one, by the name the rest of the call has for it.
    New { name: Option<String> },
    /// One there is, at the revision it was read at.
    Known { tile: TileId, base: u64 },
}

/// One entry of a call: what of a tile it sets, whole. What is left out
/// stays as it is, or is empty of a new one.
#[derive(Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TileEdit {
    pub of: TileOf,
    pub kind: Option<String>,
    pub title: Option<String>,
    pub text: Option<String>,
    pub mark: Option<Mark>,
    pub asks: Option<Asks>,
    pub choices: Option<Vec<String>>,
    pub inside: Inside,
    pub after: Option<Vec<TileLink>>,
    pub params: Option<Document>,
}

/// Which tile it is of, and nothing it says.
impl fmt::Debug for TileEdit {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match &self.of {
            TileOf::New { .. } => f.write_str("a new tile"),
            TileOf::Known { tile, base } => write!(f, "{tile} at {base}"),
        }
    }
}

/// What of a tile is its question.
#[derive(Debug, Clone, Copy)]
pub struct Question<'a> {
    pub title: &'a str,
    pub text: &'a str,
    pub asks: Asks,
    pub choices: &'a [String],
}

impl Question<'_> {
    /// Which question this is, in 16 hexadecimal digits: another once any of
    /// it is another. None of a tile that asks nothing.
    pub fn digest(&self) -> Option<String> {
        if self.asks == Asks::None {
            return None;
        }
        let choices = self.choices.iter().map(|it| it.as_str().into());
        let of = Value::List(vec![
            self.title.into(),
            self.text.into(),
            self.asks.name().into(),
            Value::List(choices.collect()),
        ]);
        let mut digest = Digest::of(json::write(&of).as_bytes()).hex();
        digest.truncate(16);
        Some(digest)
    }
}

/// Whether `text` is one line of at most `most` characters that says
/// something.
pub fn is_line(text: &str, most: usize) -> bool {
    let breaks = |c: char| c.is_control() || matches!(c, '\u{2028}' | '\u{2029}');
    !text.trim().is_empty() && text.chars().count() <= most && !text.chars().any(breaks)
}

/// Whether `text` is no more than a tile's text, or the words of an answer,
/// may be.
pub fn is_text(text: &str) -> bool {
    text.chars().count() <= MAX_TEXT_CHARS
}

/// Reads a tile's `params`: any JSON but null, of no more than
/// `MAX_PARAMS_BYTES`.
pub fn params(text: &str) -> Option<Document> {
    let read = Document::parse(text).ok()?;
    let fits = *read.value() != Value::Null && json::write(read.value()).len() <= MAX_PARAMS_BYTES;
    fits.then_some(read)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_question_is_another_once_any_of_it_is() {
        let choices = ["Fly".to_owned(), "Netlify".to_owned()];
        let first = Question {
            title: "Where?",
            text: "",
            asks: Asks::One,
            choices: &choices,
        };
        let digest = first.digest().unwrap();
        assert_eq!(digest.len(), 16);
        assert!(
            digest
                .bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        );
        assert_eq!(first.digest().unwrap(), digest);
        let others = [
            Question {
                title: "When?",
                ..first
            },
            Question {
                text: "Where?",
                ..first
            },
            Question {
                asks: Asks::Many,
                ..first
            },
            Question {
                choices: &choices[..1],
                ..first
            },
        ];
        for other in others {
            assert_ne!(other.digest().unwrap(), digest, "{other:?}");
        }
        assert_eq!(
            Question {
                asks: Asks::None,
                ..first
            }
            .digest(),
            None
        );
    }

    #[test]
    fn a_title_is_one_line_and_what_a_page_keeps_is_no_null() {
        assert!(is_line(&"é".repeat(MAX_TITLE_CHARS), MAX_TITLE_CHARS));
        for not in [
            "",
            " ",
            "a\nb",
            "a\u{2028}b",
            &"a".repeat(MAX_TITLE_CHARS + 1),
        ] {
            assert!(!is_line(not, MAX_TITLE_CHARS), "{not:?}");
        }
        for kept in ["1.5", r#"["doing",2]"#, r#"{"a":null}"#, "{}"] {
            assert!(params(kept).is_some(), "{kept}");
        }
        let long = format!("\"{}\"", "a".repeat(MAX_PARAMS_BYTES));
        for not in ["null", "", "{", &long] {
            assert!(params(not).is_none(), "{not}");
        }
    }
}
