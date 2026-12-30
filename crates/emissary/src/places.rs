// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How many of a thing there are at once, and how many of those are one
//! asker's.
//!
//! A home's listener counts its connections so, by who is at their other
//! end. Behind a proxy that is the proxy for everyone, so what asks over a
//! connection and has proven nothing is counted here once more, by where the
//! proxy says it is: from a request's head until its answer is taken, and a
//! socket until it says who it is. How many of these there may be follows
//! from how many connections the listener takes of one peer, whatever number
//! its administrator gave it.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use prima::{Ingress, Refusal};
use sanctum::Client;

use crate::asking::Holder;
use crate::kernel::{BUSY, MAX_CALLS, MAX_SOCKETS};

/// Places that are taken one at a time, each by somebody.
pub struct Places<W> {
    of_one: usize,
    of_all: usize,
    taken: Mutex<BTreeMap<W, usize>>,
}

/// One place, which is free again once this is dropped.
pub struct Place<W: Ord> {
    of: Arc<Places<W>>,
    who: W,
}

impl<W: Ord + Clone> Places<W> {
    /// `of_all` places, of which nobody has more than `of_one`.
    pub fn new(of_one: usize, of_all: usize) -> Arc<Self> {
        Arc::new(Self {
            of_one,
            of_all,
            taken: Mutex::default(),
        })
    }

    /// One more for `who`, or none once they have as many as they may or
    /// there are no more.
    pub fn one(self: &Arc<Self>, who: W) -> Option<Place<W>> {
        let mut taken = self.taken();
        let own = taken.get(&who).copied().unwrap_or_default();
        if own >= self.of_one || taken.values().sum::<usize>() >= self.of_all {
            return None;
        }
        taken.insert(who.clone(), own + 1);
        drop(taken);
        let of = self.clone();
        Some(Place { of, who })
    }
}

impl<W> Places<W> {
    fn taken(&self) -> MutexGuard<'_, BTreeMap<W, usize>> {
        self.taken.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

impl<W: Ord> Drop for Place<W> {
    fn drop(&mut self) {
        let mut taken = self.of.taken();
        let Some(own) = taken.get_mut(&self.who) else {
            return;
        };
        *own -= 1;
        if *own == 0 {
            taken.remove(&self.who);
        }
    }
}

/// How the connections a listener takes of one peer are shared out among
/// whoever is behind it (`emissary.md` §4.11).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Shares {
    /// Half are the most that all who have proven nothing hold. Whoever has
    /// finds the rest free.
    of_strangers: usize,
    /// An eighth of those are the most one of them holds. Of a listener that
    /// takes few it is up to half of them, so that there are always two who
    /// come in.
    of_a_stranger: usize,
    /// And an eighth are the most that wait for the rest of what was refused.
    let_go: usize,
}

impl Shares {
    const fn of(peer: usize) -> Self {
        const fn at_least(least: usize, count: usize) -> usize {
            if count < least { least } else { count }
        }
        let of_strangers = at_least(1, peer / 2);
        let few = if of_strangers < 8 {
            of_strangers / 2
        } else {
            4
        };
        Self {
            of_strangers,
            of_a_stranger: at_least(at_least(1, few), of_strangers / 8),
            let_go: peer / 8,
        }
    }
}

/// What somebody whom the home knows holds at once: their session's, their
/// chat's or their device's sockets, and the calls it waits for over HTTP.
/// Each has its own bound, and together they are at most half of what a
/// listener takes of one peer, so that one of them leaves room for others. The
/// last place of that half is no socket's, so that a page finds one for what it
/// asks for over HTTP however many are open.
/// Beside that half there are a few places for calls that only take authority
/// away.
pub(crate) struct Holders {
    all: Arc<Places<Holder>>,
    sockets: Arc<Places<Holder>>,
    calls: Arc<Places<Holder>>,
    takes_away: Arc<Places<Holder>>,
}

/// The most places of one holder's for calls that only take authority away.
/// Of a listener that takes few it is a quarter of what it takes of one peer,
/// and never none.
const MAX_TAKING_AWAY: usize = 4;

