// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A reagent that takes a webhook's delivery, `r:local.hook:1.0.0`. One of its
//! functions answers what is no JSON.

use super::super::support::Home;

pub const WIT: &str = "package local:hook;

interface api {
    use cyfr:host/types@1.0.0.{webhook-request};
    resource held;
    push: func(webhook: webhook-request, branch: string) -> string;
    pushes: func(webhook: string) -> string;
    holds: func(webhook: webhook-request) -> held;
    at-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long-long: func(webhook: webhook-request) -> string;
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
    home.holds_component("hook", manifest, WIT).await;
}
