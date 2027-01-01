// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The program's menu: the ways to what is the host's own, by the same names
//! the application's strip has for them, and to signing out. What draws it
//! is the platform's, and what an entry does is `Homes::pressed`.

/// One entry of the menu.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Entry {
    Security,
    Homes,
    /// Takes up again the cards that were set aside.
    Cards,
    /// Has them told of what is new by a notice, and by a number at the icon.
    /// It is ticked where they are.
    Tells,
    SignOut,
}

impl Entry {
    pub const ALL: [Self; 5] = [
        Self::Security,
        Self::Homes,
        Self::Cards,
        Self::Tells,
        Self::SignOut,
    ];

    /// What a press of it is told by.
    pub const fn id(self) -> &'static str {
        match self {
            Self::Security => "security",
            Self::Homes => "homes",
            Self::Cards => "cards",
            Self::Tells => "tells",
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
            (Self::Tells, _) => "Tell me when somebody writes".to_owned(),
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
            [
                "Security",
                "Your CYFRs",
                "No cards waiting",
                "Tell me when somebody writes",
                "Sign out"
            ]
        );
        assert_eq!(labels(1)[2], "1 card waiting");
        assert_eq!(labels(12)[2], "12 cards waiting");
        assert_eq!(
            Entry::ALL.map(|entry| entry.is_live(0)),
            [true, true, false, true, true]
        );
        assert!(Entry::ALL.iter().all(|entry| entry.is_live(1)));
    }
}
