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

/// Why it is not done.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum No {
    Ended,
    /// Another holds it since.
    Older,
}

impl Stands {
    /// Whether whoever holds it at `by` may do something with it now. One
    /// whose program was changed since is over, whether or not anything has
    /// ended it yet.
    pub(crate) fn admits(&self, by: Generation) -> Result<(), No> {
        if self.state == State::Ended || self.epoch != self.program_epoch {
            Err(No::Ended)
        } else if by == self.generation {
            Ok(())
        } else {
            Err(No::Older)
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
    /// The relay stopped taking input.
    pub(crate) const STDIN_TIMEOUT: Self = Self::of("stdin_timeout");
    /// Its program was changed, or removed.
    pub(crate) const CHANGED: Self = Self::of("changed");
    pub(crate) const REMOVED: Self = Self::of("removed");
    /// Its program's folder was emptied.
    pub(crate) const EMPTIED: Self = Self::of("emptied");
    /// What it ran on started again, or the home did.
    pub(crate) const RESTARTED: Self = Self::of("restarted");
    pub(crate) const REOPENED: Self = Self::of("reopened");
    /// The service let go of it, or ended it to make room.
    pub(crate) const LET_GO: Self = Self::of("let_go");
    /// Its process ended by itself so long ago that nobody can say how.
    pub(crate) const GONE: Self = Self::of("gone");
    /// The service said nothing for too long.
    pub(crate) const UNREACHED: Self = Self::of("unreached");
    /// What it was opened by may act no more.
    pub(crate) const RIGHT_ENDED: Self = Self::of("right_ended");
    /// Nobody used it, or its program said nothing, for too long.
    pub(crate) const IDLE: Self = Self::of("idle");
    pub(crate) const SILENT: Self = Self::of("silent");
    /// What it wrote could not be masked, so none of it is shown.
    pub(crate) const UNSHOWN: Self = Self::of("unshown");
    /// What it was shown of its person's vault is another since.
    pub(crate) const RENEWED: Self = Self::of("renewed");
    /// Its program did not do what it was there for, or stopped as if it had.
    pub(crate) const UNREADY: Self = Self::of("unready");
    /// It said more at once than is read, or more than is held for whoever
    /// does not ask for it.
    pub(crate) const TOO_LARGE: Self = Self::of("driver:too_large");
    /// Its driver could not carry a question the program asked.
    pub(crate) const ASKED: Self = Self::of("driver:asked");
    /// What it ran in was not shown to be what it was.
    pub(crate) const UNATTESTED: Self = Self::of("unattested");
    /// Its person has as many sessions masked as may be at once.
    pub(crate) const BUSY: Self = Self::of("busy");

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

    /// The same end of a program that was asked for something just then. One
    /// that stops with nothing to say for it did not do that.
    pub(crate) fn while_asked(self) -> Self {
        if self.is_clean() { Self::UNREADY } else { self }
    }

    /// Whether its program stopped by itself and said that all was well.
    fn is_clean(&self) -> bool {
        self.0 == "exited:0"
    }

    /// Whether its program is to blame: it broke down, did not do what it is
    /// there for, or took more than it may. One that stops cleanly while
    /// nobody asks it anything does as it should. What a driver finds unfit
    /// about how it was asked, or about the release beside it, no other start
    /// would mend or repeat, and a line that was lost on its way is not the
    /// program's to lose.
    pub(crate) fn is_fault(&self) -> bool {
        if let Some(word) = self.0.strip_prefix("driver:") {
            let is_asked_amiss = matches!(
                word,
                "unfit"
                    | "dropped"
                    | "signed_in"
                    | "asked"
                    | "uncertain"
                    | "outdated"
                    | "unsupported"
                    | "old_driver"
                    | "new_driver"
            );
            return !is_asked_amiss;
        }
        let is_one = matches!(
            &*self.0,
            "memory" | "silent" | "unready" | "refused:program_failed"
        );
        is_one || self.is_exit() && !self.is_clean()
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
            "memory" => "It was stopped because it used too much memory.",
            "stdin_timeout" => "It ended because it stopped accepting input.",
            "changed" => "The program was changed.",
            "removed" => "The program was removed.",
            "emptied" => "The program's folder was emptied.",
            "restarted" => "The part of CYFR that runs programs was restarted.",
            "reopened" => "CYFR was restarted.",
            "let_go" => "It was closed to make room for other work.",
            "unreached" => "The part of CYFR that runs programs stopped responding.",
            "right_ended" => "What opened this is no longer allowed to act here.",
            "idle" => "It wasn't used for a long time.",
            "silent" => "The program was silent for too long.",
            "unshown" => "Its output can't be shown safely right now.",
            "renewed" => "A credential it uses was renewed.",
            "unready" => "The program didn't respond.",
            "unattested" => "CYFR couldn't verify what it runs in.",
            "busy" => "Too many programs that use a credential are open. Close one first.",
            "refused:capacity" => "There wasn't enough room to run it.",
            "refused:home_over_cap" => "Its folder is full.",
            "refused:program_failed" => "It crashed too often. Change it to try again.",
            "refused:definition" => {
                "It is no longer allowed to use a credential it was given. Confirm the program \
                 again."
            }
            "refused:hosts_unresolved" => "None of the hosts it can connect to was found.",
            "driver:old_driver" | "driver:new_driver" => {
                "The part of CYFR that runs programs is on another release. Update CYFR again."
            }
            "driver:outdated" => "This version of the program is too old. Update it.",
            "driver:unsupported" => "The program can't be used the way it is installed.",
            "driver:unrunnable" => "The program couldn't be started.",
            "driver:unfit" => {
                "The program doesn't support the model, effort or access chosen for it."
            }
            "driver:signed_in" => {
                "The program is signed in and uses that instead of the key you gave it. Sign it \
                 out in its terminal, or remove the key."
            }
            "driver:uncertain" => {
                "The program didn't say whether it still remembers what was said before."
            }
            "driver:asked" => "The program asked for something that can't be answered here.",
            word if word.starts_with("refused:") => "It couldn't be started.",
            word if word.starts_with("driver:") => "The program stopped before it was finished.",
            _ => "It ended.",
        };
        sentence.into()
    }

    /// The same where nothing said before it that it is of a program.
    pub(crate) fn says_of_program(&self) -> Cow<'static, str> {
        let says = self.says();
        for (it, program) in [("It ", "The program "), ("Its ", "The program's ")] {
            if let Some(rest) = says.strip_prefix(it) {
                return format!("{program}{rest}").into();
            }
        }
        says
    }
}

