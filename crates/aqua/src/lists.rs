// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person has not seen of their threads and of those they share, and
//! `thread.changes`: that any of these lists may not be as it was. That never
//! says what is another, nor whether anything is: whoever hears it reads the
//! lists again, by the right they have then.

use std::collections::VecDeque;
use std::sync::Arc;

use arca::{AthanorTx, Head, ScopedRead, ScopedTx, SharedRead, Store, Value, Watch};
use prima::op::Projected;
use prima::task::BoxFuture;
use prima::{PersonId, Refusal, ScopeId, Seq, SharedThreadId, ThreadRef};
use sanctum::{Event, Grant, Items, SEAT_CHANGED, SHARED_THREADS, Source};

use crate::ops::ThreadChanges;
use crate::ops::thread::Lists;
use crate::tables::{
    ADD_SEEN, LISTED, MessageRow, NEWER_MESSAGE, NEWER_TILE, SEEN, SET_SEEN, SeenRow, TileRow,
    UNSEEN, UnseenRow, integer,
};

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

/// Something that stands in a thread and that its person has not seen.
#[derive(Clone, Copy)]
pub(crate) struct News {
    pub(crate) thread: ThreadRef,
    /// The place of the last of it.
    pub(crate) seq: Seq,
}

/// The threads in which something stands that `person` has not seen, of their
/// `own` and of the `shared` ones they sit in, in the order of their ids.
pub(crate) fn unread<'t, 'x: 't>(
    person: PersonId,
    own: &impl ScopedRead,
    shared: impl IntoIterator<Item = (SharedThreadId, SharedRead<'t, 'x>)>,
) -> Result<Vec<News>, Refusal> {
    let mine: Vec<UnseenRow> = own.many(UNSEEN, ())?;
    let news = |UnseenRow { thread, seq }: UnseenRow| News {
        thread: ThreadRef::Own(thread),
        seq,
    };
    let mut unread: Vec<News> = mine.into_iter().map(news).collect();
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
        let put: Option<TileRow> = rows.one(NEWER_TILE, of)?;
        let last = said.map(|it| it.seq).max(put.map(|it| it.seq));
        unread.extend(last.map(|seq| News { thread, seq }));
    }
    unread.sort_by_key(|news| news.thread.to_string());
    Ok(unread)
}

/// A count of the changes in the scopes its person's lists are of: their own
/// athanor, and each shared thread they have a seat in. Nothing is read to
/// make it.
struct Changes {
    store: Store,
    grant: Arc<Grant<ThreadChanges>>,
    /// Rises as they are given a seat or lose one: which threads there are is
    /// read again then, and at no other time.
    seats: Watch,
    /// Rises with every other change.
    lists: Watch,
    count: u64,
    seq: Seq,
    waiting: VecDeque<Projected<Lists>>,
}

impl Changes {
    /// Watches the scopes its person's lists are of, as they are now.
    async fn watches(&mut self) -> Result<(), Refusal> {
        let grant = self.grant.clone();
        let read = self.store.read(move |tx| {
            let own = grant.read(tx)?.scope();
            Ok::<_, Refusal>((own, grant.seats(tx)?))
        });
        let (own, threads) = read.await?;
        let there = threads.into_iter().map(ScopeId::Shared);
        let there = there.flat_map(|thread| [LISTED, SHARED_THREADS].map(|it| it.within(thread)));
        let own = [LISTED, SHARED_THREADS].map(|head| head.within(own));
        self.lists.of(own.into_iter().chain(there));
        Ok(())
    }

    fn lists(&self) -> Lists {
        Lists { change: self.count }
    }

    /// Waits for the next change, with all there are by then. None once there
    /// is none to wait for.
    async fn changes(&mut self) -> Option<()> {
        let revoked = self.grant.revoked().clone();
        let (is_open, is_seat) = tokio::select! {
            () = revoked.cancelled() => return None,
            is_open = self.seats.rises() => (is_open, true),
            is_open = self.lists.rises() => (is_open, false),
        };
        if !is_open {
            return None;
        }
        // What happens in a thread before it is watched is before the number
        // that tells of it, as all that has risen by now.
        if is_seat || self.seats.has_risen() {
            self.watches().await.ok()?;
        }
        self.lists.has_risen();
        Some(())
    }
}

impl Items<Event<Projected<Lists>>> for Changes {
    fn next(&mut self) -> BoxFuture<'_, Option<Event<Projected<Lists>>>> {
        Box::pin(async move {
            if self.waiting.is_empty() {
                self.changes().await?;
                self.count += 1;
                self.waiting.push_back(Projected::Item {
                    refresh: false,
                    data: self.lists(),
                });
            }
            if self.grant.revoked().is_cancelled() {
                return None;
            }
            self.seq = Seq(self.seq.0 + 1);
            let (seq, data) = (self.seq, self.waiting.pop_front()?);
            Some(Event { seq, data })
        })
    }
}

/// A reader that was `after` some place already is told that it begins anew.
pub(crate) async fn open(
    store: &Store,
    grant: Grant<ThreadChanges>,
    after: Option<Seq>,
) -> Result<Source<Event<Projected<Lists>>>, Refusal> {
    let grant = Arc::new(grant);
    let held = grant.clone();
    let own = store.read(move |tx| Ok::<_, Refusal>(held.read(tx)?.scope()));
    let mut seats = store.watch();
    seats.of([Head::of(SEAT_CHANGED).within(own.await?)]);
    let mut changes = Changes {
        store: store.clone(),
        grant,
        seats,
        lists: store.watch(),
        count: 1,
        seq: after.unwrap_or_default(),
        waiting: after.map(|_| Projected::Resync {}).into_iter().collect(),
    };
    changes.watches().await?;
    let (at, data) = (store.now().0, changes.lists());
    let data = Projected::Item {
        refresh: true,
        data,
    };
    changes
        .waiting
        .extend([data, Projected::Snapshot { at, revision: 0 }]);
    Ok(Source::new(changes))
}
