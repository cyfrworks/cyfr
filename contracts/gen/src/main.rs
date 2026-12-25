// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `contracts-gen`: every language's side of `contracts/catalog/`.
//!
//! It reads files under `contracts/` and nothing else: no clock, network or
//! environment. The same catalog gives the same bytes on any machine.
//! `diff` also reads the catalog as Git holds it at the revision named.
#![forbid(unsafe_code)]

mod diff;
mod emit;
mod load;
mod model;
mod refuse;
mod tree;

use std::path::PathBuf;
use std::process::ExitCode;

const USAGE: &str = "\
usage: contracts-gen <command>

  write              write every fragment, and remove those of families gone
  check              fail if any fragment is not what `write` writes
  diff <git-ref>     list what the catalog changes since <git-ref>";

/// The command line does not name a command.
const EXIT_USAGE: u8 = 64;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let run = match args[..] {
        ["write"] => root().and_then(|root| write(&root)),
        ["check"] => root().and_then(|root| check(&root)),
        ["diff", revision] => root().and_then(|root| diff::run(&root, revision)),
        _ => {
            eprintln!("{USAGE}");
            return ExitCode::from(EXIT_USAGE);
        }
    };
    match run {
        Ok(said) => {
            print!("{said}");
            ExitCode::SUCCESS
        }
        Err(why) => {
            eprintln!("contracts-gen: {why}");
            ExitCode::FAILURE
        }
    }
}

/// The workspace this is run in: the nearest folder up that holds the
/// catalog's schema.
fn root() -> Result<PathBuf, String> {
    let here = std::env::current_dir().map_err(|why| format!("no working folder: {why}"))?;
    here.ancestors()
        .find(|folder| folder.join(load::SCHEMA).is_file())
        .map(PathBuf::from)
        .ok_or_else(|| format!("no {} in {} or above it", load::SCHEMA, here.display()))
}

fn write(root: &std::path::Path) -> Result<String, String> {
    let fragments = emit::all(&load::catalog(root)?)?;
    let changed = tree::write(root, &fragments)?;
    Ok(format!(
        "{} fragments, {changed} changed\n",
        fragments.len()
    ))
}

fn check(root: &std::path::Path) -> Result<String, String> {
    let fragments = emit::all(&load::catalog(root)?)?;
    let drift = tree::drift(root, &fragments)?;
    if drift.is_empty() {
        return Ok(format!(
            "{} fragments are what the catalog says\n",
            fragments.len()
        ));
    }
    let fix = "run `cargo run -p contracts-gen -- write` and commit what it writes";
    Err(format!(
        "the generated files are not the catalog's\n{}\n{fix}",
        drift.join("\n")
    ))
}
