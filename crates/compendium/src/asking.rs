// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the person of a turn is asked before something is done for them here:
//! which entry it is of, exactly what would be done to it as it stands, and
//! what they are shown of that.
//!
//! An allow for good is for the entry whichever of its versions is meant, and
//! at one registry where something goes out. Nobody is asked about what
//! cannot be done, about what would change nothing, nor about what they do
//! themselves.

use std::sync::Arc;

use arca::Lane;
use prima::digest::Digest;
use prima::{CardId, EntryRef, Operation, Refusal, ScopeSet};
use sanctum::Admitted;
use sanctum::asking::{About, Doing, Leave};
use sanctum::cards::{Fact, Registry};
use serde::Serialize;

use crate::Core;
use crate::rows::CORRUPT;

/// What came of a call that the person of a turn may be asked about first.
#[derive(Debug, Clone, PartialEq, Eq)]
#[must_use]
pub enum Acted<T> {
    Done(T),
    /// Nothing was done, and they are asked on this card.
    Asked(CardId),
}

/// What is asked of something about to be done to `on`, whose version is no
/// part of what an answer for good is for. `said` is what tells it from
/// anything else that could be done there, and from the same once the entry
/// is no longer as it stands.
pub(crate) fn about(
    on: &EntryRef,
    registry: Option<Registry>,
    said: impl Serialize,
    facts: Vec<Fact>,
) -> Result<About, Refusal> {
    let entry = on.unversioned();
    let on = entry.to_string();
    let at = registry.as_ref();
    let at = at.map(|it| (&it.address, it.credential.map(|it| it.to_string())));
    let whole = serde_json::to_string(&(&on, at, said)).map_err(|_| CORRUPT)?;
    Ok(About {
        digest: Digest::of(whole.as_bytes()),
        what: Doing::Operation {
            on,
            called: None,
            entry: Some(entry),
            registry,
            elsewhere: false,
        },
        facts,
    })
}

/// The card on which the person of the turn that makes `call` is asked
/// whether it may go out as `about` says. None once it may, which it always
/// may where a person calls: a yes to one use is used up by then, whatever
/// comes of what is sent.
pub(crate) async fn goes_out<O: Operation<Args: Sync>>(
    core: &Core,
    call: &Arc<Admitted<O>>,
    about: About,
) -> Result<Option<CardId>, Refusal> {
    let (sanctum, call) = (core.sanctum.clone(), call.clone());
    let asked = core.store().write(Lane::Normal, move |tx| {
        sanctum.cards().turn(tx, &call, about)
    });
    Ok(match asked.await? {
        Leave::Given => None,
        Leave::Asked(card) => Some(card),
    })
}

/// Tells the Gate what `call` is told from beside the rows it reached. A turn
/// that writes an entry may write into it whatever it had read, so whoever is
/// told anything of one, that it is there or how far it has come, has read
/// that. A refusal tells as much, so this is said before there may be one.
pub(crate) fn has_read<O: Operation>(call: &Admitted<O>, drew_on: &ScopeSet) {
    for scope in drew_on.iter() {
        call.drew_on(*scope);
    }
}

#[cfg(test)]
mod tests {
    use prima::EntryId;

    use super::*;

    #[test]
    fn a_question_is_of_one_thing_done_to_one_entry_at_one_registry() {
        let entry = |text: &str| EntryRef::parse(text).unwrap();
        let at = |address: &str, n: u8| {
            Some(Registry {
                address: address.to_owned(),
                credential: (n > 0).then(|| EntryId::mint(1, [n; 10])),
            })
        };
        let of = |on: &str, registry, said: u64| {
            let about = about(&entry(on), registry, said, Vec::new()).unwrap();
            let Doing::Operation { on, .. } = about.what else {
                panic!("one of the home's own operations")
            };
            assert_eq!(on, entry(&on).unversioned().to_string(), "every version's");
            about.digest
        };
        let one = of("r:a.b:1.0.0", at("https://a.example", 1), 1);
        assert_eq!(one, of("r:a.b", at("https://a.example", 1), 1));
        for other in [
            of("r:a.c", at("https://a.example", 1), 1),
            of("r:a.b", None, 1),
            of("r:a.b", at("https://b.example", 1), 1),
            of("r:a.b", at("https://a.example", 2), 1),
            of("r:a.b", at("https://a.example", 0), 1),
            of("r:a.b", at("https://a.example", 1), 2),
        ] {
            assert_ne!(one, other);
        }
    }
}
