// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What each person is called.
//!
//! An account holds one name at the registry beside its directory
//! (`directory_wire.json`, `handles`). The home reads it there for those of
//! its people whose account log it follows, keeps it with its person, and
//! reads it again every now and then. Nobody types a name in, and none is
//! taken from whoever it is of.
//!
//! A name is the registry's word and nobody signs it. So it says who
//! somebody is to whoever reads it, and nothing is ever decided by one: a
//! call names a person by their id. `shared_thread.everyone` tells everyone the
//! names of whoever is let in, and `door.list` tells an administrator those of
//! whoever is not, too, as does the card they sign for a change to one of
//! those. `athanor.get` tells whoever asks their own, and the card of a share
//! names whom it is with to its owner. No other operation and no stream says a
//! name.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use arca::{Lane, StoreError, WriteTx};
use prima::identity::directory::Name;
use prima::task::{Exit, Token};
use prima::{PersonId, Refusal};
use tokio::sync::Notify;
use tokio::time::{Instant, sleep, sleep_until};

use crate::Core;
use crate::ports::Naming;

/// How long what the home read of a name stands before it is read again.
pub(crate) const LASTS_MS: u64 = 24 * 60 * 60 * 1_000;
/// How long the home waits between any two names it asks for: a registry lets
/// one address ask about once a second.
pub(crate) const PACE_MS: u64 = 1_000;
/// The most people one looking asks of. The rest wait for the next.
pub(crate) const MOST: usize = 100;
/// How many requests in a row a registry leaves unanswered before a looking
/// ends: one account it cannot answer of is not the registry being out.
pub(crate) const GIVES_UP: usize = 3;
/// When the registry was last asked anything, and what wakes whoever asks.
/// Whose name is asked for is in the rows alone: there is one queue.
#[derive(Default)]
pub(crate) struct Asking {
    told: Notify,
    asked: Mutex<Option<Instant>>,
}

fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Has the name of `person`, to whom `tx` opens a session, asked for anew
/// if the home has none for them: what it read of them counts as never
/// answered from this commit on, until the registry answers of them.
pub(crate) fn arrives(core: &Arc<Core>, tx: &WriteTx<'_>, person: PersonId) -> Result<(), Refusal> {
    core.rows_mut(tx).await_name(person)?;
    let core = core.clone();
    tx.after_commit(move || core.asking.told.notify_one());
    Ok(())
}

/// How asking for one name ended.
enum Asked {
    /// The registry answered of them.
    Answered,
    /// It gave no answer of them that is one.
    Unanswered,
    /// They were not asked of: by now the home does not follow them, or
    /// nothing of theirs is due.
    Left,
}

/// Asks the registry for the name of `person`, no sooner than `PACE_MS`
/// after it last asked anything, if their name is due at the moment it asks
/// as it was when they were listed, and keeps what it says. An answer that
/// is not its own of that account is none: it leaves what the home has.
async fn ask(core: &Arc<Core>, person: PersonId) -> Result<Asked, Refusal> {
    let last = *lock(&core.asking.asked);
    if let Some(last) = last {
        sleep_until(last + Duration::from_millis(PACE_MS)).await;
    }
    let held = core.clone();
    let due = core.store.read(move |tx| {
        let now = tx.now().0;
        let due = held
            .rows(tx)
            .name_due(person, now.saturating_sub(LASTS_MS), now);
        due.map_err(Refusal::from)
    });
    let Some(row) = due.await? else {
        return Ok(Asked::Left);
    };
    *lock(&core.asking.asked) = Some(Instant::now());
    let read = match core.directory.name(&row.account).await {
        Ok(Naming::Nameless) => Some(None),
        Ok(Naming::Answer { registry, answer }) => {
            Name::read(&answer, &row.account, &registry).map(Some)
        }
        Err(_) => None,
    };
    let asked = match read {
        Some(_) => Asked::Answered,
        None => Asked::Unanswered,
    };
    let held = core.clone();
    let kept = core.store.write(Lane::Normal, move |tx| {
        let rows = held.rows_mut(tx);
        // Whoever was removed meanwhile is called nothing here.
        if rows.named(person)?.is_some() {
            rows.put_name(person, read.as_ref().map(Option::as_ref), tx.now().0)?;
        }
        Ok::<_, Refusal>(())
    });
    match kept.await {
        Err(why) if why == StoreError::NotOwner.into() => Err(why),
        _ => Ok(asked),
    }
}

/// Looks once: asks for the name of at most `MOST` of those it is due for,
/// whoever was asked of longest ago first, and says whether the registry
/// answers. An account that is not answered of holds up nobody behind it,
/// and comes last the next time; after `GIVES_UP` of them in a row the
/// registry is taken not to answer, and the looking ends.
pub(crate) async fn look(core: &Arc<Core>) -> Result<bool, Refusal> {
    let held = core.clone();
    let due = core.store.read(move |tx| {
        let now = tx.now().0;
        let due = held
            .rows(tx)
            .names_due(now.saturating_sub(LASTS_MS), now, MOST as u64);
        due.map_err(Refusal::from)
    });
    let mut unanswered = 0;
    for row in due.await? {
        match ask(core, row.person).await? {
            Asked::Answered => unanswered = 0,
            Asked::Unanswered => unanswered += 1,
            Asked::Left => {}
        }
        if unanswered == GIVES_UP {
            return Ok(false);
        }
    }
    Ok(true)
}

/// Looks when the home starts, whenever a session opens, and every now and
/// then after, for as long as it is open. After a registry that does not
/// answer it rests until the next time, whoever comes in meanwhile.
pub(crate) async fn follows(core: Arc<Core>, token: Token) -> Exit {
    let every = Duration::from_millis(core.freshness.poll_ms());
    let not_owner: Result<bool, Refusal> = Err(StoreError::NotOwner.into());
    loop {
        // A home that closes waits for no registry, and one that is no longer
        // this process's has another that looks.
        let looked = tokio::select! {
            () = token.cancelled() => return Exit::Done,
            looked = look(&core) => looked,
        };
        if looked == not_owner {
            return Exit::Done;
        }
        let answered = looked == Ok(true);
        tokio::select! {
            () = token.cancelled() => return Exit::Done,
            () = core.asking.told.notified(), if answered => {}
            () = sleep(every) => {}
        }
    }
}
