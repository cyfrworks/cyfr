// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The one shape a call that did not succeed answers in, on every surface.

use std::borrow::Cow;
use std::fmt;

use serde::{Deserialize, Serialize};

/// Why a call did not succeed.
///
/// `message` is a sentence for a person. It names no type, path or value.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Refusal {
    pub class: Class,
    pub reason: Reason,
    pub message: Cow<'static, str>,
    pub stage: Stage,
}

impl Refusal {
    /// A refusal the operation's own owner makes.
    pub const fn new(class: Class, reason: Reason, message: &'static str) -> Self {
        Self {
            class,
            reason,
            message: Cow::Borrowed(message),
            stage: Stage::Handler,
        }
    }

    /// The same refusal, made at `stage`.
    pub fn at(mut self, stage: Stage) -> Self {
        self.stage = stage;
        self
    }
}

impl fmt::Display for Refusal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for Refusal {}

/// The closed set of ways a call does not succeed. It alone decides the
/// HTTP status, the MCP code and what a guest is told.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Class {
    Unauthenticated,
    Forbidden,
    ConfirmationRequired,
    SetupRequired,
    InvalidArgument,
    NotFound,
    Conflict,
    Stale,
    RateLimited,
    NotOwner,
    Unavailable,
    Corrupt,
    Timeout,
    Cancelled,
    /// It may have had its effect. No layer turns this into a success or a
    /// failure.
    Uncertain,
    Internal,
}

impl Class {
    pub const ALL: [Self; 16] = [
        Self::Unauthenticated,
        Self::Forbidden,
        Self::ConfirmationRequired,
        Self::SetupRequired,
        Self::InvalidArgument,
        Self::NotFound,
        Self::Conflict,
        Self::Stale,
        Self::RateLimited,
        Self::NotOwner,
        Self::Unavailable,
        Self::Corrupt,
        Self::Timeout,
        Self::Cancelled,
        Self::Uncertain,
        Self::Internal,
    ];

    /// The status a refusal answers with over HTTP.
    pub const fn http_status(self) -> u16 {
        match self {
            Self::InvalidArgument => 400,
            Self::Unauthenticated => 401,
            Self::Forbidden => 403,
            Self::NotFound => 404,
            Self::Conflict | Self::Stale | Self::NotOwner => 409,
            // RFC 6585 §3: the request stands, and needs its confirmation
            // first.
            Self::ConfirmationRequired => 428,
            Self::RateLimited => 429,
            Self::Corrupt | Self::Cancelled | Self::Uncertain | Self::Internal => 500,
            Self::SetupRequired | Self::Unavailable => 503,
            Self::Timeout => 504,
        }
    }

    /// The JSON-RPC code a refusal answers with over MCP, as
    /// `mcp_wire.json`'s `error_codes` name it.
    pub const fn mcp_code(self) -> i32 {
        match self {
            Self::InvalidArgument => -32602,
            Self::NotFound => -32002,
            Self::Unauthenticated => -33002,
            Self::Forbidden => -33004,
            Self::Internal => -33100,
            Self::Conflict | Self::Stale => -33101,
            Self::NotOwner => -33102,
            Self::Unavailable => -33103,
            Self::Corrupt => -33104,
            Self::Timeout => -33105,
            Self::Uncertain => -33106,
            Self::RateLimited => -33304,
            Self::Cancelled => -33305,
            Self::SetupRequired => -33501,
            Self::ConfirmationRequired => -33505,
        }
    }

    /// Which case of `cyfr:host/types.error` a guest is answered.
    pub const fn guest_error(self) -> GuestError {
        match self {
            Self::Unauthenticated
            | Self::Forbidden
            | Self::ConfirmationRequired
            | Self::SetupRequired
            | Self::InvalidArgument
            | Self::NotFound
            | Self::Conflict
            | Self::Stale
            | Self::RateLimited
            | Self::NotOwner
            | Self::Unavailable => GuestError::Refused,
            Self::Corrupt | Self::Timeout | Self::Cancelled | Self::Internal => GuestError::Failed,
            Self::Uncertain => GuestError::Uncertain,
        }
    }
}

/// The case of `cyfr:host/types.error` a refusal is, as `wit/host.wit`
/// declares them.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GuestError {
    /// Refused before anything was done.
    Refused,
    /// Done or begun, and failed.
    Failed,
    /// It may have had its effect.
    Uncertain,
}

/// The refusal's name for a program: lowercase words joined by `_`. Its
/// owner declares it as a constant.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Reason(Cow<'static, str>);

impl Reason {
    pub const fn new(name: &'static str) -> Self {
        Self(Cow::Borrowed(name))
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

/// Where a call was refused: before the Gate, at one of the Gate's ten
/// steps, or by the operation's owner.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Stage {
    Surface,
    Known,
    Shaped,
    Who,
    Whose,
    Where,
    May,
    Room,
    Fresh,
    Once,
    Recorded,
    Handler,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::{text, vectors};

    fn class(name: &str) -> Class {
        serde_json::from_value(name.into()).unwrap_or_else(|why| panic!("{name}: {why}"))
    }

    /// The name `mcp_wire.json` gives the code each class answers with.
    fn code_name(class: Class) -> &'static str {
        match class {
            Class::Unauthenticated => "auth_invalid",
            Class::Forbidden => "insufficient_permissions",
            Class::ConfirmationRequired => "confirmation_required",
            Class::SetupRequired => "setup_required",
            Class::InvalidArgument => "invalid_params",
            Class::NotFound => "resource_not_found",
            Class::Conflict | Class::Stale => "conflict",
            Class::RateLimited => "rate_limited",
            Class::NotOwner => "not_owner",
            Class::Unavailable => "unavailable",
            Class::Corrupt => "corrupt",
            Class::Timeout => "timeout",
            Class::Cancelled => "request_cancelled",
            Class::Uncertain => "uncertain",
            Class::Internal => "internal",
        }
    }

    #[test]
    fn mcp_wire_error_codes() {
        let vectors = vectors("mcp_wire");
        let codes = vectors.section("error_codes");
        for class in Class::ALL {
            let name = code_name(class);
            let code = codes["cyfr"]
                .get(name)
                .or_else(|| codes["jsonrpc"].get(name));
            assert_eq!(
                code.and_then(|code| code.as_i64()),
                Some(class.mcp_code().into()),
                "{name}"
            );
        }
        let mut held = 0;
        for case in vectors.cases("protocol_errors") {
            let named = text(&case["class"]);
            let code = &case["response"]["error"]["code"];
            // One class has two codes there: a key that was refused, and none
            // at all. The second is the MCP door's own.
            if named.is_empty() || *code == codes["cyfr"]["auth_required"] {
                continue;
            }
            assert_eq!(*code, class(named).mcp_code(), "{}", case["why"]);
            held += 1;
        }
        assert_eq!(held, 3);
    }

    #[test]
    fn guest_error_names_every_class() {
        let vectors = vectors("guest_error");
        let mut named: Vec<Class> = vectors
            .cases("render")
            .iter()
            .filter_map(|case| case.get("class"))
            .map(|name| class(text(name)))
            .collect();
        // Its sentence is `confirmation.json`'s.
        named.push(Class::ConfirmationRequired);
        for class in Class::ALL {
            assert!(named.contains(&class), "{class:?}");
        }
    }

    #[test]
    fn what_may_have_happened_is_never_said_to_have_failed() {
        for class in Class::ALL {
            let uncertain = class.guest_error() == GuestError::Uncertain;
            assert_eq!(uncertain, class == Class::Uncertain, "{class:?}");
            assert!((400..600).contains(&class.http_status()), "{class:?}");
        }
    }
}
