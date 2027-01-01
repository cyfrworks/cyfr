// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How often one caller does one kind of thing.
//!
//! Each kind is counted by itself, in windows of the home's clock that
//! begin on the minute. What is counted is kept in memory alone: whoever
//! tries, and from however many places, writes nothing into the home by it
//! and waits for nobody who does. Whoever did a thing as often as its kind
//! lets them is refused before anything else of what they ask is looked at,
//! in the same words whoever they are and whatever they tried, and is told
//! when to come again. A refused try is not counted.
//!
//! What goes on with something a caller began, as what they type into a
//! terminal they opened, is no call among their others. What it is done to has
//! an allowance of its own (`Allowance`), in the same windows, which whoever
//! holds that keeps with it.

use std::collections::HashMap;
use std::net::IpAddr;
use std::sync::{Mutex, PoisonError};

use arca::WallTime;
use prima::digest::Digest;
use prima::link::PeerKey;
use prima::op::{Effect, Reduces};
use prima::{Class, OpDecl, Peer, PersonId, Plane, Reason, Refusal, Stage, StandingId};

use crate::Core;
use crate::channels::Written;
use crate::gate::Caller;
use crate::live::Live;

/// How long every window is.
const WINDOW_MS: u64 = 60_000;
/// How many of those the home does not know are counted at once, of each kind
/// by itself. Past that, whoever tried least is forgotten for the next: the
/// home keeps so much of them and no more, and nobody is kept out for how
/// many others there are.
const STRANGERS: usize = 4_096;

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
    /// What it is counted under, its tries and whatever else it has at once.
    /// Whoever has one address of the newer kind has the whole network of 64
    /// bits it is in, and every address of that is theirs.
    pub fn network(self) -> String {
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
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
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

/// Who is counted. One the home does not know is kept as a digest: it says
/// how often, and never where from or whose account.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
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
    Standing(StandingId),
    /// The attempts that act for a person, as one, and the steps that do. No
    /// rate holds their calls: their own budgets do.
    Runs(PersonId),
    Turns(PersonId),
}

impl Counted {
    /// Who `caller` is counted as. None for nobody.
    pub(crate) fn of(caller: &Caller) -> Option<Self> {
        Some(match caller {
            Caller::Person(caller) => match &caller.device {
                Some(device) if caller.session.is_none() => Self::Device(device.kid),
                _ => Self::Person(caller.person),
            },
            Caller::Standing(caller) => Self::Standing(caller.standing),
            Caller::Run(_) => Self::Runs(caller.person()?),
            Caller::Turn(_) => Self::Turns(caller.person()?),
            Caller::Anonymous(_) => return None,
        })
    }

