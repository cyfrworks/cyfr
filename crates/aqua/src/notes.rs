// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person and their Aqua keep to come back to.

use arca::{AthanorTx, ScopedRead, ScopedTx, Value};
use prima::{PersonId, Refusal, ScopeSet, TurnId};

use crate::tables::{
    ADD_NOTE, DROP_NOTE, LAST_NOTE, NOTE_MADE, NOTES, NoteRow, integer, json, maybe,
};

/// How many notes are listed at once, at most.
pub(crate) const PAGE: usize = 25;

/// Who writes a note, and from what.
pub enum NoteBy<'a> {
    Person(PersonId),
    /// Their Aqua, in a turn that drew on these.
    Aqua(PersonId, TurnId, &'a ScopeSet),
}

pub struct Notes;

impl Notes {
    /// Keeps a note, and answers its number, which no note had before it.
    /// The same call twice keeps one: its key names the note.
    pub fn add(
        rows: &AthanorTx<'_, '_>,
        by: &NoteBy<'_>,
        body: &str,
        key: Option<&str>,
    ) -> Result<u64, Refusal> {
        if let Some(made) = key.map(|key| Self::made(rows, key)).transpose()?.flatten() {
            return Ok(made);
        }
        // The number after the last there ever was, kept or thrown away.
        let last: Option<NoteRow> = rows.one(LAST_NOTE, ())?;
        let number = last.map_or(1, |note| note.number + 1);
        let nothing = ScopeSet::new();
        let (author, person, turn, sources) = match by {
            NoteBy::Person(person) => ("person", person, None, &nothing),
            NoteBy::Aqua(person, turn, read) => ("aqua", person, Some(turn.to_string()), *read),
        };
        let (person, sources) = (person.to_string(), json(sources)?);
        let row = [
            ("number", integer(number)),
            ("gone", integer(0)),
            ("body", Value::Text(body)),
            ("person_id", Value::Text(&person)),
            ("author", Value::Text(author)),
            ("turn_id", maybe(turn.as_deref())),
            ("source_scopes", Value::Text(&sources)),
            ("idem", maybe(key)),
            ("at", integer(rows.now().0)),
        ];
        rows.run(ADD_NOTE, row)?;
        Ok(number)
    }

    /// The note the call of `key` kept, if it kept one, whether or not it
    /// was thrown away since.
    pub fn made(rows: &impl ScopedRead, key: &str) -> Result<Option<u64>, Refusal> {
        let made: Option<NoteRow> = rows.one(NOTE_MADE, [("idem", Value::Text(key))])?;
        Ok(made.map(|note| note.number))
    }

    /// The newest `limit` notes kept before `before`.
    pub(crate) fn list(
        rows: &impl ScopedRead,
        before: Option<u64>,
        limit: u64,
    ) -> Result<Vec<NoteRow>, Refusal> {
        let of = [
            ("before", integer(before.unwrap_or(u64::MAX))),
            ("limit", integer(limit)),
        ];
        Ok(rows.many(NOTES, of)?)
    }

    /// Throws the note away, and answers whether there was one. Its number
    /// stays its own: nothing kept later is ever thrown away under it.
    pub fn remove(rows: &AthanorTx<'_, '_>, number: u64) -> Result<bool, Refusal> {
        let gone = rows.run(DROP_NOTE, [("number", integer(number))])?;
        Ok(gone.0 > 0)
    }
}
