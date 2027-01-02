// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `canvas.changes`: one item for each revision, whose number is its place in
//! the stream. An item says how each node that revision touched stands when
//! the item is read, which may be later than that revision: whoever follows
//! goes by each node's own `changed`.

use std::collections::{BTreeMap, VecDeque};
use std::pin::pin;
use std::sync::Arc;
use std::task::Poll;

use arca::{EitherRead, ScopedRead as _, Store, StoreError, Value};
use prima::answer::TO_A_PERSON;
use prima::task::BoxFuture;
use prima::{Class, Reason, Refusal, Seq, ThreadRef};
use sanctum::{Event, Grant, Items, Source};
use tokio::sync::watch;

use crate::Parts;
use crate::open::{NOT_FOUND, is_there};
use crate::ops::CanvasChanges;
use crate::ops::canvas::{Batch, BatchGoneItem, Change};
use crate::ports::OwnThreads;

use crate::rows::{CHANGED, REPLAYED, load, load_gone_after, revision, sound};
use crate::scene::bounds::MAX_ASSETS;
use crate::scene::doc::Doc;
use crate::scene::view;
use crate::tables::{LOG_AFTER, LogRow, integer};

/// How many revisions are read at once.
const PAGE: u64 = 32;
/// The most nodes and names of what is gone that one item has. Its bytes are
/// bounded as those of an answer are, and its files as a canvas's.
const NODES: usize = 500;

const GAP: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("replay_gap"),
    "Too much has changed here since. Read the canvas again.",
);

struct Changes {
    store: Store,
    threads: Arc<dyn OwnThreads>,
    grant: Arc<Grant<CanvasChanges>>,
    /// The last that was read.
    after: Seq,
    waiting: VecDeque<Event<Change>>,
    head: watch::Receiver<u64>,
}

/// The changes of `grant`'s canvas after `after`, or from here on.
pub(crate) async fn open(
    parts: &Arc<Parts>,
    grant: Grant<CanvasChanges>,
    after: Option<Seq>,
) -> Result<Source<Event<Change>>, Refusal> {
    let grant = Arc::new(grant);
    let store = parts.store().clone();
    // Before the first reading, so that nothing falls between the two.
    let head = store.signal(CHANGED);
    let (held, threads) = (grant.clone(), parts.threads.clone());
    let begins = store.read(move |tx| {
        let rows = held.read(tx)?;
        let thread = held.subject().thread;
        can_be_read(&rows, &*threads, thread)?;
        let now = revision(&rows, &thread.to_string())?;
        match after {
            None => Ok(Seq(now)),
            // Nor does it come back from where the canvas never was.
            Some(Seq(after)) if after > now || after < now.saturating_sub(REPLAYED) => Err(GAP),
            Some(after) => Ok(after),
        }
    });
    let after = begins.await?;
    Ok(Source::new(Changes {
        store,
        threads: parts.threads.clone(),
        grant,
        after,
        waiting: VecDeque::new(),
        head,
    }))
}

/// Fails unless `thread` is there for whoever has these rows.
pub(crate) fn can_be_read(
    rows: &EitherRead<'_, '_>,
    threads: &dyn OwnThreads,
    thread: ThreadRef,
) -> Result<(), Refusal> {
    match (rows, thread) {
        (EitherRead::Athanor(rows), ThreadRef::Own(thread)) => is_there(rows, threads, thread),
        (EitherRead::Shared(_), ThreadRef::Shared(_)) => Ok(()),
        _ => Err(NOT_FOUND),
    }
}

