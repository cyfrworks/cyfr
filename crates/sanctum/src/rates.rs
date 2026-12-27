// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How often one caller does one kind of thing.
//!
//! Each kind is counted by itself, in windows of the home's clock that
//! begin on the minute. What is counted is kept in the home's rows, so a
//! home that opens again goes on counting where it was. Whoever did a thing
//! as often as its kind lets them is refused before anything else of what
//! they ask is looked at, in the same words whoever they are and whatever
//! they tried, and is told when to come again. A refused try is not counted.

use std::fmt;
use std::net::IpAddr;
use std::sync::Arc;

use arca::{Lane, WallTime};
use prima::digest::Digest;
use prima::link::PeerKey;
use prima::op::{Effect, Reduces};
use prima::{Class, FrameId, OpDecl, Peer, PersonId, Plane, Reason, Refusal, Stage, StandingId};

use crate::Core;
use crate::channels::Written;
use crate::gate::Caller;
use crate::live::Live;
use crate::rows::RateRow;
use crate::tables::{Rows, RowsMut};

/// How long every window is.
const WINDOW_MS: u64 = 60_000;

/// Where someone the home does not know yet reaches it from. Their tries are
/// counted by it, and nothing else is decided by it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Client {
    /// This machine, for whoever is not said to be anywhere else.
    #[default]
    Here,
    Address(IpAddr),
    /// An installation that reaches the home through the link, by its
    /// tunnel key: each is counted by itself, whatever address the link
    /// service passes its requests on from.
    Peer(PeerKey),
}

impl From<Peer> for Client {
    fn from(peer: Peer) -> Self {
        match peer {
            Peer::Address(at) => Self::Address(at.ip()),
            Peer::Process { .. } => Self::Here,
        }
    }
}

impl Client {
    /// What its tries are counted under. Whoever has one address of the
    /// newer kind has the whole network of 64 bits it is in, and every
    /// address of that is theirs.
    fn network(self) -> String {
        match self {
            Self::Here => "here".to_owned(),
            Self::Address(at) => match at.to_canonical() {
                IpAddr::V4(at) => at.to_string(),
                IpAddr::V6(at) => {
                    let [a, b, c, d, ..] = at.segments();
                    format!("{a:x}:{b:x}:{c:x}:{d:x}::")
                }
            },
            Self::Peer(key) => format!("link:{key}"),
        }
    }
}

/// What is counted, each kind by itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Kind {
    /// Asking for what to sign in with.
    Challenge,
    /// Handing over what was signed.
    SignIn,
    /// An account's own sign-ins, once its key has signed for one. A name
    /// alone counts for nothing: anyone could spend an account's by it.
    Account,
    /// Bringing an invitation.
    Invitation,
    /// Bringing a setup token.
    Setup,
    /// Presenting a chat's token that is none: what it calls by, or what its
    /// platform shows.
    Token,
    /// Sending a bot a pairing code that is none.
    Pairing,
    /// A device's try at being let in over its channel: the answer to its
    /// hello, a connection or a renewal.
    Device,
    /// Posting the ticket a device unlocks a browser with.
    Ticket,
    /// Posting a delivery to a webhook or to a chat.
    Delivery,
    /// Calling an operation of this effect.
    Call(Effect),
}

impl Kind {
    const fn bucket(self) -> &'static str {
        match self {
            Self::Challenge => "challenge",
            Self::SignIn => "sign_in",
            Self::Account => "account",
            Self::Invitation => "invitation",
            Self::Setup => "setup",
            Self::Token => "token",
            Self::Pairing => "pairing",
            Self::Device => "device",
            Self::Ticket => "ticket",
            Self::Delivery => "delivery",
            Self::Call(Effect::Read) => "call_read",
            Self::Call(Effect::Write) => "call_write",
            Self::Call(Effect::Execute) => "call_execute",
            Self::Call(Effect::Destructive) => "call_destructive",
            Self::Call(Effect::External) => "call_external",
        }
    }

    /// The most of it in one window.
    const fn most(self) -> u64 {
        match self {
            Self::Challenge | Self::SignIn | Self::Device => 30,
            Self::Account
            | Self::Invitation
            | Self::Setup
            | Self::Token
            | Self::Pairing
            | Self::Ticket => 20,
            Self::Call(_) | Self::Delivery => 120,
        }
    }
}

