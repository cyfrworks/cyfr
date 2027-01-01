// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! By which ways one home is reached, and which of them it is gone to by.
//!
//! **A home is one, whichever way leads to it**: whoever is at the end of one
//! has to show the home's own key (`whose`). So what a home says of its ways
//! (`prima::device::wire::Ways`) is only where to look, and is believed of
//! nothing else.
//!
//! **Another way is another session.** So the one in use is left only once it is
//! lost and a try to have it back came to nothing, however often the home tells
//! of others. Then the next is tried, in this order: this computer, the
//! addresses a browser has, the link. A device that was locked, and the next
//! start, begin with the first again.
//!
//! **No home sends this device around.** Of the ways that it alone told, no more
//! than `NEW_WAYS` are gone to in `NEW_WAYS_IN_MS`. That is counted for the home,
//! and another telling does not begin it anew.

use prima::device::wire::Ways;
use prima::identity::grammar::Home;
use prima::link::is_private_host;
use prima::net::{Leads, is_this_computer, leads};

use crate::by_link::{ByLink, home_of};
use crate::outside::{Millis, Steady};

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

    /// Whether both are the same way, whatever link or word of it came since.
    fn is_as(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Link(_), Self::Link(_)) => true,
            (Self::Address { home, .. }, Self::Address { home: other, .. }) => home == other,
            (_, _) => false,
        }
    }
}

/// What is known of the ways to a home, beside the address it is here by.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Places {
    /// Where its person found it too.
    pub also: Vec<Home>,
    /// Its link, as its person or the home gave it last.
    pub link: Option<ByLink>,
    /// What the home told last.
    pub told: Option<Ways>,
}

impl Places {
    /// The one way that `link` is.
    pub(crate) fn by(link: Option<ByLink>) -> Self {
        Self {
            link,
            ..Self::default()
        }
    }
}

pub(crate) struct Routes {
    /// The address that the home is here by, as its person added it.
    home: Home,
    pub places: Places,
    /// The one it is gone to by, or was last. None where the first is next.
    by: Option<Route>,
    /// Whether nobody was met by it since it was last gone to.
    is_missed: bool,
    /// How many of them came to nothing, one after the other.
    missed: usize,
    /// The address where somebody was met last.
    seen: Option<Home>,
    /// The ways that the home told and that were gone to, and when.
    asked: Vec<(String, Steady)>,
}

impl Routes {
    pub(crate) fn to(home: Home, places: Places) -> Self {
        Self {
            home,
            places,
            by: None,
            is_missed: false,
            missed: 0,
            seen: None,
            asked: Vec::new(),
        }
    }

    /// The addresses that its person gave.
    fn given(&self) -> impl Iterator<Item = &Home> {
        let all = std::iter::once(&self.home).chain(&self.places.also);
        all.filter(|it| !is_private_host(it.host()))
    }

    /// Every way there is, in the order they are taken.
    fn all(&self) -> Vec<Route> {
        let is_private = |it: &&Home| leads(it.host()) == Leads::Private;
        let first = self.given().find(is_private).unwrap_or(&self.home);
        let told = self.places.told.iter().flat_map(|it| it.open_to(first));
        let (here, elsewhere): (Vec<_>, Vec<_>) =
            self.given().partition(|it| is_this_computer(it.host()));
        let mut all: Vec<Route> = Vec::new();
        for home in here.into_iter().chain(told).chain(elsewhere) {
            let route = Route::Address {
                home: home.clone(),
                is_told: !self.given().any(|it| it == home),
            };
            if !all.contains(&route) {
                all.push(route);
            }
        }
        all.extend(self.places.link.clone().map(Route::Link));
        all
    }

    /// Whether it is one of them.
    pub(crate) fn has(&self, home: &Home) -> bool {
        self.home == *home || self.all().iter().any(|it| it.home() == *home)
    }

    /// Whether nobody but the home gave this one.
    fn is_told(&self, route: &Route) -> bool {
        match route {
            Route::Address { is_told, .. } => *is_told,
            Route::Link(by) => {
                let told = self.places.told.as_ref().and_then(|it| it.link.as_ref());
                told == Some(&by.link)
            }
        }
    }

