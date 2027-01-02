// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Signing in, and what is known of whoever did.

use std::collections::{BTreeMap, btree_map};
use std::future::poll_fn;
use std::ops::RangeInclusive;
use std::pin::pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::Poll;
use std::time::Duration;

use arca::{
    Head, Lane, OutboxRecord, Quota, RecordKind, ReserveState, SecurityCap, StorageCeiling, Store,
    StoreError, Tx, WallTime, WriteTx,
};
use p256::ecdsa::signature::Verifier as _;
use prima::b64;
use prima::device::Signer;
use prima::device::unlock::Ticket;
use prima::digest::{Digest, decode_hex, encode_hex};
use prima::identity::directory::{MAX_ENTRIES, MAX_PAGES, Page};
use prima::identity::grammar::{Address, Home, Invalid};
use prima::identity::sign_in::{
    CHALLENGE_BYTES, DeviceAnswer, LIFETIME_MS, PasskeyAnswer, Purpose, Request, fragment,
    parse_fragment,
};
use prima::identity::{Broken, Change, Entry, State, Unfollowed, Verifier};
use prima::json::{self, Value};
use prima::limits::CapacityCeiling;
use prima::link::PeerKey;
use prima::net::is_this_computer;
use prima::secret::{Secret, eq_ct};
use prima::task::{BoxFuture, Exit, Token};
use prima::{
    AthanorId, Class, Ingress, PersonId, Reason, Refusal, Revision, SessionId, Stage, StandingId,
};
use serde::{Deserialize, Serialize};
use tokio::time::timeout;

use crate::Core;
use crate::authority::StandingKind;
use crate::deck;
use crate::devices;
use crate::entropy;
use crate::events;
use crate::gate::{Going, NOBODY, PersonCaller, Session};
use crate::link;
use crate::live::whose;
use crate::names;
use crate::ports::{ACCOUNT_UNKNOWN, DirectoryTransport, Logged};
use crate::rates::{Client, Kind, Tried};
use crate::readings::Began;
use crate::rows::{
    AthanorRow, AthanorState, DeviceState, Door, DoorRow, EndedBy, Kept, Paused, PersonRow,
    SessionRow, SetupRow, StandingRow, StandingState,
};
use crate::settings::Settings;
use crate::shared_threads::rises_for;
use crate::shares;
use crate::tables::{Rows, RowsMut};

/// Rises within the athanor of a person as they sign in anywhere, and as a
/// session of theirs ends before its time.
pub(crate) const SESSIONS: Head = Head::new("sanctum.session.changed");

/// How long a session lasts.
const SESSION_MS: u64 = 14 * 24 * 60 * 60 * 1_000;
/// The most sign-ins that wait for their answer at once.
const MAX_WAITING: usize = 1_024;
/// Where on a home what an account signed comes back to: the kernel's own
/// page, which hands a sign-in or a confirmation on.
pub(crate) const RETURN_PATH: &str = "/login";
/// What a person's athanor is called until they name it.
const ATHANOR: &str = "Athanor";

/// How often the log of an account is read while a session or a device of its
/// person goes on, and how long its keys are believed while its directory
/// cannot be read. The usual is the longest there is of each: a home may be
/// told to go by less, and by more it goes nowhere.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Freshness {
    poll_ms: u64,
    lasts_ms: u64,
}

impl Freshness {
    /// What the one may be, and the other.
    pub const POLL_MS: RangeInclusive<u64> = 2_000..=5 * 60 * 1_000;
    pub const LASTS_MS: RangeInclusive<u64> = 10_000..=24 * 60 * 60 * 1_000;
    /// How many times at the least a log is asked for before the keys it left
    /// are believed no more: one answer that is lost pauses nobody.
    pub const READINGS: u64 = 3;

    /// None for what is out of bounds, and for keys that would be believed no
    /// longer than a few readings take to come.
    pub fn of(poll_ms: u64, lasts_ms: u64) -> Option<Self> {
        let bounded = Self::POLL_MS.contains(&poll_ms) && Self::LASTS_MS.contains(&lasts_ms);
        let holds = bounded && lasts_ms >= Self::READINGS * poll_ms;
        holds.then_some(Self { poll_ms, lasts_ms })
    }

    pub fn poll_ms(&self) -> u64 {
        self.poll_ms
    }

    pub fn lasts_ms(&self) -> u64 {
        self.lasts_ms
    }

    /// Whether what the home read of `person`'s account is older at `now`
    /// than it is believed for.
    fn is_over(&self, person: &PersonRow, now: u64) -> bool {
        now.saturating_sub(person.read_at) >= self.lasts_ms
    }
}

/// Whose account is believed, as of one transaction.
#[derive(Clone, Copy)]
pub(crate) struct Belief {
    freshness: Freshness,
    now: u64,
}

impl Belief {
    pub(crate) fn of<'x>(core: &Core, tx: &impl Tx<'x>) -> Self {
        Self {
            freshness: core.freshness,
            now: tx.now().0,
        }
    }

    /// Whether `person`'s account is: nothing of theirs waits for it to be
    /// read, and it was read no longer ago than that is good for. It ends with
    /// the time, whether or not the home has asked the directory since.
    pub(crate) fn holds(self, person: &PersonRow) -> bool {
        person.paused == Paused::No && !self.freshness.is_over(person, self.now)
    }
}

impl Default for Freshness {
    fn default() -> Self {
        Self {
            poll_ms: *Self::POLL_MS.end(),
            lasts_ms: *Self::LASTS_MS.end(),
        }
    }
}

/// Owed when an athanor is made, in its own scope: whoever puts something in
/// every one of them does so now.
pub const ATHANOR_MADE: RecordKind = RecordKind::new("sanctum.athanor.made");

/// What an `ATHANOR_MADE` record says.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct AthanorMade {
    /// Whose it is, for as long as it is there.
    pub person: PersonId,
}

/// Every reason a sign-in or a signature is not believed, said alike.
const REFUSED: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("signature_refused"),
    "That didn't sign you in. Try again.",
);
/// An account whose log an entry breaks for good, or that says other than the
/// home read of it before. A log is public, so this tells nobody anything.
const UNFOLLOWED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("account_unfollowed"),
    "This account can't be used here: its list of keys couldn't be verified.",
);
/// An account whose log has a kind of entry that this release knows none of.
const NEWER: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("account_newer"),
    "This CYFR has to be updated before this account can be used here.",
);
/// An account that a device's key changed, which its recovery code mends.
const SPOILED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("account_spoiled"),
    "One of your devices changed this account without a passkey, so it can't be used as it is. \
     Open your account with your recovery code, and press Replace everything.",
);
const NOT_ADMITTED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("not_admitted"),
    "This account isn't allowed on this CYFR.",
);
/// Said to whoever was let in and is no more, once a key of their account has
/// signed: it is nobody else's to know. Who took them out is not said.
const REMOVED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("removed"),
    "An administrator removed you from this CYFR. What you kept is still here.",
);
/// The same of someone whose athanor is being erased.
const REMOVED_AND_ERASING: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("removed"),
    "An administrator removed you from this CYFR, and what you kept is being erased.",
);
/// The same once that is done.
const REMOVED_AND_ERASED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("removed"),
    "An administrator removed you from this CYFR, and what you kept was erased.",
);
/// Said after that to one of them who brings an invitation.
const NO_WAY_BACK: &str = "An invitation can't change that, and yours wasn't used. An \
    administrator can allow you again under Settings → People.";
/// Said to whoever signs in at a home that nobody set up yet. It ends on what
/// the sign-in page tells whoever installed it, word for word (`OPENS`,
/// web/prism/kernel/src/shell.ts).
const NOT_SET_UP: Refusal = Refusal::new(
    Class::SetupRequired,
    Reason::new("not_set_up"),
    "This CYFR isn't set up yet. The person who installed it does that first, and can then \
     invite you. Just installed it? Open the setup link that cyfr up printed, or make a new \
     one with cyfr setup-link.",
);
/// Every reason a setup token opens nothing, said alike: it is not the
/// home's one, it was spent, the home has none, or it is spelled as none.
const SETUP_CLOSED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("setup_closed"),
    "This setup link doesn't work. Ask for a new one.",
);
const NOT_AN_ADDRESS: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("not_a_home_address"),
    "This CYFR isn't at that address.",
);
const DIRECTORY_UNREAD: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("directory_unread"),
    "Your account's keys couldn't be read right now. Try again in a moment.",
);
/// Said after a restore to whoever comes from elsewhere until the home has read
/// their account since.
const UNREAD_SINCE: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("account_unread_since"),
    "This CYFR was restored and hasn't read your account since. You can sign in once it has.",
);

