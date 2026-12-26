// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The states of a program's session, who holds it, and how it ends.
//!
//! ```text
//! opening ─► open ─► ended
//!    └─────────────────►
//! ```
//!
//! A session is one process of its program. It is written down before that is
//! asked for, and is `opening` until the service said that it runs: an answer
//! that was lost leaves it so. Whoever holds one holds it at its generation.
//! One that is taken over is at the next, and its last holder's word is
//! nobody's.

use std::borrow::Cow;

use prima::Generation;

/// Where a session is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum State {
    /// Its process was asked for, or is about to be.
    Opening,
    /// Its process ran when it was last heard of.
    Open,
    Ended,
}

/// What happens to a session.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Event {
    /// The service said that its process runs.
    Runs,
    Ends,
}

impl State {
    pub(crate) const ALL: [Self; 3] = [Self::Opening, Self::Open, Self::Ended];

    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Opening => "opening",
            Self::Open => "open",
            Self::Ended => "ended",
        }
    }

    pub(crate) fn from_name(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|state| state.name() == name)
    }

    /// Where it is after `event`, or none where that changes nothing: the
    /// first end stands, and nothing opens what has ended.
    pub(crate) const fn step(self, event: Event) -> Option<Self> {
        match (self, event) {
            (Self::Opening, Event::Runs) => Some(Self::Open),
            (Self::Opening | Self::Open, Event::Ends) => Some(Self::Ended),
            (Self::Open, Event::Runs) | (Self::Ended, _) => None,
        }
    }
}

/// A session as whoever asks something of it finds it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Stands {
    pub(crate) state: State,
    /// Whose it is now.
    pub(crate) generation: Generation,
    /// Its program's definition as it opened, and as it is now.
    pub(crate) epoch: u64,
    pub(crate) program_epoch: u64,
}

/// What is asked of a session.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Act {
    /// Something is said to its process, or done to its terminal.
    Speak,
    /// Its next holder goes on with it.
    TakeOver,
    Close,
}

/// Why it is not done.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum No {
    Ended,
    /// Another holds it since.
    Older,
}

impl Stands {
    /// Whether `act` may be done now by whoever holds it at `by`. One whose
    /// program was changed since is over, whether or not anything has ended
    /// it yet. Its end is asked for by its person, whoever holds it.
    pub(crate) fn admits(&self, act: Act, by: Generation) -> Result<(), No> {
        let is_over = self.state == State::Ended || self.epoch != self.program_epoch;
        match act {
            _ if is_over => Err(No::Ended),
            Act::Close => Ok(()),
            Act::Speak | Act::TakeOver if by == self.generation => Ok(()),
            Act::Speak | Act::TakeOver => Err(No::Older),
        }
    }
}

/// How a session ended, by the one word its rows keep.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Over(Cow<'static, str>);

impl Over {
    /// Whoever it was for ended it.
    pub(crate) const CLOSED: Self = Self::of("closed");
    /// Its process was ended for memory.
    pub(crate) const MEMORY: Self = Self::of("memory");
    /// Its program was changed, or removed.
    pub(crate) const CHANGED: Self = Self::of("changed");
    pub(crate) const REMOVED: Self = Self::of("removed");
    /// What it ran on started again, or the home did.
    pub(crate) const RESTARTED: Self = Self::of("restarted");
    pub(crate) const REOPENED: Self = Self::of("reopened");
    /// The service let go of it, or ended it to make room.
    pub(crate) const LET_GO: Self = Self::of("let_go");
    /// The service said nothing for too long.
    pub(crate) const UNREACHED: Self = Self::of("unreached");
    /// What it was opened by may act no more.
    pub(crate) const RIGHT_ENDED: Self = Self::of("right_ended");
    /// Nobody used it, or its program said nothing, for too long.
    pub(crate) const IDLE: Self = Self::of("idle");
    pub(crate) const SILENT: Self = Self::of("silent");
    /// What it wrote could not be masked, so none of it is shown.
    pub(crate) const UNSHOWN: Self = Self::of("unshown");

    const fn of(word: &'static str) -> Self {
        Self(Cow::Borrowed(word))
    }

    /// Its process ended by itself, with this status where it had one.
    pub(crate) fn exited(code: Option<u8>) -> Self {
        Self(code.map_or(Cow::Borrowed("exited"), |code| {
            Cow::Owned(format!("exited:{code}"))
        }))
    }

    /// Its process was not started, for what the service refuses by `word`.
    pub(crate) fn refused(word: &'static str) -> Self {
        Self(Cow::Owned(format!("refused:{word}")))
    }

    /// Its driver ended it, or a line of its did, by the brain wire's word
    /// for it.
    pub(crate) fn driver(word: &'static str) -> Self {
        Self(Cow::Owned(format!("driver:{word}")))
    }

