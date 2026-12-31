// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The contracts this host shares with whoever is at the other end of them,
//! each read whole: every section, and every case that is taken and refused.

mod catalog_digest;
mod host_bridge;
mod native_sign_in;
mod oauth_return;
mod release_selection;
mod system_port;

use prima::json::{Value, read};
use serde_json::Value as Json;

/// `json` as the host reads it.
fn value(json: &Json) -> Value {
    read(json.to_string().as_bytes()).unwrap()
}

/// What the host wrote, as the vectors have it.
fn json(text: &str) -> Json {
    serde_json::from_str(text).unwrap()
}

/// `json` as an id, a kind or whatever else has one spelling.
fn spelled<T: serde::de::DeserializeOwned>(json: &Json) -> T {
    serde_json::from_value(json.clone()).unwrap()
}

/// The steps of an exchange.
fn steps(exchange: &'static Json) -> impl Iterator<Item = (String, &'static Json)> {
    let why = exchange["why"].as_str().unwrap();
    let steps = prima::testkit::cases(&exchange["steps"]);
    let named = move |(at, step)| (format!("{why}, step {}: {step}", at + 1), step);
    steps.iter().enumerate().map(named)
}

/// What a step is, by the one member of `kinds` it has, and what that holds.
fn kind_of(step: &'static Json, kinds: &[&'static str]) -> (&'static str, &'static Json) {
    let mut named = kinds
        .iter()
        .filter_map(|kind| Some((*kind, step.get(kind)?)));
    match (named.next(), named.next()) {
        (Some(one), None) => one,
        _ => panic!("no step: {step}"),
    }
}
