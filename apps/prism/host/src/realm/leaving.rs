// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How its person leaves: what they wrote in threads and did not send, and what
//! of theirs stays on this computer.
//!
//! It is held in memory alone, so it is gone once they quit or sign out, or a
//! newer app takes this one's place. The first press of any is held back for
//! that, and says what would go. The next goes, or the page's own key does,
//! once those words have been before them: where the system let no window of the
//! app's come to them, the next press is the first again. Nobody is kept in a program
//! that cannot say it: the page has a while to come, and whoever closes its window
//! was told, whatever that showed them.
//!
//! **Whoever signs out is asked each time,** whatever they pressed for it: whether
//! that is all, or whether everything that is kept of theirs is to be removed from
//! this computer. They are seldom there again to say so once they are out.
//!
//! **Whoever signs out and walks away means it.** So that goes by itself after
//! a while that the page counts from when it was before them, and nobody who finds
//! it there later can call it off. Until then it waits: nothing is lost that nobody
//! was told of. Nothing is removed by itself. Where the program ends before they
//! said how, or that they stay, the next start has them signed out (`Owed`).
//!
//! **What they said holds for what they were shown.** Once something more is written
//! and not sent, no word and no while from before that counts.
//!
//! **A removal is on the disk before the key is touched,** so the next start ends one
//! that was cut off, and it is said to be done once nothing is there any more.

use super::{Act, Homes};
use crate::kept::{Kept, Owed};
use crate::keys::HolderError;
use crate::outside::{Millis, Now, Steady, Wall};
use crate::refusals::refused;
use crate::system::page::{Leaving, Left, Page};
use crate::system::{self, GUARD_MS};
use prima::{Class, GateRejection};

/// How long the page has to come. A surface that does not show it by then
/// holds nobody.
const COMES_MS: Millis = 3_000;

/// How long it stands before a press counts, so that it can be read. A key that
/// is held down begins to repeat within that, on every system.
pub(super) const READS_MS: Millis = 1_000;

/// For how long what was said and stands on no page counts as said.
const STANDS_MS: Millis = 10_000;

/// How long a sign-out waits for its person, who may be gone by then.
pub(super) const ANSWERS_MS: Millis = 60_000;

/// How they leave.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Leaves {
    /// The program ends.
    Ends(Leaving),
    SignOut,
}

/// What was held back, and since when.
#[derive(Clone, Copy)]
pub(super) struct Held {
    by: Leaves,
    /// The page that says so. None where it was said beside a form, or its
    /// window was closed.
    page: Option<u64>,
    /// Since when it is said, and once it was before them since then.
    at: Steady,
    /// When they pressed last for it. A key that is held down goes on pressing.
    pressed: Steady,
    /// Whether it was before them: on its window while that had the keyboard.
    is_seen: bool,
    goes: Goes,
}

/// When it goes by itself, where nobody answers.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Goes {
    Never,
    /// A while after it was before them.
    OnceSeen,
    At(Wall),
}

/// What the removal of everything waits for.
#[derive(Clone, Copy)]
pub(super) enum Removing {
    /// That it was begun is on the disk `by` this write. They said so on `page`.
    Begun { page: u64, by: u64 },
    /// That nothing is kept is there by this one.
    Emptied { by: u64 },
}

impl Held {
    pub(super) fn page(&self) -> Option<u64> {
        self.page
    }

    /// Whether a press now is one with the press before it.
    fn is_same_press(&mut self, now: Steady) -> bool {
        let before = std::mem::replace(&mut self.pressed, now);
        now < before + GUARD_MS
    }
}

/// Whether `act` comes of what its person sent, answered or closed.
fn is_theirs(act: &system::Act) -> bool {
    use system::Act::{Answered, Call, Closed, Settle, Submitted};
    match act {
        Submitted { .. } | Settle(_) | Answered { .. } | Closed { .. } => true,
        Call { op, .. } => {
            let operation = crate::catalog::Catalog::GENERATED.operation(op);
            operation.is_some_and(|it| !it.reads)
        }
        _ => false,
    }
}

