// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a page could have WebKit put on the screen beside it, or tell to a
//! network (`swift/Refuse.swift`).

use std::ffi::c_void;
use std::io;

#[expect(unsafe_code, reason = "WebKit is Swift's to call here")]
unsafe extern "C" {
    safe fn prism_window_refuse(window: usize) -> bool;
}

/// Has the WebView in the program's own `window` open nothing beside its page,
/// and reach no network, or says that it is `Unsupported`. It is called on the
/// main thread.
pub fn refuse(window: *const c_void) -> io::Result<()> {
    prism_window_refuse(window.addr())
        .then_some(())
        .ok_or_else(|| {
            let said = "this WebKit cannot be kept from reaching other computers";
            io::Error::new(io::ErrorKind::Unsupported, said)
        })
}
