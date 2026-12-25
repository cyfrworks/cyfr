// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Sanctum's own tables, and every statement that reads or writes them. All
//! but the two its consumer keeps its place in are security tables, which
//! no other domain reads.

use std::ops::Deref;

use arca::{
    Change, Head, OutboxRecord, Params, Query, Record, Row, SecurityRead, SecurityTx, StoreError,
    Value,
};
use prima::chat::Platform;
use prima::digest::Digest;
use prima::teller::Envelope;
use prima::{
    AthanorId, CardId, EntryId, EntryRef, FrameId, Ingress, PersonId, ScopeId, SessionId,
    SharedThreadId, StandingId, ThreadId,
};
use serde::Serialize;
use serde::de::DeserializeOwned;

use crate::frames::FrameBinding;
use crate::ops::system::Verdict;
use crate::rows::{
    AnswerRow, AthanorRow, CardEvent, CardKind, CardRow, CardState, ChannelRow, DecisionRow,
    EntryRow, FrameRow, Kept, PendingCode, PersonRow, SessionRow, StandingRow, StandingState,
};

/// Marks a statement as Sanctum's.
pub(crate) enum SanctumTables {}

arca::domain! {
    SanctumTables, prefix = "sanctum_", after = [];
    migrations = "migrations/";
    tables {
        sanctum_people: Security,
        sanctum_athanors: Security,
        sanctum_sessions: Security,
        sanctum_standings: Security,
        sanctum_channels: Security,
        sanctum_vault_entries: Security,
        sanctum_vault_envelopes: Security,
        sanctum_cards: Security,
        sanctum_card_events: Security,
        sanctum_answers: Security,
        sanctum_frames: Security,
        sanctum_decisions: Security,
        sanctum_cursors: Home,
        sanctum_parked: Home,
    }
}

