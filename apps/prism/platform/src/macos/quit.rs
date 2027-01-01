// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whoever quits the program from outside of its windows (`swift/Quit.swift`).

#[expect(unsafe_code, reason = "AppKit is Swift's to call here")]
unsafe extern "C" {
    safe fn prism_program_quits(ends: extern "C" fn() -> bool);
}

/// Has `ends` called each time that a person quits the program from outside of
/// its windows, as in the Dock, which says whether it ends by that. As their
/// session at the Mac ends it is not asked, and the program ends. It is called
/// on the main thread once the program has started, and so is `ends`.
pub fn quits(ends: extern "C" fn() -> bool) {
    prism_program_quits(ends);
}
