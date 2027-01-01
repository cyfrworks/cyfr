// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use super::*;
use crate::links::SCHEME;
use crate::testkit::{FakeDraw, FakeHolder, FakeLockWatch, FakeLog, Holds, directory};

/// A device, its account's log, and what the app has kept of them.
struct Device {
    holder: Arc<FakeHolder>,
    draw: FakeDraw,
    log: FakeLog,
    sign_in: SignIn,
}

impl Device {
    /// One nobody signed in on, of a person whose account has a passkey.
    fn new() -> Self {
        let watch = Arc::new(FakeLockWatch::unlocked());
        let holder = Arc::new(FakeHolder::empty(watch));
        Self {
            sign_in: SignIn::new(holder.clone(), directory(), None),
            holder,
            draw: FakeDraw::default(),
            log: with_passkey(1),
        }
    }

    /// One that was signed in, and out again: its key is still listed.
    fn signed_out() -> Self {
        let mut device = Self::new();
        let pending = device.start(0);
        let back = device.done(&pending);
        assert!(is_in(&device.goes_through(&back, 1)));
        device.sign_in.sign_out();
        device
    }

    fn start(&mut self, now: Millis) -> Pending {
        let acts = self.sign_in.start(&self.draw, now);
        let [
            Act::Keep(pending),
            Act::Show(Step::Waiting { instead: false }),
            Act::Open(_),
        ] = &acts[..]
        else {
            panic!("{acts:?}");
        };
        pending.clone()
    }

    /// The key a pending record is of, as the fake holder makes it.
    fn offered(&self, pending: &Pending) -> PublicKey {
        self.holder.create_pending(&pending.attempt).unwrap()
    }

    /// What the pages hand back for a new key: the entry that lists it.
    fn done(&self, pending: &Pending) -> Return {
        Return::Done {
            attempt: pending.attempt.id,
            account: self.log.account(),
            signed: Signed::Entry(Box::new(self.log.signs(self.offered(pending)))),
        }
    }

    /// And for a computer whose key the account lists: that the passkey was
    /// used for the attempt.
    fn proven(&self, pending: &Pending) -> Return {
        let proof = self.log.proves(&pending.attempt.id, &pending.kid);
        Return::Done {
            attempt: pending.attempt.id,
            account: self.log.account(),
            signed: Signed::Proof(Box::new(proof)),
        }
    }

    fn answered(&self) -> Directory {
        Directory::Answered {
            log: self.log.values(),
            handle: Called::Held("alice".to_owned()),
        }
    }

    fn read(&mut self, now: Millis) -> Vec<Act> {
        let directory = self.answered();
        self.sign_in.read(&self.log.account(), &directory, now)
    }

    /// The directory takes what the app sent it.
    fn takes(&mut self, acts: &[Act]) {
        let [Act::Keep(pending), Act::Append(account, entry)] = acts else {
            panic!("{acts:?}");
        };
        assert!(pending.is_sent && *account == self.log.account());
        self.log.takes((**entry).clone());
    }

    /// `back` comes, and everything after it goes well: what the last reading
    /// of the log comes to.
    fn goes_through(&mut self, back: &Return, now: Millis) -> Vec<Act> {
        let account = self.log.account();
        assert_eq!(self.sign_in.returned(back, now), goes_on(account));
        let acts = self.read(now);
        if !matches!(&acts[..], [Act::Keep(_), Act::Append(..)]) {
            return acts;
        }
        self.takes(&acts);
        self.read(now)
    }

    /// The process ends and another starts, with what was kept.
    fn restarted(&mut self, kept: Option<Pending>, link: Option<&str>, now: Millis) -> Vec<Act> {
        let account = self.sign_in.account().cloned();
        let begun = self.sign_in.begun().to_vec();
        self.sign_in = SignIn::new(self.holder.clone(), directory(), account);
        self.sign_in.started(kept, begun, link, now)
    }
}

fn with_passkey(seed: u8) -> FakeLog {
    let mut log = FakeLog::new(seed);
    log.passkey();
    log
}

fn shown(acts: &[Act]) -> Option<&Step> {
    acts.iter().rev().find_map(|act| match act {
        Act::Show(step) => Some(step),
        _ => None,
    })
}

/// What a return that is looked at comes to: its person sees that it goes on,
/// and the log of `account` is read.
fn goes_on(account: Identifier) -> [Act; 2] {
    [Act::Show(Step::SigningIn(None)), Act::Read(account)]
}

/// Whether that signs alice in, and is all.
fn is_in(acts: &[Act]) -> bool {
    matches!(acts, [Act::Forget, Act::Remember(it), Act::SignedIn(account)]
        if it.signed_in && it.identifier == *account && it.handle.as_deref() == Some("alice"))
}

/// The link the pages come back by, with what `back` brings.
fn link(back: &Return) -> String {
    let Return::Done {
        attempt,
        account,
        signed,
    } = back
    else {
        panic!("{back:?}");
    };
    let signed = match signed {
        Signed::Entry(entry) => object([
            ("account", account.to_string().as_str().into()),
            ("entry", entry.to_json()),
        ]),
        Signed::Proof(proof) => object([("proof", proof.to_json())]),
    };
    let (attempt, signed) = (attempt.encoded(), fragment(&signed));
    format!("{SCHEME}:/account/done?attempt={attempt}&signed={signed}")
}

#[test]
fn the_request_names_the_offered_key_and_no_return_address() {
    let mut device = Device::signed_out();
    let known = device.sign_in.known_kid().unwrap();
    let acts = device.sign_in.start(&device.draw, 5_000);
    let [
        Act::Keep(pending),
        Act::Show(Step::Waiting { instead: false }),
        Act::Open(url),
    ] = &acts[..]
    else {
        panic!("{acts:?}");
    };
    assert_eq!(pending.attempt.expires_at, 5_000 + ATTEMPT_MS);
    assert_eq!(pending.account, Some(device.log.account()));
    // What its page says of where the browser opens is where this one does.
    let pages = format!("https://{}/account/device#", device.sign_in.accounts());
    let request = url.0.strip_prefix(pages.as_str()).unwrap();
    assert_eq!(pages, "https://account.example/account/device#");
    let request = parse_fragment(request).unwrap();
    let said = |name: &str| {
        request
            .get(name)
            .and_then(Value::as_text)
            .unwrap()
            .to_owned()
    };
    let names: Vec<&str> = request.as_object().unwrap().names().collect();
    let all = ["account", "attempt", "expires_at", "key", "known", "v"];
    assert_eq!(names, all);
    let key: [u8; 32] = prima::b64::decode_url(&said("key"))
        .unwrap()
        .try_into()
        .unwrap();
    assert_eq!(pending.kid, Digest::of(&key));
    assert_eq!(said("known"), known.to_string());
    assert_eq!(said("account"), device.log.account().to_string());
    let ends = request.get("expires_at").and_then(Value::as_integer);
    assert_eq!(ends, Some(pending.attempt.expires_at));
    // One attempt is open at a time.
    assert!(device.sign_in.start(&device.draw, 5_001).is_empty());
}

/// The pages sign, the app writes, and the log has the last word.
#[test]
fn what_the_passkey_signed_is_written_by_the_app_and_signs_its_person_in() {
    let mut device = Device::new();
    let pending = device.start(0);
    assert_eq!(
        (pending.account, pending.is_sent),
        (None, false),
        "whose it is, nobody knows yet"
    );
    let back = device.done(&pending);
    let account = device.log.account();
    assert_eq!(device.sign_in.returned(&back, 10), goes_on(account));
    // It is kept that the entry was sent before it is.
    let acts = device.read(20);
    let [Act::Keep(kept), Act::Append(to, entry)] = &acts[..] else {
        panic!("{acts:?}");
    };
    assert_eq!(
        (kept.account, kept.is_sent, *to),
        (Some(account), true, account)
    );
    assert_eq!(**entry, device.log.signs(device.offered(&pending)));
    assert_eq!(device.holder.holds(), Holds::Pending);
    assert!(!device.sign_in.is_signed_in());
    device.takes(&acts);
    let acts = device.read(30);
    assert!(is_in(&acts), "{acts:?}");
    assert_eq!(device.holder.holds(), Holds::Own);
    assert_eq!(device.sign_in.known_kid(), Some(pending.kid));
    assert!(device.sign_in.is_signed_in());
    assert!(device.sign_in.start(&device.draw, 32).is_empty());
}

