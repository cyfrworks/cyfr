// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Stand-ins for the machine and the network, for tests.

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::io;
use std::pin::pin;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::{Context, Poll, Waker};

use ed25519_dalek::{Signer as _, SigningKey};
use prima::confirm::{Preview, Record, Reference};
use prima::device::whose::HomeKey;
use prima::digest::Digest;
use prima::identity::grammar::{Address, Home};
use prima::identity::sign_in::{PasskeyAnswer, Purpose, Request, fragment};
use prima::identity::web_authn::Assertion;
use prima::identity::{Change, Entry, Identifier, Key, Signature as LogSignature, Signer};
use prima::json::Value;
use prima::link::PlainLink;
use prima::op::OpName;
use prima::task::BoxFuture;
use prima::{AthanorId, CardId, PersonId};

use crate::by_link::TunnelKey;
use crate::kept::Kept;
use crate::keys::{
    Attended, CardFace, ConfirmRecord, Holder, HolderError, HolderKind, Presence, PresenceError,
    PresenceKind, PublicKey, Seed, Signature, Standing, Unattended,
};
use crate::links::AttemptId;
use crate::lock::{DeviceState, Keys, LockWatch, WatchError};
use crate::outside::{Clock, Draw, Millis, Now, Wall};
use crate::passkeys::{Given, Made, Make};
use crate::realm::Homes;
use crate::routes::Route;
use crate::signin::{Account, SignIn};
use crate::store::{Folder, Store};
use crate::system::page::{Note, Page};
use crate::transport::{Errand, Net, Post, Socket, Transport};
use crate::wire::Text;

mod accounts;
mod home;

pub use accounts::FakeAccounts;
#[cfg(test)]
pub(crate) use home::drawn;
pub use home::{
    CERTIFICATE_MS, FakeHome, Lets, NOT_INVITED, TOO_LATE, at_the_doors, door_of, peer,
};

/// Clocks that stand still until they are moved.
pub struct FakeClock {
    steady: AtomicU64,
    wall: AtomicU64,
}

impl FakeClock {
    pub const fn at(now: Millis) -> Self {
        Self {
            steady: AtomicU64::new(now),
            wall: AtomicU64::new(now),
        }
    }

    pub fn pass(&self, ms: Millis) {
        self.steady.fetch_add(ms, Ordering::Relaxed);
        self.wall.fetch_add(ms, Ordering::Relaxed);
    }

    /// Somebody sets the machine's date. No time passes.
    pub fn set_wall(&self, wall: Wall) {
        self.wall.store(wall, Ordering::Relaxed);
    }
}

impl Clock for FakeClock {
    fn now(&self) -> Now {
        Now {
            steady: self.steady.load(Ordering::Relaxed),
            wall: self.wall.load(Ordering::Relaxed),
        }
    }
}

/// Draws that differ from one another and are the same in every run.
#[derive(Default)]
pub struct FakeDraw(AtomicU64);

impl Draw for FakeDraw {
    fn fill(&self, bytes: &mut [u8]) {
        for chunk in bytes.chunks_mut(32) {
            let drawn = self.0.fetch_add(1, Ordering::Relaxed);
            let digest = Digest::of(&drawn.to_be_bytes());
            chunk.copy_from_slice(&digest.as_bytes()[..chunk.len()]);
        }
    }
}

/// The digest a home says that is on the host's own catalog.
pub use crate::generated::catalog::CATALOG_DIGEST;

fn held<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// What `future` comes to, on this thread. One that waits for something
/// nothing here brings is a fault of its test.
pub fn wait_for<T>(future: impl Future<Output = T>) -> T {
    let mut future = pin!(future);
    let mut context = Context::from_waker(Waker::noop());
    match future.as_mut().poll(&mut context) {
        Poll::Ready(value) => value,
        Poll::Pending => panic!("nothing here brings what this waits for"),
    }
}

/// A network that carries nothing and remembers what it was handed.
#[derive(Default)]
pub struct FakeTransport(Mutex<Vec<(Home, Net)>>);

impl FakeTransport {
    /// What was handed over since the last time this was asked.
    pub fn taken(&self) -> Vec<(Home, Net)> {
        std::mem::take(&mut *held(&self.0))
    }

    fn put(&self, home: &Home, net: Net) {
        held(&self.0).push((home.clone(), net));
    }
}

