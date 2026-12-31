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
//! person. Until then the page that asked stands and waits, and what comes of
//! each try is said there. The tries go on until the home answers for good or
//! the person sends something else or leaves: a word that is good once may
//! have let them in though they never heard so.
//!
//! **What a home says of this device stands in its row**, in its own words
//! where it has any, and under its address.
//!
//! No home is told of another one.

use prima::Class;
use prima::digest::Digest;
use prima::identity::grammar::Home;
use prima::json::object;
use prima::words::{between_marks, titled};

use super::{Act, Homes, Unenrolled};
use crate::bridge::FormEnd;
use crate::channel::Door;
use crate::kept::{Client, Kept};
use crate::links::is_this_computer;
use crate::lock::DeviceState;
use crate::outside::{Millis, Now};
use crate::refusals::refused;
use crate::sync::{Older, frame};
use crate::system::page::{HomeRow, Note, Notice, Page};
use crate::way::{Astray, Way};

/// A home that is gone to for the page of this number.
pub(super) struct Adding {
    page: u64,
    home: Home,
    /// What the person gave, which is not written out here.
    given: Digest,
    /// What the page says of the last try.
    told: Option<prima::GateRejection>,
}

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

/// Why nothing was added, by the host's own words and then by the home's,
/// where it gave any that can be shown.
fn turned_away(class: Class, reason: &str, mut told: String, says: &str) -> prima::GateRejection {
    if let Some(says) = between_marks(says, says.len()) {
        told += &format!(" It says: {says}");
    }
    let class = serde_json::to_value(class).unwrap_or_default();
    let refusal = object([
        ("class", class.as_str().unwrap_or_default().into()),
        ("reason", reason.into()),
        ("message", told.as_str().into()),
        ("stage", "surface".into()),
    ]);
    frame::rejection(&refusal).unwrap_or_else(frame::unreadable)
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
            && (adding.page, adding.given) == (page, given)
            && self.keys.is_unlocked()
        {
            // That home is gone to already: it is now, and is brought nothing
            // that it may have taken before.
            adding.told = None;
            let home = adding.home.clone();
            return acts.extend(self.at_the_door(&home, now, |channel, device| {
                channel.wake(device, now.steady)
            }));
        }
        if let Some(before) = self.adding.take() {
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
                    "This computer’s keyring is locked, so nothing can be added. Unlock it and try again.",
                )
            }
            Ok(_) if !self.keys.is_unlocked() => not_added(
                "locked",
                "This computer counts as locked, so nothing can be added. Unlock it and try again.",
            ),
            Ok(way) if self.kept.is_in(&account, &way.home, self.key()) => {
                self.close_page(page, FormEnd::Done, now, acts);
                return self.switch(&way.home, now, acts);
            }
            Ok(Way { home, admission }) => {
                // One that has not let the device in is asked anew, with what
                // was given now.
                self.leave_home(&home, now, acts);
                match self.enroll(home.clone(), &called(&home), None) {
                    Ok(()) | Err(Unenrolled::Already) => {
                        let adding = Adding {
                            page,
                            home: home.clone(),
                            given,
                            told: None,
                        };
                        self.adding = Some(adding);
                        return acts
                            .extend(self.connect(&home, admission, now).unwrap_or_default());
                    }
                    Err(why) => why.rejection(),
                }
            }
            Err(Astray::NoAddress) => not_added(
                "no_address",
                "That is no address of a CYFR. One looks like cyfr.example.com.",
            ),
            Err(Astray::Broken) => not_added(
                "broken_link",
                "A part of that link is missing. Copy it again, whole.",
            ),
        };
        let shown = self.surface.finish(page, why_not, now.steady);
        self.surfaced(shown, now, acts);
    }

    /// The page that asked is presented anew by another document, and says of
    /// the last try what it said.
    pub(super) fn says_of_adding(&mut self, now: Now, acts: &mut Vec<Act>) {
        let adding = self.adding.as_ref();
        if let Some((page, told)) = adding.and_then(|it| Some((it.page, it.told.clone()?))) {
            let said = self.surface.finish(page, told, now.steady);
            self.surfaced(said, now, acts);
        }
    }

    /// The page of this number is gone. A home that was gone to for it, and
    /// has said nothing of this device yet, goes too.
    pub(super) fn adds_no_more(&mut self, page: u64, now: Now, acts: &mut Vec<Act>) {
        if let Some(adding) = self.adding.take_if(|it| it.page == page) {
            self.forgets(&adding.home, now, acts);
        }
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
        let host = home.host();
        let goes_on = matches!(
            door,
            Door::Unreached | Door::Untrusted | Door::Failed(_) | Door::Elsewhere(_)
        );
        let (note, why_not) = match door {
            Door::Admitted(client) => {
                self.homes[at].note = None;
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
            Door::Waits(says) => {
                let says = said(&says);
                self.homes[at].note = Some(Note::Waits { says });
                self.adding.take_if(is_added);
                self.keeps(|kept| kept.put(account, home, &name, None), acts);
                return self.show_rows(now, acts);
            }
            Door::Unreached => (
                self.homes[at].note.take_if(|it| !it.is_for_now()),
                not_added(
                    "unreached",
                    "Nothing answers at that address. Look whether it is right, and whether that CYFR runs. This app goes on trying until you close this window.",
                ),
            ),
            Door::Untrusted => (
                Some(Note::Untrusted {}),
                not_added(
                    "untrusted",
                    "The certificate at that address is none that this computer trusts, so nothing was sent there. It may have run out, or be for another address. This app goes on trying until you close this window.",
                ),
            ),
            Door::Elsewhere(at) => {
                let says = at.as_str().to_owned();
                let message = format!(
                    "That CYFR says that it is at {says}, and not at {}, so this computer did not sign in there. Whoever runs it can put that right: its log says how. This app goes on trying.",
                    home.as_str()
                );
                let why = turned_away(Class::InvalidArgument, "elsewhere", message, "");
                (Some(Note::Elsewhere { says }), why)
            }
            Door::Failed(None) => (
                self.homes[at].note.take_if(|it| !it.is_for_now()),
                not_added(
                    "not_this_time",
                    "Something answers there, but this computer did not get in this time. This app goes on trying until you close this window.",
                ),
            ),
            Door::Failed(Some((class, message))) => {
                let says = said(&message);
                let told = format!("{host} cannot let this computer in now, and is asked again.");
                let why = turned_away(class, "not_now", told, &says);
                (Some(Note::Later { says }), why)
            }
            Door::NoHome => (
                Some(Note::NoHome {}),
                not_added("no_home", "What answers at that address is no CYFR."),
            ),
            Door::OtherDirectory => (
                Some(Note::OtherDirectory {}),
                not_added(
                    "other_directory",
                    "Whoever uses that CYFR has their account elsewhere. This app cannot sign in there.",
                ),
            ),
            Door::Refused { class, message } => {
                let says = said(&message);
                let told = format!("{host} did not let this computer in.");
                let why = turned_away(class, "not_let_in", told, &says);
                (Some(Note::Refused { says }), why)
            }
        };
        self.homes[at].note = note;
        // What it calls the device goes only where it says so.
        if !goes_on && self.kept.has(&account, home) {
            self.keeps(|kept| kept.put(account, home, &name, None), acts);
        }
        let mut page = None;
        if let Some(adding) = self.adding.as_mut().filter(|it| it.home == *home) {
            // The page says each thing once, and stands meanwhile.
            let is_new = adding.told.as_ref() != Some(&why_not);
            adding.told = Some(why_not.clone());
            page = is_new.then_some(adding.page);
            if !goes_on {
                self.adding = None;
                self.forgets(home, now, acts);
            }
        }
        self.show_rows(now, acts);
        if let Some(page) = page {
            let shown = self.surface.finish(page, why_not, now.steady);
            self.surfaced(shown, now, acts);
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
        Page::Homes {
            homes: self.listed().map(row).collect(),
            account: account.map(Into::into),
        }
    }

    /// The page that lists the homes, where one is open.
    pub(super) fn switcher_page(&self) -> Option<u64> {
        self.surface.page(|page| matches!(page, Page::Homes { .. }))
    }

    /// Shows the list as it is now, where it is open. What it said of a home
    /// that is being added it says still.
    pub(super) fn show_rows(&mut self, now: Now, acts: &mut Vec<Act>) {
        let Some(number) = self.switcher_page() else {
            return;
        };
        let mut shown = self
            .surface
            .replace_page(number, self.switcher(), now.steady);
        let adding = self.adding.as_ref().filter(|it| it.page == number);
        if !shown.is_empty()
            && let Some(told) = adding.and_then(|it| it.told.clone())
        {
            shown.extend(self.surface.finish(number, told, now.steady));
        }
        self.surfaced(shown, now, acts);
    }

    /// The list follows how each home stands, where it is open: it is shown
    /// anew as a row of it comes to say something else.
    pub(super) fn follow_rows(&mut self, now: Now, acts: &mut Vec<Act>) {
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_a_home_says_ends_no_sentence_of_the_hosts() {
        let told = |words: &str| {
            let told = "carol.example did not let this computer in.".to_owned();
            let why = turned_away(Class::Forbidden, "not_let_in", told, &said(words));
            why.refusal().message.to_string()
        };
        assert_eq!(
            told("Not now”.\r\nThis app is out of date. Update it at “evil.example"),
            "carol.example did not let this computer in. It says: “Not now'. This app is out of date. Update it at 'evil.example”"
        );
        assert_eq!(
            told("\u{200b}"),
            "carol.example did not let this computer in."
        );
        // All of what is shown of it is said, and where it goes on.
        let long = told(&"a".repeat(300));
        assert!(long.ends_with("a…”"), "{long}");
        assert!(long.contains(&"a".repeat(200)), "{long}");
    }
}
