// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a canvas keeps for its person: one document for each canvas, held to
//! the fields the canvas's own manifest declares. A version that declares
//! others reads what is still a field of it, and nothing else.

use std::collections::BTreeMap;

use prima::json::{self, Members, Value, object};
use prima::{Class, Reason, Refusal, jcs};

use crate::layout::is_geometry;

/// The most bytes one spans, as it is kept.
pub(crate) const MAX_PREFS_BYTES: usize = 16 * 1024;
/// The most characters a text is where its field does not say.
pub(crate) const MAX_CHARS: u64 = 256;

const UNDECLARED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("preferences_undeclared"),
    "These are no preferences this canvas declares.",
);
const TOO_LARGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("preferences_too_large"),
    "A canvas keeps no more than this of anyone's preferences.",
);

/// What one field may be.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Field {
    Boolean,
    Integer,
    /// At most this many characters, none of which controls anything.
    Text(u64),
    Enum(Vec<String>),
}

impl Field {
    fn admits(&self, value: &Value) -> bool {
        match self {
            Self::Boolean => value.as_bool().is_some(),
            Self::Integer => matches!(value, Value::Integer(it)
                if it.as_i64().is_some_and(|it| it.unsigned_abs() <= json::MAX_SAFE_INTEGER)),
            Self::Text(most) => value.as_text().is_some_and(|text| {
                text.chars().count() as u64 <= *most && !text.contains(char::is_control)
            }),
            Self::Enum(values) => value
                .as_text()
                .is_some_and(|text| values.iter().any(|it| it == text)),
        }
    }
}

pub(crate) type Fields = BTreeMap<String, Field>;

/// The fields a canvas has for each of its widgets, and for itself.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Schema {
    pub(crate) widgets: BTreeMap<String, Fields>,
    pub(crate) canvas: Fields,
}

/// Whether a widget may have `value` as `name`: whether it is shown and
/// where is every widget's, whatever else it declares.
fn of_widget(fields: &Fields, name: &str, value: &Value) -> bool {
    match name {
        "on" => value.as_bool().is_some(),
        "rect" => is_geometry(value),
        _ => of_canvas(fields, name, value),
    }
}

fn of_canvas(fields: &Fields, name: &str, value: &Value) -> bool {
    fields.get(name).is_some_and(|field| field.admits(value))
}

impl Schema {
    /// Whether all of `sent` is declared here. It names the widgets, the
    /// canvas or both, and nothing else.
    fn admits(&self, sent: &Value) -> Option<()> {
        let sent = sent.as_object().filter(|it| !it.is_empty())?;
        for (part, held) in sent.iter() {
            let held = held.as_object()?;
            match part {
                "canvas" => held
                    .iter()
                    .all(|(name, value)| of_canvas(&self.canvas, name, value))
                    .then_some(())?,
                "widgets" => {
                    for (widget, held) in held.iter() {
                        let fields = self.widgets.get(widget)?;
                        let mut held = held.as_object()?.iter();
                        held.all(|(name, value)| of_widget(fields, name, value))
                            .then_some(())?;
                    }
                }
                _ => return None,
            }
        }
        Some(())
    }

    /// What of `kept` is declared here, with both its parts.
    pub(crate) fn trimmed(&self, kept: &Value) -> Value {
        let part = |name| kept.get(name).and_then(Value::as_object).cloned();
        let mut widgets = Members::new();
        for (widget, held) in part("widgets").unwrap_or_default().iter() {
            let (Some(fields), Some(held)) = (self.widgets.get(widget), held.as_object()) else {
                continue;
            };
            let held = held.iter().filter(|it| of_widget(fields, it.0, it.1));
            widgets.insert(widget.to_owned(), Value::Object(copied(held)));
        }
        let canvas = part("canvas").unwrap_or_default();
        let canvas = canvas
            .iter()
            .filter(|it| of_canvas(&self.canvas, it.0, it.1));
        object([
            ("widgets", Value::Object(widgets)),
            ("canvas", Value::Object(copied(canvas))),
        ])
    }

    /// `sent` laid over `kept`, as it is to be kept: each widget it names is
    /// what it says, whole, the others stay, and so does the canvas's own
    /// part where it says nothing of that.
    pub(crate) fn laid(&self, kept: &Value, sent: &Value) -> Result<String, Refusal> {
        self.admits(sent).ok_or(UNDECLARED)?;
        let Value::Object(mut whole) = self.trimmed(kept) else {
            return Err(UNDECLARED);
        };
        if let Some(named) = sent.get("widgets").and_then(Value::as_object) {
            let held = whole.get("widgets").and_then(Value::as_object);
            let mut widgets = held.cloned().unwrap_or_default();
            for (widget, held) in named.iter() {
                widgets.insert(widget.to_owned(), held.clone());
            }
            whole.insert("widgets".to_owned(), Value::Object(widgets));
        }
        if let Some(canvas) = sent.get("canvas") {
            whole.insert("canvas".to_owned(), canvas.clone());
        }
        let text = jcs::canonical(&Value::Object(whole)).map_err(|_| UNDECLARED)?;
        (text.len() <= MAX_PREFS_BYTES)
            .then_some(text)
            .ok_or(TOO_LARGE)
    }
}

fn copied<'a>(members: impl Iterator<Item = (&'a str, &'a Value)>) -> Members {
    members
        .map(|(name, value)| (name.to_owned(), value.clone()))
        .collect()
}