    /// The end its rows say by `word`.
    pub(crate) fn written(word: String) -> Self {
        Self(Cow::Owned(word))
    }

    /// Whether its process ended by itself, so that what it wrote is whole.
    pub(crate) fn is_exit(&self) -> bool {
        self.0.starts_with("exited")
    }

    pub(crate) fn word(&self) -> &str {
        &self.0
    }

    /// It as a sentence for its person.
    pub(crate) fn says(&self) -> Cow<'static, str> {
        if let Some(code) = self.0.strip_prefix("exited:") {
            return if code == "0" {
                "It ended.".into()
            } else {
                format!("It ended with status {code}.").into()
            };
        }
        let sentence = match &*self.0 {
            "closed" => "It was closed.",
            "memory" => "It was ended for the memory it took.",
            "changed" => "The program was changed.",
            "removed" => "The program was removed.",
            "restarted" => "What runs your programs started again.",
            "reopened" => "This CYFR started again.",
            "let_go" => "It was ended to make room for other work.",
            "unreached" => "What runs your programs stopped answering.",
            "right_ended" => "What opened this may act here no more.",
            "idle" => "Nobody used it for a long time.",
            "silent" => "The program said nothing for too long.",
            "unshown" => "What it writes cannot be shown safely just now.",
            "refused:capacity" => "There was no room to run it.",
            "refused:home_over_cap" => "Its folder is full.",
            "refused:program_failed" => "It ended badly too often. Change it to try again.",
            "refused:definition" => {
                "It may use a credential it was given no more. Confirm the program again."
            }
            "refused:hosts_unresolved" => "None of the hosts it may reach was found.",
            "driver:old_driver" | "driver:new_driver" => {
                "What runs your programs is of another release than this CYFR."
            }
            "driver:outdated" => "The program is older than what can be used here. Update it.",
            word if word.starts_with("refused:") => "It could not be started.",
            word if word.starts_with("driver:") => "The program stopped before it was done.",
            _ => "It ended.",
        };
        sentence.into()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_session_goes_only_forward_and_ends_once() {
        use State::{Ended, Open, Opening};
        for (state, runs, ends) in [
            (Opening, Some(Open), Some(Ended)),
            (Open, None, Some(Ended)),
            (Ended, None, None),
        ] {
            assert_eq!(state.step(Event::Runs), runs, "{state:?}");
            assert_eq!(state.step(Event::Ends), ends, "{state:?}");
            assert_eq!(State::from_name(state.name()), Some(state));
        }
        assert_eq!(State::from_name("running"), None);
    }

    #[test]
    fn only_who_holds_a_session_at_its_generation_acts_on_it() {
        let [first, second] = [1, 2].map(|it| Generation::new(it).unwrap());
        let stands = |state, epoch| Stands {
            state,
            generation: second,
            epoch: 3,
            program_epoch: epoch,
        };
        for state in [State::Opening, State::Open] {
            let held = stands(state, 3);
            for act in [Act::Speak, Act::TakeOver] {
                assert_eq!(held.admits(act, second), Ok(()), "{state:?}");
                assert_eq!(held.admits(act, first), Err(No::Older), "{state:?}");
            }
            // Its person ends it, whoever holds it.
            assert_eq!(held.admits(Act::Close, first), Ok(()));
            // Its program moved on.
            for act in [Act::Speak, Act::TakeOver, Act::Close] {
                assert_eq!(stands(state, 4).admits(act, second), Err(No::Ended));
            }
        }
        for act in [Act::Speak, Act::TakeOver, Act::Close] {
            assert_eq!(stands(State::Ended, 3).admits(act, second), Err(No::Ended));
        }
    }

    #[test]
    fn an_end_is_read_as_it_was_written_and_says_why() {
        for over in [
            Over::CLOSED,
            Over::MEMORY,
            Over::CHANGED,
            Over::REMOVED,
            Over::RESTARTED,
            Over::REOPENED,
            Over::LET_GO,
            Over::UNREACHED,
            Over::RIGHT_ENDED,
            Over::IDLE,
            Over::SILENT,
            Over::UNSHOWN,
            Over::exited(Some(3)),
            Over::refused("capacity"),
            Over::refused("packs_refused"),
            Over::driver("old_driver"),
            Over::driver("unreadable"),
        ] {
            let read = Over::written(over.word().to_owned());
            assert_eq!(read, over);
            assert_ne!(over.says(), "It ended.", "{over:?}");
            // What its rows and a listing have room for.
            assert!(over.word().len() <= 64 && over.says().len() <= 256);
        }
        assert_eq!(Over::exited(None).says(), "It ended.");
        assert_eq!(Over::exited(Some(0)).says(), "It ended.");
        assert_eq!(Over::exited(Some(3)).says(), "It ended with status 3.");
    }
}