arca::statements! { SanctumTables;
    PERSON = query "SELECT person_id, account, administrator, state, security_rev, account_log, read_at FROM sanctum_people WHERE person_id = :person_id";
    PERSON_OF = query "SELECT person_id, account, administrator, state, security_rev, account_log, read_at FROM sanctum_people WHERE account = :account";
    PEOPLE = query "SELECT count(*) AS count FROM sanctum_people";
    ADD_PERSON = insert sanctum_people (person_id, account, administrator, state, security_rev, account_log, read_at);
    SET_PERSON = update sanctum_people set "administrator = :administrator, state = :state, security_rev = :security_rev, account_log = :account_log, read_at = :read_at" where "person_id = :person_id";

    ATHANOR = query "SELECT athanor_id, person_id, name, state, security_rev FROM sanctum_athanors WHERE athanor_id = :athanor_id";
    ATHANOR_OF = query "SELECT athanor_id, person_id, name, state, security_rev FROM sanctum_athanors WHERE person_id = :person_id";
    ADD_ATHANOR = insert sanctum_athanors (athanor_id, person_id, name, state, security_rev);
    SET_ATHANOR = update sanctum_athanors set "state = :state, security_rev = :security_rev" where "athanor_id = :athanor_id";

    SESSION = query "SELECT session_id, token_hash, person_id, address, signing_kid, ingress, expires_at, ended FROM sanctum_sessions WHERE session_id = :session_id";
    SESSION_BY = query "SELECT session_id, token_hash, person_id, address, signing_kid, ingress, expires_at, ended FROM sanctum_sessions WHERE token_hash = :token_hash";
    SESSIONS_OF = query "SELECT session_id, token_hash, person_id, address, signing_kid, ingress, expires_at, ended FROM sanctum_sessions WHERE person_id = :person_id AND ended = 0 ORDER BY session_id";
    ADD_SESSION = insert sanctum_sessions (session_id, token_hash, person_id, address, signing_kid, ingress, expires_at, ended);
    SET_SESSION = update sanctum_sessions set "ended = :ended" where "session_id = :session_id";

    STANDING = query "SELECT standing_id, athanor_id, state, reason, security_rev FROM sanctum_standings WHERE standing_id = :standing_id";
    ADD_STANDING = insert sanctum_standings (standing_id, athanor_id, kind, state, reason, ceiling, security_rev);
    SET_STANDING = update sanctum_standings set "state = :state, reason = :reason, security_rev = :security_rev" where "standing_id = :standing_id";

    CHANNEL = query "SELECT standing_id, athanor_id, platform, bot, chat, external_user, paired_by, allow_once, code_hash, code_expires_at, code_tries FROM sanctum_channels WHERE standing_id = :standing_id";
    CHANNELS = query "SELECT standing_id, athanor_id, platform, bot, chat, external_user, paired_by, allow_once, code_hash, code_expires_at, code_tries FROM sanctum_channels ORDER BY standing_id";
    ADD_CHANNEL = insert sanctum_channels (standing_id, athanor_id, platform, bot, chat, external_user, paired_by, allow_once, code_hash, code_expires_at, code_tries);
    SET_CHANNEL = update sanctum_channels set "chat = :chat, external_user = :external_user, paired_by = :paired_by, allow_once = :allow_once, code_hash = :code_hash, code_expires_at = :code_expires_at, code_tries = :code_tries" where "standing_id = :standing_id";

    ENTRY = query "SELECT entry_id, athanor_id, name, kind, destination, disclosable, state, revision FROM sanctum_vault_entries WHERE entry_id = :entry_id";
    ENTRIES = query "SELECT entry_id, athanor_id, name, kind, destination, disclosable, state, revision FROM sanctum_vault_entries WHERE athanor_id = :athanor_id ORDER BY name";
    ADD_ENTRY = insert sanctum_vault_entries (entry_id, athanor_id, name, kind, destination, disclosable, state, revision);
    SET_ENTRY = update sanctum_vault_entries set "name = :name, kind = :kind, destination = :destination, disclosable = :disclosable, state = :state, revision = :revision" where "entry_id = :entry_id";

    ENVELOPE = query "SELECT sealed FROM sanctum_vault_envelopes WHERE entry_id = :entry_id AND revision = :revision";
    ADD_ENVELOPE = insert sanctum_vault_envelopes (entry_id, revision, athanor_id, sealed);

    CARD = query "SELECT card_id, athanor_id, kind, asker, number, digest, manifest, line, entry, shown, revision, state, verdict, deadline, seq FROM sanctum_cards WHERE card_id = :card_id";
    CARDS_WAITING = query "SELECT card_id, athanor_id, kind, asker, number, digest, manifest, line, entry, shown, revision, state, verdict, deadline, seq FROM sanctum_cards WHERE athanor_id = :athanor_id AND state IN ('open', 'left') ORDER BY seq";
    CARD_ASKED = query "SELECT card_id, athanor_id, kind, asker, number, digest, manifest, line, entry, shown, revision, state, verdict, deadline, seq FROM sanctum_cards WHERE athanor_id = :athanor_id AND asker = :asker AND number = :number";
    CARD_EVENTS_AFTER = query "SELECT seq, athanor_id, card_id, revision, state, verdict, deadline FROM sanctum_card_events WHERE athanor_id = :athanor_id AND seq > :seq ORDER BY seq LIMIT 500";
    LAST_CARD_SEQ = query "SELECT coalesce(max(seq), 0) AS seq FROM sanctum_card_events";
    ADD_CARD_EVENT = insert sanctum_card_events (seq, athanor_id, card_id, revision, state, verdict, deadline);
    ADD_CARD = insert sanctum_cards (card_id, athanor_id, kind, asker, number, digest, manifest, line, entry, shown, revision, state, verdict, deadline, seq);
    SET_CARD = update sanctum_cards set "entry = :entry, revision = :revision, state = :state, verdict = :verdict, deadline = :deadline, seq = :seq" where "card_id = :card_id";

    ANSWER = query "SELECT athanor_id, caller, line, verdict, entry, until FROM sanctum_answers WHERE athanor_id = :athanor_id AND caller = :caller AND line = :line";
    DROP_ANSWER = delete sanctum_answers where "athanor_id = :athanor_id AND caller = :caller AND line = :line";
    ADD_ANSWER = insert sanctum_answers (athanor_id, caller, line, verdict, entry, until);

    FRAME = query "SELECT frame_id, person_id, athanor_id, session_id, entry, manifest, binding, expires_at, state FROM sanctum_frames WHERE frame_id = :frame_id";
    ADD_FRAME = insert sanctum_frames (frame_id, person_id, athanor_id, session_id, entry, manifest, binding, expires_at, state);
    SET_FRAME = update sanctum_frames set "expires_at = :expires_at, state = :state" where "frame_id = :frame_id";
    END_FRAMES = update sanctum_frames set "state = 'ended'" where "session_id = :session_id";

    DECISION = query "SELECT decision_id, person_id, actor, named, stream, scope, digest, bytes, idem, keyed, admitted, refusal, at, ended_at, answer_bytes FROM sanctum_decisions WHERE decision_id = :decision_id";
    DECISION_OF = query "SELECT decision_id, person_id, actor, named, stream, scope, digest, bytes, idem, keyed, admitted, refusal, at, ended_at, answer_bytes FROM sanctum_decisions WHERE person_id = :person_id AND idem = :idem AND keyed = 1";
    LAST_DECISION = query "SELECT coalesce(max(decision_id), 0) AS decision_id FROM sanctum_decisions";
    ADD_DECISION = insert sanctum_decisions (decision_id, person_id, actor, named, stream, scope, digest, bytes, idem, keyed, admitted, refusal, at, ended_at, answer_bytes);
    SET_DECISION = update sanctum_decisions set "keyed = :keyed, refusal = :refusal, ended_at = :ended_at, answer_bytes = :answer_bytes" where "decision_id = :decision_id";
}

/// A value on its way into a statement.
enum Bound {
    Null,
    Integer(i64),
    Text(String),
}

