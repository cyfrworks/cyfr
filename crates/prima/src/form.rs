// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The JSON a reagent's typed function is called with and answers in.
//!
//! A function's types are read from its functions document, which its store
//! derived from its WIT. `Function::args` and `Function::answer` hold a
//! document to them, exactly as the runner does, and answer the one form
//! every reader is given: every option there, `null` where it was left out,
//! and every float a float.

use crate::b64;
use crate::json::{Float, Members, Value};

/// The most types nested in one another, which is WebAssembly's own bound.
const MAX_DEPTH: usize = 100;

/// The most characters of a function's canonical name, such as `api#fetch`, as
/// the contract has it wherever one is named (`contracts/catalog/run.yaml`).
pub const MAX_NAME_CHARS: usize = 200;

/// Whether a function may be called `name`, by how long it is.
pub fn is_name(name: &str) -> bool {
    (1..=MAX_NAME_CHARS).contains(&name.chars().count())
}

/// A type a value of JSON can be of.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Type {
    Bool,
    /// Any integer from `min` to `max`.
    Integer {
        min: i128,
        max: i128,
    },
    F32,
    F64,
    /// Text of one character.
    Char,
    Text,
    /// Padded base64: a list of `u8`.
    Bytes,
    List(Box<Type>),
    Tuple(Vec<Type>),
    Record(Vec<Field>),
    /// Its case's name, or an object of that one member for a case that
    /// holds something. A `result` is one of `ok` and `err`.
    Variant(Vec<Case>),
    Enum(Vec<String>),
    /// A list of their names, in the order they are declared.
    Flags(Vec<String>),
    /// `null` or the value. An option of an option is `null` or an object
    /// of one member, `some`.
    Option(Box<Type>),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Field {
    pub name: String,
    pub ty: Type,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Case {
    pub name: String,
    pub ty: Option<Type>,
}

/// One function of a reagent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Function {
    /// Its canonical name: `api#fetch`.
    pub name: String,
    pub params: Vec<Field>,
    pub result: Option<Type>,
}

/// Why a type's notation is not read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Formless {
    /// A value of the type is no JSON: a resource, a stream, a future or an
    /// error context. A function that takes or answers one is not called
    /// from JSON.
    NoJsonForm,
    /// No notation of a type.
    Malformed,
}

/// Where a document is not of its type, as a JSON Pointer (RFC 6901). It
/// names members and never holds a value.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Fault(pub String);

impl Fault {
    fn here() -> Self {
        Self::default()
    }

    /// The same fault, inside `member`.
    fn within(mut self, member: &str) -> Self {
        let step = member.replace('~', "~0").replace('/', "~1");
        self.0.insert_str(0, &format!("/{step}"));
        self
    }
}

impl Type {
    /// The type a functions document notes as `value`.
    pub fn read(value: &Value) -> Result<Self, Formless> {
        Self::read_within(value, MAX_DEPTH)
    }

    fn read_within(value: &Value, depth: usize) -> Result<Self, Formless> {
        let depth = depth.checked_sub(1).ok_or(Formless::Malformed)?;
        if let Some(name) = value.as_text() {
            return Self::primitive(name);
        }
        let members = value.as_object().filter(|members| members.len() == 1);
        let (kind, of) = members
            .and_then(|members| members.iter().next())
            .ok_or(Formless::Malformed)?;
        let inner = |value: &Value| Self::read_within(value, depth);
        let maybe = |value: Option<&Value>| match value {
            None | Some(Value::Null) => Ok(None),
            Some(value) => inner(value).map(Some),
        };
        Ok(match kind {
            "list" if of.as_text() == Some("u8") => Self::Bytes,
            "list" => Self::List(Box::new(inner(of)?)),
            "option" => Self::Option(Box::new(inner(of)?)),
            "tuple" => {
                let types = of.as_list().ok_or(Formless::Malformed)?;
                Self::Tuple(types.iter().map(inner).collect::<Result<_, _>>()?)
            }
            "record" => Self::Record(fields(list(of, "fields")?, inner)?),
            "variant" => {
                let case = |case: &Value| {
                    Ok(Case {
                        name: name(case)?,
                        ty: maybe(case.get("type"))?,
                    })
                };
                let cases = list(of, "cases")?.iter().map(case);
                Self::Variant(cases.collect::<Result<_, _>>()?)
            }
            "result" => {
                // Both cases are named, one that holds nothing as `null`,
                // and nothing else is.
                let cases = of.as_object().filter(|cases| cases.len() == 2);
                let case = |name: &str| {
                    let ty = cases.and_then(|cases| cases.get(name));
                    Ok(Case {
                        name: name.to_owned(),
                        ty: maybe(Some(ty.ok_or(Formless::Malformed)?))?,
                    })
                };
                Self::Variant(vec![case("ok")?, case("err")?])
            }
            "enum" => Self::Enum(names(list(of, "cases")?)?),
            "flags" => Self::Flags(names(list(of, "flags")?)?),
            "own" | "borrow" | "stream" | "future" | "resource" => {
                return Err(Formless::NoJsonForm);
            }
            _ => return Err(Formless::Malformed),
        })
    }

