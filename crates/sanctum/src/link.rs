// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who may reach the home through the link: the installations it lists, and
//! what the link service is told over its control channel (`prima::link`).
//!
//! A peer is an installation of the CYFR application, known by the tunnel
//! key it made for this home. How far it reaches is read from the home's
//! rows each time it is asked, and never remembered: a peer that is let in
//! no more is refused by the very next request.
//!
//! What is kept here is this opening's own memory, and gone with it: the
//! control channels that are open with the link each brought and the peers
//! each last reported, the sockets peers hold and the keys that are joining.
//! A commit that can take a peer's reach away says so once it is through
//! (`changed`), and whoever holds a socket or a control channel reads again
//! how its peers stand.

use std::collections::{BTreeMap, HashMap};
use std::future::poll_fn;
use std::num::NonZeroU16;
use std::pin::pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::Poll;
use std::time::Duration;

use arca::{Lane, WriteTx};
use prima::digest::Digest;
use prima::link::{Path, PeerKey, PlainLink};
use prima::task::{Canceller, Token};
use prima::{Class, PersonId, Reason, Refusal, Stage};
use tokio::sync::{mpsc, watch};
use tokio::time::timeout;

use crate::devices::Waits;
use crate::people::everyone;
use crate::rows::{DeviceRow, DeviceState, Kept, LinkPeerRow, PersonRow};
use crate::tables::Rows;
use crate::{Core, door};

/// How long the home can be set up through the link from when its setup token
/// was made. Whoever has the setup link is its first administrator, and through
/// the link that is from anywhere. At the home's other addresses it stays good.
const SETUP_MS: u64 = 60 * 60 * 1_000;
/// How long a computer of somebody's is expected.
const EXPECTS_MS: u64 = 10 * 60 * 1_000;
/// How often an administrator has one of the same person's be expected, in how
/// long a time.
const MOST_OPENINGS: usize = 6;
const OPENINGS_MS: u64 = 24 * 60 * 60 * 1_000;
/// The most keys that are joining at once, and how long one stays so from
/// when it was let in, unless a device that said hello through it waits for its
/// person: the link service's next report ends it after that. It may come again.
const MAX_JOINING: usize = 16;
const STAY_MS: u64 = 30_000;
/// The most sockets joining peers hold at once that have not said whose they
/// are, and any one peer, whether or not it has.
const MAX_JOINING_SOCKETS: usize = 8;
const MAX_JOINING_SOCKETS_EACH: usize = 2;
/// The most new devices of one person that wait for them at once through the
/// link. They take none of the strangers' places. One that is out has a place of
/// its own, which no other fills, so it is always told why it is out: there are as
/// many of those as its person sent away.
const MAX_WAITING_EACH: usize = 4;
/// The most a joining peer asks in a minute.
const MAX_JOINING_ASKS: u32 = 30;
const MINUTE_MS: u64 = 60_000;

/// Said to a peer the home does not list, whatever it asked for and
/// whether or not there is such a thing here.
pub const LINK_REFUSED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("link_refused"),
    "This CYFR does not let this installation in.",
)
.at(Stage::Surface);
const JOINING_FULL: Refusal = Refusal::new(
    Class::RateLimited,
    Reason::new("joining_full"),
    "Too many people are joining this CYFR at once. Try again in a moment.",
)
.at(Stage::Surface);
const WAITING_FULL: Refusal = Refusal::new(
    Class::RateLimited,
    Reason::new("waiting_full"),
    "Too many of your devices wait to be let in at once. Close the CYFR app on one of them, and try again.",
)
.at(Stage::Surface);
const ASKING_TOO_OFTEN: Refusal = Refusal::new(
    Class::RateLimited,
    Reason::new("asking_too_often"),
    "This is asked for more often than it can be done. Try again in a moment.",
)
.at(Stage::Surface);

/// Said to a device over a connection that it has left for another.
const CAME_AGAIN: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("came_again"),
    "This device has come again by another connection since.",
);

const OPENED_OFTEN: Refusal = Refusal::new(
    Class::RateLimited,
    Reason::new("opened_often"),
    "A computer of theirs was expected six times in a day. Try again tomorrow, or run `cyfr access link expect` where CYFR runs.",
);

/// Who had a computer of somebody's be expected.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum By {
    /// Whose it is.
    You,
    Administrator,
    /// Whoever runs the home's server.
    Server,
}

/// For how long a computer of somebody's may say hello, and whose doing that is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Expected {
    pub(crate) at: u64,
    pub(crate) until: u64,
    pub(crate) by: By,
}

impl Expected {
    /// Whether it is so at `now`. Where the clock was put back meanwhile, nobody
    /// is expected for longer than was said.
    fn holds(&self, now: u64) -> bool {
        now < self.until && self.until - now <= EXPECTS_MS
    }
}

/// How far a peer reaches.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Reach {
    /// It is listed as this person's installation: all of the home.
    Standing(PersonId),
    /// Nobody is set up here yet and the home has a setup token nobody has
    /// opened, made within the hour: any peer may come to set it up, and reaches
    /// nothing else.
    Provisional,
    /// It is kept for a device of somebody's who is let in still, which waits for
    /// them, a declared restore suspended or is out: it may ask which home this is
    /// and where accounts live and say a device's hello, and nothing else. One that
    /// was removed hears so by that. It has connections of its own for it.
    Kept,
    /// The home is open to someone new, or a computer of somebody's is expected:
    /// it may do the same, among so many strangers.
    Joining,
    Refused,
}

impl Reach {
    /// Whether it may say a device's hello, and little beside that.
    pub const fn only_knocks(self) -> bool {
        matches!(self, Self::Kept | Self::Joining)
    }
}

/// One open control channel.
struct Open {
    id: u64,
    link: PlainLink,
    /// The peers it last reported. None before its first report.
    report: Option<BTreeMap<PeerKey, Path>>,
    drops: mpsc::UnboundedSender<PeerKey>,
}

