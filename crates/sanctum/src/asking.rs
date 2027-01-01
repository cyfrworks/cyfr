// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a person is asked about something an operation is about to do for them:
//! under which number, and in whose name.
//!
//! An operation whose catalog file has a turn's person asked (`turn_card`)
//! asks through `Cards::asks` and `Cards::turn`. The first looks before
//! anything is spent on what is asked for, and uses no answer up. The second
//! is asked in the very transaction that does it, or before the first thing
//! that cannot be taken back, and there an answer for once is used up. What a
//! person does themselves nobody is asked about.

use std::sync::Arc;

use arca::{Lane, ScopedRead, StoreError, WriteTx};
use prima::digest::Digest;
use prima::op::TurnCard;
use prima::{CardId, Class, EntryRef, OpName, Operation, Reason, Refusal, ScopeId};

use crate::Admitted;
use crate::cards::{Cards, Checked, Code, Fact, Line, LineKind, Registry, StorageAction};
use crate::gate::Execution;
use crate::writes::Writes;

/// How often one turn, or one attempt of a run, may have done the same once
/// and ask for it again.
const AT_MOST: u64 = 100;

const TOO_OFTEN: Refusal = Refusal::new(
    Class::RateLimited,
    Reason::new("asked_too_often"),
    "This was asked for too often. Ask for it in another way, or always allow it.",
);

/// What names the Aqua of the person whose athanor is `own`: each has the one,
/// and what is allowed to it is known by this.
pub fn aqua(own: ScopeId) -> Code {
    Code::whole(Digest::of(own.to_string().as_bytes()))
}

/// The number `question` is asked under: the same question is asked under
/// the same one for as long as its answer may be used. What was allowed once
/// is over once `is_used_up` says so of its number, and the same thing again
/// is another question. Whoever asks counts their own questions from 1, and
/// never as far as any of these.
pub fn number(
    question: Digest,
    is_used_up: impl Fn(u64) -> Result<bool, Refusal>,
) -> Result<u64, Refusal> {
    for before in 0..AT_MOST {
        let number = drawn(question, before);
        if !is_used_up(number)? {
            return Ok(number);
        }
    }
    Err(TOO_OFTEN)
}

/// What a turn is about to do, as its person is asked about it.
#[derive(Clone)]
pub struct About {
    /// Of exactly what is about to be done beside what `what` says, and to
    /// what is there now: with anything else in it, it is another question.
    pub digest: Digest,
    pub what: Doing,
    /// What is shown of it beside what `what` says itself.
    pub facts: Vec<Fact>,
}

/// What of it a standing answer is for.
#[derive(Clone)]
pub enum Doing {
    /// Something to a file or a folder. The folder is the one an answer for
    /// good is for, or the file itself where it is in none.
    Storage {
        path: String,
        action: StorageAction,
        folder: String,
        /// What a write would leave there, which its card shows.
        writes: Option<Writes>,
    },
    /// Having a file or a folder somewhere else, each place with its own
    /// folder.
    Move {
        path: String,
        to: String,
        folders: [String; 2],
    },
    /// What the operation that is called does, to what it names in one
    /// spelling: an entry without its version, which is every version's.
    Operation {
        on: String,
        /// What that is called, where it names something by an id. An answer
        /// is for `on` all the same, whatever that is called by then.
        called: Option<String>,
        /// The entry that is, or that it has run.
        entry: Option<EntryRef>,
        registry: Option<Registry>,
        /// Whether it would have that send where it does not now. It is asked
        /// about each time then, whatever was allowed for good.
        elsewhere: bool,
    },
}

/// What a turn's person said of what it is about to do.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[must_use]
pub enum Leave {
    /// It may be done, in this transaction or, where it is asked for before
    /// something goes out, once this has committed. So it is where nobody is
    /// asked: a person does this themselves.
    Given,
    /// They are asked, on this card. Nothing is done.
    Asked(CardId),
}

const NOT_ASKED_ABOUT: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("operation_asks_nobody"),
    "Something went wrong.",
);

/// How a look at an answer ends. What it found is kept only where somebody is
/// asked.
enum Looked {
    Given,
    Failed(Refusal),
}

impl From<Refusal> for Looked {
    fn from(why: Refusal) -> Self {
        Self::Failed(why)
    }
}

