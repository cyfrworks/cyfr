// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a device comes to a home on one connection: by which tunnel key, and how
//! far it reads.
//!
//! Each of the two knows it by itself, the device by what it did and the home by
//! what it sees, and each signs it: the home as it shows which one it is
//! (`whose`), the device with whatever lets it in (`hello`, and `proof` to
//! connect and to renew). So what one of them signed for a connection is good on
//! no other. Whoever passes it on comes by a tunnel key of their own, and has
//! nothing by it, though they have the home's own word to show.

use crate::identity::grammar::{Home, Invalid};
use crate::json::{MAX_SAFE_INTEGER, Members, Value};
use crate::link::{PeerKey, is_private_host};

use super::fields::{Fields, invalid, number, text, time};

/// The number of what this release reads of a home and a device to each other:
/// the home's proof, the device's channel and whatever goes over it. A later
/// release that says something more has the next one, and reads whatever an
/// earlier one says, down to `LEAST`. Each side says its own as they meet, and
/// both speak the lower of the two: a member that nobody knows is refused,
/// everywhere.
pub const READS: u64 = 1;

/// The lowest number this release still speaks.
pub const LEAST: u64 = 1;

/// The other side speaks nothing any more that this one does. A home says so as
/// it closes a device's channel (`wire::Close`), and a device to its person.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TooOld;

impl TooOld {
    pub const fn name(self) -> &'static str {
        "too_old"
    }
}

/// The number that this release and one that reads as far as `theirs` both speak.
pub fn spoken(theirs: u64) -> Result<u64, TooOld> {
    both((READS, LEAST), theirs)
}

/// The same of a release with these two numbers.
pub(super) fn both((reads, least): (u64, u64), theirs: u64) -> Result<u64, TooOld> {
    let lower = reads.min(theirs);
    if lower >= least {
        Ok(lower)
    } else {
        Err(TooOld)
    }
}

/// Whether `reads` is a number of this kind.
pub(super) fn reads(value: &Value) -> Option<u64> {
    time(value).filter(|reads| *reads > 0)
}

/// How a device came to a home on one connection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Came {
    peer: Option<PeerKey>,
    reads: u64,
}

impl Came {
    /// By the tunnel key `peer` or by none, and by one that reads as far as
    /// `reads`. There is a tunnel key at the address `home` has by a link, and at
    /// no other.
    pub fn to(home: &Home, peer: Option<PeerKey>, reads: u64) -> Option<Self> {
        let is_by_link = is_private_host(home.host());
        let is_number = (1..=MAX_SAFE_INTEGER).contains(&reads);
        (is_by_link == peer.is_some() && is_number).then_some(Self { peer, reads })
    }

    pub const fn peer(&self) -> Option<&PeerKey> {
        self.peer.as_ref()
    }

    /// How far the device reads.
    pub const fn reads(&self) -> u64 {
        self.reads
    }

    /// Writes it among the `members` that are signed.
    pub(super) fn write(&self, members: &mut Members) {
        members.insert("device_reads".to_owned(), number(self.reads));
        if let Some(peer) = &self.peer {
            members.insert("peer".to_owned(), text(peer));
        }
    }

    /// What `fields` say of it, which are of something signed for `home`.
    pub(super) fn read(fields: Fields<'_>, home: &Home) -> Result<Self, Invalid> {
        let device_reads = fields.need("device_reads", reads)?;
        let peer = fields.may("peer", |value| PeerKey::parse(value.as_text()?))?;
        let why = match peer {
            Some(_) => invalid("peer"),
            None => Invalid::MissingField("peer"),
        };
        Self::to(home, peer, device_reads).ok_or(why)
    }
}
