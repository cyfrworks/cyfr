// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Why a call was not done, as every surface of a home says it
//! (`contracts/vectors/rejection.json`).

use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;

use super::sync::present;
use crate::written::is_id;

/// Each class there is, with the status a refusal of it answers with.
pub const CLASSES: [(&str, u16); 16] = [
    ("unauthenticated", 401),
    ("forbidden", 403),
    ("confirmation_required", 428),
    ("setup_required", 503),
    ("invalid_argument", 400),
    ("not_found", 404),
    ("conflict", 409),
    ("stale", 409),
    ("rate_limited", 429),
    ("not_owner", 409),
    ("unavailable", 503),
    ("corrupt", 500),
    ("timeout", 504),
    ("cancelled", 500),
    ("uncertain", 500),
    ("internal", 500),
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
        CLASSES.iter().any(|(class, _)| *class == self.class)
            && STAGES.contains(&&*self.stage)
            && waits == self.card.is_some()
            && self.card.as_ref().is_none_or(|card| is_id("card", card))
    }

    /// The status it answers with over HTTP.
    pub fn status(&self) -> u16 {
        let found = CLASSES.iter().find(|(class, _)| *class == self.class);
        found.map_or(500, |(_, status)| *status)
    }
}
