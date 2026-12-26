// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A page the home puts into a window: its files, handed over laid end to
//! end in parts, which the browser then answers the page from.

use std::collections::BTreeSet;

use prima::json::{Members, Value, object};

use super::message::{Bytes, Part, ToDriver};
use super::{PUT_MAX_BYTES, PUT_MAX_FILES, PUT_PART_BYTES};

/// One file of a page.
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct PutFile {
    /// Relative to the page's root.
    pub(crate) path: String,
    pub(crate) content_type: String,
    pub(crate) bytes: Vec<u8>,
}

/// The files of a page the driver takes.
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct Put {
    /// The path of the page's address.
    root: String,
    /// The file it is answered with there.
    entry: String,
    files: Vec<PutFile>,
}

/// Why files are no page the driver takes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum NotPut {
    /// They are more, or more bytes, than one put holds.
    TooLarge,
    /// The root is no path, a file has none under it or another's, or the
    /// entry is none of them.
    Malformed,
}

impl Put {
    pub(crate) fn of(root: String, entry: String, files: Vec<PutFile>) -> Result<Self, NotPut> {
        let bytes = files.iter().map(|file| file.bytes.len()).sum::<usize>();
        if files.len() > PUT_MAX_FILES || bytes > PUT_MAX_BYTES {
            return Err(NotPut::TooLarge);
        }
        let paths: BTreeSet<&str> = files.iter().map(|file| &*file.path).collect();
        let is_rooted = root.strip_prefix('/').is_some_and(is_path);
        let stands = is_rooted
            && paths.len() == files.len()
            && paths.iter().copied().all(is_path)
            && paths.contains(&*entry);
        stands
            .then_some(Self { root, entry, files })
            .ok_or(NotPut::Malformed)
    }

    /// What a request says of it.
    pub(super) fn manifest(&self) -> Members {
        let files = self.files.iter().map(|file| {
            object([
                ("path", file.path.as_str().into()),
                ("type", file.content_type.as_str().into()),
                ("size", (file.bytes.len() as u64).into()),
            ])
        });
        [
            ("root".to_owned(), self.root.as_str().into()),
            ("entry".to_owned(), self.entry.as_str().into()),
            ("files".to_owned(), Value::List(files.collect())),
        ]
        .into()
    }

    /// How many parts its bytes are.
    pub(super) fn parts(&self) -> u64 {
        let bytes: usize = self.files.iter().map(|file| file.bytes.len()).sum();
        bytes.div_ceil(PUT_PART_BYTES) as u64
    }

    /// Part `seq` of the request `id`, or none past the last.
    fn part(&self, id: u64, seq: u64) -> Option<Part> {
        let from = usize::try_from(seq).ok()?.checked_mul(PUT_PART_BYTES)?;
        let mut before = 0;
        let mut part = Vec::new();
        for file in &self.files {
            let room = PUT_PART_BYTES - part.len();
            let at = from.saturating_sub(before).min(file.bytes.len());
            let end = (at + room).min(file.bytes.len());
            part.extend(&file.bytes[at..end]);
            before += file.bytes.len();
        }
        let part = Some(part).filter(|part| !part.is_empty())?;
        Some(Part {
            id,
            seq,
            part: Bytes(part),
        })
    }
}

/// Whether `path` names a file under a root and nothing out of it.
fn is_path(path: &str) -> bool {
    path.split('/').all(|part| !matches!(part, "" | "." | ".."))
}

/// The frames of one request, in the order they are written: its own, and
/// the parts of what it puts, each made as it is asked for.
///
/// The driver puts a page once its last part has come, and takes other
/// frames between them.
pub(crate) struct Frames {
    id: u64,
    first: Option<Vec<u8>>,
    put: Option<Put>,
    seq: u64,
}

impl Frames {
    pub(super) fn of(id: u64, first: Vec<u8>, put: Option<Put>) -> Self {
        Self {
            id,
            first: Some(first),
            put,
            seq: 0,
        }
    }
}

impl Iterator for Frames {
    type Item = Vec<u8>;

    fn next(&mut self) -> Option<Vec<u8>> {
        if let Some(first) = self.first.take() {
            return Some(first);
        }
        let part = self.put.as_ref()?.part(self.id, self.seq)?;
        self.seq += 1;
        ToDriver::Part(part).frame()
    }
}