/// What a socket a peer holds is counted among.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Seat {
    /// The peer's own, which stands or sets the home up.
    Own,
    /// It was opened on the little a joining peer reaches.
    Stranger,
    /// The same of a peer that is kept for a device, and no stranger's.
    Kept,
    /// So was it, and this device, which said hello over it, waits for this person,
    /// whose account it has shown: one that is new, or one that is out.
    Waits {
        of: PersonId,
        device: Digest,
        is_out: bool,
        /// The number of its connection (`Link::begins`).
        nth: u64,
    },
}

/// One socket a peer holds.
struct Held {
    id: u64,
    over: Canceller,
    seat: Seat,
}

/// The connections of one device that what it says goes by.
#[derive(Debug, Clone, Copy, Default)]
struct Newest {
    /// That of the newest of its hellos that the home has answered.
    hello: u64,
    /// That of the newest of those through the link: it may be at an address too.
    by_link: u64,
    /// The newest over which it said by which installation it comes.
    installation: u64,
}

#[derive(Default)]
struct State {
    /// Numbers what is opened here, in the order it was.
    next: u64,
    /// The newest last.
    channels: Vec<Open>,
    sockets: BTreeMap<PeerKey, Vec<Held>>,
    /// The keys that are joining, each with when its stay began, and those that
    /// are kept and knock.
    joining: BTreeMap<PeerKey, u64>,
    knocking: BTreeMap<PeerKey, u64>,
    /// Of each device that has a row here, which of its connections are the newest.
    /// It outlasts those: what an older one said may be heard after they have gone.
    newest: HashMap<Digest, Newest>,
    /// How many sockets were given another seat since this opening began.
    seated: u64,
    /// How often each joining peer asked in the minute that began then.
    asks: BTreeMap<PeerKey, (u64, u32)>,
    /// The accounts a computer of which is expected, each by whose word.
    expected: BTreeMap<(String, By), Expected>,
    /// When an administrator had one of theirs be expected, within
    /// `OPENINGS_MS`.
    openings: BTreeMap<String, Vec<u64>>,
    /// Where the home's link is about to lead, from when its devices were told of
    /// that until a control channel opens.
    moves_to: Option<PlainLink>,
}

impl State {
    fn number(&mut self) -> u64 {
        self.next += 1;
        self.next
    }

    fn newest(&self, device: &Digest) -> Newest {
        self.newest.get(device).copied().unwrap_or_default()
    }

    /// The link the newest open control channel brought.
    fn link(&self) -> Option<PlainLink> {
        self.channels.last().map(|open| open.link.clone())
    }

    /// That one, or the one that it is about to be.
    fn leads_to(&self) -> Option<PlainLink> {
        self.moves_to.clone().or_else(|| self.link())
    }

    /// Tells the link service to drop `peer` on every open channel, and
    /// ends every socket it holds. It is told once: what was dropped is
    /// held and reported no more, until it comes again.
    fn lets_go(&mut self, peer: PeerKey) {
        for channel in &mut self.channels {
            // A channel that closed takes nothing.
            let _ = channel.drops.send(peer);
            if let Some(report) = &mut channel.report {
                report.remove(&peer);
            }
        }
        for held in self.sockets.remove(&peer).into_iter().flatten() {
            held.over.cancel();
        }
        self.stays_no_more(&peer);
    }

    /// Ends each socket that `is_over`, by the peer that holds it.
    fn ends(&mut self, is_over: impl Fn(PeerKey, &Held) -> bool) {
        self.sockets.retain(|peer, held| {
            held.retain(|held| {
                let ends = is_over(*peer, held);
                if ends {
                    held.over.cancel();
                }
                !ends
            });
            !held.is_empty()
        });
    }

    /// Whether `peer` is let in as joining at `now`: one that is joining
    /// keeps the stay it began, and another is let in while there is room.
    fn joins(&mut self, peer: PeerKey, now: u64) -> bool {
        self.joining
            .retain(|_, since| now.saturating_sub(*since) < STAY_MS);
        if self.joining.contains_key(&peer) {
            return true;
        }
        let room = self.joining.len() < MAX_JOINING;
        if room {
            self.joining.insert(peer, now);
        }
        room
    }

    /// The peers of `reported` that are past their stay, as those that are
    /// joining, or are kept and knock. One that is not reported is forgotten once
    /// it is.
    fn stayed(&mut self, reported: &[(PeerKey, Reach)], now: u64) -> Vec<PeerKey> {
        let is_over = |since: u64| now.saturating_sub(since) >= STAY_MS;
        let mut ended = Vec::new();
        for (peer, reach) in reported {
            let stays = match reach {
                Reach::Kept => &mut self.knocking,
                _ => &mut self.joining,
            };
            if is_over(*stays.entry(*peer).or_insert(now)) {
                ended.push(*peer);
            }
        }
        for stays in [&mut self.joining, &mut self.knocking] {
            stays.retain(|_, since| !is_over(*since));
        }
        ended
    }

    /// `peer` has proven more, or is gone.
    fn stays_no_more(&mut self, peer: &PeerKey) {
        self.joining.remove(peer);
        self.knocking.remove(peer);
    }

    /// The accounts a computer of which is expected at `now`, each by whose word. What
    /// is over by then is so for good, though the clock is put back.
    fn expected(&mut self, now: u64) -> &BTreeMap<(String, By), Expected> {
        self.expected.retain(|_, expected| expected.holds(now));
        &self.expected
    }

    /// How often an administrator had one of `account`'s be expected in the
    /// `OPENINGS_MS` before `now`. What is older is forgotten, whosever it is.
    fn opened(&mut self, account: &str, now: u64) -> usize {
        self.openings.retain(|_, openings| {
            openings.retain(|at| now.abs_diff(*at) < OPENINGS_MS);
            !openings.is_empty()
        });
        self.openings.get(account).map_or(0, Vec::len)
    }

