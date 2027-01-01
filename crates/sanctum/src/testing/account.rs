// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! An account and its directory, standing in for the real ones: the log is
//! the vectors' own, and every answer is signed with their keys.

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};

use ed25519_dalek::Signer as _;
use prima::b64;
use prima::digest::Digest;
use prima::identity::grammar::Address;
use prima::identity::sign_in::{DeviceAnswer, PasskeyAnswer, Request, fragment, parse_fragment};
use prima::identity::web_authn::Assertion;
use prima::identity::{Change, Entry, Identifier, Key, Signature, Signer};
use prima::task::{BoxFuture, Canceller, Token};
use prima::testkit::{text, vectors};
use prima::{Class, Ingress, Reason, Refusal};
use prima::{jcs, json};

use crate::{
    ACCOUNT_UNKNOWN, DirectoryTransport, Logged, Naming, NewSession, Sanctum, SignInAnswer,
};

/// Where the vectors' accounts keep their logs, and sign with a passkey.
const DIRECTORY: &str = "https://dir.test";

/// The keys and the entries of the vectors the accounts are of, read once:
/// reading them is most of what making an account costs.
struct Wire {
    keys: &'static serde_json::Value,
    entries: &'static serde_json::Value,
}

fn wire() -> &'static Wire {
    static READ: OnceLock<Wire> = OnceLock::new();
    READ.get_or_init(|| {
        let wire = vectors("directory_wire");
        let (keys, entries) = (wire.section("keys"), wire.section("entries"));
        Wire { keys, entries }
    })
}

pub(super) fn seed(key: &str) -> [u8; 32] {
    let seed = b64::decode_url(text(&wire().keys[key]["seed"])).unwrap();
    seed.try_into().unwrap()
}

/// Whether anybody began at the home yet.
pub async fn is_set_up(sanctum: &Sanctum) -> Result<bool, Refusal> {
    let core = sanctum.core.clone();
    let people = sanctum.store().read(move |tx| core.rows(tx).people());
    Ok(people.await? > 0)
}

/// Signs `account` in at `origin` as its browser on the home's own machine
/// does: by the setup token the home is given for it where nobody began there
/// yet, and by the account alone after that.
pub async fn signs_in(
    sanctum: &Sanctum,
    account: &Account,
    origin: &str,
) -> Result<NewSession, Refusal> {
    let people = sanctum.people();
    let asked = people.challenge(origin).await?;
    let answer = SignInAnswer {
        signed: account.passkey_signs(&asked.request),
        origin: origin.to_owned(),
        ingress: Ingress::Loopback,
    };
    if is_set_up(sanctum).await? {
        return people.sign_in(answer).await;
    }
    let token = sanctum.mint_setup_token().await?;
    people.setup(answer, &token).await
}

/// One account, with a passkey and a device of its own.
#[derive(Clone)]
pub struct Account {
    pub identifier: String,
    /// Its log, entry by entry, as the directory serves it.
    pub log: Vec<String>,
    passkey: p256::ecdsa::SigningKey,
    credential_id: Vec<u8>,
    recovery: ed25519_dalek::SigningKey,
    pub(super) device: ed25519_dalek::SigningKey,
}

fn passkey() -> (p256::ecdsa::SigningKey, Vec<u8>, [u8; 65]) {
    let key = &wire().keys["alice-passkey"];
    let bytes = |member: &str| b64::decode_url(text(&key[member])).unwrap();
    let signing = p256::ecdsa::SigningKey::from_slice(&bytes("private")).unwrap();
    let point = bytes("public").try_into().unwrap();
    (signing, bytes("credential_id"), point)
}

fn entry(name: &str) -> String {
    text(&wire().entries[name]).to_owned()
}

/// As a directory has it, which a later release may have made: of an entry of
/// any kind.
pub(super) fn hash_of(entry: &str) -> Digest {
    let entry = json::read(entry.as_bytes()).unwrap();
    Digest::of(jcs::canonical(&entry).unwrap().as_bytes())
}

