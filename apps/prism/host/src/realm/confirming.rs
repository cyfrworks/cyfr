// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a person lets this device in at a home that has it wait, by a passkey of
//! theirs: on their account's page, or in the system's own window where that
//! gives this app the passkeys of that page (`passkeys`).
//!
//! **A home waits for one thing at a time (`Waits`), and its page says for which.**
//! Each ends by what it waits for, as its time is over, and as its home is left,
//! begun with anew, lets the device in by itself or shuts its door for good. So it does
//! as its person cancels that, whoever they are and however far it is: no home hears
//! anything of it then, and what a page hands over later is for nothing. A request's
//! time is over by whichever clock is first. Beside that:
//!
//! | It waits for | for | what ends it too |
//! |---|---|---|
//! | `Pressed`: what the home has them sign | half a minute | whatever else they are at on that page, sent or not; a link to a home that comes; the page's own end; a lock, or sleep |
//! | `Asked`: the system's window | the request's time | that is closed, or the page that it stands over goes (`asking.rs`); the browser, where they go on there or its page is open still and hands it over |
//! | `Elsewhere`: that they say where their passkey is, which the system has none of | the request's time | whichever way they go; the page's own end |
//! | `Opened`: the account's page | the request's time | no browser opened, or its window was closed; the system's window, where they press for that |
//! | `Signed`: the log of the account it names | the request's time | |
//! | `Seen`: that its person adds this computer | the request's time | the page's own end |
//! | `Brought`: what the home says to it | the request's time | |
//!
//! **Nothing is opened but by a press, and by the last one alone.** A home may
//! take its time to say what its person is to sign. So one home is `Pressed` for
//! at a time, and what any other says to sign is let fall. A press on a home that
//! waits already asks it nothing anew, since that would end what it asked before:
//! the same request is taken to where they pressed for.
//!
//! **What comes back is held to what was asked, and to the account's log, before
//! any home hears of it.** The page lets its person pick any passkey, and a link may
//! come from anywhere. So the host keeps the request itself and reads the log of the
//! account that the answer names: it brings a home nothing but what a passkey of this
//! app's account signed for that one's own request. The home finds all of it again by
//! itself. A page that is still open may hand over what came before, or was called
//! off, which is passed over. Anything else is told of as a sign-in that nobody asked
//! for is.
//!
//! **Of somebody whom this computer does not know it says who they are** too. They
//! are signed in by it, and the device's key is theirs. What came through a browser
//! for them waits for their word first, under whose it is and for which home: another
//! user of this computer may have had a passkey of their own sign what was asked here.

use prima::digest::Digest;
use prima::identity::grammar::Home;
use prima::identity::sign_in::{LIFETIME_MS, PasskeyAnswer, Purpose, Request, fragment};
use prima::identity::{Identifier, State};
use prima::link::is_private_host;

use super::asking::Window;
use super::{Act, Enrolled, Homes};
use crate::links::{AttemptId, Return};
use crate::outside::{Millis, Now, Steady};
use crate::passkeys::{Ask, Given, Ungiven};
use crate::signin::{
    Called, Directory, FIRST_RETRY_MS, Failure, Verified, is_in_time, is_over, next_retry, vouched,
};
use crate::system::page::{Computer, LetsIn, Note, Page, Passkey};
use crate::system::port::AccountFace;
use crate::wire::Text;

/// Where the account's pages take what a home has a person sign, and where it goes along
/// as they make another passkey by their recovery code.
const SIGN: &str = "/account/sign#";
const RECOVER: &str = "/account/recover#request=";

/// The most requests whose answers are known for what was asked here.
const MAX_CONFIRMED: usize = 16;

/// How long a home may take to say what its person is to sign, from their press
/// on.
pub(super) const PRESS_MS: Millis = 30_000;

/// What a home waits for, until its person let this device in there.
pub(super) struct Confirming {
    waits: Waits,
    /// At the latest, by this device's own clock. What its person signs is over by the
    /// wall too, as it says itself (`is_over`).
    until: Steady,
}

