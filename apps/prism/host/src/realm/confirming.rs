// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a person lets this device in at a home that has it wait, by a passkey of
//! theirs: on their account's page, or in the system's own window where that
//! gives this app the passkeys of that page (`passkeys`).
//!
//! **A home waits for one thing at a time (`Waits`), and its page says for which.**
//! Each ends by what it waits for, as its time is over, and as its home is left,
//! begun with anew, lets the device in by itself or shuts its door for good.
//! Beside that:
//!
//! | It waits for | for | what ends it too |
//! |---|---|---|
//! | `Pressed`: what the home has them sign | half a minute | whatever else they are at on that page, sent or not; a link to a home that comes; the page's own end; a lock, or sleep |
//! | `Asked`: the system's window | the request's time | that is closed, or the page that it stands over goes (`asking.rs`); the browser, where they go on there or its page is open still and hands it over |
//! | `Opened`: the account's page | the request's time | no browser opened, or its window was closed; the system's window, where they press for that |
//! | `Signed`: what the home says to it | the request's time | |
//!
//! **Nothing is opened but by a press, and by the last one alone.** A home may
//! take its time to say what its person is to sign. So one home is `Pressed` for
//! at a time, and what any other says to sign is let fall. A press on a home that
//! waits already asks it nothing anew, since that would end what it asked before:
//! the same request is taken to where they pressed for.
//!
//! **What comes back is held to what was asked before anybody hears of it.** The
//! page lets its person pick any passkey, and a link may come from anywhere. So
//! the host keeps the request itself: it brings a home nothing but what was
//! signed for that one's own request, by this app's account. Whether a passkey
//! did sign it is the home's to find. A page that is still open may hand over what
//! came before, or was called off, which is passed over. Anything else is told of
//! as a sign-in that nobody asked for is.

use prima::identity::grammar::Home;
use prima::identity::sign_in::{LIFETIME_MS, PasskeyAnswer, Purpose, Request, fragment};
use prima::link::is_private_host;

use super::{Act, Enrolled, Homes};
use crate::links::{AttemptId, Return};
use crate::outside::{Millis, Now, Steady};
use crate::passkeys::{Ask, Given, Ungiven};
use crate::signin::is_in_time;
use crate::system::page::{LetsIn, Note, Page, Passkey};
use crate::wire::Text;

/// Where the account's pages take what a home has a person sign.
const SIGN_PATH: &str = "/account/sign";

/// The most requests whose answers are known for what was asked here.
const MAX_CONFIRMED: usize = 16;

/// How long a home may take to say what its person is to sign, from their press
/// on.
pub(super) const PRESS_MS: Millis = 30_000;

/// What a home waits for, until its person let this device in there.
pub(super) struct Confirming {
    waits: Waits,
    /// By this device's own clock, whatever the home's says.
    until: Steady,
}

#[derive(Clone)]
enum Waits {
    /// Its person pressed, and it is to say what they sign.
    Pressed { in_browser: bool },
    /// The system asks for their passkey, in its own window.
    Asked(Request),
    /// The account's page is open for it, `instead` of what the system asks.
    Opened { request: Request, instead: bool },
    /// It is signed, and on its way to the home, which has not answered yet.
    Signed(Request),
}

impl Waits {
    fn request(&self) -> Option<&Request> {
        match self {
            Self::Pressed { .. } => None,
            Self::Asked(request) | Self::Opened { request, .. } | Self::Signed(request) => {
                Some(request)
            }
        }
    }

    /// What its page says of that. Over the system's window that is a page of its
    /// own (`LetsIn`).
    fn says(&self) -> Option<Passkey> {
        match self {
            Self::Pressed { .. } => Some(Passkey::Pressed {}),
            Self::Asked(_) => None,
            Self::Opened { instead, .. } => Some(Passkey::Opened { instead: *instead }),
            Self::Signed(_) => Some(Passkey::Signed {}),
        }
    }
}

impl Confirming {
    /// The request that the account's page is open for.
    fn opened(&self) -> Option<&Request> {
        match &self.waits {
            Waits::Opened { request, .. } => Some(request),
            Waits::Pressed { .. } | Waits::Asked(_) | Waits::Signed(_) => None,
        }
    }

    fn is_pressed(&self) -> bool {
        matches!(self.waits, Waits::Pressed { .. })
    }
}

