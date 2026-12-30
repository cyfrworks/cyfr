// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! About how many bytes what a brain says is held in, which is more than it
//! was written in.

use super::words::{BrainAsks, BrainChoice, BrainField, BrainSaid, BrainTakes};

/// About what a text is held in beside its own place, room it does not use
/// among it.
fn text(text: &String) -> usize {
    text.capacity() + 32
}

fn text_or_none(of: &Option<String>) -> usize {
    of.as_ref().map_or(0, text)
}

/// About what a list is held in, each of its own with the rest that `each`
/// says of it.
fn list<T>(of: &Vec<T>, each: impl Fn(&T) -> usize) -> usize {
    of.capacity() * size_of::<T>() + of.iter().map(each).sum::<usize>()
}

fn texts(of: &Vec<String>) -> usize {
    list(of, text)
}

impl BrainSaid {
    /// About how many bytes it is held in beside its own place.
    pub(super) fn held_bytes(&self) -> usize {
        match self {
            Self::Writes { message, text: of } | Self::Said { message, text: of } => {
                text(message) + text(of)
            }
            Self::Runs(run) => text(&run.run) + text(&run.name) + text_or_none(&run.detail),
            Self::Calls(call) => text(&call.call) + text(&call.tool) + call.arguments.held_bytes(),
            Self::Asks(question) => text(&question.question) + question.asks.held_bytes(),
            Self::Unasked(question) => text(question),
            Self::Used(used) => text(&used.of) + list(&used.models, |it| text(&it.model)),
            Self::Rests { answered, from, .. } => {
                let from = from.as_ref().map(|(name, wrote)| text(name) + text(wrote));
                texts(answered) + from.unwrap_or_default()
            }
            Self::Failed { says, .. } => text(says),
            Self::NotTaken { post, why } => text(post) + text(&why.says),
            Self::Background(on) => texts(on),
            Self::Woke => 0,
            Self::Over(over) => text(&over.reason),
        }
    }
}

impl BrainAsks {
    fn held_bytes(&self) -> usize {
        let choices = |of: &Vec<BrainChoice>| list(of, |it| text(&it.id) + text(&it.label));
        match self {
            Self::Leave {
                text: of,
                options,
                about,
            } => {
                let about = about.as_ref();
                let about = about.map(|(name, _, with)| text(name) + text_or_none(with));
                text(of) + choices(options) + about.unwrap_or_default()
            }
            Self::Choice { text: of, options } => text(of) + choices(options),
            Self::Form { text: of, fields } => {
                let field = |it: &BrainField| {
                    let words = text(&it.name) + text(&it.title) + text_or_none(&it.description);
                    words + it.takes.held_bytes()
                };
                text_or_none(of) + list(fields, field)
            }
        }
    }
}

impl BrainTakes {
    fn held_bytes(&self) -> usize {
        match self {
            Self::One { options, .. } | Self::Several { options, .. } => {
                list(options, |(value, label)| text(value) + text(label))
            }
            Self::Text { .. } | Self::Number { .. } | Self::Boolean => 0,
        }
    }
}
