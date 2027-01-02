// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Linux: the key in the desktop's keyring, the login manager's lock, and the
//! system's own prompt by polkit. Each is a service of one of the two buses.

use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::thread;
use std::time::Duration;

use prism_host::outside::Clock;
use rustix::process::{DumpableBehavior, set_dumpable_behavior};
use zbus::blocking::connection::Builder;
use zbus::blocking::fdo::DBusProxy;
use zbus::blocking::{Connection, MessageIterator};
use zbus::message::Type;
use zbus::zvariant::{OwnedObjectPath, OwnedValue};
use zbus::{MatchRule, Message};

use crate::Platform;

mod front;
mod keyring;
mod keys;
mod login;
mod prompt;
mod publish;
mod refuse;
mod rights;
mod sealed;
mod shown;

pub use front::is_another_in_front;
pub use keys::{sees_keys, went_down};
pub use publish::{NO_LINKS, move_new};
pub use refuse::refuse;
pub use rights::keeps_list;
pub use shown::{Shown, shown};

/// How long a service has to answer what no person is asked for.
const ANSWERS_WITHIN: Duration = Duration::from_secs(5);

/// How long a desktop has to say whether it ends: its person has just pressed.
const SAYS_WITHIN: Duration = Duration::from_secs(1);

/// Where a service says that there is no such object.
const NOWHERE: &str = "/";

/// The bus itself, whose name nobody on it can take.
const BUS: &str = "org.freedesktop.DBus";

pub fn open(folder: &Path, clock: Arc<dyn Clock>) -> Platform {
    // Neither a core file nor another program of the person's has this one's
    // memory, in which a seed is open for each signature.
    if let Err(why) = set_dumpable_behavior(DumpableBehavior::NotDumpable) {
        eprintln!("this program's memory can be read by others: {why}");
    }
    let records = keyring::Records::of(folder);
    let watch = login::Watch::new(records.clone());
    Platform {
        holder: Arc::new(keyring::Keyring::new(watch.clone(), records)),
        watch: Arc::new(watch),
        presence: Arc::new(prompt::Prompt(clock)),
        sessions: None,
    }
}

/// Whether the person's session at the computer is ending. KDE alone closes
/// each window for that, as its person would, and waits for those that stay. It
/// says so by then, and any other desktop has nobody of that name.
pub fn session_ends() -> bool {
    let says = asked(|| {
        let bus = connected(Builder::session(), SAYS_WITHIN)?;
        let interface = Some("org.kde.KSMServerInterface");
        let (to, at) = (Some("org.kde.ksmserver"), "/KSMServer");
        let answer = bus.call_method(to, at, interface, "isShuttingDown", &())?;
        answer.body().deserialize()
    });
    matches!(says, Some(Ok(true)))
}

fn held<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// What `asks` comes to on a thread of its own, or none where it panicked:
/// whoever calls may be of an async runtime, in which zbus cannot wait for an
/// answer.
fn asked<T: Send>(asks: impl FnOnce() -> T + Send) -> Option<T> {
    thread::scope(|scope| scope.spawn(asks).join().ok())
}

/// Starts what goes on by itself: a watch, or the wait for a person.
#[expect(
    clippy::disallowed_methods,
    reason = "the client has one life, its process's, and each of these is of that life"
)]
fn starts(work: impl FnOnce() + Send + 'static) {
    thread::spawn(work);
}

/// A connection to one of the buses, on which every call ends in time.
fn connected(to: zbus::Result<Builder<'_>>, within: Duration) -> zbus::Result<Connection> {
    to?.method_timeout(within).build()
}

/// What `interface` of the object says of itself now. It is never one that
/// was kept from before.
fn property<T>(
    bus: &Connection,
    service: &str,
    path: &str,
    interface: &str,
    name: &str,
) -> zbus::Result<T>
where
    T: TryFrom<OwnedValue>,
    T::Error: Into<zbus::Error>,
{
    let properties = Some("org.freedesktop.DBus.Properties");
    let answer = bus.call_method(Some(service), path, properties, "Get", &(interface, name))?;
    let value: OwnedValue = answer.body().deserialize()?;
    T::try_from(value).map_err(Into::into)
}

/// A service, and the path that all it speaks of is under.
#[derive(Clone, Copy)]
struct Service {
    name: &'static str,
    under: &'static str,
}

/// One of `services` said something, or came to be another.
struct Heard {
    of: &'static str,
    message: Message,
}

impl Heard {
    /// Whether the service is no more who it was.
    fn is_another(&self) -> bool {
        let header = self.message.header();
        header.sender().is_some_and(|it| it.as_str() == BUS)
    }

    /// Whether it says `member` of the object at `path`.
    fn says(&self, member: &str, path: &OwnedObjectPath) -> bool {
        let header = self.message.header();
        !self.is_another()
            && header.member().is_some_and(|it| it.as_str() == member)
            && header.path().is_some_and(|it| *it == **path)
    }
}

/// Every signal of `services` from here on, and each change of who they are. It
/// ends with the bus. Whoever hears them asks again how things stand: a signal
/// says when to look, and hardly ever what is so.
///
/// A rule holds back what others tell everybody, and not what somebody sends
/// this very connection, which on the system's bus any account may. So a signal
/// counts where the service's owner sent it, and nowhere else.
///
/// They ask on another connection than `bus`. What comes over one waits in one
/// queue, the answers too, and a full queue lets no answer through.
fn signals(
    bus: &Connection,
    services: &[Service],
) -> zbus::Result<impl Iterator<Item = Heard> + use<>> {
    let heard = MessageIterator::from(bus);
    let asks = DBusProxy::new(bus)?;
    let signal = || MatchRule::builder().msg_type(Type::Signal);
    let mut owners = Vec::new();
    for Service { name, under } in services {
        let its = signal().sender(*name)?.path_namespace(*under)?;
        let who = signal().sender(BUS)?.member("NameOwnerChanged")?;
        asks.add_match_rule(its.build())?;
        asks.add_match_rule(who.arg(0, *name)?.build())?;
        // One that nobody has yet is had by nobody.
        let owner = asks.get_name_owner((*name).try_into()?).ok();
        owners.push((*name, owner.map(|it| it.to_string())));
    }
    Ok(heard.map_while(Result::ok).filter_map(move |message| {
        if message.message_type() != Type::Signal {
            return None;
        }
        let sender = message.header().sender()?.to_string();
        let of = if sender == BUS {
            let changed: (String, String, String) = message.body().deserialize().ok()?;
            let owner = owners.iter_mut().find(|(name, _)| *name == changed.0)?;
            owner.1 = Some(changed.2).filter(|it| !it.is_empty());
            owner.0
        } else {
            let is_its = |(_, owner): &&(_, Option<String>)| owner.as_ref() == Some(&sender);
            owners.iter().find(is_its)?.0
        };
        Some(Heard { of, message })
    }))
}
