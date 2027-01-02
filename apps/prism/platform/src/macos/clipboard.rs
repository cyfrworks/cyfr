// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The Mac's clipboard (`swift/Clipboard.swift`).

use std::io;

#[expect(unsafe_code, reason = "AppKit is Swift's to call here")]
unsafe extern "C" {
    fn prism_copy(text: *const u8, length: usize, is_secret: bool) -> bool;
}

pub fn copy(text: &str) -> io::Result<()> {
    put(text, false)
}

pub fn copy_secret(text: &str) -> io::Result<()> {
    put(text, true)
}

#[expect(unsafe_code, reason = "AppKit is Swift's to call here")]
fn put(text: &str, is_secret: bool) -> io::Result<()> {
    // SAFETY: it reads the bytes of `text` before it returns.
    let is_there = unsafe { prism_copy(text.as_ptr(), text.len(), is_secret) };
    let refused = || io::Error::other("the Mac's clipboard did not take it");
    is_there.then_some(()).ok_or_else(refused)
}
