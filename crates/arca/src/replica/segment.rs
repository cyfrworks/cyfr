// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! One piece of a home's log: pages of its file, each as a commit left it.
//! Whoever writes them over a copy of the file, one segment after another, has
//! the file as it was at the last. Part of a commit may be in one segment and
//! the rest in the next: the record names no place between the two.

use prima::digest::Digest;

/// What a segment begins with.
const KIND: &[u8; 8] = b"cyfrlog1";
/// The kind, the generation, the segment's number, how long a page is, how
/// many pages the file has after it and how many are in it.
const HEAD: usize = 8 + 8 + 8 + 4 + 4 + 4;
/// How many bytes of pages one has at the most, or one page.
pub(crate) const PAGES_BYTES: usize = 8 * 1024 * 1024;
/// The most bytes a segment has: its pages, their numbers, and one page more.
pub(crate) const MAX_SEGMENT: u64 = (PAGES_BYTES + PAGES_BYTES / 64 + 65_536 + HEAD) as u64;

/// A segment as it is read or written.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Segment {
    pub(crate) generation: u64,
    pub(crate) seq: u64,
    pub(crate) page_size: u32,
    /// How many pages the file has.
    pub(crate) pages: u32,
    /// Each page by its number, from 1 on.
    pub(crate) changed: Vec<(u32, Vec<u8>)>,
}

/// What a chain comes to before its first segment.
pub(crate) fn no_chain() -> Digest {
    Digest::of(b"cyfr-arca/v1/chain")
}

/// What `chain` comes to with the segment `bytes` after it.
pub(crate) fn chained(chain: &Digest, bytes: &[u8]) -> Digest {
    let mut both = Vec::with_capacity(64);
    both.extend(chain.as_bytes());
    both.extend(Digest::of(bytes).as_bytes());
    Digest::of(&both)
}

impl Segment {
    pub(crate) fn write(&self) -> Vec<u8> {
        let each = 4 + self.page_size as usize;
        let mut out = Vec::with_capacity(HEAD + self.changed.len() * each);
        out.extend(KIND);
        out.extend(self.generation.to_be_bytes());
        out.extend(self.seq.to_be_bytes());
        out.extend(self.page_size.to_be_bytes());
        out.extend(self.pages.to_be_bytes());
        out.extend((self.changed.len() as u32).to_be_bytes());
        for (number, page) in &self.changed {
            out.extend(number.to_be_bytes());
            out.extend(page);
        }
        out
    }

    /// The segment `bytes` spell, whole and with nothing after it.
    pub(crate) fn read(bytes: &[u8]) -> Option<Self> {
        let (head, mut rest) = bytes.split_at_checked(HEAD)?;
        let long = |at: usize| Some(u64::from_be_bytes(head.get(at..at + 8)?.try_into().ok()?));
        let short = |at: usize| Some(u32::from_be_bytes(head.get(at..at + 4)?.try_into().ok()?));
        let (page_size, pages, count) = (short(24)?, short(28)?, short(32)?);
        if !head.starts_with(KIND) || !is_page_size(page_size) {
            return None;
        }
        let mut changed = Vec::new();
        for _ in 0..count {
            let (number, after) = rest.split_at_checked(4)?;
            let (page, after) = after.split_at_checked(page_size as usize)?;
            let number = u32::from_be_bytes(number.try_into().ok()?);
            changed.push(((number > 0).then_some(number)?, page.to_vec()));
            rest = after;
        }
        rest.is_empty().then_some(Self {
            generation: long(8)?,
            seq: long(16)?,
            page_size,
            pages,
            changed,
        })
    }
}

/// Whether SQLite has pages of this many bytes.
pub(crate) fn is_page_size(size: u32) -> bool {
    size.is_power_of_two() && (512..=65_536).contains(&size)
}
