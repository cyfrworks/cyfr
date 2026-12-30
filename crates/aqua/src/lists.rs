// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person has not seen of their threads and of those they share, and
//! `thread.changes`: that any of these lists is not as it was. That never says
//! what is another: whoever hears it reads the lists again, by the right they
//! have then.

use std::collections::{BTreeMap, VecDeque};
use std::future::poll_fn;
use std::pin::pin;
use std::sync::Arc;
use std::task::Poll;

use arca::{AthanorTx, Head, ReadTx, ScopedRead, ScopedTx, SharedRead, Store, Value};
use prima::digest::Digest;
use prima::op::Projected;
use prima::task::BoxFuture;
use prima::{Class, PersonId, Reason, Refusal, ScopeId, Seq, SharedThreadId, ThreadId, ThreadRef};
use sanctum::{Event, Grant, Items, SHARED_THREADS, Source};
use tokio::sync::watch::Receiver;

use crate::handlers;
use crate::ops::ThreadChanges;
use crate::ops::thread::Lists;
use crate::tables::{
    ADD_SEEN, CardRow, LISTED, MessageRow, NEWER_CARD, NEWER_MESSAGE, NamedRow, SEEN, SET_SEEN,
    SeenRow, UNSEEN, integer,
};
use crate::threads::Threads;

const UNREADABLE: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("lists_unreadable"),
    "Something went wrong.",
);

/// How far their person, whose rows `own` are, has seen `thread`.
fn seen(own: &impl ScopedRead, thread: ThreadRef) -> Result<Option<Seq>, Refusal> {
    let id = thread.to_string();
    let row: Option<SeenRow> = own.one(SEEN, [("thread", Value::Text(&id))])?;
    Ok(row.map(|SeenRow(seq)| seq))
}

/// Keeps that their person has seen `thread` up to `seq`, or up to `last`
/// where nothing is there yet that far. It never goes back.
pub(crate) fn sees(
    own: &AthanorTx<'_, '_>,
    thread: ThreadRef,
    seq: Seq,
    last: Seq,
) -> Result<(), Refusal> {
    let (before, now) = (seen(own, thread)?, seq.min(last));
    if before.is_some_and(|before| before >= now) {
        return Ok(());
    }
    let id = thread.to_string();
    match before {
        None => own.run(
            ADD_SEEN,
            [("thread_id", Value::Text(&id)), ("seq", integer(now.0))],
        )?,
        Some(_) => own.run(
            SET_SEEN,
            [("thread", Value::Text(&id)), ("seq", integer(now.0))],
        )?,
    };
    own.signal(LISTED.within(own.scope()));
    Ok(())
}

/// The threads in which something stands that `person` has not seen, of their
/// `own` and of the `shared` ones they sit in.
pub(crate) fn unread<'t, 'x: 't>(
    person: PersonId,
    own: &impl ScopedRead,
    shared: impl IntoIterator<Item = (SharedThreadId, SharedRead<'t, 'x>)>,
) -> Result<Vec<ThreadRef>, Refusal> {
    let mine: Vec<NamedRow<ThreadId>> = own.many(UNSEEN, ())?;
    let mut unread: Vec<_> = mine.into_iter().map(|it| ThreadRef::Own(it.0)).collect();
    let person = person.to_string();
    for (thread, rows) in shared {
        let thread = ThreadRef::Shared(thread);
        let (id, after) = (thread.to_string(), seen(own, thread)?.unwrap_or_default());
        let of = [
            ("thread", Value::Text(&id)),
            ("seen", integer(after.0)),
            ("person", Value::Text(&person)),
        ];
        let said: Option<MessageRow> = rows.one(NEWER_MESSAGE, of)?;
        let put: Option<CardRow> = match said {
            Some(_) => None,
            None => rows.one(NEWER_CARD, of)?,
        };
        if said.is_some() || put.is_some() {
            unread.push(thread);
        }
    }
    Ok(unread)
}

