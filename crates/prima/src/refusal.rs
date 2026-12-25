// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The one shape a call that did not succeed answers in, on every surface.

use std::borrow::Cow;
use std::fmt;

use serde::{Deserialize, Serialize};

use crate::id::CardId;
use crate::json::{self, object};
use crate::object_only;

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
    pub const fn at(mut self, stage: Stage) -> Self {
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

/// Why the Gate did not do a call, and what would let it: the refusal, and
/// the card its person settles first when that is all it waits for.
///
/// A caller whose call is answered with a card has the person sign it and
/// makes the very same call again, naming the card. There is a card exactly
/// when the class is `confirmation_required`, on every surface and in every
/// language: a refusal of that class that names none is one nobody could
/// answer, and is not written.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(try_from = "Answered", into = "Answered")]
pub struct GateRejection {
    refusal: Refusal,
    card: Option<CardId>,
}

impl GateRejection {
    /// The call waits for its person to settle `card`.
    pub const fn confirm(card: CardId) -> Self {
        Self {
            refusal: Refusal {
                class: Class::ConfirmationRequired,
                reason: Reason::new("confirmation_required"),
                message: Cow::Borrowed("Confirm this change first."),
                stage: Stage::Fresh,
            },
            card: Some(card),
        }
    }

    pub fn refusal(&self) -> &Refusal {
        &self.refusal
    }

    pub fn class(&self) -> Class {
        self.refusal.class
    }

    pub fn stage(&self) -> Stage {
        self.refusal.stage
    }

    /// The card to settle, for a call that waits for one.
    pub fn card(&self) -> Option<CardId> {
        self.card
    }
}

/// An owner raises no card for its caller's own call: the Gate did before
/// it. So one that refuses for want of a confirmation has met a defect, and
/// that is what the caller is told.
impl From<Refusal> for GateRejection {
    fn from(refusal: Refusal) -> Self {
        let refusal = if refusal.class == Class::ConfirmationRequired {
            Refusal {
                class: Class::Internal,
                reason: Reason::new("confirmation_without_card"),
                message: Cow::Borrowed("Something went wrong."),
                stage: refusal.stage,
            }
        } else {
            refusal
        };
        Self {
            refusal,
            card: None,
        }
    }
}

impl fmt::Display for GateRejection {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(&self.refusal, f)
    }
}

impl std::error::Error for GateRejection {}

/// A rejection as every surface writes it.
#[derive(Serialize, Deserialize)]
#[serde(remote = "Self", deny_unknown_fields)]
struct Answered {
    class: Class,
    reason: Reason,
    message: Cow<'static, str>,
    stage: Stage,
    #[serde(
        default,
        deserialize_with = "crate::op::present",
        skip_serializing_if = "Option::is_none"
    )]
    card: Option<CardId>,
}

object_only!(Answered);

impl From<GateRejection> for Answered {
    fn from(rejection: GateRejection) -> Self {
        let Refusal {
            class,
            reason,
            message,
            stage,
        } = rejection.refusal;
        Self {
            class,
            reason,
            message,
            stage,
            card: rejection.card,
        }
    }
}

impl TryFrom<Answered> for GateRejection {
    type Error = &'static str;

    fn try_from(answered: Answered) -> Result<Self, &'static str> {
        if (answered.class == Class::ConfirmationRequired) != answered.card.is_some() {
            return Err("a card belongs to a confirmation, and each has one");
        }
        Ok(Self {
            refusal: Refusal {
                class: answered.class,
                reason: answered.reason,
                message: answered.message,
                stage: answered.stage,
            },
            card: answered.card,
        })
    }
}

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
    pub const fn guest_case(self) -> GuestCase {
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
            | Self::Unavailable => GuestCase::Refused,
            Self::Corrupt | Self::Timeout | Self::Cancelled | Self::Internal => GuestCase::Failed,
            Self::Uncertain => GuestCase::Uncertain,
        }
    }
}