/// The vectors' Alice: her passkey, and the device it added.
pub fn alice() -> Account {
    static MADE: OnceLock<Account> = OnceLock::new();
    MADE.get_or_init(make_alice).clone()
}

fn make_alice() -> Account {
    let log = vec![
        entry("genesis-alice"),
        entry("add-passkey"),
        entry("passkey-adds-device"),
    ];
    let (passkey, credential_id, _) = passkey();
    Account {
        identifier: format!("per_{}", hash_of(&log[0]).hex()),
        log,
        passkey,
        credential_id,
        recovery: ed25519_dalek::SigningKey::from_bytes(&seed("alice-recovery")),
        device: ed25519_dalek::SigningKey::from_bytes(&seed("alice-device")),
    }
}

/// The vectors' Bob, with a passkey his recovery key added.
pub fn bob() -> Account {
    static MADE: OnceLock<Account> = OnceLock::new();
    let make = || with_a_passkey(entry("genesis-bob"), "bob-recovery");
    MADE.get_or_init(make).clone()
}

/// Somebody else, whose account began with a key of the vectors' that no
/// account there has.
pub fn carol() -> Account {
    static MADE: OnceLock<Account> = OnceLock::new();
    MADE.get_or_init(make_carol).clone()
}

fn make_carol() -> Account {
    let recovery = ed25519_dalek::SigningKey::from_bytes(&seed("page-key-00"));
    let mut genesis = Entry {
        prev: None,
        seq: 0,
        at: 1_790_000_000_000,
        signer: Signer::Recovery(Digest::of(recovery.verifying_key().as_bytes())),
        change: Change::Genesis {
            directory: Address::parse(DIRECTORY).unwrap(),
            recovery: vec![recovery.verifying_key().to_bytes()],
        },
        signature: None,
    };
    let signed = recovery.sign(genesis.signing_bytes().as_bytes());
    genesis.signature = Some(Signature::Ed25519(signed.to_bytes()));
    with_a_passkey(json::write(&genesis.to_json()), "page-key-00")
}

/// The account `genesis` begins, with a passkey that its recovery key, as
/// the vectors name it, added.
fn with_a_passkey(genesis: String, recovery: &str) -> Account {
    let recovery = ed25519_dalek::SigningKey::from_bytes(&seed(recovery));
    let (passkey, credential_id, point) = passkey();
    let mut added = Entry {
        prev: Some(hash_of(&genesis)),
        seq: 1,
        at: 1_790_000_001_000,
        signer: Signer::Recovery(Digest::of(recovery.verifying_key().as_bytes())),
        change: Change::AddKey {
            key: Key::Passkey {
                point,
                credential_id: credential_id.clone(),
            },
            aaguid: None,
        },
        signature: None,
    };
    let signed = recovery.sign(added.signing_bytes().as_bytes());
    added.signature = Some(Signature::Ed25519(signed.to_bytes()));
    Account {
        identifier: format!("per_{}", hash_of(&genesis).hex()),
        log: vec![genesis, json::write(&added.to_json())],
        passkey,
        credential_id,
        recovery,
        device: ed25519_dalek::SigningKey::from_bytes(&seed("stranger")),
    }
}

impl Account {
    /// The account's log with one more entry, in which its recovery
    /// key removes its passkey.
    pub fn without_its_passkey(&self) -> Vec<String> {
        let (_, _, point) = passkey();
        let kid = Digest::of(&point);
        self.log_with([Change::RemoveKey { kid }])
    }

    /// The same with one more, in which it lists the passkey again.
    pub fn with_its_passkey_again(&self) -> Vec<String> {
        let (_, credential_id, point) = passkey();
        let kid = Digest::of(&point);
        let key = Key::Passkey {
            point,
            credential_id,
        };
        self.log_with([
            Change::RemoveKey { kid },
            Change::AddKey { key, aaguid: None },
        ])
    }

