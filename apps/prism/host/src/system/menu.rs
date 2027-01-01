// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The program's menu: the ways to what is the host's own, and to signing
//! out. And the menu at the name of the home that is shown, which leads to
//! the others. What draws them is the platform's, and what an entry does is
//! `Homes::pressed` and `Homes::chose`.

use prima::identity::grammar::Home;

/// One entry of the menu.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Entry {
    Security,
    Homes,
    /// Takes up again the cards that were set aside.
    Cards,
    SignOut,
}

impl Entry {
    pub const ALL: [Self; 4] = [Self::Security, Self::Homes, Self::Cards, Self::SignOut];

    /// What a press of it is told by.
    pub const fn id(self) -> &'static str {
        match self {
            Self::Security => "security",
            Self::Homes => "homes",
            Self::Cards => "cards",
            Self::SignOut => "sign_out",
        }
    }

    /// The entry a press names.
    pub fn of(id: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|entry| entry.id() == id)
    }

    /// What it is called while `aside` cards wait that were set aside.
    pub fn label(self, aside: usize) -> String {
        match (self, aside) {
            (Self::Security, _) => "Security".to_owned(),
            (Self::Homes, _) => "Your CYFRs".to_owned(),
            (Self::SignOut, _) => "Sign out".to_owned(),
            (Self::Cards, 0) => "No cards waiting".to_owned(),
            (Self::Cards, 1) => "1 card waiting".to_owned(),
            (Self::Cards, more) => format!("{more} cards waiting"),
        }
    }

    /// Whether it can be pressed then: there is nothing to take up where
    /// nothing was set aside.
    pub const fn is_live(self, aside: usize) -> bool {
        !matches!(self, Self::Cards) || aside > 0
    }
}

/// What the program is called over that menu, and in its window's title, while
/// `elsewhere` cards wait that were set aside and are of another home than the
/// one that is shown.
pub fn head(elsewhere: usize) -> String {
    match elsewhere {
        0 => "CYFR".to_owned(),
        1 => "CYFR · 1 card waiting elsewhere".to_owned(),
        more => format!("CYFR · {more} cards waiting elsewhere"),
    }
}

/// What is chosen in the menu at the name of the home that is shown. A page
/// can have that menu come up under a press that was meant for something else:
/// so nothing in it takes anything away, and signing out is none of it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Choice {
    /// To show this home.
    Home(Home),
    /// To add one.
    Add,
    /// All of them, to name one or to take one out.
    All,
}

/// One line of that menu.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Offer {
    pub choice: Choice,
    pub label: String,
    /// Whether it is the home that is shown.
    pub is_shown: bool,
}

impl Offer {
    pub(crate) fn new(choice: Choice, label: impl Into<String>) -> Self {
        Self {
            choice,
            label: label.into(),
            is_shown: false,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_entry_is_known_by_its_own_id_and_no_other() {
        for entry in Entry::ALL {
            assert_eq!(Entry::of(entry.id()), Some(entry));
        }
        assert_eq!(Entry::of("quit"), None);
    }

    #[test]
    fn the_cards_that_wait_are_counted_and_nothing_else_is() {
        let labels = |aside| Entry::ALL.map(|entry| entry.label(aside));
        assert_eq!(
            labels(0),
            ["Security", "Your CYFRs", "No cards waiting", "Sign out"]
        );
        assert_eq!(labels(1)[2], "1 card waiting");
        assert_eq!(labels(12)[2], "12 cards waiting");
        assert_eq!(
            Entry::ALL.map(|entry| entry.is_live(0)),
            [true, true, false, true]
        );
        assert!(Entry::ALL.iter().all(|entry| entry.is_live(1)));
    }
}
