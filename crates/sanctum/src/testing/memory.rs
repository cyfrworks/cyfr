// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Sanctum's rows in a test's memory, where the home's file would be. Each
//! table is a map by its key, and a constraint of the file's tables is a
//! constraint here.
//!
//! A transaction that is refused leaves what it wrote before: nothing here
//! undoes a write. Sanctum's own transactions write only once everything
//! they decide on has been read.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::{Head, OutboxRecord, SecurityRead, SecurityTx, StoreError};
use prima::digest::Digest;
use prima::teller::Envelope;
use prima::{AthanorId, CardId, EntryId, FrameId, PersonId, SessionId, StandingId};

use crate::rows::{
    AnswerRow, AthanorRow, CardEvent, CardRow, CardState, ChannelRow, DecisionRow, EntryRow,
    FrameRow, Keeps, Kept, PersonRow, Rows, RowsMut, SessionRow, StandingRow,
};

#[derive(Default)]
struct Tables {
    people: BTreeMap<PersonId, PersonRow>,
    athanors: BTreeMap<AthanorId, AthanorRow>,
    sessions: BTreeMap<SessionId, SessionRow>,
    standings: BTreeMap<StandingId, StandingRow>,
    channels: BTreeMap<StandingId, ChannelRow>,
    entries: BTreeMap<EntryId, EntryRow>,
    envelopes: BTreeMap<(EntryId, u64), Envelope>,
    cards: BTreeMap<CardId, CardRow>,
    card_events: BTreeMap<u64, CardEvent>,
    answers: Vec<AnswerRow>,
    frames: BTreeMap<FrameId, FrameRow>,
    decisions: BTreeMap<u64, DecisionRow>,
    emitted: Vec<(AthanorId, OutboxRecord)>,
    /// How often the rows were opened to be written.
    written: u64,
}

/// A home's rows, kept in memory. Clones are the same rows.
#[derive(Clone, Default)]
pub struct Memory(Arc<Mutex<Tables>>);

impl Memory {
    fn tables(&self) -> MutexGuard<'_, Tables> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// How many times a transaction has opened the rows to write them.
    pub fn writes(&self) -> u64 {
        self.tables().written
    }

    /// The kind of every record owed so far, in order.
    pub fn emitted(&self) -> Vec<&'static str> {
        let tables = self.tables();
        let kinds = tables.emitted.iter().map(|(_, record)| record.kind.name());
        kinds.collect()
    }

    /// Every decision written so far, in order: the name, whether the call
    /// was admitted, and how one that was has ended (`Ok` once answered).
    pub fn decisions(&self) -> Vec<super::Written> {
        let ended = |row: &DecisionRow| -> Option<Result<(), prima::Class>> {
            let refused = row.refusal.as_deref().map(|text| {
                let refusal: Result<prima::Refusal, _> = serde_json::from_str(text);
                refusal.map_or(prima::Class::Internal, |refusal| refusal.class)
            });
            match (row.ended_at, refused) {
                (None, _) => None,
                (Some(_), None) => Some(Ok(())),
                (Some(_), Some(class)) => Some(Err(class)),
            }
        };
        let tables = self.tables();
        let written = tables.decisions.values().map(|row| super::Written {
            named: row.named.clone(),
            idem: row.idem.clone(),
            ended: ended(row),
        });
        written.collect()
    }

    /// The home lets `person` in no more: what an administrator's denial
    /// does to their row.
    pub fn deny(&self, person: PersonId) {
        if let Some(row) = self.tables().people.get_mut(&person) {
            row.admitted = false;
            row.rev += 1;
        }
    }

    /// `person`'s athanor is archived.
    pub fn archive(&self, person: PersonId) {
        let mut tables = self.tables();
        let own = tables
            .athanors
            .values_mut()
            .find(|row| row.person == person);
        if let Some(row) = own {
            row.live = false;
            row.rev += 1;
        }
    }

    /// `standing` acts no more: paused when `for_good` is not said, and
    /// revoked when it is.
    pub fn stop(&self, standing: StandingId, for_good: bool) {
        if let Some(row) = self.tables().standings.get_mut(&standing) {
            row.state = if for_good {
                crate::rows::StandingState::Revoked
            } else {
                crate::rows::StandingState::Suspended("paused".to_owned())
            };
            row.rev += 1;
        }
    }

    /// Whether anything kept anywhere holds `text`: what a test says of a
    /// secret that must be nowhere.
    pub fn holds(&self, text: &str) -> bool {
        let tables = self.tables();
        let shown = format!(
            "{:?}{:?}{:?}{:?}{:?}{:?}{:?}{:?}{:?}{:?}",
            tables.people,
            tables.athanors,
            tables.sessions,
            tables.standings,
            tables.channels,
            tables.entries,
            tables.cards,
            tables.answers,
            tables.frames,
            tables.decisions,
        );
        let sealed = tables.envelopes.values().any(|it| it.0.contains(text));
        let owed = tables
            .emitted
            .iter()
            .any(|(_, record)| record.payload.to_string().contains(text));
        shown.contains(text) || sealed || owed
    }
}

