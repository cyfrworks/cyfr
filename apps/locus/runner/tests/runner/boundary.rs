// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The JSON boundary held to the JSON form's vector file: every `types`
//! case through a component exporting one function per case
//! (`fixtures/types.wasm`), every `schemas` case through the components of
//! the `functions` cases (`files.wasm`, `shapes.wasm`), the counting's
//! thresholds, and the call document's own refusals. The components are
//! made from the vector by `tests/wasm/json_form/build.sh`; they are
//! compiled, never instantiated.

use std::sync::LazyLock;

use cyfr_runner::boundary::{
    self, COUNT_BYTES, Export, Fault, FaultKind, STRING_BYTES, VAL_BYTES, held,
};
use prima::json::MAX_DEPTH;
use serde_json::Value as Json;
use wasmtime::component::{Component, Val};
use wasmtime::{Config, Engine};

use crate::support::list_u8_threshold;

struct Fixtures {
    engine: Engine,
    types: Component,
    files: Component,
    shapes: Component,
    vector: Json,
}

/// The vector, read by the runner's own reader so that its numbers keep
/// their text (`arbitrary_precision`) and an object whose member is named
/// as serde_json names a number stays an object, and the components
/// compiled once.
static FIXTURES: LazyLock<Fixtures> = LazyLock::new(|| {
    let dir = env!("CARGO_MANIFEST_DIR");
    let mut config = Config::new();
    // The types component declares a function taking an error context,
    // which compiles only with the error-context feature on.
    config
        .wasm_component_model(true)
        .wasm_component_model_async(true)
        .wasm_component_model_error_context(true);
    let engine = Engine::new(&config).expect("engine");
    let load = |name: &str| {
        Component::from_file(
            &engine,
            format!("{dir}/../../../tests/wasm/json_form/{name}.wasm"),
        )
        .expect(name)
    };
    let text = std::fs::read_to_string(format!("{dir}/../../../contracts/vectors/json_form.json"))
        .expect("contracts/vectors/json_form.json");
    Fixtures {
        types: load("types"),
        files: load("files"),
        shapes: load("shapes"),
        vector: read_json(&text),
        engine,
    }
});

/// `text`'s JSON value as the runner reads a document.
fn read_json(text: &str) -> Json {
    cyfr_runner::wire::read(text.as_bytes())
        .expect("the text is JSON")
        .take_value()
}

fn find(component: &Component, name: &str) -> Result<Export, Fault> {
    boundary::find(&FIXTURES.engine, component, name)
}

pub(crate) fn export(name: &str) -> Export {
    find(&FIXTURES.types, name).expect(name)
}

/// The text of `vals`, a result of `export`'s, in `room`.
fn written(export: &Export, vals: &[Val], room: usize) -> Result<String, Fault> {
    boundary::result(export, vals, room).map(|text| text.to_string())
}

