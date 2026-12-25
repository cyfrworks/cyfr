// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! JSON as CYFR's wires read and write it.
//!
//! `read` refuses what two readers could take two ways: bytes that are no
//! UTF-8, half a surrogate pair, a raw control character in a string, a
//! number past a double's range, an integer longer than
//! `MAX_INTEGER_CHARS`, nesting past `MAX_DEPTH`, anything after the one
//! value, and a member given twice. `read_carried` is the same but for the
//! last: the carried Locus wires read a member given twice as its first
//! (`wire_json.json`), and nothing else reads so.

use std::collections::BTreeMap;
use std::collections::btree_map::Entry;
use std::fmt;

use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::value::RawValue;

/// The most characters an integer is written in, its sign among them.
pub const MAX_INTEGER_CHARS: usize = 1_024;

/// The most lists and objects nested in one another.
pub const MAX_DEPTH: usize = 4_096;

/// The greatest integer every reader holds exactly: 2^53 − 1.
pub const MAX_SAFE_INTEGER: u64 = (1 << 53) - 1;

/// An object's members by name.
pub type Members = BTreeMap<String, Value>;

/// One JSON value. An integer is kept whole and is never a float: `1.0` is
/// no integer.
#[derive(Clone, PartialEq)]
pub enum Value {
    Null,
    Bool(bool),
    Integer(Integer),
    Float(f64),
    Text(String),
    List(Vec<Value>),
    Object(Members),
}

/// An integer of any size a wire carries, by its decimal digits.
#[derive(Clone, PartialEq, Eq)]
pub struct Integer(String);

impl Integer {
    pub fn as_i64(&self) -> Option<i64> {
        self.0.parse().ok()
    }

    pub fn as_u64(&self) -> Option<u64> {
        self.0.parse().ok()
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl From<u64> for Integer {
    fn from(value: u64) -> Self {
        Self(value.to_string())
    }
}

impl From<i64> for Integer {
    fn from(value: i64) -> Self {
        Self(value.to_string())
    }
}

/// The shape of a value and never its content: a document can carry what a
/// log must not.
impl fmt::Debug for Value {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Null => f.write_str("null"),
            Self::Bool(_) => f.write_str("a boolean"),
            Self::Integer(_) => f.write_str("an integer"),
            Self::Float(_) => f.write_str("a number"),
            Self::Text(text) => write!(f, "a text of {} bytes", text.len()),
            Self::List(items) => write!(f, "a list of {}", items.len()),
            Self::Object(members) => write!(f, "an object of {}", members.len()),
        }
    }
}

impl Value {
    pub fn as_text(&self) -> Option<&str> {
        if let Self::Text(text) = self {
            Some(text)
        } else {
            None
        }
    }

    /// A non-negative integer up to `MAX_SAFE_INTEGER`.
    pub fn as_integer(&self) -> Option<u64> {
        if let Self::Integer(value) = self {
            value.as_u64().filter(|value| *value <= MAX_SAFE_INTEGER)
        } else {
            None
        }
    }

    pub fn as_bool(&self) -> Option<bool> {
        if let Self::Bool(value) = self {
            Some(*value)
        } else {
            None
        }
    }

    pub fn as_list(&self) -> Option<&[Value]> {
        if let Self::List(items) = self {
            Some(items)
        } else {
            None
        }
    }

    pub fn as_object(&self) -> Option<&Members> {
        if let Self::Object(members) = self {
            Some(members)
        } else {
            None
        }
    }

    pub fn get(&self, name: &str) -> Option<&Value> {
        self.as_object()?.get(name)
    }
}

impl From<&str> for Value {
    fn from(text: &str) -> Self {
        Self::Text(text.to_owned())
    }
}

impl From<u64> for Value {
    fn from(value: u64) -> Self {
        Self::Integer(value.into())
    }
}

/// An object of `members`.
pub fn object<const N: usize>(members: [(&str, Value); N]) -> Value {
    Value::Object(
        members
            .into_iter()
            .map(|(name, value)| (name.to_owned(), value))
            .collect(),
    )
}

/// Why bytes are no document.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unreadable {
    NotUtf8,
    /// Not JSON at this byte.
    Syntax(usize),
    /// Lists and objects past `MAX_DEPTH`.
    TooDeep,
    /// An integer past `MAX_INTEGER_CHARS`, or a number past a double's
    /// range.
    Number,
    /// A member given twice.
    Duplicate,
}

