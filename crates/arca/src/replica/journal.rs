// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What was committed to the home's file since a place in its journal.
//!
//! The journal is SQLite's, and is read by the rule SQLite itself goes by
//! after a crash (<https://www.sqlite.org/fileformat2.html#the_write_ahead_log>):
//! a frame counts if it has the salts of the journal's head and the checksum
//! that all before it lead to, and only up to the last that ends a commit.
//! What was begun and undone is left there and ends none.
//!
//! After a crash that rule is all there is to go by. While the home is open
//! SQLite also says how many frames it committed, and as many are to be read:
//! where a disk changed one, what it committed ends earlier by the rule, and
//! would be taken for sent.
//!
//! The writer reads it, between two transactions, and nobody else folds it: so
//! no frame is of a commit that is still going on, and none is written over
//! while it is read. What is folded was acknowledged before (`Engine::fold`),
//! so SQLite begins the journal anew only where all of it was read. Where the
//! salts say that it did so earlier, something is missing, and that is an
//! error and never a segment.

use std::collections::BTreeMap;
use std::fs::File;
use std::io::{self, ErrorKind};
use std::os::unix::fs::FileExt as _;
use std::path::{Path, PathBuf};

use prima::digest::Digest;

use crate::replica::segment::is_page_size;

const HEAD: usize = 32;
const FRAME: usize = 24;
/// What a journal begins with: the last bit says how its checksums read
/// numbers, the least byte first where it is not set.
const MAGIC: u32 = 0x377f_0682;

/// The journal is not what the last look at it leads to, or the disk does not
/// give it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Torn;

impl From<io::Error> for Torn {
    fn from(_: io::Error) -> Self {
        Self
    }
}

type Sums = (u32, u32);

/// The head of a journal.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Head {
    big_end: bool,
    page_size: u32,
    salts: [u8; 8],
    sums: Sums,
}

fn word(bytes: &[u8], at: usize) -> u32 {
    let word = bytes.get(at..at + 4).and_then(|word| word.try_into().ok());
    u32::from_be_bytes(word.unwrap_or_default())
}

/// What `sums` come to with `bytes` after them, of which there are eight, or
/// some eights.
fn summed(big_end: bool, bytes: &[u8], sums: Sums) -> Sums {
    let number = |bytes: &[u8]| {
        let bytes = bytes.try_into().unwrap_or_default();
        if big_end {
            u32::from_be_bytes(bytes)
        } else {
            u32::from_le_bytes(bytes)
        }
    };
    let (eights, _) = bytes.as_chunks::<8>();
    eights.iter().fold(sums, |(one, two), eight| {
        let (first, second) = eight.split_at(4);
        let one = one.wrapping_add(number(first)).wrapping_add(two);
        let two = two.wrapping_add(number(second)).wrapping_add(one);
        (one, two)
    })
}

impl Head {
    fn read(bytes: &[u8; HEAD]) -> Option<Self> {
        let magic = word(bytes, 0);
        let big_end = magic & 1 == 1;
        let page_size = word(bytes, 8);
        let sums = summed(big_end, &bytes[..24], (0, 0));
        let is_whole = magic & !1 == MAGIC
            && is_page_size(page_size)
            && sums == (word(bytes, 24), word(bytes, 28));
        is_whole.then_some(Self {
            big_end,
            page_size,
            salts: bytes[16..24].try_into().ok()?,
            sums,
        })
    }
}

/// How far a journal was read.
#[derive(Debug, Clone, Copy)]
struct Reached {
    /// The head of the journal that was read, once one was.
    head: Option<Head>,
    /// How many of its frames were, all of them committed.
    frames: u64,
    sums: Sums,
    /// Whether all of them are folded into the file, or may be.
    folded: bool,
}

pub(crate) struct Tail {
    path: PathBuf,
    reached: Reached,
}

/// Where the frame of a page is, and what all of that hashed to as it was
/// found to be committed.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Image {
    place: u64,
    digest: Digest,
}

/// What a look found: the last image of each page that a commit changed, and
/// how the file ends after the last of them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Changes {
    /// By the page's number.
    frames: BTreeMap<u32, Image>,
    pub(crate) page_size: u32,
    pub(crate) pages: u32,
}

impl Tail {
    /// Of a journal that was not read yet. All there is in it is new.
    pub(crate) fn new(path: PathBuf) -> Self {
        let reached = Reached {
            head: None,
            frames: 0,
            sums: (0, 0),
            folded: false,
        };
        Self { path, reached }
    }

    /// Whether the journal, of which SQLite `committed` so many frames, may be
    /// folded into the file: nothing is in it that was not read. From then on
    /// it is taken for folded, whether or not all of it was.
    pub(crate) fn folds(&mut self, committed: u64) -> Result<bool, Torn> {
        let (changes, reached) = self.whole(committed)?;
        if changes.is_some() {
            return Ok(false);
        }
        self.reached = Reached {
            folded: true,
            ..reached
        };
        Ok(true)
    }