/// The two curves an account's keys are on.
pub(crate) struct Curves;

/// An Ed25519 key of the home's, which signs and is not shown.
pub(crate) struct Signs<'k>(pub(crate) &'k ed25519_dalek::SigningKey);

impl Signer for Signs<'_> {
    fn sign(&self, message: &[u8]) -> [u8; 64] {
        ed25519_dalek::Signer::sign(self.0, message).to_bytes()
    }
}

impl Verifier for Curves {
    fn ed25519(&self, key: &[u8; 32], message: &[u8], signature: &[u8; 64]) -> bool {
        let signature = ed25519_dalek::Signature::from_bytes(signature);
        ed25519_dalek::VerifyingKey::from_bytes(key)
            .is_ok_and(|key| key.verify_strict(message, &signature).is_ok())
    }

    fn es256(&self, key: &[u8; 65], message: &[u8], signature: &[u8]) -> bool {
        let signature = p256::ecdsa::Signature::from_der(signature);
        let key = p256::ecdsa::VerifyingKey::from_sec1_bytes(key);
        matches!(
            (key, signature),
            (Ok(key), Ok(signature)) if key.verify(message, &signature).is_ok()
        )
    }

    fn is_point(&self, point: &[u8; 65]) -> bool {
        p256::PublicKey::from_sec1_bytes(point).is_ok()
    }
}

/// What a session's token or a chat's is known by here: the digest that is
/// kept of it, and compared with. This is where either is read as it is.
pub(crate) fn known_by(token: &Secret<String>) -> Digest {
    Digest::of(token.expose_secret().as_bytes())
}

/// The same of a ticket a device's browser posts (`prima::device::unlock`), or none
/// for what is no ticket.
pub(crate) fn ticket_known_by(ticket: &Secret<String>) -> Option<Digest> {
    Ticket::digest_of(ticket.expose_secret())
}

/// The same of a setup token: 64 lowercase hexadecimal digits, or none for
/// what is spelled otherwise.
pub(crate) fn setup_known_by(token: &Secret<String>) -> Option<Digest> {
    let said = token.expose_secret();
    decode_hex::<32>(said).map(|_| Digest::of(said.as_bytes()))
}

/// Gives the home a setup token in the place of any it had, spent or not,
/// and answers it: it is said here once, and what is kept of it is its
/// digest. Whoever opens it first administers the home.
pub(crate) async fn mint_setup(
    store: &Store,
    cap: &Arc<SecurityCap>,
) -> Result<Secret<String>, Refusal> {
    let mut drawn = entropy::bytes::<32>()?;
    let said = encode_hex(&drawn);
    drawn.fill(0);
    let (token, cap) = (Digest::of(said.as_bytes()), cap.clone());
    // A home whose storage is depleted is given one too: whoever opens it
    // may be the one to take away what fills it.
    let kept = store.write(Lane::Control, move |tx| {
        let row = SetupRow {
            token,
            spent_at: None,
            at: tx.now().0,
        };
        Ok::<_, Refusal>(RowsMut::of(tx.security(&cap)).put_setup(&row)?)
    });
    kept.await?;
    Ok(Secret::new(said))
}

fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The sessions somebody holds, each one for everyone who does. One that
/// ended is kept until its time, so that whoever read its row before is told
/// as they ask for it. One whose time has come is over for good, though the
/// clock be set back, from the moment anyone finds it so.
pub(crate) struct Sessions {
    clock: Store,
    held: Mutex<Held>,
}

#[derive(Default)]
struct Held {
    going: BTreeMap<SessionId, Arc<Going>>,
    /// Those that are not kept and end by then are over: some were found
    /// past their time, or forgotten at it.
    over_through: Option<WallTime>,
}

impl Held {
    /// What is kept of `session`, from now on if nothing was. None for one
    /// that is not kept and is over at `now` or was before.
    fn of(
        &mut self,
        session: SessionId,
        expires_at: WallTime,
        now: WallTime,
    ) -> Option<&Arc<Going>> {
        let new = match self.going.entry(session) {
            btree_map::Entry::Occupied(kept) => return Some(kept.into_mut()),
            btree_map::Entry::Vacant(new) => new,
        };
        if now >= expires_at {
            self.over_through = self.over_through.max(Some(expires_at));
        }
        let over = Some(expires_at) <= self.over_through;
        (!over).then(|| &*new.insert(Arc::new(Going::until(expires_at))))
    }
}

impl Sessions {
    pub(crate) fn new(clock: Store) -> Self {
        Self {
            clock,
            held: Mutex::default(),
        }
    }

    /// What is held, with the time as whoever has the lock reads it.
    fn held(&self) -> (MutexGuard<'_, Held>, WallTime) {
        let held = lock(&self.held);
        (held, self.clock.now())
    }

    /// Keeps `session`, which begins and goes on until `expires_at`, and
    /// forgets those whose time has come.
    pub(crate) fn begin(&self, session: SessionId, expires_at: WallTime) {
        let (mut held, now) = self.held();
        held.over_through = held.over_through.max(Some(now));
        // Asking each tells whoever still holds one that is over.
        held.going
            .retain(|_, going| !going.is_over(now) || now < going.expires_at());
        held.going
            .insert(session, Arc::new(Going::until(expires_at)));
    }

    /// `session`, which goes on until `expires_at` if nothing ends it. None
    /// once it is over: it ended, or its time has come.
    pub(crate) fn of(&self, session: SessionId, expires_at: WallTime) -> Option<Arc<Going>> {
        let (mut held, now) = self.held();
        let going = held.of(session, expires_at, now)?;
        (!going.is_over(now)).then(|| going.clone())
    }

    /// Whether the session of `row` goes on.
    pub(crate) fn goes_on(&self, row: &SessionRow) -> bool {
        self.of(row.id, WallTime(row.expires_at)).is_some()
    }

    /// Has `session`, which would have ended at `expires_at`, go on until
    /// `later` for whoever holds it, by the commit of `tx`, which says so in
    /// its row. One that is over by then stays over, and is kept as such for
    /// as long as its row could still be found.
    pub(crate) fn extend(
        self: &Arc<Self>,
        tx: &WriteTx<'_>,
        session: SessionId,
        expires_at: WallTime,
        later: WallTime,
    ) {
        let sessions = self.clone();
        tx.after_commit(move || {
            let (mut held, now) = sessions.held();
            let kept = held.going.entry(session);
            let going = kept.or_insert_with(|| Arc::new(Going::until(expires_at)));
            going.is_over(now);
            going.extend(later);
        });
    }

    /// Ends `session` for whoever holds it, by the commit of `tx`, which
    /// says so in its row. It would have gone on until `expires_at`.
    fn end(self: &Arc<Self>, tx: &WriteTx<'_>, session: SessionId, expires_at: WallTime) {
        let sessions = self.clone();
        tx.after_commit(move || {
            let (mut held, now) = sessions.held();
            if let Some(going) = held.of(session, expires_at, now) {
                going.over.cancel();
            }
        });
    }
}

/// The sign-ins this home asked for that wait for their answer. An answer
/// is held to the request it answers, and a request is answered once.
#[derive(Default)]
pub(crate) struct Waiting(Mutex<Vec<Request>>);

impl Waiting {
    fn keep(&self, request: Request, now: u64) {
        let mut waiting = lock(&self.0);
        waiting.retain(|request| now < request.expires_at);
        if waiting.len() >= MAX_WAITING {
            waiting.remove(0);
        }
        waiting.push(request);
    }

    /// The request `challenge` answers, which waits no more.
    fn take(&self, challenge: &[u8; CHALLENGE_BYTES], now: u64) -> Option<Request> {
        let mut waiting = lock(&self.0);
        waiting.retain(|request| now < request.expires_at);
        // Every one is compared, so that how long it takes says nothing of
        // which one it was.
        let mut found = None;
        for (at, request) in waiting.iter().enumerate() {
            if eq_ct(challenge, &request.challenge) {
                found = Some(at);
            }
        }
        found.map(|at| waiting.remove(at))
    }
}

/// What an account's key signs to say who it is, here and now.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Challenge {
    /// The document to sign, as the account's pages read it.
    pub request: String,
    pub expires_at: WallTime,
}

