// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a test's gates decide of cards.

use super::*;
use crate::cards::Asking;

impl Asking for Allow {
    fn confirmed(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        admission: &Admission,
    ) -> Result<Confirmed, Refusal> {
        let (person, digest) = match &self.signatures {
            // Where nobody signs, every change is one its caller confirmed.
            None => (admission.basis.found.person, admission.digest),
            Some(signatures) => signatures.spend(admission.confirmation).ok_or(NOT_SIGNED)?,
        };
        Ok(Confirmed { person, digest })
    }

    fn line(&self, core: &Core, _tx: &WriteTx<'_>, line: Line) -> Result<Checked, Refusal> {
        let answer = match &self.lines {
            None => LineAnswer::Allow,
            Some(script) => lock(script)
                .pop_front()
                .unwrap_or(LineAnswer::Refuse(ABSENT)),
        };
        Ok(match answer {
            LineAnswer::Allow => Checked::Allowed(allow(core, line)),
            LineAnswer::Ask(card) => Checked::Asked(card),
            LineAnswer::Refuse(why) => Checked::Refused(why),
        })
    }

    fn leave(&self, _core: &Core, _tx: &WriteTx<'_>, _card: CardId) -> Result<(), Refusal> {
        Ok(())
    }

    fn registry(
        &self,
        core: &Core,
        _rows: &Rows<'_, '_>,
        athanor: AthanorId,
        entry: EntryId,
    ) -> Result<Allowed, Refusal> {
        let kind = CredentialKind::Registry;
        let credential = attachable(core, athanor, entry, kind, None);
        Ok(Allowed {
            line: Digest::of(entry.to_string().as_bytes()),
            credential: Some(Box::new(credential)),
        })
    }
}

impl Asking for Refuse {
    fn confirmed(
        &self,
        _core: &Core,
        _tx: &WriteTx<'_>,
        _admission: &Admission,
    ) -> Result<Confirmed, Refusal> {
        Err(self.why.clone())
    }

    fn line(&self, _core: &Core, _tx: &WriteTx<'_>, _line: Line) -> Result<Checked, Refusal> {
        Ok(Checked::Refused(self.why.clone()))
    }

    fn leave(&self, _core: &Core, _tx: &WriteTx<'_>, _card: CardId) -> Result<(), Refusal> {
        Err(self.why.clone())
    }

    fn registry(
        &self,
        _core: &Core,
        _rows: &Rows<'_, '_>,
        _athanor: AthanorId,
        _entry: EntryId,
    ) -> Result<Allowed, Refusal> {
        Err(self.why.clone())
    }
}