    /// What was committed since the last look, up to the frame by which SQLite
    /// had `committed` so many. None where nothing was.
    pub(crate) fn read(&mut self, committed: u64) -> Result<Option<Changes>, Torn> {
        let (changes, reached) = self.whole(committed)?;
        self.reached = reached;
        Ok(changes)
    }

    /// The same, where all that was committed is there.
    fn whole(&self, committed: u64) -> Result<(Option<Changes>, Reached), Torn> {
        let looks = self.looks()?;
        (looks.1.frames == committed).then_some(looks).ok_or(Torn)
    }

    fn looks(&self) -> Result<(Option<Changes>, Reached), Torn> {
        let mut reached = self.reached;
        // Whether nothing is missed where what was read is not there any more.
        let is_done = reached.frames == 0 || reached.folded;
        let gone = || is_done.then_some((None, reached)).ok_or(Torn);
        let journal = match File::open(&self.path) {
            Ok(journal) => journal,
            Err(why) if why.kind() == ErrorKind::NotFound => return gone(),
            Err(why) => return Err(why.into()),
        };
        let mut head = [0; HEAD];
        if let Err(why) = journal.read_exact_at(&mut head, 0) {
            let is_empty = why.kind() == ErrorKind::UnexpectedEof && journal.metadata()?.len() == 0;
            return if is_empty { gone() } else { Err(Torn) };
        }
        let head = Head::read(&head).ok_or(Torn)?;
        if reached.head != Some(head) {
            // It was begun anew, which it is once all of it was folded.
            if !is_done {
                return Err(Torn);
            }
            reached = Reached {
                head: Some(head),
                frames: 0,
                sums: head.sums,
                folded: false,
            };
        }
        let mut found = BTreeMap::new();
        let mut pending = Vec::new();
        let (mut at, mut sums, mut pages) = (reached.frames, reached.sums, 0);
        let mut frame = vec![0; FRAME + head.page_size as usize];
        loop {
            let place = place_of(at, head.page_size);
            match journal.read_exact_at(&mut frame, place) {
                Ok(()) => {}
                Err(why) if why.kind() == ErrorKind::UnexpectedEof => break,
                Err(why) => return Err(why.into()),
            }
            let page = word(&frame, 0);
            sums = summed(head.big_end, &frame[..8], sums);
            sums = summed(head.big_end, &frame[FRAME..], sums);
            let counts = frame[8..16] == head.salts
                && page > 0
                && sums == (word(&frame, 16), word(&frame, 20));
            if !counts {
                break;
            }
            let digest = Digest::of(&frame);
            pending.push((page, Image { place, digest }));
            at += 1;
            // How many pages the file has, in the frame that ends a commit.
            let ends = word(&frame, 4);
            if ends > 0 {
                found.extend(pending.drain(..));
                pages = ends;
                (reached.frames, reached.sums, reached.folded) = (at, sums, false);
            }
        }
        let changes = (!found.is_empty()).then_some(Changes {
            frames: found,
            page_size: head.page_size,
            pages,
        });
        Ok((changes, reached))
    }
}

fn place_of(frame: u64, page_size: u32) -> u64 {
    HEAD as u64 + frame * (FRAME as u64 + u64::from(page_size))
}

/// Pages, each by its number.
type Images = Vec<(u32, Vec<u8>)>;

impl Changes {
    /// The numbers of its pages, `most` bytes of them at a time or one page.
    /// Even a commit that only made the file shorter changed its first.
    pub(crate) fn parts(&self, most: usize) -> Vec<Vec<u32>> {
        let each = (most / self.page_size as usize).max(1);
        let numbers: Vec<u32> = self.frames.keys().copied().collect();
        numbers.chunks(each).map(<[_]>::to_vec).collect()
    }

    /// The images of `numbers`, from the journal at `path`: each as it was found
    /// to be committed, however often it is read, or none of them where one is
    /// not that any more. Nobody writes over them before they are acknowledged,
    /// but a disk may change what it has.
    pub(crate) fn images(&self, path: &Path, numbers: &[u32]) -> io::Result<Option<Images>> {
        let read = || -> io::Result<Option<Images>> {
            let journal = File::open(path)?;
            let mut images = Vec::with_capacity(numbers.len());
            for number in numbers {
                let Some(image) = self.frames.get(number) else {
                    return Ok(None);
                };
                let mut frame = vec![0; FRAME + self.page_size as usize];
                journal.read_exact_at(&mut frame, image.place)?;
                if Digest::of(&frame) != image.digest {
                    return Ok(None);
                }
                images.push((*number, frame.split_off(FRAME)));
            }
            Ok(Some(images))
        };
        match read() {
            // It is not as long any more, or not there.
            Err(why) if matches!(why.kind(), ErrorKind::UnexpectedEof | ErrorKind::NotFound) => {
                Ok(None)
            }
            read => read,
        }
    }
}
