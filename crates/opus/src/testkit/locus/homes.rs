// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The homes a Locus a test plays has, as its keeper knows them: each by the
//! one secret that it and the Locus share. A role is given nothing of that
//! but the key made for it, and what it is asked it takes from whoever names
//! a home and signs with what comes of that one's.

use std::collections::BTreeMap;

pub use arca::testkit::home;
use prima::locus::worker::Root;
use prima::mac::{Envelope, Key, Unchecked, Unverified, WINDOW_MS};
use prima::{HomeId, Secret};
use tokio::sync::watch;

use super::worker::ROOT;

/// What a home and its Locus share.
pub type Shared = [u8; 32];

/// The homes a Locus has. Clones are the same ones, so what a test changes of
/// them each role hears.
#[derive(Clone)]
pub struct Homes(watch::Sender<BTreeMap<HomeId, Option<Shared>>>);

/// The home a test opens where it says no other, by `worker::root`.
impl Default for Homes {
    fn default() -> Self {
        Self::of([(home(), ROOT)])
    }
}

impl Homes {
    /// These and no other.
    pub fn of(homes: impl IntoIterator<Item = (HomeId, Shared)>) -> Self {
        let homes = homes.into_iter().map(|(home, by)| (home, Some(by)));
        Self(watch::Sender::new(homes.collect()))
    }

    /// `home` is known by `secret` from now on, and by nothing it was known by
    /// before.
    pub fn has(&self, home: HomeId, secret: Shared) {
        self.0.send_modify(|homes| {
            homes.insert(home, Some(secret));
        });
    }

    /// `home` is known no more.
    pub fn forgets(&self, home: HomeId) {
        self.0.send_modify(|homes| {
            homes.remove(&home);
        });
    }

    /// Nobody can say from now on what `home` is known by.
    pub fn says_nothing_of(&self, home: HomeId) {
        self.0.send_modify(|homes| {
            homes.insert(home, None);
        });
    }

    /// What every key of `home` comes from, for a home that is known.
    pub fn root(&self, home: HomeId) -> Root {
        let known = self.known(home);
        known.unwrap_or_else(|why| panic!("{home}: {why:?}")).root()
    }

    /// What `home` is known by now.
    pub(crate) fn known(&self, home: HomeId) -> Result<Known, Unheard> {
        match self.0.borrow().get(&home) {
            Some(Some(secret)) => Ok(Known(*secret)),
            Some(None) => Err(Unheard::Unsaid),
            None => Err(Unheard::UnknownHome),
        }
    }

    /// Ready once `home` is known by `known` no more.
    pub(crate) async fn until_not(&self, home: HomeId, known: Known) {
        let mut homes = self.0.subscribe();
        let is_not = |homes: &BTreeMap<_, _>| homes.get(&home) != Some(&Some(known.0));
        // It has the sender itself.
        let _ = homes.wait_for(is_not).await;
    }
}

/// What a Locus knows one home by.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct Known(Shared);

impl Known {
    pub(crate) fn root(self) -> Root {
        Root::new(Secret::new(self.0))
    }
}

/// Why a role does not take what a request's header says.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Unheard {
    Unverified(Unverified),
    /// The Locus has no such home, or no more.
    UnknownHome,
    /// Nobody can say what the home is known by.
    Unsaid,
}

impl From<Unverified> for Unheard {
    fn from(why: Unverified) -> Self {
        Self::Unverified(why)
    }
}

/// The home a header names, which is the first of its fields.
pub(crate) fn named(header: &Unchecked<'_>) -> Result<HomeId, Unverified> {
    HomeId::parse(header.text(0)?).map_err(|_| Unverified::Malformed)
}

/// What `header`, of the kind `envelope` is and with its time as its second
/// field, says at `now`, and the home it is of, if that one signed it with
/// the key `held` answers for it.
pub(crate) fn heard<'h>(
    envelope: &Envelope,
    header: &'h str,
    now: u64,
    held: impl FnOnce(HomeId) -> Result<Key, Unheard>,
) -> Result<(HomeId, Unchecked<'h>), Unheard> {
    let read = envelope.parse(header)?;
    let (home, ts) = (named(&read)?, read.integer(1)?);
    // One that is late is refused whoever's it is.
    if ts.abs_diff(now) > WINDOW_MS {
        return Err(Unverified::OutsideWindow.into());
    }
    envelope.verify(&held(home)?, &read, ts, now)?;
    Ok((home, read))
}
