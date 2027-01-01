// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `native_sign_in.json`: `cyfr-native-sign-in/v2`, and what signs an app in.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

use ed25519_dalek::SigningKey;
use prima::b64;
use prima::digest::Digest;
use prima::identity::Identifier;
use prima::identity::grammar::Address;
use prima::identity::sign_in::parse_fragment;
use prima::testkit::{Vectors, integer, own_vectors, text};
use prism_host::keys::{
    Attended, ConfirmRecord, Holder, HolderError, HolderKind, PublicKey, Signature, Unattended,
};
use prism_host::links::{AttemptId, Return, SCHEME};
use prism_host::outside::Draw;
use prism_host::signin::{
    ATTEMPT_MS, Account, Act, Attempt, CLOCK_MS, Called, Directory, Failure, Holdup, KEPT_MS,
    Pending, Reconciled, SignIn, Signed, Step, is_in_time, reconcile,
};
use prism_host::testkit;
use serde_json::{Value as Json, json};

use crate::{json as read_json, kind_of, steps, value};

fn vectors() -> Vectors {
    own_vectors("native_sign_in")
}

fn bytes(json: &Json) -> [u8; 32] {
    b64::decode_url(text(json)).unwrap().try_into().unwrap()
}

fn kid(json: &Json) -> Digest {
    Digest::parse(text(json)).unwrap()
}

/// What of a device's keys is there: the one it holds, and one no account
/// is known to list.
#[derive(Default)]
struct Held {
    own: Option<PublicKey>,
    pending: Option<PublicKey>,
}

/// A holder that makes the keys the vectors say, in their order.
struct Scripted {
    offers: Mutex<VecDeque<PublicKey>>,
    held: Mutex<Held>,
}

impl Scripted {
    fn new(own: Option<PublicKey>, offers: Vec<PublicKey>) -> Arc<Self> {
        Arc::new(Self {
            offers: Mutex::new(offers.into()),
            held: Mutex::new(Held { own, pending: None }),
        })
    }
}

impl Holder for Scripted {
    fn kind(&self) -> HolderKind {
        HolderKind::Chip
    }

    fn key(&self) -> Option<PublicKey> {
        self.held.lock().unwrap().own
    }

    fn create_pending(&self, _: &Attempt) -> Result<PublicKey, HolderError> {
        let made = self.offers.lock().unwrap().pop_front();
        self.held.lock().unwrap().pending = made;
        made.ok_or(HolderError::Unavailable)
    }

    fn adopt(&self) -> Result<(), HolderError> {
        let mut held = self.held.lock().unwrap();
        held.own = Some(held.pending.take().ok_or(HolderError::Absent)?);
        Ok(())
    }

    fn destroy_pending(&self) -> Result<(), HolderError> {
        let gone = self.held.lock().unwrap().pending.take();
        gone.map(|_| ()).ok_or(HolderError::Absent)
    }

    fn destroy_device(&self) -> Result<(), HolderError> {
        panic!("no attempt destroys the device's own key")
    }

    fn sign_unattended(&self, _: Unattended<'_>) -> Result<Signature, HolderError> {
        panic!("a sign-in signs nothing")
    }

    fn sign_confirmation(&self, _: Attended, _: &ConfirmRecord) -> Result<Signature, HolderError> {
        panic!("a sign-in signs nothing")
    }
}

/// The attempts the vectors say, in their order.
struct Drawn(Mutex<VecDeque<[u8; 32]>>);

impl Drawn {
    fn new(attempts: impl IntoIterator<Item = [u8; 32]>) -> Self {
        Self(Mutex::new(attempts.into_iter().collect()))
    }
}

impl Draw for Drawn {
    fn fill(&self, bytes: &mut [u8]) {
        let drawn = self.0.lock().unwrap().pop_front();
        bytes.copy_from_slice(&drawn.expect("an attempt is drawn"));
    }
}

/// One of `logs`, as a directory answers it, or none for null, with what the
/// registry says of the account's name.
fn directory(vectors: &Vectors, log: &Json, name: Option<&Json>) -> Directory {
    let Some(log) = log.as_str() else {
        return Directory::Unreachable;
    };
    let handle = match name.map(text) {
        None => Called::Held(text(&vectors.section("account")["handle"]).to_owned()),
        Some("none") => Called::Nothing,
        Some("unread") => Called::Unread,
        Some(other) => panic!("{other}"),
    };
    let entries = vectors.section("logs")[log].as_array();
    Directory::Answered {
        log: entries.expect(log).iter().map(value).collect(),
        handle,
    }
}

