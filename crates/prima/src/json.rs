// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! JSON as CYFR's wires read and write it.
//!
//! `read` refuses what two readers could take two ways: bytes that are no
//! UTF-8, half a surrogate pair, a raw control character in a string, a
//! number past a double's range, an integer longer than
//! `MAX_INTEGER_CHARS`, nesting past `MAX_DEPTH`, more values than
//! `MAX_VALUES`, anything after the one value, and a member given twice.
//! `read_within` is the same to a smaller number of values, for what a
//! stranger wrote. `read_carried` is `read_within` but for the last: the
//! carried Locus wires read a member given twice as its first
//! (`wire_json.json`), and nothing else reads so.
//!
//! `write` is how every wire writes a document, a float as a float:
//! `100.0`. The bytes a digest or a signature covers are `jcs::canonical`'s,
//! which spells the same number `100`.

use std::fmt;

use serde::de::{DeserializeSeed, EnumAccess, IntoDeserializer as _, VariantAccess, Visitor};
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use serde_json::value::RawValue;
use zeroize::Zeroize;

/// The most characters an integer is written in, its sign among them.
pub const MAX_INTEGER_CHARS: usize = 1_024;

/// The most lists and objects nested in one another that are read, by every
/// reader of the Locus wires, in whichever language (`wire_json.json`). Letting
/// a value go, copying it, comparing it and writing it each take a call a
/// level, so the bound is what keeps a document from taking more stack than
/// the thread it is on has. What puts a document read into one of its own
/// adds the few levels it is written with.
pub const MAX_DEPTH: usize = 128;

/// The most values of a document that are read: itself, and each item and
/// member at any depth of it. A value is written in as little as two bytes
/// and held in up to about a hundred beside its text, so what a document is
/// written in does not say what it takes.
///
/// This many are more than the largest document the home itself writes has,
/// a canvas's. Who reads what a program, a guest or a tool server wrote names
/// a smaller number of their own.
pub const MAX_VALUES: usize = 1 << 20;

/// The greatest integer every reader holds exactly: 2^53 − 1.
pub const MAX_SAFE_INTEGER: u64 = (1 << 53) - 1;

/// An object's members, found by name. Each keeps the place it was given
/// in, which only `write` reads: two objects of the same members are equal
/// in any order.
#[derive(Clone, Default)]
pub struct Members {
    /// In the order of their names' bytes, and no name twice.
    by_name: Vec<Member>,
    /// Past every place taken.
    next: usize,
}

#[derive(Clone)]
struct Member {
    name: String,
    place: usize,
    value: Value,
}

impl Members {
    pub fn new() -> Self {
        Self::default()
    }

    /// Of `given`, each at its place. None where a name is given twice,
    /// unless its `first` is the one that counts.
    fn gathered(mut given: Vec<Member>, first: bool) -> Option<Self> {
        let next = given.len();
        // The first of a name stays the first.
        given.sort_by(|one, other| one.name.cmp(&other.name));
        given.dedup_by(|later, earlier| later.name == earlier.name);
        given.shrink_to_fit();
        (first || given.len() == next).then_some(Self {
            by_name: given,
            next,
        })
    }

    fn find(&self, name: &str) -> Result<usize, usize> {
        self.by_name
            .binary_search_by(|it| it.name.as_str().cmp(name))
    }

    pub fn len(&self) -> usize {
        self.by_name.len()
    }

    pub fn is_empty(&self) -> bool {
        self.by_name.is_empty()
    }

    pub fn get(&self, name: &str) -> Option<&Value> {
        self.find(name).ok().map(|at| &self.by_name[at].value)
    }

    pub fn contains_key(&self, name: &str) -> bool {
        self.find(name).is_ok()
    }

    /// Puts `value` last under `name`, or in the place of the value already
    /// there, which is answered.
    pub fn insert(&mut self, name: String, value: Value) -> Option<Value> {
        match self.find(&name) {
            Ok(at) => Some(std::mem::replace(&mut self.by_name[at].value, value)),
            Err(at) => {
                let place = self.next;
                self.next += 1;
                self.by_name.insert(at, Member { name, place, value });
                None
            }
        }
    }

    pub fn remove(&mut self, name: &str) -> Option<Value> {
        let at = self.find(name).ok()?;
        Some(self.by_name.remove(at).value)
    }

    /// The names, in the order of their bytes.
    pub fn names(&self) -> impl Iterator<Item = &str> {
        self.by_name.iter().map(|it| it.name.as_str())
    }

    /// The members, in the order of their names' bytes.
    pub fn iter(&self) -> impl Iterator<Item = (&str, &Value)> {
        self.by_name.iter().map(|it| (it.name.as_str(), &it.value))
    }

    /// The members in the order they were given.
    fn as_given(&self) -> Vec<(&str, &Value)> {
        let mut placed: Vec<_> = self.by_name.iter().collect();
        placed.sort_unstable_by_key(|it| it.place);
        placed
            .into_iter()
            .map(|it| (it.name.as_str(), &it.value))
            .collect()
    }

    /// About how many bytes they are held in.
    pub fn held_bytes(&self) -> usize {
        let of = |it: &Member| piece(it.name.capacity()) + it.value.held_bytes();
        let places = self.by_name.capacity() * size_of::<Member>();
        piece(places) + self.by_name.iter().map(of).sum::<usize>()
    }
}

/// What a piece of memory of `bytes` takes, with what keeping it does.
const fn piece(bytes: usize) -> usize {
    match bytes {
        0 => 0,
        1..16 => 32,
        _ => bytes + 16,
    }
}

