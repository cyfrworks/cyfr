// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What each person is called.
//!
//! An account holds one name at the registry beside its directory
//! (`directory_wire.json`, `handles`). The home reads it there for everyone
//! it lets in, keeps it with its person, and reads it again every now and
//! then. Nobody types a name in, and none is taken from whoever it is of.
//!
//! A name is the registry's word and nobody signs it. So it says who
//! somebody is to whoever reads it, and nothing is ever decided by one: a
//! call names a person by their id.

use std::collections::BTreeSet;
use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use arca::{Lane, StoreError, WriteTx};
use prima::identity::grammar::Address;
use prima::task::{Exit, Token};
use prima::{PersonId, Refusal, json};
use tokio::sync::Notify;
use tokio::time::{Instant, sleep, sleep_until};

use crate::Core;
use crate::ports::Naming;

/// How long what the home read of a name stands before it is read again.
pub(crate) const LASTS_MS: u64 = 24 * 60 * 60 * 1_000;
/// How long the home waits between any two names it asks for: a registry lets
/// one address ask about once a second.
pub(crate) const PACE_MS: u64 = 1_000;
/// The most names one looking asks for. The rest wait for the next.
pub(crate) const MOST: usize = 100;
/// How many requests in a row a registry leaves unanswered before a looking
/// ends: one account it cannot answer of is not the registry being out.
pub(crate) const GIVES_UP: usize = 3;
/// The longest a name is.
const MAX_BYTES: usize = 39;
const PROTOCOL: &str = "cyfr-handle/v1";

/// A name as a registry gives one: 1 to 39 of `a-z` and `0-9`, with single
/// hyphens between them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Name(String);

impl Name {
    pub(crate) fn parse(text: &str) -> Option<Self> {
        let part = |part: &str| {
            let plain = |byte: u8| byte.is_ascii_lowercase() || byte.is_ascii_digit();
            !part.is_empty() && part.bytes().all(plain)
        };
        let shaped = text.len() <= MAX_BYTES && text.split('-').all(part);
        shaped.then(|| Self(text.to_owned()))
    }

    pub(crate) fn into_text(self) -> String {
        self.0
    }
}