impl Holders {
    pub(crate) fn of(of_a_peer: usize) -> Self {
        let places = |of_one| Places::new(of_one, usize::MAX);
        let half = (of_a_peer / 2).max(1);
        Self {
            all: places(half),
            sockets: places((half - 1).clamp(1, MAX_SOCKETS)),
            calls: places(MAX_CALLS),
            takes_away: places((of_a_peer / 4).clamp(1, MAX_TAKING_AWAY)),
        }
    }

    /// A place for one more socket of `holder`'s, or none.
    pub(crate) fn socket(&self, holder: &Holder) -> Option<Held> {
        self.one(&self.sockets, holder)
    }

    /// The same for a call.
    pub(crate) fn call(&self, holder: &Holder) -> Option<Held> {
        self.one(&self.calls, holder)
    }

    /// A place beside those for a call that only takes authority away.
    pub(crate) fn takes_away(&self, holder: &Holder) -> Option<Held> {
        let place = self.takes_away.one(holder.clone())?;
        Some(Box::new(place))
    }

    fn one(&self, of: &Arc<Places<Holder>>, holder: &Holder) -> Option<Held> {
        let places = (self.all.one(holder.clone())?, of.one(holder.clone())?);
        Some(Box::new(places))
    }

    /// How many there are that hold a socket.
    pub(crate) fn with_a_socket(&self) -> usize {
        self.sockets.taken().len()
    }
}

/// Whichever place something has. It is kept for as long as its connection is
/// open, and is of no other use.
pub(crate) type Held = Box<dyn Send + Sync>;

/// The place of one that has proven nothing, by the network it is in.
pub(crate) type Stranger = Place<String>;

struct Listener {
    strangers: Arc<Places<String>>,
    let_go: Arc<Places<()>>,
}

/// Whoever has proven nothing, each listener's counted apart: those who
/// crowd one keep nobody from another.
pub(crate) struct Strangers {
    loopback: Listener,
    proxy: Listener,
    tunnel: Listener,
    home_socket: Listener,
}

impl Strangers {
    /// Those of a home whose every listener takes `of_a_peer` connections of
    /// one peer.
    pub(crate) fn of(of_a_peer: usize) -> Self {
        let shares = Shares::of(of_a_peer);
        let listener = || Listener {
            strangers: Places::new(shares.of_a_stranger, shares.of_strangers),
            let_go: Places::new(shares.let_go, shares.let_go),
        };
        Self {
            loopback: listener(),
            proxy: listener(),
            tunnel: listener(),
            home_socket: listener(),
        }
    }

    const fn at(&self, ingress: Ingress) -> &Listener {
        match ingress {
            Ingress::Loopback => &self.loopback,
            Ingress::Proxy => &self.proxy,
            Ingress::Tunnel => &self.tunnel,
            Ingress::HomeSocket => &self.home_socket,
        }
    }

    /// A place for `client`, which came by `ingress`, until it is dropped.
    pub(crate) fn one(&self, ingress: Ingress, client: Client) -> Result<Stranger, Refusal> {
        let places = &self.at(ingress).strangers;
        places.one(client.network()).ok_or(BUSY)
    }

