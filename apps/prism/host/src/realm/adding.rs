// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a home comes to be here, how it stands with this device, and how it
//! goes.
//!
//! **What is kept is said whole.** The host holds the record of what the next
//! start finds, and after each change of it hands over all of it (`Act::Keep`).
//!
//! **A home is here once it knows this device.** What a person pasted is gone
//! to, and is kept only as the home lets the device in, or has it wait for its
//! person. Until then the page that asked is that home's: it names it, says
//! what came of the last try, and stands while the home has the device wait.
//! The tries go on until the home answers for good or the person sends
//! something else, lets go of it or leaves: a word that is good once may have
//! let them in though they never heard so. Once it lets the device in, it is
//! shown, with no press of theirs.
//!
//! **What a home says of this device stands in its row**, in its own words
//! where it has any, and under its address.
//!
//! **A home that is known is given a while.** That it does not answer is said
//! only once it has not for `QUIET_MS`, on its row and on a page that goes to
//! it. Of an address that is new it is said at once, since it may be mistyped.
//!
//! No home is told of another one.

use prima::Class;
use prima::digest::Digest;
use prima::identity::grammar::Home;
use prima::words::titled;

use super::{Act, Homes, Unenrolled};
use crate::bridge::FormEnd;
use crate::channel::Door;
use crate::kept::{Client, Kept};
use crate::links::is_this_computer;
use crate::lock::DeviceState;
use crate::outside::{Millis, Now};
use crate::refusals::refused;
use crate::sync::{Older, State};
use crate::system::page::{Going, HomeRow, Note, Notice, Page};
use crate::way::{Astray, Way};

/// A home that is gone to for the page of this number.
pub(super) struct Adding {
    page: u64,
    home: Home,
    /// What the person gave, which is not written out here.
    given: Digest,
    /// What the page says of the last try.
    told: Option<Note>,
    /// Whether its person had it before this.
    known: bool,
    /// It has answered for good, and is gone to no more.
    over: bool,
}

/// How long a home that is known may leave its person without an answer
/// before they are told so.
pub(super) const QUIET_MS: Millis = 30_000;

/// What a home is called before its person names it.
fn called(home: &Home) -> String {
    if is_this_computer(home.host()) {
        "This computer".to_owned()
    } else {
        home.host().to_owned()
    }
}

/// How long until what could not be written is tried again.
const KEEP_AGAIN_MS: Millis = 30_000;

/// The most characters of a home's own words that are shown.
const MAX_SAID_CHARS: usize = 200;

/// What a home says, as it is shown beside the host's own words: on one line,
/// without what nobody sees, and no longer than is read at a glance. Nothing
/// where nothing of it is left.
fn said(words: &str) -> String {
    let words = titled(words).unwrap_or_default();
    match words.char_indices().nth(MAX_SAID_CHARS) {
        Some((end, _)) => format!("{}…", &words[..end]),
        None => words,
    }
}

/// Why nothing was added, where the host says it itself.
fn not_added(reason: &'static str, message: &'static str) -> prima::GateRejection {
    refused(Class::InvalidArgument, reason, message)
}

impl Homes {
    /// Changes what the next start finds.
    pub(super) fn keeps(&mut self, change: impl FnOnce(&mut Kept), acts: &mut Vec<Act>) {
        let before = self.kept.clone();
        change(&mut self.kept);
        if self.kept != before {
            acts.push(Act::Keep(Box::new(self.kept.clone())));
        }
    }

    /// Whether what was last to be kept could be written. Where it could not
    /// its person is told, once and before they leave, and it is tried again.
    pub fn was_kept(&mut self, is_kept: bool, now: Now) -> Vec<Act> {
        let is_known = self.unkept.is_some();
        self.unkept = (!is_kept).then(|| now.steady + KEEP_AGAIN_MS);
        if is_kept || is_known {
            return Vec::new();
        }
        self.says_first(Notice::NotKept, now)
    }

    /// Has what could not be written tried again once it is time.
    pub(super) fn keeps_again(&mut self, now: Now, acts: &mut Vec<Act>) {
        if let Some(at) = self.unkept.as_mut().filter(|at| now.steady >= **at) {
            *at = now.steady + KEEP_AGAIN_MS;
            acts.push(Act::Keep(Box::new(self.kept.clone())));
        }
    }

