// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Linux: the key in the desktop's keyring, the login manager's lock, and the
//! system's own prompt by polkit.

use std::path::Path;

use crate::Platform;

mod publish;

pub use publish::move_new;

pub fn open(_folder: &Path) -> Platform {
    crate::absent::open()
}
