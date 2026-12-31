// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The program's windows, which take nothing while one of them asks
//! (`swift/Hold.swift`).

use std::ffi::c_void;

#[expect(unsafe_code, reason = "AppKit is Swift's to call here")]
unsafe extern "C" {
    safe fn prism_windows_hold(asking: usize);
}

/// Has every window of the program's but `asking` take no pointer and no key, or
/// take them again where none asks. It is called on the main thread.
pub fn hold(asking: Option<*mut c_void>) {
    prism_windows_hold(asking.map_or(0, <*mut c_void>::addr));
}
