// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The proofs in `tests/`: each is run by a workflow or by the host's night,
//! or says in its first lines that it is run by hand. One that nobody runs goes
//! stale, and nobody hears of it.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

/// What runs one: the workflows, and the rows of this table that are the night's.
const WORKFLOWS: &str = ".github/workflows";
const STAGES: &str = "scripts/stages.tsv";
const NIGHT: &str = "nightly\t";

const SCRIPTS: &str = "scripts";
const TESTS: &str = "tests";
/// What a proof reads, and what is made beside one.
const NOT_LOOKED_IN: [&str; 2] = ["fixtures", "node_modules"];

const BY_HAND: &str = "by hand";

pub fn broken(root: &Path) -> Result<Vec<String>, String> {
    let mut files = BTreeMap::new();
    for folder in [WORKFLOWS, SCRIPTS, TESTS] {
        read(root, folder, &mut files)?;
    }
    let proofs: BTreeSet<&str> = files
        .iter()
        .filter(|(path, text)| is_proof(path, text, &files))
        .map(|(path, _)| &**path)
        .collect();
    if proofs.is_empty() {
        return Err("no proof was found in tests/".to_owned());
    }
    // A script may say how another is run. Only what runs is read on from, so
    // words in something that is no proof run nothing.
    let mut next: Vec<&str> = files
        .keys()
        .map(|path| &**path)
        .filter(|path| (path.starts_with(WORKFLOWS) && path.ends_with(".yml")) || *path == STAGES)
        .collect();
    let mut run: BTreeSet<&str> = next.iter().copied().collect();
    while let Some(by) = next.pop() {
        let lines = commands(by, &files[by]);
        for path in files.keys() {
            let may = path.starts_with("scripts/") || proofs.contains(&**path);
            if may && !run.contains(&**path) && lines.iter().any(|line| runs(by, line, path)) {
                run.insert(path);
                next.push(path);
            }
        }
    }
    let unrun = proofs
        .into_iter()
        .filter(|path| !run.contains(path) && !says_by_hand(&files[*path]));
    Ok(unrun
        .map(|path| {
            format!(
                "{path} is run by no workflow and by no nightly row of {STAGES}, and does not say first that it is run {BY_HAND}"
            )
        })
        .collect())
}

fn read(root: &Path, folder: &str, files: &mut BTreeMap<String, String>) -> Result<(), String> {
    let wrong = |why| format!("{folder}: {why}");
    for entry in std::fs::read_dir(root.join(folder)).map_err(wrong)? {
        let entry = entry.map_err(wrong)?;
        let name = entry.file_name().to_string_lossy().into_owned();
        let path = format!("{folder}/{name}");
        let kind = entry.file_type().map_err(wrong)?;
        if kind.is_dir() && !NOT_LOOKED_IN.contains(&&*name) {
            read(root, &path, files)?;
        } else if kind.is_file() {
            // What is no text runs nothing.
            let bytes = std::fs::read(entry.path()).map_err(wrong)?;
            files.extend(String::from_utf8(bytes).ok().map(|text| (path, text)));
        }
    }
    Ok(())
}

/// Whether the file is one that somebody has to start, and no part of another:
/// by its name, as the whole of an image's suite, or as a script in a place
/// that has nothing else.
fn is_proof(path: &str, text: &str, files: &BTreeMap<String, String>) -> bool {
    let Some((folder, name)) = path.rsplit_once('/') else {
        return false;
    };
    if !folder.starts_with(TESTS) {
        return false;
    }
    let Some((stem, ending)) = name.rsplit_once('.') else {
        return false;
    };
    if !["sh", "py", "mjs"].contains(&ending) {
        return false;
    }
    let is_test = ["-test", "_test", ".test"]
        .iter()
        .any(|it| stem.ends_with(it));
    let is_script = text.starts_with("#!");
    match name {
        "run.sh" | "proof.sh" => true,
        "proof.mjs" => !files.contains_key(&format!("{folder}/run.sh")),
        _ if is_test => true,
        _ if folder.ends_with("-image") => is_script && text.contains("__name__ == \"__main__\""),
        _ => is_script && [TESTS, "tests/release-boot"].contains(&folder),
    }
}