/// What the account's pages sent back.
pub struct SignInAnswer {
    /// The signed document, as it came.
    pub signed: String,
    /// Where the browser was: a session is good at one address.
    pub origin: String,
    pub ingress: Ingress,
}

/// What a browser keeps. Only its hash is stored.
pub type SessionToken = Secret<String>;

pub struct NewSession {
    pub token: SessionToken,
    pub expires_at: WallTime,
}

/// Why an account is not read.
enum Unread {
    /// Its directory says it is closed.
    Closed,
    Refused(Refusal),
}

impl From<Refusal> for Unread {
    fn from(why: Refusal) -> Self {
        Self::Refused(why)
    }
}

/// Every entry of `account`'s log from `from`, as its directory has it.
async fn entries(
    directory: &dyn DirectoryTransport,
    account: &str,
    mut from: u64,
) -> Result<Vec<Value>, Unread> {
    let mut all = Vec::new();
    for _ in 0..MAX_PAGES {
        let bytes = match directory.log(account, from).await? {
            Logged::Page(bytes) => bytes,
            Logged::Closed => return Err(Unread::Closed),
        };
        let page = Page::read(&bytes, account, from).ok_or(REFUSED)?;
        all.extend(page.entries);
        if all.len() > MAX_ENTRIES {
            return Err(REFUSED.into());
        }
        match page.next {
            None => return Ok(all),
            Some(next) => from = next,
        }
    }
    Err(REFUSED.into())
}

/// What an entry of an account's log takes from whoever is here by it.
enum Taken {
    /// What this key opened, and the device whose own it is.
    Key(Digest),
    /// Everything: whoever recovers an account begins it anew, whichever
    /// keys they list again.
    All,
}

/// What the entries of `log`, which were verified, take, each by its place.
fn taken(log: &[Value]) -> Result<Vec<(u64, Taken)>, Refusal> {
    let mut taken = Vec::new();
    for entry in log {
        let entry = Entry::read(entry).map_err(|_| REFUSED)?;
        match entry.change {
            Change::RemoveKey { kid } => taken.push((entry.seq, Taken::Key(kid))),
            Change::Recover { .. } => taken.push((entry.seq, Taken::All)),
            Change::Genesis { .. } | Change::AddKey { .. } | Change::AddRecovery { .. } => {}
        }
    }
    Ok(taken)
}

/// The account its log leaves now, and what the entries that were read take.
/// Every entry is verified here. With what the home already `held` of it, the
/// log is read from the entry that was its last and must begin with that very
/// entry: one that is shorter, or that goes another way from there, is
/// refused.
async fn read(
    directory: &dyn DirectoryTransport,
    account: &str,
    held: Option<&State>,
) -> Result<(State, Vec<(u64, Taken)>), Unread> {
    let Some(held) = held else {
        let log = entries(directory, account, 0).await?;
        let state = State::walk(&log, &Curves).map_err(unfollowed)?;
        return if state.identifier.to_string() == account {
            Ok((state, taken(&log)?))
        } else {
            Err(UNFOLLOWED.into())
        };
    };
    let log = entries(directory, account, held.seq).await?;
    let (last, more) = log.split_first().ok_or(UNFOLLOWED)?;
    let last = Entry::read(last).map_err(|_| UNFOLLOWED)?;
    if !eq_ct(last.hash().as_bytes(), held.head.as_bytes()) {
        return Err(UNFOLLOWED.into());
    }
    let state = held.follow(more, &Curves).map_err(unfollowed)?;
    Ok((state, taken(more)?))
}

/// What whoever is of an account reads whose log does not follow.
fn unfollowed(broken: Broken) -> Refusal {
    match broken.why {
        Unfollowed::DeviceSigned => SPOILED,
        Unfollowed::Invalid(Invalid::UnknownKind(_)) => NEWER,
        _ => UNFOLLOWED,
    }
}

/// Keeps what a whole `log` of `person`'s account comes to, as a reading
/// that was asked for at `at` and arrives now, and says how far the home has
/// read after.
#[cfg(feature = "testkit")]
pub(crate) async fn arrives(
    core: &Arc<Core>,
    person: PersonId,
    log: &[String],
    at: WallTime,
) -> Result<u64, Refusal> {
    let entries: Result<Vec<_>, _> = log.iter().map(|it| json::read(it.as_bytes())).collect();
    let entries = entries.map_err(|_| REFUSED)?;
    let state = State::walk(&entries, &Curves).map_err(unfollowed)?;
    let reading = Reading {
        began: core.readings.begin(&state.identifier.to_string()),
        state,
        taken: taken(&entries)?,
        at: at.0,
        answered: true,
        more: true,
    };
    Ok(kept(core, person, reading).await?.state.seq)
}

/// Reads the account of `person` for whoever is at `home`, and keeps what that
/// comes to, as whatever they sign there does.
#[cfg(feature = "testkit")]
pub(crate) async fn reads(
    core: &Arc<Core>,
    person: PersonId,
    account: &str,
    home: &Home,
) -> Result<(), Refusal> {
    let reading = reading(core, account, home).await?;
    kept(core, person, reading).await.map(drop)
}

pub(crate) fn held_of(person: &PersonRow) -> Result<State, Refusal> {
    let unread = || {
        Refusal::from(StoreError::Corrupt {
            statement: "PERSON",
        })
    };
    let value = json::read(person.log.as_bytes()).map_err(|_| unread())?;
    State::read(&value).map_err(|_| unread())
}

/// An account as the home reads it.
pub(crate) struct Reading {
    pub(crate) state: State,
    /// What the entries it was read by take, each by its place in the log.
    taken: Vec<(u64, Taken)>,
    /// When its directory last answered.
    at: u64,
    /// Whether that was for this reading.
    answered: bool,
    /// Whether its log says more than the home had of it.
    more: bool,
    /// What tells whether the account was closed since it began.
    began: Arc<Began>,
}

/// `person`'s account as its directory's log leaves it now, read and
/// written nowhere.
async fn read_now(core: &Core, person: &PersonRow, began: &Arc<Began>) -> Result<Reading, Unread> {
    let (held, at) = (held_of(person)?, core.store.now().0);
    let (state, taken) = read(&*core.directory, &person.account, Some(&held)).await?;
    let more = state.head != held.head;
    Ok(Reading {
        state,
        taken,
        at,
        answered: true,
        more,
        began: began.clone(),
    })
}

/// `person`'s account by its log, as a home reached at `home` goes by it.
///
/// While the directory cannot be read, what the home read within the
/// freshness window stands. Past it, a home at an address others reach
/// believes no key of the account, and one that is reached on its own
/// machine alone goes on with what it has. So it is from a restore on until
/// the directory has answered: what the snapshot knew may be gone since. No
/// home believes a key of an account that was closed.
async fn read_again(
    core: &Core,
    person: &PersonRow,
    home: &Home,
    began: &Arc<Began>,
) -> Result<Reading, Unread> {
    let now = core.store.now().0;
    match read_now(core, person, began).await {
        Err(Unread::Refused(why)) if why.class == Class::Unavailable => {
            let is_reached = !is_this_computer(home.host());
            if person.is_closed() || is_reached && core.freshness.is_over(person, now) {
                return Err(DIRECTORY_UNREAD.into());
            }
            if is_reached && person.unread {
                return Err(UNREAD_SINCE.into());
            }
            Ok(Reading {
                state: held_of(person)?,
                taken: Vec::new(),
                at: person.read_at,
                answered: false,
                more: false,
                began: began.clone(),
            })
        }
        answered => answered,
    }
}

/// The account of `account` at `home`, whoever says they are of it. What
/// its log says that the home had not read is kept at once, whether or not
/// they are, since it may end what a key that is gone had opened, and so is
/// that it was closed. Nothing is kept of an account the home has not met by
/// then, which may be later than this began.
pub(crate) async fn reading(
    core: &Arc<Core>,
    account: &str,
    home: &Home,
) -> Result<Reading, Refusal> {
    // Before the home's own row is read: one from before a closing is of an
    // account that is open.
    let began = core.readings.begin(account);
    let (held, of) = (core.clone(), account.to_owned());
    let known = core
        .store
        .read(move |tx| held.rows(tx).person_of(&of).map_err(Refusal::from));
    let known = known.await?;
    let read = match &known {
        Some(person) => read_again(core, person, home, &began).await,
        None => read(&*core.directory, account, None)
            .await
            .map(|(state, taken)| Reading {
                state,
                taken,
                at: core.store.now().0,
                answered: true,
                more: false,
                began,
            }),
    };
    match (read, known) {
        (Ok(reading), Some(person)) if reading.more => kept(core, person.id, reading).await,
        (Ok(reading), _) => Ok(reading),
        // Whoever was let in meanwhile is met by now.
        (Err(Unread::Closed), _) => {
            closed(core, account).await?;
            Err(ACCOUNT_UNKNOWN)
        }
        (Err(Unread::Refused(why)), _) => Err(why),
    }
}

