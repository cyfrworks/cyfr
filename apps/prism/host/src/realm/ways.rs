// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a home comes to have several ways here (`routes`), and what it is told of
//! the one by its link.
//!
//! **A home tells its ways to a device that it has let in,** which keeps them, and
//! says that it has them once its next start finds them. Nobody is gone to for that.
//!
//! **Who came by an address says by which tunnel key they would come by the
//! link.** Nobody knocks there whose key the home does not know. So the key is
//! drawn as the home first tells a link, and said each time the device comes in
//! another way: a home that was put back may know it no more. One that another
//! device has is drawn anew, once for each channel.
//!
//! **One home is one row.** Whoever adds an address at which a home shows itself
//! that is here already has found another way to that one.

use prima::device::wire::Ways;
use prima::identity::grammar::Home;
use prima::link::{PeerKey, PlainLink};

use super::{Act, Homes};
use crate::by_link::{ByLink, TunnelKey, Unled};
use crate::channel::Out;
use crate::outside::Now;
use crate::routes::Route;
use crate::transport::{Line, Net};

/// A tunnel key that is drawn for a home's link, until `cyfr-dial` has said what
/// its public half is.
pub(super) struct Drawn {
    number: u64,
    link: PlainLink,
    key: TunnelKey,
}

impl Homes {
    /// The home says how it is reached.
    pub(super) fn told_ways(&mut self, home: &Home, ways: Ways, now: Now, acts: &mut Vec<Act>) {
        let Some(at) = self.at(home) else {
            return;
        };
        let enrolled = &mut self.homes[at];
        let Some(key) = enrolled.channel.key().copied() else {
            return;
        };
        let (had, of) = (enrolled.routes.places.told.as_ref(), ways.at);
        if ways.is_news(&key, had, now.wall) {
            enrolled.routes.tells(ways);
            self.keeps_home(home, |_| (), acts);
            self.homes[at].has = Some((of, self.is_written_by()));
            acts.extend(self.says_what_it_has());
        }
        let places = &self.homes[at].routes.places;
        let told = places.told.as_ref().and_then(|it| it.link.clone());
        if places.link.is_some() {
            self.would_come_by_its_link(at, acts);
        } else if let Some(link) = told {
            self.draws_for(at, link, acts);
        }
    }

    /// Says to each home whose newest ways are written by now that this device has
    /// them. Where they cannot be, it would start by the old ones, and says nothing.
    pub(super) fn says_what_it_has(&mut self) -> Vec<Act> {
        let mut acts = Vec::new();
        for at in 0..self.homes.len() {
            let Some((of, _)) = self.homes[at].has.filter(|(_, by)| self.is_written(*by)) else {
                continue;
            };
            self.homes[at].has = None;
            let has = self.homes[at].channel.has_ways(of);
            self.says_there(at, has, &mut acts);
        }
        acts
    }

    /// Whether the home lists the tunnel key it was told last as this device's.
    pub(super) fn listed_as(&mut self, home: &Home, is_its: bool, acts: &mut Vec<Act>) {
        let Some(at) = self.at(home).filter(|_| !is_its) else {
            return;
        };
        let enrolled = &mut self.homes[at];
        let Some(by) = enrolled.routes.places.link.clone() else {
            return;
        };
        // Whoever goes there by it would take the place from that device.
        enrolled.routes.drops_link();
        let told = enrolled.routes.places.told.as_ref();
        let link = told.and_then(|it| it.link.clone()).unwrap_or(by.link);
        let socket = enrolled.sockets[Line::Device as usize];
        if std::mem::replace(&mut enrolled.redrawn, socket) != socket {
            self.draws_for(at, link, acts);
        }
        self.keeps_home(home, |_| (), acts);
    }

    /// Has `cyfr-dial` say what the public half of a new key for `link` is.
    fn draws_for(&mut self, at: usize, link: PlainLink, acts: &mut Vec<Act>) {
        self.last += 1;
        let (number, key) = (self.last, TunnelKey::draw(&*self.draw));
        self.homes[at].drawn = Some(Drawn {
            number,
            link: link.clone(),
            key: key.clone(),
        });
        acts.push(Act::Lead { number, link, key });
    }

    /// What `cyfr-dial` says of a key that was drawn for a home that is here.
    pub(super) fn drew(&mut self, number: u64, came: Result<PeerKey, Unled>, acts: &mut Vec<Act>) {
        for at in 0..self.homes.len() {
            let is_its = |it: &mut Drawn| it.number == number;
            let Some(Drawn { link, key, .. }) = self.homes[at].drawn.take_if(is_its) else {
                continue;
            };
            // Where it opens no such link, the home's next channel has it asked
            // again: the app may be another by then.
            let Ok(own) = came else {
                return;
            };
            let by = ByLink { link, key, own };
            self.homes[at].routes.has_key_for(by);
            let home = self.homes[at].home.clone();
            self.keeps_home(&home, |_| (), acts);
            return self.would_come_by_its_link(at, acts);
        }
    }

    /// Tells a home by which tunnel key this device would come by its link,
    /// where it came another way.
    fn would_come_by_its_link(&mut self, at: usize, acts: &mut Vec<Act>) {
        let enrolled = &self.homes[at];
        let Some(by) = &enrolled.routes.places.link else {
            return;
        };
        if let Route::Address { .. } = enrolled.routes.by() {
            let own = enrolled.channel.would_come_by(by.own);
            self.says_there(at, own, acts);
        }
    }

