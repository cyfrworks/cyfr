// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every operation and stream by name, and the mailbox that calls come in
//! by.
//!
//! One operation may call another. So the mailbox is made before anything
//! that sends to it, and each call is a task of its own: a call that waits
//! for another holds nobody else back.

use std::collections::BTreeMap;
use std::sync::Arc;

use aqua::Aqua;
use aqua_memory::AquaMemory;
use canvas::Canvas;
use compendium::Compendium;
use opus::Opus;
use prima::op::{Keyed, Replay};
use prima::task::{BoxFuture, Tasks, Token};
use prima::{Class, OpName, Operation, Reason, Refusal, Seq, Stage, Stream, StreamName};
use sanctum::{
    Admitted, Caller, Dispatch, Event, Gate, Grant, Handlers, Outcome, RawCall, RawSubject, Repeat,
    Sanctum, Source, Subscribe, Subscription, unrepeatable,
};
use tokio::sync::{mpsc, oneshot};

use crate::generated::roster::install;

/// How many calls wait to be taken before a sender waits too.
const MAILBOX: usize = 256;

const UNKNOWN: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("not_offered_here"),
    "This CYFR can't do that.",
);
const CLOSED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("home_closing"),
    "This CYFR is shutting down. Try again once it is back.",
);
/// The call was taken and its answer never came: it may have happened.
const LOST: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("answer_lost"),
    "This may or may not have been done. Check before you try again.",
);

enum Letter {
    Call(Dispatch, oneshot::Sender<Outcome>),
    Subscribe(Subscribe, oneshot::Sender<Result<Subscription, Refusal>>),
}

/// The half that Sanctum holds.
pub(crate) struct Sending(mpsc::Sender<Letter>);

/// The half the roster holds.
pub(crate) struct Receiving(mpsc::Receiver<Letter>);

pub(crate) fn mailbox() -> (Sending, Receiving) {
    let (sending, receiving) = mpsc::channel(MAILBOX);
    (Sending(sending), Receiving(receiving))
}

impl Sending {
    /// Sends the letter that `writes` makes of whom to answer, and waits for
    /// the answer: none if whoever had it is gone.
    async fn posts<T>(
        &self,
        writes: impl FnOnce(oneshot::Sender<T>) -> Letter,
    ) -> Result<Option<T>, Refusal> {
        let (answer, answered) = oneshot::channel();
        let sent = self.0.send(writes(answer)).await;
        sent.map_err(|_| CLOSED)?;
        Ok(answered.await.ok())
    }
}

impl Handlers for Sending {
    fn call(&self, call: Dispatch) -> BoxFuture<'_, Outcome> {
        Box::pin(async move {
            let answered = self.posts(|answer| Letter::Call(call, answer)).await?;
            answered.unwrap_or_else(|| Err(LOST.into()))
        })
    }

    fn subscribe(&self, asked: Subscribe) -> BoxFuture<'_, Result<Subscription, Refusal>> {
        Box::pin(async move {
            let opened = self
                .posts(|answer| Letter::Subscribe(asked, answer))
                .await?;
            // Opening a stream changes nothing, so asking again is safe.
            opened.unwrap_or(Err(CLOSED))
        })
    }
}

/// Whoever answers for a family. A generated entry binds each name to a
/// method of one of these.
pub(crate) struct Owners {
    pub(crate) sanctum: Arc<Sanctum>,
    pub(crate) compendium: Arc<Compendium>,
    pub(crate) opus: Arc<Opus>,
    pub(crate) canvas: Arc<Canvas>,
    pub(crate) aqua: Arc<Aqua>,
    pub(crate) aqua_memory: Arc<AquaMemory>,
}

type Call = Box<dyn Fn(Caller, RawCall) -> BoxFuture<'static, Outcome> + Send + Sync>;
type Open = Box<
    dyn Fn(Caller, RawSubject, Option<Seq>) -> BoxFuture<'static, Result<Subscription, Refusal>>
        + Send
        + Sync,
>;

/// What answers a call of `O` that the Gate let through as a `C`.
pub(crate) trait Answers<C, O: Operation>:
    Fn(C) -> BoxFuture<'static, Result<O::Answer, Refusal>> + Send + Sync + 'static
{
}

impl<C, O: Operation, F> Answers<C, O> for F where
    F: Fn(C) -> BoxFuture<'static, Result<O::Answer, Refusal>> + Send + Sync + 'static
{
}

/// Each name and what answers it.
pub(crate) struct Table {
    gate: Gate,
    operations: BTreeMap<OpName, Call>,
    streams: BTreeMap<StreamName, Open>,
}

impl Table {
    pub(crate) fn new(gate: Gate) -> Self {
        Self {
            gate,
            operations: BTreeMap::new(),
            streams: BTreeMap::new(),
        }
    }

