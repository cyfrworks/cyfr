// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The runner held to what it says of itself: its wires to the vector files,
//! its boundary, engine, budget and filter by themselves, and the real binary
//! through a scripted service (`support`), every run of it under its own
//! filter.
//!
//! They are one program, since each program of a crate's tests is linked again
//! after every edit. `scripts/runner.sh` runs it, and says which parts it runs
//! again on one processor.

#[path = "runner/boundary.rs"]
mod boundary;
#[path = "runner/budget.rs"]
mod budget;
#[path = "runner/engine.rs"]
mod engine;
#[path = "runner/filter.rs"]
mod filter;
#[path = "runner/held.rs"]
mod held;
#[path = "runner/imports.rs"]
mod imports;
#[path = "runner/instance_wire.rs"]
mod instance_wire;
#[path = "runner/invoke.rs"]
mod invoke;
#[path = "runner/libc_imports.rs"]
mod libc_imports;
#[path = "runner/model_reagents.rs"]
mod model_reagents;
#[path = "runner/posts.rs"]
mod posts;
#[path = "runner/process.rs"]
mod process;
#[path = "runner/requests.rs"]
mod requests;
#[path = "runner/support.rs"]
mod support;
#[path = "runner/vectors.rs"]
mod vectors;
