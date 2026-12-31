// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The engine and what it reads, held to the vector files Prima's tests
//! read: the refused features and their sentences
//! (`reagent_features.json`), the authority an assignment carries
//! (`authority_wire.json`), and the validator's version beside the one
//! Prima's admission runs (`scripts/wasm-tools.sh`); and the probe that
//! reads a run's WASI context, run in one that holds what a run's lacks.

use std::collections::BTreeSet;

use prima::digest::Digest;
use prima::locus::authority::{Authority, Limits};
use serde_json::Value;
use wasmtime::wasmparser::WasmFeatures;

use crate::support;
use cyfr_runner::engine::{self, Unadmitted};

fn cases<'a>(section: &'a Value, name: &str) -> &'a Vec<Value> {
    let cases = section
        .as_array()
        .unwrap_or_else(|| panic!("the vectors have no section {name}"));
    assert!(!cases.is_empty(), "the vectors' section {name} is empty");
    cases
}

fn text(value: &Value) -> &str {
    value
        .as_str()
        .unwrap_or_else(|| panic!("not text: {value}"))
}

fn case_bytes(case: &Value) -> Vec<u8> {
    match (case.get("path"), case.get("hex")) {
        (Some(path), None) => support::bytes(text(path)),
        (None, Some(hex)) => {
            let hex = text(hex);
            (0..hex.len())
                .step_by(2)
                .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).expect("hex"))
                .collect()
        }
        _ => panic!("a case names a path or hex bytes: {case}"),
    }
}

#[test]
fn the_refused_features_are_the_vectors() {
    let v = support::fixture("reagent_features.json");
    let refused: Vec<&str> = engine::REFUSED.iter().map(|(name, _)| *name).collect();
    let expected: Vec<&str> = cases(&v["refused"], "refused").iter().map(text).collect();
    assert_eq!(refused, expected);
    let families: BTreeSet<&str> = v["families"]
        .as_object()
        .expect("families")
        .values()
        .flat_map(|family| family.as_array().expect("a family").iter().map(text))
        .collect();
    assert_eq!(families, refused.iter().copied().collect());
}

#[test]
fn every_reagent_is_classified_as_prima_classifies_it_in_prima_s_sentence() {
    let v = support::fixture("reagent_features.json");
    let sentence = |name: &str, digest: Digest| {
        text(&v["sentences"][name]).replace("{digest}", &digest.to_string())
    };
    for case in cases(&v["cases"], "cases") {
        let why = text(&case["why"]);
        let bytes = case_bytes(case);
        let digest = Digest::of(&bytes);
        let classified = engine::classify(&bytes);
        match text(&case["outcome"]) {
            "admitted" => assert_eq!(classified, Ok(()), "{why}"),
            "reagent_feature_refused" => {
                assert_eq!(classified, Err(Unadmitted::FeatureRefused), "{why}");
                assert_eq!(
                    engine::unadmitted(Unadmitted::FeatureRefused, digest),
                    sentence("reagent_feature_refused", digest),
                    "{why}"
                );
            }
            "reagent_invalid" => {
                assert_eq!(classified, Err(Unadmitted::Invalid), "{why}");
                assert_eq!(
                    engine::unadmitted(Unadmitted::Invalid, digest),
                    sentence("reagent_invalid", digest),
                    "{why}"
                );
            }
            other => panic!("no outcome {other}"),
        }
    }
}

#[test]
fn the_validator_the_crate_runs_is_the_one_prima_admits_with() {
    // wasm-tools 1.N is built on wasmparser 0.N: the wasmparser the engine is
    // built with, which Cargo.lock names beside it, and the wasm-tools that
    // makes the test programs (scripts/wasm-tools.sh) answer alike only at the
    // same N. Compendium's admission has the engine's own.
    let lock = String::from_utf8(support::bytes("Cargo.lock")).expect("text");
    let versions = |name: &str| -> Vec<(&str, &str)> {
        lock.split("[[package]]")
            .filter(|package| package.contains(&format!("\nname = \"{name}\"\n")))
            .map(|package| {
                let version = package
                    .lines()
                    .find_map(|line| line.strip_prefix("version = \""))
                    .unwrap_or_else(|| panic!("no version of {name} in the lock"));
                (package, version.trim_end_matches('"'))
            })
            .collect()
    };
    // A package's dependency has its version beside its name where the lock
    // holds more than one of it, and its name alone where it holds one.
    let built_with = |name: &str| {
        let [(package, _)] = versions(name)[..] else {
            panic!("not one {name} in the lock");
        };
        let named = package
            .lines()
            .find_map(|line| line.trim().strip_prefix("\"wasmparser"))
            .unwrap_or_else(|| panic!("no wasmparser under {name} in the lock"))
            .trim_end_matches("\",")
            .trim_start();
        match versions("wasmparser")[..] {
            [(_, only)] if named.is_empty() => only.to_owned(),
            _ => named.to_owned(),
        }
    };
    let wasmparser = built_with("wasmtime");
    assert_eq!(built_with("compendium"), wasmparser);
    let script = String::from_utf8(support::bytes("scripts/wasm-tools.sh")).expect("text");
    let pinned = script
        .lines()
        .find_map(|line| line.strip_prefix("VERSION="))
        .expect("the pinned version");
    let minor = |version: &str| version.split('.').nth(1).expect("a minor").to_owned();
    assert_eq!(wasmparser.split('.').next(), Some("0"));
    assert_eq!(
        minor(&wasmparser),
        minor(pinned),
        "wasmparser {wasmparser}, wasm-tools {pinned}"
    );
}

