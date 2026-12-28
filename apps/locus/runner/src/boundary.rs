// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The JSON boundary: a JSON caller's call of a reagent's typed export.
//!
//! A call is the document `{"function": <canonical name>, "args": {...}}`
//! (`Prima.Call`). The caller reads its function's name (`function_name`),
//! finds the export (`find`), builds the arguments as Wasmtime values
//! (`arguments`) and, after the call, writes the result back as JSON text
//! (`result`). The JSON form of every WIT type, both ways, and the path of
//! every refusal are `contracts/vectors/json_form.json`'s; its `comment` says
//! how to read it.
//!
//! The arguments are read straight from the call's bytes: a seed driven by
//! the parameter's Wasmtime type builds each value as the parser meets it,
//! and no JSON tree is ever built. serde_json is built with
//! `arbitrary_precision`, so a number the parser does not hand over as a
//! `u64` (a non-negative integer that fits) or an `i64` (a negative one
//! that fits, `-0` aside) arrives as a one-member map whose name is
//! `NUMBER` and whose value is the number's own text, handed over as an
//! owned `String` (`visit_string`). A string the parser reads from the
//! call's bytes never arrives so (`visit_str` or `visit_borrowed_str`), so
//! an object a caller writes with that member name is never read as a
//! number. The text decides what the vector's numbers mean: `1.0` and
//! `1e3` are no integer, `-0` reads as the float 0 and `-0.0` as -0, and
//! every integer is exact.
//!
//! What the arguments hold is counted as they are built, and they are
//! refused once `held(input, built, temp)` passes the call's limit:
//! - `input`: the call's text, held until the arguments are built.
//! - `built`, the values: `VAL_BYTES` for every value's slot (a parameter,
//!   a list or tuple element, a record field, an option's, a variant's or
//!   a result's boxed payload), `STRING_BYTES` more for each record field's
//!   and each flag's name beside its text, and the text of every string,
//!   field, flag, enum and variant name. Every `Vec` is made at its exact
//!   length: a tuple's and a record's from their type, a `list<u8>`'s from
//!   its base64 text, and any other list's from the scan.
//! - `2 × built`: Wasmtime copies the arguments at the call
//!   (`Func::start_call_concurrent`, `params.to_vec()`).
//! - `temp`: the scan's element count, `COUNT_BYTES` for every array in the
//!   call, held while the arguments are built; a `list<u8>`'s decoded bytes
//!   while they become values; a number's text while it is read.
//!
//! Before the parser reads anything the call is scanned once, without
//! recursion, as the runner's `wire::scan` scans a document: a nesting
//! deeper than `MAX_DEPTH`, which the parser, built with
//! `unbounded_depth`, would recurse into, and a raw control byte inside a
//! string are refused, and each array's elements are counted in the order
//! the arrays open, which is the order the seed meets them.
//!
//! A refusal's path is an RFC 6901 JSON Pointer rooted at the `args`
//! object (`/point/x`); a fault of the call document itself is at `""`.
//! It is put together as the refusal unwinds, each level adding its own
//! member name or index, so nothing is spent on paths while a call reads.
//! A sentence names what was wrong and where, and never quotes the caller's
//! values: the parser's own words are used only for text that is no JSON,
//! and they name what it met and where, never the bytes.

use std::fmt::{self, Write as _};

use base64::Engine as _;
use base64::alphabet;
use base64::engine::{DecodePaddingMode, GeneralPurpose, GeneralPurposeConfig};
use serde::de::{self, DeserializeSeed, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
use wasmtime::Engine;
use wasmtime::component::types::{ComponentFunc, ComponentItem, Flags, OptionType, Tuple, Type};
use wasmtime::component::{Component, ComponentExportIndex, Val};

/// Standard base64 as the JSON form reads a `list<u8>`
/// (`contracts/vectors/json_form.json`): its padding required and bits past
/// the last byte refused, so only each byte string's canonical spelling
/// reads. The control and relay wires' reader ignores those bits, as
/// Prima's decoder of theirs does (`crate::wire::BASE64`).
const BASE64: GeneralPurpose = GeneralPurpose::new(
    &alphabet::STANDARD,
    GeneralPurposeConfig::new()
        .with_decode_padding_mode(DecodePaddingMode::RequireCanonical)
        .with_decode_allow_trailing_bits(false),
);

/// The bytes a value's slot takes: `size_of::<Val>()`.
pub const VAL_BYTES: u64 = 48;

/// The bytes a `String` itself takes, beside its text: what a record
/// field's name and a flag's name hold in their `Vec`.
pub const STRING_BYTES: u64 = 24;

/// The bytes the scan keeps for each array in a call: its element count.
pub const COUNT_BYTES: u64 = 4;

/// The deepest nesting of arrays and objects a call is read to.
pub const MAX_DEPTH: usize = crate::wire::MAX_DEPTH;

const _: () = assert!(size_of::<Val>() as u64 == VAL_BYTES);
const _: () = assert!(size_of::<String>() as u64 == STRING_BYTES);
const _: () = assert!(size_of::<(String, Val)>() as u64 == STRING_BYTES + VAL_BYTES);
const _: () = assert!(size_of::<u32>() as u64 == COUNT_BYTES);

/// The member name under which the parser, keeping each number's text,
/// hands a number over as a one-member map.
const NUMBER: &str = "$serde_json::private::Number";

/// A function a component exports, found by its canonical name.
#[derive(Clone, Debug)]
pub struct Export {
    pub name: String,
    pub index: ComponentExportIndex,
    pub ty: ComponentFunc,
}

/// Why a call, or its result, is refused.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Fault {
    pub kind: FaultKind,
    /// An RFC 6901 JSON Pointer, rooted at the `args` object for an
    /// argument (`/point/x`) and at the result for the result; `""` for
    /// the value itself and for the call document.
    pub path: String,
    pub sentence: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FaultKind {
    /// The component exports no function by that canonical name.
    UnknownFunction,
    /// The function's parameters or result hold a type with no JSON form.
    NoJsonForm,
    /// The call, or the result, is not of the form its types take.
    Invalid,
    /// The arguments take more than the limit to hold, or the result's
    /// text more than its room.
    TooLarge,
}

impl fmt::Display for Fault {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.sentence)
    }
}

/// What a call holds whose call document is `input` bytes, whose
/// arguments' values take `built` bytes and which holds `temp` bytes
/// besides: the count `arguments` refuses past its limit.
pub fn held(input: u64, built: u64, temp: u64) -> u64 {
    input
        .saturating_add(built.saturating_mul(2))
        .saturating_add(temp)
}

/// The largest `n` such that a call whose only argument is a `list<u8>` of
/// `n` bytes, and whose document holds `overhead` bytes besides that
/// list's base64 text, is held within `limit`: its parameter's slot and
/// its `n` elements built, and its decoded bytes held besides (`held`).
pub fn list_u8_threshold(limit: u64, overhead: u64) -> u64 {
    let fits = |n: u64| {
        let input = overhead.saturating_add(n.div_ceil(3).saturating_mul(4));
        let built = VAL_BYTES.saturating_mul(n.saturating_add(1));
        held(input, built, n) <= limit
    };
    if !fits(0) {
        return 0;
    }
    let (mut fit, mut over) = (0u64, limit.saturating_add(1));
    while over - fit > 1 {
        let mid = fit + (over - fit) / 2;
        if fits(mid) {
            fit = mid;
        } else {
            over = mid;
        }
    }
    fit
}

