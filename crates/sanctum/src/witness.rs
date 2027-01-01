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
use prima::{Class, Mark, Reason, Refusal};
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
    /// One that is another home's refuses as `Class::NotOwner`.
    fn keeps(&self, mark: Mark) -> BoxFuture<'_, Result<Mark, Refusal>>;
}

/// Something about the home itself that is to be known to whoever looks after
/// it, for as long as it is so.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Notice {
    /// The witness has not taken what it was told since then: what was taken
    /// away since is taken away, and would be back in a file of before it.
    Unwitnessed {
        since: WallTime,
        /// Whether it answers, and refuses this home. Else it does not answer.
        refused: bool,
    },
}

/// It answered and did not say that it has what it was told.
const UNSAID: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("witness_unread"),
    "CYFR can't check right now that its data wasn't rolled back, so it does nothing that \
     depends on it. Try again in a moment.",
);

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
        self.by.kept().is_some_and(|kept| kept.covers(mark))
    }

    /// Tells it how far the home is. It has that then, or did not say so.
    async fn tells(&self, mark: Mark) -> Result<(), Refusal> {
        self.by.keeps(mark).await?;
        self.has(mark).then_some(()).ok_or(UNSAID)
    }

    fn answers(&self) {
        self.silent.send_if_modified(|it| it.take().is_some());
    }

    /// It did not take what it was told, by `why`, since `now` if it did
    /// before.
    fn fails(&self, now: WallTime, why: &Refusal) {
        let refused = why.class == Class::NotOwner;
        self.silent.send_if_modified(|it| {
            let since = match it {
                Some(Notice::Unwitnessed { since, .. }) => *since,
                None => now,
            };
            let is = Some(Notice::Unwitnessed { since, refused });
            std::mem::replace(it, is) != is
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
        match witnessing.tells(mark).await {
            Ok(()) => {
                witnessing.answers();
                Next::Again
            }
            Err(why) => {
                witnessing.fails(store.now(), &why);
                Next::Later
            }
        }
    }
}

impl Consumer for Reductions {
    type Domain = SanctumTables;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "sanctum.witness",
        subscribes: &[AUTHORITY_REDUCED],
        cursors: "sanctum_cursors",
        parked: "sanctum_parked",
        undone: "The home's rollback witness was not told by this that something was taken away.",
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

#[cfg(test)]
mod tests {
    use prima::Generation;

    use super::*;
    use crate::testing::FakeWitness;

    /// What a witness has of one opening is not what it was told of the next,
    /// however much was taken away by then.
    #[tokio::test]
    async fn it_has_what_it_was_told_where_neither_number_is_less() {
        let mark = |generation, authority_rev| Mark {
            generation: Generation::new(generation).unwrap(),
            authority_rev,
        };
        let witnessing = Witnessing::by(Arc::new(FakeWitness::having(mark(2, 5))));
        for (told, has) in [
            (mark(2, 5), true),
            (mark(1, 5), true),
            (mark(2, 6), false),
            (mark(3, 5), false),
            (mark(3, 1), false),
        ] {
            assert_eq!(witnessing.has(told), has, "{told:?}");
        }
        assert_eq!(witnessing.tells(mark(3, 1)).await, Ok(()));
        assert!(witnessing.has(mark(3, 5)));
    }
}
