// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Where a Mac puts a window of its own on one of the app's, which is AppKit's
//! to say: a program of Swift's that has one of each looks (`sheet.swift`).
#![cfg(target_os = "macos")]

use std::path::Path;
use std::process::Command;

#[test]
fn a_window_of_the_systems_stands_under_what_it_is_for() {
    let at = Path::new(env!("CARGO_MANIFEST_DIR"));
    let program = Path::new(env!("CARGO_TARGET_TMPDIR")).join("sheet");
    let compiled = Command::new("xcrun")
        .args(["--sdk", "macosx", "swiftc", "-parse-as-library"])
        .args(["-swift-version", "6", "-warnings-as-errors", "-o"])
        .arg(&program)
        .arg(at.join("swift/Places.swift"))
        .arg(at.join("tests/sheet.swift"))
        .status();
    assert!(compiled.expect("a Mac has a compiler").success());
    let ran = Command::new(&program).status();
    assert!(ran.expect("it was compiled").success());
}
