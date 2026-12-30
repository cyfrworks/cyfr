// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::fmt;

use prima::{Class, Reason, Refusal};

/// Why a transaction did not do what it was asked. It names a statement and
/// never a value bound to it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StoreError {
    /// This opening no longer holds the home's lease.
    NotOwner,
    /// The transaction ran past its time and was rolled back.
    Timeout,
    /// The disk is full, or the file could not be written.
    Unavailable,
    /// The disk is nearly full, and what is left is for taking authority
    /// away (`Lane::Control`).
    Depleted,
    /// A person's stored bytes would pass their storage allowance.
    StorageQuota,
    /// A row of the same key is there, or one it refers to is not.
    Constraint { statement: &'static str },
    /// The file is not what this release wrote.
    Corrupt { statement: &'static str },
    /// The closure panicked, or a statement is not what it declared.
    Internal,
}

impl fmt::Display for StoreError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotOwner => f.write_str("this opening does not hold the home"),
            Self::Timeout => f.write_str("the transaction ran past its time"),
            Self::Unavailable => f.write_str("the store could not be written"),
            Self::Depleted => f.write_str("the disk has no room to take on more"),
            Self::StorageQuota => f.write_str("the person's storage allowance is spent"),
            Self::Constraint { statement } => write!(f, "{statement} met a constraint"),
            Self::Corrupt { statement } => write!(f, "{statement} read what no release wrote"),
            Self::Internal => f.write_str("the transaction failed"),
        }
    }
}

impl std::error::Error for StoreError {}

impl From<StoreError> for Refusal {
    fn from(why: StoreError) -> Self {
        let (class, reason, message) = match why {
            StoreError::NotOwner => (
                Class::NotOwner,
                "home_not_owned",
                "This home was opened again. Try once more.",
            ),
            StoreError::Timeout => (Class::Timeout, "store_timeout", "That took too long."),
            StoreError::Unavailable => (
                Class::Unavailable,
                "store_unavailable",
                "The home could not save that just now.",
            ),
            StoreError::Depleted => (
                Class::Unavailable,
                "storage_depleted",
                "This home is almost out of disk space.",
            ),
            StoreError::StorageQuota => return crate::blob::OVER_QUOTA,
            StoreError::Constraint { .. } => (
                Class::Conflict,
                "store_conflict",
                "Something else changed this first.",
            ),
            StoreError::Corrupt { .. } => (
                Class::Corrupt,
                "store_corrupt",
                "What was stored could not be read.",
            ),
            StoreError::Internal => (Class::Internal, "store_failed", "Something went wrong."),
        };
        Self::new(class, Reason::new(reason), message)
    }
}
