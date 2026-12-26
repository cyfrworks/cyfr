// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Signing in, and what is known of whoever did.

use std::collections::{BTreeMap, btree_map};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use arca::{Lane, OutboxRecord, Quota, RecordKind, Store, WallTime, WriteTx};
use p256::ecdsa::signature::Verifier as _;
use prima::b64;
use prima::digest::Digest;
use prima::identity::grammar::{Address, Home};
use prima::identity::sign_in::{
    CHALLENGE_BYTES, DeviceAnswer, LIFETIME_MS, PageAnswer, PasskeyAnswer, Purpose, Request,
    fragment, parse_fragment,
};
use prima::identity::{Entry, State, Verifier};
use prima::json::{self, Value};
use prima::limits::CapacityCeiling;
use prima::secret::{Secret, eq_ct};
use prima::task::BoxFuture;
use prima::{AthanorId, Class, Ingress, PersonId, Reason, Refusal, Revision, SessionId};

use crate::Core;
use crate::entropy;
use crate::gate::{Going, NOBODY, PersonCaller, Session};
use crate::live::whose;
use crate::ports::DirectoryTransport;
use crate::rows::{AthanorRow, AthanorState, PersonRow, SessionRow};

/// How long a session lasts.
const SESSION_MS: u64 = 14 * 24 * 60 * 60 * 1_000;
/// How long an account's keys are believed while its directory cannot be
/// read.
const FRESHNESS_MS: u64 = 24 * 60 * 60 * 1_000;
/// The most sign-ins that wait for their answer at once.
const MAX_WAITING: usize = 1_024;
/// The most pages of one log a reading follows, and the most entries.
const MAX_PAGES: usize = 64;
const MAX_ENTRIES: usize = 4_096;
/// Where on a home what an account signed comes back to: the kernel's own
/// page, which hands a sign-in or a confirmation on.
pub(crate) const RETURN_PATH: &str = "/login";
/// What a person's athanor is called until they name it.
const ATHANOR: &str = "Athanor";

/// Owed when an athanor is made, in its own scope: whoever puts something in
/// every one of them does so now.
pub const ATHANOR_MADE: RecordKind = RecordKind::new("sanctum.athanor.made");

/// Every reason a sign-in or a signature is not believed, said alike.
const REFUSED: Refusal = Refusal::new(
    Class::Unauthenticated,
    Reason::new("signature_refused"),
    "That did not sign you in. Try again.",
);
const NOT_ON_ACCOUNT: Refusal = Refusal::new(
    Class::SetupRequired,
    Reason::new("passkey_not_on_account"),
    "This passkey is not on your account yet. Approve it on a device of yours.",
);
const NOT_ADMITTED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("not_admitted"),
    "This home does not let this account in.",
);
const NOT_AN_ADDRESS: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("not_a_home_address"),
    "This home is not reached there.",
);
const DIRECTORY_UNREAD: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("directory_unread"),
    "Your account's keys could not be read just now.",
);

/// The two curves an account's keys are on.
pub(crate) struct Curves;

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
}

