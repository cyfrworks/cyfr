// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A card as the stream `system.cards` brings it, held to the catalog's
//! `Card`. It is shown as it came: the host reads of it only what decides
//! whether, when and by which verdicts it is presented.

use prima::CardId;
use prima::json::Value;
use serde::Serialize;

use crate::wire::{Fields, Raw, Unfit, text};

/// What a person may answer a card.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Verdict {
    Deny,
    AllowOnce,
    AllowAlways,
    Approve,
    Cancel,
    Sign,
    Dismiss,
}

impl Verdict {
    pub fn parse(text: &str) -> Option<Self> {
        Some(match text {
            "deny" => Self::Deny,
            "allow_once" => Self::AllowOnce,
            "allow_always" => Self::AllowAlways,
            "approve" => Self::Approve,
            "cancel" => Self::Cancel,
            "sign" => Self::Sign,
            "dismiss" => Self::Dismiss,
            _ => return None,
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Line,
    Ask,
    /// A tincture's. This client opens none, and shows no card of one.
    FrameRequest,
    FreshConfirmation,
    RestoreChecklist,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CardState {
    Open,
    /// Nobody watched it, and it waits still.
    Left,
    Settled,
    Expired,
    Withdrawn,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Card {
    pub id: CardId,
    pub revision: u64,
    pub kind: Kind,
    pub state: CardState,
    pub title: String,
    /// The verdicts this surface may give it, and no other.
    pub verdicts: Vec<Verdict>,
    /// What a settled card was answered.
    pub verdict: Option<Verdict>,
    /// What the account's key signs, where the card may be signed here.
    pub signing: Option<String>,
    /// The record itself, for the system document.
    whole: Raw,
}

const REQUIRED: [&str; 7] = [
    "card", "revision", "kind", "state", "title", "facts", "verdicts",
];
const OPTIONAL: [&str; 9] = [
    "sentence",
    "deadline",
    "verdict",
    "signing",
    "link",
    "line",
    "app",
    "operation",
    "payload",
];

const LINES: [&str; 8] = [
    "http",
    "credential",
    "storage",
    "secret",
    "ask",
    "tool",
    "operation",
    "aloud",
];

const MAX_FACTS: usize = 32;
const MAX_VERDICTS: usize = 7;

fn verdict(value: &Value) -> Option<Verdict> {
    Verdict::parse(value.as_text()?)
}

/// Text of at most `max` characters, which may be none.
fn at_most(value: &Value, max: usize) -> Option<()> {
    (value.as_text()?.chars().count() <= max).then_some(())
}

fn is_fact(value: &Value) -> Option<()> {
    let fields = Fields::of(value, "fact").ok()?;
    fields
        .only("fact", &["label", "value", "untrusted"], &[])
        .ok()?;
    text(fields.get("label")?, 80)?;
    at_most(fields.get("value")?, 512)?;
    fields.get("untrusted")?.as_bool().map(|_| ())
}

impl Card {
    pub fn read(value: &Value) -> Result<Self, Unfit> {
        let fields = Fields::of(value, "card")?.only("card", &REQUIRED, &OPTIONAL)?;
        let some = |max: usize| move |it: &Value| text(it, max).map(|_| ());
        fields.need("facts", |it| {
            let facts = it.as_list().filter(|facts| facts.len() <= MAX_FACTS)?;
            facts.iter().map(is_fact).collect::<Option<()>>()
        })?;
        fields.may("sentence", |it| at_most(it, 400))?;
        fields.may("deadline", Value::as_integer)?;
        fields.may("link", some(512))?;
        fields.may("line", |it| LINES.contains(&it.as_text()?).then_some(()))?;
        fields.may("app", some(200))?;
        fields.may("operation", some(64))?;
        fields.may("payload", some(4_096))?;
        Ok(Self {
            id: fields.need("card", |it| CardId::parse(it.as_text()?).ok())?,
            revision: fields.need("revision", Value::as_integer)?,
            kind: fields.need("kind", |it| {
                Some(match it.as_text()? {
                    "line" => Kind::Line,
                    "ask" => Kind::Ask,
                    "frame_request" => Kind::FrameRequest,
                    "fresh_confirmation" => Kind::FreshConfirmation,
                    "restore_checklist" => Kind::RestoreChecklist,
                    _ => return None,
                })
            })?,
            state: fields.need("state", |it| {
                Some(match it.as_text()? {
                    "open" => CardState::Open,
                    "left" => CardState::Left,
                    "settled" => CardState::Settled,
                    "expired" => CardState::Expired,
                    "withdrawn" => CardState::Withdrawn,
                    _ => return None,
                })
            })?,
            title: fields.need("title", |it| text(it, 300))?.to_owned(),
            verdicts: fields.need("verdicts", |it| {
                let verdicts = it.as_list().filter(|all| all.len() <= MAX_VERDICTS)?;
                verdicts.iter().map(verdict).collect::<Option<_>>()
            })?,
            verdict: fields.may("verdict", verdict)?,
            signing: fields
                .may("signing", |it| text(it, 16_384))?
                .map(str::to_owned),
            whole: Raw::of(value),
        })
    }

    /// Whether its person may still answer it.
    pub fn waits(&self) -> bool {
        matches!(self.state, CardState::Open | CardState::Left)
    }

    /// Whether this client shows a card of its kind.
    pub fn is_shown(&self) -> bool {
        self.kind != Kind::FrameRequest
    }

    pub(crate) fn whole(&self) -> &Raw {
        &self.whole
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use prima::testkit::own_vectors;
    use serde_json::Value as Json;

    fn read(card: &Json) -> Result<Card, Unfit> {
        Card::read(&prima::json::read(card.to_string().as_bytes()).unwrap())
    }

    #[test]
    fn system_cards() {
        let vectors = own_vectors("system_cards");
        vectors.assert_sections(&["shown", "refused"], &[]);
        for case in vectors.cases("shown") {
            let card = read(&case["card"]).unwrap_or_else(|why| panic!("{}: {why:?}", case["why"]));
            // What the document is given is the record, unchanged.
            let whole: Json = serde_json::from_str(card.whole().as_str()).unwrap();
            assert_eq!(whole, case["card"]);
            let verdicts = serde_json::to_value(&card.verdicts).unwrap();
            assert_eq!(verdicts, case["card"]["verdicts"], "{}", case["why"]);
            assert_eq!(card.is_shown(), case["card"]["kind"] != "frame_request");
            let waits = matches!(case["card"]["state"].as_str(), Some("open" | "left"));
            assert_eq!(card.waits(), waits);
        }
        for case in vectors.cases("refused") {
            assert!(read(&case["card"]).is_err(), "{}", case["why"]);
        }
    }

    #[test]
    fn a_card_is_held_to_its_bounds() {
        let shown = &own_vectors("system_cards").cases("shown")[0]["card"];
        let changed = |name: &str, value: Json| {
            let mut card = shown.clone();
            card[name] = value;
            read(&card).err()
        };
        assert_eq!(changed("title", "a".repeat(300).into()), None);
        for (name, value) in [
            ("title", Json::from("a".repeat(301))),
            ("sentence", "a".repeat(401).into()),
            ("link", "a".repeat(513).into()),
            ("payload", "a".repeat(4_097).into()),
            ("line", "door".into()),
            ("deadline", (-1).into()),
            ("verdict", "yes".into()),
            ("signing", Json::Null),
            ("facts", vec![shown["facts"][0].clone(); 33].into()),
        ] {
            assert_eq!(changed(name, value), Some(Unfit(name)));
        }
        assert_eq!(changed("html", "<b>".into()), Some(Unfit("card")));
    }
}
