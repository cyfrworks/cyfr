// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The refusals a host gives itself, before a home is asked or in the place
//! of an answer that did not come. A home's own are passed on as they came.

use prima::{Class, GateRejection, Reason, Refusal, Stage};

/// Why the host does not do what the application asked.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Fault {
    /// Only a host calls it, or no catalog of this host's has it.
    KernelOnly,
    /// It goes over HTTP: an asset is asked for as one.
    UseAsset,
    Malformed,
    /// Nested deeper than a message is.
    Unsendable,
    NumberReused,
    EpochOver,
    TooLarge,
    /// As many requests are open as may be, or they hold as much.
    Busy,
    CardOpen,
    FormOpen,
    QuestionOpen,
    NotGranted,
    AssetCorrupt,
    CatalogMismatch,
    /// Its answer is lost: it may or may not have been done.
    Uncertain,
}

impl Fault {
    pub const fn reason(self) -> &'static str {
        match self {
            Self::KernelOnly => "kernel_only",
            Self::UseAsset => "use_asset",
            Self::Malformed => "malformed",
            Self::Unsendable => "unsendable",
            Self::NumberReused => "number_reused",
            Self::EpochOver => "epoch_over",
            Self::TooLarge => "too_large",
            Self::Busy => "busy",
            Self::CardOpen => "card_open",
            Self::FormOpen => "form_open",
            Self::QuestionOpen => "question_open",
            Self::NotGranted => "not_granted",
            Self::AssetCorrupt => "asset_corrupt",
            Self::CatalogMismatch => "catalog_mismatch",
            Self::Uncertain => "uncertain",
        }
    }

    pub const fn class(self) -> Class {
        match self {
            Self::KernelOnly | Self::NotGranted => Class::Forbidden,
            Self::UseAsset
            | Self::Malformed
            | Self::Unsendable
            | Self::NumberReused
            | Self::TooLarge => Class::InvalidArgument,
            Self::Busy => Class::RateLimited,
            Self::EpochOver => Class::Stale,
            Self::CardOpen | Self::FormOpen | Self::QuestionOpen => Class::Conflict,
            Self::AssetCorrupt => Class::Corrupt,
            Self::CatalogMismatch => Class::Unavailable,
            Self::Uncertain => Class::Uncertain,
        }
    }

    const fn message(self) -> &'static str {
        match self {
            Self::KernelOnly => "Only CYFR itself does that.",
            Self::UseAsset => "A picture or a model is asked for as one.",
            Self::Malformed => "That is not what this may be.",
            Self::Unsendable => "That is nested deeper than a request may be.",
            Self::NumberReused => "That number was used before.",
            Self::EpochOver => "The session this was asked in is over.",
            Self::TooLarge => "That is more than a request holds.",
            Self::Busy => "Too much is being asked at once. Try again in a moment.",
            Self::CardOpen => "Answer what CYFR is asking first.",
            Self::FormOpen => "Finish the page that is open first.",
            Self::QuestionOpen => "Answer the question that is open first.",
            Self::NotGranted => "You cannot see this just now.",
            Self::AssetCorrupt => "This file did not arrive as it should be.",
            Self::CatalogMismatch => {
                "This app and your CYFR are of different versions. Update the older one."
            }
            Self::Uncertain => "Your CYFR's answer was lost: this may or may not have been done.",
        }
    }

    pub fn rejection(self) -> GateRejection {
        refused(self.class(), self.reason(), self.message())
    }
}

/// A refusal made here, and not by a home.
pub(crate) fn refused(class: Class, reason: &'static str, message: &'static str) -> GateRejection {
    let refusal = Refusal::new(class, Reason::new(reason), message);
    refusal.at(Stage::Surface).into()
}
