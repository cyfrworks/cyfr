// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! By which ways one home is reached, and which of them it is gone to by.
//!
//! **A home is one, whichever way leads to it**: whoever is at the end of one
//! has to show the home's own key (`whose`). So what a home says of its ways
//! (`prima::device::wire::Ways`) is only where to look, and is believed of
//! nothing else. Nor does a link that its person pasted take the place of one
//! that works before this device came in by it.
//!
//! **Another way is another session.** So the one in use is left only once it is
//! lost and a try to have it back came to nothing, however often the home tells
//! of others. Then the next is tried. A way that the home does not let the device
//! in by came to nothing, whatever answers there.
//!
//! **What its person gave comes first,** after a lock and at the next start too:
//! this computer before all, which refuses at once where no home is there, then
//! the one of the others that worked last, then the other addresses, the link.
//! What the home alone told is gone to only once all of them
//! are lost. So a home that is reached by its link does not learn where its
//! person is for having told an address, and an old copy of a home that was met
//! once is not what the app begins with. Nor is such an address the home's for
//! whoever adds it.
//!
//! **What lets a person in goes by the way that it came with,** and by no other:
//! for as long as a home is brought it, that is its one way.
//!
//! **No home sends this device around.** Of the ways that it alone told, no more
//! than `NEW_WAYS` are gone to in `NEW_WAYS_IN_MS`. That is counted for the home.
//! Neither another telling nor another start begins it anew.

use prima::device::wire::Ways;
use prima::identity::grammar::Home;
use prima::link::is_private_host;
use prima::net::{Leads, is_this_computer, leads};

use crate::by_link::{ByLink, home_of};
use crate::outside::{Millis, Wall};

/// How many ways a home may have a device go to that nobody else gave it, in
/// how long.
const NEW_WAYS: usize = 4;
const NEW_WAYS_IN_MS: Millis = 60 * 60_000;

/// One way to a home.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Route {
    Address {
        home: Home,
        /// Whether the home alone told of it, and its person did not give it.
        is_told: bool,
    },
    Link(ByLink),
}

impl Route {
    /// The address that the home has there, which is asked and signed for.
    pub fn home(&self) -> Home {
        match self {
            Self::Address { home, .. } => home.clone(),
            Self::Link(by) => home_of(&by.link),
        }
    }

    /// Whether both are the same way, whoever gave it.
    fn is_as(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Link(by), Self::Link(other)) => by == other,
            (Self::Address { home, .. }, Self::Address { home: other, .. }) => home == other,
            (_, _) => false,
        }
    }

    /// What it is counted by.
    fn name(&self) -> &str {
        match self {
            Self::Address { home, .. } => home.as_str(),
            Self::Link(by) => by.link.as_str(),
        }
    }
}

/// A way that the home alone told and that was gone to, and when.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Asked {
    pub way: String,
    pub at: Wall,
}

/// What is known of the ways to a home, beside the address it is here by.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Places {
    /// Where its person found it too.
    pub also: Vec<Home>,
    /// Its link: the one that this device came in by last, or the first there
    /// was.
    pub link: Option<ByLink>,
    /// Whether the home alone told of that link, and nobody came in by it yet.
    pub is_link_told: bool,
    /// What the home told last.
    pub told: Option<Ways>,
    /// The address the home has by the way that worked last.
    pub last: Option<Home>,
    pub asked: Vec<Asked>,
}

impl Places {
    /// The one way that `link` is.
    pub(crate) fn by(link: Option<ByLink>) -> Self {
        Self {
            link,
            ..Self::default()
        }
    }

    /// The addresses that its person gave, the home being here by `name`.
    fn given<'a>(&'a self, name: &'a Home) -> impl Iterator<Item = &'a Home> {
        let all = std::iter::once(name).chain(&self.also);
        all.filter(|it| !is_private_host(it.host()))
    }

    /// Whether any way leads to the home that is here by `name`.
    pub(crate) fn lead_to(&self, name: &Home) -> bool {
        self.link.is_some() || !self.addresses(name).is_empty()
    }

