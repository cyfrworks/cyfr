// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Stand-ins for the machine and the network, for tests.

use std::collections::{BTreeMap, VecDeque};
use std::pin::pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::{Context, Poll, Waker};

use ed25519_dalek::{Signer as _, SigningKey};
use prima::confirm::{Preview, Record, Reference};
use prima::digest::Digest;
use prima::identity::grammar::{Address, Home};
use prima::identity::sign_in::{Purpose, Request, fragment};
use prima::identity::{Change, Entry, Identifier, Key, Signature as LogSignature, Signer};
use prima::json::Value;
use prima::op::{Lane, OpName, Replay};
use prima::task::BoxFuture;
use prima::{AthanorId, PersonId, Secret};

use crate::catalog::{Catalog, Operation, Stream};
use crate::keys::{
    Attended, CardFace, ConfirmRecord, Holder, HolderError, HolderKind, HolderState, Presence,
    PresenceError, PresenceKind, PublicKey, Signature, Unattended,
};
use crate::lock::{DeviceState, Keys, LockWatch, WatchError};
use crate::outside::{Clock, Draw, Millis, Now, Wall};
use crate::signin::{Account, Attempt, SignIn};
use crate::transport::{Errand, Net, Post, Transport};
use crate::wire::Text;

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

/// A catalog as it is once the `canvas` family is in it: an operation the
/// application may call, one that goes over HTTP, and the two streams that
/// cover a thread. The rest of it is the generated one's kind of names.
pub const CATALOG: Catalog = Catalog::of(CATALOG_DIGEST, OPERATIONS, STREAMS);

/// The digest a home says that is on `CATALOG`.
pub const CATALOG_DIGEST: &str =
    "sha256:0000000000000000000000000000000000000000000000000000000000000001";

const fn operation(name: &'static str, kernel_only: bool, http: bool, replay: Replay) -> Operation {
    Operation {
        name,
        kernel_only,
        http,
        replay,
    }
}

const OPERATIONS: &[Operation] = &[
    operation("canvas.asset", false, true, Replay::Safe),
    operation("canvas.read", false, false, Replay::Safe),
    operation("message.send", false, false, Replay::Keyed),
    operation("shared_thread.list", false, false, Replay::Safe),
    operation("shared_thread.remove", false, false, Replay::Safe),
    operation("run.start", false, false, Replay::Never),
    operation("system.settle", true, false, Replay::Keyed),
    operation("vault.intake", true, false, Replay::Safe),
    operation("vault.put", true, false, Replay::Keyed),
];

