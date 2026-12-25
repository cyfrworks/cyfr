// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `cyfrd`: one home, open.
#![forbid(unsafe_code)]
#![expect(
    dead_code,
    unused_variables,
    reason = "a signature whose body is `todo!()` uses neither its arguments nor its fields"
)]

#[cfg(all(feature = "testkit", not(debug_assertions)))]
compile_error!("cyfrd's `testkit` feature is for tests: a release build must not enable it");

#[cfg(test)]
#[path = "../../build/index.rs"]
mod build_index;
mod capture;
#[cfg(test)]
mod conformance;
mod description;
mod directory;
mod fences;
#[path = "gen.rs"]
mod generated;
mod opening;
mod roster;
mod scope;
mod wiring;

use std::process::ExitCode;

use crate::description::Description;
use crate::opening::Stop;

const USAGE: &str = "usage: cyfrd serve --description <path>";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let ["serve", "--description", path] = args[..] else {
        eprintln!("{USAGE}");
        return Stop::Refused(USAGE.to_owned()).exit();
    };
    let served = Description::read(path.as_ref()).and_then(|description| {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .build()
            .map_err(|why| Stop::Faulted(format!("no runtime: {why}")))?;
        runtime.block_on(async { opening::open(description).await?.serve().await })
    });
    match served {
        Ok(()) => ExitCode::SUCCESS,
        Err(stop) => {
            eprintln!("cyfrd: {stop}");
            stop.exit()
        }
    }
}
