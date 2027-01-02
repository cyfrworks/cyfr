// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How the home is reached: what whoever starts it says of its addresses, and
//! the link that the link service brings.
//!
//! Its devices are told all of that (`prima::device::wire::Ways`), and whoever
//! invites somebody or expects a computer gets a link for each way that is on.
//! No way is told that leads to the home's own computer.
//!
//! What a browser was signed in by at an address ends with that address: at
//! every opening, for each that the home does not have by then.

use std::sync::Arc;

use arca::{LONGEST, Lane, WriteTx};
use prima::Refusal;
use prima::device::whose::HomeKey;
use prima::device::wire::Ways as Told;
use prima::identity::grammar::Home;
use prima::link::{PlainLink, is_private_host, private_host};
use prima::net::is_this_computer;
use tokio::sync::watch;

use crate::Core;
use crate::rows::Kept;
use crate::tables::Rows;

/// The ways to the home that whoever starts it has opened.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Opened {
    /// Every name that a listener of the home answers to. The one it has by its
    /// link it knows itself, and nobody tells it.
    pub names: Vec<String>,
    /// The address that any browser opens.
    pub browser: Option<Home>,
    /// The one that a browser opens in its operator's own network alone.
    pub network: Option<Home>,
    /// Where the app comes by the home's link, the origin of the account
    /// directory whose page hands that out (`PlainLink::page`).
    pub app: Option<Home>,
}

/// What of them this opening tells, and whether that changed.
pub(crate) struct Known {
    opened: Opened,
    changed: watch::Sender<u64>,
}

impl Known {
    pub(crate) fn of(opened: Opened) -> Self {
        Self {
            opened,
            changed: watch::Sender::new(0),
        }
    }

    pub(crate) const fn opened(&self) -> &Opened {
        &self.opened
    }

    /// Has whoever tells the home's devices read them again.
    pub(crate) fn rises(&self) {
        self.changed.send_modify(|times| *times += 1);
    }
}

/// A link for each way that is on, for whoever is given one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Links {
    pub(crate) app: Option<String>,
    pub(crate) browser: Option<String>,
    pub(crate) network: Option<String>,
}

impl Core {
    /// The ways as they are now, `last` being what the home last told: its link
    /// is the one the link service brought last, which goes for as long as the
    /// way is on.
    fn ways_now(&self, last: Option<&Told>) -> (Vec<Home>, Option<PlainLink>) {
        let Opened {
            browser,
            network,
            app,
            ..
        } = self.ways.opened();
        let link = || {
            self.link
                .to_tell()
                .or_else(|| last.and_then(|last| last.link.clone()))
        };
        let addresses = [browser, network].into_iter().flatten().cloned();
        (addresses.collect(), app.as_ref().and_then(|_| link()))
    }

    /// Where a browser comes back to somebody who is signed in `at` that address:
    /// there, and where they came by the home's link at another of its addresses.
    /// On their own computer nothing of the home listens at the name that it has
    /// by its link. What comes back says nothing of who is signed in, and their app
    /// brings it here.
    pub(crate) fn opened_by_a_browser(&self, at: Home) -> Option<Home> {
        if !is_private_host(at.host()) {
            return Some(at);
        }
        let Opened {
            browser, network, ..
        } = self.ways.opened();
        browser.as_ref().or(network.as_ref()).cloned()
    }

    /// Whether the home has the address `at` in this opening. Where it is told an
    /// address of its own for the name there, that is the whole of it, with its
    /// scheme and its port: behind somebody's proxy another port is another address.
    /// For any other name a listener answers to it says enough, and by its link the
    /// home has one name. Whoever is at the home's own computer comes by that
    /// computer's names, whatever else the home is reached at.
    fn has(&self, at: &str, home_key: &HomeKey) -> bool {
        let Some(at) = Home::parse(at) else {
            return false;
        };
        let (host, opened) = (at.host(), self.ways.opened());
        if is_this_computer(host) {
            return true;
        }
        if is_private_host(host) {
            return opened.app.is_some() && host == private_host(home_key);
        }
        let told = [&opened.browser, &opened.network].into_iter().flatten();
        let mut told = told.filter(|it| it.host() == host).peekable();
        if told.peek().is_some() {
            told.any(|it| *it == at)
        } else {
            opened.names.iter().any(|name| name == host)
        }
    }

