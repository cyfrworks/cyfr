// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! macOS: a key sealed under one of the Secure Enclave's, the session's lock,
//! and a window that is held while another asks. What the system offers to
//! Swift alone is called in `swift/`.

use std::path::Path;
use std::sync::Arc;

use prism_host::outside::Clock;

use crate::Platform;
use crate::sealed::Files;

mod enclave;
mod hold;
mod screen;

pub use hold::hold;

pub fn open(folder: &Path, _clock: Arc<dyn Clock>) -> Platform {
    let watch = Arc::new(screen::Screen);
    Platform {
        holder: Arc::new(Files::new(enclave::Enclave, folder, watch.clone())),
        watch,
        ..crate::absent::open()
    }
}
