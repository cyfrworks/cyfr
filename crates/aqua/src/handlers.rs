// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What answers for the operations and streams Aqua owns.

use aqua_core::NewMessage;
use arca::{Lane, ScopedRead, StoreError, Value, WriteTx};
use prima::task::BoxFuture;
use prima::{MessageId, Refusal, Seq, ThreadRef};
use sanctum::{Admitted, Event, Grant, Repeat, Source};

use crate::engine::Engine;
use crate::hand::Doing;
use crate::messages::{self, Messages};
use crate::ops::thread::ThreadEvent;
use crate::ops::{
    MessageHandlers, MessageSend, MessageSendAnswer, ThreadEvents, ThreadHandlers, ThreadStop,
    ThreadStopAnswer,
};
use crate::tables::{MESSAGE, MessageRow};
use crate::turns::Begun;
use crate::{Aqua, events};

fn sent(message: &MessageRow) -> MessageSendAnswer {
    MessageSendAnswer::Sent {
        message: message.id,
        seq: message.seq.0,
        thread: message.thread,
    }
}

/// The message `id`, which `rows` holds.
fn posted(rows: &impl ScopedRead, id: MessageId) -> Result<MessageRow, Refusal> {
    let id = id.to_string();
    let found = rows.one(MESSAGE, [("message", Value::Text(&id))])?;
    Ok(found.ok_or(StoreError::Internal)?)
}

/// Posts what `call` says and, in a thread of its person's own, begins the
/// turn that answers it. Nobody's Aqua answers in a shared one.
fn receive(
    engine: &Engine,
    tx: &WriteTx<'_>,
    call: &Admitted<MessageSend>,
) -> Result<(MessageSendAnswer, Option<Begun>), Refusal> {
    let message = NewMessage {
        body: call.args().body.clone(),
    };
    if let Some(at @ ThreadRef::Shared(thread)) = call.args().thread {
        let rows = tx.shared(&call.seat(tx, thread)?);
        let id = messages::say(&rows, at, call, &message)?;
        return Ok((sent(&posted(&rows, id)?), None));
    }
    let rows = tx.athanor(&call.enter(tx)?);
    let id = Messages::post(&rows, call, message)?;
    let said = posted(&rows, id)?;
    let turn = match said.thread {
        ThreadRef::Own(thread) => engine.turns(tx, &rows).begin(thread)?,
        ThreadRef::Shared(_) => None,
    };
    Ok((sent(&said), turn))
}

impl MessageHandlers for Aqua {
    fn send(
        &self,
        call: Admitted<MessageSend>,
    ) -> BoxFuture<'_, Result<MessageSendAnswer, Refusal>> {
        Box::pin(async move {
            let engine = self.engine.clone();
            let received = move |tx: &WriteTx<'_>| receive(&engine, tx, &call);
            let (answer, turn) = self.engine.store().write(Lane::Normal, received).await?;
            if let Some(turn) = turn {
                self.engine.start(turn);
            }
            Ok(answer)
        })
    }

    fn send_repeat(
        &self,
        call: Repeat<MessageSend>,
    ) -> BoxFuture<'_, Result<MessageSendAnswer, Refusal>> {
        Box::pin(self.engine.store().read(move |tx| {
            let said = messages::sent(&call.read(tx)?, call.key())?;
            let said = said.ok_or(Repeat::<MessageSend>::unanswerable())?;
            Ok(sent(&said))
        }))
    }
}

impl ThreadHandlers for Aqua {
    fn stop(&self, call: Admitted<ThreadStop>) -> BoxFuture<'_, Result<ThreadStopAnswer, Refusal>> {
        let engine = self.engine.clone();
        Box::pin(async move {
            let (person, thread) = (call.person(), call.args().thread);
            // An answer that is being committed is first, and the stop comes
            // after it. From here on none is, until this is written or
            // refused; and it is written before whatever else waits to be.
            let stopping = Doing::Stopping(person, thread);
            let committing = Doing::Committing(person, thread);
            let stopping = engine.hand.take_after(stopping, committing).await;
            let store = self.engine.store();
            let stopped = store.write(Lane::Control, move |tx| {
                let _stopping = stopping;
                let rows = tx.athanor(&call.enter(tx)?);
                messages::holds(&rows, thread)?;
                let stopped = engine.turns(tx, &rows).stop(thread)?;
                Ok(stopped.map_or(ThreadStopAnswer::Idle {}, |turn| {
                    ThreadStopAnswer::Stopped { turn }
                }))
            });
            stopped.await
        })
    }

    fn events(
        &self,
        grant: Grant<ThreadEvents>,
        after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<ThreadEvent>>, Refusal>> {
        Box::pin(events::open(self.engine.store().clone(), grant, after))
    }
}

#[cfg(test)]
#[expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]
mod tests {
    use std::sync::{Arc, mpsc};
    use std::time::Duration;

