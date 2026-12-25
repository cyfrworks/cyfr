// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a change can break: the crates to check again, and the suites
//! outside the workspace.

use std::collections::BTreeSet;
use std::fmt;

use crate::manifest::Workspace;

/// What every crate is built from or tested against: another toolchain or
/// lockfile, the build scripts' own module, and the vectors and tables that
/// Prima reads for them all.
const OF_EVERY_CRATE: [&str; 8] = [
    "Cargo.toml",
    "Cargo.lock",
    "rust-toolchain.toml",
    "crates/build/",
    "contracts/admission.json",
    "contracts/vectors/",
    "tests/fixtures/",
    "wit/",
];

/// Files outside of a crate, and the crates that read them.
const READ_BY: [(&str, &[&str]); 4] = [
    ("contracts/", &["contracts-gen"]),
    ("contracts/generated/mcp/", &["emissary"]),
    ("contracts/generated/conformance/", &["cyfrd"]),
    ("seed/", &["aqua", "compendium", "opus"]),
];

/// The suites that run a part of Prism, V2's table of the command line and
/// each carried part. A vector or the reagents' world is read by them all.
#[rustfmt::skip]
const SUITES: [(&str, &[&str]); 7] = [
    ("prism-kernel", &["web/prism/kernel/", "contracts/vectors/"]),
    ("prism-app", &["web/prism/app/"]),
    ("prism-sdk", &["web/prism/sdk/"]),
    ("cli-table", &["apps/codex/internal/ops/"]),
    ("keeper", &["apps/locus/keeper/", "contracts/vectors/", "tests/fixtures/", "wit/"]),
    ("runner", &["apps/locus/runner/", "contracts/vectors/", "tests/fixtures/", "wit/", "rust-toolchain.toml"]),
    ("codex", &["apps/codex/", "contracts/vectors/", "tests/fixtures/", "wit/"]),
];

/// The table alone is checked by its own suite.
const TABLE: &str = "apps/codex/internal/ops/v2/";

const PRISM: &str = "web/prism/";

#[derive(Debug, Default)]
pub struct Affected {
    changed: BTreeSet<String>,
    /// The changed crates and those that depend on one directly.
    packages: BTreeSet<String>,
    suites: BTreeSet<&'static str>,
}

impl fmt::Display for Affected {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        let names =
            |set: &BTreeSet<String>| set.iter().map(String::as_str).collect::<Vec<_>>().join(" ");
        let suites: Vec<&str> = self.suites.iter().copied().collect();
        writeln!(out, "changed={}", names(&self.changed))?;
        writeln!(out, "packages={}", names(&self.packages))?;
        writeln!(out, "suites={}", suites.join(" "))
    }
}

pub fn by(workspace: &Workspace, paths: &[String]) -> Affected {
    let mut affected = Affected::default();
    let changed = &mut affected.changed;
    let all = || workspace.members.iter().map(|member| member.name.clone());
    for path in paths {
        let member = workspace.holding(path);
        if let Some(member) = member {
            changed.insert(member.name.clone());
        }
        // A file of a crate that is gone is one all the others were beside.
        let gone = member.is_none() && path.starts_with("crates/");
        if gone || OF_EVERY_CRATE.iter().any(|it| path.starts_with(it)) {
            changed.extend(all());
        }
        for (folder, readers) in READ_BY {
            if path.starts_with(folder) {
                changed.extend(readers.iter().map(|it| (*it).to_owned()));
            }
        }
        affected.suites.extend(suites(path));
    }
    for member in &workspace.members {
        let on = |name: &String| {
            member
                .dependencies
                .iter()
                .any(|dependency| dependency.folder.is_some() && dependency.package == *name)
        };
        if changed.contains(&member.name) || changed.iter().any(on) {
            affected.packages.insert(member.name.clone());
        }
    }
    affected
}