#[derive(Clone)]
enum Waits {
    /// Its person pressed, and it is to say what they sign.
    Pressed { in_browser: bool },
    /// The system asks for their passkey, in its own window: for one that is
    /// `elsewhere`, on their phone, or not.
    Asked { request: Request, elsewhere: bool },
    /// It had none to give to somebody who is not known here, and they say where theirs
    /// is.
    Elsewhere(Request),
    /// The account's page is open for it `at` this address, `instead` of what the system
    /// asks.
    Opened {
        request: Request,
        at: Text,
        instead: bool,
    },
    /// It is signed, and the log of the account that it names is read, or will be
    /// again at `again`.
    Signed {
        request: Request,
        answer: Box<PasskeyAnswer>,
        /// On the account's page, and not in the system's own window.
        on_page: bool,
        again: Option<Steady>,
        wait: Millis,
    },
    /// It is theirs who were not known here, and came through a browser.
    Seen {
        request: Request,
        answer: Box<PasskeyAnswer>,
        account: Box<State>,
        called: Called,
    },
    /// It is on its way to the home, which has not answered yet.
    Brought(Request),
}

impl Waits {
    fn request(&self) -> Option<&Request> {
        match self {
            Self::Pressed { .. } => None,
            Self::Asked { request, .. }
            | Self::Elsewhere(request)
            | Self::Opened { request, .. }
            | Self::Signed { request, .. }
            | Self::Seen { request, .. }
            | Self::Brought(request) => Some(request),
        }
    }

    /// What its page says of that. Over the system's window that is a page of its
    /// own (`LetsIn`), and so it is as they are asked whether they add this computer
    /// (`Computer`).
    fn says(&self) -> Option<Passkey> {
        match self {
            Self::Pressed { .. } => Some(Passkey::Pressed {}),
            Self::Asked { .. } | Self::Elsewhere(_) | Self::Seen { .. } => None,
            Self::Opened { instead, .. } => Some(Passkey::Opened { instead: *instead }),
            Self::Signed { again, .. } => Some(Passkey::Signed {
                held_up: again.is_some(),
            }),
            Self::Brought(_) => Some(Passkey::Signed { held_up: false }),
        }
    }
}

impl Confirming {
    /// The request that the account's page is open for, and where.
    fn opened(&self) -> Option<(&Request, &Text)> {
        match &self.waits {
            Waits::Opened { request, at, .. } => Some((request, at)),
            Waits::Pressed { .. }
            | Waits::Asked { .. }
            | Waits::Elsewhere(_)
            | Waits::Signed { .. }
            | Waits::Seen { .. }
            | Waits::Brought(_) => None,
        }
    }

    fn is_pressed(&self) -> bool {
        matches!(self.waits, Waits::Pressed { .. })
    }

    /// Whether it is over, by whichever clock is first: the steady one stands still
    /// while the computer sleeps, and the wall's may be put back.
    fn is_over(&self, now: Now) -> bool {
        let request = self.waits.request();
        now.steady >= self.until || request.is_some_and(|it| is_over(it.expires_at, now.wall))
    }

    /// When that is, as both clocks stand now.
    fn ends_at(&self, now: Now) -> Steady {
        let request = self.waits.request();
        let by_wall = request.map(|it| now.steady_at(it.expires_at));
        by_wall.map_or(self.until, |it| it.min(self.until))
    }

    /// When the log that it is held to is read again.
    fn reads_at(&self) -> Option<Steady> {
        match &self.waits {
            Waits::Signed { again, .. } => *again,
            _ => None,
        }
    }
}

/// Whether `request` was made for this attempt of the app's own.
fn is_of(request: &Request, attempt: &AttemptId) -> bool {
    matches!(&request.purpose, Purpose::LetIn { attempt: its, .. } if attempt.is(its))
}

impl Enrolled {
    /// Where its person is told that it is: as a browser has it, but while it
    /// waits for their passkey as they sign for it, by the way that is in use. The
    /// account's page says that one, and they compare the two.
    pub(super) fn is_told_at(&self) -> Home {
        if !matches!(self.note, Some(Note::Waits { .. })) {
            return self.routes.shown().clone();
        }
        // A page that is open already goes by what it was opened with.
        let asked = self.confirms.as_ref().and_then(|it| it.waits.request());
        asked.map_or_else(|| self.routes.by().home(), |it| it.audience.clone())
    }
}

impl Homes {
    // ----- What a home waits for, and the end of that.

