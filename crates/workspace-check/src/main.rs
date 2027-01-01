// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `workspace-check`: what the workspace is held to that the compiler does
//! not check, and which of its checks a change needs.
//!
//! It depends on no crate of the workspace, `contracts-gen` included, which
//! `lane` runs as a program.
#![forbid(unsafe_code)]

mod affected;
mod apart;
mod changes;
mod graph;
mod lane;
mod links;
mod manifest;
mod posture;
mod prism;
mod proofs;
#[cfg(test)]
mod scratch;
mod size;
mod source;
mod stack;
mod uses;

use std::path::{Path, PathBuf};
use std::process::ExitCode;

use crate::changes::Changes;
use crate::manifest::Workspace;

const USAGE: &str = "\
usage: workspace-check <check>

  deps
      fail if the workspace is not built as it has to be: a crate depends on
      what it may not, does not forbid unsafe code or lets a release have its
      test doubles; a file does what only others may; a crate's tests are
      more than they may be; something is of the hosting application; the
      native client's own workspace reaches the home's by another way than
      its one, or is held to less; a home's image or stack is not two
      users'; a document links to nothing; a proof in tests/ is run by nothing
  lane <change> [--contracts-gen <path>]
      print `fast` or `fortress`, the lane a change runs in, and on stderr
      why; fail if a generated file is not what the catalog says
  affected <change> [--contracts-gen <path>]
      print `changed=`, the changed crates, `packages=`, those and their
      direct dependents, and `suites=`, the checks outside the workspace
      that the change needs

A <change> is --base <git-ref>: every file that differs between the working
tree and the commit the branch left <git-ref> at, which may be none once
something is committed since. Its paths are named instead
by --files <path>..., the last option, or by --files-from <file>, which holds
each path ended by a NUL. Named without --base, whatever has to be compared
counts as new.";

/// The command line does not name a check.
const EXIT_USAGE: u8 = 64;

/// What the command line asks for.
#[derive(Default)]
struct Options {
    base: Option<String>,
    files: Option<Vec<String>>,
    files_from: Option<PathBuf>,
    contracts_gen: Option<PathBuf>,
}

impl Options {
    fn read(args: &[String]) -> Option<Self> {
        let mut options = Self::default();
        let mut args = args.iter();
        while let Some(option) = args.next() {
            match &**option {
                "--base" => options.base = Some(args.next()?.clone()),
                "--contracts-gen" => options.contracts_gen = Some(args.next()?.into()),
                "--files" => options.files = Some(args.by_ref().cloned().collect()),
                "--files-from" => options.files_from = Some(args.next()?.into()),
                _ => return None,
            }
        }
        let named =
            usize::from(options.files.is_some()) + usize::from(options.files_from.is_some());
        (named < 2 && (options.base.is_some() || named == 1)).then_some(options)
    }

    fn changes(&self, root: &Path) -> Result<Changes, String> {
        let listed = self
            .files_from
            .as_ref()
            .map(|from| {
                let text = std::fs::read_to_string(from)
                    .map_err(|why| format!("{}: {why}", from.display()))?;
                Ok::<Vec<String>, String>(text.split_terminator('\0').map(str::to_owned).collect())
            })
            .transpose()?;
        let files = self.files.as_ref().or(listed.as_ref());
        Changes::read(root, self.base.as_deref(), files.map(Vec::as_slice))
    }
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let Some((check, rest)) = args.split_first() else {
        return usage();
    };
    let run = match (&**check, Options::read(rest)) {
        ("deps", None) if rest.is_empty() => root().and_then(|root| deps(&root)),
        ("lane", Some(options)) => root().and_then(|root| lane(&root, &options)),
        ("affected", Some(options)) => root().and_then(|root| affected(&root, &options)),
        _ => return usage(),
    };
    match run {
        Ok(said) => {
            print!("{said}");
            ExitCode::SUCCESS
        }
        Err(why) => {
            eprintln!("workspace-check: {why}");
            ExitCode::FAILURE
        }
    }
}

fn usage() -> ExitCode {
    eprintln!("{USAGE}");
    ExitCode::from(EXIT_USAGE)
}

/// The workspace this is run in: the nearest folder up whose manifest is a
/// workspace's.
fn root() -> Result<PathBuf, String> {
    let here = std::env::current_dir().map_err(|why| format!("no working folder: {why}"))?;
    here.ancestors()
        .find(|folder| {
            std::fs::read_to_string(folder.join("Cargo.toml"))
                .is_ok_and(|text| text.lines().any(|line| line.trim() == "[workspace]"))
        })
        .map(PathBuf::from)
        .ok_or_else(|| format!("no workspace in {} or above it", here.display()))
}

fn deps(root: &Path) -> Result<String, String> {
    let workspace = Workspace::read(root)?;
    let mut broken = graph::broken(&workspace);
    broken.extend(graph::by_default(&workspace));
    broken.extend(graph::server_ownership(&workspace)?);
    broken.extend(graph::runner_versions(&workspace)?);
    broken.extend(posture::broken(&workspace)?);
    broken.extend(uses::broken(&workspace)?);
    broken.extend(size::broken(&workspace)?);
    broken.extend(apart::broken(&workspace)?);
    broken.extend(prism::broken(&workspace)?);
    broken.extend(stack::broken(root)?);
    broken.extend(links::broken(root)?);
    broken.extend(proofs::broken(root)?);
    if !broken.is_empty() {
        return Err(format!(
            "the workspace is not what VERIFICATION §5 says\n  {}",
            broken.join("\n  ")
        ));
    }
    Ok(format!(
        "{} crates are what they have to be, and depend on what they may\n",
        workspace.members.len()
    ))
}

fn lane(root: &Path, options: &Options) -> Result<String, String> {
    let verdict = lane::judge(
        root,
        &options.changes(root)?,
        options.contracts_gen.as_deref(),
    )?;
    eprint!("{}", verdict.reasons());
    Ok(format!("{}\n", verdict.lane()))
}

fn affected(root: &Path, options: &Options) -> Result<String, String> {
    let changes = options.changes(root)?;
    let contract = lane::of_a_contract(root, &changes, options.contracts_gen.as_deref())?;
    Ok(affected::by(&Workspace::read(root)?, &changes.paths, contract).to_string())
}