    fn primitive(name: &str) -> Result<Self, Formless> {
        let (min, max): (i128, i128) = match name {
            "bool" => return Ok(Self::Bool),
            "f32" => return Ok(Self::F32),
            "f64" => return Ok(Self::F64),
            "char" => return Ok(Self::Char),
            "string" => return Ok(Self::Text),
            "error-context" => return Err(Formless::NoJsonForm),
            "s8" => (i8::MIN.into(), i8::MAX.into()),
            "s16" => (i16::MIN.into(), i16::MAX.into()),
            "s32" => (i32::MIN.into(), i32::MAX.into()),
            "s64" => (i64::MIN.into(), i64::MAX.into()),
            "u8" => (0, u8::MAX.into()),
            "u16" => (0, u16::MAX.into()),
            "u32" => (0, u32::MAX.into()),
            "u64" => (0, u64::MAX.into()),
            _ => return Err(Formless::Malformed),
        };
        Ok(Self::Integer { min, max })
    }

    /// `value` in the form this type's values are written in.
    pub fn convert(&self, value: &Value) -> Result<Value, Fault> {
        let text = |held: fn(&str) -> bool| value.as_text().filter(|text| held(text));
        let same = |held: bool| held.then(|| value.clone()).ok_or(Fault::here());
        match self {
            Self::Bool => same(value.as_bool().is_some()),
            Self::Integer { min, max } => {
                let Value::Integer(integer) = value else {
                    return Err(Fault::here());
                };
                let read = integer.as_str().parse::<i128>();
                same(read.is_ok_and(|read| (*min..=*max).contains(&read)))
            }
            Self::F32 => float(value, |text| Float::new(text.parse::<f32>().ok()?.into())),
            Self::F64 => float(value, |text| Float::new(text.parse().ok()?)),
            Self::Char => same(text(|text| text.chars().count() == 1).is_some()),
            Self::Text => same(value.as_text().is_some()),
            Self::Bytes => same(text(|text| b64::decode(text).is_some()).is_some()),
            Self::List(of) => {
                let items = value.as_list().ok_or(Fault::here())?;
                each(items, |_, item| of.convert(item))
            }
            Self::Tuple(types) => {
                let items = value
                    .as_list()
                    .filter(|items| items.len() == types.len())
                    .ok_or(Fault::here())?;
                each(items, |at, item| match types.get(at) {
                    Some(ty) => ty.convert(item),
                    None => Err(Fault::here()),
                })
            }
            Self::Record(fields) => record(fields, value),
            Self::Variant(cases) => variant(cases, value),
            Self::Enum(names) => {
                let named = value.as_text().ok_or(Fault::here())?;
                same(names.iter().any(|name| name == named))
            }
            Self::Flags(names) => {
                let items = value.as_list().ok_or(Fault::here())?;
                // Past the last one named: none twice, and none out of order.
                let mut next = 0;
                each(items, |_, item| {
                    let place = names
                        .iter()
                        .skip(next)
                        .position(|name| item.as_text() == Some(name));
                    next += 1 + place.ok_or(Fault::here())?;
                    Ok(item.clone())
                })
            }
            Self::Option(_) if *value == Value::Null => Ok(Value::Null),
            Self::Option(of) if matches!(**of, Self::Option(_)) => {
                let some = Field {
                    name: "some".to_owned(),
                    ty: Self::clone(of),
                };
                let members = value.as_object().ok_or(Fault::here())?;
                if !members.contains_key("some") && members.is_empty() {
                    return Err(Fault::here().within("some"));
                }
                record(&[some], value)
            }
            Self::Option(of) => of.convert(value),
        }
    }
}

