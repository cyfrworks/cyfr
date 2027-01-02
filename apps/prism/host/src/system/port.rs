// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The private port between the host and the system document.
//!
//! The document's first act hands the host its channel, and is no message
//! here: it carries no token, because none exists yet. Everything it says
//! afterwards answers one presentation, by its token.

use std::fmt;

use prima::GateRejection;
use prima::identity::Identifier;
use prima::json::{self, Value};
use serde::Serialize;
use zeroize::Zeroizing;

use super::card::{Card, Verdict};
use super::form::Came;
use super::page::{Fact, Page};
use crate::bridge::{MAX_ARGS_BYTES, MAX_BESIDE_BYTES, MAX_COPY_CHARS, MAX_MESSAGE_DEPTH};
use crate::commands::Command;
use crate::signin::{Account, Called};
use crate::wire::{Fields, Raw, Text, Unfit, Wiped, text as text_of, written};

/// Which home asks, from the host's own record of it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct HomeFace {
    pub name: String,
    pub origin: String,
    pub account: AccountFace,
}

/// Whose account it is. How it is said is the document's own.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct AccountFace {
    pub id: String,
    /// The name it holds, where it holds one.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
}

impl AccountFace {
    /// The account of this identifier, as the registry `called` it.
    pub(crate) fn of(identifier: &Identifier, called: &Called) -> Self {
        let name = match called {
            Called::Held(name) => Some(name.clone()),
            Called::Nothing | Called::Unread => None,
        };
        let id = identifier.to_string();
        Self { id, name }
    }
}

impl From<&Account> for AccountFace {
    fn from(account: &Account) -> Self {
        Self {
            id: account.identifier.to_string(),
            name: account.handle.clone(),
        }
    }
}

/// One presentation.
#[derive(Clone, PartialEq, Eq, Serialize)]
pub struct Showing {
    /// 32 random bytes, good for one response.
    pub token: String,
    pub seq: u64,
    /// None for a page that is of no home.
    pub home: Option<HomeFace>,
    /// Its person may be typing for a prompt of the system's that is gone:
    /// no key counts until they have rested.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub rests: bool,
}

/// Why a presentation closed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Why {
    Answered,
    SettledElsewhere,
    Withdrawn,
    Expired,
    Revoked,
    Replaced,
}

/// What the host itself asks before it acts.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Asks {
    OpenLink,
    Download,
}

/// Which presentation it is and never the token that answers it.
impl fmt::Debug for Showing {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "presentation {}", self.seq)
    }
}

/// The host to the document.
#[derive(Clone, PartialEq, Serialize)]
#[serde(tag = "t", rename_all = "snake_case")]
pub enum ToSystem {
    Card {
        showing: Showing,
        /// The stored record, unchanged.
        #[serde(serialize_with = "whole")]
        card: Card,
        /// A call made in this app waits for it: it cannot be set aside.
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        own: bool,
        /// It is asked in the place of one its person signed.
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        again: bool,
        /// What its person filled in to a form goes with it.
        #[serde(skip_serializing_if = "std::ops::Not::not")]
        filled: bool,
    },
    Page {
        showing: Showing,
        page: Page,
    },
    Ask {
        showing: Showing,
        ask: Asks,
        facts: Vec<Fact>,
    },
    /// The guard elapsed with nothing changed, and the window in front, for the
    /// `nth` time. What the document says brings back under which of them it was
    /// said.
    Arm {
        token: String,
        nth: u64,
    },
    /// Something changed since, or another window is in front: nothing counts
    /// until it is armed again.
    Hold {
        token: String,
    },
    /// A sign was taken, and presence is being asked.
    Wait {
        token: String,
    },
    /// Its person was there, and the card is signed. Its home is told.
    Signed {
        token: String,
    },
    /// Its person is about to close the window itself, with something typed in
    /// it that they were not told of.
    Leaves {
        token: String,
    },
    /// A response was not taken, and why.
    Say {
        token: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        field: Option<&'static str>,
        refusal: GateRejection,
    },
    /// What the call `id` of a form came to.
    Ret {
        token: String,
        id: u64,
        #[serde(flatten)]
        came: Came,
    },
    /// What a form follows said something, or is not heard for now.
    Changes {
        token: String,
        lost: bool,
    },
    Close {
        token: String,
        why: Why,
    },
}