/// Who is counted. One the home does not know is kept as a digest: the
/// rows say how often, and never where from or whose account.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Counted {
    Client(Digest),
    Account(Digest),
    /// Whoever writes to a bot, by the platform's own name for them.
    Writer(Digest),
    Person(PersonId),
    /// A device that calls over a connection of its own, by its key. It
    /// spends nothing of its person's own: one that calls as often as it
    /// may does not keep them from signing it away.
    Device(Digest),
    /// An app in a frame, which spends nothing of its person's own.
    Frame(FrameId),
    Standing(StandingId),
}

impl fmt::Display for Counted {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Client(of) => write!(f, "client {of}"),
            Self::Account(of) => write!(f, "account {of}"),
            Self::Writer(of) => write!(f, "writer {of}"),
            Self::Person(id) => write!(f, "{id}"),
            Self::Device(kid) => write!(f, "device {kid}"),
            Self::Frame(id) => write!(f, "{id}"),
            Self::Standing(id) => write!(f, "{id}"),
        }
    }
}

/// One try at one kind of thing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Tried {
    pub(crate) by: Counted,
    pub(crate) kind: Kind,
}

impl Tried {
    pub(crate) fn from(client: Client, kind: Kind) -> Self {
        let by = Counted::Client(Digest::of(client.network().as_bytes()));
        Self { by, kind }
    }

    pub(crate) fn account(account: &str) -> Self {
        Self {
            by: Counted::Account(Digest::of(account.as_bytes())),
            kind: Kind::Account,
        }
    }

    /// A code in `written`, by whoever wrote it, in whichever chat they did.
    pub(crate) fn code(written: &Written) -> Self {
        let (platform, bot) = (written.platform.name(), written.bot);
        let writer = format!("{platform} {bot} {}", written.user);
        Self {
            by: Counted::Writer(Digest::of(writer.as_bytes())),
            kind: Kind::Pairing,
        }
    }

    /// A call of `decl` that is written down, as `caller` makes it or as the
    /// frame it is made in. What only takes authority away is not counted:
    /// whoever has someone else's session cannot keep them from ending it.
    /// Nor is a call whose arguments say that it only takes away, which the
    /// Gate leaves out once it has read them (`room::only_takes_away`). A
    /// run's calls and a turn's are what their own budgets are for.
    pub(crate) fn call(caller: &Caller, frame: Option<FrameId>, decl: &OpDecl) -> Option<Self> {
        if decl.reduces_authority == Reduces::Yes || caller.plane() != Plane::External {
            return None;
        }
        let by = match caller {
            Caller::Person(caller) => match (caller.frame.or(frame), &caller.device) {
                (Some(frame), _) => Counted::Frame(frame),
                (None, Some(device)) if caller.session.is_none() => Counted::Device(device.kid),
                (None, _) => Counted::Person(caller.person),
            },
            Caller::Standing(caller) => Counted::Standing(caller.standing),
            Caller::Anonymous(_) | Caller::Run(_) | Caller::Turn(_) => return None,
        };
        let kind = Kind::Call(decl.effect);
        Some(Self { by, kind })
    }
}

/// When the window `now` is in began.
const fn window(now: WallTime) -> u64 {
    now.0 - now.0 % WINDOW_MS
}

/// In how many seconds from `now` whoever tried too often may try again:
/// when the window they are counted in is over.
pub fn retry_after_s(now: WallTime) -> u64 {
    (window(now) + WINDOW_MS - now.0).div_ceil(1_000)
}

/// What everyone is told who tried too often, whatever it was.
pub(crate) fn too_often(now: WallTime) -> Refusal {
    let (seconds, s) = match retry_after_s(now) {
        1 => (1, ""),
        seconds => (seconds, "s"),
    };
    Refusal {
        class: Class::RateLimited,
        reason: Reason::new("rate_limited"),
        message: format!("That was too often. Try again in {seconds} second{s}.").into(),
        stage: Stage::Room,
    }
}

/// How often each caller does each kind of thing.
pub(crate) trait Counting: Send + Sync {
    /// Whether `tried` may be done once more at `now`. It counts nothing.
    fn may(&self, rows: &Rows<'_, '_>, tried: &Tried, now: WallTime) -> Result<(), Refusal>;

