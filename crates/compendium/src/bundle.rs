// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Files kept as one: a tincture's and a source tree's.
//!
//! A bundle is a tar archive with one spelling: the files in the order of
//! their paths, and nothing of who wrote them or when. So the same files are
//! the same bytes, and what they hash to names them. What a registry sends
//! may be spelt another way, and is read the same.

use std::collections::BTreeMap;
use std::io::{Read, Write};

use flate2::Compression;
use flate2::read::GzDecoder;
use flate2::write::GzEncoder;
use prima::{Class, Reason, Refusal};

/// Files by their path below a root.
pub(crate) type Files = BTreeMap<String, Vec<u8>>;

const INVALID: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("archive_invalid"),
    "The archive is not one CYFR reads.",
);
pub(crate) const TOO_LARGE: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("entry_too_large"),
    "The entry is too large.",
);

const BLOCK: usize = 512;
/// A path a header holds by itself. A longer one is written before it.
const NAME: usize = 100;
const MAX_PATH_BYTES: usize = 1_024;
const MAX_SEGMENTS: usize = 32;
const MAX_SEGMENT_BYTES: usize = 240;

/// What a set of files may come to.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Bounds {
    pub(crate) files: usize,
    pub(crate) file_bytes: usize,
    pub(crate) bytes: usize,
}

impl Bounds {
    pub(crate) fn hold(self, files: &Files) -> Result<(), Refusal> {
        let all = files.values().try_fold(0_usize, |all, bytes| {
            let fits = bytes.len() <= self.file_bytes;
            all.checked_add(bytes.len())
                .filter(|all| fits && *all <= self.bytes)
        });
        (files.len() <= self.files && all.is_some())
            .then_some(())
            .ok_or(TOO_LARGE)
    }

    /// The most bytes an archive of so much spans.
    pub(crate) fn archive(self) -> usize {
        let headers = self.files.saturating_mul(4 * BLOCK + MAX_PATH_BYTES);
        self.bytes.saturating_add(headers).saturating_add(2 * BLOCK)
    }
}

/// Whether `path` stays below its root however it is spelt: no root, no
/// parent, nothing encoded as one, and nothing a shell or another system
/// reads as a separator.
pub(crate) fn is_path(path: &str) -> bool {
    let segment = |segment: &str| {
        (1..=MAX_SEGMENT_BYTES).contains(&segment.len())
            && segment != "."
            && !segment.contains("..")
            && !segment.contains('%')
            && !segment.contains('\\')
            && !segment.chars().any(char::is_control)
    };
    path.len() <= MAX_PATH_BYTES
        && path.split('/').count() <= MAX_SEGMENTS
        && path.split('/').all(segment)
}

/// `files` as one archive.
pub(crate) fn write(files: &Files) -> Vec<u8> {
    let mut archive = Vec::new();
    for (path, bytes) in files {
        if path.len() > NAME {
            let record = long_path(path);
            member(&mut archive, "path", b'x', &record);
        }
        member(&mut archive, path, b'0', bytes);
    }
    archive.resize(archive.len() + 2 * BLOCK, 0);
    archive
}

/// The extended header that names a path a header has no room for. Its
/// length counts itself.
fn long_path(path: &str) -> Vec<u8> {
    let rest = format!(" path={path}\n");
    let mut length = rest.len() + 1;
    while length != rest.len() + length.to_string().len() {
        length = rest.len() + length.to_string().len();
    }
    format!("{length}{rest}").into_bytes()
}

fn member(archive: &mut Vec<u8>, path: &str, kind: u8, bytes: &[u8]) {
    let mut header = [0_u8; BLOCK];
    let mut put = |at: usize, text: &[u8]| {
        for (into, byte) in header.iter_mut().skip(at).zip(text) {
            *into = *byte;
        }
    };
    // As much of it as there is room for, cut between characters.
    let name = &path[..path.floor_char_boundary(NAME)];
    put(0, name.as_bytes());
    put(100, b"0000644\0");
    put(108, b"0000000\0");
    put(116, b"0000000\0");
    put(124, format!("{:011o}\0", bytes.len()).as_bytes());
    put(136, b"00000000000\0");
    put(148, b"        ");
    put(156, &[kind]);
    put(257, b"ustar\x0000");
    let sum: u32 = header.iter().map(|byte| u32::from(*byte)).sum();
    for (into, byte) in header
        .iter_mut()
        .skip(148)
        .zip(format!("{sum:06o}\0 ").bytes())
    {
        *into = byte;
    }
    archive.extend_from_slice(&header);
    archive.extend_from_slice(bytes);
    archive.resize(archive.len().next_multiple_of(BLOCK), 0);
}