/// The case of `cyfr:host/types.error` a refusal is, as `wit/host.wit`
/// declares them.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GuestCase {
    /// Refused before anything was done.
    Refused,
    /// Done or begun, and failed.
    Failed,
    /// It may have had its effect.
    Uncertain,
}

/// What a guest is answered for a refusal (`cyfr:host/types.error`): the
/// refusal's own reason and sentence, so a guest in a chain and a person at
/// the console are told one thing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GuestError {
    Refused(GuestRefusal),
    Failed(GuestRefusal),
    /// The sentence alone.
    Uncertain(String),
}

/// The record a guest's `refused` or `failed` carries.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GuestRefusal {
    pub kind: String,
    pub message: String,
}

impl GuestRefusal {
    /// The reply a runner hands its guest's emit when an event was not
    /// taken: `{"error":{"type":…,"message":…}}`.
    pub fn reply(&self) -> String {
        let fields = object([
            ("type", self.kind.as_str().into()),
            ("message", self.message.as_str().into()),
        ]);
        json::write(&object([("error", fields)]))
    }
}

impl From<&Refusal> for GuestError {
    fn from(refusal: &Refusal) -> Self {
        let message = refusal.message.clone().into_owned();
        let record = |message| GuestRefusal {
            kind: refusal.reason.as_str().to_owned(),
            message,
        };
        match refusal.class.guest_case() {
            GuestCase::Refused => Self::Refused(record(message)),
            GuestCase::Failed => Self::Failed(record(message)),
            GuestCase::Uncertain => Self::Uncertain(message),
        }
    }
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
    use crate::testkit::{own_vectors, text, vectors};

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

    /// What each class is to a guest, written out beside `guest_case`.
    const GUEST_CASES: [(Class, GuestCase); 16] = [
        (Class::Unauthenticated, GuestCase::Refused),
        (Class::Forbidden, GuestCase::Refused),
        (Class::ConfirmationRequired, GuestCase::Refused),
        (Class::SetupRequired, GuestCase::Refused),
        (Class::InvalidArgument, GuestCase::Refused),
        (Class::NotFound, GuestCase::Refused),
        (Class::Conflict, GuestCase::Refused),
        (Class::Stale, GuestCase::Refused),
        (Class::RateLimited, GuestCase::Refused),
        (Class::NotOwner, GuestCase::Refused),
        (Class::Unavailable, GuestCase::Refused),
        (Class::Corrupt, GuestCase::Failed),
        (Class::Timeout, GuestCase::Failed),
        (Class::Cancelled, GuestCase::Failed),
        (Class::Uncertain, GuestCase::Uncertain),
        (Class::Internal, GuestCase::Failed),
    ];

    #[test]
    fn guest_error_render() {
        let vectors = vectors("guest_error");
        vectors.assert_sections(
            &["version", "envelope", "encode_error", "render"],
            // The names a runner gives its own refusals, and how it answers
            // what is not JSON.
            &[
                "fallback",
                "fetch_types",
                "invoke_types",
                "invoke_passed_on",
                "any_types",
                "import_types",
                "fetch_refusals",
                "safe_encode",
            ],
        );
        assert_eq!(vectors.section("version"), 1);
        // One refusal of each class, and the sentence a guest is told. The
        // one class that is left out has its sentence in another file.
        let confirm = crate::testkit::vectors("confirmation");
        let confirm = text(&confirm.section("signal")["message"]);
        let rendered = vectors
            .cases("render")
            .iter()
            .filter_map(|case| Some((class(text(case.get("class")?)), text(&case["sentence"]))));
        let mut rendered: Vec<_> = rendered.collect();
        rendered.push((Class::ConfirmationRequired, confirm));
        rendered.sort_by_key(|(class, _)| Class::ALL.iter().position(|it| it == class));
        assert_eq!(rendered.len(), Class::ALL.len());
        for ((class, sentence), (named, case)) in rendered.into_iter().zip(GUEST_CASES) {
            assert_eq!(class, named);
            let refusal = Refusal {
                class,
                reason: Reason::new("a_reason"),
                message: sentence.to_owned().into(),
                stage: Stage::Handler,
            };
            let record = GuestRefusal {
                kind: "a_reason".into(),
                message: sentence.into(),
            };
            let expected = match case {
                GuestCase::Refused => GuestError::Refused(record),
                GuestCase::Failed => GuestError::Failed(record),
                GuestCase::Uncertain => GuestError::Uncertain(sentence.into()),
            };
            assert_eq!(GuestError::from(&refusal), expected);
        }
    }

