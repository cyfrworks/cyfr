// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A person's devices: how each is let in, signs in for them, opens a
//! session, and is let in no more.
//!
//! A device says hello over its own channel and proves its key by signing what the
//! home asks it. That says which device it is and not whose: nothing is written
//! for it, and no account is read. A passkey says whose it is, there (`letting`),
//! and the home remembers it from then on, by its key. One that is let in has a
//! certificate, and proves its key on every connection. What it may do ends in the
//! commit that ends the device.

use std::collections::HashSet;
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError};
use std::time::Duration;

use arca::{Lane, Store, WallTime, WriteTx};
use ed25519_dalek::SigningKey;
use prima::confirm::{Detail, Record};
use prima::device::came::Came;
use prima::device::cert::{Certificate, Held, Terms};
use prima::device::hello;
use prima::device::proof::{Binding, Challenge, NONCE_BYTES, Proof, Purpose};
use prima::device::unlock::{SESSION_LIFETIME_MS, TICKET_BYTES, Ticket, Unredeemed};
use prima::device::wire::{Admission, Hello, Standing, is_name};
use prima::device::{Id, shown_code};
use prima::digest::Digest;
use prima::identity::grammar::Home;
use prima::identity::sign_in::{DeviceAnswer, Request};
use prima::json;
use prima::link::PeerKey;
use prima::secret::Secret;
use prima::task::Token;
use prima::{
    AthanorId, Class, Ingress, OpDecl, Operation, PersonId, Reason, Refusal, SessionId, Stage,
};
use tokio::sync::watch;
use tokio::time::timeout;

use crate::called::quoted;
use crate::cards::{Also, Arguments};
use crate::deck;
use crate::gate::{Ends, Found, Going, PersonCaller};
use crate::handlers::{At, elsewhere};
use crate::letting::tells_no_more;
use crate::link::{self, Link};
use crate::live::whose;
use crate::ops::PairingRemove;
use crate::people::{
    Brought, Curves, Drawn, NOT_SET_UP, NewSession, Reading, SESSIONS, Signs, draw, end_session,
    end_sessions_where, goes_on, held_of, keep, reading, sign_in_at, ticket_known_by,
};
use crate::rates::{Client, Counted, Kind, Tried};
use crate::rows::{DeviceRow, DeviceState, Kept, PersonRow, SessionRow, Through};
use crate::shared_threads::rises_for;
use crate::tables::{Rows, RowsMut};
use crate::{Admitted, Core, entropy};

/// How long a certificate is good for.
const CERTIFICATE_MS: u64 = 60 * 60 * 1_000;
/// How far the home's clock may be behind a certificate's beginning.
const TOLERANCE_MS: u64 = 60_000;
/// What the name a home has for a device begins with. The rest is the id of
/// the device's key.
const CLIENT: &str = "pcl_";

/// Every reason a device is not let in over its channel, said alike: the
/// home does not know it, it was removed, it is someone else's, or it did not
/// prove its key.
pub(crate) const NOT_LET_IN: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("device_not_let_in"),
    "This device isn't let in to this CYFR.",
);
/// What a device that is not let in shows whoever is at it: why it is not, as the
/// home knows its key, and what lets it in. Whose it is or was is not said, nor what
/// it ended by.
const NEW_HERE: &str =
    "This device is new here. Confirm with your passkey, on this device, to let it in.";
const NO_LONGER: &str = "This device is no longer let in here. Confirm with your passkey, on \
                         this device, to let it back in.";
/// The same of one that a restore put out.
const RESTORED: &str = "This CYFR was restored. Confirm with your passkey, on this device, to \
                        let it back in.";
/// The same of one that is let in, where it brings the home's setup token.
const SETS_UP: &str = "Confirm with your passkey, on this device, to use this setup link.";
/// The detail of a card that has the code of its device.
pub(crate) const CODE: &str = "compared_as";
/// The label of what a device calls itself, where its person let it in by another name.
pub(crate) const NOW_CALLED: &str = "Now called";
/// Said to a device that calls itself what its person could not be shown,
/// wherever it stands with the home. What the home calls it stays.
const NOT_A_NAME: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("device_name_not_shown"),
    "This device's name is empty, too long or has characters that can't be shown. Rename it and \
     try again.",
);
/// Said to a device that proved its key and is let in: it asks for another
/// certificate (`Devices::renew`), and nothing else of it is wrong.
const RENEW: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("certificate_not_good"),
    "This device has to renew its certificate.",
);
/// The same reasons as a person is told them of a device they name.
pub(crate) const NO_DEVICE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("device_not_found"),
    "You have no such device.",
);
const NOT_UNLOCKED: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("ticket_refused"),
    "That didn't unlock CYFR here. Unlock it on your device again.",
);
const UNPROVEN: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("proof_refused"),
    "Your device couldn't prove who it is. Try again.",
);
const NO_DEVICE_CALLS: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("not_a_device"),
    "Only one of your devices can do this.",
);
/// Something of the home's own that no document can say.
const UNWRITABLE: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("device_document_unwritable"),
    prima::FAULT,
);

fn lock<T>(held: &Mutex<T>) -> MutexGuard<'_, T> {
    held.lock().unwrap_or_else(PoisonError::into_inner)
}

/// What the home calls the device of the key `kid`.
fn client_of(kid: &Digest) -> Result<Id, Refusal> {
    Id::parse(&format!("{CLIENT}{}", kid.hex())).ok_or(UNWRITABLE)
}

/// The key of the device the home calls `client`.
fn kid_of(client: &Id) -> Option<Digest> {
    let hex = client.as_str().strip_prefix(CLIENT)?;
    Digest::parse(&format!("sha256:{hex}")).ok()
}

/// The key this opening of the home signs its certificates with. It is drawn
/// when the first is signed and kept nowhere else: no copy of the home's
/// rows says one, and after the home has opened again a device renews its
/// certificate by the key it has.
#[derive(Default)]
pub(crate) struct Installation(OnceLock<SigningKey>);

impl Installation {
    fn key(&self) -> Result<&SigningKey, Refusal> {
        if let Some(key) = self.0.get() {
            return Ok(key);
        }
        let mut drawn = entropy::bytes()?;
        let key = SigningKey::from_bytes(&drawn);
        drawn.fill(0);
        Ok(self.0.get_or_init(|| key))
    }
}

/// One connection of a device that proved its key under its certificate. It
/// is no right by itself: whoever holds one ends what they do for it when it
/// ends.
#[derive(Clone)]
pub struct Connection {
    pub(crate) kid: Digest,
    key: [u8; 32],
    /// Where the device reached the home.
    home: Home,
    /// The number of the connection, as it began (`Asking::nth`).
    nth: u64,
    pub(crate) going: Arc<Going>,
}

