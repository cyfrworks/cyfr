// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The lock, as the login manager tells it: of the person's own session, of
//! its being the one at the screen, and of the machine's sleep. A desktop that
//! locks tells it so. One whose locker says nothing there is not seen to lock.
//!
//! Before the machine sleeps the login manager waits for whoever asked it to.
//! So the state is `Suspended` from before the sleep until it was asked again
//! how things stand after it, and nothing is signed on what was so before.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use prism_host::lock::{DeviceState, LockWatch, WatchError};
use zbus::Message;
use zbus::blocking::Connection;
use zbus::blocking::connection::Builder;
use zbus::zvariant::{OwnedFd, OwnedObjectPath, OwnedValue};

use super::{asked, connected, held, is, is_of_service, keyring, property, signals, starts};

const SERVICE: &str = "org.freedesktop.login1";
const ROOT: &str = "/org/freedesktop/login1";
const MANAGER: &str = "org.freedesktop.login1.Manager";
const SESSION: &str = "org.freedesktop.login1.Session";

type On = Box<dyn Fn(DeviceState) + Send + Sync>;

/// The device is as its session is, and locked for as long as its keyring is.
struct Seen {
    session: DeviceState,
    keyring_is_locked: bool,
}

struct Told {
    on: On,
    last: DeviceState,
}

struct State {
    seen: Mutex<Seen>,
    /// Held while somebody is told, so that the last they hear is the last
    /// that was so.
    told: Mutex<Option<Told>>,
}

#[derive(Clone)]
pub struct Watch(Arc<State>);

impl Default for Watch {
    fn default() -> Self {
        Self(Arc::new(State {
            seen: Mutex::new(Seen {
                session: DeviceState::Unknown,
                keyring_is_locked: false,
            }),
            told: Mutex::default(),
        }))
    }
}

impl Watch {
    pub fn keyring(&self, is_locked: bool) {
        self.see(|seen| seen.keyring_is_locked = is_locked);
    }

    fn see(&self, change: impl FnOnce(&mut Seen)) {
        change(&mut held(&self.0.seen));
        let mut told = held(&self.0.told);
        let state = self.state();
        if let Some(told) = told.as_mut().filter(|told| told.last != state) {
            told.last = state;
            (told.on)(state);
        }
    }
}

impl LockWatch for Watch {
    fn state(&self) -> DeviceState {
        let seen = held(&self.0.seen);
        match seen.session {
            DeviceState::Unlocked if seen.keyring_is_locked => DeviceState::Locked,
            state => state,
        }
    }

    fn watch(&self, on: On) -> Result<(), WatchError> {
        let begun = asked(|| {
            let (mut login, signals) = Login::begin()?;
            let state = login.state();
            self.see(|seen| seen.session = state);
            zbus::Result::Ok((login, signals))
        });
        let (mut login, signals) = begun
            .unwrap_or(Err(zbus::Error::InvalidReply))
            .map_err(|why| WatchError(format!("the login manager (logind) says: {why}")))?;
        let watch = self.clone();
        starts(move || {
            for signal in signals {
                login.hears(&signal);
                let state = login.state();
                watch.see(|seen| seen.session = state);
                login.waits_no_more(state);
            }
            watch.see(|seen| seen.session = DeviceState::Unknown);
        });
        keyring::follow(self.clone());
        let mut told = held(&self.0.told);
        let last = self.state();
        *told = Some(Told { on, last });
        Ok(())
    }
}

/// The login manager, as one connection asks it.
struct Login {
    bus: Connection,
    /// Whether the session was asked to lock, and nobody has unlocked it
    /// since: that it is locked is said once its desktop has done so.
    is_locking: bool,
    /// For as long as it is held, the login manager waits before a sleep.
    delay: Option<OwnedFd>,
}

impl Login {
    fn begin() -> zbus::Result<(Self, impl Iterator<Item = Message> + use<>)> {
        let signals = signals(&connected(Builder::system())?, SERVICE, ROOT)?;
        let mut login = Self {
            bus: connected(Builder::system())?,
            is_locking: false,
            delay: None,
        };
        login.session()?;
        login.delays()?;
        Ok((login, signals))
    }

    /// The person's own session: the one this process is of, or else the one
    /// they have a screen in, since a desktop's programs are of none.
    fn session(&self) -> zbus::Result<OwnedObjectPath> {
        let manager = Some(MANAGER);
        let answer =
            self.bus
                .call_method(Some(SERVICE), ROOT, manager, "GetSession", &("auto",))?;
        answer.body().deserialize()
    }

    fn delays(&mut self) -> zbus::Result<()> {
        let what = ("sleep", "CYFR", "Stops signing before the sleep", "delay");
        let answer = self
            .bus
            .call_method(Some(SERVICE), ROOT, Some(MANAGER), "Inhibit", &what)?;
        self.delay = Some(answer.body().deserialize()?);
        Ok(())
    }

    fn hears(&mut self, signal: &Message) {
        // Another manager has nothing of what was asked of the one before.
        if is_of_service(signal) {
            self.delay = None;
        }
        let Ok(session) = self.session() else {
            return;
        };
        if is(signal, "Lock", &session) {
            self.is_locking = true;
        } else if is(signal, "Unlock", &session) || says_unlocked(signal, &session) {
            self.is_locking = false;
        }
    }

    /// How things stand now. What the login manager does not say is unknown.
    fn state(&mut self) -> DeviceState {
        self.asks().unwrap_or(DeviceState::Unknown)
    }

    fn asks(&mut self) -> zbus::Result<DeviceState> {
        let root = OwnedObjectPath::try_from(ROOT)?;
        if property(&self.bus, SERVICE, &root, MANAGER, "PreparingForSleep")? {
            return Ok(DeviceState::Suspended);
        }
        if self.delay.is_none() {
            self.delays()?;
        }
        let session = self.session()?;
        let of = |name| property::<bool>(&self.bus, SERVICE, &session, SESSION, name);
        let is_unlocked = of("Active")? && !of("LockedHint")? && !self.is_locking;
        Ok(if is_unlocked {
            DeviceState::Unlocked
        } else {
            DeviceState::Locked
        })
    }

    /// Whoever had to know of the sleep does: it may begin.
    fn waits_no_more(&mut self, state: DeviceState) {
        if state == DeviceState::Suspended {
            self.delay = None;
        }
    }
}

/// Whether the desktop says by `signal` that it is locked no more.
fn says_unlocked(signal: &Message, session: &OwnedObjectPath) -> bool {
    type Changed = (String, HashMap<String, OwnedValue>, Vec<String>);
    is(signal, "PropertiesChanged", session)
        && signal.body().deserialize::<Changed>().is_ok_and(|it| {
            let hint = it.1.get("LockedHint");
            hint.is_some_and(|hint| bool::try_from(hint) == Ok(false))
        })
}
