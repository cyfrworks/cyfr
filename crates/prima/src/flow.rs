// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a run or a turn may say where others read.

use serde::{Deserialize, Serialize};

use crate::id::{AthanorId, Revision, ScopeId, ScopeSet, SharedThreadId};

/// One person seated where something is about to be said: their own athanor
/// and every shared thread they sit in.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Reader {
    pub athanor: AthanorId,
    pub seats: Vec<SharedThreadId>,
}

impl Reader {
    fn opens(&self, scope: &ScopeId) -> bool {
        match scope {
            ScopeId::Athanor(athanor) => self.athanor == *athanor,
            ScopeId::Shared(thread) => self.seats.contains(thread),
        }
    }
}

/// The scopes of `read` that some reader of `thread` could not open
/// themselves. Saying it there tells that reader something new; empty means
/// it tells nobody anything new.
///
/// What came from `thread` itself is never among them: everyone who reads
/// there sits there.
pub fn wider(read: &ScopeSet, thread: SharedThreadId, readers: &[Reader]) -> ScopeSet {
    read.iter()
        .filter(|scope| **scope != ScopeId::Shared(thread))
        .filter(|scope| !readers.iter().all(|reader| reader.opens(scope)))
        .copied()
        .collect()
}

/// A write that would tell someone more than they could read: where it was
/// going, what it drew on, and who was seated then.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Widening {
    pub thread: SharedThreadId,
    pub sources: ScopeSet,
    /// Rises whenever someone is seated, so an answer given before they
    /// were does not cover them.
    pub audience_rev: Revision,
}

#[cfg(test)]
mod tests {
    use super::*;

    fn athanor(n: u8) -> AthanorId {
        AthanorId::mint(1, [n; 10])
    }

    fn thread(n: u8) -> SharedThreadId {
        SharedThreadId::mint(1, [n; 10])
    }

    fn reader(own: u8, seats: &[u8]) -> Reader {
        Reader {
            athanor: athanor(own),
            seats: seats.iter().map(|n| thread(*n)).collect(),
        }
    }

    #[test]
    fn a_source_someone_seated_cannot_open_is_wider() {
        let here = thread(1);
        let own = ScopeId::Athanor(athanor(1));
        let shared = ScopeId::Shared(thread(2));
        let both_in_two = [reader(1, &[1, 2]), reader(2, &[1, 2])];
        let one_in_two = [reader(1, &[1, 2]), reader(2, &[1])];

        type Case<'a> = (&'a str, Vec<ScopeId>, &'a [Reader], Vec<ScopeId>);
        let cases: [Case<'_>; 5] = [
            ("nothing read", vec![], &one_in_two, vec![]),
            (
                "the thread itself",
                vec![ScopeId::Shared(here)],
                &one_in_two,
                vec![],
            ),
            ("another's athanor", vec![own], &both_in_two, vec![own]),
            ("a thread all sit in", vec![shared], &both_in_two, vec![]),
            (
                "a thread one does not",
                vec![own, shared],
                &one_in_two,
                vec![own, shared],
            ),
        ];
        for (why, read, readers, expected) in cases {
            let read = ScopeSet::from_iter(read);
            assert_eq!(
                wider(&read, here, readers),
                ScopeSet::from_iter(expected),
                "{why}"
            );
        }
    }

    #[test]
    fn a_person_alone_there_learns_nothing_new_from_their_own() {
        let read = ScopeSet::from_iter([ScopeId::Athanor(athanor(1))]);
        assert!(wider(&read, thread(1), &[reader(1, &[1])]).is_empty());
    }
}