/// Find `name` among `component`'s exports: an exported interface's name
/// as the component gives it, `#`, the function (`api#ema`,
/// `model:chat/chat@1.0.0#chat`), or a function the world exports at its
/// root by its bare name (`ema`). Only an exact name is found: Wasmtime's
/// own lookup would also answer a semver-compatible version's. A function
/// whose parameters or result hold a type with no JSON form is refused,
/// its fault at the parameter (`/on`), or at `""` for the result.
pub fn find(engine: &Engine, component: &Component, name: &str) -> Result<Export, Fault> {
    let unknown = || Fault {
        kind: FaultKind::UnknownFunction,
        path: String::new(),
        sentence: "function: the reagent exports no function by that name".to_owned(),
    };
    let root = component.component_type();
    let parent = match name.split_once('#') {
        None => None,
        Some((instance, _)) => {
            // The component type's lookup is exact; the component's own
            // answers a semver-compatible version's name too, so it is
            // asked only once the exact name is known.
            let exported = root.get_export(engine, instance).map(|export| export.ty);
            if !matches!(exported, Some(ComponentItem::ComponentInstance(_))) {
                return Err(unknown());
            }
            let (_, index) = component.get_export(None, instance).ok_or_else(unknown)?;
            Some(index)
        }
    };
    // A function's name carries no version, so its lookup is exact.
    let function = name.split_once('#').map_or(name, |(_, function)| function);
    let (item, index) = component
        .get_export(parent.as_ref(), function)
        .ok_or_else(unknown)?;
    let ComponentItem::ComponentFunc(ty) = item else {
        return Err(unknown());
    };
    for (param, param_ty) in ty.params() {
        if let Some(what) = formless(&param_ty) {
            let path = pointer(&[Seg::Name(param.to_owned())]);
            return Err(Fault {
                kind: FaultKind::NoJsonForm,
                sentence: format!("args{path}: {}", no_form(what)),
                path,
            });
        }
    }
    for result_ty in ty.results() {
        if let Some(what) = formless(&result_ty) {
            return Err(Fault {
                kind: FaultKind::NoJsonForm,
                path: String::new(),
                sentence: format!("result: {}", no_form(what)),
            });
        }
    }
    Ok(Export {
        name: name.to_owned(),
        index,
        ty,
    })
}

fn no_form(what: &str) -> String {
    format!(
        "its type holds {what}, which has no JSON form, so the function is called by composition, never from JSON"
    )
}

/// What in `ty` has no JSON form, if anything does.
fn formless(ty: &Type) -> Option<&'static str> {
    match ty {
        Type::Own(_) | Type::Borrow(_) => Some("a resource"),
        Type::Future(_) => Some("a future"),
        Type::Stream(_) => Some("a stream"),
        Type::ErrorContext => Some("an error context"),
        Type::Map(_) => Some("a map"),
        Type::FixedLengthList(_) => Some("a fixed-length list"),
        Type::List(list) => formless(&list.ty()),
        Type::Option(option) => formless(&option.ty()),
        Type::Record(record) => record.fields().find_map(|field| formless(&field.ty)),
        Type::Tuple(tuple) => tuple.types().find_map(|ty| formless(&ty)),
        Type::Variant(variant) => variant
            .cases()
            .find_map(|case| case.ty.as_ref().and_then(formless)),
        Type::Result(result) => result
            .ok()
            .as_ref()
            .and_then(formless)
            .or_else(|| result.err().as_ref().and_then(formless)),
        Type::Bool
        | Type::S8
        | Type::U8
        | Type::S16
        | Type::U16
        | Type::S32
        | Type::U32
        | Type::S64
        | Type::U64
        | Type::Float32
        | Type::Float64
        | Type::Char
        | Type::String
        | Type::Enum(_)
        | Type::Flags(_) => None,
    }
}

/// The canonical name a call document names, read without building its
/// `args`, which are only checked to be an object.
pub fn function_name(input: &[u8]) -> Result<String, Fault> {
    scan(input, None, u64::MAX)?;
    let mut cx = Cx::new(&[], 0, u64::MAX);
    let call = read(input, &mut cx, Doc::Name).map_err(|error| cx.fault(Some(error)))?;
    Ok(call.function)
}

/// A call's arguments built: its values in parameter order, and what they
/// hold, `built` as `held` counts it, which the call holds while it lasts.
#[derive(Debug, Clone, PartialEq)]
pub struct Arguments {
    pub values: Vec<Val>,
    pub built: u64,
}

/// The call's arguments, read from the call document `input`. Refused
/// with the fault's path, or `TooLarge` as soon as what they hold (`held`)
/// passes `limit`.
pub fn arguments(export: &Export, input: &[u8], limit: u64) -> Result<Arguments, Fault> {
    let input_bytes = input.len() as u64;
    if held(input_bytes, 0, 0) > limit {
        return Err(too_large(limit));
    }
    let mut counts = Vec::new();
    scan(input, Some(&mut counts), limit)?;
    counts.shrink_to_fit();
    // Within the limit: the scan checked the counts at a capacity no
    // smaller.
    let mut cx = Cx::new(&counts, input_bytes, limit);
    cx.temp = COUNT_BYTES.saturating_mul(counts.capacity() as u64);
    let params: Vec<(&str, Type)> = export.ty.params().collect();
    let call = read(input, &mut cx, Doc::Build(&params)).map_err(|error| cx.fault(Some(error)))?;
    let values = call.args.ok_or_else(|| cx.fault(None))?;
    Ok(Arguments {
        values,
        built: cx.built,
    })
}

fn too_large(limit: u64) -> Fault {
    Fault {
        kind: FaultKind::TooLarge,
        path: String::new(),
        sentence: format!("args: the arguments take more than {limit} bytes to hold"),
    }
}

/// The call document read: its function, and its arguments when built.
struct Call {
    function: String,
    args: Option<Vec<Val>>,
}

fn read(input: &[u8], cx: &mut Cx<'_>, doc: Doc<'_>) -> Result<Call, serde_json::Error> {
    let mut parser = serde_json::Deserializer::from_slice(input);
    // The scan bounds the depth (`MAX_DEPTH`); the seed recurses only as
    // deep as the parameter's type, at most 100 levels (wasmparser's
    // `MAX_WASM_COMPONENT_TYPE_DEPTH`), and a skipped `args` is skipped
    // without recursion.
    parser.disable_recursion_limit();
    let call = DocSeed { doc, cx }.deserialize(&mut parser)?;
    parser.end()?;
    Ok(call)
}

/// Scan `input` once, without recursion, before the parser reads it, as
/// the runner's `wire::scan` does: a string runs from an unescaped quote to
/// the next, so every level the parser enters is counted and every byte of
/// every string, a member's name among them, is seen. Refuses a nesting
/// deeper than `MAX_DEPTH` and a raw byte below 0x20 inside a string, which
/// no reader takes. With `arrays`, counts each array's elements, in the
/// order the arrays open, into it, refusing once the call and its counts
/// pass `limit` (`held`). A count is exact for every array the parser
/// reads whole: an element begins an array and every comma at the array's
/// own level begins the next.
fn scan(input: &[u8], mut arrays: Option<&mut Vec<u32>>, limit: u64) -> Result<(), Fault> {
    // Each open level: its array's place among the counts, or none.
    let mut open: Vec<Option<usize>> = Vec::new();
    let (mut string, mut escaped) = (false, false);
    for &byte in input {
        if string {
            if byte < 0x20 {
                return Err(call_fault(
                    "a string holds a raw control character, which JSON writes escaped",
                ));
            }
            if escaped {
                escaped = false;
            } else if byte == b'\\' {
                escaped = true;
            } else if byte == b'"' {
                string = false;
            }
            continue;
        }
        let at = open.last().copied().flatten();
        match byte {
            b' ' | b'\t' | b'\n' | b'\r' => continue,
            b']' | b'}' => {
                open.pop();
                continue;
            }
            b',' => {
                if let (Some(at), Some(counts)) = (at, arrays.as_deref_mut())
                    && let Some(count) = counts.get_mut(at)
                {
                    *count = count.saturating_add(1);
                }
                continue;
            }
            _ => {}
        }
        if let (Some(at), Some(counts)) = (at, arrays.as_deref_mut())
            && let Some(count @ 0) = counts.get_mut(at)
        {
            *count = 1;
        }
        match byte {
            b'"' => string = true,
            b'[' | b'{' => {
                if open.len() >= MAX_DEPTH {
                    return Err(call_fault(&format!(
                        "the call nests arrays and objects deeper than {MAX_DEPTH} levels"
                    )));
                }
                let mut index = None;
                if let (b'[', Some(counts)) = (byte, arrays.as_deref_mut()) {
                    counts.push(0);
                    let counted = COUNT_BYTES.saturating_mul(counts.capacity() as u64);
                    if held(input.len() as u64, 0, counted) > limit {
                        return Err(too_large(limit));
                    }
                    index = Some(counts.len() - 1);
                }
                open.push(index);
            }
            _ => {}
        }
    }
    Ok(())
}

fn call_fault(reason: &str) -> Fault {
    Fault {
        kind: FaultKind::Invalid,
        path: String::new(),
        sentence: format!("call: {reason}"),
    }
}

/// One step of a path: a member's name or an element's index.
enum Seg {
    Index(usize),
    Name(String),
}

/// The RFC 6901 pointer of `segs`, outermost first.
fn pointer<'s>(segs: impl IntoIterator<Item = &'s Seg>) -> String {
    let mut path = String::new();
    for seg in segs {
        path.push('/');
        match seg {
            Seg::Index(index) => {
                let _ = write!(path, "{index}");
            }
            Seg::Name(name) => {
                for c in name.chars() {
                    match c {
                        '~' => path.push_str("~0"),
                        '/' => path.push_str("~1"),
                        c => path.push(c),
                    }
                }
            }
        }
    }
    path
}