impl PartialEq for Members {
    fn eq(&self, other: &Self) -> bool {
        self.len() == other.len() && self.iter().eq(other.iter())
    }
}

/// How many there are and never their names: a document can carry what a
/// log must not.
impl fmt::Debug for Members {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "an object of {}", self.len())
    }
}

impl FromIterator<(String, Value)> for Members {
    fn from_iter<I: IntoIterator<Item = (String, Value)>>(members: I) -> Self {
        let member = |(place, (name, value))| Member { name, place, value };
        let mut by_name: Vec<_> = members.into_iter().enumerate().map(member).collect();
        let next = by_name.len();
        by_name.sort_by(|one, other| one.name.cmp(&other.name));
        by_name.dedup_by(|later, earlier| {
            let is_again = later.name == earlier.name;
            if is_again {
                std::mem::swap(&mut later.value, &mut earlier.value);
            }
            is_again
        });
        Self { by_name, next }
    }
}

impl<const N: usize> From<[(String, Value); N]> for Members {
    fn from(members: [(String, Value); N]) -> Self {
        members.into_iter().collect()
    }
}

/// One JSON value. An integer is kept whole and is never a float: `1.0` is
/// no integer.
#[derive(Clone, PartialEq)]
pub enum Value {
    Null,
    Bool(bool),
    Integer(Integer),
    Float(Float),
    Text(String),
    List(Vec<Value>),
    Object(Members),
}

/// A number with a fraction or an exponent. It is finite: JSON spells no
/// other, so none can be made.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Float(f64);

impl Float {
    /// None for an infinity and for what is not a number.
    pub fn new(value: f64) -> Option<Self> {
        value.is_finite().then_some(Self(value))
    }

    pub const fn get(self) -> f64 {
        self.0
    }
}

impl Serialize for Float {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_f64(self.0)
    }
}

impl<'de> Deserialize<'de> for Float {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let value = f64::deserialize(deserializer)?;
        Self::new(value).ok_or_else(|| serde::de::Error::custom("not a finite number"))
    }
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

    /// Whether whoever keeps numbers as doubles, a browser above all, writes
    /// each number of it as it is written here, and reads no other as it.
    pub fn is_exact_in_doubles(&self) -> bool {
        match self {
            Self::Null | Self::Bool(_) | Self::Text(_) => true,
            Self::Integer(number) => {
                let small = number.as_i64();
                small.is_some_and(|n| {
                    n.unsigned_abs() <= MAX_SAFE_INTEGER && n.to_string() == number.0
                })
            }
            // A double without a fraction is spelled as an integer there, up to
            // where it is spelled with an exponent.
            Self::Float(number) => number.0.fract() != 0.0 || number.0.abs() >= 1e21,
            Self::List(items) => items.iter().all(Self::is_exact_in_doubles),
            Self::Object(members) => members.iter().all(|(_, it)| it.is_exact_in_doubles()),
        }
    }

    /// The most lists and objects nested in one another, itself among them.
    pub fn depth(&self) -> usize {
        let deepest = match self {
            Self::List(items) => items.iter().map(Self::depth).max(),
            Self::Object(members) => members.iter().map(|(_, value)| value.depth()).max(),
            Self::Null | Self::Bool(_) | Self::Integer(_) | Self::Float(_) | Self::Text(_) => {
                return 0;
            }
        };
        1 + deepest.unwrap_or_default()
    }

    /// About how many bytes it is held in, beside the value itself.
    pub fn held_bytes(&self) -> usize {
        match self {
            Self::Null | Self::Bool(_) | Self::Float(_) => 0,
            Self::Integer(value) => piece(value.0.capacity()),
            Self::Text(text) => piece(text.capacity()),
            Self::List(items) => {
                let held = items.iter().map(Self::held_bytes).sum::<usize>();
                piece(items.capacity() * size_of::<Self>()) + held
            }
            Self::Object(members) => members.held_bytes(),
        }
    }
}

/// Clears every text of a document that holds what must not be left in
/// memory, its members' names and its integers' digits among them, and leaves
/// null in its place.
impl Zeroize for Value {
    fn zeroize(&mut self) {
        match self {
            Self::Null | Self::Bool(_) | Self::Float(_) => {}
            Self::Integer(value) => value.0.zeroize(),
            Self::Text(text) => text.zeroize(),
            Self::List(items) => items.iter_mut().for_each(Self::zeroize),
            Self::Object(members) => {
                for member in &mut members.by_name {
                    member.name.zeroize();
                    member.value.zeroize();
                }
            }
        }
        *self = Self::Null;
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
    /// More values than its reader takes.
    TooMany,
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
            Self::TooMany => f.write_str("the document holds more values than are read"),
            Self::Number => f.write_str("the document holds a number out of range"),
            Self::Duplicate => f.write_str("the document gives one member twice"),
        }
    }
}

impl std::error::Error for Unreadable {}

/// The one value `bytes` spell.
pub fn read(bytes: &[u8]) -> Result<Value, Unreadable> {
    read_within(bytes, MAX_VALUES)
}

/// The one value `bytes` spell, of at most so many `values` in all.
pub fn read_within(bytes: &[u8], values: usize) -> Result<Value, Unreadable> {
    Reader::new(bytes, values, false)?.document()
}

/// The one value `bytes` spell, of at most so many `values` in all, as the
/// carried Locus wires read it: a member given twice is its first.
pub fn read_carried(bytes: &[u8], values: usize) -> Result<Value, Unreadable> {
    Reader::new(bytes, values, true)?.document()
}

