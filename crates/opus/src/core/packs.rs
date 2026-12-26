// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A person's packs as they are handed to Locus: which files make a set, the
//! name a set has, and the archive its copy there is put by
//! (`keeper_protocol.json`).
//!
//! An archive is a plain ustar. Its first entry is a manifest that says of
//! each file after it, in their order, what it is held to.

use std::collections::{BTreeMap, BTreeSet};

use prima::digest::Digest;
use serde::Serialize;

/// The most of a set, and of one pack in it.
const SET_FILES: usize = 8_192;
const SET_BYTES: u64 = 128 * 1024 * 1024;
const PACK_FILES: usize = 2_048;
const FILE_BYTES: u64 = 20_000_000;
const NAME_BYTES: usize = 240;
const PATH_BYTES: usize = 255;
const MANIFEST: &str = ".cyfr-packs.json";

const BLOCK: usize = 512;
/// A tar ends with two blocks of nothing.
pub(crate) const END: [u8; 2 * BLOCK] = [0; 2 * BLOCK];

/// One file of a set: `path` is `<pack>/<path in the pack>`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct File {
    pub(crate) path: String,
    pub(crate) size: u64,
    pub(crate) digest: Digest,
}

/// Whether `files` are a set Locus takes: each at a path of its own under a
/// pack, and none past a bound.
pub(crate) fn is_set(files: &[File]) -> bool {
    let mut packs: BTreeMap<&str, usize> = BTreeMap::new();
    let mut paths = BTreeSet::new();
    let mut bytes = 0_u64;
    for file in files {
        let Some((pack, path)) = file.path.split_once('/') else {
            return false;
        };
        let is_part = |part: &str| !matches!(part, "" | "." | "..") && !part.contains('\0');
        let stands = is_part(pack)
            && pack.len() <= NAME_BYTES
            && path.split('/').all(is_part)
            && path.len() <= PATH_BYTES
            && file.size <= FILE_BYTES
            && paths.insert(&*file.path);
        bytes = bytes.saturating_add(file.size);
        let of_pack = packs.entry(pack).or_default();
        *of_pack += 1;
        if !stands || *of_pack > PACK_FILES || bytes > SET_BYTES {
            return false;
        }
    }
    files.len() <= SET_FILES
}

/// What the set of `files` is called. The same files are the same set,
/// whatever order they come in.
pub(crate) fn name(files: &[File]) -> Digest {
    let mut lines: Vec<String> = files
        .iter()
        .map(|file| format!("{} {}\n", file.digest, file.path))
        .collect();
    lines.sort_unstable();
    Digest::of(format!("cyfr-packs/v1\n{}", lines.concat()).as_bytes())
}

/// Whether a file that begins so is one that is run.
pub(crate) fn is_run(begins: &[u8]) -> bool {
    begins.starts_with(b"#!")
}

/// What the manifest says of one file.
#[derive(Serialize)]
struct Line<'a> {
    size: u64,
    path: &'a str,
    sha256: String,
    executable: bool,
}

#[derive(Serialize)]
struct Manifest<'a> {
    files: Vec<Line<'a>>,
}

/// The archive's beginning: its manifest, whole, of each file and whether it
/// is run.
pub(crate) fn begins(files: &[(File, bool)]) -> Result<Vec<u8>, serde_json::Error> {
    let lines = files.iter().map(|(file, is_run)| Line {
        size: file.size,
        path: &file.path,
        sha256: file.digest.to_string(),
        executable: *is_run,
    });
    let manifest = serde_json::to_vec(&Manifest {
        files: lines.collect(),
    })?;
    let mut archive = head(MANIFEST, manifest.len() as u64, false);
    archive.extend(&manifest);
    archive.extend(padding(manifest.len() as u64));
    Ok(archive)
}

/// What stands before the `size` bytes of the file `path`.
pub(crate) fn head(path: &str, size: u64, is_run: bool) -> Vec<u8> {
    let mode = if is_run { 0o755 } else { 0o644 };
    if let Some((prefix, name)) = split(path) {
        return header(name, prefix, mode, size, b'0');
    }
    // A path no header holds is said before it, in a record of its own.
    let record = record("path", path);
    let mut head = header("PaxHeader", "", 0o644, record.len() as u64, b'x');
    head.extend(record.as_bytes());
    head.extend(padding(record.len() as u64));
    let name = path.rsplit('/').next().unwrap_or_default();
    let name = &name[..name.floor_char_boundary(100)];
    head.extend(header(name, "", mode, size, b'0'));
    head
}

/// What fills the last block of a file of `size` bytes.
pub(crate) fn padding(size: u64) -> impl Iterator<Item = u8> {
    let over = (size % BLOCK as u64) as usize;
    std::iter::repeat_n(0, (BLOCK - over) % BLOCK)
}

/// `path` as a header holds it, cut between two of its parts.
fn split(path: &str) -> Option<(&str, &str)> {
    if path.len() <= 100 {
        return Some(("", path));
    }
    let cuts = path.match_indices('/').map(|(at, _)| at);
    let mut split = cuts.map(|at| (&path[..at], &path[at + 1..]));
    split.find(|(prefix, name)| prefix.len() <= 155 && name.len() <= 100)
}

/// A record says its own length first, that number's digits among it.
fn record(key: &str, value: &str) -> String {
    let body = format!(" {key}={value}\n");
    let mut length = body.len();
    loop {
        let whole = body.len() + length.to_string().len();
        if whole == length {
            return format!("{length}{body}");
        }
        length = whole;
    }
}