    fn what_waits_at(&self, home: &Home) -> Option<(Waits, Steady)> {
        let confirms = self.homes[self.at(home)?].confirms.as_ref()?;
        Some((confirms.waits.clone(), confirms.until))
    }

    /// `home` waits for `waits` from here on, and its page says so.
    fn waits_for(
        &mut self,
        home: &Home,
        waits: Waits,
        until: Steady,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        if let Some(at) = self.at(home) {
            let says = waits.says();
            self.homes[at].confirms = Some(Confirming { waits, until });
            self.passkey_came_to(home, says, now, acts);
        }
    }

    /// Takes what `is_it` from the home that waits for it, with what its channel
    /// has of that. What its person signs for it all the same is known here, for a
    /// while.
    fn takes(&mut self, is_it: impl Fn(&Home, &Confirming) -> bool) -> Option<Home> {
        let mut homes = self.homes.iter_mut();
        let (home, taken) = homes.find_map(|it| {
            let taken = it.confirms.take_if(|confirms| is_it(&it.home, confirms))?;
            it.channel.waits_for_nothing();
            Some((it.home.clone(), taken))
        })?;
        if let Some(request) = taken.waits.request() {
            if self.confirmed.len() >= MAX_CONFIRMED {
                self.confirmed.pop_front();
            }
            self.confirmed.push_back(request.clone());
        }
        Some(home)
    }

    /// The same, and its page says what it `came` to. Answers whether any was.
    fn ends_waiting(
        &mut self,
        is_it: impl Fn(&Home, &Confirming) -> bool,
        came: Option<Passkey>,
        now: Now,
        acts: &mut Vec<Act>,
    ) -> bool {
        let home = self.takes(is_it);
        if let Some(home) = &home {
            self.passkey_came_to(home, came, now, acts);
        }
        home.is_some()
    }

    /// The home at `at` waits for nothing more: it let the device in or did not
    /// take what was signed, its door is shut for good, or it is left or begun with
    /// anew. Whoever asks for that says what there is to say.
    pub(super) fn waits_for_nothing(&mut self, at: usize) {
        let home = self.homes[at].home.clone();
        drop(self.takes(|it, _| *it == home));
        self.passkey_is(&home, None);
    }

    /// What the page of the home at `at` says that it waits for.
    pub(super) fn passkey_waits_at(&self, at: usize) -> Option<Passkey> {
        self.homes[at].confirms.as_ref()?.waits.says()
    }

    /// What the homes wait for that somebody gave whom this computer does not know.
    fn first_waits(&self) -> impl Iterator<Item = &Waits> {
        let homes = self.homes.iter().filter(|_| self.is_first);
        homes.filter_map(|it| Some(&it.confirms.as_ref()?.waits))
    }

    /// Whether they are in their browser for one, or what they signed there is looked at.
    /// Once they are asked something they are back.
    pub(super) fn is_first_under_way(&self) -> bool {
        self.first_waits()
            .any(|it| matches!(it, Waits::Opened { .. } | Waits::Signed { .. }))
    }

    /// Whether the home's question is before them: they are at what it takes to sign it,
    /// or are asked whose what they signed is.
    pub(super) fn is_first_asked(&self) -> bool {
        self.first_waits()
            .any(|it| !matches!(it, Waits::Pressed { .. } | Waits::Brought(_)))
    }

    /// When the next of them is over, or the log of one is read again.
    pub(super) fn confirming_is_due(&self, now: Now) -> Option<Steady> {
        let confirms = self.homes.iter().filter_map(|it| it.confirms.as_ref());
        confirms
            .flat_map(|it| [Some(it.ends_at(now)), it.reads_at()])
            .flatten()
            .min()
    }

    /// The ones whose time is over are waited for no more. It is looked at before
    /// anything that came for one, too: that may be here before the clock was
    /// looked at, as after a sleep.
    pub(super) fn confirming_is_over(&mut self, now: Now, acts: &mut Vec<Act>) {
        let is_over = |_: &Home, it: &Confirming| it.is_over(now);
        while self.ends_waiting(is_over, Some(Passkey::Over {}), now, acts) {}
    }

    // ----- The press.