impl Connection {
    /// The `nth` connection of a device, whose key is `key`, at `home`, which ends by
    /// itself at `until`.
    pub(crate) fn of(key: [u8; 32], (home, nth): (Home, u64), until: WallTime) -> Self {
        Self {
            kid: Digest::of(&key),
            key,
            home,
            nth,
            going: Arc::new(Going::until(until)),
        }
    }

    /// When it ends by itself: with the certificate it stands under.
    pub fn expires_at(&self) -> WallTime {
        self.going.expires_at()
    }

    /// Cancelled once the device is let in no more, or its channel closed.
    pub fn revoked(&self) -> &Token {
        &self.going.revoked
    }

    /// When it is over, by the time of the home whose rows `clock` has.
    pub fn ends(&self, clock: &Store) -> Ends {
        Ends::of(&self.going, clock)
    }

    /// Where the device reached the home: what it signs is signed there.
    pub(crate) fn home(&self) -> &Home {
        &self.home
    }

    fn binding(&self, athanor: AthanorId) -> Result<Binding, Refusal> {
        binding(&self.home, athanor, &self.kid, self.key)
    }

    /// Whether `session` is one this device unlocked where it is now.
    fn unlocked(&self, session: &SessionRow) -> bool {
        session.device == Some(self.kid) && session.address == self.home.as_str()
    }
}

fn binding(
    home: &Home,
    athanor: AthanorId,
    kid: &Digest,
    key: [u8; 32],
) -> Result<Binding, Refusal> {
    Ok(Binding {
        home: home.clone(),
        athanor: Id::parse(&athanor.to_string()).ok_or(UNWRITABLE)?,
        client_id: client_of(kid)?,
        device_key: key,
    })
}

/// How long the devices that are connected have to say that they have what they
/// were just told: one may be asleep behind a slow network, and one that was
/// switched off looks connected until a ping of its home's goes unanswered.
pub const ANSWERS_WITHIN: Duration = Duration::from_secs(5);

/// The connections that go on, for whoever ends a device to end them, and what
/// was said by them.
#[derive(Default)]
pub(crate) struct Connections {
    held: Mutex<Vec<Connection>>,
    ways: watch::Sender<Receipts>,
}

/// Which devices say that they have the ways the home tells of now (`ways`). What
/// one says of any others counts for nothing, however late or early it comes.
#[derive(Default)]
struct Receipts {
    /// The time that names those ways. None while this opening told of none.
    of: Option<u64>,
    by: HashSet<Digest>,
}

impl Connections {
    /// Keeps `connection` until its certificate's end, by the commit of the
    /// `tx` that let the device in: a later one that ends the device finds
    /// it.
    pub(crate) fn begin(self: &Arc<Self>, tx: &WriteTx<'_>, connection: Connection) {
        let (connections, now) = (self.clone(), tx.now());
        tx.after_commit(move || {
            let mut held = lock(&connections.held);
            held.retain(|it| !it.going.is_over(now));
            held.push(connection);
        });
    }

    /// Whether the device `kid` is connected.
    pub(crate) fn has(&self, kid: &Digest) -> bool {
        let held = lock(&self.held);
        held.iter()
            .any(|it| it.kid == *kid && !it.going.revoked.is_cancelled())
    }

    /// The home tells its devices of the ways of `at` from here on. Who said that
    /// they have the very same ones has them still.
    pub(crate) fn tells_ways(&self, at: u64) {
        self.ways.send_modify(|said| {
            if said.of != Some(at) {
                (said.of, said.by) = (Some(at), HashSet::new());
            }
        });
    }

    /// It tells of those of `at`, which it has told of before this opening, where it
    /// has told of no others since.
    pub(crate) fn told_ways(&self, at: u64) {
        self.ways.send_modify(|said| {
            said.of.get_or_insert(at);
        });
    }

    /// How many of the devices `kids` say that they have the home's ways of `at`,
    /// once each of them that is connected does, or `ANSWERS_WITHIN` is over.
    pub(crate) async fn have_ways(&self, kids: &[Digest], at: u64) -> usize {
        let mut ways = self.ways.subscribe();
        let all = ways.wait_for(|said| {
            said.of != Some(at)
                || kids
                    .iter()
                    .all(|kid| said.by.contains(kid) || !self.has(kid))
        });
        let _ = timeout(ANSWERS_WITHIN, all).await;
        let said = self.ways.borrow();
        let has = |kid: &&Digest| said.of == Some(at) && said.by.contains(kid);
        kids.iter().filter(has).count()
    }

    /// Whether `connection` was the last of its device at its address, now
    /// that it is over.
    fn close(&self, connection: &Connection) -> bool {
        connection.going.over.cancel();
        let mut held = lock(&self.held);
        held.retain(|it| !Arc::ptr_eq(&it.going, &connection.going));
        !held
            .iter()
            .any(|it| it.kid == connection.kid && it.home == connection.home)
    }

    /// Ends every connection of the device `kid`, by the commit of `tx`.
    fn end(self: &Arc<Self>, tx: &WriteTx<'_>, kid: Digest) {
        let connections = self.clone();
        tx.after_commit(move || {
            lock(&connections.held).retain(|it| {
                if it.kid == kid {
                    it.going.over.cancel();
                }
                it.kid != kid
            });
            connections.ways.send_modify(|said| {
                said.by.remove(&kid);
            });
        });
    }
}

/// A ticket that waits to be redeemed, and whose session it begins.
struct Ticketed {
    ticket: Ticket,
    session: SessionId,
    person: PersonId,
    connection: Connection,
}

/// What of an unlock waits for its next step: the last challenge and the
/// last ticket of each device. Both are gone once they are answered, and
/// when the home closes: a device whose step finds nothing begins again.
/// What a home keeps of a ticket is its digest.
///
/// Each step is made in a transaction that writes, and there is one of those
/// at a time. So a lock finds either what waits, and ends that, or the
/// session it began.
#[derive(Default)]
pub(crate) struct Unlocking(Mutex<Steps>);

#[derive(Default)]
struct Steps {
    challenges: Vec<(Digest, Challenge)>,
    tickets: Vec<Ticketed>,
}

impl Unlocking {
    /// Keeps `challenge`, in the place of any other of the device `kid`.
    fn asks(&self, kid: Digest, challenge: Challenge) {
        let mut steps = lock(&self.0);
        steps.challenges.retain(|(of, _)| *of != kid);
        steps.challenges.push((kid, challenge));
    }

