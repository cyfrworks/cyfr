// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! macOS: a key sealed under one of the Secure Enclave's, and the session's
//! lock. What the system offers to Swift alone is called in `swift/`.

use std::path::Path;
use std::sync::Arc;

use prism_host::outside::Clock;

use crate::Platform;
use crate::sealed::Files;

mod clipboard;
mod enclave;
mod publish;
mod quarantine;
mod screen;

pub use clipboard::copy;
pub use publish::{NO_LINKS, move_new};
pub use quarantine::came_from_elsewhere;

pub fn open(folder: &Path, _clock: Arc<dyn Clock>) -> Platform {
    let watch = Arc::new(screen::Screen);
    Platform {
        holder: Arc::new(Files::new(enclave::Enclave, folder, watch.clone())),
        watch,
        ..crate::absent::open()
    }
}