/// The reading's state: the scan's counts, what is held, and a refusal's
/// fault and path as it unwinds.
struct Cx<'a> {
    counts: &'a [u32],
    next_array: usize,
    input: u64,
    built: u64,
    temp: u64,
    limit: u64,
    /// The innermost refusal's kind and reason; none for the parser's own.
    refusal: Option<(FaultKind, String)>,
    /// The path's steps, innermost first, added as a refusal unwinds.
    trail: Vec<Seg>,
    /// Whether the refusal unwound through `args`.
    in_args: bool,
}

impl<'a> Cx<'a> {
    fn new(counts: &'a [u32], input: u64, limit: u64) -> Cx<'a> {
        Cx {
            counts,
            next_array: 0,
            input,
            built: 0,
            temp: 0,
            limit,
            refusal: None,
            trail: Vec::new(),
            in_args: false,
        }
    }

    fn refuse<E: de::Error>(&mut self, reason: impl Into<String>) -> E {
        self.set(FaultKind::Invalid, reason.into());
        E::custom("refused")
    }

    fn set(&mut self, kind: FaultKind, reason: String) {
        if self.refusal.is_none() {
            self.refusal = Some((kind, reason));
        }
    }

    /// Count `bytes` more of built values, refusing past the limit.
    fn hold<E: de::Error>(&mut self, bytes: u64) -> Result<(), E> {
        self.built = self.built.saturating_add(bytes);
        self.check()
    }

    /// Count `bytes` more held for a while, refusing past the limit.
    fn hold_temp<E: de::Error>(&mut self, bytes: u64) -> Result<(), E> {
        self.temp = self.temp.saturating_add(bytes);
        self.check()
    }

    fn release_temp(&mut self, bytes: u64) {
        self.temp = self.temp.saturating_sub(bytes);
    }

    fn check<E: de::Error>(&mut self) -> Result<(), E> {
        if held(self.input, self.built, self.temp) <= self.limit {
            return Ok(());
        }
        self.set(
            FaultKind::TooLarge,
            format!("the arguments take more than {} bytes to hold", self.limit),
        );
        Err(E::custom("too large"))
    }

    /// `result`, its refusal's path one step longer by `seg`.
    fn at<T, E>(&mut self, seg: impl FnOnce() -> Seg, result: Result<T, E>) -> Result<T, E> {
        if result.is_err() {
            self.trail.push(seg());
        }
        result
    }

    /// The next array's element count from the scan.
    fn take_count(&mut self) -> usize {
        let count = self.counts.get(self.next_array).copied().unwrap_or(0);
        self.next_array += 1;
        count as usize
    }

    /// The fault a reading ended with: the innermost refusal, or the
    /// parser's own words for text that is no JSON.
    fn fault(&mut self, error: Option<serde_json::Error>) -> Fault {
        let path = pointer(self.trail.iter().rev());
        let (kind, reason) = self.refusal.take().unwrap_or_else(|| match &error {
            Some(error) if error.is_syntax() || error.is_eof() => {
                (FaultKind::Invalid, format!("the call is not JSON: {error}"))
            }
            _ => (
                FaultKind::Invalid,
                "the value is not of the form its type takes".to_owned(),
            ),
        });
        let place = if self.in_args || kind == FaultKind::TooLarge {
            format!("args{path}")
        } else {
            "call".to_owned()
        };
        Fault {
            kind,
            path,
            sentence: format!("{place}: {reason}"),
        }
    }
}

/// What a fault's sentence says a type's JSON form is.
fn rule(ty: &Type) -> String {
    let rule = match ty {
        Type::Bool => "a bool is true or false",
        Type::S8 => "an s8 is an integer from -128 to 127",
        Type::U8 => "a u8 is an integer from 0 to 255",
        Type::S16 => "an s16 is an integer from -32768 to 32767",
        Type::U16 => "a u16 is an integer from 0 to 65535",
        Type::S32 => "an s32 is an integer from -2147483648 to 2147483647",
        Type::U32 => "a u32 is an integer from 0 to 4294967295",
        Type::S64 => "an s64 is an integer from -9223372036854775808 to 9223372036854775807",
        Type::U64 => "a u64 is an integer from 0 to 18446744073709551615",
        Type::Float32 => {
            "an f32 is a number in its range, or \"NaN\", \"Infinity\" or \"-Infinity\""
        }
        Type::Float64 => {
            "an f64 is a number in its range, or \"NaN\", \"Infinity\" or \"-Infinity\""
        }
        Type::Char => "a char is a string of one Unicode scalar value",
        Type::String => "a string is text in double quotes",
        Type::List(list) if matches!(list.ty(), Type::U8) => {
            "a list<u8> is padded base64 text in the standard alphabet"
        }
        Type::List(_) => "a list is an array of its elements",
        Type::Tuple(tuple) => {
            let n = tuple.types().len();
            return format!("a tuple of {n} is an array of exactly {n} elements");
        }
        Type::Record(_) => "a record is an object of its fields",
        Type::Variant(_) => {
            "a variant is a case's name for a case without a value, or {\"case\": value} for a case with one"
        }
        Type::Enum(_) => "an enum is the name of one of its cases",
        Type::Flags(_) => {
            "flags are an array of the set flags' names, in declared order, none repeated"
        }
        Type::Option(_) => "an option of an option is null for none, or {\"some\": value}",
        Type::Result(result) => {
            let form = |name: &str, payload: Option<Type>| match payload {
                Some(_) => format!("{{\"{name}\": value}}"),
                None => format!("\"{name}\""),
            };
            return format!(
                "a result is {} or {}",
                form("ok", result.ok()),
                form("err", result.err())
            );
        }
        Type::Own(_)
        | Type::Borrow(_)
        | Type::Future(_)
        | Type::Stream(_)
        | Type::ErrorContext
        | Type::Map(_)
        | Type::FixedLengthList(_) => "this type has no JSON form",
    };
    rule.to_owned()
}

/// A number as the parser hands it over.
enum Num {
    U64(u64),
    I64(i64),
    /// The number's own text: one with a fraction or an exponent, `-0`, or
    /// an integer past `u64` and `i64`.
    Text(String),
}

/// An integer type's value for `num`, or the reason it is refused.
fn integer(ty: &Type, num: &Num) -> Result<Val, String> {
    let wide = match num {
        Num::U64(value) => i128::from(*value),
        Num::I64(value) => i128::from(*value),
        Num::Text(text) if text.bytes().any(|b| matches!(b, b'.' | b'e' | b'E')) => {
            return Err(format!(
                "{}, written without a fraction or an exponent",
                rule(ty)
            ));
        }
        Num::Text(text) if text == "-0" => 0,
        Num::Text(_) => return Err(rule(ty)),
    };
    let value = match ty {
        Type::S8 => i8::try_from(wide).ok().map(Val::S8),
        Type::U8 => u8::try_from(wide).ok().map(Val::U8),
        Type::S16 => i16::try_from(wide).ok().map(Val::S16),
        Type::U16 => u16::try_from(wide).ok().map(Val::U16),
        Type::S32 => i32::try_from(wide).ok().map(Val::S32),
        Type::U32 => u32::try_from(wide).ok().map(Val::U32),
        Type::S64 => i64::try_from(wide).ok().map(Val::S64),
        Type::U64 => u64::try_from(wide).ok().map(Val::U64),
        _ => None,
    };
    value.ok_or_else(|| rule(ty))
}

/// `num` as an f64, correctly rounded from its text; none past the range.
/// The integer spelling `-0` reads as 0, its other spellings keeping the
/// sign.
fn float64(num: &Num) -> Option<f64> {
    match num {
        Num::U64(value) => Some(*value as f64),
        Num::I64(value) => Some(*value as f64),
        Num::Text(text) if text == "-0" => Some(0.0),
        Num::Text(text) => text.parse::<f64>().ok().filter(|value| value.is_finite()),
    }
}

/// `num` as an f32, as `float64` reads an f64.
fn float32(num: &Num) -> Option<f32> {
    match num {
        Num::U64(value) => Some(*value as f32),
        Num::I64(value) => Some(*value as f32),
        Num::Text(text) if text == "-0" => Some(0.0),
        Num::Text(text) => text.parse::<f32>().ok().filter(|value| value.is_finite()),
    }
}

/// A float written by name.
fn named(text: &str) -> Option<f64> {
    match text {
        "NaN" => Some(f64::NAN),
        "Infinity" => Some(f64::INFINITY),
        "-Infinity" => Some(f64::NEG_INFINITY),
        _ => None,
    }
}

/// A visitor's refusal of the scalars it does not read, `$reason` its
/// fault at the value. A visitor's own `visit_str`, `visit_seq` and
/// `visit_map` are written out.
macro_rules! refuse_scalars {
    ($reason:expr) => {
        fn visit_bool<E: de::Error>(self, _: bool) -> Result<Self::Value, E> {
            Err(self.cx.refuse($reason))
        }

        fn visit_u64<E: de::Error>(self, _: u64) -> Result<Self::Value, E> {
            Err(self.cx.refuse($reason))
        }

        fn visit_i64<E: de::Error>(self, _: i64) -> Result<Self::Value, E> {
            Err(self.cx.refuse($reason))
        }

        fn visit_unit<E: de::Error>(self) -> Result<Self::Value, E> {
            Err(self.cx.refuse($reason))
        }
    };
}

/// The call document: `function` and `args`, each once, nothing else.
#[derive(Clone, Copy)]
enum Doc<'p> {
    /// Read the function's name and skip the arguments.
    Name,
    /// Build the arguments for these parameters.
    Build(&'p [(&'p str, Type)]),
}