    /// Every address of the home, in the order they are taken.
    fn addresses(&self, name: &Home) -> Vec<Route> {
        let is_private = |it: &&Home| leads(it.host()) == Leads::Private;
        let first = self.given(name).find(is_private).unwrap_or(name);
        let told = self.told.iter().flat_map(|it| it.open_to(first));
        let (here, elsewhere): (Vec<_>, Vec<_>) =
            self.given(name).partition(|it| is_this_computer(it.host()));
        let given = here.into_iter().chain(elsewhere).map(|it| (it, false));
        let mut all: Vec<Route> = Vec::new();
        for (home, is_told) in given.chain(told.map(|it| (it, true))) {
            let home = home.clone();
            let route = Route::Address { home, is_told };
            if !all.iter().any(|it| it.is_as(&route)) {
                all.push(route);
            }
        }
        all
    }
}

pub(crate) struct Routes {
    /// The address that the home is here by, as its person added it.
    home: Home,
    pub places: Places,
    /// A link that its person pasted, where another works or did: it takes that
    /// one's place once this device came in by it.
    pasted: Option<ByLink>,
    /// The one it is gone to by, or was last. None where the first is next.
    by: Option<Route>,
    /// Whether the home's page is read by that, which is the first half of a try.
    is_looked_at: bool,
    /// Whether the home did not let the device in by it since it was last gone to.
    is_missed: bool,
    /// The ways before that one that came to nothing since the home let the device
    /// in, or since the round began.
    tried: Vec<Route>,
}

impl Routes {
    pub(crate) fn to(home: Home, places: Places) -> Self {
        let mut routes = Self {
            home,
            places,
            pasted: None,
            by: None,
            is_looked_at: false,
            is_missed: false,
            tried: Vec::new(),
        };
        routes.begins_anew();
        routes
    }

    /// Every way there is, in the order they are taken.
    fn all(&self) -> Vec<Route> {
        let Places { link, told, .. } = &self.places;
        let mut all = self.places.addresses(&self.home);
        // What the home told of its link is gone by with the same key.
        let told = told.as_ref().and_then(|it| it.link.clone());
        let told = link
            .as_ref()
            .zip(told)
            .map(|(by, link)| ByLink { link, ..by.clone() });
        for by in [link.clone(), self.pasted.clone(), told] {
            let route = by.map(Route::Link);
            all.extend(route.filter(|route| !all.iter().any(|it| it.is_as(route))));
        }
        // What its person gave, this computer before all and then the one of these
        // that worked last, and then what the home alone told.
        let is_here = |it: &Home| is_this_computer(it.host());
        let is_last = |it: &Home| self.places.last.as_ref() == Some(it);
        all.sort_by_key(|it| {
            let home = it.home();
            (self.is_told(it), !is_here(&home), !is_last(&home))
        });
        all
    }

    /// Whether its person gave this address for it.
    pub(crate) fn is_given(&self, home: &Home) -> bool {
        self.home == *home || self.places.also.contains(home)
    }

    /// Whether nobody but the home gave this one, and nobody came in by it.
    fn is_told(&self, route: &Route) -> bool {
        match route {
            Route::Address { is_told, .. } => *is_told,
            Route::Link(by) => {
                let is_kept = self.places.link.as_ref() == Some(by);
                let is_given = is_kept && !self.places.is_link_told;
                !is_given && self.pasted.as_ref() != Some(by)
            }
        }
    }

    /// Whether it may be gone to now. By a clock that was put back nothing is
    /// counted for longer than that.
    fn is_open(&self, route: &Route, now: Wall) -> bool {
        let is_since = |it: &&Asked| now.abs_diff(it.at) < NEW_WAYS_IN_MS;
        let mut since = self.places.asked.iter().filter(is_since);
        !self.is_told(route)
            || since.clone().count() < NEW_WAYS
            || since.any(|it| it.way == route.name())
    }