    /// The ID of the device's key, for a person who is signed in.
    fn key(&self) -> Option<Digest> {
        self.keys.key().map(|key| key.kid())
    }

    /// The person signed in to an account that this app was not of. The list
    /// says whose it is before anything else, and no home that is kept here of
    /// that account is gone to before its person opens one (`switch`).
    pub(super) fn arrives(&mut self, now: Now, acts: &mut Vec<Act>) {
        self.enrolls(&mut Vec::new());
        self.unopened = !self.homes.is_empty();
        acts.extend(self.open_switcher(now));
    }

    /// The homes that were kept for the account are here, each once and no more
    /// of them than there may be. `into` is told which.
    fn enrolls(&mut self, into: &mut Vec<Home>) {
        let Some(account) = self.sign_in.account().map(|it| it.identifier) else {
            return;
        };
        let key = self.key();
        let kept: Vec<_> = self.kept.homes_of(&account).cloned().collect();
        for it in kept {
            // One that knows the device by another key is said hello to.
            let client = it.client_by(key).cloned();
            if self.enroll(it.home.clone(), &it.name, client).is_ok() {
                into.push(it.home);
            }
        }
    }

    /// The person is signed in to the account this app is of: the homes that
    /// were kept for it are gone to, and the one they were at last is shown.
    pub(super) fn come_back(&mut self, now: Now, acts: &mut Vec<Act>) {
        let mut here = Vec::new();
        self.enrolls(&mut here);
        for home in here {
            acts.extend(self.connect(&home, None, now).unwrap_or_default());
        }
        let last = self.kept.shown.clone().filter(|it| self.at(it).is_some());
        let first = self.homes.first().map(|it| it.home.clone());
        match last.or(first) {
            Some(home) => self.switch(&home, now, acts),
            // There is no application to add one from.
            None => acts.extend(self.open_switcher(now)),
        }
    }

    /// The person sent what they were given of a home, from the page of this
    /// number.
    pub(super) fn add(&mut self, page: u64, pasted: &str, now: Now, acts: &mut Vec<Act>) {
        let Some(account) = self.sign_in.account().map(|it| it.identifier) else {
            return;
        };
        let given = Digest::of(pasted.trim().as_bytes());
        if let Some(adding) = &mut self.adding
            && (adding.page, adding.given, adding.over) == (page, given, false)
            && self.keys.is_unlocked()
        {
            // That home is gone to already: it is now, and is brought nothing
            // that it may have taken before.
            adding.told = None;
            let home = adding.home.clone();
            acts.extend(self.at_the_door(&home, now, |channel, device| {
                channel.wake(device, now.steady)
            }));
            return self.show_rows(now, acts);
        }
        let before = self.adding.take();
        if let Some(before) = &before {
            self.forgets(&before.home, now, acts);
        }
        let why_not = match Way::parse(pasted) {
            // Of a computer that is open nobody is told to unlock it. The
            // press that adds asks for the keyring itself: with no CYFR yet
            // there is no row to ask from.
            Ok(_) if self.keys.state() == DeviceState::KeyLocked => {
                self.keys.asks_to_open();
                not_added(
                    "key_locked",
                    "Your keyring is locked. Unlock it, then press Add again.",
                )
            }
            Ok(_) if !self.keys.is_unlocked() => not_added(
                "locked",
                "This computer is locked. Unlock it, then press Add again.",
            ),
            Ok(way) if self.kept.is_in(&account, &way.home, self.key()) => {
                self.close_page(page, FormEnd::Done, now, acts);
                return self.switch(&way.home, now, acts);
            }
            Ok(Way { home, admission }) => {
                let known = self.kept.has(&account, &home);
                // One that has not let the device in is asked anew, with what
                // was given now.
                self.leave_home(&home, now, acts);
                match self.enroll(home.clone(), &called(&home), None) {
                    Ok(()) | Err(Unenrolled::Already) => {
                        if let Some(at) = self.at(&home) {
                            self.homes[at].unanswered = None;
                        }
                        self.adding = Some(Adding {
                            page,
                            home: home.clone(),
                            given,
                            told: None,
                            known,
                            over: false,
                        });
                        acts.extend(self.connect(&home, admission, now).unwrap_or_default());
                        return self.show_rows(now, acts);
                    }
                    Err(why) => why.rejection(),
                }
            }
            Err(Astray::NoAddress) => not_added(
                "no_address",
                "That’s not a CYFR’s link. One looks like cyfr.example.com.",
            ),
            Err(Astray::Broken) => not_added(
                "broken_link",
                "Part of that link is missing. Copy it again, whole.",
            ),
        };
        // The page is of no home any more, and says why nothing came of this.
        if before.is_some() {
            self.show_rows(now, acts);
        }
        let shown = self.surface.finish(page, why_not, now.steady);
        self.surfaced(shown, now, acts);
    }