    /// Answers `O` with `first`: the Gate admits the call, `first` takes
    /// what it admitted, and the Gate writes down how it ended.
    pub(crate) fn operation<O: Operation>(&mut self, first: impl Answers<Admitted<O>, O>) {
        let keyed = O::DECL.replay == Replay::Keyed;
        assert!(!keyed, "{} says what it answers a repeat", O::NAME);
        self.answered(first, unrepeatable::<O>);
    }

    /// The same for one whose calls carry a key. `repeat` answers the same
    /// call made again, from what `first` left.
    pub(crate) fn keyed<O: Keyed>(
        &mut self,
        first: impl Answers<Admitted<O>, O>,
        repeat: impl Answers<Repeat<O>, O>,
    ) {
        self.answered(first, repeat);
    }

    fn answered<O: Operation>(
        &mut self,
        first: impl Answers<Admitted<O>, O>,
        repeat: impl Answers<Repeat<O>, O>,
    ) {
        let (gate, handles) = (self.gate.clone(), Arc::new((first, repeat)));
        let call: Call = Box::new(move |caller, raw| {
            let (gate, handles) = (gate.clone(), handles.clone());
            Box::pin(async move {
                let (first, repeat) = &*handles;
                let (first, repeat) = (|call| first(call), |call| repeat(call));
                gate.answer::<O>(&caller, raw, first, repeat).await
            })
        });
        let taken = self.operations.insert(O::NAME, call);
        assert!(taken.is_none(), "{} has two owners", O::NAME);
    }

    /// Opens `S` with `open`, under a grant that ends it when the right
    /// does.
    pub(crate) fn stream<S: Stream>(
        &mut self,
        open: impl Fn(
            Grant<S>,
            Option<Seq>,
        ) -> BoxFuture<'static, Result<Source<Event<S::Item>>, Refusal>>
        + Send
        + Sync
        + 'static,
    ) {
        let (gate, open) = (self.gate.clone(), Arc::new(open));
        let subscribe: Open = Box::new(move |caller, subject, after| {
            let (gate, open) = (gate.clone(), open.clone());
            Box::pin(async move {
                let grant = gate.open::<S>(&caller, subject).await?;
                let ends = grant.ends().clone();
                let items = open(grant, after).await?.into_json();
                Ok(Subscription::new(S::DECL, items, ends))
            })
        });
        let taken = self.streams.insert(S::NAME, subscribe);
        assert!(taken.is_none(), "{} has two owners", S::NAME);
    }
}

pub(crate) struct Roster {
    receiving: Receiving,
    table: Table,
}

impl Roster {
    pub(crate) fn new(
        receiving: Receiving,
        sanctum: &Arc<Sanctum>,
        compendium: &Arc<Compendium>,
        opus: &Arc<Opus>,
        canvas: &Arc<Canvas>,
        aqua: &Arc<Aqua>,
        aqua_memory: &Arc<AquaMemory>,
    ) -> Self {
        let owners = Owners {
            sanctum: sanctum.clone(),
            compendium: compendium.clone(),
            opus: opus.clone(),
            canvas: canvas.clone(),
            aqua: aqua.clone(),
            aqua_memory: aqua_memory.clone(),
        };
        let mut table = Table::new(sanctum.gate().clone());
        install(&mut table, &owners);
        Self { receiving, table }
    }

    /// Takes each call as it comes and starts it as a task of its own, until
    /// `token` is cancelled or nobody can send any more.
    pub(crate) async fn run(mut self, tasks: Arc<dyn Tasks>, token: Token) {
        loop {
            let letter = tokio::select! {
                () = token.cancelled() => return,
                letter = self.receiving.0.recv() => letter,
            };
            match letter {
                None => return,
                Some(Letter::Call(call, answer)) => {
                    let outcome = match self.table.operations.get(&call.name) {
                        Some(handle) => handle(call.caller, call.raw),
                        None => Box::pin(async { Err(UNKNOWN.at(Stage::Known).into()) }),
                    };
                    // Whoever asked may be gone. The call is made all the
                    // same.
                    tasks.effect("call", Box::pin(async { drop(answer.send(outcome.await)) }));
                }
                Some(Letter::Subscribe(asked, answer)) => {
                    let opened = match self.table.streams.get(&asked.name) {
                        Some(open) => open(asked.caller, asked.subject, asked.after),
                        None => Box::pin(async { Err(UNKNOWN.at(Stage::Known)) }),
                    };
                    tasks.effect(
                        "subscribe",
                        Box::pin(async { drop(answer.send(opened.await)) }),
                    );
                }
            }
        }
    }
}

#[cfg(test)]
#[expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]
#[path = "../tests/unit/roster.rs"]
mod tests;
