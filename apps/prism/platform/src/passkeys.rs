// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Linux and Windows have no window of their own in which this program is given the
//! passkeys of a site.

use std::sync::Arc;

use prism_host::passkeys::Passkeys;

pub fn passkeys(_: &str) -> Option<Arc<dyn Passkeys>> {
    None
}