/// Keeps `reading` as the home's own of `person`'s account, in `tx`, and
/// answers the account as the home has read it from then on. A key the
/// account lists no more signed nobody in and let no device in: every
/// session it opened and every device it let in ends here, with what was
/// opened in it, and so does a device whose own key is gone. A key that was
/// taken away since the home last read ends the same though it is listed
/// again, and an account that was recovered since ends all of it. Whoever was
/// paused goes on once the reading is one that is believed. An account that
/// was closed is opened by no reading that began before.
pub(crate) fn keep(
    core: &Arc<Core>,
    tx: &WriteTx<'_>,
    person: PersonId,
    reading: &Reading,
) -> Result<State, Refusal> {
    let state = &reading.state;
    let rows = core.rows_mut(tx);
    let Some(mut row) = rows.person(person)? else {
        return Ok(state.clone());
    };
    if reading.began.is_outdated() {
        return Err(ACCOUNT_UNKNOWN);
    }
    // A reading that came slower than another is of a log the home has
    // read further by now, and one that is as long and ends elsewhere is of
    // a log that went another way: neither is kept, and what the home has
    // stands.
    let held = held_of(&row)?;
    if state.head != held.head && state.seq <= held.seq {
        return Ok(held);
    }
    // One that came slower and says the same was not the last to be read.
    row.read_at = row.read_at.max(reading.at);
    row.log = json::write(&state.to_json());
    row.unread &= !reading.answered;
    if core.freshness.is_over(&row, tx.now().0) {
        rows.set_person(&row)?;
    } else {
        resume(&rows, row)?;
    }
    // What the home had read of the log by then ended what it was to end.
    let since = || reading.taken.iter().filter(|(seq, _)| *seq > held.seq);
    let is_gone = |kid: &Digest| {
        let takes = |(_, taken): &(u64, Taken)| match taken {
            Taken::Key(key) => key == kid,
            Taken::All => true,
        };
        state.key(kid).is_none() || since().any(takes)
    };
    // It signs for nobody any more, whether or not it had opened anything here.
    if since().next().is_some() || held.keys.iter().any(|key| is_gone(&key.kid())) {
        rows.reduces()?;
    }
    end_sessions_where(core, tx, person, |session| is_gone(&session.signer))?;
    let is_named =
        |kid: &Digest| since().any(|(_, taken)| matches!(taken, Taken::Key(key) if key == kid));
    let is_anew = since().any(|(_, taken)| matches!(taken, Taken::All));
    devices::end_places(&rows, person, is_named, is_anew)?;
    devices::end_where(
        core,
        tx,
        person,
        |device| {
            let signer = device.signer.as_ref();
            devices::key_of(state, &device.kid).is_none()
                || is_gone(&device.kid)
                || signer.is_some_and(is_gone)
        },
        Some(&EndedBy::Key),
    )?;
    Ok(state.clone())
}

/// Ends, in `tx`, what goes on for `person` here, and what they gave and were
/// given: every session and every device of theirs, and whatever they started.
/// What others have of them ends with it: every share they made, and the
/// invitations they gave that nobody has used. So does what others shared with
/// them by name, for good. So does what they said yes to that was not done
/// yet: each call they signed for or allowed once, and each account they are at
/// a provider's page for. Nor is a computer of theirs expected any more.
pub(crate) fn end_all(core: &Arc<Core>, tx: &WriteTx<'_>, person: PersonId) -> Result<(), Refusal> {
    let rows = core.rows_mut(tx);
    end_sessions(core, tx, person)?;
    devices::end_where(core, tx, person, |_| true, None)?;
    rows.drop_invitations_of(person)?;
    shares::revoke_with(core, tx, person)?;
    if let Some(athanor) = rows.athanor_of(person)? {
        shares::revoke_all(core, tx, athanor.id)?;
        deck::lapse_all(&rows, athanor.id)?;
        rows.drop_grants_begun(athanor.id)?;
    }
    // Whatever they opened or started is told once this has committed, and so
    // is whoever holds a socket that an installation of theirs opened, or one
    // to join by an invitation of theirs.
    core.rights.end_person(tx, person);
    if let Some(row) = rows.person(person)? {
        core.link.expects_no_more(tx, &row.account, None);
    }
    core.link.changed(tx);
    Ok(())
}

/// Ends, in `tx`, all that `account`, which its directory says is closed, had
/// opened and given here (`end_all`). What stands for its person waits, until
/// the directory serves the account's log again. Of an account the home has
/// not met there is nothing to end, and as of any no reading that began before
/// opens it.
pub(crate) fn close(core: &Arc<Core>, tx: &WriteTx<'_>, account: &str) -> Result<(), Refusal> {
    core.readings.close(tx, account);
    let rows = core.rows_mut(tx);
    let known = rows.person_of(account)?;
    let Some(mut row) = known.filter(|row| !row.is_closed()) else {
        return Ok(());
    };
    row.close(rows.last_record()?);
    rows.set_person(&row)?;
    end_all(core, tx, row.id)
}

/// The same, in a transaction of its own.
async fn closed(core: &Arc<Core>, account: &str) -> Result<(), Refusal> {
    let (held, account) = (core.clone(), account.to_owned());
    let ended = core
        .store
        .write(Lane::Control, move |tx| close(&held, tx, &account));
    ended.await
}

/// Ends `session` in `tx`. Its row refuses whatever is asked in it from here
/// on, and whoever holds it is told once that has committed.
pub(crate) fn end_session(
    core: &Arc<Core>,
    tx: &WriteTx<'_>,
    mut session: SessionRow,
) -> Result<(), Refusal> {
    let rows = core.rows_mut(tx);
    session.ended = true;
    rows.set_session(&session)?;
    rises_for(&rows, session.person, SESSIONS)?;
    core.sessions
        .end(tx, session.id, WallTime(session.expires_at));
    Ok(())
}

/// Ends every session of `person` that `ends` says, in `tx`.
pub(crate) fn end_sessions_where(
    core: &Arc<Core>,
    tx: &WriteTx<'_>,
    person: PersonId,
    ends: impl Fn(&SessionRow) -> bool,
) -> Result<(), Refusal> {
    for session in core.rows_mut(tx).sessions_of(person)? {
        if ends(&session) {
            end_session(core, tx, session)?;
        }
    }
    Ok(())
}

/// Ends every session of `person`, in `tx`.
pub(crate) fn end_sessions(
    core: &Arc<Core>,
    tx: &WriteTx<'_>,
    person: PersonId,
) -> Result<(), Refusal> {
    end_sessions_where(core, tx, person, |_| true)
}

/// Keeps a reading in a transaction of its own. The home's reading of an
/// account takes nothing on: it replaces the one before it, and ends what a
/// key that is gone had opened. A home whose storage is depleted keeps it
/// too, so that what its person signs to take authority away is still
/// believed there.
async fn kept(core: &Arc<Core>, person: PersonId, reading: Reading) -> Result<Reading, Refusal> {
    let held = core.clone();
    let written = core.store.write(Lane::Control, move |tx| {
        let state = keep(&held, tx, person, &reading)?;
        Ok::<_, Refusal>(Reading { state, ..reading })
    });
    written.await
}

/// What a person is reached by from outside, whatever address they are at
/// themselves: a chat and a webhook. A schedule and a feed act from the home
/// itself.
const FROM_OUTSIDE: [StandingKind; 2] = [StandingKind::Channel, StandingKind::Webhook];

/// Refuses what waits of `person`'s until their account is read again:
/// all of it, or what acts by a standing `via` which they are reached from
/// outside.
pub(crate) fn unpaused(
    rows: &Rows<'_, '_>,
    person: PersonId,
    via: Option<StandingId>,
) -> Result<(), Refusal> {
    let paused = rows.person(person)?.map_or(Paused::No, |row| row.paused);
    let waits = match (paused, via) {
        (Paused::No, _) | (Paused::Reached, None) => false,
        (Paused::All, _) => true,
        (Paused::Reached, Some(standing)) => {
            let row = rows.standing(standing)?;
            row.is_some_and(|row| FROM_OUTSIDE.contains(&row.kind))
        }
    };
    if waits {
        return Err(DIRECTORY_UNREAD.at(Stage::Whose));
    }
    Ok(())
}