    /// Room to wait for what is left of a request that was answered by its
    /// head, or none while enough do.
    pub(crate) fn lets_go(&self, ingress: Ingress) -> Option<Place<()>> {
        self.at(ingress).let_go.one(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nobody_has_more_than_their_own_and_nobody_more_than_there_are() {
        let places = Places::new(2, 3);
        let first = places.one("a").unwrap();
        let second = places.one("a").unwrap();
        assert!(places.one("a").is_none());
        let other = places.one("b").unwrap();
        // There are no more, whoever asks.
        assert!(places.one("c").is_none());
        drop(first);
        let third = places.one("c").unwrap();
        assert!(places.one("a").is_none());
        drop((second, third, other));
        // Whoever has none is nowhere remembered.
        assert!(places.taken().is_empty());
        assert!(places.one("a").is_some());
    }

    #[test]
    fn a_listener_is_shared_out_by_what_it_takes_of_one_peer() {
        let shares = |peer| {
            let Shares {
                of_strangers,
                of_a_stranger,
                let_go,
            } = Shares::of(peer);
            (of_strangers, of_a_stranger, let_go)
        };
        assert_eq!(shares(512), (256, 32, 64));
        assert_eq!(shares(256), (128, 16, 32));
        assert_eq!(shares(8), (4, 2, 1));
        assert_eq!(shares(4), (2, 1, 0));
        // From there on one leaves room for another, and all of them for
        // whoever has proven who they are.
        for peer in 4..=65_536 {
            let (all, one, let_go) = shares(peer);
            assert!(0 < one && one < all && all + let_go < peer, "{peer}");
        }
        // There is nothing to share out of less, and somebody gets in.
        for peer in 1..4 {
            assert_eq!(shares(peer), (1, 1, 0));
        }
    }

    #[test]
    fn strangers_that_crowd_one_listener_keep_nobody_from_another() {
        let strangers = Strangers::of(8);
        let at = |nth: usize| Client::Address(format!("192.0.2.{nth}").parse().unwrap());
        let mut held = Vec::new();
        for nth in [1, 1, 2, 2] {
            held.push(strangers.one(Ingress::Proxy, at(nth)).unwrap());
        }
        assert!(strangers.one(Ingress::Proxy, at(3)).is_err());
        assert!(strangers.one(Ingress::Tunnel, at(3)).is_ok());
        held.pop();
        assert!(strangers.one(Ingress::Proxy, at(1)).is_err());
        assert!(strangers.one(Ingress::Proxy, at(3)).is_ok());
        let room = strangers.lets_go(Ingress::Proxy);
        assert!(room.is_some() && strangers.lets_go(Ingress::Proxy).is_none());
        assert!(strangers.lets_go(Ingress::Tunnel).is_some());
    }

    #[test]
    fn a_holder_has_its_sockets_and_its_calls_and_half_of_what_there_is_for_both() {
        let holder = |of: &str| Holder::Device(of.to_owned());
        let most = |of_a_peer, sockets_first: bool| {
            let (holders, own) = (Holders::of(of_a_peer), holder("own"));
            let mut held = Vec::new();
            let mut count = |sockets: bool| {
                let before = held.len();
                while let Some(one) = match sockets {
                    true => holders.socket(&own),
                    false => holders.call(&own),
                } {
                    held.push(one);
                }
                held.len() - before
            };
            let (first, second) = (count(sockets_first), count(!sockets_first));
            // Another has its own.
            assert!(holders.socket(&holder("other")).is_some());
            (first, second)
        };
        assert_eq!(most(512, true), (8, 64));
        assert_eq!(most(512, false), (64, 8));
        assert_eq!(most(64, true), (8, 24));
        // A listener that takes few has room for a call beside the sockets.
        assert_eq!(most(16, true), (7, 1));
        assert_eq!(most(8, true), (3, 1));
        assert_eq!(most(8, false), (4, 0));
        assert_eq!(most(4, true), (1, 1));
        // There is nothing to share out of less.
        assert_eq!(most(3, true), (1, 0));
        assert_eq!(most(1, true), (1, 0));
    }

    /// Those that only take authority away find a few places beside, however
    /// many ordinary ones are taken, and no more than that: another holder
    /// still comes in.
    #[test]
    fn what_takes_away_has_a_few_places_beside() {
        for (of_a_peer, few) in [(1, 1), (4, 1), (8, 2), (16, 4), (512, 4)] {
            let (holders, own) = (Holders::of(of_a_peer), Holder::Device("own".to_owned()));
            let mut held = Vec::new();
            held.extend(std::iter::from_fn(|| holders.call(&own)));
            held.extend(std::iter::from_fn(|| holders.socket(&own)));
            let ordinary = held.len();
            held.extend(std::iter::from_fn(|| holders.takes_away(&own)));
            assert_eq!(held.len() - ordinary, few, "{of_a_peer}");
            assert!(of_a_peer < 3 || held.len() < of_a_peer, "{of_a_peer}");
            let other = Holder::Device("other".to_owned());
            assert!(holders.takes_away(&other).is_some());
            held.pop();
            assert!(holders.call(&own).is_none() && holders.takes_away(&own).is_some());
        }
    }
}