impl fmt::Display for Name {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// The name `answer` says `account` holds, where it is the answer of
/// `registry`, the one that was asked, for that account and no other
/// (`registry_wire.json`, `answers`).
fn name_in(answer: &[u8], account: &str, registry: &str) -> Option<Name> {
    let value = json::read(answer).ok()?;
    let fields = value.as_object()?;
    let said = |field| fields.get(field).and_then(json::Value::as_text);
    let directory = said("directory").and_then(Address::parse);
    let its_own = said("protocol") == Some(PROTOCOL) && said("registry") == Some(registry);
    let of_it = said("identifier") == Some(account) && directory.is_some();
    let whole = fields.len() == 5 && its_own && of_it;
    said("handle").filter(|_| whole).and_then(Name::parse)
}

/// The one list of whose name is asked for, and when the registry was last
/// asked anything.
#[derive(Default)]
pub(crate) struct Asking {
    /// Who was let in since the names were last looked for.
    arrived: Mutex<BTreeSet<PersonId>>,
    told: Notify,
    asked: Mutex<Option<Instant>>,
}

fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Has the name of `person`, whom `tx` lets in, read once `tx` has
/// committed, if the home has none for them by then.
pub(crate) fn arrives(core: &Arc<Core>, tx: &WriteTx<'_>, person: PersonId) {
    let core = core.clone();
    tx.after_commit(move || {
        lock(&core.asking.arrived).insert(person);
        core.asking.told.notify_one();
    });
}

/// Whose name is asked for in this looking, `MOST` of them at the most, each
/// with whether they came in: whoever came in and has no name here, and then
/// those the home follows whose name the registry never answered of or
/// answered of longest ago, the ones it was asked of longest ago first.
/// Whoever came in and is not among them waits for the next.
async fn listed(core: &Arc<Core>) -> Result<Vec<(PersonId, bool)>, Refusal> {
    let arrived = std::mem::take(&mut *lock(&core.asking.arrived));
    let (held, came) = (core.clone(), arrived.clone());
    let listed = core.store.read(move |tx| {
        let rows = held.rows(tx);
        let mut listed = Vec::new();
        for person in came {
            if rows.named(person)?.is_some_and(|row| row.name.is_none()) {
                listed.push((person, true));
            }
        }
        let now = tx.now().0;
        for row in rows.names_due(now.saturating_sub(LASTS_MS), now, MOST as u64)? {
            if !listed.contains(&(row.person, true)) {
                listed.push((row.person, false));
            }
        }
        Ok::<_, Refusal>(listed)
    });
    let mut listed = match listed.await {
        Ok(listed) => listed,
        Err(why) => {
            lock(&core.asking.arrived).extend(arrived);
            return Err(why);
        }
    };
    let later = listed.split_off(listed.len().min(MOST));
    keeps(core, later);
    Ok(listed)
}

/// Keeps those of `listed` who came in on the list for the next looking.
fn keeps(core: &Core, listed: impl IntoIterator<Item = (PersonId, bool)>) {
    let came = listed.into_iter().filter(|(_, came)| *came);
    lock(&core.asking.arrived).extend(came.map(|(person, _)| person));
}

/// How asking for one name ended.
enum Asked {
    /// The registry answered, or the home lets the person in no more.
    Answered,
    /// It gave no answer.
    Unanswered,
}

/// Asks the registry for the name of `person`, if the home lets them in at
/// the moment it asks, no sooner than `PACE_MS` after it last asked anything,
/// and keeps what it says. An answer that is not its own of that account
/// leaves what the home has.
async fn ask(core: &Arc<Core>, person: PersonId) -> Result<Asked, Refusal> {
    let last = *lock(&core.asking.asked);
    if let Some(last) = last {
        sleep_until(last + Duration::from_millis(PACE_MS)).await;
    }
    let held = core.clone();
    let known = core
        .store
        .read(move |tx| held.rows(tx).named(person).map_err(Refusal::from));
    let Some(row) = known.await? else {
        return Ok(Asked::Answered);
    };
    *lock(&core.asking.asked) = Some(Instant::now());
    let said = core.directory.name(&row.account).await;
    let (read, asked) = match said {
        Ok(Naming::Nameless) => (Some(None), Asked::Answered),
        Ok(Naming::Answer { registry, answer }) => {
            let name = name_in(&answer, &row.account, &registry);
            (name.map(Some), Asked::Answered)
        }
        Err(_) => (None, Asked::Unanswered),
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

/// Looks once: asks for the name of everyone listed, one after another, and
/// says whether the registry answers. Whoever came in and was not answered of
/// stays on the list. An account that is not answered of holds up nobody
/// behind it; after `GIVES_UP` of them in a row the registry is taken not to
/// answer, and the looking ends.
pub(crate) async fn look(core: &Arc<Core>) -> Result<bool, Refusal> {
    let mut listed = listed(core).await?.into_iter();
    let mut unanswered = 0;
    while let Some(one) = listed.next() {
        match ask(core, one.0).await {
            Ok(Asked::Answered) => unanswered = 0,
            Ok(Asked::Unanswered) => {
                keeps(core, [one]);
                unanswered += 1;
            }
            Err(why) => {
                keeps(core, [one].into_iter().chain(listed));
                return Err(why);
            }
        }
        if unanswered == GIVES_UP {
            keeps(core, listed);
            return Ok(false);
        }
    }
    Ok(true)
}

/// Looks when the home starts, whenever someone is let in, and every now and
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

#[cfg(test)]
mod tests {
    use super::*;

    const ALICE: &str = "per_606daec668ee4c29dea1488f00880757b4724753e7b90fa1505e5d9a70548690";

    #[test]
    fn a_name_is_what_a_registry_gives_one() {
        for name in ["a", "alice", "alice-2", "0-0", &"a".repeat(39)] {
            assert!(Name::parse(name).is_some(), "{name}");
        }
        let long = "a".repeat(40);
        for none in [
            "", "Alice", "-a", "a-", "a--b", "a b", "a.b", "@a", "é", &long,
        ] {
            assert!(Name::parse(none).is_none(), "{none}");
        }
    }

    /// Every answer the vectors have, read as the answer for the one name
    /// an account holds: the account's own pages read them so too.
    #[test]
    fn an_answer_is_a_name_only_as_the_asked_registrys_own_of_the_asked_account() {
        let vectors = include_str!("../../../contracts/vectors/registry_wire.json");
        let vectors: serde_json::Value = serde_json::from_str(vectors).unwrap();
        let answers = vectors["answers"].as_array().unwrap();
        assert!(answers.len() >= 16);
        let mut names = 0;
        for vector in answers {
            let said = vector["name"].as_str().unwrap();
            let bytes = vector["bytes"].as_str().unwrap().as_bytes();
            let registry = vector["registry"].as_str().unwrap();
            // Asked by the account, it is not held to a name that was asked.
            let named = serde_json::from_slice::<serde_json::Value>(bytes).ok();
            let named = named.filter(|_| {
                vector.get("error").is_none() || said == "an answer for another handle"
            });
            let named = named.map(|answer| answer["handle"].as_str().unwrap().to_owned());
            names += usize::from(named.is_some());
            let read = name_in(bytes, ALICE, registry).map(Name::into_text);
            assert_eq!(read, named, "{said}");
            // The same bytes are no answer of another account, nor of
            // another registry.
            let other = ALICE.replace("per_6", "per_7");
            assert_eq!(name_in(bytes, &other, registry), None, "{said}");
            assert_eq!(name_in(bytes, ALICE, "registry.test"), None, "{said}");
        }
        assert_eq!(names, 3);
    }
}
