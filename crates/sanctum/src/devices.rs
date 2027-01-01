// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A person's devices: how each is let in, signs in for them, opens a
//! session in the browser beside it, and is let in no more.
//!
//! A device says hello over its own channel and signs this home's sign-in
//! request with its key. One whose account comes to the home with it is let
//! in at once. Any other waits for its person, who answers it from a session
//! of theirs. One that is let in has a certificate, and proves its key on
//! every connection. What it may do ends in the commit that ends the device.

use std::sync::{Arc, Mutex, MutexGuard, OnceLock, PoisonError};

use arca::{Head, Lane, Store, WallTime, WriteTx};
use ed25519_dalek::SigningKey;
use prima::confirm::{Detail, Record};
use prima::device::came::Came;
use prima::device::cert::{Certificate, Held, Terms};
use prima::device::hello;
use prima::device::proof::{Binding, Challenge, NONCE_BYTES, Proof, Purpose};
use prima::device::unlock::{SESSION_LIFETIME_MS, TICKET_BYTES, Ticket, Unredeemed};
use prima::device::wire::{Admission, Hello, MAX_DISPLAY_NAME_BYTES, Standing, is_name};
use prima::device::{Id, shown_code};
use prima::digest::Digest;
use prima::identity::grammar::Home;
use prima::identity::sign_in::{DeviceAnswer, Request};
use prima::identity::{Key, State};
use prima::json;
use prima::link::PeerKey;
use prima::secret::Secret;
use prima::task::Token;
use prima::words::abridged;
use prima::{
    AthanorId, Class, Ingress, OpDecl, Operation, PersonId, Reason, Refusal, SessionId, Stage,
};

use crate::called::quoted;
use crate::cards::{Also, Arguments};
use crate::deck;
use crate::gate::{Ends, Found, Going, PersonCaller};
use crate::handlers::elsewhere;
use crate::link;
use crate::live::whose;
use crate::ops::system::{AnsweredOn, AnsweredOnKind};
use crate::ops::{PairingReadmit, PairingRemove};
use crate::people::{
    Arrival, Curves, Drawn, NewSession, Reading, SESSIONS, Signs, draw, end_session,
    end_sessions_where, held_of, keep, known_by, reading, setup_known_by, sign_in_at,
    ticket_known_by,
};
use crate::rates::{Client, Counted, Kind, Tried};
use crate::rows::{DeviceRow, DeviceState, EndedBy, Kept, PersonRow, SessionRow};
use crate::shared_threads::rises_for;
use crate::tables::{Rows, RowsMut};
use crate::{Admitted, Core, entropy};

/// Rises when a device asks to be let in, is answered, or is let in no more.
/// Whoever holds the channel of one that waits asks again whether it is let
/// in (`Devices::settled`).
pub const DEVICES: Head = Head::new("sanctum.device.changed");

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
const NOT_LET_IN: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("device_not_let_in"),
    "This CYFR does not let this device in.",
);
/// Said to a device that a restore put out, and to its person as they let it
/// back in, until the home has read their account since: its key may have
/// been taken away meanwhile.
const UNREAD_SINCE: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("account_unread_since"),
    "This CYFR was restored and has not read your account since. This device waits until it has.",
);
/// What a device that waits shows its person: where they answer for it.
const LET_IT_IN: &str = "This device waits for you. Open this CYFR in a browser or on another device of yours, and let it in under Security.";
/// The same where it brought an invitation, which lets in nobody who is here.
const LET_IT_IN_YOURSELF: &str = "You are in this CYFR already, so your invitation was not used. This device waits for you. Open this CYFR in a browser or on another device of yours, and let it in under Security.";
/// The same of one that a restore put out.
const LET_IT_BACK_IN: &str = "This CYFR was restored, so this device waits for you. Open this CYFR in a browser or on another device of yours, and let it back in under Security.";
/// What a card says that is signed for with a passkey alone, under this name.
const BY_PASSKEY: &str = "confirm_with";
const WITH_PASSKEY: &str = "Your passkey alone: a restore put this device out";
/// Said to a device that calls itself what its person could not be shown,
/// wherever it stands with the home. What the home calls it stays.
const NOT_A_NAME: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("device_name_not_shown"),
    "This device's name is empty, too long or holds characters that cannot be shown. Rename it and try again.",
);
/// Said to a device that proved its key and is let in: it asks for another
/// certificate (`Devices::renew`), and nothing else of it is wrong.
const RENEW: Refusal = Refusal::new(
    Class::Stale,
    Reason::new("certificate_not_good"),
    "This device's certificate is to be renewed.",
);
/// The same reasons as a person is told them of a device they name.
pub(crate) const NO_DEVICE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("device_not_found"),
    "There is no such device of yours.",
);
const NOT_UNLOCKED: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("ticket_refused"),
    "That did not unlock CYFR here. Unlock it on your device again.",
);
const UNPROVEN: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("proof_refused"),
    "Your device did not prove its key. Try again.",
);
const NO_DEVICE_CALLS: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("not_a_device"),
    "Only a device of yours can do this.",
);
/// Nobody can say which key let the device in.
const NO_SIGNER: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("nobody_signed_in"),
    "Sign in to answer for a device.",
);
/// Something of the home's own that no document can say.
const UNWRITABLE: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("device_document_unwritable"),
    "Something went wrong.",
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

