// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Linux: the key in the desktop's keyring, the login manager's lock, and the
//! system's own prompt by polkit. Each is a service of one of the two buses.

use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::thread;
use std::time::Duration;

use prism_host::outside::Clock;
use zbus::blocking::connection::Builder;
use zbus::blocking::fdo::DBusProxy;
use zbus::blocking::{Connection, MessageIterator};
use zbus::message::Type;
use zbus::zvariant::{OwnedObjectPath, OwnedValue};
use zbus::{MatchRule, Message};

use crate::Platform;

mod keyring;
mod login;
mod prompt;

/// How long a service has to answer what no person is asked for.
const ANSWERS_WITHIN: Duration = Duration::from_secs(5);

/// Where a service says that there is no such object.
const NOWHERE: &str = "/";

pub fn open(folder: &Path, clock: Arc<dyn Clock>) -> Platform {
    let watch = login::Watch::default();
    Platform {
        holder: Arc::new(keyring::Keyring::new(watch.clone(), folder)),
        watch: Arc::new(watch),
        presence: Arc::new(prompt::Prompt(clock)),
        sessions: None,
    }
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
fn connected(to: zbus::Result<Builder<'_>>) -> zbus::Result<Connection> {
    to?.method_timeout(ANSWERS_WITHIN).build()
}

/// What `interface` of the object says of itself now. It is never one that
/// was kept from before.
fn property<T>(
    bus: &Connection,
    service: &str,
    path: &OwnedObjectPath,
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

/// Every signal of `service` from here on, and each change of who it is. It
/// ends with the bus. Whoever reads them asks again how things stand: a signal
/// says when to look, and not what is so.
///
/// They ask on another connection than `bus`. What comes over one waits in one
/// queue, the answers too, and a full queue lets no answer through.
fn signals(
    bus: &Connection,
    service: &'static str,
    under: &'static str,
) -> zbus::Result<impl Iterator<Item = Message> + use<>> {
    let heard = MessageIterator::from(bus);
    let its = MatchRule::builder()
        .msg_type(Type::Signal)
        .sender(service)?
        .path_namespace(under)?;
    let who = MatchRule::builder()
        .msg_type(Type::Signal)
        .sender("org.freedesktop.DBus")?
        .member("NameOwnerChanged")?
        .arg(0, service)?;
    let rules = DBusProxy::new(bus)?;
    rules.add_match_rule(its.build())?;
    rules.add_match_rule(who.build())?;
    let heard = heard.map_while(Result::ok);
    Ok(heard.filter(|message| message.message_type() == Type::Signal))
}

/// Whether `message` is the signal `member` of the object at `path`.
fn is(message: &Message, member: &str, path: &OwnedObjectPath) -> bool {
    let header = message.header();
    header.member().is_some_and(|it| it.as_str() == member)
        && header.path().is_some_and(|it| *it == **path)
}

/// Whether `message` says that the service came to be another, or is gone.
fn is_of_service(message: &Message) -> bool {
    let header = message.header();
    header
        .member()
        .is_some_and(|it| it.as_str() == "NameOwnerChanged")
}