/// The values of one statement, each by its column's name.
struct Binds(Vec<(&'static str, Bound)>);

impl Binds {
    /// These values alone: a statement is bound what it names and no more.
    fn only(mut self, names: &[&str]) -> Self {
        self.0.retain(|(name, _)| names.contains(name));
        self
    }
}

impl Params for Binds {
    fn each(&self, bind: &mut dyn FnMut(&'static str, Value<'_>)) {
        for (name, value) in &self.0 {
            let value = match value {
                Bound::Null => Value::Null,
                Bound::Integer(value) => Value::Integer(*value),
                Bound::Text(text) => Value::Text(text),
            };
            bind(name, value);
        }
    }
}

fn text(value: impl ToString) -> Bound {
    Bound::Text(value.to_string())
}

/// A count or a time. None of them comes near the most a column holds.
fn number(value: u64) -> Bound {
    Bound::Integer(i64::try_from(value).unwrap_or(i64::MAX))
}

fn flag(value: bool) -> Bound {
    Bound::Integer(i64::from(value))
}

fn maybe<T>(value: Option<T>, bound: impl FnOnce(T) -> Bound) -> Bound {
    value.map_or(Bound::Null, bound)
}

/// A row that is not what this release wrote.
const fn corrupt(statement: &'static str) -> StoreError {
    StoreError::Corrupt { statement }
}

/// The columns of one row, read as what they hold.
struct Read<'a, 'r> {
    row: &'a Row<'r>,
    table: &'static str,
}

impl<'r> Read<'_, 'r> {
    fn text(&self, name: &str) -> Kept<&'r str> {
        self.row.text(name)
    }

    fn maybe_text(&self, name: &str) -> Kept<Option<&'r str>> {
        match self.row.get(name)? {
            Value::Null => Ok(None),
            Value::Text(text) => Ok(Some(text)),
            Value::Integer(_) | Value::Blob(_) => Err(corrupt(self.table)),
        }
    }

    fn number(&self, name: &str) -> Kept<u64> {
        u64::try_from(self.row.integer(name)?).map_err(|_| corrupt(self.table))
    }

    fn maybe_number(&self, name: &str) -> Kept<Option<u64>> {
        match self.row.get(name)? {
            Value::Null => Ok(None),
            Value::Integer(value) => u64::try_from(value)
                .map(Some)
                .map_err(|_| corrupt(self.table)),
            Value::Text(_) | Value::Blob(_) => Err(corrupt(self.table)),
        }
    }

    fn flag(&self, name: &str) -> Kept<bool> {
        Ok(self.row.integer(name)? != 0)
    }

    /// A column that holds what `parse` reads.
    fn parsed<T, E>(&self, name: &str, parse: impl FnOnce(&str) -> Result<T, E>) -> Kept<T> {
        parse(self.text(name)?).map_err(|_| corrupt(self.table))
    }

    fn maybe_parsed<T, E>(
        &self,
        name: &str,
        parse: impl FnOnce(&str) -> Result<T, E>,
    ) -> Kept<Option<T>> {
        let text = self.maybe_text(name)?;
        text.map(|text| parse(text).map_err(|_| corrupt(self.table)))
            .transpose()
    }
}

/// The one word `value` serializes to.
fn word(value: &impl Serialize) -> String {
    let written = serde_json::to_value(value).ok();
    let word = written.as_ref().and_then(|value| value.as_str());
    word.unwrap_or_default().to_owned()
}

fn from_word<T: DeserializeOwned>(text: &str) -> Result<T, serde_json::Error> {
    serde_json::from_value(serde_json::Value::String(text.to_owned()))
}

const fn ingress_word(ingress: Ingress) -> &'static str {
    match ingress {
        Ingress::Loopback => "loopback",
        Ingress::Proxy => "proxy",
        Ingress::Tunnel => "tunnel",
        Ingress::HomeSocket => "home_socket",
    }
}

fn ingress_of(text: &str) -> Result<Ingress, ()> {
    match text {
        "loopback" => Ok(Ingress::Loopback),
        "proxy" => Ok(Ingress::Proxy),
        "tunnel" => Ok(Ingress::Tunnel),
        "home_socket" => Ok(Ingress::HomeSocket),
        _ => Err(()),
    }
}

const fn platform_word(platform: Platform) -> &'static str {
    match platform {
        Platform::Telegram => "telegram",
    }
}

fn platform_of(text: &str) -> Result<Platform, ()> {
    match text {
        "telegram" => Ok(Platform::Telegram),
        _ => Err(()),
    }
}

const fn card_kind_word(kind: CardKind) -> &'static str {
    match kind {
        CardKind::Line => "line",
        CardKind::Fresh => "fresh_confirmation",
    }
}

fn card_kind_of(text: &str) -> Result<CardKind, ()> {
    match text {
        "line" => Ok(CardKind::Line),
        "fresh_confirmation" => Ok(CardKind::Fresh),
        _ => Err(()),
    }
}

const fn card_state_word(state: CardState) -> &'static str {
    match state {
        CardState::Open => "open",
        CardState::Left => "left",
        CardState::Settled => "settled",
        CardState::Spent => "spent",
        CardState::Expired => "expired",
        CardState::Withdrawn => "withdrawn",
    }
}

fn card_state_of(text: &str) -> Result<CardState, ()> {
    match text {
        "open" => Ok(CardState::Open),
        "left" => Ok(CardState::Left),
        "settled" => Ok(CardState::Settled),
        "spent" => Ok(CardState::Spent),
        "expired" => Ok(CardState::Expired),
        "withdrawn" => Ok(CardState::Withdrawn),
        _ => Err(()),
    }
}

fn binding_word(binding: FrameBinding) -> String {
    match binding {
        FrameBinding::Tincture => "tincture".to_owned(),
        FrameBinding::Thread(thread) => thread.to_string(),
        FrameBinding::Shared(thread) => thread.to_string(),
    }
}

