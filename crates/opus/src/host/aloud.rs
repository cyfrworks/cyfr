// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a run says where others read. Everything a run writes into a shared
//! thread is written by the one function here: from its person's seat, in
//! the transaction in which `Flow::clear` finds that nobody seated there is
//! told what they could not have read, or that its person allowed these very
//! words to these very people.

use arca::{Lane, SharedTx, Tx as _, WriteTx};
use prima::digest::Digest;
use prima::{Actor, CardId, Class, Generation, Reason, Refusal, RunId, SharedThreadId};
use sanctum::cards::{Fact, LineKind};
use sanctum::{Clearance, Cleared, Execution, Said};

use super::shown::words;
use super::{Asker, Guarded, Looked, Unasked, Verdict, asked_until, asks};
use crate::core::Asked;
use crate::runs::{RUN_ENDED, RUN_EVENTS};
use crate::tables::OpusTables;
use crate::{Opus, Runs, rows};

const OVER: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("attempt_over"),
    "The run that wanted to say this has ended.",
);
const DENIED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("line_denied"),
    "You didn't allow this to be shared in that thread.",
);
const UNANSWERED: Refusal = Refusal::new(
    Class::Timeout,
    sanctum::UNANSWERED,
    "Nobody answered the card for this in time, so it wasn't shared in that thread.",
);

/// A run that was shown a credential does not say it where others read, and
/// is not told where it would have.
const TELLS: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("aloud_tells"),
    "This can't be shared in that thread.",
);

const UNDECIDED: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("aloud_undecided"),
    "Something went wrong.",
);

/// What a run is about to say in a shared thread.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Aloud {
    pub run: RunId,
    pub attempt: Generation,
    pub thread: SharedThreadId,
    /// Of exactly what is written.
    pub digest: Digest,
    /// What its person is shown of it, where they are asked.
    pub words: Vec<Fact>,
}

/// What came of it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Spoken<T> {
    /// It is written, and this is what the write came to.
    Said(T),
    /// Nobody is there to allow it: its card is left for its person, and the
    /// run has ended.
    Left(CardId),
}

/// Where a write stands after one transaction.
enum Stands<T> {
    Said(T),
    /// Its person is asked, under this number.
    Asked(u64),
    Left(CardId),
}

impl Runs<'_> {
    /// Has `write` say `aloud` in its thread, once it may be said there. In
    /// the transaction that commits it the attempt is still open, its person
    /// still sits there, and the leave `write` is handed is that
    /// transaction's own: whoever was seated or unseated since anyone was
    /// asked is found there, and not remembered.
    ///
    /// What some of the people seated could not have read is asked about
    /// first, under a number the home gives it. The write is tried again once
    /// its person allowed it, and asked about anew where somebody was seated
    /// meanwhile. It waits for as long as the run goes on; whoever calls it
    /// bounds that as it likes, and nothing is written by one that was let go
    /// of.
    pub async fn say<T, W>(&self, aloud: Aloud, write: W) -> Result<Spoken<T>, Refusal>
    where
        T: Send + 'static,
        W: for<'t, 'x> Fn(&SharedTx<'t, 'x>, Cleared<'x>) -> Result<T, Refusal>
            + Clone
            + Send
            + 'static,
    {
        let store = self.opus.sanctum.store();
        let (mut events, mut ended) = (store.signal(RUN_EVENTS), store.signal(RUN_ENDED));
        let by = (aloud.run, aloud.attempt);
        let (mut asked, mut looked) = (None, Looked::default());
        loop {
            let (opus, aloud, write) = (self.opus.clone(), aloud.clone(), write.clone());
            let seen = looked.clone();
            let stands = store.write(Lane::Normal, move |tx| {
                opus.speaks(tx, &aloud, (asked, &seen), &write)
            });
            asked = match stands.await {
                Ok(Stands::Said(done)) => return Ok(Spoken::Said(done)),
                Ok(Stands::Left(card)) => return Ok(Spoken::Left(card)),
                Ok(Stands::Asked(number)) => Some(number),
                Err(Unasked::Failed(why)) => return Err(why),
                Err(Unasked::Shows(text)) => {
                    let found = self.opus.looks(by, text).await?;
                    looked = found.ok_or(TELLS)?;
                    continue;
                }
            };
            // Whatever is settled or ended since the last look wakes this.
            let woken = tokio::select! {
                changed = events.changed() => changed.is_ok(),
                changed = ended.changed() => changed.is_ok(),
            };
            if !woken {
                return Err(OVER);
            }
        }
    }
}

