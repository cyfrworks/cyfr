// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! CYFR's own forms, as the host has them: which there are, and the one table
//! of what each may call at its home.
//!
//! What a form reads, asks, checks, seals and says is the kernel's, written
//! once for both hosts (`web/prism/kernel/src/forms.ts`). Here it is a name
//! and a row. `system_port.json` has the same table, and the kernel's tests
//! run every form against it.

use prima::json::Value;
use prima::op::Replay;
use prima::{Class, EntryId, GateRejection};
use serde::Serialize;

use crate::catalog::{Catalog, Operation};
use crate::refusals::refused;
use crate::sync::frame::Answer;
use crate::wire::Raw;

/// The most calls of one form on their way at once.
pub const MAX_FORM_CALLS: usize = 32;

/// The operation whose answer names a provider's page.
pub(crate) const AUTHORIZE: &str = "vault.authorize";

/// The operation that shuts a device of its person's out of a home.
pub(crate) const REMOVE: &str = "pairing.remove";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Form {
    /// For a new credential, or for what one of theirs holds instead.
    Secret,
    Pair,
    Share,
    Security,
}

impl Form {
    pub const ALL: [Self; 4] = [Self::Secret, Self::Pair, Self::Share, Self::Security];

    /// Every operation it calls, and none beside: what settles a card, lists
    /// the cards, or opens or locks a session is the host's alone.
    pub const fn operations(self) -> &'static [&'static str] {
        match self {
            Self::Secret => &[
                "athanor.get",
                "registry.inspect",
                "settings.ways",
                AUTHORIZE,
                "vault.intake",
                "vault.list",
                "vault.providers",
                "vault.put",
            ],
            Self::Pair => &[
                "athanor.get",
                "channel.create",
                "channel.pair",
                "settings.ways",
                "vault.list",
            ],
            Self::Share => &[
                "athanor.get",
                "share.create",
                "shared_thread.everyone",
                "shared_thread.list",
                "vault.list",
            ],
            Self::Security => &[
                "athanor.get",
                "channel.list",
                "channel.update",
                "door.allow",
                "door.expect",
                "door.list",
                "feed.list",
                "invitation.create",
                "pairing.expect",
                "pairing.refuse",
                REMOVE,
                "pairing.waiting",
                "schedule.list",
                "session.end",
                "session.list",
                "session.revoke",
                "session.revoke_others",
                "settings.ways",
                "system.answers",
                "system.broaden",
                "system.forget",
                "system.reenable",
                "vault.list",
                "webhook.list",
            ],
        }
    }

    /// The stream it follows while it stands, and says its reading of is old.
    pub const fn follows(self) -> Option<&'static str> {
        match self {
            Self::Security => Some("session.changes"),
            Self::Secret | Self::Pair | Self::Share => None,
        }
    }

    /// Whether what it sends is what its person filled in there.
    pub(crate) const fn is_filled_in(self) -> bool {
        match self {
            Self::Secret | Self::Pair | Self::Share => true,
            Self::Security => false,
        }
    }

    /// The operation `named`, where it is in this form's row.
    pub(crate) fn operation(self, named: &str) -> Option<&'static Operation> {
        let named = self.operations().iter().find(|it| **it == named)?;
        Catalog::GENERATED.operation(named)
    }
}

/// Whether `args` are ones the host carries for `op`: a provider's page leads
/// back to this app, and to no browser.
pub(crate) fn is_carried(op: &str, args: &Value) -> bool {
    op != AUTHORIZE || args.get("returns").and_then(Value::as_text) == Some("native")
}

/// Whether there is nothing to say of it once it is done but how all stands
/// now, which its form says.
pub(crate) fn is_unsaid(operation: &Operation) -> bool {
    !operation.signed && operation.replay != Replay::Never
}

/// What a call came to, as its document is told it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(untagged)]
pub enum Came {
    Ok { ok: Raw },
    Refused { refusal: GateRejection },
}

impl From<Answer> for Came {
    fn from(answer: Answer) -> Self {
        match answer {
            Ok(ok) => Self::Ok { ok },
            Err(refusal) => Self::Refused { refusal },
        }
    }
}