impl Homes {
    /// The homes something is written for and not sent, by their names as they
    /// are told apart.
    pub(super) fn unsent(&self) -> Vec<String> {
        let homes = self.homes.iter();
        let unsent = homes.filter(|it| it.draft.as_ref().is_some_and(|it| !it.is_empty()));
        unsent.map(|it| self.told_apart(it)).collect()
    }

    /// Whether anything is lost where the app gives way to another by itself: what
    /// is typed in a form too, whose person is not at leaving.
    fn is_typing(&self, by: Leaves) -> bool {
        by == Leaves::Ends(Leaving::Newer) && self.surface.is_typed()
    }

    /// Whether anything is lost by leaving.
    pub(super) fn is_unsent(&self) -> bool {
        !self.unsent().is_empty()
    }

    /// The person quits, by the program's menu or by closing the last window
    /// that is theirs to close.
    pub fn quits(&mut self, now: Now) -> Vec<Act> {
        self.asks_to_leave(Leaves::Ends(Leaving::Quit), now)
    }

    /// The desktop ends their session, which waits for nobody: what is not sent goes.
    pub fn session_ends(&mut self, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        self.leaves(Leaves::Ends(Leaving::Quit), now, &mut acts);
        self.tell(&mut acts);
        acts
    }

    /// The app is started, and a newer one lies in this one's place. Where nobody
    /// pressed for that, nobody is there to say that what is not sent may go.
    pub fn gives_way(&mut self, is_pressed: bool, now: Now) -> Vec<Act> {
        let by = Leaves::Ends(Leaving::Newer);
        if !is_pressed && (self.is_unsent() || self.is_typing(by)) {
            return Vec::new();
        }
        self.asks_to_leave(by, now)
    }

    /// The program ends, whoever ends it. Nothing is signed from then on: what
    /// the system was asking its person for is decided no more, whatever it says
    /// of them yet, and it asks them for no passkey.
    pub fn signs_no_more(&mut self, now: Now) -> Vec<Act> {
        let mut acts = self.on_surface(now, |surface| surface.undecided(now.steady));
        self.unasked = None;
        self.asks_no_more(now, &mut acts);
        acts
    }

    /// The person signs out. Whoever is out already is asked nothing.
    pub(super) fn asks_to_sign_out(&mut self, now: Now) -> Vec<Act> {
        if !self.is_signed_in() {
            return Vec::new();
        }
        self.asks_to_leave(Leaves::SignOut, now)
    }

    /// What asks them how they sign out, and says when it goes where it is
    /// `counted`.
    fn asks_how(&self, is_counted: bool, now: Now) -> Page {
        Page::SignOut {
            unsent: self.unsent(),
            others: self.kept.has_others(),
            deadline: is_counted.then_some(now.wall + ANSWERS_MS),
        }
    }

    /// Everything that is kept here goes, as they said on the page `number`. That is
    /// written down before anything is done.
    pub(super) fn removes(&mut self, number: u64, acts: &mut Vec<Act>) {
        self.keeps(|kept| kept.owed = Some(Owed::Removal), acts);
        self.removing = Some(Removing::Begun {
            page: number,
            by: self.is_written_by(),
        });
    }

    /// Whether the last write was of a removal and could not be done, which is said
    /// where they pressed for it. One that was done has the removal go on.
    pub(super) fn goes_on_removing(&mut self, now: Now, acts: &mut Vec<Act>) -> bool {
        match self.removing {
            Some(Removing::Begun { page, by }) if self.is_written(by) => {
                self.removes_all(page, now, acts);
                self.tell(acts);
            }
            Some(Removing::Begun { page, by }) if by <= self.writes.1 => {
                self.keeps_all(page, not_begun(), now, acts);
                self.tell(acts);
                return true;
            }
            Some(Removing::Emptied { by }) if self.is_written(by) => {
                (self.removing, self.left) = (None, Some(Left::Removed));
                self.follow_step(now, acts);
            }
            _ => {}
        }
        false
    }

