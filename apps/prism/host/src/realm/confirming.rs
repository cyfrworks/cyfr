// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a person lets this device in at a home that has it wait, by a passkey of
//! theirs: on their account's page, or in the system's own window where that
//! gives this app the passkeys of that page (`passkeys`).
//!
//! **Nothing is opened but by a press, and by the last one alone.** A home says
//! what its person is to sign only once they pressed for it, and may take its
//! time. So one home is waited for at a time (`Pressed`), by either way, for as
//! long as its person is at the page that they pressed on, and for half a minute
//! at most. What another home says meanwhile, or this one later, is let fall.
//!
//! **The page that the system asks over says which home it is,** that it lets in
//! this device, and its code (`LetsIn`, `asking.rs`).
//!
//! **What comes back is held to what was asked before anybody hears of it.** The
//! page lets its person pick any passkey, and a link may come from anywhere. So
//! the host keeps the request itself: it brings a home nothing but what was
//! signed for that one's own request, by this app's account. Whether a passkey
//! did sign it is the home's to find.
//!
//! **A request is waited for once:** until it came back or was called off, or its
//! time is over. A page that is still open may hand the same over again, which is
//! passed over. Anything else is told of as a sign-in that nobody asked for is.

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

/// The last press by which a person lets this device in at `home`, until that one
/// said what they sign.
pub(super) struct Pressed {
    home: Home,
    /// Whether they asked for the browser, and not for whichever way is first.
    in_browser: bool,
    until: Steady,
}

/// A request that its person is to sign.
pub(super) struct Confirming {
    request: Request,
    /// By this device's own clock, whatever the home's says.
    until: Steady,
    stage: Stage,
}

/// How far a request has come.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Stage {
    /// The system asks for a passkey, in its own window.
    Asked,
    /// The account's page is open for it.
    Opened,
    /// It is signed, and on its way to the home, which has not answered yet.
    Signed,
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
        let asked = self.confirms.as_ref().map(|it| it.request.audience.clone());
        asked.unwrap_or_else(|| self.routes.by().home())
    }
}

impl Homes {
    /// The person presses to let this device in at `home`, `in_browser` or by
    /// whichever way comes first here. What the system asks for it goes on in the
    /// browser as it is, and else the home is asked for a request.
    pub(super) fn presses_confirm(
        &mut self,
        home: &Home,
        in_browser: bool,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let Some(at) = self.at(home) else {
            return;
        };
        let confirms = &mut self.homes[at].confirms;
        if let Some(asked) = confirms.take_if(|it| in_browser && it.stage == Stage::Asked) {
            return self.opens_page(home, asked, false, now, acts);
        }
        self.pressed = Some(Pressed {
            home: home.clone(),
            in_browser,
            until: now.steady + PRESS_MS,
        });
        acts.extend(self.at_the_door(home, now, |channel, device| {
            channel.asks_to_confirm(device, now.steady)
        }));
        self.show_rows(now, acts);
    }

    /// Their last press is over, whether its home said anything or not. Answers
    /// which that was.
    pub(super) fn waits_for_no_request(&mut self) -> Option<Home> {
        self.pressed.take().map(|it| it.home)
    }

    /// It is over with the page that they pressed on. It is looked at as anything
    /// is shown or taken away.
    pub(super) fn waits_while_they_do(&mut self) {
        let is_list = |page: &Page| matches!(page, Page::Homes { .. });
        if !self.surface.shows(is_list) {
            self.waits_for_no_request();
        }
    }

    /// `home` said what its person is to sign to let this device in: the system
    /// asks for it, or the account's page is opened with it. Neither is for one
    /// that is over, or that the account's page would not take.
    pub(super) fn is_to_confirm(
        &mut self,
        home: &Home,
        request: Request,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let (Some(at), Some(pressed)) =
            (self.at(home), self.pressed.take_if(|it| it.home == *home))
        else {
            return;
        };
        if !is_in_time(request.expires_at, now.wall) {
            return self.passkey_came_to(home, Some(Passkey::Over {}), now, acts);
        }
        let challenge = request.digest();
        let confirming = Confirming {
            request,
            until: now.steady + LIFETIME_MS,
            stage: Stage::Asked,
        };
        if pressed.in_browser || !self.sign_in.has_passkeys() {
            return self.opens_page(home, confirming, false, now, acts);
        }
        self.homes[at].confirms = Some(confirming);
        // What it is for stands there before it is asked.
        self.passkey_came_to(home, None, now, acts);
        let ask = Ask {
            site: self.sign_in.directory().home().host().to_owned(),
            challenge,
            by: None,
        };
        self.has_asked(ask, acts);
    }

