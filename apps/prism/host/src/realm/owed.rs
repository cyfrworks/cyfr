// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What is owed to whoever leaves, and what they are told of it.
//!
//! **The two never differ.** What is owed (`Owed`) is what the next start does before
//! anything else, so it is what the disk says, and not what the host was asked. Nobody
//! is told that something is done, or that it is called off, before the disk says so.
//! Nothing else changes what is owed, or begins or ends a removal.
//!
//! **A removal is on the disk before the key is touched,** so the next start ends one
//! that was cut off, and it is said to be done once nothing is there any more. Where
//! the key stays, or its person wrote something since, it is called off the same way:
//! first on the disk, and then on the page. Until one of the two is so the page stands,
//! no other word of theirs counts there, and nobody comes in.
//!
//! **Where the disk takes nothing, that is said,** and the next start goes by the more
//! careful of what was wanted and what is there: whoever asked to be out is out, and
//! nothing is removed (`Kept::aside`).
//!
//! **What can't be read isn't what isn't there.** Until the record reads the start
//! waits, with the link it came with: nothing is begun, no key is let go, and nothing is
//! written over what is there but that everything goes, as its person said. It is read
//! again after a while by itself, and as its person presses for it.

use std::collections::VecDeque;

use prima::{Class, GateRejection};

use super::adding::AGAIN_MS;
use super::leaving::Goes;
use super::{Act, Homes};
use crate::bridge::FormEnd;
use crate::kept::{Kept, Owed, There, Unread};
use crate::keys::HolderError;
use crate::outside::{Millis, Now, Steady};
use crate::refusals::refused;
use crate::signin::{Failure, Step};
use crate::system::page::Left;
use crate::wire::Text;

/// How long until what could not be read is read again first.
const READ_AGAIN_MS: Millis = 1_000;

/// What the disk has, and what waits for it to have something else.
#[derive(Default)]
pub(super) struct Owes {
    disk: There,
    /// The start that waits, while what the disk has can't be read.
    unread: Option<Unbegun>,
    /// What each write has it say that nobody was told of yet.
    handed: VecDeque<Kept>,
    waits: Option<Waits>,
}

/// A start that waits for what is kept to be read.
struct Unbegun {
    /// The link that it came with, or the last that came since.
    link: Option<Text>,
    /// When it is read again, and how long after that once more: a disk that fails for a
    /// moment is gone to soon.
    again: Steady,
    wait: Millis,
    /// The page on which its person pressed for that.
    asked_on: Option<u64>,
}

/// What comes once the write `by` is over.
struct Waits {
    by: u64,
    then: Then,
}

enum Then {
    /// Everything goes, as they said on this page.
    Removes(u64),
    Stays(Stays),
    /// It is said that they are signed out.
    IsOut,
    /// It is said that everything is gone. They were told by then that some of it is on
    /// the disk yet, or were not.
    IsGone {
        is_told: bool,
    },
}

impl Then {
    fn is_unsettled(&self) -> bool {
        matches!(self, Self::Removes(_) | Self::Stays(_))
    }
}

/// A removal is called off that they said on `page`.
struct Stays {
    page: u64,
    /// What they are told there then.
    why: Option<GateRejection>,
    /// Whether they wrote something since, and are asked again.
    is_asked_again: bool,
    /// Whether they were told that the disk has it still.
    stands: bool,
    /// Whether they signed out since, and are told so once it is called off.
    is_out: bool,
}

impl Owes {
    /// The process started, and found this.
    pub(super) fn begins(&mut self, kept: &Kept) {
        (self.disk, self.unread) = (There::is(kept.clone()), None);
    }

    /// Whether what the disk has can't be read.
    pub(super) fn is_unread(&self) -> bool {
        self.unread.is_some()
    }

    /// When it is read again.
    pub(super) fn reads_at(&self) -> Option<Steady> {
        self.unread.as_ref().map(|it| it.again)
    }

