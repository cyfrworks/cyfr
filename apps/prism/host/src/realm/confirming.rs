// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a person lets this device in at a home that has it wait, by a passkey of
//! theirs, on their account's page.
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
use prima::identity::sign_in::{LIFETIME_MS, PasskeyAnswer, Request, fragment};

use super::{Act, Enrolled, Homes};
use crate::links::{AttemptId, Return};
use crate::outside::{Now, Steady};
use crate::system::page::{Note, Passkey};
use crate::wire::Text;

/// Where the account's pages take what a home has a person sign.
const SIGN_PATH: &str = "/account/sign";

/// The most requests whose answers are known for what was asked here.
const MAX_CONFIRMED: usize = 16;

/// A request that its person is at the browser for.
pub(super) struct Confirming {
    request: Request,
    /// By this device's own clock, whatever the home's says.
    until: Steady,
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
    /// Opens the account's page for what `home` has its person sign to let this
    /// device in.
    pub(super) fn opens_to_confirm(
        &mut self,
        home: &Home,
        request: Request,
        now: Now,
        acts: &mut Vec<Act>,
    ) {
        let Some(at) = self.at(home) else {
            return;
        };
        let pages = self.sign_in.directory().home();
        let carried = fragment(&request.to_json());
        let address = format!("{}{SIGN_PATH}#{carried}", pages.as_str());
        acts.push(Act::Open(Text(address)));
        self.homes[at].confirms = Some(Confirming {
            request,
            until: now.steady + LIFETIME_MS,
        });
        self.passkey_came_to(home, Some(Passkey::Opened {}), now, acts);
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
        while let Some(home) = self.takes(|_| true) {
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