impl Transport for FakeTransport {
    fn leads(&self, _: u64, _: &PlainLink, _: &TunnelKey) {
        unreachable!("a test says by which key a link is gone by");
    }

    fn through(&self, home: &Home, by: &Route) {
        self.put(home, Net::Through(by.clone()));
    }

    fn knows(&self, home: &Home, key: &HomeKey) {
        self.put(home, Net::Knows(*key));
    }

    fn look(&self, home: &Home) {
        self.put(home, Net::Look);
    }

    fn dial(&self, home: &Home, socket: Socket) {
        self.put(home, Net::Dial(socket));
    }

    fn send(&self, home: &Home, socket: Socket, text: &str) {
        self.put(home, Net::Send(socket, Text(text.to_owned())));
    }

    fn close(&self, home: &Home, socket: Socket) {
        self.put(home, Net::Close(socket));
    }

    fn redeem(&self, home: &Home, number: u64, ticket: &str) {
        let ticket = Text(ticket.to_owned());
        self.put(home, Net::Redeem { number, ticket });
    }

    fn post(&self, home: &Home, post: &Post) {
        self.put(home, Net::Post(post.clone()));
    }

    fn abort(&self, home: &Home, errand: Errand) {
        self.put(home, Net::Abort(errand));
    }

    fn leave(&self, home: &Home) {
        self.put(home, Net::Leave);
    }
}

type Watcher = Box<dyn Fn(DeviceState) + Send + Sync>;

/// A device's lock that is where a test puts it.
pub struct FakeLockWatch {
    state: Mutex<DeviceState>,
    refuses: Option<&'static str>,
    watchers: Mutex<Vec<Watcher>>,
}

impl FakeLockWatch {
    pub fn unlocked() -> Self {
        Self {
            state: Mutex::new(DeviceState::Unlocked),
            refuses: None,
            watchers: Mutex::default(),
        }
    }

    /// One that says its state and takes no watch.
    pub fn refusing(why: &'static str) -> Self {
        Self {
            refuses: Some(why),
            ..Self::unlocked()
        }
    }

    /// Changes the state before anybody is told.
    pub fn set(&self, state: DeviceState) {
        *held(&self.state) = state;
    }

    /// Changes the state and tells whoever watches.
    pub fn enter(&self, state: DeviceState) {
        self.set(state);
        for watcher in held(&self.watchers).iter() {
            watcher(state);
        }
    }
}

impl LockWatch for FakeLockWatch {
    fn state(&self) -> DeviceState {
        *held(&self.state)
    }

    fn watch(&self, on: Watcher) -> Result<(), WatchError> {
        if let Some(why) = self.refuses {
            return Err(WatchError(why.to_owned()));
        }
        held(&self.watchers).push(on);
        Ok(())
    }
}

/// What goes wrong in a `FakeFolder`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Fails {
    /// So many steps go well yet that change something.
    pub after: usize,
    /// The first after them is done all the same, and says that it was not.
    pub is_done: bool,
    /// Only what needs room fails.
    pub is_full: bool,
    /// Nothing can be read either from there on.
    pub is_blind: bool,
}

impl Fails {
    /// There is no room from now on.
    pub const FULL: Self = Self {
        after: 0,
        is_done: false,
        is_full: true,
        is_blind: false,
    };
    /// Nothing can be changed from now on.
    pub const STUCK: Self = Self {
        is_full: false,
        ..Self::FULL
    };
    /// The steps that change something as one record is written: itself, its name, and
    /// what was set aside before.
    pub const STEPS: usize = 3;
}

#[derive(Default)]
struct Files {
    by_name: BTreeMap<String, Vec<u8>>,
    fails: Option<Fails>,
    /// The files that can't be read. One that takes the place of such a one can be.
    shut: BTreeSet<String>,
}

/// A folder in memory, each step of which may fail.
#[derive(Default)]
pub struct FakeFolder(Mutex<Files>);

impl FakeFolder {
    /// One where a start finds `kept`.
    pub fn of(kept: &Kept) -> Arc<Self> {
        let folder = Arc::<Self>::default();
        Store::open(folder.clone()).0.keep(kept);
        folder
    }

    /// What a start finds, whatever fails here now.
    pub fn finds(&self) -> Kept {
        let by_name = held(&self.0).by_name.clone();
        let files = Files {
            by_name,
            ..Files::default()
        };
        let read = Store::open(Arc::new(Self(Mutex::new(files)))).1;
        read.unwrap_or_default()
    }

