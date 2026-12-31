// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `src/gen/catalog.rs` is what `contracts/catalog/` says, by a reading of it
//! that is not the generator's. After a change there, `contracts-gen write`
//! writes it anew, from the root.

use std::path::{Path, PathBuf};

use prima::json::{Value, read};
use prima::op::{Lane, Replay};
use prism_host::catalog::{Catalog, Operation, Stream};
use prism_host::catalog_digest;

fn contracts(name: &str) -> PathBuf {
    let here = Path::new(env!("CARGO_MANIFEST_DIR"));
    here.join("../../../contracts").join(name)
}

fn families() -> Vec<(String, Value)> {
    let files = std::fs::read_dir(contracts("catalog")).unwrap();
    let family = |path: PathBuf| {
        let name = path.file_stem().unwrap().to_str().unwrap().to_owned();
        let text = std::fs::read_to_string(&path).unwrap();
        let yaml: serde_json::Value = serde_yaml_ng::from_str(&text).unwrap();
        (name, read(yaml.to_string().as_bytes()).unwrap())
    };
    files.map(|file| family(file.unwrap().path())).collect()
}

/// What each family declares under `part`, by its name, and whether it is on
/// the plane a client uses.
fn declared<'a>(families: &'a [(String, Value)], part: &str) -> Vec<(&'a str, &'a Value, bool)> {
    let is_external = |it: &Value| {
        let planes = it.get("planes").and_then(Value::as_list).unwrap();
        planes
            .iter()
            .any(|plane| plane.as_text() == Some("external"))
    };
    families
        .iter()
        .filter_map(|(_, family)| family.get(part)?.as_object())
        .flat_map(|members| members.iter())
        .map(|(name, it)| (name, it, is_external(it)))
        .collect()
}

fn is_kernels(it: &Value) -> bool {
    it.get("kernel_only")
        .is_some_and(|only| only.as_bool().unwrap())
}

#[test]
fn the_digest_is_the_catalogs() {
    let schema = std::fs::read(contracts("schema/catalog.schema.json")).unwrap();
    let families = families();
    let named: Vec<_> = families
        .iter()
        .map(|(name, family)| (&**name, family.clone()))
        .collect();
    let digest = catalog_digest::digest(&named, &read(&schema).unwrap()).unwrap();
    assert!(
        Catalog::GENERATED.agrees(Some(digest)),
        "the host is not of this catalog, {digest}: run `cargo run -p contracts-gen -- write`"
    );
}

#[test]
fn an_operation_is_as_the_catalog_says_or_is_none() {
    let families = families();
    let mut external = 0;
    for (name, it, is_external) in declared(&families, "operations") {
        let held = Catalog::GENERATED.operation(name);
        if !is_external {
            assert_eq!(held, None, "{name} is on no plane of a client's");
            continue;
        }
        external += 1;
        let held = held.unwrap_or_else(|| panic!("{name} is not there"));
        let replay = match it.get("replay").and_then(Value::as_text).unwrap() {
            "safe" => Replay::Safe,
            "keyed" => Replay::Keyed,
            "never" => Replay::Never,
            other => panic!("{name} is replayed {other}"),
        };
        let http = match it.get("door").map(|door| door.as_text().unwrap()) {
            None | Some("sync") => false,
            Some("http") => true,
            Some(other) => panic!("{name} goes by {other}"),
        };
        let says = Operation {
            name: held.name,
            reads: it.get("effect").and_then(Value::as_text) == Some("read"),
            kernel_only: is_kernels(it),
            http,
            replay,
            signed: it.get("fresh").is_some(),
        };
        assert_eq!((held.name, *held), (name, says));
    }
    // Each has one entry, so as many as there are is no other.
    assert_eq!(Catalog::GENERATED.operations().len(), external);
}

#[test]
fn a_stream_is_as_the_catalog_says_or_is_none() {
    let families = families();
    let mut external = 0;
    for (name, it, is_external) in declared(&families, "streams") {
        let held = Catalog::GENERATED.stream(name);
        if !is_external {
            assert_eq!(held, None, "{name} is on no plane of a client's");
            continue;
        }
        external += 1;
        let held = held.unwrap_or_else(|| panic!("{name} is not there"));
        let lane = match it.get("lane").and_then(Value::as_text).unwrap() {
            "system" => Lane::System,
            "interactive" => Lane::Interactive,
            "bulk" => Lane::Bulk,
            other => panic!("{name} is of the lane {other}"),
        };
        let says = Stream {
            name: held.name,
            kernel_only: is_kernels(it),
            lane,
        };
        assert_eq!((held.name, *held), (name, says));
    }
    assert_eq!(Catalog::GENERATED.streams().len(), external);
}

#[test]
fn a_host_calls_what_only_a_host_may() {
    let catalog = Catalog::GENERATED;
    for name in [
        "system.settle",
        "vault.intake",
        "vault.put",
        "vault.authorize",
    ] {
        assert!(catalog.operation(name).unwrap().kernel_only, "{name}");
    }
    assert!(catalog.stream("system.cards").unwrap().kernel_only);
    assert!(!catalog.operation("message.send").unwrap().kernel_only);
    assert!(catalog.operation("message.nothing").is_none());
}

#[test]
fn a_canvas_is_read_over_the_socket_and_its_assets_over_http() {
    let catalog = Catalog::GENERATED;
    let door = |name: &str| catalog.operation(name).unwrap().http;
    assert!(door("canvas.asset"));
    assert!(!door("canvas.read") && !door("canvas.apply"));
    let lane = |name: &str| catalog.stream(name).unwrap().lane;
    assert_eq!(lane("canvas.changes"), Lane::Interactive);
    assert_eq!(lane("canvas.presence"), Lane::Bulk);
}