/// What a session's token or an API key is known by here: the digest that is
/// kept of it, and compared with. This is where either is read as it is.
pub(crate) fn known_by(token: &Secret<String>) -> Digest {
    Digest::of(token.expose_secret().as_bytes())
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
    fn begin(&self, session: SessionId, expires_at: WallTime) {
        let (mut held, now) = self.held();
        held.over_through = held.over_through.max(Some(now));
        // Asking each tells whoever still holds one that is over.
        held.going
            .retain(|_, going| !going.is_over(now) || now < going.expires_at);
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

/// One page of an account's log as its directory answers: the entries from
/// `from`, and where the next page begins. A page that is not the last names
/// its own last entry (`directory_wire.json`).
fn page(bytes: &[u8], account: &str, from: u64) -> Option<(Vec<Value>, Option<u64>)> {
    let value = json::read(bytes).ok()?;
    let named = value.get("identifier")?.as_text()? == account;
    let begins = value.get("from")?.as_integer()? == from;
    let entries = value.get("entries")?.as_list()?.to_vec();
    let next = match value.get("next")? {
        Value::Null => None,
        last => Some(last.as_integer().filter(|last| *last >= from)? + 1),
    };
    (named && begins).then_some((entries, next))
}

/// Every entry of `account`'s log from `from`, as its directory has it.
async fn entries(
    directory: &dyn DirectoryTransport,
    account: &str,
    mut from: u64,
) -> Result<Vec<Value>, Refusal> {
    let mut all = Vec::new();
    for _ in 0..MAX_PAGES {
        let bytes = directory.log(account, from).await?;
        let (entries, next) = page(&bytes, account, from).ok_or(REFUSED)?;
        all.extend(entries);
        if all.len() > MAX_ENTRIES {
            return Err(REFUSED);
        }
        match next {
            None => return Ok(all),
            Some(next) => from = next,
        }
    }
    Err(REFUSED)
}

/// The account its log leaves now. Every entry is verified here. With what
/// the home already `held` of it, the log is read from the entry that was
/// its last and must begin with that very entry: one that is shorter, or
/// that goes another way from there, is refused.
async fn read(
    directory: &dyn DirectoryTransport,
    account: &str,
    held: Option<&State>,
) -> Result<State, Refusal> {
    let Some(held) = held else {
        let log = entries(directory, account, 0).await?;
        let state = State::walk(&log, &Curves).map_err(|_| REFUSED)?;
        return if state.identifier.to_string() == account {
            Ok(state)
        } else {
            Err(REFUSED)
        };
    };
    let log = entries(directory, account, held.seq).await?;
    let (last, more) = log.split_first().ok_or(REFUSED)?;
    let last = Entry::read(last).map_err(|_| REFUSED)?;
    if !eq_ct(last.hash().as_bytes(), held.head.as_bytes()) {
        return Err(REFUSED);
    }
    let mut state = held.clone();
    for entry in more {
        state = state.extend(entry, &Curves).map_err(|_| REFUSED)?;
    }
    Ok(state)
}

fn held_of(person: &PersonRow) -> Result<State, Refusal> {
    let unread = || {
        Refusal::from(arca::StoreError::Corrupt {
            statement: "PERSON",
        })
    };
    let value = json::read(person.log.as_bytes()).map_err(|_| unread())?;
    State::read(&value).map_err(|_| unread())
}

/// `person`'s account as its log leaves it now, kept as the home's own
/// last reading. While the directory cannot be read, what the home read
/// within the freshness window stands.
async fn account(core: &Arc<Core>, person: PersonRow) -> Result<State, Refusal> {
    let held = held_of(&person)?;
    let now = core.store.now().0;
    let state = match read(&*core.directory, &person.account, Some(&held)).await {
        Ok(state) => state,
        Err(why) if why.class == Class::Unavailable => {
            let fresh = now.saturating_sub(person.read_at) < FRESHNESS_MS;
            return if fresh {
                Ok(held)
            } else {
                Err(DIRECTORY_UNREAD)
            };
        }
        Err(why) => return Err(why),
    };
    let (held, log, listed) = (core.clone(), json::write(&state.to_json()), state.clone());
    // The home's reading of an account takes nothing on: it replaces the
    // one before it, and ends what a key that is gone had opened. A home
    // whose storage is depleted keeps it too, so that what its person signs
    // to take authority away is still believed there.
    let kept = core.store.write(Lane::Control, move |tx| {
        let rows = held.rows_mut(tx);
        let Some(mut row) = rows.person(person.id)? else {
            return Ok(());
        };
        (row.log, row.read_at) = (log, tx.now().0);
        rows.set_person(&row)?;
        // A key the account lists no more signed nobody in: every session
        // it opened ends here, with what was opened in it.
        for mut session in rows.sessions_of(person.id)? {
            if listed.key(&session.signer).is_none() {
                session.ended = true;
                rows.set_session(&session)?;
                rows.end_frames(session.id)?;
                held.sessions
                    .end(tx, session.id, WallTime(session.expires_at));
            }
        }
        Ok::<_, Refusal>(())
    });
    kept.await?;
    Ok(state)
}

/// The key of `person`'s account that signed `request` at `home`: a
/// passkey's answer from the account's pages, or a device's own.
pub(crate) async fn signed_by(
    core: &Arc<Core>,
    person: PersonId,
    home: &Home,
    request: &Request,
    signed: &str,
) -> Result<Digest, Refusal> {
    let answer = parse_fragment(signed).map_err(|_| REFUSED)?;
    let held = core.clone();
    let row = core
        .store
        .read(move |tx| held.rows(tx).person(person).map_err(Refusal::from));
    let row = row.await?.ok_or(REFUSED)?;
    let state = account(core, row).await?;
    let now = core.store.now().0;
    let key = if answer.get("kid").is_some() {
        let answer = DeviceAnswer::read(&answer).map_err(|_| REFUSED)?;
        answer.verify(request, &state, home, now, &Curves)
    } else {
        // An answer that names another account is none of this one's.
        let answer = PasskeyAnswer::read(&answer).map_err(|_| REFUSED)?;
        answer.verify(request, &state, home, now, &Curves)
    };
    key.map(|key| key.kid()).map_err(|_| REFUSED)
}

pub struct People {
    core: Arc<Core>,
}

/// What a sign-in that was believed makes.
struct Admission {
    account: String,
    log: String,
    signer: Digest,
    address: String,
    ingress: Ingress,
    token: Digest,
    /// Drawn for the session, and for a person and an athanor if the
    /// account is new here.
    ids: [[u8; 10]; 3],
}

impl Admission {
    /// Lets the account in, if this home admits it, and opens its session.
    /// The first account a home meets is its administrator's. A person's
    /// first sign-in makes their athanor, in the same commit.
    fn open(self, core: &Core, tx: &WriteTx<'_>) -> Result<SessionRow, Refusal> {
        let (rows, now) = (core.rows_mut(tx), tx.now().0);
        let [session, person, athanor] = self.ids;
        let person = match rows.person_of(&self.account)? {
            Some(row) if !row.admitted => return Err(NOT_ADMITTED),
            Some(mut row) => {
                (row.log, row.read_at) = (self.log, now);
                rows.set_person(&row)?;
                row.id
            }
            None if rows.people()? > 0 => return Err(NOT_ADMITTED),
            None => {
                let row = PersonRow {
                    id: PersonId::mint(now, person),
                    account: self.account,
                    administrator: true,
                    admitted: true,
                    rev: 1,
                    log: self.log,
                    read_at: now,
                };
                rows.add_person(&row)?;
                let made = AthanorRow {
                    id: AthanorId::mint(now, athanor),
                    person: row.id,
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
                    payload: serde_json::Value::Null,
                };
                rows.emit(made.id, record)?;
                row.id
            }
        };
        let row = SessionRow {
            id: SessionId::mint(now, session),
            token: self.token,
            person,
            address: self.address,
            signer: self.signer,
            ingress: self.ingress,
            device: None,
            opened_at: now,
            expires_at: now + SESSION_MS,
            ended: false,
        };
        rows.add_session(&row)?;
        Ok(row)
    }
}

impl People {
    pub(crate) fn new(core: Arc<Core>) -> Self {
        Self { core }
    }

    /// Asks whoever is at `origin` to sign in. The request is kept here
    /// until it is answered or its time is up.
    pub async fn challenge(&self, origin: &str) -> Result<Challenge, Refusal> {
        let home = Home::parse(origin).ok_or(NOT_AN_ADDRESS)?;
        let return_to = Address::parse(&format!("{origin}{RETURN_PATH}"));
        let now = self.core.store.now().0;
        let request = Request {
            audience: home,
            challenge: entropy::bytes()?,
            expires_at: now + LIFETIME_MS,
            return_to: return_to.ok_or(NOT_AN_ADDRESS)?,
            purpose: Purpose::SignIn,
        };
        let challenge = Challenge {
            request: fragment(&request.to_json()),
            expires_at: WallTime(request.expires_at),
        };
        self.core.waiting.keep(request, now);
        Ok(challenge)
    }

    /// Opens a session for the account that signed, if this home admits it.
    /// A person's first makes their athanor.
    pub async fn sign_in(&self, answer: SignInAnswer) -> Result<NewSession, Refusal> {
        let core = &self.core;
        let home = Home::parse(&answer.origin).ok_or(REFUSED)?;
        let signed = parse_fragment(&answer.signed).map_err(|_| REFUSED)?;
        let given = match PageAnswer::read(&signed).map_err(|_| REFUSED)? {
            PageAnswer::Passkey(given) => given,
            PageAnswer::New(_) => return Err(NOT_ON_ACCOUNT),
        };
        let now = core.store.now().0;
        let request = core.waiting.take(&given.challenge, now).ok_or(REFUSED)?;
        let identifier = given.identifier.to_string();
        let (held, of) = (core.clone(), identifier.clone());
        let known = core
            .store
            .read(move |tx| held.rows(tx).person_of(&of).map_err(Refusal::from));
        let state = match known.await? {
            Some(person) => account(core, person).await?,
            None => read(&*core.directory, &identifier, None).await?,
        };
        let signer = given
            .verify(&request, &state, &home, now, &Curves)
            .map_err(|_| REFUSED)?
            .kid();
        let mut drawn = entropy::bytes::<32>()?;
        let token = Secret::new(b64::encode_url(&drawn));
        drawn.fill(0);
        let admission = Admission {
            account: identifier,
            log: json::write(&state.to_json()),
            signer,
            address: answer.origin,
            ingress: answer.ingress,
            token: known_by(&token),
            ids: [entropy::bytes()?, entropy::bytes()?, entropy::bytes()?],
        };
        let held = core.clone();
        let opened = core
            .store
            .write(Lane::Normal, move |tx| admission.open(&held, tx));
        let session = opened.await?;
        core.sessions
            .begin(session.id, WallTime(session.expires_at));
        Ok(NewSession {
            token,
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
            frame: None,
        })
    }

    /// Ends the session `token` is of, and every frame opened in it. What
    /// was admitted in it enters no transaction afterwards, and what it
    /// reads ends. A token that is no session's ends nothing.
    pub async fn sign_out(&self, token: &SessionToken, origin: &str) -> Result<(), Refusal> {
        let given = known_by(token);
        let (core, origin) = (self.core.clone(), origin.to_owned());
        let ended = self.core.store.write(Lane::Control, move |tx| {
            let rows = core.rows_mut(tx);
            let row = rows.session_by(&given)?.filter(|row| {
                eq_ct(row.token.as_bytes(), given.as_bytes()) && row.address == origin
            });
            let Some(mut row) = row else {
                return Ok(());
            };
            row.ended = true;
            rows.set_session(&row)?;
            rows.end_frames(row.id)?;
            // The row refuses whatever is asked in it from here on. Whoever
            // holds it is told once that has committed.
            core.sessions.end(tx, row.id, WallTime(row.expires_at));
            Ok::<_, Refusal>(())
        });
        ended.await
    }
}

/// How much each person may store, from the home's settings.
pub(crate) struct StorageQuota {
    pub(crate) store: Store,
}

impl Quota for StorageQuota {
    fn ceiling(&self, payer: AthanorId) -> BoxFuture<'_, Result<CapacityCeiling, Refusal>> {
        let _ = &self.store;
        todo!()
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
