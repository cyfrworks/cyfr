// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `workspace-check`: what the workspace is held to that the compiler does
//! not check.
#![forbid(unsafe_code)]

use std::process::ExitCode;

const USAGE: &str = "usage: workspace-check <check>";

/// The command line does not name a check.
const EXIT_USAGE: u8 = 64;

fn main() -> ExitCode {
    eprintln!("{USAGE}");
    ExitCode::from(EXIT_USAGE)
}
