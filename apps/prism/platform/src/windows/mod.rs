// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Windows: the key sealed by the machine's chip or for its user, the
//! session's lock, and Windows Hello.

use std::path::Path;

use crate::Platform;

mod clipboard;
mod publish;
mod zone;

pub use clipboard::copy;
pub use publish::move_new;
pub use zone::came_from_elsewhere;

pub fn open(_folder: &Path) -> Platform {
    crate::absent::open()
}