const STREAMS: &[Stream] = &[
    Stream {
        name: "canvas.changes",
        kernel_only: false,
        lane: Lane::Interactive,
    },
    Stream {
        name: "canvas.presence",
        kernel_only: false,
        lane: Lane::Bulk,
    },
    Stream {
        name: "system.cards",
        kernel_only: true,
        lane: Lane::System,
    },
    Stream {
        name: "thread.events",
        kernel_only: false,
        lane: Lane::Interactive,
    },
];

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
    fn dial(&self, home: &Home) {
        self.put(home, Net::Dial);
    }

    fn send(&self, home: &Home, text: &str) {
        self.put(home, Net::Send(Text(text.to_owned())));
    }

    fn close(&self, home: &Home) {
        self.put(home, Net::Close);
    }

    fn post(&self, home: &Home, post: &Post) {
        self.put(home, Net::Post(post.clone()));
    }

    fn abort(&self, home: &Home, errand: Errand) {
        self.put(home, Net::Abort(errand));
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

/// What a holder has: the device's own seed, one that is pending, and
/// whether its own is open.
struct Seeds {
    own: Option<[u8; 32]>,
    pending: Option<[u8; 32]>,
    open: bool,
}

/// A holder in memory, which signs only while the device is unlocked. It
/// takes a presence as it is handed one: holding it to anything is not a
/// platform's to do.
pub struct FakeHolder {
    watch: Arc<dyn LockWatch>,
    kind: HolderKind,
    secret: Option<&'static str>,
    seeds: Mutex<Seeds>,
}

fn public(seed: &[u8; 32]) -> PublicKey {
    PublicKey(SigningKey::from_bytes(seed).verifying_key().to_bytes())
}

impl FakeHolder {
    /// One that holds the device's own key, open.
    pub fn new(seed: [u8; 32], watch: Arc<dyn LockWatch>) -> Self {
        let holder = Self::empty(watch);
        *held(&holder.seeds) = Seeds {
            own: Some(seed),
            pending: None,
            open: true,
        };
        holder
    }

    /// One that holds no key yet.
    pub fn empty(watch: Arc<dyn LockWatch>) -> Self {
        Self {
            watch,
            kind: HolderKind::Chip,
            secret: None,
            seeds: Mutex::new(Seeds {
                own: None,
                pending: None,
                open: true,
            }),
        }
    }

    /// One of `seed`, on an unlocked device.
    pub fn of_seed(seed: [u8; 32]) -> Self {
        let watch = Arc::new(FakeLockWatch::unlocked());
        Self::new(seed, watch)
    }

    /// The same, kept by software under `secret`.
    pub fn under(mut self, secret: &'static str) -> Self {
        self.kind = HolderKind::Software;
        self.secret = Some(secret);
        held(&self.seeds).open = false;
        self
    }

    /// The public half of the device's own key.
    pub fn key(&self) -> PublicKey {
        public(&held(&self.seeds).own.expect("this holder has a key"))
    }

    /// The seed is open again, as a platform that asks for nothing opens it.
    pub fn reopen(&self) {
        held(&self.seeds).open = true;
    }

    fn signs(&self, message: &[u8]) -> Result<Signature, HolderError> {
        if self.watch.state() != DeviceState::Unlocked {
            return Err(HolderError::Locked);
        }
        let seeds = held(&self.seeds);
        let seed = seeds.own.ok_or(HolderError::Absent)?;
        if !seeds.open {
            return Err(HolderError::Locked);
        }
        let signature = SigningKey::from_bytes(&seed).sign(message);
        Ok(Signature(signature.to_bytes()))
    }
}

impl Holder for FakeHolder {
    fn kind(&self) -> HolderKind {
        self.kind
    }

    fn state(&self) -> HolderState {
        let seeds = held(&self.seeds);
        match (seeds.pending, seeds.own) {
            (Some(_), _) => HolderState::Pending,
            (None, None) => HolderState::Absent,
            (None, Some(_)) if seeds.open => HolderState::Open,
            (None, Some(_)) => HolderState::Locked,
        }
    }

    fn create_pending(&self, attempt: &Attempt) -> Result<PublicKey, HolderError> {
        let seed = *Digest::of(attempt.id.encoded().as_bytes()).as_bytes();
        held(&self.seeds).pending = Some(seed);
        Ok(public(&seed))
    }

    fn adopt(&self) -> Result<(), HolderError> {
        let mut seeds = held(&self.seeds);
        seeds.own = Some(seeds.pending.take().ok_or(HolderError::Absent)?);
        Ok(())
    }

    fn destroy_pending(&self) -> Result<(), HolderError> {
        let gone = held(&self.seeds).pending.take();
        gone.map(|_| ()).ok_or(HolderError::Absent)
    }

    fn destroy_device(&self) -> Result<(), HolderError> {
        let gone = held(&self.seeds).own.take();
        gone.map(|_| ()).ok_or(HolderError::Absent)
    }

    fn unlock(&self, secret: Secret<String>) -> Result<(), HolderError> {
        if self.secret.is_some_and(|it| it != secret.expose_secret()) {
            return Err(HolderError::WrongSecret);
        }
        held(&self.seeds).open = true;
        Ok(())
    }

    fn lock(&self) {
        held(&self.seeds).open = false;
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

/// How an app stands whose device has `holder`'s key for an account that
/// lists it, and whose person is signed in or is not.
pub fn following(holder: &Arc<FakeHolder>, signed_in: bool) -> SignIn {
    let log = FakeLog::new(1);
    let (seq, head) = log.head();
    let account = Account {
        identifier: log.account(),
        seq,
        head,
        signed_in,
    };
    let known = Some(holder.key());
    SignIn::new(
        holder.clone(),
        "https://account.example",
        Some(account),
        known,
    )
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
        return_to: return_to.expect("a home has addresses"),
        purpose: Purpose::Confirm {
            subject: record.digest(),
            record: Some(Box::new(record)),
            title: Some(title.to_owned()),
        },
    };
    fragment(&request.to_json())
}

/// An account's log, kept by its recovery key alone.
pub struct FakeLog {
    recovery: SigningKey,
    entries: Vec<Entry>,
}

impl FakeLog {
    pub fn new(seed: u8) -> Self {
        let recovery = SigningKey::from_bytes(&[seed; 32]);
        let public = recovery.verifying_key().to_bytes();
        let directory = Address::parse("https://account.example").expect("an address");
        let mut log = Self {
            recovery,
            entries: Vec::new(),
        };
        log.append(Change::Genesis {
            directory,
            recovery: vec![public],
        });
        log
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
        let genesis = self.entries[0].hash().hex();
        Identifier::parse(&format!("per_{genesis}")).expect("a genesis names its account")
    }

    /// The last entry's number and hash.
    pub fn head(&self) -> (u64, Digest) {
        let last = self.entries.last().expect("a log begins with its genesis");
        (last.seq, last.hash())
    }

    pub fn add(&mut self, key: PublicKey) {
        let key = Key::Device { public: key.0 };
        self.append(Change::AddKey { key, aaguid: None });
    }

    pub fn remove(&mut self, kid: Digest) {
        self.append(Change::RemoveKey { kid });
    }

    pub fn values(&self) -> Vec<Value> {
        self.entries.iter().map(Entry::to_json).collect()
    }
}