const CALL: &str = "a call is an object of two members, function and args";
const ARGS: &str = "the arguments are an object keyed by parameter name";

struct DocSeed<'d, 'c, 'a> {
    doc: Doc<'d>,
    cx: &'c mut Cx<'a>,
}

impl<'de> DeserializeSeed<'de> for DocSeed<'_, '_, '_> {
    type Value = Call;

    fn deserialize<D: Deserializer<'de>>(self, parser: D) -> Result<Call, D::Error> {
        parser.deserialize_any(self)
    }
}

impl<'de> Visitor<'de> for DocSeed<'_, '_, '_> {
    type Value = Call;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(CALL)
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Call, A::Error> {
        let cx = self.cx;
        let members = |key: &str| ["function", "args"].iter().position(|name| *name == key);
        let (mut function, mut args, mut skipped) = (None, None, false);
        while let Some(key) = map.next_key_seed(KeySeed { find: &members })? {
            match key {
                Key::Known(0) if function.is_some() => {
                    return Err(cx.refuse("the call gives function twice"));
                }
                Key::Known(0) => {
                    function = Some(map.next_value_seed(FunctionName { cx: &mut *cx })?)
                }
                Key::Known(_) if args.is_some() || skipped => {
                    return Err(cx.refuse("the call gives args twice"));
                }
                Key::Known(_) => match self.doc {
                    Doc::Name => {
                        map.next_value_seed(SkipArgs { cx: &mut *cx })?;
                        skipped = true;
                    }
                    Doc::Build(params) => {
                        args = Some(map.next_value_seed(Args {
                            params,
                            cx: &mut *cx,
                        })?);
                    }
                },
                Key::Number | Key::Other(_) => return Err(cx.refuse(CALL)),
            }
        }
        let Some(function) = function else {
            return Err(cx.refuse("the call names no function"));
        };
        if args.is_none() && !skipped {
            return Err(cx.refuse("the call has no args"));
        }
        Ok(Call { function, args })
    }

    fn visit_seq<A: SeqAccess<'de>>(self, _: A) -> Result<Call, A::Error> {
        Err(self.cx.refuse(CALL))
    }

    fn visit_str<E: de::Error>(self, _: &str) -> Result<Call, E> {
        Err(self.cx.refuse(CALL))
    }

    refuse_scalars!(CALL);
}

/// The call's `function`: a string.
struct FunctionName<'c, 'a> {
    cx: &'c mut Cx<'a>,
}

const FUNCTION: &str = "the call's function is a string, the function's canonical name";

impl<'de> DeserializeSeed<'de> for FunctionName<'_, '_> {
    type Value = String;

    fn deserialize<D: Deserializer<'de>>(self, parser: D) -> Result<String, D::Error> {
        parser.deserialize_any(self)
    }
}

impl<'de> Visitor<'de> for FunctionName<'_, '_> {
    type Value = String;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(FUNCTION)
    }

    fn visit_str<E: de::Error>(self, name: &str) -> Result<String, E> {
        Ok(name.to_owned())
    }

    fn visit_map<A: MapAccess<'de>>(self, _: A) -> Result<String, A::Error> {
        Err(self.cx.refuse(FUNCTION))
    }

    fn visit_seq<A: SeqAccess<'de>>(self, _: A) -> Result<String, A::Error> {
        Err(self.cx.refuse(FUNCTION))
    }

    refuse_scalars!(FUNCTION);
}

/// The call's `args`, skipped: an object, its members unread.
struct SkipArgs<'c, 'a> {
    cx: &'c mut Cx<'a>,
}

impl<'de> DeserializeSeed<'de> for SkipArgs<'_, '_> {
    type Value = ();

    fn deserialize<D: Deserializer<'de>>(self, parser: D) -> Result<(), D::Error> {
        let SkipArgs { cx } = self;
        let skipped = parser.deserialize_any(SkipArgs { cx: &mut *cx });
        if skipped.is_err() {
            cx.in_args = true;
        }
        skipped
    }
}

impl<'de> Visitor<'de> for SkipArgs<'_, '_> {
    type Value = ();

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(ARGS)
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<(), A::Error> {
        let any = |_: &str| Some(0);
        let mut first = true;
        while let Some(key) = map.next_key_seed(KeySeed { find: &any })? {
            if first && matches!(key, Key::Number) {
                // A number, or a caller's member of the marker's name.
                if map.next_value_seed(NumberText)?.is_some() {
                    return Err(self.cx.refuse(ARGS));
                }
                first = false;
                continue;
            }
            first = false;
            map.next_value::<IgnoredAny>()?;
        }
        Ok(())
    }

    fn visit_seq<A: SeqAccess<'de>>(self, _: A) -> Result<(), A::Error> {
        Err(self.cx.refuse(ARGS))
    }

    fn visit_str<E: de::Error>(self, _: &str) -> Result<(), E> {
        Err(self.cx.refuse(ARGS))
    }

    refuse_scalars!(ARGS);
}

/// The call's `args`, built: an object keyed by parameter name.
struct Args<'p, 'c, 'a> {
    params: &'p [(&'p str, Type)],
    cx: &'c mut Cx<'a>,
}

impl<'de> DeserializeSeed<'de> for Args<'_, '_, '_> {
    type Value = Vec<Val>;

    fn deserialize<D: Deserializer<'de>>(self, parser: D) -> Result<Vec<Val>, D::Error> {
        let Args { params, cx } = self;
        let built = parser.deserialize_any(Args {
            params,
            cx: &mut *cx,
        });
        if built.is_err() {
            cx.in_args = true;
        }
        built
    }
}

impl<'de> Visitor<'de> for Args<'_, '_, '_> {
    type Value = Vec<Val>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(ARGS)
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Vec<Val>, A::Error> {
        let (params, cx) = (self.params, self.cx);
        let find = |key: &str| params.iter().position(|(name, _)| *name == key);
        let first = map.next_key_seed(KeySeed { find: &find })?;
        // A number, or a caller's member of the marker's name, which
        // `members` refuses as no parameter's.
        if let Some(Key::Number) = first
            && map.next_value_seed(NumberText)?.is_some()
        {
            return Err(cx.refuse(ARGS));
        }
        cx.hold(VAL_BYTES.saturating_mul(params.len() as u64))?;
        let mut vals = Vec::with_capacity(params.len());
        vals.resize_with(params.len(), || Val::Bool(false));
        members(cx, params, first, &mut map, &mut vals, Noun::Parameter)?;
        Ok(vals)
    }

    fn visit_seq<A: SeqAccess<'de>>(self, _: A) -> Result<Vec<Val>, A::Error> {
        Err(self.cx.refuse(ARGS))
    }

    fn visit_str<E: de::Error>(self, _: &str) -> Result<Vec<Val>, E> {
        Err(self.cx.refuse(ARGS))
    }

    refuse_scalars!(ARGS);
}

/// A member's name, as one of the names `find` knows, the parser's number
/// marker, or another.
enum Key {
    Known(usize),
    Number,
    Other(String),
}

struct KeySeed<F> {
    find: F,
}

impl<'de, F: Fn(&str) -> Option<usize>> DeserializeSeed<'de> for KeySeed<F> {
    type Value = Key;