/// A vector's value as an assignment carries it.
fn document(value: &Value) -> prima::json::Value {
    prima::json::read(value.to_string().as_bytes()).expect("a document")
}

#[test]
fn every_authority_reads_as_prima_reads_it() {
    let v = support::fixture("authority_wire.json");
    for case in cases(&v["read"], "read") {
        let why = text(&case["why"]);
        let read = Authority::read(&document(&case["authority"]))
            .unwrap_or_else(|refused| panic!("{why}: {refused:?}"));
        let limits = &case["limits"];
        let expected = Limits {
            timeout: text(&limits["timeout"]).to_owned(),
            max_memory_bytes: limits["max_memory_bytes"].as_u64().expect("a count"),
            max_request_size: limits["max_request_size"].as_u64().expect("a count"),
            max_response_size: limits["max_response_size"].as_u64().expect("a count"),
            max_concurrent_tasks: limits["max_concurrent_tasks"].as_u64().expect("a count"),
            rate_requests: limits["rate_limit"]["requests"].as_u64().expect("a count"),
            rate_window: text(&limits["rate_limit"]["window"]).to_owned(),
        };
        assert_eq!(read.limits, expected, "{why}");
    }
    for case in cases(&v["refused"], "refused") {
        let why = text(&case["why"]);
        let read = Authority::read(&document(&case["authority"]));
        assert!(read.is_err(), "{why}: {read:?}");
    }
}

#[test]
fn the_engine_turns_on_what_the_classifier_admits_and_nothing_else() {
    // The classifier, and Compendium's admission before it, admit the
    // validator's defaults less the refused features. The engine starts from
    // defaults of Wasmtime's own, which a release may add to: what is on in it
    // once it is configured is that same set, so neither takes a reagent the
    // other refuses, and a feature new to either fails here until it is
    // decided on.
    let engine = wasmtime::Engine::new(&engine::config()).expect("the engine");
    let named = |features: WasmFeatures| -> Vec<&str> {
        features.iter_names().map(|(name, _)| name).collect()
    };
    let refused = engine::REFUSED
        .iter()
        .fold(WasmFeatures::empty(), |all, (_, feature)| all | *feature);
    assert_eq!(
        named(engine.get_wasm_features()),
        named(WasmFeatures::default() - refused)
    );
}

#[test]
fn epochs_alone_interrupt_a_guest() {
    let engine = wasmtime::Engine::new(&engine::config()).expect("the engine");
    assert!(engine.get_epoch_interruption());
    assert!(!engine.get_mmu_interruption());
    assert!(!engine.get_consume_fuel());
}

#[test]
fn the_engine_itself_refuses_every_refused_feature() {
    // Each refused feature's guest, compiled straight into the engine the
    // runner configures, with no classifier before it: the configuration,
    // not the classifier, is what refuses it.
    let v = support::fixture("reagent_features.json");
    let engine = wasmtime::Engine::new(&engine::config()).expect("the engine");
    let mut refused: Vec<String> = Vec::new();
    for case in cases(&v["cases"], "cases") {
        let Some(feature) = case.get("feature") else {
            continue;
        };
        let compiled = wasmtime::component::Component::new(&engine, case_bytes(case));
        assert!(
            compiled.is_err(),
            "the engine compiled the {feature} guest {}",
            case["path"]
        );
        // A feature may have more than one guest, each after the last.
        if refused.last().map(String::as_str) != Some(text(feature)) {
            refused.push(text(feature).to_owned());
        }
    }
    let every: Vec<String> = engine::REFUSED
        .iter()
        .map(|(name, _)| (*name).to_owned())
        .collect();
    assert_eq!(refused, every);
}