impl From<StoreError> for Looked {
    fn from(why: StoreError) -> Self {
        Self::Failed(why.into())
    }
}

impl Cards {
    /// Asks the person of the turn that makes `call`, where they have not
    /// said yet whether it may do what `about` says, and answers the card.
    /// None where it may be done, or nobody is to be asked. No answer is used
    /// up by it: `turn` is asked again where it is done.
    ///
    /// `about` says what would be done as its transaction has things, or why
    /// it cannot be: nobody is asked about that. None is that nothing would
    /// be.
    pub async fn asks<O: Operation>(
        &self,
        call: &Arc<Admitted<O>>,
        about: impl FnOnce(&WriteTx<'_>) -> Result<Option<About>, Refusal> + Send + 'static,
    ) -> Result<Option<CardId>, Refusal>
    where
        Admitted<O>: Send + Sync + 'static,
    {
        if !call.is_by_a_turn() {
            return Ok(None);
        }
        let (call, cards) = (call.clone(), self.again());
        let looked = self.store().write(Lane::Normal, move |tx| {
            let Some(about) = about(tx)? else {
                return Err(Looked::Given);
            };
            match cards.turn(tx, &call, about)? {
                Leave::Given => Err(Looked::Given),
                Leave::Asked(card) => Ok(card),
            }
        });
        match looked.await {
            Ok(card) => Ok(Some(card)),
            Err(Looked::Given) => Ok(None),
            Err(Looked::Failed(why)) => Err(why),
        }
    }

    /// Whether `call` may do what `about` says, decided in `tx`: a yes to one
    /// use is used up by it if that commits. What its person said no to is
    /// refused.
    ///
    /// Whatever goes out by the credential of `about`'s registry is let out
    /// by `Cards::registry` from that commit on, for this one call, and what
    /// goes to one without any by `Cards::registry_bare`.
    pub fn turn<O: Operation>(
        &self,
        tx: &WriteTx<'_>,
        call: &Admitted<O>,
        about: About,
    ) -> Result<Leave, Refusal> {
        let own = tx.athanor(&call.enter(tx)?).scope();
        let Some(Execution::Turn { fence, .. }) = call.execution() else {
            return Ok(Leave::Given);
        };
        let About {
            digest,
            what,
            facts,
        } = about;
        if !is_asked_so(O::DECL.turn_card, &what) {
            return Err(NOT_ASKED_ABOUT);
        }
        let digest = question(&O::NAME, &what, digest);
        let (kind, credential) = asked(O::NAME, what);
        let by = call.actor();
        let line = Line {
            by,
            fence,
            number: number(digest, |it| self.is_used_up(tx, by, fence, it))?,
            code: aqua(own),
            entry: None,
            digest,
            kind,
            facts,
            until: None,
        };
        match self.check(tx, line)? {
            Checked::Allowed(allowed) => {
                // As it was handed over: what is entered after is another.
                let held = allowed.credential.as_ref().map(|it| it.binding.revision);
                let credential = credential.map(|entry| (entry, held.unwrap_or_default()));
                call.allows(tx, credential);
                Ok(Leave::Given)
            }
            Checked::Asked(card) => {
                call.asks(card);
                Ok(Leave::Asked(card))
            }
            Checked::Refused(why) => Err(why),
        }
    }
}

/// Whether an operation of this declaration has its person asked, and `what`
/// is a way to ask that: what is asked each time is not asked about as
/// something that could be allowed for good.
fn is_asked_so(turn_card: Option<TurnCard>, what: &Doing) -> bool {
    match (turn_card, what) {
        (None | Some(TurnCard::None), _) => false,
        (Some(TurnCard::Scoped), _) | (_, Doing::Operation { .. }) => true,
        (Some(TurnCard::OnceOnly), Doing::Storage { action, .. }) => {
            *action == StorageAction::Delete
        }
        (Some(TurnCard::OnceOnly), Doing::Move { .. }) => false,
    }
}

/// Of all that a call of `operation` is about to do: `exactly` it, to `what`.
fn question(operation: &OpName, what: &Doing, exactly: Digest) -> Digest {
    let what: Vec<String> = match what {
        Doing::Storage {
            path,
            action,
            folder: _,
            writes: _,
        } => vec![format!("{action:?}"), path.clone()],
        Doing::Move {
            path,
            to,
            folders: _,
        } => vec![path.clone(), to.clone()],
        Doing::Operation {
            on,
            called: _,
            entry: _,
            registry,
            elsewhere: _,
        } => {
            let registry = registry.iter();
            let of = registry.flat_map(|it| {
                let credential = it.credential.map(|it| it.to_string());
                [it.address.clone(), credential.unwrap_or_default()]
            });
            std::iter::once(on.clone()).chain(of).collect()
        }
    };
    // Written as a list of texts, no two of these are written alike.
    let what: prima::json::Value =
        prima::json::Value::List(what.iter().map(|it| it.as_str().into()).collect());
    let what = prima::json::write(&what);
    Digest::of(format!("{operation}\n{what}\n{exactly}").as_bytes())
}

/// The line `what` is asked about by, for a call of `operation`, and the
/// credential that goes with it.
fn asked(operation: OpName, what: Doing) -> (LineKind, Option<prima::EntryId>) {
    match what {
        Doing::Storage {
            path,
            action,
            folder,
            writes,
        } => {
            let kind = LineKind::Storage {
                path,
                action,
                declared: folder,
                writes,
            };
            (kind, None)
        }
        Doing::Move { path, to, folders } => {
            let kind = LineKind::Move {
                path,
                to,
                declared: folders,
            };
            (kind, None)
        }
        Doing::Operation {
            on,
            called,
            entry,
            registry,
            elsewhere,
        } => {
            let credential = registry.as_ref().and_then(|it| it.credential);
            let kind = LineKind::Operation {
                operation,
                on,
                called,
                entry,
                registry,
                elsewhere,
            };
            (kind, credential)
        }
    }
}

/// The number of `question` once it was asked and done `before` times.
fn drawn(question: Digest, before: u64) -> u64 {
    let asked = Digest::of(format!("{question} {before}").as_bytes());
    let drawn = asked.as_bytes().iter().take(8);
    drawn.fold(0, |number, byte| number << 8 | u64::from(*byte)) >> 2 | 1 << 62
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;

    use prima::AthanorId;

    use super::*;

    /// A use of a tool, and an offer of files to those who read there at a
    /// revision: what each is asked under.
    fn questions() -> [Digest; 3] {
        let offer = Digest::of(b"an offer");
        let read_by = |revision: u64| Digest::of(format!("{offer} {revision}").as_bytes());
        [Digest::of(b"a use of a tool"), read_by(1), read_by(2)]
    }

    #[test]
    fn a_question_is_asked_under_one_number_until_its_yes_is_used_up() {
        let mut all = Vec::new();
        for question in questions() {
            let used = RefCell::new(Vec::new());
            let number = || number(question, |it| Ok(used.borrow().contains(&it)));
            for _ in 0..3 {
                let asked = number().unwrap();
                assert_eq!(number().unwrap(), asked, "the same question");
                // Past whatever a turn counts itself, and one a row holds.
                assert!((1 << 62..=i64::MAX as u64).contains(&asked));
                used.borrow_mut().push(asked);
            }
            all.extend(used.into_inner());
        }
        all.sort_unstable();
        all.dedup();
        assert_eq!(all.len(), 9, "no two are one question");
    }

    #[test]
    fn the_same_is_asked_so_often_and_no_more() {
        for question in questions() {
            let looked = RefCell::new(0);
            let refused = number(question, |_| {
                *looked.borrow_mut() += 1;
                Ok(true)
            });
            assert_eq!(refused, Err(TOO_OFTEN));
            assert_eq!(looked.into_inner(), AT_MOST);
        }
        // Whatever cannot be read is no question that was asked before.
        let unread = Refusal::new(Class::Unavailable, Reason::new("busy"), "Not now.");
        let of = number(questions()[0], |_| Err(unread.clone()));
        assert_eq!(of, Err(unread));
    }

    #[test]
    fn the_aqua_of_each_athanor_is_one_and_no_other_s() {
        let [one, other] = [1, 2].map(|n| ScopeId::Athanor(AthanorId::mint(1, [n; 10])));
        assert_eq!(aqua(one), aqua(one));
        assert_ne!(aqua(one), aqua(other));
    }
}