    use aqua_core::{BrainEnd, TurnEvent};
    use compendium::testkit::Shelf;
    use opus::testkit::Scripted;
    use prima::Catalog;
    use sanctum::testing::{AllowGate, NoQuota, Parts, athanor_of, people, person};
    use sanctum::{Caller, RawCall, Sanctum};

    use super::*;
    use crate::ops::{MessageSendArgs, ThreadStopArgs};
    use crate::tables::{LAST_TURN, TurnRow};
    use crate::turns;

    fn aqua() -> (Arc<Sanctum>, Arc<Aqua>) {
        let parts = Parts {
            catalog: crate::ops::declare(Catalog::default()),
            ..Parts::default()
        };
        let domains = [compendium::DOMAIN, opus::DOMAIN, crate::DOMAIN];
        let sanctum = AllowGate::default().sanctum(parts.with_domains(&domains));
        let sanctum = Arc::new(sanctum);
        let shelf = Arc::new(Shelf::default().compendium(sanctum.clone()));
        let opus = Arc::new(Scripted::default().opus(sanctum.clone(), shelf.clone()));
        let aqua = Aqua::new(sanctum.clone(), shelf, opus, Arc::new(NoQuota));
        (sanctum, Arc::new(aqua))
    }

    fn block_on<T>(work: impl Future<Output = T>) -> T {
        let runtime = tokio::runtime::Builder::new_current_thread().build();
        runtime.unwrap().block_on(work)
    }

    async fn admitted<O: prima::Operation>(
        sanctum: &Sanctum,
        caller: &Caller,
        args: &O::Args,
    ) -> Admitted<O>
    where
        O::Args: serde::Serialize,
    {
        let raw = RawCall::of(args).unwrap();
        sanctum.gate().admit::<O>(caller, raw).await.unwrap()
    }

    /// The reply is written and all but committed. A stop that comes just
    /// then waits for the commit before it says that it waits.
    #[test]
    fn a_stop_that_comes_as_the_reply_is_being_committed_comes_after_it() {
        for commits in [true, false] {
            let (sanctum, aqua) = aqua();
            let me = people().seated[0];
            let caller = person(me);
            let args = MessageSendArgs {
                body: "Hi".to_owned(),
                thread: None,
            };
            let sent = block_on(async {
                let call = admitted::<MessageSend>(&sanctum, &caller, &args).await;
                aqua.send(call).await.unwrap()
            });
            let MessageSendAnswer::Sent { thread, .. } = sent;
            let ThreadRef::Own(thread) = thread else {
                panic!("it is their own")
            };
            let args = ThreadStopArgs { thread };
            let stop = block_on(admitted::<ThreadStop>(&sanctum, &caller, &args));

            let ((is_there, there), (go_on, goes_on)) = (mpsc::channel(), mpsc::channel::<()>());
            let engine = aqua.engine.clone();
            let lands = move |tx: &WriteTx<'_>| {
                let rows = tx.athanor(&arca::testkit::athanor(tx, athanor_of(me)));
                let of = thread.to_string();
                let last: Option<TurnRow> = rows.one(LAST_TURN, [("thread", Value::Text(&of))])?;
                let open = turns::open(&rows, last.unwrap().id)?.unwrap();
                let said = TurnEvent::BrainDone(BrainEnd::Said("Hello.".to_owned()));
                engine.turns(tx, &rows).land(&open, vec![said])?;
                is_there.send(()).unwrap();
                goes_on.recv().unwrap();
                if commits {
                    Ok(())
                } else {
                    Err(Refusal::from(StoreError::Unavailable))
                }
            };
            let store = sanctum.store().clone();
            let landing =
                std::thread::spawn(move || block_on(store.write(Lane::Normal, lands)).is_ok());
            there.recv().unwrap();
            assert!(aqua.engine.hand.has(Doing::Committing(me, thread)));

            let (asks, asked) = mpsc::channel();
            let of = aqua.clone();
            let stopping = std::thread::spawn(move || {
                block_on(async {
                    let mut stop = of.stop(stop);
                    let first = std::future::poll_fn(|cx| {
                        std::task::Poll::Ready(stop.as_mut().poll(cx).is_pending())
                    });
                    asks.send(first.await).unwrap();
                    stop.await.unwrap()
                })
            });
            // It is not at the writer, which would keep it: it says so at
            // once, and that it waits.
            assert_eq!(asked.recv_timeout(Duration::from_secs(10)), Ok(true));
            assert!(!aqua.engine.hand.has(Doing::Stopping(me, thread)));
            go_on.send(()).unwrap();
            assert_eq!(landing.join().unwrap(), commits);
            let stopped = stopping.join().unwrap();
            // A reply that came to nothing is no answer.
            let idle = matches!(stopped, ThreadStopAnswer::Idle {});
            assert_eq!(idle, commits);
        }
    }
}
