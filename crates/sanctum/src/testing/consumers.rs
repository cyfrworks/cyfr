// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Sanctum's consumers of others' records, in a test's home whose other
//! domain emits them.

use arca::Consumer;

use super::*;
use crate::consumers::{EndedWork, EntryChanges};
use crate::rows::DisclosureRow;

/// Sanctum's own domain with every consumer it has, for a home one of whose
/// domains emits what they hear (`Parts::own`).
pub const HEARING: DomainSpec = crate::DOMAIN.consuming(&[
    FrameCalls::SPEC,
    crate::purge::Purge::SPEC,
    EntryChanges::SPEC,
    EndedWork::SPEC,
]);

/// Hands `sanctum.entry` the next record it is owed.
pub async fn entry_changed(sanctum: &Sanctum) -> Result<Delivery, arca::StoreError> {
    let consumer = Arc::new(EntryChanges::of(sanctum));
    sanctum.core.store.deliver(&consumer).await
}

/// Hands `sanctum.run` the next record it is owed.
pub async fn work_ended(sanctum: &Sanctum) -> Result<Delivery, arca::StoreError> {
    let consumer = Arc::new(EndedWork::of(sanctum));
    sanctum.core.store.deliver(&consumer).await
}

/// Writes down that `reader` was disclosed `person`'s `entry` at `revision`.
pub async fn shown_to(
    sanctum: &Sanctum,
    person: PersonId,
    reader: &str,
    (entry, revision): (EntryId, u64),
) {
    let (core, recipient) = (sanctum.core.clone(), reader.to_owned());
    let written = sanctum.core.store.write(Lane::Normal, move |tx| {
        let rows = core.rows_mut(tx);
        let athanor = rows.athanor_of(person)?.ok_or(ABSENT)?.id;
        let row = DisclosureRow {
            athanor,
            recipient,
            entry,
            revision,
            field: "value".to_owned(),
            at: tx.now().0,
        };
        rows.add_disclosure(&row).map_err(Refusal::from)
    });
    written.await.expect("the disclosure is written");
}

/// Every envelope of `person`'s credentials, and everyone who may still read
/// one.
pub async fn sealed(sanctum: &Sanctum, person: PersonId) -> (Vec<(EntryId, u64)>, Vec<String>) {
    let core = sanctum.core.clone();
    let read = sanctum.core.store.read(move |tx| {
        let rows = core.rows(tx);
        let athanor = rows.athanor_of(person)?.ok_or(ABSENT)?.id;
        let readers = rows.disclosures(athanor)?.into_iter();
        let readers = readers.map(|it| it.recipient).collect();
        Ok::<_, Refusal>((rows.envelopes(athanor)?, readers))
    });
    read.await.expect("the envelopes are read")
}
