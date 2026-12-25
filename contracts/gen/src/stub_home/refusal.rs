// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Why a call was not done, as every surface of a home says it
//! (`contracts/vectors/rejection.json`).

use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;

use super::sync::present;
use crate::written::is_id;

/// Each class there is, with the status and the MCP code a refusal of it
/// answers with.
pub const CLASSES: [(&str, u16, i32); 16] = [
    ("unauthenticated", 401, -33002),
    ("forbidden", 403, -33004),
    ("confirmation_required", 428, -33505),
    ("setup_required", 503, -33501),
    ("invalid_argument", 400, -32602),
    ("not_found", 404, -32002),
    ("conflict", 409, -33101),
    ("stale", 409, -33101),
    ("rate_limited", 429, -33304),
    ("not_owner", 409, -33102),
    ("unavailable", 503, -33103),
    ("corrupt", 500, -33104),
    ("timeout", 504, -33105),
    ("cancelled", 500, -33305),
    ("uncertain", 500, -33106),
    ("internal", 500, -33100),
];

/// The steps a call passes, in their order.
pub const STAGES: [&str; 12] = [
    "surface", "known", "shaped", "who", "whose", "where", "may", "room", "fresh", "once",
    "recorded", "handler",
];

/// A refusal, and the card its person settles first when that is all the
/// call waits for.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Rejection {
    pub class: String,
    pub reason: String,
    pub message: String,
    pub stage: String,
    #[serde(
        default,
        deserialize_with = "present",
        skip_serializing_if = "Option::is_none"
    )]
    pub card: Option<String>,
}

impl Rejection {
    pub fn new(class: &str, stage: &str, reason: &str, message: impl Into<String>) -> Self {
        Self {
            class: class.to_owned(),
            reason: reason.to_owned(),
            message: message.into(),
            stage: stage.to_owned(),
            card: None,
        }
    }

    /// The call waits for its person to sign `card`.
    pub fn confirm(card: String) -> Self {
        let message = "Confirm this change first.";
        Self {
            card: Some(card),
            ..Self::new(
                "confirmation_required",
                "fresh",
                "confirmation_required",
                message,
            )
        }
    }

    /// The rejection `text` is, or none when it is none.
    pub fn read(text: &RawValue) -> Option<Self> {
        let is_object = text.get().starts_with('{');
        let read = is_object.then(|| serde_json::from_str::<Self>(text.get()).ok());
        read.flatten().filter(Self::is_one)
    }

    /// Whether its class and its stage are ones there are, and it names a
    /// card exactly when it waits for one.
    pub fn is_one(&self) -> bool {
        let waits = self.class == "confirmation_required";
        CLASSES.iter().any(|(class, ..)| *class == self.class)
            && STAGES.contains(&&*self.stage)
            && waits == self.card.is_some()
            && self.card.as_ref().is_none_or(|card| is_id("card", card))
    }

    /// The status it answers with over HTTP.
    pub fn status(&self) -> u16 {
        self.answers_with().0
    }

    /// The code it answers with over MCP.
    pub fn mcp_code(&self) -> i32 {
        self.answers_with().1
    }

    fn answers_with(&self) -> (u16, i32) {
        let found = CLASSES.iter().find(|(class, ..)| *class == self.class);
        found.map_or((500, -33100), |(_, status, code)| (*status, *code))
    }
}
