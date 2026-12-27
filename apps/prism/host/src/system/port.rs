// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The private port between the host and the system document.
//!
//! The document's first act hands the host its channel, and is no message
//! here: it carries no token, because none exists yet. Everything it says
//! afterwards answers one presentation, by its token.

use prima::GateRejection;
use prima::json::{self, Value};
use serde::Serialize;
use zeroize::Zeroizing;

use super::card::{Card, Verdict};
use super::page::{Fact, Page};
use crate::commands::Command;
use crate::wire::{Fields, Unfit, Wiped, written};

/// Which home asks, from the host's own record of it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct HomeFace {
    pub name: String,
    pub origin: String,
    pub account: String,
}

/// One presentation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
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

/// The host to the document.
#[derive(Debug, Clone, PartialEq, Serialize)]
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

fn whole<S: serde::Serializer>(card: &Card, serializer: S) -> Result<S::Ok, S::Error> {
    card.whole().serialize(serializer)
}

impl ToSystem {
    pub fn write(&self) -> String {
        written(self)
    }
}

/// A response of the document's: one for each of its commands.
#[derive(Debug, Clone, PartialEq)]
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