fn name(value: &Value) -> Result<String, Formless> {
    let name = value.get("name").and_then(Value::as_text);
    name.map(str::to_owned).ok_or(Formless::Malformed)
}

fn names(items: &[Value]) -> Result<Vec<String>, Formless> {
    items.iter().map(name).collect()
}

fn list<'a>(value: &'a Value, member: &str) -> Result<&'a [Value], Formless> {
    let items = value.get(member).and_then(Value::as_list);
    items.ok_or(Formless::Malformed)
}

fn fields(
    items: &[Value],
    read: impl Fn(&Value) -> Result<Type, Formless>,
) -> Result<Vec<Field>, Formless> {
    let field = |field: &Value| {
        Ok(Field {
            name: name(field)?,
            ty: read(field.get("type").ok_or(Formless::Malformed)?)?,
        })
    };
    items.iter().map(field).collect()
}

/// A float by the text of a number, or one of the three that are none.
fn float(value: &Value, read: impl Fn(&str) -> Option<Float>) -> Result<Value, Fault> {
    let read = match value {
        Value::Text(text) if matches!(text.as_str(), "NaN" | "Infinity" | "-Infinity") => {
            return Ok(value.clone());
        }
        Value::Integer(integer) => read(integer.as_str()),
        Value::Float(float) => read(&format!("{:e}", float.get())),
        Value::Null | Value::Bool(_) | Value::Text(_) | Value::List(_) | Value::Object(_) => None,
    };
    read.map(Value::Float).ok_or(Fault::here())
}

fn each(
    items: &[Value],
    mut convert: impl FnMut(usize, &Value) -> Result<Value, Fault>,
) -> Result<Value, Fault> {
    let converted = items
        .iter()
        .enumerate()
        .map(|(at, item)| convert(at, item).map_err(|fault| fault.within(&at.to_string())));
    converted.collect::<Result<_, _>>().map(Value::List)
}

/// An object of exactly these fields, those that are options `null` where
/// they are left out.
fn record(fields: &[Field], value: &Value) -> Result<Value, Fault> {
    let members = value.as_object().ok_or(Fault::here())?;
    let known = |name: &&str| fields.iter().any(|field| field.name == **name);
    if let Some(name) = members.names().find(|name| !known(name)) {
        return Err(Fault::here().within(name));
    }
    let mut converted = Members::new();
    for Field { name, ty } in fields {
        let value = match (members.get(name), ty) {
            (Some(value), ty) => ty.convert(value),
            (None, Type::Option(_)) => Ok(Value::Null),
            (None, _) => Err(Fault::here()),
        };
        converted.insert(name.clone(), value.map_err(|fault| fault.within(name))?);
    }
    Ok(Value::Object(converted))
}

fn variant(cases: &[Case], value: &Value) -> Result<Value, Fault> {
    let case = |named: &str| cases.iter().find(|case| case.name == named);
    if let Some(named) = value.as_text() {
        let bare = case(named).is_some_and(|case| case.ty.is_none());
        return bare.then(|| value.clone()).ok_or(Fault::here());
    }
    let members = value.as_object().filter(|members| members.len() == 1);
    let (named, held) = members
        .and_then(|members| members.iter().next())
        .ok_or(Fault::here())?;
    let ty = case(named)
        .and_then(|case| case.ty.as_ref())
        .ok_or(Fault::here())?;
    let held = ty.convert(held).map_err(|fault| fault.within(named))?;
    Ok(Value::Object(Members::from([(named.to_owned(), held)])))
}

impl Function {
    /// The function one entry of a functions document describes.
    pub fn read(value: &Value) -> Result<Self, Formless> {
        let result = match value.get("result") {
            None | Some(Value::Null) => None,
            Some(ty) => Some(Type::read(ty)?),
        };
        Ok(Self {
            name: name(value)?,
            params: fields(list(value, "params")?, Type::read)?,
            result,
        })
    }

    /// The arguments of a call, by the names of its parameters.
    pub fn args(&self, value: &Value) -> Result<Value, Fault> {
        record(&self.params, value)
    }

