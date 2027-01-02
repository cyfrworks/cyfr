// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Prism's native client trusts, without its windows: each enrolled
//! home's `/sync`, the bridge to the one home the application is shown, the
//! presentations of the system surface, the device key and its lock, asset
//! reads, sealing, and sign-in.
//!
//! It is rules. A caller hands each what happened and the time, and does
//! what it answers, in order. The network, the key stores and the windows
//! are the caller's, behind the traits of `transport`, `keys` and `lock`.
#![forbid(unsafe_code)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("prism-host's `testkit` feature is for tests: a release build must not enable it");

pub mod app;
pub mod assets;
pub mod bridge;
pub mod by_link;
pub mod catalog;
pub mod catalog_digest;
pub mod channel;
pub mod commands;
mod curves;
#[path = "gen/mod.rs"]
mod generated;
pub mod kept;
pub mod keys;
pub mod links;
pub mod lock;
pub mod making;
pub mod oauth;
pub mod outside;
pub mod passkeys;
pub mod proof;
pub mod realm;
pub mod refusals;
pub mod release;
pub mod routes;
pub mod saving;
pub mod signin;
pub mod store;
pub mod sync;
pub mod system;
#[cfg(feature = "testkit")]
pub mod testkit;
pub mod transport;
pub mod update;
pub mod way;
pub mod whose;
mod wire;

pub use prima;
pub use wire::{Private, Raw, Text, Unfit, Wiped};