    /// It is gone to now, which counts where the home told of it.
    fn counts(&mut self, route: &Route, now: Wall) {
        if !self.is_told(route) {
            return;
        }
        let asked = &mut self.places.asked;
        asked.retain(|it| now.abs_diff(it.at) < NEW_WAYS_IN_MS);
        if !asked.iter().any(|it| it.way == route.name()) {
            let way = route.name().to_owned();
            asked.push(Asked { way, at: now });
        }
    }

    /// The ways that are left to try, as the one in use came to nothing.
    fn left(&self, now: Wall) -> impl Iterator<Item = Route> {
        let mut left = self.all();
        let was_tried = |it: &Route| self.by.iter().chain(&self.tried).any(|by| by.is_as(it));
        left.retain(|it| !was_tried(it) && self.is_open(it, now));
        left.into_iter()
    }

    /// The home is gone to now: by the way in use where the home let the device in
    /// by it, else by the next. Answers that, and whether it is another than
    /// before. Where it is brought something, that goes by `only` this one.
    pub(crate) fn goes(&mut self, only: Option<Route>, now: Wall) -> (Route, bool) {
        let was_missed = std::mem::replace(&mut self.is_missed, true);
        // What was there is tried once more, though it is told no more. A link that
        // is off, or whose key is another's, is not.
        let is_there = |by: &Route| {
            matches!(by, Route::Address { .. }) || self.all().iter().any(|it| it.is_as(by))
        };
        let again = self.by.clone().filter(|by| !was_missed && is_there(by));
        let next = only.or(again).unwrap_or_else(|| {
            let next = self.left(now).next();
            if next.is_some() {
                self.tried.extend(self.by.clone());
            } else {
                // Each came to nothing: the round begins anew.
                self.tried.clear();
            }
            let mut all = self.all().into_iter();
            let next = next.or_else(|| all.find(|it| self.is_open(it, now)));
            let next = next.unwrap_or_else(|| self.by());
            self.counts(&next, now);
            next
        });
        let before = self.by.replace(next.clone());
        let is_another = before.is_some_and(|it| !it.is_as(&next));
        (next, is_another)
    }

    /// The home's page is read first, and then it is dialed: both are one try, by
    /// one way.
    pub(crate) fn looks(&mut self) {
        self.is_looked_at = true;
    }

    /// Whether what is dialed now goes on with a try that began with the page.
    pub(crate) fn goes_on(&mut self) -> bool {
        std::mem::take(&mut self.is_looked_at)
    }

    /// The home let the device in by the way in use, or has it wait there. What
    /// is kept of the ways is another from then on, where this says so.
    pub(crate) fn met(&mut self) -> bool {
        self.is_missed = false;
        self.tried.clear();
        let Some(by) = self.by.clone() else {
            return false;
        };
        let before = self.places.clone();
        self.places.last = Some(by.home());
        if let Route::Link(by) = by {
            self.pasted.take_if(|it| *it == by);
            (self.places.link, self.places.is_link_told) = (Some(by), false);
        }
        self.places != before
    }

    /// Nobody gets further by the way in use, whoever was met by it.
    pub(crate) fn misses(&mut self) {
        self.is_missed = true;
    }

    /// Whether another way is left that may lead there, as this one came to
    /// nothing.
    pub(crate) fn has_more(&self, now: Wall) -> bool {
        self.left(now).next().is_some()
    }

    /// The next way is the first that its person gave.
    pub(crate) fn begins_anew(&mut self) {
        (self.is_looked_at, self.is_missed) = (false, false);
        self.tried.clear();
        self.by = self.all().into_iter().find(|it| !self.is_told(it));
    }

    /// The next way is this one.
    pub(crate) fn begins_by(&mut self, route: Route) {
        self.begins_anew();
        self.by = Some(route);
    }

    /// The first of the ways. Where there is none, it is the name that nobody is
    /// reached at.
    fn first(&self) -> Route {
        let none = || Route::Address {
            home: self.home.clone(),
            is_told: false,
        };
        self.all().into_iter().next().unwrap_or_else(none)
    }

