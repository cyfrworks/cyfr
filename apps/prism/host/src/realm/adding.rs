// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a home comes to be here, how it stands with this device, and how it
//! goes.
//!
//! **What is kept is said whole.** The host holds the record of what the next
//! start finds, and after each change of it hands over all of it (`Act::Keep`).
//!
//! **The press that adds a home is the one that has its person's passkey asked**
//! for it, where the home has the device wait. Nobody presses twice.
//!
//! **Somebody whom this computer does not know gives a home first** (`comes_first`).
//! The device goes there by a key of nobody's, and what their passkey signs for that
//! home says who they are (`confirming`). Nothing is kept of it before.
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
//! **A private link is followed in two steps.** It names its home, by that one's
//! key. By which tunnel key this device comes there is `cyfr-dial`'s to say: so
//! that is asked first, with a key drawn for this home's tunnel, and from then
//! on the home is gone to as any, under the address the link gives it. One that
//! is here already keeps the key that it knows the device by, and has found
//! another way (`ways`).
//!
//! **A home is known by its own key once it has let the device in,** or from the
//! first where a link names it. Whoever answers in its place without that is
//! told nothing, and its person is told so.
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
use prima::device::wire::Admission;
use prima::device::{MAX_SAID_CHARS, shown_code};
use prima::digest::Digest;
use prima::identity::Identifier;
use prima::identity::grammar::Home;
use prima::link::{PeerKey, PlainLink, is_private_host};
use prima::net::is_this_computer;
use prima::words::titled;

use super::{Act, Calls, Enrolled, Homes, Offered, Unenrolled};
use crate::bridge::FormEnd;
use crate::by_link::{ByLink, TunnelKey, Unled};
use crate::channel::{Door, Known};
use crate::kept::{Client, Kept, KeptHome, There};
use crate::lock::DeviceState;
use crate::outside::{Millis, Now, Steady, Wall};
use crate::refusals::refused;
use crate::routes::{Places, Route};
use crate::signin::ATTEMPT_MS;
use crate::sync::{Older, State};
use crate::system::page::{Going, HomeRow, MAX_NAME_CHARS, Note, Notice, Page, Passkey};
use crate::way::{Astray, To, Way};
use crate::wire::Text;

/// A home that is gone to for the page of this number.
pub(super) struct Adding {
    page: u64,
    at: At,
    /// What the person gave, which may be theirs alone.
    given: Text,
    /// What the page says of the last try.
    told: Option<Note>,
    /// Whether it was given with an invitation.
    invited: bool,
    /// Whether its person had it before this.
    known: bool,
    /// It has answered for good, and is gone to no more.
    over: bool,
}

/// To what the page that asked goes.
enum Sent {
    /// A home that is here, by whichever way leads there.
    Row(Home),
    /// The home that is at the end of this way, which its person gave.
    Way(Route),
}

/// How far what was given has led.
enum At {
    /// By which tunnel key the link is gone by is asked, by this number.
    Asked {
        number: u64,
        link: PlainLink,
        key: TunnelKey,
        admission: Option<Admission>,
    },
    Home(Home),
}

impl Adding {
    fn is_of(&self, home: &Home) -> bool {
        self.home() == Some(home)
    }

    fn home(&self) -> Option<&Home> {
        match &self.at {
            At::Home(home) => Some(home),
            At::Asked { .. } => None,
        }
    }
}

fn is_invitation(admission: Option<&Admission>) -> bool {
    matches!(admission, Some(Admission::Invitation(_)))
}

/// How long a home that is known may leave its person without an answer
/// before they are told so.
pub(super) const QUIET_MS: Millis = 30_000;

/// A home that has not answered, and what is said of that after a while.
pub(super) struct Silence {
    /// Until when nothing is said.
    until: Steady,
    says: Note,
}

/// What a home is called before its person names it. The name that a home has
/// in its tunnel says nothing to anybody, and a host that is longer than a name
/// may be is called by its end, which says whose it is.
fn called(home: &Home) -> String {
    let host = home.host();
    let over = host.chars().count().saturating_sub(MAX_NAME_CHARS);
    if is_this_computer(host) {
        "This computer".to_owned()
    } else if is_private_host(host) {
        "CYFR".to_owned()
    } else if over > 0 {
        let end: String = host.chars().skip(over + 1).collect();
        format!("…{end}")
    } else {
        host.to_owned()
    }
}

/// How long until what could not be written, or read, is tried again.
pub(super) const AGAIN_MS: Millis = 30_000;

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

fn broken_link() -> prima::GateRejection {
    not_added(
        "broken_link",
        "Part of that link is missing. Copy it again, whole.",
    )
}

fn newer_link() -> prima::GateRejection {
    not_added(
        "newer_link",
        "This link is for a newer CYFR app. Update this one first.",
    )
}