fn header(name: &str, prefix: &str, mode: u64, size: u64, kind: u8) -> Vec<u8> {
    let mut block = Vec::with_capacity(BLOCK);
    let mut text = |field: &str, width: usize| {
        block.extend(field.as_bytes());
        block.extend(std::iter::repeat_n(0, width - field.len()));
    };
    text(name, 100);
    let octal = |number: u64, width: usize| format!("{number:0width$o}", width = width - 1);
    for (number, width) in [(mode, 8), (0, 8), (0, 8), (size, 12), (0, 12)] {
        text(&octal(number, width), width);
    }
    text("        ", 8);
    text(char::from(kind).encode_utf8(&mut [0; 4]), 1);
    text("", 100);
    text("ustar", 6);
    text("00", 2);
    text("", 64);
    text(&octal(0, 8), 8);
    text(&octal(0, 8), 8);
    text(prefix, 155);
    text("", 12);
    // The sum counts its own field as spaces.
    let sum: u64 = block.iter().map(|byte| u64::from(*byte)).sum();
    let sum = format!("{sum:06o}\0 ");
    block[148..156].copy_from_slice(sum.as_bytes());
    block
}

#[cfg(test)]
mod tests {
    use prima::testkit::{case_bytes, integer, text, vectors};

    use super::*;

    fn file(path: &str, bytes: &[u8]) -> File {
        File {
            path: path.to_owned(),
            size: bytes.len() as u64,
            digest: Digest::of(bytes),
        }
    }

    #[test]
    fn a_set_is_held_to_the_keeper_s_own_bounds() {
        let bounds = vectors("keeper_protocol").section("pack_bounds");
        let ours = [
            ("set_files", SET_FILES as u64),
            ("set_bytes", SET_BYTES),
            ("pack_files", PACK_FILES as u64),
            ("file_bytes", FILE_BYTES),
            ("name_bytes", NAME_BYTES as u64),
            ("path_bytes", PATH_BYTES as u64),
        ];
        for (name, bound) in ours {
            assert_eq!(integer(&bounds[name]), bound, "{name}");
        }
        assert_eq!(text(&bounds["manifest"]), MANIFEST);
        assert_eq!(bounds.as_object().unwrap().len(), ours.len() + 1);
    }

    /// The very bytes the keeper is held to read, with a path that no header
    /// holds.
    #[test]
    fn an_archive_is_written_as_the_keeper_reads_it() {
        let case = vectors("keeper_protocol").section("pack_archive");
        assert_eq!(case.as_object().unwrap().len(), 4);
        let data = text(&case["data"]).as_bytes();
        let path = format!("{}/{}", text(&case["pack"]), text(&case["path"]));
        let one = file(&path, data);
        assert!(is_set(std::slice::from_ref(&one)));
        let mut archive = begins(&[(one, false)]).unwrap();
        archive.extend(head(&path, data.len() as u64, false));
        archive.extend(data);
        archive.extend(padding(data.len() as u64));
        archive.extend(END);
        assert_eq!(archive, case_bytes(case, "archive"));
    }

    #[test]
    fn a_path_is_counted_as_the_keeper_counts_it() {
        let paths = vectors("keeper_protocol").section("pack_paths");
        assert_eq!(paths.as_object().unwrap().len(), 3);
        let pack = text(&paths["pack"]);
        for (section, held) in [("held", true), ("refused", false)] {
            let cases = paths[section].as_array().unwrap();
            assert!(!cases.is_empty());
            for path in cases {
                let one = file(&format!("{pack}/{}", text(path)), b"x");
                assert_eq!(is_set(&[one]), held, "{path}");
            }
        }
    }

    #[test]
    fn what_is_no_set_is_not_handed_over() {
        let of = |paths: &[&str]| {
            paths
                .iter()
                .map(|path| file(path, b"x"))
                .collect::<Vec<_>>()
        };
        assert!(is_set(&[]));
        assert!(is_set(&of(&["a/SKILL.md", "a/b/c", "b/SKILL.md"])));
        for paths in [
            &["a"][..],
            &["/a"],
            &["a/"],
            &["a//b"],
            &["a/../b"],
            &["../a"],
            &["a/./b"],
            &["a/b", "a/b"],
        ] {
            assert!(!is_set(&of(paths)), "{paths:?}");
        }
        let long = format!("{}/a", "n".repeat(NAME_BYTES + 1));
        assert!(!is_set(&of(&[&long])));
        let sized = |size| File {
            size,
            ..file("a/b", b"x")
        };
        assert!(is_set(&[sized(FILE_BYTES)]));
        assert!(!is_set(&[sized(FILE_BYTES + 1)]));
        let many = |packs: usize, each: usize| {
            let path = |at: usize| file(&format!("p{}/{at}", at % packs), b"x");
            is_set(&(0..packs * each).map(path).collect::<Vec<_>>())
        };
        assert!(many(1, PACK_FILES) && many(4, PACK_FILES));
        assert!(!many(1, PACK_FILES + 1) && !many(5, PACK_FILES));
        let heavy = |count: usize| {
            let one = |at| File {
                path: format!("p/{at}"),
                ..sized(FILE_BYTES)
            };
            is_set(&(0..count).map(one).collect::<Vec<_>>())
        };
        assert!(heavy(6) && !heavy(7));
    }

    #[test]
    fn a_set_is_called_by_its_files_and_not_by_their_order() {
        let (one, other) = (file("a/x", b"1"), file("a/y", b"2"));
        let set = name(&[one.clone(), other.clone()]);
        assert_eq!(set, name(&[other.clone(), one.clone()]));
        assert_ne!(set, name(std::slice::from_ref(&one)));
        assert_ne!(set, name(&[file("a/y", b"1"), file("a/x", b"2")]));
        assert!(is_run(b"#!/bin/sh\n") && !is_run(b"# !") && !is_run(b"#"));
    }
}