/// The text of a header's field, as far as its end.
fn field(header: &[u8], at: usize, len: usize) -> Result<&str, Refusal> {
    let field = header.get(at..at + len).ok_or(INVALID)?;
    let text = field.split(|byte| *byte == 0).next().unwrap_or_default();
    std::str::from_utf8(text).map_err(|_| INVALID)
}

fn octal(header: &[u8], at: usize, len: usize) -> Result<usize, Refusal> {
    let text = field(header, at, len)?.trim_matches(' ');
    if text.is_empty() || !text.bytes().all(|b| (b'0'..=b'7').contains(&b)) {
        return Err(INVALID);
    }
    usize::from_str_radix(text, 8).map_err(|_| INVALID)
}

/// The path an extended header names, if it names one. It may say other
/// things of a file, none of which is kept, but no other size.
fn named_path(record: &[u8]) -> Result<Option<String>, Refusal> {
    let (mut rest, mut path) = (record, None);
    while !rest.is_empty() {
        let space = rest.iter().position(|byte| *byte == b' ').ok_or(INVALID)?;
        let digits = std::str::from_utf8(&rest[..space]).map_err(|_| INVALID)?;
        let length: usize = digits.parse().map_err(|_| INVALID)?;
        let said = rest.get(space + 1..length).ok_or(INVALID)?;
        let said = std::str::from_utf8(said).map_err(|_| INVALID)?;
        let said = said.strip_suffix('\n').ok_or(INVALID)?;
        match said.split_once('=').ok_or(INVALID)? {
            ("path", named) => path = Some(named.to_owned()),
            ("size", _) => return Err(INVALID),
            _ => {}
        }
        rest = rest.get(length..).ok_or(INVALID)?;
    }
    Ok(path)
}

/// The files of `archive`, none of which is given twice.
pub(crate) fn read(archive: &[u8], bounds: Bounds) -> Result<Files, Refusal> {
    let mut files = Files::new();
    each(archive, bounds, |path, bytes| {
        let twice = files.insert(path, bytes.to_vec()).is_some();
        (!twice).then_some(()).ok_or(INVALID)
    })?;
    Ok(files)
}

/// The file at `wanted` in `archive`, and no copy of any other.
pub(crate) fn file(
    archive: &[u8],
    bounds: Bounds,
    wanted: &str,
) -> Result<Option<Vec<u8>>, Refusal> {
    let mut found = None;
    each(archive, bounds, |path, bytes| {
        if path == wanted {
            found = Some(bytes);
        }
        Ok(())
    })?;
    Ok(found.map(<[u8]>::to_vec))
}