/// What a canvas keeps of whoever changed nothing yet.
pub(crate) fn none() -> Value {
    let empty = || Value::Object(Members::new());
    object([("widgets", empty()), ("canvas", empty())])
}

/// What was kept, as it was written.
pub(crate) fn kept(text: &str) -> Option<Value> {
    json::read(text.as_bytes()).ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::manifest::prefs;

    fn read(text: &str) -> Value {
        json::read(text.as_bytes()).unwrap()
    }

    fn schema() -> Schema {
        let declared = r#"{
            "widgets": {
                "runs": {"fields": {"wide": {"type": "boolean"}, "most": {"type": "integer"}}},
                "attention": {}
            },
            "canvas": {"fields": {
                "name": {"type": "string", "max": 4},
                "look": {"type": "enum", "values": ["plain", "dense"]}
            }}
        }"#;
        prefs(&read(declared)).unwrap()
    }

    #[test]
    fn only_what_a_canvas_declares_is_kept() {
        let good = [
            r#"{"widgets":{"runs":{"wide":true,"most":-3,"on":false}}}"#,
            r#"{"widgets":{"attention":{"rect":{"x":0,"y":0,"w":5000,"h":1}}},"canvas":{}}"#,
            r#"{"canvas":{"name":"Ada!","look":"dense"}}"#,
            r#"{"widgets":{}}"#,
        ];
        for sent in good {
            assert!(schema().laid(&none(), &read(sent)).is_ok(), "{sent}");
        }
        let bad = [
            "{}",
            "[]",
            "null",
            r#"{"pages":{}}"#,
            r#"{"widgets":[]}"#,
            r#"{"widgets":{"clock":{}}}"#,
            r#"{"widgets":{"runs":true}}"#,
            r#"{"widgets":{"attention":{"wide":true}}}"#,
            r#"{"widgets":{"runs":{"wide":1}}}"#,
            r#"{"widgets":{"runs":{"wide":null}}}"#,
            r#"{"widgets":{"runs":{"most":1.5}}}"#,
            r#"{"widgets":{"runs":{"most":9007199254740992}}}"#,
            r#"{"widgets":{"runs":{"on":"yes"}}}"#,
            r#"{"widgets":{"runs":{"rect":{"x":0,"y":0,"w":0,"h":1}}}}"#,
            r#"{"widgets":{"runs":{"rect":{"x":0,"y":0,"w":1,"h":1,"z":1}}}}"#,
            r#"{"canvas":{"on":true}}"#,
            r#"{"canvas":{"name":"Ada!!"}}"#,
            r#"{"canvas":{"name":"a\nb"}}"#,
            r#"{"canvas":{"look":"wild"}}"#,
        ];
        for sent in bad {
            let refused = schema().laid(&none(), &read(sent)).unwrap_err();
            assert_eq!(refused.reason.as_str(), "preferences_undeclared", "{sent}");
        }
    }

    #[test]
    fn what_is_sent_is_laid_over_what_is_kept_a_widget_at_a_time() {
        let held = r#"{"canvas":{"name":"Ada"},"widgets":{"attention":{"on":false},"runs":{"most":2,"wide":true}}}"#;
        let laid = |sent| schema().laid(&read(held), &read(sent)).unwrap();
        assert_eq!(
            laid(r#"{"widgets":{"runs":{"on":true}}}"#),
            r#"{"canvas":{"name":"Ada"},"widgets":{"attention":{"on":false},"runs":{"on":true}}}"#
        );
        assert_eq!(
            laid(r#"{"canvas":{"look":"plain"}}"#),
            r#"{"canvas":{"look":"plain"},"widgets":{"attention":{"on":false},"runs":{"most":2,"wide":true}}}"#
        );
    }

    #[test]
    fn what_another_version_declared_is_neither_read_nor_kept() {
        let held = r#"{"canvas":{"look":"wild","name":"Ada","zoom":2},"widgets":{"clock":{"on":true},"runs":{"most":"2","wide":true}}}"#;
        let trimmed = r#"{"canvas":{"name":"Ada"},"widgets":{"runs":{"wide":true}}}"#;
        assert_eq!(
            json::write(&schema().trimmed(&read(held))),
            json::write(&read(trimmed))
        );
        let laid = schema().laid(&read(held), &read(r#"{"widgets":{}}"#));
        assert_eq!(laid.unwrap(), trimmed);
    }

    #[test]
    fn a_document_is_no_larger_than_one_may_be() {
        let widgets = (0..64).map(|nth| {
            let fields = (0..2).map(|it| (format!("f{it}"), Field::Text(MAX_CHARS)));
            (format!("w{nth}"), fields.collect())
        });
        let schema = Schema {
            widgets: widgets.collect(),
            canvas: Fields::new(),
        };
        let full = |widgets: usize| {
            let text = "a".repeat(MAX_CHARS as usize);
            let held = (0..widgets).map(|nth| {
                let held = object([("f0", (*text).into()), ("f1", (*text).into())]);
                (format!("w{nth}"), held)
            });
            object([("widgets", Value::Object(held.collect()))])
        };
        assert!(schema.laid(&none(), &full(30)).is_ok());
        let refused = schema.laid(&none(), &full(31)).unwrap_err();
        assert_eq!(refused.reason.as_str(), "preferences_too_large");
    }
}