/// Whether `why` refuses what waits until its person's account is read again
/// (`unpaused`): nothing of it has failed.
pub fn is_paused(why: &Refusal) -> bool {
    why.reason == DIRECTORY_UNREAD.reason
}

/// How much of `person`'s waits once their account cannot be believed: all
/// of it where a session of theirs that goes on at `now`, or a device, is
/// at an address others reach, and else what they are reached by, if
/// anything: from outside, or by whoever they share with.
fn reached(rows: &Rows<'_, '_>, person: PersonId, now: u64) -> Result<Paused, Refusal> {
    for session in rows.sessions_of(person)? {
        let at = Home::parse(&session.address);
        if now < session.expires_at && at.is_none_or(|home| !is_this_computer(home.host())) {
            return Ok(Paused::All);
        }
    }
    for device in rows.devices_of(person)? {
        if devices::last_at(&device)?.is_some_and(|home| !is_this_computer(home.host())) {
            return Ok(Paused::All);
        }
    }
    let acts =
        |row: &StandingRow| row.state == StandingState::Active && FROM_OUTSIDE.contains(&row.kind);
    let Some(athanor) = rows.athanor_of(person)? else {
        return Ok(Paused::No);
    };
    let is_reached = rows.standings_of(athanor.id)?.iter().any(acts)
        || !rows.live_shares_of(athanor.id)?.is_empty();
    Ok(if is_reached {
        Paused::Reached
    } else {
        Paused::No
    })
}

/// Writes `row`, whose account was just read and is believed: whoever was
/// paused goes on, and what waited of theirs is told so.
pub(crate) fn resume(rows: &RowsMut<'_, '_>, mut row: PersonRow) -> Result<(), Refusal> {
    let was = std::mem::replace(&mut row.paused, Paused::No);
    rows.set_person(&row)?;
    if was != Paused::No
        && let Some(athanor) = rows.athanor_of(row.id)?
    {
        events::person_resumed(rows, athanor.id, row.id, entropy::bytes()?)?;
    }
    Ok(())
}

/// Pauses `person`, whose account was last read too long ago to be believed,
/// where others reach what stands on its keys. Nothing of theirs ends: it is
/// refused until the account is read again. Whoever is on the home's own
/// machine alone goes on, beside whatever of theirs others reach.
async fn pause(core: &Arc<Core>, person: PersonId) -> Result<(), Refusal> {
    let held = core.clone();
    let paused = core.store.write(Lane::Control, move |tx| {
        let (rows, now) = (held.rows_mut(tx), tx.now().0);
        let stale = |row: &PersonRow| row.admitted && held.freshness.is_over(row, now);
        let Some(mut row) = rows.person(person)?.filter(stale) else {
            return Ok(());
        };
        row.paused = row.paused.max(reached(&rows, person, now)?);
        Ok::<_, Refusal>(rows.set_person(&row)?)
    });
    paused.await
}

/// Reads the log of `person`'s account and keeps what it comes to. One that
/// is closed ends, and one that cannot be read or is not believed leaves what
/// the home has.
async fn follow(core: &Arc<Core>, person: &PersonRow) -> Result<(), Refusal> {
    let began = core.readings.begin(&person.account);
    match read_now(core, person, &began).await {
        Ok(reading) => kept(core, person.id, reading).await.map(drop),
        Err(Unread::Closed) => closed(core, &person.account).await,
        Err(_) if core.freshness.is_over(person, core.store.now().0) => {
            pause(core, person.id).await
        }
        Err(_) => Ok(()),
    }
}

/// Reads once the log of every account that something here stands on
/// (`people_here`), one after another and each once, however much that is.
/// Trouble with one keeps none of the others from being read.
pub(crate) async fn follow_all(core: &Arc<Core>) -> Result<(), Refusal> {
    let held = core.clone();
    let here = core.store.read(move |tx| {
        let here = held.rows(tx).people_here(tx.now().0);
        here.map_err(Refusal::from)
    });
    for person in here.await? {
        let followed = follow(core, &person).await;
        if followed == Err(StoreError::NotOwner.into()) {
            return followed;
        }
    }
    Ok(())
}

/// What `work` answers, or none if `token` is cancelled before it has.
async fn unless<T>(token: &Token, work: impl Future<Output = T>) -> Option<T> {
    let (mut work, mut over) = (pin!(work), pin!(token.cancelled()));
    poll_fn(|cx| match over.as_mut().poll(cx) {
        Poll::Ready(()) => Poll::Ready(None),
        Poll::Pending => work.as_mut().poll(cx).map(Some),
    })
    .await
}

/// Follows the accounts' logs when the home starts and every now and then
/// after, for as long as it is open: a key that was taken from an account
/// ends what it had opened here though nobody signs in.
pub(crate) async fn follows(core: Arc<Core>, token: Token) -> Exit {
    let every = Duration::from_millis(core.freshness.poll_ms);
    loop {
        // A home that closes waits for no directory, and one that is no
        // longer this process's has another that reads.
        let followed = unless(&token, follow_all(&core)).await;
        if followed.is_none_or(|it| it == Err(StoreError::NotOwner.into())) {
            return Exit::Done;
        }
        if timeout(every, token.cancelled()).await.is_ok() {
            return Exit::Done;
        }
    }
}

/// What a key of an account signed a request with.
pub(crate) enum Signed {
    /// A passkey, on the account's pages.
    Passkey(PasskeyAnswer),
    Device(DeviceAnswer),
}

impl Signed {
    /// Reads the fragment that carries one.
    pub(crate) fn read(text: &str) -> Result<Self, Refusal> {
        let answer = parse_fragment(text).map_err(|_| REFUSED)?;
        let read = if answer.get("kid").is_some() {
            DeviceAnswer::read(&answer).map(Self::Device)
        } else {
            PasskeyAnswer::read(&answer).map(Self::Passkey)
        };
        read.map_err(|_| REFUSED)
    }
}

/// The key of `person`'s account that signed `request` at `home`. A device that
/// waits here, or that its person removed, signs nothing.
pub(crate) async fn signed_by(
    core: &Arc<Core>,
    person: PersonId,
    home: &Home,
    request: &Request,
    signed: &Signed,
) -> Result<Digest, Refusal> {
    let held = core.clone();
    let row = core
        .store
        .read(move |tx| held.rows(tx).person(person).map_err(Refusal::from));
    let row = row.await?.ok_or(REFUSED)?;
    let reading = reading(core, &row.account, home).await?;
    let state = &reading.state;
    let now = core.store.now().0;
    // An answer that names another account is none of this one's.
    let key = match signed {
        Signed::Passkey(answer) => answer.verify(request, state, home, now, &Curves),
        Signed::Device(answer) => answer.verify(request, state, home, now, &Curves),
    };
    let signer = key.map(|key| key.kid()).map_err(|_| REFUSED)?;
    // Whoever signed is the account's own: the reading that showed it is
    // the home's from now.
    let held = core.clone();
    let believed = core.store.write(Lane::Control, move |tx| {
        keep(&held, tx, person, &reading)?;
        let device = held.rows(tx).device(&signer)?;
        Ok::<_, Refusal>(device.is_none_or(|row| row.state == DeviceState::Admitted))
    });
    if believed.await? {
        Ok(signer)
    } else {
        Err(REFUSED)
    }
}

/// A token drawn for whoever is to hold it: what they are told once, and
/// the hash the home keeps of it and finds them by.
pub(crate) struct Drawn {
    pub(crate) said: String,
    pub(crate) hash: Digest,
}

/// Draws a token of 256 random bits.
pub(crate) fn draw() -> Result<Drawn, Refusal> {
    let mut drawn = entropy::bytes::<32>()?;
    let said = b64::encode_url(&drawn);
    drawn.fill(0);
    Ok(Drawn {
        hash: Digest::of(said.as_bytes()),
        said,
    })
}

pub struct People {
    core: Arc<Core>,
    client: Client,
    /// The installation whoever asks came through the link by.
    peer: Option<PeerKey>,
}