fn binding_of(text: &str) -> Result<FrameBinding, ()> {
    if text == "tincture" {
        return Ok(FrameBinding::Tincture);
    }
    let own = ThreadId::parse(text).map(FrameBinding::Thread);
    let shared = SharedThreadId::parse(text).map(FrameBinding::Shared);
    own.or(shared).map_err(drop)
}

impl Record for PersonRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_people",
        };
        Ok(Self {
            id: read.parsed("person_id", PersonId::parse)?,
            account: read.text("account")?.to_owned(),
            administrator: read.flag("administrator")?,
            admitted: read.text("state")? == "admitted",
            rev: read.number("security_rev")?,
            log: read.text("account_log")?.to_owned(),
            read_at: read.number("read_at")?,
        })
    }
}

fn person(row: &PersonRow) -> Binds {
    let state = if row.admitted { "admitted" } else { "denied" };
    Binds(vec![
        ("person_id", text(row.id)),
        ("account", text(&row.account)),
        ("administrator", flag(row.administrator)),
        ("state", text(state)),
        ("security_rev", number(row.rev)),
        ("account_log", text(&row.log)),
        ("read_at", number(row.read_at)),
    ])
}

impl Record for AthanorRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_athanors",
        };
        Ok(Self {
            id: read.parsed("athanor_id", AthanorId::parse)?,
            person: read.parsed("person_id", PersonId::parse)?,
            name: read.text("name")?.to_owned(),
            live: read.text("state")? == "live",
            rev: read.number("security_rev")?,
        })
    }
}

impl Record for SessionRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_sessions",
        };
        Ok(Self {
            id: read.parsed("session_id", SessionId::parse)?,
            token: read.parsed("token_hash", Digest::parse)?,
            person: read.parsed("person_id", PersonId::parse)?,
            address: read.text("address")?.to_owned(),
            signer: read.parsed("signing_kid", Digest::parse)?,
            ingress: read.parsed("ingress", ingress_of)?,
            expires_at: read.number("expires_at")?,
            ended: read.flag("ended")?,
        })
    }
}

impl Record for StandingRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_standings",
        };
        let reason = read.maybe_text("reason")?.unwrap_or_default();
        let state = match read.text("state")? {
            "active" => StandingState::Active,
            "suspended" => StandingState::Suspended(reason.to_owned()),
            "revoked" => StandingState::Revoked,
            _ => return Err(corrupt(read.table)),
        };
        Ok(Self {
            id: read.parsed("standing_id", StandingId::parse)?,
            athanor: read.parsed("athanor_id", AthanorId::parse)?,
            state,
            rev: read.number("security_rev")?,
        })
    }
}

fn athanor(row: &AthanorRow) -> Binds {
    let state = if row.live { "live" } else { "archived" };
    Binds(vec![
        ("athanor_id", text(row.id)),
        ("person_id", text(row.person)),
        ("name", text(&row.name)),
        ("state", text(state)),
        ("security_rev", number(row.rev)),
    ])
}

fn standing(row: &StandingRow) -> Binds {
    let (state, reason) = match &row.state {
        StandingState::Active => ("active", None),
        StandingState::Suspended(reason) => ("suspended", Some(reason)),
        StandingState::Revoked => ("revoked", None),
    };
    Binds(vec![
        ("standing_id", text(row.id)),
        ("athanor_id", text(row.athanor)),
        ("kind", text("channel")),
        ("state", text(state)),
        ("reason", maybe(reason, text)),
        ("ceiling", text("channel")),
        ("security_rev", number(row.rev)),
    ])
}

impl Record for ChannelRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_channels",
        };
        let hash = read.maybe_parsed("code_hash", Digest::parse)?;
        let expires_at = read.maybe_number("code_expires_at")?;
        let tries = u32::try_from(read.number("code_tries")?).map_err(|_| corrupt(read.table))?;
        let code = hash.zip(expires_at).map(|(hash, expires_at)| PendingCode {
            hash,
            expires_at,
            tries,
        });
        Ok(Self {
            standing: read.parsed("standing_id", StandingId::parse)?,
            athanor: read.parsed("athanor_id", AthanorId::parse)?,
            platform: read.parsed("platform", platform_of)?,
            bot: read.parsed("bot", EntryId::parse)?,
            chat: read.maybe_text("chat")?.map(str::to_owned),
            user: read.maybe_text("external_user")?.map(str::to_owned),
            paired_by: read.maybe_text("paired_by")?.map(str::to_owned),
            allow_once: read.flag("allow_once")?,
            code,
        })
    }
}

fn channel(row: &ChannelRow) -> Binds {
    let code = row.code.as_ref();
    Binds(vec![
        ("standing_id", text(row.standing)),
        ("athanor_id", text(row.athanor)),
        ("platform", text(platform_word(row.platform))),
        ("bot", text(row.bot)),
        ("chat", maybe(row.chat.as_ref(), text)),
        ("external_user", maybe(row.user.as_ref(), text)),
        ("paired_by", maybe(row.paired_by.as_ref(), text)),
        ("allow_once", flag(row.allow_once)),
        ("code_hash", maybe(code.map(|code| code.hash), text)),
        (
            "code_expires_at",
            maybe(code.map(|code| code.expires_at), number),
        ),
        (
            "code_tries",
            number(code.map_or(0, |code| u64::from(code.tries))),
        ),
    ])
}