    /// Opens the account's page for what `home` has its person sign, `instead` of
    /// what the system had no passkey for.
    fn opens_page(
        &mut self,
        home: &Home,
        confirming: Confirming,
        instead: bool,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let Some(at) = self.at(home) else {
            return;
        };
        if self.asks.is_some() {
            self.has_unasked(acts);
        }
        let pages = self.sign_in.directory().home();
        let carried = fragment(&confirming.request.to_json());
        let address = format!("{}{SIGN_PATH}#{carried}", pages.as_str());
        acts.push(Act::Open(Text(address)));
        self.homes[at].confirms = Some(Confirming {
            stage: Stage::Opened,
            ..confirming
        });
        self.passkey_came_to(home, Some(Passkey::Opened { instead }), now, acts);
    }

    /// The home that the system asks a passkey for, and what is asked.
    fn asked(&self) -> Option<(&Home, &Request)> {
        self.homes.iter().find_map(|it| {
            let confirms = it.confirms.as_ref().filter(|it| it.stage == Stage::Asked)?;
            Some((&it.home, &confirms.request))
        })
    }

    /// What the page says of that, over the system's window.
    pub(super) fn lets_in(&self) -> Option<Box<LetsIn>> {
        let (home, request) = self.asked()?;
        let enrolled = &self.homes[self.at(home)?];
        // One that let this device in by itself meanwhile, or shut its door for
        // good, waits for nobody.
        matches!(enrolled.note, Some(Note::Waits { .. })).then_some(())?;
        // As it is signed, whatever way leads there.
        let origin = &request.audience;
        Some(Box::new(LetsIn {
            home: home.as_str().to_owned(),
            name: enrolled.name.clone(),
            origin: origin.as_str().to_owned(),
            by_link: is_private_host(origin.host()),
            code: self.code(),
            removed: matches!(request.purpose, Purpose::LetIn { removed: true, .. }),
        }))
    }

    /// The home that the system asks for, where it is for one.
    pub(super) fn asks_for(&self) -> Option<Home> {
        self.asked().map(|(home, _)| home.clone())
    }