/// How often in a row a program ended by its own fault, and when it did last,
/// in Unix milliseconds by the store's clock. They are the program's,
/// whichever version of it ran.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub(crate) struct Faults {
    pub(crate) count: u64,
    pub(crate) last_at: u64,
    /// How many were ever counted. It only grows, so that it tells what came
    /// first however the clock is set.
    pub(crate) ever: u64,
}

/// When a session was opened, and how many faults of its program were counted
/// by then.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Opened {
    pub(crate) at: u64,
    pub(crate) after: u64,
}

const SECOND_MS: u64 = 1_000;
const MINUTE_MS: u64 = 60 * SECOND_MS;
/// How long the next start waits after so many faults: one alone is no loop,
/// and after the last of these it is the same each time.
const HELD_BACK_MS: [u64; 6] = [
    0,
    2 * SECOND_MS,
    10 * SECOND_MS,
    MINUTE_MS,
    5 * MINUTE_MS,
    15 * MINUTE_MS,
];
/// A session that went on for so long ran well, however it ended.
const WELL_MS: u64 = 5 * MINUTE_MS;
/// A fault so long ago has nothing to do with the next.
const FORGOTTEN_MS: u64 = 60 * MINUTE_MS;

impl Faults {
    /// What they are once a session that was `opened` so ended as `over` says
    /// at `now`. How long one went on that an earlier opening of the home left
    /// nobody knows.
    ///
    /// Each of them is of a start after the one before. A session that was
    /// there already as the last one was counted says nothing new with its
    /// fault, however many end together, and only what it ran since says that
    /// all is well again.
    pub(crate) fn after(self, over: &Over, opened: Opened, now: u64) -> Self {
        if *over == Over::REOPENED {
            return self;
        }
        let since = |at: u64| now.saturating_sub(at);
        let ran_well = since(opened.at.max(self.last_at)) >= WELL_MS;
        let before = if ran_well || since(self.last_at) >= FORGOTTEN_MS {
            0
        } else {
            self.count
        };
        let was_there = before > 0 && opened.after < self.ever;
        if over.is_fault() && !was_there {
            Self {
                count: before + 1,
                last_at: now,
                ever: self.ever + 1,
            }
        } else {
            Self {
                count: before,
                ..self
            }
        }
    }

    /// None of them is held against the program any more.
    pub(crate) fn forgiven(self) -> Self {
        Self {
            ever: self.ever,
            ..Self::default()
        }
    }

    /// For how long from `now` on the program is not started again. A fault
    /// that is still to come, by a clock that was set back since, holds
    /// nothing back.
    pub(crate) fn held_back_ms(self, now: u64) -> Option<u64> {
        let nth = usize::try_from(self.count).ok()?.checked_sub(1)?;
        let wait = HELD_BACK_MS[nth.min(HELD_BACK_MS.len() - 1)];
        let ago = now.checked_sub(self.last_at)?;
        wait.checked_sub(ago).filter(|left| *left > 0)
    }
}

