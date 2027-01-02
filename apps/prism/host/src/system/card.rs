// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A card as the stream `system.cards` brings it, held to the catalog's
//! `Card`. It is shown as it came: the host reads of it only what decides
//! whether, when and by which verdicts it is presented.

use crate::generated::cards::Kind;
pub use crate::generated::cards::Verdict;
use crate::wire::{Fields, Raw, Unfit, text};
use prima::CardId;
use prima::json::Value;
use serde::Serialize;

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
    pub state: CardState,
    pub title: String,
    /// The verdicts this surface may give it, and no other.
    pub verdicts: Vec<Verdict>,
    /// What a settled card was answered.
    pub verdict: Option<Verdict>,
    /// Where its person was as they answered it.
    pub answered_on: Option<Box<AnsweredOn>>,
    /// What is so still, of a change that nobody signed for.
    pub undone: Option<String>,
    /// What the account's key signs, where the card may be signed here.
    pub signing: Option<String>,
    /// The record itself, for the system document.
    whole: Raw,
}

/// Where a card was answered: on a device or in a chat by its name, or in a
/// browser by the address it was at.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct AnsweredOn {
    pub kind: On,
    pub name: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum On {
    Device,
    Browser,
    Chat,
}

impl AnsweredOn {
    fn read(value: &Value) -> Option<Self> {
        let fields = Fields::of(value, "answered_on").ok()?;
        let fields = fields.only("answered_on", &["kind", "name"], &[]).ok()?;
        let kind = match fields.get("kind")?.as_text()? {
            "device" => On::Device,
            "browser" => On::Browser,
            "chat" => On::Chat,
            _ => return None,
        };
        let name = text(fields.get("name")?, 280)?.to_owned();
        Some(Self { kind, name })
    }
}

const REQUIRED: [&str; 7] = [
    "card", "revision", "kind", "state", "title", "facts", "verdicts",
];
const OPTIONAL: [&str; 12] = [
    "sentence",
    "deadline",
    "asked_at",
    "verdict",
    "answered_on",
    "undone",
    "signing",
    "link",
    "line",
    "payload",
    "writes",
    "device",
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

/// What becomes of a part of a file that is written.
const BECOMES: [&str; 4] = ["new", "gone", "same", "left_out"];

const MAX_FACTS: usize = 32;
/// The most of what a file is written with (`limits` of `system_cards.json`): bytes of
/// all of it as it is sent, its parts, and characters of what is said beside them.
const MAX_WRITTEN: usize = 65_536;
const MAX_PARTS: usize = 600;
const MAX_BESIDE: usize = 600;
const MAX_VERDICTS: usize = 6;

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
        .only("fact", &["label", "value", "untrusted"], &["aside"])
        .ok()?;
    text(fields.get("label")?, 80)?;
    at_most(fields.get("value")?, 512)?;
    fields.get("untrusted")?.as_bool()?;
    match fields.get("aside") {
        None => Some(()),
        Some(aside) => aside.as_bool().map(|_| ()),
    }
}