fn step_json(step: &Step) -> Json {
    match step {
        Step::Start => json!("start"),
        Step::Waiting { instead: false } => json!("waiting"),
        Step::Waiting { instead: true } | Step::Passkey(_) => {
            panic!("these sign in by the pages alone")
        }
        Step::SigningIn(None) => json!("signing_in"),
        Step::SigningIn(Some(why)) => json!({"signing_in": match why {
            Holdup::Unread => "unread",
            Holdup::Untaken => "untaken",
        }}),
        Step::Failed(why) => json!({"failed": match why {
            Failure::NotAnswered => "not_answered",
            Failure::Expired => "expired",
            Failure::HeldUp => "held_up",
            Failure::NotListed => "not_listed",
            Failure::UnknownPasskey => "unknown_passkey",
            Failure::NotTrusted => "not_trusted",
            Failure::AccountNewer => "account_newer",
            Failure::Unreachable => "unreachable",
            Failure::NoKey => "no_key",
            Failure::OtherAccount => "other_account",
            Failure::KeyUnopened => "key_unopened",
            Failure::Unread => "unread",
            Failure::KeyLocked => "key_locked",
            Failure::LockUnwatched => "lock_unwatched",
            Failure::NoBrowser => "no_browser",
        }}),
    }
}

fn act_json(act: &Act) -> Json {
    let written = |value| read_json(&prima::json::write(value));
    match act {
        Act::Keep(pending) => json!({"keep": written(&pending.to_json())}),
        Act::Forget => json!({"forget": true}),
        Act::Remember(account) => json!({"remember": written(&account.to_json())}),
        Act::Open(_) => json!({"open": true}),
        Act::Ask(_) | Act::Unask => panic!("these sign in by the pages alone"),
        Act::Read(account) => json!({"read": account.to_string()}),
        Act::Append(account, entry) => {
            json!({"append": {"account": account.to_string(), "entry": entry.hash().to_string()}})
        }
        Act::Show(step) => json!({"show": step_json(step)}),
        Act::SignedIn(account) => json!({"signed_in": account.to_string()}),
    }
}

#[test]
fn a_code_is_the_first_of_its_keys_name() {
    let vectors = vectors();
    let read = [
        "protocol",
        "version",
        "limits",
        "account",
        "keys",
        "requests",
        "ends",
        "asked",
        "returns",
        "scheme",
        "refused",
        "logs",
        "reconciliations",
        "exchanges",
    ];
    vectors.assert_sections(&read, &[]);
    assert_eq!(vectors.section("protocol"), "cyfr-native-sign-in/v2");
    assert_eq!(vectors.section("scheme"), SCHEME);
    let limits = vectors.section("limits");
    assert_eq!(limits["attempt_ms"], ATTEMPT_MS);
    assert_eq!(limits["clock_ms"], CLOCK_MS);
    assert_eq!(limits["kept_ms"], KEPT_MS);
    assert_eq!(limits["attempt_bytes"], 32);
    for case in vectors.cases("keys") {
        assert_eq!(PublicKey(bytes(&case["key"])).kid(), kid(&case["kid"]));
    }
}

/// What the passkey signs to say that it was used for an attempt, as the test's
/// own account has it (`FakeLog::proves`).
#[test]
fn a_proof_is_over_the_attempt_and_its_key() {
    for case in vectors().cases("asked") {
        let challenge = kid(&case["challenge"]);
        assert_eq!(Digest::of(text(&case["text"]).as_bytes()), challenge);
        let attempt = AttemptId::parse(text(&case["attempt"])).unwrap();
        let mut log = testkit::FakeLog::new(1);
        log.passkey();
        let proof = log.proves(&attempt, &kid(&case["kid"]));
        let client: Json = serde_json::from_slice(&proof.assertion.client_data).unwrap();
        assert_eq!(client["challenge"], b64::encode_url(challenge.as_bytes()));
    }
}