/// So long a wait as a person says it: in whole seconds or minutes, and never
/// less than it is.
pub(crate) fn in_words(wait_ms: u64) -> String {
    let (many, one) = if wait_ms < MINUTE_MS {
        (wait_ms.div_ceil(SECOND_MS), "second")
    } else {
        (wait_ms.div_ceil(MINUTE_MS), "minute")
    };
    let s = if many == 1 { "" } else { "s" };
    format!("{many} {one}{s}")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_end_is_said_of_its_program() {
        for (over, says) in [
            (Over::exited(Some(3)), "The program ended with status 3."),
            (
                Over::refused("home_over_cap"),
                "The program's folder is full.",
            ),
            (Over::SILENT, "The program was silent for too long."),
            (Over::RENEWED, "A credential it uses was renewed."),
        ] {
            assert_eq!(over.says_of_program(), says);
        }
    }

    #[test]
    fn a_state_is_read_by_its_name() {
        for state in State::ALL {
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
            assert_eq!(stands(state, 3).admits(second), Ok(()), "{state:?}");
            let older = stands(state, 3).admits(first);
            assert_eq!(older, Err(No::Older), "{state:?}");
            // Its program moved on.
            assert_eq!(stands(state, 4).admits(second), Err(No::Ended));
        }
        assert_eq!(stands(State::Ended, 3).admits(second), Err(No::Ended));
    }

    #[test]
    fn an_end_is_read_as_it_was_written_and_says_why() {
        for over in [
            Over::CLOSED,
            Over::MEMORY,
            Over::STDIN_TIMEOUT,
            Over::CHANGED,
            Over::REMOVED,
            Over::EMPTIED,
            Over::RESTARTED,
            Over::REOPENED,
            Over::LET_GO,
            Over::UNREACHED,
            Over::RIGHT_ENDED,
            Over::IDLE,
            Over::SILENT,
            Over::UNSHOWN,
            Over::RENEWED,
            Over::UNREADY,
            Over::BUSY,
            Over::UNATTESTED,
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
            assert!(over.word().len() <= 64 && over.says().len() <= 128);
        }
        assert_eq!(Over::exited(None).says(), "It ended.");
        assert_eq!(Over::exited(Some(0)).says(), "It ended.");
        assert_eq!(Over::exited(Some(3)).says(), "It ended with status 3.");
    }

    /// An end somebody asked for, or that the home or its service brought
    /// about, is no fault of the program's, and neither is what its driver
    /// says of how it was asked.
    #[test]
    fn a_fault_is_the_program_s_own() {
        for over in [
            Over::MEMORY,
            Over::SILENT,
            Over::UNREADY,
            Over::exited(None),
            Over::exited(Some(3)),
            Over::exited(Some(0)).while_asked(),
            Over::refused("program_failed"),
            Over::driver("ended"),
            Over::driver("unreadable"),
            Over::driver("out_of_turn"),
        ] {
            assert!(over.is_fault(), "{over:?}");
        }
        for over in [
            Over::CLOSED,
            Over::CHANGED,
            Over::REMOVED,
            Over::EMPTIED,
            Over::RESTARTED,
            Over::REOPENED,
            Over::LET_GO,
            Over::UNREACHED,
            Over::RIGHT_ENDED,
            Over::IDLE,
            Over::UNSHOWN,
            Over::RENEWED,
            Over::BUSY,
            Over::UNATTESTED,
            Over::GONE,
            Over::exited(Some(0)),
            Over::CLOSED.while_asked(),
            Over::refused("capacity"),
            Over::refused("definition"),
            Over::driver("unfit"),
            Over::driver("dropped"),
            Over::driver("outdated"),
            Over::driver("old_driver"),
        ] {
            assert!(!over.is_fault(), "{over:?}");
        }
    }

    #[test]
    fn each_fault_in_a_row_holds_the_next_start_back_for_longer() {
        let fault = Over::exited(Some(1));
        let mut faults = Faults::default();
        let mut now = 1_000_000_000;
        let begun = |faults: Faults, at| Opened {
            at,
            after: faults.ever,
        };
        assert_eq!(faults.held_back_ms(now), None);
        for wait in [0, 2, 10, 60, 300, 900, 900] {
            faults = faults.after(&fault, begun(faults, now), now);
            let wait = Some(wait * SECOND_MS).filter(|wait| *wait > 0);
            assert_eq!(faults.held_back_ms(now), wait);
            let wait = wait.unwrap_or_default();
            assert_eq!(faults.held_back_ms(now + wait), None);
            now += wait;
        }
        // What is no fault leaves them as they are.
        let closed = faults.after(&Over::CLOSED, begun(faults, now), now);
        assert_eq!(closed, faults);
    }

    /// What ends together ends for one reason, however many they are, in
    /// whatever time they do and wherever the clock is set meanwhile. Each
    /// start after that is another try.
    #[test]
    fn sessions_that_were_there_already_are_one_fault() {
        let (fault, now) = (Over::exited(Some(1)), 1_000_000_000_u64);
        let there = |at| Opened { at, after: 0 };
        for apart in [0_i64, 1, -1, -1_000, 10_000] {
            let at = |nth| now.checked_add_signed(apart * nth).unwrap();
            let mut faults = Faults::default();
            for nth in 1..=6 {
                faults = faults.after(&fault, there(now), at(nth));
            }
            let first = Faults {
                count: 1,
                last_at: at(1),
                ever: 1,
            };
            assert_eq!(faults, first, "{apart} ms apart");
            let since = Opened { at: now, after: 1 };
            let again = faults.after(&fault, since, at(7));
            assert_eq!((again.count, again.ever), (2, 2), "{apart} ms apart");
        }
        // One that was there and goes on without a fault for a while does as
        // it should, and one that ran for long before it says nothing of it.
        let first = Faults::default().after(&fault, there(now), now);
        let well = now + WELL_MS;
        let anew = first.after(&fault, there(now), well);
        assert_eq!((anew.count, anew.last_at), (1, well));
        assert_eq!(first.after(&Over::IDLE, there(now), well).count, 0);
        assert_eq!(first.after(&fault, there(0), now + 1), first);
        assert_eq!(first.after(&Over::IDLE, there(0), now + 1), first);
    }

    /// What is held against it no more is still known to have been: whatever
    /// was there by then is one fault, as before.
    #[test]
    fn what_was_forgiven_is_counted_from_there() {
        let (fault, now) = (Over::exited(Some(1)), 1_000_000_000);
        let there = Opened { at: now, after: 3 };
        let mut faults = Faults {
            count: 3,
            last_at: now,
            ever: 3,
        };
        faults = faults.forgiven();
        assert_eq!((faults.count, faults.ever), (0, 3));
        assert_eq!(faults.held_back_ms(now), None);
        for _ in 0..3 {
            faults = faults.after(&fault, there, now);
        }
        assert_eq!((faults.count, faults.ever), (1, 4));
    }

    /// Set back by a day, the clock neither holds a program back for that day
    /// nor forgets that it fails.
    #[test]
    fn a_clock_that_was_set_back_holds_nothing_back() {
        let (fault, now) = (Over::exited(Some(1)), 1_000_000_000);
        let faults = Faults {
            count: 6,
            last_at: now,
            ever: 6,
        };
        let back = now - 24 * 60 * MINUTE_MS;
        assert_eq!(faults.held_back_ms(now), Some(15 * MINUTE_MS));
        assert_eq!(faults.held_back_ms(back), None);
        let since = Opened { at: back, after: 6 };
        let again = faults.after(&fault, since, back + 1);
        assert_eq!((again.count, again.last_at), (7, back + 1));
        assert_eq!(again.held_back_ms(back + 1), Some(15 * MINUTE_MS));
    }

    #[test]
    fn a_program_that_ran_well_or_not_for_long_begins_anew() {
        let (fault, now) = (Over::exited(Some(1)), 1_000_000_000);
        let faults = Faults {
            count: 4,
            last_at: now,
            ever: 4,
        };
        let count = |over: &Over, opened: u64, at: u64| {
            let opened = Opened {
                at: opened,
                after: 4,
            };
            faults.after(over, opened, at).count
        };
        let well = now + WELL_MS;
        assert_eq!(count(&fault, now, well), 1);
        assert_eq!(count(&fault, now + 1, well), 5);
        assert_eq!(count(&Over::IDLE, now, well), 0);
        assert_eq!(count(&Over::IDLE, now + 1, well), 4);
        // How long one ran that the home left as it stopped is not known.
        assert_eq!(count(&Over::REOPENED, now, well), 4);
        let later = now + FORGOTTEN_MS;
        assert_eq!(count(&fault, later, later), 1);
    }

    #[test]
    fn a_wait_is_said_in_whole_seconds_or_minutes() {
        for (wait, said) in [
            (1, "1 second"),
            (2_000, "2 seconds"),
            (59_001, "60 seconds"),
            (60_000, "1 minute"),
            (60_001, "2 minutes"),
            (900_000, "15 minutes"),
        ] {
            assert_eq!(in_words(wait), said);
        }
    }
}