/// The public half of the device key `kid`, where the account lists it as a
/// device's.
pub(crate) fn key_of(account: &State, kid: &Digest) -> Option<[u8; 32]> {
    match account.key(kid)? {
        Key::Device { public } => Some(*public),
        Key::Passkey { .. } => None,
    }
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
    pub(crate) going: Arc<Going>,
}

impl Connection {
    /// A connection of the device whose key is `key` at `home`, which ends by
    /// itself at `until`.
    pub(crate) fn of(key: [u8; 32], home: Home, until: WallTime) -> Self {
        Self {
            kid: Key::Device { public: key }.kid(),
            key,
            home,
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

/// The connections that go on, for whoever ends a device to end them.
#[derive(Default)]
pub(crate) struct Connections(Mutex<Vec<Connection>>);

impl Connections {
    /// Keeps `connection` until its certificate's end, by the commit of the
    /// `tx` that let the device in: a later one that ends the device finds
    /// it.
    pub(crate) fn begin(self: &Arc<Self>, tx: &WriteTx<'_>, connection: Connection) {
        let (connections, now) = (self.clone(), tx.now());
        tx.after_commit(move || {
            let mut held = lock(&connections.0);
            held.retain(|it| !it.going.is_over(now));
            held.push(connection);
        });
    }

    /// Whether the device `kid` is connected.
    pub(crate) fn has(&self, kid: &Digest) -> bool {
        let held = lock(&self.0);
        held.iter()
            .any(|it| it.kid == *kid && !it.going.revoked.is_cancelled())
    }

    /// Whether `connection` was the last of its device at its address, now
    /// that it is over.
    fn close(&self, connection: &Connection) -> bool {
        connection.going.over.cancel();
        let mut held = lock(&self.0);
        held.retain(|it| !Arc::ptr_eq(&it.going, &connection.going));
        !held
            .iter()
            .any(|it| it.kid == connection.kid && it.home == connection.home)
    }

    /// Ends every connection of the device `kid`, by the commit of `tx`.
    fn end(self: &Arc<Self>, tx: &WriteTx<'_>, kid: Digest) {
        let connections = self.clone();
        tx.after_commit(move || {
            lock(&connections.0).retain(|it| {
                if it.kid == kid {
                    it.going.over.cancel();
                }
                it.kid != kid
            });
        });
    }
}

/// A ticket that waits for the browser, and whose session it begins.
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

    /// Ends every step of the device `kid`, or that of the one session `of`,
    /// by the commit of `tx`, and says whether there is any.
    fn end(self: &Arc<Self>, tx: &WriteTx<'_>, kid: Digest, of: Option<Id>) -> bool {
        let is = move |session: Option<&Id>| of.is_none() || session == of.as_ref();
        let challenged = {
            let is = is.clone();
            move |(by, challenge): &(Digest, Challenge)| *by == kid && is(challenge.session())
        };
        let ticketed = move |it: &Ticketed| {
            it.connection.kid == kid && is(Id::parse(&it.session.to_string()).as_ref())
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

/// Lets `device` in no more, in `tx`, which ended `by` that: its certificate is
/// gone, and so are its sessions with what was opened in them, its connections
/// and whatever it had begun to unlock.
fn end(
    core: &Arc<Core>,
    tx: &WriteTx<'_>,
    mut device: DeviceRow,
    by: Option<EndedBy>,
) -> Result<(), Refusal> {
    let (rows, kid) = (core.rows_mut(tx), device.kid);
    (device.certificate, device.signer, device.suspended) = (None, None, false);
    (device.state, device.at) = (DeviceState::Removed, tx.now().0);
    device.ended_by = by;
    rows.set_device(&device)?;
    end_sessions_where(core, tx, device.person, |it| it.device == Some(kid))?;
    core.connections.end(tx, kid);
    core.unlocking.end(tx, kid, None);
    rows.signal(DEVICES);
    core.link.changed(tx);
    Ok(())
}

/// The key that let `device` in, for one that ends with it.
pub(crate) fn with_its_key(rows: &Rows<'_, '_>, device: &DeviceRow) -> Kept<Option<EndedBy>> {
    let Some(signer) = &device.signer else {
        return Ok(None);
    };
    let of = rows.device(signer)?.map(|it| it.name);
    Ok(Some(EndedBy::Key(of)))
}

/// Ends every device of `person` that waits, is let in or is suspended, and
/// that `ends` says. What each ended by is what `by` says.
pub(crate) fn end_where(
    core: &Arc<Core>,
    tx: &WriteTx<'_>,
    person: PersonId,
    ends: impl Fn(&DeviceRow) -> bool,
    by: impl Fn(&Rows<'_, '_>, &DeviceRow) -> Kept<Option<EndedBy>>,
) -> Result<(), Refusal> {
    let rows = core.rows(tx);
    for device in rows.devices_of(person)? {
        if !device.is_out() && ends(&device) {
            let by = by(&rows, &device)?;
            end(core, tx, device, by)?;
        }
    }
    Ok(())
}

/// Lists no installation any more of a device of `person`'s whose own key their
/// account, as `state` has it, does not list: nobody can let that back in, and
/// the computer may have another key by now.
pub(crate) fn gone_for_good(rows: &RowsMut<'_, '_>, person: PersonId, state: &State) -> Kept<()> {
    for device in rows.devices_of(person)? {
        if key_of(state, &device.kid).is_none() {
            rows.drop_link_peers_by(&device.kid, None)?;
        }
    }
    Ok(())
}

/// Lets `device` in, on the word of whoever signed with `signer`, and issues
/// its certificate.
fn admit(
    core: &Core,
    rows: &RowsMut<'_, '_>,
    person: &PersonRow,
    device: &mut DeviceRow,
    (signer, home): (Digest, &Home),
    now: u64,
) -> Result<Certificate, Refusal> {
    device.signer = Some(signer);
    (device.state, device.at) = (DeviceState::Admitted, now);
    (device.put_out, device.suspended, device.ended_by) = (false, false, None);
    rows.signal(DEVICES);
    certify(core, rows, person, device, home, now)
}

/// Issues `device`, which is let in, a certificate good at `home`, in the
/// place of the one it had. A key its account does not list has none.
fn certify(
    core: &Core,
    rows: &RowsMut<'_, '_>,
    person: &PersonRow,
    device: &mut DeviceRow,
    home: &Home,
    now: u64,
) -> Result<Certificate, Refusal> {
    let account = held_of(person)?;
    key_of(&account, &device.kid).ok_or(NOT_LET_IN)?;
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

/// The key that signs for whoever makes `call`, and the address they are at:
/// the one that opened their session, or their device's own.
fn signs_for<O: Operation>(
    rows: &Rows<'_, '_>,
    call: &Admitted<O>,
) -> Result<(Digest, Home), Refusal> {
    if let Some(device) = call.device() {
        return Ok((device.kid, device.home.clone()));
    }
    let session = call.session().ok_or(NO_SIGNER)?;
    let session = rows.session(session.id())?.ok_or(NO_SIGNER)?;
    let home = Home::parse(&session.address).ok_or(NO_SIGNER)?;
    Ok((session.signer, home))
}

/// `person`'s device that they name `named`, however it stands. One that is
/// anyone else's is there no more than one nobody has.
fn theirs(rows: &Rows<'_, '_>, person: PersonId, named: &str) -> Result<DeviceRow, Refusal> {
    let kid = Digest::parse(named).map_err(|_| NO_DEVICE)?;
    let device = rows.device(&kid)?.filter(|row| row.person == person);
    device.ok_or(NO_DEVICE)
}

/// The same where `state` is how it has to stand. One that stands otherwise
/// is not there either.
fn named(
    rows: &Rows<'_, '_>,
    person: PersonId,
    named: &str,
    state: DeviceState,
) -> Result<DeviceRow, Refusal> {
    let device = theirs(rows, person, named)?;
    (device.state == state).then_some(device).ok_or(NO_DEVICE)
}

/// `person`'s device that they name `named`, where removing it takes
/// anything away: it is let in, or is suspended.
fn removable(rows: &Rows<'_, '_>, person: PersonId, named: &str) -> Result<DeviceRow, Refusal> {
    let device = theirs(rows, person, named)?;
    let is_in = device.state == DeviceState::Admitted;
    (is_in || device.suspended)
        .then_some(device)
        .ok_or(NO_DEVICE)
}

/// The same for one that is to be let in, whose account still lists its key.
/// Of one that a restore put out, what the snapshot knew of the account does
/// not say so.
fn listed(
    rows: &Rows<'_, '_>,
    person: PersonId,
    device: &str,
    state: DeviceState,
) -> Result<(PersonRow, DeviceRow), Refusal> {
    let device = named(rows, person, device, state)?;
    let person = rows.person(person)?.ok_or(NO_DEVICE)?;
    key_of(&held_of(&person)?, &device.kid).ok_or(NO_DEVICE)?;
    if device.unread {
        return Err(UNREAD_SINCE);
    }
    Ok((person, device))
}

/// Lets in, for `call`, the device its person names `device`, which stands
/// as `from`.
pub(crate) fn lets_in<O: Operation>(
    core: &Core,
    tx: &WriteTx<'_>,
    call: &Admitted<O>,
    device: &str,
    from: DeviceState,
) -> Result<(), Refusal> {
    let rows = core.rows_mut(tx);
    let (signer, home) = signs_for(&rows, call)?;
    let (person, mut device) = listed(&rows, call.person(), device, from)?;
    let signed = (signer, &home);
    admit(core, &rows, &person, &mut device, signed, tx.now().0).map(drop)
}

/// Removes the device `found`'s person names `device`: it is let in no more,
/// and comes back by nothing but their letting it in. The installation it said
/// hello through stays listed for it, and is its way back.
pub(crate) fn removes(
    core: &Arc<Core>,
    tx: &WriteTx<'_>,
    found: &Found,
    device: &str,
) -> Result<(), Refusal> {
    let rows = core.rows(tx);
    let device = removable(&rows, found.person, device)?;
    let by = deck::answered_on(&rows, found)?.map(EndedBy::Person);
    end(core, tx, device, by)
}

/// Refuses the device `found`'s person names `device`, which waits for them.
pub(crate) fn refuses(
    core: &Arc<Core>,
    tx: &WriteTx<'_>,
    found: &Found,
    device: &str,
) -> Result<(), Refusal> {
    let rows = core.rows(tx);
    let device = named(&rows, found.person, device, DeviceState::Waiting)?;
    let by = deck::answered_on(&rows, found)?.map(EndedBy::Person);
    end(core, tx, device, by)
}

/// Where its person did something, as a sentence goes on with it.
fn place(on: &AnsweredOn) -> String {
    match on.kind {
        AnsweredOnKind::Device => format!("on {}", quoted(&on.name)),
        AnsweredOnKind::Browser => format!("in a browser at {}", on.name),
        AnsweredOnKind::Chat => format!("in {}", on.name),
    }
}

/// The key of the device that is called so, or of a passkey, as a sentence
/// begins with it.
fn key(of: Option<&str>) -> String {
    of.map_or_else(
        || "The passkey".to_owned(),
        |name| format!("The key of {}", quoted(name)),
    )
}

/// How long `ms` is, to whoever reads it at a glance.
fn lasting(ms: u64) -> String {
    let minutes = ms / 60_000;
    let (many, of) = match minutes {
        0 => return "less than a minute".to_owned(),
        1..60 => (minutes, "minute"),
        60..1_440 => (minutes / 60, "hour"),
        _ => (minutes / 1_440, "day"),
    };
    format!("{many} {of}{}", if many == 1 { "" } else { "s" })
}

/// Why a device that `ended` so is let in no more, and how its person lets it
/// back in, for whoever has just proved its key. Its app shows the first
/// `MAX_SAID_CHARS` of that: an address in it takes no more room than a name
/// may, so that the way back is always whole.
fn let_out(ended: Option<&EndedBy>) -> Refusal {
    const BACK: &str = "Open Security in a browser or on another device, and press “Let back in”.";
    let why = match ended {
        None => "This device is let in here no more.".to_owned(),
        Some(EndedBy::Person(on)) => {
            let name = abridged(&on.name, MAX_DISPLAY_NAME_BYTES);
            let on = place(&AnsweredOn { name, ..on.clone() });
            format!("This device was removed here, {on}.")
        }
        Some(EndedBy::Key(None)) => {
            "The passkey that let this device in is gone from your account.".to_owned()
        }
        Some(EndedBy::Key(Some(name))) => format!(
            "{} let this device in, and its key is gone from your account.",
            quoted(name)
        ),
    };
    Refusal {
        message: format!("{why} {BACK}").into(),
        ..NOT_LET_IN
    }
}

/// Whether the device `person` names `device` was removed, for a call that is
/// made again.
pub(crate) fn is_removed(
    rows: &Rows<'_, '_>,
    person: PersonId,
    device: &str,
) -> Result<bool, Refusal> {
    match theirs(rows, person, device) {
        Ok(device) => Ok(device.is_out()),
        Err(why) if why == NO_DEVICE => Ok(false),
        Err(why) => Err(why),
    }
}

/// Whether the device `person` names `device` stands as `state`, for a call
/// that is made again.
pub(crate) fn is(
    rows: &Rows<'_, '_>,
    person: PersonId,
    device: &str,
    state: DeviceState,
) -> Result<bool, Refusal> {
    match named(rows, person, device, state) {
        Ok(_) => Ok(true),
        Err(why) if why == NO_DEVICE => Ok(false),
        Err(why) => Err(why),
    }
}

/// The code of the device that a call of `decl` is on, first on its card: by it
/// its person finds one that is not let in, and its app shows it. The whole key
/// stands under it. Its detail is not named `code`: what is named so may open
/// something, and no card shows it (`prima::confirm`).
pub(crate) fn code(decl: &OpDecl, asked: Arguments<'_>) -> Option<Also> {
    let on = decl.resource.filter(|of| of.kind == "device")?;
    let kid = asked.get(on.arg).and_then(json::Value::as_text)?;
    let kid = Digest::parse(kid).ok()?;
    Some(Also::says("compared_as", "Code", shown_code(&kid)))
}

/// What a confirmation shows of the device it is for, beside the id of its
/// key: the name its person let it in by, and what it calls itself since,
/// where that is another. The key says which device it is, so a name that
/// cannot be shown is left out and keeps nobody from signing. Of one that a
/// restore put out it says that a passkey alone lets it back in, which holds
/// whoever answers the card to one (`is_by_passkey`).
/// Of one that was removed it says when that was, and where, since whoever asks
/// for it back may be the one it was removed for; and of one that is to go which
/// browsers stay. It is asked `at` a session, where its person is in one, and a
/// time. Nothing for any other operation, and nobody is asked to sign for a
/// device there is none of.
pub(crate) fn confirming(
    rows: &Rows<'_, '_>,
    person: PersonId,
    at: (Option<SessionId>, u64),
    decl: &OpDecl,
    asked: Arguments<'_>,
) -> Result<Vec<Also>, Refusal> {
    let device = asked.get("device").and_then(json::Value::as_text);
    let device = device.unwrap_or_default();
    let found = if decl.name == PairingReadmit::NAME {
        listed(rows, person, device, DeviceState::Removed).map(|(_, device)| device)
    } else if decl.name == PairingRemove::NAME {
        removable(rows, person, device)
    } else {
        return Ok(Vec::new());
    };
    let found = found.map_err(|why| why.at(Stage::Fresh))?;
    let (first, last) = match decl.name == PairingRemove::NAME {
        true => (browsers(rows, person, at)?, let_in_by(rows, &found)?),
        false => (Some(removed(&found, at.1)), None),
    };
    let names = [
        ("name", "Name", Some(found.name)),
        ("calls_itself", "Calls itself now", found.calls_itself),
    ];
    let shown = names.into_iter().filter_map(|(name, label, value)| {
        let value = value.filter(|value| is_name(value))?;
        Some(Also::says(name, label, value))
    });
    let by_passkey = (decl.name == PairingReadmit::NAME && found.put_out)
        .then(|| Also::says(BY_PASSKEY, "Confirm with", WITH_PASSKEY));
    Ok(shown.chain(first).chain(last).chain(by_passkey).collect())
}

/// When `device` was let in no more, by `now`, and where its person did that.
fn removed(device: &DeviceRow, now: u64) -> Also {
    let since = lasting(now.saturating_sub(device.at));
    let said = match &device.ended_by {
        Some(EndedBy::Person(on)) => {
            format!(
                "You removed it {}, {since} before this was asked.",
                place(on)
            )
        }
        Some(EndedBy::Key(of)) => {
            let key = key(of.as_deref());
            format!(
                "{key}, which had let it in, went from your account {since} before this was asked."
            )
        }
        None => format!("It has not been let in for {since}."),
    };
    Also::says("removed", "Removed", said)
}

/// The browsers that `person` is signed in to by themselves, but for the one they
/// are `at`: whichever device goes, these stay. Of none of them
/// does the home know on which computer it is.
fn browsers(
    rows: &Rows<'_, '_>,
    person: PersonId,
    at: (Option<SessionId>, u64),
) -> Result<Option<Also>, Refusal> {
    let mut stay = elsewhere(rows, person, at)?;
    stay.retain(|it| it.device.is_none());
    let (many, one) = match stay.len() {
        0 => return Ok(None),
        1 => ("1 browser".to_owned(), "it"),
        many => (format!("{many} browsers"), "one of them"),
    };
    let said = format!(
        "{many} where you signed in with a passkey. This CYFR cannot tell whether {one} is on this device. To be safe, press “Sign out everywhere else”, under Security."
    );
    Ok(Some(Also::says("stays", "Stays signed in", said)))
}

/// The devices that `device` let in, for the card that removes it: they stay,
/// whoever had it by then. However many they are, the card has room for them.
fn let_in_by(rows: &Rows<'_, '_>, device: &DeviceRow) -> Kept<Option<Also>> {
    const MOST: usize = 5;
    let mut its = rows.devices_of(device.person)?;
    its.retain(|it| it.signer == Some(device.kid) && it.kid != device.kid);
    if its.is_empty() {
        return Ok(None);
    }
    let named: Vec<_> = its.iter().take(MOST).map(|it| quoted(&it.name)).collect();
    let more = match its.len().saturating_sub(MOST) {
        0 => String::new(),
        more => format!(" and {more} more"),
    };
    let stay = "They stay let in. Remove what is not yours too.";
    let said = format!("{}{more}. {stay}", named.join(", "));
    Ok(Some(Also::says("let_in", "Let in from it", said)))
}

/// How the device stands that the change of `record` was for, which nobody
/// signed: as it did, unless its person did the same elsewhere meanwhile.
/// Nothing for any other change.
pub(crate) fn stands_now(rows: &Rows<'_, '_>, record: &Record) -> Kept<Option<String>> {
    let removes = record.operation == PairingRemove::NAME;
    if !removes && record.operation != PairingReadmit::NAME {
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
    let still = if is_in == removes { "still " } else { "" };
    let not = if is_in { "" } else { "not " };
    Ok(Some(format!("{name} is {still}{not}let in here.")))
}

/// Whether the change of `record` is signed for with a passkey alone, as its
/// card says: no device's key does for it.
pub(crate) fn is_by_passkey(record: &Record) -> bool {
    record.preview.details.contains_key(BY_PASSKEY)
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
    if core.unlocking.end(tx, device.kid, Some(session.clone())) {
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
    kid: Digest,
    account: String,
    name: String,
    /// The hash of the invitation's code it brought.
    invitation: Option<Digest>,
    /// The digest of the setup token it brought. One spelled as none is
    /// kept as what no token hashes to, and opens nothing.
    setup: Option<Digest>,
    /// How it came, as the home sees it: by which installation through the
    /// link, if by one. What it signs names the same.
    came: Came,
    request: Request,
    home: Home,
    ingress: Ingress,
}

impl Asking {
    /// What the device signs to say who it is.
    pub fn request(&self) -> &Request {
        &self.request
    }
}

/// A device that proved its key and waits for its person's answer, for
/// whoever has its channel.
#[must_use]
pub struct Waits {
    /// What it shows its person meanwhile: where they answer for it.
    pub message: &'static str,
    kid: Digest,
    pub(crate) person: PersonId,
    peer: Option<PeerKey>,
    home: Home,
    ingress: Ingress,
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
    /// Its person is asked. It is not let in until they say so.
    Waits(Waits),
}

/// Begins the connection of `device`, which `tx` lets in, until
/// `certificate` ends.
fn connected(
    core: &Core,
    tx: &WriteTx<'_>,
    device: &DeviceRow,
    (certificate, is_new): (Certificate, bool),
    (home, ingress): (&Home, Ingress),
) -> Result<LetIn, Refusal> {
    let person = core.rows(tx).person(device.person)?.ok_or(NOT_LET_IN)?;
    let key = key_of(&held_of(&person)?, &device.kid).ok_or(NOT_LET_IN)?;
    let terms = certificate.terms();
    let standing = Standing {
        client_id: terms.client_id.clone(),
        athanor: terms.athanor.clone(),
        expires_at: terms.expires_at,
    };
    let connection = Connection::of(key, home.clone(), WallTime(terms.expires_at));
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
/// kept as it was just read first, so a device whose own key is gone from
/// it, or the key that let it in, stands under none.
fn stood(
    core: &Arc<Core>,
    tx: &WriteTx<'_>,
    proving: &Proving,
    reading: &Reading,
) -> Result<(DeviceRow, (Certificate, bool)), Refusal> {
    let (rows, now) = (core.rows_mut(tx), tx.now());
    let (person, _) = let_in(&rows, proving.kid)?;
    keep(core, tx, person.id, reading)?;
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
    core: Arc<Core>,
    client: Client,
    /// The installation whoever has the channel came through the link by.
    peer: Option<PeerKey>,
}

impl Devices {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        let (client, peer) = (Client::default(), None);
        Self { core, client, peer }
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

    /// Takes the hello of a device the home has no certificate of, and asks
    /// it to sign in at `origin`, where it reached the home. What it brings
    /// to be let in by, the home's setup token or an invitation's code, is
    /// held to the home's rows once it has signed, as a browser's is. One
    /// that calls itself what its person could not be shown is refused,
    /// whether or not it is known.
    pub fn hello(&self, origin: &str, ingress: Ingress, hello: Hello) -> Result<Asking, Refusal> {
        if !is_name(&hello.display_name) {
            return Err(NOT_A_NAME);
        }
        let request = sign_in_at(&self.core, origin)?;
        let came = Came::to(&request.audience, self.peer, hello.reads).ok_or(NOT_LET_IN)?;
        let (invitation, setup) = match &hello.admission {
            Some(Admission::Invitation(code)) => (Some(known_by(code)), None),
            Some(Admission::Setup(token)) => {
                let closed = Digest::of(&[]);
                (None, Some(setup_known_by(token).unwrap_or(closed)))
            }
            None => (None, None),
        };
        Ok(Asking {
            kid: hello.kid,
            account: hello.identifier.to_string(),
            name: hello.display_name,
            invitation,
            setup,
            came,
            home: request.audience.clone(),
            request,
            ingress,
        })
    }

    /// Takes the device's answer to what it was asked to sign. Whoever
    /// begins here with it is let in as they would be at a browser, and
    /// their device with them, on the word of its own key. The device of
    /// someone the home knows waits for them, unless it is let in already:
    /// then it has another certificate.
    ///
    /// A device a declared restore suspended waits for its person, whichever way
    /// it comes and whatever it brings. Until the account was read since the
    /// restore it does not even wait. The installation it said hello through
    /// before is kept for it, and is theirs as it was once they let it back in.
    /// Nobody else, and no other device of theirs, is let in through that key by
    /// anything: what somebody new brought, as an invitation, is good at
    /// another.
    pub async fn answer(&self, asking: Asking, answer: &DeviceAnswer) -> Result<Greeted, Refusal> {
        let core = &self.core;
        let brought = match (&asking.invitation, &asking.setup) {
            (Some(_), _) => Some(Kind::Invitation),
            (None, Some(_)) => Some(Kind::Setup),
            (None, None) => None,
        };
        let tries = [Some(Kind::Device), brought].into_iter().flatten();
        let tries = tries.map(|kind| Tried::from(self.client, kind));
        core.count(&Vec::from_iter(tries))?;
        let reading = reading(core, &asking.account, &asking.home).await?;
        let now = core.store.now().0;
        let request = &asking.request;
        let signer = hello::verify(
            answer,
            (request, &asking.came),
            &reading.state,
            now,
            &Curves,
        );
        let is_its = signer.is_ok_and(|key| key.kid() == asking.kid);
        if !is_its {
            return Err(NOT_LET_IN);
        }
        let arrival = Arrival {
            account: asking.account.clone(),
            reading,
            signer: asking.kid,
            invitation: asking.invitation,
            setup: asking.setup,
            // The installation is listed with the device, once that is let
            // in.
            peer: None,
            ids: [entropy::bytes()?, entropy::bytes()?],
        };
        let held = core.clone();
        let greeted = core.store.write(Lane::Normal, move |tx| {
            let (id, begins) = arrival.lets_in(&held, tx)?;
            let (rows, now) = (held.rows_mut(tx), tx.now());
            let person = rows.person(id)?.ok_or(NOT_LET_IN)?;
            let at = (&asking.home, asking.ingress);
            // Whom the installation is kept for, if its device is not let in.
            let kept = match asking.came.peer() {
                Some(peer) => link::kept_for(&rows, peer)?,
                None => None,
            };
            if kept.is_some_and(|row| {
                row.person != id || row.suspended && row.device != Some(asking.kid)
            }) {
                return Err(if begins { link::ANOTHERS } else { NOT_LET_IN });
            }
            let known = rows.device(&asking.kid)?;
            let its = known.as_ref().filter(|row| row.person == id);
            let returning = its.filter(|row| row.suspended);
            if returning.is_some_and(|row| row.unread) {
                return Err(UNREAD_SINCE);
            }
            let returns = returning.is_some();
            let is_new = known.is_none();
            let waited = its.is_some_and(|row| row.state == DeviceState::Waiting);
            let mut device = known.unwrap_or(DeviceRow {
                kid: asking.kid,
                person: id,
                name: String::new(),
                calls_itself: None,
                certificate: None,
                signer: None,
                state: DeviceState::Waiting,
                put_out: false,
                suspended: false,
                unread: false,
                at: now.0,
                ended_by: None,
            });
            if device.person != id {
                return Err(NOT_LET_IN);
            }
            if device.state == DeviceState::Removed && !returns {
                return Err(let_out(device.ended_by.as_ref()));
            }
            // By the link none waits that nobody expects there.
            if let Some(peer) = asking.came.peer()
                && device.state != DeviceState::Admitted
                && !begins
                && !link::hears(&held, &rows, peer, (&person.account, id), now.0)?
            {
                return Err(NOT_LET_IN);
            }
            // Its person knows it by the name they let it in by, and whatever it
            // calls itself later is told beside that.
            if device.state == DeviceState::Waiting {
                device.name = asking.name;
            } else {
                device.calls_itself = Some(asking.name).filter(|name| *name != device.name);
            }
            if is_new {
                rows.add_device(&device)?;
            }
            let issued = match device.state {
                DeviceState::Admitted => certify(&held, &rows, &person, &mut device, at.0, now.0)?,
                DeviceState::Waiting if begins => {
                    let signed = (device.kid, at.0);
                    admit(&held, &rows, &person, &mut device, signed, now.0)?
                }
                DeviceState::Waiting | DeviceState::Removed => {
                    rows.set_device(&device)?;
                    rows.signal(DEVICES);
                    if let Some(peer) = asking.came.peer() {
                        link::waits_at(&held, tx, peer, (&person, device.kid, waited))?;
                    }
                    let message = match asking.invitation {
                        _ if returns => LET_IT_BACK_IN,
                        Some(_) => LET_IT_IN_YOURSELF,
                        None => LET_IT_IN,
                    };
                    return Ok(Greeted::Waits(Waits {
                        message,
                        kid: device.kid,
                        person: id,
                        peer: asking.came.peer().copied(),
                        home: asking.home,
                        ingress: asking.ingress,
                    }));
                }
            };
            if let Some(peer) = asking.came.peer() {
                link::came_through(&held, tx, peer, id, Some(device.kid))?;
            }
            let let_in = connected(&held, tx, &device, (issued, true), at)?;
            Ok(Greeted::LetIn(Box::new(let_in)))
        });
        greeted.await
    }

    /// Whether the person of a device that waits has answered it: it is let
    /// in, or none while it waits still. One they refused or removed is
    /// refused.
    pub async fn settled(&self, waits: &Waits) -> Result<Option<LetIn>, Refusal> {
        let core = self.core.clone();
        let (kid, of, peer) = (waits.kid, waits.person, waits.peer);
        let (home, ingress) = (waits.home.clone(), waits.ingress);
        let settled = self.core.store.write(Lane::Control, move |tx| {
            let (rows, now) = (core.rows_mut(tx), tx.now());
            if let Some(row) = rows.device(&kid)?.filter(|row| row.person == of)
                && (row.state == DeviceState::Waiting || row.suspended)
            {
                return Ok(None);
            }
            let (person, mut device) = let_in(&rows, kid)?;
            if person.id != of {
                return Err(NOT_LET_IN);
            }
            // The one its person's answer issued is good where they were.
            let issued = match good_at(&core, &device, &home, now.0)? {
                Some(certificate) => certificate,
                None => certify(&core, &rows, &person, &mut device, &home, now.0)?,
            };
            if let Some(peer) = &peer {
                link::came_through(&core, tx, peer, of, Some(kid))?;
            }
            let at = (&home, ingress);
            connected(&core, tx, &device, (issued, true), at).map(Some)
        });
        settled.await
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
                let key = key_of(&held_of(&person)?, &device.kid).ok_or(NOT_LET_IN)?;
                Ok::<_, Refusal>((person.account, binding(&home, athanor.id, &kid, key)?))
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
        })
    }

    /// Lets a device in that proved its key. Its account is read again
    /// first, so a device whose own key is gone from it, or the key that let
    /// it in, is let in no more. The certificate it connects under is the
    /// one the home last issued it.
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
            let at = (&proving.home, proving.ingress);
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

    /// Redeems a device's one-use ticket for a browser session. The browser
    /// must post it at the origin where the device requested it.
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
        let opened = self.core.store.write(Lane::Normal, move |tx| {
            let (rows, now) = (core.rows_mut(tx), tx.now());
            let found = core.unlocking.redeemed(&posted, now.0);
            let ticketed = found.ok_or(NOT_UNLOCKED)?;
            let Ticketed {
                session,
                person,
                connection,
                ..
            } = ticketed;
            let is_in = match let_in(&rows, connection.kid) {
                Ok((owner, _)) => owner.id == person,
                Err(why) if why == NOT_LET_IN => false,
                Err(why) => return Err(why),
            };
            if !is_in || connection.home != home || connection.going.is_over(now) {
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
                signer: connection.kid,
                ingress,
                device: Some(connection.kid),
                opened_at: now.0,
                expires_at: ends.min(connection.expires_at().0),
                ended: false,
            };
            rows.add_session(&row)?;
            rises_for(&rows, person, SESSIONS)?;
            crate::names::arrives(&core, tx, person)?;
            let (sessions, expires_at) = (core.sessions.clone(), WallTime(row.expires_at));
            tx.after_commit(move || sessions.begin(row.id, expires_at));
            Ok(expires_at)
        });
        Ok(NewSession {
            expires_at: opened.await?,
            token: Secret::new(said),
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
            for mut session in rows.sessions_of(person)? {
                let ends = session.expires_at;
                if device.unlocked(&session) && now.0 < ends && ends < until {
                    session.expires_at = until;
                    rows.set_session(&session)?;
                    let (ends, until) = (WallTime(ends), WallTime(until));
                    core.sessions.extend(tx, session.id, ends, until);
                }
            }
            Ok(())
        });
        refreshed.await
    }

    /// Lists `peer` as the installation by which the device of `caller` comes
    /// through the link, in the place of the one it had before, and says whether
    /// it is: one that is another device's, whoever's that is and however it
    /// stands, stays so, and this one draws itself another.
    pub async fn tunnel(&self, caller: &PersonCaller, peer: PeerKey) -> Result<bool, Refusal> {
        let device = caller.device().ok_or(NOT_LET_IN)?.clone();
        let (core, person) = (self.core.clone(), caller.person());
        let listed = self.core.store.write(Lane::Control, move |tx| {
            let rows = core.rows(tx);
            if device.going.is_over(tx.now()) || !stands(&rows, device.kid, person)? {
                return Err(NOT_LET_IN);
            }
            Ok(link::comes_by(&core, tx, &peer, person, device.kid)?)
        });
        listed.await
    }

    /// Says that the channel of `caller`'s device closed. With the last of
    /// a device's channels at an address, the sessions it unlocked there end.
    pub async fn closed(&self, caller: &PersonCaller) -> Result<(), Refusal> {
        let Some(device) = caller.device().cloned() else {
            return Ok(());
        };
        let (core, person) = (self.core.clone(), caller.person());
        let closed = self.core.store.write(Lane::Control, move |tx| {
            if core.connections.close(&device) {
                core.unlocking.end(tx, device.kid, None);
                end_sessions_where(&core, tx, person, |it| device.unlocked(it))?;
            }
            Ok(())
        });
        closed.await
    }
}

#[cfg(test)]
mod tests {
    use prima::device::MAX_SAID_CHARS;

    use super::*;

    #[test]
    fn an_app_shows_the_way_back_whole_whatever_stands_before_it() {
        let name = "n".repeat(MAX_DISPLAY_NAME_BYTES);
        let address = format!("https://begins.{}ends.example:65535", "a.".repeat(112));
        let on = |kind, name: &String| {
            let name = name.clone();
            Some(EndedBy::Person(AnsweredOn { kind, name }))
        };
        for (ended, says) in [
            (on(AnsweredOnKind::Device, &name), name.as_str()),
            (on(AnsweredOnKind::Browser, &address), "https://begins.a."),
            (
                on(AnsweredOnKind::Browser, &address),
                "a.ends.example:65535.",
            ),
            (Some(EndedBy::Key(Some(name.clone()))), name.as_str()),
            (Some(EndedBy::Key(None)), "The passkey"),
            (None, "no more"),
        ] {
            let told = let_out(ended.as_ref()).message;
            assert!(told.chars().count() <= MAX_SAID_CHARS, "{told}");
            assert!(told.contains(says), "{told}");
            assert!(told.ends_with("press “Let back in”."), "{told}");
        }
    }
}
