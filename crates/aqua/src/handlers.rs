// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What answers for the operations and streams Aqua owns.

use std::sync::Arc;

use aqua_core::NewMessage;
use arca::{Lane, ScopedRead, StoreError, Value, WriteTx};
use prima::task::BoxFuture;
use prima::{MessageId, Refusal, Seq, ThreadRef};
use sanctum::{Admitted, Event, Grant, Repeat, Source};

use crate::engine::Engine;
use crate::messages::{self, Messages};
use crate::ops::thread::ThreadEvent;
use crate::ops::{
    MessageHandlers, MessageSend, MessageSendAnswer, ThreadEvents, ThreadHandlers, ThreadStop,
    ThreadStopAnswer,
};
use crate::tables::{MESSAGE, MessageRow};
use crate::turns::Carrying;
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
) -> Result<(MessageSendAnswer, Option<Carrying>), Refusal> {
    let message = NewMessage {
        body: call.args().body.clone(),
    };
    if let Some(at @ ThreadRef::Shared(thread)) = call.args().thread {
        let rows = tx.shared(&call.seat(tx, thread)?);
        let id = messages::say(&rows, tx.now(), at, call, &message)?;
        return Ok((sent(&posted(&rows, id)?), None));
    }
    let rows = tx.athanor(&call.enter(tx)?);
    let id = Messages::post(&rows, tx.now(), call, &message)?;
    let said = posted(&rows, id)?;
    let turn = match said.thread {
        ThreadRef::Own(thread) => engine.turns(&rows, tx.now()).begin(thread, call.person())?,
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
            let (engine, right) = (self.engine.clone(), Arc::new(call));
            let call = right.clone();
            let received = move |tx: &WriteTx<'_>| receive(&engine, tx, &call);
            let (answer, turn) = self.engine.store().write(Lane::Normal, received).await?;
            if let Some(turn) = turn {
                self.engine.start(right, turn);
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
        // The stop is its own commit, so it is first or it is not: whoever
        // carries the turn on finds it ended.
        Box::pin(self.engine.store().write(Lane::Normal, move |tx| {
            let rows = tx.athanor(&call.enter(tx)?);
            let thread = call.args().thread;
            messages::holds(&rows, thread)?;
            let stopped = engine.turns(&rows, tx.now()).stop(thread)?;
            Ok(stopped.map_or(ThreadStopAnswer::Idle {}, |turn| {
                ThreadStopAnswer::Stopped { turn }
            }))
        }))
    }

    fn events(
        &self,
        grant: Grant<ThreadEvents>,
        after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<ThreadEvent>>, Refusal>> {
        Box::pin(events::open(self.engine.store().clone(), grant, after))
    }
}
