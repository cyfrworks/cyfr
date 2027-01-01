// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The type of a value a page reads: what a result of a feed has to be. A
//! shape is JSON itself, an object of its `type`, that type's own members
//! and `nullable`.
//!
//! `contracts/vectors/canvas_shape.json` holds what reads, and what is a value
//! of what.

use std::collections::{BTreeMap, BTreeSet};

use prima::json::{Members, Value};
use prima::words::{counted, in_words, named};

const MAX_DEPTH: usize = 8;
const STRING_MAX: (u64, u64) = (256, 4_096);
const LIST_MAX: (u64, u64) = (100, 1_000);
const ENUM_VALUES: usize = 64;
const ENUM_VALUE_CHARS: usize = 256;
const FIELDS: usize = 64;
const NAME_CHARS: usize = 64;

/// Why a shape, a value or a binding is not one, by the words `feed.json`
/// has for it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Why {
    Type,
    Null,
    Max,
    Enum,
    Time,
    UnknownField,
    Required,
    UnknownType,
    UnknownKey,
    Range,
    Name,
    Duplicate,
    Depth,
    Text,
    Reference,
    Size,
}

impl Why {
    /// Each there is.
    #[cfg(test)]
    pub(crate) const ALL: [Self; 16] = [
        Self::Type,
        Self::Null,
        Self::Max,
        Self::Enum,
        Self::Time,
        Self::UnknownField,
        Self::Required,
        Self::UnknownType,
        Self::UnknownKey,
        Self::Range,
        Self::Name,
        Self::Duplicate,
        Self::Depth,
        Self::Text,
        Self::Reference,
        Self::Size,
    ];

    /// The word for it, and the same for a person.
    pub(crate) const fn said(self) -> (&'static str, &'static str) {
        match self {
            Self::Type => ("type", "it is the wrong type"),
            Self::Null => ("null", "it is null"),
            Self::Max => ("max", "it is too long"),
            Self::Enum => ("enum", "it isn't one of the allowed values"),
            Self::Time => ("time", "it isn't a time"),
            Self::UnknownField => ("unknown_field", "no field has that name"),
            Self::Required => ("required", "it is missing"),
            Self::UnknownType => ("unknown_type", "there is no such type"),
            Self::UnknownKey => ("unknown_key", "there is no such field"),
            Self::Range => ("range", "it is too small or too large"),
            Self::Name => ("name", "it isn't a valid name"),
            Self::Duplicate => ("duplicate", "it is there twice"),
            Self::Depth => ("depth", "it is nested too deeply"),
            Self::Text => ("text", "it is empty, too long or not plain text"),
            Self::Reference => ("reference", "it isn't a reagent, or it has a version"),
            Self::Size => ("size", "it is too large"),
        }
    }
}

/// Where something is wrong, as a JSON Pointer (RFC 6901), and why. It names
/// members and holds no value.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Wrong {
    pub(crate) at: String,
    pub(crate) why: Why,
}

impl Wrong {
    pub(crate) fn here(why: Why) -> Self {
        let at = String::new();
        Self { at, why }
    }

    /// The same, inside the member `name`.
    pub(crate) fn within(mut self, name: &str) -> Self {
        let step = name.replace('~', "~0").replace('/', "~1");
        self.at.insert_str(0, &format!("/{step}"));
        self
    }
}

pub(crate) type Reads<T> = Result<T, Wrong>;

pub(crate) fn wrong<T>(why: Why) -> Reads<T> {
    Err(Wrong::here(why))
}

/// Refuses the first member of `members` that is none of `known`.
pub(crate) fn only(members: &Members, known: &[&str]) -> Reads<()> {
    match members.names().find(|name| !known.contains(name)) {
        Some(name) => Err(Wrong::here(Why::UnknownKey).within(name)),
        None => Ok(()),
    }
}

/// What `read` makes of the member `name`, which has to be there.
pub(crate) fn member<'a, T>(
    members: &'a Members,
    name: &str,
    read: impl FnOnce(&'a Value) -> Reads<T>,
) -> Reads<T> {
    let value = members.get(name).ok_or(Wrong::here(Why::Required));
    value.and_then(read).map_err(|wrong| wrong.within(name))
}

