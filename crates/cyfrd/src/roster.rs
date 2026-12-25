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
    "There is no such operation here.",
);
const CLOSED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("home_closing"),
    "This home is closing.",
);
/// The call was taken and its answer never came: it may have happened.
const LOST: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("answer_lost"),
    "What was asked may or may not have happened.",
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

impl Handlers for Sending {
    fn call(&self, call: Dispatch) -> BoxFuture<'_, Outcome> {
        Box::pin(async move {
            let (answer, answered) = oneshot::channel();
            self.0
                .send(Letter::Call(call, answer))
                .await
                .map_err(|_| CLOSED)?;
            answered.await.unwrap_or_else(|_| Err(LOST.into()))
        })
    }

    fn subscribe(&self, subscribe: Subscribe) -> BoxFuture<'_, Result<Subscription, Refusal>> {
        Box::pin(async move {
            let (answer, answered) = oneshot::channel();
            self.0
                .send(Letter::Subscribe(subscribe, answer))
                .await
                .map_err(|_| CLOSED)?;
            // Opening a stream changes nothing, so asking again is safe.
            answered.await.unwrap_or(Err(CLOSED))
        })
    }
}

/// Whoever answers for a family. A generated entry binds each name to a
/// method of one of these.
pub(crate) struct Owners {
    pub(crate) sanctum: Arc<Sanctum>,
    pub(crate) compendium: Arc<Compendium>,
    pub(crate) opus: Arc<Opus>,
    pub(crate) aqua: Arc<Aqua>,
    #[expect(dead_code, reason = "Memory answers no operation in this release")]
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
        aqua: &Arc<Aqua>,
        aqua_memory: &Arc<AquaMemory>,
    ) -> Self {
        let owners = Owners {
            sanctum: sanctum.clone(),
            compendium: compendium.clone(),
            opus: opus.clone(),
            aqua: aqua.clone(),
            aqua_memory: aqua_memory.clone(),
        };
        let mut table = Table::new(sanctum.gate().clone());
        install(&mut table, &owners);
        Self { receiving, table }
    }

    /// The names of the operations it answers and of the streams it opens.
    #[cfg(test)]
    pub(crate) fn names(&self) -> (Vec<String>, Vec<String>) {
        let operations = self
            .table
            .operations
            .keys()
            .map(OpName::to_string)
            .collect();
        let streams = self
            .table
            .streams
            .keys()
            .map(StreamName::to_string)
            .collect();
        (operations, streams)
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
mod tests {
    use aqua::ops::{
        MessageHandlers, MessageSend, ThreadEvents, ThreadHandlers, ThreadStop, ThreadStopAnswer,
    };
    use aqua::testkit::{ScriptedThreads, daily};
    use prima::Catalog;
    use sanctum::testing::{AllowGate, Parts, people, person, signed_in};
    use serde_json::json;
    use serde_json::value::to_raw_value;

    use super::*;

    /// Starts each piece of work on the test's own runtime.
    struct Spawned;

    impl Tasks for Spawned {
        fn effect(&self, _name: &'static str, work: BoxFuture<'static, ()>) {
            tokio::spawn(work);
        }

        fn run(&self, _name: &'static str, _work: prima::task::Work) {
            unreachable!("the roster starts nothing that stays")
        }
    }

    fn raw(value: serde_json::Value) -> Arc<serde_json::value::RawValue> {
        to_raw_value(&value).unwrap().into()
    }

    fn named(name: &str) -> OpName {
        OpName::parse(name).unwrap()
    }

    /// A Sanctum whose calls go through a mailbox to scripted threads, and
    /// what stops the roster behind it.
    fn home() -> (Arc<Sanctum>, prima::task::Canceller) {
        let (sending, receiving) = mailbox();
        let parts = Parts {
            catalog: aqua::ops::declare(Catalog::default()),
            handlers: Arc::new(sending),
            ..Parts::default()
        };
        let sanctum = Arc::new(AllowGate::default().sanctum(parts));
        let threads = ScriptedThreads::new(&sanctum).replies("Hello.");
        let mut table = Table::new(sanctum.gate().clone());
        let (sends, sent) = (threads.clone(), threads.clone());
        table.keyed::<MessageSend>(
            move |call| {
                let threads = sends.clone();
                Box::pin(async move { threads.send(call).await })
            },
            move |call| {
                let threads = sent.clone();
                Box::pin(async move { threads.send_repeat(call).await })
            },
        );
        // An operation that calls another by name before it answers.
        let gate = sanctum.gate().clone();
        table.operation::<ThreadStop>(move |call| {
            let (gate, me) = (gate.clone(), person(call.person()));
            Box::pin(async move {
                let body = RawCall::new(raw(json!({ "body": "Stop" })));
                let sent = gate.dispatch(&me, named("message.send"), body).await;
                sent.map_err(|why| why.refusal().clone())?;
                Ok(ThreadStopAnswer::Idle {})
            })
        });
        table.stream::<ThreadEvents>(move |grant, after| {
            let threads = threads.clone();
            Box::pin(async move { threads.events(grant, after).await })
        });
        let (canceller, token) = Token::new();
        tokio::spawn(Roster { receiving, table }.run(Arc::new(Spawned), token));
        (sanctum, canceller)
    }

    #[tokio::test]
    async fn a_call_by_name_is_admitted_answered_and_written() {
        let (sanctum, _canceller) = home();
        let me = person(people().seated[0]);
        let call = RawCall::new(raw(json!({ "body": "Hi" })));
        let answer = sanctum
            .gate()
            .dispatch(&me, named("message.send"), call)
            .await
            .unwrap();
        let answer: serde_json::Value = serde_json::from_str(answer.get()).unwrap();
        assert_eq!(answer["sent"]["seq"], 1);

        let thread = json!({ "thread": daily(people().seated[0]) });
        let events = StreamName::parse("thread.events").unwrap();
        let subject = RawSubject(raw(thread.clone()));
        let mut opened = sanctum
            .gate()
            .subscribe(&me, events, subject, None)
            .await
            .unwrap();
        let first = opened.items.next().await.unwrap();
        let second = opened.items.next().await.unwrap();
        assert!(
            first.data.get().contains(r#""body":"Hi""#),
            "{}",
            first.data.get()
        );
        assert!(
            second.data.get().contains(r#""aqua":"#),
            "{}",
            second.data.get()
        );
        assert!(opened.items.next().await.is_none());

        // One that calls another through the same mailbox is answered.
        let stop = sanctum
            .gate()
            .dispatch(&me, named("thread.stop"), RawCall::new(raw(thread)));
        assert_eq!(stop.await.unwrap().get(), r#"{"idle":{}}"#);
    }

    #[tokio::test]
    async fn a_call_by_name_made_again_is_answered_what_it_was() {
        let (sanctum, _canceller) = home();
        let [me, other, _] = people().seated;
        let said = async |who, body: &str| {
            let call = RawCall {
                idem: Some("k1".to_owned()),
                ..RawCall::new(raw(json!({ "body": body })))
            };
            let send = named("message.send");
            sanctum.gate().dispatch(&person(who), send, call).await
        };
        let mine = said(me, "Hi").await.unwrap();
        let theirs = said(other, "Hi").await.unwrap();
        assert_ne!(mine.get(), theirs.get());
        assert_eq!(said(me, "Hi").await.unwrap().get(), mine.get());
        assert_eq!(said(other, "Hi").await.unwrap().get(), theirs.get());
        let changed = said(me, "Ho").await.map(drop).unwrap_err();
        assert_eq!(changed.class(), Class::Conflict);
    }

    #[tokio::test]
    async fn a_stream_opened_by_name_ends_with_its_session() {
        let (sanctum, _canceller) = home();
        let me = people().seated[0];
        let hi = RawCall::new(raw(json!({ "body": "Hi" })));
        let (here, sign_out) = signed_in(me);
        let (there, _keep) = signed_in(me);
        let (here, there) = (Caller::from(here), Caller::from(there));
        let send = named("message.send");
        assert!(sanctum.gate().dispatch(&here, send, hi).await.is_ok());
        let open = async |caller: &Caller| {
            let events = StreamName::parse("thread.events").unwrap();
            let subject = RawSubject(raw(json!({ "thread": daily(me) })));
            let opened = sanctum.gate().subscribe(caller, events, subject, None);
            opened.await.unwrap()
        };
        let (mut ended, mut kept) = (open(&here).await, open(&there).await);
        assert!(ended.items.next().await.is_some());
        assert_eq!(ended.ends.at, kept.ends.at);
        assert!(ended.ends.at.is_some());
        sign_out.cancel();
        // There is another item, and it is not sent.
        assert!(ended.ends.revoked.is_cancelled());
        assert!(ended.items.next().await.is_none());
        assert!(kept.items.next().await.is_some());
        assert!(kept.items.next().await.is_some());
    }

    #[tokio::test]
    async fn what_is_wrong_is_refused_where_it_is_wrong() {
        let (sanctum, _canceller) = home();
        let me = person(people().seated[0]);
        let refused = async |name: &str, args: serde_json::Value| {
            let raw = RawCall::new(raw(args));
            let why = sanctum
                .gate()
                .dispatch(&me, named(name), raw)
                .await
                .map(drop)
                .unwrap_err();
            (why.class(), why.stage())
        };
        let unknown = refused("message.gone", json!({})).await;
        assert_eq!(unknown, (Class::NotFound, Stage::Known));
        let misshapen = refused("message.send", json!({ "body": "" })).await;
        assert_eq!(misshapen, (Class::InvalidArgument, Stage::Shaped));
    }

    #[tokio::test]
    async fn a_closed_home_says_so() {
        let (sanctum, canceller) = home();
        canceller.cancel();
        let me = person(people().seated[0]);
        // The roster stops at its next turn. A call after it finds nobody.
        let last = loop {
            let raw = RawCall::new(raw(json!({ "body": "Hi" })));
            match sanctum
                .gate()
                .dispatch(&me, named("message.send"), raw)
                .await
            {
                Ok(_) => tokio::task::yield_now().await,
                Err(why) => break why,
            }
        };
        assert!(
            matches!(last.class(), Class::Unavailable | Class::Uncertain),
            "{last:?}"
        );
    }
}