    pub fn fails(&self, fails: Option<Fails>) {
        held(&self.0).fails = fails;
    }

    /// What is there by now can't be read, or can be again.
    pub fn shuts(&self, is_shut: bool) {
        let mut files = held(&self.0);
        let all = files.by_name.keys().filter(|_| is_shut).cloned().collect();
        files.shut = all;
    }

    /// The names of the files that are there.
    pub fn names(&self) -> Vec<String> {
        held(&self.0).by_name.keys().cloned().collect()
    }

    /// Does one step, as it goes wrong or does not.
    fn changes(
        &self,
        needs_room: bool,
        does: impl FnOnce(&mut BTreeMap<String, Vec<u8>>),
    ) -> io::Result<()> {
        let mut files = held(&self.0);
        let fails = match &mut files.fails {
            Some(Fails { after, .. }) if *after > 0 => {
                *after -= 1;
                None
            }
            Some(fails) if needs_room || !fails.is_full => Some(std::mem::take(&mut fails.is_done)),
            _ => None,
        };
        if fails != Some(false) {
            does(&mut files.by_name);
        }
        fails.map_or(Ok(()), |_| Err(io::ErrorKind::StorageFull.into()))
    }
}

impl Folder for Arc<FakeFolder> {
    fn read(&self, name: &str) -> io::Result<Option<Vec<u8>>> {
        let files = held(&self.0);
        let is_blind = files.fails.is_some_and(|it| it.after == 0 && it.is_blind);
        if is_blind || files.shut.contains(name) {
            return Err(io::ErrorKind::Other.into());
        }
        Ok(files.by_name.get(name).cloned())
    }

    fn write(&self, name: &str, bytes: &[u8]) -> io::Result<()> {
        let all = self.changes(true, |files| {
            files.insert(name.to_owned(), bytes.to_vec());
        });
        // Some of it is there by then.
        let half = bytes.get(..bytes.len() / 2).unwrap_or_default().to_vec();
        all.inspect_err(|_| {
            held(&self.0).by_name.entry(name.to_owned()).or_insert(half);
        })
    }

    fn rename(&self, of: &str, by: &str) -> io::Result<()> {
        if !held(&self.0).by_name.contains_key(of) {
            return Err(io::ErrorKind::NotFound.into());
        }
        let is_there = |files: &Self| held(&files.0).by_name.get(of).cloned();
        let file = is_there(self);
        let done = self.changes(false, |files| {
            let file = files.remove(of);
            files.extend(file.map(|file| (by.to_owned(), file)));
        });
        if file.is_some() && is_there(self).is_none() {
            held(&self.0).shut.remove(by);
        }
        done
    }

    fn remove(&self, name: &str) -> io::Result<()> {
        self.changes(false, |files| drop(files.remove(name)))
    }
}

/// What a holder has: the device's own seed, and one that is pending.
#[derive(Debug, Default, Clone)]
struct Seeds {
    own: Option<[u8; 32]>,
    pending: Option<[u8; 32]>,
    /// The ones that were let go while it was locked.
    left: Vec<[u8; 32]>,
    /// Whether the device's own is sealed by something that is not here.
    is_shut: bool,
}

/// What a holder in memory holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Holds {
    Nothing,
    /// One that was made for a sign-in, whether or not it has its own too.
    Pending,
    Own,
}

/// A holder in memory, which signs only while the device is unlocked. It
/// takes a presence as it is handed one: holding it to anything is not a
/// platform's to do.
pub struct FakeHolder {
    watch: Arc<dyn LockWatch>,
    /// Whether what keeps them does not answer, or is there no more.
    is_away: AtomicBool,
    seeds: Mutex<Seeds>,
    /// Whether what keeps them is locked itself.
    is_locked: AtomicBool,
    /// How often its person was asked to open it.
    asked: AtomicUsize,
    /// How many keys were made here: each is another.
    made: AtomicU64,
    /// Whether there is room for no other.
    is_full: AtomicBool,
}

fn opened(seed: &[u8; 32]) -> Seed {
    Seed::new((*seed).into())
}

fn public(seed: &[u8; 32]) -> PublicKey {
    opened(seed).key()
}