/// A shape, with every default it leaves out.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Shape {
    nullable: bool,
    is: Is,
}

#[derive(Debug, Clone, PartialEq)]
enum Is {
    /// Of at most so many characters.
    Text(u64),
    Number,
    Integer,
    Boolean,
    Time,
    /// One of these texts, with what each is called where that is said.
    Enum(Vec<String>, Option<Members>),
    /// Of at most so many.
    List(Box<Shape>, u64),
    /// Its fields, and those of them that have to be there.
    Object(BTreeMap<String, Shape>, BTreeSet<String>),
    /// Anything there is.
    Json,
}

impl Shape {
    pub(crate) fn read(shape: &Value) -> Reads<Self> {
        Self::node(shape, 1)
    }

    fn node(shape: &Value, depth: usize) -> Reads<Self> {
        if depth > MAX_DEPTH {
            return wrong(Why::Depth);
        }
        let shape = shape.as_object().ok_or(Wrong::here(Why::Type))?;
        let kind = shape.get("type").and_then(Value::as_text);
        let known: &[&str] = match kind {
            Some("string") => &["type", "nullable", "max"],
            Some("enum") => &["type", "nullable", "values", "labels"],
            Some("list") => &["type", "nullable", "of", "max"],
            Some("object") => &["type", "nullable", "fields", "required"],
            Some("number" | "integer" | "boolean" | "time" | "json") => &["type", "nullable"],
            _ => return Err(Wrong::here(Why::UnknownType).within("type")),
        };
        only(shape, known)?;
        let nullable = match shape.get("nullable") {
            None => false,
            Some(value) => {
                let refused = || Wrong::here(Why::Type).within("nullable");
                value.as_bool().ok_or_else(refused)?
            }
        };
        let is = match kind {
            Some("string") => Is::Text(bound(shape, STRING_MAX)?),
            Some("number") => Is::Number,
            Some("integer") => Is::Integer,
            Some("boolean") => Is::Boolean,
            Some("time") => Is::Time,
            Some("enum") => {
                let values = member(shape, "values", values)?;
                let labels = shape.get("labels").map(|said| labels(said, &values));
                let labels = labels.transpose().map_err(|it| it.within("labels"))?;
                Is::Enum(values, labels)
            }
            Some("list") => {
                let most = bound(shape, LIST_MAX)?;
                let of = member(shape, "of", |of| Self::node(of, depth + 1))?;
                Is::List(Box::new(of), most)
            }
            Some("object") => {
                let held = member(shape, "fields", names)?;
                let required = match shape.get("required") {
                    None => BTreeSet::new(),
                    Some(_) => member(shape, "required", |named| required(named, held))?,
                };
                let field = |(name, field): (&str, &Value)| {
                    let read = Self::node(field, depth + 1);
                    let read = read.map_err(|it| it.within(name).within("fields"))?;
                    Ok((name.to_owned(), read))
                };
                Is::Object(held.iter().map(field).collect::<Reads<_>>()?, required)
            }
            _ => Is::Json,
        };
        Ok(Self { nullable, is })
    }