    /// How many sockets have a seat that `is_one`.
    fn seated_as(&self, is_one: impl Fn(Seat) -> bool) -> usize {
        let held = self.sockets.values().flatten();
        held.filter(|held| is_one(held.seat)).count()
    }

    /// Whether a device waits for its person on a socket of `peer`'s.
    fn waits(&self, peer: &PeerKey) -> bool {
        let held = self.sockets.get(peer).into_iter().flatten();
        held.map(|held| held.seat)
            .any(|seat| matches!(seat, Seat::Waits { .. }))
    }
}

/// This opening's memory of the link.
pub(crate) struct Roster {
    state: Mutex<State>,
    /// Rises with every commit that may have taken a peer's reach away.
    changed: watch::Sender<u64>,
}

impl Default for Roster {
    fn default() -> Self {
        Self {
            state: Mutex::default(),
            changed: watch::Sender::new(0),
        }
    }
}

impl Roster {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Says, once `tx` has committed, that a peer may reach less than it
    /// did: a person or a device is let in no more, or the home was set up.
    pub(crate) fn changed(self: &Arc<Self>, tx: &WriteTx<'_>) {
        let roster = self.clone();
        tx.after_commit(move || roster.changed.send_modify(|times| *times += 1));
    }

    /// Has a computer of `account`'s, and of nobody else's, say hello through the
    /// link once `tx` has committed, until the time this answers or until one has.
    /// It lets nobody in. Whose account it is has it begin anew by asking again.
    /// Nobody else puts the end off that they had said, and they are told nothing
    /// of what that person had begun.
    pub(crate) fn expects(
        self: &Arc<Self>,
        tx: &WriteTx<'_>,
        account: &str,
        by: By,
    ) -> Result<Expected, Refusal> {
        let now = tx.now().0;
        if by != By::You {
            let mut state = self.state();
            if let Some(expected) = state.expected(now).get(&(account.to_owned(), by)) {
                return Ok(*expected);
            }
            if by == By::Administrator && state.opened(account, now) >= MOST_OPENINGS {
                return Err(OPENED_OFTEN);
            }
        }
        let expected = Expected {
            at: now,
            until: now + EXPECTS_MS,
            by,
        };
        let (roster, account) = (self.clone(), account.to_owned());
        tx.after_commit(move || {
            let mut state = roster.state();
            if by == By::Administrator {
                state.openings.entry(account.clone()).or_default().push(now);
            }
            state.expected.insert((account, by), expected);
        });
        Ok(expected)
    }

    /// Expects none of `account`'s any more once `tx` has committed: it came, or
    /// that was called off, and then by the word of `by` alone where that is
    /// somebody's.
    pub(crate) fn expects_no_more(
        self: &Arc<Self>,
        tx: &WriteTx<'_>,
        account: &str,
        by: Option<By>,
    ) {
        let (roster, account) = (self.clone(), account.to_owned());
        tx.after_commit(move || {
            let mut state = roster.state();
            let before = state.expected.len();
            let goes = |of: &(String, By)| of.0 == account && by.is_none_or(|by| by == of.1);
            state.expected.retain(|of, _| !goes(of));
            let was = state.expected.len() < before;
            drop(state);
            if was {
                roster.changed.send_modify(|times| *times += 1);
            }
        });
    }

    /// That a computer of `account`'s is expected at `now`, if one is, and of
    /// several who said so by whose word for longest.
    pub(crate) fn expected(&self, account: &str, now: u64) -> Option<Expected> {
        let mut state = self.state();
        let all = state.expected(now).iter();
        let all = all.filter(|((of, _), _)| of == account);
        all.map(|(_, expected)| *expected)
            .max_by_key(|expected| expected.until)
    }

    /// Takes the hello that the device `kid` said over the connection `nth`, which came
    /// `by_link` or at an address, for its newest once `tx` has committed. It is refused
    /// where the home has answered one over a later connection, whether or not that
    /// goes on: whoever said this one has come again since, and nothing that it says is
    /// written over what that said. This is asked before anything is written for it.
    pub(crate) fn greets(
        self: &Arc<Self>,
        tx: &WriteTx<'_>,
        (nth, by_link): (u64, bool),
        kid: Digest,
    ) -> Result<(), Refusal> {
        if !self.is_newest(nth, &kid) {
            return Err(CAME_AGAIN);
        }
        let roster = self.clone();
        tx.after_commit(move || {
            let mut state = roster.state();
            let newest = state.newest.entry(kid).or_default();
            newest.hello = nth;
            if by_link {
                newest.by_link = nth;
            }
        });
        Ok(())
    }

    /// Whether the home has answered no hello of the device `kid` over a later
    /// connection than the `nth`.
    pub(crate) fn is_newest(&self, nth: u64, kid: &Digest) -> bool {
        self.state().newest(kid).hello <= nth
    }

    /// Takes the word of the device `kid` over its connection `nth` for the newest of
    /// by which installation it comes, once `tx` has committed. Whatever lists one for a
    /// device asks this first. It is refused where a later connection has said another
    /// since: that one is the device's. The one that it has `already` may be told again
    /// by any.
    fn comes(
        self: &Arc<Self>,
        tx: &WriteTx<'_>,
        (kid, nth): (Digest, u64),
        already: bool,
    ) -> Result<(), Refusal> {
        if !already && nth < self.state().newest(&kid).installation {
            return Err(CAME_AGAIN);
        }
        let roster = self.clone();
        tx.after_commit(move || {
            let mut state = roster.state();
            let newest = state.newest.entry(kid).or_default();
            newest.installation = nth.max(newest.installation);
        });
        Ok(())
    }

    /// The link the newest open control channel brought, or none while none is
    /// open: the link service is not connected.
    pub(crate) fn link(&self) -> Option<PlainLink> {
        self.state().link()
    }

    /// The link that the home's devices are to have (`State::leads_to`).
    pub(crate) fn to_tell(&self) -> Option<PlainLink> {
        self.state().leads_to()
    }
}