impl FakeHolder {
    /// One that holds the device's own key.
    pub fn new(seed: [u8; 32], watch: Arc<dyn LockWatch>) -> Self {
        let holder = Self::empty(watch);
        *held(&holder.seeds) = Seeds {
            own: Some(seed),
            ..Seeds::default()
        };
        holder
    }

    /// One that holds no key yet.
    pub fn empty(watch: Arc<dyn LockWatch>) -> Self {
        Self {
            watch,
            is_away: AtomicBool::new(false),
            seeds: Mutex::default(),
            is_locked: AtomicBool::new(false),
            asked: AtomicUsize::new(0),
            made: AtomicU64::new(0),
            is_full: AtomicBool::new(false),
        }
    }

    /// One of `seed`, on an unlocked device.
    pub fn of_seed(seed: [u8; 32]) -> Self {
        let watch = Arc::new(FakeLockWatch::unlocked());
        Self::new(seed, watch)
    }

    /// The device's own key is not to be opened, as on another computer than
    /// the one it was made on, or is again.
    pub fn shuts(&self, is_shut: bool) {
        held(&self.seeds).is_shut = is_shut;
    }

    /// Another that holds what this one does now, as a start of the program finds it.
    pub fn as_it_is(&self) -> Self {
        let other = Self::empty(self.watch.clone());
        *held(&other.seeds) = held(&self.seeds).clone();
        other.lock(self.is_locked());
        other.is_away.store(self.is_away(), Ordering::Release);
        let made = self.made.load(Ordering::Relaxed);
        other.made.store(made, Ordering::Relaxed);
        other
    }

    /// The same in a word, by which two are told apart.
    pub fn as_a_word(&self) -> String {
        let (is_locked, is_away) = (&self.is_locked, &self.is_away);
        format!("{:?} {is_locked:?} {is_away:?}", held(&self.seeds))
    }

    /// How often its person was asked to open what keeps the keys.
    pub fn asked(&self) -> usize {
        self.asked.load(Ordering::Acquire)
    }

    /// There is room for no other key from now on.
    pub fn takes_no_more(&self) {
        self.is_full.store(true, Ordering::Release);
    }

    /// Locks what keeps the keys, or opens it.
    pub fn lock(&self, is_locked: bool) {
        self.is_locked.store(is_locked, Ordering::Release);
    }

    /// What keeps the keys answers no more. Which one is the device's is
    /// known all the same.
    pub fn goes_away(&self) {
        self.is_away.store(true, Ordering::Release);
    }

    pub fn is_away(&self) -> bool {
        self.is_away.load(Ordering::Acquire)
    }

    pub fn is_locked(&self) -> bool {
        self.is_locked.load(Ordering::Acquire)
    }

    /// It answers again.
    pub fn comes_back(&self) {
        self.is_away.store(false, Ordering::Release);
    }

    fn open(&self) -> Result<MutexGuard<'_, Seeds>, HolderError> {
        if self.is_away.load(Ordering::Acquire) {
            return Err(HolderError::Unavailable);
        }
        if self.is_locked.load(Ordering::Acquire) {
            return Err(HolderError::Locked);
        }
        Ok(held(&self.seeds))
    }

    /// A key is nobody's, and is left where that is locked.
    fn lets_go(&self, seed: [u8; 32]) -> Result<(), HolderError> {
        let gone = self.open().map(drop);
        if gone.is_err() {
            held(&self.seeds).left.push(seed);
        }
        gone
    }

    /// How many keys are left that are nobody's, and could not be destroyed.
    pub fn left(&self) -> usize {
        held(&self.seeds).left.len()
    }

    /// The public half of the device's own key.
    pub fn key(&self) -> PublicKey {
        public(&held(&self.seeds).own.expect("this holder has a key"))
    }

    pub fn holds(&self) -> Holds {
        let seeds = held(&self.seeds);
        match (seeds.pending, seeds.own) {
            (Some(_), _) => Holds::Pending,
            (None, Some(_)) => Holds::Own,
            (None, None) => Holds::Nothing,
        }
    }

    fn signs(&self, message: &[u8]) -> Result<Signature, HolderError> {
        if self.watch.state() != DeviceState::Unlocked {
            return Err(HolderError::Locked);
        }
        let seeds = self.open()?;
        let seed = seeds.own.ok_or(HolderError::Absent)?;
        if seeds.is_shut {
            return Err(HolderError::Unavailable);
        }
        Ok(opened(&seed).sign(message))
    }
}