    /// What it answered: `null` for a function that answers nothing.
    pub fn answer(&self, value: &Value) -> Result<Value, Fault> {
        match &self.result {
            Some(ty) => ty.convert(value),
            None if *value == Value::Null => Ok(Value::Null),
            None => Err(Fault::here()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::json::{self, Unreadable};
    use crate::testkit::{Vectors, own_vectors, text, vectors};
    use serde_json::value::RawValue;
    use std::collections::BTreeMap;

    type Case = BTreeMap<String, Box<RawValue>>;

    /// A case's document, by the characters the file spells it in: a number
    /// means what its text says.
    fn document(case: &Case, member: &str) -> Result<Value, Unreadable> {
        match case.get("text") {
            Some(text) if member == "json" => {
                let text: String = serde_json::from_str(text.get()).unwrap();
                json::read(text.as_bytes())
            }
            _ => json::read(case[member].get().as_bytes()),
        }
    }

    /// Holds `convert` to a list of accepted cases and one of refused.
    fn hold(
        what: &str,
        accept: Option<&RawValue>,
        refuse: Option<&RawValue>,
        convert: impl Fn(&Value) -> Result<Value, Fault>,
    ) -> usize {
        let cases = |raw: Option<&RawValue>| -> Vec<Case> {
            raw.map_or(Vec::new(), |raw| serde_json::from_str(raw.get()).unwrap())
        };
        let (accept, refuse) = (cases(accept), cases(refuse));
        for case in &accept {
            let given = document(case, "json").unwrap();
            let out = if case.contains_key("out") {
                document(case, "out").unwrap()
            } else {
                given.clone()
            };
            let converted = convert(&given).unwrap_or_else(|why| panic!("{what}: {why:?}"));
            // Compared as written: `1.0` is no `1`, and `-0.0` no `0.0`.
            assert_eq!(json::write(&converted), json::write(&out), "{what}");
        }
        for case in &refuse {
            let path: String = serde_json::from_str(case["path"].get()).unwrap();
            match document(case, "json") {
                Ok(given) => assert_eq!(convert(&given), Err(Fault(path)), "{what}: {given:?}"),
                // Refused where the document is read: a member given twice,
                // and a number no double holds.
                Err(why) => assert!(
                    matches!(why, Unreadable::Duplicate | Unreadable::Number),
                    "{what}: {why}"
                ),
            }
        }
        accept.len() + refuse.len()
    }

    #[test]
    fn json_form_types() {
        let mut held = 0;
        for case in vectors("json_form").raw_cases("types") {
            let what = case["wit"].get();
            let ty = Type::read(&json::read(case["type"].get().as_bytes()).unwrap());
            // The type has a form here exactly when it has a schema.
            if case["schema"].get() == "null" {
                assert_eq!(ty, Err(Formless::NoJsonForm), "{what}");
                continue;
            }
            let ty = ty.unwrap_or_else(|why| panic!("{what}: {why:?}"));
            held += hold(
                what,
                Some(&case["accept"]),
                Some(&case["refuse"]),
                |value| ty.convert(value),
            );
        }
        assert!(held > 150, "{held} values");
    }

    /// Every function of `case`'s document, by its name, or why it has no
    /// form.
    fn functions(raw: &RawValue) -> BTreeMap<String, Result<Function, Formless>> {
        let document = json::read(raw.get().as_bytes()).unwrap();
        let read = |entry: &Value| {
            let name = entry.get("name").and_then(Value::as_text).unwrap();
            let function = Function::read(entry);
            // Its own document says whether it is called from JSON.
            let json = entry.get("json").and_then(Value::as_bool).unwrap();
            assert_eq!(function.is_ok(), json, "{name}: {function:?}");
            (name.to_owned(), function)
        };
        document.as_list().unwrap().iter().map(read).collect()
    }

    #[test]
    fn json_form_functions() {
        let vectors = vectors("json_form");
        vectors.assert_sections(
            &["types", "functions", "schemas"],
            // How a functions document is derived, from outputs of
            // wasm-tools: a reagent's store does it.
            &["mismatches"],
        );
        let mut all = BTreeMap::new();
        for case in vectors.raw_cases("functions") {
            all.extend(functions(&case["functions"]));
        }
        let mut held = 0;
        for case in vectors.raw_cases("schemas") {
            let name: String = serde_json::from_str(case["function"].get()).unwrap();
            match &all[&name] {
                Ok(function) => {
                    let (accept, refuse) = (&case["accept"], &case["refuse"]);
                    // What each says is accepted leaves options out.
                    for given in serde_json::from_str::<Vec<Case>>(accept.get()).unwrap() {
                        held += 1;
                        let args = function.args(&document(&given, "json").unwrap()).unwrap();
                        let members = args.as_object().unwrap();
                        assert_eq!(members.len(), function.params.len(), "{name}");
                    }
                    held += hold(&name, None, Some(refuse), |value| function.args(value));
                }
                Err(why) => {
                    assert_eq!(*why, Formless::NoJsonForm);
                    assert!(!case.contains_key("accept"), "{name}");
                }
            }
        }
        assert!(held > 15, "{held} calls");
    }

    fn reagents(vectors: &Vectors) -> BTreeMap<String, BTreeMap<String, Function>> {
        vectors
            .raw_cases("reagents")
            .into_iter()
            .map(|case| {
                let functions = functions(&case["functions"])
                    .into_iter()
                    .map(|(name, function)| (name, function.unwrap()))
                    .collect();
                (
                    serde_json::from_str(case["reference"].get()).unwrap(),
                    functions,
                )
            })
            .collect()
    }

    #[test]
    fn reagent_functions() {
        let vectors = own_vectors("reagent_functions");
        vectors.assert_sections(&["reagents", "calls"], &[]);
        let reagents = reagents(&vectors);
        let mut called = Vec::new();
        for case in vectors.cases("calls") {
            let (reagent, name) = (text(&case["reagent"]), text(&case["function"]));
            let function = &reagents[reagent][name];
            called.push(name);
            let value = |member: &str| json::read(case[member].to_string().as_bytes()).unwrap();
            let (given, convert): (_, fn(&Function, &Value) -> _) = if case.get("args").is_some() {
                (value("args"), Function::args)
            } else {
                (value("answer"), Function::answer)
            };
            let converted = convert(function, &given);
            match case.get("refused").and_then(serde_json::Value::as_str) {
                Some(path) => assert_eq!(converted, Err(Fault(path.into())), "{case}"),
                None => assert_eq!(converted, Ok(value("out")), "{case}"),
            }
        }
        for functions in reagents.values() {
            for name in functions.keys() {
                assert!(called.contains(&name.as_str()), "nothing calls {name}");
            }
        }
    }

    #[test]
    fn model_chat_calls_are_of_the_shipped_reagents_types() {
        let reagents = reagents(&own_vectors("reagent_functions"));
        let functions = &reagents["r:local.openai:2.1.1"];
        let chat = vectors("model_chat");
        for (section, member) in [("calls", "args"), ("results", "result")] {
            for case in chat.raw_cases(section) {
                let name: String = serde_json::from_str(case["function"].get()).unwrap();
                let value = json::read(case[member].get().as_bytes()).unwrap();
                let converted = if member == "args" {
                    functions[&name].args(&value)
                } else {
                    functions[&name].answer(&value)
                };
                assert!(converted.is_ok(), "{}: {converted:?}", case["why"]);
            }
        }
    }

    #[test]
    fn a_notation_nested_without_end_is_none() {
        let nested = |depth: usize| {
            let mut ty = Value::from("bool");
            for _ in 0..depth {
                ty = json::object([("list", ty)]);
            }
            Type::read(&ty)
        };
        assert!(nested(MAX_DEPTH - 1).is_ok());
        assert_eq!(nested(MAX_DEPTH), Err(Formless::Malformed));
    }

    #[test]
    fn a_result_names_its_two_cases_and_nothing_else() {
        let read = |notation: &str| Type::read(&json::read(notation.as_bytes()).unwrap());
        let case = |name: &str, ty| super::Case {
            name: name.to_owned(),
            ty,
        };
        assert_eq!(
            read(r#"{"result":{"ok":null,"err":"string"}}"#),
            Ok(Type::Variant(vec![
                case("ok", None),
                case("err", Some(Type::Text))
            ]))
        );
        for notation in [
            r#"{"result":false}"#,
            r#"{"result":null}"#,
            r#"{"result":"bool"}"#,
            r#"{"result":[]}"#,
            r#"{"result":{}}"#,
            r#"{"result":{"ok":null}}"#,
            r#"{"result":{"err":null}}"#,
            r#"{"result":{"ok":null,"err":null,"more":null}}"#,
            r#"{"result":{"ok":null,"error":null}}"#,
        ] {
            assert_eq!(read(notation), Err(Formless::Malformed), "{notation}");
        }
    }
}