/// Has `takes` have each file of `archive`. A folder is nothing by itself, a
/// link or a device refuses the whole, and so does a path that leaves the root
/// or more than `bounds`.
fn each<'a>(
    archive: &'a [u8],
    bounds: Bounds,
    mut takes: impl FnMut(String, &'a [u8]) -> Result<(), Refusal>,
) -> Result<(), Refusal> {
    let (mut rest, mut long) = (archive, None);
    let (mut count, mut all) = (0_usize, 0_usize);
    loop {
        // One that ends without its two empty blocks was cut off.
        let (header, after) = rest.split_at_checked(BLOCK).ok_or(INVALID)?;
        if header.iter().all(|byte| *byte == 0) {
            return if long.is_none() { Ok(()) } else { Err(INVALID) };
        }
        let sum: u32 = header.iter().enumerate().fold(0, |sum, (at, byte)| {
            sum + u32::from(if (148..156).contains(&at) {
                b' '
            } else {
                *byte
            })
        });
        if octal(header, 148, 8)? != sum as usize {
            return Err(INVALID);
        }
        let size = octal(header, 124, 12)?;
        let kind = header[156];
        let most = if matches!(kind, b'x' | b'g' | b'L') {
            4 * MAX_PATH_BYTES
        } else {
            bounds.file_bytes
        };
        if size > most {
            return Err(TOO_LARGE);
        }
        let bytes = after.get(..size).ok_or(INVALID)?;
        rest = after.get(size.next_multiple_of(BLOCK)..).ok_or(INVALID)?;
        match kind {
            b'x' => long = named_path(bytes)?.or(long),
            // Said of every file after it: a path is said of one.
            b'g' => {
                if named_path(bytes)?.is_some() {
                    return Err(INVALID);
                }
            }
            b'L' => long = Some(field(bytes, 0, bytes.len())?.to_owned()),
            b'5' => long = None,
            b'0' | 0 => {
                // What an extended header names is the whole of it, and the
                // name beside it only as much as another writer had room for.
                let path = match long.take() {
                    Some(path) => path,
                    None => {
                        let (name, prefix) = (field(header, 0, NAME)?, field(header, 345, 155)?);
                        if prefix.is_empty() {
                            name.to_owned()
                        } else {
                            format!("{prefix}/{name}")
                        }
                    }
                };
                let path = path.strip_prefix("./").unwrap_or(&path).to_owned();
                all += size;
                count += 1;
                if count > bounds.files || all > bounds.bytes {
                    return Err(TOO_LARGE);
                }
                if !is_path(&path) {
                    return Err(INVALID);
                }
                takes(path, bytes)?;
            }
            _ => return Err(INVALID),
        }
    }
}

/// `bytes`, compressed as a registry keeps a layer. The same bytes are the
/// same layer.
pub(crate) fn pack(bytes: &[u8]) -> Result<Vec<u8>, Refusal> {
    const UNWRITTEN: Refusal = Refusal::new(
        Class::Internal,
        Reason::new("archive_unwritten"),
        "Something went wrong.",
    );
    let mut packed = GzEncoder::new(Vec::new(), Compression::default());
    packed.write_all(bytes).map_err(|_| UNWRITTEN)?;
    packed.finish().map_err(|_| UNWRITTEN)
}

/// What `packed` holds, if that is no more than `most` bytes: what comes
/// after them is never made.
pub(crate) fn unpack(packed: &[u8], most: usize) -> Result<Vec<u8>, Refusal> {
    let mut bytes = Vec::new();
    let read = GzDecoder::new(packed)
        .take(most as u64 + 1)
        .read_to_end(&mut bytes);
    read.map_err(|_| INVALID)?;
    (bytes.len() <= most).then_some(bytes).ok_or(TOO_LARGE)
}

#[cfg(test)]
mod tests {
    use prima::testkit::vectors;

    use super::*;

    #[test]
    fn a_long_path_of_any_characters_is_read_back_whoever_cut_it() {
        const ROOM: Bounds = Bounds {
            files: 4,
            file_bytes: 16,
            bytes: 64,
        };
        let (long, deep) = (format!("{}é.js", "a".repeat(99)), "é/".repeat(31) + "é.js");
        let files = self::files([(&long, b"one"), (&deep, b"two")]);
        let archive = write(&files);
        assert_eq!(read(&archive, ROOM).unwrap(), files);
        // One by itself is the one that is asked for.
        for (path, bytes) in &files {
            assert_eq!(file(&archive, ROOM, path).unwrap().as_ref(), Some(bytes));
        }
        assert_eq!(file(&archive, ROOM, "a"), Ok(None));
        // The short name of a whole archive is text, for whoever reads it.
        let named = archive
            .chunks(BLOCK)
            .filter(|it| it.get(257..262) == Some(b"ustar"));
        assert!(named.clone().count() >= 3);
        assert!(named.clone().all(|header| field(header, 0, NAME).is_ok()));

        // Another writer cuts the name within a character.
        let mut cut = Vec::new();
        member(&mut cut, "path", b'x', &long_path(&long));
        let at = cut.len();
        member(&mut cut, &long, b'0', b"one");
        cut[at + 99] = 0xc3;
        cut[at + 148..at + 156].copy_from_slice(b"        ");
        let sum: u32 = cut[at..at + BLOCK]
            .iter()
            .map(|byte| u32::from(*byte))
            .sum();
        cut[at + 148..at + 156].copy_from_slice(format!("{sum:06o}\0 ").as_bytes());
        cut.resize(cut.len() + 2 * BLOCK, 0);
        assert_eq!(read(&cut, ROOM).unwrap(), self::files([(&long, b"one")]));
    }