impl fmt::Display for Unreadable {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotUtf8 => f.write_str("the document is not UTF-8"),
            Self::Syntax(at) => write!(f, "the document is not JSON at byte {at}"),
            Self::TooDeep => write!(f, "the document is nested deeper than {MAX_DEPTH}"),
            Self::Number => f.write_str("the document holds a number out of range"),
            Self::Duplicate => f.write_str("the document gives one member twice"),
        }
    }
}

impl std::error::Error for Unreadable {}

/// The one value `bytes` spell.
pub fn read(bytes: &[u8]) -> Result<Value, Unreadable> {
    Reader::new(bytes, false)?.document()
}

/// The one value `bytes` spell as the carried Locus wires read it: a
/// member given twice is its first.
pub fn read_carried(bytes: &[u8]) -> Result<Value, Unreadable> {
    Reader::new(bytes, true)?.document()
}

struct Reader<'a> {
    text: &'a str,
    at: usize,
    first_wins: bool,
}

/// A list or an object begun and not ended.
enum Open {
    List(Vec<Value>),
    /// Its members, and the name whose value is next.
    Object(Members, String),
}

impl<'a> Reader<'a> {
    fn new(bytes: &'a [u8], first_wins: bool) -> Result<Self, Unreadable> {
        let text = std::str::from_utf8(bytes).map_err(|_| Unreadable::NotUtf8)?;
        Ok(Self {
            text,
            at: 0,
            first_wins,
        })
    }

    fn peek(&self) -> Option<u8> {
        self.text.as_bytes().get(self.at).copied()
    }

    fn syntax<T>(&self) -> Result<T, Unreadable> {
        Err(Unreadable::Syntax(self.at))
    }

    fn space(&mut self) {
        while matches!(self.peek(), Some(b' ' | b'\t' | b'\n' | b'\r')) {
            self.at += 1;
        }
    }

    /// Takes `byte`, after any space, if it is next.
    fn take(&mut self, byte: u8) -> bool {
        self.space();
        let next = self.peek() == Some(byte);
        self.at += usize::from(next);
        next
    }

    fn word(&mut self, word: &str, value: Value) -> Result<Value, Unreadable> {
        if !self.text[self.at..].starts_with(word) {
            return self.syntax();
        }
        self.at += word.len();
        Ok(value)
    }

    /// The document, read with a stack of its own: nesting costs no call.
    fn document(mut self) -> Result<Value, Unreadable> {
        let mut open: Vec<Open> = Vec::new();
        loop {
            self.space();
            let mut value = match self.peek() {
                Some(b'{') => {
                    self.deepen(&open)?;
                    if self.take(b'}') {
                        Value::Object(Members::new())
                    } else {
                        let name = self.name()?;
                        open.push(Open::Object(Members::new(), name));
                        continue;
                    }
                }
                Some(b'[') => {
                    self.deepen(&open)?;
                    if self.take(b']') {
                        Value::List(Vec::new())
                    } else {
                        open.push(Open::List(Vec::new()));
                        continue;
                    }
                }
                Some(b'"') => Value::Text(self.string()?),
                Some(b'-' | b'0'..=b'9') => self.number()?,
                Some(b't') => self.word("true", Value::Bool(true))?,
                Some(b'f') => self.word("false", Value::Bool(false))?,
                Some(b'n') => self.word("null", Value::Null)?,
                _ => return self.syntax(),
            };
            // The value ends every list and object it is the last of.
            loop {
                match open.pop() {
                    None => {
                        self.space();
                        return if self.at == self.text.len() {
                            Ok(value)
                        } else {
                            self.syntax()
                        };
                    }
                    Some(Open::List(mut items)) => {
                        items.push(value);
                        if self.take(b',') {
                            open.push(Open::List(items));
                            break;
                        }
                        if !self.take(b']') {
                            return self.syntax();
                        }
                        value = Value::List(items);
                    }
                    Some(Open::Object(mut members, name)) => {
                        match members.entry(name) {
                            Entry::Vacant(entry) => {
                                entry.insert(value);
                            }
                            Entry::Occupied(_) if self.first_wins => {}
                            Entry::Occupied(_) => return Err(Unreadable::Duplicate),
                        }
                        if self.take(b',') {
                            let name = self.name()?;
                            open.push(Open::Object(members, name));
                            break;
                        }
                        if !self.take(b'}') {
                            return self.syntax();
                        }
                        value = Value::Object(members);
                    }
                }
            }
        }
    }