    /// The device's key goes first. Where it stays nothing else goes, and they are
    /// told. They are there then, and are signed out by nothing but their word, or
    /// their account's that it lists this device no more.
    fn removes_all(&mut self, page: u64, now: Now, acts: &mut Vec<Act>) {
        if let Err(why) = self.sign_in.drops_key() {
            self.keeps_all(page, not_removed(why), now, acts);
            return self.check_account(now, acts);
        }
        let done = self.sign_in.removed();
        acts.extend(self.signed_out(done, now));
    }

    /// Nothing is removed, and the page that they said it on says `why`.
    fn keeps_all(&mut self, page: u64, why: GateRejection, now: Now, acts: &mut Vec<Act>) {
        self.removing = None;
        self.keeps(|kept| kept.owed = None, acts);
        if let Some(held) = self.leaving.as_mut().filter(|it| it.page == Some(page)) {
            held.goes = Goes::Never;
            let says = self.asks_how(false, now);
            self.surface.becomes(page, says);
        }
        let shown = self.surface.finish(page, why, now.steady);
        self.surfaced(shown, now, acts);
    }

    /// Nothing is kept here of anybody, which is said once that is on the disk.
    pub(super) fn empties(&mut self, acts: &mut Vec<Act>) {
        self.keeps(Kept::leave_all, acts);
        self.removing = Some(Removing::Emptied {
            by: self.is_written_by(),
        });
    }

    /// Something more is written and not sent. What they said before that, and the
    /// while that runs, was for less: one that was closed is asked again, and one that
    /// stands says what is so now, takes no answer from before, and begins anew.
    pub(super) fn writes_on(&mut self, now: Now, acts: &mut Vec<Act>) {
        let Some(Held { by, page, .. }) = self.leaving else {
            return;
        };
        let Some(page) = page else {
            return self.stays_here(acts);
        };
        if self.removing.take().is_some() {
            self.keeps(|kept| kept.owed = Some(Owed::SignOut), acts);
        }
        let (goes, says) = self.asks_of(by, now);
        let shown = self.surface.page_anew(page, says, now.steady);
        self.surfaced(shown, now, acts);
        if let Some(held) = &mut self.leaving {
            (held.goes, held.is_seen, held.at) = (goes, false, now.steady);
        }
        self.is_told(now, acts);
    }

    /// What asks them as they leave by that, and whether it goes by itself.
    fn asks_of(&self, by: Leaves, now: Now) -> (Goes, Page) {
        match by {
            Leaves::SignOut => {
                let is_counted = self.surface.is_in_front();
                (Goes::OnceSeen, self.asks_how(is_counted, now))
            }
            Leaves::Ends(leaving) => {
                let homes = self.unsent();
                (Goes::Never, Page::Unsent { leaving, homes })
            }
        }
    }

    /// They stay, so nothing goes by itself, now or at the next start.
    fn stays_here(&mut self, acts: &mut Vec<Act>) {
        self.leaving = None;
        self.stays_signed_in(acts);
    }

    fn stays_signed_in(&mut self, acts: &mut Vec<Act>) {
        if self.kept.owed == Some(Owed::SignOut) {
            self.keeps(|kept| kept.owed = None, acts);
        }
    }

    /// Whether a press now is a word of theirs: what was said has had the time to
    /// be read, and it is no key that is held down since.
    fn is_their_word(&mut self, now: Now) -> bool {
        let Some(held) = &mut self.leaving else {
            return true;
        };
        let is_same = held.is_same_press(now.steady);
        let passed = now.steady.saturating_sub(held.at);
        let is_up = held.page.is_none_or(|page| self.surface.has_up(page));
        let is_read = match held.is_seen {
            true => passed >= READS_MS,
            // It stands there, and this press has it before them. One that did not
            // come keeps nobody.
            false => !is_up && passed >= COMES_MS,
        };
        is_read && !is_same
    }