/// The lines of what is at `path` that run something.
fn commands<'a>(path: &str, text: &'a str) -> Vec<&'a str> {
    let runs = |line: &&str| {
        if path == STAGES {
            return line.starts_with(NIGHT);
        }
        let line = line.trim_start();
        // In a workflow, an item that is a path alone says what starts it.
        let is_filter = path.starts_with(WORKFLOWS)
            && line
                .strip_prefix("- ")
                .is_some_and(|item| item.trim_start_matches(['\'', '"']).starts_with("tests/"));
        let names_one = ["tests/", "scripts/", ".test_"]
            .iter()
            .any(|it| line.contains(it));
        names_one && !line.starts_with('#') && !line.starts_with("//") && !is_filter
    };
    text.lines().filter(runs).collect()
}

/// Whether `line` of what is at `by` runs `path`: it names it, whole, or is of a
/// suite beside it and has one of its cases run.
fn runs(by: &str, line: &str, path: &str) -> bool {
    let beside = path.rsplit_once('/').zip(by.rsplit_once('/'));
    let has_its_case = beside.is_some_and(|((folder, name), (here, _))| {
        folder == here
            && name
                .strip_suffix(".py")
                .is_some_and(|suite| line.trim_start().starts_with(&format!("{suite}.test_")))
    });
    let of_a_name = |it: char| it.is_ascii_alphanumeric() || "-_.".contains(it);
    let names_it = line.match_indices(path).any(|(at, _)| {
        let [before, behind] = [&line[..at], &line[at + path.len()..]];
        !before.ends_with(of_a_name) && !behind.starts_with(of_a_name)
    });
    has_its_case || names_it
}