impl Holder for FakeHolder {
    fn kind(&self) -> HolderKind {
        HolderKind::Chip
    }

    fn key(&self) -> Option<PublicKey> {
        held(&self.seeds).own.as_ref().map(public)
    }

    fn create_pending(&self) -> Result<PublicKey, HolderError> {
        let mut seeds = self.open()?;
        if self.is_full.load(Ordering::Acquire) {
            return Err(HolderError::Unavailable);
        }
        let made = self.made.fetch_add(1, Ordering::Relaxed);
        let seed = *Digest::of(format!("key {made}").as_bytes()).as_bytes();
        seeds.pending = Some(seed);
        seeds.left.clear();
        Ok(public(&seed))
    }

    fn adopt(&self) -> Result<(), HolderError> {
        let mut seeds = self.open()?;
        seeds.own = Some(seeds.pending.take().ok_or(HolderError::Absent)?);
        seeds.is_shut = false;
        Ok(())
    }

    fn destroy_pending(&self) -> Result<(), HolderError> {
        let pending = held(&self.seeds).pending.take();
        self.lets_go(pending.ok_or(HolderError::Absent)?)
    }

    /// Whether there is one is known wherever it is locked away.
    fn destroy_device(&self) -> Result<(), HolderError> {
        held(&self.seeds).own.ok_or(HolderError::Absent)?;
        self.open()?.own = None;
        Ok(())
    }

    fn disown_device(&self) {
        let own = held(&self.seeds).own.take();
        let _ = own.map(|own| self.lets_go(own));
    }

    fn clears(&self) {
        if let Ok(mut seeds) = self.open() {
            seeds.left.clear();
        }
    }

    /// Its person opens it at once.
    fn asks_to_open(&self) {
        self.asked.fetch_add(1, Ordering::AcqRel);
        self.lock(false);
    }

    fn sign_unattended(&self, what: Unattended<'_>) -> Result<Signature, HolderError> {
        self.signs(&what.message())
    }

    fn sign_confirmation(
        &self,
        _: Attended,
        record: &ConfirmRecord,
    ) -> Result<Signature, HolderError> {
        self.signs(&record.message())
    }
}

/// How an app stands whose device has `holder`'s key for an account, and whose
/// person is signed in or is not.
pub fn following(holder: &Arc<FakeHolder>, signed_in: bool) -> SignIn {
    let log = FakeLog::new(1);
    let (seq, head) = log.head();
    let account = Account {
        identifier: log.account(),
        handle: Some("alice".to_owned()),
        seq,
        head,
        key: holder.key().kid(),
        signed_in,
    };
    let mut sign_in = SignIn::new(holder.clone(), directory());
    sign_in.belongs_to(Some(account));
    sign_in
}

/// What there is to say of a home, as its person's list has it.
pub fn note_of(homes: &Homes, home: &Home) -> Option<Note> {
    let Page::Homes { homes, .. } = homes.switcher() else {
        return None;
    };
    homes.into_iter().find(|it| it.home == home.as_str())?.note
}

/// `holder`'s key behind `watch`, for a person who is signed in.
pub fn signed_in(holder: &Arc<FakeHolder>, watch: &Arc<FakeLockWatch>) -> Keys {
    let mut keys = Keys::new(holder.clone(), watch.clone(), Box::new(|_| ()));
    keys.follow(&following(holder, true));
    keys
}

/// A person who is there, or whatever a test says of them next.
pub struct FakePresence {
    clock: Arc<dyn Clock>,
    kind: PresenceKind,
    next: Mutex<VecDeque<PresenceError>>,
}

impl FakePresence {
    pub fn new(clock: Arc<dyn Clock>) -> Self {
        Self {
            clock,
            kind: PresenceKind::Biometric,
            next: Mutex::default(),
        }
    }

    /// The next prompt comes to this.
    pub fn fails(&self, with: PresenceError) {
        held(&self.next).push_back(with);
    }
}

impl Presence for FakePresence {
    fn available(&self) -> PresenceKind {
        self.kind
    }

    fn confirm<'a>(&'a self, face: &'a CardFace) -> BoxFuture<'a, Result<Attended, PresenceError>> {
        Box::pin(async move {
            match held(&self.next).pop_front() {
                Some(error) => Err(error),
                None => Ok(Attended::granted(face, self.clock.now().steady)),
            }
        })
    }
}