    fn deserialize<D: Deserializer<'de>>(self, parser: D) -> Result<Key, D::Error> {
        parser.deserialize_any(self)
    }
}

impl<'de, F: Fn(&str) -> Option<usize>> Visitor<'de> for KeySeed<F> {
    type Value = Key;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a member's name")
    }

    fn visit_str<E: de::Error>(self, key: &str) -> Result<Key, E> {
        if key == NUMBER {
            return Ok(Key::Number);
        }
        Ok(match (self.find)(key) {
            Some(index) => Key::Known(index),
            None => Key::Other(key.to_owned()),
        })
    }
}

/// The value under the parser's number marker: the number's text, which
/// the parser hands over as an owned `String`, or none for any other
/// value: a caller's object with a member of that name, which is a member
/// like any other (`json_form.json`), read past here so that its object
/// is refused as its type refuses one.
struct NumberText;

impl<'de> DeserializeSeed<'de> for NumberText {
    type Value = Option<String>;

    fn deserialize<D: Deserializer<'de>>(self, parser: D) -> Result<Option<String>, D::Error> {
        parser.deserialize_any(self)
    }
}

impl<'de> Visitor<'de> for NumberText {
    type Value = Option<String>;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a number's text")
    }

    fn visit_string<E: de::Error>(self, text: String) -> Result<Option<String>, E> {
        Ok(Some(text))
    }

    fn visit_str<E: de::Error>(self, _: &str) -> Result<Option<String>, E> {
        Ok(None)
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Option<String>, A::Error> {
        while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
        Ok(None)
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Option<String>, A::Error> {
        while seq.next_element::<IgnoredAny>()?.is_some() {}
        Ok(None)
    }

    fn visit_bool<E: de::Error>(self, _: bool) -> Result<Option<String>, E> {
        Ok(None)
    }

    fn visit_u64<E: de::Error>(self, _: u64) -> Result<Option<String>, E> {
        Ok(None)
    }

    fn visit_i64<E: de::Error>(self, _: i64) -> Result<Option<String>, E> {
        Ok(None)
    }

    fn visit_unit<E: de::Error>(self) -> Result<Option<String>, E> {
        Ok(None)
    }
}

/// Where values are put by their member's place: a parameter list or a
/// record's fields.
trait Slots {
    fn slot(&mut self, index: usize) -> Option<&mut Val>;
}

impl Slots for Vec<Val> {
    fn slot(&mut self, index: usize) -> Option<&mut Val> {
        self.get_mut(index)
    }
}

impl Slots for Vec<(String, Val)> {
    fn slot(&mut self, index: usize) -> Option<&mut Val> {
        self.get_mut(index).map(|(_, val)| val)
    }
}

#[derive(Clone, Copy)]
enum Noun {
    Parameter,
    Field,
}

impl Noun {
    fn unknown(self) -> &'static str {
        match self {
            Noun::Parameter => "the function has no such parameter",
            Noun::Field => "the record has no such field",
        }
    }

    fn twice(self) -> &'static str {
        match self {
            Noun::Parameter => "the parameter is given twice",
            Noun::Field => "the field is given twice",
        }
    }

    fn missing(self) -> &'static str {
        match self {
            Noun::Parameter => "the parameter is missing, and only an option may be left out",
            Noun::Field => "the field is missing, and only an option may be left out",
        }
    }
}

/// An object's members by name, `first` already read: none unknown, none
/// twice, each present but an option, which absent is none.
fn members<'de, A: MapAccess<'de>>(
    cx: &mut Cx<'_>,
    entries: &[(&str, Type)],
    first: Option<Key>,
    map: &mut A,
    slots: &mut impl Slots,
    noun: Noun,
) -> Result<(), A::Error> {
    let find = |key: &str| entries.iter().position(|(name, _)| *name == key);
    let mut given = vec![false; entries.len()];
    let mut key = first;
    loop {
        let index = match key {
            None => break,
            Some(Key::Known(index)) => index,
            Some(Key::Number) => {
                cx.trail.push(Seg::Name(NUMBER.to_owned()));
                return Err(cx.refuse(noun.unknown()));
            }
            Some(Key::Other(name)) => {
                cx.trail.push(Seg::Name(name));
                return Err(cx.refuse(noun.unknown()));
            }
        };
        let (Some((name, ty)), Some(was_given)) = (entries.get(index), given.get_mut(index)) else {
            return Err(cx.refuse(noun.unknown()));
        };
        if *was_given {
            cx.trail.push(Seg::Name((*name).to_owned()));
            return Err(cx.refuse(noun.twice()));
        }
        let value = map.next_value_seed(Value { ty, cx: &mut *cx });
        let value = cx.at(|| Seg::Name((*name).to_owned()), value)?;
        if let Some(slot) = slots.slot(index) {
            *slot = value;
        }
        *was_given = true;
        key = map.next_key_seed(KeySeed { find: &find })?;
    }
    for (index, (name, ty)) in entries.iter().enumerate() {
        if given.get(index).copied().unwrap_or(false) {
            continue;
        }
        if !matches!(ty, Type::Option(_)) {
            cx.trail.push(Seg::Name((*name).to_owned()));
            return Err(cx.refuse(noun.missing()));
        }
        if let Some(slot) = slots.slot(index) {
            *slot = Val::Option(None);
        }
    }
    Ok(())
}

/// A value of type `ty`, built from the JSON form the parser meets.
struct Value<'t, 'c, 'a> {
    ty: &'t Type,
    cx: &'c mut Cx<'a>,
}

impl<'de> DeserializeSeed<'de> for Value<'_, '_, '_> {
    type Value = Val;

    fn deserialize<D: Deserializer<'de>>(self, parser: D) -> Result<Val, D::Error> {
        parser.deserialize_any(self)
    }
}

/// An option whose payload is not itself an option takes its payload's
/// form; its payload's box is counted before the payload is built.
fn some(payload: Val) -> Val {
    Val::Option(Some(Box::new(payload)))
}

fn nested(option: &OptionType) -> bool {
    matches!(option.ty(), Type::Option(_))
}

