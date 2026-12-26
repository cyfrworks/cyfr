// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A Locus as a home meets one, in the test's own process: each role is a
//! listener on the machine's loopback that holds a request to what the
//! shipped role holds it to, and answers as the test said it would.

pub mod backends;
pub mod builds;
pub mod pool;
mod whole;
pub mod worker;

pub use whole::{FakeLocus, Guest};