    /// The challenge the device `kid` was given, which waits no more.
    fn asked(&self, kid: Digest) -> Option<Challenge> {
        let mut steps = lock(&self.0);
        let at = steps.challenges.iter().position(|(of, _)| *of == kid)?;
        Some(steps.challenges.remove(at).1)
    }

    /// Keeps `ticketed`, in the place of any other of its device.
    fn tickets(&self, ticketed: Ticketed) {
        let mut steps = lock(&self.0);
        let kid = ticketed.connection.kid;
        steps.tickets.retain(|it| it.connection.kid != kid);
        steps.tickets.push(ticketed);
    }

    /// What the ticket of this digest is of, which is a ticket no more.
    fn redeemed(&self, posted: &Digest, now: u64) -> Option<Ticketed> {
        let mut steps = lock(&self.0);
        // Every one is compared, so that how long it takes says nothing of
        // which one it was.
        let mut found = None;
        for (at, it) in steps.tickets.iter().enumerate() {
            if it.ticket.redeem(posted, now) != Err(Unredeemed::UnknownTicket) {
                found = Some(at);
            }
        }
        let ticketed = steps.tickets.remove(found?);
        let is_good = ticketed.ticket.redeem(posted, now).is_ok();
        is_good.then_some(ticketed)
    }

    /// Ends every step of the device `kid` that `ends` says, by the session it
    /// is of and where that is to be, by the commit of `tx`, and says whether
    /// there is any.
    fn end(
        self: &Arc<Self>,
        tx: &WriteTx<'_>,
        kid: Digest,
        ends: impl Fn(Option<&Id>, &Home) -> bool + Clone + Send + 'static,
    ) -> bool {
        let challenged = {
            let ends = ends.clone();
            move |(by, challenge): &(Digest, Challenge)| {
                *by == kid && ends(challenge.session(), &challenge.binding().home)
            }
        };
        let ticketed = move |it: &Ticketed| {
            let session = Id::parse(&it.session.to_string());
            it.connection.kid == kid && ends(session.as_ref(), &it.connection.home)
        };
        let steps = lock(&self.0);
        let any = steps.challenges.iter().any(&challenged) || steps.tickets.iter().any(&ticketed);
        drop(steps);
        let unlocking = self.clone();
        tx.after_commit(move || {
            let mut steps = lock(&unlocking.0);
            steps.challenges.retain(|it| !challenged(it));
            steps.tickets.retain(|it| !ticketed(it));
        });
        any
    }
}

/// Whether `kid` is a device of `person`'s that is let in.
pub(crate) fn stands(rows: &Rows<'_, '_>, kid: Digest, person: PersonId) -> Kept<bool> {
    Ok(rows.device(&kid)?.is_some_and(|row| {
        row.kid == kid && row.person == person && row.state == DeviceState::Admitted
    }))
}

/// Lets `device` in no more, in `tx`: its certificate is gone, and so are its
/// sessions with what was opened in them, its connections, whatever it had begun to
/// unlock, and what was allowed once there that nobody did yet. The installation it
/// came through is kept for it, and it may say hello by that.
fn end(core: &Arc<Core>, tx: &WriteTx<'_>, mut device: DeviceRow) -> Result<(), Refusal> {
    let (rows, kid) = (core.rows_mut(tx), device.kid);
    device.certificate = None;
    (device.state, device.at) = (DeviceState::Removed, tx.now().0);
    rows.set_device(&device)?;
    end_sessions_where(core, tx, device.person, |it| it.device == Some(kid))?;
    core.connections.end(tx, kid);
    core.unlocking.end(tx, kid, |_, _| true);
    if let Some(athanor) = rows.athanor_of(device.person)? {
        deck::lapse_at(&rows, athanor.id, Through::Device(kid))?;
        tells_no_more(&rows, &athanor, kid, tx.now().0)?;
    }
    core.link.changed(tx);
    Ok(())
}

/// Ends every device of `person` that is let in or suspended, and that `ends` says.
pub(crate) fn end_where(
    core: &Arc<Core>,
    tx: &WriteTx<'_>,
    person: PersonId,
    ends: impl Fn(&DeviceRow) -> bool,
) -> Result<(), Refusal> {
    for device in core.rows(tx).devices_of(person)? {
        if device.state != DeviceState::Removed && ends(&device) {
            end(core, tx, device)?;
        }
    }
    Ok(())
}

/// Issues `device`, which is let in, a certificate good at `home`, in the
/// place of the one it had.
pub(crate) fn certify(
    core: &Core,
    rows: &RowsMut<'_, '_>,
    person: &PersonRow,
    device: &mut DeviceRow,
    home: &Home,
    now: u64,
) -> Result<Certificate, Refusal> {
    let account = held_of(person)?;
    let athanor = rows.athanor_of(person.id)?.ok_or(NOT_LET_IN)?;
    let terms = Terms {
        kid: device.kid,
        client_id: client_of(&device.kid)?,
        identifier: account.identifier,
        head: account.head,
        athanor: Id::parse(&athanor.id.to_string()).ok_or(UNWRITABLE)?,
        audience: home.clone(),
        not_before: now,
        expires_at: now + CERTIFICATE_MS,
    };
    let issued = terms.issue(&Signs(core.installation.key()?));
    let certificate = issued.map_err(|_| UNWRITABLE)?;
    device.certificate = Some(json::write(&certificate.to_json()));
    rows.set_device(device)?;
    Ok(certificate)
}

/// The certificate `device` was last issued, good or not.
fn issued(device: &DeviceRow) -> Result<Option<Certificate>, Refusal> {
    let Some(kept) = &device.certificate else {
        return Ok(None);
    };
    let value = json::read(kept.as_bytes()).ok();
    let certificate = value.and_then(|value| Certificate::read(&value).ok());
    let corrupt = arca::StoreError::Corrupt {
        statement: "DEVICE",
    };
    Ok(Some(certificate.ok_or(corrupt)?))
}

/// Where `device` last reached the home, if it is let in.
pub(crate) fn last_at(device: &DeviceRow) -> Result<Option<Home>, Refusal> {
    Ok(issued(device)?.map(|certificate| certificate.terms().audience.clone()))
}

/// The certificate `device` has, if it is good at `home` now.
fn good_at(
    core: &Core,
    device: &DeviceRow,
    home: &Home,
    now: u64,
) -> Result<Option<Certificate>, Refusal> {
    let Some(certificate) = issued(device)? else {
        return Ok(None);
    };
    let held = Held {
        home,
        head: certificate.terms().head,
        now,
        tolerance_ms: TOLERANCE_MS,
    };
    let installation = core.installation.key()?.verifying_key().to_bytes();
    let is_good = certificate.verify(&installation, &held, &Curves).is_ok();
    Ok(is_good.then_some(certificate))
}