#[test]
fn the_engine_admits_a_reagent_built_for_the_one_world_whose_imports_are_async() {
    // The probe, built by plain Cargo with wit-bindgen's async: it needs
    // the component model's base async, which the engine admits, and
    // imports only CYFR's interfaces and WASI 0.2.
    let bytes = support::bytes(support::PROBE);
    assert_eq!(engine::classify(&bytes), Ok(()));
    let engine = wasmtime::Engine::new(&engine::config()).expect("the engine");
    wasmtime::component::Component::new(&engine, &bytes).expect("a compile");
}

#[tokio::test(start_paused = true)]
async fn a_kept_compile_leaves_when_its_time_passes_with_no_lookup() {
    let engine = engine::Engine::new().expect("the engine");
    let bytes = support::bytes("tests/wasm/echo.wasm");
    let digest = Digest::of(&bytes);
    engine.compile(digest, bytes).await.expect("a compile");
    assert!(engine.kept(digest).is_some());
    // What the engine holds is read without a lookup, which could evict.
    tokio::time::advance(engine::KEPT_FOR - std::time::Duration::from_secs(1)).await;
    tokio::task::yield_now().await;
    assert_eq!(engine.kept_count(), 1, "kept for its 15 minutes");
    // Nothing looks it up in between: its own timer removes it.
    tokio::time::advance(std::time::Duration::from_secs(2)).await;
    tokio::task::yield_now().await;
    assert_eq!(
        engine.kept_count(),
        0,
        "gone once they pass, with no lookup"
    );
    assert!(engine.kept(digest).is_none());
}

/// A store's data of this test's own: the WASI context it is handed.
struct Context {
    wasi: wasmtime_wasi::WasiCtx,
    table: wasmtime::component::ResourceTable,
}

impl wasmtime_wasi::WasiView for Context {
    fn ctx(&mut self) -> wasmtime_wasi::WasiCtxView<'_> {
        wasmtime_wasi::WasiCtxView {
            ctx: &mut self.wasi,
            table: &mut self.table,
        }
    }
}

#[tokio::test]
async fn the_cli_probe_reads_and_writes_what_its_context_holds() {
    // A run answers the probe that it read nothing, wrote nowhere and has
    // no arguments or environment (process.rs's
    // a_guest_reads_no_input_arguments_or_environment_and_its_writes_reach_no_channel_or_log).
    // Handed a context that holds each, the same probe reads and writes
    // them: those answers are its run's context, not the probe's.
    use wasmtime_wasi::p2::pipe::{MemoryInputPipe, MemoryOutputPipe};
    let engine = wasmtime::Engine::new(&engine::config()).expect("the engine");
    let mut linker = wasmtime::component::Linker::new(&engine);
    wasmtime_wasi::p2::add_to_linker_async(&mut linker).expect("WASI");
    let (stdout, stderr) = (MemoryOutputPipe::new(4096), MemoryOutputPipe::new(4096));
    let wasi = wasmtime_wasi::WasiCtxBuilder::new()
        .stdin(MemoryInputPipe::new("piped"))
        .stdout(stdout.clone())
        .stderr(stderr.clone())
        .args(&["probe", "--flag"])
        .env("PROBE", "set")
        .build();
    let mut store = wasmtime::Store::new(
        &engine,
        Context {
            wasi,
            table: wasmtime::component::ResourceTable::new(),
        },
    );
    // No epoch ticks here: one tick away is never reached.
    store.set_epoch_deadline(1);
    let bytes = support::bytes(&format!("{}/cli_probe.wasm", support::HOSTILE));
    let component = wasmtime::component::Component::new(&engine, bytes).expect("a compile");
    let instance = linker
        .instantiate_async(&mut store, &component)
        .await
        .expect("an instance");
    let compute = instance
        .get_typed_func::<(&str,), (String,)>(&mut store, "compute")
        .expect("its compute");
    let (output,) = compute
        .call_async(&mut store, (r#"{"written":true}"#,))
        .await
        .expect("an answer");
    assert_eq!(
        serde_json::from_str::<Value>(&output).expect("JSON"),
        serde_json::json!({"stdin": 5, "stdout": "ok", "stderr": "ok", "args": 2, "env": 1})
    );
    assert_eq!(&stdout.contents()[..], b"{\"written\":true}\n");
    assert_eq!(&stderr.contents()[..], b"{\"written\":true}\n");
}
