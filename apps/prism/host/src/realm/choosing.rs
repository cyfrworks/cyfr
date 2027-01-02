// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The menu at the name of the home that is shown. The application asks for
//! it and learns that it is gone, and nothing of what stood in it: that there
//! are other homes is the host's to know. The platform draws it, and it is no
//! page of the system surface: whatever that has to ask comes in its place.

use prima::link::is_private_host;

use super::{Act, Enrolled, Homes};
use crate::bridge::{FormEnd, Reply};
use crate::outside::Now;
use crate::realm::Asker;
use crate::system::menu::{self, Choice, Offer, Waits};
use crate::system::page::Note;

/// How the name ends that a home has by its private link.
const PRIVATE: &str = ".localhost";

impl Homes {
    /// The lines of it as all stands now: each home by its name, how many of
    /// its cards wait, whether another than the one that is shown has something
    /// new, and an ellipsis where it needs something of its person
    /// before it can be shown, which the list of them says.
    fn lines(&self) -> Vec<Offer> {
        let mut lines: Vec<Offer> = self
            .listed()
            .map(|(_, it)| {
                let mut label = self.told_apart(it);
                match self.surface.waiting(&it.home) {
                    0 => {}
                    1 => label += " · 1 card waiting",
                    waiting => label += &format!(" · {waiting} cards waiting"),
                }
                if self.is_new_beside(it) {
                    label += " · New";
                }
                if !self.is_open_to(&it.home) {
                    label += "…";
                }
                Offer {
                    choice: Choice::Home(it.home.clone()),
                    label,
                    is_shown: self.shown() == Some(&it.home),
                }
            })
            .collect();
        lines.push(Offer::new(Choice::Add, "Add a CYFR…"));
        lines.push(Offer::new(Choice::All, "Your CYFRs…"));
        if let Some(newer) = self.update_waits() {
            lines.push(Offer::new(Choice::Update, menu::update(newer)));
        }
        lines
    }

    /// What `it` is called, with its address where another has that name too: one
    /// that nobody named is called by its host, and one computer may have several.
    /// That of one by its private link says nothing to anybody but by its end,
    /// which tells it from the next.
    pub(super) fn told_apart(&self, it: &Enrolled) -> String {
        let is_alone = self.listed().filter(|(_, of)| of.name == it.name).count() == 1;
        if is_alone {
            return it.name.clone();
        }
        let shown = it.routes.shown();
        let key = shown.host().strip_suffix(PRIVATE);
        let key = key.filter(|_| is_private_host(shown.host()));
        let end = key.and_then(|key| key.get(key.len().checked_sub(4)?..));
        let apart = match end {
            Some(end) => format!("{end}, by private link"),
            None => {
                let (_, address) = shown.as_str().split_once("://").unwrap_or_default();
                address.to_owned()
            }
        };
        format!("{} ({apart})", it.name)
    }

    /// What waits, for the program's own menu.
    pub fn what_waits(&self) -> Waits {
        let beside = |home| self.surface.aside_beside(home);
        Waits {
            aside: self.surface.aside(),
            elsewhere: self.shown().map_or(0, beside),
            is_new_elsewhere: self.shown().is_some()
                && self.homes.iter().any(|it| self.is_new_beside(it)),
            newer: self.update_waits().cloned(),
            is_told: self.gives_notices(),
            stays: self.stays(),
            has_picture: self.kept.stays != Some(false),
        }
    }

    /// What the application's window is called: by the home that is shown. It
    /// stands where others see it: of the cards that wait elsewhere it says how
    /// many, and neither what they ask nor at which home, and of what is new
    /// there that there is something.
    pub fn title(&self) -> String {
        let head = self.what_waits().head();
        match self.shown().and_then(|home| self.at(home)) {
            // One that nobody named, and that no address names, is a CYFR.
            Some(at) if self.told_apart(&self.homes[at]) != "CYFR" => {
                format!("{} · {head}", self.told_apart(&self.homes[at]))
            }
            _ => head,
        }
    }

    /// Whether `home` can be shown just so: it let this device in, and its
    /// application was not given up.
    fn is_open_to(&self, home: &prima::identity::grammar::Home) -> bool {
        let note = self.at(home).map(|at| self.homes[at].note.as_ref());
        let is_well = note.is_some_and(|note| note.is_none_or(Note::is_for_now));
        is_well && !self.is_given_up(home)
    }

    /// The application asks for the menu, as its person pressed the name.
    pub(super) fn offers(&mut self, asker: Asker, acts: &mut Vec<Act>) {
        self.closes_menu(acts);
        self.offering = Some(asker);
        acts.push(Act::Menu(self.lines()));
    }

    /// Whoever asked for the menu learns that it is gone.
    fn closes_menu(&mut self, acts: &mut Vec<Act>) {
        if let Some(asker) = self.offering.take() {
            self.reply(asker, &Reply::Form(FormEnd::Closed), acts);
        }
    }

    /// The person chose a line of the menu, or it is gone and they chose none.
    pub fn chose(&mut self, choice: Option<Choice>, now: Now) -> Vec<Act> {
        let mut acts = Vec::new();
        self.closes_menu(&mut acts);
        acts.extend(match choice {
            None => Vec::new(),
            Some(Choice::Home(home)) if self.is_open_to(&home) => self.show(&home, now),
            Some(Choice::Add) => self.opens_homes(true, now),
            Some(Choice::Update) => self.asks_update(now),
            Some(Choice::Home(_) | Choice::All) => self.open_switcher(now),
        });
        acts
    }
}
