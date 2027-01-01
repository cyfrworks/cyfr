// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How the home is reached: what whoever starts it says of its addresses, and
//! the link that the link service brings.
//!
//! Its devices are told all of that (`prima::device::wire::Ways`), and whoever
//! invites somebody or expects a computer gets a link for each way that is on.
//! No way is told that leads to the home's own computer.

use std::sync::Arc;

use arca::{Lane, WriteTx};
use prima::Refusal;
use prima::device::wire::{Admission, Ways as Told};
use prima::identity::grammar::Home;
use prima::link::PlainLink;
use prima::secret::Secret;
use tokio::sync::watch;

use crate::Core;
use crate::rows::Kept;
use crate::tables::Rows;

/// The ways to the home that whoever starts it has opened.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Opened {
    /// The address that any browser opens.
    pub browser: Option<Home>,
    /// The one that a browser opens in its operator's own network alone.
    pub network: Option<Home>,
    /// Whether the app comes by the home's link.
    pub app: bool,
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
        } = self.ways.opened();
        let link = || {
            self.link
                .to_tell()
                .or_else(|| last.and_then(|last| last.link.clone()))
        };
        let addresses = [browser, network].into_iter().flatten().cloned();
        (addresses.collect(), app.then(link).flatten())
    }

    /// What the home's devices are told, which is kept with when it last
    /// changed.
    pub(crate) fn told_in(&self, tx: &WriteTx<'_>) -> Kept<Told> {
        let rows = self.rows_mut(tx);
        let last = rows.ways()?;
        let (addresses, link) = self.ways_now(last.as_ref());
        if let Some(last) = &last
            && (&last.addresses, &last.link) == (&addresses, &link)
        {
            return Ok(last.clone());
        }
        let told = Told {
            at: Told::next_at(last.map(|last| last.at), tx.now().0),
            addresses,
            link,
        };
        rows.put_ways(&told)?;
        let changed = self.ways.changed.clone();
        tx.after_commit(move || changed.send_modify(|times| *times += 1));
        Ok(told)
    }

    /// A link for each way that is on, which brings `admission` where there is
    /// one. To an address its plain link is the address itself.
    pub(crate) fn links(&self, rows: &Rows<'_, '_>, admission: Option<&Admission>) -> Kept<Links> {
        let Opened {
            browser, network, ..
        } = self.ways.opened();
        let (_, link) = self.ways_now(rows.ways()?.as_ref());
        // What is drawn here is said here, to whoever asked for it.
        let reveal = |code: &Secret<String>| code.expose_secret().clone();
        let at = |home: &Home| match admission {
            Some(Admission::Invitation(code)) => {
                format!("{}/invite#{}", home.as_str(), reveal(code))
            }
            Some(Admission::Setup(token)) => {
                format!("{}/setup#{}", home.as_str(), reveal(token))
            }
            None => home.as_str().to_owned(),
        };
        Ok(Links {
            app: link.map(|link| match admission {
                Some(admission) => link.bringing(admission, &reveal),
                None => link.as_str().to_owned(),
            }),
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
            let now = core.ways_now(last.as_ref());
            Ok::<_, Refusal>(last.filter(|last| (&last.addresses, &last.link) == (&now.0, &now.1)))
        });
        if let Some(told) = read.await? {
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