/// Whether the home hears the hello of a device of `account`'s, which is
/// `person`'s, through the installation `peer`: that is listed as theirs, the
/// home is open to somebody new or a computer of that account is expected. Of a
/// home that nobody set up yet it is whoever does.
pub(crate) fn hears(
    core: &Core,
    rows: &Rows<'_, '_>,
    peer: &PeerKey,
    (account, person): (&str, PersonId),
    now: u64,
) -> Kept<bool> {
    let is_theirs = rows
        .link_peer(peer)?
        .is_some_and(|row| row.person == person);
    Ok(is_theirs || rows.invitations_open(now)? > 0 || core.link.expected(account, now).is_some())
}

/// Keeps the installation `peer` for `device` of `person`'s, which waits for them
/// there: it may come again and say hello, and nothing else, and nobody else comes in
/// by it. An installation is one computer's, and is that of the key it comes by now.
/// Only where the key before is let in still it stays that one's, until this one is.
/// What is known of the computer stays with its installation, whichever key it has,
/// and goes with it to another: this answers whether it was let in here. The device
/// came over its connection `nth`, and whether it `waited` before this hello, at any
/// address, is the caller's to say.
pub(crate) fn waits_at(
    core: &Arc<Core>,
    tx: &WriteTx<'_>,
    peer: &PeerKey,
    person: &PersonRow,
    (device, nth): (&DeviceRow, u64),
    waited: bool,
) -> Result<bool, Refusal> {
    let rows = core.rows_mut(tx);
    let known = rows.link_peer(peer)?;
    core.link
        .comes(tx, (device.kid, nth), is_its(known.as_ref(), &device.kid))?;
    let before = match known.as_ref().and_then(|row| row.device) {
        Some(kid) if kid != device.kid => rows.device(&kid)?,
        _ => None,
    };
    let is_left =
        before.is_some_and(|it| it.person == person.id && it.state != DeviceState::Admitted);
    if known.is_none() || is_left {
        let its = rows.link_peers_by(&device.kid)?;
        let was_let_in = its.iter().chain(&known).any(|row| row.was_let_in);
        rows.put_link_peer(&LinkPeerRow {
            key: *peer,
            person: person.id,
            device: Some(device.kid),
            suspended: false,
            was_let_in,
            at: tx.now().0,
        })?;
        rows.drop_link_peers_by(&device.kid, Some(peer))?;
    }
    // The computer that was expected has come. One that has its place here, its
    // own or the one it had under another key, needs nobody to expect it. Nor is
    // one that its person removed, or that waited already, any that was.
    let has_its_place = known.is_some_and(|row| row.person == person.id);
    if !has_its_place && !waited && !device.is_out() {
        core.link.expects_no_more(tx, &person.account, None);
    }
    let its = rows.link_peers_by(&device.kid)?;
    Ok(its.iter().any(|row| row.was_let_in))
}

/// Said to whoever comes with a word of their own through what is kept for
/// somebody else's device.
pub(crate) const ANOTHERS: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("installation_anothers"),
    "This installation waits for somebody else to come back. Use another one: what you brought is still good.",
);

/// The row of the installation `peer`, where it is kept for the one device it is
/// of: it waits for its person, a declared restore suspended it, or it is out.
/// Nobody else comes in by it meanwhile, and it stands once its person lets the
/// device in. What a restore put aside for one device is for its person's next
/// once that one is out.
pub(crate) fn kept_for(rows: &Rows<'_, '_>, peer: &PeerKey) -> Kept<Option<LinkPeerRow>> {
    let Some(mut row) = rows.link_peer(peer)? else {
        return Ok(None);
    };
    let device = match &row.device {
        Some(kid) => rows.device(kid)?,
        None => None,
    };
    row.suspended &= !device.as_ref().is_some_and(DeviceRow::is_out);
    let is_kept = row.suspended || device.is_some_and(|it| it.state != DeviceState::Admitted);
    Ok(is_kept.then_some(row))
}

/// Whether the installation of `row` is listed for the device `kid`.
fn is_its(row: Option<&LinkPeerRow>, kid: &Digest) -> bool {
    row.is_some_and(|row| row.device.as_ref() == Some(kid))
}

/// How far `peer` reaches at `now`, as `rows` have it, where the home is `open`
/// to it beside that or is not: a device waits there for its person, or a
/// computer of somebody's is expected.
fn reach_in(rows: &Rows<'_, '_>, peer: &PeerKey, open: bool, now: u64) -> Kept<Reach> {
    if let Some(row) = rows.link_peer(peer)? {
        let person = rows.person(row.person)?.filter(|person| person.admitted);
        let admitted = person.is_some();
        let is_open = person.is_some_and(|person| !person.is_closed());
        let let_in = |device: Digest| -> Kept<bool> {
            let device = rows.device(&device)?;
            Ok(device
                .is_some_and(|it| it.state == DeviceState::Admitted && it.person == row.person))
        };
        let device_stands = row.device.map(let_in).transpose()?.unwrap_or(true);
        if admitted && !row.suspended && device_stands {
            return Ok(Reach::Standing(row.person));
        }
        // Its person's device says hello there, whatever else is open: it waits
        // for them, or hears that they removed it.
        if is_open && kept_for(rows, peer)?.is_some() {
            return Ok(Reach::Kept);
        }
    }
    if rows.people()? == 0 {
        // Whoever comes to set the home up brings its token, and there is
        // one to bring.
        let open = rows
            .setup()?
            .is_some_and(|row| row.spent_at.is_none() && now.saturating_sub(row.at) < SETUP_MS);
        Ok(if open {
            Reach::Provisional
        } else {
            Reach::Refused
        })
    } else if open || rows.invitations_open(now)? > 0 {
        Ok(Reach::Joining)
    } else {
        Ok(Reach::Refused)
    }
}