/// A form's call that outlasted what the form asked it from: its person signed
/// for it, or its session or its document ended before it was answered.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Done {
    pub op: String,
    pub args: Raw,
    /// What its card was called, where it had one.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(flatten)]
    pub came: Came,
}

/// What is said in the place of an answer that is shown once and was there as the
/// device was locked.
pub(crate) fn shown_no_more() -> GateRejection {
    let why = "It was taken away when this computer locked.";
    refused(Class::Conflict, "shown_no_more", why)
}

/// Which operations' answers stand over a lock though they are shown once: none.
const STANDS_OVER_A_LOCK: &[&str] = &[];

impl Done {
    /// The device is locked. What is shown once goes, but for what stands: its
    /// person is told that it was made, and where to end it.
    fn locks(&mut self) {
        let operation = Catalog::GENERATED.operation(&self.op);
        let is_once = operation.is_some_and(|it| it.replay == Replay::Never);
        let is_shown = matches!(self.came, Came::Ok { .. }) && self.says_an_end();
        if is_once && is_shown && !STANDS_OVER_A_LOCK.contains(&&*self.op) {
            let refusal = shown_no_more();
            self.came = Came::Refused { refusal };
        }
    }

    /// Whether it has words for how that ended. What is unsaid has none, and
    /// from a provider's page it goes on, in the session that asked for it.
    fn says_an_end(&self) -> bool {
        let operation = Catalog::GENERATED.operation(&self.op);
        let goes_on = self.op == AUTHORIZE || operation.is_some_and(is_unsaid);
        !(goes_on && matches!(self.came, Came::Ok { .. }))
    }
}

/// A service whose models an Aqua uses by a key, by the name the application
/// and the host know it by (`host_bridge.json`). What a form fills in of it
/// is the kernel's (`web/prism/shared/src/services.ts`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Service {
    Openai,
    Openrouter,
}

impl Service {
    pub fn named(name: &str) -> Option<Self> {
        match name {
            "openai" => Some(Self::Openai),
            "openrouter" => Some(Self::Openrouter),
            _ => None,
        }
    }

    pub const fn name(self) -> &'static str {
        match self {
            Self::Openai => "openai",
            Self::Openrouter => "openrouter",
        }
    }
}

/// What a secret is entered for, where that is not any new credential.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Of {
    /// The credential it is entered for in the place of what it holds.
    Entry(EntryId),
    /// The service it is a key of.
    Service(Service),
}

/// A form as it is presented.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Shown {
    pub form: Form,
    /// The host of the account service, whose keys and passkeys it names.
    pub accounts: String,
    /// What a secret is entered for.
    #[serde(flatten, skip_serializing_if = "Option::is_none")]
    pub of: Option<Of>,
    /// What it says first: what became of something it had asked for.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub done: Option<Done>,
}

impl Shown {
    pub(crate) fn locks(&mut self) {
        if let Some(done) = &mut self.done {
            done.locks();
        }
    }

    pub(crate) fn says_an_end(&self) -> bool {
        self.done.as_ref().is_some_and(Done::says_an_end)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_form_calls_what_there_is_and_nothing_of_the_hosts_alone() {
        for form in Form::ALL {
            let row = form.operations();
            assert!(row.is_sorted_by(|one, two| one < two), "{form:?}");
            for op in row {
                assert!(form.operation(op).is_some(), "{form:?}: {op}");
            }
            for op in [
                "system.settle",
                "session.unlock",
                "session.lock",
                "system.cards",
                "message.send",
            ] {
                assert!(form.operation(op).is_none(), "{form:?}: {op}");
            }
            let stream = form.follows();
            assert!(stream.is_none_or(|it| Catalog::GENERATED.stream(it).is_some()));
            assert_ne!(stream, Some("system.cards"));
        }
    }

    #[test]
    fn a_providers_page_leads_back_to_this_app() {
        let args = |returns: &str| {
            let text = format!(r#"{{"returns": "{returns}"}}"#);
            prima::json::read(text.as_bytes()).unwrap()
        };
        assert!(is_carried(AUTHORIZE, &args("native")));
        assert!(!is_carried(AUTHORIZE, &args("browser")));
        assert!(!is_carried(AUTHORIZE, &prima::json::object([])));
        assert!(is_carried("vault.put", &args("browser")));
    }
}