    /// The way in use, or the one that is next.
    pub(crate) fn by(&self) -> Route {
        self.by.clone().unwrap_or_else(|| self.first())
    }

    /// The address a person is told, and that a browser opens: the one that
    /// worked last, or the one they gave. Where neither is one for a browser, it
    /// is the name that the link gives.
    pub(crate) fn shown(&self) -> &Home {
        let worked = self.places.last.as_ref();
        let worked = worked.filter(|it| !is_private_host(it.host()));
        let given = || self.places.given(&self.home).next();
        worked.or_else(given).unwrap_or(&self.home)
    }

    /// The home told its ways, which are its newest. A link of its that is off is
    /// gone by no more.
    pub(crate) fn tells(&mut self, ways: Ways) {
        let has_link = ways.link.is_some();
        self.places.told = Some(ways);
        if !has_link && !self.places.addresses(&self.home).is_empty() {
            self.drops_link();
        }
        self.keeps_one();
    }

    /// Nobody goes by the link any more, nor by the key that this device had
    /// there.
    pub(crate) fn drops_link(&mut self) {
        (self.places.link, self.places.is_link_told) = (None, false);
        self.pasted = None;
        self.keeps_one();
    }

    /// The address that the home is at now is kept as its person's, where no
    /// other way is left.
    fn keeps_one(&mut self) {
        if !self.places.lead_to(&self.home)
            && let Some(Route::Address { home, .. }) = &self.by
            && !is_private_host(home.host())
        {
            self.places.also.push(home.clone());
        }
    }

    /// There is a key for the link that the home told.
    pub(crate) fn has_key_for(&mut self, by: ByLink) {
        (self.places.link, self.places.is_link_told) = (Some(by), true);
    }

