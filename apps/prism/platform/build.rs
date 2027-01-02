// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Compiles `swift/` into the crate where it is built for a Mac: what macOS
//! offers to Swift alone is called there, behind functions of C's kind. It
//! takes the compiler of Xcode's command-line tools and no package.
#![forbid(unsafe_code)]

use std::path::{Path, PathBuf};
use std::process::Command;

const SOURCES: &str = "swift";

/// What the package says of itself: what the app is called, and the oldest macOS
/// it is for.
const PACKAGE: &str = "../shell/tauri.conf.json";

/// What `command` prints. A build without it is none.
fn run(command: &mut Command) -> String {
    let output = command.output();
    let output = output.unwrap_or_else(|why| panic!("{command:?}: {why}"));
    let said = String::from_utf8_lossy(&output.stderr);
    assert!(output.status.success(), "{command:?} failed:\n{said}");
    String::from_utf8(output.stdout).expect("it prints text")
}

fn main() {
    println!("cargo:rerun-if-changed={SOURCES}");
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }
    let sources = std::fs::read_dir(SOURCES).expect("the Swift is here");
    let mut sources: Vec<PathBuf> = sources
        .map(|source| source.expect("the folder can be read").path())
        .collect();
    sources.sort();
    println!("cargo:rerun-if-changed={PACKAGE}");
    let says = |what| {
        let mut asked = Command::new("plutil");
        asked.args(["-extract", what, "raw", "-o", "-", PACKAGE]);
        run(&mut asked).trim().to_owned()
    };
    let oldest = says("bundle.macOS.minimumSystemVersion");
    // Rust links a program for an older one, where not all of Swift's own
    // library is a part of the system. What links this is told too.
    println!("cargo:rustc-env=MACOSX_DEPLOYMENT_TARGET={oldest}");
    println!("cargo:oldest_macos={oldest}");
    let out = std::env::var("OUT_DIR").expect("a build script has a folder");
    // `prism_host::app::NAME`, for what is Swift's.
    let name = Path::new(&out).join("Name.swift");
    let line = format!("let appName = \"{}\"\n", says("identifier"));
    std::fs::write(&name, line).expect("the folder can be written");
    sources.push(name);
    run(Command::new("xcrun")
        .args(["--sdk", "macosx", "swiftc", "-emit-library", "-static"])
        .args(["-parse-as-library", "-whole-module-optimization", "-O"])
        .args(["-swift-version", "6", "-warnings-as-errors"])
        .args(["-module-name", "PrismPlatform"])
        .args(["-target", &format!("arm64-apple-macosx{oldest}")])
        .arg("-o")
        .arg(Path::new(&out).join("libprism_platform_swift.a"))
        .args(sources));
    println!("cargo:rustc-link-search=native={out}");
    println!("cargo:rustc-link-lib=static=prism_platform_swift");
    // Swift's own library is the system's, and is linked by its stub there.
    let sdk = run(Command::new("xcrun").args(["--sdk", "macosx", "--show-sdk-path"]));
    println!(
        "cargo:rustc-link-search=native={}/usr/lib/swift",
        sdk.trim()
    );
}
