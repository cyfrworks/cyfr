// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Windows: the key sealed by the machine's chip or for its user, the
//! session's lock, and Windows Hello.

use std::path::Path;
use std::sync::Arc;

use prism_host::outside::Clock;

use crate::Platform;
use crate::sealed::Files;

<<<<<<< HEAD
mod clipboard;
mod front;
mod lock;
mod presence;
mod publish;
mod seal;
mod zone;

pub use clipboard::copy;
pub use front::front;
pub use publish::{NO_LINKS, move_new};
pub use zone::came_from_elsewhere;

pub fn open(folder: &Path, clock: Arc<dyn Clock>) -> Platform {
    let watch = Arc::new(lock::Watch::default());
    Platform {
        holder: Arc::new(Files::new(seal::Windows(seal::Tpm), folder, watch.clone())),
        watch,
        presence: Arc::new(presence::Hello(clock)),
        sessions: None,
    }
=======
mod ended;
mod refuse;

pub use ended::page_ends;
pub use refuse::refuse;

pub fn open(_folder: &Path, _clock: Arc<dyn Clock>) -> Platform {
    crate::absent::open()
>>>>>>> origin/na/wall-refuse
}