/// Nobody hears whether an entry came there. It is sent again, and the log is
/// what counts.
#[test]
fn an_entry_whose_answer_is_lost_is_sent_again() {
    let mut device = Device::new();
    let pending = device.start(0);
    let account = device.log.account();
    device.sign_in.returned(&device.done(&pending), 1);
    let sent = device.read(2);
    let [_, append] = &sent[..] else {
        panic!("{sent:?}");
    };
    // It did not come there, or its directory does not answer.
    let mut now = 2;
    for directory in [device.answered(), Directory::Unreachable, device.answered()] {
        device.sign_in.read(&account, &directory, now);
        now = device.sign_in.due().unwrap();
        assert_eq!(device.sign_in.tick(now), std::slice::from_ref(append));
    }
    // It did, twice or not.
    device.takes(&sent);
    assert!(is_in(&device.read(now)));
}

/// Where the log lists the offered key already, a proof is held to it as
/// anywhere: one that no passkey of the account made signs nobody in.
#[test]
fn a_proof_is_held_to_the_log_where_that_lists_the_offered_key() {
    for is_theirs in [true, false] {
        let mut device = Device::new();
        let pending = device.start(0);
        let entry = device.log.signs(device.offered(&pending));
        device.log.takes(entry);
        let (attempt, account) = (pending.attempt.id, device.log.account());
        let mut proof = if is_theirs {
            device.log.proves(&attempt, &pending.kid)
        } else {
            with_passkey(9).proves(&attempt, &pending.kid)
        };
        proof.identifier = account;
        let back = Return::Done {
            attempt,
            account,
            signed: Signed::Proof(Box::new(proof)),
        };
        let acts = device.goes_through(&back, 1);
        assert_eq!(is_in(&acts), is_theirs, "{acts:?}");
        let held = if is_theirs {
            Holds::Own
        } else {
            Holds::Nothing
        };
        assert_eq!(device.holder.holds(), held);
    }
}

/// A computer that the account lists already keeps its key. Whoever sits there
/// used the passkey, for this very attempt.
#[test]
fn a_known_key_signs_in_by_a_proof_that_the_passkey_was_used() {
    let mut device = Device::signed_out();
    let known = device.sign_in.known_kid().unwrap();
    let pending = device.start(100);
    assert_eq!(device.holder.holds(), Holds::Pending);
    let entries = device.log.values().len();
    let acts = device.goes_through(&device.proven(&pending), 101);
    // The pending key is gone, and nothing was written.
    assert!(is_in(&acts), "{acts:?}");
    assert_eq!(device.holder.holds(), Holds::Own);
    assert_eq!(device.sign_in.known_kid(), Some(known));
    assert_eq!(device.log.values().len(), entries);

    // One of another attempt is no return of this one, and one that another
    // passkey made, or for another key, signs nobody in.
    let mut device = Device::signed_out();
    let before = device.start(100);
    let old = device.proven(&before);
    device.sign_in.cancel(101);
    let pending = device.start(102);
    let Return::Done { signed, .. } = old else {
        panic!("{old:?}");
    };
    let account = device.log.account();
    let attempt = pending.attempt.id;
    let carried = Return::Done {
        attempt,
        account,
        signed,
    };
    assert_eq!(device.sign_in.returned(&carried, 103), []);
    let stranger = with_passkey(9);
    for proof in [
        stranger.proves(&attempt, &pending.kid),
        device.log.proves(&attempt, &before.kid),
    ] {
        let mut device = Device::signed_out();
        device.start(100);
        device.sign_in.cancel(101);
        let again = device.start(102);
        assert_eq!(again.attempt.id, attempt, "the same are drawn again");
        let signed = Signed::Proof(Box::new(proof));
        let back = Return::Done {
            attempt,
            account,
            signed,
        };
        let acts = device.goes_through(&back, 103);
        assert_eq!(
            acts,
            [Act::Forget, Act::Show(Step::Failed(Failure::NotListed))]
        );
        assert!(!device.sign_in.is_signed_in());
        assert_eq!(
            device.sign_in.known_kid(),
            Some(known),
            "it keeps what it had"
        );
    }
}

#[test]
fn a_return_that_is_not_the_open_attempts_changes_nothing() {
    let mut device = Device::signed_out();
    let pending = device.start(0);
    let other = AttemptId::draw(&device.draw);
    let account = device.log.account();
    let attempt = pending.attempt.id;
    let done = |attempt, entry| Return::Done {
        attempt,
        account,
        signed: Signed::Entry(Box::new(entry)),
    };
    let ours = device.log.signs(device.offered(&pending));
    // What a stranger's link has the passkey sign is for the stranger's key.
    let strangers = device.log.signs(PublicKey([8; 32]));
    let mut removes = ours.clone();
    removes.change = Change::RemoveKey { kid: pending.kid };
    let mut recovers = ours.clone();
    recovers.signer = Signer::Recovery(pending.kid);
    for (why, back, now, is_unasked) in [
        ("another attempt", done(other, ours.clone()), 1, true),
        ("another key", done(attempt, strangers), 1, true),
        ("another change", done(attempt, removes), 1, true),
        ("by a recovery key", done(attempt, recovers), 1, true),
        ("too late", done(attempt, ours), ATTEMPT_MS, false),
        ("none of another", Return::None { attempt: other }, 1, false),
        ("none too late", Return::None { attempt }, ATTEMPT_MS, false),
    ] {
        assert!(!device.sign_in.awaits(&back, now), "{why}");
        assert!(device.sign_in.returned(&back, now).is_empty(), "{why}");
        assert_eq!(device.sign_in.is_unasked(&back, now), is_unasked, "{why}");
    }
    // It is open still, and taken once.
    let back = device.done(&pending);
    assert!(device.sign_in.awaits(&back, 2));
    assert!(!device.sign_in.returned(&back, 2).is_empty());
    assert!(!device.sign_in.awaits(&back, 2));
    assert!(device.sign_in.returned(&back, 2).is_empty());
}

/// An entry has its place, its signer and its signature. One that does not
/// follow is sent to nobody, and its key goes.
#[test]
fn an_entry_that_does_not_follow_is_not_sent() {
    type Spoils = fn(&mut Device, &mut Entry, PublicKey);
    let spoils: [(&str, Spoils); 4] = [
        ("the account changed meanwhile", |device, _, _| {
            device.log.add(PublicKey([7; 32]));
        }),
        ("altered after it was signed", |_, entry, _| entry.at += 1),
        ("by a passkey the account does not list", |_, entry, key| {
            *entry = with_passkey(9).signs(key);
        }),
        ("by one that was removed", |device, entry, _| {
            let Signer::Key(kid) = entry.signer else {
                panic!("a passkey signed it");
            };
            device.log.remove(kid);
        }),
    ];
    for (why, spoil) in spoils {
        let mut device = Device::new();
        let pending = device.start(0);
        let key = device.offered(&pending);
        let mut entry = device.log.signs(key);
        spoil(&mut device, &mut entry, key);
        let back = Return::Done {
            attempt: pending.attempt.id,
            account: device.log.account(),
            signed: Signed::Entry(Box::new(entry)),
        };
        let acts = device.goes_through(&back, 1);
        let told = Act::Show(Step::Failed(Failure::NotListed));
        assert_eq!(acts, [Act::Forget, told], "{why}");
        assert_eq!(device.holder.holds(), Holds::Nothing, "{why}");
        assert_eq!(device.sign_in.account(), None, "{why}");
    }
}

#[test]
fn a_log_that_cannot_be_trusted_adopts_nothing() {
    type Spoils = fn(&mut Device) -> Vec<Value>;
    let spoils: [(&str, Spoils); 4] = [
        ("an entry that does not follow", |device| {
            let mut log = device.log.values();
            log.swap(1, 2);
            log
        }),
        ("a log that is shorter than was seen", |device| {
            device.log.values()[..1].to_vec()
        }),
        ("another account's", |device| {
            let mut other = FakeLog::new(9);
            other.add(device.holder.key());
            other.values()
        }),
        ("no log", |_| Vec::new()),
    ];
    for (why, spoil) in spoils {
        let mut device = Device::signed_out();
        let known = device.sign_in.known();
        let pending = device.start(0);
        device.sign_in.returned(&device.done(&pending), 1);
        let log = spoil(&mut device);
        let handle = Called::Held("alice".to_owned());
        let acts = device.sign_in.read(
            &device.log.account(),
            &Directory::Answered { log, handle },
            2,
        );
        let shown = Act::Show(Step::Failed(Failure::NotTrusted));
        assert_eq!(acts, [Act::Forget, shown], "{why}");
        assert_eq!(device.sign_in.known(), known, "{why}");
        assert!(!device.sign_in.is_signed_in());
    }
}