/// An account that showed itself to be who it says, at the door.
pub(crate) struct Arrival {
    pub(crate) account: String,
    pub(crate) reading: Reading,
    /// The key of the account that signed for it.
    pub(crate) signer: Digest,
    /// The hash of the invitation's code whoever comes brought.
    pub(crate) invitation: Option<Digest>,
    /// The digest of the setup token they brought.
    pub(crate) setup: Option<Digest>,
    /// The installation their browser came through the link by.
    pub(crate) peer: Option<PeerKey>,
    /// Drawn for a person and an athanor, if the account is new here.
    pub(crate) ids: [[u8; 10]; 2],
}

/// What a sign-in that was believed makes.
struct Admission {
    arrival: Arrival,
    address: String,
    ingress: Ingress,
    token: Digest,
    /// Drawn for the session.
    id: [u8; 10],
}

/// Makes `person` their athanor, and owes whoever puts something in every
/// one of them the record of it.
pub(crate) fn make_athanor(
    rows: &RowsMut<'_, '_>,
    person: PersonId,
    now: u64,
    drawn: [u8; 10],
) -> Result<(), Refusal> {
    let made = AthanorRow {
        id: AthanorId::mint(now, drawn),
        person,
        name: ATHANOR.to_owned(),
        state: AthanorState::Live,
        rev: 1,
        archived_at: None,
    };
    rows.add_athanor(&made)?;
    let record = OutboxRecord {
        kind: ATHANOR_MADE,
        source_id: made.id.to_string(),
        source_revision: Revision(made.rev),
        payload: serde_json::to_value(AthanorMade { person }).map_err(|_| StoreError::Internal)?,
    };
    Ok(rows.emit(made.id, record)?)
}

/// Everyone the home knows, in the order of their accounts.
pub(crate) fn everyone(rows: &Rows<'_, '_>) -> Kept<Vec<PersonRow>> {
    let mut known: Vec<PersonRow> = Vec::new();
    loop {
        let after = known.last().map_or("", |person| person.account.as_str());
        let page = rows.people_after(after)?;
        if page.is_empty() {
            return Ok(known);
        }
        known.extend(page);
    }
}

/// What `person`, whom the home lets in no more, is told of that, whichever
/// way they come: with what became of what they kept, and, where they `brought`
/// an invitation, that it is no way back and what is.
pub(crate) fn removed(rows: &Rows<'_, '_>, person: &PersonRow, brought: bool) -> Kept<Refusal> {
    let athanor = rows.athanor_of(person.id)?;
    let why = match athanor.map(|it| it.state) {
        Some(AthanorState::Live | AthanorState::Archived) => REMOVED,
        Some(AthanorState::Purging) => REMOVED_AND_ERASING,
        None => REMOVED_AND_ERASED,
    };
    Ok(if brought {
        Refusal {
            message: format!("{} {NO_WAY_BACK}", why.message).into(),
            ..why
        }
    } else {
        why
    })
}

impl Arrival {
    /// Lets the account in, if this home admits it: who it is of, and
    /// whether they begin here with this. Whoever brings the home's setup
    /// token administers it from then on, and the token is spent: someone
    /// new, or someone the home lets in already. A home makes its first
    /// person by that token alone, whichever way they come: one that was
    /// given none lets nobody in. After that an account comes in by the
    /// door: a rule that allows it, or an invitation nobody has used, which
    /// is used up here. A rule that denies it lets it in by none of these.
    /// Whoever begins here is made their athanor in the same commit. A device
    /// that waits for someone the home knows opens nothing meanwhile: the token
    /// it brought is unspent, and good wherever they bring it next. Nor does
    /// anybody begin again by one whose things here were erased: which devices
    /// they had removed went with the rest.
    pub(crate) fn lets_in(
        mut self,
        core: &Arc<Core>,
        tx: &WriteTx<'_>,
    ) -> Result<(PersonId, bool), Refusal> {
        // Of an account the home has not met no row says that it was closed.
        if self.reading.began.is_outdated() {
            return Err(ACCOUNT_UNKNOWN);
        }
        let (rows, now) = (core.rows_mut(tx), tx.now().0);
        let [person, athanor] = self.ids;
        let known = rows.person_of(&self.account)?;
        let waits = match &known {
            Some(row) => {
                devices::key_of(&self.reading.state, &self.signer).is_some()
                    && !devices::stands(&rows, self.signer, row.id)?
            }
            None => false,
        };
        if waits {
            self.setup = None;
        }
        if let Some(brought) = &self.setup {
            self.opens(&rows, brought, now)?;
        }
        let (id, begins) = match known {
            Some(row) if !row.admitted => {
                return Err(removed(&rows, &row, self.invitation.is_some())?);
            }
            Some(row) => {
                // Whoever signed is believed by what the home has read of
                // the account by now, which may be more than they signed
                // against.
                let stands = keep(core, tx, row.id, &self.reading)?;
                if stands.key(&self.signer).is_none() {
                    return Err(REFUSED);
                }
                // What they kept here before was erased: they begin again.
                let begins = !waits && rows.athanor_of(row.id)?.is_none();
                if begins {
                    make_athanor(&rows, row.id, now, athanor)?;
                }
                (row.id, begins)
            }
            None => {
                let mut invited_by = None;
                let first = rows.people()? == 0;
                if first && self.setup.is_none() {
                    return Err(NOT_SET_UP);
                }
                if !first {
                    // Someone new takes room that a depleted home has none
                    // of: it lets in whom it knows, and nobody besides.
                    if core.store.reserve() == ReserveState::Depleted {
                        return Err(StoreError::Depleted.into());
                    }
                    if self.setup.is_none() {
                        invited_by = self.comes_in(&rows, now)?;
                    }
                }
                let row = PersonRow {
                    id: PersonId::mint(now, person),
                    account: self.account.clone(),
                    administrator: first,
                    admitted: true,
                    rev: 1,
                    log: json::write(&self.reading.state.to_json()),
                    read_at: self.reading.at,
                    paused: Paused::No,
                    closed_after: None,
                    unread: false,
                };
                rows.add_person(&row)?;
                if let Some(by) = invited_by {
                    rows.invited(row.id, by)?;
                }
                make_athanor(&rows, row.id, now, athanor)?;
                // The home is set up, or an invitation is used up: whoever
                // reached it as a stranger may reach it no more.
                core.link.changed(tx);
                (row.id, true)
            }
        };
        if self.setup.is_some() {
            self.administers(core, tx, id)?;
        }
        if let Some(peer) = self.peer.filter(|_| begins || self.setup.is_some()) {
            link::came_through(core, tx, &peer, id, None)?;
        }
        names::arrives(core, tx, id)?;
        Ok((id, begins))
    }

    /// Spends the home's setup token, if `brought` is it and nobody has
    /// spent it. An account a rule keeps out opens nothing by it.
    fn opens(&self, rows: &RowsMut<'_, '_>, brought: &Digest, now: u64) -> Result<(), Refusal> {
        let held = rows.setup()?.filter(|row| row.spent_at.is_none());
        let mut held = held.ok_or(SETUP_CLOSED)?;
        if !eq_ct(held.token.as_bytes(), brought.as_bytes()) {
            return Err(SETUP_CLOSED);
        }
        if matches!(
            rows.door(&self.account)?.map(|row| row.door),
            Some(Door::Deny)
        ) {
            let known = rows.person_of(&self.account)?;
            let out = known.filter(|row| !row.admitted);
            return Err(match out {
                Some(row) => removed(rows, &row, false)?,
                None => NOT_ADMITTED,
            });
        }
        held.spent_at = Some(now);
        Ok(rows.put_setup(&held)?)
    }

    /// Makes `person`, who brought the setup token, an administrator, and
    /// has the door let their account in from now on. Whatever was
    /// provisional on the link ends with the commit.
    fn administers(
        &self,
        core: &Arc<Core>,
        tx: &WriteTx<'_>,
        person: PersonId,
    ) -> Result<(), Refusal> {
        let (rows, now) = (core.rows_mut(tx), tx.now().0);
        let row = rows.person(person)?.filter(|row| !row.administrator);
        if let Some(mut row) = row {
            row.administrator = true;
            rows.set_person(&row)?;
        }
        rows.put_door(&DoorRow {
            id: self.account.clone(),
            door: Door::Allow,
            by: person,
            at: now,
        })?;
        core.link.changed(tx);
        Ok(())
    }