/// `person`'s device that they name `named`, however it stands. One that is
/// anyone else's is there no more than one nobody has.
fn theirs(rows: &Rows<'_, '_>, person: PersonId, named: &str) -> Result<DeviceRow, Refusal> {
    let kid = Digest::parse(named).map_err(|_| NO_DEVICE)?;
    let device = rows.device(&kid)?.filter(|row| row.person == person);
    device.ok_or(NO_DEVICE)
}

/// `person`'s device that they name `named`, where removing it takes
/// anything away: it is let in, or is suspended.
fn removable(rows: &Rows<'_, '_>, person: PersonId, named: &str) -> Result<DeviceRow, Refusal> {
    let device = theirs(rows, person, named)?;
    (device.state != DeviceState::Removed)
        .then_some(device)
        .ok_or(NO_DEVICE)
}

/// Removes the device `found`'s person names `device`: it is let in no more,
/// and comes back by nothing but their passkey, there.
pub(crate) fn removes(
    core: &Arc<Core>,
    tx: &WriteTx<'_>,
    found: &Found,
    device: &str,
) -> Result<(), Refusal> {
    let device = removable(&core.rows(tx), found.person, device)?;
    end(core, tx, device)
}

/// Whether the device `person` names `device` was removed, for a call that is
/// made again.
pub(crate) fn is_removed(
    rows: &Rows<'_, '_>,
    person: PersonId,
    device: &str,
) -> Result<bool, Refusal> {
    match theirs(rows, person, device) {
        Ok(device) => Ok(device.state == DeviceState::Removed),
        Err(why) if why == NO_DEVICE => Ok(false),
        Err(why) => Err(why),
    }
}

/// The code of the device that a call of `decl` is on, first on its card: by it
/// its person finds one that is not let in, and its app shows it. The whole key
/// is among the card's details. Its detail is not named `code`: what is named so may open
/// something, and no card shows it (`prima::confirm`).
pub(crate) fn code(decl: &OpDecl, asked: Arguments<'_>) -> Option<Also> {
    let on = decl.resource.filter(|of| of.kind == "device")?;
    let kid = asked.get(on.arg).and_then(json::Value::as_text)?;
    let kid = Digest::parse(kid).ok()?;
    Some(Also::says(CODE, "Code", shown_code(&kid)))
}

/// What the card that removes a device shows of it, beside the id of its key:
/// the name its person let it in by, and what it calls itself since, where that
/// is another; and which browsers stay. The key says which device it is, so a
/// name that cannot be shown is left out and keeps nobody from signing. It is
/// asked `at` a session, where its person is in one. Nothing for any other
/// operation, and nobody is asked to sign for a device there is none of.
pub(crate) fn confirming(
    rows: &Rows<'_, '_>,
    person: PersonId,
    at: At<'_>,
    decl: &OpDecl,
    asked: Arguments<'_>,
) -> Result<Vec<Also>, Refusal> {
    if decl.name != PairingRemove::NAME {
        return Ok(Vec::new());
    }
    let device = asked.get("device").and_then(json::Value::as_text);
    let found = removable(rows, person, device.unwrap_or_default());
    let found = found.map_err(|why| why.at(Stage::Fresh))?;
    let stay = browsers(rows, person, at)?;
    let names = [
        ("name", "Name", Some(found.name)),
        ("calls_itself", NOW_CALLED, found.calls_itself),
    ];
    let shown = names.into_iter().filter_map(|(name, label, value)| {
        let value = value.filter(|value| is_name(value))?;
        Some(Also::says(name, label, value))
    });
    Ok(shown.chain(stay).collect())
}

/// The browsers that `person` is signed in to by themselves, but for the one they
/// are `at`: whichever device goes, these stay. Of none of them
/// does the home know on which computer it is.
fn browsers(rows: &Rows<'_, '_>, person: PersonId, at: At<'_>) -> Result<Option<Also>, Refusal> {
    let mut stay = elsewhere(rows, person, at)?;
    stay.retain(|it| it.device.is_none());
    let (many, one) = match stay.len() {
        0 => return Ok(None),
        1 => ("1 browser".to_owned(), "it"),
        many => (format!("{many} browsers"), "one of them"),
    };
    let said = format!(
        "{many} where you signed in with a passkey. CYFR can't tell whether {one} is on this \
         device. To be safe, press “Sign out everywhere else” under Security."
    );
    Ok(Some(Also::says("stays", "Stays signed in", said)))
}

/// How the device stands that the change of `record` was for, which nobody
/// signed: as it did, unless its person did the same elsewhere meanwhile.
/// Nothing for any other change.
pub(crate) fn stands_now(rows: &Rows<'_, '_>, record: &Record) -> Kept<Option<String>> {
    if record.operation != PairingRemove::NAME {
        return Ok(None);
    }
    let name = match record.preview.details.get("name") {
        Some(Detail::Text(name)) => quoted(name),
        Some(_) | None => "This device".to_owned(),
    };
    let named = record.preview.resource.as_deref();
    let device = match named.and_then(|kid| Digest::parse(kid).ok()) {
        Some(kid) => rows.device(&kid)?,
        None => None,
    };
    let is_in = device.is_some_and(|it| it.state == DeviceState::Admitted);
    let stands = if is_in { "still" } else { "not" };
    Ok(Some(format!("{name} is {stands} let in here.")))
}

/// The challenge that begins an unlock by the device that makes `call`. It
/// names the session to be, and waits for the device's proof.
pub(crate) fn begins<O: Operation>(
    core: &Core,
    call: &Admitted<O>,
    athanor: AthanorId,
    now: u64,
) -> Result<Challenge, Refusal> {
    let device = call.device().ok_or(NO_DEVICE_CALLS)?;
    let session = SessionId::mint(now, entropy::bytes()?);
    let purpose = Purpose::Unlock {
        session: Id::parse(&session.to_string()).ok_or(UNWRITABLE)?,
    };
    let nonce = entropy::bytes::<NONCE_BYTES>()?;
    let challenge = Challenge::issue(device.binding(athanor)?, purpose, nonce, now);
    core.unlocking.asks(device.kid, challenge.clone());
    Ok(challenge)
}