impl<'c, 'a> Value<'_, 'c, 'a> {
    /// The payload type of an option that takes its payload's form, its
    /// box counted.
    fn payload<E: de::Error>(self, option: &OptionType) -> Result<(Type, &'c mut Cx<'a>), E> {
        let inner = option.ty();
        if matches!(inner, Type::Option(_)) {
            return Err(self.cx.refuse(rule(self.ty)));
        }
        self.cx.hold(VAL_BYTES)?;
        Ok((inner, self.cx))
    }

    fn number<E: de::Error>(self, num: Num) -> Result<Val, E> {
        let ty = self.ty;
        match ty {
            Type::S8
            | Type::U8
            | Type::S16
            | Type::U16
            | Type::S32
            | Type::U32
            | Type::S64
            | Type::U64 => integer(ty, &num).map_err(|reason| self.cx.refuse(reason)),
            Type::Float32 => match float32(&num) {
                Some(value) => Ok(Val::Float32(value)),
                None => Err(self.cx.refuse(rule(ty))),
            },
            Type::Float64 => match float64(&num) {
                Some(value) => Ok(Val::Float64(value)),
                None => Err(self.cx.refuse(rule(ty))),
            },
            Type::Option(option) => {
                let (inner, cx) = self.payload(option)?;
                Value { ty: &inner, cx }.number(num).map(some)
            }
            _ => Err(self.cx.refuse(rule(ty))),
        }
    }

    /// A `list<u8>` from its base64 text: the decoded bytes are held while
    /// they become values, and the values' `Vec` is made at their length.
    fn bytes<E: de::Error>(self, text: &str) -> Result<Val, E> {
        let (ty, cx) = (self.ty, self.cx);
        if !text.len().is_multiple_of(4) {
            return Err(cx.refuse(rule(ty)));
        }
        let padding = text.bytes().rev().take(2).filter(|&b| b == b'=').count();
        let n = (text.len() / 4 * 3).saturating_sub(padding);
        let n_bytes = n as u64;
        cx.hold_temp(n_bytes)?;
        let mut bytes = vec![0u8; n];
        if !matches!(BASE64.decode_slice(text, &mut bytes), Ok(written) if written == n) {
            return Err(cx.refuse(rule(ty)));
        }
        cx.hold(VAL_BYTES.saturating_mul(n_bytes))?;
        let mut vals = Vec::with_capacity(n);
        vals.extend(bytes.iter().map(|&byte| Val::U8(byte)));
        drop(bytes);
        cx.release_temp(n_bytes);
        Ok(Val::List(vals))
    }

    /// A list other than `list<u8>`: an array, made at the scan's count.
    fn list<'de, A: SeqAccess<'de>>(self, element: &Type, mut seq: A) -> Result<Val, A::Error> {
        let cx = self.cx;
        let count = cx.take_count();
        cx.hold(VAL_BYTES.saturating_mul(count as u64))?;
        let mut vals = Vec::with_capacity(count);
        loop {
            let index = vals.len();
            let next = seq.next_element_seed(Value {
                ty: element,
                cx: &mut *cx,
            });
            let Some(value) = cx.at(|| Seg::Index(index), next)? else {
                break;
            };
            // The scan counts every element the parser can read; one past
            // its count means the two disagree, and nothing more is built.
            if vals.len() == vals.capacity() {
                return Err(cx.refuse("the call is not JSON"));
            }
            vals.push(value);
        }
        Ok(Val::List(vals))
    }

    fn tuple<'de, A: SeqAccess<'de>>(self, tuple: &Tuple, mut seq: A) -> Result<Val, A::Error> {
        let (ty, cx) = (self.ty, self.cx);
        cx.take_count();
        let n = tuple.types().len();
        cx.hold(VAL_BYTES.saturating_mul(n as u64))?;
        let mut vals = Vec::with_capacity(n);
        for (index, element) in tuple.types().enumerate() {
            let next = seq.next_element_seed(Value {
                ty: &element,
                cx: &mut *cx,
            });
            match cx.at(|| Seg::Index(index), next)? {
                Some(value) => vals.push(value),
                None => return Err(cx.refuse(rule(ty))),
            }
        }
        if seq.next_element_seed(Extra { ty, cx: &mut *cx })?.is_some() {
            return Err(cx.refuse(rule(ty)));
        }
        Ok(Val::Tuple(vals))
    }

    fn flags<'de, A: SeqAccess<'de>>(self, flags: &Flags, mut seq: A) -> Result<Val, A::Error> {
        let cx = self.cx;
        let count = cx.take_count();
        let names: Vec<&str> = flags.names().collect();
        // Flags are named in declared order, none repeated, so no more
        // than there are flags are kept; the scan's count is exact for a
        // valid array.
        let capacity = count.min(names.len());
        cx.hold(STRING_BYTES.saturating_mul(capacity as u64))?;
        let mut set: Vec<String> = Vec::with_capacity(capacity);
        let mut last = None;
        loop {
            let index = set.len();
            let next = seq.next_element_seed(FlagName {
                names: &names,
                after: last,
                cx: &mut *cx,
            });
            let Some(flag) = cx.at(|| Seg::Index(index), next)? else {
                break;
            };
            let name = names.get(flag).copied().unwrap_or_default();
            let held = cx.hold(name.len() as u64);
            cx.at(|| Seg::Index(index), held)?;
            if set.len() == set.capacity() {
                return Err(cx.refuse("the call is not JSON"));
            }
            set.push(name.to_owned());
            last = Some(flag);
        }
        Ok(Val::Flags(set))
    }

    fn record<'de, A: MapAccess<'de>>(
        self,
        fields: Vec<(&str, Type)>,
        mut map: A,
    ) -> Result<Val, A::Error> {
        let (ty, cx) = (self.ty, self.cx);
        let find = |key: &str| fields.iter().position(|(name, _)| *name == key);
        let first = map.next_key_seed(KeySeed { find: &find })?;
        // A number, or a caller's member of the marker's name, which
        // `members` refuses as no field's.
        if let Some(Key::Number) = first
            && map.next_value_seed(NumberText)?.is_some()
        {
            return Err(cx.refuse(rule(ty)));
        }
        let names: u64 = fields.iter().map(|(name, _)| name.len() as u64).sum();
        let slots = (STRING_BYTES + VAL_BYTES).saturating_mul(fields.len() as u64);
        cx.hold(slots.saturating_add(names))?;
        let mut vals: Vec<(String, Val)> = Vec::with_capacity(fields.len());
        vals.extend(
            fields
                .iter()
                .map(|(name, _)| ((*name).to_owned(), Val::Bool(false))),
        );
        members(cx, &fields, first, &mut map, &mut vals, Noun::Field)?;
        Ok(Val::Record(vals))
    }

    /// A variant's or a result's object form, `{"case": value}`: one
    /// member, a case with a value. `cases` are the cases' names and
    /// payloads; `named` whether the value keeps the case's name (a
    /// variant) or its place (a result's ok, 0, or err).
    fn case<'de, A: MapAccess<'de>>(
        self,
        cases: &[(&str, Option<Type>)],
        named: bool,
        mut map: A,
    ) -> Result<Val, A::Error> {
        let (ty, cx) = (self.ty, self.cx);
        let find = |key: &str| cases.iter().position(|(name, _)| *name == key);
        let index = match map.next_key_seed(KeySeed { find: &find })? {
            Some(Key::Known(index)) => index,
            Some(Key::Number) if map.next_value_seed(NumberText)?.is_some() => {
                return Err(cx.refuse(rule(ty)));
            }
            Some(Key::Other(_) | Key::Number) => {
                let what = if named { "the variant" } else { "a result" };
                return Err(cx.refuse(format!("{what} has no such case; {}", rule(ty))));
            }
            None => return Err(cx.refuse(rule(ty))),
        };
        let Some((name, payload)) = cases.get(index) else {
            return Err(cx.refuse(rule(ty)));
        };
        let Some(payload) = payload else {
            return Err(cx.refuse(format!(
                "the case {name} carries no value, and is written \"{name}\""
            )));
        };
        let name_bytes = if named { name.len() as u64 } else { 0 };
        cx.hold(VAL_BYTES.saturating_add(name_bytes))?;
        let value = map.next_value_seed(Value {
            ty: payload,
            cx: &mut *cx,
        });
        let value = cx.at(|| Seg::Name((*name).to_owned()), value)?;
        if map.next_key_seed(KeySeed { find: &find })?.is_some() {
            return Err(cx.refuse(format!("a case is an object of one member; {}", rule(ty))));
        }
        let value = Some(Box::new(value));
        Ok(match (named, index) {
            (true, _) => Val::Variant((*name).to_owned(), value),
            (false, 0) => Val::Result(Ok(value)),
            (false, _) => Val::Result(Err(value)),
        })
    }

    /// An option of an option's some: `{"some": value}`.
    fn some_object<'de, A: MapAccess<'de>>(
        self,
        option: &OptionType,
        mut map: A,
    ) -> Result<Val, A::Error> {
        let (ty, cx) = (self.ty, self.cx);
        let find = |key: &str| (key == "some").then_some(0);
        let other = |cx: &mut Cx<'_>, key: Key| -> A::Error {
            let name = match key {
                Key::Other(name) => name,
                Key::Known(_) | Key::Number => "some".to_owned(),
            };
            cx.trail.push(Seg::Name(name));
            cx.refuse(rule(ty))
        };
        match map.next_key_seed(KeySeed { find: &find })? {
            Some(Key::Known(_)) => {}
            Some(Key::Number) if map.next_value_seed(NumberText)?.is_some() => {
                return Err(cx.refuse(rule(ty)));
            }
            Some(Key::Number) => return Err(other(cx, Key::Other(NUMBER.to_owned()))),
            Some(key @ Key::Other(_)) => return Err(other(cx, key)),
            None => {
                cx.trail.push(Seg::Name("some".to_owned()));
                return Err(cx.refuse(rule(ty)));
            }
        }
        cx.hold(VAL_BYTES)?;
        let inner = option.ty();
        let value = map.next_value_seed(Value {
            ty: &inner,
            cx: &mut *cx,
        });
        let value = cx.at(|| Seg::Name("some".to_owned()), value)?;
        match map.next_key_seed(KeySeed { find: &find })? {
            None => Ok(some(value)),
            Some(Key::Number) => Err(other(cx, Key::Other(NUMBER.to_owned()))),
            Some(key) => Err(other(cx, key)),
        }
    }
}