#[test]
fn the_account_pages_are_opened_with_one_request() {
    let vectors = vectors();
    for case in vectors.cases("requests") {
        let (why, request) = (&case["why"], &case["request"]);
        assert_eq!(request["v"], *vectors.section("version"), "{why}");
        // The key it holds is known by its name alone here, so it is one of
        // `keys`.
        let known = request.get("known").map(|kid| {
            let mut keys = vectors.cases("keys").iter();
            PublicKey(bytes(&keys.find(|it| it["kid"] == *kid).unwrap()["key"]))
        });
        let holder = Scripted::new(known, vec![PublicKey(bytes(&request["key"]))]);
        let account = case["signed_out_of"].as_str().map(|account| Account {
            identifier: Identifier::parse(account).unwrap(),
            handle: Some("alice".to_owned()),
            seq: 0,
            head: Digest::of(b"seen"),
            signed_in: false,
            taken: None,
        });
        let directory = Address::parse(text(&case["origin"])).unwrap();
        let mut sign_in = SignIn::new(holder, directory, account);
        let draw = Drawn::new([bytes(&request["attempt"])]);
        let at = integer(&case["at"]);
        let acts = if case["another"] == true {
            sign_in.start_another(&draw, at)
        } else {
            sign_in.start(&draw, at)
        };
        let [
            Act::Keep(kept),
            Act::Show(Step::Waiting { instead: false }),
            Act::Open(address),
        ] = &acts[..]
        else {
            panic!("{why}: {acts:?}");
        };
        assert_eq!(address.0, text(&case["address"]), "{why}");
        let (_, fragment) = address.0.split_once('#').unwrap();
        assert_eq!(parse_fragment(fragment).unwrap(), value(request), "{why}");
        assert_eq!(kept.to_json(), value(&case["kept"]), "{why}");
        assert_eq!(Pending::read(&kept.to_json()).as_ref(), Ok(kept));
        assert_eq!(integer(&request["expires_at"]), at + ATTEMPT_MS, "{why}");
    }
    // A page reads what this host opens it with, whichever of their clocks is
    // ahead by no more than the room there is. The host asks for a passkey itself
    // over nothing that the page would not read.
    for case in vectors.cases("ends") {
        let (ends, at) = (integer(&case["expires_at"]), integer(&case["at"]));
        assert_eq!(case["read"], is_in_time(ends, at), "{}", case["why"]);
        assert!(!is_in_time(at, at), "it is over as it ends");
    }
}

#[test]
fn a_link_is_one_of_two_endings_or_is_none() {
    let vectors = vectors();
    for case in vectors.cases("returns") {
        let reads = match Return::parse(text(&case["link"])) {
            Some(Return::Done {
                attempt,
                account,
                signed,
            }) => {
                let (named, carried) = match signed {
                    Signed::Entry(entry) => ("entry", entry.to_json()),
                    Signed::Proof(proof) => ("proof", proof.to_json()),
                };
                let carried: Json = serde_json::from_str(&prima::json::write(&carried)).unwrap();
                json!({"done": {"attempt": attempt.encoded(),
                    "account": account.to_string(), named: carried}})
            }
            Some(Return::None { attempt }) => json!({"none": {"attempt": attempt.encoded()}}),
            other => panic!("{}: {other:?}", case["why"]),
        };
        assert_eq!(reads, case["reads"], "{}", case["why"]);
    }
    for case in vectors.cases("refused") {
        let read = Return::parse(text(&case["link"]));
        assert!(read.is_none(), "{}: {read:?}", case["why"]);
    }
}

#[test]
fn a_log_settles_which_key_the_device_holds() {
    let vectors = vectors();
    let mut outcomes = std::collections::BTreeSet::new();
    let mut read = std::collections::BTreeSet::new();
    for case in vectors.cases("reconciliations") {
        let known = case["known"].as_str().map(|it| Digest::parse(it).unwrap());
        let seen = &case["seen"];
        let seen = (!seen.is_null()).then(|| (integer(&seen["seq"]), kid(&seen["head"])));
        let account = Identifier::parse(text(&case["account"])).unwrap();
        let came = reconcile(
            &directory(&vectors, &case["log"], None),
            &account,
            seen,
            &kid(&case["offered"]),
            known.as_ref(),
        );
        let outcome = match came {
            Reconciled::Listed(_) => "listed",
            Reconciled::ListedAsKnown(_) => "listed_as_known",
            Reconciled::Absent(_) => "absent",
            Reconciled::Closed => "closed",
            Reconciled::NotTrusted => "not_trusted",
            Reconciled::Newer => "newer",
            Reconciled::Unreachable => "unreachable",
        };
        assert_eq!(outcome, case["outcome"], "{}", case["why"]);
        outcomes.insert(outcome);
        read.extend(case["log"].as_str());
    }
    assert_eq!(outcomes.len(), 5, "{outcomes:?}");
    for exchange in vectors.cases("exchanges") {
        read.extend(exchange["device"]["log"].as_str());
        for (_, step) in steps(exchange) {
            read.extend(step.get("directory").and_then(Json::as_str));
        }
    }
    let logs = vectors.section("logs").as_object().unwrap();
    let unread = logs.keys().filter(|it| !read.contains(it.as_str()));
    assert_eq!(unread.collect::<Vec<_>>(), [""; 0], "each log is read");
}

