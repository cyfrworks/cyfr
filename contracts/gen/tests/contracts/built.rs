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
    let mut found: Vec<String> = found
        .iter()
        .map(|path| path.strip_prefix(&folder).unwrap().to_str().unwrap())
        .filter(|path| !path.starts_with("stub_home/") && !path.starts_with("bin/"))
        .filter(|path| !path.ends_with("tests.rs"))
        .map(str::to_owned)
        .collect();
    found.sort_unstable();
    let known: Vec<&str> = SOURCES.iter().map(|(file, _)| *file).collect();
    assert_eq!(found, known);
    assert_eq!(is_of(&root()), Ok(()));
}

#[test]
fn a_tree_with_another_source_is_refused_by_the_name_of_it() {
    let tree = Path::new(env!("CARGO_TARGET_TMPDIR")).join("built-from-another");
    for (file, text) in SOURCES {
        let path = tree.join(FOLDER).join(file);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, text).unwrap();
    }
    assert_eq!(is_of(&tree), Ok(()));
    let changed = tree.join(FOLDER).join("emit/rust.rs");
    std::fs::write(&changed, "// another form").unwrap();
    let refused = is_of(&tree).unwrap_err();
    assert!(
        refused.contains("contracts/gen/src/emit/rust.rs"),
        "{refused}"
    );
    std::fs::remove_file(changed).unwrap();
    assert!(
        is_of(&tree).is_err(),
        "one that is not there is another too"
    );
}