/// A row of the same key is there already.
const fn taken(statement: &'static str) -> StoreError {
    StoreError::Constraint { statement }
}

/// The row a change names is not there.
const fn missing(statement: &'static str) -> StoreError {
    StoreError::Constraint { statement }
}

fn add<K: Ord, V: Clone>(
    table: &mut BTreeMap<K, V>,
    key: K,
    row: &V,
    name: &'static str,
) -> Kept<()> {
    if table.contains_key(&key) {
        return Err(taken(name));
    }
    table.insert(key, row.clone());
    Ok(())
}

fn set<K: Ord, V: Clone>(
    table: &mut BTreeMap<K, V>,
    key: K,
    row: &V,
    name: &'static str,
) -> Kept<()> {
    let held = table.get_mut(&key).ok_or(missing(name))?;
    *held = row.clone();
    Ok(())
}

impl Rows for Memory {
    fn person(&self, id: PersonId) -> Kept<Option<PersonRow>> {
        Ok(self.tables().people.get(&id).cloned())
    }

    fn person_of(&self, account: &str) -> Kept<Option<PersonRow>> {
        let tables = self.tables();
        let found = tables.people.values().find(|row| row.account == account);
        Ok(found.cloned())
    }

    fn people(&self) -> Kept<u64> {
        Ok(self.tables().people.len() as u64)
    }

    fn athanor_of(&self, person: PersonId) -> Kept<Option<AthanorRow>> {
        let tables = self.tables();
        let found = tables.athanors.values().find(|row| row.person == person);
        Ok(found.cloned())
    }

    fn athanor(&self, id: AthanorId) -> Kept<Option<AthanorRow>> {
        Ok(self.tables().athanors.get(&id).cloned())
    }

    fn session(&self, id: SessionId) -> Kept<Option<SessionRow>> {
        Ok(self.tables().sessions.get(&id).cloned())
    }

    fn session_by(&self, token: &Digest) -> Kept<Option<SessionRow>> {
        let tables = self.tables();
        let found = tables.sessions.values().find(|row| row.token == *token);
        Ok(found.cloned())
    }

    fn sessions_of(&self, person: PersonId) -> Kept<Vec<SessionRow>> {
        let tables = self.tables();
        let open = |row: &&SessionRow| row.person == person && !row.ended;
        Ok(tables.sessions.values().filter(open).cloned().collect())
    }

    fn standing(&self, id: StandingId) -> Kept<Option<StandingRow>> {
        Ok(self.tables().standings.get(&id).cloned())
    }

    fn channel(&self, standing: StandingId) -> Kept<Option<ChannelRow>> {
        Ok(self.tables().channels.get(&standing).cloned())
    }

    fn channels(&self) -> Kept<Vec<ChannelRow>> {
        Ok(self.tables().channels.values().cloned().collect())
    }

    fn entry(&self, id: EntryId) -> Kept<Option<EntryRow>> {
        Ok(self.tables().entries.get(&id).cloned())
    }