/// What the prompt for the decision `number` says it is for: the change that
/// `record` is of.
pub fn face_of(record: &ConfirmRecord, number: u64) -> CardFace {
    let card = (CardId::mint(1, [1; 10]), 0);
    let standing = Standing::new();
    CardFace::new(
        number,
        "Store this credential",
        card,
        record.digest(),
        &standing,
    )
}

/// What a card's `signing` holds for the `nth` change `home` asks a
/// signature for.
pub fn confirm_signing(home: &Home, title: &str, nth: u8) -> String {
    let operation = OpName::declared("vault.put");
    let record = Record {
        id: Reference::of(&format!("card {nth}")),
        home: home.clone(),
        rp_id: home.host().to_owned(),
        athanor: AthanorId::mint(1, [1; 10]),
        person: PersonId::mint(1, [2; 10]),
        operation: operation.clone(),
        args_digest: Digest::of(&[nth]),
        action: "credential_entry".to_owned(),
        preview: Preview {
            home: home.clone(),
            athanor: "Household".to_owned(),
            operation,
            resource: None,
            details: BTreeMap::new(),
            labels: Vec::new(),
            known: false,
        },
        challenge: [nth; 32],
        expires_at: 300_000,
    };
    let return_to = Address::parse(&format!("{}/confirm/return", home.as_str()));
    let request = Request {
        audience: home.clone(),
        challenge: [nth; 32],
        expires_at: 300_000,
        return_to: Some(return_to.expect("a home has addresses")),
        purpose: Purpose::Confirm {
            subject: record.digest(),
            record: Some(Box::new(record)),
            title: Some(title.to_owned()),
        },
    };
    fragment(&request.to_json())
}

/// The directory every account here is of.
pub fn directory() -> Address {
    Address::parse("https://account.example").expect("an address")
}

/// A passkey of somebody's, in whatever keeps theirs.
#[derive(Clone)]
pub struct FakePasskey {
    key: p256::ecdsa::SigningKey,
    id: [u8; 16],
    /// Where the account's pages are that it is for.
    at: Home,
}

impl FakePasskey {
    /// The one of this number.
    pub fn new(nth: u8) -> Self {
        Self::at(nth, directory().home())
    }

    /// The same for the account's pages `at` another home.
    pub fn at(nth: u8, at: Home) -> Self {
        let key = p256::ecdsa::SigningKey::from_slice(&[nth; 32]).expect("a scalar");
        // The name an authenticator has for it.
        let id = [7; 16];
        Self { key, id, at }
    }

    pub fn id(&self) -> &[u8] {
        &self.id
    }

    fn point(&self) -> [u8; 65] {
        let point = self.key.verifying_key().to_sec1_point(false);
        point.as_bytes().try_into().expect("an uncompressed point")
    }

    /// What a browser or a system says of what it was asked for at the account's pages.
    fn said(&self, what: &str, challenge: &Digest) -> String {
        let asked = prima::b64::encode_url(challenge.as_bytes());
        format!(
            r#"{{"type":"{what}","challenge":"{asked}","origin":"{}","crossOrigin":false}}"#,
            self.at.as_str()
        )
    }

    /// That its person is there and is who they are, with what else there `is`.
    fn data(&self, is: u8) -> Vec<u8> {
        let site = Digest::of(self.at.host().as_bytes());
        let mut data = site.as_bytes().to_vec();
        data.extend([0x05 | is, 0, 0, 0, 1]);
        data
    }

    /// What it answers `challenge` with, at the account's pages.
    fn asserts(&self, challenge: &Digest) -> Assertion {
        use p256::ecdsa::signature::Signer as _;
        let client_data = self.said("webauthn.get", challenge);
        let data = self.data(0);
        let of = Digest::of(client_data.as_bytes());
        let message = [data.as_slice(), of.as_bytes()].concat();
        let signature: p256::ecdsa::Signature = self.key.sign(&message);
        Assertion {
            authenticator_data: data,
            client_data: client_data.into_bytes(),
            signature: signature.to_der().as_bytes().to_vec(),
        }
    }

    /// What a system that has it hands on of it, for the account of `user_id`.
    pub fn gives(&self, user_id: &[u8; 32], challenge: &Digest) -> Given {
        Given {
            credential_id: self.id.to_vec(),
            user_id: user_id.to_vec(),
            assertion: self.asserts(challenge),
        }
    }

