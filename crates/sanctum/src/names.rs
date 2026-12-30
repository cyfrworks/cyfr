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
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use arca::{Lane, StoreError};
use prima::task::{Exit, Token};
use prima::{Class, PersonId, Refusal, json};
use tokio::sync::Notify;
use tokio::time::sleep;

use crate::Core;
use crate::rows::NamedRow;

/// How long what the home read of a name stands before it is read again.
pub(crate) const LASTS_MS: u64 = 24 * 60 * 60 * 1_000;
/// How long the home waits between two names it asks for: a registry lets one
/// address ask about once a second.
pub(crate) const PACE_MS: u64 = 1_000;
/// The most names one looking asks for. The rest wait for the next.
pub(crate) const MOST: u64 = 100;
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

/// The name `answer` says `account` holds, where it is a registry's answer
/// for that account and no other.
fn held(answer: &[u8], account: &str) -> Option<Name> {
    let value = json::read(answer).ok()?;
    let fields = value.as_object()?;
    let said = |field| fields.get(field).and_then(json::Value::as_text);
    let whole = fields.len() == 5 && said("registry").is_some() && said("directory").is_some();
    let of_it = said("protocol") == Some(PROTOCOL) && said("identifier") == Some(account);
    said("handle")
        .filter(|_| whole && of_it)
        .and_then(Name::parse)
}

/// Who came in since the names were last looked for.
#[derive(Default)]
pub(crate) struct Arrived {
    people: Mutex<BTreeSet<PersonId>>,
    told: Notify,
}

impl Arrived {
    /// Has the name of `person`, who just signed in, read now if the home
    /// has none for them.
    pub(crate) fn arrives(&self, person: PersonId) {
        let mut people = self.people.lock().unwrap_or_else(PoisonError::into_inner);
        people.insert(person);
        self.told.notify_one();
    }

    fn take(&self) -> BTreeSet<PersonId> {
        std::mem::take(&mut *self.people.lock().unwrap_or_else(PoisonError::into_inner))
    }
}

/// Whose name is read now: whoever came in without one, and then those
/// whose name the home never read or read longest ago.
async fn due(core: &Arc<Core>) -> Result<Vec<NamedRow>, Refusal> {
    let (held, arrived) = (core.clone(), core.arrived.take());
    let due = core.store.read(move |tx| {
        let rows = held.rows(tx);
        let mut due = Vec::new();
        for person in arrived {
            due.extend(rows.named(person)?.filter(|row| row.name.is_none()));
        }
        let before = tx.now().0.saturating_sub(LASTS_MS);
        for row in rows.names_due(before, MOST)? {
            if due
                .iter()
                .all(|listed: &NamedRow| listed.person != row.person)
            {
                due.push(row);
            }
        }
        Ok::<_, Refusal>(due)
    });
    due.await
}

/// Reads once the name of everyone it is due for, one after another. An
/// answer that is no name of that account leaves what the home has of it. A
/// registry that does not answer leaves the rest for the next looking.
pub(crate) async fn read_due(core: &Arc<Core>) -> Result<(), Refusal> {
    for (place, row) in due(core).await?.into_iter().enumerate() {
        if place > 0 {
            sleep(Duration::from_millis(PACE_MS)).await;
        }
        let name = match core.directory.name(&row.account).await {
            Ok(Some(answer)) => match held(&answer, &row.account) {
                Some(name) => Some(name),
                None => continue,
            },
            // The account holds none, or is one no registry could name.
            Ok(None) => None,
            Err(why) if why.class == Class::NotFound => None,
            Err(_) => return Ok(()),
        };
        let held = core.clone();
        let kept = core.store.write(Lane::Normal, move |tx| {
            let rows = held.rows_mut(tx);
            // Whoever was removed meanwhile is called nothing here.
            if rows.named(row.person)?.is_some() {
                rows.put_name(row.person, name.as_ref(), tx.now().0)?;
            }
            Ok::<_, Refusal>(())
        });
        let not_owner = Refusal::from(StoreError::NotOwner);
        if let Err(why) = kept.await
            && why == not_owner
        {
            return Err(why);
        }
    }
    Ok(())
}

/// Reads the names when the home starts, whenever someone comes in, and
/// every now and then after, for as long as it is open.
pub(crate) async fn follows(core: Arc<Core>, token: Token) -> Exit {
    let every = Duration::from_millis(core.freshness.poll_ms());
    let not_owner: Result<(), Refusal> = Err(StoreError::NotOwner.into());
    loop {
        // A home that closes waits for no registry, and one that is no longer
        // this process's has another that reads.
        tokio::select! {
            () = token.cancelled() => return Exit::Done,
            read = read_due(&core) => if read == not_owner { return Exit::Done },
        }
        tokio::select! {
            () = token.cancelled() => return Exit::Done,
            () = core.arrived.told.notified() => {}
            () = sleep(every) => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ALICE: &str = "per_55517eb234def1888e2058267bb50e18067f21a124b6d6163a2e74d2d6d7a4db";

    fn answer(handle: &str, identifier: &str) -> String {
        format!(
            r#"{{"protocol":"cyfr-handle/v1","registry":"dir.test","handle":"{handle}","identifier":"{identifier}","directory":"https://dir.test"}}"#
        )
    }

    fn held(answer: &str, account: &str) -> Option<String> {
        super::held(answer.as_bytes(), account).map(Name::into_text)
    }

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

    #[test]
    fn a_registrys_answer_names_the_account_it_was_asked_of_and_no_other() {
        assert_eq!(
            held(&answer("alice", ALICE), ALICE).as_deref(),
            Some("alice")
        );
        let other = "per_d253cff746e0b24615ebc366326a5de49558958e5ba0ce0618a0f718356bab77";
        assert_eq!(held(&answer("alice", other), ALICE), None);
        assert_eq!(held(&answer("Alice", ALICE), ALICE), None);
        let another = answer("alice", ALICE).replace("cyfr-handle/v1", "cyfr-handle/v2");
        assert_eq!(held(&another, ALICE), None);
        let more = answer("alice", ALICE).replace('}', r#","shown":"Alice"}"#);
        assert_eq!(held(&more, ALICE), None);
        let less =
            format!(r#"{{"protocol":"cyfr-handle/v1","handle":"alice","identifier":"{ALICE}"}}"#);
        assert_eq!(held(&less, ALICE), None);
        assert_eq!(held("alice", ALICE), None);
    }
}
