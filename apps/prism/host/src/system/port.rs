// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The private port between the host and the system document.
//!
//! The document's first act hands the host its channel, and is no message
//! here: it carries no token, because none exists yet. Everything it says
//! afterwards answers one presentation, by its token.

use std::fmt;

use prima::GateRejection;
use prima::json::{self, Value};
use serde::Serialize;
use zeroize::Zeroizing;

use super::card::{Card, Verdict};
use super::page::{Fact, Page};
use crate::commands::Command;
use crate::signin::Account;
use crate::wire::{Fields, Unfit, Wiped, written};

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
    pub name: String,
}

impl From<&Account> for AccountFace {
    fn from(account: &Account) -> Self {
        Self {
            id: account.identifier.to_string(),
            name: account.name.clone(),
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
    /// The guard elapsed with nothing changed.
    Arm {
        token: String,
    },
    /// A sign was taken, and presence is being asked.
    Wait {
        token: String,
    },
    /// A response was not taken, and why.
    Say {
        token: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        field: Option<&'static str>,
        refusal: GateRejection,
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
            Self::Card { showing, card } => write!(f, "{showing:?} of {}", card.id),
            Self::Page { showing, .. } => write!(f, "{showing:?} of a page"),
            Self::Ask { showing, ask, .. } => write!(f, "{showing:?} of {ask:?}"),
            Self::Arm { .. } => f.write_str("arm"),
            Self::Wait { .. } => f.write_str("wait"),
            Self::Say { field, refusal, .. } => {
                write!(f, "say {} of {field:?}", refusal.refusal().reason.as_str())
            }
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

/// A response of the document's: one for each of its commands.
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
    Closed {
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
        }
    }

    /// The message `text` is. It may hold what a person typed, so both it
    /// and what is read of it are overwritten.
    pub fn read(text: Zeroizing<String>) -> Result<Self, Unfit> {
        const WHOLE: &str = "message";
        let value = Wiped::new(json::read(text.as_bytes()).map_err(|_| Unfit(WHOLE))?);
        drop(text);
        let fields = Fields::of(&value, WHOLE)?;
        let kind = fields.need("t", Value::as_text)?;
        let own: &[&'static str] = match kind {
            "verdict" => &["t", "token", "verdict"],
            "submit" => &["t", "token", "submit"],
            "answer" => &["t", "token", "yes"],
            "closed" => &["t", "token"],
            _ => return Err(Unfit("t")),
        };
        fields.only(WHOLE, own, &[])?;
        let token = fields.need("token", Value::as_text)?.to_owned();
        Ok(match kind {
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
            _ => Self::Closed { token },
        })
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
            r#"{{"t":"submit","token":"{TOKEN}","submit":{{"page":"homes","act":{{"add":{{"address":"https://bob.example/invite#{TYPED}"}}}}}}}}"#
        );
        let read = |text: String| FromSystem::read(Zeroizing::new(text)).unwrap();
        let said = [
            read(submit),
            read(format!(
                r#"{{"t":"verdict","token":"{TOKEN}","verdict":"sign"}}"#
            )),
            read(format!(r#"{{"t":"answer","token":"{TOKEN}","yes":true}}"#)),
            read(format!(r#"{{"t":"closed","token":"{TOKEN}"}}"#)),
        ];
        let token = || TOKEN.to_owned();
        let showing = || Showing {
            token: token(),
            seq: 7,
            home: None,
        };
        let page = Page::Homes { homes: Vec::new() };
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
            ToSystem::Arm { token: token() },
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
