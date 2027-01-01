// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the program's own run loop does by itself (`swift/Later.swift`).

use crate::later::goes_on;

#[expect(unsafe_code, reason = "the run loop is Swift's to ask here")]
unsafe extern "C" {
    safe fn prism_run_later(does: extern "C" fn());
}

extern "C" fn goes() {
    goes_on();
}

/// Has the run loop call `goes_on` once, in the turn after this one.
pub fn calls_back() {
    prism_run_later(goes);
}
