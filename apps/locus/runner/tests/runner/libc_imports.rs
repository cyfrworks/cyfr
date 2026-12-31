// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The built runner's libc imports, held to the list beside its filter
//! (`cyfr_runner::filter::LIBC_IMPORTS`): every symbol the binary imports is
//! accounted for there, with the system calls it makes and, for each, the
//! filter's list or why a running runner never reaches it. A dependency or
//! toolchain that brings a new import fails this until someone accounts for
//! it. The binary's own call sites (rustix's and std's raw calls) are not
//! imports: no test holds them, only a reading of the binary.
//!
//! The imports are read from the ELF's dynamic symbol table, the undefined
//! ones, with no tool and no dependency.
//!
//! The binary read is the one `CYFR_TEST_RUNNER_BINARY` names when it names
//! one, or else the one this test build built (`CARGO_BIN_EXE_cyfr-runner`),
//! whose profile and features are the tests', and which `scripts/runner.sh` has
//! abort at a panic as the one that ships does. suites.yml's runner job also
//! names the release binary its architecture's runner-build job built
//! (`scripts/runner.sh pair`), built as the Locus image builds the one it
//! ships: so the list holds for both, on amd64 and arm64.

use cyfr_runner::filter::{self, Reach};

fn u16_at(bytes: &[u8], at: usize) -> usize {
    usize::from(u16::from_le_bytes(
        bytes[at..at + 2].try_into().expect("two bytes"),
    ))
}

fn u32_at(bytes: &[u8], at: usize) -> usize {
    u32::from_le_bytes(bytes[at..at + 4].try_into().expect("four bytes")) as usize
}

fn u64_at(bytes: &[u8], at: usize) -> usize {
    usize::try_from(u64::from_le_bytes(
        bytes[at..at + 8].try_into().expect("eight bytes"),
    ))
    .expect("an offset")
}

/// The undefined symbols of a little-endian ELF64 file's `.dynsym`.
fn imports(bytes: &[u8]) -> Vec<String> {
    assert_eq!(&bytes[..4], b"\x7fELF", "an ELF file");
    assert_eq!(bytes[4], 2, "ELF64");
    assert_eq!(bytes[5], 1, "little-endian");
    let (sections, entry, count) = (
        u64_at(bytes, 0x28),
        u16_at(bytes, 0x3a),
        u16_at(bytes, 0x3c),
    );
    let section = |n: usize| &bytes[sections + n * entry..sections + (n + 1) * entry];
    const SHT_DYNSYM: usize = 11;
    let dynsym = (0..count)
        .map(section)
        .find(|header| u32_at(header, 4) == SHT_DYNSYM)
        .expect("a .dynsym");
    let strings = section(u32_at(dynsym, 0x28));
    let (names_at, names_size) = (u64_at(strings, 0x18), u64_at(strings, 0x20));
    let names = &bytes[names_at..names_at + names_size];
    let (symbols_at, size, each) = (
        u64_at(dynsym, 0x18),
        u64_at(dynsym, 0x20),
        u64_at(dynsym, 0x38),
    );
    let mut out = Vec::new();
    for symbol in bytes[symbols_at..symbols_at + size].chunks_exact(each) {
        let name = u32_at(symbol, 0);
        let undefined = u16_at(symbol, 6) == 0;
        if name != 0 && undefined {
            let end = names[name..]
                .iter()
                .position(|b| *b == 0)
                .expect("a name's end");
            out.push(String::from_utf8_lossy(&names[name..name + end]).into_owned());
        }
    }
    out.sort();
    out.dedup();
    out
}

#[test]
fn every_libc_import_of_the_runner_is_accounted_for_beside_its_filter() {
    let binary = std::env::var_os("CYFR_TEST_RUNNER_BINARY").map_or_else(
        || std::path::PathBuf::from(env!("CARGO_BIN_EXE_cyfr-runner")),
        std::path::PathBuf::from,
    );
    let bytes = std::fs::read(&binary)
        .unwrap_or_else(|error| panic!("the built runner {}: {error}", binary.display()));
    let imported = imports(&bytes);
    assert!(imported.len() > 50, "{imported:?}");
    let known: Vec<&str> = filter::LIBC_IMPORTS.iter().map(|(name, _)| *name).collect();
    let unknown: Vec<&String> = imported
        .iter()
        .filter(|name| !known.contains(&name.as_str()))
        .collect();
    assert!(
        unknown.is_empty(),
        "the runner imports {unknown:?}, which LIBC_IMPORTS beside its filter does not account for: \
         name each with the calls it makes, and list them or say why a running runner never makes them"
    );
}

#[test]
fn every_call_an_import_makes_after_the_install_is_on_the_filters_list() {
    let listed: Vec<&str> = filter::allowed().iter().map(|call| call.name).collect();
    for (name, reach) in filter::LIBC_IMPORTS {
        if let Reach::Calls(calls) = reach {
            for call in *calls {
                assert!(
                    listed.contains(call),
                    "{name} makes {call}, which the filter does not list"
                );
            }
        }
    }
    let mut names: Vec<&str> = filter::LIBC_IMPORTS.iter().map(|(name, _)| *name).collect();
    let total = names.len();
    names.sort_unstable();
    names.dedup();
    assert_eq!(names.len(), total, "an import accounted for twice");
}