/// A kind of entry that this release does not know says that the app is what
/// has to change, and breaks nothing: no key is adopted, and the one that is
/// here stays.
#[test]
fn an_account_of_a_later_release_is_told_to_update_the_app() {
    let mut device = Device::signed_out();
    let known = device.sign_in.known();
    let pending = device.start(0);
    device.sign_in.returned(&device.done(&pending), 1);
    let mut log = device.log.values();
    let Some(Value::Object(last)) = log.last_mut() else {
        panic!("an entry is an object")
    };
    last.insert("kind".to_owned(), "reclaim".into());
    let handle = Called::Held("alice".to_owned());
    let answered = Directory::Answered { log, handle };
    let acts = device.sign_in.read(&device.log.account(), &answered, 2);
    let shown = Act::Show(Step::Failed(Failure::AccountNewer));
    assert_eq!(acts, [Act::Forget, shown]);
    assert_eq!(device.sign_in.known(), known);
    assert!(!device.sign_in.is_signed_in());
}

/// The registry says what an account is called, and nothing else goes by it: a
/// name that is not to be read holds up no sign-in, and takes none away.
#[test]
fn a_name_is_what_was_read_last() {
    let named = |device: &Device, handle| Directory::Answered {
        log: device.log.values(),
        handle,
    };
    let alice = || Some("alice".to_owned());
    // As an account is found, by an app that knew it as alice's or did not.
    for (is_known, handle, called) in [
        (false, Called::Unread, None),
        (true, Called::Unread, alice()),
        (true, Called::Nothing, None),
        (false, Called::Held("alice".to_owned()), alice()),
    ] {
        let mut device = Device::signed_out();
        if !is_known {
            device.sign_in.account = None;
        }
        let pending = device.start(0);
        device.sign_in.returned(&device.proven(&pending), 1);
        let directory = named(&device, handle);
        let acts = device.sign_in.read(&device.log.account(), &directory, 2);
        let [Act::Forget, Act::Remember(account), Act::SignedIn(_)] = &acts[..] else {
            panic!("{acts:?}");
        };
        assert_eq!(account.handle, called, "{is_known}, {directory:?}");
        assert_eq!(Account::read(&account.to_json()).as_ref(), Ok(account));
    }
    // And as its log is read again. A key that is gone from it is gone, whether
    // or not the name was read.
    let mut device = Device::signed_out();
    device.sign_in.account.as_mut().unwrap().signed_in = true;
    for (handle, called, is_new) in [
        (Called::Unread, alice(), false),
        (Called::Held("ada".to_owned()), Some("ada".to_owned()), true),
        (Called::Unread, Some("ada".to_owned()), false),
        (Called::Nothing, None, true),
    ] {
        device.sign_in.check();
        let directory = named(&device, handle);
        let acts = device.sign_in.read(&device.log.account(), &directory, 3);
        assert_eq!(device.sign_in.account().unwrap().handle, called);
        assert_eq!(acts.len(), usize::from(is_new), "{acts:?}");
    }
    device.log.remove(device.holder.key().kid());
    device.sign_in.check();
    let directory = named(&device, Called::Unread);
    device.sign_in.read(&device.log.account(), &directory, 4);
    assert!(!device.sign_in.is_signed_in());
    assert_eq!(device.holder.holds(), Holds::Nothing);
}

/// The same entries but for one that was replaced: a log that forks from the
/// head the host saw.
#[test]
fn a_log_that_forks_is_not_trusted() {
    let mut log = FakeLog::new(1);
    let key = |nth| crate::keys::PublicKey([nth; 32]);
    log.add(key(1));
    let seen = log.head();
    let account = log.account();
    log.add(key(2));
    let read = |log: &FakeLog| {
        let directory = Directory::Answered {
            log: log.values(),
            handle: Called::Unread,
        };
        reconcile(&directory, &account, Some(seen), &key(2).kid(), None)
    };
    assert!(matches!(read(&log), Reconciled::Listed(_)));
    let mut fork = FakeLog::new(1);
    fork.add(key(3));
    fork.add(key(2));
    assert_eq!(read(&fork), Reconciled::NotTrusted);
}

#[test]
fn a_directory_that_does_not_answer_decides_nothing() {
    let mut device = Device::new();
    let pending = device.start(0);
    let (account, nothing) = (device.log.account(), Directory::Unreachable);
    device.sign_in.returned(&device.done(&pending), 1);
    let waits = |why| [Act::Show(Step::SigningIn(Some(why)))];
    let acts = device.sign_in.read(&account, &nothing, 2);
    assert_eq!(acts, waits(Holdup::Unread));
    assert_eq!(device.holder.holds(), Holds::Pending);
    assert_eq!(device.sign_in.due(), Some(252));
    // It is under way: it is not begun again.
    assert!(device.sign_in.start(&device.draw, 100).is_empty());
    assert_eq!(device.sign_in.tick(252), [Act::Read(account)]);
    // Within the attempt's time what the passkey signed is good still.
    let sent = device.read(253);
    device.takes(&sent);
    // The entry came there, and nobody heard so before the time was over: the
    // key is settled, and signs nobody in.
    assert!(device.sign_in.read(&account, &nothing, 254).is_empty());
    let mut now = ATTEMPT_MS;
    let acts = device.sign_in.tick(now);
    assert_eq!(acts, [Act::Show(Step::Failed(Failure::HeldUp))]);
    // Nobody waits for it any more, and nobody hears of it. Trying to begin
    // again asks it at once.
    device.sign_in.tick(now);
    assert!(device.sign_in.read(&account, &nothing, now).is_empty());
    let acts = device.sign_in.start(&device.draw, now);
    assert_eq!(acts, [Act::Show(Step::Failed(Failure::Unreachable))]);
    assert_eq!(device.sign_in.due(), Some(now));
    while now < ATTEMPT_MS + 60_000 {
        now = now.max(device.sign_in.due().unwrap());
        assert_eq!(device.sign_in.tick(now), [Act::Read(account)]);
        assert!(device.sign_in.read(&account, &nothing, now).is_empty());
    }
    let acts = device.read(now);
    assert!(
        acts.is_empty(),
        "it is waited for, and was not asked: {acts:?}"
    );
    now = device.sign_in.due().unwrap();
    device.sign_in.tick(now);
    let acts = device.read(now);
    assert!(matches!(&acts[..], [Act::Forget, Act::Remember(it)] if !it.signed_in));
    assert_eq!(device.sign_in.known_kid(), Some(pending.kid));
    assert!(!device.sign_in.is_signed_in());
}

/// Whoever is back has done their part. They hear that it goes on, and once
/// each time what it waits for becomes another thing.
#[test]
fn whoever_is_back_hears_what_it_waits_for() {
    let mut device = Device::new();
    let pending = device.start(0);
    let (account, nothing) = (device.log.account(), Directory::Unreachable);
    let back = device.done(&pending);
    assert_eq!(device.sign_in.returned(&back, 1), goes_on(account));
    assert!(matches!(
        &device.read(2)[..],
        [Act::Keep(_), Act::Append(..)]
    ));
    // It was sent, and the directory did not take it.
    let says = |why| vec![Act::Show(Step::SigningIn(Some(why)))];
    let mut now = 3;
    for (answers, hears) in [
        (true, says(Holdup::Untaken)),
        (true, Vec::new()),
        (false, says(Holdup::Unread)),
        (false, Vec::new()),
        (true, says(Holdup::Untaken)),
    ] {
        let directory = if answers {
            device.answered()
        } else {
            nothing.clone()
        };
        let acts = device.sign_in.read(&account, &directory, now);
        assert_eq!(acts, hears, "at {now}");
        now = device.sign_in.due().unwrap();
        // The entry is sent again each time.
        let acts = device.sign_in.tick(now);
        assert!(matches!(&acts[..], [Act::Append(to, _)] if *to == account));
    }
    // A reading that ends with the time, and with nothing, says so itself.
    let mut device = Device::signed_out();
    let pending = device.start(0);
    device.sign_in.returned(&device.proven(&pending), 1);
    let account = device.log.account();
    let acts = device.sign_in.read(&account, &nothing, ATTEMPT_MS);
    let told = Act::Show(Step::Failed(Failure::HeldUp));
    assert_eq!(acts, [Act::Forget, told]);
    assert_eq!(device.sign_in.due(), None);
}

