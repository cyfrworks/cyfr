// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Whether the person is there, as polkit asks them: by their own password or
//! their finger, in the system's window. What it asks is an action that lets
//! nobody do anything, and that `sign.policy` has asked each time.
//!
//! polkit shows the one sentence of that file. It takes no words from a program
//! that is not root, so what is signed is on the system surface alone.

use std::collections::HashMap;
use std::sync::Arc;

use prism_host::app::NAME;
use prism_host::keys::{Attended, CardFace, Presence, PresenceError, PresenceKind};
use prism_host::outside::Clock;
use prism_host::prima::task::BoxFuture;
use zbus::connection::Builder;
use zbus::names::OwnedUniqueName;
use zbus::zvariant::Value;
use zbus::{Connection, Message, blocking};

use super::{ANSWERS_WITHIN, asked, connected};

const SERVICE: &str = "org.freedesktop.PolicyKit1";
const ROOT: &str = "/org/freedesktop/PolicyKit1/Authority";
const AUTHORITY: &str = "org.freedesktop.PolicyKit1.Authority";
const CHECK: &str = "CheckAuthorization";

/// What the app asks polkit for, as `sign.policy` has it with the app's name.
fn action() -> String {
    format!("{NAME}.sign")
}

/// Whether polkit may ask the person.
#[derive(Clone, Copy)]
enum May {
    NotAsk = 0,
    Ask = 1,
}

/// What polkit says of the action.
#[derive(Debug)]
struct Answer {
    is_allowed: bool,
    /// Its person would have to be asked, and was not.
    is_unasked: bool,
    is_dismissed: bool,
}

impl Answer {
    /// Whether the person would be asked, as it was said without asking them.
    /// Whoever is let through unasked, by a rule of the computer's owner or as
    /// root, is shown to be there by nothing.
    fn would_ask(&self) -> bool {
        self.is_unasked && !self.is_allowed
    }
}

pub struct Prompt(pub Arc<dyn Clock>);

impl Presence for Prompt {
    fn available(&self) -> PresenceKind {
        let answer = asked(|| {
            let bus = connected(blocking::connection::Builder::system(), ANSWERS_WITHIN)?;
            let what = question(bus.unique_name(), May::NotAsk);
            read(&bus.call_method(Some(SERVICE), ROOT, Some(AUTHORITY), CHECK, &what)?)
        });
        match answer {
            Some(Ok(answer)) if answer.would_ask() => PresenceKind::DeviceCredential,
            Some(_) | None => PresenceKind::None,
        }
    }

    fn confirm<'a>(&'a self, face: &'a CardFace) -> BoxFuture<'a, Result<Attended, PresenceError>> {
        Box::pin(async {
            // The prompt is this connection's, and goes with it: polkit takes
            // away what was asked for somebody who is gone.
            let answer = async {
                let bus = Builder::system()?.build().await?;
                let unasked = asks(&bus, May::NotAsk).await?;
                if !unasked.would_ask() {
                    return Ok(None);
                }
                asks(&bus, May::Ask).await.map(Some)
            };
            match answer.await {
                Ok(Some(answer)) if answer.is_allowed => {
                    Ok(Attended::granted(face, self.0.now().steady))
                }
                Ok(Some(answer)) if answer.is_dismissed => Err(PresenceError::Cancelled),
                // Still nobody was asked: the desktop has no window for it.
                Ok(Some(answer)) if answer.is_unasked => Err(PresenceError::Unavailable),
                Ok(Some(_)) => Err(PresenceError::Failed),
                Ok(None) | Err(_) => Err(PresenceError::Unavailable),
            }
        })
    }
}

async fn asks(bus: &Connection, may: May) -> zbus::Result<Answer> {
    let what = question(bus.unique_name(), may);
    let answer = bus.call_method(Some(SERVICE), ROOT, Some(AUTHORITY), CHECK, &what);
    read(&answer.await?)
}

/// The subject, the action, no details, whether it may ask, and no name to
/// cancel it by.
type Question = (
    (&'static str, HashMap<&'static str, Value<'static>>),
    String,
    HashMap<&'static str, &'static str>,
    u32,
    &'static str,
);

/// What polkit is asked: whether the program with this connection may do
/// that.
fn question(who: Option<&OwnedUniqueName>, may: May) -> Question {
    let name = who.map(|name| name.as_str()).unwrap_or_default().to_owned();
    let subject = (
        "system-bus-name",
        HashMap::from([("name", Value::from(name))]),
    );
    let details: HashMap<&str, &str> = HashMap::new();
    (subject, action(), details, may as u32, "")
}

fn read(answer: &Message) -> zbus::Result<Answer> {
    type Said = (bool, bool, HashMap<String, String>);
    let ((is_allowed, is_unasked, details),): (Said,) = answer.body().deserialize()?;
    Ok(Answer {
        is_allowed,
        is_unasked,
        is_dismissed: details.contains_key("polkit.dismissed"),
    })
}

#[cfg(test)]
mod tests {
    /// Whoever is at another screen, or at none, is no proof of a person here.
    #[test]
    fn the_file_has_the_person_asked_each_time() {
        let policy = include_str!("sign.policy");
        let actions: Vec<&str> = policy.split("<action id=\"").skip(1).collect();
        assert_eq!(actions.len(), 1);
        assert!(actions[0].starts_with("@APP@.sign\""));
        for (who, may) in [("any", "no"), ("inactive", "no"), ("active", "auth_self")] {
            let line = format!("<allow_{who}>{may}</allow_{who}>");
            assert_eq!(policy.matches(&line).count(), 1, "{line}");
        }
    }
}
