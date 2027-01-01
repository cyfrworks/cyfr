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
            Self::UseAsset => "That picture or 3D model couldn’t be loaded.",
            Self::Malformed => "That request isn’t valid.",
            Self::Unsendable => "That is nested too deeply to send.",
            Self::NumberReused => "That request was sent twice.",
            Self::EpochOver => "This page has started over since that was asked. Try again.",
            Self::TooLarge => "That is too large to send.",
            Self::Busy => "Too much at once. Try again in a moment.",
            Self::CardOpen => "Answer the card first.",
            Self::FormOpen => "Finish the page that is open first.",
            Self::QuestionOpen => "Answer the question that is open first.",
            Self::NotGranted => "You can’t see this right now.",
            Self::AssetCorrupt => "This file arrived damaged.",
            Self::CatalogMismatch => {
                "This app and your CYFR are different versions. Update the older one."
            }
            Self::Uncertain => {
                "Your CYFR’s answer was lost, so this may or may not have been done."
            }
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
