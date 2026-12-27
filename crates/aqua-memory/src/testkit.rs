// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Memory for its own and `cyfrd`'s tests: messages, turns and runs a test
//! lists, and an Aqua that says in the outbox that there are any.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use aqua_core::{CapturedMessage, CapturedTurn, MessageKind};
use arca::{
    AthanorGrant, AthanorTx, Delivery, Domain, DomainSpec, Migration, OutboxRecord, ScopedRead,
    ScopedTx, SearchIndex, Statement, Statements, StoreError, Table, WriteTx,
};
use opus::{RUN_ENDS, RunEnded, RunView};
use prima::task::BoxFuture;
use prima::{
    Class, MessageId, Reason, Refusal, Revision, RunId, ScopeId, ScopeSet, SharedThreadId, TurnId,
};
use sanctum::testing::numbered;
use sanctum::{Sanctum, TURN_ENDED, TurnEnded};
use serde_json::json;

use crate::consumers::{Purge, Ran};
use crate::learned::Learned;
use crate::publish::{self, Next};
use crate::{AquaMemory, CaptureScope, CaptureSource, Embedder, MESSAGE_POSTED, Meaning};

/// Committed messages and turns by the scope they are in. One read from
/// another scope is not there.
#[derive(Default)]
pub struct FakeCaptureSource {
    messages: BTreeMap<(ScopeId, MessageId), CapturedMessage>,
    turns: BTreeMap<(ScopeId, TurnId), CapturedTurn>,
}

impl FakeCaptureSource {
    pub fn message(mut self, scope: ScopeId, message: CapturedMessage) -> Self {
        self.messages.insert((scope, message.id), message);
        self
    }

    pub fn turn(mut self, scope: ScopeId, turn: CapturedTurn) -> Self {
        self.turns.insert((scope, turn.id), turn);
        self
    }
}

impl CaptureSource for FakeCaptureSource {
    fn message<'x>(
        &self,
        _tx: &WriteTx<'x>,
        scope: CaptureScope<'_, 'x>,
        id: MessageId,
    ) -> Result<Option<CapturedMessage>, Refusal> {
        let scope = match scope {
            CaptureScope::Athanor(grant) => ScopeId::Athanor(grant.athanor()),
            CaptureScope::Shared(seat) => ScopeId::Shared(seat.thread()),
        };
        Ok(self.messages.get(&(scope, id)).cloned())
    }

    fn turn<'x>(
        &self,
        _tx: &WriteTx<'x>,
        grant: &AthanorGrant<'x>,
        id: TurnId,
    ) -> Result<Option<CapturedTurn>, Refusal> {
        Ok(self
            .turns
            .get(&(ScopeId::Athanor(grant.athanor()), id))
            .cloned())
    }
}

/// The runs a test lists, by the scope they are in.
#[derive(Default)]
pub struct FakeRuns(BTreeMap<(ScopeId, RunId), RunView>);

impl FakeRuns {
    pub fn run(mut self, scope: ScopeId, run: RunView) -> Self {
        self.0.insert((scope, run.id), run);
        self
    }
}

impl Ran for FakeRuns {
    fn run(&self, rows: &AthanorTx<'_, '_>, id: RunId) -> Result<Option<RunView>, Refusal> {
        Ok(self.0.get(&(rows.scope(), id)).cloned())
    }
}

/// An embedder that knows which words mean alike, as a test lists them, and
/// no other word.
#[derive(Default)]
pub struct FakeEmbedder {
    alike: Vec<BTreeSet<String>>,
    /// Whether it answers nobody.
    is_down: bool,
}

impl FakeEmbedder {
    pub fn alike(mut self, words: &[&str]) -> Self {
        let words = words.iter().map(|word| (*word).to_owned());
        self.alike.push(words.collect());
        self
    }

    pub fn down(mut self) -> Self {
        self.is_down = true;
        self
    }
}

impl Embedder for FakeEmbedder {
    fn id(&self) -> &'static str {
        "words-alike"
    }

    fn embed<'a>(
        &'a self,
        _whose: ScopeId,
        text: &'a str,
    ) -> BoxFuture<'a, Result<Vec<f32>, Refusal>> {
        const DOWN: Refusal = Refusal::new(
            Class::Unavailable,
            Reason::new("embedder_down"),
            "Nothing says what this means.",
        );
        Box::pin(async move {
            if self.is_down {
                return Err(DOWN);
            }
            let words: BTreeSet<_> = text.split_whitespace().map(str::to_lowercase).collect();
            let has = |alike: &BTreeSet<String>| f32::from(u8::from(!alike.is_disjoint(&words)));
            Ok(self.alike.iter().map(has).collect())
        })
    }
}

/// Stands where Opus does in a test's home, and for Aqua too: it has no
/// table, and emits what they do. Opus's own tables come after those of a
/// domain that this crate may not name.
enum SaysTables {}