impl Record for EntryRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_vault_entries",
        };
        Ok(Self {
            id: read.parsed("entry_id", EntryId::parse)?,
            athanor: read.parsed("athanor_id", AthanorId::parse)?,
            name: read.text("name")?.to_owned(),
            kind: read.parsed("kind", from_word)?,
            destination: read.parsed("destination", |text| serde_json::from_str(text))?,
            disclosable: read.flag("disclosable")?,
            live: read.text("state")? == "live",
            revision: read.number("revision")?,
        })
    }
}

fn entry(row: &EntryRow) -> Kept<Binds> {
    let destination = serde_json::to_string(&row.destination).map_err(|_| StoreError::Internal)?;
    let state = if row.live { "live" } else { "revoked" };
    Ok(Binds(vec![
        ("entry_id", text(row.id)),
        ("athanor_id", text(row.athanor)),
        ("name", text(&row.name)),
        ("kind", text(word(&row.kind))),
        ("destination", text(destination)),
        ("disclosable", flag(row.disclosable)),
        ("state", text(state)),
        ("revision", number(row.revision)),
    ]))
}

/// An envelope alone.
struct Sealed(Envelope);

impl Record for Sealed {
    fn read(row: &Row<'_>) -> Kept<Self> {
        Ok(Self(Envelope(row.text("sealed")?.to_owned())))
    }
}

impl Record for CardRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_cards",
        };
        Ok(Self {
            id: read.parsed("card_id", CardId::parse)?,
            athanor: read.parsed("athanor_id", AthanorId::parse)?,
            kind: read.parsed("kind", card_kind_of)?,
            asker: read.text("asker")?.to_owned(),
            number: read.maybe_number("number")?,
            digest: read.parsed("digest", Digest::parse)?,
            manifest: read.maybe_parsed("manifest", Digest::parse)?,
            line: read.maybe_text("line")?.map(str::to_owned),
            entry: read.maybe_parsed("entry", EntryId::parse)?,
            shown: read.text("shown")?.to_owned(),
            revision: read.number("revision")?,
            state: read.parsed("state", card_state_of)?,
            verdict: read.maybe_parsed("verdict", from_word::<Verdict>)?,
            deadline: read.maybe_number("deadline")?,
            seq: read.number("seq")?,
        })
    }
}

fn card(row: &CardRow) -> Binds {
    Binds(vec![
        ("card_id", text(row.id)),
        ("athanor_id", text(row.athanor)),
        ("kind", text(card_kind_word(row.kind))),
        ("asker", text(&row.asker)),
        ("number", maybe(row.number, number)),
        ("digest", text(row.digest)),
        ("manifest", maybe(row.manifest, text)),
        ("line", maybe(row.line.as_ref(), text)),
        ("entry", maybe(row.entry, text)),
        ("shown", text(&row.shown)),
        ("revision", number(row.revision)),
        ("state", text(card_state_word(row.state))),
        ("verdict", maybe(row.verdict.as_ref().map(word), text)),
        ("deadline", maybe(row.deadline, number)),
        ("seq", number(row.seq)),
    ])
}

impl Record for CardEvent {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_card_events",
        };
        Ok(Self {
            seq: read.number("seq")?,
            athanor: read.parsed("athanor_id", AthanorId::parse)?,
            card: read.parsed("card_id", CardId::parse)?,
            revision: read.number("revision")?,
            state: read.parsed("state", card_state_of)?,
            verdict: read.maybe_parsed("verdict", from_word::<Verdict>)?,
            deadline: read.maybe_number("deadline")?,
        })
    }
}

impl Record for AnswerRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_answers",
        };
        Ok(Self {
            athanor: read.parsed("athanor_id", AthanorId::parse)?,
            caller: read.parsed("caller", Digest::parse)?,
            line: read.text("line")?.to_owned(),
            allow: read.text("verdict")? == "allow",
            entry: read.maybe_parsed("entry", EntryId::parse)?,
            until: read.maybe_number("until")?,
        })
    }
}

impl Record for FrameRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_frames",
        };
        Ok(Self {
            id: read.parsed("frame_id", FrameId::parse)?,
            person: read.parsed("person_id", PersonId::parse)?,
            athanor: read.parsed("athanor_id", AthanorId::parse)?,
            session: read.parsed("session_id", SessionId::parse)?,
            entry: read.parsed("entry", EntryRef::parse)?,
            manifest: read.parsed("manifest", Digest::parse)?,
            binding: read.parsed("binding", binding_of)?,
            expires_at: read.number("expires_at")?,
            open: read.text("state")? == "open",
        })
    }
}

fn frame(row: &FrameRow) -> Binds {
    let state = if row.open { "open" } else { "ended" };
    Binds(vec![
        ("frame_id", text(row.id)),
        ("person_id", text(row.person)),
        ("athanor_id", text(row.athanor)),
        ("session_id", text(row.session)),
        ("entry", text(&row.entry)),
        ("manifest", text(row.manifest)),
        ("binding", text(binding_word(row.binding))),
        ("expires_at", number(row.expires_at)),
        ("state", text(state)),
    ])
}