struct Reader<'a> {
    text: &'a str,
    at: usize,
    /// How many more values are read.
    left: usize,
    first_wins: bool,
}

/// A list or an object begun and not ended.
enum Open {
    List(Vec<Value>),
    /// Its members, and the name whose value is next.
    Object(Vec<Member>, String),
}

impl<'a> Reader<'a> {
    fn new(bytes: &'a [u8], values: usize, first_wins: bool) -> Result<Self, Unreadable> {
        let text = std::str::from_utf8(bytes).map_err(|_| Unreadable::NotUtf8)?;
        Ok(Self {
            text,
            at: 0,
            left: values,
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
            self.left = self.left.checked_sub(1).ok_or(Unreadable::TooMany)?;
            let mut value = match self.peek() {
                Some(b'{') => {
                    self.deepen(&open)?;
                    if self.take(b'}') {
                        Value::Object(Members::new())
                    } else {
                        let name = self.name()?;
                        open.push(Open::Object(Vec::new(), name));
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
                        items.shrink_to_fit();
                        value = Value::List(items);
                    }
                    Some(Open::Object(mut members, name)) => {
                        let place = members.len();
                        members.push(Member { name, place, value });
                        if self.take(b',') {
                            let name = self.name()?;
                            open.push(Open::Object(members, name));
                            break;
                        }
                        if !self.take(b'}') {
                            return self.syntax();
                        }
                        let members = Members::gathered(members, self.first_wins);
                        value = Value::Object(members.ok_or(Unreadable::Duplicate)?);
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
                    out.shrink_to_fit();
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
            return Ok(Value::Float(Float(0.0)));
        }
        let value = spelled.parse().ok().and_then(Float::new);
        value.map(Value::Float).ok_or(Unreadable::Number)
    }
}

/// How `write_text` spells a control character that has no short escape.
#[derive(Clone, Copy)]
pub enum Hex {
    Upper,
    Lower,
}

/// The bytes `write_text` writes `text` in.
pub fn text_len(text: &str) -> usize {
    let written = |byte: u8| match byte {
        b'"' | b'\\' | b'\n' | b'\r' | b'\t' | 0x08 | 0x0c => 2,
        0..=0x1f => 6,
        _ => 1,
    };
    2 + text.bytes().map(written).sum::<usize>()
}

/// `text` as a JSON string, quoted and escaped, at the end of `out`.
pub fn write_text(text: &str, hex: Hex, out: &mut String) {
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

/// The shortest digits that read back as `value`, its sign aside, and how
/// many of them come before the point. Where two numbers of that many
/// digits read back and are as near to it, they are the even one's: the
/// choice of ECMAScript (ECMA-262, `Number::toString`) and of the carried
/// writers.
fn shortest(value: f64) -> (String, i32) {
    let value = value.abs();
    // The standard library's shortest digits are the nearest too, and of a
    // tie the greater.
    let nearest = format!("{value:e}");
    let (mantissa, exponent) = nearest.split_once('e').unwrap_or((&nearest, "0"));
    let digits: String = mantissa.chars().filter(char::is_ascii_digit).collect();
    let point = exponent.parse::<i32>().unwrap_or_default() + 1;
    let digits = even_of_a_tie(value, &digits, point).unwrap_or(digits);
    (digits, point)
}

/// The even neighbour of `digits`, where `value` is exactly halfway between
/// the two and the neighbour reads back as `value` in as many digits. None
/// where `digits` are already the ones to write.
fn even_of_a_tie(value: f64, digits: &str, point: i32) -> Option<String> {
    let count = i32::try_from(digits.len()).ok()?;
    let nearest: u128 = digits.parse().ok()?;
    if nearest.is_multiple_of(2) {
        return None;
    }
    // `value` is `nearest` times ten to this power, nearly, and exactly
    // `odd` times two to `power`.
    let ten = point - count;
    let bits = value.to_bits();
    let (fraction, biased) = (bits & ((1 << 52) - 1), (bits >> 52) & 0x7ff);
    let (mantissa, power) = match biased {
        0 => (fraction, -1074),
        biased => (fraction | 1 << 52, i32::try_from(biased).ok()? - 1075),
    };
    if mantissa == 0 {
        return None;
    }
    let zeros = mantissa.trailing_zeros();
    let (odd, power) = (
        u128::from(mantissa >> zeros),
        power + i32::try_from(zeros).ok()?,
    );
    let five = 5u128.checked_pow(ten.unsigned_abs());
    [nearest - 1, nearest + 1]
        .into_iter()
        .find(|even| {
            // Halfway is `nearest + even` halves of ten to that power, an odd
            // count of them: twice `value` is as many only where the powers of
            // two agree and the odd parts do.
            let halves = nearest + even;
            let is_halfway = power + 1 == ten
                && five.is_some_and(|five| {
                    if ten >= 0 {
                        halves.checked_mul(five) == Some(odd)
                    } else {
                        odd.checked_mul(five) == Some(halves)
                    }
                });
            is_halfway
                && even.to_string().len() == digits.len()
                && format!("{even}e{ten}").parse() == Ok(value)
        })
        .map(|even| even.to_string())
}

fn zeros(count: i32) -> String {
    "0".repeat(usize::try_from(count).unwrap_or_default())
}

/// `value` as a float of the wires: always with a point, and in whichever
/// of its decimal and scientific forms is shorter, the decimal one of two as
/// short. From 2^53 on, where a double skips integers, scientific.
fn write_float(Float(value): Float, out: &mut String) {
    if value.is_sign_negative() {
        out.push('-');
    }
    if value == 0.0 {
        out.push_str("0.0");
        return;
    }
    let (digits, point) = shortest(value);
    let count = i32::try_from(digits.len()).unwrap_or(i32::MAX);
    let (first, rest) = digits.split_at(1);
    let rest = if rest.is_empty() { "0" } else { rest };
    let scientific = format!("{first}.{rest}e{}", point - 1);
    let exact = value.abs() < (MAX_SAFE_INTEGER + 1) as f64;
    // Its length without spelling its zeros, of which there can be 323.
    let length = if point <= 0 {
        2 - point + count
    } else if point >= count {
        point + 2
    } else {
        count + 1
    };
    if !exact || usize::try_from(length).is_ok_and(|length| length > scientific.len()) {
        out.push_str(&scientific);
    } else if point <= 0 {
        out.push_str(&format!("0.{}{digits}", zeros(-point)));
    } else if point >= count {
        out.push_str(&format!("{digits}{}.0", zeros(point - count)));
    } else {
        let (whole, rest) = digits.split_at(usize::try_from(point).unwrap_or_default());
        out.push_str(&format!("{whole}.{rest}"));
    }
}

/// `value` as ECMAScript writes a number (RFC 8785 §3.2.2.3).
pub(crate) fn write_canonical_float(Float(value): Float, out: &mut String) {
    if value == 0.0 {
        out.push('0');
        return;
    }
    let (digits, point) = shortest(value);
    let count = i32::try_from(digits.len()).unwrap_or(i32::MAX);
    if value < 0.0 {
        out.push('-');
    }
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

/// The most members an object is written in the order of their names.
const MAX_ORDERED_MEMBERS: usize = 32;

/// `value` as the wires write it: no space, and only what JSON requires
/// escaped. An object's members go in the order of their names' bytes, and
/// those of one past `MAX_ORDERED_MEMBERS` in the order they were given, as
/// the carried writers leave them: a document passed on keeps its bytes.
pub fn write(value: &Value) -> String {
    let mut out = String::new();
    write_into(value, &mut out);
    out
}

/// `value` as the text it is stored and sent as. None of one that JSON has
/// no form for: a number that is none, or a map named by no texts.
pub fn text(value: &(impl Serialize + ?Sized)) -> Option<String> {
    serde_json::to_string(value).ok()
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
        Value::Object(members) if members.len() > MAX_ORDERED_MEMBERS => {
            write_members(members.as_given().into_iter(), out);
        }
        Value::Object(members) => write_members(members.iter(), out),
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

/// Reads a struct from an object and from nothing else, and an enum's
/// members likewise. A derived one also reads a list, each member by its
/// place, and a name alone as an object of that one member: what is spelled
/// two ways is refused.
pub struct FromObject<D>(pub D);

impl<'de, D: Deserializer<'de>> Deserializer<'de> for FromObject<D> {
    type Error = D::Error;

    /// What a derived struct asks for.
    fn deserialize_any<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, D::Error> {
        self.0.deserialize_map(visitor)
    }

    fn deserialize_enum<V: Visitor<'de>>(
        self,
        name: &'static str,
        variants: &'static [&'static str],
        visitor: V,
    ) -> Result<V::Value, D::Error> {
        self.0.deserialize_enum(name, variants, Cases(visitor))
    }

    serde::forward_to_deserialize_any! {
        bool i8 i16 i32 i64 i128 u8 u16 u32 u64 u128 f32 f64 char str string bytes byte_buf
        option unit unit_struct newtype_struct seq tuple tuple_struct map struct identifier
        ignored_any
    }
}

/// An enum's visitor, given each case's members as `FromObject` reads them.
struct Cases<T>(T);

impl<'de, V: Visitor<'de>> Visitor<'de> for Cases<V> {
    type Value = V::Value;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.expecting(f)
    }

    fn visit_enum<A: EnumAccess<'de>>(self, access: A) -> Result<V::Value, A::Error> {
        self.0.visit_enum(Cases(access))
    }
}

impl<'de, A: EnumAccess<'de>> EnumAccess<'de> for Cases<A> {
    type Error = A::Error;
    type Variant = Cases<A::Variant>;