    #[test]
    fn guest_error_envelope() {
        let vectors = vectors("guest_error");
        let envelope = vectors.section("envelope");
        assert_eq!(envelope["member"], "error");
        assert_eq!(envelope["fields"], serde_json::json!(["type", "message"]));
        let mut held = 0;
        for case in vectors.cases("encode_error") {
            // A message that is no text is one no sentence of CYFR's is.
            let Some(message) = case["message"].as_str() else {
                continue;
            };
            held += 1;
            let record = GuestRefusal {
                kind: text(&case["type"]).into(),
                message: message.into(),
            };
            let reply: serde_json::Value = serde_json::from_str(&record.reply()).unwrap();
            assert_eq!(reply, case["answer"], "{}", case["why"]);
        }
        assert_eq!(held, 4);
    }

    #[test]
    fn rejection_vectors() {
        let vectors = own_vectors("rejection");
        vectors.assert_sections(
            &["classes", "stages", "confirm", "rejections", "refused"],
            // The frames Emissary reads a call from and answers it in.
            &["rets", "calls"],
        );
        let named = Class::ALL.map(|class| serde_json::to_value(class).unwrap());
        assert_eq!(*vectors.section("classes"), serde_json::json!(named));
        for stage in vectors.texts("stages") {
            assert!(
                serde_json::from_value::<Stage>(stage.into()).is_ok(),
                "{stage}"
            );
        }
        let confirm = vectors.section("confirm");
        let card = CardId::parse(text(&confirm["card"])).unwrap();
        let ours = GateRejection::confirm(card);
        assert_eq!(serde_json::to_value(&ours).unwrap(), confirm["rejection"]);
        assert_eq!(
            (ours.card(), ours.class()),
            (Some(card), Class::ConfirmationRequired)
        );
        for case in vectors.cases("rejections") {
            let read: GateRejection = serde_json::from_value(case["rejection"].clone()).unwrap();
            assert_eq!(
                serde_json::to_value(&read).unwrap(),
                case["rejection"],
                "{}",
                case["why"]
            );
            assert_eq!(
                read.card().map(|card| card.to_string()).as_deref(),
                case["card"].as_str()
            );
        }
        for case in vectors.cases("refused") {
            let read = serde_json::from_value::<GateRejection>(case["rejection"].clone());
            assert!(read.is_err(), "{}", case["why"]);
        }
    }

    #[test]
    fn a_confirmation_nobody_could_answer_is_the_homes_own_fault() {
        let want = Refusal::new(
            Class::ConfirmationRequired,
            Reason::new("sign_first"),
            "Sign first.",
        );
        let said = GateRejection::from(want);
        assert_eq!((said.class(), said.card()), (Class::Internal, None));
        assert_eq!(said.refusal().reason.as_str(), "confirmation_without_card");
        let other = Refusal::new(Class::Conflict, Reason::new("taken"), "Taken.");
        assert_eq!(GateRejection::from(other.clone()).refusal(), &other);
    }

    #[test]
    fn a_refusal_is_an_error_of_its_callers_or_of_the_homes() {
        for class in Class::ALL {
            assert!((400..600).contains(&class.http_status()), "{class:?}");
        }
    }
}
