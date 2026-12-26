// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A shared thread's page is set by the call that says so, and by no other
//! its person was let in with.

use arca::SharedTx;
use compendium::ops::EntrySearch;
use compendium::{Frames, PageWriter, StagedPage};
use prima::Revision;
use sanctum::Admitted;

fn set(frames: &Frames, tx: &SharedTx<'_, '_>, call: &Admitted<EntrySearch>, page: StagedPage) {
    let _ = frames.copy_page(tx, PageWriter::Person(call), page, Revision(0));
}

fn main() {}
