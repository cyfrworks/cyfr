// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which version of an entry an athanor runs, and what may change it.
//!
//! ```text
//! none -- activate --> v, follows -- activate(v2) --> v2, pinned
//!                       `-- remove --> none
//! ```
//!
//! A release advances only what a person left as it was shipped.

use std::cmp::Ordering;

use prima::Revision;
use prima::entry::compare_versions;

/// Whether a newer release changes what runs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Follows {
    /// It runs what each release ships.
    Release,
    /// Its person chose this version.
    Pinned,
}

impl Follows {
    pub(crate) const fn word(self) -> &'static str {
        match self {
            Self::Release => "release",
            Self::Pinned => "pinned",
        }
    }

    pub(crate) fn of(word: &str) -> Option<Self> {
        [Self::Release, Self::Pinned]
            .into_iter()
            .find(|follows| follows.word() == word)
    }
}

/// The one version of an entry an athanor runs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Active {
    pub(crate) version: String,
    pub(crate) follows: Follows,
    /// Its person changed one of the version's defaults.
    pub(crate) customized: bool,
    pub(crate) revision: Revision,
}

/// What a newer shipped version comes to where one is active.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Release {
    /// It runs from now on.
    Advance,
    /// It is held, and its person decides.
    Offer,
    /// It is no later than what runs.
    Keep,
}

impl Active {
    /// The first activation of an entry, as a release ships it.
    pub(crate) fn shipped(version: &str) -> Self {
        Self {
            version: version.to_owned(),
            follows: Follows::Release,
            customized: false,
            revision: Revision(1),
        }
    }

    /// Its person's choice of `version`, which no release changes again.
    /// What they changed of the defaults they keep unless `customized` says
    /// what they are now.
    pub(crate) fn chosen(before: Option<&Self>, version: &str, customized: Option<bool>) -> Self {
        Self {
            version: version.to_owned(),
            follows: Follows::Pinned,
            customized: customized.unwrap_or(before.is_some_and(|it| it.customized)),
            revision: Revision(before.map_or(0, |it| it.revision.0) + 1),
        }
    }

    /// What `shipped` comes to here. `forked` is whether their person made
    /// an entry of their own from it.
    pub(crate) fn met_by(&self, shipped: &str, forked: bool) -> Release {
        if compare_versions(shipped, &self.version) != Ordering::Greater {
            Release::Keep
        } else if self.follows == Follows::Release && !self.customized && !forked {
            Release::Advance
        } else {
            Release::Offer
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_release_advances_only_what_was_left_as_it_shipped() {
        let shipped = Active::shipped("1.0.0");
        assert_eq!(shipped.met_by("1.1.0", false), Release::Advance);
        assert_eq!(shipped.met_by("1.1.0", true), Release::Offer);
        assert_eq!(shipped.met_by("1.0.0", false), Release::Keep);
        assert_eq!(shipped.met_by("1.0.0-rc.1", false), Release::Keep);
        let changed = Active {
            customized: true,
            ..shipped.clone()
        };
        assert_eq!(changed.met_by("1.1.0", false), Release::Offer);
        // Chosen by a person, though it be the version that shipped.
        let chosen = Active::chosen(Some(&shipped), "1.0.0", None);
        assert_eq!(
            (chosen.follows, chosen.revision),
            (Follows::Pinned, Revision(2))
        );
        assert_eq!(chosen.met_by("2.0.0", false), Release::Offer);
    }

    #[test]
    fn what_a_person_changed_outlives_the_version_they_changed_it_in() {
        let first = Active::chosen(None, "1.0.0", Some(true));
        assert!(first.customized);
        assert!(Active::chosen(Some(&first), "2.0.0", None).customized);
        assert!(!Active::chosen(Some(&first), "2.0.0", Some(false)).customized);
        assert_eq!(first.revision, Revision(1));
    }

    #[test]
    fn each_word_is_read_back() {
        for follows in [Follows::Release, Follows::Pinned] {
            assert_eq!(Follows::of(follows.word()), Some(follows));
        }
        assert_eq!(Follows::of("newest"), None);
    }
}