    /// Says a word of this device's own to a home that it stands at.
    fn says_there(&self, at: usize, said: Option<Out>, acts: &mut Vec<Act>) {
        let enrolled = &self.homes[at];
        if let Some(Out::Send(text)) = said {
            let net = enrolled.sends(Line::Device, text);
            let home = enrolled.home.clone();
            acts.push(Act::Net { home, net });
        }
    }

    /// The home here to which `way` leads, by what its person gave for it or by
    /// its key. An address that a home only told may be another's.
    pub(super) fn led_to_by(&self, way: &Route) -> Option<Home> {
        let is_there = |it: &&super::Enrolled| match way {
            Route::Address { home, .. } => it.routes.is_given(home),
            Route::Link(by) => it.channel.key() == Some(by.link.home_key()),
        };
        self.homes.iter().find(is_there).map(|it| it.home.clone())
    }

    /// Its person found a home that is here by this way. By another link than the
    /// one it has it is gone to now where it is not reached, and else once the way
    /// in use is lost: what works stays until this device came in by the new one.
    pub(super) fn finds(&mut self, home: &Home, way: Route, now: Now, acts: &mut Vec<Act>) {
        let Some(at) = self.at(home) else {
            return;
        };
        let routes = &mut self.homes[at].routes;
        let before = routes.places.clone();
        if let Some(first) = routes.finds(way.clone()) {
            if !self.homes[at].channel.is_in() {
                self.rests(home, now, acts);
                self.homes[at].routes.begins_by(first);
                acts.extend(self.at_the_door(home, now, |channel, device| {
                    channel.wake(device, now.steady)
                }));
            }
            return;
        }
        if routes.places == before {
            return;
        }
        if let Route::Link(_) = way {
            self.homes[at].drawn = None;
        }
        self.keeps_home(home, |_| (), acts);
        self.would_come_by_its_link(at, acts);
    }

    /// The home let the device in by the way in use, or has it wait there.
    pub(super) fn is_met(&mut self, home: &Home, acts: &mut Vec<Act>) {
        if let Some(at) = self.at(home)
            && self.homes[at].routes.met()
        {
            self.keeps_ways(home, acts);
        }
    }

    /// Keeps the ways to a home that is kept.
    fn keeps_ways(&mut self, home: &Home, acts: &mut Vec<Act>) {
        let account = self.sign_in.account().map(|it| it.identifier);
        if account.is_some_and(|it| self.kept.has(&it, home)) {
            self.keeps_home(home, |_| (), acts);
        }
    }

    /// Another home here that is the same one as `home`, by its key.
    pub(super) fn twin_of(&self, home: &Home) -> Option<Home> {
        let key = self.homes[self.at(home)?].channel.key()?;
        let is_it = |it: &&super::Enrolled| it.home != *home && it.channel.key() == Some(key);
        self.homes.iter().find(is_it).map(|it| it.home.clone())
    }

    /// The home that let the device in at `home` is the one here as `twin`: it is
    /// that one's from now on, with the way it was found by.
    pub(super) fn joins(&mut self, home: &Home, twin: &Home, now: Now, acts: &mut Vec<Act>) {
        let account = self.sign_in.account().map(|it| it.identifier);
        let (Some(at), Some(account)) = (self.at(home), account) else {
            return;
        };
        let way = self.homes[at].routes.by();
        let is_before_them = self.goes_to_show() == Some(home);
        self.leave_home(home, now, acts);
        self.homes.retain(|it| it.home != *home);
        self.keeps(|kept| kept.remove(&account, home), acts);
        self.finds(twin, way.clone(), now, acts);
        if !self.kept.is_in(&account, twin, self.key()) {
            // It lets the device in now: it is asked for that where it did.
            self.leave_home(twin, now, acts);
            if let Some(at) = self.at(twin) {
                self.homes[at].routes.begins_by(way);
            }
            acts.extend(self.connect(twin, None, now).unwrap_or_default());
        }
        // So is the window that was at it.
        if is_before_them {
            self.switch(twin, now, acts);
        }
    }

    /// Picks the way that a home is gone to by now, and says it to the network.
    /// Another way is another session: what was open is over.
    pub(super) fn goes_there(&mut self, home: &Home, now: Now, acts: &mut Vec<Act>) {
        let Some(at) = self.at(home) else {
            return;
        };
        let enrolled = &mut self.homes[at];
        let only = enrolled.brought_by.clone();
        let only = only.filter(|_| enrolled.channel.brings());
        let routes = &mut enrolled.routes;
        let asked = routes.places.asked.clone();
        let (route, is_another) = routes.goes(only, now.wall);
        if routes.places.asked != asked {
            self.keeps_ways(home, acts);
        }
        if is_another {
            self.ends(home, crate::sync::State::Lost, now, acts);
            self.homes[at].channel.moves();
        }
        let knows = self.homes[at].channel.key().copied().map(Net::Knows);
        let nets = [Net::Through(route)].into_iter().chain(knows);
        acts.extend(nets.map(|net| {
            let home = home.clone();
            Act::Net { home, net }
        }));
    }
}
