// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The menu at the name of the home that is shown. The application asks for
//! it and learns that it is gone, and nothing of what stood in it: that there
//! are other homes is the host's to know. The platform draws it, and it is no
//! page of the system surface: whatever that has to ask comes in its place.

use super::{Act, Homes};
use crate::bridge::{FormEnd, Reply};
use crate::outside::Now;
use crate::realm::Asker;
use crate::system::menu::{Choice, Offer};
use crate::system::page::Note;

impl Homes {
    /// The lines of it as all stands now: each home by its name, how many of
    /// its cards wait, and an ellipsis where it needs something of its person
    /// before it can be shown, which the list of them says.
    fn lines(&self) -> Vec<Offer> {
        let rows: Vec<_> = self.listed().collect();
        let mut lines: Vec<Offer> = rows
            .iter()
            .map(|(_, it)| {
                let is_alone = rows.iter().filter(|(_, of)| of.name == it.name).count() == 1;
                let mut label = it.name.clone();
                if !is_alone {
                    label += &format!(" ({})", it.home.host());
                }
                match self.surface.waiting(&it.home) {
                    0 => {}
                    waiting => label += &format!(" · {waiting} waiting"),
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
        lines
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
            Some(_) => self.open_switcher(now),
        });
        acts
    }
}