    /// The account's log with two more entries, in which its recovery key
    /// removes its device and lists it again.
    pub fn with_its_device_again(&self) -> Vec<String> {
        let kid = Digest::of(self.device.verifying_key().as_bytes());
        let key = self.device_key();
        self.log_with([
            Change::RemoveKey { kid },
            Change::AddKey { key, aaguid: None },
        ])
    }

    /// The account's log with one more entry, in which its recovery key
    /// recovers it and lists the very keys it had.
    pub fn recovered(&self) -> Vec<String> {
        self.log_with([self.recovery_of_all()])
    }

    /// The account's log with one more entry, in which its device's key alone
    /// adds another device, as a directory once took it.
    pub fn changed_by_its_device(&self) -> Vec<String> {
        let kid = Digest::of(self.device.verifying_key().as_bytes());
        let other = ed25519_dalek::SigningKey::from_bytes(&seed("stranger"));
        let key = Key::Device {
            public: other.verifying_key().to_bytes(),
        };
        let mut log = self.log.clone();
        let change = Change::AddKey { key, aaguid: None };
        log.push(signed(&log, Signer::Key(kid), &self.device, change));
        log
    }

    /// The account's log with one more entry, in which its recovery key replaces
    /// everything: it lists a passkey, and its device only where that `is_back`.
    pub fn replaced(&self, is_back: bool) -> Vec<String> {
        let mut change = self.recovery_of_all();
        if let Change::Recover { keys, .. } = &mut change {
            keys.truncate(1 + usize::from(is_back));
        }
        self.log_with([change])
    }

    /// The same with one more, in which its recovery key recovers it and lists
    /// the very keys it had before.
    pub fn mended(&self) -> Vec<String> {
        let mut changed = self.clone();
        changed.log = self.changed_by_its_device();
        changed.recovered()
    }

    fn recovery_of_all(&self) -> Change {
        let (_, credential_id, point) = passkey();
        let passkey = Key::Passkey {
            point,
            credential_id,
        };
        Change::Recover {
            keys: vec![passkey, self.device_key()],
            recovery: vec![self.recovery.verifying_key().to_bytes()],
        }
    }

    fn device_key(&self) -> Key {
        Key::Device {
            public: self.device.verifying_key().to_bytes(),
        }
    }

    /// The account's log with `changes` after it, signed by its recovery key.
    fn log_with<const N: usize>(&self, changes: [Change; N]) -> Vec<String> {
        let signer = Signer::Recovery(Digest::of(self.recovery.verifying_key().as_bytes()));
        let mut log = self.log.clone();
        for change in changes {
            log.push(signed(&log, signer, &self.recovery, change));
        }
        log
    }
}

/// The entry after `log` that makes `change`, signed by `key` as `signer`.
fn signed(
    log: &[String],
    signer: Signer,
    key: &ed25519_dalek::SigningKey,
    change: Change,
) -> String {
    let mut entry = Entry {
        prev: log.last().map(|last| hash_of(last)),
        seq: log.len() as u64,
        at: 1_790_000_003_000,
        signer,
        change,
        signature: None,
    };
    let signature = key.sign(entry.signing_bytes().as_bytes());
    entry.signature = Some(Signature::Ed25519(signature.to_bytes()));
    json::write(&entry.to_json())
}

/// The request a fragment carries.
pub fn request(asked: &str) -> Request {
    Request::read(&parse_fragment(asked).unwrap()).unwrap()
}

impl Account {
    /// What the account's pages send back once its passkey has signed
    /// `asked`, at the directory's own origin.
    pub fn passkey_signs(&self, asked: &str) -> String {
        self.passkey_signs_at(asked, DIRECTORY)
    }

    /// The same, signed at `origin`.
    pub fn passkey_signs_at(&self, asked: &str, origin: &str) -> String {
        fragment(&self.passkey_answers_at(&request(asked), origin).to_json())
    }

    /// What its passkey answers `request` with, on the account's own pages.
    pub fn passkey_answers(&self, request: &Request) -> PasskeyAnswer {
        self.passkey_answers_at(request, DIRECTORY)
    }