    /// What a system hands on that has just made it.
    pub fn made(&self, make: &Make) -> Made {
        let challenge = Digest::from_bytes(make.challenge);
        let point = self.point();
        // It has a key with it, of a maker that says nothing of itself.
        let mut data = self.data(0x40);
        data.extend([0; 16]);
        data.extend([0, 16]);
        data.extend(self.id);
        data.extend(b"\xa5\x01\x02\x03\x26\x20\x01\x21\x58\x20");
        data.extend(&point[1..33]);
        data.extend(b"\x22\x58\x20");
        data.extend(&point[33..]);
        let mut attestation = b"\xa3\x63fmt\x64none\x67attStmt\xa0\x68authData\x58".to_vec();
        attestation.push(u8::try_from(data.len()).expect("it is short"));
        attestation.extend(data);
        Made {
            credential_id: self.id.to_vec(),
            attestation,
            client_data: self.said("webauthn.create", &challenge).into_bytes(),
        }
    }
}

/// An account's log, kept by its recovery key. It lists one passkey from the
/// beginning.
#[derive(Clone)]
pub struct FakeLog {
    recovery: SigningKey,
    passkey: FakePasskey,
    entries: Vec<Entry>,
}

impl FakeLog {
    pub fn new(seed: u8) -> Self {
        let recovery = SigningKey::from_bytes(&[seed; 32]);
        let public = recovery.verifying_key().to_bytes();
        let directory = directory();
        let mut log = Self {
            recovery,
            passkey: FakePasskey::new(seed),
            entries: Vec::new(),
        };
        log.append(Change::Genesis {
            directory,
            recovery: vec![public],
        });
        log.lists(log.passkey.point(), log.passkey.id);
        log
    }

    fn lists(&mut self, point: [u8; 65], credential_id: [u8; 16]) {
        let credential_id = credential_id.to_vec();
        let key = Key {
            point,
            credential_id,
        };
        self.append(Change::AddKey { key, aaguid: None });
    }

    fn append(&mut self, change: Change) {
        let kid = Digest::of(&self.recovery.verifying_key().to_bytes());
        let mut entry = Entry {
            prev: self.entries.last().map(Entry::hash),
            seq: self.entries.len() as u64,
            at: 1,
            signer: Signer::Recovery(kid),
            change,
            signature: None,
        };
        let signature = self.recovery.sign(entry.signing_bytes().as_bytes());
        entry.signature = Some(LogSignature::Ed25519(signature.to_bytes()));
        self.entries.push(entry);
    }

    pub fn account(&self) -> Identifier {
        Identifier::of(&self.entries[0])
    }

    /// The last entry's number and hash.
    pub fn head(&self) -> (u64, Digest) {
        let last = self.entries.last().expect("a log begins with its genesis");
        (last.seq, last.hash())
    }

    /// It lists one more passkey, the `nth`, which nobody here has.
    pub fn goes_on(&mut self, nth: u8) {
        self.lists(FakePasskey::new(nth).point(), [nth; 16]);
    }

    /// The passkey that signs here comes off.
    pub fn loses_passkey(&mut self) {
        let kid = Digest::of(&self.passkey.point());
        self.append(Change::RemoveKey { kid });
    }

    pub fn values(&self) -> Vec<Value> {
        self.entries.iter().map(Entry::to_json).collect()
    }

    /// What a system that has the passkey hands on of it.
    pub fn gives(&self, challenge: &Digest) -> Given {
        self.passkey.gives(self.account().bytes(), challenge)
    }

    fn answers(&self, challenge: [u8; 32], asked: &Digest) -> PasskeyAnswer {
        PasskeyAnswer {
            challenge,
            identifier: self.account(),
            credential_id: self.passkey.id.to_vec(),
            assertion: self.passkey.asserts(asked),
        }
    }

    /// What the pages have the passkey sign for a sign-in by `attempt`.
    pub fn signs_in(&self, attempt: &AttemptId) -> PasskeyAnswer {
        let id = attempt.encoded();
        let asked = format!(r#"{{"attempt":"{id}","protocol":"cyfr-native-sign-in/v3"}}"#);
        self.answers(*attempt.bytes(), &Digest::of(asked.as_bytes()))
    }

    /// What they have it sign for `request`, to let a device in.
    pub fn lets_in(&self, request: &Request) -> PasskeyAnswer {
        self.answers(request.challenge, &request.digest())
    }
}