/// The call document naming `function` with `args`' text.
fn call(function: &str, args: &str) -> String {
    format!(r#"{{"function":"{function}","args":{args}}}"#)
}

/// A value's JSON text, its numbers as the vector spells them.
fn text(json: &Json) -> String {
    serde_json::to_string(json).expect("serializes")
}

/// An accept or refuse entry's JSON text: its `text` as the vector spells
/// it, for what a parsed value cannot carry, or its `json` written out.
fn entry(entry: &Json) -> String {
    match entry.get("text") {
        Some(Json::String(raw)) => raw.clone(),
        _ => text(&entry["json"]),
    }
}

/// The arguments `args`' text builds for `export`, its name read from the
/// same call first, as the runner reads it; a call whose `args` is no
/// object is refused already there, at the same place.
fn build(export: &Export, args: &str) -> Result<Vec<Val>, Fault> {
    let doc = call(&export.name, args);
    let built = boundary::arguments(export, doc.as_bytes(), u64::MAX).map(|built| built.values);
    match boundary::function_name(doc.as_bytes()) {
        Ok(name) => assert_eq!(name, export.name, "{doc}"),
        Err(fault) => assert_eq!(Err(fault), built.clone().map(|_| ()), "{doc}"),
    }
    built
}

/// Whether `val` is what `json` reads as: a number by its text's value,
/// a float to its bits, a byte list as its bytes.
fn same(val: &Val, json: &Json) -> bool {
    let number = |json: &Json| match json {
        Json::Number(number) => Some(number.to_string()),
        _ => None,
    };
    let named = |json: &Json| match json.as_str() {
        Some("NaN") => Some(f64::NAN),
        Some("Infinity") => Some(f64::INFINITY),
        Some("-Infinity") => Some(f64::NEG_INFINITY),
        _ => None,
    };
    match (val, json) {
        (Val::Bool(value), Json::Bool(expected)) => value == expected,
        (Val::S8(value), _) => number(json) == Some(value.to_string()),
        (Val::U8(value), _) => number(json) == Some(value.to_string()),
        (Val::S16(value), _) => number(json) == Some(value.to_string()),
        (Val::U16(value), _) => number(json) == Some(value.to_string()),
        (Val::S32(value), _) => number(json) == Some(value.to_string()),
        (Val::U32(value), _) => number(json) == Some(value.to_string()),
        (Val::S64(value), _) => number(json) == Some(value.to_string()),
        (Val::U64(value), _) => number(json) == Some(value.to_string()),
        (Val::Float32(value), Json::Number(_)) => number(json)
            .and_then(|text| text.parse::<f32>().ok())
            .is_some_and(|expected| expected.to_bits() == value.to_bits()),
        (Val::Float32(value), _) => named(json).is_some_and(|expected| {
            (expected.is_nan() && value.is_nan()) || f64::from(*value) == expected
        }),
        (Val::Float64(value), Json::Number(_)) => number(json)
            .and_then(|text| text.parse::<f64>().ok())
            .is_some_and(|expected| expected.to_bits() == value.to_bits()),
        (Val::Float64(value), _) => named(json)
            .is_some_and(|expected| (expected.is_nan() && value.is_nan()) || *value == expected),
        (Val::Char(value), Json::String(expected)) => value.to_string() == *expected,
        (Val::String(value), Json::String(expected)) => value == expected,
        (Val::List(vals) | Val::Tuple(vals), Json::Array(expected)) => {
            vals.len() == expected.len() && vals.iter().zip(expected).all(|(v, j)| same(v, j))
        }
        (Val::Record(fields), Json::Object(expected)) => {
            fields.len() == expected.len()
                && fields
                    .iter()
                    .all(|(name, v)| expected.get(name).is_some_and(|j| same(v, j)))
        }
        (Val::Option(None), Json::Null) => true,
        (Val::Option(Some(payload)), _) => match **payload {
            Val::Option(_) => {
                json.as_object().is_some_and(|members| members.len() == 1)
                    && json.get("some").is_some_and(|j| same(payload, j))
            }
            _ => same(payload, json),
        },
        (Val::Variant(case, None) | Val::Enum(case), Json::String(expected)) => case == expected,
        (Val::Variant(case, Some(payload)), Json::Object(expected)) => {
            expected.len() == 1 && expected.get(case).is_some_and(|j| same(payload, j))
        }
        (Val::Result(Ok(None)), Json::String(expected)) => expected == "ok",
        (Val::Result(Err(None)), Json::String(expected)) => expected == "err",
        (Val::Result(Ok(Some(payload))), Json::Object(expected)) => {
            expected.len() == 1 && expected.get("ok").is_some_and(|j| same(payload, j))
        }
        (Val::Result(Err(Some(payload))), Json::Object(expected)) => {
            expected.len() == 1 && expected.get("err").is_some_and(|j| same(payload, j))
        }
        (Val::Flags(names), Json::Array(expected)) => {
            names.len() == expected.len()
                && names
                    .iter()
                    .zip(expected)
                    .all(|(n, j)| j.as_str() == Some(n))
        }
        _ => false,
    }
}

fn refusal_kind(case: &serde_json::Value) -> FaultKind {
    if case["missing"] == true {
        FaultKind::MissingArgument
    } else {
        FaultKind::Invalid
    }
}

#[test]
fn every_types_case_reads_writes_and_refuses_as_the_vector_says() {
    let cases = FIXTURES.vector["types"].as_array().expect("types");
    for (n, case) in cases.iter().enumerate() {
        let name = format!("t{n}");
        let wit = case["wit"].as_str().expect("wit");
        if case["schema"].is_null() {
            let fault = find(&FIXTURES.types, &name).expect_err(wit);
            assert_eq!(fault.kind, FaultKind::NoJsonForm, "{wit}: {fault:?}");
            assert_eq!(fault.path, "/v", "{wit}");
            assert!(fault.sentence.starts_with("args/v: "), "{wit}: {fault:?}");
            continue;
        }
        let export = export(&name);
        for accept in case["accept"].as_array().expect("accept") {
            let json = &accept["json"];
            let args = format!(r#"{{"v":{}}}"#, entry(accept));
            let vals = build(&export, &args).unwrap_or_else(|f| panic!("{wit} {args}: {f:?}"));
            assert_eq!(vals.len(), 1);
            let value = accept.get("value").unwrap_or(json);
            assert!(same(&vals[0], value), "{wit} {args}: {:?}", vals[0]);
            let out = written(&export, &vals, usize::MAX).expect("writes");
            let expected = accept.get("out").unwrap_or(json);
            let written = read_json(&out);
            // Numbers compare by their text: 1000.0 is not 1000 or 1e3.
            assert_eq!(&written, expected, "{wit} {args} wrote {out}");
        }
        for refuse in case["refuse"].as_array().expect("refuse") {
            let args = format!(r#"{{"v":{}}}"#, entry(refuse));
            let fault = build(&export, &args).expect_err(&args);
            let path = format!("/v{}", refuse["path"].as_str().expect("path"));
            assert_eq!(fault.kind, refusal_kind(refuse), "{wit} {args}: {fault:?}");
            assert_eq!(fault.path, path, "{wit} {args}: {fault:?}");
            assert!(
                fault.sentence.starts_with(&format!("args{path}: ")),
                "{wit} {args}: {fault:?}"
            );
            // Each is JSON, refused for its form, never as no JSON.
            assert!(
                !fault.sentence.contains("not JSON"),
                "{wit} {args}: {fault:?}"
            );
        }
    }
}

#[test]
fn a_result_is_written_in_declared_order_without_spaces() {
    let point = export("t16");
    let vals = build(&point, r#"{"v":{"label":"a\"b","x":-1}}"#).expect("builds");
    let out = written(&point, &vals, usize::MAX).expect("writes");
    assert_eq!(out, r#"{"x":-1,"label":"a\"b"}"#);
    let u64s = export("t8");
    let vals = build(&u64s, r#"{"v":18446744073709551615}"#).expect("builds");
    assert_eq!(
        written(&u64s, &vals, usize::MAX).as_deref(),
        Ok("18446744073709551615")
    );
    let f64s = export("t10");
    for (input, output) in [
        ("1e300", "1e300"),
        ("-0.0", "-0.0"),
        ("-0", "0.0"),
        ("2.5e-8", "2.5e-8"),
    ] {
        let vals = build(&f64s, &format!(r#"{{"v":{input}}}"#)).expect(input);
        assert_eq!(written(&f64s, &vals, usize::MAX).as_deref(), Ok(output));
    }
}

#[test]
fn every_schemas_case_accepts_and_refuses_its_arguments() {
    for case in FIXTURES.vector["schemas"].as_array().expect("schemas") {
        let function = case["function"].as_str().expect("function");
        let component = if function.starts_with("api#") {
            &FIXTURES.files
        } else {
            &FIXTURES.shapes
        };
        if case["schema"].is_null() {
            let fault = find(component, function).expect_err(function);
            assert_eq!(fault.kind, FaultKind::NoJsonForm, "{function}: {fault:?}");
            continue;
        }
        let export = find(component, function).expect(function);
        for accept in case["accept"].as_array().expect("accept") {
            let args = entry(accept);
            let vals = build(&export, &args).unwrap_or_else(|f| panic!("{function} {args}: {f:?}"));
            assert_eq!(vals.len(), export.ty.params().len(), "{function} {args}");
        }
        for refuse in case["refuse"].as_array().expect("refuse") {
            let args = entry(refuse);
            let fault = build(&export, &args).expect_err(&args);
            assert_eq!(
                fault.kind,
                refusal_kind(refuse),
                "{function} {args}: {fault:?}"
            );
            assert_eq!(
                fault.path,
                refuse["path"].as_str().expect("path"),
                "{function} {args}"
            );
        }
    }
}

#[test]
fn every_function_the_functions_documents_list_is_found_by_its_canonical_name() {
    let components = [&FIXTURES.files, &FIXTURES.shapes];
    for (case, component) in FIXTURES.vector["functions"]
        .as_array()
        .expect("functions")
        .iter()
        .zip(components)
    {
        for function in case["functions"].as_array().expect("functions") {
            let name = function["name"].as_str().expect("name");
            match (function["json"].as_bool(), find(component, name)) {
                (Some(true), Ok(export)) => assert_eq!(export.name, name),
                (Some(false), Err(fault)) => {
                    assert_eq!(fault.kind, FaultKind::NoJsonForm, "{name}")
                }
                (json, found) => panic!("{name}: json {json:?}, found {found:?}"),
            }
        }
    }
    let paint = find(&FIXTURES.shapes, "example:shapes/geometry@0.1.0#paint").expect_err("paint");
    assert_eq!(paint.path, "/on");
    // Only the exact name: Wasmtime's own lookup would answer 0.1.0 for
    // 0.1.1, a semver-compatible version.
    for name in [
        "example:shapes/geometry@0.1.1#area",
        "example:shapes/geometry#area",
        "geometry#area",
        "area",
        "notes",
        "recent",
        "#ready",
        "ready#",
        "notes#recent#",
        "",
    ] {
        let fault = find(&FIXTURES.shapes, name).expect_err(name);
        assert_eq!(fault.kind, FaultKind::UnknownFunction, "{name}");
    }
}

/// The run's host budget.
const BUDGET: u64 = 24 * 1024 * 1024;

#[test]
fn a_list_u8_argument_passes_at_its_threshold_and_one_byte_more_is_refused() {
    let bytes = export("t13");
    let overhead = call("t13", r#"{"v":""}"#).len() as u64;
    let n = list_u8_threshold(BUDGET, overhead);
    let doc = |n: u64| {
        call(
            "t13",
            &format!(
                r#"{{"v":"{}"}}"#,
                prima::b64::encode(&vec![7u8; n as usize])
            ),
        )
    };
    let vals = boundary::arguments(&bytes, doc(n).as_bytes(), BUDGET)
        .expect("passes at the threshold")
        .values;
    assert!(matches!(&vals[..], [Val::List(list)] if list.len() as u64 == n));
    let fault =
        boundary::arguments(&bytes, doc(n + 1).as_bytes(), BUDGET).expect_err("one byte more");
    assert_eq!(
        (fault.kind, fault.path.as_str()),
        (FaultKind::TooLarge, "/v"),
        "{fault:?}"
    );
    assert!(fault.sentence.starts_with("args/v: "), "{fault:?}");
    // The threshold is the rule's: what the call holds at its peak, its
    // text, its slot and elements built and copied, and its decode, is
    // within the budget, and one byte more is past it.
    let peak = |n: u64| held(overhead + n.div_ceil(3) * 4, VAL_BYTES * (n + 1), n);
    assert!(peak(n) <= BUDGET && peak(n + 1) > BUDGET);
    // About 98 bytes a byte, so about 250 KiB.
    assert_eq!(BUDGET / n, 98);
    assert_eq!(n / 1024, 249);
}

#[test]
fn a_list_of_numbers_passes_at_its_threshold_and_one_more_is_refused() {
    let numbers = export("numbers");
    let doc = |n: usize| {
        call(
            "numbers",
            &format!(r#"{{"v":[{}]}}"#, vec!["7"; n].join(",")),
        )
    };
    // At its peak the call holds its text, its parameter's slot and its
    // elements built and copied, and the scan's count of its one array.
    let overhead = doc(0).len() as u64;
    let peak = |n: u64| {
        held(
            overhead + (2 * n).saturating_sub(1),
            VAL_BYTES * (1 + n),
            COUNT_BYTES,
        )
    };
    let n = (BUDGET / 100..)
        .take_while(|&n| peak(n) <= BUDGET)
        .last()
        .expect("some fit");
    assert!(peak(n + 1) > BUDGET);
    let vals = boundary::arguments(&numbers, doc(n as usize).as_bytes(), BUDGET)
        .expect("passes at the threshold")
        .values;
    assert!(matches!(&vals[..], [Val::List(list)] if list.len() as u64 == n));
    let fault = boundary::arguments(&numbers, doc(n as usize + 1).as_bytes(), BUDGET)
        .expect_err("one more");
    assert_eq!(
        (fault.kind, fault.path.as_str()),
        (FaultKind::TooLarge, "/v"),
        "{fault:?}"
    );
    // About 98 bytes an element, its text among them: about 250,000.
    assert_eq!(n / 1000, 256);
}

#[test]
fn each_value_holds_what_the_rule_counts() {
    // The least limit that passes is `held` of the call's text, what its
    // values take built, and what it holds besides.
    let cases: &[(&str, &str, u64, u64)] = &[
        ("t12", r#""abc""#, VAL_BYTES + 3, 0),
        ("t14", r#"["a","bc"]"#, VAL_BYTES * 3 + 3, COUNT_BYTES),
        ("t15", r#"["ab",1]"#, VAL_BYTES * 3 + 2, COUNT_BYTES),
        (
            "t16",
            r#"{"x":1,"label":"a"}"#,
            VAL_BYTES + 2 * (STRING_BYTES + VAL_BYTES) + 6 + VAL_BYTES + 1,
            0,
        ),
        (
            "t16",
            r#"{"x":1}"#,
            VAL_BYTES + 2 * (STRING_BYTES + VAL_BYTES) + 6,
            0,
        ),
        ("t17", r#"{"circle":3}"#, VAL_BYTES * 2 + 6, 0),
        ("t17", r#""point""#, VAL_BYTES + 5, 0),
        ("t18", r#"{"err":"no"}"#, VAL_BYTES * 2 + 2, 0),
        ("t21", r#""green""#, VAL_BYTES + 5, 0),
        (
            "t22",
            r#"["read","exec"]"#,
            VAL_BYTES + 2 * STRING_BYTES + 8,
            COUNT_BYTES,
        ),
        ("t23", "5", VAL_BYTES * 2, 0),
        ("t24", r#"{"some":5}"#, VAL_BYTES * 3, 0),
        ("t13", r#""AAEC""#, VAL_BYTES * 4, 3),
    ];
    for &(function, json, built, temp) in cases {
        let export = export(function);
        let doc = call(function, &format!(r#"{{"v":{json}}}"#));
        let least = held(doc.len() as u64, built, temp);
        // What it is counted to hold built is the room the call reserves
        // while it lasts.
        assert_eq!(
            boundary::arguments(&export, doc.as_bytes(), least).map(|args| args.built),
            Ok(built),
            "{function} {json} passes at {least}"
        );
        let fault = boundary::arguments(&export, doc.as_bytes(), least - 1).expect_err(json);
        assert_eq!(fault.kind, FaultKind::TooLarge, "{function} {json}");
    }
}

#[test]
fn a_list_of_records_reserves_what_each_field_holds() {
    // The room a call reserves while it lasts is what its arguments hold
    // built: each record field its name's `String` beside its value's
    // slot, its name's text, and its option's payload box and what that
    // holds.
    let export = find(&FIXTURES.files, "api#edit").expect("api#edit");
    let edit = r#"{"action":"insert","start":2,"end":3,"content":"ab"}"#;
    let names = ["action", "start", "end", "content"].concat().len() as u64;
    let element = VAL_BYTES + 4 * (STRING_BYTES + VAL_BYTES) + names + 4 * VAL_BYTES + 6 + 2;
    for n in [1, 1_000] {
        let edits = vec![edit; n].join(",");
        let doc = call(
            "api#edit",
            &format!(r#"{{"path":"a.txt","edits":[{edits}]}}"#),
        );
        let built = 2 * VAL_BYTES + 5 + n as u64 * element;
        assert_eq!(
            boundary::arguments(&export, doc.as_bytes(), u64::MAX).map(|args| args.built),
            Ok(built),
            "{n} edits"
        );
    }
}

#[test]
fn a_result_passes_at_its_room_and_is_refused_one_byte_short() {
    let bytes = export("t13");
    let vals = vec![Val::List((0..300u16).map(|b| Val::U8(b as u8)).collect())];
    let text = written(&bytes, &vals, usize::MAX).expect("writes");
    assert_eq!(text.len(), 402);
    assert_eq!(written(&bytes, &vals, 402).as_deref(), Ok(text.as_str()));
    let fault = written(&bytes, &vals, 401).expect_err("one byte short");
    assert_eq!((fault.kind, fault.path.as_str()), (FaultKind::TooLarge, ""));
    // A fault deeper in the result is at its path.
    let names = export("t14");
    let vals = vec![Val::List(vec![
        Val::String("a".into()),
        Val::String("bcd".into()),
    ])];
    let fault = written(&names, &vals, 8).expect_err("short");
    assert_eq!(
        (fault.kind, fault.path.as_str()),
        (FaultKind::TooLarge, "/1")
    );
    assert_eq!(written(&names, &vals, 11).as_deref(), Ok(r#"["a","bcd"]"#));
    // No result is null.
    let reset = find(&FIXTURES.shapes, "example:shapes/geometry@0.1.0#reset").expect("reset");
    assert_eq!(written(&reset, &[], 4).as_deref(), Ok("null"));
    assert_eq!(
        written(&reset, &[], 3).map_err(|f| f.kind),
        Err(FaultKind::TooLarge)
    );
    // A value not of the result's type is refused, never written.
    let fault = written(&names, &[Val::U8(1)], usize::MAX).expect_err("mismatch");
    assert_eq!(fault.kind, FaultKind::Invalid);
}

#[test]
fn the_call_document_is_its_members_each_once() {
    let bool_ = export("t0");
    let refused = [
        r#"{"args":{"v":true}}"#,
        r#"{"function":"t0"}"#,
        r#"{"function":"t0","args":{"v":true},"x":1}"#,
        r#"{"function":"t0","function":"t0","args":{"v":true}}"#,
        r#"{"function":"t0","args":{"v":true},"args":{"v":true}}"#,
        r#"{"function":"t0","args":{"v":true},"defaults":{},"defaults":{}}"#,
        r#"{"function":"t0","args":{"v":true},"defaults":[]}"#,
        r#"{"function":"t0","args":{"v":true},"defaults":null}"#,
        r#"{"function":1,"args":{"v":true}}"#,
        r#"{"function":null,"args":{"v":true}}"#,
        r#"{"function":"t0","args":[]}"#,
        r#"{"function":"t0","args":null}"#,
        r#"{"function":"t0","args":1.5}"#,
        r#"{"function":"t0","args":"v"}"#,
        r#"[]"#,
        r#"1.5"#,
        r#"null"#,
        r#"{"function":"t0","args":{"v":true}} {}"#,
        r#"{"function":"t0","args":{"v":true}"#,
        "{\"function\":\"t0\",\"args\":{\"v\":true,\"\u{1}\":1}}",
    ];
    for doc in refused {
        let fault = boundary::arguments(&bool_, doc.as_bytes(), u64::MAX).expect_err(doc);
        assert_eq!(fault.kind, FaultKind::Invalid, "{doc}: {fault:?}");
        assert_eq!(fault.path, "", "{doc}: {fault:?}");
        let named = boundary::function_name(doc.as_bytes()).expect_err(doc);
        assert_eq!(named.kind, FaultKind::Invalid, "{doc}: {named:?}");
    }
    // Either order.
    let doc = r#"{"args":{"v":false},"function":"t0"}"#;
    assert_eq!(boundary::function_name(doc.as_bytes()).as_deref(), Ok("t0"));
    let vals = boundary::arguments(&bool_, doc.as_bytes(), u64::MAX)
        .expect("builds")
        .values;
    assert!(matches!(vals[..], [Val::Bool(false)]));
    // The arrays of the defaults are none of an argument's, whichever comes
    // first.
    let (args, defaults) = (
        r#""args":{"v":["a","b","c"]}"#,
        r#""defaults":{"n":[[1],[2,3]]}"#,
    );
    for [first, last] in [[args, defaults], [defaults, args]] {
        let doc = format!(r#"{{{first},"function":"t14",{last}}}"#);
        let built = boundary::arguments(&export("t14"), doc.as_bytes(), u64::MAX).expect(&doc);
        let Val::List(items) = &built.values[0] else {
            panic!("a list: {built:?}")
        };
        assert_eq!((items.len(), items.capacity()), (3, 3), "{doc}");
    }
    // A member named as the parser names a number is a member like any
    // other: the call's function reads, and the member is no parameter.
    let doc = r#"{"function":"t0","args":{"$serde_json::private::Number":"1"}}"#;
    assert_eq!(boundary::function_name(doc.as_bytes()).as_deref(), Ok("t0"));
    let fault = boundary::arguments(&bool_, doc.as_bytes(), u64::MAX).expect_err(doc);
    assert_eq!(
        (fault.kind, fault.path.as_str()),
        (FaultKind::Invalid, "/$serde_json::private::Number"),
        "{fault:?}"
    );
}

#[test]
fn a_call_nested_past_the_depth_is_refused_before_it_is_read() {
    let names = export("t14");
    // The call and args objects are two levels.
    let nested = |levels: usize| {
        call(
            "t14",
            &format!(r#"{{"v":{}{}}}"#, "[".repeat(levels), "]".repeat(levels)),
        )
    };
    let within = nested(MAX_DEPTH - 2);
    assert_eq!(
        boundary::function_name(within.as_bytes()).as_deref(),
        Ok("t14")
    );
    let fault =
        boundary::arguments(&names, within.as_bytes(), u64::MAX).expect_err("a list of strings");
    assert_eq!(
        (fault.kind, fault.path.as_str()),
        (FaultKind::Invalid, "/v/0")
    );
    let past = nested(MAX_DEPTH - 1);
    for fault in [
        boundary::function_name(past.as_bytes()).expect_err("too deep"),
        boundary::arguments(&names, past.as_bytes(), u64::MAX).expect_err("too deep"),
    ] {
        assert_eq!(
            (fault.kind, fault.path.as_str()),
            (FaultKind::Invalid, ""),
            "{fault:?}"
        );
        assert!(fault.sentence.contains(&MAX_DEPTH.to_string()), "{fault:?}");
    }
}

#[test]
fn a_number_is_read_from_its_text() {
    let cases: &[(&str, &str, Val)] = &[
        ("t8", "18446744073709551615", Val::U64(u64::MAX)),
        ("t4", "-9223372036854775808", Val::S64(i64::MIN)),
        ("t4", "9007199254740993", Val::S64(9_007_199_254_740_993)),
        ("t5", "-0", Val::U8(0)),
        ("t10", "-0", Val::Float64(0.0)),
        ("t10", "-0.0", Val::Float64(-0.0)),
        ("t10", "-0e0", Val::Float64(-0.0)),
        ("t10", "1E3", Val::Float64(1000.0)),
        ("t10", "1e-400", Val::Float64(0.0)),
        ("t9", "3.4028235e38", Val::Float32(f32::MAX)),
        ("t9", "1e-50", Val::Float32(0.0)),
    ];
    for (function, json, expected) in cases {
        let vals = build(&export(function), &format!(r#"{{"v":{json}}}"#)).expect(json);
        let bits = |val: &Val| match val {
            Val::Float64(v) => Some(v.to_bits()),
            Val::Float32(v) => Some(u64::from(v.to_bits())),
            _ => None,
        };
        match bits(expected) {
            Some(expected_bits) => assert_eq!(bits(&vals[0]), Some(expected_bits), "{json}"),
            None => assert_eq!(&vals[0], expected, "{json}"),
        }
    }
    // A finite number past the type's range is no number of it: an
    // infinity is written by name.
    for (function, json) in [
        ("t10", "1e400"),
        ("t9", "3.5e38"),
        ("t8", "1e3"),
        ("t3", "2.0"),
    ] {
        let fault = build(&export(function), &format!(r#"{{"v":{json}}}"#)).expect_err(json);
        assert_eq!(
            (fault.kind, fault.path.as_str()),
            (FaultKind::Invalid, "/v"),
            "{json}"
        );
    }
    // An object with the parser's number marker is no number.
    for function in ["t10", "t9", "t23"] {
        let fault = build(
            &export(function),
            r#"{"v":{"$serde_json::private::Number":"1.5"}}"#,
        )
        .expect_err("marker");
        assert_eq!(
            (fault.kind, fault.path.as_str()),
            (FaultKind::Invalid, "/v"),
            "{fault:?}"
        );
    }
}

#[test]
fn a_sentence_names_the_place_and_never_the_value() {
    let fault = build(&export("t7"), r#"{"v":"hunter2-secret"}"#).expect_err("a string for a u32");
    assert_eq!(
        fault.sentence,
        "args/v: a u32 is an integer from 0 to 4294967295"
    );
    let fault = build(&export("t16"), r#"{"v":{"x":"hunter2-secret"}}"#).expect_err("x");
    assert_eq!(
        fault.sentence,
        "args/v/x: an s32 is an integer from -2147483648 to 2147483647"
    );
    let fault = build(&export("t5"), r#"{"v":1.0}"#).expect_err("a fraction");
    assert_eq!(
        fault.sentence,
        "args/v: a u8 is an integer from 0 to 255, written without a fraction or an exponent"
    );
    let fault = build(&export("t15"), r#"{"v":["a",1,2]}"#).expect_err("too long");
    assert_eq!(
        fault.sentence,
        "args/v: a tuple of 2 is an array of exactly 2 elements"
    );
    let fault = build(&export("t11"), r#"{"v":"hunter2-secret"}"#).expect_err("a char");
    assert!(!fault.sentence.contains("hunter2"), "{fault:?}");
    // A member's name is part of the path, escaped as RFC 6901 says.
    let fault = build(&export("t16"), r#"{"v":{"x":1,"a/b~c":2}}"#).expect_err("unknown");
    assert_eq!(fault.path, "/v/a~1b~0c");
    let unknown = find(&FIXTURES.types, "t99").expect_err("t99");
    assert_eq!(
        (unknown.kind, unknown.path.as_str()),
        (FaultKind::UnknownFunction, "")
    );
}

#[test]
fn the_deepest_type_builds_and_writes_on_a_test_threads_stack() {
    // A list nested 95 deep, the deepest wasm-tools admits, read and
    // written on the test thread's default 2 MiB stack: the seed recurses
    // as deep as the type, never as deep as the call.
    let deep = export("deep");
    let json = format!("{}7{}", "[".repeat(95), "]".repeat(95));
    let vals = build(&deep, &format!(r#"{{"v":{json}}}"#)).expect("builds");
    assert_eq!(
        written(&deep, &vals, usize::MAX).as_deref(),
        Ok(json.as_str())
    );
    let fault = build(
        &deep,
        &format!(r#"{{"v":{}"7"{}}}"#, "[".repeat(95), "]".repeat(95)),
    )
    .expect_err("a string for a u32");
    assert_eq!(fault.path, format!("/v{}", "/0".repeat(95)));
}

#[test]
fn no_call_text_panics() {
    // Every vector document, each byte flipped, dropped or doubled, and
    // cut short, read as the runner reads a call: whatever is refused is
    // refused with a fault, and whatever is built is written back.
    let mut docs = Vec::new();
    for (n, case) in FIXTURES.vector["types"]
        .as_array()
        .expect("types")
        .iter()
        .enumerate()
    {
        for value in ["accept", "refuse"]
            .iter()
            .flat_map(|k| case[*k].as_array().into_iter().flatten())
        {
            docs.push(call(
                &format!("t{n}"),
                &format!(r#"{{"v":{}}}"#, entry(value)),
            ));
        }
    }
    let specials = [
        b'"', b'\\', b'[', b']', b'{', b'}', b',', b':', b'0', b'-', b'.', b'e', 0x01, 0xff,
    ];
    let mut checked = 0;
    for doc in &docs {
        let bytes = doc.as_bytes();
        let mut variants: Vec<Vec<u8>> = Vec::new();
        for at in 0..bytes.len() {
            variants.push([&bytes[..at], &bytes[at + 1..]].concat());
            variants.push([&bytes[..at], &bytes[at..=at], &bytes[at..]].concat());
            variants.push(bytes[..at].to_vec());
            for &special in &specials {
                let mut changed = bytes.to_vec();
                changed[at] = special;
                variants.push(changed);
            }
        }
        for variant in variants {
            if let Ok(name) = boundary::function_name(&variant)
                && let Ok(export) = find(&FIXTURES.types, &name)
                && let Ok(boundary::Arguments { values: vals, .. }) =
                    boundary::arguments(&export, &variant, 1 << 20)
                && export.ty.params().len() == 1
                && export.ty.results().len() == 1
            {
                written(&export, &vals, 1 << 20).expect("what is built is written");
            }
            checked += 1;
        }
    }
    assert!(checked > 10_000, "{checked}");
}
