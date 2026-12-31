// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! macOS: a key sealed under one of the Secure Enclave's, the session's
//! lock, Touch ID or the Mac's password, and the browser's window for a page
//! that a person signs in at. What the system offers to Swift alone is called
//! in `swift/`.

use std::path::Path;
use std::sync::Arc;

use prism_host::outside::Clock;

use crate::Platform;
use crate::sealed::Files;

mod clipboard;
mod enclave;
mod presence;
mod prompt;
mod publish;
mod quarantine;
mod screen;
mod session;

pub use clipboard::copy;
pub use publish::{NO_LINKS, move_new};
pub use quarantine::came_from_elsewhere;

pub fn open(folder: &Path, clock: Arc<dyn Clock>) -> Platform {
    let watch = Arc::new(screen::Screen);
    Platform {
        holder: Arc::new(Files::new(enclave::Enclave, folder, watch.clone())),
        watch,
        presence: Arc::new(presence::Owner(clock)),
        sessions: Some(Arc::new(session::Browser)),
    }
}