    fn entries(&self, athanor: AthanorId) -> Kept<Vec<EntryRow>> {
        let tables = self.tables();
        let of = tables.entries.values().filter(|row| row.athanor == athanor);
        let mut entries: Vec<_> = of.cloned().collect();
        entries.sort_by(|a, b| a.name.cmp(&b.name));
        Ok(entries)
    }

    fn envelope(&self, entry: EntryId, revision: u64) -> Kept<Option<Envelope>> {
        Ok(self.tables().envelopes.get(&(entry, revision)).cloned())
    }

    fn card(&self, id: CardId) -> Kept<Option<CardRow>> {
        Ok(self.tables().cards.get(&id).cloned())
    }

    fn card_events_after(&self, athanor: AthanorId, seq: u64) -> Kept<Vec<CardEvent>> {
        let tables = self.tables();
        let after = tables.card_events.range(seq + 1..).map(|(_, event)| event);
        let own = after.filter(|event| event.athanor == athanor);
        Ok(own.take(500).cloned().collect())
    }

    fn cards_waiting(&self, athanor: AthanorId) -> Kept<Vec<CardRow>> {
        let tables = self.tables();
        let waits = |row: &&CardRow| {
            row.athanor == athanor && matches!(row.state, CardState::Open | CardState::Left)
        };
        let mut cards: Vec<_> = tables.cards.values().filter(waits).cloned().collect();
        cards.sort_by_key(|row| row.seq);
        Ok(cards)
    }

    fn card_asked(&self, athanor: AthanorId, asker: &str, number: u64) -> Kept<Option<CardRow>> {
        let tables = self.tables();
        let asked = |row: &&CardRow| {
            row.athanor == athanor && row.asker == asker && row.number == Some(number)
        };
        Ok(tables.cards.values().find(asked).cloned())
    }

    fn last_card_seq(&self) -> Kept<u64> {
        let tables = self.tables();
        Ok(tables.card_events.keys().next_back().copied().unwrap_or(0))
    }

    fn answer(&self, athanor: AthanorId, caller: &Digest, line: &str) -> Kept<Option<AnswerRow>> {
        let tables = self.tables();
        let same =
            |row: &&AnswerRow| row.athanor == athanor && row.caller == *caller && row.line == line;
        Ok(tables.answers.iter().find(same).cloned())
    }

    fn frame(&self, id: FrameId) -> Kept<Option<FrameRow>> {
        Ok(self.tables().frames.get(&id).cloned())
    }

    fn decision_of(&self, person: PersonId, idem: &str) -> Kept<Option<DecisionRow>> {
        let tables = self.tables();
        let holds = |row: &&DecisionRow| {
            row.keyed && row.person == Some(person) && row.idem.as_deref() == Some(idem)
        };
        Ok(tables.decisions.values().find(holds).cloned())
    }

    fn decision(&self, id: u64) -> Kept<Option<DecisionRow>> {
        Ok(self.tables().decisions.get(&id).cloned())
    }

    fn last_decision(&self) -> Kept<u64> {
        let tables = self.tables();
        Ok(tables.decisions.keys().next_back().copied().unwrap_or(0))
    }
}

/// The same rows in the writer's transaction, which signals for them.
struct Writing<'t, 'x> {
    rows: Memory,
    tx: SecurityTx<'t, 'x>,
}

macro_rules! reads {
    ($($name:ident($($arg:ident: $of:ty),*) -> $answer:ty;)+) => {
        impl Rows for Writing<'_, '_> {
            $(fn $name(&self, $($arg: $of),*) -> Kept<$answer> {
                self.rows.$name($($arg),*)
            })+
        }
    };
}