    /// What a result has to be, as a person reads it: every field, and all that
    /// its schema holds it to.
    pub(crate) fn said(&self) -> String {
        let text = |text: &String| in_words(&text.as_str().into());
        let is = match &self.is {
            Is::Text(most) => format!("text of up to {}", counted(*most, "character")),
            Is::Number => "a number".to_owned(),
            Is::Integer => "a whole number".to_owned(),
            Is::Boolean => "yes or no".to_owned(),
            Is::Time => "a time".to_owned(),
            Is::Enum(values, labels) => {
                let called = |value: &String| labels.as_ref()?.get(value)?.as_text();
                let each = values.iter().map(|value| match called(value) {
                    None => text(value),
                    Some(label) => {
                        format!("{} (shown as {})", text(value), text(&label.to_owned()))
                    }
                });
                format!("one of {}", each.collect::<Vec<_>>().join(", "))
            }
            Is::List(of, most) => format!("up to {} of ({})", counted(*most, "item"), of.said()),
            Is::Object(fields, _) if fields.is_empty() => "an object without fields".to_owned(),
            Is::Object(fields, required) => {
                let each = fields.iter().map(|(name, of)| {
                    let may_miss = if required.contains(name) {
                        ""
                    } else {
                        " (may be missing)"
                    };
                    let of = match &of.is {
                        // One that may be nothing has its brackets already.
                        Is::Object(held, _) if !held.is_empty() && !of.nullable => {
                            format!("({})", of.said())
                        }
                        _ => of.said(),
                    };
                    format!("{}{may_miss}: {of}", named(name))
                });
                each.collect::<Vec<_>>().join("; ")
            }
            Is::Json => "anything".to_owned(),
        };
        match &self.is {
            _ if !self.nullable => is,
            // Its last field may be nothing too, which would read the same.
            Is::Object(held, _) if !held.is_empty() => format!("({is}), or nothing"),
            _ => format!("{is}, or nothing"),
        }
    }

    /// The one document that says it, with every default written.
    pub(crate) fn write(&self) -> Value {
        let listed = |names: &mut dyn Iterator<Item = &String>| {
            Value::List(names.map(|name| Value::from(name.as_str())).collect())
        };
        let mut members = Members::new();
        let mut put = |name: &str, value| members.insert(name.to_owned(), value);
        let kind = match &self.is {
            Is::Text(most) => {
                put("max", (*most).into());
                "string"
            }
            Is::Number => "number",
            Is::Integer => "integer",
            Is::Boolean => "boolean",
            Is::Time => "time",
            Is::Enum(values, labels) => {
                put("values", listed(&mut values.iter()));
                if let Some(labels) = labels {
                    put("labels", Value::Object(labels.clone()));
                }
                "enum"
            }
            Is::List(of, most) => {
                put("of", of.write());
                put("max", (*most).into());
                "list"
            }
            Is::Object(fields, required) => {
                let fields = fields.iter().map(|(name, of)| (name.clone(), of.write()));
                put("fields", Value::Object(fields.collect()));
                put("required", listed(&mut required.iter()));
                "object"
            }
            Is::Json => "json",
        };
        put("type", kind.into());
        put("nullable", Value::Bool(self.nullable));
        Value::Object(members)
    }

    /// Fails at the first part of `value` that is not of this shape.
    pub(crate) fn holds(&self, value: &Value) -> Reads<()> {
        let of = |is: bool, why| if is { Ok(()) } else { wrong(why) };
        let text = || value.as_text().ok_or(Wrong::here(Why::Type));
        if *value == Value::Null {
            return of(self.nullable, Why::Null);
        }
        match &self.is {
            Is::Text(most) => of(text()?.chars().count() as u64 <= *most, Why::Max),
            Is::Number => of(
                matches!(value, Value::Integer(_) | Value::Float(_)),
                Why::Type,
            ),
            Is::Integer => of(matches!(value, Value::Integer(_)), Why::Type),
            Is::Boolean => of(matches!(value, Value::Bool(_)), Why::Type),
            Is::Time => of(is_time(text()?), Why::Time),
            Is::Enum(values, _) => {
                let text = text()?;
                of(values.iter().any(|value| value == text), Why::Enum)
            }
            Is::List(each, most) => {
                let items = value.as_list().ok_or(Wrong::here(Why::Type))?;
                of(items.len() as u64 <= *most, Why::Max)?;
                for (at, item) in items.iter().enumerate() {
                    each.holds(item).map_err(|it| it.within(&at.to_string()))?;
                }
                Ok(())
            }
            Is::Object(fields, required) => {
                let members = value.as_object().ok_or(Wrong::here(Why::Type))?;
                let known = fields.keys().map(String::as_str);
                let names: BTreeSet<&str> = known.chain(members.names()).collect();
                for name in names {
                    let held = match (fields.get(name), members.get(name)) {
                        (Some(field), Some(value)) => field.holds(value),
                        (Some(_), None) => of(!required.contains(name), Why::Required),
                        (None, _) => wrong(Why::UnknownField),
                    };
                    held.map_err(|it| it.within(name))?;
                }
                Ok(())
            }
            Is::Json => Ok(()),
        }
    }
}