    /// Whether `kept` may be put in the place of what the disk has.
    pub(super) fn may_write(&self, kept: &Kept) -> bool {
        !self.is_unread() || kept.owed == Some(Owed::Removal)
    }

    pub(super) fn is_handed(&mut self, kept: &Kept) {
        self.handed.push_back(kept.clone());
    }

    /// The disk has this after the write that is the next to be told of. Answers whether
    /// that is what was to be written.
    pub(super) fn is_told(&mut self, there: There) -> bool {
        self.disk = there;
        let handed = self.handed.pop_front();
        let is_it = handed.is_none_or(|handed| self.disk.all(|it| *it == handed));
        if is_it {
            // What could not be read is there no more.
            self.unread = None;
        }
        is_it
    }

    /// Whether a removal is neither under way for certain nor called off.
    pub(super) fn is_unsettled(&self) -> bool {
        self.waits.as_ref().is_some_and(|it| it.then.is_unsettled())
    }

    /// The page of a removal that they heard nothing of yet.
    fn in_doubt(&self) -> Option<u64> {
        match self.waits.as_ref()?.then {
            Then::Removes(page)
            | Then::Stays(Stays {
                page,
                stands: false,
                ..
            }) => Some(page),
            Then::Stays(_) | Then::IsOut | Then::IsGone { .. } => None,
        }
    }

    /// Whether a start by what the disk has signs nobody in and takes nothing of theirs,
    /// whatever comes of the writes that are on their way.
    fn is_out(&self) -> bool {
        let is_out = |it: &Kept| it.lets_in().0.is_none() && it.owed != Some(Owed::Removal);
        self.disk.all(is_out) && self.handed.iter().all(is_out)
    }
}

impl Homes {
    /// The process started, and what is kept can't be read: it begins once that can be.
    pub(super) fn cannot_begin(&mut self, link: Option<&str>, now: Now) -> Vec<Act> {
        self.owes.unread = Some(Unbegun {
            link: link.map(|it| Text(it.to_owned())),
            again: now.steady + READ_AGAIN_MS,
            wait: READ_AGAIN_MS,
            asked_on: None,
        });
        self.step = Step::Failed(Failure::Unread);
        let mut acts = self.follow_lock(now);
        self.ask_to_sign_in(now, &mut acts);
        acts
    }

    /// Keeps `link` for the start that waits, if one does.
    pub(super) fn waits_with(&mut self, link: &str) -> bool {
        let unread = self.owes.unread.as_mut();
        unread
            .map(|it| it.link = Some(Text(link.to_owned())))
            .is_some()
    }

    /// Has what is kept read again, as it is time or its person pressed for it on that
    /// `page`.
    pub(super) fn reads_what_is_kept(&mut self, page: Option<u64>, now: Now, acts: &mut Vec<Act>) {
        if let Some(unread) = &mut self.owes.unread {
            unread.wait = (unread.wait * 2).min(AGAIN_MS);
            (unread.again, unread.asked_on) = (now.steady + unread.wait, page);
            acts.push(Act::Find);
        }
    }

    /// What the disk has now, for a start that waits for it.
    pub fn found(&mut self, kept: Result<Kept, Unread>, now: Now) -> Vec<Act> {
        // That everything goes is being written over it.
        if self.owes.is_unsettled() {
            return Vec::new();
        }
        let Some(unread) = &mut self.owes.unread else {
            return Vec::new();
        };
        let mut acts = Vec::new();
        if kept.is_ok() {
            let link = unread.link.take();
            let said = self.sign_in_page.take();
            self.step = Step::Start;
            // How the program goes on by itself they may have changed meanwhile.
            let (hushed, stays) = (self.kept.hushed, self.kept.stays);
            acts.extend(self.begin(kept, link.as_deref(), now));
            self.keeps(
                |kept| (kept.hushed, kept.stays) = (kept.hushed || hushed, stays.or(kept.stays)),
                &mut acts,
            );
            if let Some(page) = said {
                self.close_page(page, FormEnd::Done, now, &mut acts);
            }
        } else if let Some(page) = unread.asked_on.take() {
            self.says_on(page, still_unread(), now, &mut acts);
        }
        self.tell(&mut acts);
        acts
    }