impl Opus {
    /// One try at saying `aloud`, whose question was asked under `asked`.
    fn speaks<'x, T>(
        &self,
        tx: &WriteTx<'x>,
        aloud: &Aloud,
        (asked, looked): (Option<u64>, &Looked),
        write: &impl Fn(&SharedTx<'_, 'x>, Cleared<'x>) -> Result<T, Refusal>,
    ) -> Result<Stands<T>, Unasked> {
        let (sanctum, id, fence) = (&self.sanctum, aloud.run, aloud.attempt);
        let live = rows::live(&tx.home::<OpusTables>(), id)?;
        let live = live.filter(|live| !live.ended && live.generation == fence);
        let live = live.ok_or(OVER)?;
        let (person, standing) = (live.person, live.standing);
        let claim = Execution::Run {
            run: id,
            attempt: fence,
        };
        let own = sanctum.enter_execution(tx, person, claim, standing)?;
        let rows = tx.athanor(&own);
        let run = rows::run(&rows, id)?.ok_or(OVER)?;
        // What needs no card is held to the same: it is said to others.
        let holder = rows::attempt(&rows, id, fence)?.holds_credential;
        looked.holds(holder, || words(&aloud.words))?;
        let runnable = run.runnable(&self.compendium.entries(), &rows)?;
        let seat = sanctum.seat_execution(tx, person, claim, standing, aloud.thread)?;
        let shared = tx.shared(&seat);
        let said = Said {
            by: Actor::Run {
                id,
                principal: person,
            },
            fence,
            code: runnable.code,
            read_scopes: run.read_scopes.clone(),
            digest: aloud.digest,
            asked,
        };
        // What its person said no to, or nothing in time, comes before what they always
        // allow. Asked already, it is to be waited for; or it was answered for an
        // audience that is not this one any more.
        let line = asked.map(|number| rows::line(&rows, id, number));
        let line = line.transpose()?.flatten().map(|line| line.state);
        match line {
            Some(Asked::Denied | Asked::Answered { allowed: false }) => return Err(DENIED.into()),
            Some(Asked::Unanswered) => return Err(UNANSWERED.into()),
            Some(
                Asked::Open(_)
                | Asked::Answered { allowed: true }
                | Asked::Allowed(_)
                | Asked::Spent,
            )
            | None => {}
        }
        let widening = match sanctum.flow().clear(&shared, &said)? {
            Clearance::Cleared(cleared) => return Ok(Stands::Said(write(&shared, cleared)?)),
            Clearance::Wider(widening) => widening,
            Clearance::Refused(why) if why.reason == sanctum::UNANSWERED => {
                return Err(UNANSWERED.into());
            }
            Clearance::Refused(_) => return Err(DENIED.into()),
        };
        if let (Some(Asked::Open(_)), Some(number)) = (&line, asked) {
            return Ok(Stands::Asked(number));
        }
        let number = rows::own_line(&rows, id)?;
        let guarded = Guarded {
            ask_no: number,
            digest: aloud.digest,
            kind: LineKind::Aloud { widening },
            facts: aloud.words.clone(),
            written: Vec::new(),
            stands: None,
            moved: None,
        };
        let by = Asker {
            sanctum,
            rows: &rows,
            run: &run,
            person,
            fence,
            until: asked_until(&*self.readers, &tx.read_athanor(&own), &run, live.deadline)?,
            runnable: &runnable,
            holder,
            looked,
        };
        match asks(tx, &by, guarded)? {
            Verdict::Refused(why) => Err(why.into()),
            Verdict::Asked(card) if !run.origin.is_watched() => Ok(Stands::Left(card)),
            Verdict::Asked(_) => Ok(Stands::Asked(number)),
            // The same answers decide a line and a clearance.
            Verdict::Allowed(_) => Err(UNDECIDED.into()),
        }
    }
}