#[test]
fn a_key_that_was_sent_is_kept_a_day_for_its_directory_and_no_longer() {
    let mut device = Device::new();
    let pending = device.start(0);
    let (account, nothing) = (device.log.account(), Directory::Unreachable);
    device.sign_in.returned(&device.done(&pending), 1);
    device.read(2);
    device.sign_in.read(&account, &nothing, 3);
    device.sign_in.tick(ATTEMPT_MS);
    device.sign_in.tick(ATTEMPT_MS);
    let late = ATTEMPT_MS + KEPT_MS - 1;
    device.sign_in.read(&account, &nothing, late);
    assert_eq!(device.holder.holds(), Holds::Pending);
    let due = device.sign_in.due().unwrap();
    assert_eq!(device.sign_in.tick(due), [Act::Forget]);
    assert_eq!(device.holder.holds(), Holds::Nothing);
}

/// Each way an attempt ends leaves the app signed out. A key that was never
/// sent anywhere is on no account and goes at once, asking nobody. One that
/// was is asked after, and is the device's where the account lists it.
#[test]
fn an_attempt_that_ends_signs_nobody_in() {
    type Ends = fn(&mut Device, &Pending) -> Vec<Act>;
    let ends: [(&str, Ends, Step); 3] = [
        ("cancelled", |it, _| it.sign_in.cancel(5), Step::Start),
        (
            "expired",
            |it, _| it.sign_in.tick(ATTEMPT_MS),
            Step::Failed(Failure::Expired),
        ),
        (
            "a restart",
            |it, pending| it.restarted(Some(pending.clone()), None, 5),
            Step::Start,
        ),
    ];
    for (why, end, says) in ends {
        let mut device = Device::signed_out();
        let known = device.sign_in.known_kid();
        let pending = device.start(0);
        let acts = end(&mut device, &pending);
        assert_eq!(acts, [Act::Forget, Act::Show(says.clone())], "{why}");
        assert_eq!(device.sign_in.known_kid(), known, "{why}");
        assert_eq!(device.holder.holds(), Holds::Own, "{why}");

        for landed in [true, false] {
            let mut device = Device::signed_out();
            let known = device.sign_in.known_kid().unwrap();
            let pending = device.start(0);
            // The account lists the key that this device has, and another one
            // is signed for it all the same.
            device.log.remove(known);
            device.sign_in.returned(&device.done(&pending), 1);
            let sent = device.read(2);
            let [Act::Keep(pending), _] = &sent[..] else {
                panic!("{sent:?}");
            };
            let pending = pending.clone();
            if landed {
                device.takes(&sent);
            }
            let acts = end(&mut device, &pending);
            // Whose entry was sent had done their part in time.
            let says = match &says {
                Step::Failed(Failure::Expired) => Step::Failed(Failure::HeldUp),
                other => other.clone(),
            };
            let shows = Act::Show(says);
            let asks = Act::Read(device.log.account());
            let expected = if why == "a restart" {
                vec![shows, asks]
            } else {
                vec![shows]
            };
            assert_eq!(acts, expected, "{why}");
            let acts = device.read(ATTEMPT_MS + 1);
            assert_eq!(shown(&acts), None, "{why}");
            let held = if landed { pending.kid } else { known };
            assert_eq!(device.sign_in.known_kid(), Some(held), "{why}");
            assert_eq!(device.holder.holds(), Holds::Own, "{why}");
            assert!(!device.sign_in.is_signed_in(), "{why}");
        }
    }
    // None came back: nothing was signed, or nobody said so.
    let mut device = Device::new();
    let attempt = device.start(0).attempt.id;
    let acts = device.sign_in.returned(&Return::None { attempt }, 5);
    let told = Act::Show(Step::Failed(Failure::NotAnswered));
    assert_eq!(acts, [Act::Forget, told]);
    assert_eq!(device.holder.holds(), Holds::Nothing);
}

#[test]
fn a_return_that_starts_the_app_comes_before_anything_is_decided() {
    // A first enrollment, whose key would be destroyed without it.
    let mut device = Device::new();
    let pending = device.start(0);
    let done = device.done(&pending);
    let back = link(&done);
    let acts = device.restarted(Some(pending.clone()), Some(&back), 5);
    assert_eq!(acts, goes_on(device.log.account()));
    assert!(!device.sign_in.is_unasked(&done, 5));
    let sent = device.read(6);
    let [Act::Keep(kept), _] = &sent[..] else {
        panic!("{sent:?}");
    };
    let kept = kept.clone();
    // The process ends once more, as the entry was sent, and the same link
    // comes again: the account lists the key by now.
    device.takes(&sent);
    device.restarted(Some(kept), Some(&back), 7);
    assert!(is_in(&device.read(8)));

    // One that is not of the kept attempt, or comes too late, is no return.
    for (back, now) in [
        (
            back.replace(&pending.attempt.id.encoded(), &"A".repeat(43)),
            5,
        ),
        (back.clone(), ATTEMPT_MS),
        (format!("{SCHEME}:/oauth?state=n.x&code=y"), 5),
    ] {
        let mut device = Device::new();
        let pending = device.start(0);
        let acts = device.restarted(Some(pending), Some(&back), now);
        assert_eq!(acts, [Act::Forget, Act::Show(Step::Start)]);
        assert_eq!(device.holder.holds(), Holds::Nothing);
    }
}

#[test]
fn a_restart_with_nothing_pending_does_nothing() {
    let mut device = Device::signed_out();
    assert!(device.restarted(None, None, 5).is_empty());
    assert!(!device.sign_in.is_signed_in());
}

#[test]
fn a_log_that_comes_after_the_attempt_signs_nobody_in() {
    let mut device = Device::new();
    let pending = device.start(0);
    device.sign_in.returned(&device.done(&pending), 1);
    let sent = device.read(2);
    device.takes(&sent);
    // Nothing has ticked since: the read itself looks at the time.
    let acts = device.read(ATTEMPT_MS);
    assert_eq!(shown(&acts), Some(&Step::Failed(Failure::HeldUp)));
    assert_eq!(device.sign_in.known_kid(), Some(pending.kid));
    assert!(!device.sign_in.is_signed_in());
    // And one that was not sent by then is not sent any more.
    let mut device = Device::new();
    let pending = device.start(0);
    device.sign_in.returned(&device.done(&pending), 1);
    let acts = device.read(ATTEMPT_MS);
    let told = Act::Show(Step::Failed(Failure::HeldUp));
    assert_eq!(acts, [Act::Forget, told]);
    assert_eq!(device.holder.holds(), Holds::Nothing);
}

#[test]
fn a_device_its_account_removed_is_nobodys() {
    let mut device = Device::signed_out();
    device.start(0);
    device.sign_in.removed();
    assert_eq!(device.holder.holds(), Holds::Nothing);
    assert_eq!(
        (device.sign_in.account(), device.sign_in.known()),
        (None, None)
    );
}

#[test]
fn a_key_its_account_lists_no_more_is_nobodys_wherever_it_is_locked_away() {
    let mut device = Device::signed_out();
    device.holder.lock(true);
    assert_eq!(device.sign_in.drops_key(), Err(HolderError::Locked));
    assert_eq!(device.holder.holds(), Holds::Own);
    device.sign_in.removed();
    assert_eq!(device.holder.holds(), Holds::Nothing);
}

/// The log is read again while its person is signed in, for whether it still
/// lists the device. Only one that follows is believed.
#[test]
fn a_log_that_lists_the_device_no_more_signs_its_person_out() {
    let signed_in = || {
        let mut device = Device::signed_out();
        device.sign_in.account.as_mut().unwrap().signed_in = true;
        let known = device.sign_in.known().unwrap();
        (device, known)
    };
    let account = |device: &Device| Act::Read(device.log.account());
    let (mut device, _) = signed_in();
    assert_eq!(device.sign_in.check(), [account(&device)]);
    // It says what the host has seen already, and then something more.
    assert!(device.read(1).is_empty() && device.sign_in.due().is_none());
    device.log.add(PublicKey([7; 32]));
    device.sign_in.check();
    let acts = device.read(1);
    assert!(matches!(&acts[..], [Act::Remember(it)] if it.head == device.log.head().1));

    // One that cannot be had is read again, after longer each time.
    device.sign_in.check();
    let mut waited = Vec::new();
    let mut now = 1;
    for _ in 0..14 {
        assert!(
            device
                .sign_in
                .read(&device.log.account(), &Directory::Unreachable, now)
                .is_empty()
        );
        let due = device.sign_in.due().unwrap();
        waited.push(due - now);
        now = due;
        assert_eq!(device.sign_in.tick(now), [account(&device)]);
    }
    assert_eq!((waited[0], waited[13]), (FIRST_RETRY_MS, LAST_CHECK_MS));
    assert!(!device.sign_in.is_under_way());

    // Another account's log is no reason to end anything, and nor is one that
    // is shorter than what was seen.
    let before = device.log.values()[..1].to_vec();
    for log in [FakeLog::new(2).values(), before] {
        let handle = Called::Held("alice".to_owned());
        let other = Directory::Answered { log, handle };
        assert!(
            device
                .sign_in
                .read(&device.log.account(), &other, now)
                .is_empty()
        );
        assert!(device.sign_in.is_signed_in());
        device.sign_in.check();
    }

    let (mut device, known) = signed_in();
    device.log.remove(known.kid());
    device.sign_in.check();
    let acts = device.read(1);
    let account = device.sign_in.account().cloned().unwrap();
    let (how, at) = (How::Removed, 1);
    assert_eq!(account.taken, Some(Taken { how, at }));
    assert_eq!((account.seq, account.head), device.log.head());
    let says = [Act::Forget, Act::Remember(account), Act::Show(Step::Start)];
    assert_eq!(acts, says);
    assert!(!device.sign_in.is_signed_in());
    assert_eq!(device.holder.holds(), Holds::Nothing);

    // Nobody who is signed out is asked after.
    let mut device = Device::signed_out();
    assert!(device.sign_in.check().is_empty());
}