reads! {
    person(id: PersonId) -> Option<PersonRow>;
    person_of(account: &str) -> Option<PersonRow>;
    people() -> u64;
    athanor_of(person: PersonId) -> Option<AthanorRow>;
    athanor(id: AthanorId) -> Option<AthanorRow>;
    session(id: SessionId) -> Option<SessionRow>;
    session_by(token: &Digest) -> Option<SessionRow>;
    sessions_of(person: PersonId) -> Vec<SessionRow>;
    standing(id: StandingId) -> Option<StandingRow>;
    channel(standing: StandingId) -> Option<ChannelRow>;
    channels() -> Vec<ChannelRow>;
    entry(id: EntryId) -> Option<EntryRow>;
    entries(athanor: AthanorId) -> Vec<EntryRow>;
    envelope(entry: EntryId, revision: u64) -> Option<Envelope>;
    card(id: CardId) -> Option<CardRow>;
    card_events_after(athanor: AthanorId, seq: u64) -> Vec<CardEvent>;
    cards_waiting(athanor: AthanorId) -> Vec<CardRow>;
    card_asked(athanor: AthanorId, asker: &str, number: u64) -> Option<CardRow>;
    last_card_seq() -> u64;
    answer(athanor: AthanorId, caller: &Digest, line: &str) -> Option<AnswerRow>;
    frame(id: FrameId) -> Option<FrameRow>;
    decision_of(person: PersonId, idem: &str) -> Option<DecisionRow>;
    decision(id: u64) -> Option<DecisionRow>;
    last_decision() -> u64;
}

impl RowsMut for Writing<'_, '_> {
    fn add_person(&self, row: &PersonRow) -> Kept<()> {
        let mut tables = self.rows.tables();
        if tables.people.values().any(|it| it.account == row.account) {
            return Err(taken("ADD_PERSON"));
        }
        add(&mut tables.people, row.id, row, "ADD_PERSON")
    }

    fn set_person(&self, row: &PersonRow) -> Kept<()> {
        set(&mut self.rows.tables().people, row.id, row, "SET_PERSON")
    }

    fn add_athanor(&self, row: &AthanorRow) -> Kept<()> {
        let mut tables = self.rows.tables();
        // A person has one athanor, and an athanor has a person.
        let second = tables.athanors.values().any(|it| it.person == row.person);
        if second || !tables.people.contains_key(&row.person) {
            return Err(taken("ADD_ATHANOR"));
        }
        add(&mut tables.athanors, row.id, row, "ADD_ATHANOR")
    }

    fn add_session(&self, row: &SessionRow) -> Kept<()> {
        let mut tables = self.rows.tables();
        if tables.sessions.values().any(|it| it.token == row.token) {
            return Err(taken("ADD_SESSION"));
        }
        add(&mut tables.sessions, row.id, row, "ADD_SESSION")
    }

    fn set_session(&self, row: &SessionRow) -> Kept<()> {
        set(&mut self.rows.tables().sessions, row.id, row, "SET_SESSION")
    }

    fn add_standing(&self, row: &StandingRow) -> Kept<()> {
        let mut tables = self.rows.tables();
        add(&mut tables.standings, row.id, row, "ADD_STANDING")
    }

    fn set_standing(&self, row: &StandingRow) -> Kept<()> {
        let mut tables = self.rows.tables();
        set(&mut tables.standings, row.id, row, "SET_STANDING")
    }

    fn add_channel(&self, row: &ChannelRow) -> Kept<()> {
        let mut tables = self.rows.tables();
        if !tables.standings.contains_key(&row.standing) {
            return Err(missing("ADD_CHANNEL"));
        }
        add(&mut tables.channels, row.standing, row, "ADD_CHANNEL")
    }

    fn set_channel(&self, row: &ChannelRow) -> Kept<()> {
        let mut tables = self.rows.tables();
        set(&mut tables.channels, row.standing, row, "SET_CHANNEL")
    }

    fn add_entry(&self, row: &EntryRow) -> Kept<()> {
        let mut tables = self.rows.tables();
        let named = |it: &EntryRow| it.athanor == row.athanor && it.name == row.name;
        if tables.entries.values().any(named) {
            return Err(taken("ADD_ENTRY"));
        }
        add(&mut tables.entries, row.id, row, "ADD_ENTRY")
    }