    /// Whether the next start comes to what is kept now, whatever could not be written:
    /// whoever asked to be out is, by what was set aside for that too.
    pub(super) fn is_nothing_lost(&self) -> bool {
        let comes_to = self.kept.comes_to();
        self.owes.disk.all(|it| it.comes_to() == comes_to)
    }

    /// Whether the next start would still take what their browser brings back of a sign-in
    /// that was called off.
    pub(super) fn is_open_still(&self) -> bool {
        let (_, open) = self.kept.lets_in();
        let is_over = |it: &Kept| it.lets_in().1.is_some_and(|it| Some(it) != open);
        self.owes.disk.any(is_over)
    }

    /// Whether what stands before them waits for the disk. Until they hear of it, it
    /// stays, and no press of theirs counts there.
    pub(super) fn is_in_doubt(&self) -> bool {
        let page = self.owes.in_doubt();
        page.is_some_and(|page| self.surface.has_up(page))
    }

    /// They pressed to sign out, and are about to be asked how.
    pub(super) fn owes_sign_out(&mut self, acts: &mut Vec<Act>) {
        self.keeps(|kept| kept.owed = Some(Owed::SignOut), acts);
    }

    /// They are out, or said that they stay.
    pub(super) fn owes_no_sign_out(&mut self, acts: &mut Vec<Act>) {
        if self.kept.owed == Some(Owed::SignOut) {
            self.keeps(|kept| kept.owed = None, acts);
        }
    }

    /// Everything that is kept here goes, as they said on this page.
    pub(super) fn removes(&mut self, page: u64, acts: &mut Vec<Act>) {
        self.keeps(|kept| kept.owed = Some(Owed::Removal), acts);
        self.waits_to_hear(Then::Removes(page));
    }

    /// They wrote something since they had everything removed on a page, which said less:
    /// that is called off, and they are asked again. Answers whether there was one.
    pub(super) fn removes_no_more(&mut self, acts: &mut Vec<Act>) -> bool {
        let waits = self.owes.waits.take_if(|it| it.then.is_unsettled());
        let mut stays = match waits.map(|it| it.then) {
            Some(Then::Removes(page)) => Stays::on(page),
            Some(Then::Stays(stays)) => stays,
            _ => return false,
        };
        stays.is_asked_again = true;
        self.calls_off(stays, acts);
        true
    }

    /// They are signed out, which is said once the disk says so: mostly it did by the
    /// time that they were asked how.
    pub(super) fn says_they_are_out(&mut self) {
        self.left = self.owes.is_out().then_some(Left::SignedOut);
        if self.left.is_none() && !self.owes.is_unsettled() {
            self.waits_to_hear(Then::IsOut);
        }
    }

    /// The sign-in's page is there for whoever signed out. Where the disk may still have it
    /// that everything goes, they hear that there too: that they are out says nothing of it.
    pub(super) fn says_what_stands(&mut self) {
        let waits = self.owes.waits.as_mut().map(|it| &mut it.then);
        if let (Some(Then::Stays(stays)), Some(page)) = (waits, self.sign_in_page) {
            *stays = Stays::on(page);
            stays.is_out = true;
        }
    }

    /// Nothing is kept here of anybody, which is said once the disk says so.
    pub(super) fn empties(&mut self, acts: &mut Vec<Act>) {
        self.keeps(Kept::leave_all, acts);
        self.waits_to_hear(Then::IsGone { is_told: false });
    }

    /// Whoever goes on from the page that says how they left has read it.
    pub(super) fn says_no_more_how(&mut self) {
        self.left = None;
        if !self.owes.is_unsettled() {
            self.owes.waits = None;
        }
    }

