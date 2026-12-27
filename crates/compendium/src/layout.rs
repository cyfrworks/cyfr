// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A person's layout: which canvas draws their threads, and which apps
//! stand over it and where. It can only arrange, so a member it does not
//! know is refused, and it names no operation, stream or thread.
//!
//! `tests/fixtures/layout.json` holds what reads and what does not.

use std::collections::BTreeSet;

use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::json::{self, Members, Value, object};
use prima::{Class, EntryRef, Reason, Refusal, jcs};

/// The one version of the document this home reads and writes.
const VERSION: u64 = 4;
/// The most bytes one spans.
pub(crate) const MAX_LAYOUT_BYTES: usize = 64 * 1024;
const MAX_APPS: usize = 32;
const MAX_ORDER: u64 = 1_000_000;
/// All of a screen's side, in hundredths of a percent.
const WHOLE: u64 = 10_000;
const DEFAULT_CANVAS: &str = "t:local.canvas";

const INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("layout_invalid"),
    "The layout is not one CYFR reads.",
);

/// A layout that was read whole.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Layout {
    canonical: String,
    digest: Digest,
}

impl Layout {
    /// The shipped canvas in every thread, and nothing over it.
    pub(crate) fn shipped() -> Result<Self, Refusal> {
        Self::of(&object([
            ("version", VERSION.into()),
            ("daily", DEFAULT_CANVAS.into()),
            ("workspace", DEFAULT_CANVAS.into()),
            ("postures", Value::Object(Members::new())),
        ]))
    }

    pub fn read(bytes: &[u8]) -> Result<Self, Refusal> {
        if bytes.len() > MAX_LAYOUT_BYTES {
            return Err(INVALID);
        }
        Self::of(&json::read(bytes).map_err(|_| INVALID)?)
    }

    pub(crate) fn of(document: &Value) -> Result<Self, Refusal> {
        let sorted = document_of(document).ok_or(INVALID)?;
        let canonical = jcs::canonical(&sorted).map_err(|_| INVALID)?;
        Ok(Self {
            digest: Digest::of(canonical.as_bytes()),
            canonical,
        })
    }

    /// The document, spelt the one way it is kept.
    pub fn canonical(&self) -> &str {
        &self.canonical
    }

    pub fn digest(&self) -> Digest {
        self.digest
    }
}

/// `value` if it has each of `needed`, and beside them only `may`.
fn members<'a>(value: &'a Value, needed: &[&str], may: &[&str]) -> Option<&'a Members> {
    let members = value.as_object()?;
    let has = needed.iter().all(|name| members.contains_key(name));
    let known = |name: &str| needed.contains(&name) || may.contains(&name);
    (has && members.names().all(known)).then_some(members)
}

fn whole(value: Option<&Value>, least: u64, most: u64) -> Option<u64> {
    let number = value?.as_integer()?;
    (least..=most).contains(&number).then_some(number)
}

/// A tincture, whichever version of it is active, in its one spelling.
fn tincture(value: Option<&Value>) -> Option<&str> {
    let text = value?.as_text()?;
    let entry = EntryRef::parse(text).ok()?;
    let is_one = entry.kind == EntryKind::Tincture && entry.version().is_none();
    (is_one && entry.to_string() == text).then_some(text)
}

/// Whether `value` is where something stands on a screen and how large it is
/// there.
pub(crate) fn is_geometry(value: &Value) -> bool {
    let sides = [("x", 0), ("y", 0), ("w", 1), ("h", 1)];
    members(value, &sides.map(|(side, _)| side), &[]).is_some_and(|held| {
        let mut sides = sides.into_iter();
        sides.all(|(side, least)| whole(held.get(side), least, WHOLE).is_some())
    })
}

