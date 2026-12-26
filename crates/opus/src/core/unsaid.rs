// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a run that was shown a credential said, taken apart for the teller
//! and put together again without the credential.
//!
//! The teller masks a text. What a run says is a list of JSON objects, and a
//! credential can be spelled in it in two ways: inside one of them, or by
//! several of them together, as a text that comes a piece at a time is. So
//! the teller is asked of each object as one line, and of each *place*: all
//! the texts at the same path of the objects, behind each other. An object is
//! written down only as one the teller found nothing in, by its line and by
//! every place it is part of.
//!
//! The end of a place may be the beginning of a credential whose rest is not
//! said yet. Cut short there, the teller masks it (`Raw::Cut`), and by that
//! it is known: the object it begins in waits, and so does every one after
//! it, until more is said or the run is over.

use std::collections::BTreeMap;

use prima::json::{self, Value, object};
use prima::mask::MASK;

/// All the texts at one path of the objects, in their order, as JSON
/// spells what is between the quotes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Place {
    path: String,
    pub(crate) text: String,
    /// Which object each part is of, and where in `text` the part ends.
    parts: Vec<(usize, usize)>,
}

impl Place {
    /// The first object with a part here.
    pub(crate) fn first(&self) -> usize {
        self.parts.first().map_or(0, |(said, _)| *said)
    }

    /// The object in which `text` begins what `cut`, the same text masked
    /// as one that stopped short, masks at its end. None when nothing at its
    /// end could begin a credential. `text` holds none whole.
    pub(crate) fn unfinished(&self, cut: &str) -> Option<usize> {
        if cut == self.text {
            return None;
        }
        let kept = cut.strip_suffix(MASK).filter(|kept| {
            // Anything else is no answer to what was asked: all of it waits.
            self.text.starts_with(kept)
        });
        let from = kept.map_or(0, str::len);
        let part = self.parts.iter().find(|(_, ends)| *ends > from);
        Some(part.map_or(self.first(), |(said, _)| *said))
    }
}

/// `text` as JSON spells it between its quotes.
fn spelled(text: &str) -> String {
    let quoted = json::write(&Value::from(text));
    let inside = quoted.strip_prefix('"').and_then(|it| it.strip_suffix('"'));
    inside.unwrap_or_default().to_owned()
}

fn gather(at: usize, path: &str, value: &Value, places: &mut BTreeMap<String, Place>) {
    match value {
        Value::Text(text) if !text.is_empty() => {
            let place = places.entry(path.to_owned()).or_insert_with(|| Place {
                path: path.to_owned(),
                text: String::new(),
                parts: Vec::new(),
            });
            place.text.push_str(&spelled(text));
            place.parts.push((at, place.text.len()));
        }
        Value::List(items) => {
            let path = format!("{path}[]");
            items.iter().for_each(|it| gather(at, &path, it, places));
        }
        Value::Object(members) => {
            for (name, value) in members.iter() {
                gather(at, &format!("{path}.{}", spelled(name)), value, places);
            }
        }
        Value::Null | Value::Bool(_) | Value::Integer(_) | Value::Float(_) | Value::Text(_) => {}
    }
}

/// The places of `said`.
pub(crate) fn places(said: &[Value]) -> Vec<Place> {
    let mut places = BTreeMap::new();
    for (at, value) in said.iter().enumerate() {
        gather(at, "", value, &mut places);
    }
    places.into_values().collect()
}

/// All the teller is asked of at once: each of `said` on a line of its own,
/// and then each of `places`. JSON spells no line break as itself, so a line
/// ends where it does.
pub(crate) fn asked(said: &[Value], places: &[Place]) -> String {
    let said = said.iter().map(json::write);
    let texts = places.iter().map(|place| place.text.clone());
    said.chain(texts).collect::<Vec<_>>().join("\n")
}

/// `said` without what the teller masked: `masked` is what `asked` came to.
/// One in whose line it found something is that line, or a mark that
/// something was there where the line reads as no object any more. Where it
/// found something only in a place, several of them spell it, and none of
/// them keeps its text there. None when `masked` answers something else.
pub(crate) fn without(said: Vec<Value>, places: &[Place], masked: &str) -> Option<Vec<Value>> {
    let lines: Vec<&str> = masked.split('\n').collect();
    if lines.len() != said.len() + places.len() {
        return None;
    }
    let (own, shared) = lines.split_at(said.len());
    let mut found = false;
    let mut next = Vec::with_capacity(said.len());
    for (value, line) in said.into_iter().zip(own) {
        next.push(if json::write(&value) == *line {
            value
        } else {
            found = true;
            let read = json::read(line.as_bytes()).ok();
            let read = read.filter(|it| it.as_object().is_some() == value.as_object().is_some());
            read.unwrap_or_else(|| object([("redacted", Value::Bool(true))]))
        });
    }
    if found {
        // What is left of each place is looked at again.
        return Some(next);
    }
    for (place, text) in places.iter().zip(shared) {
        if place.text != *text {
            next = next.into_iter().map(|it| blank(it, "", place)).collect();
        }
    }
    Some(next)
}

/// `value` with the mask in the place of each of its texts at `place`.
fn blank(value: Value, path: &str, place: &Place) -> Value {
    match value {
        Value::Text(text) if !text.is_empty() && path == place.path => MASK.into(),
        Value::List(items) => {
            let path = format!("{path}[]");
            let items = items.into_iter().map(|it| blank(it, &path, place));
            Value::List(items.collect())
        }
        Value::Object(members) => {
            let member = |(name, value): (&str, &Value)| {
                let path = format!("{path}.{}", spelled(name));
                (name.to_owned(), blank(value.clone(), &path, place))
            };
            Value::Object(members.iter().map(member).collect())
        }
        other => other,
    }
}