    /// Whether it may be gone to now, which counts where the home told of it.
    fn may_ask(&mut self, route: &Route, now: Steady) -> bool {
        if !self.is_told(route) {
            return true;
        }
        let name = match route {
            Route::Address { home, .. } => home.as_str(),
            Route::Link(by) => by.link.as_str(),
        };
        self.asked.retain(|(_, at)| now < at + NEW_WAYS_IN_MS);
        if self.asked.iter().any(|(asked, _)| asked == name) {
            return true;
        }
        let has_room = self.asked.len() < NEW_WAYS;
        if has_room {
            self.asked.push((name.to_owned(), now));
        }
        has_room
    }

    /// The home is gone to now: by the way in use where somebody was met by it,
    /// else by the next. Answers that, and whether it is another than before.
    pub(crate) fn goes(&mut self, now: Steady) -> (Route, bool) {
        let all = self.all();
        let before = self.by.take();
        let at = before.as_ref();
        let at = at.and_then(|by| all.iter().position(|it| it.is_as(by)));
        let was_missed = std::mem::replace(&mut self.is_missed, true);
        let next = if let (Some(before), false) = (&before, was_missed) {
            at.map_or_else(|| before.clone(), |at| all[at].clone())
        } else {
            self.missed += usize::from(was_missed);
            let from = at.map_or(0, |at| at + 1);
            let in_turn = (0..all.len()).map(|nth| &all[(from + nth) % all.len()]);
            let next = in_turn.into_iter().find(|it| self.may_ask(it, now));
            next.cloned()
                .or_else(|| before.clone())
                .unwrap_or_else(|| all[0].clone())
        };
        let is_another = before.is_some_and(|before| before != next);
        self.by = Some(next.clone());
        (next, is_another)
    }

    /// Somebody was met by the way in use.
    pub(crate) fn met(&mut self) {
        (self.is_missed, self.missed) = (false, 0);
        if let Some(Route::Address { home, .. }) = &self.by {
            self.seen = Some(home.clone());
        }
    }

    /// Nobody gets further by the way in use, whoever was met by it.
    pub(crate) fn misses(&mut self) {
        self.is_missed = true;
    }

    /// Whether another way is left that may lead there, as this one came to
    /// nothing.
    pub(crate) fn has_more(&self) -> bool {
        self.missed + 1 < self.all().len()
    }

    /// The next way is the first again.
    pub(crate) fn begins_anew(&mut self) {
        (self.by, self.is_missed, self.missed) = (None, false, 0);
    }

    /// The next way is this one.
    pub(crate) fn begins_by(&mut self, route: Route) {
        self.begins_anew();
        self.by = Some(route);
    }

    /// The way in use, or the one that is next.
    pub(crate) fn by(&self) -> Route {
        let first = || self.all().swap_remove(0);
        self.by.clone().unwrap_or_else(first)
    }

    /// The address a person is told, and that a browser opens: the one where the
    /// home was met last, or the one they gave. Where there is neither, it is the
    /// name that the link gives, which no browser has a way to.
    pub(crate) fn shown(&self) -> &Home {
        let given = || self.given().next().unwrap_or(&self.home);
        self.seen.as_ref().unwrap_or_else(given)
    }

    /// The home told its ways, which are its newest. Its link keeps the key that
    /// this device has there.
    pub(crate) fn tells(&mut self, ways: Ways) {
        match (&ways.link, &mut self.places.link) {
            (Some(told), Some(by)) => by.link = told.clone(),
            (None, Some(_)) => self.drops_link(),
            (_, None) => {}
        }
        self.places.told = Some(ways);
    }

    /// The link is gone to no more, where an address is left to its person.
    pub(crate) fn drops_link(&mut self) {
        if !is_private_host(self.home.host()) {
            self.places.link = None;
        }
    }

