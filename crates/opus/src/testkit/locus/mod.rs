// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A Locus as a home meets one, in the test's own process: each role holds
//! what it is asked to what the shipped role holds it to, and answers as the
//! test said it would. The runtime is at the other end of the home's stream,
//! and each of the others a listener on the machine's loopback. It may have
//! several homes (`homes::Homes`), and what it has of one is that one's own.

pub mod backends;
pub mod builds;
pub mod homes;
pub(crate) mod http;
pub mod pool;
pub mod runtime;
mod whole;
pub mod worker;

pub use whole::{FakeLocus, Guest};
