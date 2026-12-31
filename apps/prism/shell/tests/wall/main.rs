// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a page is kept from by the windows the shell makes, tried on a Mac and
//! on Windows as they run: by the screen's own pointer and keys, and seen on
//! the screen. Each try is a process of its own, so nothing one leaves open is
//! in the way of the next. On Linux there is no screen where this is tested,
//! and `prism-app-proof` tries it on the package.
#![forbid(unsafe_code)]

#[cfg(any(target_os = "macos", windows))]
mod tries;

fn main() {
    #[cfg(any(target_os = "macos", windows))]
    tries::main();
}