    /// What came of the system's asking for `home`.
    pub(super) fn given_for(
        &mut self,
        home: &Home,
        came: Result<Given, Ungiven>,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let confirms = self.at(home).map(|at| &mut self.homes[at].confirms);
        let Some(asked) = confirms.and_then(Option::take) else {
            return;
        };
        match came {
            Ok(given) => match given.answers(asked.request.challenge) {
                Some(answer) => {
                    if let Some(at) = self.at(home) {
                        self.homes[at].confirms = Some(asked);
                    }
                    self.confirmed(answer, now, acts);
                }
                // It names no account of CYFR's.
                None => self.passkey_came_to(home, Some(Passkey::OtherAccount {}), now, acts),
            },
            Err(Ungiven::Closed) => self.passkey_came_to(home, None, now, acts),
            Err(Ungiven::Nothing) => self.opens_page(home, asked, true, now, acts),
        }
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

    /// The home whose request this is, which is waited for no more.
    fn takes(&mut self, is_it: impl Fn(&Confirming) -> bool) -> Option<Home> {
        self.takes_of(|_, it| is_it(it))
    }

    fn takes_of(&mut self, is_it: impl Fn(&Home, &Confirming) -> bool) -> Option<Home> {
        let mut homes = self.homes.iter_mut();
        let (home, taken) = homes.find_map(|it| {
            let taken = it.confirms.take_if(|confirms| is_it(&it.home, confirms))?;
            Some((it.home.clone(), taken))
        })?;
        if self.confirmed.len() >= MAX_CONFIRMED {
            self.confirmed.pop_front();
        }
        self.confirmed.push_back(taken.request);
        Some(home)
    }

    /// Whether the account's page that `back` comes from is open for a home here.
    pub(super) fn awaits_confirmed(&self, back: &Return) -> bool {
        let confirms = self.homes.iter().filter_map(|it| it.confirms.as_ref());
        let mut open = confirms.filter(|it| it.stage == Stage::Opened);
        open.any(|it| match back {
            Return::LetIn(answer) => answer.is_to(&it.request),
            Return::None { attempt } => attempt.is(&it.request.challenge),
            Return::Done { .. } | Return::Grant { .. } => false,
        })
    }

    /// What a passkey signed to let this device in is here, by either way, and is
    /// brought to the home whose request it is. Its person has done their part
    /// then, and is told so until that home has answered.
    pub(super) fn confirmed(&mut self, answer: PasskeyAnswer, now: Now, acts: &mut Vec<Act>) {
        let found = self.homes.iter_mut().find_map(|it| {
            let confirms = it.confirms.as_mut();
            let confirms = confirms.filter(|it| answer.is_to(&it.request))?;
            confirms.stage = Stage::Signed;
            Some(it.home.clone())
        });
        let Some(home) = found else {
            let is_known = self.confirmed.iter().any(|it| answer.is_to(it));
            if !is_known {
                self.says_unasked(now, acts);
            }
            return;
        };
        let account = self.sign_in.account().map(|it| it.identifier);
        if account != Some(answer.identifier) {
            drop(self.takes(|it| answer.is_to(&it.request)));
            return self.passkey_came_to(&home, Some(Passkey::OtherAccount {}), now, acts);
        }
        self.passkey_came_to(&home, Some(Passkey::Signed {}), now, acts);
        acts.extend(self.at_the_door(&home, now, |channel, device| {
            channel.confirmed(answer, device, now.steady)
        }));
    }

    /// The home at `at` answered what was signed for it.
    pub(super) fn is_answered(&mut self, at: usize) {
        let home = self.homes[at].home.clone();
        drop(self.takes_of(|it, confirms| *it == home && confirms.stage == Stage::Signed));
    }

    /// Whether the page of a request here hands nothing over, which it does once
    /// that one's time is over.
    pub(super) fn not_confirmed(
        &mut self,
        attempt: &AttemptId,
        now: Now,
        acts: &mut Vec<Act>,
    ) -> bool {
        let is_its =
            |it: &Confirming| it.stage == Stage::Opened && attempt.is(&it.request.challenge);
        let home = self.takes(is_its);
        if let Some(home) = &home {
            self.passkey_came_to(home, Some(Passkey::Over {}), now, acts);
        }
        home.is_some()
    }

    /// Nobody is at the browser for any of them any more, for this.
    pub(super) fn confirms_no_more(&mut self, why: Option<Passkey>, now: Now, acts: &mut Vec<Act>) {
        while let Some(home) = self.takes(|it| it.stage == Stage::Opened) {
            self.passkey_came_to(&home, why.clone(), now, acts);
        }
    }

    /// When the next of them is over.
    pub(super) fn confirming_is_due(&self) -> Option<Steady> {
        let homes = self.homes.iter();
        let asked = homes.filter_map(|it| Some(it.confirms.as_ref()?.until));
        asked.chain(self.pressed.as_ref().map(|it| it.until)).min()
    }

    /// The ones whose time is over are waited for no more, whether their person
    /// closed the page or left it open.
    pub(super) fn confirming_is_over(&mut self, now: Now, acts: &mut Vec<Act>) {
        if self
            .pressed
            .as_ref()
            .is_some_and(|it| now.steady >= it.until)
            && let Some(home) = self.waits_for_no_request()
        {
            self.passkey_came_to(&home, Some(Passkey::Over {}), now, acts);
        }
        while let Some(home) = self.takes(|it| now.steady >= it.until) {
            self.passkey_came_to(&home, Some(Passkey::Over {}), now, acts);
        }
    }
}