impl Items<Event<Change>> for Changes {
    fn next(&mut self) -> BoxFuture<'_, Option<Event<Change>>> {
        Box::pin(async move {
            loop {
                // Nothing goes out once the right has ended.
                if self.grant.revoked().is_cancelled() {
                    return None;
                }
                if let Some(event) = self.waiting.pop_front() {
                    self.after = event.seq;
                    return Some(event);
                }
                self.head.borrow_and_update();
                let (grant, after) = (self.grant.clone(), self.after);
                let threads = self.threads.clone();
                let page = self.store.read(move |tx| {
                    let rows = grant.read(tx)?;
                    can_be_read(&rows, &*threads, grant.subject().thread)?;
                    page(&rows, grant.subject().thread, after)
                });
                // Whoever reads comes back for what they missed.
                self.waiting = page.await.ok()?.into();
                if self.waiting.is_empty() {
                    let (mut rises, mut ends) = (
                        pin!(self.head.changed()),
                        pin!(self.grant.revoked().cancelled()),
                    );
                    let more = std::future::poll_fn(|cx| match rises.as_mut().poll(cx) {
                        Poll::Ready(risen) => Poll::Ready(risen.is_ok()),
                        Poll::Pending => ends.as_mut().poll(cx).map(|()| false),
                    });
                    if !more.await {
                        return None;
                    }
                }
            }
        })
    }
}

/// The next revisions of `thread` after `after`, each as it stands now.
fn page(
    rows: &EitherRead<'_, '_>,
    thread: ThreadRef,
    after: Seq,
) -> Result<Vec<Event<Change>>, Refusal> {
    let id = thread.to_string();
    let of = [
        ("thread", Value::Text(&id)),
        ("after", integer(after.0)),
        ("limit", integer(PAGE)),
    ];
    let log: Vec<LogRow> = rows.many(LOG_AFTER, of)?;
    let Some(first) = log.first() else {
        return Ok(Vec::new());
    };
    // Whoever is so far behind that the next is kept no more comes back.
    if first.revision != after.0 + 1 {
        return Err(GAP);
    }
    // Whatever one of these touched and is not there went with it, or after.
    let mut doc = load(rows, &id)?;
    load_gone_after(rows, &id, &mut doc, after.0)?;
    let mut told = BTreeMap::new();
    let changes = log.into_iter().map(|row| {
        let data = change(&doc, &row, &mut told)?;
        Ok(Event {
            seq: Seq(row.revision),
            data,
        })
    });
    let changes: Result<_, Refusal> = changes.collect();
    sound(&doc)?;
    changes
}

/// What `row` says of `doc` as that stands now. A node is viewed once, however
/// many revisions touched it, and kept in `told`.
pub(crate) fn change(
    doc: &Doc,
    row: &LogRow,
    told: &mut BTreeMap<String, (crate::ops::canvas::NodeView, usize)>,
) -> Result<Change, Refusal> {
    const REREAD: Change = Change::Reread(true);
    let Some(touched) = row.nodes.as_ref().filter(|it| it.len() <= NODES) else {
        return Ok(REREAD);
    };
    let (mut nodes, mut gone, mut shown, mut bytes) = (Vec::new(), Vec::new(), Vec::new(), 256);
    for id in touched {
        let Some(node) = doc.get(id) else {
            // It is no longer remembered when that went.
            let Some(at) = doc.gone.get(id) else {
                return Ok(REREAD);
            };
            let item = BatchGoneItem {
                at: at.at,
                node: id.to_string(),
            };
            bytes += view::bytes(&item) + 1;
            gone.push(item);
            continue;
        };
        // The same node is told alike by every revision that touched it.
        if !told.contains_key(id.as_str()) {
            let view = view::view(doc, node).ok_or(StoreError::Corrupt { statement: "NODES" })?;
            let long = view::bytes(&view) + 1;
            told.insert(id.to_string(), (view, long));
        }
        let (view, long) = &told[id.as_str()];
        bytes += long;
        if bytes > TO_A_PERSON {
            return Ok(REREAD);
        }
        nodes.push(view.clone());
        shown.push(node);
    }
    let assets = view::assets_of(doc, shown);
    bytes += assets.iter().map(|it| view::bytes(it) + 1).sum::<usize>();
    if bytes > TO_A_PERSON || assets.len() > MAX_ASSETS {
        return Ok(REREAD);
    }
    Ok(Change::Batch(Batch {
        assets,
        at: row.at,
        by: row.by.wire(),
        gone,
        nodes,
        revision: row.revision,
    }))
}
