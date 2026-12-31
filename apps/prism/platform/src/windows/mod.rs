// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Windows: the key sealed by the machine's chip or for its user, the
//! session's lock, and Windows Hello.

use std::path::Path;
use std::sync::Arc;

use prism_host::outside::Clock;

use crate::Platform;

mod lock;
mod presence;

pub fn open(_folder: &Path, clock: Arc<dyn Clock>) -> Platform {
    Platform {
        watch: Arc::new(lock::Watch::default()),
        presence: Arc::new(presence::Hello(clock)),
        ..crate::absent::open()
    }
}
