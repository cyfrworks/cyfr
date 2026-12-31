// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The lock, as those who know it say at the moment they are asked: the login
//! manager, of the session the person has a screen in, of its being the one in
//! front, and of the machine's sleep; and the lockers of the desktops that tell
//! the login manager nothing. A locker that tells neither is not seen to lock.
//!
//! Two things nobody can be asked, since only a signal says them, and they are
//! remembered: that the session was asked to lock, and that the keyring is
//! locked. One thread hears the signals and does nothing else, so that no one
//! waits behind whoever is being told of the last. Another tells them.
//!
//! Before the machine sleeps the login manager waits for whoever asked it to,
//! and that is until the sleep was told of.

use std::collections::HashMap;
use std::sync::{Arc, Condvar, Mutex, PoisonError};
use std::time::Duration;

use prism_host::lock::{DeviceState, LockWatch, WatchError};
use zbus::blocking::Connection;
use zbus::blocking::connection::Builder;
use zbus::blocking::fdo::DBusProxy;
use zbus::zvariant::{OwnedFd, OwnedObjectPath, OwnedValue};

use super::keyring::Records;
use super::{Heard, NOWHERE, Service, asked, connected, held, keyring, property, signals, starts};

const MANAGER: Service = Service {
    name: "org.freedesktop.login1",
    under: "/org/freedesktop/login1",
};
/// The person who asks.
const SELF: &str = "/org/freedesktop/login1/user/self";

/// The lockers that say by their own name on the person's bus whether they are
/// in front, and to the login manager nothing.
const LOCKERS: [Service; 3] = [
    Service {
        name: "org.cinnamon.ScreenSaver",
        under: "/org/cinnamon/ScreenSaver",
    },
    Service {
        name: "org.mate.ScreenSaver",
        under: "/org/mate/ScreenSaver",
    },
    Service {
        name: "org.xfce.ScreenSaver",
        under: "/org/xfce/ScreenSaver",
    },
];

/// How long any of them has to say how things stand. Whoever asks holds the
/// host's own state meanwhile.
const SAYS_WITHIN: Duration = Duration::from_secs(1);

type On = Box<dyn Fn(DeviceState) + Send + Sync>;

/// What nobody can be asked again.
#[derive(Default)]
struct Known {
    /// Whether every signal is heard, and every change told. Where they are
    /// not, nothing is known.
    is_watched: bool,
    /// Whether the session was asked to lock, and nobody has unlocked it since:
    /// that it is locked is said once its desktop has done so.
    is_locking: bool,
    keyring_is_locked: bool,
    /// Something was heard that nobody was told of yet, and whether a lock was
    /// among it, which may be over by now.
    is_news: bool,
    was_locked: bool,
    /// For as long as it is held, the login manager waits before a sleep.
    delay: Option<OwnedFd>,
}

struct Lock {
    known: Mutex<Known>,
    heard: Condvar,
    desk: Mutex<Option<Arc<Desk>>>,
    records: Records,
}

#[derive(Clone)]
pub struct Watch(Arc<Lock>);

/// While there is one, the watch is whole. A thread of it that ends, however it
/// does, takes its own with it.
struct Whole(Watch);

impl Drop for Whole {
    fn drop(&mut self) {
        self.0
            .hears(|known| (known.is_watched, known.delay) = (false, None));
    }
}

impl Watch {
    pub fn new(records: Records) -> Self {
        Self(Arc::new(Lock {
            known: Mutex::default(),
            heard: Condvar::new(),
            desk: Mutex::default(),
            records,
        }))
    }

    /// Asks the keyring whether it is locked.
    fn looks_at_the_keyring(&self) -> bool {
        let is_locked = keyring::is_locked(&self.0.records);
        self.hears(|known| known.keyring_is_locked = is_locked);
        is_locked
    }

    fn hears(&self, what: impl FnOnce(&mut Known)) {
        let mut known = held(&self.0.known);
        what(&mut known);
        known.is_news = true;
        self.0.heard.notify_all();
    }

    fn desk(&self) -> Option<Arc<Desk>> {
        held(&self.0.desk).clone()
    }

    /// Hears the login manager until the bus ends.
    fn hears_the_manager(&self, desk: &Desk, signals: impl Iterator<Item = Heard>) {
        for heard in signals {
            // Of what was asked of the one before, another knows nothing.
            let is_another = heard.is_another();
            let says = Says::of(&heard, || desk.session());
            self.hears(|known| {
                if is_another {
                    known.delay = None;
                }
                known.hears(says);
            });
        }
    }

