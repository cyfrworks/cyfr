// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How much there may be of a thing that every change waits for, or that
//! somebody has to read whole: a program's source, and the programs a
//! crate's tests are linked into.

use std::collections::BTreeSet;

use toml::Value;

use crate::manifest::{Member, Workspace};
use crate::posture;
use crate::source;

/// The lines a program's crate stays under, without its tests. `cyfrd` is
/// linked again for every change of any crate (cyfr-host §2), and the teller
/// is audited in full (teller §2). To raise one is a decision.
const LINES: [(&str, usize); 2] = [("cyfrd", 4_000), ("teller", 6_000)];

/// What a crate must fail to compile is a target of its own.
const COMPILE_FAIL: &str = "compile_fail";

/// The crates whose tests are more than one program, and the most each may
/// have beside that one. Every other has one (VERIFICATION §2.1), since each
/// is linked again after every edit. None is to be raised: these are lowered
/// as their tests are brought together.
const TARGETS: [(&str, usize); 4] = [
    ("compendium", 2),
    ("opus", 3),
    ("sanctum", 3),
    ("teller", 2),
];

pub fn broken(workspace: &Workspace) -> Result<Vec<String>, String> {
    let mut broken = Vec::new();
    for member in &workspace.members {
        let name = &*member.name;
        if let Some((_, most)) = LINES.iter().find(|(of, _)| *of == name) {
            let roots = posture::roots(&workspace.root, member)?;
            let read = source::of(&workspace.root, &roots)?;
            let lines: usize = read.iter().map(|it| it.lines).sum();
            if lines >= *most {
                broken.push(format!(
                    "{name} is {lines} lines without its tests, and stays under {most}"
                ));
            }
        }
        let most = TARGETS.iter().find(|(of, _)| *of == name);
        let most = most.map_or(1, |(_, most)| *most);
        let targets = targets(workspace, member)?;
        if targets.len() > most {
            let named: Vec<_> = targets.into_iter().collect();
            broken.push(format!(
                "{name}'s tests are {} programs, and may be {most}: {}",
                named.len(),
                named.join(", ")
            ));
        }
    }
    Ok(broken)
}

/// The test targets of `member`: those its manifest names and those Cargo
/// finds in `tests/`.
fn targets(workspace: &Workspace, member: &Member) -> Result<BTreeSet<String>, String> {
    let declared = member.manifest.get("test").and_then(Value::as_array);
    let named = |target: &Value| Some(target.get("name")?.as_str()?.to_owned());
    let mut targets: BTreeSet<String> = declared.into_iter().flatten().filter_map(named).collect();
    let folder = format!("{}/tests", member.folder);
    match std::fs::read_dir(workspace.root.join(&folder)) {
        Ok(entries) => {
            for entry in entries {
                let entry = entry.map_err(|why| format!("{folder}: {why}"))?;
                let name = entry.file_name().to_string_lossy().into_owned();
                if let Some(target) = name.strip_suffix(".rs") {
                    targets.insert(target.to_owned());
                } else if entry.path().join("main.rs").is_file() {
                    targets.insert(name);
                }
            }
        }
        Err(why) if why.kind() == std::io::ErrorKind::NotFound => {}
        Err(why) => return Err(format!("{folder}: {why}")),
    }
    targets.remove(COMPILE_FAIL);
    Ok(targets)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scratch::Scratch;

    fn of(name: &str, more: &str, files: &[(&str, &str)]) -> Vec<String> {
        let scratch = Scratch::new("size");
        let member = format!("[workspace]\nmembers = ['crates/{name}']\n");
        scratch.write("Cargo.toml", &member);
        let manifest = format!("[package]\nname = '{name}'\n{more}");
        scratch.write(&format!("crates/{name}/Cargo.toml"), &manifest);
        for (path, text) in files {
            scratch.write(&format!("crates/{name}/{path}"), text);
        }
        broken(&Workspace::read(&scratch.0).unwrap()).unwrap()
    }

    #[test]
    fn a_program_that_reaches_its_most_is_refused() {
        for (name, most) in LINES {
            let of = |lines: usize, more: &str| {
                let half = "// It is.\n".repeat(lines - 1000);
                let main = format!("mod more;\n{}", "// It is.\n".repeat(999));
                let more = format!("{half}{more}");
                of(name, "", &[("src/main.rs", &main), ("src/more.rs", &more)])
            };
            let tests = "#[cfg(test)]\nmod tests {\n    fn t() {}\n}\n";
            assert!(of(most - 1, tests).is_empty(), "{name}");
            assert_eq!(
                of(most, ""),
                [format!(
                    "{name} is {most} lines without its tests, and stays under {most}"
                )]
            );
        }
        // The control: no other crate is counted.
        let long = "// It is.\n".repeat(7_000);
        assert!(of("opus", "", &[("src/lib.rs", &long)]).is_empty());
    }

    #[test]
    fn a_crates_tests_are_one_program() {
        let lib = ("src/lib.rs", "");
        let whole = [
            lib,
            ("tests/arca.rs", ""),
            ("tests/arca/deep.rs", ""),
            ("tests/compile_fail.rs", ""),
        ];
        assert!(of("arca", "", &whole).is_empty());
        let two = "arca's tests are 2 programs, and may be 1: ";
        assert_eq!(
            of(
                "arca",
                "",
                &[lib, ("tests/arca.rs", ""), ("tests/b.rs", "")]
            ),
            [format!("{two}arca, b")]
        );
        assert_eq!(
            of(
                "arca",
                "",
                &[lib, ("tests/arca.rs", ""), ("tests/c/main.rs", "")]
            ),
            [format!("{two}arca, c")]
        );
        let elsewhere = "[[test]]\nname = 'far'\npath = 'far.rs'\n";
        assert_eq!(
            of("arca", elsewhere, &[lib, ("tests/arca.rs", "")]),
            [format!("{two}arca, far")]
        );
    }

    #[test]
    fn a_crate_that_has_more_gets_no_more() {
        for (name, most) in TARGETS {
            let files: Vec<String> = (0..=most).map(|at| format!("tests/t{at}.rs")).collect();
            let mut files: Vec<(&str, &str)> = files.iter().map(|it| (&**it, "")).collect();
            files.push(("src/lib.rs", ""));
            assert_eq!(of(name, "", &files).len(), 1, "{name}");
            assert!(of(name, "", &files[1..]).is_empty(), "{name}");
        }
    }
}
