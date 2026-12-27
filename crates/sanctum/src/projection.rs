// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A stream of what rows show, drawn whole for whoever begins to read it and
//! told again as they change. Nothing of it is kept to be sent later: whoever
//! comes back is drawn it anew.

use std::collections::{BTreeMap, VecDeque};
use std::pin::pin;
use std::sync::Arc;
use std::task::Poll;

use arca::{EitherRead, Head, ReadTx, Store};
use prima::digest::Digest;
use prima::op::{Projected, Stream};
use prima::task::BoxFuture;
use prima::{Refusal, Seq};
use serde::Serialize;
use tokio::sync::watch::Receiver;

use crate::gate::Grant;
use crate::source::{Event, Items, Source, as_json};

/// Everything a projection shows at one reading, in the order it is sent.
pub struct Picture<T> {
    /// Each by the key it keeps for as long as it is shown.
    pub items: Vec<(String, T)>,
    /// How far what it was read from had come.
    pub revision: u64,
}

/// Makes what is said of a key that is there no more, at the time it is given.
type Ends<T> = dyn Fn(&str, u64) -> Result<Option<T>, Refusal> + Send;

/// How a change of what is shown is told.
pub enum Telling<T> {
    /// As the item this makes at the time it is given, and by nothing else:
    /// whoever hears it reads everything anew.
    Whole(Box<dyn Fn(u64) -> Result<T, Refusal> + Send>),
    /// As each item that is another or was not there. Of one that is there no
    /// more it is what this makes of its key at the time it is given, and
    /// nothing where that is none.
    Each(Box<Ends<T>>),
}

type Look<S, T> = dyn for<'t, 'x> Fn(
        &'t ReadTx<'x>,
        &EitherRead<'t, 'x>,
        &<S as Stream>::Subject,
    ) -> Result<Picture<T>, Refusal>
    + Send
    + Sync;

struct Projection<S: Stream, T> {
    store: Store,
    grant: Arc<Grant<S>>,
    changed: [Receiver<u64>; 2],
    look: Arc<Look<S, T>>,
    telling: Telling<T>,
    /// What its reader has, each item by the digest of what it was.
    shown: BTreeMap<String, Digest>,
    seq: Seq,
    waiting: VecDeque<Projected<T>>,
}

impl<S, T> Projection<S, T>
where
    S: Stream,
    S::Subject: Send + Sync + 'static,
    T: Serialize + Send + 'static,
{
    /// Looks again. Whatever its reader does not have yet waits to be sent.
    async fn looks(&mut self, anew: bool) -> Result<(), Refusal> {
        // What changes from here on is heard at the next look.
        self.changed.iter_mut().for_each(Receiver::mark_unchanged);
        let (grant, look) = (self.grant.clone(), self.look.clone());
        let read = self.store.read(move |tx| {
            let rows = grant.read(tx)?;
            Ok::<_, Refusal>((look(tx, &rows, grant.subject())?, tx.now().0))
        });
        let (Picture { items, revision }, at) = read.await?;
        let mut shown = BTreeMap::new();
        let mut is_other = Vec::with_capacity(items.len());
        for (key, item) in &items {
            let now = Digest::of(as_json(item)?.get().as_bytes());
            is_other.push(self.shown.get(key) != Some(&now));
            shown.insert(key.clone(), now);
        }
        let gone: Vec<&String> = self
            .shown
            .keys()
            .filter(|key| !shown.contains_key(*key))
            .collect();
        if !anew && gone.is_empty() && !is_other.contains(&true) {
            return Ok(());
        }
        match &self.telling {
            Telling::Each(ends) if !anew => {
                let gone = gone.into_iter().map(|key| ends(key, at));
                let gone = gone.collect::<Result<Vec<_>, _>>()?;
                let changed = items.into_iter().zip(is_other);
                let changed = changed.filter_map(|((_, item), is_other)| is_other.then_some(item));
                let told = gone
                    .into_iter()
                    .flatten()
                    .chain(changed)
                    .map(|data| Projected::Item {
                        refresh: false,
                        data,
                    });
                self.waiting.extend(told);
            }
            Telling::Whole(reset) if !anew => self.waiting.push_back(Projected::Item {
                refresh: false,
                data: reset(at)?,
            }),
            Telling::Each(_) | Telling::Whole(_) => {
                let items = items.into_iter().map(|(_, data)| Projected::Item {
                    refresh: true,
                    data,
                });
                self.waiting.extend(items);
                self.waiting.push_back(Projected::Snapshot { at, revision });
            }
        }
        self.shown = shown;
        Ok(())
    }
}

impl<S, T> Items<Event<Projected<T>>> for Projection<S, T>
where
    S: Stream,
    S::Subject: Send + Sync + 'static,
    T: Serialize + Send + 'static,
{
    fn next(&mut self) -> BoxFuture<'_, Option<Event<Projected<T>>>> {
        Box::pin(async move {
            loop {
                if self.grant.revoked().is_cancelled() {
                    return None;
                }
                if let Some(data) = self.waiting.pop_front() {
                    self.seq = Seq(self.seq.0 + 1);
                    return Some(Event {
                        seq: self.seq,
                        data,
                    });
                }
                let [one, other] = &mut self.changed;
                either(one, other).await?;
                // Whoever reads comes back, and is drawn it anew.
                self.looks(false).await.ok()?;
            }
        })
    }
}

/// Waits until one of the two rises. None once either's store is gone.
async fn either(one: &mut Receiver<u64>, other: &mut Receiver<u64>) -> Option<()> {
    let (mut one, mut other) = (pin!(one.changed()), pin!(other.changed()));
    let rises = std::future::poll_fn(|cx| match one.as_mut().poll(cx) {
        Poll::Ready(changed) => Poll::Ready(changed),
        Poll::Pending => other.as_mut().poll(cx),
    });
    rises.await.ok()
}

/// What `look` finds in the rows `grant` reads, drawn whole now and told as
/// `telling` says whenever one of `heads` rises and it is another. A reader
/// that may not read it is told so before anything is sent, and one that was
/// `after` some place already is told that it begins anew.
pub async fn projects<S, T>(
    store: &Store,
    grant: Grant<S>,
    heads: [Head; 2],
    after: Option<Seq>,
    telling: Telling<T>,
    look: impl for<'t, 'x> Fn(
        &'t ReadTx<'x>,
        &EitherRead<'t, 'x>,
        &S::Subject,
    ) -> Result<Picture<T>, Refusal>
    + Send
    + Sync
    + 'static,
) -> Result<Source<Event<Projected<T>>>, Refusal>
where
    S: Stream,
    S::Subject: Send + Sync + 'static,
    T: Serialize + Send + 'static,
{
    let mut projection = Projection {
        store: store.clone(),
        grant: Arc::new(grant),
        changed: heads.map(|head| store.signal(head)),
        look: Arc::new(look),
        telling,
        shown: BTreeMap::new(),
        seq: after.unwrap_or_default(),
        waiting: after.map(|_| Projected::Resync {}).into_iter().collect(),
    };
    projection.looks(true).await?;
    Ok(Source::new(projection))
}