    /// Whether the door lets in an account the home has not met. An
    /// invitation is good once: whoever comes in by it uses it up. One that
    /// is unknown, used, past its time or of someone who administers the
    /// home no more is refused as an account nobody let in is, and nothing
    /// says which. Answers who invited them, where they come by an
    /// invitation.
    fn comes_in(&self, rows: &RowsMut<'_, '_>, now: u64) -> Result<Option<PersonId>, Refusal> {
        match rows.door(&self.account)?.map(|row| row.door) {
            Some(Door::Deny) => return Err(NOT_ADMITTED),
            Some(Door::Allow) => return Ok(None),
            Some(Door::Invitation { .. }) | None => {}
        }
        let brought = self.invitation.ok_or(NOT_ADMITTED)?;
        let invited = rows.door_by(&brought)?.ok_or(NOT_ADMITTED)?;
        let by = rows.person(invited.by)?;
        if !by.is_some_and(|row| row.administers()) {
            return Err(NOT_ADMITTED);
        }
        match &invited.door {
            Door::Invitation {
                token, expires_at, ..
            } if eq_ct(token.as_bytes(), brought.as_bytes()) && now < *expires_at => {
                rows.drop_door(&invited.id)?;
                Ok(Some(invited.by))
            }
            Door::Invitation { .. } | Door::Allow | Door::Deny => Err(NOT_ADMITTED),
        }
    }
}

impl Admission {
    /// Lets the account in, and opens its session.
    fn open(self, core: &Arc<Core>, tx: &WriteTx<'_>) -> Result<SessionRow, Refusal> {
        let signer = self.arrival.signer;
        let (person, _) = self.arrival.lets_in(core, tx)?;
        let now = tx.now().0;
        let row = SessionRow {
            id: SessionId::mint(now, self.id),
            token: self.token,
            person,
            address: self.address,
            signer,
            ingress: self.ingress,
            device: None,
            opened_at: now,
            expires_at: now + SESSION_MS,
            ended: false,
        };
        let rows = core.rows_mut(tx);
        rows.add_session(&row)?;
        rises_for(&rows, person, SESSIONS)?;
        Ok(row)
    }
}

/// What whoever signs in brought to be let in by, as its digest.
enum Brought {
    Nothing,
    Invitation(Digest),
    Setup(Digest),
}

/// What this home asks of whoever is to sign in at `origin`.
pub(crate) fn sign_in_at(core: &Core, origin: &str) -> Result<Request, Refusal> {
    let return_to = Address::parse(&format!("{origin}{RETURN_PATH}"));
    Ok(Request {
        audience: Home::parse(origin).ok_or(NOT_AN_ADDRESS)?,
        challenge: entropy::bytes()?,
        expires_at: core.store.now().0 + LIFETIME_MS,
        return_to: Some(return_to.ok_or(NOT_AN_ADDRESS)?),
        purpose: Purpose::SignIn,
    })
}

impl People {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        let (client, peer) = (Client::default(), None);
        Self { core, client, peer }
    }

    /// The same for whoever reaches the home from `client`: their tries at
    /// signing in are counted by it.
    pub fn at(self, client: Client) -> Self {
        Self { client, ..self }
    }

    /// The same for whoever came through the link by the installation
    /// `peer`: one that sets the home up or begins here by it is listed as
    /// theirs.
    pub fn through(self, peer: PeerKey) -> Self {
        let peer = Some(peer);
        Self { peer, ..self }
    }

    /// Asks whoever is at `origin` to sign in. The request is kept here
    /// until it is answered or its time is up.
    pub async fn challenge(&self, origin: &str) -> Result<Challenge, Refusal> {
        let asks = Tried::from(self.client, Kind::Challenge);
        self.core.count(&[asks])?;
        let request = sign_in_at(&self.core, origin)?;
        let challenge = Challenge {
            request: fragment(&request.to_json()),
            expires_at: WallTime(request.expires_at),
        };
        let now = self.core.store.now().0;
        self.core.waiting.keep(request, now);
        Ok(challenge)
    }

    /// Opens a session for the account that signed, if this home admits it.
    /// A person's first makes their athanor.
    pub async fn sign_in(&self, answer: SignInAnswer) -> Result<NewSession, Refusal> {
        self.admit(answer, Brought::Nothing).await
    }

    /// The same for whoever opens the home's setup token, which is good
    /// once: the account that signed administers the home from then on,
    /// whether it is new here or the home lets it in already. Someone the
    /// home lets in no more stays out.
    pub async fn setup(
        &self,
        answer: SignInAnswer,
        token: &Secret<String>,
    ) -> Result<NewSession, Refusal> {
        let brought = setup_known_by(token).ok_or(SETUP_CLOSED)?;
        self.admit(answer, Brought::Setup(brought)).await
    }

    /// The same for whoever was invited: the account that signed comes in
    /// by `invitation`, the code an administrator was given for them, which
    /// is good once and until its time.
    pub async fn join(
        &self,
        answer: SignInAnswer,
        invitation: &Secret<String>,
    ) -> Result<NewSession, Refusal> {
        let brought = Digest::of(invitation.expose_secret().as_bytes());
        self.admit(answer, Brought::Invitation(brought)).await
    }

    async fn admit(&self, answer: SignInAnswer, brought: Brought) -> Result<NewSession, Refusal> {
        let core = &self.core;
        let (invitation, setup, kind) = match brought {
            Brought::Nothing => (None, None, None),
            Brought::Invitation(code) => (Some(code), None, Some(Kind::Invitation)),
            Brought::Setup(token) => (None, Some(token), Some(Kind::Setup)),
        };
        let tries = [Some(Kind::SignIn), kind].into_iter().flatten();
        let tries = tries.map(|kind| Tried::from(self.client, kind));
        core.count(&Vec::from_iter(tries))?;
        let home = Home::parse(&answer.origin).ok_or(REFUSED)?;
        let signed = parse_fragment(&answer.signed).map_err(|_| REFUSED)?;
        let given = PasskeyAnswer::read(&signed).map_err(|_| REFUSED)?;
        let now = core.store.now().0;
        let request = core.waiting.take(&given.challenge, now).ok_or(REFUSED)?;
        let identifier = given.identifier.to_string();
        // What is read of an account the home has not met is kept by the
        // commit that opens its session, once its key has signed.
        let reading = reading(core, &identifier, &home).await?;
        let signer = given
            .verify(&request, &reading.state, &home, now, &Curves)
            .map_err(|_| REFUSED)?
            .kid();
        // Whether the home lets it in is looked at after.
        core.count(&[Tried::account(&identifier)])?;
        let Drawn { said, hash } = draw()?;
        let admission = Admission {
            arrival: Arrival {
                account: identifier,
                reading,
                signer,
                invitation,
                setup,
                peer: self.peer,
                ids: [entropy::bytes()?, entropy::bytes()?],
            },
            address: answer.origin,
            ingress: answer.ingress,
            token: hash,
            id: entropy::bytes()?,
        };
        // A home whose storage is depleted still lets in whoever it knows:
        // its administrator signs in there to take away what fills it.
        let held = core.clone();
        let opened = core
            .store
            .write(Lane::Control, move |tx| admission.open(&held, tx));
        let session = opened.await?;
        core.sessions
            .begin(session.id, WallTime(session.expires_at));
        Ok(NewSession {
            token: Secret::new(said),
            expires_at: WallTime(session.expires_at),
        })
    }

    /// The person a session is of, at the address it was opened at, with the
    /// session itself: its id, when it ends and what is cancelled when it
    /// ends before that.
    pub async fn session(
        &self,
        token: &SessionToken,
        origin: &str,
        ingress: Ingress,
    ) -> Result<PersonCaller, Refusal> {
        let given = known_by(token);
        let (core, origin) = (self.core.clone(), origin.to_owned());
        let found = self.core.store.read(move |tx| {
            let rows = core.rows(tx);
            let row = rows.session_by(&given)?.filter(|row| {
                eq_ct(row.token.as_bytes(), given.as_bytes()) && !row.ended && row.address == origin
            });
            let row = row.ok_or(NOBODY)?;
            whose(&rows, row.person, None).map_err(|_| NOBODY)?;
            Ok::<_, Refusal>(row)
        });
        let row = found.await?;
        let going = self.core.sessions.of(row.id, WallTime(row.expires_at));
        Ok(PersonCaller {
            person: row.person,
            ingress,
            session: Some(Session {
                id: row.id,
                going: going.ok_or(NOBODY)?,
            }),
            device: None,
        })
    }

    /// Ends the session `token` is of. What was admitted in it enters no
    /// transaction afterwards, and what it reads ends. A token that is no
    /// session's ends nothing.
    pub async fn sign_out(&self, token: &SessionToken, origin: &str) -> Result<(), Refusal> {
        let given = known_by(token);
        let (core, origin) = (self.core.clone(), origin.to_owned());
        let ended = self.core.store.write(Lane::Control, move |tx| {
            let rows = core.rows_mut(tx);
            let row = rows.session_by(&given)?.filter(|row| {
                eq_ct(row.token.as_bytes(), given.as_bytes()) && row.address == origin
            });
            match row {
                Some(row) => end_session(&core, tx, row),
                None => Ok(()),
            }
        });
        ended.await
    }
}