    /// The person presses to let this device in at `home`, `in_browser` or by
    /// whichever way comes first here.
    pub(super) fn presses_confirm(
        &mut self,
        home: &Home,
        in_browser: bool,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        self.confirming_is_over(now, acts);
        // Whatever they pressed for elsewhere is over with that, and the system has one
        // window.
        self.ends_waiting(
            |it, confirms| it != home && confirms.is_pressed(),
            None,
            now,
            acts,
        );
        if self.asked().is_some_and(|(it, _)| it.home != *home) {
            self.stops_asking(now, acts);
        }
        match self.what_waits_at(home) {
            Some((
                Waits::Asked { request, .. }
                | Waits::Elsewhere(request)
                | Waits::Opened { request, .. },
                until,
            )) => {
                self.has_them_sign(home, request, in_browser, until, now, acts);
            }
            // They have done their part.
            Some((Waits::Signed { .. } | Waits::Seen { .. } | Waits::Brought(_), _)) => {
                self.show_rows(now, acts);
            }
            Some((Waits::Pressed { .. }, _)) | None => {
                let until = now.steady + PRESS_MS;
                self.waits_for(home, Waits::Pressed { in_browser }, until, now, acts);
                self.asks_what_they_sign(home, now, acts);
            }
        }
    }

    /// Asks `home` what its person is to sign, where they pressed for that and it
    /// is not asked on this channel yet.
    pub(super) fn asks_what_they_sign(&mut self, home: &Home, now: Now, acts: &mut Vec<Act>) {
        if let Some((Waits::Pressed { .. }, _)) = self.what_waits_at(home) {
            acts.extend(self.at_the_door(home, now, |channel, device| {
                channel.asks_to_confirm(device, now.steady)
            }));
        }
    }

    /// Their last press is over: they did something else, or a link came.
    pub(super) fn lets_go_of_press(&mut self, now: Now, acts: &mut Vec<Act>) {
        self.ends_waiting(|_, it| it.is_pressed(), None, now, acts);
    }

    /// It is over with the page that they pressed on. It is looked at as anything
    /// is shown or taken away.
    pub(super) fn presses_while_they_look(&mut self, now: Now, acts: &mut Vec<Act>) {
        if !self
            .surface
            .shows(|page| matches!(page, Page::Homes { .. }))
        {
            self.lets_go_of_press(now, acts);
        }
    }

    // ----- What they sign.

    /// `home` said what its person is to sign to let this device in. Nobody is
    /// asked for what is over, or what the account's page would not take.
    pub(super) fn is_to_confirm(
        &mut self,
        home: &Home,
        request: Request,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        self.confirming_is_over(now, acts);
        let Some((Waits::Pressed { in_browser }, _)) = self.what_waits_at(home) else {
            return;
        };
        if !is_in_time(request.expires_at, now.wall) {
            self.ends_waiting(|it, _| it == home, Some(Passkey::Clock {}), now, acts);
            return;
        }
        let is_removed = matches!(request.purpose, Purpose::LetIn { removed: true, .. });
        self.is_removed_at(home, is_removed);
        let until = now.steady + LIFETIME_MS;
        self.has_them_sign(home, request, in_browser, until, now, acts);
    }

    /// The system asks for their passkey over `request`, or the account's page is
    /// opened with it.
    fn has_them_sign(
        &mut self,
        home: &Home,
        request: Request,
        in_browser: bool,
        until: Steady,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        if in_browser || !self.sign_in.has_passkeys() {
            return self.opens_page((home, SIGN), request, false, until, now, acts);
        }
        self.has_system_ask(home, request, false, until, now, acts);
    }

    /// The system asks for their passkey over `request`, one that is `elsewhere` or not.
    fn has_system_ask(
        &mut self,
        home: &Home,
        request: Request,
        elsewhere: bool,
        until: Steady,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let ask = Ask {
            site: self.sign_in.directory().home().host().to_owned(),
            challenge: request.digest(),
            by: None,
            elsewhere,
        };
        // What it is for stands there before it is asked.
        let waits = Waits::Asked { request, elsewhere };
        self.waits_for(home, waits, until, now, acts);
        self.has_asked(Window::Ask(ask), acts);
    }