    /// Takes the bracket that begins a list or an object inside `open`.
    fn deepen(&mut self, open: &[Open]) -> Result<(), Unreadable> {
        self.at += 1;
        if open.len() == MAX_DEPTH {
            Err(Unreadable::TooDeep)
        } else {
            Ok(())
        }
    }

    fn name(&mut self) -> Result<String, Unreadable> {
        self.space();
        if self.peek() != Some(b'"') {
            return self.syntax();
        }
        let name = self.string()?;
        if self.take(b':') {
            Ok(name)
        } else {
            self.syntax()
        }
    }

    fn string(&mut self) -> Result<String, Unreadable> {
        self.at += 1;
        let mut out = String::new();
        loop {
            let from = self.at;
            while !matches!(self.peek(), None | Some(b'"' | b'\\' | 0..=0x1f)) {
                self.at += 1;
            }
            out.push_str(&self.text[from..self.at]);
            match self.peek() {
                Some(b'"') => {
                    self.at += 1;
                    return Ok(out);
                }
                Some(b'\\') => {
                    self.at += 1;
                    out.push(self.escape()?);
                }
                _ => return self.syntax(),
            }
        }
    }

    fn escape(&mut self) -> Result<char, Unreadable> {
        let Some(byte) = self.peek() else {
            return self.syntax();
        };
        self.at += 1;
        Ok(match byte {
            b'"' => '"',
            b'\\' => '\\',
            b'/' => '/',
            b'b' => '\u{8}',
            b'f' => '\u{c}',
            b'n' => '\n',
            b'r' => '\r',
            b't' => '\t',
            b'u' => {
                let high = self.unit()?;
                let code = if (0xd800..0xdc00).contains(&high) {
                    if !self.text[self.at..].starts_with("\\u") {
                        return self.syntax();
                    }
                    self.at += 2;
                    let low = self.unit()?;
                    if !(0xdc00..0xe000).contains(&low) {
                        return self.syntax();
                    }
                    0x10000 + ((high - 0xd800) << 10) + (low - 0xdc00)
                } else {
                    high
                };
                // A lone low surrogate is no character.
                match char::from_u32(code) {
                    Some(character) => character,
                    None => return self.syntax(),
                }
            }
            _ => return self.syntax(),
        })
    }

    /// Four hexadecimal digits.
    fn unit(&mut self) -> Result<u32, Unreadable> {
        let digits = self.text.as_bytes().get(self.at..self.at + 4);
        let Some(digits) = digits.filter(|digits| digits.iter().all(u8::is_ascii_hexdigit)) else {
            return self.syntax();
        };
        self.at += 4;
        Ok(digits.iter().fold(0, |code, digit| {
            code << 4 | (*digit as char).to_digit(16).unwrap_or_default()
        }))
    }

    fn digits(&mut self) -> Result<(), Unreadable> {
        let from = self.at;
        while matches!(self.peek(), Some(b'0'..=b'9')) {
            self.at += 1;
        }
        if self.at == from {
            self.syntax()
        } else {
            Ok(())
        }
    }

    fn number(&mut self) -> Result<Value, Unreadable> {
        let from = self.at;
        self.at += usize::from(self.peek() == Some(b'-'));
        let zero = self.peek() == Some(b'0');
        if zero {
            self.at += 1;
        } else {
            self.digits()?;
        }
        let fraction = self.peek() == Some(b'.');
        if fraction {
            self.at += 1;
            self.digits()?;
        }
        let exponent = matches!(self.peek(), Some(b'e' | b'E'));
        if exponent {
            self.at += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.at += 1;
            }
            self.digits()?;
        }
        let spelled = &self.text[from..self.at];
        if !fraction && !exponent {
            if spelled.len() > MAX_INTEGER_CHARS {
                return Err(Unreadable::Number);
            }
            let whole = if spelled == "-0" { "0" } else { spelled };
            return Ok(Value::Integer(Integer(whole.to_owned())));
        }
        // A zero raised to any power is zero, whatever its sign.
        if zero && !fraction {
            return Ok(Value::Float(0.0));
        }
        match spelled.parse::<f64>() {
            Ok(value) if value.is_finite() => Ok(Value::Float(value)),
            _ => Err(Unreadable::Number),
        }
    }
}

/// How `write_text` spells a control character that has no short escape.
#[derive(Clone, Copy)]
pub(crate) enum Hex {
    Upper,
    Lower,
}