/// The `max` of a text or a list.
fn bound(shape: &Members, (otherwise, most): (u64, u64)) -> Reads<u64> {
    let read = |max: &Value| match max {
        Value::Integer(max) => {
            let max = max.as_u64().filter(|max| (1..=most).contains(max));
            max.ok_or(Wrong::here(Why::Range))
        }
        _ => wrong(Why::Type),
    };
    match shape.get("max") {
        None => Ok(otherwise),
        Some(_) => member(shape, "max", read),
    }
}

fn values(values: &Value) -> Reads<Vec<String>> {
    let values = values.as_list().ok_or(Wrong::here(Why::Type))?;
    if !(1..=ENUM_VALUES).contains(&values.len()) {
        return wrong(Why::Range);
    }
    let mut read: Vec<String> = Vec::new();
    for (at, value) in values.iter().enumerate() {
        let value = match value.as_text() {
            None => wrong(Why::Type),
            Some(text) if !said(text) => wrong(Why::Range),
            Some(text) if read.iter().any(|it| it == text) => wrong(Why::Duplicate),
            Some(text) => Ok(text.to_owned()),
        };
        read.push(value.map_err(|it| it.within(&at.to_string()))?);
    }
    Ok(read)
}

fn said(text: &str) -> bool {
    (1..=ENUM_VALUE_CHARS).contains(&text.chars().count())
}

/// Labels name every value and no other, each in a sentence.
fn labels(labels: &Value, values: &[String]) -> Reads<Members> {
    let labels = labels.as_object().ok_or(Wrong::here(Why::Type))?;
    let known: Vec<&str> = values.iter().map(String::as_str).collect();
    only(labels, &known).map_err(|it| Wrong {
        why: Why::Enum,
        ..it
    })?;
    if let Some(value) = known.iter().find(|value| !labels.contains_key(value)) {
        return Err(Wrong::here(Why::Required).within(value));
    }
    for value in known {
        member(labels, value, |label| match label.as_text() {
            None => wrong(Why::Type),
            Some(label) if !said(label) => wrong(Why::Range),
            Some(_) => Ok(()),
        })?;
    }
    Ok(labels.clone())
}

/// The fields of an object, each by a name it can have.
fn names(fields: &Value) -> Reads<&Members> {
    let fields = fields.as_object().ok_or(Wrong::here(Why::Type))?;
    if fields.len() > FIELDS {
        return wrong(Why::Range);
    }
    let is_name = |name: &str| {
        (1..=NAME_CHARS).contains(&name.chars().count()) && !name.chars().any(char::is_control)
    };
    match fields.names().find(|name| !is_name(name)) {
        Some(name) => Err(Wrong::here(Why::Name).within(name)),
        None => Ok(fields),
    }
}

fn required(names: &Value, fields: &Members) -> Reads<BTreeSet<String>> {
    let names = names.as_list().ok_or(Wrong::here(Why::Type))?;
    let mut read = BTreeSet::new();
    for (at, name) in names.iter().enumerate() {
        let named = match name.as_text() {
            None => wrong(Why::Type),
            Some(name) if !fields.contains_key(name) => wrong(Why::UnknownField),
            Some(name) if !read.insert(name.to_owned()) => wrong(Why::Duplicate),
            Some(_) => Ok(()),
        };
        named.map_err(|it| it.within(&at.to_string()))?;
    }
    Ok(read)
}

/// So many digits at the start of `text`, as a number, and the rest.
fn digits(text: &str, count: usize) -> Option<(u32, &str)> {
    let (digits, rest) = text.split_at_checked(count)?;
    let all = digits.bytes().all(|b| b.is_ascii_digit());
    all.then(|| Some((digits.parse().ok()?, rest)))?
}

