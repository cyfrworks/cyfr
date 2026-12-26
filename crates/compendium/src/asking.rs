// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the person of a turn is asked before something is done for them here:
//! which entry it is of, exactly what would be done to it as it stands, and
//! what they are shown of that.
//!
//! An allow for good is for the entry whichever of its versions is meant, and
//! at one registry where something goes out. Nobody is asked about what
//! cannot be done, about what would change nothing, nor about what they do
//! themselves.

use std::sync::Arc;

use arca::Lane;
use prima::digest::Digest;
use prima::{CardId, EntryRef, Operation, Refusal};
use sanctum::Admitted;
use sanctum::asking::{About, Doing, Leave};
use sanctum::cards::{Fact, Registry};
use serde::Serialize;

use crate::Core;
use crate::rows::CORRUPT;

/// The most characters of one fact, and the most facts a text is shown in.
const PIECE_CHARS: usize = 512;
const PIECES: usize = 8;

/// What came of a call that the person of a turn may be asked about first.
#[derive(Debug, Clone, PartialEq, Eq)]
#[must_use]
pub enum Acted<T> {
    Done(T),
    /// Nothing was done, and they are asked on this card.
    Asked(CardId),
}

/// What is asked of something about to be done to `on`, whose version is no
/// part of what an answer for good is for. `said` is what tells it from
/// anything else that could be done there, and from the same once the entry
/// is no longer as it stands.
pub(crate) fn about(
    on: &EntryRef,
    registry: Option<Registry>,
    said: impl Serialize,
    facts: Vec<Fact>,
) -> Result<About, Refusal> {
    let on = on.unversioned().to_string();
    let at = registry.as_ref();
    let at = at.map(|it| (&it.address, it.credential.to_string()));
    let whole = serde_json::to_string(&(&on, at, said)).map_err(|_| CORRUPT)?;
    Ok(About {
        digest: Digest::of(whole.as_bytes()),
        what: Doing::Operation { on, registry },
        facts,
    })
}

/// Something this home itself says.
pub(crate) fn fact(label: &str, value: impl ToString) -> Fact {
    Fact {
        label: label.to_owned(),
        value: value.to_string(),
        untrusted: false,
    }
}

/// Something a model or an outsider wrote, whole. A card has no room for a
/// longer one than it shows, and is not raised.
pub(crate) fn written(label: &str, text: impl ToString) -> Fact {
    Fact {
        value: spelled(&text.to_string()),
        untrusted: true,
        ..fact(label, "")
    }
}

/// The same of a text that may be long: in pieces, and how much there is past
/// them.
pub(crate) fn pieces(label: &str, text: &str) -> Vec<Fact> {
    let text = spelled(text);
    let mut left = text.chars();
    let piece = |_| -> String { left.by_ref().take(PIECE_CHARS).collect() };
    let pieces = (0..PIECES).map(piece).filter(|piece| !piece.is_empty());
    let mut facts: Vec<_> = pieces.map(|piece| written(label, piece)).collect();
    match left.count() {
        0 => {}
        more => facts.push(fact("Not shown", format!("{more} more characters"))),
    }
    facts
}

/// `text` with what nobody would see in it spelled out.
fn spelled(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for c in text.chars() {
        let as_it_is =
            c.is_alphanumeric() || matches!(c, '"' | '\'' | '\\') || c.escape_debug().count() == 1;
        if as_it_is {
            out.push(c);
        } else {
            out.extend(c.escape_unicode());
        }
    }
    out
}

/// The card on which the person of the turn that makes `call` is asked
/// whether it may go out as `about` says. None once it may: a yes to one use
/// is used up by then, whatever comes of what is sent, and what a person
/// does themselves is written nowhere.
pub(crate) async fn goes_out<O: Operation<Args: Sync>>(
    core: &Core,
    call: &Arc<Admitted<O>>,
    about: About,
) -> Result<Option<CardId>, Refusal> {
    if call.execution().is_none() {
        return Ok(None);
    }
    let (sanctum, call) = (core.sanctum.clone(), call.clone());
    let asked = core.store().write(Lane::Normal, move |tx| {
        sanctum.cards().turn(tx, &call, about)
    });
    Ok(match asked.await? {
        Leave::Given => None,
        Leave::Asked(card) => Some(card),
    })
}

#[cfg(test)]
mod tests {
    use prima::EntryId;

    use super::*;

    #[test]
    fn a_question_is_of_one_thing_done_to_one_entry_at_one_registry() {
        let entry = |text: &str| EntryRef::parse(text).unwrap();
        let at = |address: &str, n: u8| {
            Some(Registry {
                address: address.to_owned(),
                credential: EntryId::mint(1, [n; 10]),
            })
        };
        let of = |on: &str, registry, said: u64| {
            let about = about(&entry(on), registry, said, Vec::new()).unwrap();
            let Doing::Operation { on, .. } = about.what else {
                panic!("one of the home's own operations")
            };
            assert_eq!(on, entry(&on).unversioned().to_string(), "every version's");
            about.digest
        };
        let one = of("r:a.b:1.0.0", at("https://a.example", 1), 1);
        assert_eq!(one, of("r:a.b", at("https://a.example", 1), 1));
        for other in [
            of("r:a.c", at("https://a.example", 1), 1),
            of("r:a.b", None, 1),
            of("r:a.b", at("https://b.example", 1), 1),
            of("r:a.b", at("https://a.example", 2), 1),
            of("r:a.b", at("https://a.example", 1), 2),
        ] {
            assert_ne!(one, other);
        }
    }

    #[test]
    fn what_nobody_would_see_is_spelled_out_and_all_of_it_is_accounted_for() {
        assert_eq!(
            spelled("src/été, ne pas \"lire\".rs"),
            "src/été, ne pas \"lire\".rs"
        );
        assert_eq!(spelled("你好，世界"), "你好，世界");
        assert_eq!(
            spelled("a\u{202e}b\u{200b}\n"),
            "a\\u{202e}b\\u{200b}\\u{a}"
        );
        let (short, long) = (pieces("Said", "ab"), "x".repeat(PIECE_CHARS * PIECES + 3));
        assert_eq!((short.len(), short[0].value.as_str()), (1, "ab"));
        let long = pieces("Said", &long);
        assert_eq!(long.len(), PIECES + 1);
        assert!(long[..PIECES].iter().all(|it| it.untrusted));
        assert_eq!(long[PIECES].value, "3 more characters");
        assert!(pieces("Said", "").is_empty());
    }
}