    /// The same, used at `origin`.
    pub fn passkey_answers_at(&self, request: &Request, origin: &str) -> PasskeyAnswer {
        let challenge = b64::encode_url(request.digest().as_bytes());
        let client_data = format!(
            r#"{{"type":"webauthn.get","challenge":"{challenge}","origin":"{origin}","crossOrigin":false}}"#
        );
        let host = origin.trim_start_matches("https://");
        // The relying party's hash, the user present and verified, and a
        // counter.
        let mut authenticator_data = Digest::of(host.as_bytes()).as_bytes().to_vec();
        authenticator_data.extend([0x05, 0, 0, 0, 0]);
        let client = Digest::of(client_data.as_bytes());
        let message = [authenticator_data.as_slice(), client.as_bytes()].concat();
        let signature: p256::ecdsa::Signature = self.passkey.sign(&message);
        PasskeyAnswer {
            challenge: request.challenge,
            identifier: Identifier::parse(&self.identifier).unwrap(),
            credential_id: self.credential_id.clone(),
            assertion: Assertion {
                authenticator_data,
                client_data: client_data.into_bytes(),
                signature: signature.to_der().as_bytes().to_vec(),
            },
        }
    }

    /// What the account's own device answers `asked` with.
    pub fn device_signs(&self, asked: &str) -> String {
        let request = request(asked);
        let answer = DeviceAnswer {
            challenge: request.challenge,
            kid: Digest::of(self.device.verifying_key().as_bytes()),
            signature: self.device.sign(request.digest().as_bytes()).to_bytes(),
        };
        fragment(&answer.to_json())
    }
}

/// A directory that serves the logs a test gave it.
#[derive(Default)]
pub struct Directory {
    logs: Mutex<BTreeMap<String, Vec<String>>>,
    down: AtomicBool,
    /// The most entries of one page, or none for a page of them all.
    page: Option<usize>,
    /// Whose log was asked for, page by page.
    asked: Mutex<Vec<String>>,
    /// The accounts that are closed.
    closed: Mutex<BTreeSet<String>>,
    /// The next answers, each on its way until it is let go.
    slow: Mutex<VecDeque<Token>>,
    /// What its registry answers of the name each account holds.
    names: Mutex<BTreeMap<String, Vec<u8>>>,
    /// Whose name was asked for, and when.
    named: Mutex<Vec<(String, tokio::time::Instant)>>,
    /// The accounts its registry gives no answer of.
    unanswered: Mutex<BTreeSet<String>>,
}

const DOWN: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("directory_down"),
    "The directory cannot be reached.",
);

impl Directory {
    pub fn holding(accounts: &[&Account]) -> Self {
        let directory = Self::default();
        for account in accounts {
            directory.serve(&account.identifier, account.log.clone());
        }
        directory
    }

    /// The same, answering a log `most` entries at a time.
    pub fn in_pages_of(self, most: usize) -> Self {
        Self {
            page: Some(most),
            ..self
        }
    }

    /// Closes `account`, until its log is served again.
    pub fn close(&self, account: &str) {
        self.closed.lock().unwrap().insert(account.to_owned());
    }

    /// Has the next answer that no other call has made slow be on its way
    /// from when it is asked for until what this answers is cancelled. What
    /// it says is of when it was asked for.
    pub fn slow(&self) -> Canceller {
        let (arrives, on_its_way) = Token::new();
        self.slow.lock().unwrap().push_back(on_its_way);
        arrives
    }

    /// Serves `log` as the whole log of `account` from here on.
    pub fn serve(&self, account: &str, log: Vec<String>) {
        self.closed.lock().unwrap().remove(account);
        self.logs.lock().unwrap().insert(account.to_owned(), log);
    }

    /// Has `account` hold `name` at the registry from here on.
    pub fn names(&self, account: &str, name: &str) {
        let answer = format!(
            r#"{{"protocol":"cyfr-handle/v1","registry":"dir.test","handle":"{name}","identifier":"{account}","directory":"https://dir.test"}}"#
        );
        self.answers_of_name(account, answer.into_bytes());
    }

