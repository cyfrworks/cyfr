// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Canvas asks of others. Whoever answers holds nothing, and reads
//! through the rows it is given, which are the whole right to it.

use arca::{AthanorRead, BlobRef};
use prima::{Refusal, Revision, ScopeSet, ThreadId};

/// The threads people have of their own, which are kept above this crate.
pub trait OwnThreads: Send + Sync {
    /// The thread `thread` of `rows`' own person, or none where they have no
    /// such thread.
    fn thread(
        &self,
        rows: &AthanorRead<'_, '_>,
        thread: ThreadId,
    ) -> Result<Option<OwnThread>, Refusal>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OwnThread {
    pub kind: OwnThreadKind,
    /// The canvas of one that was put away is read, and takes no write.
    pub archived: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OwnThreadKind {
    Daily,
    Workspace,
    Crew,
}

/// A person's files, which are kept beside this crate. Nothing is held by
/// asking: whoever commits a copy asks again in that transaction.
pub trait Files: Send + Sync {
    /// The file of `rows` at `path`, if it is at the revision `seen`. One at
    /// another is refused as `stale`, and one that is not there as
    /// `not_found`.
    fn at(&self, rows: &AthanorRead<'_, '_>, path: &str, seen: Revision)
    -> Result<FileAt, Refusal>;
}

/// One file as it stood at the revision that was asked for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FileAt {
    pub blob: BlobRef,
    pub size: u64,
    /// What whoever wrote it had read. Whoever copies it has read it too.
    pub drew_on: ScopeSet,
}