/// Lists the installation `peer` as `person`'s, in the transaction that let
/// them or their `device` in through it, which came over its connection of that
/// number. A peer that stands already stays
/// that person's, and is the last device's of theirs that was let in through it:
/// an installation is one computer's, which may have a new key of its own since,
/// and it stands for as long as that device is let in. A device has one
/// installation, the last it came through. One that is kept (`kept_for`) is for
/// the one person it was of, and nobody else who comes through it is let in:
/// whatever they brought is good at another. Where a restore suspended it, it is
/// for the one device that it was of.
pub(crate) fn came_through(
    core: &Core,
    tx: &WriteTx<'_>,
    peer: &PeerKey,
    person: PersonId,
    device: Option<(Digest, u64)>,
) -> Result<(), Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now().0);
    if let Some(device) = device {
        let already = is_its(rows.link_peer(peer)?.as_ref(), &device.0);
        core.link.comes(tx, device, already)?;
    }
    let device = device.map(|(kid, _)| kid);
    if let Some(row) = kept_for(&rows, peer)? {
        if row.person != person || row.suspended && device.is_some() && device != row.device {
            return Err(ANOTHERS);
        }
        // By a browser they are let in, and it waits for their device.
        if device.is_none() {
            return Ok(());
        }
    }
    let stands = match reach_in(&rows, peer, false, now)? {
        Reach::Standing(_) => rows.link_peer(peer)?,
        _ => None,
    };
    let row = match stands {
        Some(row) if row.person == person && device.is_some() && row.device != device => {
            LinkPeerRow {
                device,
                was_let_in: true,
                ..row
            }
        }
        Some(_) => return Ok(()),
        None => LinkPeerRow {
            key: *peer,
            person,
            device,
            suspended: false,
            was_let_in: device.is_some(),
            at: now,
        },
    };
    rows.put_link_peer(&row)?;
    if let Some(kid) = &row.device {
        rows.drop_link_peers_by(kid, Some(peer))?;
    }
    // Whoever else was provisional or joining is read again.
    core.link.changed(tx);
    Ok(())
}

/// Lists the installation `peer` as the one by which the device `kid` of
/// `person`'s, which is let in, comes through the link, and says whether it is.
/// A device has one. Another device's is not taken from it. It says so over its
/// connection `nth`.
pub(crate) fn comes_by(
    core: &Core,
    tx: &WriteTx<'_>,
    peer: &PeerKey,
    person: PersonId,
    (kid, nth): (Digest, u64),
) -> Result<bool, Refusal> {
    let rows = core.rows_mut(tx);
    let listed = rows.link_peer(peer)?;
    core.link
        .comes(tx, (kid, nth), is_its(listed.as_ref(), &kid))?;
    if let Some(row) = &listed
        && (row.person != person || row.device.is_some_and(|of| of != kid))
    {
        return Ok(false);
    }
    // One that a restore suspended stands again with its device.
    let is_so = |row: LinkPeerRow| row.device == Some(kid) && !row.suspended;
    if !listed.is_some_and(is_so) {
        rows.put_link_peer(&LinkPeerRow {
            key: *peer,
            person,
            device: Some(kid),
            suspended: false,
            was_let_in: true,
            at: tx.now().0,
        })?;
    }
    rows.drop_link_peers_by(&kid, Some(peer))?;
    core.link.changed(tx);
    Ok(true)
}

/// The link's roster, for whoever answers its listener.
pub struct Link {
    core: Arc<Core>,
}