impl Record for DecisionRow {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let read = Read {
            row,
            table: "sanctum_decisions",
        };
        Ok(Self {
            id: read.number("decision_id")?,
            person: read.maybe_parsed("person_id", PersonId::parse)?,
            actor: read.maybe_text("actor")?.map(str::to_owned),
            named: read.text("named")?.to_owned(),
            stream: read.flag("stream")?,
            scope: read.maybe_text("scope")?.map(str::to_owned),
            digest: read.parsed("digest", Digest::parse)?,
            bytes: read.number("bytes")?,
            idem: read.maybe_text("idem")?.map(str::to_owned),
            keyed: read.flag("keyed")?,
            admitted: read.flag("admitted")?,
            refusal: read.maybe_text("refusal")?.map(str::to_owned),
            at: read.number("at")?,
            ended_at: read.maybe_number("ended_at")?,
            answer_bytes: read.number("answer_bytes")?,
        })
    }
}

fn decision(row: &DecisionRow) -> Binds {
    Binds(vec![
        ("decision_id", number(row.id)),
        ("person_id", maybe(row.person, text)),
        ("actor", maybe(row.actor.as_ref(), text)),
        ("named", text(&row.named)),
        ("stream", flag(row.stream)),
        ("scope", maybe(row.scope.as_ref(), text)),
        ("digest", text(row.digest)),
        ("bytes", number(row.bytes)),
        ("idem", maybe(row.idem.as_ref(), text)),
        ("keyed", flag(row.keyed)),
        ("admitted", flag(row.admitted)),
        ("refusal", maybe(row.refusal.as_ref(), text)),
        ("at", number(row.at)),
        ("ended_at", maybe(row.ended_at, number)),
        ("answer_bytes", number(row.answer_bytes)),
    ])
}

/// One number a query answers under `name`.
struct Counted<const NAME: usize>(u64);

const COUNT: usize = 0;
const SEQ: usize = 1;
const DECISION_ID: usize = 2;

impl<const NAME: usize> Record for Counted<NAME> {
    fn read(row: &Row<'_>) -> Kept<Self> {
        let name = ["count", "seq", "decision_id"][NAME];
        u64::try_from(row.integer(name)?)
            .map(Self)
            .map_err(|_| StoreError::Internal)
    }
}

/// Sanctum's rows as one transaction sees them: every statement that
/// reads.
pub(crate) struct Rows<'t, 'x>(SecurityRead<'t, 'x>);

/// The same rows in the writer's transaction: every statement that reads,
/// and every one that writes.
pub(crate) struct RowsMut<'t, 'x> {
    read: Rows<'t, 'x>,
    tx: SecurityTx<'t, 'x>,
}

impl<'t, 'x> Rows<'t, 'x> {
    pub(crate) fn of(rows: SecurityRead<'t, 'x>) -> Self {
        Self(rows)
    }
}

impl<'t, 'x> RowsMut<'t, 'x> {
    pub(crate) fn of(rows: SecurityTx<'t, 'x>) -> Self {
        Self {
            read: Rows(rows.read()),
            tx: rows,
        }
    }
}

/// What the writer's transaction reads is what any reads.
impl<'t, 'x> Deref for RowsMut<'t, 'x> {
    type Target = Rows<'t, 'x>;

    fn deref(&self) -> &Rows<'t, 'x> {
        &self.read
    }
}

type Sql = Query<SanctumTables>;

impl Rows<'_, '_> {
    fn one<R: Record>(&self, query: &'static Sql, binds: Binds) -> Kept<Option<R>> {
        self.0.one(query, binds)
    }

    fn many<R: Record>(&self, query: &'static Sql, binds: Binds) -> Kept<Vec<R>> {
        self.0.many(query, binds)
    }

    fn counted<const NAME: usize>(&self, query: &'static Sql) -> Kept<u64> {
        let counted: Option<Counted<NAME>> = self.one(query, Binds(Vec::new()))?;
        Ok(counted.map_or(0, |counted| counted.0))
    }
}

impl Rows<'_, '_> {
    pub(crate) fn person(&self, id: PersonId) -> Kept<Option<PersonRow>> {
        self.one(PERSON, Binds(vec![("person_id", text(id))]))
    }

    pub(crate) fn person_of(&self, account: &str) -> Kept<Option<PersonRow>> {
        self.one(PERSON_OF, Binds(vec![("account", text(account))]))
    }

    pub(crate) fn people(&self) -> Kept<u64> {
        self.counted::<COUNT>(PEOPLE)
    }

    pub(crate) fn athanor_of(&self, person: PersonId) -> Kept<Option<AthanorRow>> {
        self.one(ATHANOR_OF, Binds(vec![("person_id", text(person))]))
    }

    pub(crate) fn athanor(&self, id: AthanorId) -> Kept<Option<AthanorRow>> {
        self.one(ATHANOR, Binds(vec![("athanor_id", text(id))]))
    }

    pub(crate) fn session(&self, id: SessionId) -> Kept<Option<SessionRow>> {
        self.one(SESSION, Binds(vec![("session_id", text(id))]))
    }

    pub(crate) fn session_by(&self, token: &Digest) -> Kept<Option<SessionRow>> {
        self.one(SESSION_BY, Binds(vec![("token_hash", text(token))]))
    }

    pub(crate) fn sessions_of(&self, person: PersonId) -> Kept<Vec<SessionRow>> {
        self.many(SESSIONS_OF, Binds(vec![("person_id", text(person))]))
    }