    fn variant_seed<S: DeserializeSeed<'de>>(
        self,
        seed: S,
    ) -> Result<(S::Value, Self::Variant), A::Error> {
        let (name, held) = self.0.variant_seed(seed)?;
        Ok((name, Cases(held)))
    }
}

impl<'de, A: VariantAccess<'de>> VariantAccess<'de> for Cases<A> {
    type Error = A::Error;

    fn unit_variant(self) -> Result<(), A::Error> {
        self.0.unit_variant()
    }

    fn newtype_variant_seed<S: DeserializeSeed<'de>>(self, seed: S) -> Result<S::Value, A::Error> {
        self.0.newtype_variant_seed(seed)
    }

    fn tuple_variant<V: Visitor<'de>>(self, len: usize, visitor: V) -> Result<V::Value, A::Error> {
        self.0.tuple_variant(len, visitor)
    }

    fn struct_variant<V: Visitor<'de>>(
        self,
        _fields: &'static [&'static str],
        visitor: V,
    ) -> Result<V::Value, A::Error> {
        self.0.newtype_variant_seed(ObjectOf(visitor))
    }
}

/// A visitor, as the seed of the object it reads.
struct ObjectOf<V>(V);

impl<'de, V: Visitor<'de>> DeserializeSeed<'de> for ObjectOf<V> {
    type Value = V::Value;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<V::Value, D::Error> {
        deserializer.deserialize_map(self.0)
    }
}

