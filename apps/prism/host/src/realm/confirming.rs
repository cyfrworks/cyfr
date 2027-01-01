// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a person lets this device in at a home that has it wait, by a passkey of
//! theirs: on their account's page, or in the system's own window where that
//! gives this app the passkeys of that page (`passkeys`).
//!
//! **The system's window says nothing of what is signed.** So it is there only
//! while the host's own page behind it says which home it is, that it lets in
//! this device, and its code (`LetsIn`). With that page it goes, whatever took it
//! away.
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

use prima::digest::Digest;
use prima::identity::grammar::Home;
use prima::identity::sign_in::{LIFETIME_MS, PasskeyAnswer, Purpose, Request, fragment};
use prima::link::is_private_host;

use super::{Act, Homes};
use crate::links::{AttemptId, Return};
use crate::outside::{Now, Steady};
use crate::passkeys::{Ask, Given, Ungiven};
use crate::system::page::{LetsIn, Page, Passkey};
use crate::wire::Text;

/// Where the account's pages take what a home has a person sign.
const SIGN_PATH: &str = "/account/sign";

/// The most requests whose answers are known for what was asked here.
const MAX_CONFIRMED: usize = 16;

/// A request that its person is to sign.
pub(super) struct Confirming {
    request: Request,
    /// By this device's own clock, whatever the home's says.
    until: Steady,
    /// Whether the system asks for it in its own window, and not the account's
    /// page.
    is_asked: bool,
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
        if let Some(asked) = confirms.take_if(|it| in_browser && it.is_asked) {
            return self.opens_page(home, asked, false, now, acts);
        }
        self.homes[at].in_browser = in_browser;
        acts.extend(self.at_the_door(home, now, |channel, device| {
            channel.asks_to_confirm(device, now.steady)
        }));
        self.show_rows(now, acts);
    }

    /// `home` said what its person is to sign to let this device in: the system
    /// asks for it, or the account's page is opened with it.
    pub(super) fn is_to_confirm(
        &mut self,
        home: &Home,
        request: Request,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        // One is asked at a time. This one is pressed for again.
        let Some(at) = self.at(home).filter(|_| self.asked().is_none()) else {
            return;
        };
        let challenge = request.digest();
        let confirming = Confirming {
            request,
            until: now.steady + LIFETIME_MS,
            is_asked: true,
        };
        if !self.sign_in.has_passkeys() || self.homes[at].in_browser {
            return self.opens_page(home, confirming, false, now, acts);
        }
        // The page that it was pressed on may be gone by now.
        if !self
            .surface
            .shows(|page| matches!(page, Page::Homes { .. }))
        {
            return;
        }
        self.homes[at].confirms = Some(confirming);
        // What it is for stands there before it is asked.
        self.passkey_came_to(home, None, now, acts);
        self.asks = Some(challenge);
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
        self.asks_no_more(acts);
        let pages = self.sign_in.directory().home();
        let carried = fragment(&confirming.request.to_json());
        let address = format!("{}{SIGN_PATH}#{carried}", pages.as_str());
        acts.push(Act::Open(Text(address)));
        self.homes[at].confirms = Some(Confirming {
            is_asked: false,
            ..confirming
        });
        self.passkey_came_to(home, Some(Passkey::Opened { instead }), now, acts);
    }

    /// The home that the system asks a passkey for, and what is asked.
    fn asked(&self) -> Option<(&Home, &Request)> {
        self.homes.iter().find_map(|it| {
            let confirms = it.confirms.as_ref().filter(|it| it.is_asked)?;
            Some((&it.home, &confirms.request))
        })
    }

    /// What the page says of that, over the system's window.
    pub(super) fn lets_in(&self) -> Option<Box<LetsIn>> {
        let (home, request) = self.asked()?;
        let enrolled = &self.homes[self.at(home)?];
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

    /// What came of the system's asking for a passkey over `challenge`, where that
    /// is for a home. None where it is for none.
    pub(super) fn given_for_a_home(
        &mut self,
        challenge: &Digest,
        came: &Result<Given, Ungiven>,
        now: Now,
    ) -> Option<Vec<Act>> {
        self.asks.take_if(|it| it == challenge)?;
        let (home, _) = self.asked()?;
        let (home, mut acts) = (home.clone(), Vec::new());
        let at = self.at(&home)?;
        let asked = self.homes[at].confirms.take()?;
        match came {
            Ok(given) => match given.clone().answers(asked.request.challenge) {
                Some(answer) => {
                    self.homes[at].confirms = Some(Confirming {
                        is_asked: false,
                        ..asked
                    });
                    self.confirmed(answer, now, &mut acts);
                }
                // It names no account of CYFR's.
                None => {
                    let another = Some(Passkey::OtherAccount {});
                    self.passkey_came_to(&home, another, now, &mut acts);
                }
            },
            Err(Ungiven::Closed) => self.passkey_came_to(&home, None, now, &mut acts),
            Err(Ungiven::Nothing) => self.opens_page(&home, asked, true, now, &mut acts),
        }
        Some(acts)
    }

    /// The home at `at` let this device in by itself: nobody is asked for that any
    /// more.
    pub(super) fn lets_in_already(&mut self, at: usize) {
        self.homes[at].confirms.take_if(|it| it.is_asked);
    }

    /// The person lets go of what the system asks, and says whether it did.
    pub(super) fn stops_asking(&mut self, now: Now, acts: &mut Vec<Act>) -> bool {
        let home = self.takes(|it| it.is_asked);
        if let Some(home) = &home {
            self.passkey_came_to(home, None, now, acts);
        }
        home.is_some()
    }

    /// The system's question goes with the page that says what it is for, and with
    /// the request it is of. It is looked at whenever anything is shown or taken
    /// away.
    pub(super) fn asks_while_it_is_said(&mut self, acts: &mut Vec<Act>) {
        if self.asks.is_none() {
            return;
        }
        let says = |page: &Page| matches!(page, Page::Homes { confirms, .. } if confirms.is_some());
        if !self.surface.shows(says) {
            drop(self.takes(|it| it.is_asked));
        }
        if self.asked().is_none() {
            self.asks_no_more(acts);
        }
    }

    fn asks_no_more(&mut self, acts: &mut Vec<Act>) {
        if self.asks.take().is_some() {
            self.has_unasked(acts);
        }
    }

    /// Whether `back` is the return of a request that is waited for here.
    pub(super) fn awaits_confirmed(&self, back: &Return) -> bool {
        let mut open = self.homes.iter().filter_map(|it| it.confirms.as_ref());
        open.any(|it| match back {
            Return::LetIn(answer) => answer.is_to(&it.request),
            Return::None { attempt } => attempt.is(&it.request.challenge),
            Return::Done { .. } | Return::Grant { .. } => false,
        })
    }

    /// The home whose request this is, which is waited for no more.
    fn takes(&mut self, is_it: impl Fn(&Confirming) -> bool) -> Option<Home> {
        let mut homes = self.homes.iter_mut();
        let (home, taken) =
            homes.find_map(|it| Some((it.home.clone(), it.confirms.take_if(|it| is_it(it))?)))?;
        if self.confirmed.len() >= MAX_CONFIRMED {
            self.confirmed.pop_front();
        }
        self.confirmed.push_back(taken.request);
        Some(home)
    }

    /// The account's page hands back what a passkey signed to let this device in.
    pub(super) fn confirmed(&mut self, answer: PasskeyAnswer, now: Now, acts: &mut Vec<Act>) {
        let Some(home) = self.takes(|it| answer.is_to(&it.request)) else {
            let is_known = self.confirmed.iter().any(|it| answer.is_to(it));
            if !is_known {
                self.says_unasked(now, acts);
            }
            return;
        };
        let account = self.sign_in.account().map(|it| it.identifier);
        if account != Some(answer.identifier) {
            return self.passkey_came_to(&home, Some(Passkey::OtherAccount {}), now, acts);
        }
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
        let home = self.takes(|it| attempt.is(&it.request.challenge));
        if let Some(home) = &home {
            self.passkey_came_to(home, Some(Passkey::Over {}), now, acts);
        }
        home.is_some()
    }

    /// Nobody is at the browser for any of them any more, for this.
    pub(super) fn confirms_no_more(&mut self, why: Option<Passkey>, now: Now, acts: &mut Vec<Act>) {
        while let Some(home) = self.takes(|it| !it.is_asked) {
            self.passkey_came_to(&home, why.clone(), now, acts);
        }
    }

    /// When the next of them is over.
    pub(super) fn confirming_is_due(&self) -> Option<Steady> {
        let homes = self.homes.iter();
        homes
            .filter_map(|it| Some(it.confirms.as_ref()?.until))
            .min()
    }

    /// The ones whose time is over are waited for no more, whether their person
    /// closed the page or left it open.
    pub(super) fn confirming_is_over(&mut self, now: Now, acts: &mut Vec<Act>) {
        while let Some(home) = self.takes(|it| now.steady >= it.until) {
            self.passkey_came_to(&home, Some(Passkey::Over {}), now, acts);
        }
    }
}