/// The ticket for the challenge `proof` answers, which waits no more
/// whether or not it does: what the device is told, which alone spells it.
pub(crate) fn proves<O: Operation>(
    core: &Core,
    call: &Admitted<O>,
    proof: &Proof,
    now: u64,
) -> Result<json::Value, Refusal> {
    let device = call.device().ok_or(NO_DEVICE_CALLS)?;
    let asked = core.unlocking.asked(device.kid);
    proof
        .verify(asked.as_ref(), now, &Curves)
        .map_err(|_| UNPROVEN)?;
    let session = asked.as_ref().and_then(Challenge::session);
    let session = session.ok_or(UNPROVEN)?.clone();
    let id = SessionId::parse(session.as_str()).map_err(|_| UNWRITABLE)?;
    let (ticket, said) = Ticket::issue(entropy::bytes::<TICKET_BYTES>()?, session, now);
    core.unlocking.tickets(Ticketed {
        ticket,
        session: id,
        person: call.person(),
        connection: device.clone(),
    });
    Ok(said)
}

/// Locks the session `proof` names, if the device that makes `call` signed
/// it and unlocked that session: the session ends, and so does whatever
/// would have begun it. Any other session is let be, and the device is not
/// told that there is one.
pub(crate) fn locks<O: Operation>(
    core: &Arc<Core>,
    tx: &WriteTx<'_>,
    call: &Admitted<O>,
    athanor: AthanorId,
    proof: &Proof,
) -> Result<(), Refusal> {
    let device = call.device().ok_or(NO_DEVICE_CALLS)?;
    let session = proof.challenge().session().ok_or(UNPROVEN)?.clone();
    let held = Challenge::lock(device.binding(athanor)?, session.clone());
    proof
        .verify(Some(&held), tx.now().0, &Curves)
        .map_err(|_| UNPROVEN)?;
    // No row says what waits to be unlocked, and it is taken away all the
    // same.
    let of = session.clone();
    if core
        .unlocking
        .end(tx, device.kid, move |session, _| session == Some(&of))
    {
        core.rows_mut(tx).reduces()?;
    }
    let Ok(id) = SessionId::parse(session.as_str()) else {
        return Ok(());
    };
    match core.rows(tx).session(id)? {
        Some(row) if device.unlocked(&row) && !row.ended => end_session(core, tx, row),
        _ => Ok(()),
    }
}

/// A device that said hello, until it answers what it is to sign. Whoever
/// has its channel keeps this, so that the answer is of that very channel.
#[must_use]
pub struct Asking {
    key: [u8; 32],
    name: String,
    /// What it brought for its person to be let in by.
    brought: Brought,
    /// How it came, as the home sees it: by which installation through the
    /// link, if by one. What it signs names the same.
    came: Came,
    /// The number of the connection it came by.
    nth: u64,
    request: Request,
    home: Home,
    ingress: Ingress,
}

impl Asking {
    /// What the device signs to prove its key.
    pub fn request(&self) -> &Request {
        &self.request
    }
}

/// A device that proved its key and is not let in, or brought a setup token, for
/// whoever has its channel. Nobody has shown yet whose it is.
#[derive(Clone)]
#[must_use]
pub struct Waits {
    /// What it shows whoever is at it: why it is not in, and what lets it in.
    pub message: &'static str,
    pub(crate) kid: Digest,
    pub(crate) key: [u8; 32],
    /// What it calls itself.
    pub(crate) name: String,
    pub(crate) brought: Brought,
    pub(crate) peer: Option<PeerKey>,
    /// As it is in `Asking`.
    pub(crate) nth: u64,
    pub(crate) home: Home,
    pub(crate) ingress: Ingress,
}

/// A device that is to prove its key, by the one challenge it was given. A
/// proof takes it, so each is tried once.
#[must_use]
pub struct Proving {
    kid: Digest,
    account: String,
    challenge: Challenge,
    /// What it connects under. None for one that asks for another.
    certificate: Option<Box<Certificate>>,
    home: Home,
    ingress: Ingress,
    /// As it is in `Asking`.
    nth: u64,
}

impl Proving {
    pub fn challenge(&self) -> &Challenge {
        &self.challenge
    }
}

/// A device that is let in, on its channel.
pub struct LetIn {
    /// Its person, by this connection.
    pub caller: PersonCaller,
    /// The certificate it was issued. None for one that connected under its
    /// own.
    pub certificate: Option<Box<Certificate>>,
    pub standing: Standing,
}

/// How a device stands that is let in on its channel and proved its key
/// there again.
pub struct Stands {
    /// The certificate it was issued. None for one that connected under
    /// its own.
    pub certificate: Option<Box<Certificate>>,
    pub standing: Standing,
}

/// What a hello came to.
#[must_use]
pub enum Greeted {
    LetIn(Box<LetIn>),
    /// It is not let in until a passkey of its person's signs for it there.
    Waits(Box<Waits>),
}

/// Begins the connection of `device`, which `tx` lets in, until
/// `certificate` ends.
pub(crate) fn connected(
    core: &Core,
    tx: &WriteTx<'_>,
    device: &DeviceRow,
    (certificate, is_new): (Certificate, bool),
    (home, ingress, nth): (&Home, Ingress, u64),
) -> Result<LetIn, Refusal> {
    let terms = certificate.terms();
    let standing = Standing {
        client_id: terms.client_id.clone(),
        athanor: terms.athanor.clone(),
        expires_at: terms.expires_at,
    };
    let connection = Connection::of(device.key, (home.clone(), nth), WallTime(terms.expires_at));
    core.rows_mut(tx).set_device_here(&device.kid, tx.now().0)?;
    core.connections.begin(tx, connection.clone());
    Ok(LetIn {
        caller: PersonCaller {
            person: device.person,
            ingress,
            session: None,
            device: Some(connection),
        },
        certificate: is_new.then(|| Box::new(certificate)),
        standing,
    })
}

/// The certificate a device that proved its key stands under from here on,
/// and whether it was issued now: the one it connected under, which is the
/// last the home issued it, or another for one that asked. Its account is
/// kept as it was just read first, so a device that was let in by a passkey that is
/// gone from it stands under none.
fn stood(
    core: &Arc<Core>,
    tx: &WriteTx<'_>,
    proving: &Proving,
    reading: &Reading,
) -> Result<(DeviceRow, (Certificate, bool)), Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now());
    let (person, _) = let_in(&rows, proving.kid)?;
    keep(core, tx, person.id, reading, None)?;
    let (person, mut device) = let_in(&rows, proving.kid)?;
    let home = &proving.home;
    let certificate = match &proving.certificate {
        Some(given) => {
            let good = good_at(core, &device, home, now.0)?;
            let good = good.filter(|good| *good == **given);
            (good.ok_or(RENEW)?, false)
        }
        None => {
            let issued = certify(core, &rows, &person, &mut device, home, now.0)?;
            (issued, true)
        }
    };
    Ok((device, certificate))
}

