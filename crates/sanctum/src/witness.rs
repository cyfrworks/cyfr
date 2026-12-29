// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How far the home has come, told to whoever keeps that outside its file: so
//! that a file from before something was taken away is known for an old one
//! when the home is next opened.
//!
//! Every commit that takes authority away counts itself and owes the record of
//! it (`RowsMut::reduces`). What was taken away is gone by that commit, and
//! waits for nobody. The consumer here tells the witness how far the home is by
//! now and passes each record only once the witness says that it has it, on its
//! own disk. A witness that does not answer keeps nobody from taking more away:
//! the home says that it is so for as long as it is (`Sanctum::notices`).

use std::sync::Arc;
use std::time::Duration;

use arca::{
    Consumer, ConsumerSpec, Delivered, Delivery, Head, Reaction, StoreError, WallTime, WriteTx,
};
use prima::task::{BoxFuture, Exit, Token};
use prima::{Mark, Refusal};
use tokio::sync::watch;
use tokio::time::sleep;

use crate::Core;
use crate::events::AUTHORITY_REDUCED;
use crate::tables::SanctumTables;

pub(crate) mod takes;

/// Who keeps, outside the home's file, how far the home has come.
pub trait Witness: Send + Sync {
    /// What it last said that it has. It has no less from then on.
    fn kept(&self) -> Option<Mark>;

    /// Has it keep `mark`, where that is past what it has: the greater of each
    /// number. It answers what it has once that is on its disk, and not before.
    fn keeps(&self, mark: Mark) -> BoxFuture<'_, Result<Mark, Refusal>>;
}

/// Something about the home itself that is to be known to whoever looks after
/// it, for as long as it is so.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Notice {
    /// The witness has not answered since then: what was taken away since is
    /// taken away, and would be back in a file of before it.
    Unwitnessed { since: WallTime },
}

/// How long after a witness did not answer it is asked again.
const ASK_AGAIN: Duration = Duration::from_secs(1);

/// The home's witness, and whether it answers.
pub(crate) struct Witnessing {
    by: Arc<dyn Witness>,
    silent: watch::Sender<Option<Notice>>,
}

impl Witnessing {
    pub(crate) fn by(by: Arc<dyn Witness>) -> Self {
        Self {
            by,
            silent: watch::Sender::new(None),
        }
    }

    pub(crate) fn notices(&self) -> watch::Receiver<Option<Notice>> {
        self.silent.subscribe()
    }

    fn has(&self, mark: Mark) -> bool {
        let kept = self.by.kept();
        kept.is_some_and(|kept| kept.authority_rev >= mark.authority_rev)
    }

    /// Tells it how far the home is, and says whether it has that.
    async fn told(&self, mark: Mark) -> bool {
        let answered = self.by.keeps(mark).await;
        answered.is_ok_and(|kept| kept.covers(mark)) && self.has(mark)
    }

    fn answers(&self) {
        self.silent.send_if_modified(|it| it.take().is_some());
    }

    /// It is silent since `now`, if it was not before.
    fn is_silent(&self, now: WallTime) {
        self.silent.send_if_modified(|it| {
            let is_new = it.is_none();
            it.get_or_insert(Notice::Unwitnessed { since: now });
            is_new
        });
    }
}

/// What there is to do after a delivery.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Next {
    /// There is more now.
    Again,
    /// There is nothing before something else is taken away.
    Wait,
    /// The witness did not answer, or the file did not.
    Later,
    /// The home is another's.
    Over,
}

/// Passes each record of a reduction once the witness has it.
pub(crate) struct Reductions(pub(crate) Arc<Core>);

impl Reductions {
    /// Tells the witness of what is taken away until `token` is cancelled or
    /// the home is another's.
    pub(crate) async fn run(self: Arc<Self>, token: Token) -> Exit {
        let mut reduced = self.0.store.signal(Head::of(AUTHORITY_REDUCED));
        loop {
            // What was taken away by now, the delivery sees.
            reduced.mark_unchanged();
            let step = async {
                let next = self.once().await;
                match next {
                    Next::Again | Next::Over => {}
                    Next::Wait => drop(reduced.changed().await),
                    Next::Later => sleep(ASK_AGAIN).await,
                }
                next
            };
            tokio::select! {
                () = token.cancelled() => return Exit::Done,
                next = step => if next == Next::Over {
                    return Exit::Done;
                }
            }
        }
    }

    /// One delivery. Where the witness does not have the record, it is told how
    /// far the home is by now, which is past every record that is owed: one
    /// answer passes all of them.
    pub(crate) async fn once(self: &Arc<Self>) -> Next {
        let (store, witnessing) = (&self.0.store, &self.0.witnessing);
        match store.deliver(self).await {
            Ok(Delivery::More(_)) => {}
            Ok(Delivery::Passed(_) | Delivery::Parked(_)) => return Next::Again,
            Ok(Delivery::Idle | Delivery::Waits(..)) => return Next::Wait,
            Err(StoreError::NotOwner) => return Next::Over,
            Ok(Delivery::Failed(..)) | Err(_) => return Next::Later,
        }
        let Ok(mark) = store.mark().await else {
            return Next::Later;
        };
        if witnessing.told(mark).await {
            witnessing.answers();
            return Next::Again;
        }
        witnessing.is_silent(store.now());
        Next::Later
    }
}

impl Consumer for Reductions {
    type Domain = SanctumTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "sanctum.witness",
        subscribes: &[AUTHORITY_REDUCED],
        cursors: "sanctum_cursors",
        parked: "sanctum_parked",
    };
    /// It gives nobody anything, and goes on where the disk is full.
    const REDUCES_AUTHORITY: bool = true;

    /// No transaction waits for the witness: a record that it does not have
    /// comes again (`once`).
    fn react<'x>(&self, _tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        let reduced: Mark = record.read()?;
        Ok(if self.0.witnessing.has(reduced) {
            Reaction::Done
        } else {
            Reaction::More
        })
    }
}
