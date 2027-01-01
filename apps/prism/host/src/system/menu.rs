// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The program's menu: the ways to what is the host's own, to signing out, and
//! to whose each part of the program is that others made. And the menu at the
//! name of the home that is shown, which leads to the others. What draws them is
//! the platform's, and what an entry does is `Homes::pressed` and
//! `Homes::chose`.

use prima::identity::grammar::Home;
use semver::Version;

/// One entry of the menu.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Entry {
    Security,
    Homes,
    /// Takes up again the cards that were set aside.
    Cards,
    /// Leads to the page of the newer release, while there is one.
    Update,
    /// Has them told of what is new by a notice, and by a number at the icon.
    /// It is ticked where they are.
    Tells,
    /// Has the app go on once its window is closed. It is ticked where it does.
    Stays,
    SignOut,
    /// Opens the list of everything of others in the package, with its
    /// licences.
    Licences,
}

impl Entry {
    pub const ALL: [Self; 8] = [
        Self::Security,
        Self::Homes,
        Self::Cards,
        Self::Update,
        Self::Tells,
        Self::Stays,
        Self::SignOut,
        Self::Licences,
    ];

    /// Whether it leads to something in a window of CYFR's own.
    pub const fn opens(self) -> bool {
        match self {
            Self::Security | Self::Homes | Self::Cards | Self::Update | Self::SignOut => true,
            Self::Tells | Self::Stays | Self::Licences => false,
        }
    }

    /// What a press of it is told by.
    pub const fn id(self) -> &'static str {
        match self {
            Self::Security => "security",
            Self::Homes => "homes",
            Self::Cards => "cards",
            Self::Update => "update",
            Self::Tells => "tells",
            Self::Stays => "stays",
            Self::SignOut => "sign_out",
            Self::Licences => "licences",
        }
    }

    /// The entry a press names.
    pub fn of(id: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|entry| entry.id() == id)
    }

    /// What it is called while `waits` is how all stands.
    pub fn label(self, waits: &Waits) -> String {
        match self {
            Self::Security => "Security".to_owned(),
            Self::Homes => "Your CYFRs".to_owned(),
            Self::Cards => match waits.aside {
                0 => "No cards waiting".to_owned(),
                1 => "1 card waiting".to_owned(),
                more => format!("{more} cards waiting"),
            },
            Self::Update => match &waits.newer {
                Some(newer) => update(newer),
                None => "No update waiting".to_owned(),
            },
            Self::Tells => "Show notifications".to_owned(),
            Self::Stays => "Keep running when the window is closed".to_owned(),
            Self::SignOut => "Sign out".to_owned(),
            Self::Licences => "Licences".to_owned(),
        }
    }

    /// Whether it can be pressed then: what leads to something that waits
    /// leads nowhere where nothing does.
    pub const fn is_live(self, waits: &Waits) -> bool {
        match self {
            Self::Cards => waits.aside > 0,
            Self::Update => waits.newer.is_some(),
            Self::Security
            | Self::Homes
            | Self::Tells
            | Self::Stays
            | Self::SignOut
            | Self::Licences => true,
        }
    }
}

/// What waits, as the program's menu says it.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Waits {
    /// How many cards were set aside, of every home.
    pub aside: usize,
    /// How many of them are of another home than the one that is shown. That
    /// one's page counts its own, and knows of no other.
    pub elsewhere: usize,
    /// Whether another home than that one has something new.
    pub is_new_elsewhere: bool,
    /// The newer release there is, for as long as the program is not that one.
    pub newer: Option<Version>,
    /// Whether its person is told of what is new, for which there is a tick.
    pub is_told: bool,
    /// Whether the app goes on once its window is closed, for which there is
    /// another.
    pub stays: bool,
    /// Whether its picture is to be wherever a desktop has a place for it. It is
    /// where its person wants no app that goes on that it is not.
    pub has_picture: bool,
}

impl Waits {
    /// What the program is called over its menu, and in its window's title.
    pub fn head(&self) -> String {
        let cards = match self.elsewhere {
            0 => None,
            1 => Some("1 card waiting".to_owned()),
            more => Some(format!("{more} cards waiting")),
        };
        match (cards, self.is_new_elsewhere) {
            (None, false) => "CYFR".to_owned(),
            (None, true) => "CYFR · New in another CYFR".to_owned(),
            (Some(cards), false) => format!("CYFR · {cards} in another CYFR"),
            (Some(cards), true) => format!("CYFR · {cards} · New in another CYFR"),
        }
    }
}

/// What leads to the page of the release `newer`, in either menu.
pub fn update(newer: &Version) -> String {
    format!("Update to {newer}…")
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
    /// The page of the newer release there is.
    Update,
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
    fn what_waits_is_said_and_led_to_and_else_it_says_that_nothing_does() {
        let labels = |waits: &Waits| Entry::ALL.map(|entry| entry.label(waits));
        let live = |waits: &Waits| Entry::ALL.map(|entry| entry.is_live(waits));
        let mut waits = Waits::default();
        assert_eq!(
            labels(&waits),
            [
                "Security",
                "Your CYFRs",
                "No cards waiting",
                "No update waiting",
                "Show notifications",
                "Keep running when the window is closed",
                "Sign out",
                "Licences"
            ]
        );
        assert_eq!(
            live(&waits),
            [true, true, false, false, true, true, true, true]
        );
        assert_eq!(waits.head(), "CYFR");
        waits = Waits {
            aside: 1,
            elsewhere: 1,
            is_new_elsewhere: false,
            newer: Some(Version::new(2, 2, 0)),
            is_told: true,
            stays: true,
            has_picture: true,
        };
        assert_eq!(labels(&waits)[2..4], ["1 card waiting", "Update to 2.2.0…"]);
        assert_eq!(live(&waits), [true; 8]);
        assert_eq!(waits.head(), "CYFR · 1 card waiting in another CYFR");
        (waits.aside, waits.elsewhere) = (12, 11);
        assert_eq!(labels(&waits)[2], "12 cards waiting");
        assert_eq!(waits.head(), "CYFR · 11 cards waiting in another CYFR");
        waits.is_new_elsewhere = true;
        let both = "CYFR · 11 cards waiting · New in another CYFR";
        assert_eq!(waits.head(), both);
        waits.elsewhere = 0;
        assert_eq!(waits.head(), "CYFR · New in another CYFR");
    }
}