    fn waits_to_hear(&mut self, then: Then) {
        let by = self.is_written_by();
        self.owes.waits = Some(Waits { by, then });
    }

    /// A removal is called off: on the disk first.
    fn calls_off(&mut self, stays: Stays, acts: &mut Vec<Act>) {
        // Whoever pressed to sign out did not say that they stay.
        let is_leaving = self.leaves_on(stays.page).is_some();
        let owed = is_leaving.then_some(Owed::SignOut);
        self.keeps(|kept| kept.owed = owed, acts);
        self.waits_to_hear(Then::Stays(stays));
    }

    /// The disk said what came of a write: what waited for that comes. Answers whether
    /// its person was told on a page what could not be written.
    pub(super) fn settles(&mut self, now: Now, acts: &mut Vec<Act>) -> bool {
        let is_over = |it: &mut Waits| it.by <= self.writes.1;
        let Some(Waits { then, .. }) = self.owes.waits.take_if(is_over) else {
            return false;
        };
        let is_removal = |it: &Kept| it.owed == Some(Owed::Removal);
        // Nothing is done for what the disk may have, nor called off.
        let (is_owed, may_be_owed) = (
            self.owes.disk.all(is_removal),
            self.owes.disk.any(is_removal),
        );
        let is_unkept = self.unkept.is_some();
        let is_said = match then {
            Then::Removes(page) if is_owed => {
                self.removes_all(page, now, acts);
                is_unkept
            }
            Then::Removes(page) => {
                let why = if may_be_owed && self.owes.is_unread() {
                    not_called_off(false)
                } else {
                    not_begun()
                };
                let why = Some(why);
                let stays = Stays {
                    why,
                    ..Stays::on(page)
                };
                if self.owes.is_unread() {
                    // What is there can't be read, so nothing is written over it to take
                    // that back.
                    (self.kept.owed, self.unkept) = (None, None);
                    self.says_called_off(stays, now, acts);
                } else {
                    self.calls_off(stays, acts);
                }
                is_unkept
            }
            Then::Stays(stays) if may_be_owed => {
                let says = not_called_off(is_owed);
                // Whoever closed the page it was said on hears of what they did since.
                let is_told = stays.stands && self.opened.contains_key(&stays.page);
                let stands = is_told || self.says_on(stays.page, says, now, acts);
                self.waits_to_hear(Then::Stays(Stays { stands, ..stays }));
                stands
            }
            Then::Stays(stays) => {
                self.says_called_off(stays, now, acts);
                is_unkept
            }
            Then::IsOut => {
                self.says_they_are_out();
                self.follow_step(now, acts);
                false
            }
            Then::IsGone { .. } if !is_unkept => {
                self.left = Some(Left::Removed);
                self.follow_step(now, acts);
                false
            }
            Then::IsGone { is_told } => {
                let page = self.sign_in_page.filter(|_| !is_told);
                let says = |page| self.says_on(page, not_gone(), now, acts);
                let is_told = is_told || page.is_some_and(says);
                self.waits_to_hear(Then::IsGone { is_told });
                is_told
            }
        };
        self.tell(acts);
        is_said
    }

    /// Says it on that page, and answers whether that is open yet.
    pub(super) fn says_on(
        &mut self,
        page: u64,
        why: GateRejection,
        now: Now,
        acts: &mut Vec<Act>,
    ) -> bool {
        let is_open = self.opened.contains_key(&page);
        let shown = self.surface.finish(page, why, now.steady);
        self.surfaced(shown, now, acts);
        is_open
    }

    /// The device's key goes first. Where it stays nothing else goes, and they are
    /// told. They are there then, and are signed out by nothing but their word.
    fn removes_all(&mut self, page: u64, now: Now, acts: &mut Vec<Act>) {
        if let Err(why) = self.sign_in.drops_key() {
            // Where what was kept could not be read, that it goes is written over it.
            let is_all_here = self.sign_in.account().is_some();
            let why = Some(not_removed(why, is_all_here));
            return self.calls_off(
                Stays {
                    why,
                    ..Stays::on(page)
                },
                acts,
            );
        }
        let done = self.sign_in.removed();
        acts.extend(self.signed_out(done, now));
    }

