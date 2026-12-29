// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfr-teller`.
#![forbid(unsafe_code)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("teller's `testkit` feature is for tests: a release build must not enable it");

use std::process::ExitCode;

use teller::{Config, Stop};

/// A configuration a person has to change: starting it again will not help.
const EXIT_REFUSED: u8 = 78;

/// A panic ends the process, and with it every key it holds. What it says
/// is where, and not what it was told.
fn end_on_panic() {
    std::panic::set_hook(Box::new(|panic| {
        if let Some(place) = panic.location() {
            eprintln!("cyfr-teller: panicked at {place}");
        }
        std::process::abort();
    }));
}

fn main() -> ExitCode {
    end_on_panic();
    let args: Vec<String> = std::env::args().skip(1).collect();
    let done = match args.as_slice() {
        [only] if only == "--self-test" => teller::self_test(),
        [name, args @ ..] if !name.starts_with('-') => teller::run(name, args.to_vec()),
        _ => Config::read(args)
            .map_err(Stop::from)
            .and_then(|config| teller::serve(&config)),
    };
    match done {
        Ok(()) => ExitCode::SUCCESS,
        Err(why) => {
            eprintln!("cyfr-teller: {why}");
            match why {
                Stop::Refused(_) => ExitCode::from(EXIT_REFUSED),
                Stop::Failed(_) => ExitCode::FAILURE,
            }
        }
    }
}
