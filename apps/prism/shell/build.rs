// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Declares every command of the program, which is what makes each of them
//! denied until a capability grants it. A program that registers a command
//! this does not declare is not built, and nor is one of no release.
#![forbid(unsafe_code)]

use std::path::Path;

use prism_host::commands::{Command, MAIN, SYSTEM, document_of, handlers_of};
use prism_host::release::named;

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

    const DECLARES: &str = "../../../Cargo.toml";
    println!("cargo:rerun-if-changed={DECLARES}");
    let tree = std::fs::read_to_string(DECLARES).expect("the tree declares its release");
    let tree: toml::Table = tree.parse().expect("it is TOML");
    let version = tree["workspace"]["package"]["version"].as_str();
    let release = version
        .and_then(named)
        .expect("the tree declares a release");
    println!("cargo:rustc-env=CYFR_RELEASE={release}");

    // Both documents and what they read, embedded as the framework expands its
    // configuration into the program.
    const DOCUMENTS: &str = "../../../web/prism/native";
    println!("cargo:rerun-if-changed={DOCUMENTS}");
    for webview in [MAIN, SYSTEM] {
        let document = document_of(webview).expect("each WebView has a document");
        assert!(
            Path::new(DOCUMENTS).join(document).is_file(),
            "{DOCUMENTS}/{document} is not built: `npm ci` and `node build.mjs`, in web/prism"
        );
    }

    // The oldest macOS it is linked for, which the framework says for a package
    // alone. Linked for an older one, it would look for a part of Swift's
    // library beside itself, and not start.
    if let Ok(oldest) = std::env::var("DEP_PRISM_PLATFORM_SWIFT_OLDEST_MACOS") {
        println!("cargo:rustc-env=MACOSX_DEPLOYMENT_TARGET={oldest}");
    }

    // An X server is asked who has the keyboard (`platform/src/linux/front.rs`), by the
    // library that GTK brings for it.
    if std::env::var("CARGO_CFG_TARGET_OS").is_ok_and(|it| it == "linux") {
        println!("cargo:rustc-link-lib=X11");
    }

    let manifest = tauri_build::AppManifest::new().commands(DECLARED);
    let attributes = tauri_build::Attributes::new().app_manifest(manifest);
    tauri_build::try_build(attributes).expect("the program's capabilities resolve");
}