    /// Hears the lockers and the keyring until the bus ends.
    fn hears_the_desktop(&self, signals: impl Iterator<Item = Heard>) {
        for heard in signals {
            if heard.of == keyring::SERVICE.name {
                self.looks_at_the_keyring();
                continue;
            }
            let is_active = heard.message.body().deserialize::<bool>();
            self.hears(|known| match is_active {
                Ok(true) => known.hears(Says::Locked),
                Ok(false) => known.hears(Says::Unlocked),
                Err(_) => {}
            });
        }
    }

    /// Tells `on` of each change since `last`, for as long as there is a
    /// program.
    fn tells(&self, desk: &Desk, on: &On, mut last: DeviceState) {
        loop {
            let was_locked = {
                let known = held(&self.0.known);
                // Whoever does not answer is asked again by themselves.
                let is_known = last != DeviceState::Unknown && known.delay.is_some();
                let is_settled = is_known || last == DeviceState::Suspended;
                let mut known = if is_settled {
                    let heard = self.0.heard.wait_while(known, |known| !known.is_news);
                    heard.unwrap_or_else(PoisonError::into_inner)
                } else {
                    let heard = &self.0.heard;
                    let heard = heard.wait_timeout_while(known, SAYS_WITHIN, |it| !it.is_news);
                    heard.unwrap_or_else(PoisonError::into_inner).0
                };
                known.is_news = false;
                std::mem::take(&mut known.was_locked)
            };
            let state = self.state();
            if was_locked && last == DeviceState::Unlocked && state == last {
                on(DeviceState::Locked);
                on(state);
            } else if state != last {
                on(state);
            }
            last = state;
            // Whoever had to know of a sleep does now: it may begin.
            let is_held = held(&self.0.known).delay.is_some();
            if state == DeviceState::Suspended {
                held(&self.0.known).delay = None;
            } else if !is_held {
                let delay = desk.delay().ok();
                held(&self.0.known).delay = delay;
            }
        }
    }
}

impl LockWatch for Watch {
    fn state(&self) -> DeviceState {
        if !held(&self.0.known).is_watched {
            return DeviceState::Unknown;
        }
        let desk = self.desk();
        let asked = asked(|| desk.map(|desk| desk.state()));
        // What was heard while they were asked counts too.
        let known = held(&self.0.known);
        match asked.flatten() {
            _ if !known.is_watched => DeviceState::Unknown,
            Some(Ok(DeviceState::Unlocked)) if known.is_locking => DeviceState::Locked,
            Some(Ok(DeviceState::Unlocked)) if known.keyring_is_locked => DeviceState::KeyLocked,
            Some(Ok(state)) => state,
            Some(Err(_)) | None => DeviceState::Unknown,
        }
    }

    fn watch(&self, on: On) -> Result<(), WatchError> {
        let begun = asked(|| {
            let desk = Desk::found()?;
            desk.session()?;
            let delay = desk.delay()?;
            let system = connected(Builder::system(), SAYS_WITHIN)?;
            let manager = signals(&system, &[MANAGER])?;
            zbus::Result::Ok((desk, delay, manager))
        });
        let (desk, delay, manager) = begun
            .unwrap_or(Err(zbus::Error::InvalidReply))
            .map_err(|why| WatchError(format!("the login manager (logind) says: {why}")))?;
        let desk = Arc::new(desk);
        *held(&self.0.desk) = Some(desk.clone());
        self.hears(|known| {
            known.is_watched = true;
            known.delay = Some(delay);
        });

        let (watch, asks) = (self.clone(), desk.clone());
        starts(move || {
            let whole = Whole(watch);
            whole.0.hears_the_manager(&asks, manager);
        });
        // Where there is no such bus there is no locker on it, and no key.
        let desktop = asked(|| {
            let bus = connected(Builder::session(), SAYS_WITHIN)?;
            let [cinnamon, mate, xfce] = LOCKERS;
            signals(&bus, &[cinnamon, mate, xfce, keyring::SERVICE])
        });
        if let Some(Ok(desktop)) = desktop {
            let watch = self.clone();
            starts(move || {
                let whole = Whole(watch);
                if whole.0.looks_at_the_keyring() {
                    keyring::has_it_opened(whole.0.0.records.clone());
                }
                whole.0.hears_the_desktop(desktop);
            });
        }
        let last = self.state();
        let watch = self.clone();
        starts(move || {
            let whole = Whole(watch);
            whole.0.tells(&desk, &on, last);
        });
        Ok(())
    }
}