/// Whoever has their account forgotten is out, by their own word or since the
/// key does not open, and it is asked after for them.
#[test]
fn a_log_is_read_for_whoever_presses_for_it_and_holds_up_no_sign_in() {
    let shut = || {
        let mut device = Device::signed_out();
        device.sign_in.account.as_mut().unwrap().signed_in = true;
        device.sign_in.shut();
        device
    };
    for mut device in [Device::signed_out(), shut()] {
        let known = device.holder.key().kid();
        let reads = [Act::Read(device.log.account())];
        assert_eq!(device.sign_in.check_to_forget(), reads);
        assert!(device.read(1).is_empty() && !device.sign_in.is_signed_in());
        device.log.remove(known);
        assert_eq!(device.sign_in.check_to_forget(), reads);
        assert_eq!(device.read(1), [Act::Forget, Act::Show(Step::Start)]);
        assert_eq!(device.sign_in.account(), None);
    }
    // One that does not answer is asked again, and a sign-in goes before it.
    for begins in [SignIn::start, SignIn::start_another] {
        let mut device = Device::signed_out();
        device.sign_in.check_to_forget();
        let (account, nothing) = (device.log.account(), Directory::Unreachable);
        assert!(device.sign_in.read(&account, &nothing, 1).is_empty());
        assert!(device.sign_in.due().is_some());
        begins(&mut device.sign_in, &device.draw, 2);
        assert!(device.sign_in.is_under_way());
    }
}

/// Their word stands until the log is read, whatever else has that read before or
/// after.
#[test]
fn whoever_presses_to_have_their_account_forgotten_has_it_forgotten() {
    let signed_in = || {
        let mut device = Device::signed_out();
        device.sign_in.account.as_mut().unwrap().signed_in = true;
        device
    };
    let is_forgotten = |mut device: Device| {
        device.log.remove(device.holder.key().kid());
        assert_eq!(device.read(1), [Act::Forget, Act::Show(Step::Start)]);
        assert_eq!(device.sign_in.account(), None);
    };
    // Pressed while it is read for a home.
    let mut device = signed_in();
    device.sign_in.check();
    assert!(device.sign_in.check_to_forget().is_empty());
    is_forgotten(device);
    // Read for a home once it did not answer whoever pressed.
    let mut device = signed_in();
    device.sign_in.check_to_forget();
    let (account, nothing) = (device.log.account(), Directory::Unreachable);
    assert!(device.sign_in.read(&account, &nothing, 1).is_empty());
    assert_eq!(device.sign_in.check(), [Act::Read(account)]);
    is_forgotten(device);
}

/// Its person opened the keyring and took the key from there by hand, once the press
/// had found it locked.
#[test]
fn an_account_whose_key_is_gone_meanwhile_is_forgotten_as_its_person_asked() {
    let mut device = Device::signed_out();
    device.sign_in.check_to_forget();
    device.holder.destroy_device().unwrap();
    assert_eq!(device.read(1), [Act::Forget, Act::Show(Step::Start)]);
    assert_eq!(device.sign_in.account(), None);
}

/// That an account is closed is signed by nobody, and it may be open again: it
/// signs its person out, and what the device has stays.
#[test]
fn an_account_that_is_closed_ends_the_sign_in_and_nothing_else() {
    let mut device = Device::signed_out();
    device.sign_in.account.as_mut().unwrap().signed_in = true;
    let (known, before) = (device.sign_in.known(), device.holder.holds());
    device.sign_in.check();
    let acts = device
        .sign_in
        .read(&device.log.account(), &Directory::Closed, 1);
    let [Act::Remember(kept)] = &acts[..] else {
        panic!("{acts:?}");
    };
    assert!(!kept.signed_in && !device.sign_in.is_signed_in());
    assert_eq!(
        (device.sign_in.known(), device.holder.holds()),
        (known, before)
    );
    assert_eq!(device.sign_in.due(), None);
    // Nor does an attempt end that is under way as it closes: the log is read
    // again once it can be.
    let pending = device.start(2);
    device.sign_in.returned(&device.proven(&pending), 3);
    let acts = device
        .sign_in
        .read(&device.log.account(), &Directory::Closed, 4);
    assert_eq!(acts, [Act::Show(Step::SigningIn(Some(Holdup::Unread)))]);
    assert_eq!(device.holder.holds(), Holds::Pending);
    let due = device.sign_in.due().unwrap();
    assert_eq!(device.sign_in.tick(due), [Act::Read(device.log.account())]);
    assert!(is_in(&device.read(due)));
    assert_eq!(device.sign_in.known(), known);
}

/// Whoever comes back late, to another process of the app, comes back from a
/// sign-in of its own: for a day past its end, where sixteen others did not
/// begin since. What comes back under it for another key never was one.
#[test]
fn a_late_return_is_known_by_its_attempt_and_its_key() {
    let mut device = Device::new();
    let strangers = Signed::Entry(Box::new(device.log.signs(PublicKey([8; 32]))));
    let back = |device: &Device, pending: &Pending| {
        let (attempt, account) = (pending.attempt.id, device.log.account());
        let theirs = Return::Done {
            attempt,
            account,
            signed: strangers.clone(),
        };
        (device.done(pending), theirs)
    };
    // Whether each is said to be nobody's here: its own, and the stranger's.
    let told = |device: &Device, (own, theirs): &(Return, Return), now| {
        let says = |it| device.sign_in.is_unasked(it, now);
        (says(own), says(theirs))
    };
    let first = device.start(0);
    let of_first = back(&device, &first);
    assert_eq!(told(&device, &of_first, 1), (false, true), "it is open");
    device.sign_in.cancel(1);
    assert_eq!(told(&device, &of_first, 2), (false, true), "it is over");
    device.restarted(None, None, 2);
    device.restarted(None, None, 3);
    let day = first.attempt.expires_at + KEPT_MS;
    assert_eq!(told(&device, &of_first, day - 1), (false, true));
    assert_eq!(told(&device, &of_first, day), (true, true), "a day later");

    for _ in 1..MAX_BEGUN {
        device.start(4);
        device.sign_in.cancel(4);
    }
    assert_eq!(told(&device, &of_first, 5), (false, true), "the sixteenth");
    let last = device.start(5);
    assert_eq!(told(&device, &of_first, 5), (true, true), "pushed out");
    assert_eq!(told(&device, &back(&device, &last), 5), (false, true));
    assert_eq!(device.sign_in.begun().len(), MAX_BEGUN);
    // What is past its day goes with the next that begins.
    device.sign_in.cancel(5);
    device.start(last.attempt.expires_at + KEPT_MS);
    assert_eq!(device.sign_in.begun().len(), 1);
}

#[test]
fn what_is_kept_reads_back() {
    let mut device = Device::signed_out();
    let pending = device.start(0);
    assert_eq!(Pending::read(&pending.to_json()), Ok(pending.clone()));
    let first = Pending {
        account: None,
        ..pending.clone()
    };
    assert_eq!(Pending::read(&first.to_json()), Ok(first));
    let sent = Pending {
        is_sent: true,
        ..pending
    };
    assert_eq!(Pending::read(&sent.to_json()), Ok(sent));
    let account = device.sign_in.account().unwrap();
    assert_eq!(Account::read(&account.to_json()).as_ref(), Ok(account));
    assert_eq!(Pending::read(&account.to_json()), Err(Unfit("pending")));
}