    /// Whether the home knows them by none of its rows: anyone at all can be
    /// as many of these as they like.
    const fn is_a_stranger(self) -> bool {
        match self {
            Self::Client(_) | Self::Account(_) | Self::Writer(_) => true,
            Self::Person(_)
            | Self::Device(_)
            | Self::Standing(_)
            | Self::Runs(_)
            | Self::Turns(_) => false,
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

    /// A call of `decl` that is written down, as `caller` makes it. What only
    /// takes authority away is not counted: whoever has someone else's session
    /// cannot keep them from ending it. Nor is a call whose arguments say that
    /// it only takes away, which the Gate leaves out once it has read them
    /// (`room::only_takes_away`). A run's calls and a turn's are what their
    /// own budgets are for.
    pub(crate) fn call(caller: &Caller, decl: &OpDecl) -> Option<Self> {
        if decl.reduces_authority == Reduces::Yes || caller.plane() != Plane::External {
            return None;
        }
        let (by, kind) = (Counted::of(caller)?, Kind::Call(decl.effect));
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
    /// Whether `tried` may be done once more now. It counts nothing.
    fn may(&self, core: &Core, tried: &Tried) -> Result<(), Refusal>;

    /// Counts all of `tried`, or refuses them and counts none.
    fn counts(&self, core: &Core, tried: &[Tried]) -> Result<(), Refusal>;
}

/// What was done in one window: what was counted in any other is forgotten
/// by whoever is first in it.
#[derive(Default)]
struct Window {
    began_at: u64,
    of: HashMap<Kind, Done>,
}

/// How often each did one kind of thing.
#[derive(Default)]
struct Done {
    /// As many at most as the home has people, devices and standings.
    known: HashMap<Counted, u64>,
    /// `STRANGERS` at most.
    strangers: HashMap<Counted, u64>,
}

impl Done {
    fn by(&self, who: Counted) -> u64 {
        let of = if who.is_a_stranger() {
            &self.strangers
        } else {
            &self.known
        };
        of.get(&who).copied().unwrap_or(0)
    }

    fn count(&mut self, who: Counted) {
        let of = if who.is_a_stranger() {
            if self.strangers.len() >= STRANGERS && !self.strangers.contains_key(&who) {
                let least = self.strangers.iter().min_by_key(|(_, count)| **count);
                if let Some(least) = least.map(|(who, _)| *who) {
                    self.strangers.remove(&least);
                }
            }
            &mut self.strangers
        } else {
            &mut self.known
        };
        *of.entry(who).or_insert(0) += 1;
    }
}

/// So many calls, and so many bytes that they bring.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Amount {
    pub calls: u64,
    pub bytes: u64,
}

/// How much is done to one thing in one window, and the most that may be.
#[derive(Debug)]
pub struct Allowance {
    most: Amount,
    /// When the window began that this was done in.
    done: Mutex<(u64, Amount)>,
}

impl Allowance {
    pub const fn new(most: Amount) -> Self {
        let none = Amount { calls: 0, bytes: 0 };
        Self {
            most,
            done: Mutex::new((0, none)),
        }
    }

    /// Counts one call that brings so many `bytes`, by `clock`, or refuses it
    /// and counts nothing. The clock is read as it is for everyone's calls
    /// (`Counts::at`).
    pub fn takes(&self, clock: impl FnOnce() -> WallTime, bytes: usize) -> Result<(), Refusal> {
        let mut done = self.done.lock().unwrap_or_else(PoisonError::into_inner);
        let now = clock();
        if done.0 != window(now) {
            *done = (window(now), Amount::default());
        }
        let with = Amount {
            calls: done.1.calls + 1,
            bytes: done.1.bytes.saturating_add(bytes as u64),
        };
        if with.calls > self.most.calls || with.bytes > self.most.bytes {
            return Err(too_often(now));
        }
        done.1 = with;
        Ok(())
    }
}

/// How often anyone did anything in the window that is now.
#[derive(Default)]
pub(crate) struct Counts(Mutex<Window>);

impl Counts {
    /// The time by `clock`, and the window it is in, with nothing counted in
    /// it yet if it is another than the last. The clock is read once nobody
    /// else has the window: whoever read it before could bring back a minute
    /// that is over, and what was counted since would be gone.
    fn at(
        &self,
        clock: impl FnOnce() -> WallTime,
    ) -> (std::sync::MutexGuard<'_, Window>, WallTime) {
        let mut held = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let now = clock();
        let began_at = window(now);
        if held.began_at != began_at {
            *held = Window {
                began_at,
                of: HashMap::new(),
            };
        }
        (held, now)
    }

    /// Forgets how often anyone did anything, as the turn of a minute does.
    #[cfg(any(test, feature = "testkit"))]
    pub(crate) fn forget(&self) {
        *self.0.lock().unwrap_or_else(PoisonError::into_inner) = Window::default();
    }
}

impl Window {
    fn may(&self, tried: &Tried, now: WallTime) -> Result<(), Refusal> {
        let done = self.of.get(&tried.kind).map_or(0, |of| of.by(tried.by));
        if done < tried.kind.most() {
            Ok(())
        } else {
            Err(too_often(now))
        }
    }
}

impl Counting for Live {
    fn may(&self, core: &Core, tried: &Tried) -> Result<(), Refusal> {
        let (window, now) = core.counts.at(|| core.store.now());
        window.may(tried, now)
    }

    fn counts(&self, core: &Core, tried: &[Tried]) -> Result<(), Refusal> {
        let (mut window, now) = core.counts.at(|| core.store.now());
        tried.iter().try_for_each(|tried| window.may(tried, now))?;
        for tried in tried {
            window.of.entry(tried.kind).or_default().count(tried.by);
        }
        Ok(())
    }
}

impl Core {
    /// Whether `tried` may be done once more now.
    pub(crate) fn may(&self, tried: &Tried) -> Result<(), Refusal> {
        self.judge.may(self, tried)
    }

    /// Counts all of `tried` now, or refuses them and counts none.
    pub(crate) fn count(&self, tried: &[Tried]) -> Result<(), Refusal> {
        self.judge.counts(self, tried)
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

    /// However many come, so many are kept, each kind by itself. Whoever
    /// tried as often as they may is refused still, and nobody is for how
    /// many others there are.
    #[test]
    fn so_many_strangers_are_counted_and_whoever_tried_least_is_forgotten() {
        let (counts, now) = (Counts::default(), WallTime(7 * WINDOW_MS));
        let from = |nth: usize| {
            let nth = u32::try_from(nth).unwrap();
            Tried::from(
                Client::Address(IpAddr::from(nth.to_be_bytes())),
                Kind::Ticket,
            )
        };
        let count = |tried: Tried| {
            let (mut window, now) = counts.at(|| now);
            window.may(&tried, now)?;
            window.of.entry(tried.kind).or_default().count(tried.by);
            Ok::<_, Refusal>(())
        };
        let guesses = from(0);
        for _ in 0..Kind::Ticket.most() {
            count(guesses).unwrap();
        }
        let known = Tried {
            by: Counted::Device(Digest::of(b"known")),
            kind: Kind::Ticket,
        };
        count(known).unwrap();
        for nth in 1..STRANGERS + 100 {
            count(from(nth)).unwrap();
        }
        let kept = |kind| {
            let (window, _) = counts.at(|| now);
            window.of.get(&kind).map_or(0, |of| of.strangers.len())
        };
        assert_eq!((kept(Kind::Ticket), kept(Kind::SignIn)), (STRANGERS, 0));
        assert_eq!(count(guesses), Err(too_often(now)));
        assert_eq!(counts.at(|| now).0.of[&Kind::Ticket].by(known.by), 1);
        // The next window begins with nobody in it.
        let next = WallTime(now.0 + WINDOW_MS);
        assert!(counts.at(|| next).0.of.is_empty());
    }

    /// What is done to one thing is held to both bounds, and to neither of
    /// another's. What is refused is not counted, and a smaller one still is
    /// taken.
    #[test]
    fn a_thing_takes_so_many_calls_and_bytes_in_a_minute() {
        let most = Amount {
            calls: 3,
            bytes: 10,
        };
        let (one, other) = (Allowance::new(most), Allowance::new(most));
        let begins = 7 * WINDOW_MS;
        let takes = |of: &Allowance, at, bytes| of.takes(|| WallTime(at), bytes);
        let late = Err(too_often(WallTime(begins)));
        assert_eq!(takes(&one, begins, 8), Ok(()));
        assert_eq!(takes(&one, begins, 3), late);
        assert_eq!(takes(&one, begins, 2), Ok(()));
        assert_eq!(takes(&one, begins, 0), Ok(()));
        assert_eq!(takes(&one, begins, 0), late);
        assert_eq!(takes(&other, begins, 10), Ok(()));
        assert_eq!(takes(&one, begins + WINDOW_MS, 10), Ok(()));
        assert_eq!(takes(&other, begins, usize::MAX), late);
    }

    /// Whoever comes as a minute turns is counted in the minute it is by then:
    /// nobody reads the clock and waits for whoever counts after.
    #[test]
    fn the_clock_is_read_by_whoever_has_the_window() {
        let counts = Counts::default();
        let begins = WallTime(7 * WINDOW_MS);
        let (window, now) = counts.at(|| {
            assert!(counts.0.try_lock().is_err());
            begins
        });
        assert_eq!((window.began_at, now), (begins.0, begins));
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