impl Link {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.core.link.state()
    }

    /// The number of a connection that begins, after every one that began before it: what
    /// a device says goes by that order (`Devices::over`). Whoever carries connections
    /// draws it as the first thing that is done for one, whichever way it came, before
    /// anything is waited for. One of which nothing comes holds off nobody.
    pub fn begins(&self) -> u64 {
        self.state().number()
    }

    /// How far `peer` reaches now.
    pub async fn reach(&self, peer: &PeerKey) -> Result<Reach, Refusal> {
        Ok(self.reaches(vec![*peer]).await?[0].1)
    }

    /// How far each of `peers` reaches now, in one look.
    async fn reaches(&self, peers: Vec<PeerKey>) -> Result<Vec<(PeerKey, Reach)>, Refusal> {
        let peers: Vec<_> = {
            let mut state = self.state();
            let expects = !state.expected(self.core.store.now().0).is_empty();
            let open = |peer: PeerKey| (peer, expects || state.waits(&peer));
            peers.into_iter().map(open).collect()
        };
        let core = self.core.clone();
        let read = self.core.store.read(move |tx| {
            let (rows, now) = (core.rows(tx), core.store.now().0);
            let reach = |(peer, open)| Ok((peer, reach_in(&rows, &peer, open, now)?));
            peers.into_iter().map(reach).collect::<Kept<Vec<_>>>()
        });
        Ok(read.await?)
    }

    /// Counts one request of the joining peer `peer`, or refuses it past
    /// what one may ask in a minute.
    pub fn asks(&self, peer: &PeerKey) -> Result<(), Refusal> {
        let window = self.core.store.now().0 / MINUTE_MS;
        let mut state = self.state();
        state.asks.retain(|_, (began, _)| *began == window);
        let (_, asked) = state.asks.entry(*peer).or_insert((window, 0));
        if *asked >= MAX_JOINING_ASKS {
            return Err(ASKING_TOO_OFTEN);
        }
        *asked += 1;
        Ok(())
    }

    /// Answers the link service's `admit` of a key that is not connected:
    /// yes for a peer that stands, is kept or is provisional, yes for a joining
    /// one while there is room among the keys that are joining, no for any
    /// other. None when the home's rows could not be read: that is no refusal,
    /// and the key asks again.
    pub async fn admit(&self, peer: PeerKey) -> Option<bool> {
        let reach = self.reach(&peer).await.ok()?;
        let now = self.core.store.now().0;
        let mut state = self.state();
        Some(match reach {
            Reach::Standing(_) | Reach::Kept | Reach::Provisional => true,
            Reach::Joining => state.waits(&peer) || state.joins(peer, now),
            Reach::Refused => false,
        })
    }

    /// Opens a control channel that says where the home's tunnel is. It is open
    /// for as long as what this answers is kept. The home writes its link of it,
    /// with its own key, and tells its devices where that is another. None for a
    /// tunnel no link leads to.
    pub async fn channel_open(
        &self,
        port: NonZeroU16,
        address: &str,
    ) -> Result<Option<Channel>, Refusal> {
        let home_key = self.core.vouched().await?.home_key;
        let Some(link) = PlainLink::of(port, address, home_key) else {
            return Ok(None);
        };
        let opened = self.opens(link);
        // One that is known already changes nothing.
        let core = self.core.clone();
        let told = self
            .core
            .store
            .write(Lane::Control, move |tx| Ok::<_, Refusal>(core.told_in(tx)?));
        told.await?;
        Ok(Some(opened))
    }

    fn opens(&self, link: PlainLink) -> Channel {
        let (drops, dropped) = mpsc::unbounded_channel();
        let mut state = self.state();
        let id = state.number();
        // Wherever it leads now, this says it.
        state.moves_to = None;
        state.channels.push(Open {
            id,
            link,
            report: None,
            drops,
        });
        let changed = self.core.link.changed.subscribe();
        // What changed before it opened is nothing it reported a peer by.
        let read = Some(*changed.borrow());
        Channel {
            link: Self::new(self.core.clone()),
            id,
            dropped,
            changed,
            read,
        }
    }

    /// The link the newest open control channel brought, or none while
    /// none is open: the link service is not connected.
    pub fn link(&self) -> Option<PlainLink> {
        self.core.link.link()
    }

    /// The path the connection of `peer` takes, as the newest open control
    /// channel last reported it. None for a peer that is not connected: one
    /// the report does not name or names as away, before that channel's
    /// first report, and while none is open.
    pub fn path(&self, peer: &PeerKey) -> Option<Path> {
        let state = self.state();
        let report = state.channels.last()?.report.as_ref()?;
        report.get(peer).copied().filter(|path| *path != Path::Away)
    }

    /// Takes a socket `peer` opens into account, so that it ends once the
    /// peer may hold it no more. One that is joining by its `reach` takes a seat
    /// among the sockets of joining peers, of which there are only so many, and
    /// one that is kept has as many as any one of those to itself. How the peer
    /// stands is read once more afterwards: one that is refused by then is told so
    /// by what this answers.
    pub fn track(&self, peer: PeerKey, reach: Reach) -> Result<Tracked, Refusal> {
        let (over, ended) = Token::new();
        let mut state = self.state();
        let seat = match reach {
            Reach::Kept => Seat::Kept,
            Reach::Joining => Seat::Stranger,
            Reach::Standing(_) | Reach::Provisional | Reach::Refused => Seat::Own,
        };
        if seat != Seat::Own {
            let own = state.sockets.get(&peer).into_iter().flatten();
            let own = own.filter(|held| held.seat != Seat::Own).count();
            if own >= MAX_JOINING_SOCKETS_EACH {
                return Err(ASKING_TOO_OFTEN);
            }
            let strangers = state.seated_as(|seat| seat == Seat::Stranger);
            if seat == Seat::Stranger && strangers >= MAX_JOINING_SOCKETS {
                return Err(JOINING_FULL);
            }
        }
        let id = state.number();
        let held = Held { id, over, seat };
        state.sockets.entry(peer).or_default().push(held);
        Ok(Tracked {
            link: Self::new(self.core.clone()),
            peer,
            id,
            ended,
            changed: self.core.link.changed.subscribe(),
            // How the peer stands now is read at once.
            read: None,
        })
    }

    /// Reads again how each of `peers` stands, and ends what it may hold no
    /// more: all of a peer that is refused, which the link service is told
    /// to drop, and of one that is joining every socket that was not opened
    /// as a joining peer's. A peer that stands is counted as joining no
    /// more.
    ///
    /// None when the rows did not answer at all. What was read while a
    /// device was being let in, or began to wait, is read once more: the commit
    /// that let it in may not have been in it, and its socket has another seat
    /// by now.
    async fn read_again(&self, peers: Vec<PeerKey>) -> Option<Vec<(PeerKey, Reach)>> {
        loop {
            let seated = self.state().seated;
            let reaches = self.reaches(peers.clone()).await.ok()?;
            let mut state = self.state();
            if state.seated != seated {
                continue;
            }
            for (peer, reach) in &reaches {
                match reach {
                    Reach::Refused => state.lets_go(*peer),
                    Reach::Kept | Reach::Joining => {
                        state.ends(|by, held| by == *peer && held.seat == Seat::Own);
                    }
                    Reach::Standing(_) => state.stays_no_more(peer),
                    Reach::Provisional => {}
                }
            }
            return Some(reaches);
        }
    }
}

/// What an operator's asking for a computer of somebody's came to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Knock {
    /// It may knock until then, by this link, where there is one. It is of whoever
    /// is called so, or whose account this is.
    Expected {
        whose: String,
        link: Option<PlainLink>,
        /// The same as it is handed out.
        page: Option<String>,
        until: u64,
    },
    /// It is not plain who is meant: these are here, or have the name that was said.
    Whose(Vec<String>),
}

/// How many of the computers that are let in have the home's new link, get it
/// when they next come by another address of the home's, and need it by hand.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Moved {
    pub told: usize,
    pub later: usize,
    pub by_hand: usize,
}

/// What an operator is told who somebody is: the name their account holds, or the
/// account.
fn called(rows: &Rows<'_, '_>, person: &PersonRow) -> Kept<String> {
    let name = rows.name(person.id)?;
    Ok(name.map_or_else(|| person.account.clone(), |name| name.to_string()))
}

