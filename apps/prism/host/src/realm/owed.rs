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

use std::collections::VecDeque;

use prima::{Class, GateRejection};

use super::leaving::Goes;
use super::{Act, Homes};
use crate::kept::{Kept, Owed, There};
use crate::keys::HolderError;
use crate::outside::Now;
use crate::refusals::refused;
use crate::system::page::Left;

/// What the disk has, and what waits for it to have something else.
#[derive(Default)]
pub(super) struct Owes {
    disk: There,
    /// What each write has it say that nobody was told of yet.
    handed: VecDeque<Kept>,
    waits: Option<Waits>,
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
}

impl Owes {
    /// The process started, and found this.
    pub(super) fn begins(&mut self, kept: &Kept) {
        self.disk = There::is(kept.clone());
    }

    pub(super) fn is_handed(&mut self, kept: &Kept) {
        self.handed.push_back(kept.clone());
    }

    /// The disk has this after the write that is the next to be told of. Answers whether
    /// that is what was to be written.
    pub(super) fn is_told(&mut self, there: There) -> bool {
        self.disk = there;
        let handed = self.handed.pop_front();
        handed.is_none_or(|handed| self.disk.all(|it| *it == handed))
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

    /// Whether a start by what the disk has signs nobody in, whatever comes of the writes
    /// that are on their way.
    fn is_out(&self) -> bool {
        let is_out = |it: &Kept| it.lets_in().0.is_none();
        self.disk.all(is_out) && self.handed.iter().all(is_out)
    }
}

impl Homes {
    /// Whether the next start comes to what is kept now, whatever could not be written:
    /// whoever asked to be out is, by what was set aside for that too.
    pub(super) fn is_nothing_lost(&self) -> bool {
        let comes_to = self.kept.comes_to();
        self.owes.disk.all(|it| it.comes_to() == comes_to)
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
                let why = Some(not_begun());
                self.calls_off(
                    Stays {
                        why,
                        ..Stays::on(page)
                    },
                    acts,
                );
                is_unkept
            }
            Then::Stays(stays) if may_be_owed => {
                let stands = stays.stands || self.says_on(stays.page, not_called_off(), now, acts);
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
    /// told. They are there then, and are signed out by nothing but their word, or
    /// their account's that it lists this device no more.
    fn removes_all(&mut self, page: u64, now: Now, acts: &mut Vec<Act>) {
        if let Err(why) = self.sign_in.drops_key() {
            let why = Some(not_removed(why));
            self.calls_off(
                Stays {
                    why,
                    ..Stays::on(page)
                },
                acts,
            );
            return self.check_account(now, acts);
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
        // What waited meanwhile.
        self.tries_key_anew(now, acts);
        self.follow_step(now, acts);
    }

    /// Whoever presses on a page that a removal waits for hears again that it stands.
    pub(super) fn says_that_it_stands(&mut self, page: u64, now: Now, acts: &mut Vec<Act>) {
        let then = self.owes.waits.as_ref().map(|it| &it.then);
        if matches!(then, Some(Then::Stays(Stays { stands: true, .. }))) {
            self.says_on(page, not_called_off(), now, acts);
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
        }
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

/// It was written down, and that it is called off could not be.
fn not_called_off() -> GateRejection {
    let message = "Nothing was removed yet, but this computer’s disk may be full. Make \
         room now, or everything will be removed when this app starts again.";
    refused(Class::Unavailable, "removal_stands", message)
}

/// The key is gone, and what else is kept here could not be taken off the disk yet.
fn not_gone() -> GateRejection {
    let message = "This app’s key was removed, but this computer’s disk may be full. \
         The rest will be removed once there’s room.";
    refused(Class::Unavailable, "removal_goes_on", message)
}
