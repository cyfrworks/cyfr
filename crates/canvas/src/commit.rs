// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What writes a canvas. A person's own is written with their athanor's
//! rows, and one that others read only by a passage into it: a hand that
//! chose to speak there, or a clearance that this very transaction made of
//! exactly what is written. There is no third way.

use arca::{AthanorTx, ScopedRead as _, ScopedTx, SharedTx};
use prima::digest::Digest;
use prima::{Class, Operation, Reason, Refusal, Revision, ScopeId, ThreadId};
use sanctum::{Admitted, Cleared};
use serde_json::json;

use crate::rows::{self, Brought};
use crate::scene::batch::Done;
use crate::scene::check::Checked;
use crate::scene::digests;
use crate::scene::doc::Asset;

const NOT_CLEARED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("clearance_of_another_batch"),
    "This was not cleared to be drawn here.",
);

/// A batch as it was done to the canvas it is about to be written to. One that
/// somebody is asked about holds the digest of all it would put in front of
/// others.
pub struct Drawn {
    pub(crate) done: Done,
    pub(crate) brought: Vec<Brought>,
    /// None for what nobody is asked about, which no clearance lets in.
    digest: Option<Digest>,
}

impl Drawn {
    pub(crate) fn of(
        thread: &str,
        batch: &Checked,
        done: Done,
        brought: Vec<Brought>,
        shown: &[String],
    ) -> Self {
        let digest = Some(said(thread, batch, &done, &brought, shown));
        Self {
            done,
            brought,
            digest,
        }
    }

    /// What nobody else reads, or a person's hand draws where others do.
    pub(crate) fn unasked(done: Done, brought: Vec<Brought>) -> Self {
        Self {
            done,
            brought,
            digest: None,
        }
    }

    /// What a person's `hand` did with a control, which is written by no batch
    /// of theirs. Nothing else is written so, wherever it is.
    pub(crate) fn by_hand(done: Done, _hand: &ByHand) -> Self {
        Self::unasked(done, Vec::new())
    }

    /// Of all it would put in front of others.
    pub fn digest(&self) -> Option<Digest> {
        self.digest
    }
}

/// Of the thread, the revision that was read, every operation, every file by
/// its hash and what is known of it, and the words its person is shown: with
/// any of it another, a yes is no answer to it.
fn said(
    thread: &str,
    batch: &Checked,
    done: &Done,
    brought: &[Brought],
    shown: &[String],
) -> Digest {
    let files = brought.iter().map(|file| {
        let asset = done.doc.assets.get(&file.asset).map(Asset::wire);
        json!({ "asset": asset, "digest": file.staged.blob().digest.to_string() })
    });
    digests::of(&json!({
        "what": "canvas.apply",
        "thread": thread,
        "base": batch.base(),
        "ops": batch.ops(),
        "files": files.collect::<Vec<_>>(),
        "shown": shown,
    }))
}

/// That a person draws by their own hand. A run or a turn has none.
pub struct ByHand(());

impl ByHand {
    pub fn of<O: Operation>(call: &Admitted<O>) -> Option<Self> {
        call.execution().is_none().then_some(Self(()))
    }
}

/// What lets a batch into a canvas that others read.
pub enum Passage<'x> {
    Hand(ByHand),
    Cleared(Cleared<'x>),
}

/// Writes what was drawn into the thread `thread` of the person whose rows
/// these are, and answers the revision it is at then.
pub fn commit_own(
    tx: &AthanorTx<'_, '_>,
    thread: ThreadId,
    drawn: Drawn,
) -> Result<Revision, Refusal> {
    commit(tx, &thread.to_string(), drawn)
}

/// Writes what was drawn into the shared thread whose rows these are, and
/// answers the revision it is at then.
pub fn commit_shared<'x>(
    tx: &SharedTx<'_, 'x>,
    pass: Passage<'x>,
    drawn: Drawn,
) -> Result<Revision, Refusal> {
    let ScopeId::Shared(thread) = tx.scope() else {
        return Err(NOT_CLEARED);
    };
    let is_let_in = match pass {
        Passage::Hand(ByHand(())) => true,
        Passage::Cleared(clear) => clear.thread() == thread && Some(clear.digest()) == drawn.digest,
    };
    if !is_let_in {
        return Err(NOT_CLEARED);
    }
    commit(tx, &thread.to_string(), drawn)
}

fn commit(rows: &impl ScopedTx, thread: &str, drawn: Drawn) -> Result<Revision, Refusal> {
    let Drawn { done, brought, .. } = drawn;
    rows::save(rows, thread, &done, brought)?;
    Ok(Revision(done.revision))
}