/// Whether `text` is an ISO 8601 date and time with how far it is from UTC,
/// as every reader of the carried canvases takes one: `T` or a space between
/// the two, any fraction of a second, `Z` or an offset of hours and, if any,
/// minutes.
fn is_time(text: &str) -> bool {
    moment(text).is_some()
}

fn moment(text: &str) -> Option<()> {
    let is = |held: bool| held.then_some(());
    let (year, rest) = digits(text.strip_prefix(['+', '-']).unwrap_or(text), 4)?;
    let (month, rest) = digits(rest.strip_prefix('-')?, 2)?;
    let (day, rest) = digits(rest.strip_prefix('-')?, 2)?;
    // Counted back past the first too: -4 is a leap year as 4 is.
    let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;
    let last = match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 if leap => 29,
        2 => 28,
        _ => return None,
    };
    is((1..=last).contains(&day))?;
    let (hour, rest) = digits(rest.strip_prefix(['T', ' '])?, 2)?;
    let (minute, rest) = digits(rest.strip_prefix(':')?, 2)?;
    let (second, rest) = digits(rest.strip_prefix(':')?, 2)?;
    is(hour < 24 && minute < 60 && second < 60)?;
    let offset = match rest.strip_prefix(['.', ',']) {
        None => rest,
        Some(fraction) => {
            let rest = fraction.trim_start_matches(|c: char| c.is_ascii_digit());
            is(rest.len() < fraction.len())?;
            rest
        }
    };
    if offset == "Z" {
        return Some(());
    }
    // West of UTC by nothing is written without a colon alone.
    is(offset != "-00:00")?;
    let (hours, rest) = digits(offset.strip_prefix(['+', '-'])?, 2)?;
    let minutes = match rest.strip_prefix(':').unwrap_or(rest) {
        "" if rest.is_empty() => 0,
        minutes => {
            let (minutes, rest) = digits(minutes, 2)?;
            is(rest.is_empty())?;
            minutes
        }
    };
    is(hours < 24 && minutes < 60)
}

#[cfg(test)]
mod tests {
    use prima::digest::Digest;
    use prima::json::{self, object};
    use prima::testkit::{cases, text, vectors};

    use super::*;

    /// A value of a fixture's, as the wire would spell it.
    fn value(of: &serde_json::Value) -> Value {
        json::read(of.to_string().as_bytes()).unwrap()
    }

    fn met(wrong: &Wrong) -> (&str, &str) {
        (wrong.at.as_str(), wrong.why.said().0)
    }

    fn expected(case: &serde_json::Value) -> (&str, &str) {
        (text(&case["path"]), text(&case["reason"]))
    }

    /// A person signs for what a result has to be as its card says it. So no two
    /// shapes are said alike, whichever part of one may be nothing or missing.
    #[test]
    fn no_two_shapes_are_said_alike() {
        let of = |nullable, is| Shape { nullable, is };
        let object = |fields: &[(&str, &Shape)], required: &[&str]| {
            let fields = fields
                .iter()
                .map(|(name, of)| ((*name).to_owned(), (*of).clone()));
            let required = required.iter().map(|name| (*name).to_owned());
            Is::Object(fields.collect(), required.collect())
        };
        let mut shapes: Vec<Shape> = [
            Is::Text(9),
            Is::Integer,
            Is::Object(BTreeMap::new(), BTreeSet::new()),
        ]
        .into_iter()
        .flat_map(|is| [false, true].map(|nullable| of(nullable, is.clone())))
        .collect();
        // Each in a field and in a list, and those in a field again.
        for _ in 0..2 {
            let within = shapes.iter().flat_map(|one| {
                let a_field = object(&[("a", one)], &["a"]);
                let may_miss = object(&[("a", one)], &[]);
                let whole = of(false, Is::Integer);
                let two = object(&[("a", &whole), ("b", one)], &["a", "b"]);
                let list = Is::List(Box::new(one.clone()), 3);
                [a_field, may_miss, two, list]
            });
            let within =
                within.flat_map(|is| [false, true].map(|nullable| of(nullable, is.clone())));
            shapes.extend(within.collect::<Vec<_>>());
            shapes.dedup();
        }
        let mut said: BTreeMap<String, &Shape> = BTreeMap::new();
        for shape in &shapes {
            if let Some(other) = said.insert(shape.said(), shape) {
                assert_eq!(other, shape, "{}", shape.said());
            }
        }
        let number = of(false, Is::Integer);
        let nothing = of(true, Is::Integer);
        for (is, nullable, says) in [
            (
                object(&[("a", &nothing)], &["a"]),
                false,
                "a: a whole number, or nothing",
            ),
            (
                object(&[("a", &number)], &["a"]),
                true,
                "(a: a whole number), or nothing",
            ),
        ] {
            let one = of(nullable, is);
            assert_eq!(one.said(), says);
            // And it has one pair of brackets where another holds it.
            let held = of(false, object(&[("b", &one)], &["b"]));
            let inside = if nullable {
                says.to_owned()
            } else {
                format!("({says})")
            };
            assert_eq!(held.said(), format!("b: {inside}"));
        }
    }

