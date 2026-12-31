// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Windows: the key sealed by the machine's chip or for its user, the
//! session's lock, and Windows Hello.

use std::path::Path;
use std::sync::Arc;

use prism_host::outside::Clock;

use crate::Platform;
use crate::sealed::Files;

mod lock;
mod presence;
mod seal;

pub fn open(folder: &Path, clock: Arc<dyn Clock>) -> Platform {
    let watch = Arc::new(lock::Watch::default());
    Platform {
        holder: Arc::new(Files::new(seal::Windows(seal::Tpm), folder, watch.clone())),
        watch,
        presence: Arc::new(presence::Hello(clock)),
        sessions: None,
    }
}