impl Link {
    /// Has a computer knock for a while that is of whoever is `named`, by their
    /// name or their account, or of the one person who is here. It lets nobody in
    /// (`door::expect`).
    pub async fn expect(&self, named: Option<String>) -> Result<Knock, Refusal> {
        let core = self.core.clone();
        let expected = self.core.store.write(Lane::Normal, move |tx| {
            let rows = core.rows(tx);
            let mut here = Vec::new();
            for person in everyone(&rows)? {
                if person.admitted {
                    here.push((called(&rows, &person)?, person.account));
                }
            }
            let is_meant = |(whose, of): &&(String, String)| {
                named
                    .as_ref()
                    .is_none_or(|named| [whose, of].contains(&named))
            };
            let meant: Vec<_> = here.iter().filter(is_meant).collect();
            // A name may have gone from one to another, whose accounts were read
            // one after the other: who shares one goes by their account.
            let whose = |(whose, of): &(String, String)| {
                let is_shared = here.iter().filter(|it| it.0 == *whose).nth(1).is_some();
                if is_shared { of } else { whose }.clone()
            };
            let (account, whose) = match meant[..] {
                [one] => (&one.1, whose(one)),
                [] => return Ok(Knock::Whose(here.iter().map(whose).collect())),
                _ => return Ok(Knock::Whose(meant.into_iter().map(whose).collect())),
            };
            let (_, expected) = door::expect(&core, tx, account, (By::Server, true))?;
            Ok::<_, Refusal>(Knock::Expected {
                whose,
                link: core.told_in(tx)?.link,
                page: core.links(&core.rows(tx), None)?.app,
                until: expected.map_or(0, |expected| expected.until),
            })
        });
        expected.await
    }

    /// Tells the home's devices that its tunnel is about to be at `address`, before
    /// the one there is ends, and says how many say that they have that
    /// (`Devices::has_ways`). None where there is no link yet, or none leads there.
    pub async fn moves(&self, address: &str) -> Result<Option<Moved>, Refusal> {
        let core = self.core.clone();
        let address = address.to_owned();
        let moved = self.core.store.write(Lane::Control, move |tx| {
            let now = core.told_in(tx)?.link;
            let Some(link) = now.and_then(|link| link.moved(&address)) else {
                return Ok(None);
            };
            core.link.state().moves_to = Some(link);
            let told = core.told_in(tx)?;
            let (rows, mut let_in) = (core.rows(tx), Vec::new());
            for person in everyone(&rows)?.iter().filter(|person| person.admitted) {
                let devices = rows.devices_of(person.id)?.into_iter();
                let devices = devices.filter(|device| device.state == DeviceState::Admitted);
                let_in.extend(devices.map(|device| device.kid));
            }
            Ok::<_, Refusal>(Some((told, let_in)))
        });
        let moved = moved.await;
        if moved.is_err() {
            self.state().moves_to = None;
        }
        let Some((ways, let_in)) = moved? else {
            return Ok(None);
        };
        let told = self.core.connections.have_ways(&let_in, ways.at).await;
        let others = let_in.len() - told;
        let (later, by_hand) = match ways.addresses.is_empty() {
            true => (0, others),
            false => (others, 0),
        };
        Ok(Some(Moved {
            told,
            later,
            by_hand,
        }))
    }
}

/// Which of two came first.
enum First<A, B> {
    This(A),
    That(B),
}

/// What `this` or `that` answers, whichever does first, and `this` when
/// both have.
async fn first<A, B>(this: impl Future<Output = A>, that: impl Future<Output = B>) -> First<A, B> {
    let (mut this, mut that) = (pin!(this), pin!(that));
    poll_fn(|cx| match this.as_mut().poll(cx) {
        Poll::Ready(came) => Poll::Ready(First::This(came)),
        Poll::Pending => that.as_mut().poll(cx).map(First::That),
    })
    .await
}

/// How long rows that did not answer are left before they are asked again.
const ASK_AGAIN: Duration = Duration::from_secs(1);

/// The next change of what a peer may reach, or the time to read rows again
/// that were `unread` for not answering.
async fn changes(
    changed: &mut watch::Receiver<u64>,
    unread: bool,
) -> Result<(), watch::error::RecvError> {
    if unread {
        timeout(ASK_AGAIN, changed.changed())
            .await
            .unwrap_or(Ok(()))
    } else {
        changed.changed().await
    }
}

/// One open control channel, for whoever carries it.
pub struct Channel {
    link: Link,
    id: u64,
    dropped: mpsc::UnboundedReceiver<PeerKey>,
    changed: watch::Receiver<u64>,
    /// The last change its peers were read again after. One that waits is
    /// read by whoever asks next, though the one that heard of it stopped
    /// before it had.
    read: Option<u64>,
}

impl Channel {
    /// Answers the link service's `admit` (`Link::admit`).
    pub async fn admit(&self, peer: PeerKey) -> Option<bool> {
        self.link.admit(peer).await
    }

    /// Takes the link service's report of every peer it holds, in the place
    /// of this channel's last one. Each that is refused is dropped, and so
    /// is each that was joining for longer than a key stays so.
    pub async fn reconcile(&self, peers: Vec<(PeerKey, Path)>) {
        let report: BTreeMap<_, _> = peers.into_iter().collect();
        let named: Vec<_> = report.keys().copied().collect();
        {
            let mut state = self.link.state();
            let own = state.channels.iter_mut().find(|open| open.id == self.id);
            if let Some(own) = own {
                own.report = Some(report);
            }
        }
        // Rows that did not answer leave everyone as they were: the next
        // report reads them again.
        let reaches = self.link.read_again(named).await.unwrap_or_default();
        let now = self.link.core.store.now().0;
        let mut state = self.link.state();
        let knocking = reaches.into_iter().filter(|(_, reach)| reach.only_knocks());
        let knocking: Vec<_> = knocking.filter(|(peer, _)| !state.waits(peer)).collect();
        for peer in state.stayed(&knocking, now) {
            state.lets_go(peer);
        }
    }

