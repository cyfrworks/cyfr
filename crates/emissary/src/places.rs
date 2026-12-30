// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How many of a thing there are at once, and how many of those are one
//! asker's.
//!
//! A home's listener counts its connections so, by who is at their other
//! end. Behind a proxy that is the proxy for everyone, so what asks over a
//! connection and has proven nothing is counted here once more, by where the
//! proxy says it is: from a request's head until its answer is taken, and a
//! socket until it says who it is. What one of them holds, and what all of
//! them do, is below what a listener gives one peer, and whoever has proven
//! who they are finds the rest free.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use prima::{Ingress, Refusal};
use sanctum::Client;

use crate::kernel::BUSY;

/// The most places one client that has proven nothing holds at once, and the
/// most all of those do that came by one listener (`emissary.md` §4.11).
pub(crate) const MAX_OF_A_STRANGER: usize = 32;
const MAX_OF_STRANGERS: usize = 256;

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

/// The place of one that has proven nothing, by the network it is in.
pub(crate) type Stranger = Place<String>;

/// Whoever has proven nothing, each listener's counted apart: those who
/// crowd one keep nobody from another.
pub(crate) struct Strangers {
    loopback: Arc<Places<String>>,
    proxy: Arc<Places<String>>,
    tunnel: Arc<Places<String>>,
    home_socket: Arc<Places<String>>,
}

impl Default for Strangers {
    fn default() -> Self {
        let places = || Places::new(MAX_OF_A_STRANGER, MAX_OF_STRANGERS);
        Self {
            loopback: places(),
            proxy: places(),
            tunnel: places(),
            home_socket: places(),
        }
    }
}

impl Strangers {
    /// A place for `client`, which came by `ingress`, until it is dropped.
    pub(crate) fn one(&self, ingress: Ingress, client: Client) -> Result<Stranger, Refusal> {
        let places = match ingress {
            Ingress::Loopback => &self.loopback,
            Ingress::Proxy => &self.proxy,
            Ingress::Tunnel => &self.tunnel,
            Ingress::HomeSocket => &self.home_socket,
        };
        places.one(client.network()).ok_or(BUSY)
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
    fn strangers_that_crowd_one_listener_keep_nobody_from_another() {
        let strangers = Strangers::default();
        let at = |nth: usize| Client::Address(format!("192.0.2.{nth}").parse().unwrap());
        let mut held = Vec::new();
        for nth in 0..MAX_OF_STRANGERS / MAX_OF_A_STRANGER {
            for _ in 0..MAX_OF_A_STRANGER {
                held.push(strangers.one(Ingress::Proxy, at(nth)).unwrap());
            }
            assert!(strangers.one(Ingress::Proxy, at(nth)).is_err());
        }
        assert!(strangers.one(Ingress::Proxy, at(250)).is_err());
        assert!(strangers.one(Ingress::Tunnel, at(250)).is_ok());
        held.pop();
        assert!(strangers.one(Ingress::Proxy, at(250)).is_ok());
    }
}