    /// Counts `tried`, or refuses it and counts nothing.
    fn counts(&self, rows: &RowsMut<'_, '_>, tried: &Tried, now: WallTime) -> Result<(), Refusal>;
}

/// How often `tried` was done in the window that began at `began_at`.
fn counted(rows: &Rows<'_, '_>, tried: &Tried, began_at: u64) -> Result<u64, Refusal> {
    let row = rows.rate(&tried.by.to_string(), tried.kind.bucket())?;
    let row = row.filter(|row| row.began_at == began_at);
    Ok(row.map_or(0, |row| row.count))
}

impl Counting for Live {
    fn may(&self, rows: &Rows<'_, '_>, tried: &Tried, now: WallTime) -> Result<(), Refusal> {
        if counted(rows, tried, window(now))? < tried.kind.most() {
            Ok(())
        } else {
            Err(too_often(now))
        }
    }

    fn counts(&self, rows: &RowsMut<'_, '_>, tried: &Tried, now: WallTime) -> Result<(), Refusal> {
        self.may(rows, tried, now)?;
        let began_at = window(now);
        let count = counted(rows, tried, began_at)? + 1;
        if count == 1 {
            // Nobody comes back to most of these: whoever is first in a
            // window clears away what was counted in any other.
            rows.drop_rates_but(began_at)?;
        }
        Ok(rows.put_rate(&RateRow {
            caller: tried.by.to_string(),
            bucket: tried.kind.bucket().to_owned(),
            began_at,
            count,
        })?)
    }
}

impl Core {
    /// Counts all of `tried`, or refuses them and counts none, for whoever
    /// has no transaction of their own yet. A home whose storage is depleted
    /// counts too. Whoever is past what they may is refused by a look alone:
    /// only a try that counts takes its turn among the home's writes.
    pub(crate) async fn count(self: &Arc<Self>, tried: Vec<Tried>) -> Result<(), Refusal> {
        let (core, looked) = (self.clone(), tried.clone());
        let may = self.store.read(move |tx| {
            let rows = core.rows(tx);
            let mut each = looked.iter();
            each.try_for_each(|tried| core.judge.may(&rows, tried, tx.now()))
        });
        may.await?;
        let core = self.clone();
        let counted = self.store.write(Lane::Control, move |tx| {
            let rows = core.rows_mut(tx);
            let mut each = tried.iter();
            each.try_for_each(|tried| core.judge.counts(&rows, tried, tx.now()))
        });
        counted.await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn at(text: &str) -> Client {
        Client::Address(text.parse().unwrap())
    }

    #[test]
    fn whoever_has_one_address_is_counted_by_all_they_have() {
        let same = |one: &str, other: &str| at(one).network() == at(other).network();
        assert!(!same("192.0.2.1", "192.0.2.2"));
        assert!(same("192.0.2.1", "::ffff:192.0.2.1"));
        assert!(same("2001:db8:1:2::1", "2001:db8:1:2:ffff::9"));
        assert!(!same("2001:db8:1:2::1", "2001:db8:1:3::1"));
        assert_ne!(at("127.0.0.1").network(), Client::Here.network());
        // An installation is counted by its key, and no two as one.
        let peer =
            |byte: u8| Client::Peer(PeerKey::parse(&format!("{byte:02x}").repeat(32)).unwrap());
        assert_eq!(peer(1).network(), format!("link:{}", "01".repeat(32)));
        assert_ne!(peer(1).network(), peer(2).network());
        let port = "192.0.2.1:4711".parse().unwrap();
        assert_eq!(Client::from(Peer::Address(port)), at("192.0.2.1"));
        assert_eq!(Client::from(Peer::Process { uid: 7 }), Client::Here);
    }

    #[test]
    fn a_refusal_says_when_the_window_is_over() {
        let said = |now| too_often(WallTime(now)).message.into_owned();
        let begins = 7 * WINDOW_MS;
        assert_eq!(said(begins), "That was too often. Try again in 60 seconds.");
        assert_eq!(
            said(begins + 1),
            "That was too often. Try again in 60 seconds."
        );
        assert_eq!(
            said(begins + WINDOW_MS - 1),
            "That was too often. Try again in 1 second."
        );
    }
}
