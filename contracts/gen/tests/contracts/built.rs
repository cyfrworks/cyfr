// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The generator works on the tree it was built from, and on no other.

use std::path::{Path, PathBuf};

use contracts_gen::built::{FOLDER, SOURCES, is_of};

use crate::support::root;

fn rust_files(folder: &Path, found: &mut Vec<PathBuf>) {
    for entry in std::fs::read_dir(folder).unwrap() {
        let path = entry.unwrap().path();
        if path.is_dir() {
            rust_files(&path, found);
        } else {
            found.push(path);
        }
    }
}

#[test]
fn every_source_that_writes_is_one_it_knows_itself_by() {
    let folder = root().join(FOLDER);
    let mut found = Vec::new();
    rust_files(&folder, &mut found);
    // By its parts: what stands between them is another on another system.
    let mut found: Vec<String> = found
        .iter()
        .map(|path| path.strip_prefix(&folder).unwrap())
        .filter(|path| !path.starts_with("stub_home") && !path.starts_with("bin"))
        .filter(|path| !path.ends_with("tests.rs"))
        .map(|path| {
            let parts = path.iter().map(|part| part.to_str().unwrap());
            parts.collect::<Vec<_>>().join("/")
        })
        .collect();
    found.sort_unstable();
    let known: Vec<&str> = SOURCES.iter().map(|(file, _)| *file).collect();
    assert_eq!(found, known);
    assert_eq!(is_of(&root(), "check"), Ok(()));
}

/// A tree of its own, called `name`, with every source as `ends` has its lines
/// end.
fn tree(name: &str, ends: &str) -> PathBuf {
    let tree = Path::new(env!("CARGO_TARGET_TMPDIR")).join(name);
    for (file, text) in SOURCES {
        let path = tree.join(FOLDER).join(file);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let lines: String = text.lines().map(|line| format!("{line}{ends}")).collect();
        std::fs::write(path, lines).unwrap();
    }
    tree
}

#[test]
fn a_tree_with_another_source_is_refused_by_the_name_of_it_however_its_lines_end() {
    for (name, ends) in [("built-lf", "\n"), ("built-crlf", "\r\n")] {
        let tree = tree(name, ends);
        assert_eq!(is_of(&tree, "check"), Ok(()), "{name}");
        let changed = tree.join(FOLDER).join("emit/rust.rs");
        std::fs::write(&changed, format!("// another form{ends}")).unwrap();
        let refused = is_of(&tree, "diff main").unwrap_err();
        for says in [
            "contracts/gen/src/emit/rust.rs",
            "`cargo run -p contracts-gen -- diff main`",
        ] {
            assert!(refused.contains(says), "{refused}");
        }
        std::fs::remove_file(changed).unwrap();
        assert!(is_of(&tree, "write").is_err(), "one that is not there");
    }
}
