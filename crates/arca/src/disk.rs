// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The files of a home's folder. Each is for its user alone, and each change
//! of one is a `Point`.

use std::fs::{DirBuilder, File, OpenOptions};
use std::io::{self, ErrorKind, Write as _};
use std::os::unix::fs::{DirBuilderExt as _, MetadataExt as _, OpenOptionsExt as _};
use std::path::Path;

use rustix::fs::{FallocateFlags, fallocate};
use rustix::io::Errno;

use crate::points::Point;

/// Makes `folder` for this user alone, if it is not there.
pub(crate) fn folder(folder: &Path) -> io::Result<()> {
    match DirBuilder::new().mode(0o700).create(folder) {
        Err(why) if why.kind() == ErrorKind::AlreadyExists => Ok(()),
        made => made,
    }
}

/// Whether `folder` is one, this user's, and shut to every other.
pub(crate) fn is_private(folder: &Path) -> io::Result<bool> {
    let found = folder.metadata()?;
    let own = found.uid() == rustix::process::geteuid().as_raw();
    Ok(found.is_dir() && own && found.mode() & 0o077 == 0)
}

/// The file at `path`, made if it is not there.
pub(crate) fn file(path: &Path) -> io::Result<File> {
    let mut open = OpenOptions::new();
    let open = open.read(true).write(true).create(true).truncate(false);
    open.mode(0o600).open(path)
}

/// What a file is to hold.
pub(crate) enum Content<'b> {
    Bytes(&'b [u8]),
    /// Nothing that is read: this much of the disk, kept from others.
    Room(u64),
}

/// Puts a file at `place`, whole or not at all. It is written at `beside`,
/// which is of the same filesystem, and is on the disk before it has its
/// name.
pub(crate) fn put(
    content: &Content<'_>,
    (beside, written): (&Path, Point),
    (place, named): (&Path, Point),
) -> io::Result<()> {
    let put = written
        .passing(|| write(content, beside))
        .and_then(|()| named.passing(|| std::fs::rename(beside, place)))
        .and_then(|()| settle(place.parent().unwrap_or(place)));
    if put.is_err() {
        // One that was put in its place is not there any more.
        let _ = std::fs::remove_file(beside);
    }
    put
}

fn write(content: &Content<'_>, at: &Path) -> io::Result<()> {
    let mut open = OpenOptions::new();
    let open = open.write(true).create(true).truncate(true).mode(0o600);
    let mut file = open.open(at)?;
    match content {
        Content::Bytes(bytes) => file.write_all(bytes)?,
        Content::Room(length) => match fallocate(&file, FallocateFlags::empty(), 0, *length) {
            // The filesystem keeps no room for what was not written.
            Err(Errno::OPNOTSUPP) => fill(&mut file, *length)?,
            kept => kept?,
        },
    }
    file.sync_all()
}

fn fill(file: &mut File, length: u64) -> io::Result<()> {
    io::copy(&mut io::Read::take(io::repeat(0), length), file).map(drop)
}

/// Has the disk keep which names `folder` holds.
pub(crate) fn settle(folder: &Path) -> io::Result<()> {
    File::open(folder)?.sync_all()
}

/// Deletes the file at `path`. One that is not there is deleted.
pub(crate) fn delete(path: &Path, at: Point) -> io::Result<()> {
    match at.passing(|| std::fs::remove_file(path)) {
        Err(why) if why.kind() == ErrorKind::NotFound => Ok(()),
        gone => gone,
    }
}