/// Whether the first words that a file says of itself say so, after its licence.
fn says_by_hand(text: &str) -> bool {
    let words = text.lines().skip_while(|line| {
        let line = line.trim_start_matches(['#', '/', ' ']);
        line.is_empty()
            || line.starts_with('!')
            || line.contains("SPDX")
            || line.contains("Copyright")
    });
    let first: Vec<&str> = words
        .take_while(|line| !line.trim_matches(['#', '/', ' ']).is_empty())
        .collect();
    first.join(" ").contains(BY_HAND)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scratch::Scratch;

    /// What is red in a tree of these files.
    fn of(files: &[(&str, &str)]) -> Vec<String> {
        let scratch = Scratch::new("proofs");
        let always = [
            (
                ".github/workflows/suites.yml",
                "run: tests/a-proof/run.sh\n",
            ),
            ("scripts/stages.tsv", ""),
            ("tests/a-proof/run.sh", "#!/bin/sh\n"),
        ];
        for (path, text) in always.iter().chain(files) {
            scratch.write(path, text);
        }
        let broken = broken(&scratch.0).unwrap();
        let first = |it: &String| it.split(' ').next().unwrap().to_owned();
        broken.iter().map(first).collect()
    }

    #[test]
    fn a_proof_that_nothing_runs_is_red() {
        for (path, text) in [
            ("tests/b-proof/run.sh", ""),
            ("tests/b-proof/proof.mjs", ""),
            ("tests/b-proof/of/proof.sh", ""),
            ("tests/b-proof/lib-test.sh", ""),
            ("tests/b/look_test.py", ""),
            ("tests/b/look.test.mjs", ""),
            ("tests/b.sh", "#!/bin/sh\n"),
            ("tests/release-boot/b.sh", "#!/bin/sh\n"),
            (
                "tests/b-image/memory.py",
                "#!/usr/bin/env python3\nif __name__ == \"__main__\":\n",
            ),
        ] {
            assert_eq!(of(&[(path, text)]), [path]);
            let run = format!("      - run: bash {path} --once\n");
            assert_eq!(
                of(&[(path, text), (".github/workflows/own.yml", &run)]),
                [""; 0]
            );
        }
    }

    #[test]
    fn what_another_has_a_part_of_is_no_proof() {
        for (path, text) in [
            ("tests/a-proof/proof.mjs", ""),
            ("tests/a-proof/lib.sh", "#!/bin/sh\n"),
            ("tests/b.py", "import os\n"),
            ("tests/b-image/stack.py", "if __name__ == \"__main__\":\n"),
            ("tests/fixtures/run.sh", ""),
            ("tests/a-proof/README.md", ""),
        ] {
            assert_eq!(of(&[(path, text)]), [""; 0], "{path}");
        }
    }

    #[test]
    fn it_is_run_by_the_night_and_by_what_a_workflow_runs() {
        let b = ("tests/b-proof/run.sh", "");
        let row = |stage: &str| format!("{stage}\tb\tnight\t60\talways\ttests/b-proof/run.sh\n");
        assert_eq!(of(&[b, ("scripts/stages.tsv", &row("nightly"))]), [""; 0]);
        assert_eq!(of(&[b, ("scripts/stages.tsv", &row("handoff"))]), [b.0]);

        let script = ("scripts/all.sh", "  'bash tests/b-proof/run.sh'\n");
        assert_eq!(of(&[b, script]), [b.0]);
        let workflow = (".github/workflows/own.yml", "run: scripts/all.sh\n");
        assert_eq!(of(&[b, script, workflow]), [""; 0]);
        let proof = ("tests/a-proof/run.sh", "\"$ROOT/tests/b-proof/run.sh\"\n");
        assert_eq!(of(&[b, proof]), [""; 0]);
    }

    #[test]
    fn a_suite_is_run_by_the_one_that_has_its_cases_run() {
        let main = "#!/usr/bin/env python3\nif __name__ == \"__main__\":\n";
        let memory = ("tests/b-image/memory.py", main);
        let workflow = (
            ".github/workflows/own.yml",
            "run: python3 tests/b-image/all.py\n",
        );
        let all = |more: &str| format!("{main}{more}");
        let has = |text: &str| of(&[memory, workflow, ("tests/b-image/all.py", text)]);
        assert_eq!(
            has(&all("import memory\n    memory.test_bound(it)\n")),
            [""; 0]
        );
        assert_eq!(has(&all("import memory\n    memory.mib(it)\n")), [memory.0]);
    }

    #[test]
    fn to_name_it_is_not_to_run_it() {
        let b = ("tests/b-proof/run.sh", "");
        for (path, text) in [
            (".github/workflows/own.yml", "  # tests/b-proof/run.sh\n"),
            (".github/workflows/own.yml", "  - 'tests/b-proof/run.sh'\n"),
            (
                ".github/workflows/own.yml",
                "run: old/tests/b-proof/run.sh.txt\n",
            ),
            (
                ".github/workflows/own.yml.bak",
                "run: tests/b-proof/run.sh\n",
            ),
            ("tests/a-proof/lib.sh", "echo \"or tests/b-proof/run.sh\"\n"),
        ] {
            assert_eq!(of(&[b, (path, text)]), [b.0], "{text}");
        }
    }

    #[test]
    fn one_that_is_run_by_hand_says_so_first() {
        let licence = "#!/bin/sh\n# SPDX-License-Identifier: Apache-2.0\n# Copyright 2026 CYFR Works Inc.\n#\n";
        let said = |words: &str| of(&[("tests/b-proof/run.sh", &format!("{licence}{words}"))]);
        assert_eq!(
            said("# The real one, run\n# by hand: it needs a key.\n"),
            [""; 0]
        );
        assert_eq!(
            said("# What it does.\n#\n# A card is signed by hand.\n"),
            ["tests/b-proof/run.sh"]
        );
    }

    #[test]
    fn a_tree_without_proofs_is_an_error() {
        let scratch = Scratch::new("no-proofs");
        scratch.write(".github/workflows/suites.yml", "");
        scratch.write("scripts/stages.tsv", "");
        scratch.write("tests/README.md", "");
        assert!(broken(&scratch.0).unwrap_err().contains("no proof"));
    }
}