    #[test]
    fn a_shape_and_its_values_are_what_every_reader_takes_them_for() {
        let vectors = vectors("canvas_shape");
        // No manifest says what a function answers: its WIT does, and
        // whoever sets a feed says what of that they count on.
        vectors.assert_sections(
            &[
                "types",
                "max_depth",
                "reasons",
                "shapes",
                "canonical",
                "spellings",
                "times",
                "values",
            ],
            &["results"],
        );
        assert_eq!(vectors.section("max_depth"), MAX_DEPTH);
        for name in vectors.texts("types") {
            // Each needs what it needs and is known all the same.
            let read = Shape::read(&object([("type", name.into())]));
            assert!(read.is_ok() || read.unwrap_err().why == Why::Required);
        }
        let reasons = vectors.section("reasons").as_object().unwrap();
        for reason in reasons.keys() {
            assert!(Why::ALL.iter().any(|why| why.said().0 == reason));
        }

        let shapes = vectors.section("shapes");
        for case in cases(&shapes["valid"]) {
            let read = Shape::read(&value(&case["shape"])).unwrap();
            let normalized = value(&case["normalized"]);
            assert_eq!(read.write(), normalized, "{}", case["why"]);
            assert_eq!(Shape::read(&normalized), Ok(read.clone()));
            assert_eq!(read.holds(&value(&case["fixture"])), Ok(()));
        }
        for case in cases(&shapes["invalid"]) {
            let refused = Shape::read(&value(&case["shape"])).unwrap_err();
            assert_eq!(met(&refused), expected(case), "{}", case["why"]);
        }
        let digest = |shape: &serde_json::Value| {
            let read = Shape::read(&value(shape)).unwrap();
            Digest::of_json(&read.write()).unwrap().to_string()
        };
        for case in vectors.cases("spellings") {
            for shape in cases(&case["shapes"]) {
                assert_eq!(digest(shape), text(&case["digest"]), "{}", case["why"]);
            }
        }
        let canonical = vectors.section("canonical");
        assert_eq!(digest(&canonical["shape"]), text(&canonical["digest"]));

        for case in vectors.cases("values") {
            let shape = Shape::read(&value(&case["shape"])).unwrap();
            for held in cases(&case["valid"]) {
                assert_eq!(shape.holds(&value(held)), Ok(()), "{held}");
            }
            for case in case["invalid"].as_array().unwrap() {
                let refused = shape.holds(&value(&case["value"])).unwrap_err();
                assert_eq!(met(&refused), expected(case), "{}", case["why"]);
            }
        }
        let times = vectors.section("times");
        for case in cases(&times["valid"]) {
            assert!(is_time(text(&case["value"])), "{case}");
        }
        for case in cases(&times["invalid"]) {
            assert!(!is_time(text(case)), "{case}");
        }
    }
}