impl Homes {
    /// Changes what the next start finds. Where it comes to let in somebody else by that,
    /// or nobody, and it can't be kept, they are told, whatever they were told of anything
    /// before.
    pub(super) fn keeps(&mut self, change: impl FnOnce(&mut Kept), acts: &mut Vec<Act>) {
        let before = self.kept.clone();
        change(&mut self.kept);
        if self.kept != before {
            self.is_unkept_told &= self.kept.lets_in() == before.lets_in();
            self.writes(acts);
        }
    }

    fn writes(&mut self, acts: &mut Vec<Act>) {
        if !self.owes.may_write(&self.kept) {
            return;
        }
        self.writes.0 += 1;
        self.owes.is_handed(&self.kept);
        acts.push(Act::Keep(Box::new(self.kept.clone())));
    }

    /// The write by which the next start finds what is kept now: one that is done,
    /// one that is on its way, or the next where the last could not be done.
    pub(super) fn is_written_by(&self) -> u64 {
        let (handed, told) = self.writes;
        handed + u64::from(handed == told && self.unkept.is_some())
    }

    /// Whether the next start finds what that `write` was to keep.
    pub(super) fn is_written(&self, write: u64) -> bool {
        self.unkept.is_none() && write <= self.writes.1
    }

    /// What is there after the last of it was to be kept. Where it could not be written
    /// its person is told, once and before they leave, and it is tried again.
    pub fn was_kept(&mut self, there: There, now: Now) -> Vec<Act> {
        let is_kept = self.owes.is_told(there);
        self.unkept = (!is_kept).then(|| now.steady + AGAIN_MS);
        self.writes.1 = self.writes.0.min(self.writes.1 + 1);
        let mut acts = Vec::new();
        if is_kept {
            acts.extend(self.says_what_it_has());
        }
        // What became of a removal is said where they pressed for it, and so it is of an
        // account that waits to be written down.
        let is_said = self.settles(now, &mut acts) || self.is_unkept_told;
        let is_said = self.is_making_written() || is_said;
        self.makes_what_is_written(now, &mut acts);
        let is_told = !is_said && !is_kept && !self.is_nothing_lost();
        if !is_kept && !is_told {
            return acts;
        }
        self.is_unkept_told = is_told;
        // One that they have not read yet is true no more, or this one says the same.
        let is_it = |page: &Page| matches!(page, Page::Notice(Notice::NotKept { .. }));
        let before = self.surface.page(is_it);
        let unread = before.filter(|page| !self.surface.has_up(*page));
        if let Some(page) = unread {
            self.close_page(page, FormEnd::Done, now, &mut acts);
        }
        if is_told && before == unread {
            let browser = self.is_open_still();
            acts.extend(self.says_first(Notice::NotKept { browser }, now));
        }
        acts
    }

    /// Has what could not be written tried again once it is time.
    pub(super) fn keeps_again(&mut self, now: Now, acts: &mut Vec<Act>) {
        if let Some(at) = self.unkept.as_mut().filter(|at| now.steady >= **at) {
            *at = now.steady + AGAIN_MS;
            self.writes(acts);
        }
    }

    /// The account of the app, whether or not its person is signed in.
    pub(super) fn account_id(&self) -> Option<Identifier> {
        self.sign_in.account().map(|it| it.identifier)
    }

    /// Whether `home` is kept here for that account.
    pub(super) fn has_kept(&self, home: &Home) -> bool {
        self.account_id().is_some_and(|it| self.kept.has(&it, home))
    }

    // ----- Somebody whom this computer does not know.

    /// Whether this computer knows nobody: it has no account, and no home of
    /// anybody's, which what can't be read does not say. Whoever is here may give a home
    /// before they say who they are, but while they have an account made.
    pub(super) fn may_come_first(&self) -> bool {
        let has_none = self.sign_in.account().is_none() && !self.kept.has_others();
        let is_known = !self.owes.is_unread() && self.keys.fault().is_none();
        has_none && is_known && self.making.is_none()
    }

    /// The page that asks for a home is there in the place of the sign-in's.
    pub(super) fn asks_for_a_home(&mut self, now: Now, acts: &mut Vec<Act>) {
        self.is_first = true;
        self.lists_homes(now, acts);
        if let Some(page) = self.sign_in_page.take() {
            self.close_page(page, FormEnd::Done, now, acts);
        }
    }

    /// That page is there anew. What was given before is still gone to for it.
    pub(super) fn asks_for_a_home_again(&mut self, now: Now, acts: &mut Vec<Act>) {
        self.lists_homes(now, acts);
        if let (Some(page), Some(adding)) = (self.switcher_page(), &mut self.adding) {
            adding.page = page;
        }
    }