/// A process that ended at any moment of an adoption leaves a record behind.
/// Whatever becomes of that, the key the account lists is not touched.
#[test]
fn a_stale_record_never_costs_the_device_its_key() {
    let left = |adopted: bool| {
        let mut device = Device::signed_out();
        let pending = Pending {
            account: Some(device.log.account()),
            is_sent: true,
            ..device.start(0)
        };
        device.log.takes(device.log.signs(device.offered(&pending)));
        if adopted {
            device.holder.adopt().unwrap();
        } else {
            device.holder.destroy_pending().unwrap();
        }
        let known = Some(device.holder.key());
        let account = device.sign_in.account().cloned();
        device.sign_in = SignIn::new(device.holder.clone(), directory(), account);
        device
            .sign_in
            .started(Some(pending.clone()), Vec::new(), None, 5);
        (device, pending, known)
    };
    // The key was adopted, and its record not forgotten: it is the device's.
    let (mut device, pending, known) = left(true);
    let acts = device.read(6);
    assert_eq!(acts[0], Act::Forget);
    assert_eq!(
        shown(&acts),
        None,
        "nothing failed: it is the device's already"
    );
    assert_eq!(
        (device.sign_in.known(), known.unwrap().kid()),
        (known, pending.kid)
    );
    assert_eq!(device.holder.holds(), Holds::Own);
    // It was destroyed, and its record not forgotten: a log that lists it
    // has nothing to adopt, and one that does not nothing to destroy.
    let (mut device, _, known) = left(false);
    assert_eq!(shown(&device.read(6)), Some(&Step::Failed(Failure::NoKey)));
    assert_eq!(
        (device.sign_in.known(), Some(device.holder.key())),
        (known, known)
    );
    let (mut device, _, known) = left(false);
    device.log.remove(known.unwrap().kid());
    let log = device.log.values()[..1].to_vec();
    device.sign_in.account = None;
    let handle = Called::Unread;
    device.sign_in.read(
        &device.log.account(),
        &Directory::Answered { log, handle },
        6,
    );
    assert_eq!(Some(device.holder.key()), known);
}

/// What the request that is opened says of `name`.
fn asked(acts: &[Act], name: &str) -> Option<String> {
    let opened = acts.iter().find_map(|act| match act {
        Act::Open(Text(url)) => url.split_once('#'),
        _ => None,
    });
    let request = parse_fragment(opened.unwrap().1).unwrap();
    request.get(name)?.as_text().map(str::to_owned)
}

#[test]
fn another_account_takes_the_place_of_the_one_there_once_its_key_is_on_it() {
    let mut device = Device::signed_out();
    let (alices, known) = (device.log.account(), device.sign_in.known_kid().unwrap());
    let another = |device: &mut Device| {
        let acts = device.sign_in.start_another(&device.draw, 10);
        assert_eq!(asked(&acts, "account"), None);
        assert_eq!(asked(&acts, "known"), Some(known.to_string()));
        let [Act::Keep(pending), ..] = &acts[..] else {
            panic!("{acts:?}");
        };
        pending.clone()
    };
    // Whoever comes back with none has the account they had.
    another(&mut device);
    let ended = device.sign_in.cancel(11);
    assert_eq!(ended, [Act::Forget, Act::Show(Step::Start)]);
    assert_eq!(device.sign_in.account().unwrap().identifier, alices);
    assert_eq!(device.sign_in.known_kid(), Some(known));
    // And so does whoever picks a passkey of that very account.
    let pending = another(&mut device);
    let acts = device.goes_through(&device.proven(&pending), 12);
    assert!(is_in(&acts), "{acts:?}");
    assert_eq!(device.sign_in.known_kid(), Some(known));
    // Nobody changes accounts who is signed in.
    let refused = device.sign_in.start_another(&device.draw, 13);
    assert_eq!(refused, []);
    device.sign_in.sign_out();

    // Until the other one lists its key, the app is the first one's.
    let pending = another(&mut device);
    device.log = with_passkey(2);
    device.sign_in.returned(&device.done(&pending), 14);
    let sent = device.read(14);
    assert_eq!(device.sign_in.account().unwrap().identifier, alices);
    device.takes(&sent);
    let acts = device.read(14);
    assert!(is_in(&acts), "{acts:?}");
    let account = device.sign_in.account().unwrap();
    assert_eq!(account.identifier, device.log.account());
    assert_eq!(device.sign_in.known_kid(), Some(pending.kid));
}

#[test]
fn a_return_for_another_account_than_was_asked_for_is_told() {
    let mut device = Device::signed_out();
    let known = device.sign_in.known_kid();
    let pending = device.start(10);
    let bobs = with_passkey(2);
    let back = Return::Done {
        attempt: pending.attempt.id,
        account: bobs.account(),
        signed: Signed::Entry(Box::new(bobs.signs(device.offered(&pending)))),
    };
    let acts = device.sign_in.returned(&back, 11);
    let told = Act::Show(Step::Failed(Failure::OtherAccount));
    assert_eq!(acts, [Act::Forget, told]);
    assert_eq!(device.holder.holds(), Holds::Own);
    assert_eq!(device.sign_in.known_kid(), known);
    assert!(!device.sign_in.is_signed_in());
}

#[test]
fn a_log_that_nobody_waits_for_any_more_says_nothing() {
    let mut device = Device::signed_out();
    // An attempt is cancelled as its entry was sent, and asked after.
    let pending = device.start(10);
    device.log.remove(device.sign_in.known_kid().unwrap());
    device.sign_in.returned(&device.done(&pending), 11);
    let sent = device.read(11);
    device.takes(&sent);
    let late = (device.log.account(), device.answered());
    assert_eq!(device.sign_in.cancel(12), [Act::Show(Step::Start)]);
    let acts = device.sign_in.start_another(&device.draw, 12);
    let [Act::Forget, Act::Keep(pending), ..] = &acts[..] else {
        panic!("{acts:?}");
    };
    assert_eq!(device.sign_in.read(&late.0, &late.1, 13), []);
    device.log = with_passkey(2);
    let back = device.done(pending);
    device.sign_in.returned(&back, 14);
    assert_eq!(device.sign_in.read(&late.0, &late.1, 15), []);
    let sent = device.read(16);
    device.takes(&sent);
    assert!(is_in(&device.read(16)));
}

#[test]
fn a_key_that_does_not_open_is_named_to_nobody() {
    let mut device = Device::signed_out();
    assert_eq!(device.sign_in.shut(), [], "nobody is signed in");
    let acts = device.sign_in.start(&device.draw, 10);
    let account = device.log.account();
    assert_eq!(asked(&acts, "account"), Some(account.to_string()));
    assert_eq!(asked(&acts, "known"), None);
    let [Act::Keep(pending), ..] = &acts[..] else {
        panic!("{acts:?}");
    };
    // The account lists it for the computer that has it: it is none of here,
    // and that the passkey was used signs nobody in by it.
    let acts = device.goes_through(&device.proven(pending), 11);
    let told = Act::Show(Step::Failed(Failure::NotListed));
    assert_eq!(acts, [Act::Forget, told]);
    let pending = device.start(12);
    assert!(is_in(&device.goes_through(&device.done(&pending), 12)));
    assert_eq!(device.sign_in.known_kid(), Some(pending.kid));
}

#[test]
fn whoever_was_in_by_a_key_that_does_not_open_signs_in_anew() {
    let mut device = Device::signed_out();
    device.sign_in.account.as_mut().unwrap().signed_in = true;
    let told = Act::Show(Step::Failed(Failure::KeyUnopened));
    assert_eq!(device.sign_in.shut(), [told]);
    assert!(!device.sign_in.is_signed_in() && device.sign_in.is_by_key());
    let acts = device.sign_in.start(&device.draw, 10);
    let [Act::Remember(account), Act::Keep(pending), ..] = &acts[..] else {
        panic!("{acts:?}");
    };
    assert!(!account.signed_in);
    // The key opens now, which signs nobody in who has begun anew.
    assert_eq!(device.sign_in.opened(), []);
    assert!(!device.sign_in.is_signed_in());
    assert!(is_in(&device.goes_through(&device.proven(pending), 11)));
}

/// A keyring that is locked is no failure to have a key: its person can open
/// it, and begin again.
#[test]
fn a_key_store_that_is_locked_is_said() {
    let mut device = Device::new();
    let locked = Some(Step::Failed(Failure::KeyLocked));
    device.holder.lock(true);
    let acts = device.sign_in.start(&device.draw, 0);
    assert_eq!((acts.len(), shown(&acts)), (1, locked.as_ref()));
    assert!(!device.sign_in.is_under_way());

    // It was open as the key was made, and is locked as the account lists it.
    device.holder.lock(false);
    let pending = device.start(0);
    device.sign_in.returned(&device.done(&pending), 1);
    let sent = device.read(1);
    device.takes(&sent);
    device.holder.lock(true);
    assert_eq!(shown(&device.read(2)), locked.as_ref());
    assert!(!device.sign_in.is_signed_in());
}