    /// Opens the account's page with `request`, `instead` of what the system had no
    /// passkey for: the one that is this `page` of the account's.
    fn opens_page(
        &mut self,
        (home, page): (&Home, &str),
        request: Request,
        instead: bool,
        until: Steady,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        if self.asks.is_some() {
            self.has_unasked(acts);
        }
        let pages = self.sign_in.directory().home();
        let carried = fragment(&request.to_json());
        let at = Text(format!("{}{page}{carried}", pages.as_str()));
        acts.push(Act::Open(at.clone()));
        let waits = Waits::Opened {
            request,
            at,
            instead,
        };
        self.waits_for(home, waits, until, now, acts);
    }

    // ----- Where their passkey is, which the system had none of.

    /// The home that somebody gave whom this computer does not know, where they are to
    /// say that.
    fn asks_where(&self) -> Option<(Home, Request, Steady)> {
        self.homes.iter().find_map(|it| {
            let confirms = it.confirms.as_ref()?;
            match &confirms.waits {
                Waits::Elsewhere(request) => {
                    Some((it.home.clone(), request.clone(), confirms.until))
                }
                _ => None,
            }
        })
    }

    pub(super) fn is_asked_where(&self) -> bool {
        self.first_waits()
            .any(|it| matches!(it, Waits::Elsewhere(_)))
    }

    /// On their phone: the system shows for that what to scan.
    pub(super) fn signs_elsewhere(&mut self, now: Now, acts: &mut Vec<Act>) {
        self.confirming_is_over(now, acts);
        if let Some((home, request, until)) = self.asks_where() {
            self.has_system_ask(&home, request, true, until, now, acts);
        }
    }

    /// They lost it: their recovery code makes another in the browser, which answers the
    /// same.
    pub(super) fn recovers(&mut self, now: Now, acts: &mut Vec<Act>) {
        self.confirming_is_over(now, acts);
        if let Some((home, request, until)) = self.asks_where() {
            self.opens_page((&home, RECOVER), request, false, until, now, acts);
        }
    }

    /// The home that the system asks a passkey for, and what is asked. It asks for one
    /// at a time (`presses_confirm`).
    pub(super) fn asked(&self) -> Option<(&Enrolled, &Request)> {
        self.homes.iter().find_map(|it| match &it.confirms {
            Some(Confirming {
                waits: Waits::Asked { request, .. },
                ..
            }) => Some((it, request)),
            _ => None,
        })
    }

    /// The home that it asks one for over `challenge`.
    pub(super) fn asked_over(&self, challenge: &Digest) -> Option<Home> {
        let its = self.asked().filter(|(_, it)| it.digest() == *challenge);
        its.map(|(it, _)| it.home.clone())
    }

    /// What the page says of that, over the system's window.
    pub(super) fn lets_in(&self) -> Option<Box<LetsIn>> {
        let (enrolled, request) = self.asked()?;
        // As it is signed, whatever way leads there.
        let origin = &request.audience;
        Some(Box::new(LetsIn {
            home: enrolled.home.as_str().to_owned(),
            name: enrolled.name.clone(),
            origin: origin.as_str().to_owned(),
            by_link: is_private_host(origin.host()),
            code: self.code(),
            removed: matches!(request.purpose, Purpose::LetIn { removed: true, .. }),
        }))
    }

    // ----- What came of it.

    /// What came of the system's asking for `home`.
    pub(super) fn given_for(
        &mut self,
        home: &Home,
        came: Result<Given, Ungiven>,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        self.confirming_is_over(now, acts);
        let waits = self.what_waits_at(home);
        let Some((Waits::Asked { request, elsewhere }, until)) = waits else {
            return;
        };
        let is_known = self.is_signed_in();
        let came = match came {
            Ok(given) => match given.answers(request.challenge) {
                Some(answer) => return self.signed_for(answer, false, now, acts),
                // It names no account of CYFR's.
                None => Some(Passkey::OtherAccount {}),
            },
            Err(Ungiven::Closed) if !elsewhere => None,
            Err(Ungiven::Nothing | Ungiven::Failed) if is_known => {
                return self.opens_page((home, SIGN), request, true, until, now, acts);
            }
            // Or they are back where they pressed for it.
            Err(Ungiven::Closed | Ungiven::Nothing) => {
                let waits = Waits::Elsewhere(request);
                return self.waits_for(home, waits, until, now, acts);
            }
            Err(Ungiven::Failed) => Some(Passkey::Failed {
                why: Failure::WindowFailed.name(),
            }),
        };
        self.ends_waiting(|it, _| it == home, came, now, acts);
    }