    fn set_entry(&self, row: &EntryRow) -> Kept<()> {
        let mut tables = self.rows.tables();
        let named =
            |it: &EntryRow| it.id != row.id && it.athanor == row.athanor && it.name == row.name;
        if tables.entries.values().any(named) {
            return Err(taken("SET_ENTRY"));
        }
        set(&mut tables.entries, row.id, row, "SET_ENTRY")
    }

    fn add_envelope(
        &self,
        _athanor: AthanorId,
        entry: EntryId,
        revision: u64,
        sealed: &Envelope,
    ) -> Kept<()> {
        let mut tables = self.rows.tables();
        if !tables.entries.contains_key(&entry) {
            return Err(missing("ADD_ENVELOPE"));
        }
        let key = (entry, revision);
        add(&mut tables.envelopes, key, sealed, "ADD_ENVELOPE")
    }

    fn add_card(&self, row: &CardRow) -> Kept<()> {
        let mut tables = self.rows.tables();
        let clash = |it: &CardRow| {
            it.seq == row.seq
                || (row.number.is_some()
                    && it.athanor == row.athanor
                    && it.asker == row.asker
                    && it.number == row.number)
        };
        if tables.cards.values().any(clash) {
            return Err(taken("ADD_CARD"));
        }
        add(&mut tables.cards, row.id, row, "ADD_CARD")
    }

    fn set_card(&self, row: &CardRow) -> Kept<()> {
        set(&mut self.rows.tables().cards, row.id, row, "SET_CARD")
    }

    fn add_card_event(&self, event: &CardEvent) -> Kept<()> {
        let mut tables = self.rows.tables();
        if !tables.cards.contains_key(&event.card) {
            return Err(missing("ADD_CARD_EVENT"));
        }
        add(&mut tables.card_events, event.seq, event, "ADD_CARD_EVENT")
    }

    fn put_answer(&self, row: &AnswerRow) -> Kept<()> {
        let mut tables = self.rows.tables();
        let same = |it: &AnswerRow| {
            it.athanor == row.athanor && it.caller == row.caller && it.line == row.line
        };
        tables.answers.retain(|it| !same(it));
        tables.answers.push(row.clone());
        Ok(())
    }

    fn add_frame(&self, row: &FrameRow) -> Kept<()> {
        add(&mut self.rows.tables().frames, row.id, row, "ADD_FRAME")
    }

    fn set_frame(&self, row: &FrameRow) -> Kept<()> {
        set(&mut self.rows.tables().frames, row.id, row, "SET_FRAME")
    }

    fn end_frames(&self, session: SessionId) -> Kept<()> {
        let mut tables = self.rows.tables();
        let of = tables
            .frames
            .values_mut()
            .filter(|it| it.session == session);
        of.for_each(|frame| frame.open = false);
        Ok(())
    }

    fn add_decision(&self, row: &DecisionRow) -> Kept<()> {
        let mut tables = self.rows.tables();
        let held = |it: &DecisionRow| {
            row.keyed && it.keyed && it.person == row.person && it.idem == row.idem
        };
        if tables.decisions.values().any(held) {
            return Err(taken("ADD_DECISION"));
        }
        add(&mut tables.decisions, row.id, row, "ADD_DECISION")
    }

    fn set_decision(&self, row: &DecisionRow) -> Kept<()> {
        let mut tables = self.rows.tables();
        set(&mut tables.decisions, row.id, row, "SET_DECISION")
    }

    fn emit(&self, athanor: AthanorId, record: OutboxRecord) -> Kept<()> {
        self.rows.tables().emitted.push((athanor, record));
        Ok(())
    }

    fn signal(&self, head: Head) {
        self.tx.signal(head);
    }
}

impl Keeps for Memory {
    fn reading<'t, 'x: 't>(&'t self, _rows: SecurityRead<'t, 'x>) -> Box<dyn Rows + 't> {
        Box::new(self.clone())
    }

    fn writing<'t, 'x: 't>(&'t self, rows: SecurityTx<'t, 'x>) -> Box<dyn RowsMut + 't> {
        self.tables().written += 1;
        Box::new(Writing {
            rows: self.clone(),
            tx: rows,
        })
    }
}