/// What is told and never the token it is told under.
impl fmt::Debug for ToSystem {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Card { showing, card, .. } => write!(f, "{showing:?} of {}", card.id),
            Self::Page { showing, .. } => write!(f, "{showing:?} of a page"),
            Self::Ask { showing, ask, .. } => write!(f, "{showing:?} of {ask:?}"),
            Self::Arm { .. } => f.write_str("arm"),
            Self::Hold { .. } => f.write_str("hold"),
            Self::Wait { .. } => f.write_str("wait"),
            Self::Signed { .. } => f.write_str("signed"),
            Self::Leaves { .. } => f.write_str("leaves"),
            Self::Say { field, refusal, .. } => {
                write!(f, "say {} of {field:?}", refusal.refusal().reason.as_str())
            }
            Self::Ret { id, .. } => write!(f, "what the call {id} came to"),
            Self::Changes { lost, .. } => write!(f, "changes, lost: {lost}"),
            Self::Close { why, .. } => write!(f, "close: {why:?}"),
        }
    }
}

fn whole<S: serde::Serializer>(card: &Card, serializer: S) -> Result<S::Ok, S::Error> {
    card.whole().serialize(serializer)
}

impl ToSystem {
    pub fn write(&self) -> String {
        written(self)
    }
}

/// What the document says: a response, by a command of its own each, or what
/// a form asks for while it stands.
#[derive(Clone, PartialEq)]
pub enum FromSystem {
    Verdict {
        token: String,
        verdict: Verdict,
    },
    /// What the page sends, which is read against the page presented.
    Submit {
        token: String,
        submit: Wiped,
    },
    Answer {
        token: String,
        yes: bool,
    },
    /// Its person is done with a page or a question, or sets a card aside.
    Closed {
        token: String,
    },
    Call {
        token: String,
        id: u64,
        op: String,
        args: Raw,
    },
    Copy {
        token: String,
        id: u64,
        text: Text,
    },
    /// To open the provider's page that the last answer named.
    Visit {
        token: String,
        id: u64,
    },
    SignOut {
        token: String,
        id: u64,
    },
    /// Its person sets a card aside that tells of a device of theirs, to have
    /// that removed.
    Removes {
        token: String,
    },
    /// Whether something is typed that goes with what is presented, of which
    /// its person was not told. It is answered by nothing.
    Typed {
        token: String,
        is: bool,
    },
    /// Its person is at something else of the page than what they sent: what
    /// stands open there, or a field. It is answered by nothing.
    Begins {
        token: String,
    },
}

/// Which response it is, and neither its token nor what was typed.
impl fmt::Debug for FromSystem {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.command().name())
    }
}

impl FromSystem {
    /// The one command it comes by.
    pub(crate) fn command(&self) -> Command {
        match self {
            Self::Verdict { .. } => Command::SystemVerdict,
            Self::Submit { .. } => Command::SystemSubmit,
            Self::Answer { .. } => Command::SystemAnswer,
            Self::Closed { .. } => Command::SystemClosed,
            Self::Call { .. }
            | Self::Copy { .. }
            | Self::Visit { .. }
            | Self::SignOut { .. }
            | Self::Removes { .. }
            | Self::Typed { .. }
            | Self::Begins { .. } => Command::SystemCall,
        }
    }

    /// Whether its person pressed for it. The rest is said by the document.
    pub(crate) fn is_a_press(&self) -> bool {
        match self {
            Self::Verdict { .. }
            | Self::Submit { .. }
            | Self::Answer { .. }
            | Self::Closed { .. }
            | Self::Removes { .. } => true,
            Self::Call { .. }
            | Self::Copy { .. }
            | Self::Visit { .. }
            | Self::SignOut { .. }
            | Self::Typed { .. }
            | Self::Begins { .. } => false,
        }
    }

    /// The live token it needs.
    pub(crate) fn token(&self) -> &str {
        match self {
            Self::Verdict { token, .. }
            | Self::Submit { token, .. }
            | Self::Answer { token, .. }
            | Self::Closed { token }
            | Self::Removes { token }
            | Self::Begins { token }
            | Self::Call { token, .. }
            | Self::Copy { token, .. }
            | Self::Visit { token, .. }
            | Self::SignOut { token, .. }
            | Self::Typed { token, .. } => token,
        }
    }

