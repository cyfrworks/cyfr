// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! macOS: a key sealed under one of the Secure Enclave's, the session's
//! lock, Touch ID or the Mac's password, its window for a passkey, the
//! browser's for a page that a person signs in at, a window that is held while
//! another asks, one that is closed while the program goes on, and whoever quits
//! in the Dock. What the system offers to Swift alone is called in `swift/`.

use std::path::Path;
use std::sync::Arc;

use prism_host::outside::Clock;

use crate::Platform;
use crate::sealed::Files;

mod clipboard;
mod enclave;
mod exchange;
mod hold;
mod later;
pub mod notices;
mod passkey;
mod presence;
mod presses;
mod prompt;
mod publish;
mod quarantine;
mod quit;
mod refuse;
mod rights;
mod screen;
mod session;
mod sight;

pub use clipboard::{copy, copy_secret};
pub use exchange::{exchange, exchanges};
pub use hold::{hold, shows_over, stands_alone};
pub(crate) use later::calls_back;
pub use passkey::passkeys;
pub use presses::presses;
pub use publish::{NO_LINKS, move_new};
pub use quarantine::came_from_elsewhere;
pub use quit::quits;
pub use refuse::refuse;
pub use rights::{drops_list, keeps_list};
pub use sight::{
    InDock, comes_forward, hears_of_the_dock, hides, hides_no_more, in_dock, is_another_in_front,
};

pub fn open(folder: &Path, clock: Arc<dyn Clock>) -> Platform {
    let watch = Arc::new(screen::Screen);
    Platform {
        holder: Arc::new(Files::new(enclave::Enclave, folder, watch.clone())),
        watch,
        presence: Arc::new(presence::Owner(clock)),
        sessions: Some(Arc::new(session::Browser)),
    }
}
