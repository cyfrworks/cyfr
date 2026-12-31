// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Windows: the key sealed by the machine's chip or for its user, the
//! session's lock, and Windows Hello.

use std::path::Path;
use std::sync::Arc;

use prism_host::outside::Clock;

use crate::Platform;

mod clipboard;
mod front;
mod publish;
mod zone;

pub use clipboard::copy;
pub use front::front;
pub use publish::{NO_LINKS, move_new};
pub use zone::came_from_elsewhere;

pub fn open(_folder: &Path, _clock: Arc<dyn Clock>) -> Platform {
    crate::absent::open()
}