/// The device `kid`, if it is let in and so is its person, with them.
fn let_in(rows: &Rows<'_, '_>, kid: Digest) -> Result<(PersonRow, DeviceRow), Refusal> {
    let device = rows.device(&kid)?;
    let device = device.filter(|row| row.state == DeviceState::Admitted);
    let device = device.ok_or(NOT_LET_IN)?;
    whose(rows, device.person, None).map_err(|why| match why.class {
        Class::Unauthenticated => NOT_LET_IN,
        _ => why,
    })?;
    let person = rows.person(device.person)?.ok_or(NOT_LET_IN)?;
    Ok((person, device))
}

/// A person's devices, for whoever has their channels and for the page that
/// takes a ticket.
///
/// A device that is not let in is refused by one refusal, whatever the
/// reason. One whose certificate is not good is refused as `Class::Stale`
/// once it has proven its key, and renews. An account whose directory could
/// not be read is refused as `Class::Unavailable`.
///
/// Each try at being let in is counted by where it comes from, before the
/// account's directory is asked or anything is written: the answer to a
/// hello, a connection, a renewal and a ticket.
pub struct Devices {
    pub(crate) core: Arc<Core>,
    pub(crate) client: Client,
    /// The installation whoever has the channel came through the link by.
    peer: Option<PeerKey>,
    /// The number of their connection.
    nth: Option<u64>,
}

