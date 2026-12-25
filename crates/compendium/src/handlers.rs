// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What answers for the operations Compendium owns.

use arca::{Lane, ScopedRead, Tx};
use prima::Refusal;
use prima::task::BoxFuture;
use sanctum::{Admitted, FrameBinding, NewFrame, Repeat};

use crate::entries::Shelf;
use crate::ops::{FrameHandlers, FrameOpen, FrameOpenAnswer};
use crate::{Compendium, FramePolicy};

const NO_SESSION: Refusal = Refusal::new(
    prima::Class::Forbidden,
    prima::Reason::new("frame_needs_session"),
    "A tincture opens in the session of whoever is signed in.",
);

/// What `frame.open` answers: the frame, and the page it loads under this
/// home's own address.
fn opened(policy: &FramePolicy, frame: prima::FrameId) -> FrameOpenAnswer {
    FrameOpenAnswer::Opened {
        entry: policy.entry().clone(),
        frame,
        path: format!("/_t/{frame}/{}", policy.page()),
        title: policy.title().to_owned(),
    }
}

impl FrameHandlers for Compendium {
    fn open(&self, call: Admitted<FrameOpen>) -> BoxFuture<'_, Result<FrameOpenAnswer, Refusal>> {
        let (sanctum, shelf) = (self.sanctum.clone(), self.shelf.clone());
        let store = self.sanctum.store();
        Box::pin(store.write(Lane::Normal, move |tx| {
            let grant = call.enter(tx)?;
            let rows = tx.read_athanor(&grant);
            let entries = crate::Entries { shelf: &shelf };
            let policy = entries.frame_policy(&rows, &call.args().entry)?;
            let session = call.session().ok_or(NO_SESSION)?;
            let frame = NewFrame {
                entry: policy.entry().clone(),
                manifest: policy.manifest(),
                binding: FrameBinding::Tincture,
            };
            let frame = sanctum.frames().open(tx, &grant, session, frame)?;
            if let (Some(key), Shelf::Stored(table)) = (call.key(), &shelf) {
                table.opened(rows.scope(), key.clone(), policy.entry().clone(), frame);
            }
            Ok(opened(&policy, frame))
        }))
    }

    fn open_repeat(
        &self,
        call: Repeat<FrameOpen>,
    ) -> BoxFuture<'_, Result<FrameOpenAnswer, Refusal>> {
        let shelf = self.shelf.clone();
        let store = self.sanctum.store();
        Box::pin(store.read(move |tx| {
            let rows = call.read(tx)?;
            let entries = crate::Entries { shelf: &shelf };
            let policy = entries.frame_policy(&rows, &call.args().entry)?;
            let frame = match &shelf {
                Shelf::Stored(table) => table.opened_by(rows.scope(), call.key(), policy.entry()),
                #[cfg(feature = "testkit")]
                Shelf::Listed(_) => None,
            };
            let frame = frame.ok_or(Repeat::<FrameOpen>::unanswerable())?;
            Ok(opened(&policy, frame))
        }))
    }
}