    /// What says so is before its person once its document has it and its window the
    /// keyboard. They read it from then, and a sign-out counts its while.
    pub(super) fn is_told(&mut self, now: Now, acts: &mut Vec<Act>) {
        let is_at_surface = self.surface.is_in_front();
        let Some(held) = self.leaving.as_mut().filter(|it| !it.is_seen) else {
            return;
        };
        if !is_at_surface || !held.page.is_none_or(|page| self.surface.has_up(page)) {
            return;
        }
        (held.is_seen, held.at) = (true, now.steady);
        if held.goes == Goes::OnceSeen {
            held.goes = Goes::At(now.wall + ANSWERS_MS);
            let shown = self.says_when(now);
            self.surfaced(shown, now, acts);
        }
    }

    /// The document of the surface is about to have what waits for it. What a page
    /// says of the time is so from the first then, where its person is there.
    pub(super) fn is_about_to_tell(&mut self, now: Now) {
        let waits = |it: &Held| it.goes == Goes::OnceSeen && !it.is_seen;
        if self.surface.is_in_front() && self.leaving.as_ref().is_some_and(waits) {
            let shown = self.says_when(now);
            debug_assert!(shown.is_empty(), "no document has it yet");
        }
    }

    /// Has the page of a sign-out say that it goes a while from now.
    fn says_when(&mut self, now: Now) -> Vec<system::Act> {
        let Some(page) = self.leaving.and_then(|it| it.page) else {
            return Vec::new();
        };
        let says = self.asks_how(true, now);
        self.surface.replace_page(page, says, now.steady)
    }

    /// Whether they close the window of the surface by a press now.
    pub(super) fn may_close(&mut self, now: Now) -> bool {
        let is_on_a_page = self.leaving.is_some_and(|it| it.page.is_some());
        !is_on_a_page || self.is_their_word(now)
    }

    /// They closed the window of the page that says so, by `acts`. That is no
    /// word that they stay, and the page may have shown them nothing: they were
    /// told, and the next press goes. Somebody is there, so nothing goes by
    /// itself.
    pub(super) fn closes_by_window(&mut self, done: &[system::Act], now: Now, acts: &mut Vec<Act>) {
        let closes = |page| {
            let is_it = |act: &system::Act| matches!(act, system::Act::Closed { number } if *number == page);
            done.iter().any(is_it)
        };
        if let Some(held) = &mut self.leaving
            && held.page.is_some_and(closes)
        {
            (held.page, held.goes, held.is_seen) = (None, Goes::Never, true);
            (held.at, held.pressed) = (now.steady, now.steady);
            self.stays_signed_in(acts);
        }
    }

    /// Their document says what comes to `done`. Whoever goes on with the form
    /// beside which a sign-out was said is there, and stays.
    pub(super) fn goes_on_beside(&mut self, done: &[system::Act], acts: &mut Vec<Act>) {
        let is_beside = |it: &Held| it.page.is_none() && it.goes != Goes::Never;
        if self.leaving.as_ref().is_some_and(is_beside) && done.iter().any(is_theirs) {
            self.stays_here(acts);
        }
    }

    /// The page `number` is closed: they stay.
    pub(super) fn stays_by(&mut self, number: u64, acts: &mut Vec<Act>) {
        if self.leaving.is_some_and(|it| it.page == Some(number)) {
            self.stays_here(acts);
        }
    }

    /// When a sign-out that nobody answers goes by itself.
    pub(super) fn leaves_at(&self) -> Option<Wall> {
        match self.leaving.as_ref()?.goes {
            Goes::At(at) => Some(at),
            Goes::Never | Goes::OnceSeen => None,
        }
    }

    /// It goes by itself once it is time.
    pub(super) fn leaves_unanswered(&mut self, now: Now, acts: &mut Vec<Act>) {
        if self.leaves_at().is_some_and(|at| now.wall >= at) {
            self.leaves(Leaves::SignOut, now, acts);
        }
    }

    fn asks_to_leave(&mut self, by: Leaves, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        if !self.holds_back(by, now, &mut acts) {
            self.leaves(by, now, &mut acts);
        }
        self.tell(&mut acts);
        acts
    }

