// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Linux: the key in the desktop's keyring, the login manager's lock, and the
//! system's own prompt by polkit.

use std::path::Path;
use std::sync::Arc;

use prism_host::outside::Clock;

use crate::Platform;

mod publish;

pub use publish::{NO_LINKS, move_new};

pub fn open(_folder: &Path, _clock: Arc<dyn Clock>) -> Platform {
    crate::absent::open()
}
