// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A passkey for the proof of somebody new (`newcomer.mjs`), in the place of a system's
//! own window for one: `packages.sh` lays it over `apps/prism/platform/src/passkeys.rs`
//! for the package `newcomer`, and for no other.
//!
//! **It is in no release.** What signs here is the host's `testkit`, which no release
//! build takes (`scripts/release-guards.sh`), and a program that has `MARK` in it is packed
//! for none (`apps/prism/package/linux/package.sh`).
//!
//! It has no window. Whoever is at the desktop says in a file of theirs what its person
//! does (`SAYS`), a line for each time that it asks: `touches`, `closes`, or `has none`.

use std::future::poll_fn;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, PoisonError};
use std::task::{Poll, Waker};
use std::time::Duration;
use std::{env, fs, thread};

use prism_host::passkeys::{Ask, Given, Made, Make, Passkeys, Ungiven};
use prism_host::prima::identity::grammar::Address;
use prism_host::prima::task::BoxFuture;
use prism_host::testkit::FakePasskey;

/// By what a program is known that has this in it.
const MARK: &str = "the proof's own passkey, which is in no release";
const SAYS: &str = "passkey-says";
/// Whose it is, as it was made last.
const OF: &str = "passkey-of";

struct Its {
    passkey: FakePasskey,
    folder: PathBuf,
}

pub fn passkeys(site: &str) -> Option<Arc<dyn Passkeys>> {
    let at = Address::parse(&format!("https://{site}"))?.home();
    let folder = env::var_os("HOME")?.into();
    eprintln!("{MARK}");
    let passkey = FakePasskey::at(1, at);
    Some(Arc::new(Its { passkey, folder }))
}

impl Its {
    /// What its person does, once they did. Nobody waits for it any more where this is let
    /// go of.
    async fn says(&self) -> Result<(), Ungiven> {
        let waits = Arc::new(Mutex::new((None::<String>, None::<Waker>)));
        let (tells, file) = (Arc::downgrade(&waits), self.folder.join(SAYS));
        let watches = move || {
            while let Some(waits) = tells.upgrade() {
                let said = fs::read_to_string(&file).unwrap_or_default();
                // All of it is there by then.
                if said.ends_with('\n') {
                    let _ = fs::remove_file(&file);
                    let mut waits = waits.lock().unwrap_or_else(PoisonError::into_inner);
                    waits.0 = Some(said);
                    if let Some(waker) = waits.1.take() {
                        waker.wake();
                    }
                    return;
                }
                drop(waits);
                thread::sleep(Duration::from_millis(50));
            }
        };
        let watching = thread::Builder::new().spawn(watches);
        watching.map_err(|_| Ungiven::Nothing)?;
        let said = poll_fn(|context| {
            let mut waits = waits.lock().unwrap_or_else(PoisonError::into_inner);
            waits.1 = Some(context.waker().clone());
            waits.0.take().map_or(Poll::Pending, Poll::Ready)
        });
        match said.await.trim() {
            "touches" => Ok(()),
            "closes" => Err(Ungiven::Closed),
            _ => Err(Ungiven::Nothing),
        }
    }
}

impl Passkeys for Its {
    fn ask<'a>(&'a self, ask: &'a Ask) -> BoxFuture<'a, Result<Given, Ungiven>> {
        Box::pin(async move {
            self.says().await?;
            let of = fs::read(self.folder.join(OF)).map_err(|_| Ungiven::Nothing)?;
            let of = of.try_into().map_err(|_| Ungiven::Nothing)?;
            Ok(self.passkey.gives(&of, &ask.challenge))
        })
    }

    fn make<'a>(&'a self, make: &'a Make) -> BoxFuture<'a, Result<Made, Ungiven>> {
        Box::pin(async move {
            self.says().await?;
            fs::write(self.folder.join(OF), make.user_id).map_err(|_| Ungiven::Nothing)?;
            Ok(self.passkey.made(make))
        })
    }
}