    /// They leave, whatever is not sent.
    pub(super) fn leaves(&mut self, by: Leaves, now: Now, acts: &mut Vec<Act>) {
        if let Some(page) = self.leaving.take().and_then(|it| it.page) {
            self.close_page(page, crate::bridge::FormEnd::Done, now, acts);
        }
        match by {
            Leaves::Ends(Leaving::Quit) => {
                acts.extend(self.signs_no_more(now));
                acts.push(Act::Quit { failed: false });
            }
            Leaves::SignOut => acts.extend(self.sign_out(now)),
            Leaves::Ends(Leaving::Newer) => {
                acts.extend(self.signs_no_more(now));
                acts.push(Act::GiveWay);
            }
        }
    }

    /// Whether they stay for now, and are told what for.
    fn holds_back(&mut self, by: Leaves, now: Now, acts: &mut Vec<Act>) -> bool {
        let is_typing = self.is_typing(by);
        let asks = by == Leaves::SignOut || self.is_unsent() || is_typing;
        if !asks || self.surface.is_unmade() {
            return false;
        }
        let stands = |it: &Held| it.page.is_some() || now.steady < it.at + STANDS_MS;
        let before = self.leaving;
        if before.is_some_and(|it| it.by == by && stands(&it)) {
            return !self.is_their_word(now);
        }
        // It is said where they see it.
        acts.extend(self.reopens(now));
        let (goes, says) = self.asks_of(by, now);
        let page = if let Some(page) = before.and_then(|it| it.page) {
            let shown = self.surface.replace_page(page, says, now.steady);
            self.surfaced(shown, now, acts);
            Some(page)
        } else if !is_typing && let Some((page, shown)) = self.surface.page_first(says, now.steady)
        {
            self.presented((page, super::Opened::Own), shown, now, acts);
            Some(page)
        } else {
            let said = self.surface.says(beside(by, is_typing, self.is_unsent()));
            self.surfaced(said.into_iter().collect(), now, acts);
            None
        };
        self.leaving = Some(Held {
            by,
            page,
            at: now.steady,
            pressed: now.steady,
            is_seen: false,
            goes,
        });
        if by == Leaves::SignOut {
            self.keeps(|kept| kept.owed = Some(Owed::SignOut), acts);
        }
        self.is_told(now, acts);
        true
    }
}

/// Why nothing was removed here: a key of theirs is here still.
fn not_removed(why: HolderError) -> GateRejection {
    let message = if why == HolderError::Locked {
        "This computer’s keyring is locked, so nothing was removed. Unlock it and try again."
    } else {
        "This app’s key couldn’t be deleted here, so nothing was removed. In your browser, \
         remove this computer from your account’s devices, then try again."
    };
    refused(Class::Unavailable, "key_not_deleted", message)
}

/// The same where that it is begun could not be written down.
fn not_begun() -> GateRejection {
    let message =
        "This computer’s disk may be full, so nothing was removed. Make room and try again.";
    refused(Class::Unavailable, "removal_not_written", message)
}

/// The same where a form or a card that is being signed stands, which give way to
/// nothing: with what they wrote in a thread and did not send, or without.
fn beside(by: Leaves, is_typing: bool, is_unsent: bool) -> GateRejection {
    let message = match by {
        Leaves::Ends(Leaving::Newer) if is_typing => {
            "A newer version of CYFR is installed, and what you typed here isn’t sent yet. \
             Open CYFR again to switch to it and discard this."
        }
        Leaves::Ends(Leaving::Quit) => {
            "You wrote something in a thread that isn’t sent yet. Quit once more, and it is lost."
        }
        Leaves::SignOut if is_unsent => {
            "You wrote something in a thread that isn’t sent yet. \
             Sign out once more, or leave this open for a minute, and it is lost."
        }
        Leaves::SignOut => {
            "Signing out ends what is open here. \
             Sign out once more, or leave this open for a minute."
        }
        Leaves::Ends(Leaving::Newer) => {
            "A newer version of CYFR is installed, and you have an unsent message in a thread. \
             Open CYFR again to switch to it and discard it."
        }
    };
    refused(Class::Conflict, "unsent", message)
}