    const BOUNDS: Bounds = Bounds {
        files: 4,
        file_bytes: 2_000,
        bytes: 3_000,
    };

    fn files<const N: usize>(files: [(&str, &[u8]); N]) -> Files {
        files
            .into_iter()
            .map(|(path, bytes)| (path.to_owned(), bytes.to_vec()))
            .collect()
    }

    #[test]
    fn files_are_one_archive_whatever_they_were_read_from() {
        let long = format!("{}deep.txt", "folder/".repeat(20));
        let held = files([("index.html", b"<p>"), ("a/b.css", b""), (&long, &[7; 513])]);
        let archive = write(&held);
        assert_eq!(read(&archive, BOUNDS), Ok(held.clone()));
        assert_eq!(write(&read(&archive, BOUNDS).unwrap()), archive);
        assert_eq!(unpack(&pack(&archive).unwrap(), 100_000), Ok(archive));
        assert!(BOUNDS.archive() >= write(&held).len());
    }

    #[test]
    fn an_archive_past_a_bound_is_refused() {
        let too_large = |held: &Files| read(&write(held), BOUNDS).unwrap_err().reason;
        let one = files([("a", &[0; 2_001])]);
        let all = files([("a", &[0; 1_600]), ("b", &[0; 1_600])]);
        let many = files([("a", b""), ("b", b""), ("c", b""), ("d", b""), ("e", b"")]);
        for held in [one, all, many] {
            assert_eq!(too_large(&held).as_str(), "entry_too_large");
            assert!(BOUNDS.hold(&held).is_err());
        }
        let bomb = pack(&vec![0; 1_000_000]).unwrap();
        assert!(bomb.len() < 2_000);
        assert_eq!(
            unpack(&bomb, 10_000).unwrap_err().reason.as_str(),
            "entry_too_large"
        );
    }

    #[test]
    fn a_member_that_is_no_file_of_the_root_refuses_the_whole() {
        for path in [
            "../up",
            "/root",
            "a/../../b",
            "a//b",
            "a\\b",
            "%2e%2e/a",
            ".",
        ] {
            let mut archive = Vec::new();
            member(&mut archive, path, b'0', b"x");
            archive.resize(archive.len() + 2 * BLOCK, 0);
            assert!(read(&archive, BOUNDS).is_err(), "{path}");
        }
        for kind in *b"1236" {
            let mut archive = Vec::new();
            member(&mut archive, "link", kind, b"");
            archive.resize(archive.len() + 2 * BLOCK, 0);
            assert!(read(&archive, BOUNDS).is_err());
        }
        // Twice the same path, and one cut off anywhere.
        let mut twice = Vec::new();
        member(&mut twice, "a", b'0', b"1");
        member(&mut twice, "a", b'0', b"2");
        twice.resize(twice.len() + 2 * BLOCK, 0);
        assert!(read(&twice, BOUNDS).is_err());
        let whole = write(&files([("a", b"one")]));
        for end in 0..=whole.len() - 2 * BLOCK {
            assert!(read(&whole[..end], BOUNDS).is_err(), "{end}");
        }
    }

    #[test]
    fn a_path_the_builds_service_refuses_is_refused_here() {
        let mut refused = 0;
        for case in vectors("locus_builds").cases("paths") {
            // One made by a grammar is spelt out by the service's own test.
            let Some(path) = case["path"].as_str() else {
                continue;
            };
            if !case["refusal"].is_null() {
                assert!(!is_path(path), "{path:?}");
                refused += 1;
            }
        }
        assert!(refused > 10);
        assert!(is_path("src/app/[id].tsx") && is_path("a b/c.txt"));
    }
}