    /// The page of this number is gone. A home that was gone to for it, and
    /// has said nothing of this device yet, goes too.
    pub(super) fn adds_no_more(&mut self, page: u64, now: Now, acts: &mut Vec<Act>) {
        if let Some(adding) = self.adding.take_if(|it| it.page == page) {
            self.forgets(&adding.home, now, acts);
        }
    }

    /// The person lets go of the home that the page of this number goes to.
    /// The page stands, and is of no home any more.
    pub(super) fn stops_adding(&mut self, page: u64, now: Now, acts: &mut Vec<Act>) {
        self.adds_no_more(page, now, acts);
        self.show_rows(now, acts);
    }

    /// Lets go of a home that is not kept.
    fn forgets(&mut self, home: &Home, now: Now, acts: &mut Vec<Act>) {
        let account = self.sign_in.account().map(|it| it.identifier);
        if account.is_some_and(|it| self.kept.has(&it, home)) {
            return;
        }
        self.leave_home(home, now, acts);
        self.homes.retain(|it| it.home != *home);
    }

    /// What came of coming to a home that had not let this device in, or to
    /// any that nobody vouches for.
    pub(super) fn came(&mut self, home: &Home, door: Door, now: Now, acts: &mut Vec<Act>) {
        let (Some(account), Some(at)) = (
            self.sign_in.account().map(|it| it.identifier),
            self.at(home),
        ) else {
            return;
        };
        let name = self.homes[at].name.clone();
        let is_added = |it: &mut Adding| it.home == *home;
        let (note, lasts) = match door {
            Door::Admitted(client) => {
                (self.homes[at].note, self.homes[at].unanswered) = (None, None);
                let client = self.key().map(|key| Client { id: client, key });
                self.keeps(|kept| kept.put(account, home, &name, client), acts);
                let is_first = self.shown().is_none();
                if let Some(adding) = self.adding.take_if(is_added) {
                    self.close_page(adding.page, FormEnd::Done, now, acts);
                    self.switch(home, now, acts);
                } else if is_first && let Some(page) = self.switcher_page() {
                    self.close_page(page, FormEnd::Done, now, acts);
                    self.switch(home, now, acts);
                } else {
                    self.show_rows(now, acts);
                }
                return;
            }
            // The page that went to it stands, and waits with it.
            Door::Waits(says) => {
                let note = Note::Waits { says: said(&says) };
                (self.homes[at].note, self.homes[at].unanswered) = (Some(note.clone()), None);
                if let Some(adding) = self.adding.as_mut().filter(|it| it.home == *home) {
                    adding.told = Some(note);
                }
                self.keeps(|kept| kept.put(account, home, &name, None), acts);
                return self.show_rows(now, acts);
            }
            Door::Unreached => (Note::Unreached {}, false),
            Door::Failed(None) => (Note::NotThisTime {}, false),
            Door::Untrusted => (Note::Untrusted {}, false),
            Door::Failed(Some((_, message))) => {
                let says = said(&message);
                (Note::Later { says }, false)
            }
            Door::Elsewhere(at) => {
                let says = at.as_str().to_owned();
                (Note::Elsewhere { says }, false)
            }
            Door::NoHome => (Note::NoHome {}, true),
            Door::OtherDirectory => (Note::OtherDirectory {}, true),
            Door::Refused { message, .. } => {
                let says = said(&message);
                (Note::Refused { says }, true)
            }
        };
        let enrolled = &mut self.homes[at];
        // Since when it has not answered, where that is what this says.
        let is_quiet = note.is_no_answer() && {
            let until = enrolled.unanswered.as_ref().map(|it| it.0);
            let until = until.unwrap_or(now.steady + QUIET_MS);
            enrolled.unanswered = Some((until, note.clone()));
            now.steady < until
        };
        if note.is_no_answer() {
            // What it said for good stands, and what it said for now is over.
            // That it does not answer is on its row only after a while.
            let stands = |it: &Note| !it.is_for_now() || (it.is_no_answer() && !is_quiet);
            let stood = enrolled.note.take().filter(stands);
            enrolled.note = match stood {
                Some(said) if !said.is_for_now() => Some(said),
                Some(_) => Some(note.clone()),
                None => (!is_quiet).then(|| note.clone()),
            };
        } else {
            (enrolled.note, enrolled.unanswered) = (Some(note.clone()), None);
        }
        // What it calls the device goes only where it says so.
        if lasts && self.kept.has(&account, home) {
            self.keeps(|kept| kept.put(account, home, &name, None), acts);
        }
        if let Some(adding) = self.adding.as_mut().filter(|it| it.home == *home) {
            // Of an address that is new it is said at once: it may be mistyped.
            adding.told = (!is_quiet || !adding.known).then_some(note);
            adding.over = lasts;
            if lasts {
                self.forgets(home, now, acts);
            }
        }
        self.show_rows(now, acts);
    }