    pub(crate) fn standing(&self, id: StandingId) -> Kept<Option<StandingRow>> {
        self.one(STANDING, Binds(vec![("standing_id", text(id))]))
    }

    pub(crate) fn channel(&self, standing: StandingId) -> Kept<Option<ChannelRow>> {
        self.one(CHANNEL, Binds(vec![("standing_id", text(standing))]))
    }

    pub(crate) fn channels(&self) -> Kept<Vec<ChannelRow>> {
        self.many(CHANNELS, Binds(Vec::new()))
    }

    pub(crate) fn entry(&self, id: EntryId) -> Kept<Option<EntryRow>> {
        self.one(ENTRY, Binds(vec![("entry_id", text(id))]))
    }

    pub(crate) fn entries(&self, athanor: AthanorId) -> Kept<Vec<EntryRow>> {
        self.many(ENTRIES, Binds(vec![("athanor_id", text(athanor))]))
    }

    pub(crate) fn envelope(&self, entry: EntryId, revision: u64) -> Kept<Option<Envelope>> {
        let binds = Binds(vec![
            ("entry_id", text(entry)),
            ("revision", number(revision)),
        ]);
        let sealed: Option<Sealed> = self.one(ENVELOPE, binds)?;
        Ok(sealed.map(|sealed| sealed.0))
    }

    pub(crate) fn card(&self, id: CardId) -> Kept<Option<CardRow>> {
        self.one(CARD, Binds(vec![("card_id", text(id))]))
    }

    pub(crate) fn card_events_after(&self, athanor: AthanorId, seq: u64) -> Kept<Vec<CardEvent>> {
        let binds = Binds(vec![("athanor_id", text(athanor)), ("seq", number(seq))]);
        self.many(CARD_EVENTS_AFTER, binds)
    }

    pub(crate) fn cards_waiting(&self, athanor: AthanorId) -> Kept<Vec<CardRow>> {
        self.many(CARDS_WAITING, Binds(vec![("athanor_id", text(athanor))]))
    }

    pub(crate) fn card_asked(
        &self,
        athanor: AthanorId,
        asker: &str,
        number_: u64,
    ) -> Kept<Option<CardRow>> {
        let binds = Binds(vec![
            ("athanor_id", text(athanor)),
            ("asker", text(asker)),
            ("number", number(number_)),
        ]);
        self.one(CARD_ASKED, binds)
    }

    pub(crate) fn last_card_seq(&self) -> Kept<u64> {
        self.counted::<SEQ>(LAST_CARD_SEQ)
    }

    pub(crate) fn answer(
        &self,
        athanor: AthanorId,
        caller: &Digest,
        line: &str,
    ) -> Kept<Option<AnswerRow>> {
        let binds = Binds(vec![
            ("athanor_id", text(athanor)),
            ("caller", text(caller)),
            ("line", text(line)),
        ]);
        self.one(ANSWER, binds)
    }

    pub(crate) fn frame(&self, id: FrameId) -> Kept<Option<FrameRow>> {
        self.one(FRAME, Binds(vec![("frame_id", text(id))]))
    }

    pub(crate) fn decision_of(&self, person: PersonId, idem: &str) -> Kept<Option<DecisionRow>> {
        let binds = Binds(vec![("person_id", text(person)), ("idem", text(idem))]);
        self.one(DECISION_OF, binds)
    }

    pub(crate) fn decision(&self, id: u64) -> Kept<Option<DecisionRow>> {
        self.one(DECISION, Binds(vec![("decision_id", number(id))]))
    }

    pub(crate) fn last_decision(&self) -> Kept<u64> {
        self.counted::<DECISION_ID>(LAST_DECISION)
    }
}

impl RowsMut<'_, '_> {
    /// Runs a change that is of exactly one row.
    fn run(&self, change: &'static Change<SanctumTables>, binds: Binds) -> Kept<()> {
        self.tx.run(change, binds).map(drop)
    }
}

impl RowsMut<'_, '_> {
    pub(crate) fn add_person(&self, row: &PersonRow) -> Kept<()> {
        self.run(ADD_PERSON, person(row))
    }

    pub(crate) fn set_person(&self, row: &PersonRow) -> Kept<()> {
        let names = [
            "person_id",
            "administrator",
            "state",
            "security_rev",
            "account_log",
            "read_at",
        ];
        self.run(SET_PERSON, person(row).only(&names))
    }

    pub(crate) fn add_athanor(&self, row: &AthanorRow) -> Kept<()> {
        self.run(ADD_ATHANOR, athanor(row))
    }

    pub(crate) fn set_athanor(&self, row: &AthanorRow) -> Kept<()> {
        let names = ["athanor_id", "state", "security_rev"];
        self.run(SET_ATHANOR, athanor(row).only(&names))
    }

    pub(crate) fn add_session(&self, row: &SessionRow) -> Kept<()> {
        let binds = Binds(vec![
            ("session_id", text(row.id)),
            ("token_hash", text(row.token)),
            ("person_id", text(row.person)),
            ("address", text(&row.address)),
            ("signing_kid", text(row.signer)),
            ("ingress", text(ingress_word(row.ingress))),
            ("expires_at", number(row.expires_at)),
            ("ended", flag(row.ended)),
        ]);
        self.run(ADD_SESSION, binds)
    }

