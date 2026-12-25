// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What must be refused before anything runs: a secret let out by a trait,
//! one kind of id or limit taken for another, a connection said to have
//! come in by a listener that never accepted it, and I/O of any kind in
//! Prima.
//!
//! Each case under `ui/` is a program that must not compile, beside the
//! error it is refused with. `TRYBUILD=overwrite cargo test -p prima --test
//! compile_fail` writes the errors again after a compiler changes their
//! wording.
//!
//! `purity/io.rs` does everything `clippy.toml` says Prima may not, each
//! once, and Clippy under that file must refuse every one of them.
#![deny(clippy::wildcard_enum_match_arm)]
#![expect(
    clippy::disallowed_methods,
    clippy::disallowed_types,
    reason = "a test reads Prima's own rules and starts the lint that holds it to them"
)]

use std::collections::BTreeSet;
use std::path::Path;
use std::process::Command;

#[test]
fn what_must_not_compile_does_not() {
    trybuild::TestCases::new().compile_fail("tests/ui/*.rs");
}

/// What Clippy, under Prima's `clippy.toml`, refuses in `planted`: every
/// path it names as disallowed, and whether it refused the file.
fn refused_in(planted: &str) -> (BTreeSet<String>, bool) {
    let prima = Path::new(env!("CARGO_MANIFEST_DIR"));
    // The Clippy of the toolchain this was built with, which is beside its
    // Cargo: a path's own may be another's.
    let beside_cargo = Path::new(env!("CARGO")).with_file_name("clippy-driver");
    let clippy = if beside_cargo.is_file() {
        beside_cargo
    } else {
        "clippy-driver".into()
    };
    let checked = Command::new(clippy)
        .env("CLIPPY_CONF_DIR", prima)
        .args(["--edition=2024", "--crate-type=lib", "--emit=metadata"])
        .args([
            "--error-format=short",
            "--out-dir",
            env!("CARGO_TARGET_TMPDIR"),
        ])
        // Nothing but the three lints that read the file decides.
        .args(["-Awarnings", "-Aclippy::all"])
        .args(["-Dclippy::disallowed_methods", "-Dclippy::disallowed_types"])
        .arg("-Dclippy::disallowed_macros")
        .arg(prima.join("tests/purity").join(planted))
        .output()
        .expect("Clippy is installed beside the compiler: `rustup component add clippy`");
    let said = String::from_utf8_lossy(&checked.stderr);
    let refused = said
        .lines()
        .filter_map(|line| line.split_once("use of a disallowed ")?.1.split('`').nth(1))
        .map(str::to_owned)
        .collect();
    (refused, !checked.status.success())
}

/// Every path `clippy.toml` lists, read as Clippy reads the file: a rule is
/// a path alone or a table that names one, however it is laid out.
fn listed() -> BTreeSet<String> {
    let rules = Path::new(env!("CARGO_MANIFEST_DIR")).join("clippy.toml");
    let rules = std::fs::read_to_string(rules).expect("Prima has its rules");
    let rules: toml::Table = rules.parse().expect("its rules are TOML");
    let mut listed = BTreeSet::new();
    for (list, rules) in &rules {
        // Nothing else is set here: a list this does not know is a rule
        // it would not hold.
        assert!(
            [
                "disallowed-methods",
                "disallowed-types",
                "disallowed-macros"
            ]
            .contains(&list.as_str()),
            "{list} is no list of what is disallowed"
        );
        for rule in rules.as_array().expect("a list of rules") {
            let path = match rule {
                toml::Value::String(path) => path,
                toml::Value::Table(rule) => rule["path"].as_str().expect("a rule names a path"),
                toml::Value::Integer(_)
                | toml::Value::Float(_)
                | toml::Value::Boolean(_)
                | toml::Value::Datetime(_)
                | toml::Value::Array(_) => panic!("{list} holds what is no rule: {rule}"),
            };
            assert!(listed.insert(path.to_owned()), "{path} is listed twice");
        }
    }
    listed
}

#[test]
fn what_does_io_is_refused_by_primas_rules() {
    let listed = listed();
    for of_each_kind in [
        "std::fs::read",
        "std::fs::File",
        "std::path::Path::exists",
        "std::net::TcpStream",
        "std::net::ToSocketAddrs::to_socket_addrs",
        "std::os::unix::net::UnixStream",
        "std::os::unix::fs::PermissionsExt",
        "std::io::stdout",
        "std::println",
        "std::env::var",
        "std::time::SystemTime",
        "std::thread::Builder::spawn",
        "std::collections::HashMap",
    ] {
        assert!(listed.contains(of_each_kind), "no rule for {of_each_kind}");
    }

    let (refused, is_refused) = refused_in("io.rs");
    assert!(is_refused, "the planted I/O passed");
    let unrefused: Vec<_> = listed.difference(&refused).collect();
    assert!(
        unrefused.is_empty(),
        "listed and not refused: {unrefused:?}"
    );
    let unlisted: Vec<_> = refused.difference(&listed).collect();
    assert!(unlisted.is_empty(), "refused and not listed: {unlisted:?}");

    // What Prima does use of the same modules is refused by none of it.
    assert_eq!(refused_in("pure.rs"), (BTreeSet::new(), false));
}