    /// A home that is known and has not answered for a while is said not to:
    /// on its row, and on the page that goes to it. One that is there again
    /// is said so of no more.
    pub(super) fn tells_unanswered(&mut self, now: Now) {
        for at in 0..self.homes.len() {
            let state = self.state_of(at);
            let enrolled = &mut self.homes[at];
            match state {
                State::Live => {
                    enrolled.unanswered = None;
                    enrolled.note.take_if(|it| it.is_no_answer());
                }
                State::Lost if enrolled.unanswered.is_none() => {
                    enrolled.unanswered = Some((now.steady + QUIET_MS, Note::Unreached {}));
                }
                State::Lost
                | State::Locked
                | State::KeyLocked
                | State::Mismatch
                | State::SignedOut => {}
            }
            let Some((until, note)) = &enrolled.unanswered else {
                continue;
            };
            if now.steady < *until {
                continue;
            }
            if enrolled.note.is_none() {
                enrolled.note = Some(note.clone());
            }
            let goes_there = |it: &&mut Adding| it.home == enrolled.home && !it.over;
            if let Some(adding) = self.adding.as_mut().filter(goes_there)
                && adding.told.is_none()
            {
                adding.told = Some(note.clone());
            }
        }
    }

    /// When the next home that is known is said not to answer.
    pub(super) fn unanswered_is_due(&self) -> Option<crate::outside::Steady> {
        let adding = self.adding.as_ref().filter(|it| it.told.is_none());
        let waits = |it: &&super::Enrolled| {
            it.note.is_none() || adding.is_some_and(|adding| adding.home == it.home)
        };
        let homes = self.homes.iter().filter(waits);
        homes.filter_map(|it| Some(it.unanswered.as_ref()?.0)).min()
    }

    /// The device is locked: no home is waited for, and of none it is said
    /// that it does not answer.
    pub(super) fn waits_for_none(&mut self) {
        for it in &mut self.homes {
            it.unanswered = None;
            it.note.take_if(|it| it.is_no_answer());
        }
    }

    /// The homes that are the person's: not one that is gone to for the first
    /// time, which has said nothing of this device yet.
    fn listed(&self) -> impl Iterator<Item = (usize, &super::Enrolled)> {
        let account = self.sign_in.account().map(|it| it.identifier);
        let adding = self.adding.as_ref().map(|it| &it.home);
        let is_new = move |home: &Home| {
            let is_kept = account.is_some_and(|it| self.kept.has(&it, home));
            adding == Some(home) && !is_kept
        };
        let homes = self.homes.iter().enumerate();
        homes.filter(move |(_, it)| !is_new(&it.home))
    }

    /// The home lets this device in no more.
    pub(super) fn ended_by(&mut self, home: &Home, now: Now, acts: &mut Vec<Act>) {
        let account = self.sign_in.account().map(|it| it.identifier);
        if let (Some(account), Some(at)) = (account, self.at(home)) {
            let name = self.homes[at].name.clone();
            self.homes[at].note = Some(Note::Ended {});
            self.keeps(|kept| kept.put(account, home, &name, None), acts);
        }
        self.tells_of(home, now, acts);
    }