impl Domain for SaysTables {
    const PREFIX: &'static str = "opus_";
    const AFTER: &'static [&'static str] = &[];
    const MIGRATIONS: &'static [Migration] = &[];
    const TABLES: &'static [Table] = &[];
    const SEARCH: &'static [SearchIndex] = &[];
}

impl Statements for SaysTables {
    const ALL: &'static [Statement] = &[];
}

/// What emits Aqua's records and Opus's, for a home that has neither.
pub const SAYS: DomainSpec =
    DomainSpec::of::<SaysTables>().emitting(&[MESSAGE_POSTED, TURN_ENDED, RUN_ENDS]);

fn owes(
    rows: &impl ScopedTx,
    kind: arca::RecordKind,
    (id, revision): (String, u64),
    payload: serde_json::Value,
) -> Result<(), StoreError> {
    let record = OutboxRecord {
        kind,
        source_id: id,
        source_revision: Revision(revision),
        payload,
    };
    rows.emit(record).map(drop)
}

/// Says that `message` was committed in `rows`, as Aqua does.
pub fn posted(
    rows: &impl ScopedTx,
    thread: prima::ThreadRef,
    message: MessageId,
) -> Result<(), StoreError> {
    let payload = json!({ "thread": thread, "message": message });
    owes(rows, MESSAGE_POSTED, (message.to_string(), 1), payload)
}

/// Says that `turn` ended, at this revision.
pub fn turn_ended(rows: &impl ScopedTx, turn: TurnId, revision: u64) -> Result<(), StoreError> {
    let payload = json!(TurnEnded { turn });
    owes(rows, TURN_ENDED, (turn.to_string(), revision), payload)
}

/// Says that `run` ended, as Opus does.
pub fn run_ended(rows: &impl ScopedTx, run: RunId) -> Result<(), StoreError> {
    owes(
        rows,
        RUN_ENDS,
        (run.to_string(), 1),
        json!(RunEnded { run }),
    )
}

/// What a person said, as the `number`th message there is, written from
/// `sources`.
pub fn message_of(number: u64, text: &str, sources: ScopeSet) -> CapturedMessage {
    CapturedMessage {
        id: MessageId::mint(1, numbered(number)),
        revision: Revision(1),
        kind: MessageKind::Person,
        text: text.to_owned(),
        source_scopes: sources,
    }
}

/// The embedder that `remembers` says a memory's meaning by: `[1.0]`.
pub const REMEMBERED_BY: &str = "one-number";

/// Writes `message` down in `rows` and publishes it in the same transaction,
/// for a test of what is found.
pub fn remembers(
    tx: &WriteTx<'_>,
    rows: &impl ScopedTx,
    message: CapturedMessage,
) -> Result<(), StoreError> {
    let kept = Learned::from(message).keep(tx, rows, tx.now());
    kept.map_err(|_| StoreError::Internal)?;
    let meaning = Meaning::new(REMEMBERED_BY, &[1.0]);
    publish::now(rows, meaning.as_ref()).map_err(|_| StoreError::Internal)
}

/// What a memory was written from: these threads, and nothing else.
pub fn drawn_from(threads: impl IntoIterator<Item = SharedThreadId>) -> ScopeSet {
    threads.into_iter().map(ScopeId::Shared).collect()
}

impl AquaMemory {
    /// A Memory of what a test lists. It starts nothing: a test hands it
    /// each record.
    pub fn scripted(
        sanctum: Arc<Sanctum>,
        source: impl CaptureSource + 'static,
        runs: FakeRuns,
    ) -> Self {
        Self::of(sanctum, Arc::new(runs), Arc::new(source))
    }

    /// Hands the capture the next record it is owed.
    pub async fn captures(&self) -> Result<Delivery, StoreError> {
        let store = self.sanctum.store();
        store.deliver(&Arc::new(self.capture())).await
    }

    /// Hands the purge the next record it is owed.
    pub async fn purges(&self) -> Result<Delivery, StoreError> {
        let store = self.sanctum.store();
        store.deliver(&Arc::new(Purge(self.sanctum.clone()))).await
    }

    /// Publishes until there is nothing to do before something else is
    /// captured, or until it fails.
    pub async fn publishes(&self) -> Result<(), StoreError> {
        let publish = Arc::new(self.publish());
        loop {
            match publish.once(self.sanctum.store()).await? {
                Next::Again => {}
                Next::Wait | Next::Over => return Ok(()),
                Next::Later(_) => return Err(StoreError::Internal),
            }
        }
    }

    /// Captures and publishes everything that is owed.
    pub async fn catches_up(&self) -> Result<(), StoreError> {
        while self.captures().await? != Delivery::Idle {}
        self.publishes().await
    }
}