fn document_of(document: &Value) -> Option<Value> {
    let needed = ["version", "daily", "workspace", "postures"];
    let held = members(document, &needed, &["playground"])?;
    whole(held.get("version"), VERSION, VERSION)?;
    tincture(held.get("daily"))?;
    tincture(held.get("workspace"))?;
    if let Some(view) = held.get("playground") {
        // A view is a window: no shell draws one any other way.
        if view.get("placement")?.as_text()? != "window" {
            return None;
        }
        placed(view, &[])?;
    }
    let mut postures = Members::new();
    for (name, posture) in held.get("postures")?.as_object()?.iter() {
        if !["desk", "hand"].contains(&name) {
            return None;
        }
        let posture = members(posture, &["tinctures"], &[])?;
        let apps = posture.get("tinctures")?.as_list()?;
        let mut read = Vec::new();
        let mut named = BTreeSet::new();
        for app in apps {
            let order = placed(app, &["tincture"])?;
            let tincture = tincture(app.get("tincture"))?;
            if !named.insert(tincture) {
                return None;
            }
            read.push((order, tincture, app));
        }
        if read.len() > MAX_APPS {
            return None;
        }
        read.sort_by_key(|(order, tincture, _)| (*order, *tincture));
        let apps = read.into_iter().map(|(_, _, app)| app.clone()).collect();
        let posture = object([("tinctures", Value::List(apps))]);
        postures.insert(name.to_owned(), posture);
    }
    let mut document = held.clone();
    document.insert("postures".to_owned(), Value::Object(postures));
    Some(Value::Object(document))
}

/// The order of something placed, if it has exactly what its placement
/// takes, and `also`.
fn placed(value: &Value, also: &[&str]) -> Option<u64> {
    let placement = value.get("placement")?.as_text()?;
    let takes: &[&str] = match placement {
        "window" => &["geometry"],
        "tile" => &["side", "share"],
        "full" => &[],
        _ => return None,
    };
    let needed = [&["placement", "order", "minimised"], takes, also].concat();
    let held = members(value, &needed, &[])?;
    held.get("minimised")?.as_bool()?;
    match placement {
        "window" => {
            is_geometry(held.get("geometry")?).then_some(())?;
        }
        "tile" => {
            let side = held.get("side")?.as_text()?;
            whole(held.get("share"), 1, WHOLE)?;
            if !["left", "right"].contains(&side) {
                return None;
            }
        }
        _ => {}
    }
    whole(held.get("order"), 0, MAX_ORDER)
}

#[cfg(test)]
mod tests {
    use prima::testkit::{text, vectors};

    use super::*;

    #[test]
    fn a_layout_is_read_to_its_one_spelling_or_refused() {
        let vectors = vectors("layout");
        vectors.assert_sections(
            &["valid", "canonical", "digest", "invalid", "unsupported"],
            &["about"],
        );
        let read = |of: &serde_json::Value| Layout::read(of.to_string().as_bytes());
        let layout = read(vectors.section("valid")).unwrap();
        assert_eq!(layout.canonical(), text(vectors.section("canonical")));
        assert_eq!(layout.digest().to_string(), text(vectors.section("digest")));
        assert_eq!(Layout::read(layout.canonical().as_bytes()), Ok(layout));
        for section in ["invalid", "unsupported"] {
            for case in vectors.cases(section) {
                assert_eq!(read(&case["document"]), Err(INVALID), "{}", case["why"]);
            }
        }
    }

    #[test]
    fn apps_are_kept_in_the_order_they_stand_in() {
        let app = |name: &str, order: u8| {
            format!(
                r#"{{"tincture":"t:local.{name}","placement":"full","order":{order},"minimised":false}}"#
            )
        };
        let layout = |apps: [String; 3]| {
            let document = format!(
                r#"{{"version":4,"daily":"t:local.a","workspace":"t:local.a",
                    "postures":{{"hand":{{"tinctures":[{}]}}}}}}"#,
                apps.join(",")
            );
            Layout::read(document.as_bytes()).unwrap()
        };
        let one = layout([app("c", 1), app("b", 1), app("a", 2)]);
        let other = layout([app("a", 2), app("b", 1), app("c", 1)]);
        assert_eq!(one, other);
        assert!(
            Layout::shipped()
                .unwrap()
                .canonical()
                .contains(DEFAULT_CANVAS)
        );
    }
}