    /// Nothing is removed, by the disk's own word, and the page that they said it on
    /// says so.
    fn says_called_off(&mut self, stays: Stays, now: Now, acts: &mut Vec<Act>) {
        let page = stays.page;
        if stays.is_asked_again {
            self.asks_again(now, acts);
        } else if let Some(by) = self.leaves_on(page) {
            let says = self.asks_uncounted(by, now);
            self.goes(Goes::Never);
            self.surface.becomes(page, says);
        }
        if let Some(why) = stays.why {
            self.says_on(page, why, now, acts);
        }
        if stays.is_out {
            self.says_they_are_out();
        }
        // What waited meanwhile.
        self.tries_key_anew(now, acts);
        self.follow_step(now, acts);
    }

    /// Whoever presses on a page that a removal waits for hears again that it stands.
    pub(super) fn says_that_it_stands(&mut self, page: u64, now: Now, acts: &mut Vec<Act>) {
        let then = self.owes.waits.as_ref().map(|it| &it.then);
        if matches!(then, Some(Then::Stays(Stays { stands: true, .. }))) {
            let is_owed = self.owes.disk.all(|it| it.owed == Some(Owed::Removal));
            self.says_on(page, not_called_off(is_owed), now, acts);
        }
    }
}

impl Stays {
    fn on(page: u64) -> Self {
        Self {
            page,
            why: None,
            is_asked_again: false,
            stands: false,
            is_out: false,
        }
    }
}

/// Why nothing is begun yet, for whoever pressed for it.
fn still_unread() -> GateRejection {
    refused(
        Class::Unavailable,
        "still_unread",
        "It still can’t be read.",
    )
}

/// Why nothing was removed here, or not all where the rest is gone: a key of theirs is
/// here still.
fn not_removed(why: HolderError, is_all_here: bool) -> GateRejection {
    let reason = if is_all_here {
        "key_not_deleted"
    } else {
        "key_stays"
    };
    let message = match (why, is_all_here) {
        (HolderError::Locked, true) => {
            "This computer’s keyring is locked, so nothing was removed. Unlock it and try again."
        }
        (HolderError::Locked, false) => {
            "This computer’s keyring is locked, so this app’s key is still here. Unlock it \
             and try again."
        }
        (_, true) => {
            "This app’s key couldn’t be deleted here, so nothing was removed. To shut this \
             computer out all the same, remove it under Security in each of your CYFRs."
        }
        (_, false) => {
            "This app’s key couldn’t be deleted here. To shut this computer out all the \
             same, remove it under Security in each of your CYFRs."
        }
    };
    refused(Class::Unavailable, reason, message)
}

/// The same where that it is begun could not be written down.
fn not_begun() -> GateRejection {
    let message =
        "This computer’s disk may be full, so nothing was removed. Make room and try again.";
    refused(Class::Unavailable, "removal_not_written", message)
}

/// It was written down, and that it is called off could not be. Or it may have been, and
/// nobody can say (`is_certain`).
fn not_called_off(is_certain: bool) -> GateRejection {
    let (reason, message) = if is_certain {
        (
            "removal_stands",
            "Nothing was removed yet, but this computer’s disk may be full. Make room now, or \
             everything will be removed when this app starts again.",
        )
    } else {
        (
            "removal_may_stand",
            "Nothing was removed yet, but this computer’s disk may be full. Make room now: \
             everything may be removed when this app starts again.",
        )
    };
    refused(Class::Unavailable, reason, message)
}

/// The key is gone, and what else is kept here could not be taken off the disk yet.
fn not_gone() -> GateRejection {
    let message = "This app’s key was removed, but this computer’s disk may be full. \
         The rest will be removed once there’s room.";
    refused(Class::Unavailable, "removal_goes_on", message)
}