pub(crate) fn write_text(text: &str, hex: Hex, out: &mut String) {
    out.push('"');
    for character in text.chars() {
        match character {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\u{8}' => out.push_str("\\b"),
            '\t' => out.push_str("\\t"),
            '\n' => out.push_str("\\n"),
            '\u{c}' => out.push_str("\\f"),
            '\r' => out.push_str("\\r"),
            '\0'..='\u{1f}' => {
                let code = character as u32;
                out.push_str(&match hex {
                    Hex::Upper => format!("\\u{code:04X}"),
                    Hex::Lower => format!("\\u{code:04x}"),
                });
            }
            _ => out.push(character),
        }
    }
    out.push('"');
}

/// `value` as ECMAScript writes a number (RFC 8785 §3.2.2.3).
pub(crate) fn write_float(value: f64, out: &mut String) {
    if value == 0.0 {
        out.push('0');
        return;
    }
    // The shortest digits that read back as `value`, and its exponent.
    let shortest = format!("{:e}", value.abs());
    let (mantissa, exponent) = shortest.split_once('e').unwrap_or((&shortest, "0"));
    let digits: String = mantissa.chars().filter(char::is_ascii_digit).collect();
    let point = exponent.parse::<i32>().unwrap_or_default() + 1;
    let count = i32::try_from(digits.len()).unwrap_or(i32::MAX);
    if value < 0.0 {
        out.push('-');
    }
    let zeros = |n: i32| "0".repeat(usize::try_from(n).unwrap_or_default());
    if (count..=21).contains(&point) {
        out.push_str(&digits);
        out.push_str(&zeros(point - count));
    } else if (1..=21).contains(&point) {
        let (whole, rest) = digits.split_at(usize::try_from(point).unwrap_or_default());
        out.push_str(&format!("{whole}.{rest}"));
    } else if (-5..=0).contains(&point) {
        out.push_str(&format!("0.{}{digits}", zeros(-point)));
    } else {
        let (first, rest) = digits.split_at(1);
        let dot = if rest.is_empty() { "" } else { "." };
        let sign = if point > 0 { '+' } else { '-' };
        out.push_str(&format!("{first}{dot}{rest}e{sign}{}", (point - 1).abs()));
    }
}

/// `value` as the wires write it: no space, members in the order of their
/// names' bytes, and only what JSON requires escaped.
pub fn write(value: &Value) -> String {
    let mut out = String::new();
    write_into(value, &mut out);
    out
}

fn write_into(value: &Value, out: &mut String) {
    match value {
        Value::Null => out.push_str("null"),
        Value::Bool(value) => out.push_str(if *value { "true" } else { "false" }),
        Value::Integer(value) => out.push_str(value.as_str()),
        Value::Float(value) => write_float(*value, out),
        Value::Text(text) => write_text(text, Hex::Upper, out),
        Value::List(items) => {
            out.push('[');
            for (index, item) in items.iter().enumerate() {
                if index > 0 {
                    out.push(',');
                }
                write_into(item, out);
            }
            out.push(']');
        }
        Value::Object(members) => {
            write_members(
                members.iter().map(|(name, value)| (name.as_str(), value)),
                out,
            );
        }
    }
}

/// An object's members in the order given.
pub(crate) fn write_members<'a>(
    members: impl Iterator<Item = (&'a str, &'a Value)>,
    out: &mut String,
) {
    out.push('{');
    for (index, (name, value)) in members.enumerate() {
        if index > 0 {
            out.push(',');
        }
        write_text(name, Hex::Upper, out);
        out.push(':');
        write_into(value, out);
    }
    out.push('}');
}

/// An argument whose schema leaves its shape open: any one document, read
/// by `read`, with the bytes it came in counted.
#[derive(Debug, Clone, PartialEq)]
pub struct Document {
    value: Value,
    bytes: usize,
}

impl Document {
    pub fn parse(text: &str) -> Result<Self, Unreadable> {
        Ok(Self {
            value: read(text.as_bytes())?,
            bytes: text.len(),
        })
    }

    pub fn value(&self) -> &Value {
        &self.value
    }

    /// The bytes it was written in.
    pub fn bytes(&self) -> usize {
        self.bytes
    }
}

impl<'de> Deserialize<'de> for Document {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = Box::<RawValue>::deserialize(deserializer)?;
        Self::parse(raw.get()).map_err(serde::de::Error::custom)
    }
}