/// A device and its app, and what the app keeps between its processes.
struct Device {
    holder: Arc<Scripted>,
    draw: Drawn,
    sign_in: SignIn,
    kept: Option<Pending>,
    /// Whose log is read.
    asked: Option<Identifier>,
}

impl Device {
    fn new(vectors: &Vectors, device: &Json) -> Self {
        let offers = prima::testkit::cases(&device["offers"]).iter().map(|it| {
            let seed = SigningKey::from_bytes(&bytes(&it["seed"]));
            assert_eq!(seed.verifying_key().to_bytes(), bytes(&it["key"]));
            PublicKey(bytes(&it["key"]))
        });
        let own = device["known"].as_str().map(|kid| {
            let mut keys = vectors.cases("keys").iter();
            PublicKey(bytes(&keys.find(|it| it["kid"] == kid).unwrap()["key"]))
        });
        // The last entry of the log its account was seen at.
        let account = device["log"].as_str().map(|name| {
            let log = vectors.section("logs")[name].as_array().unwrap();
            let last = prima::identity::Entry::read(&value(log.last().unwrap())).unwrap();
            Account {
                identifier: Identifier::parse(text(&vectors.section("account")["identifier"]))
                    .unwrap(),
                handle: Some(text(&vectors.section("account")["handle"]).to_owned()),
                seq: last.seq,
                head: last.hash(),
                signed_in: false,
                taken: None,
            }
        });
        let holder = Scripted::new(own, offers.collect());
        let attempts = prima::testkit::cases(&device["attempts"]).iter().map(bytes);
        Self {
            draw: Drawn::new(attempts),
            sign_in: SignIn::new(holder.clone(), testkit::directory(), account),
            holder,
            kept: None,
            asked: None,
        }
    }

    /// Another process of the app, started with `link`.
    fn restarted(&mut self, link: Option<&str>, at: u64) -> Vec<Act> {
        let account = self.sign_in.account().cloned();
        let begun = self.sign_in.begun().to_vec();
        self.sign_in = SignIn::new(self.holder.clone(), testkit::directory(), account);
        self.sign_in.started(self.kept.clone(), begun, link, at)
    }

    /// How the device is left.
    fn stands(&self) -> Json {
        let held = self.holder.held.lock().unwrap();
        json!({"signed_in": self.sign_in.is_signed_in(),
            "key": held.own.map(|key| key.kid().to_string()),
            "pending": held.pending.is_some()})
    }
}

const HAPPENS: [&str; 8] = [
    "starts",
    "starts_another",
    "link",
    "directory",
    "cancels",
    "signs_out",
    "ticks",
    "restarts",
];

#[test]
fn an_app_is_signed_in_by_what_a_passkey_signed_and_by_nothing_else() {
    let vectors = vectors();
    let mut signed_in = 0;
    for exchange in vectors.cases("exchanges") {
        let mut device = Device::new(&vectors, &exchange["device"]);
        for (why, step) in steps(exchange) {
            let at = integer(&step["at"]);
            let before = device.sign_in.is_signed_in();
            let (happens, held) = kind_of(step, &HAPPENS);
            let sign_in = &mut device.sign_in;
            let acts = match happens {
                "starts" => sign_in.start(&device.draw, at),
                "starts_another" => sign_in.start_another(&device.draw, at),
                "link" => sign_in.returned(&Return::parse(text(held)).expect(&why), at),
                "directory" => {
                    let of = device.asked.expect(&why);
                    sign_in.read(&of, &directory(&vectors, held, step.get("name")), at)
                }
                "cancels" => sign_in.cancel(at),
                "signs_out" => sign_in.sign_out(),
                "ticks" => sign_in.tick(at),
                _ => device.restarted(held.as_str(), at),
            };
            for act in &acts {
                match act {
                    Act::Keep(pending) => device.kept = Some(pending.clone()),
                    Act::Forget => device.kept = None,
                    Act::Read(account) | Act::Append(account, _) => device.asked = Some(*account),
                    _ => {}
                }
            }
            let acts: Vec<Json> = acts.iter().map(act_json).collect();
            assert_eq!(Json::from(acts), step["acts"], "{why}");
            assert_eq!(device.stands(), step["stands"], "{why}");
            // A pending key and its record are there together.
            assert_eq!(device.kept.is_some(), step["stands"]["pending"], "{why}");
            if !before && device.sign_in.is_signed_in() {
                assert_eq!(happens, "directory", "the log has the last word: {why}");
                signed_in += 1;
            }
        }
    }
    assert!(signed_in > 0);
}
