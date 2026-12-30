// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The sources this program was built from. It finds the tree it works on by
//! the folder it is run in, so one that was built elsewhere, or earlier, may
//! be run in this one. Its own check passes then: what it writes is what it
//! says should be there. So it works on no tree that would build another.

use std::path::Path;

macro_rules! sources {
    ($($file:literal),+ $(,)?) => { &[$(($file, include_str!($file))),+] };
}

/// Every source but those of the home that answers by the catalog, which
/// write nothing.
pub const SOURCES: &[(&str, &str)] = sources![
    "authority.rs",
    "built.rs",
    "diff.rs",
    "digest.rs",
    "emit/conformance.rs",
    "emit/mod.rs",
    "emit/native.rs",
    "emit/roster.rs",
    "emit/rust.rs",
    "emit/schema.rs",
    "emit/typescript.rs",
    "lib.rs",
    "load.rs",
    "main.rs",
    "model.rs",
    "refuse.rs",
    "sha256.rs",
    "shape.rs",
    "tree.rs",
    "written.rs",
];

/// Where they are, from the root.
pub const FOLDER: &str = "contracts/gen/src";

/// Refuses where the tree under `root` has another source than this was built
/// from.
pub fn is_of(root: &Path) -> Result<(), String> {
    let folder = root.join(FOLDER);
    let is_same = |file: &str, built: &str| {
        std::fs::read_to_string(folder.join(file)).is_ok_and(|now| now == built)
    };
    match SOURCES.iter().find(|(file, built)| !is_same(file, built)) {
        None => Ok(()),
        Some((file, _)) => Err(format!(
            "this program was built from another {FOLDER}/{file} than this tree has, and may write \
             another form: run it here through `cargo run -p contracts-gen --`"
        )),
    }
}
