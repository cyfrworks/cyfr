// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-teller`.
#![forbid(unsafe_code)]

use std::process::ExitCode;

use teller::Config;

/// A configuration a person has to change: starting it again will not help.
const EXIT_REFUSED: u8 = 78;

fn main() -> ExitCode {
    let served = Config::read(std::env::args().skip(1)).and_then(|config| teller::serve(&config));
    match served {
        Ok(()) => ExitCode::SUCCESS,
        Err(why) => {
            eprintln!("cyfr-teller: {why}");
            ExitCode::from(EXIT_REFUSED)
        }
    }
}
