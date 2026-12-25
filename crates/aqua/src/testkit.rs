// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Aqua for a screen's or a bridge's tests: threads in memory, behind the
//! handlers a home has.

use std::collections::{BTreeMap, VecDeque};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use prima::task::BoxFuture;
use prima::{MessageId, PersonId, Refusal, Seq, ThreadId, ThreadRef};
use sanctum::testing::Listed;
use sanctum::{Admitted, Event, Grant, Source};

use crate::ops::thread::{Author, PostedMessage, ThreadEvent};
use crate::ops::{
    MessageHandlers, MessageSend, MessageSendAnswer, ThreadEvents, ThreadHandlers, ThreadStop,
    ThreadStopAnswer,
};

#[derive(Default)]
struct Kept {
    threads: BTreeMap<ThreadRef, Vec<ThreadEvent>>,
    /// Each call by its key, and what it was answered.
    sent: BTreeMap<String, MessageSendAnswer>,
    replies: VecDeque<String>,
}

/// Threads a test reads and writes. Each message is answered at once with
/// the next reply of the script, or not at all.
#[derive(Clone, Default)]
pub struct ScriptedThreads(Arc<Mutex<Kept>>);

/// The one Daily thread of `person`.
pub fn daily(person: PersonId) -> ThreadId {
    let text = person
        .to_string()
        .replacen(PersonId::PREFIX, ThreadId::PREFIX, 1);
    ThreadId::parse(&text).expect("an id under another prefix is an id")
}

impl ScriptedThreads {
    fn kept(&self) -> MutexGuard<'_, Kept> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn replies(self, body: &str) -> Self {
        self.kept().replies.push_back(body.to_owned());
        self
    }

    fn posted(
        kept: &mut Kept,
        thread: ThreadRef,
        author: Author,
        body: String,
    ) -> (MessageId, Seq) {
        let events = kept.threads.entry(thread).or_default();
        let number = events.len() + 1;
        let id = MessageId::mint(number as u64, [0; 10]);
        events.push(ThreadEvent::Message(PostedMessage {
            at: 0,
            author,
            body,
            id,
        }));
        (id, Seq(number as u64))
    }
}

impl MessageHandlers for ScriptedThreads {
    fn send(
        &self,
        call: Admitted<MessageSend>,
    ) -> BoxFuture<'_, Result<MessageSendAnswer, Refusal>> {
        let mut kept = self.kept();
        let person = call.person();
        let args = call.args();
        let answered = call.idem().and_then(|key| kept.sent.get(key).cloned());
        let answer = answered.unwrap_or_else(|| {
            let thread = args.thread.unwrap_or(ThreadRef::Own(daily(person)));
            let author = Author::Person(person);
            let (message, seq) = Self::posted(&mut kept, thread, author, args.body.clone());
            // Nobody's Aqua answers in a shared thread.
            let reply = if matches!(thread, ThreadRef::Own(_)) {
                kept.replies.pop_front()
            } else {
                None
            };
            if let Some(reply) = reply {
                Self::posted(&mut kept, thread, Author::Aqua(person), reply);
            }
            MessageSendAnswer::Sent {
                message,
                seq: seq.0,
                thread,
            }
        });
        if let Some(key) = call.idem() {
            kept.sent.insert(key.to_owned(), answer.clone());
        }
        Box::pin(async { Ok(answer) })
    }
}

impl ThreadHandlers for ScriptedThreads {
    fn stop(
        &self,
        _call: Admitted<ThreadStop>,
    ) -> BoxFuture<'_, Result<ThreadStopAnswer, Refusal>> {
        // Every answer lands with its message, so nothing is ever going on.
        Box::pin(async { Ok(ThreadStopAnswer::Idle {}) })
    }

    fn events(
        &self,
        grant: Grant<ThreadEvents>,
        after: Option<Seq>,
    ) -> BoxFuture<'_, Result<Source<Event<ThreadEvent>>, Refusal>> {
        let kept = self.kept();
        let events = kept
            .threads
            .get(&grant.subject().thread)
            .cloned()
            .unwrap_or_default();
        let after = after.unwrap_or_default();
        let numbered = (1..).map(Seq).zip(events);
        let events: VecDeque<_> = numbered
            .filter(|(seq, _)| *seq > after)
            .map(|(seq, data)| Event { seq, data })
            .collect();
        Box::pin(async { Ok(Source::new(Listed(events))) })
    }
}
