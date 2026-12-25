// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a crate's build script writes into `OUT_DIR`: the index of the
//! files it finds, so that no index is checked in and two changes that each
//! add a file touch nothing in common.

use std::env;
use std::fs;
use std::path::{Path, PathBuf};

/// Every file of `folder` ending in `suffix`, in the order of their names.
/// A folder that is not there holds none.
fn files(folder: &str, suffix: &str) -> Vec<PathBuf> {
    println!("cargo::rerun-if-changed={folder}");
    let folder = Path::new(&env::var("CARGO_MANIFEST_DIR").expect("Cargo sets it")).join(folder);
    let Ok(entries) = fs::read_dir(&folder) else {
        return Vec::new();
    };
    let mut files: Vec<PathBuf> = entries
        .map(|entry| entry.expect("a folder lists its files").path())
        .filter(|path| path.is_file() && path.to_string_lossy().ends_with(suffix))
        .collect();
    files.sort();
    files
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

fn includes(files: &[PathBuf]) -> String {
    files
        .iter()
        .map(|path| format!("include!({path:?});\n"))
        .collect()
}

/// `gen.rs`: every fragment of `src/gen`.
#[allow(
    dead_code,
    reason = "each build script writes the indexes its crate has"
)]
pub fn fragments() {
    write("gen.rs", includes(&files("src/gen", ".rs")));
}

/// `roster.rs`: every fragment of `src/gen/roster`, and `install`, which
/// installs them all.
#[allow(
    dead_code,
    reason = "each build script writes the indexes its crate has"
)]
pub fn roster() {
    let files = files("src/gen/roster", ".rs");
    let calls: String = files
        .iter()
        .map(|path| format!("    {}::install(table, owners);\n", stem(path)))
        .collect();
    let install =
        format!("pub(crate) fn install(table: &mut Table, owners: &Owners) {{\n{calls}}}\n");
    write("roster.rs", includes(&files) + &install);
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