/// What a signal says of the lock that nobody can be asked.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Says {
    /// The session is to lock.
    Locks,
    Locked,
    Unlocked,
    /// To look again.
    Nothing,
}

impl Says {
    fn of(heard: &Heard, session: impl Fn() -> zbus::Result<OwnedObjectPath>) -> Self {
        let member = heard.message.header().member().map(|it| it.to_string());
        let says = match member.as_deref() {
            Some("Lock") => Self::Locks,
            Some("Unlock") => Self::Unlocked,
            Some("PropertiesChanged") => match hint_of(heard) {
                Some(true) => Self::Locked,
                Some(false) => Self::Unlocked,
                None => return Self::Nothing,
            },
            _ => return Self::Nothing,
        };
        // Where nobody says whose session it is, it is no unlock of this one.
        let is_its = match session() {
            Ok(session) => heard.says(member.as_deref().unwrap_or_default(), &session),
            Err(_) => says != Self::Unlocked,
        };
        if is_its { says } else { Self::Nothing }
    }
}

/// Whether the desktop says by the signal that it is locked, or that it is not.
fn hint_of(heard: &Heard) -> Option<bool> {
    type Changed = (String, HashMap<String, OwnedValue>, Vec<String>);
    let changed: Changed = heard.message.body().deserialize().ok()?;
    changed.1.get("LockedHint")?.try_into().ok()
}

impl Known {
    fn hears(&mut self, says: Says) {
        match says {
            Says::Locks => (self.is_locking, self.was_locked) = (true, true),
            Says::Locked => self.was_locked = true,
            Says::Unlocked => self.is_locking = false,
            Says::Nothing => {}
        }
    }
}

/// Those who say how things stand, as one connection to each bus asks them.
struct Desk {
    system: Connection,
    session: Option<Connection>,
}

impl Desk {
    fn found() -> zbus::Result<Self> {
        Ok(Self {
            system: connected(Builder::system(), SAYS_WITHIN)?,
            session: connected(Builder::session(), SAYS_WITHIN).ok(),
        })
    }

    /// The session the person has a screen in. It is not the one this program
    /// was started from, which may be of no screen, and is then never locked.
    fn session(&self) -> zbus::Result<OwnedObjectPath> {
        let user = "org.freedesktop.login1.User";
        let display: OwnedValue = property(&self.system, MANAGER.name, SELF, user, "Display")?;
        let (_, path): (String, OwnedObjectPath) = display.try_into()?;
        if path.as_str() == NOWHERE {
            let why = "this person has no session with a screen";
            return Err(zbus::Error::Failure(why.to_owned()));
        }
        Ok(path)
    }

    fn delay(&self) -> zbus::Result<OwnedFd> {
        let what = ("sleep", "CYFR", "Stops signing before the sleep", "delay");
        let manager = Some("org.freedesktop.login1.Manager");
        let (to, at) = (Some(MANAGER.name), MANAGER.under);
        let answer = self.system.call_method(to, at, manager, "Inhibit", &what)?;
        answer.body().deserialize()
    }

    fn state(&self) -> zbus::Result<DeviceState> {
        let sleeps = "PreparingForSleep";
        let manager = "org.freedesktop.login1.Manager";
        if property(&self.system, MANAGER.name, MANAGER.under, manager, sleeps)? {
            return Ok(DeviceState::Suspended);
        }
        let session = self.session()?;
        let of = |name| {
            let session_of = "org.freedesktop.login1.Session";
            property::<bool>(&self.system, MANAGER.name, &session, session_of, name)
        };
        let is_open = of("Active")? && !of("LockedHint")? && !self.is_locked_by_its_locker()?;
        Ok(if is_open {
            DeviceState::Unlocked
        } else {
            DeviceState::Locked
        })
    }

    /// Whether a locker is in front. One that is there and does not answer may
    /// be.
    fn is_locked_by_its_locker(&self) -> zbus::Result<bool> {
        let Some(bus) = &self.session else {
            return Ok(false);
        };
        let names = DBusProxy::new(bus)?;
        for Service { name, under } in LOCKERS {
            if names.name_has_owner(name.try_into()?)? {
                let answer = bus.call_method(Some(name), under, Some(name), "GetActive", &())?;
                if answer.body().deserialize()? {
                    return Ok(true);
                }
            }
        }
        Ok(false)
    }
}