    /// The person lets go of what the system asks for a home, and says whether it
    /// did.
    pub(super) fn stops_asking(&mut self, now: Now, acts: &mut Vec<Act>) -> bool {
        let home = self.asked().map(|(it, _)| it.home.clone());
        if let Some(home) = &home {
            self.has_unasked(acts);
            self.given_for(home, Err(Ungiven::Closed), now, acts);
        }
        home.is_some()
    }

    /// Whether the account's page that `back` comes from is open for a home here.
    pub(super) fn awaits_confirmed(&self, back: &Return, now: Now) -> bool {
        let confirms = self.homes.iter().filter_map(|it| it.confirms.as_ref());
        let in_time = confirms.filter(|it| !it.is_over(now));
        in_time
            .filter_map(Confirming::opened)
            .any(|(request, _)| match back {
                Return::LetIn(answer) => answer.is_to(request),
                Return::None { attempt } => is_of(request, attempt),
                Return::Done(_) | Return::Grant { .. } => false,
            })
    }

    /// The account's page handed over what a passkey signed to let this device in.
    pub(super) fn confirmed(&mut self, answer: PasskeyAnswer, now: Now, acts: &mut Vec<Act>) {
        self.signed_for(answer, true, now, acts);
    }

    /// What a passkey signed to let this device in is here, by either way, and the log
    /// of the account that it names is read for it. What is signed is signed: whatever
    /// else a page that is open still hands over for the same changes nothing.
    fn signed_for(&mut self, answer: PasskeyAnswer, on_page: bool, now: Now, acts: &mut Vec<Act>) {
        self.confirming_is_over(now, acts);
        let found = self.homes.iter().find_map(|it| {
            let confirms = it.confirms.as_ref()?;
            let request = confirms.waits.request().filter(|it| answer.is_to(it))?;
            let is_open = matches!(confirms.waits, Waits::Asked { .. } | Waits::Opened { .. });
            let asked = (it.home.clone(), request.clone(), confirms.until);
            Some(is_open.then_some(asked))
        });
        let Some(found) = found else {
            if !self.confirmed.iter().any(|it| answer.is_to(it)) {
                self.says_unasked(now, acts);
            }
            return;
        };
        let Some((home, request, until)) = found else {
            return;
        };
        let whose = answer.identifier;
        if self.account_id().is_some_and(|it| it != whose) {
            let other = Some(Passkey::OtherAccount {});
            self.ends_waiting(|it, _| *it == home, other, now, acts);
            return self.calls_back(now, acts);
        }
        let waits = Waits::Signed {
            request,
            answer: Box::new(answer),
            on_page,
            again: None,
            wait: FIRST_RETRY_MS,
        };
        self.waits_for(&home, waits, until, now, acts);
        acts.push(Act::Read(whose));
    }

    /// The logs that could not be read are read again once it is time.
    pub(super) fn reads_again(&mut self, now: Now, acts: &mut Vec<Act>) {
        for it in &mut self.homes {
            if let Some(Confirming {
                waits: Waits::Signed { answer, again, .. },
                ..
            }) = &mut it.confirms
                && again.take_if(|at| now.steady >= *at).is_some()
            {
                acts.push(Act::Read(answer.identifier));
            }
        }
    }

