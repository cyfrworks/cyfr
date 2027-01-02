// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `contracts-gen`: writes every language's side of `contracts/catalog/`,
//! holds the tree to it, and lists what a change of it changes.
#![forbid(unsafe_code)]

use std::path::{Path, PathBuf};
use std::process::ExitCode;

use contracts_gen::tree::{self, Fragments};
use contracts_gen::{built, diff, digest, emit, load};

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
        ["write"] => root(&args).and_then(|root| write(&root)),
        ["check"] => root(&args).and_then(|root| check(&root)),
        ["diff", revision] => root(&args).and_then(|root| diff::run(&root, revision)),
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

/// The tree this is run in, if this was built from its sources.
fn root(command: &[&str]) -> Result<PathBuf, String> {
    let root = load::root()?;
    built::is_of(&root, &command.join(" "))?;
    Ok(root)
}

/// All that is generated: each family's fragments, of them all the digest and
/// the native host's table, and what the tables of authority say of cards.
fn fragments(root: &Path) -> Result<Fragments, String> {
    let families = load::catalog(root)?;
    let digest = load::digest(root)?;
    let mut fragments = emit::all(&families)?;
    fragments.extend(digest::fragments(&digest));
    fragments.extend(emit::native::fragments(&families, &digest));
    fragments.extend(emit::words::fragments(&families));
    fragments.extend(emit::cards::fragments(&load::judged(root)?));
    fragments.extend(emit::schema::test_calls(&families));
    Ok(fragments)
}

fn write(root: &Path) -> Result<String, String> {
    let fragments = fragments(root)?;
    let changed = tree::write(root, &fragments)?;
    Ok(format!(
        "{} fragments, {changed} changed\n",
        fragments.len()
    ))
}

fn check(root: &Path) -> Result<String, String> {
    let fragments = fragments(root)?;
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