/// A device whose system gives this app the passkeys of the account pages.
impl Device {
    fn with_passkeys(self) -> Self {
        Self {
            sign_in: self.sign_in.with_passkeys(true),
            ..self
        }
    }

    /// Whoever presses is asked for their passkey, for this.
    fn asks(&mut self, touch: Touch, now: Millis) -> (Pending, Ask) {
        let acts = self.sign_in.start(&self.draw, now);
        let [
            Act::Keep(pending),
            Act::Show(Step::Passkey(is)),
            Act::Ask(ask),
        ] = &acts[..]
        else {
            panic!("{acts:?}");
        };
        assert_eq!(*is, touch);
        (pending.clone(), ask.clone())
    }
}

/// What the passkey of `log` signs for `ask`, as the system hands it on.
fn gives(log: &FakeLog, ask: &Ask) -> Result<Given, Ungiven> {
    assert_eq!(ask.site, "account.example");
    Ok(log.gives(&ask.challenge))
}

/// The second question, which `acts` are: for the entry, and of the passkey that
/// answered the first.
fn once_more(acts: &[Act], log: &FakeLog) -> Ask {
    let [Act::Show(Step::Passkey(Touch::Second)), Act::Ask(ask)] = acts else {
        panic!("{acts:?}");
    };
    assert_eq!(ask.by, Some(log.gives(&ask.challenge).credential_id));
    ask.clone()
}

/// The first signature says whose account it is, the second puts the key on it,
/// and no browser is opened.
#[test]
fn the_systems_passkey_signs_twice_on_a_new_computer() {
    let mut device = Device::new().with_passkeys();
    let (pending, first) = device.asks(Touch::First, 5);
    assert_eq!(
        (first.challenge, first.by.clone()),
        (asked_of(&pending), None)
    );
    let account = device.log.account();
    let came = gives(&device.log, &first);
    let acts = device.sign_in.given(&first.challenge, came, 10);
    assert_eq!(acts, goes_on(account));
    let acts = device.read(20);
    let second = once_more(&acts, &device.log);
    // The entry is the one the pages would have had signed, of this moment.
    let came = gives(&device.log, &second);
    let acts = device.sign_in.given(&second.challenge, came, 30);
    assert_eq!(acts, goes_on(account));
    let acts = device.read(40);
    let [Act::Keep(kept), Act::Append(to, entry)] = &acts[..] else {
        panic!("{acts:?}");
    };
    assert_eq!((kept.is_sent, *to, entry.at), (true, account, 20));
    assert_eq!(
        second.challenge,
        Digest::of(entry.signing_bytes().as_bytes())
    );
    let Change::AddKey { key, .. } = &entry.change else {
        panic!("{entry:?}");
    };
    assert_eq!(key.kid(), pending.kid);
    assert_eq!(device.holder.holds(), Holds::Pending);
    device.takes(&acts);
    assert!(is_in(&device.read(50)));
    assert_eq!(device.sign_in.known_kid(), Some(pending.kid));
}

/// Where the account lists the key that this device has, one is enough.
#[test]
fn the_systems_passkey_signs_once_where_the_computer_is_known() {
    let mut device = Device::signed_out().with_passkeys();
    let known = device.sign_in.known_kid();
    let (_, ask) = device.asks(Touch::Only, 5);
    let came = gives(&device.log, &ask);
    let acts = device.sign_in.given(&ask.challenge, came, 6);
    assert_eq!(acts, goes_on(device.log.account()));
    assert!(is_in(&device.read(7)));
    assert_eq!(device.sign_in.known_kid(), known);
    assert_eq!(device.holder.holds(), Holds::Own);

    // Its account removed it meanwhile: a second one lets it in anew.
    let mut device = Device::signed_out().with_passkeys();
    device.log.remove(device.sign_in.known_kid().unwrap());
    let (pending, ask) = device.asks(Touch::Only, 5);
    let came = gives(&device.log, &ask);
    device.sign_in.given(&ask.challenge, came, 6);
    let acts = device.read(7);
    let second = once_more(&acts, &device.log);
    let came = gives(&device.log, &second);
    device.sign_in.given(&second.challenge, came, 8);
    let acts = device.read(9);
    device.takes(&acts);
    assert!(is_in(&device.read(10)));
    assert_eq!(device.sign_in.known_kid(), Some(pending.kid));
}

/// By itself where the system has none to give, at either question, and as its
/// person asks for it: what comes back by the link is of that very attempt.
#[test]
fn the_same_attempt_goes_on_in_the_browser() {
    for (at_second, by_itself) in [(false, true), (false, false), (true, true), (true, false)] {
        let mut device = Device::new().with_passkeys();
        let (pending, mut ask) = device.asks(Touch::First, 0);
        if at_second {
            let came = gives(&device.log, &ask);
            device.sign_in.given(&ask.challenge, came, 1);
            let acts = device.read(2);
            ask = once_more(&acts, &device.log);
        }
        let acts = if by_itself {
            device
                .sign_in
                .given(&ask.challenge, Err(Ungiven::Nothing), 3)
        } else {
            device.sign_in.browse(&device.draw, 3)
        };
        let [
            Act::Unask,
            Act::Show(Step::Waiting { instead }),
            Act::Open(pages),
        ] = &acts[..]
        else {
            panic!("{acts:?}");
        };
        assert_eq!(*instead, by_itself);
        let id = pending.attempt.id.encoded();
        let request = parse_fragment(pages.0.split_once('#').unwrap().1).unwrap();
        assert_eq!(request.get("attempt").and_then(Value::as_text), Some(&*id));
        // What the system still says of its own changes nothing.
        let late = gives(&device.log, &ask);
        assert_eq!(device.sign_in.given(&ask.challenge, late, 4), []);
        assert!(device.sign_in.browse(&device.draw, 4).is_empty());
        let back = device.done(&pending);
        assert!(is_in(&device.goes_through(&back, 5)));
    }
    // Nobody has to be asked for a passkey first.
    let mut device = Device::new().with_passkeys();
    let acts = device.sign_in.browse(&device.draw, 0);
    assert!(matches!(
        acts[..],
        [
            Act::Keep(_),
            Act::Show(Step::Waiting { instead: false }),
            Act::Open(_)
        ]
    ));
}

/// Whoever closes the window, calls it off or takes too long is asked no more,
/// and the key that was made goes.
#[test]
fn a_question_that_is_over_is_taken_away() {
    type Ends = fn(&mut Device, &Ask) -> Vec<Act>;
    let ends: [(&str, Ends, Step); 3] = [
        (
            "closed",
            |device, ask| {
                device
                    .sign_in
                    .given(&ask.challenge, Err(Ungiven::Closed), 1)
            },
            Step::Start,
        ),
        (
            "called off",
            |device, _| device.sign_in.cancel(1),
            Step::Start,
        ),
        (
            "late",
            |device, _| device.sign_in.tick(ATTEMPT_MS),
            Step::Failed(Failure::Expired),
        ),
    ];
    for (why, ends, shown) in ends {
        let mut device = Device::new().with_passkeys();
        let (_, ask) = device.asks(Touch::First, 0);
        let acts = ends(&mut device, &ask);
        assert_eq!(acts, [Act::Unask, Act::Forget, Act::Show(shown)], "{why}");
        assert_eq!(device.holder.holds(), Holds::Nothing, "{why}");
        let late = gives(&device.log, &ask);
        assert_eq!(device.sign_in.given(&ask.challenge, late, 2), [], "{why}");
    }
    // What is signed at the end of its time is too late, though nothing ticked.
    let mut device = Device::new().with_passkeys();
    let (_, ask) = device.asks(Touch::First, 0);
    let came = gives(&device.log, &ask);
    assert_eq!(device.sign_in.given(&ask.challenge, came, ATTEMPT_MS), []);
}

