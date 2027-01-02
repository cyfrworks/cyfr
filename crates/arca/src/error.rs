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
    /// A statement of the transaction was stopped for its time, or it was not
    /// at its end by the longest time one may take. It was rolled back.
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

/// What a transaction is refused for whose time ran out.
const RAN_OVER: Reason = Reason::new("store_timeout");

/// Whether `why` is of a transaction that was refused for its time: a
/// statement of it still ran when that statement's time was up, or it was not
/// at its end by the longest time one may take. One that only came to its end
/// late is not refused. It was undone, and so the same may be asked for again.
pub fn ran_over(why: &Refusal) -> bool {
    why.reason == RAN_OVER
}

impl From<StoreError> for Refusal {
    fn from(why: StoreError) -> Self {
        let (class, reason, message) = match why {
            StoreError::NotOwner => (
                Class::NotOwner,
                Reason::new("home_not_owned"),
                "This CYFR was restarted. Try again.",
            ),
            StoreError::Timeout => (Class::Timeout, RAN_OVER, "That took too long. Try again."),
            StoreError::Unavailable => (
                Class::Unavailable,
                Reason::new("store_unavailable"),
                "This CYFR couldn't save that right now. Try again in a moment.",
            ),
            StoreError::Depleted => (
                Class::Unavailable,
                Reason::new("storage_depleted"),
                "This CYFR's disk is nearly full. Delete files you don't need. If that isn't enough, an \
                 administrator has to free space on the computer it runs on.",
            ),
            StoreError::StorageQuota => return crate::blob::OVER_QUOTA,
            StoreError::Constraint { .. } => (
                Class::Conflict,
                Reason::new("store_conflict"),
                "Something else changed this first. Look at it again.",
            ),
            StoreError::Corrupt { .. } => (
                Class::Corrupt,
                Reason::new("store_corrupt"),
                "What was stored couldn't be read. Tell an administrator of this CYFR.",
            ),
            StoreError::Internal => (Class::Internal, Reason::new("store_failed"), prima::FAULT),
        };
        Self::new(class, reason, message)
    }
}