    /// Ends every sign-in that was made at an address which this opening does not
    /// have, for good: one that comes back later lets in nobody by it. An address
    /// changes only as the home is opened anew, so this is asked once in an opening
    /// and before anybody is let in, whoever changed it and whatever came between.
    /// Nobody waits to hear of it yet.
    ///
    /// Those whose time is over end too, at whichever address: by a clock that is put
    /// back they would go on. A device stays let in, and opens its next session where it comes to.
    pub(crate) async fn leaves_addresses(
        self: &Arc<Self>,
        home_key: HomeKey,
    ) -> Result<(), Refusal> {
        let core = self.clone();
        // It is all or nothing, and a home that fails at it does not open: it has as
        // long as there is, whoever was signed in at an address that went.
        let left = self.store.write_within(Lane::Control, LONGEST, move |tx| {
            let rows = core.rows_mut(tx);
            for at in rows.signed_in_at()? {
                if !core.has(&at, &home_key) {
                    rows.end_sessions_at(&at)?;
                }
            }
            rows.end_sessions_over(tx.now().0)?;
            Ok::<_, Refusal>(())
        });
        left.await
    }

    /// What the home's devices are told, which is kept with when it last
    /// changed.
    pub(crate) fn told_in(self: &Arc<Self>, tx: &WriteTx<'_>) -> Kept<Told> {
        let rows = self.rows_mut(tx);
        let last = rows.ways()?;
        let (addresses, link) = self.ways_now(last.as_ref());
        if let Some(last) = &last
            && (&last.addresses, &last.link) == (&addresses, &link)
            && last.is_taken(tx.now().0)
        {
            let (core, at) = (self.clone(), last.at);
            tx.after_commit(move || core.connections.tells_ways(at));
            return Ok(last.clone());
        }
        let told = Told {
            at: Told::next_at(last.map(|last| last.at), tx.now().0),
            addresses,
            link,
        };
        rows.put_ways(&told)?;
        let (core, at) = (self.clone(), told.at);
        tx.after_commit(move || {
            core.connections.tells_ways(at);
            core.ways.rises();
        });
        Ok(told)
    }

    /// A link for each way that is on, which brings the `invitation` of that code
    /// where there is one. To an address its plain link is the address itself.
    pub(crate) fn links(&self, rows: &Rows<'_, '_>, invitation: Option<&str>) -> Kept<Links> {
        let Opened {
            browser,
            network,
            app,
            ..
        } = self.ways.opened();
        let (_, link) = self.ways_now(rows.ways()?.as_ref());
        let at = |home: &Home| match invitation {
            Some(code) => format!("{}/invite#{code}", home.as_str()),
            None => home.as_str().to_owned(),
        };
        let page = |link: PlainLink| {
            let directory = app.as_ref()?;
            Some(link.page(directory, invitation))
        };
        Ok(Links {
            app: link.and_then(page),
            browser: browser.as_ref().map(at),
            network: network.as_ref().map(at),
        })
    }
}

/// How the home is reached, for whoever has its devices' channels.
pub struct Ways {
    core: Arc<Core>,
}

impl Ways {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// Rises whenever a device that stands is to be told anew.
    pub fn changed(&self) -> watch::Receiver<u64> {
        self.core.ways.changed.subscribe()
    }

    /// What a device that stands is told now.
    pub async fn told(&self) -> Result<Told, Refusal> {
        let core = self.core.clone();
        let read = self.core.store.read(move |tx| {
            let last = core.rows(tx).ways()?;
            let (addresses, link) = core.ways_now(last.as_ref());
            let now = core.store.now().0;
            Ok::<_, Refusal>(last.filter(|last| {
                (&last.addresses, &last.link) == (&addresses, &link) && last.is_taken(now)
            }))
        });
        if let Some(told) = read.await? {
            self.core.connections.told_ways(told.at);
            return Ok(told);
        }
        let core = self.core.clone();
        // It takes nothing on: one row is written over.
        let told = self
            .core
            .store
            .write(Lane::Control, move |tx| Ok::<_, Refusal>(core.told_in(tx)?));
        told.await
    }
}
