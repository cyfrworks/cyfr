// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A device's unlock of the browser beside it, and the lock that ends what
//! it unlocked.
//!
//! The device asks for a challenge that names the session to be, proves it,
//! and is handed a ticket. Its browser brings the ticket in a fragment to
//! this home's own page, which posts it once for the session's cookie. The
//! home keeps the ticket's digest and never the ticket.

use prima::b64;
use prima::digest::Digest;
use prima::identity::grammar::Invalid;
use prima::json::{MAX_SAFE_INTEGER, Value, object};
use prima::secret::{eq_ct, from_wire};

use super::fields::{Fields, Id, number, text};
use super::proof::{Challenge, Proof};

/// What a device calls to unlock, and what it calls to lock.
pub const UNLOCK: &str = "session.unlock";
pub const LOCK: &str = "session.lock";

/// Where the browser brings the ticket, in the address's fragment, and
/// where the page there posts it.
pub const COMPLETE_PATH: &str = "/auth/device/complete";

/// What the page posts, the ticket under the second name.
pub const COMPLETE_FORM: [&str; 2] = ["_csrf_token", "ticket"];

pub const TICKET_BYTES: usize = 32;

/// How long a ticket can be redeemed after it is issued.
pub const TICKET_LIFETIME_MS: u64 = 60_000;

/// How long the session lasts from each time the device is seen to stand.
pub const SESSION_LIFETIME_MS: u64 = 60_000;

/// How often the device is seen to stand, while its channel is open.
pub const REFRESH_INTERVAL_MS: u64 = 30_000;

/// What a device asks to unlock.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Unlock {
    /// A challenge.
    Begin,
    /// A ticket, for the challenge it answers.
    Prove(Box<Proof>),
}

impl Unlock {
    /// The arguments of `UNLOCK`.
    pub fn read(args: &Value) -> Result<Self, Invalid> {
        let fields = Fields::of(args, "args")?;
        fields.only(&[], &["proof"])?;
        let proof = fields.may("proof", proof)?;
        Ok(proof.map_or(Self::Begin, Self::Prove))
    }
}

/// The arguments of `LOCK`: the proof the device signed as it unlocked.
pub fn read_lock(args: &Value) -> Result<Proof, Invalid> {
    let fields = Fields::of(args, "args")?;
    fields.only(&["proof"], &[])?;
    fields.need("proof", proof).map(|proof| *proof)
}

fn proof(value: &Value) -> Option<Box<Proof>> {
    Proof::read(value).ok().map(Box::new)
}

/// What `Unlock::Begin` is answered.
pub fn challenged(challenge: &Challenge) -> Value {
    object([("challenge", challenge.to_json())])
}

/// What a lock is answered, whether or not the session was still there.
pub fn locked() -> Value {
    object([("locked", Value::Bool(true))])
}

/// Why a ticket begins no session.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unredeemed {
    /// It is no ticket, or none this is of.
    UnknownTicket,
    Expired,
}

/// A ticket as the home keeps it, until it is redeemed or its time has
/// come. It is redeemed once: whoever keeps it takes it out first, by its
/// `digest`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ticket {
    digest: Digest,
    session: Id,
    expires_at: u64,
}

impl Ticket {
    /// A ticket for `session`, the one the proven challenge named, and what
    /// the device is answered, which alone spells it. `drawn` is random and
    /// used for nothing else.
    pub fn issue(mut drawn: [u8; TICKET_BYTES], session: Id, now: u64) -> (Self, Value) {
        let ticket = Self {
            digest: Digest::of(&drawn),
            session,
            expires_at: now.saturating_add(TICKET_LIFETIME_MS).min(MAX_SAFE_INTEGER),
        };
        let answer = object([
            ("ticket", Value::Text(b64::encode_url(&drawn))),
            ("session_id", text(&ticket.session)),
            ("expires_at", number(ticket.expires_at)),
        ]);
        drop(from_wire(&mut drawn));
        (ticket, answer)
    }

    /// What a posted ticket is found by, or none for what is no ticket.
    pub fn digest_of(posted: &str) -> Option<Digest> {
        let mut bytes = b64::decode_url(posted)?;
        let digest = (bytes.len() == TICKET_BYTES).then(|| Digest::of(&bytes));
        drop(from_wire(&mut bytes));
        digest
    }

    pub fn digest(&self) -> Digest {
        self.digest
    }

    /// The session `posted` begins at `now`.
    pub fn redeem(&self, posted: &str, now: u64) -> Result<&Id, Unredeemed> {
        let digest = Self::digest_of(posted).ok_or(Unredeemed::UnknownTicket)?;
        if !eq_ct(digest.as_bytes(), self.digest.as_bytes()) {
            return Err(Unredeemed::UnknownTicket);
        }
        if now >= self.expires_at {
            return Err(Unredeemed::Expired);
        }
        Ok(&self.session)
    }
}

/// Whether what is on one of a device's disks is encrypted.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Disk {
    Encrypted,
    Unencrypted,
    /// The device says so, or says nothing.
    Unknown,
}

impl Disk {
    const ALL: [Self; 3] = [Self::Encrypted, Self::Unencrypted, Self::Unknown];

    pub const fn name(self) -> &'static str {
        match self {
            Self::Encrypted => "encrypted",
            Self::Unencrypted => "unencrypted",
            Self::Unknown => "unknown",
        }
    }
}

/// Two words for one disk.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Contradictory;

/// What a device says of its disks, among the capabilities it announces. A
/// person reads it, and nothing is decided by it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Storage {
    /// What the system is on.
    pub root: Disk,
    /// What the person's own files are on.
    pub data: Disk,
}

impl Storage {
    /// The words for the disk called `disk`: `root`, or `data`.
    pub fn words(disk: &str) -> [String; 3] {
        Disk::ALL.map(|state| format!("{disk}_{}", state.name()))
    }

    pub fn read<S: AsRef<str>>(capabilities: &[S]) -> Result<Self, Contradictory> {
        let of = |disk: &str| {
            let words = Self::words(disk);
            let mut said = capabilities.iter().filter_map(|name| {
                let at = words.iter().position(|word| word == name.as_ref())?;
                Some(Disk::ALL[at])
            });
            match (said.next(), said.next()) {
                (_, Some(_)) => Err(Contradictory),
                (said, None) => Ok(said.unwrap_or(Disk::Unknown)),
            }
        };
        Ok(Self {
            root: of("root")?,
            data: of("data")?,
        })
    }
}