    /// The device has a key to go there by, where nobody is signed in.
    fn comes_first(&mut self, now: Now) -> Result<(), prima::GateRejection> {
        let came = self.sign_in.comes_by_a_home(&*self.draw, now.wall);
        self.keys.follow(&self.sign_in);
        came.map_err(|_| {
            not_added(
                "no_key",
                "This computer couldn’t make a key for that. Try again.",
            )
        })
    }

    /// Whoever it was did not say who they are, and goes another way or none: what
    /// was begun for them is over, with the key that was made for it.
    pub(super) fn comes_first_no_more(&mut self, now: Now, acts: &mut Vec<Act>) {
        if !std::mem::take(&mut self.is_first) {
            return;
        }
        self.adding = None;
        self.leaves_homes(now, acts);
        self.leave(None, now, acts);
        self.sign_in.comes_no_more();
        self.keys.follow(&self.sign_in);
    }

    /// Every home is left, and none is here any more.
    pub(super) fn leaves_homes(&mut self, now: Now, acts: &mut Vec<Act>) {
        for home in self.origins() {
            self.leave_home(&home, now, acts);
        }
        self.homes.clear();
    }

    /// The ID of the device's key, for whoever it signs for now.
    pub(super) fn key(&self) -> Option<Digest> {
        self.keys.key().map(|key| key.kid())
    }

    /// The code of this device's key, by which a home lists it.
    pub(super) fn code(&self) -> String {
        self.key().as_ref().map(shown_code).unwrap_or_default()
    }

    /// The person is signed in, now or since before the program started.
    pub(super) fn comes_in(&mut self, now: Now, acts: &mut Vec<Act>) {
        if self.kept.unopened {
            self.arrives(now, acts);
        } else {
            self.come_back(now, acts);
        }
    }

    /// The app came to be of this account, and its person opened none of the
    /// homes yet that are kept here for it. The list says whose it is before
    /// anything else, and none is gone to before they open one (`switch`).
    fn arrives(&mut self, now: Now, acts: &mut Vec<Act>) {
        self.enrolls(&mut Vec::new());
        self.lists_homes(now, acts);
    }

    /// The homes that were kept for the account are here, each once and no more
    /// of them than there may be. `into` is told which.
    fn enrolls(&mut self, into: &mut Vec<Home>) {
        let Some(account) = self.account_id() else {
            return;
        };
        let key = self.key();
        let kept: Vec<_> = self.kept.homes_of(&account).cloned().collect();
        for it in kept {
            // One that knows the device by another key is said hello to.
            let known = it.known_by(key);
            let enrolled = self.enroll(it.home.clone(), it.places, &it.name, known);
            if enrolled.is_ok() {
                into.push(it.home);
            }
        }
    }