/// What the system hands on is held to the log as what a link brings is.
#[test]
fn a_passkey_that_the_account_does_not_list_signs_nobody_in() {
    let unknown = Act::Show(Step::Failed(Failure::UnknownPasskey));
    // Its account took it off, and the Mac has it still.
    let mut device = Device::new().with_passkeys();
    let (_, ask) = device.asks(Touch::First, 0);
    let came = gives(&device.log, &ask);
    device.log.remove(device.log.passkey_kid());
    device.sign_in.given(&ask.challenge, came, 1);
    assert_eq!(device.read(2), [Act::Forget, unknown.clone()]);
    assert_eq!(device.holder.holds(), Holds::Nothing);

    // So is one on a computer that the account lists.
    let mut device = Device::signed_out().with_passkeys();
    let (_, ask) = device.asks(Touch::Only, 0);
    let mut came = gives(&device.log, &ask).unwrap();
    came.assertion.signature = with_passkey(2).gives(&ask.challenge).assertion.signature;
    device.sign_in.given(&ask.challenge, Ok(came), 1);
    assert_eq!(device.read(2), [Act::Forget, unknown.clone()]);
    assert!(!device.sign_in.is_signed_in());

    // On a new one it is asked for nothing more.
    let mut device = Device::new().with_passkeys();
    let (_, ask) = device.asks(Touch::First, 0);
    let mut came = gives(&device.log, &ask).unwrap();
    came.assertion.signature = with_passkey(2).gives(&ask.challenge).assertion.signature;
    device.sign_in.given(&ask.challenge, Ok(came), 1);
    assert_eq!(device.read(2), [Act::Forget, unknown.clone()]);

    // One that names no account of CYFR's.
    let mut device = Device::new().with_passkeys();
    let (_, ask) = device.asks(Touch::First, 0);
    let mut came = gives(&device.log, &ask).unwrap();
    came.user_id = b"somebody".to_vec();
    let acts = device.sign_in.given(&ask.challenge, Ok(came), 1);
    assert_eq!(acts, [Act::Unask, Act::Forget, unknown]);

    // One of another account than this app's.
    let mut device = Device::signed_out().with_passkeys();
    let (_, ask) = device.asks(Touch::Only, 0);
    let came = gives(&with_passkey(2), &ask);
    let acts = device.sign_in.given(&ask.challenge, came, 1);
    let other = Act::Show(Step::Failed(Failure::OtherAccount));
    assert_eq!(acts, [Act::Unask, Act::Forget, other]);
}

/// What comes for the first question is no answer to the second, and a browser
/// that did not open ends nothing that it was not asked for.
#[test]
fn each_question_has_its_own_answer() {
    let mut device = Device::new().with_passkeys();
    let (_, first) = device.asks(Touch::First, 0);
    assert!(
        device
            .sign_in
            .unopened("https://account.example", 1)
            .is_empty()
    );
    let came = gives(&device.log, &first);
    device.sign_in.given(&first.challenge, came.clone(), 1);
    let acts = device.read(2);
    let second = once_more(&acts, &device.log);
    for late in [came, Err(Ungiven::Closed), Err(Ungiven::Nothing)] {
        assert_eq!(device.sign_in.given(&first.challenge, late, 3), []);
    }
    let came = gives(&device.log, &second);
    let acts = device.sign_in.given(&second.challenge, came, 4);
    assert_eq!(acts, goes_on(device.log.account()));
}

/// What comes back by a link for the attempt that the system asks for is taken
/// as it is anywhere, and the system asks no more.
#[test]
fn a_return_while_the_system_asks_takes_its_question_away() {
    let mut device = Device::new().with_passkeys();
    let (pending, ask) = device.asks(Touch::First, 0);
    let back = device.done(&pending);
    let acts = device.sign_in.returned(&back, 1);
    let [Act::Unask, rest @ ..] = &acts[..] else {
        panic!("{acts:?}");
    };
    assert_eq!(rest, goes_on(device.log.account()));
    let late = gives(&device.log, &ask);
    assert_eq!(device.sign_in.given(&ask.challenge, late, 2), []);
}

/// The first answer came in time and the log did not: nobody is asked for what
/// would be dropped, and they hear why.
#[test]
fn nobody_is_asked_once_more_after_the_attempt_is_over() {
    let mut device = Device::new().with_passkeys();
    let (_, ask) = device.asks(Touch::First, 0);
    let came = gives(&device.log, &ask);
    device.sign_in.given(&ask.challenge, came, ATTEMPT_MS - 1);
    let held_up = Act::Show(Step::Failed(Failure::HeldUp));
    assert_eq!(device.read(ATTEMPT_MS), [Act::Forget, held_up]);
}

/// Another account is asked for by the system's window too, which says whose it
/// is.
#[test]
fn another_account_is_asked_for_where_the_first_was() {
    let mut device = Device::signed_out().with_passkeys();
    let acts = device.sign_in.start_another(&device.draw, 0);
    let [
        Act::Keep(pending),
        Act::Show(Step::Passkey(Touch::First)),
        Act::Ask(ask),
    ] = &acts[..]
    else {
        panic!("{acts:?}");
    };
    assert_eq!(pending.account, None);
    device.log = with_passkey(2);
    let came = gives(&device.log, ask);
    let acts = device.sign_in.given(&ask.challenge, came, 1);
    assert_eq!(acts, goes_on(device.log.account()));
    let acts = device.read(2);
    once_more(&acts, &device.log);
}

/// The second signature is for the log as it was read: what was added since has
/// taken the entry's place, and nothing is sent.
#[test]
fn an_entry_that_the_system_had_signed_follows_the_log_or_goes() {
    let mut device = Device::new().with_passkeys();
    let (_, ask) = device.asks(Touch::First, 0);
    let came = gives(&device.log, &ask);
    device.sign_in.given(&ask.challenge, came, 1);
    let acts = device.read(2);
    let second = once_more(&acts, &device.log);
    device.log.add(PublicKey([9; 32]));
    let came = gives(&device.log, &second);
    device.sign_in.given(&second.challenge, came, 3);
    let not_listed = Act::Show(Step::Failed(Failure::NotListed));
    assert_eq!(device.read(4), [Act::Forget, not_listed]);

    // A signature of another for it is none.
    let mut device = Device::new().with_passkeys();
    let (_, ask) = device.asks(Touch::First, 0);
    let came = gives(&device.log, &ask);
    device.sign_in.given(&ask.challenge, came, 1);
    let acts = device.read(2);
    let second = once_more(&acts, &device.log);
    let came = gives(&with_passkey(2), &second);
    device.sign_in.given(&second.challenge, came, 3);
    let not_listed = Act::Show(Step::Failed(Failure::NotListed));
    assert_eq!(device.read(4), [Act::Forget, not_listed]);
}

/// The log may not be read between the two. Its person hears that, and is asked
/// once it is.
#[test]
fn the_second_question_waits_for_the_log() {
    let mut device = Device::new().with_passkeys();
    let (_, ask) = device.asks(Touch::First, 0);
    let account = device.log.account();
    let came = gives(&device.log, &ask);
    device.sign_in.given(&ask.challenge, came, 1);
    let acts = device.sign_in.read(&account, &Directory::Unreachable, 2);
    assert_eq!(acts, [Act::Show(Step::SigningIn(Some(Holdup::Unread)))]);
    let again = device.sign_in.due().unwrap();
    assert_eq!(device.sign_in.tick(again), [Act::Read(account)]);
    let acts = device.read(again);
    once_more(&acts, &device.log);
}

/// How the key came off the account is what its log says last of that: whoever
/// replaced everything may have taken it off before.
#[test]
fn an_account_says_how_it_came_to_list_a_key_no_more() {
    type Changes = fn(&mut FakeLog, PublicKey);
    let (ours, other) = (PublicKey([7; 32]), PublicKey([8; 32]));
    let taken = |how, at| Some(Taken { how, at });
    let rows: [(Changes, Option<Taken>); 7] = [
        (|_, _| {}, None),
        (|log, ours| log.add(ours), None),
        (|log, _| log.replace(5), None),
        (
            |log, ours| {
                log.add(ours);
                log.remove(ours.kid());
            },
            taken(How::Removed, 1),
        ),
        (
            |log, ours| {
                log.add(ours);
                log.replace(5);
                log.replace(9);
            },
            taken(How::Replaced, 9),
        ),
        (
            |log, ours| {
                log.add(ours);
                log.remove(ours.kid());
                log.replace(5);
            },
            taken(How::Replaced, 5),
        ),
        (
            |log, ours| {
                log.add(ours);
                log.replace(5);
                log.add(ours);
            },
            None,
        ),
    ];
    for (at, (changes, says)) in rows.into_iter().enumerate() {
        let mut log = FakeLog::new(1);
        log.add(other);
        changes(&mut log, ours);
        assert_eq!(Taken::by(&log.values(), &ours.kid()), says, "{at}");
    }
}

/// It is there at the next start, and reads back as it was.
#[test]
fn how_a_key_came_off_its_account_is_kept_with_that() {
    for how in [How::Replaced, How::Removed] {
        let mut account = Device::signed_out().sign_in.account.unwrap();
        account.taken = Some(Taken { how, at: 9 });
        assert_eq!(Account::read(&account.to_json()).unwrap(), account);
    }
}