impl Serialize for Document {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        RawValue::from_string(write(&self.value))
            .map_err(serde::ser::Error::custom)?
            .serialize(serializer)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::{case_bytes, vectors};

    /// Whether `value` is what the vector's own reader made of a document.
    fn same(value: &Value, expected: &serde_json::Value) -> bool {
        use serde_json::Value as Json;
        match (value, expected) {
            (Value::Null, Json::Null) => true,
            (Value::Bool(a), Json::Bool(b)) => a == b,
            // The test's own reader holds a longer integer as a double.
            (Value::Integer(a), Json::Number(b)) => {
                a.as_str() == b.to_string()
                    || b.is_f64() && a.as_str().parse::<f64>().ok() == b.as_f64()
            }
            (Value::Float(a), Json::Number(b)) => {
                b.is_f64() && b.as_f64().map(f64::to_bits) == Some(a.to_bits())
            }
            (Value::Text(a), Json::String(b)) => a == b,
            (Value::List(a), Json::Array(b)) => {
                a.len() == b.len() && a.iter().zip(b).all(|(a, b)| same(a, b))
            }
            (Value::Object(a), Json::Object(b)) => {
                a.len() == b.len()
                    && a.iter()
                        .all(|(name, a)| b.get(name).is_some_and(|b| same(a, b)))
            }
            _ => false,
        }
    }

    #[test]
    fn wire_json_reads() {
        for case in vectors("wire_json").raw_cases("reads") {
            let why = case["why"].get();
            let doc: String = serde_json::from_str(case["doc_b64"].get()).unwrap();
            let read = read_carried(&crate::b64::decode(&doc).unwrap());
            if case.get("go").is_some_and(|go| go.get() == "\"too_deep\"") {
                assert_eq!(read, Err(Unreadable::TooDeep), "{why}");
                continue;
            }
            let read = read.unwrap_or_else(|refused| panic!("{why}: {refused}"));
            let expected = case["value"].get();
            match serde_json::from_str(expected) {
                Ok(expected) => assert!(same(&read, &expected), "{why}"),
                // An integer past what the test's own reader holds.
                Err(_) => assert_eq!(write(&read), expected, "{why}"),
            }
        }
    }

    #[test]
    fn wire_json_refused() {
        for case in vectors("wire_json").cases("refused") {
            let bytes = case_bytes(case, "doc_b64");
            assert!(read_carried(&bytes).is_err(), "{}", case["why"]);
            assert!(read(&bytes).is_err(), "{}", case["why"]);
        }
    }

    #[test]
    fn wire_json_writes() {
        for case in vectors("wire_json").cases("writes") {
            // Jason's own float form and its order past 32 members, which
            // no other writer spells.
            if case.get("go").is_some_and(|go| go == "unwritable") {
                continue;
            }
            let json = case["value_json"].as_str().unwrap();
            let value = read_carried(json.as_bytes()).unwrap();
            assert_eq!(
                write(&value).as_bytes(),
                case_bytes(case, "bytes_b64"),
                "{}",
                case["why"]
            );
        }
    }

    #[test]
    fn only_the_carried_wires_take_a_member_twice() {
        let twice = br#"{"a":1,"a":2}"#;
        assert_eq!(read(twice), Err(Unreadable::Duplicate));
        assert_eq!(read_carried(twice).unwrap(), object([("a", 1u64.into())]));
        assert_eq!(read(br#"{"a":{"b":1,"b":1}}"#), Err(Unreadable::Duplicate));
    }

    #[test]
    fn nesting_stops_at_its_bound() {
        let nested = |depth: usize| [vec![b'['; depth], vec![b']'; depth]].concat();
        assert!(read(&nested(MAX_DEPTH)).is_ok());
        assert_eq!(read(&nested(MAX_DEPTH + 1)), Err(Unreadable::TooDeep));
    }

    #[test]
    fn a_document_counts_its_bytes_and_refuses_what_read_refuses() {
        let document: Document = serde_json::from_str(r#" {"b": 1, "a": [2]} "#).unwrap();
        assert_eq!(document.bytes(), r#"{"b": 1, "a": [2]}"#.len());
        assert_eq!(
            serde_json::to_string(&document).unwrap(),
            r#"{"a":[2],"b":1}"#
        );
        assert!(serde_json::from_str::<Document>(r#"{"a":1,"a":2}"#).is_err());
    }
}