/// Reads an enum of names from a text and from nothing else. A derived one
/// also reads an object of that one name.
pub struct FromName<D>(pub D);

impl<'de, D: Deserializer<'de>> Deserializer<'de> for FromName<D> {
    type Error = D::Error;

    /// What a derived enum asks for.
    fn deserialize_any<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, D::Error> {
        self.0.deserialize_str(Name(visitor))
    }

    serde::forward_to_deserialize_any! {
        bool i8 i16 i32 i64 i128 u8 u16 u32 u64 u128 f32 f64 char str string bytes byte_buf
        option unit unit_struct newtype_struct seq tuple tuple_struct map struct enum
        identifier ignored_any
    }
}

struct Name<V>(V);

impl<'de, V: Visitor<'de>> Visitor<'de> for Name<V> {
    type Value = V::Value;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.expecting(f)
    }

    fn visit_str<E: serde::de::Error>(self, name: &str) -> Result<V::Value, E> {
        self.0.visit_enum(name.into_deserializer())
    }
}

/// Makes a struct, or an enum whose cases hold something, one that is read
/// from an object alone. Its derives carry `#[serde(remote = "Self")]`,
/// which leaves the two traits to this.
#[macro_export]
macro_rules! object_only {
    ($($name:ident),+ $(,)?) => {
        $crate::read_only!(FromObject: $($name),+);
    };
}

/// Makes an enum of names one that is read from a text alone, as
/// `object_only!` does a struct.
#[macro_export]
macro_rules! name_only {
    ($($name:ident),+ $(,)?) => {
        $crate::read_only!(FromName: $($name),+);
    };
}