impl Devices {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self {
            core,
            client: Client::default(),
            peer: None,
            nth: None,
        }
    }

    /// The same for whoever reaches the home from `client`: their tries
    /// are counted by it.
    pub fn at(self, client: Client) -> Self {
        Self { client, ..self }
    }

    /// The same for a device whose channel came through the link by the
    /// installation `peer`: once the device is let in, the installation is
    /// listed as its person's, for as long as the device is.
    pub fn through(self, peer: PeerKey) -> Self {
        let peer = Some(peer);
        Self { peer, ..self }
    }

    /// The same for a device whose channel is the `nth` connection that began
    /// (`Link::begins`): of two that it has, what it says over the later one counts.
    pub fn over(self, nth: u64) -> Self {
        let nth = Some(nth);
        Self { nth, ..self }
    }

    /// The number of the connection. One that nobody drew before begins with what is
    /// said now.
    fn nth(&self) -> u64 {
        self.nth
            .unwrap_or_else(|| Link::new(self.core.clone()).begins())
    }

    /// Takes the hello of a device that has no certificate, and asks it to prove its
    /// key at `origin`, where it reached the home. What it brings for its person to be
    /// let in by, the home's setup token or an invitation's code, is held to the
    /// home's rows as they answer, as a browser's is. One that calls itself what its
    /// person could not be shown is refused, whether or not it is known.
    pub fn hello(&self, origin: &str, ingress: Ingress, hello: Hello) -> Result<Asking, Refusal> {
        let nth = self.nth();
        if !is_name(&hello.display_name) {
            return Err(NOT_A_NAME);
        }
        let request = sign_in_at(&self.core, origin)?;
        let came = Came::to(&request.audience, self.peer, hello.reads).ok_or(NOT_LET_IN)?;
        let brought = match &hello.admission {
            Some(Admission::Invitation(code)) => Brought::invitation(code),
            Some(Admission::Setup(token)) => Brought::setup(token),
            None => Brought::Nothing,
        };
        Ok(Asking {
            key: hello.key,
            name: hello.display_name,
            brought,
            came,
            nth,
            home: request.audience.clone(),
            request,
            ingress,
        })
    }

    /// Takes the device's answer to what it was asked to sign, which proves its key.
    /// One that is let in has another certificate, as by a renewal, and its account is
    /// read for that. Any other hears why it is not let in, and nothing is read or
    /// written for it: whose it is shows with the passkey that lets it in. So does one
    /// that brings the home's setup token, by which its person is to administer it.
    pub async fn answer(&self, asking: Asking, answer: &DeviceAnswer) -> Result<Greeted, Refusal> {
        let core = &self.core;
        core.count(&[Tried::from(self.client, Kind::Device)])?;
        let (kid, now) = (Digest::of(&asking.key), core.store.now().0);
        let asked = (&asking.request, &asking.came);
        hello::verify(answer, asked, &asking.key, now, &Curves).map_err(|_| NOT_LET_IN)?;
        let sets_up = matches!(asking.brought, Brought::Setup(_));
        let held = core.clone();
        let found = core.store.read(move |tx| {
            let rows = held.rows(tx);
            // It says nothing of anybody, and is no matter of a passkey.
            if !sets_up && rows.people()? == 0 {
                return Err(NOT_SET_UP);
            }
            let Some(device) = rows.device(&kid)? else {
                return Ok::<_, Refusal>((None, None));
            };
            let person = rows.person(device.person)?;
            Ok((Some(device.state), person.map(|it| it.account)))
        });
        let (stands, account) = found.await?;
        let waits = |message| {
            Greeted::Waits(Box::new(Waits {
                message,
                kid,
                key: asking.key,
                name: asking.name.clone(),
                brought: asking.brought,
                peer: asking.came.peer().copied(),
                nth: asking.nth,
                home: asking.home.clone(),
                ingress: asking.ingress,
            }))
        };
        let account = match (stands, account) {
            (Some(DeviceState::Admitted), _) if sets_up => return Ok(waits(SETS_UP)),
            (Some(DeviceState::Admitted), Some(account)) => account,
            (Some(DeviceState::Suspended), _) => return Ok(waits(RESTORED)),
            (Some(DeviceState::Removed | DeviceState::Admitted), _) => return Ok(waits(NO_LONGER)),
            (None, _) => return Ok(waits(NEW_HERE)),
        };
        let reading = reading(core, &account, &asking.home).await?;
        let held = core.clone();
        let (home, ingress, nth) = (asking.home.clone(), asking.ingress, asking.nth);
        let (name, peer) = (asking.name.clone(), asking.came.peer().copied());
        // It takes nothing on, as a renewal does.
        let let_in = core.store.write(Lane::Control, move |tx| {
            let rows = held.rows_mut(tx);
            let Some(device) = rows.device(&kid)? else {
                return Ok(None);
            };
            keep(&held, tx, device.person, &reading, None)?;
            // What the reading showed may have ended it.
            let (person, mut device) = match let_in(&rows, kid) {
                Err(why) if why == NOT_LET_IN => return Ok(None),
                found => found?,
            };
            device.calls_itself = (name != device.name).then_some(name);
            let issued = certify(&held, &rows, &person, &mut device, &home, tx.now().0)?;
            if let Some(peer) = &peer {
                link::came_through(&held, tx, peer, person.id, (kid, nth))?;
            }
            let at = (&home, ingress, nth);
            Ok::<_, Refusal>(Some(connected(&held, tx, &device, (issued, true), at)?))
        });
        Ok(match let_in.await? {
            Some(let_in) => Greeted::LetIn(Box::new(let_in)),
            None => waits(NO_LONGER),
        })
    }

    /// Refuses whoever says they are of `account` and comes through the installation
    /// `peer`, where that is somebody else's here, before a directory is asked of them.
    pub(crate) async fn is_for(&self, peer: PeerKey, account: &str) -> Result<(), Refusal> {
        let (core, account) = (self.core.clone(), account.to_owned());
        let is_theirs = self.core.store.read(move |tx| {
            let rows = core.rows(tx);
            let Some(row) = rows.link_peer(&peer)? else {
                return Ok::<_, Refusal>(true);
            };
            let of = rows.person(row.person)?;
            Ok(of.is_some_and(|person| person.account == account))
        });
        is_theirs.await?.then_some(()).ok_or(link::ANOTHERS)
    }

    /// Asks the device the home calls `client`, which reads as far as `reads`,
    /// to prove its key, to connect at `origin` under `certificate`.
    pub async fn connect(
        &self,
        origin: &str,
        ingress: Ingress,
        (client, reads): (&Id, u64),
        certificate: Certificate,
    ) -> Result<Proving, Refusal> {
        let home = Home::parse(origin).ok_or(NOT_LET_IN)?;
        let certificate = Some(Box::new(certificate));
        let tried = Tried::from(self.client, Kind::Device);
        self.asks((home, ingress), (client, reads), certificate, tried)
            .await
    }

    /// Asks the same device to prove its key for another certificate. The
    /// one it has proves nothing, and is not asked for.
    pub async fn renew(
        &self,
        origin: &str,
        ingress: Ingress,
        (client, reads): (&Id, u64),
    ) -> Result<Proving, Refusal> {
        let home = Home::parse(origin).ok_or(NOT_LET_IN)?;
        let tried = Tried::from(self.client, Kind::Device);
        self.asks((home, ingress), (client, reads), None, tried)
            .await
    }

    /// Asks the device of `held`, which is let in on its channel, to prove
    /// its key there again: for another certificate, or under
    /// `certificate`, the one its hello was just issued. These tries are
    /// its own, counted by its key: nobody else where it is spends them.
    pub async fn again(
        &self,
        held: &PersonCaller,
        certificate: Option<Certificate>,
        reads: u64,
    ) -> Result<Proving, Refusal> {
        let device = held.device().ok_or(NOT_LET_IN)?;
        let tried = Tried {
            by: Counted::Device(device.kid),
            kind: Kind::Device,
        };
        let at = (device.home().clone(), held.ingress);
        let client = client_of(&device.kid)?;
        let certificate = certificate.map(Box::new);
        self.asks(at, (&client, reads), certificate, tried).await
    }

    async fn asks(
        &self,
        (home, ingress): (Home, Ingress),
        (client, reads): (&Id, u64),
        certificate: Option<Box<Certificate>>,
        tried: Tried,
    ) -> Result<Proving, Refusal> {
        // Before anything is waited for.
        let nth = self.nth();
        let kid = kid_of(client).ok_or(NOT_LET_IN)?;
        let came = Came::to(&home, self.peer, reads).ok_or(NOT_LET_IN)?;
        let is_its = |it: &Certificate| it.terms().kid == kid && it.terms().client_id == *client;
        if !certificate.as_deref().is_none_or(is_its) {
            return Err(NOT_LET_IN);
        }
        self.core.count(&[tried])?;
        let core = self.core.clone();
        let (account, bound) = {
            let home = home.clone();
            let found = self.core.store.read(move |tx| {
                let rows = core.rows(tx);
                let (person, device) = let_in(&rows, kid)?;
                let athanor = rows.athanor_of(person.id)?.ok_or(NOT_LET_IN)?;
                let bound = binding(&home, athanor.id, &kid, device.key)?;
                Ok::<_, Refusal>((person.account, bound))
            });
            found.await?
        };
        let purpose = match certificate {
            Some(_) => Purpose::Connect(came),
            None => Purpose::Renew(came),
        };
        let now = self.core.store.now().0;
        let nonce = entropy::bytes::<NONCE_BYTES>()?;
        Ok(Proving {
            kid,
            account,
            challenge: Challenge::issue(bound, purpose, nonce, now),
            certificate,
            home,
            ingress,
            nth,
        })
    }

    /// Lets a device in that proved its key. Its account is read again
    /// first, so one that was let in by a passkey that is gone from it is let in no
    /// more. The certificate it connects under is the one the home last issued it.
    pub async fn proven(&self, proving: Proving, proof: &Proof) -> Result<LetIn, Refusal> {
        let core = &self.core;
        let now = core.store.now().0;
        let proven = proof.verify(Some(&proving.challenge), now, &Curves);
        proven.map_err(|_| NOT_LET_IN)?;
        let reading = reading(core, &proving.account, &proving.home).await?;
        let held = core.clone();
        // It takes nothing on: the reading and a certificate replace the
        // ones before them. So a depleted home lets a device in too, by
        // which its person takes away what fills it.
        let let_in = core.store.write(Lane::Control, move |tx| {
            let (device, certificate) = stood(&held, tx, &proving, &reading)?;
            let at = (&proving.home, proving.ingress, proving.nth);
            connected(&held, tx, &device, certificate, at)
        });
        let_in.await
    }

    /// Takes the proof of a device that is let in on its channel and
    /// proved its key there again (`again`). The connection it has goes
    /// on, until the end of the certificate it is issued if it asked for
    /// another: nothing it began by that connection ends, and whatever ends
    /// the device ends it as before.
    pub async fn proven_again(
        &self,
        held: &PersonCaller,
        proving: Proving,
        proof: &Proof,
    ) -> Result<Stands, Refusal> {
        let core = &self.core;
        let connection = held.device().ok_or(NOT_LET_IN)?.clone();
        if proving.kid != connection.kid || proving.home != *connection.home() {
            return Err(NOT_LET_IN);
        }
        let now = core.store.now().0;
        let proven = proof.verify(Some(&proving.challenge), now, &Curves);
        proven.map_err(|_| NOT_LET_IN)?;
        let reading = reading(core, &proving.account, &proving.home).await?;
        let held = core.clone();
        let stands = core.store.write(Lane::Control, move |tx| {
            if connection.going.is_over(tx.now()) {
                return Err(NOT_LET_IN);
            }
            let (_, (certificate, is_new)) = stood(&held, tx, &proving, &reading)?;
            held.rows_mut(tx)
                .set_device_here(&connection.kid, tx.now().0)?;
            let terms = certificate.terms();
            let standing = Standing {
                client_id: terms.client_id.clone(),
                athanor: terms.athanor.clone(),
                expires_at: terms.expires_at,
            };
            let until = WallTime(terms.expires_at);
            tx.after_commit(move || connection.going.extend(until));
            Ok(Stands {
                certificate: is_new.then(|| Box::new(certificate)),
                standing,
            })
        });
        stands.await
    }

    /// Redeems a device's one-use ticket for a session. Its app posts it at the
    /// origin where the device asked for it.
    pub async fn redeem(
        &self,
        ticket: &Secret<String>,
        origin: &str,
        ingress: Ingress,
    ) -> Result<NewSession, Refusal> {
        let home = Home::parse(origin).ok_or(NOT_UNLOCKED)?;
        let posted = ticket_known_by(ticket).ok_or(NOT_UNLOCKED)?;
        let tried = Tried::from(self.client, Kind::Ticket);
        self.core.count(&[tried])?;
        let Drawn { said, hash } = draw()?;
        let core = self.core.clone();
        // A depleted home opens it too, as it does where its person signs in themselves.
        let opened = self.core.store.write(Lane::Control, move |tx| {
            let (rows, now) = (core.rows_mut(tx), tx.now());
            let found = core.unlocking.redeemed(&posted, now.0);
            let ticketed = found.ok_or(NOT_UNLOCKED)?;
            let Ticketed {
                session,
                person,
                connection,
                ..
            } = ticketed;
            let (owner, device) = match let_in(&rows, connection.kid) {
                Err(why) if why == NOT_LET_IN => return Err(NOT_UNLOCKED),
                found => found?,
            };
            if owner.id != person || connection.home != home || connection.going.is_over(now) {
                return Err(NOT_UNLOCKED);
            }
            // Those of the device whose time has come are over.
            end_sessions_where(&core, tx, person, |it| {
                connection.unlocked(it) && it.expires_at <= now.0
            })?;
            let ends = now.0 + SESSION_LIFETIME_MS;
            let row = SessionRow {
                id: session,
                token: hash,
                person,
                address: home.as_str().to_owned(),
                // It stands on what its device does.
                signer: device.signer,
                ingress,
                device: Some(connection.kid),
                opened_at: now.0,
                expires_at: ends.min(connection.expires_at().0),
                at_latest: None,
                ended: false,
            };
            rows.add_session(&row)?;
            rows.set_device_here(&connection.kid, now.0)?;
            rises_for(&rows, person, SESSIONS)?;
            crate::names::arrives(&core, tx, person)?;
            let (sessions, expires_at) = (core.sessions.clone(), WallTime(row.expires_at));
            tx.after_commit(move || sessions.begin(row.id, expires_at));
            Ok(expires_at)
        });
        Ok(NewSession {
            expires_at: opened.await?,
            token: Secret::new(said),
            is_passing: true,
        })
    }

    /// Says that the device of `caller` is still there: the sessions it
    /// unlocked go on, and never past its certificate. Whoever has its
    /// channel says so every `unlock::REFRESH_INTERVAL_MS`. A
    /// session whose time has come is over, and a device that is let in no
    /// more is refused.
    pub async fn refresh(&self, caller: &PersonCaller) -> Result<(), Refusal> {
        let device = caller.device().ok_or(NOT_LET_IN)?.clone();
        let (core, person) = (self.core.clone(), caller.person());
        // It takes nothing on, so a depleted home does it too.
        let refreshed = self.core.store.write(Lane::Control, move |tx| {
            let (rows, now) = (core.rows_mut(tx), tx.now());
            if device.going.is_over(now) || !stands(&rows, device.kid, person)? {
                return Err(NOT_LET_IN);
            }
            let until = (now.0 + SESSION_LIFETIME_MS).min(device.expires_at().0);
            for session in rows.sessions_of(person)? {
                if device.unlocked(&session) {
                    goes_on(&core, tx, session, until)?;
                }
            }
            Ok(())
        });
        refreshed.await
    }

    /// Lists `peer` as the installation by which the device of `caller` comes
    /// through the link, in the place of the one it had before, and says whether
    /// it is: one that is another device's, whoever's that is and however it
    /// stands, stays so, and this one draws itself another. What is heard of an older
    /// connection after a later one has said another is refused.
    pub async fn tunnel(&self, caller: &PersonCaller, peer: PeerKey) -> Result<bool, Refusal> {
        let device = caller.device().ok_or(NOT_LET_IN)?.clone();
        let (core, person) = (self.core.clone(), caller.person());
        let listed = self.core.store.write(Lane::Control, move |tx| {
            let rows = core.rows(tx);
            if device.going.is_over(tx.now()) || !stands(&rows, device.kid, person)? {
                return Err(NOT_LET_IN);
            }
            link::comes_by(&core, tx, &peer, person, (device.kid, device.nth))
        });
        listed.await
    }

    /// Hears that the device of `caller` has the home's ways of `at`
    /// (`ways::Ways::told`).
    pub fn has_ways(&self, caller: &PersonCaller, at: u64) {
        let device = caller.device();
        if let Some(device) = device.filter(|it| !it.going.revoked.is_cancelled()) {
            self.core.connections.ways.send_modify(|said| {
                if said.of == Some(at) {
                    said.by.insert(device.kid);
                }
            });
        }
    }

    /// Says that the channel of `caller`'s device closed. With the last of
    /// a device's channels at an address, the sessions it unlocked there end,
    /// and so does what it had begun to unlock there.
    pub async fn closed(&self, caller: &PersonCaller) -> Result<(), Refusal> {
        let Some(device) = caller.device().cloned() else {
            return Ok(());
        };
        let (core, person) = (self.core.clone(), caller.person());
        let closed = self.core.store.write(Lane::Control, move |tx| {
            if core.connections.close(&device) {
                core.rows_mut(tx).set_device_here(&device.kid, tx.now().0)?;
                let home = device.home.clone();
                core.unlocking.end(tx, device.kid, move |_, at| *at == home);
                end_sessions_where(&core, tx, person, |it| device.unlocked(it))?;
            }
            Ok(())
        });
        closed.await
    }
}
