// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a crate's build script writes into `OUT_DIR`: the index of the
//! files it finds, so that no index is checked in and two changes that each
//! add a file touch nothing in common.

use std::env;
use std::fs;
use std::io::{self, ErrorKind};
use std::path::{Path, PathBuf};

/// Every file of `folder` ending in `suffix`, in the order of their names.
/// A folder that is not there holds none: a crate has only those it has
/// files for. Nothing else that goes wrong is an empty folder, and an index
/// that lacks a file, a migration above all, is not written.
fn files(folder: &str, suffix: &str) -> Vec<PathBuf> {
    println!("cargo::rerun-if-changed={folder}");
    let folder = Path::new(&env::var("CARGO_MANIFEST_DIR").expect("Cargo sets it")).join(folder);
    match listed(&folder, suffix) {
        Ok(files) => files,
        Err(why) => panic!("{} is not read: {why}", folder.display()),
    }
}

fn listed(folder: &Path, suffix: &str) -> io::Result<Vec<PathBuf>> {
    let entries = match fs::read_dir(folder) {
        Err(why) if why.kind() == ErrorKind::NotFound => return Ok(Vec::new()),
        entries => entries?,
    };
    let mut files = Vec::new();
    for entry in entries {
        let path = entry?.path();
        // Asked in a way that fails: `is_file` answers no for a file it may
        // not look at.
        if path.to_string_lossy().ends_with(suffix) && fs::metadata(&path)?.is_file() {
            files.push(path);
        }
    }
    files.sort();
    Ok(files)
}

fn stem(path: &Path) -> String {
    path.file_stem()
        .expect("a file has a name")
        .to_string_lossy()
        .into_owned()
}

fn write(name: &str, text: String) {
    let out = env::var("OUT_DIR").expect("Cargo sets it");
    fs::write(Path::new(&out).join(name), text).expect("OUT_DIR is writable");
}

/// `catalog` with what every family of `files` declares.
fn declared(files: &[PathBuf], catalog: &str) -> String {
    files.iter().fold(catalog.to_owned(), |catalog, path| {
        format!("{}::declare({catalog})", stem(path))
    })
}

fn includes(files: &[PathBuf]) -> String {
    files
        .iter()
        .map(|path| format!("include!({path:?});\n"))
        .collect()
}

/// `gen.rs`: every fragment of `src/gen`, and `declare`, which adds the
/// operations and streams of them all to a catalog.
#[allow(
    dead_code,
    reason = "each build script writes the indexes its crate has"
)]
pub fn fragments() {
    let files = files("src/gen", ".rs");
    let index = format!(
        "/// Adds every operation and stream this crate owns.\n\
         pub fn declare(catalog: ::prima::Catalog) -> ::prima::Catalog {{\n    {}\n}}\n",
        declared(&files, "catalog")
    );
    write("gen.rs", includes(&files) + &index);
}

/// `roster.rs`: every fragment of `src/gen/roster`, the names of the
/// families they are of, and three functions that go through them all:
/// `install`, `catalog` and, for the conformance test, `examples`.
#[allow(
    dead_code,
    reason = "each build script writes the indexes its crate has"
)]
pub fn roster() {
    let files = files("src/gen/roster", ".rs");
    let families: Vec<String> = files.iter().map(|path| stem(path)).collect();
    let each = |line: &dyn Fn(&str) -> String| -> String {
        families
            .iter()
            .map(|family| format!("    {}\n", line(family)))
            .collect()
    };
    let install = each(&|family| format!("{family}::install(table, owners);"));
    let declared = declared(&files, "::prima::Catalog::default()");
    let examples = each(&|family| format!("{family}::examples(held).await;"));
    let count = families.len();
    let index = format!(
        "#[cfg(test)]\n\
         pub(crate) const FAMILIES: [&str; {count}] = {families:?};\n\
         pub(crate) fn install(table: &mut Table, owners: &Owners) {{\n{install}}}\n\
         pub(crate) fn catalog() -> ::prima::Catalog {{\n    {declared}\n}}\n\
         #[cfg(test)]\n\
         pub(crate) async fn examples(held: &mut crate::conformance::Examples) {{\n\
             {examples}\
         }}\n"
    );
    write("roster.rs", includes(&files) + &index);
}

/// `migrations.rs`: the text of every file of `migrations`, in order.
#[allow(
    dead_code,
    reason = "each build script writes the indexes its crate has"
)]
pub fn migrations() {
    let entry = |path: &PathBuf| {
        let name = stem(path);
        format!("    ::arca::Migration {{ name: {name:?}, sql: include_str!({path:?}) }},\n")
    };
    let entries: String = files("migrations", ".sql").iter().map(entry).collect();
    write("migrations.rs", format!("&[\n{entries}]\n"));
}

// A build script has no tests of its own. `cyfrd` takes this file as one of
// its test's modules.
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_folder_that_is_not_there_holds_nothing_and_any_other_failure_is_one() {
        let here = Path::new(env!("CARGO_MANIFEST_DIR"));
        assert_eq!(
            listed(&here.join("no-such-folder"), ".rs").unwrap(),
            [] as [PathBuf; 0]
        );
        // A file where the folder should be.
        let file = listed(&here.join("Cargo.toml"), ".rs").unwrap_err();
        assert_eq!(file.kind(), ErrorKind::NotADirectory);
        let found = listed(&here.join("src"), ".rs").unwrap();
        assert!(found.contains(&here.join("src/main.rs")));
        // A folder whose name ends like a file's is none.
        assert!(listed(here, "src").unwrap().is_empty());
    }
}
