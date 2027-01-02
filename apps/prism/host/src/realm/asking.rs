// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The system's own window for a passkey (`passkeys`), which a sign-in, whoever lets
//! this device in at a home and whoever has an account made here have it open.
//!
//! **That window says nothing of what is signed.** So it is there only while the
//! page is before its person that says what for (`Page::is_asked_over`), and while
//! the device is open. A question waits until both are so. Once that page is not
//! there any more, whatever took it away, the window goes too, and it is as
//! though its person had closed it. Nothing of the host's own is laid over such a
//! page (`Surface::tell_page`).

use prima::digest::Digest;
use prima::identity::sign_in::Request;

use super::{Act, Homes};
use crate::outside::Now;
use crate::passkeys::{Ask, Given, Made, Make, Ungiven};
use crate::system::page::Page;

/// What the system's window is to be open for.
pub(super) enum Window {
    Ask(Ask),
    /// To make a passkey.
    Make(Make),
}

/// What came of it.
pub(super) enum Came {
    Given(Given),
    Made(Made),
}

impl Window {
    /// What is signed there, by which its answer is known.
    fn challenge(&self) -> Digest {
        match self {
            Self::Ask(ask) => ask.challenge,
            Self::Make(make) => Digest::from_bytes(make.challenge),
        }
    }
}

impl Homes {
    /// Has the system open its window, once it can be read what for.
    pub(super) fn has_asked(&mut self, window: Window, acts: &mut Vec<Act>) {
        self.unasked = Some(window);
        self.asks_what_is_said(acts);
    }

    fn asks_what_is_said(&mut self, acts: &mut Vec<Act>) {
        // It goes with what it was for, which may have ended meanwhile.
        let is_asked = self.unasked.as_ref().is_some_and(|it| {
            let challenge = it.challenge();
            let is_its = |request: &Request| request.digest() == challenge;
            self.sign_in.is_asking_for(&challenge)
                || self.is_making_over(&challenge)
                || self.asked().is_some_and(|(_, it)| is_its(it))
        });
        self.unasked.take_if(|_| !is_asked);
        let is_read = self.stands.is_open() && self.surface.shows(Page::is_asked_over);
        if let Some(window) = self.unasked.take_if(|_| is_read) {
            self.asks = Some(window.challenge());
            acts.push(match window {
                Window::Ask(ask) => Act::Ask(ask),
                Window::Make(make) => Act::Make(make),
            });
        }
    }

    /// Takes that window away.
    pub(super) fn has_unasked(&mut self, acts: &mut Vec<Act>) {
        (self.unasked, self.asks) = (None, None);
        acts.push(Act::Unask);
    }

    /// Looks whether it can be read what the system asks for, as anything is
    /// shown or taken away.
    pub(super) fn asks_while_it_is_said(&mut self, now: Now, acts: &mut Vec<Act>) {
        self.asks_what_is_said(acts);
        if self.surface.shows(Page::is_asked_over) {
            return;
        }
        self.asks_no_more(now, acts);
    }

    /// The system asks for no passkey any more, as though its person had closed that.
    pub(super) fn asks_no_more(&mut self, now: Now, acts: &mut Vec<Act>) {
        if let Some(asked) = self.asks {
            self.has_unasked(acts);
            acts.extend(self.came_of(&asked, Err(Ungiven::Closed), now));
        }
    }

    /// What came of the system's asking for a passkey over `challenge`. Of a
    /// question that was taken away nothing comes.
    pub fn given(
        &mut self,
        challenge: &Digest,
        came: Result<Given, Ungiven>,
        now: Now,
    ) -> Vec<Act> {
        self.hears_of_window(challenge, came.map(Came::Given), now)
    }

    /// The same of its having one made.
    pub fn made(
        &mut self,
        challenge: &[u8; 32],
        came: Result<Made, Ungiven>,
        now: Now,
    ) -> Vec<Act> {
        self.hears_of_window(&Digest::from_bytes(*challenge), came.map(Came::Made), now)
    }

    fn hears_of_window(
        &mut self,
        challenge: &Digest,
        came: Result<Came, Ungiven>,
        now: Now,
    ) -> Vec<Act> {
        let asked = self.asks.take_if(|it| it == challenge);
        asked.map_or_else(Vec::new, |it| self.came_of(&it, came, now))
    }

    fn came_of(&mut self, asked: &Digest, came: Result<Came, Ungiven>, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        if self.is_making_over(asked) {
            self.making_hears(asked, came, now, &mut acts);
            return acts;
        }
        let came = match came {
            Ok(Came::Given(given)) => Ok(given),
            // Nobody else has one made.
            Ok(Came::Made(_)) => return acts,
            Err(why) => Err(why),
        };
        if let Some(home) = self.asks_for() {
            self.given_for(&home, came, now, &mut acts);
        } else {
            let done = self.sign_in.given(asked, came, now.wall);
            self.signed(done, now, &mut acts);
        }
        acts
    }
}
