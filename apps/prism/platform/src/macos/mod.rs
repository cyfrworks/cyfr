// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! macOS: a key sealed under one of the Secure Enclave's, the session's
//! lock, and Touch ID or the Mac's password.

use std::path::Path;

use crate::Platform;

mod clipboard;
mod publish;
mod quarantine;

pub use clipboard::copy;
pub use publish::move_new;
pub use quarantine::came_from_elsewhere;

pub fn open(_folder: &Path) -> Platform {
    crate::absent::open()
}