    pub(crate) fn set_session(&self, row: &SessionRow) -> Kept<()> {
        let binds = Binds(vec![
            ("session_id", text(row.id)),
            ("ended", flag(row.ended)),
        ]);
        self.run(SET_SESSION, binds)
    }

    pub(crate) fn add_standing(&self, row: &StandingRow) -> Kept<()> {
        self.run(ADD_STANDING, standing(row))
    }

    pub(crate) fn set_standing(&self, row: &StandingRow) -> Kept<()> {
        let names = ["standing_id", "state", "reason", "security_rev"];
        self.run(SET_STANDING, standing(row).only(&names))
    }

    pub(crate) fn add_channel(&self, row: &ChannelRow) -> Kept<()> {
        self.run(ADD_CHANNEL, channel(row))
    }

    pub(crate) fn set_channel(&self, row: &ChannelRow) -> Kept<()> {
        let names = [
            "standing_id",
            "chat",
            "external_user",
            "paired_by",
            "allow_once",
            "code_hash",
            "code_expires_at",
            "code_tries",
        ];
        self.run(SET_CHANNEL, channel(row).only(&names))
    }

    pub(crate) fn add_entry(&self, row: &EntryRow) -> Kept<()> {
        self.run(ADD_ENTRY, entry(row)?)
    }

    pub(crate) fn set_entry(&self, row: &EntryRow) -> Kept<()> {
        let names = [
            "entry_id",
            "name",
            "kind",
            "destination",
            "disclosable",
            "state",
            "revision",
        ];
        self.run(SET_ENTRY, entry(row)?.only(&names))
    }

    pub(crate) fn add_envelope(
        &self,
        athanor: AthanorId,
        entry: EntryId,
        revision: u64,
        sealed: &Envelope,
    ) -> Kept<()> {
        let binds = Binds(vec![
            ("entry_id", text(entry)),
            ("revision", number(revision)),
            ("athanor_id", text(athanor)),
            ("sealed", text(&sealed.0)),
        ]);
        self.run(ADD_ENVELOPE, binds)
    }

    pub(crate) fn add_card(&self, row: &CardRow) -> Kept<()> {
        self.run(ADD_CARD, card(row))
    }

    pub(crate) fn set_card(&self, row: &CardRow) -> Kept<()> {
        let names = [
            "card_id", "entry", "revision", "state", "verdict", "deadline", "seq",
        ];
        self.run(SET_CARD, card(row).only(&names))
    }

    pub(crate) fn add_card_event(&self, event: &CardEvent) -> Kept<()> {
        let binds = Binds(vec![
            ("seq", number(event.seq)),
            ("athanor_id", text(event.athanor)),
            ("card_id", text(event.card)),
            ("revision", number(event.revision)),
            ("state", text(card_state_word(event.state))),
            ("verdict", maybe(event.verdict.as_ref().map(word), text)),
            ("deadline", maybe(event.deadline, number)),
        ]);
        self.run(ADD_CARD_EVENT, binds)
    }

    pub(crate) fn put_answer(&self, row: &AnswerRow) -> Kept<()> {
        let of = || {
            vec![
                ("athanor_id", text(row.athanor)),
                ("caller", text(row.caller)),
                ("line", text(&row.line)),
            ]
        };
        self.run(DROP_ANSWER, Binds(of()))?;
        let mut binds = of();
        binds.extend([
            ("verdict", text(if row.allow { "allow" } else { "deny" })),
            ("entry", maybe(row.entry, text)),
            ("until", maybe(row.until, number)),
        ]);
        self.run(ADD_ANSWER, Binds(binds))
    }

    pub(crate) fn add_frame(&self, row: &FrameRow) -> Kept<()> {
        self.run(ADD_FRAME, frame(row))
    }

    pub(crate) fn set_frame(&self, row: &FrameRow) -> Kept<()> {
        let names = ["frame_id", "expires_at", "state"];
        self.run(SET_FRAME, frame(row).only(&names))
    }

    pub(crate) fn end_frames(&self, session: SessionId) -> Kept<()> {
        self.run(END_FRAMES, Binds(vec![("session_id", text(session))]))
    }

    pub(crate) fn add_decision(&self, row: &DecisionRow) -> Kept<()> {
        self.run(ADD_DECISION, decision(row))
    }

    pub(crate) fn set_decision(&self, row: &DecisionRow) -> Kept<()> {
        let names = [
            "decision_id",
            "keyed",
            "refusal",
            "ended_at",
            "answer_bytes",
        ];
        self.run(SET_DECISION, decision(row).only(&names))
    }

    pub(crate) fn emit(&self, athanor: AthanorId, record: OutboxRecord) -> Kept<()> {
        let scope = Some(ScopeId::Athanor(athanor));
        self.tx.emit(scope, record).map(drop)
    }

    pub(crate) fn signal(&self, head: Head) {
        self.tx.signal(head);
    }
}

#[cfg(test)]
mod tests {
    use super::SanctumTables;
    use crate::deck::FrameCalls;

    #[test]
    fn a_home_opens_with_sanctums_tables_and_runs_every_statement() {
        arca::testkit::check::<SanctumTables>();
    }

    #[test]
    fn the_consumer_keeps_its_place_in_the_homes_own_tables() {
        arca::testkit::check_consumer::<FrameCalls>();
    }
}