    /// The home and this app are on different catalogs.
    pub(super) fn mismatched(&mut self, home: &Home, older: Older, now: Now, acts: &mut Vec<Act>) {
        let note = Some(match older {
            Older::Host => Note::AppOlder {},
            Older::Home => Note::HomeOlder {},
            Older::Unknown => Note::Unlike {},
        });
        // It is found again at each connection, and told once.
        if let Some(at) = self.at(home)
            && self.homes[at].note != note
        {
            self.homes[at].note = note;
            self.tells_of(home, now, acts);
        }
    }

    /// Something is so of a home that its person has to know: the list says
    /// it, and is opened for the one that is before them.
    fn tells_of(&mut self, home: &Home, now: Now, acts: &mut Vec<Act>) {
        if self.shown() == Some(home) && self.switcher_page().is_none() {
            acts.extend(self.open_switcher(now));
        } else {
            self.show_rows(now, acts);
        }
    }

    pub(crate) fn switcher(&self) -> Page {
        let row = |(at, it): (usize, &super::Enrolled)| HomeRow {
            home: it.home.as_str().to_owned(),
            name: it.name.clone(),
            origin: it.home.as_str().to_owned(),
            state: (!self.unopened).then(|| self.state_of(at)),
            note: it.note.clone().or_else(|| {
                let is_given_up = self.is_given_up(&it.home);
                is_given_up.then_some(Note::Stopped {})
            }),
            waiting: self.surface.waiting(&it.home),
            shown: self.shown() == Some(&it.home),
        };
        let account = self.sign_in.account().filter(|_| self.is_signed_in());
        let going = |it: &Adding| Going {
            home: it.home.as_str().to_owned(),
            name: self
                .at(&it.home)
                .map_or_else(|| called(&it.home), |at| self.homes[at].name.clone()),
            note: it.told.clone(),
        };
        Page::Homes {
            homes: self.listed().map(row).collect(),
            account: account.map(Into::into),
            adding: self.adding.as_ref().map(going),
        }
    }

    /// The page that lists the homes, where one is open.
    pub(super) fn switcher_page(&self) -> Option<u64> {
        self.surface.page(|page| matches!(page, Page::Homes { .. }))
    }

    /// Shows the list as it is now, where it is open, with the home that is
    /// gone to from it.
    pub(super) fn show_rows(&mut self, now: Now, acts: &mut Vec<Act>) {
        let Some(number) = self.switcher_page() else {
            return;
        };
        let shown = self
            .surface
            .replace_page(number, self.switcher(), now.steady);
        self.surfaced(shown, now, acts);
    }

    /// The list follows how each home stands, where it is open: it is shown
    /// anew as a row of it comes to say something else.
    pub(super) fn follow_rows(&mut self, now: Now, acts: &mut Vec<Act>) {
        self.tells_unanswered(now);
        let rows = self.switcher();
        if self.surface.page(|page| *page == rows).is_none() {
            self.show_rows(now, acts);
        }
    }

    pub fn rename(&mut self, home: &Home, name: &str, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        if let Some(at) = self.at(home) {
            name.clone_into(&mut self.homes[at].name);
        }
        if let Some(account) = self.sign_in.account().map(|it| it.identifier) {
            self.keeps(|kept| kept.rename(&account, home, name), &mut acts);
        }
        self.show_rows(now, &mut acts);
        self.tell(&mut acts);
        acts
    }

    /// Removes a home, and everything the host has of it. The realm that
    /// shows it ends, and another home is shown where there is one. The home
    /// goes on listing this device: only its person takes it off there.
    pub fn remove(&mut self, home: &Home, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        if let Some(account) = self.sign_in.account().map(|it| it.identifier) {
            self.keeps(|kept| kept.remove(&account, home), &mut acts);
        }
        self.leave_home(home, now, &mut acts);
        let shown = self.shown() == Some(home);
        self.homes.retain(|it| it.home != *home);
        if shown {
            let next = self.listed().next().map(|(_, it)| it.home.clone());
            self.keeps(|kept| kept.shown.clone_from(&next), &mut acts);
            self.leave(next, now, &mut acts);
        }
        self.show_rows(now, &mut acts);
        self.tell(&mut acts);
        if self.listed().next().is_none() {
            // There is no application to add one from.
            acts.extend(self.open_switcher(now));
        }
        acts
    }
}