#[cfg(test)]
mod tests {
    use prima::mask::Forms;

    use super::*;

    const SECRET: &str = "sk-live/7f3A \"q\"";

    fn said(texts: &[&str]) -> Vec<Value> {
        let read = |text: &&str| json::read(text.as_bytes()).unwrap();
        texts.iter().map(read).collect()
    }

    /// The teller's own rule, over the whole text.
    fn whole(text: &str) -> String {
        let forms = Forms::of_credentials(&[SECRET]);
        let mut stream = forms.stream();
        let mut masked = stream.push(text.as_bytes());
        masked.extend(stream.finish());
        String::from_utf8(masked).unwrap()
    }

    fn cut(text: &str) -> String {
        let forms = Forms::of_credentials(&[SECRET]);
        let mut stream = forms.stream();
        let mut masked = stream.push(text.as_bytes());
        masked.extend(stream.cut());
        String::from_utf8(masked).unwrap()
    }

    /// `said` as it is written down once nothing more is said.
    fn settled(mut said: Vec<Value>) -> Vec<Value> {
        for _ in 0..4 {
            let places = places(&said);
            let asked = asked(&said, &places);
            let masked = whole(&asked);
            if masked == asked {
                return said;
            }
            said = without(said, &places, &masked).unwrap();
        }
        panic!("the mask is masked for ever")
    }

    fn written(said: &[Value]) -> Vec<String> {
        said.iter().map(json::write).collect()
    }

    #[test]
    fn what_holds_nothing_is_what_was_said() {
        let said = said(&[
            r#"{"n":1,"of":["a","b"],"text":"sk-live is not one"}"#,
            r#"{"text":""}"#,
        ]);
        assert_eq!(settled(said.clone()), said);
        let places = places(&said);
        let texts: Vec<_> = places.iter().map(|it| (&*it.path, &*it.text)).collect();
        assert_eq!(texts, [(".of[]", "ab"), (".text", "sk-live is not one")]);
    }

    #[test]
    fn a_credential_inside_one_object_is_masked_and_the_rest_is_kept() {
        let inside = object([
            ("name", "before".into()),
            ("text", format!("it is {SECRET}.").as_str().into()),
        ]);
        assert_eq!(
            written(&settled(vec![inside])),
            [r#"{"name":"before","text":"it is [REDACTED]."}"#]
        );
        // As the name of a member too, and in an encoding.
        let named = object([(SECRET, Value::from(1))]);
        assert_eq!(written(&settled(vec![named])), [r#"{"[REDACTED]":1}"#]);
        let encoded = prima::b64::encode(SECRET.as_bytes());
        let encoded = object([("v", encoded.as_str().into())]);
        assert_eq!(written(&settled(vec![encoded])), [r#"{"v":"[REDACTED]"}"#]);
    }

    #[test]
    fn a_line_that_reads_as_no_object_any_more_says_so() {
        let forms = Forms::of_credentials(&["12345678"]);
        let said = said(&[r#"{"n":12345678}"#, r#"{"n":1}"#]);
        let places = places(&said);
        let masked = String::from_utf8(forms.whole(asked(&said, &places).as_bytes())).unwrap();
        let next = without(said, &places, &masked).unwrap();
        assert_eq!(written(&next), [r#"{"redacted":true}"#, r#"{"n":1}"#]);
    }

    /// Every way to cut the credential in two: neither half is written.
    #[test]
    fn a_credential_several_objects_spell_is_in_none_of_them() {
        for at in 1..SECRET.len() {
            let (one, other) = SECRET.split_at(at);
            let piece = |text: &str| {
                object([
                    ("text", text.into()),
                    ("type", "text.delta".into()),
                    ("n", Value::from(at as u64)),
                ])
            };
            let between = object([("type", "ping".into())]);
            let said = vec![piece(one), between.clone(), piece(other)];
            let next = settled(said);
            let masked = object([
                ("text", MASK.into()),
                ("type", "text.delta".into()),
                ("n", Value::from(at as u64)),
            ]);
            assert_eq!(next, [masked.clone(), between, masked], "cut at {at}");
        }
    }

    #[test]
    fn the_end_of_a_place_that_begins_a_credential_waits_with_all_after_it() {
        let said = said(&[
            r#"{"text":"all is well. "}"#,
            r#"{"text":"the key is sk-li"}"#,
            r#"{"other":"x"}"#,
            r#"{"text":"ve"}"#,
        ]);
        let places = places(&said);
        assert_eq!(whole(&asked(&said, &places)), asked(&said, &places));
        let waits = |place: &Place| place.unfinished(&cut(&place.text));
        let text = places.iter().find(|it| it.path == ".text").unwrap();
        assert_eq!(waits(text), Some(1));
        let other = places.iter().find(|it| it.path == ".other").unwrap();
        assert_eq!(waits(other), None);
        // The beginning is in one and the end of what came in another.
        let whole_text = "all is well. the key is sk-live";
        assert_eq!(text.text, whole_text);
        // What is no answer to it keeps all of it waiting.
        assert_eq!(text.unfinished("something else"), Some(0));
        assert_eq!(text.unfinished("[REDACTED]"), Some(0));
    }

    #[test]
    fn an_answer_of_other_lines_is_none() {
        let said = said(&[r#"{"a":"b"}"#]);
        let places = places(&said);
        for masked in ["", "{\"a\":\"b\"}", "{\"a\":\"b\"}\nb\nc"] {
            assert_eq!(without(said.clone(), &places, masked), None, "{masked:?}");
        }
    }
}