/// All these lists by one mark, and the scopes they are of: its person's athanor
/// and each thread they sit in. What `thread.list`, `shared_thread.list` and
/// `thread.unread` answer is the same for as long as the mark is.
fn look(tx: &ReadTx<'_>, grant: &Grant<ThreadChanges>) -> Result<(String, Vec<ScopeId>), Refusal> {
    let rows = grant.read(tx)?;
    let own = Threads::every(&rows)?.into_iter();
    let own = own.map(|row| handlers::thread(&rows, row));
    let own = own.collect::<Result<Vec<_>, _>>()?;
    let (sits, theirs): (Vec<_>, Vec<_>) = grant.sittings(tx)?.into_iter().unzip();
    let there = sits.iter().map(|sits| ScopeId::Shared(sits.thread));
    let scopes = std::iter::once(rows.scope()).chain(there).collect();
    let shared = sits.iter().map(|sits| sits.thread).zip(theirs);
    let unread = unread(grant.person(), &rows, shared)?;
    let lists = serde_json::to_vec(&(own, sits, unread)).map_err(|_| UNREADABLE)?;
    Ok((Digest::of(&lists).to_string(), scopes))
}

struct Changes {
    store: Store,
    grant: Arc<Grant<ThreadChanges>>,
    /// What tells that one of the lists may be another, in each scope they
    /// are of.
    heard: BTreeMap<ScopeId, [Receiver<u64>; 2]>,
    /// The mark its reader has.
    mark: String,
    seq: Seq,
    waiting: VecDeque<Projected<Lists>>,
}

impl Changes {
    fn watches(&self, scope: ScopeId) -> [Receiver<u64>; 2] {
        [LISTED, SHARED_THREADS].map(|head: Head| self.store.signal(head.within(scope)))
    }

    /// Looks again, and says whether the mark is another.
    async fn looks(&mut self) -> Result<bool, Refusal> {
        loop {
            // What changes from here on is heard at the next look.
            for heads in self.heard.values_mut() {
                heads.iter_mut().for_each(Receiver::mark_unchanged);
            }
            let grant = self.grant.clone();
            let read = self.store.read(move |tx| look(tx, &grant));
            let (mark, scopes) = read.await?;
            self.heard.retain(|scope, _| scopes.contains(scope));
            let new = scopes.into_iter();
            let new: Vec<_> = new.filter(|it| !self.heard.contains_key(it)).collect();
            if new.is_empty() {
                let is_other = mark != self.mark;
                self.mark = mark;
                return Ok(is_other);
            }
            // What happened there before it was watched is read once more.
            for scope in new {
                let heads = self.watches(scope);
                self.heard.insert(scope, heads);
            }
        }
    }

    /// Waits until any of them rises or the right ends.
    async fn rises(&mut self) {
        let mut ends = pin!(self.grant.revoked().cancelled());
        let mut heard: Vec<_> = self
            .heard
            .values_mut()
            .flatten()
            .map(|head| Box::pin(head.changed()))
            .collect();
        poll_fn(|cx| {
            let ended = ends.as_mut().poll(cx).is_ready();
            if ended
                || heard
                    .iter_mut()
                    .any(|head| head.as_mut().poll(cx).is_ready())
            {
                Poll::Ready(())
            } else {
                Poll::Pending
            }
        })
        .await;
    }
}

impl Items<Event<Projected<Lists>>> for Changes {
    fn next(&mut self) -> BoxFuture<'_, Option<Event<Projected<Lists>>>> {
        Box::pin(async move {
            loop {
                if self.grant.revoked().is_cancelled() {
                    return None;
                }
                if let Some(data) = self.waiting.pop_front() {
                    self.seq = Seq(self.seq.0 + 1);
                    let seq = self.seq;
                    return Some(Event { seq, data });
                }
                self.rises().await;
                // Whoever reads comes back, and is told the mark anew.
                if self.looks().await.ok()? {
                    self.waiting.push_back(Projected::Item {
                        refresh: false,
                        data: self.lists(),
                    });
                }
            }
        })
    }
}

impl Changes {
    fn lists(&self) -> Lists {
        Lists {
            mark: self.mark.clone(),
        }
    }
}

/// The mark as it is now, and each time it is another. A reader that was
/// `after` some place already is told that it begins anew.
pub(crate) async fn open(
    store: &Store,
    grant: Grant<ThreadChanges>,
    after: Option<Seq>,
) -> Result<Source<Event<Projected<Lists>>>, Refusal> {
    let mut changes = Changes {
        store: store.clone(),
        grant: Arc::new(grant),
        heard: BTreeMap::new(),
        mark: String::new(),
        seq: after.unwrap_or_default(),
        waiting: after.map(|_| Projected::Resync {}).into_iter().collect(),
    };
    changes.looks().await?;
    let (at, data) = (store.now().0, changes.lists());
    changes.waiting.extend([
        Projected::Item {
            refresh: true,
            data,
        },
        Projected::Snapshot { at, revision: 0 },
    ]);
    Ok(Source::new(changes))
}