fn suites(path: &str) -> impl Iterator<Item = &'static str> {
    // What the parts of Prism share is at the top of its folder.
    let shared = path
        .strip_prefix(PRISM)
        .is_some_and(|rest| !rest.contains('/'));
    SUITES
        .into_iter()
        .filter(move |(name, places)| {
            if path.starts_with(TABLE) {
                return *name == "cli-table";
            }
            (shared && name.starts_with("prism-"))
                || places.iter().any(|place| path.starts_with(place))
        })
        .map(|(name, _)| name)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scratch::Scratch;

    /// The changed crates, those to check and the suites.
    fn of(paths: &[&str]) -> [String; 3] {
        let scratch = Scratch::new("affected");
        let crates: [(&str, &str, &[&str]); 6] = [
            ("prima", "crates/prima", &[]),
            ("sanctum", "crates/sanctum", &["prima"]),
            ("aqua-core", "crates/aqua-core", &["prima"]),
            ("aqua", "crates/aqua", &["aqua-core", "sanctum", "prima"]),
            (
                "cyfrd",
                "crates/cyfrd",
                &["aqua", "aqua-core", "sanctum", "prima"],
            ),
            ("contracts-gen", "contracts/gen", &[]),
        ];
        let folders: Vec<&str> = crates.iter().map(|(_, folder, _)| *folder).collect();
        scratch.write(
            "Cargo.toml",
            &format!("[workspace]\nmembers = {folders:?}\n"),
        );
        for (name, folder, on) in crates {
            let mut manifest = format!("[package]\nname = '{name}'\n[dependencies]\n");
            for on in on {
                manifest += &format!("{on} = {{ path = '../{on}' }}\n");
            }
            scratch.write(&format!("{folder}/Cargo.toml"), &manifest);
        }
        let paths: Vec<String> = paths.iter().map(|it| (*it).to_owned()).collect();
        let said = by(&Workspace::read(&scratch.0).unwrap(), &paths).to_string();
        let mut values = said
            .lines()
            .map(|line| line.split_once('=').unwrap().1.to_owned());
        [(); 3].map(|()| values.next().unwrap())
    }

    const ALL: &str = "aqua aqua-core contracts-gen cyfrd prima sanctum";

    #[test]
    fn a_crate_is_checked_with_those_that_depend_on_it_directly() {
        for (path, packages) in [
            ("crates/aqua-core/src/turn.rs", "aqua aqua-core cyfrd"),
            ("crates/aqua/src/lib.rs", "aqua cyfrd"),
            ("crates/cyfrd/src/main.rs", "cyfrd"),
            ("contracts/gen/src/main.rs", "contracts-gen"),
            (
                "contracts/generated/conformance/thread.json",
                "contracts-gen cyfrd",
            ),
            ("Cargo.lock", ALL),
            ("crates/build/index.rs", ALL),
            ("crates/gone/src/lib.rs", ALL),
            ("README.md", ""),
        ] {
            assert_eq!(of(&[path])[1], packages, "{path}");
        }
    }

    #[test]
    fn a_dependent_is_not_changed() {
        let said = of(&["crates/aqua-core/src/turn.rs"]);
        assert_eq!(said, ["aqua-core", "aqua aqua-core cyfrd", ""]);
    }

    #[test]
    fn a_suite_runs_for_its_own_part_and_for_what_it_reads() {
        for (path, suites) in [
            ("crates/aqua-core/src/turn.rs", ""),
            ("contracts/catalog/thread.yaml", ""),
            ("apps/codex/internal/ops/v2/message_gen.go", "cli-table"),
            ("apps/codex/cmd/up.go", "codex"),
            ("apps/codex/internal/ops/field.go", "cli-table codex"),
            ("apps/locus/keeper/main.go", "keeper"),
            ("apps/locus/runner/src/main.rs", "runner"),
            ("wit/host.wit", "codex keeper runner"),
            (
                "contracts/vectors/x.json",
                "codex keeper prism-kernel runner",
            ),
            ("web/prism/app/src/gen/thread.ts", "prism-app"),
            ("web/prism/package.json", "prism-app prism-kernel prism-sdk"),
        ] {
            assert_eq!(of(&[path])[2], suites, "{path}");
        }
        let two = of(&["web/prism/sdk/x.ts", "web/prism/app/x.ts"]);
        assert_eq!(two[2], "prism-app prism-sdk");
    }
}