    /// The message `text` is, with the number of the arming it was said under: 0
    /// before there was any. It may hold what a person typed, so both it and what is
    /// read of it are overwritten.
    pub fn read(text: Zeroizing<String>) -> Result<(u64, Self), Unfit> {
        const WHOLE: &str = "message";
        if text.len() > MAX_ARGS_BYTES + MAX_BESIDE_BYTES {
            return Err(Unfit(WHOLE));
        }
        let value = Wiped::new(json::read(text.as_bytes()).map_err(|_| Unfit(WHOLE))?);
        drop(text);
        if value.depth() > MAX_MESSAGE_DEPTH {
            return Err(Unfit(WHOLE));
        }
        let fields = Fields::of(&value, WHOLE)?;
        let kind = fields.need("t", Value::as_text)?;
        let own: &[&'static str] = match kind {
            "verdict" => &["t", "token", "arm", "verdict"],
            "submit" => &["t", "token", "arm", "submit"],
            "answer" => &["t", "token", "arm", "yes"],
            "closed" | "removes" | "begins" => &["t", "token", "arm"],
            "visit" | "sign_out" => &["t", "token", "arm", "id"],
            "call" => &["t", "token", "arm", "id", "op", "args"],
            "copy" => &["t", "token", "arm", "id", "text"],
            "typed" => &["t", "token", "arm", "is"],
            _ => return Err(Unfit("t")),
        };
        fields.only(WHOLE, own, &[])?;
        let token = fields.need("token", Value::as_text)?.to_owned();
        let arm = fields.need("arm", Value::as_integer)?;
        let id = || fields.need("id", Value::as_integer);
        let said = match kind {
            "verdict" => Self::Verdict {
                token,
                verdict: fields.need("verdict", |it| Verdict::parse(it.as_text()?))?,
            },
            "submit" => Self::Submit {
                token,
                submit: Wiped::new(fields.need("submit", Some)?.clone()),
            },
            "answer" => Self::Answer {
                token,
                yes: fields.need("yes", Value::as_bool)?,
            },
            "call" => Self::Call {
                token,
                id: id()?,
                op: fields
                    .need("op", |it| text_of(it, prima::op::MAX_NAME_BYTES))?
                    .to_owned(),
                args: fields.need("args", |it| it.as_object().map(|_| Raw::of(it)))?,
            },
            "copy" => Self::Copy {
                token,
                id: id()?,
                text: Text(
                    fields
                        .need("text", |it| text_of(it, MAX_COPY_CHARS))?
                        .to_owned(),
                ),
            },
            "visit" => Self::Visit { token, id: id()? },
            "sign_out" => Self::SignOut { token, id: id()? },
            "removes" => Self::Removes { token },
            "begins" => Self::Begins { token },
            "typed" => Self::Typed {
                token,
                is: fields.need("is", Value::as_bool)?,
            },
            _ => Self::Closed { token },
        };
        Ok((arm, said))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const TOKEN: &str = "t0k3n-of-a-live-presentation";
    const TYPED: &str = "K7Q2MXW9D";

    /// Whatever prints any of it, in a log or in a panic, prints neither a
    /// live token nor what a person typed.
    #[test]
    fn nothing_prints_a_token_or_what_was_typed() {
        let submit = format!(
            r#"{{"t":"submit","token":"{TOKEN}","arm":1,"submit":{{"page":"homes","act":{{"add":{{"address":"https://bob.example/invite#{TYPED}"}}}}}}}}"#
        );
        let read = |text: String| FromSystem::read(Zeroizing::new(text)).unwrap().1;
        let said = [
            read(submit),
            read(format!(
                r#"{{"t":"verdict","token":"{TOKEN}","arm":1,"verdict":"sign"}}"#
            )),
            read(format!(
                r#"{{"t":"answer","token":"{TOKEN}","arm":1,"yes":true}}"#
            )),
            read(format!(r#"{{"t":"closed","token":"{TOKEN}","arm":1}}"#)),
        ];
        let token = || TOKEN.to_owned();
        let showing = || Showing {
            token: token(),
            seq: 7,
            rests: false,
            home: None,
        };
        let page = Page::Homes {
            homes: Vec::new(),
            account: None,
            first: false,
            adds: false,
            adding: None,
            offered: None,
            passkey: false,
            confirms: None,
            computer: None,
            no_passkey: false,
            named: false,
        };
        let told = [
            ToSystem::Page {
                showing: showing(),
                page,
            },
            ToSystem::Ask {
                showing: showing(),
                ask: Asks::OpenLink,
                facts: Vec::new(),
            },
            ToSystem::Arm {
                token: token(),
                nth: 1,
            },
            ToSystem::Wait { token: token() },
            ToSystem::Say {
                token: token(),
                field: Some("address"),
                refusal: crate::refusals::Fault::Malformed.rejection(),
            },
            ToSystem::Close {
                token: token(),
                why: Why::Expired,
            },
        ];
        let printed = format!("{said:?} {said:#?} {told:?} {told:#?} {:?}", showing());
        assert!(!printed.contains(TOKEN), "{printed}");
        assert!(!printed.contains(TYPED), "{printed}");
        // It is there all the same, for the document it is of.
        assert!(told.iter().all(|it| it.write().contains(TOKEN)));
        let FromSystem::Submit { submit, .. } = &said[0] else {
            panic!("a submission");
        };
        assert_eq!(format!("{submit:?}"), "what was typed", "not even how long");
    }
}