    /// Has the registry answer `answer` of the name `account` holds.
    pub fn answers_of_name(&self, account: &str, answer: Vec<u8>) {
        let mut names = self.names.lock().unwrap();
        names.insert(account.to_owned(), answer);
    }

    /// Has the registry give no answer of `account`, whatever it says of
    /// others.
    pub fn never_answers_of(&self, account: &str) {
        let mut unanswered = self.unanswered.lock().unwrap();
        unanswered.insert(account.to_owned());
    }

    /// Has `account` hold no name at the registry from here on.
    pub fn unnames(&self, account: &str) {
        self.names.lock().unwrap().remove(account);
    }

    /// Whose name was asked for since this was last called.
    pub fn named(&self) -> Vec<String> {
        let named = self.named_at().into_iter();
        named.map(|(account, _)| account).collect()
    }

    /// The same, each with when it was.
    pub fn named_at(&self) -> Vec<(String, tokio::time::Instant)> {
        std::mem::take(&mut self.named.lock().unwrap())
    }

    /// Whose log was asked for since this was last called, page by page.
    pub fn asked(&self) -> Vec<String> {
        std::mem::take(&mut self.asked.lock().unwrap())
    }

    /// The whole log of `account` as it is served.
    pub fn log_of(&self, account: &str) -> Vec<String> {
        self.logs.lock().unwrap()[account].clone()
    }

    /// Whether it answers at all.
    pub fn reachable(&self, up: bool) {
        self.down.store(!up, Ordering::Relaxed);
    }
}

impl DirectoryTransport for Directory {
    fn log(&self, account: &str, from: u64) -> BoxFuture<'_, Result<Logged, Refusal>> {
        self.asked.lock().unwrap().push(account.to_owned());
        let answer = if self.down.load(Ordering::Relaxed) {
            Err(DOWN)
        } else if self.closed.lock().unwrap().contains(account) {
            Ok(Logged::Closed)
        } else {
            let logs = self.logs.lock().unwrap();
            logs.get(account).ok_or(ACCOUNT_UNKNOWN).map(|log| {
                let most = self.page.unwrap_or(usize::MAX);
                let entries: Vec<_> = log.iter().skip(from as usize).take(most).cloned().collect();
                let head = log.last().map(|last| hash_of(last).to_string());
                // The place of the page's last entry, where there are more.
                let through = from as usize + entries.len();
                let next = if through < log.len() {
                    (through - 1).to_string()
                } else {
                    "null".to_owned()
                };
                let page = format!(
                    r#"{{"identifier":"{account}","from":{from},"next":{next},"head":"{}","length":{},"entries":[{}]}}"#,
                    head.unwrap_or_default(),
                    log.len(),
                    entries.join(",")
                );
                Logged::Page(page.into_bytes())
            })
        };
        let on_its_way = self.slow.lock().unwrap().pop_front();
        Box::pin(async {
            if let Some(on_its_way) = on_its_way {
                on_its_way.cancelled().await;
            }
            answer
        })
    }

    fn name(&self, account: &str) -> BoxFuture<'_, Result<Naming, Refusal>> {
        let asked = (account.to_owned(), tokio::time::Instant::now());
        self.named.lock().unwrap().push(asked);
        let silent = self.unanswered.lock().unwrap().contains(account);
        let answer = if silent || self.down.load(Ordering::Relaxed) {
            Err(DOWN)
        } else {
            let names = self.names.lock().unwrap();
            Ok(names
                .get(account)
                .map_or(Naming::Nameless, |answer| Naming::Answer {
                    registry: "dir.test".to_owned(),
                    answer: answer.clone(),
                }))
        };
        let on_its_way = self.slow.lock().unwrap().pop_front();
        Box::pin(async {
            if let Some(on_its_way) = on_its_way {
                on_its_way.cancelled().await;
            }
            answer
        })
    }
}