/// For `object_only!` and `name_only!`.
#[doc(hidden)]
#[macro_export]
macro_rules! read_only {
    ($by:ident: $($name:ident),+) => {$(
        impl<'de> ::serde::Deserialize<'de> for $name {
            fn deserialize<D: ::serde::Deserializer<'de>>(
                deserializer: D,
            ) -> ::core::result::Result<Self, D::Error> {
                $name::deserialize($crate::json::$by(deserializer))
            }
        }

        impl ::serde::Serialize for $name {
            fn serialize<S: ::serde::Serializer>(
                &self,
                serializer: S,
            ) -> ::core::result::Result<S::Ok, S::Error> {
                $name::serialize(self, serializer)
            }
        }
    )+};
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
    use std::collections::BTreeMap;

    use super::*;
    use crate::testkit::{case_bytes, integer, vectors};

    /// Whether `value` is what `expected` spells: an integer digit for
    /// digit, whatever its length, and a float bit for bit. It is read a
    /// level at a time, by its text and never by a number the test's own
    /// reader would hold otherwise.
    fn same(value: &Value, expected: &RawValue) -> bool {
        let mut waiting = vec![(value, expected.to_owned())];
        while let Some((value, expected)) = waiting.pop() {
            let text = expected.get();
            let same = match value {
                Value::Null => text == "null",
                Value::Bool(value) => text == if *value { "true" } else { "false" },
                Value::Integer(value) => text == value.as_str(),
                Value::Float(value) => {
                    let spelled = text.contains(['.', 'e', 'E']);
                    let read = text.parse().map(f64::to_bits);
                    spelled && read == Ok(value.get().to_bits())
                }
                Value::Text(value) => {
                    serde_json::from_str::<String>(text).is_ok_and(|text| text == *value)
                }
                Value::List(items) => {
                    let Ok(expected) = serde_json::from_str::<Vec<Box<RawValue>>>(text) else {
                        return false;
                    };
                    let same = items.len() == expected.len();
                    waiting.extend(items.iter().zip(expected));
                    same
                }
                Value::Object(members) => {
                    type Expected = BTreeMap<String, Box<RawValue>>;
                    let Ok(expected) = serde_json::from_str::<Expected>(text) else {
                        return false;
                    };
                    let same = members.names().eq(expected.keys());
                    waiting.extend(
                        members
                            .iter()
                            .map(|(_, value)| value)
                            .zip(expected.into_values()),
                    );
                    same
                }
            };
            if !same {
                return false;
            }
        }
        true
    }

    /// As a browser reads each, and writes it again: `JSON.stringify` of what
    /// `JSON.parse` made of it. A whole number past 2^53 − 1 is one of several
    /// that it reads as the same, and none of them counts as coming back.
    #[test]
    fn what_a_browser_writes_back_as_it_was_is_known() {
        for (text, comes_back) in [
            ("0", true),
            ("-0", false),
            ("9007199254740991", true),
            ("-9007199254740991", true),
            ("9007199254740992", false),
            ("9007199254740993", false),
            ("100000000000000000000", false),
            ("1.0", false),
            ("-0.0", false),
            ("1e2", false),
            ("1e20", false),
            ("1e21", true),
            ("1.5e300", true),
            ("0.1", true),
            ("-0.5", true),
            ("5e-324", true),
        ] {
            for within in [text.to_owned(), format!(r#"{{"a":[true,{{"b":{text}}}]}}"#)] {
                let value = read(within.as_bytes()).unwrap();
                assert_eq!(value.is_exact_in_doubles(), comes_back, "{within}");
            }
        }
        assert!(read(br#"["1.0",null]"#).unwrap().is_exact_in_doubles());
    }

    #[test]
    fn two_integers_a_double_takes_for_one_are_two() {
        let raw = |text: &str| RawValue::from_string(text.to_owned()).unwrap();
        let (one, other) = ("18446744073709551616", "18446744073709551617");
        for (value, expected, held) in [
            (one, one, true),
            (one, other, false),
            (
                "[1,18446744073709551616]",
                "[1,18446744073709551617]",
                false,
            ),
            (
                r#"{"a":18446744073709551616}"#,
                r#"{"a":18446744073709551617}"#,
                false,
            ),
            // Nor is an integer the float of the same value.
            ("1", "1.0", false),
            ("1.0", "1", false),
            (r#"{"a":1,"b":2}"#, r#"{"b":2,"a":1}"#, true),
            (r#"{"a":1}"#, r#"{"a":1,"b":2}"#, false),
        ] {
            let read = read(value.as_bytes()).unwrap();
            assert_eq!(same(&read, &raw(expected)), held, "{value} {expected}");
        }
    }

    #[test]
    fn a_float_that_is_no_number_is_none() {
        for value in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
            // So neither writer can be handed one.
            assert_eq!(Float::new(value), None, "{value}");
        }
        for (value, wire, canonical) in [
            (
                f64::MAX,
                "1.7976931348623157e308",
                "1.7976931348623157e+308",
            ),
            (
                f64::MIN,
                "-1.7976931348623157e308",
                "-1.7976931348623157e+308",
            ),
        ] {
            let value = Value::Float(Float::new(value).unwrap());
            assert_eq!(write(&value), wire);
            assert_eq!(crate::jcs::canonical(&value).unwrap(), canonical);
        }
        // Past a double's range, on the way in as well.
        assert!(serde_json::from_str::<Float>("1e999").is_err());
        assert_eq!(read(b"1e999"), Err(Unreadable::Number));
    }

    #[test]
    fn a_number_halfway_between_two_spellings_is_written_as_the_even_one() {
        // Each of the first five, given by its bits, is exactly halfway
        // between two numbers of as few digits, and both read back as it:
        // a count of quarters or of eighths that ends in .25, .75, .125
        // and .375. What ECMAScript writes (Node's `JSON.stringify`) and
        // what the carried writers write (Erlang's shortest form) are the
        // same digits, the even ones. The last two are halfway between
        // nothing.
        for (bits, written) in [
            (0x4314_3ff3_c1cb_0959, "1424953923781206.2"),
            (0x431a_7b82_cfd4_f705, "1863537789320641.2"),
            (0x431a_7b82_cfd4_f707, "1863537789320641.8"),
            (0x42e4_e085_0009_c104, "183636292816392.12"),
            (0x42e4_e085_0009_c10c, "183636292816392.38"),
            (0x4314_3ff3_c1cb_095a, "1424953923781206.5"),
            (0x4011_6666_6666_6666, "4.35"),
        ] {
            let value: f64 = f64::from_bits(bits);
            for (value, written) in [(value, written.to_owned()), (-value, format!("-{written}"))] {
                let value = Value::Float(Float::new(value).unwrap());
                assert_eq!(crate::jcs::canonical(&value), Ok(written.clone()));
                assert_eq!(write(&value), written);
                // And they are the number's own.
                assert_eq!(read(written.as_bytes()), Ok(value));
            }
        }
    }

    #[test]
    fn wire_json_sections() {
        let vectors = vectors("wire_json");
        // `base64url` and `base64` are `b64`'s to read.
        vectors.assert_sections(
            &[
                "version",
                "max_integer_chars",
                "max_depth",
                "max_values",
                "base64url",
                "base64",
                "reads",
                "refused",
                "too_deep",
                "values",
                "writes",
            ],
            &[],
        );
        assert_eq!(integer(vectors.section("version")), 1);
        assert_eq!(
            integer(vectors.section("max_integer_chars")),
            MAX_INTEGER_CHARS as u64
        );
        assert_eq!(integer(vectors.section("max_depth")), MAX_DEPTH as u64);
        assert_eq!(integer(vectors.section("max_values")), MAX_VALUES as u64);
    }

    #[test]
    fn wire_json_values() {
        for case in vectors("wire_json").cases("values") {
            let (why, bytes) = (&case["why"], case_bytes(case, "doc_b64"));
            let values = usize::try_from(integer(&case["values"])).unwrap();
            assert!(read_carried(&bytes, values).is_ok(), "{why}");
            let past = read_carried(&bytes, values - 1);
            assert_eq!(past, Err(Unreadable::TooMany), "{why}");
        }
    }

    #[test]
    fn wire_json_reads() {
        for case in vectors("wire_json").raw_cases("reads") {
            let why = case["why"].get();
            let doc: String = serde_json::from_str(case["doc_b64"].get()).unwrap();
            let read = read_carried(&crate::b64::decode(&doc).unwrap(), MAX_VALUES);
            let read = read.unwrap_or_else(|refused| panic!("{why}: {refused}"));
            assert!(same(&read, &case["value"]), "{why}");
        }
    }

    #[test]
    fn wire_json_refused() {
        for case in vectors("wire_json").cases("refused") {
            let bytes = case_bytes(case, "doc_b64");
            assert!(read_carried(&bytes, MAX_VALUES).is_err(), "{}", case["why"]);
            assert!(read(&bytes).is_err(), "{}", case["why"]);
        }
        for case in vectors("wire_json").cases("too_deep") {
            let bytes = case_bytes(case, "doc_b64");
            for read in [read(&bytes), read_carried(&bytes, MAX_VALUES)] {
                assert_eq!(read, Err(Unreadable::TooDeep), "{}", case["why"]);
            }
        }
    }

    #[test]
    fn wire_json_writes() {
        for case in vectors("wire_json").cases("writes") {
            let json = case["value_json"].as_str().unwrap();
            let value = read_carried(json.as_bytes(), MAX_VALUES).unwrap();
            assert_eq!(
                write(&value).as_bytes(),
                case_bytes(case, "bytes_b64"),
                "{}",
                case["why"]
            );
        }
    }

    #[test]
    fn a_float_is_written_in_its_shorter_form() {
        for (value, text) in [
            (-0.0, "-0.0"),
            (1e3, "1.0e3"),
            (1200.0, "1.2e3"),
            (99_999.0, "99999.0"),
            (120_000.0, "1.2e5"),
            (1e-3, "0.001"),
            (1e-5, "1.0e-5"),
            (0.0012, "0.0012"),
            (0.000123, "1.23e-4"),
            (9_007_199_254_740_991.0, "9007199254740991.0"),
            (9_007_199_254_740_992.0, "9.007199254740992e15"),
            (-1.5e300, "-1.5e300"),
            (5e-324, "5.0e-324"),
        ] {
            let value = Float::new(value).unwrap();
            let mut out = String::new();
            write_float(value, &mut out);
            assert_eq!(out, text);
            assert_eq!(read(out.as_bytes()), Ok(Value::Float(value)));
        }
    }

    #[test]
    fn a_document_carried_on_keeps_what_it_says() {
        // A float stays a float to its next reader, and is one number to a
        // digest.
        let read_back = |text: &str| write(&read_carried(text.as_bytes(), MAX_VALUES).unwrap());
        assert_eq!(
            read_back(r#"{"temperature":1.0}"#),
            r#"{"temperature":1.0}"#
        );
        let value = read(br#"{"temperature":1.0}"#).unwrap();
        assert_eq!(
            crate::jcs::canonical(&value).unwrap(),
            r#"{"temperature":1}"#
        );
        let names = |count: usize| {
            let member = |n: usize| format!("\"k{}\":{n}", count - n);
            let members: Vec<_> = (0..count).map(member).collect();
            format!("{{{}}}", members.join(","))
        };
        assert_eq!(read_back(&names(33)), names(33));
        assert_ne!(read_back(&names(32)), names(32));
        assert_eq!(
            read(names(9).as_bytes()),
            read(read_back(&names(9)).as_bytes())
        );
    }

    #[test]
    fn a_text_is_as_long_as_it_is_said_to_be() {
        let every: String = (0..0x80u8).map(char::from).chain("é漢🙂".chars()).collect();
        for text in ["", "plain", &every] {
            for hex in [Hex::Upper, Hex::Lower] {
                let mut written = String::new();
                write_text(text, hex, &mut written);
                assert_eq!(written.len(), text_len(text));
                assert_eq!(read(written.as_bytes()), Ok(text.into()));
            }
        }
    }

    #[test]
    fn only_the_carried_wires_take_a_member_twice() {
        let twice = br#"{"a":1,"a":2}"#;
        assert_eq!(read(twice), Err(Unreadable::Duplicate));
        assert_eq!(
            read_carried(twice, MAX_VALUES).unwrap(),
            object([("a", 1u64.into())])
        );
        assert_eq!(read(br#"{"a":{"b":1,"b":1}}"#), Err(Unreadable::Duplicate));
    }

    #[test]
    fn a_cleared_document_is_null() {
        for text in [
            r#"{"a":[1,"b",{"c":1.5}],"d":null}"#,
            "[true]",
            r#""a""#,
            "7",
        ] {
            let mut value = read(text.as_bytes()).unwrap();
            value.zeroize();
            assert_eq!(value, Value::Null, "{text}");
        }
    }

    #[test]
    fn nesting_stops_at_its_bound() {
        let nested = |depth: usize| [vec![b'['; depth], vec![b']'; depth]].concat();
        assert!(read(&nested(MAX_DEPTH)).is_ok());
        assert_eq!(read(&nested(MAX_DEPTH + 1)), Err(Unreadable::TooDeep));
    }

    #[test]
    fn a_member_given_twice_is_refused_by_one_reader_and_too_many_by_both() {
        let twice = br#"{"a": 1, "a": 2}"#;
        assert_eq!(read_within(twice, 3), Err(Unreadable::Duplicate));
        assert_eq!(read_within(twice, 2), Err(Unreadable::TooMany));
    }

    #[test]
    fn a_value_is_held_in_about_a_hundred_bytes_whatever_it_is_written_in() {
        let list = |of: &str| format!("[{}]", vec![of; 1_000].join(","));
        for of in [
            "0",
            "0.5",
            "[]",
            "{}",
            r#""""#,
            "[0]",
            r#"{"":0}"#,
            r#"{"a":{}}"#,
        ] {
            let text = list(of);
            let of_each = 1 + of.matches(['0', '{', '[']).count().max(1);
            let held = read(text.as_bytes()).unwrap().held_bytes();
            assert!(held <= of_each * 1_000 * 112, "{of} is held in {held}");
        }
        // And what is long is held in as much, and not in the room a text
        // that is written escaped was put together in.
        for piece in ["x".repeat(64), "x".repeat(62) + r"\n"] {
            let long = format!(r#""{}""#, piece.repeat(200));
            let held = read(long.as_bytes()).unwrap().held_bytes();
            let bytes = 200 * piece.replace(r"\n", "\n").len();
            assert!((bytes..bytes + 100).contains(&held), "{held} for {bytes}");
        }
    }

    #[test]
    fn members_are_found_by_name_and_keep_their_places() {
        let named = |of: &Members| of.names().map(str::to_owned).collect::<Vec<_>>();
        let given = |of: &Members| {
            let given = of.as_given().into_iter();
            given.map(|(name, _)| name.to_owned()).collect::<Vec<_>>()
        };
        let one = |name: &str, value: u64| (name.to_owned(), Value::from(value));
        // The last of a name counts, in the place of the first.
        let gathered = Members::from([one("b", 1), one("a", 2), one("b", 3), one("c", 4)]);
        let mut put = Members::new();
        for (name, value) in [one("b", 1), one("a", 2), one("b", 3), one("c", 4)] {
            put.insert(name, value);
        }
        for mut members in [gathered, put] {
            assert_eq!(named(&members), ["a", "b", "c"]);
            assert_eq!(given(&members), ["b", "a", "c"]);
            assert_eq!(members.get("b"), Some(&3.into()));
            assert_eq!(members.remove("b"), Some(3.into()));
            assert_eq!(members.remove("b"), None);
            assert_eq!(members.insert("b".to_owned(), 5.into()), None);
            assert_eq!(given(&members), ["a", "c", "b"]);
            assert_eq!(members.len(), 3);
        }
    }

    #[test]
    fn a_value_is_as_deep_as_it_is_written() {
        for (text, depth) in [
            ("7", 0),
            ("[]", 1),
            (r#"{"a":[],"b":1}"#, 2),
            (r#"[{"a":[0]},[]]"#, 3),
        ] {
            assert_eq!(read(text.as_bytes()).unwrap().depth(), depth, "{text}");
        }
    }

    /// The stack of a runtime's worker thread, where none is asked for.
    const WORKER_STACK_BYTES: usize = 2 * 1024 * 1024;

    #[test]
    #[expect(
        clippy::disallowed_methods,
        reason = "a test starts the thread whose stack a document has to fit, and waits for it"
    )]
    fn whatever_is_read_fits_a_worker_threads_stack() {
        let on_a_worker = || {
            // The deepest document either reader takes, of lists and of
            // objects.
            for (open, close) in [("[", "]"), (r#"{"a":"#, "}")] {
                let nested =
                    |depth: usize| [&open.repeat(depth), "0", &close.repeat(depth)].concat();
                let mut depth = 1;
                while read(nested(2 * depth).as_bytes()).is_ok() {
                    depth *= 2;
                }
                let text = nested(depth);
                for value in [
                    read(text.as_bytes()),
                    read_carried(text.as_bytes(), MAX_VALUES),
                ] {
                    let value = value.unwrap();
                    let copy = value.clone();
                    assert!(copy == value);
                    assert_eq!(write(&value), text);
                    assert_eq!(crate::jcs::canonical(&copy), Ok(text.clone()));
                }
            }
        };
        std::thread::scope(|scope| {
            std::thread::Builder::new()
                .stack_size(WORKER_STACK_BYTES)
                .spawn_scoped(scope, on_a_worker)
                .expect("a test may start a thread")
                .join()
                .expect("the thread ends");
        });
    }

    #[derive(Debug, PartialEq, Serialize, Deserialize)]
    #[serde(remote = "Self", deny_unknown_fields)]
    struct Pair {
        a: u8,
        b: u8,
    }

    #[derive(Debug, PartialEq, Serialize, Deserialize)]
    #[serde(remote = "Self", rename_all = "lowercase")]
    enum Shape {
        Whole { a: u8 },
        Two(Pair),
    }

    #[derive(Debug, PartialEq, Serialize, Deserialize)]
    #[serde(remote = "Self", rename_all = "lowercase")]
    enum Word {
        Yes,
        No,
    }

    crate::object_only!(Pair, Shape);
    crate::name_only!(Word);

    #[test]
    fn a_struct_is_an_object_and_a_name_is_a_text() {
        let pair = serde_json::from_str::<Pair>(r#"{"b":2,"a":1}"#).unwrap();
        assert_eq!(pair, Pair { a: 1, b: 2 });
        assert_eq!(serde_json::to_string(&pair).unwrap(), r#"{"a":1,"b":2}"#);
        for text in [
            "[1,2]",
            r#"{"a":1}"#,
            r#"{"a":1,"b":2,"c":3}"#,
            r#"{"a":1,"a":1,"b":2}"#,
        ] {
            assert!(serde_json::from_str::<Pair>(text).is_err(), "{text}");
        }
        let whole = Shape::Whole { a: 1 };
        for (text, shape) in [
            (r#"{"whole":{"a":1}}"#, &whole),
            (r#"{"two":{"a":1,"b":2}}"#, &Shape::Two(pair)),
        ] {
            assert_eq!(serde_json::from_str::<Shape>(text).unwrap(), *shape);
            assert_eq!(serde_json::to_string(shape).unwrap(), text);
        }
        for text in [
            r#"{"whole":[1]}"#,
            r#"{"two":[1,2]}"#,
            r#"{"whole":{"a":1},"two":{"a":1,"b":2}}"#,
            r#""whole""#,
        ] {
            assert!(serde_json::from_str::<Shape>(text).is_err(), "{text}");
        }
        assert_eq!(serde_json::from_str::<Word>(r#""yes""#).unwrap(), Word::Yes);
        assert_eq!(serde_json::to_string(&Word::No).unwrap(), r#""no""#);
        for text in [r#"{"yes":null}"#, r#""maybe""#, "0", "null"] {
            assert!(serde_json::from_str::<Word>(text).is_err(), "{text}");
        }
        // Inside a value read by its parts as much as from text.
        let whole = serde_json::json!({ "two": [1, 2] });
        assert!(serde_json::from_value::<Shape>(whole).is_err());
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