/// The account's page for `request`, where the account's pages are at `pages`.
fn page_of(pages: &str, request: &Request) -> String {
    format!("{pages}{SIGN_PATH}#{}", fragment(&request.to_json()))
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

    /// When the next of them is over.
    pub(super) fn confirming_is_due(&self) -> Option<Steady> {
        let confirms = self.homes.iter().filter_map(|it| it.confirms.as_ref());
        confirms.map(|it| it.until).min()
    }

    /// The ones whose time is over are waited for no more. It is looked at before
    /// anything that came for one, too: that may be here before the clock was
    /// looked at, as after a sleep.
    pub(super) fn confirming_is_over(&mut self, now: Now, acts: &mut Vec<Act>) {
        let is_over = |_: &Home, it: &Confirming| now.steady >= it.until;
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
        self.ends_waiting(
            |it, confirms| it != home && confirms.is_pressed(),
            None,
            now,
            acts,
        );
        match self.what_waits_at(home) {
            Some((Waits::Asked(request) | Waits::Opened { request, .. }, until)) => {
                self.has_them_sign(home, request, in_browser, until, now, acts);
            }
            // They have done their part.
            Some((Waits::Signed(_), _)) => self.show_rows(now, acts),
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
            return self.opens_page(home, request, false, until, now, acts);
        }
        let ask = Ask {
            site: self.sign_in.directory().home().host().to_owned(),
            challenge: request.digest(),
            by: None,
            elsewhere: false,
        };
        // What it is for stands there before it is asked.
        self.waits_for(home, Waits::Asked(request), until, now, acts);
        self.has_asked(ask, acts);
    }

    /// Opens the account's page with `request`, `instead` of what the system had no
    /// passkey for.
    fn opens_page(
        &mut self,
        home: &Home,
        request: Request,
        instead: bool,
        until: Steady,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        if self.asks.is_some() {
            self.has_unasked(acts);
        }
        let address = page_of(self.sign_in.directory().home().as_str(), &request);
        acts.push(Act::Open(Text(address)));
        self.waits_for(home, Waits::Opened { request, instead }, until, now, acts);
    }

    /// The home that the system asks a passkey for, and what is asked.
    pub(super) fn asked(&self) -> Option<(&Enrolled, &Request)> {
        self.homes.iter().find_map(|it| match &it.confirms {
            Some(Confirming {
                waits: Waits::Asked(request),
                ..
            }) => Some((it, request)),
            _ => None,
        })
    }

    pub(super) fn asks_for(&self) -> Option<Home> {
        self.asked().map(|(it, _)| it.home.clone())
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
        let Some((Waits::Asked(request), until)) = self.what_waits_at(home) else {
            return;
        };
        let came = match came {
            Ok(given) => match given.answers(request.challenge) {
                Some(answer) => return self.confirmed(answer, now, acts),
                // It names no account of CYFR's.
                None => Some(Passkey::OtherAccount {}),
            },
            Err(Ungiven::Closed) => None,
            Err(Ungiven::Nothing) => {
                return self.opens_page(home, request, true, until, now, acts);
            }
        };
        self.ends_waiting(|it, _| it == home, came, now, acts);
    }

    /// The person lets go of what the system asks for a home, and says whether it
    /// did.
    pub(super) fn stops_asking(&mut self, now: Now, acts: &mut Vec<Act>) -> bool {
        let home = self.asks_for();
        if let Some(home) = &home {
            self.has_unasked(acts);
            self.given_for(home, Err(Ungiven::Closed), now, acts);
        }
        home.is_some()
    }

    /// Whether the account's page that `back` comes from is open for a home here.
    pub(super) fn awaits_confirmed(&self, back: &Return, now: Steady) -> bool {
        let confirms = self.homes.iter().filter_map(|it| it.confirms.as_ref());
        let in_time = confirms.filter(|it| now < it.until);
        in_time
            .filter_map(Confirming::opened)
            .any(|request| match back {
                Return::LetIn(answer) => answer.is_to(request),
                Return::None { attempt } => attempt.is(&request.challenge),
                Return::Done { .. } | Return::Grant { .. } => false,
            })
    }

    /// What a passkey signed to let this device in is here, by either way, and is
    /// brought to the home whose request it is. What is signed is signed: whatever
    /// else a page that is open still hands over for the same changes nothing.
    pub(super) fn confirmed(&mut self, answer: PasskeyAnswer, now: Now, acts: &mut Vec<Act>) {
        self.confirming_is_over(now, acts);
        let found = self.homes.iter().find_map(|it| {
            let confirms = it.confirms.as_ref()?;
            let request = confirms.waits.request().filter(|it| answer.is_to(it))?;
            let is_signed = matches!(confirms.waits, Waits::Signed(_));
            let asked = (it.home.clone(), request.clone(), confirms.until);
            Some((!is_signed).then_some(asked))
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
        let account = self.sign_in.account().map(|it| it.identifier);
        if account != Some(answer.identifier) {
            let other = Some(Passkey::OtherAccount {});
            self.ends_waiting(|it, _| *it == home, other, now, acts);
            return;
        }
        self.waits_for(&home, Waits::Signed(request), until, now, acts);
        acts.extend(self.at_the_door(&home, now, |channel, device| {
            channel.confirmed(answer, device, now.steady)
        }));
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
        let is_its =
            |_: &Home, it: &Confirming| it.opened().is_some_and(|it| attempt.is(&it.challenge));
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
        let pages = self.sign_in.directory().home().as_str().to_owned();
        let is_its = |_: &Home, it: &Confirming| {
            it.opened().is_some_and(|it| page_of(&pages, it) == address)
        };
        self.ends_waiting(is_its, came, now, acts);
    }
}