    /// The homes that are kept for the account are gone to, and the one its
    /// person was at last is shown. Where there is none the list asks for one.
    fn come_back(&mut self, now: Now, acts: &mut Vec<Act>) {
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
            None => self.lists_homes(now, acts),
        }
        // A link was pressed before its person was signed in.
        if self.offered.is_some() {
            self.lists_homes(now, acts);
        }
    }

    /// The person sent what they were given of a home, from the page of this
    /// number.
    pub(super) fn add(&mut self, page: u64, pasted: &str, now: Now, acts: &mut Vec<Act>) {
        if !self.is_signed_in() && !self.may_come_first() {
            return;
        }
        let account = self.account_id();
        self.offered = None;
        let given = Text(pasted.trim().to_owned());
        if let Some(adding) = &mut self.adding
            && (adding.page, &adding.given, adding.over) == (page, &given, false)
            && self.keys.is_unlocked()
        {
            // That home is gone to already: it is now, and is brought nothing
            // that it may have taken before.
            adding.told = None;
            if let Some(home) = adding.home().cloned() {
                acts.extend(self.at_the_door(&home, now, |channel, device| {
                    channel.wake(device, now.steady)
                }));
                self.presses_confirm(&home, false, now, acts);
            }
            return self.show_rows(now, acts);
        }
        let was_adding = self.ends_adding(now, acts);
        // What is sent of a row is the address that its home is here by, which
        // may be the name that its link gives it.
        let own = Home::parse(pasted).filter(|home| self.has_kept(home));
        let way = match own {
            Some(home) => Ok(Way {
                to: To::Address(home),
                admission: None,
            }),
            None => Way::parse(pasted),
        };
        let way = match way {
            Ok(way) if self.keys.is_unlocked() => match self.comes_first(now) {
                Ok(()) => Ok(way),
                Err(why_not) => {
                    let shown = self.surface.finish(page, why_not, now.steady);
                    return self.surfaced(shown, now, acts);
                }
            },
            way => way,
        };
        let why_not = match way {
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
            Ok(Way {
                to: To::Address(home),
                admission,
            }) => {
                // To the name that its link gives a home no address leads.
                let sent = if is_private_host(home.host()) {
                    Sent::Row(home)
                } else {
                    let is_told = false;
                    Sent::Way(Route::Address { home, is_told })
                };
                match self.goes_to((page, given), sent, admission, now, acts) {
                    Ok(()) => return,
                    Err(why) => why.rejection(),
                }
            }
            Ok(Way {
                to: To::Link(link),
                admission,
            }) => {
                self.last += 1;
                // By another key than the one it knows, the device would be a
                // new one there.
                let key = account.and_then(|it| self.kept.tunnel(&it, link.home_key()).cloned());
                let key = key.unwrap_or_else(|| TunnelKey::draw(&*self.draw));
                let number = self.last;
                acts.push(Act::Lead {
                    number,
                    link: link.clone(),
                    key: key.clone(),
                });
                let invited = is_invitation(admission.as_ref());
                self.adding = Some(Adding {
                    page,
                    at: At::Asked {
                        number,
                        link,
                        key,
                        admission,
                    },
                    given,
                    told: None,
                    invited,
                    known: false,
                    over: false,
                });
                return self.show_rows(now, acts);
            }
            Err(Astray::NoAddress) => not_added(
                "no_address",
                "That’s not a CYFR’s link. One looks like cyfr.example.com.",
            ),
            Err(Astray::Broken) => broken_link(),
            Err(Astray::Newer) => newer_link(),
        };
        // The page is of no home any more, and says why nothing came of this.
        if was_adding {
            self.show_rows(now, acts);
        }
        let shown = self.surface.finish(page, why_not, now.steady);
        self.surfaced(shown, now, acts);
    }

    /// A link to a home was pressed, in a browser or wherever it was sent. It is
    /// shown in the field that it would be pasted into, and its person sends it
    /// or not: whoever had them press it is trusted no more than what they type.
    pub(super) fn was_pressed(&mut self, link: &str, now: Now, acts: &mut Vec<Act>) {
        // While its person is in their browser nobody would see one take the
        // place of another. What they signed there for their first home, and are asked
        // about, is lost to none.
        let is_busy = self.sign_in.is_under_way() || self.is_first_asked();
        let is_seen = self.is_signed_in() || !is_busy;
        if !is_seen && self.offered.is_some() {
            return;
        }
        self.offered = Some(Offered {
            link: link.to_owned(),
            at: now.wall,
        });
        if !self.is_signed_in() && (is_busy || !self.may_come_first()) {
            // It is kept until they are, and the page that asks them to says so.
            return self.follow_step(now, acts);
        }
        self.lets_go_of_press(now, acts);
        // The page is not that of another home any more, whose person went on.
        if let Some(page) = self.switcher_page() {
            self.adds_no_more(page, now, acts);
        }
        if self.is_signed_in() {
            self.lists_homes(now, acts);
        } else {
            self.asks_for_a_home(now, acts);
        }
    }

    /// Goes to a home for the page that asked, by the way its person gave: to the
    /// one here to which that leads, or to a new one.
    fn goes_to(
        &mut self,
        (page, given): (u64, Text),
        sent: Sent,
        admission: Option<Admission>,
        now: Now,
        acts: &mut Vec<Act>,
    ) -> Result<(), Unenrolled> {
        let (home, way) = match sent {
            Sent::Row(home) => (home, None),
            Sent::Way(way) => {
                let here = self.led_to_by(&way);
                (here.unwrap_or_else(|| way.home()), Some(way))
            }
        };
        let known = self.has_kept(&home);
        let account = self.account_id();
        if account.is_some_and(|it| self.kept.is_in(&it, &home, self.key())) {
            if let Some(way) = way {
                self.finds(&home, way, now, acts);
            }
            self.close_page(page, FormEnd::Done, now, acts);
            self.switch(&home, now, acts);
            return Ok(());
        }
        // One that has not let the device in is asked anew, with what was given
        // now.
        self.leave_home(&home, now, acts);
        let (named, link) = match &way {
            Some(Route::Link(by)) => {
                let key = *by.link.home_key();
                (Some(Known { key, client: None }), Some(by.clone()))
            }
            Some(Route::Address { .. }) | None => (None, None),
        };
        match self.enroll(home.clone(), Places::by(link), &called(&home), named) {
            Ok(()) => {}
            Err(Unenrolled::Already) => {
                if let Some(way) = way.clone() {
                    self.finds(&home, way, now, acts);
                }
            }
            Err(why) => return Err(why),
        }
        if let Some(at) = self.at(&home) {
            let enrolled = &mut self.homes[at];
            enrolled.silence = None;
            enrolled.brought_by = way.clone().filter(|_| admission.is_some());
            match way {
                Some(way) => enrolled.routes.begins_by(way),
                None => enrolled.routes.begins_anew(),
            }
        }
        self.adding = Some(Adding {
            page,
            at: At::Home(home.clone()),
            given,
            told: None,
            invited: is_invitation(admission.as_ref()),
            known,
            over: false,
        });
        acts.extend(self.connect(&home, admission, now).unwrap_or_default());
        self.show_rows(now, acts);
        self.presses_confirm(&home, false, now, acts);
        Ok(())
    }

    /// By which tunnel key the link of this number is gone by, by the word of
    /// `cyfr-dial`.
    pub fn led(&mut self, number: u64, came: Result<PeerKey, Unled>, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        let is_its =
            |it: &mut Adding| matches!(it.at, At::Asked { number: of, .. } if of == number);
        let Some(adding) = self.adding.take_if(is_its) else {
            self.drew(number, came, &mut acts);
            return acts;
        };
        let At::Asked {
            link,
            key,
            admission,
            ..
        } = adding.at
        else {
            return acts;
        };
        let why_not = match came {
            Ok(own) => {
                let way = Route::Link(ByLink { link, key, own });
                let asked = (adding.page, adding.given);
                let gone = self.goes_to(asked, Sent::Way(way), admission, now, &mut acts);
                match gone {
                    Ok(()) => None,
                    Err(why) => Some(why.rejection()),
                }
            }
            Err(Unled::Newer) => Some(newer_link()),
            Err(Unled::Broken) => Some(broken_link()),
            Err(Unled::Relay) => Some(not_added(
                "link_relay",
                "This app can’t follow that link. Ask an administrator of that CYFR for another.",
            )),
            Err(Unled::NotStarted) => Some(not_added(
                "link_not_opened",
                "This app couldn’t open that link. Press Add again. If it still can’t, install the app again.",
            )),
        };
        if let Some(why_not) = why_not {
            // The page is of no link any more, and says why nothing came of it.
            self.show_rows(now, &mut acts);
            let shown = self.surface.finish(adding.page, why_not, now.steady);
            self.surfaced(shown, now, &mut acts);
        }
        self.tell(&mut acts);
        acts
    }

    /// Keeps a home of this account as it stands here, with `change`.
    pub(super) fn keeps_home(
        &mut self,
        home: &Home,
        change: impl FnOnce(&mut KeptHome),
        acts: &mut Vec<Act>,
    ) {
        let (Some(account), Some(at)) = (self.account_id(), self.at(home)) else {
            return;
        };
        let Enrolled {
            name,
            routes,
            channel,
            ..
        } = &self.homes[at];
        let before = self.kept.homes_of(&account).find(|it| it.home == *home);
        let mut kept = KeptHome {
            account,
            home: home.clone(),
            places: routes.places.clone(),
            home_key: channel.key().copied(),
            name: name.clone(),
            client: before.and_then(|it| it.client.clone()),
        };
        change(&mut kept);
        self.keeps(|it| it.put(kept), acts);
    }

    /// What somebody gave who is not signed in, as they say that they are new.
    pub(super) fn given_first(&self) -> Option<Text> {
        self.adding.as_ref().map(|it| it.given.clone())
    }

    /// Nothing is being added any more, and a home that was gone to for that, and
    /// has said nothing of this device yet, goes too. It goes first: as long as it
    /// is the one that is added, no page lists it as a home that came of that.
    /// Whether anything was being added.
    fn ends_adding(&mut self, now: Now, acts: &mut Vec<Act>) -> bool {
        if let Some(home) = self.adding.as_ref().and_then(Adding::home).cloned() {
            self.forgets(&home, now, acts);
        }
        self.adding.take().is_some()
    }

    /// The page of this number is gone, and what was being added for it.
    pub(super) fn adds_no_more(&mut self, page: u64, now: Now, acts: &mut Vec<Act>) {
        if self.adding.as_ref().is_some_and(|it| it.page == page) {
            self.ends_adding(now, acts);
        }
    }

    /// The person lets go of the home that the page of this number goes to, or
    /// of adding one. The page stands, and is of no home any more. What they were
    /// asked for it, or signed, is over with that, whether or not the home is theirs
    /// already: it hears nothing of it.
    pub(super) fn stops_adding(&mut self, page: u64, now: Now, acts: &mut Vec<Act>) {
        self.offered = None;
        self.adds = false;
        let adding = self.adding.as_ref().filter(|it| it.page == page);
        if let Some(at) = adding.and_then(Adding::home).and_then(|it| self.at(it)) {
            self.waits_for_nothing(at);
        }
        self.adds_no_more(page, now, acts);
        self.show_rows(now, acts);
    }

    /// Lets go of a home that is not kept.
    fn forgets(&mut self, home: &Home, now: Now, acts: &mut Vec<Act>) {
        if self.has_kept(home) {
            return;
        }
        self.leave_home(home, now, acts);
        self.homes.retain(|it| it.home != *home);
    }

    /// What came of coming to a home that had not let this device in, or to
    /// any that nobody vouches for.
    pub(super) fn came(&mut self, home: &Home, door: Door, now: Now, acts: &mut Vec<Act>) {
        let Some(at) = self.at(home) else {
            return;
        };
        let (note, lasts) = match door {
            Door::Admitted(client) => {
                (self.homes[at].note, self.homes[at].silence) = (None, None);
                self.waits_for_nothing(at);
                let client = self.key().map(|key| Client { id: client, key });
                let adding = self.adding.take_if(|it| it.is_of(home));
                let twin = self.twin_of(home);
                if let Some(twin) = &twin {
                    self.joins(home, twin, now, acts);
                } else {
                    self.keeps_home(home, |it| it.client = client, acts);
                }
                let home = twin.as_ref().unwrap_or(home);
                // One that comes in by itself is shown where its person is at none
                // and does nothing else with the list.
                let is_first = self.goes_to_show().is_none();
                let is_idle = is_first && self.offered.is_none() && self.adding.is_none();
                let idle = || self.switcher_page().filter(|_| is_idle);
                if let Some(page) = adding.map(|it| it.page).or_else(idle) {
                    self.close_page(page, FormEnd::Done, now, acts);
                    self.switch(home, now, acts);
                } else {
                    self.show_rows(now, acts);
                }
                if self.goes_to_show() == Some(home) {
                    self.calls_for_what_came(Calls::LetIn, acts);
                }
                return;
            }
            // The page that went to it stands, and waits with it.
            Door::Waits(says) => {
                let (says, code) = (said(&says), self.code());
                // What its person's passkey came to is so until they press again.
                let (passkey, removed) = match &self.homes[at].note {
                    Some(Note::Waits {
                        passkey, removed, ..
                    }) => (passkey.clone(), *removed),
                    _ => (self.passkey_waits_at(at), false),
                };
                let key = self.key();
                let note = Note::Waits {
                    says,
                    code,
                    removed,
                    passkey,
                };
                (self.homes[at].note, self.homes[at].silence) = (Some(note.clone()), None);
                if let Some(adding) = self.adding.as_mut().filter(|it| it.is_of(home)) {
                    adding.told = Some(note);
                }
                self.keeps_home(home, |it| it.lets_out(key), acts);
                // The line may have been lost since they pressed.
                self.asks_what_they_sign(home, now, acts);
                return self.show_rows(now, acts);
            }
            Door::NotConfirmed(message) => {
                let says = said(&message);
                self.waits_for_nothing(at);
                return self.passkey_came_to(home, Some(Passkey::Refused { says }), now, acts);
            }
            Door::Unreached => (self.unreached(at), false),
            Door::Unrelayed => (Note::Unrelayed {}, false),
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
            Door::Another => (Note::Another {}, false),
            Door::TooOld(Older::Home) => (Note::HomeOlder {}, false),
            Door::TooOld(Older::Host | Older::Unknown) => (Note::AppOlder {}, false),
            Door::NoHome => (Note::NoHome {}, true),
            Door::OtherDirectory => (Note::OtherDirectory {}, true),
            Door::Unusable => (Note::Unusable {}, true),
            Door::Refused { message, .. } => {
                let (says, code) = (said(&message), self.code());
                (Note::Refused { says, code }, true)
            }
        };
        if lasts {
            self.waits_for_nothing(at);
        }
        // Since when it has not answered, where that is what this says.
        let is_quiet = note.is_no_answer() && {
            self.goes_silent(at, note.clone(), now);
            !self.is_silent(at, now)
        };
        let enrolled = &mut self.homes[at];
        // What keeps the two apart until somebody does something about it is
        // told once where its person is at that home.
        let parts = matches!(
            note,
            Note::Another {} | Note::AppOlder {} | Note::HomeOlder {}
        );
        let is_told_of = parts && enrolled.note.as_ref() != Some(&note);
        // That it does not answer is on its row only after a while.
        enrolled.note = note.clone().after(enrolled.note.take(), !is_quiet);
        if !note.is_no_answer() {
            enrolled.silence = None;
        }
        // What it calls the device goes only where it says so.
        if lasts && self.has_kept(home) {
            let key = self.key();
            self.keeps_home(home, |it| it.lets_out(key), acts);
        }
        if let Some(adding) = self.adding.as_mut().filter(|it| it.is_of(home)) {
            // Of an address that is new it is said at once: it may be mistyped.
            adding.told = note.after(adding.told.take(), !is_quiet || !adding.known);
            adding.over = lasts;
            if lasts {
                self.forgets(home, now, acts);
            }
        }
        if is_told_of {
            self.tells_of(home, now, acts);
        } else {
            self.show_rows(now, acts);
        }
    }

    /// Nobody answers at the home at `at`. One that has no address but by its link,
    /// and has not let in this device's key, may answer and not know this device:
    /// nobody new hears anything there.
    fn unreached(&self, at: usize) -> Note {
        let it = &self.homes[at];
        let is_stranger = self.account_id().is_some_and(|account| {
            self.kept.has(&account, &it.home) && !self.kept.is_in(&account, &it.home, self.key())
        });
        if is_stranger && is_private_host(it.routes.shown().host()) {
            Note::Unplaced {}
        } else {
            Note::Unreached {}
        }
    }

    /// The home at `at` has not answered, which is said as `says` after a while.
    fn goes_silent(&mut self, at: usize, says: Note, now: Now) {
        let silence = self.homes[at].silence.get_or_insert_with(|| Silence {
            until: now.steady + QUIET_MS,
            says: Note::Unreached {},
        });
        silence.says = says;
    }

    /// Whether it is time to say that the home at `at` does not answer.
    fn is_silent(&self, at: usize, now: Now) -> bool {
        let silence = self.homes[at].silence.as_ref();
        silence.is_some_and(|it| now.steady >= it.until)
    }

    /// A home that is known and has not answered for a while is said not to:
    /// on its row, and on the page that goes to it. One that is there again
    /// is said so of no more.
    pub(super) fn tells_silence(&mut self, now: Now) {
        for at in 0..self.homes.len() {
            match self.state_of(at) {
                State::Live => {
                    let enrolled = &mut self.homes[at];
                    enrolled.silence = None;
                    enrolled.note.take_if(|it| it.is_no_answer());
                }
                State::Lost if self.homes[at].silence.is_none() => {
                    self.goes_silent(at, self.unreached(at), now);
                }
                State::Lost
                | State::Locked
                | State::KeyLocked
                | State::Mismatch
                | State::SignedOut => {}
            }
        }
        for at in 0..self.homes.len() {
            if !self.is_silent(at, now) {
                continue;
            }
            let enrolled = &mut self.homes[at];
            let Some(Silence { says: note, .. }) = &enrolled.silence else {
                continue;
            };
            if enrolled.note.is_none() {
                enrolled.note = Some(note.clone());
            }
            let goes_there = |it: &&mut Adding| it.is_of(&enrolled.home) && !it.over;
            if let Some(adding) = self.adding.as_mut().filter(goes_there)
                && adding.told.is_none()
            {
                adding.told = Some(note.clone());
            }
        }
    }

    /// When the next home that is known is said not to answer.
    pub(super) fn silence_is_due(&self) -> Option<Steady> {
        let adding = self.adding.as_ref().filter(|it| it.told.is_none());
        let until = |it: &Enrolled| {
            let waits = it.note.is_none() || adding.is_some_and(|adding| adding.is_of(&it.home));
            it.silence.as_ref().filter(|_| waits).map(|it| it.until)
        };
        self.homes.iter().filter_map(until).min()
    }

    /// The device is locked: no home is waited for, and of none it is said
    /// that it does not answer.
    pub(super) fn waits_for_none(&mut self) {
        for it in &mut self.homes {
            it.silence = None;
            it.note.take_if(|it| it.is_no_answer());
        }
    }

    /// What the passkey of a home's person came to, which waits for that.
    pub(super) fn passkey_came_to(
        &mut self,
        home: &Home,
        came: Option<Passkey>,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        if self.at(home).is_some() {
            self.passkey_is(home, came.as_ref());
            self.show_rows(now, acts);
        }
    }

    /// The same, where the list is shown anew for something else.
    pub(super) fn passkey_is(&mut self, home: &Home, came: Option<&Passkey>) {
        let note = self.at(home).and_then(|at| self.homes[at].note.as_mut());
        let adding = self.adding.as_mut().filter(|it| it.is_of(home));
        let told = adding.and_then(|it| it.told.as_mut());
        for note in note.into_iter().chain(told) {
            if let Note::Waits { passkey, .. } = note {
                *passkey = came.cloned();
            }
        }
    }

    /// Whether its person had removed this device at `home`, which that says with what
    /// it has them sign: its row and its page say so from then on.
    pub(super) fn is_removed_at(&mut self, home: &Home, is: bool) {
        let note = self.at(home).and_then(|at| self.homes[at].note.as_mut());
        let adding = self.adding.as_mut().filter(|it| it.is_of(home));
        let told = adding.and_then(|it| it.told.as_mut());
        for note in note.into_iter().chain(told) {
            if let Note::Waits { removed, .. } = note {
                *removed = is;
            }
        }
    }

    /// The homes that are the person's: not one that is gone to for the first
    /// time, which has said nothing of this device yet.
    pub(super) fn listed(&self) -> impl Iterator<Item = (usize, &super::Enrolled)> {
        let adding = self.adding.as_ref().and_then(Adding::home);
        let is_new = move |home: &Home| adding == Some(home) && !self.has_kept(home);
        let homes = self.homes.iter().enumerate();
        homes.filter(move |(_, it)| !is_new(&it.home))
    }

    /// The home lets this device in no more.
    pub(super) fn ended_by(&mut self, home: &Home, now: Now, acts: &mut Vec<Act>) {
        if let Some(at) = self.at(home).filter(|_| self.sign_in.account().is_some()) {
            let key = self.key();
            self.homes[at].note = Some(Note::Ended { code: self.code() });
            self.keeps_home(home, |it| it.lets_out(key), acts);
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
            origin: it.is_told_at().as_str().to_owned(),
            by_link: is_private_host(it.is_told_at().host()),
            state: (!self.kept.unopened).then(|| self.state_of(at)),
            note: it.note.clone().or_else(|| {
                let is_given_up = self.is_given_up(&it.home);
                is_given_up.then_some(Note::Stopped {})
            }),
            waiting: self.surface.waiting(&it.home),
            is_new: self.is_new_beside(it),
            shown: self.shown() == Some(&it.home),
        };
        let account = self.sign_in.account().filter(|_| self.is_signed_in());
        let going = |it: &Adding| {
            let at = it.home().and_then(|home| self.at(home));
            let enrolled = at.map(|at| &self.homes[at]);
            let waits = matches!(it.told, Some(Note::Waits { .. }));
            let origin = enrolled.filter(|_| waits).map(|it| it.is_told_at());
            let origin = origin.filter(|at| it.home() != Some(at));
            Box::new(Going {
                home: it.home().map(|home| home.as_str().to_owned()),
                name: enrolled
                    .map(|it| it.name.clone())
                    .or_else(|| it.home().map(called)),
                by_link: (origin.as_ref().or(it.home()))
                    .is_none_or(|it| is_private_host(it.host())),
                origin: origin.map(|it| it.as_str().to_owned()),
                invited: it.invited,
                note: it.told.clone(),
            })
        };
        // Who signs for their first home, or is asked about that, has that one's page.
        let offered = (self.offered.as_ref()).filter(|_| !self.is_first_asked());
        Page::Homes {
            homes: self.listed().map(row).collect(),
            account: account.map(Into::into),
            first: self.is_first,
            adds: self.adds,
            adding: self.adding.as_ref().map(going),
            offered: offered.map(|it| it.link.clone()),
            passkey: self.sign_in.has_passkeys(),
            confirms: self.lets_in(),
            computer: self.would_add(),
            elsewhere: self.is_asked_where(),
            named: self.is_named,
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

    /// When a link that waits for its person to be signed in is let go, by the
    /// wall: it waits as long as a sign-in lasts. One that stands in the field that it
    /// goes into waits for nothing.
    pub(super) fn offer_ends_at(&self) -> Option<Wall> {
        let is_shown = self.is_signed_in() || self.is_first;
        let waits = self.offered.as_ref().filter(|_| !is_shown);
        waits.map(|it| it.at + ATTEMPT_MS)
    }

    pub(super) fn offer_is_over(&mut self, now: Now, acts: &mut Vec<Act>) {
        if self.offer_ends_at().is_some_and(|at| now.wall >= at) {
            self.offered = None;
            self.follow_step(now, acts);
        }
    }

    /// The list follows how each home stands, where it is open: it is shown
    /// anew as a row of it comes to say something else.
    pub(super) fn follow_rows(&mut self, now: Now, acts: &mut Vec<Act>) {
        self.tells_silence(now);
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
        if let Some(account) = self.account_id() {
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
        if let Some(account) = self.account_id() {
            self.keeps(|kept| kept.remove(&account, home), &mut acts);
        }
        self.adding.take_if(|it| it.is_of(home));
        self.leave_home(home, now, &mut acts);
        let is_before_them = self.goes_to_show() == Some(home);
        self.homes.retain(|it| it.home != *home);
        if is_before_them {
            let next = self.listed().next().map(|(_, it)| it.home.clone());
            self.keeps(|kept| kept.shown.clone_from(&next), &mut acts);
            self.leave(next, now, &mut acts);
        }
        self.show_rows(now, &mut acts);
        self.tell(&mut acts);
        if self.listed().next().is_none() {
            // There is no application to add one from.
            self.lists_homes(now, &mut acts);
        }
        acts
    }
}
