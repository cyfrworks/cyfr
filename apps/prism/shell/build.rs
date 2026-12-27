// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Declares every command of the program, which is what makes each of them
//! denied until a capability grants it. A program that registers a command
//! this does not declare is not built.
#![forbid(unsafe_code)]

use prism_host::commands::{Command, handlers_of};

/// The commands `Command::ALL` names, in the form the framework asks for.
const DECLARED: &[&str] = &{
    let mut names = [""; Command::ALL.len()];
    let mut at = 0;
    while at < names.len() {
        names[at] = Command::ALL[at].name();
        at += 1;
    }
    names
};

fn main() {
    const HANDLERS: &str = "src/lib.rs";
    println!("cargo:rerun-if-changed={HANDLERS}");
    let source = std::fs::read_to_string(HANDLERS).expect("the program's own source is here");
    let registered = handlers_of(&source).expect("the program registers its commands in one place");
    assert_eq!(
        registered, DECLARED,
        "each command is declared, and no other is registered"
    );

    let manifest = tauri_build::AppManifest::new().commands(DECLARED);
    let attributes = tauri_build::Attributes::new().app_manifest(manifest);
    tauri_build::try_build(attributes).expect("the program's capabilities resolve");
}