impl<'de> Visitor<'de> for Value<'_, '_, '_> {
    type Value = Val;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&rule(self.ty))
    }

    fn visit_unit<E: de::Error>(self) -> Result<Val, E> {
        match self.ty {
            Type::Option(_) => Ok(Val::Option(None)),
            ty => Err(self.cx.refuse(rule(ty))),
        }
    }

    fn visit_bool<E: de::Error>(self, value: bool) -> Result<Val, E> {
        match self.ty {
            Type::Bool => Ok(Val::Bool(value)),
            Type::Option(option) => {
                let (inner, cx) = self.payload(option)?;
                Value { ty: &inner, cx }.visit_bool(value).map(some)
            }
            ty => Err(self.cx.refuse(rule(ty))),
        }
    }

    fn visit_u64<E: de::Error>(self, value: u64) -> Result<Val, E> {
        self.number(Num::U64(value))
    }

    fn visit_i64<E: de::Error>(self, value: i64) -> Result<Val, E> {
        self.number(Num::I64(value))
    }

    fn visit_str<E: de::Error>(self, text: &str) -> Result<Val, E> {
        let ty = self.ty;
        match ty {
            Type::String => {
                self.cx.hold(text.len() as u64)?;
                Ok(Val::String(text.to_owned()))
            }
            Type::Char => {
                let mut chars = text.chars();
                match (chars.next(), chars.next()) {
                    (Some(c), None) => Ok(Val::Char(c)),
                    _ => Err(self.cx.refuse(rule(ty))),
                }
            }
            Type::Float32 => match named(text) {
                Some(value) => Ok(Val::Float32(value as f32)),
                None => Err(self.cx.refuse(rule(ty))),
            },
            Type::Float64 => match named(text) {
                Some(value) => Ok(Val::Float64(value)),
                None => Err(self.cx.refuse(rule(ty))),
            },
            Type::Enum(cases) => {
                if !cases.names().any(|name| name == text) {
                    return Err(self
                        .cx
                        .refuse(format!("the enum has no such case; {}", rule(ty))));
                }
                self.cx.hold(text.len() as u64)?;
                Ok(Val::Enum(text.to_owned()))
            }
            Type::Variant(variant) => match variant.cases().find(|case| case.name == text) {
                Some(case) if case.ty.is_none() => {
                    self.cx.hold(text.len() as u64)?;
                    Ok(Val::Variant(text.to_owned(), None))
                }
                Some(case) => Err(self.cx.refuse(format!(
                    "the case {} carries a value, and is written {{\"{}\": value}}",
                    case.name, case.name
                ))),
                None => Err(self
                    .cx
                    .refuse(format!("the variant has no such case; {}", rule(ty)))),
            },
            Type::Result(result) => match text {
                "ok" if result.ok().is_none() => Ok(Val::Result(Ok(None))),
                "err" if result.err().is_none() => Ok(Val::Result(Err(None))),
                "ok" | "err" => Err(self.cx.refuse(format!(
                    "the case {text} carries a value, and is written {{\"{text}\": value}}"
                ))),
                _ => Err(self.cx.refuse(rule(ty))),
            },
            Type::List(list) if matches!(list.ty(), Type::U8) => self.bytes(text),
            Type::Option(option) => {
                let (inner, cx) = self.payload(option)?;
                Value { ty: &inner, cx }.visit_str(text).map(some)
            }
            _ => Err(self.cx.refuse(rule(ty))),
        }
    }

    fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<Val, A::Error> {
        let ty = self.ty;
        match ty {
            Type::List(list) => {
                let element = list.ty();
                if matches!(element, Type::U8) {
                    return Err(self.cx.refuse(rule(ty)));
                }
                self.list(&element, seq)
            }
            Type::Tuple(tuple) => self.tuple(tuple, seq),
            Type::Flags(flags) => self.flags(flags, seq),
            Type::Option(option) => {
                let (inner, cx) = self.payload(option)?;
                Value { ty: &inner, cx }.visit_seq(seq).map(some)
            }
            _ => Err(self.cx.refuse(rule(ty))),
        }
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Val, A::Error> {
        let ty = self.ty;
        match ty {
            Type::Record(record) => {
                let fields = record
                    .fields()
                    .map(|field| (field.name, field.ty))
                    .collect();
                self.record(fields, map)
            }
            Type::Variant(variant) => {
                let cases: Vec<(&str, Option<Type>)> =
                    variant.cases().map(|case| (case.name, case.ty)).collect();
                self.case(&cases, true, map)
            }
            Type::Result(result) => {
                self.case(&[("ok", result.ok()), ("err", result.err())], false, map)
            }
            Type::Option(option) if nested(option) => self.some_object(option, map),
            Type::Option(option) => {
                let (inner, cx) = self.payload(option)?;
                Value { ty: &inner, cx }.visit_map(map).map(some)
            }
            _ => {
                // A number, handed over as a one-member map, or an object
                // where the type takes none.
                let cx = self.cx;
                let none = |_: &str| None;
                let Some(Key::Number) = map.next_key_seed(KeySeed { find: &none })? else {
                    return Err(cx.refuse(rule(ty)));
                };
                // A caller's object of the marker's name is an object, which
                // the type takes none of.
                let Some(text) = map.next_value_seed(NumberText)? else {
                    return Err(cx.refuse(rule(ty)));
                };
                let text_bytes = text.capacity() as u64;
                cx.hold_temp(text_bytes)?;
                let value = Value { ty, cx: &mut *cx }.number(Num::Text(text));
                cx.release_temp(text_bytes);
                value
            }
        }
    }
}

/// A tuple's element past its length, refused unread.
struct Extra<'t, 'c, 'a> {
    ty: &'t Type,
    cx: &'c mut Cx<'a>,
}

impl<'de> DeserializeSeed<'de> for Extra<'_, '_, '_> {
    type Value = ();

    fn deserialize<D: Deserializer<'de>>(self, _: D) -> Result<(), D::Error> {
        Err(self.cx.refuse(rule(self.ty)))
    }
}

/// A flag's name, as its place among `names`, after `after`'s.
struct FlagName<'n, 'c, 'a> {
    names: &'n [&'n str],
    after: Option<usize>,
    cx: &'c mut Cx<'a>,
}

const FLAG: &str = "a flag is written as its name";

impl<'de> DeserializeSeed<'de> for FlagName<'_, '_, '_> {
    type Value = usize;

    fn deserialize<D: Deserializer<'de>>(self, parser: D) -> Result<usize, D::Error> {
        parser.deserialize_any(self)
    }
}

impl<'de> Visitor<'de> for FlagName<'_, '_, '_> {
    type Value = usize;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(FLAG)
    }

    fn visit_str<E: de::Error>(self, text: &str) -> Result<usize, E> {
        match self.names.iter().position(|name| *name == text) {
            None => Err(self.cx.refuse("the flags have no such flag")),
            Some(index) if self.after.is_some_and(|after| index <= after) => Err(self
                .cx
                .refuse("flags are named in declared order, none repeated")),
            Some(index) => Ok(index),
        }
    }

    fn visit_map<A: MapAccess<'de>>(self, _: A) -> Result<usize, A::Error> {
        Err(self.cx.refuse(FLAG))
    }

    fn visit_seq<A: SeqAccess<'de>>(self, _: A) -> Result<usize, A::Error> {
        Err(self.cx.refuse(FLAG))
    }

    refuse_scalars!(FLAG);
}

/// The result's JSON text, at most `room` bytes: its form, or `null` when
/// the function returns nothing. Refused `TooLarge` once the text would
/// pass `room`, and `Invalid` for values that are not of the function's
/// result type, which Wasmtime's lift never makes. The text grows to at
/// most `room`.
pub fn result(export: &Export, results: &[Val], room: usize) -> Result<String, Fault> {
    let types: Vec<Type> = export.ty.results().collect();
    // Reserved at its room once, so the text never moves: a result may
    // carry what the reagent fetched with, and a move would leave its old
    // place unwiped.
    let mut out = Out {
        text: String::with_capacity(room.min(crate::host::MAX_BODY_BYTES)),
        room,
        scratch: String::new(),
        refusal: None,
        trail: Vec::new(),
    };
    let written = match (types.as_slice(), results) {
        ([], []) => out.put("null"),
        ([ty], [val]) => out.value(val, ty),
        _ => out.mismatch(),
    };
    match written {
        Ok(()) => Ok(out.text),
        Err(Stop) => Err(out.fault()),
    }
}

/// A refusal while writing; its fault is the writer's.
struct Stop;

struct Out {
    text: String,
    room: usize,
    scratch: String,
    refusal: Option<(FaultKind, String)>,
    trail: Vec<Seg>,
}

impl Out {
    fn fault(&mut self) -> Fault {
        let path = pointer(self.trail.iter().rev());
        let (kind, reason) = self.refusal.take().unwrap_or((
            FaultKind::Invalid,
            "the value is not of the function's result type".to_owned(),
        ));
        Fault {
            kind,
            sentence: format!("result{path}: {reason}"),
            path,
        }
    }

