// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Opus held to what it says of itself: each part of it in a home, over rows
//! in memory, with both ends of a Locus played by the test.
//!
//! The parts are one program, since each program of a crate's tests is
//! linked again after every edit. What must not compile, every example of the
//! catalog and the run on the carried Locus are each their own.

#![expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]

#[path = "opus/backends.rs"]
mod backends;
#[path = "opus/builds.rs"]
mod builds;
#[path = "opus/ending.rs"]
mod ending;
#[path = "opus/files.rs"]
mod files;
#[path = "opus/host.rs"]
mod host;
/// The teller that is shipped, for each test that has a real one: once, since
/// it names its folders by how many it made.
#[cfg(target_os = "linux")]
#[path = "../../sanctum/tests/live/teller.rs"]
#[expect(
    dead_code,
    unreachable_pub,
    reason = "it is the teller of every test that has a real one"
)]
mod live_teller;
#[path = "opus/programs.rs"]
mod programs;
#[path = "opus/scripted.rs"]
mod scripted;
#[path = "opus/support.rs"]
mod support;
#[path = "opus/teller.rs"]
mod teller;
#[path = "opus/toolservers.rs"]
mod toolservers;
#[path = "opus/triggers.rs"]
mod triggers;
#[path = "opus/usage.rs"]
mod usage;
#[path = "opus/whole.rs"]
mod whole;