/// How much each person may store, from the home's settings: the same for
/// everyone, and no ceiling where the home sets none. What the home holds of
/// everyone's is held to its disk by the store itself, as it charges.
pub(crate) struct StorageQuota {
    pub(crate) cap: Arc<SecurityCap>,
}

impl Quota for StorageQuota {
    fn ceiling(&self, _payer: AthanorId) -> BoxFuture<'_, Result<StorageCeiling, Refusal>> {
        let cap = self.cap.clone();
        let ceiling = StorageCeiling::in_transaction(move |tx| {
            let caps = Settings::of(&Rows::of(tx.security(&cap)))?.caps;
            Ok(caps
                .athanor_bytes
                .map_or(CapacityCeiling::Unlimited, CapacityCeiling::At))
        });
        Box::pin(async { Ok(ceiling) })
    }
}

#[cfg(test)]
mod tests {
    use arca::testkit::{Clock, EPOCH, clock, opening};

    use super::*;

    /// Ends `session` in a transaction that stays, or in one that does not.
    async fn ends(sessions: &Arc<Sessions>, session: SessionId, at: WallTime, stays: bool) {
        let ending = sessions.clone();
        let ended = sessions.clock.write(Lane::Control, move |tx| {
            ending.end(tx, session, at);
            if stays { Ok(()) } else { Err(NOBODY) }
        });
        assert_eq!(ended.await.is_ok(), stays);
    }

    /// A home's sessions, on a clock of their own.
    fn sessions() -> (Clock, Arc<Sessions>) {
        let clock = clock();
        let sessions = Sessions::new(opening(&clock).store);
        (clock, Arc::new(sessions))
    }

    fn ids<const N: usize>() -> [SessionId; N] {
        std::array::from_fn(|n| SessionId::mint(1, [n as u8; 10]))
    }

    /// So long after a test's clock starts.
    const fn after(ms: u64) -> WallTime {
        WallTime(EPOCH.0 + ms)
    }

    #[tokio::test]
    async fn a_session_that_ended_is_over_for_whoever_asks_for_it_after() {
        let (clock, sessions) = sessions();
        let [held, unheld, other, next, last] = ids();
        let (soon, later) = (after(10), after(20));
        let before = sessions.of(held, soon).unwrap();
        let others = sessions.of(other, later).unwrap();

        // A change that came to nothing ended neither.
        for session in [held, unheld] {
            ends(&sessions, session, soon, false).await;
            assert!(sessions.of(session, soon).is_some());
        }
        assert!(!before.revoked.is_cancelled());
        for session in [held, unheld] {
            ends(&sessions, session, soon, true).await;
            assert!(sessions.of(session, soon).is_none());
        }
        assert!(before.revoked.is_cancelled());

        // It is kept for as long as it could have been found, and no longer.
        let kept = || {
            lock(&sessions.held)
                .going
                .keys()
                .copied()
                .collect::<Vec<_>>()
        };
        clock.advance_ms(9);
        sessions.begin(next, later);
        assert!(sessions.of(held, soon).is_none());
        assert_eq!(kept(), [held, unheld, other, next]);
        clock.advance_ms(1);
        sessions.begin(last, later);
        assert_eq!(kept(), [other, next, last]);
        assert!(!others.revoked.is_cancelled());
    }

    #[tokio::test]
    async fn nothing_is_kept_of_a_session_whose_time_has_come() {
        let (clock, sessions) = sessions();
        let [looked_up, signed_out] = ids();
        clock.advance_ms(10);
        assert!(sessions.of(looked_up, after(10)).is_none());
        ends(&sessions, signed_out, after(10), true).await;
        assert!(sessions.of(signed_out, after(10)).is_none());
        assert!(lock(&sessions.held).going.is_empty());
    }

    #[tokio::test]
    async fn a_session_found_past_its_time_stays_over_when_the_clock_is_set_back() {
        // Nobody signs in meanwhile, so nothing is forgotten.
        let (clock, sessions) = sessions();
        let [asked_for, asked, unkept, unseen] = ids();
        let [first, second, other] =
            [asked_for, asked, unseen].map(|it| sessions.of(it, after(10)).unwrap());
        clock.advance_ms(20);
        assert!(sessions.of(asked_for, after(10)).is_none());
        assert!(second.is_over(clock.now()));
        assert!(sessions.of(unkept, after(10)).is_none());
        clock.set_back_ms(20);

        for session in [asked_for, asked, unkept] {
            assert!(sessions.of(session, after(10)).is_none());
        }
        for held in [first, second] {
            assert!(held.is_over(clock.now()) && held.revoked.is_cancelled());
        }
        // One nobody looked at goes on, and so does one that would have
        // gone on after those that were found over.
        assert!(!other.is_over(clock.now()));
        assert!(sessions.of(unseen, after(10)).is_some());
        let [.., longer] = ids::<5>();
        assert!(sessions.of(longer, after(15)).is_some());
    }

    /// Has `session` go on in a transaction that stays, or in one that does
    /// not.
    async fn extends(
        sessions: &Arc<Sessions>,
        session: SessionId,
        (at, later): (WallTime, WallTime),
        stays: bool,
    ) {
        let going = sessions.clone();
        let extended = sessions.clock.write(Lane::Control, move |tx| {
            going.extend(tx, session, at, later);
            if stays { Ok(()) } else { Err(NOBODY) }
        });
        assert_eq!(extended.await.is_ok(), stays);
    }

    #[tokio::test]
    async fn a_session_goes_on_for_whoever_holds_it_and_one_that_is_over_does_not() {
        let (clock, sessions) = sessions();
        let [held, unheld, ended, lapsed, forgotten, last] = ids();
        let (soon, later) = (after(10), after(30));
        let going = sessions.of(held, soon).unwrap();
        // One that did not commit moved nothing.
        extends(&sessions, held, (soon, later), false).await;
        assert_eq!(going.expires_at(), soon);
        for session in [held, unheld] {
            extends(&sessions, session, (soon, later), true).await;
        }
        ends(&sessions, ended, soon, true).await;
        extends(&sessions, ended, (soon, later), true).await;
        clock.advance_ms(10);
        sessions.begin(last, after(40));
        for session in [lapsed, forgotten] {
            extends(&sessions, session, (soon, later), true).await;
        }
        assert_eq!(
            (going.expires_at(), going.is_over(clock.now())),
            (later, false)
        );
        for session in [held, unheld] {
            assert!(sessions.of(session, later).is_some());
        }
        // The rows of these say that they go on, which nobody is handed.
        for session in [ended, lapsed, forgotten] {
            assert!(sessions.of(session, later).is_none());
        }
        clock.advance_ms(20);
        assert!(going.is_over(clock.now()) && going.revoked.is_cancelled());
    }

    #[tokio::test]
    async fn a_session_that_was_forgotten_stays_over_when_the_clock_is_set_back() {
        let (clock, sessions) = sessions();
        let [ended, lapsed, later, new] = ids();
        let held = sessions.of(lapsed, after(10)).unwrap();
        ends(&sessions, ended, after(10), true).await;
        clock.advance_ms(10);
        sessions.begin(later, after(30));
        clock.set_back_ms(10);

        // Whoever read their rows before is handed neither, and whoever had
        // one was told.
        for session in [ended, lapsed] {
            assert!(sessions.of(session, after(10)).is_none());
        }
        assert!(held.revoked.is_cancelled());
        ends(&sessions, lapsed, after(10), true).await;
        assert_eq!(lock(&sessions.held).going.len(), 1);
        // One that begins now goes on until its own time all the same.
        sessions.begin(new, after(10));
        assert!(sessions.of(new, after(10)).is_some());
        clock.advance_ms(10);
        assert!(sessions.of(new, after(10)).is_none());
        assert!(sessions.of(later, after(30)).is_some());
    }
}