    fn mismatch(&mut self) -> Result<(), Stop> {
        self.refusal = Some((
            FaultKind::Invalid,
            "the value is not of the function's result type".to_owned(),
        ));
        Err(Stop)
    }

    /// Room for `more` bytes, the text's capacity grown to at most `room`.
    fn reserve(&mut self, more: usize) -> Result<(), Stop> {
        let need = self.text.len().saturating_add(more);
        if need > self.room {
            self.refusal = Some((
                FaultKind::TooLarge,
                format!(
                    "the result's JSON text passes the {} bytes it may take",
                    self.room
                ),
            ));
            return Err(Stop);
        }
        if need > self.text.capacity() {
            let grown = need
                .max(self.text.capacity().saturating_mul(2))
                .min(self.room);
            self.text.reserve_exact(grown - self.text.len());
        }
        Ok(())
    }

    fn put(&mut self, piece: &str) -> Result<(), Stop> {
        self.reserve(piece.len())?;
        self.text.push_str(piece);
        Ok(())
    }

    fn at(&mut self, seg: impl FnOnce() -> Seg, written: Result<(), Stop>) -> Result<(), Stop> {
        if written.is_err() {
            self.trail.push(seg());
        }
        written
    }

    /// `value` as `fmt` writes it.
    fn format(&mut self, value: fmt::Arguments<'_>) -> Result<(), Stop> {
        let mut scratch = std::mem::take(&mut self.scratch);
        scratch.clear();
        let _ = scratch.write_fmt(value);
        let written = self.put(&scratch);
        self.scratch = scratch;
        written
    }

    /// A float: by name when it is NaN or an infinity, else as Rust's
    /// `Debug` writes it, the shortest text that reads back as the same
    /// float, keeping `.0` and `-0.0`.
    fn float(&mut self, value: f64, debug: fmt::Arguments<'_>) -> Result<(), Stop> {
        if value.is_nan() {
            self.put("\"NaN\"")
        } else if value == f64::INFINITY {
            self.put("\"Infinity\"")
        } else if value == f64::NEG_INFINITY {
            self.put("\"-Infinity\"")
        } else {
            self.format(debug)
        }
    }

    fn string(&mut self, text: &str) -> Result<(), Stop> {
        self.put("\"")?;
        let mut start = 0;
        for (index, byte) in text.bytes().enumerate() {
            let escape = match byte {
                b'"' => "\\\"",
                b'\\' => "\\\\",
                b'\n' => "\\n",
                b'\r' => "\\r",
                b'\t' => "\\t",
                0x08 => "\\b",
                0x0c => "\\f",
                0x00..=0x1f => "",
                _ => continue,
            };
            // `index` is an ASCII byte's, so both ends are characters'.
            self.put(text.get(start..index).unwrap_or_default())?;
            if escape.is_empty() {
                self.format(format_args!("\\u{byte:04x}"))?;
            } else {
                self.put(escape)?;
            }
            start = index + 1;
        }
        self.put(text.get(start..).unwrap_or_default())?;
        self.put("\"")
    }

    /// A `list<u8>` as padded base64 text, encoded a chunk at a time.
    fn bytes(&mut self, vals: &[Val]) -> Result<(), Stop> {
        let encoded = vals.len().div_ceil(3).saturating_mul(4).saturating_add(2);
        self.reserve(encoded)?;
        self.text.push('"');
        let mut chunk = [0u8; 3072];
        for part in vals.chunks(chunk.len()) {
            for (slot, val) in chunk.iter_mut().zip(part) {
                let Val::U8(byte) = val else {
                    return self.mismatch();
                };
                *slot = *byte;
            }
            BASE64.encode_string(chunk.get(..part.len()).unwrap_or_default(), &mut self.text);
        }
        self.text.push('"');
        Ok(())
    }

    fn value(&mut self, val: &Val, ty: &Type) -> Result<(), Stop> {
        match (val, ty) {
            (Val::Bool(value), Type::Bool) => self.put(if *value { "true" } else { "false" }),
            (Val::S8(value), Type::S8) => self.format(format_args!("{value}")),
            (Val::U8(value), Type::U8) => self.format(format_args!("{value}")),
            (Val::S16(value), Type::S16) => self.format(format_args!("{value}")),
            (Val::U16(value), Type::U16) => self.format(format_args!("{value}")),
            (Val::S32(value), Type::S32) => self.format(format_args!("{value}")),
            (Val::U32(value), Type::U32) => self.format(format_args!("{value}")),
            (Val::S64(value), Type::S64) => self.format(format_args!("{value}")),
            (Val::U64(value), Type::U64) => self.format(format_args!("{value}")),
            (Val::Float32(value), Type::Float32) => {
                self.float(f64::from(*value), format_args!("{value:?}"))
            }
            (Val::Float64(value), Type::Float64) => self.float(*value, format_args!("{value:?}")),
            (Val::Char(value), Type::Char) => self.string(value.encode_utf8(&mut [0; 4])),
            (Val::String(value), Type::String) => self.string(value),
            (Val::List(vals), Type::List(list)) => {
                let element = list.ty();
                if matches!(element, Type::U8) {
                    return self.bytes(vals);
                }
                self.put("[")?;
                for (index, val) in vals.iter().enumerate() {
                    if index > 0 {
                        self.put(",")?;
                    }
                    let written = self.value(val, &element);
                    self.at(|| Seg::Index(index), written)?;
                }
                self.put("]")
            }
            (Val::Tuple(vals), Type::Tuple(tuple)) => {
                if vals.len() != tuple.types().len() {
                    return self.mismatch();
                }
                self.put("[")?;
                for (index, (val, element)) in vals.iter().zip(tuple.types()).enumerate() {
                    if index > 0 {
                        self.put(",")?;
                    }
                    let written = self.value(val, &element);
                    self.at(|| Seg::Index(index), written)?;
                }
                self.put("]")
            }
            (Val::Record(vals), Type::Record(record)) => {
                if vals.len() != record.fields().len() {
                    return self.mismatch();
                }
                self.put("{")?;
                for (index, ((name, val), field)) in vals.iter().zip(record.fields()).enumerate() {
                    if *name != field.name {
                        return self.mismatch();
                    }
                    if index > 0 {
                        self.put(",")?;
                    }
                    self.string(name)?;
                    self.put(":")?;
                    let written = self.value(val, &field.ty);
                    self.at(|| Seg::Name(name.clone()), written)?;
                }
                self.put("}")
            }
            (Val::Variant(name, payload), Type::Variant(variant)) => {
                let Some(case) = variant.cases().find(|case| case.name == name) else {
                    return self.mismatch();
                };
                self.case(name, payload.as_deref(), case.ty.as_ref())
            }
            (Val::Enum(name), Type::Enum(cases)) => {
                if !cases.names().any(|case| case == name) {
                    return self.mismatch();
                }
                self.string(name)
            }
            (Val::Option(None), Type::Option(_)) => self.put("null"),
            (Val::Option(Some(payload)), Type::Option(option)) => {
                let inner = option.ty();
                if !matches!(inner, Type::Option(_)) {
                    return self.value(payload, &inner);
                }
                self.put("{\"some\":")?;
                let written = self.value(payload, &inner);
                self.at(|| Seg::Name("some".to_owned()), written)?;
                self.put("}")
            }
            (Val::Result(Ok(payload)), Type::Result(result)) => {
                self.case("ok", payload.as_deref(), result.ok().as_ref())
            }
            (Val::Result(Err(payload)), Type::Result(result)) => {
                self.case("err", payload.as_deref(), result.err().as_ref())
            }
            (Val::Flags(names), Type::Flags(flags)) => {
                self.put("[")?;
                for (index, name) in names.iter().enumerate() {
                    if !flags.names().any(|flag| flag == name) {
                        return self.mismatch();
                    }
                    if index > 0 {
                        self.put(",")?;
                    }
                    self.string(name)?;
                }
                self.put("]")
            }
            _ => self.mismatch(),
        }
    }

    /// A variant's or a result's case: its name, or `{"case": value}`.
    fn case(&mut self, name: &str, payload: Option<&Val>, ty: Option<&Type>) -> Result<(), Stop> {
        match (payload, ty) {
            (None, None) => self.string(name),
            (Some(payload), Some(ty)) => {
                self.put("{")?;
                self.string(name)?;
                self.put(":")?;
                let written = self.value(payload, ty);
                self.at(|| Seg::Name(name.to_owned()), written)?;
                self.put("}")
            }
            _ => self.mismatch(),
        }
    }
}