    /// Its person found it by this way too. Where that is a link and there is
    /// another, this one has to work first, and it is answered.
    pub(crate) fn finds(&mut self, route: Route) -> Option<Route> {
        match route {
            Route::Address { home, .. } => {
                if !self.places.given(&self.home).any(|it| *it == home) {
                    self.places.also.push(home);
                }
                None
            }
            Route::Link(by) if self.places.link.as_ref().is_some_and(|it| *it != by) => {
                self.pasted = Some(by.clone());
                Some(Route::Link(by))
            }
            Route::Link(by) => {
                (self.places.link, self.places.is_link_told) = (Some(by), false);
                None
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use prima::device::whose::HomeKey;
    use prima::link::{PeerKey, PlainLink};

    use super::*;
    use crate::by_link::TunnelKey;

    const HERE: &str = "http://localhost:4000";
    const ALICE: &str = "https://alice.example";

    fn home(text: &str) -> Home {
        Home::parse(text).unwrap()
    }

    fn link(address: &str) -> PlainLink {
        let port = 4_000.try_into().unwrap();
        PlainLink::of(port, address, HomeKey::of([7; 32])).unwrap()
    }

    fn by_link(address: &str) -> ByLink {
        ByLink {
            link: link(address),
            key: TunnelKey::parse(&"1f".repeat(32)).unwrap(),
            own: PeerKey::parse(&"5e".repeat(32)).unwrap(),
        }
    }

    fn ways(addresses: &[&str], link: Option<PlainLink>) -> Ways {
        Ways {
            at: 1,
            addresses: addresses.iter().map(|it| home(it)).collect(),
            link,
        }
    }

    /// Where the home is gone to next, in short.
    fn goes(routes: &mut Routes, now: Wall) -> String {
        match routes.goes(None, now).0 {
            Route::Address { home, .. } => home.as_str().to_owned(),
            Route::Link(by) => by.link.as_str().split('/').nth(5).unwrap().to_owned(),
        }
    }

    fn of_alice(places: Places) -> Routes {
        Routes::to(home(ALICE), places)
    }

    #[test]
    fn this_computer_comes_first_and_the_link_last() {
        let told = ["https://new.example", "https://two.example"];
        let mut routes = of_alice(Places {
            also: vec![home(HERE)],
            link: Some(by_link("tcA")),
            told: Some(ways(&told, Some(link("tcB")))),
            ..Places::default()
        });
        // Each comes to nothing, and the round begins anew.
        let round = [HERE, ALICE, "tcA", told[0], told[1], "tcB", HERE];
        assert_eq!(round.map(|_| goes(&mut routes, 0)), round);
    }

    /// A lock, a sleep and another start begin with what its person gave: the one
    /// of these that worked last, whatever the home told since.
    #[test]
    fn what_its_person_gave_is_tried_first() {
        let places = Places {
            also: vec![home("https://two.example")],
            link: Some(by_link("tcA")),
            ..Places::default()
        };
        let mut routes = of_alice(places);
        let round = [ALICE, "https://two.example"];
        assert_eq!(round.map(|_| goes(&mut routes, 0)), round);
        assert!(routes.met(), "which is kept");
        assert!(!routes.met());
        routes.begins_anew();
        assert_eq!(goes(&mut routes, 0), "https://two.example");
        // The home is met at an address that it told, once.
        routes.tells(ways(&["https://copy.example"], Some(link("tcA"))));
        let round = [ALICE, "tcA", "https://copy.example"];
        assert_eq!(round.map(|_| goes(&mut routes, 0)), round);
        routes.met();
        assert_eq!(routes.shown(), &home("https://copy.example"));
        routes.begins_anew();
        assert_eq!(goes(&mut routes, 0), ALICE);
        let mut again = of_alice(routes.places.clone());
        assert_eq!(goes(&mut again, 0), ALICE);
    }

    /// Whoever sits at the computer that their home runs on goes there by no relay,
    /// whatever has worked meanwhile.
    #[test]
    fn this_computer_is_tried_before_what_worked_last() {
        let places = Places {
            also: vec![home(ALICE)],
            link: Some(by_link("tcA")),
            ..Places::default()
        };
        let mut routes = Routes::to(home(HERE), places);
        let round = [HERE, ALICE, "tcA"];
        assert_eq!(round.map(|_| goes(&mut routes, 0)), round);
        routes.met();
        routes.begins_anew();
        let round = [HERE, "tcA", ALICE];
        assert_eq!(round.map(|_| goes(&mut routes, 0)), round);
    }

    /// A link that the home told takes the place of the one before once it works:
    /// that one is over then.
    #[test]
    fn a_link_that_is_told_takes_the_place_of_another_once_it_works() {
        let by = by_link("tcA");
        let mut routes = Routes::to(home_of(&by.link), Places::by(Some(by)));
        routes.tells(ways(&[], Some(link("tcB"))));
        let round = ["tcA", "tcB"];
        assert_eq!(round.map(|_| goes(&mut routes, 0)), round);
        assert_eq!(routes.places.link, Some(by_link("tcA")));
        routes.met();
        assert_eq!(routes.places.link, Some(by_link("tcB")));
        routes.begins_anew();
        assert_eq!(goes(&mut routes, 0), "tcB");
    }

    /// The link that its person gave is theirs, though the home tells it too: no
    /// address that it tells makes it wait.
    #[test]
    fn a_link_that_its_person_gave_is_counted_by_nobody() {
        let by = by_link("tcA");
        let mut routes = Routes::to(home_of(&by.link), Places::by(Some(by)));
        goes(&mut routes, 0);
        routes.met();
        let told: Vec<String> = (0..4)
            .map(|nth| format!("https://t{nth}.example"))
            .collect();
        let told: Vec<&str> = told.iter().map(String::as_str).collect();
        routes.tells(ways(&told, Some(link("tcA"))));
        let round: Vec<String> = (0..11).map(|_| goes(&mut routes, 0)).collect();
        assert_eq!(
            round.iter().filter(|it| *it == "tcA").count(),
            3,
            "{round:?}"
        );
    }

    /// What lets a person in goes by one way for as long as it is brought.
    #[test]
    fn what_is_brought_goes_by_its_own_way_alone() {
        let mut routes = of_alice(Places::by(Some(by_link("tcA"))));
        routes.tells(ways(&["https://one.example"], None));
        let only = Route::Address {
            home: home(ALICE),
            is_told: false,
        };
        routes.begins_by(only.clone());
        for _ in 0..3 {
            assert_eq!(routes.goes(Some(only.clone()), 0), (only.clone(), false));
        }
        assert_eq!(goes(&mut routes, 0), "https://one.example");
    }

    #[test]
    fn another_way_is_taken_only_once_the_one_in_use_is_lost() {
        let mut routes = of_alice(Places::default());
        assert!(!routes.goes(None, 0).1);
        routes.met();
        for address in ["https://one.example", "https://two.example"] {
            routes.tells(ways(&[address], None));
            assert_eq!(routes.shown(), &home(ALICE));
            // It was lost, and is there again.
            let again = Route::Address {
                home: home(ALICE),
                is_told: false,
            };
            assert_eq!(routes.goes(None, 0), (again, false));
            routes.met();
        }
        // It is lost, and the try to have it back comes to nothing.
        routes.goes(None, 0);
        assert!(routes.has_more(0));
        let (next, is_another) = routes.goes(None, 0);
        assert_eq!(
            (next.home(), is_another),
            (home("https://two.example"), true)
        );
        assert!(!routes.has_more(0));
        // Of an address that nobody came in at nothing is said.
        assert_eq!(routes.shown(), &home(ALICE));
        routes.met();
        assert_eq!(routes.shown(), &home("https://two.example"));
    }

    /// A way that is told no more is not gone to again, but to have back what
    /// was there.
    #[test]
    fn a_way_that_is_told_no_more_is_left_once_it_is_lost() {
        let mut routes = of_alice(Places::default());
        routes.tells(ways(&["https://one.example"], None));
        let there = [ALICE, "https://one.example"];
        assert_eq!(there.map(|_| goes(&mut routes, 0)), there);
        routes.met();
        routes.tells(ways(&["https://two.example"], None));
        let round = ["https://one.example", ALICE, "https://two.example"];
        assert_eq!(round.map(|_| goes(&mut routes, 0)), round);
    }

    /// However many ways a home tells, and however often: nobody is asked for it
    /// but a few, and its own person's ways are gone to all the while.
    #[test]
    fn a_home_has_a_device_go_to_a_few_new_ways_and_no_more() {
        let begun = 1_790_000_000_000;
        let mut routes = of_alice(Places::default());
        let mut asked = std::collections::BTreeSet::new();
        for nth in 0..40_u64 {
            routes.tells(ways(&[&format!("https://t{nth}.example")], None));
            for _ in 0..3 {
                asked.insert(goes(&mut routes, begun + nth));
            }
            // The next start counts on.
            routes = of_alice(routes.places.clone());
        }
        assert!(asked.remove(ALICE));
        assert_eq!(asked.len(), NEW_WAYS, "{asked:?}");
        // What was told is gone to later, and where the clock was put back.
        for now in [begun + NEW_WAYS_IN_MS + 40, 5] {
            let mut routes = of_alice(routes.places.clone());
            let round = [goes(&mut routes, now), goes(&mut routes, now)];
            assert!(
                round.contains(&"https://t39.example".to_owned()),
                "{round:?}"
            );
        }
        // So is a link, which names a relay. One that its person gave is not
        // counted, nor is one that this device came in by.
        let mut routes = of_alice(Places::by(Some(by_link("tcA"))));
        let mut asked = std::collections::BTreeSet::new();
        for nth in 0..40 {
            routes.tells(ways(&[], Some(link(&format!("tcB{nth}")))));
            asked.extend([0; 3].map(|now| goes(&mut routes, now)));
        }
        assert!(asked.remove(ALICE) && asked.remove("tcA"));
        assert_eq!(asked.len(), NEW_WAYS, "{asked:?}");
        routes.finds(Route::Link(by_link("tcC")));
        let round = [0; 3].map(|now| goes(&mut routes, now));
        assert!(round.contains(&"tcC".to_owned()), "{round:?}");
    }

    /// The first link of a home that was found at an address is the home's own
    /// word.
    #[test]
    fn a_link_that_a_home_told_first_is_counted_too() {
        let mut routes = of_alice(Places::default());
        let told: Vec<String> = (0..4)
            .map(|nth| format!("https://t{nth}.example"))
            .collect();
        let told: Vec<&str> = told.iter().map(String::as_str).collect();
        routes.tells(ways(&told, Some(link("tcA"))));
        routes.has_key_for(by_link("tcA"));
        let round: Vec<String> = (0..12).map(|_| goes(&mut routes, 0)).collect();
        assert!(!round.contains(&"tcA".to_owned()), "{round:?}");
        assert!(told.iter().all(|it| round.iter().any(|gone| gone == it)));
    }

    /// A private address is gone to only for a person who found the home in such
    /// a network.
    #[test]
    fn a_private_network_is_gone_to_where_its_person_was_first() {
        let told = || Some(ways(&["https://192.168.1.10:8443"], None));
        for (first, goes_there) in [(ALICE, false), ("https://10.0.0.2", true)] {
            let places = Places {
                told: told(),
                ..Places::default()
            };
            let routes = Routes::to(home(first), places);
            let there = home("https://192.168.1.10:8443");
            let leads_there = routes.all().iter().any(|it| it.home() == there);
            assert_eq!(leads_there, goes_there);
        }
    }

    /// Whoever pastes a link that leads nowhere has the one that works all the
    /// while.
    #[test]
    fn a_link_that_is_pasted_takes_the_place_of_another_once_it_works() {
        let mut routes = of_alice(Places::by(Some(by_link("tcA"))));
        let pasted = Route::Link(by_link("tcB"));
        assert_eq!(routes.finds(pasted.clone()), Some(pasted.clone()));
        assert_eq!(routes.places.link, Some(by_link("tcA")));
        routes.begins_by(pasted);
        let round = ["tcB", ALICE, "tcA", ALICE, "tcA", "tcB"];
        assert_eq!(round.map(|_| goes(&mut routes, 0)), round);
        assert_eq!(routes.places.link, Some(by_link("tcA")));
        routes.met();
        assert_eq!(routes.places.link, Some(by_link("tcB")));
        let round = ["tcB", ALICE, "tcB"];
        assert_eq!(round.map(|_| goes(&mut routes, 0)), round);
    }

    #[test]
    fn a_link_that_is_off_or_anothers_is_gone_by_no_more() {
        let by = by_link("tcA");
        let linked = || Routes::to(home_of(&by.link), Places::by(Some(by.clone())));
        // An address is there, which the home told: the link may go.
        let mut routes = linked();
        routes.tells(ways(&["https://one.example"], None));
        assert_eq!(routes.places.link, None);
        assert_eq!(goes(&mut routes, 0), "https://one.example");
        // It is all there is: nobody is left without a way.
        let mut routes = linked();
        routes.tells(ways(&[], None));
        assert_eq!(routes.by(), Route::Link(by.clone()));
        let mut again = Routes::to(routes.home.clone(), routes.places.clone());
        assert_eq!(goes(&mut again, 0), "tcA");
        assert_eq!(routes.shown().host(), home_of(&by.link).host());
        // Its key is another device's: it goes whatever is left, and the address
        // that the home is at stays.
        let mut routes = linked();
        routes.tells(ways(&["https://one.example"], Some(by.link.clone())));
        let there = ["tcA", "https://one.example"];
        assert_eq!(there.map(|_| goes(&mut routes, 0)), there);
        routes.met();
        routes.tells(ways(&[], Some(by.link.clone())));
        routes.drops_link();
        for _ in 0..3 {
            assert_eq!(goes(&mut routes, 0), "https://one.example");
        }
        assert!(routes.places.lead_to(&home_of(&by.link)));
    }
}