    /// The next peer the link service is to be told to drop. Whenever a
    /// peer may reach less than it did, every peer that holds a socket or
    /// that this channel last reported is read again first.
    pub async fn dropped(&mut self) -> PeerKey {
        loop {
            let change = *self.changed.borrow_and_update();
            let mut unread = false;
            if self.read != Some(change) {
                let peers = {
                    let state = self.link.state();
                    let own = state.channels.iter().find(|open| open.id == self.id);
                    let reported = own.and_then(|open| open.report.as_ref());
                    let reported = reported.into_iter().flat_map(BTreeMap::keys);
                    let held = state.sockets.keys();
                    let mut peers: Vec<_> = held.chain(reported).copied().collect();
                    peers.sort_unstable();
                    peers.dedup();
                    peers
                };
                // Whoever stops waiting before this has it read again, and
                // so have rows that did not answer.
                match self.link.read_again(peers).await {
                    Some(_) => self.read = Some(change),
                    None => unread = true,
                }
            }
            let changes = changes(&mut self.changed, unread);
            match first(self.dropped.recv(), changes).await {
                First::This(Some(peer)) => return peer,
                // Neither is gone for as long as this is kept.
                First::This(None) | First::That(Err(_)) => return std::future::pending().await,
                First::That(Ok(())) => {}
            }
        }
    }
}

impl Drop for Channel {
    fn drop(&mut self) {
        let id = self.id;
        let mut state = self.link.state();
        let told = state.leads_to();
        state.channels.retain(|open| open.id != id);
        // While none is open the link stays. Where an older one is, it is that one's
        // again, for the home's devices as for whoever is handed it from now on.
        let is_another = state.leads_to().is_some_and(|now| Some(now) != told);
        drop(state);
        if is_another {
            self.link.core.ways.rises();
        }
    }
}

/// One socket a peer holds, for whoever carries it.
pub struct Tracked {
    link: Link,
    peer: PeerKey,
    id: u64,
    ended: Token,
    changed: watch::Receiver<u64>,
    /// The last change the peer was read again after, as a channel keeps
    /// it. None before the first.
    read: Option<u64>,
}

impl Tracked {
    /// Ready once the peer may hold this socket no more: it is refused, or
    /// it is joining and this was not opened as a joining peer's.
    pub async fn ended(&mut self) {
        loop {
            let change = *self.changed.borrow_and_update();
            let mut unread = false;
            if self.read != Some(change) {
                // Whoever stops waiting before this has it read again, and
                // so have rows that did not answer.
                match self.link.read_again(vec![self.peer]).await {
                    Some(_) => self.read = Some(change),
                    None => unread = true,
                }
            }
            let changes = changes(&mut self.changed, unread);
            match first(self.ended.cancelled(), changes).await {
                First::This(()) => return,
                First::That(Err(_)) => return std::future::pending().await,
                First::That(Ok(())) => {}
            }
        }
    }

    /// The device that said hello over this socket was let in: the socket
    /// is a joining peer's no more, and its key gives back its place among
    /// the keys that are joining.
    pub fn let_in(&self) {
        self.seats(&mut self.link.state(), Seat::Own);
    }

    /// The device that said hello over this socket waits for its person: it
    /// gives back the places it had among strangers, and has one of that
    /// person's own, if there is one free or it is out. It waits in one place, on
    /// the connection of its newest hello (`Roster::greets`): every other it
    /// waited on, by whichever installation, ends. That may be this one, where
    /// another was answered meanwhile.
    pub fn waits(&self, waits: &Waits) -> Result<(), Refusal> {
        let mut state = self.link.state();
        let held = state.sockets.get(&self.peer).into_iter().flatten();
        let held = held.filter(|held| held.id == self.id);
        let seat = Seat::Waits {
            of: waits.person,
            device: waits.kid,
            is_out: waits.is_out,
            nth: waits.nth,
        };
        // One whose peer stands waits on a socket of its own.
        if held
            .map(|held| held.seat)
            .all(|had| had == Seat::Own || had == seat)
        {
            return Ok(());
        }
        let others = state.seated_as(|seat| match seat {
            Seat::Waits {
                of,
                device,
                is_out: false,
                ..
            } => of == waits.person && device != waits.kid,
            _ => false,
        });
        if !waits.is_out && others >= MAX_WAITING_EACH {
            return Err(WAITING_FULL);
        }
        self.seats(&mut state, seat);
        let newest = state.newest(&waits.kid).by_link;
        state.ends(|_, held| {
            matches!(held.seat, Seat::Waits { device, nth, .. }
                if device == waits.kid && nth != newest)
        });
        Ok(())
    }

    fn seats(&self, state: &mut State, seat: Seat) {
        let held = state.sockets.get_mut(&self.peer).into_iter().flatten();
        for held in held.filter(|held| held.id == self.id) {
            held.seat = seat;
        }
        state.stays_no_more(&self.peer);
        state.seated += 1;
    }
}

impl Drop for Tracked {
    fn drop(&mut self) {
        let mut state = self.link.state();
        if let Some(held) = state.sockets.get_mut(&self.peer) {
            held.retain(|held| held.id != self.id);
            if held.is_empty() {
                state.sockets.remove(&self.peer);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A home that goes on for years keeps nothing of whom it expected once.
    #[test]
    fn who_was_expected_is_forgotten_after_a_day() {
        let mut state = State::default();
        for (of, at) in [("alice", 1), ("alice", 2), ("bob", OPENINGS_MS)] {
            state.openings.entry(of.to_owned()).or_default().push(at);
        }
        assert_eq!(state.opened("alice", OPENINGS_MS), 2);
        assert_eq!(state.opened("alice", OPENINGS_MS + 1), 1);
        assert_eq!(state.opened("carol", OPENINGS_MS + 2), 0);
        assert_eq!(Vec::from_iter(state.openings.keys()), ["bob"]);
    }
}