    /// Its person found it by this way too.
    pub(crate) fn finds(&mut self, route: Route) {
        match route {
            Route::Address { home, .. } => {
                if !self.given().any(|it| *it == home) {
                    self.places.also.push(home);
                }
            }
            Route::Link(by) => self.places.link = Some(by),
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
    fn goes(routes: &mut Routes, now: Steady) -> String {
        match routes.goes(now).0 {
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
            told: Some(ways(&told, Some(link("tcA")))),
        });
        // Each comes to nothing, and the round begins anew.
        let round = [HERE, told[0], told[1], ALICE, "tcA", HERE];
        assert_eq!(round.map(|_| goes(&mut routes, 0)), round);
        routes.begins_anew();
        assert_eq!(goes(&mut routes, 0), HERE);
    }

    #[test]
    fn another_way_is_taken_only_once_the_one_in_use_is_lost() {
        let mut routes = of_alice(Places::default());
        assert!(!routes.goes(0).1);
        routes.met();
        for address in ["https://one.example", "https://two.example"] {
            routes.tells(ways(&[address], None));
            assert_eq!(routes.shown(), &home(ALICE));
            // It was lost, and is there again.
            let again = Route::Address {
                home: home(ALICE),
                is_told: false,
            };
            assert_eq!(routes.goes(0), (again, false));
            routes.met();
        }
        // It is lost, and the try to have it back comes to nothing.
        routes.goes(0);
        assert!(routes.has_more());
        let (next, is_another) = routes.goes(0);
        assert_eq!(
            (next.home(), is_another),
            (home("https://two.example"), true)
        );
        assert!(!routes.has_more());
        // Of an address that nobody was met at nothing is said.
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
        assert_eq!(goes(&mut routes, 0), "https://one.example");
        routes.met();
        routes.tells(ways(&["https://two.example"], None));
        let round = ["https://one.example", "https://two.example", ALICE];
        assert_eq!(round.map(|_| goes(&mut routes, 0)), round);
    }

    /// However many ways a home tells, and however often: nobody is asked for it
    /// but a few, and its own person's ways are gone to all the while.
    #[test]
    fn a_home_has_a_device_go_to_a_few_new_ways_and_no_more() {
        let mut routes = of_alice(Places::default());
        let mut asked = std::collections::BTreeSet::new();
        for nth in 0..40_u64 {
            routes.tells(ways(&[&format!("https://t{nth}.example")], None));
            for _ in 0..2 {
                asked.insert(goes(&mut routes, nth));
            }
        }
        assert!(asked.remove(ALICE));
        assert_eq!(asked.len(), NEW_WAYS, "{asked:?}");
        // What was told is gone to later.
        let later = NEW_WAYS_IN_MS + 40;
        let round = [goes(&mut routes, later), goes(&mut routes, later)];
        assert!(
            round.contains(&"https://t39.example".to_owned()),
            "{round:?}"
        );
        // So is a link, which names a relay. One that its person gave is not
        // counted.
        let mut routes = of_alice(Places::by(Some(by_link("tcA"))));
        let mut asked = std::collections::BTreeSet::new();
        for nth in 0..40 {
            routes.tells(ways(&[], Some(link(&format!("tcB{nth}")))));
            asked.extend([goes(&mut routes, 0), goes(&mut routes, 0)]);
        }
        assert_eq!(asked.len(), NEW_WAYS + 1, "{asked:?}");
        routes.finds(Route::Link(by_link("tcC")));
        let round = [goes(&mut routes, 0), goes(&mut routes, 0)];
        assert!(round.contains(&"tcC".to_owned()), "{round:?}");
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
            assert_eq!(routes.has(&home("https://192.168.1.10:8443")), goes_there);
        }
    }

    #[test]
    fn a_link_that_the_home_tells_keeps_its_key() {
        let mut routes = of_alice(Places::by(Some(by_link("tcA"))));
        routes.tells(ways(&[], Some(link("tcB"))));
        assert_eq!(routes.places.link, Some(by_link("tcB")));
        // It is off at the home, whose person has an address.
        routes.tells(ways(&[], None));
        assert_eq!(routes.places.link, None);
        // Nobody is left without a way.
        let by = by_link("tcA");
        let mut routes = Routes::to(home_of(&by.link), Places::by(Some(by.clone())));
        routes.tells(ways(&[], None));
        assert_eq!(routes.by(), Route::Link(by));
        assert_eq!(routes.shown().host(), home_of(&link("tcA")).host());
    }
}
