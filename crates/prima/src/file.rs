// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person's files may be called: as they are stored, as a run reaches
//! them, and as a manifest names them.

use crate::identity::grammar::is_shown;

/// Where every file of a person's is. Nothing else of their athanor is one.
pub const ROOT: &str = "data/";
/// The most bytes a path has.
pub const MAX_PATH_BYTES: usize = 1_024;
/// The most bytes one name of a path has, and how many names a path has.
pub const MAX_NAME_BYTES: usize = 240;
pub const MAX_NAMES: usize = 32;

/// Whether `name` says what it is to whoever reads it: it is no step to
/// another folder, separates nothing, and has nothing in it that is read in
/// another order than it is written. Another person is offered files by their
/// names.
fn is_name(name: &str) -> bool {
    (1..=MAX_NAME_BYTES).contains(&name.len())
        && name != "."
        && name != ".."
        && !name.contains('\\')
        && is_shown(name)
}

/// Whether `path` is a file's: `data/notes/today.md`.
pub fn is_file(path: &str) -> bool {
    path.len() <= MAX_PATH_BYTES
        && path.split('/').count() <= MAX_NAMES
        && path
            .strip_prefix(ROOT)
            .is_some_and(|below| below.split('/').all(is_name))
}

/// Whether `path` is a folder's, which ends in `/`: `data/notes/`, or `data/`
/// for all there is.
pub fn is_folder(path: &str) -> bool {
    path == ROOT || path.len() <= MAX_PATH_BYTES && path.strip_suffix('/').is_some_and(is_file)
}