    /// The log of `account` came, or it did not: what was signed by a passkey of it is
    /// held to that, and goes on to the home.
    pub(super) fn holds_to_the_log(
        &mut self,
        account: &Identifier,
        directory: &Directory,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        self.confirming_is_over(now, acts);
        let is_read = |it: &Waits| matches!(it, Waits::Signed { answer, again: None, .. } if answer.identifier == *account);
        let mut homes = self.homes.iter();
        let found = homes.find_map(|it| {
            let confirms = it.confirms.as_ref().filter(|it| is_read(&it.waits))?;
            Some((it.home.clone(), confirms.waits.clone(), confirms.until))
        });
        let Some((
            home,
            Waits::Signed {
                request,
                answer,
                on_page,
                wait,
                ..
            },
            until,
        )) = found
        else {
            return;
        };
        let seen = self.sign_in.seen_of(account);
        let Verified { state, called, .. } =
            match vouched(directory, &answer, &request.digest(), seen) {
                Ok(account) => account,
                Err(None) => {
                    let waits = Waits::Signed {
                        request,
                        answer,
                        on_page,
                        again: Some(now.steady + wait),
                        wait: next_retry(wait),
                    };
                    return self.waits_for(&home, waits, until, now, acts);
                }
                Err(Some(why)) => {
                    let why = Some(Passkey::Failed { why: why.name() });
                    self.ends_waiting(|it, _| *it == home, why, now, acts);
                    return self.calls_back(now, acts);
                }
            };
        if !self.is_signed_in() && on_page {
            let waits = Waits::Seen {
                request,
                answer,
                account: Box::new(state),
                called: called.clone(),
            };
            self.waits_for(&home, waits, until, now, acts);
            // Its page may have been closed while they were away.
            self.asks_for_a_home_again(now, acts);
            return self.calls_back(now, acts);
        }
        self.brings(
            &home,
            (request, *answer),
            (&state, called),
            until,
            now,
            acts,
        );
    }

    /// What was signed is their word, and is brought to `home`. Whoever was not known
    /// here is signed in by it.
    fn brings(
        &mut self,
        home: &Home,
        (request, answer): (Request, PasskeyAnswer),
        (state, called): (&State, &Called),
        until: Steady,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        if self.is_signed_in() {
            let seen = self.sign_in.saw(state, called);
            self.signed(seen, now, acts);
        } else {
            self.is_first = false;
            let came = self.sign_in.came_as(state, called);
            self.signed(came, now, acts);
            self.keeps_home(home, |_| {}, acts);
        }
        self.waits_for(home, Waits::Brought(request), until, now, acts);
        acts.extend(self.at_the_door(home, now, |channel, device| {
            channel.confirmed(answer, device, now.steady)
        }));
    }

    // ----- Whether they add this computer.

    /// What the page asks somebody whom this computer did not know: whose what came
    /// through their browser is, and for which home.
    pub(super) fn would_add(&self) -> Option<Box<Computer>> {
        self.homes.iter().find_map(|it| {
            let Waits::Seen {
                request,
                account,
                called,
                ..
            } = &it.confirms.as_ref()?.waits
            else {
                return None;
            };
            let origin = &request.audience;
            Some(Box::new(Computer {
                account: AccountFace::of(&account.identifier, called),
                accounts: self.sign_in.accounts(),
                home: it.home.as_str().to_owned(),
                name: it.name.clone(),
                origin: origin.as_str().to_owned(),
                by_link: is_private_host(origin.host()),
                code: self.code(),
            }))
        })
    }

    /// They add it.
    pub(super) fn adds_computer(&mut self, now: Now, acts: &mut Vec<Act>) {
        self.confirming_is_over(now, acts);
        let found = self.homes.iter().find_map(|it| {
            let confirms = it.confirms.as_ref()?;
            let is_seen = matches!(confirms.waits, Waits::Seen { .. });
            is_seen.then(|| (it.home.clone(), confirms.waits.clone(), confirms.until))
        });
        if let Some((
            home,
            Waits::Seen {
                request,
                answer,
                account,
                called,
            },
            until,
        )) = found
        {
            self.brings(
                &home,
                (request, *answer),
                (&account, &called),
                until,
                now,
                acts,
            );
        }
    }

    /// Whether the page of a request here hands nothing over, which it does once
    /// that one's time is over.
    pub(super) fn not_confirmed(
        &mut self,
        attempt: &AttemptId,
        now: Now,
        acts: &mut Vec<Act>,
    ) -> bool {
        self.confirming_is_over(now, acts);
        let is_its = |_: &Home, it: &Confirming| it.opened().is_some_and(|it| is_of(it.0, attempt));
        self.ends_waiting(is_its, Some(Passkey::Over {}), now, acts)
    }

    /// Nobody is at the account's page at `address` any more, which is told of the
    /// home that it was opened for.
    pub(super) fn page_is_gone(
        &mut self,
        address: &str,
        came: Option<Passkey>,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let is_its = |_: &Home, it: &Confirming| it.opened().is_some_and(|it| it.1.0 == address);
        self.ends_waiting(is_its, came, now, acts);
    }
}