/// What a file is written with, as the home shows it: parts of the text, and what is
/// said of it beside them, in all no longer than a card may be.
fn is_writes(value: &Value) -> Option<()> {
    let fields = Fields::of(value, "writes").ok()?;
    let fields = fields.only("writes", &["parts"], &["beside"]).ok()?;
    let parts = fields.get("parts")?.as_list()?;
    for part in parts {
        let part = Fields::of(part, "part").ok()?;
        let part = part.only("part", &["is", "text"], &[]).ok()?;
        BECOMES
            .contains(&part.get("is")?.as_text()?)
            .then_some(())?;
        part.get("text")?.as_text()?;
    }
    fields.may("beside", |it| text(it, MAX_BESIDE)).ok()?;
    let is_within = parts.len() <= MAX_PARTS && Raw::of(value).as_str().len() <= MAX_WRITTEN;
    is_within.then_some(())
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
        fields.may("asked_at", Value::as_integer)?;
        fields.may("link", some(512))?;
        fields.may("line", |it| LINES.contains(&it.as_text()?).then_some(()))?;
        fields.may("payload", some(6_144))?;
        fields.may("writes", is_writes)?;
        let kind = fields.need("kind", |it| Kind::parse(it.as_text()?))?;
        let card = Self {
            id: fields.need("card", |it| CardId::parse(it.as_text()?).ok())?,
            revision: fields.need("revision", Value::as_integer)?,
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
                let offered = |it: &Value| verdict(it).filter(|it| kind.verdicts().contains(it));
                verdicts.iter().map(offered).collect::<Option<_>>()
            })?,
            verdict: fields.may("verdict", verdict)?,
            answered_on: fields.may("answered_on", AnsweredOn::read)?.map(Box::new),
            undone: fields.may("undone", |it| text(it, 200))?.map(str::to_owned),
            signing: fields
                .may("signing", |it| text(it, 16_384))?
                .map(str::to_owned),
            whole: Raw::of(value),
        };
        // No schema says so, and a home writes no other: what is signed is
        // there with `sign` among the verdicts and at no other time, a device is
        // on news alone, where it may be put away, and an ask that waits says
        // exactly what would be done.
        if card.signing.is_some() != card.verdicts.contains(&Verdict::Sign) {
            return Err(Unfit("signing"));
        }
        let device = fields.may("device", |it| {
            let fields = Fields::of(it, "device").ok()?;
            let device = fields.only("device", &["key", "name"], &[]).ok()?;
            text(device.get("name")?, 64)?;
            text(device.get("key")?, 71)
        })?;
        if device.is_some() && !card.verdicts.contains(&Verdict::Dismiss) {
            return Err(Unfit("device"));
        }
        if kind == Kind::Ask && !card.is_over() && fields.get("payload").is_none() {
            return Err(Unfit("payload"));
        }
        Ok(card)
    }

    /// Whether it is over: settled, run out or taken back.
    fn is_over(&self) -> bool {
        !matches!(self.state, CardState::Open | CardState::Left)
    }

    /// Whether its person may still answer it here. One that offers them no
    /// answer is not asked.
    pub fn waits(&self) -> bool {
        !self.is_over() && !self.verdicts.is_empty()
    }

    /// The key of the device that news is of, which its person may have removed
    /// from there.
    pub fn device(&self) -> Option<String> {
        let device = self.whole.value();
        device
            .get("device")?
            .get("key")?
            .as_text()
            .map(str::to_owned)
    }

    /// Whether it is answered by a signature.
    pub fn is_signed(&self) -> bool {
        self.verdicts.contains(&Verdict::Sign)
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
        vectors.assert_sections(&["shown", "refused", "unshown"], &["limits", "bounds"]);
        for case in vectors.cases("shown") {
            let card = read(&case["card"]).unwrap_or_else(|why| panic!("{}: {why:?}", case["why"]));
            // What the document is given is the record, unchanged.
            let whole: Json = serde_json::from_str(card.whole().as_str()).unwrap();
            assert_eq!(whole, case["card"]);
            let verdicts = serde_json::to_value(&card.verdicts).unwrap();
            assert_eq!(verdicts, case["card"]["verdicts"], "{}", case["why"]);
            let stands = matches!(case["card"]["state"].as_str(), Some("open" | "left"));
            assert_eq!(card.waits(), stands && !card.verdicts.is_empty());
        }
        for case in [vectors.cases("refused"), vectors.cases("unshown")].concat() {
            assert!(read(&case["card"]).is_err(), "{}", case["why"]);
        }
    }

    /// What a file is written with is held to the limits that every receiver has.
    #[test]
    fn a_file_is_held_to_the_limits_of_its_card() {
        let vectors = own_vectors("system_cards");
        let limits = serde_json::json!({
            "bytes": MAX_WRITTEN, "parts": MAX_PARTS, "beside": MAX_BESIDE,
        });
        assert_eq!(*vectors.section("limits"), limits);
        for case in vectors.cases("bounds") {
            let times = |it: &Json| usize::try_from(it.as_u64().unwrap()).unwrap();
            let text = case["each"][0].as_str().unwrap();
            let text = text.repeat(times(&case["each"][1]));
            let part = serde_json::json!({"is": "new", "text": text});
            let mut card = vectors.cases("shown")[0]["card"].clone();
            card["writes"] = serde_json::json!({"parts": vec![part; times(&case["parts"])]});
            if case.get("beside").is_some() {
                card["writes"]["beside"] = "a".repeat(times(&case["beside"])).into();
            }
            let takes = read(&card).is_ok();
            assert_eq!(Json::from(takes), case["fits"], "{}", case["why"]);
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
        assert_eq!(changed("payload", "a".repeat(6_144).into()), None);
        for (name, value) in [
            ("title", Json::from("a".repeat(301))),
            ("sentence", "a".repeat(401).into()),
            ("link", "a".repeat(513).into()),
            ("payload", "a".repeat(6_145).into()),
            (
                "device",
                serde_json::json!({"key": "a".repeat(72), "name": "a"}),
            ),
            (
                "device",
                serde_json::json!({"key": "a", "name": "a".repeat(65)}),
            ),
            ("device", serde_json::json!({"key": "a"})),
            ("device", serde_json::json!({"key": "a", "name": "a"})),
            ("writes", "a".into()),
            ("line", "door".into()),
            ("deadline", (-1).into()),
            ("verdict", "yes".into()),
            ("undone", "a".repeat(201).into()),
            ("answered_on", serde_json::json!({"kind": "device"})),
            (
                "answered_on",
                serde_json::json!({"kind": "device", "name": ""}),
            ),
            ("signing", Json::Null),
            ("facts", vec![shown["facts"][0].clone(); 33].into()),
        ] {
            assert_eq!(changed(name, value), Some(Unfit(name)));
        }
        assert_eq!(changed("html", "<b>".into()), Some(Unfit("card")));
        // An answer of another kind of card is none of this one's.
        for kind in ["line", "ask", "fresh_confirmation", "news"] {
            let mut card = shown.clone();
            (card["kind"], card["payload"]) = (kind.into(), "{}".into());
            for verdict in [Verdict::Deny, Verdict::Cancel, Verdict::Dismiss] {
                card["verdicts"] = Json::from(vec![serde_json::to_value(verdict).unwrap()]);
                let takes = Kind::parse(kind).unwrap().verdicts().contains(&verdict);
                let refused = (!takes).then_some(Unfit("verdicts"));
                assert_eq!(read(&card).err(), refused, "{kind}: {verdict:?}");
            }
        }
    }
}
