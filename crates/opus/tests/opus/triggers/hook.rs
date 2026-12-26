// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A reagent that takes a webhook's delivery, `r:local.hook:1.0.0`: a
//! component that exports what its WIT says, and does nothing.

use std::path::Path;

use compendium::Shipped;
use prima::EntryRef;
use wit_component::{ComponentEncoder, StringEncoding, dummy_module, embed_component_metadata};
use wit_parser::{LiftLowerAbi, ManglingAndAbi, Resolve};

use super::super::support::Home;

const WIT: &str = "package local:hook;

interface api {
    use cyfr:host/types@1.0.0.{webhook-request};
    push: func(webhook: webhook-request, branch: string) -> string;
    pushes: func(webhook: string) -> string;
}

world hook {
    export api;
}
";

/// Its manifest, and one that says as much as a manifest may of what its runs
/// reach and need.
pub const LEAST: &str = r#"{"name":"hook","publisher":"local","version":"1.0.0"}"#;

pub fn most() -> String {
    let label = |n: usize| format!("{}.{n:02}", vec!["d".repeat(61); 4].join("."));
    let domains: Vec<String> = (0..64).map(label).collect();
    let need = serde_json::json!({ "type": "api_key", "reason": "It asks." });
    let needs = (0..16).map(|n| (format!("{}-{n:02}", "n".repeat(29)), need.clone()));
    let manifest = serde_json::json!({
        "name": "hook",
        "publisher": "local",
        "version": "1.0.0",
        "caps": { "egress": {
            "domains": domains,
            "methods": ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"],
            "schemes": ["https", "http"],
        } },
        "needs": needs.collect::<serde_json::Map<_, _>>(),
    });
    manifest.to_string()
}

/// Stores it in the athanor of the home's first person, with `manifest`.
pub async fn held(home: &Home, manifest: &str) {
    static MADE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let nth = MADE.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let name = format!("cyfr-hook-{}-{nth}", std::process::id());
    let root = std::env::temp_dir().join(name);
    let version = root.join("entries/local/r/hook/1.0.0");
    let host = version.join("wit/deps/cyfr-host");
    std::fs::create_dir_all(&host).unwrap();
    std::fs::write(version.join("cyfr-manifest.json"), manifest).unwrap();
    std::fs::write(version.join("wit/world.wit"), WIT).unwrap();
    let ours = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../wit/host.wit");
    std::fs::copy(ours, host.join("host.wit")).unwrap();

    let mut resolve = Resolve::default();
    let (package, _) = resolve.push_dir(version.join("wit")).unwrap();
    let world = resolve.select_world(&[package], Some("hook")).unwrap();
    let mangling = ManglingAndAbi::Legacy(LiftLowerAbi::Sync);
    let mut module = dummy_module(&resolve, world, mangling);
    embed_component_metadata(&mut module, &resolve, world, StringEncoding::UTF8, false).unwrap();
    let mut encoder = ComponentEncoder::default();
    encoder.module(&module).unwrap().validate(true);
    std::fs::write(version.join("reagent.wasm"), encoder.encode().unwrap()).unwrap();

    let entry = EntryRef::parse("r:local.hook:1.0.0").unwrap();
    let shipped = [Shipped::read(&root, &entry).unwrap()];
    std::fs::remove_dir_all(&root).unwrap();
    let filled = compendium::testkit::fill(&home.compendium, home.athanor, &shipped);
    filled.await.unwrap();
}
