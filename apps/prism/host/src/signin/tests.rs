// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::identity::sign_in::parse_fragment;

use super::*;
use crate::testkit::{FakeDraw, FakeHolder, FakeLockWatch, FakeLog, Holds, directory};

/// A device, its account's log, and what the app has kept of them.
struct Device {
    holder: Arc<FakeHolder>,
    draw: FakeDraw,
    log: FakeLog,
    sign_in: SignIn,
}

impl Device {
    /// One nobody signed in on.
    fn new() -> Self {
        let watch = Arc::new(FakeLockWatch::unlocked());
        let holder = Arc::new(FakeHolder::empty(watch));
        Self {
            sign_in: SignIn::new(holder.clone(), directory(), None),
            holder,
            draw: FakeDraw::default(),
            log: FakeLog::new(1),
        }
    }

    /// One that was signed in, and out again: its key is still listed.
    fn signed_out() -> Self {
        let mut device = Self::new();
        let pending = device.start(0);
        device.log.add(device.offered(&pending));
        let back = device.done(&pending, pending.kid);
        device.sign_in.returned(&back, 1);
        device.read(1);
        device.sign_in.confirm(1);
        assert!(device.sign_in.is_signed_in());
        device.sign_in.sign_out();
        device
    }

    fn start(&mut self, now: Millis) -> Pending {
        let acts = self.sign_in.start("Laptop", &self.draw, now);
        let [
            Act::Keep(pending),
            Act::Show(Step::Waiting { .. }),
            Act::Open(_),
        ] = &acts[..]
        else {
            panic!("{acts:?}");
        };
        pending.clone()
    }

    /// The key a pending record is of, as the fake holder makes it.
    fn offered(&self, pending: &Pending) -> crate::keys::PublicKey {
        self.holder.create_pending(&pending.attempt).unwrap()
    }

    fn done(&self, pending: &Pending, kid: Digest) -> Return {
        Return::Done {
            attempt: pending.attempt.id,
            account: self.log.account(),
            kid,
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

    /// The process ends and another starts, with what was kept.
    fn restarted(&mut self, kept: Option<Pending>, link: Option<&str>, now: Millis) -> Vec<Act> {
        let account = self.sign_in.account().cloned();
        self.sign_in = SignIn::new(self.holder.clone(), directory(), account);
        self.sign_in.started(kept, link, now)
    }
}

fn shown(acts: &[Act]) -> Option<&Step> {
    acts.iter().rev().find_map(|act| match act {
        Act::Show(step) => Some(step),
        _ => None,
    })
}

fn is_confirming(acts: &[Act]) -> bool {
    matches!(shown(acts), Some(Step::ConfirmAccount(account)) if account.handle.as_deref() == Some("alice"))
}

fn link(pending: &Pending, account: Identifier) -> String {
    let attempt = pending.attempt.id.encoded();
    format!(
        "run.cyfr.app:/account/done?attempt={attempt}&account={account}&kid={}",
        pending.kid
    )
}

#[test]
fn the_request_names_the_offered_key_and_no_return_address() {
    let mut device = Device::signed_out();
    let known = device.sign_in.known_kid().unwrap();
    let acts = device.sign_in.start("Alice's laptop", &device.draw, 5_000);
    let [Act::Keep(pending), Act::Show(shown), Act::Open(url)] = &acts[..] else {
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
    let all = [
        "account",
        "attempt",
        "code",
        "expires_at",
        "holder_kind",
        "key",
        "kid",
        "known",
        "name",
        "v",
    ];
    assert_eq!(names, all);
    let key: [u8; 32] = prima::b64::decode_url(&said("key"))
        .unwrap()
        .try_into()
        .unwrap();
    assert_eq!(said("kid"), Digest::of(&key).to_string());
    assert_eq!(said("code"), said("kid")["sha256:".len()..][..16]);
    assert_eq!(
        (said("name"), said("holder_kind")),
        ("Alice's laptop".into(), "chip".into())
    );
    assert_eq!(said("known"), known.to_string());
    assert_eq!(said("account"), device.log.account().to_string());
    let ends = request.get("expires_at").and_then(Value::as_integer);
    assert_eq!(ends, Some(pending.attempt.expires_at));
    let Step::Waiting { name, code } = shown else {
        panic!("{shown:?}");
    };
    assert_eq!(name, "Alice's laptop");
    assert_eq!(code.replace(' ', ""), said("code"));
    assert_eq!(code.split(' ').map(str::len).collect::<Vec<_>>(), [4; 4]);
    // One attempt is open at a time.
    assert!(
        device
            .sign_in
            .start("again", &device.draw, 5_001)
            .is_empty()
    );
}

#[test]
fn a_done_a_listing_and_the_person_sign_in() {
    let mut device = Device::new();
    let pending = device.start(0);
    assert_eq!(pending.account, None);
    device.log.add(device.offered(&pending));
    let back = device.done(&pending, pending.kid);
    let acts = device.sign_in.returned(&back, 10);
    // The account is kept with the key before anything is read.
    let [Act::Keep(kept), Act::Read(account)] = &acts[..] else {
        panic!("{acts:?}");
    };
    assert_eq!(
        (kept.account, *account),
        (Some(device.log.account()), device.log.account())
    );
    assert!(!device.sign_in.is_signed_in());
    let acts = device.read(20);
    assert!(is_confirming(&acts), "{acts:?}");
    assert_eq!(device.holder.holds(), Holds::Own);
    assert_eq!(device.sign_in.known_kid(), Some(pending.kid));
    // Listed and adopted, and still nobody is signed in.
    assert!(!device.sign_in.is_signed_in());
    let acts = device.sign_in.confirm(30);
    assert!(matches!(&acts[..], [Act::Remember(it), Act::SignedIn(_)] if it.signed_in));
    assert!(device.sign_in.is_signed_in());
    assert!(device.sign_in.confirm(31).is_empty());
    assert!(device.sign_in.start("Laptop", &device.draw, 32).is_empty());
}

#[test]
fn a_known_key_is_confirmed_too() {
    let mut device = Device::signed_out();
    let known = device.sign_in.known_kid().unwrap();
    let pending = device.start(100);
    assert_eq!(device.holder.holds(), Holds::Pending);
    let back = device.done(&pending, known);
    device.sign_in.returned(&back, 101);
    let acts = device.read(102);
    // The pending key is gone at once, and the device keeps the one it had.
    assert_eq!(acts[0], Act::Forget);
    assert!(is_confirming(&acts));
    assert_eq!(device.holder.holds(), Holds::Own);
    assert_eq!(device.sign_in.known_kid(), Some(known));
    assert!(!device.sign_in.is_signed_in());
    device.sign_in.confirm(103);
    assert!(device.sign_in.is_signed_in());
}

#[test]
fn a_return_that_is_not_the_open_attempts_changes_nothing() {
    let mut device = Device::signed_out();
    let pending = device.start(0);
    let other = AttemptId::draw(&device.draw);
    let account = device.log.account();
    let (attempt, kid) = (pending.attempt.id, pending.kid);
    for (why, back, now) in [
        (
            "another attempt",
            Return::Done {
                attempt: other,
                account,
                kid,
            },
            1,
        ),
        (
            "another key",
            Return::Done {
                attempt,
                account,
                kid: Digest::of(b"x"),
            },
            1,
        ),
        (
            "too late",
            Return::Done {
                attempt,
                account,
                kid,
            },
            ATTEMPT_MS,
        ),
        ("none of another", Return::None { attempt: other }, 1),
        ("none too late", Return::None { attempt }, ATTEMPT_MS),
    ] {
        assert!(device.sign_in.returned(&back, now).is_empty(), "{why}");
    }
    // It is open still, and taken once.
    let back = device.done(&pending, pending.kid);
    assert!(!device.sign_in.returned(&back, 2).is_empty());
    assert!(device.sign_in.returned(&back, 2).is_empty());
}

#[test]
fn a_key_no_log_lists_is_destroyed() {
    let mut device = Device::new();
    let pending = device.start(0);
    let back = device.done(&pending, pending.kid);
    device.sign_in.returned(&back, 1);
    let acts = device.read(2);
    assert_eq!(
        acts,
        [Act::Forget, Act::Show(Step::Failed(Failure::NotListed))]
    );
    assert_eq!(device.holder.holds(), Holds::Nothing);
    assert_eq!(device.sign_in.account(), None);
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
        device.log.add(device.offered(&pending));
        let back = device.done(&pending, pending.kid);
        device.sign_in.returned(&back, 1);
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
        device.log.add(device.offered(&pending));
        let back = device.done(&pending, pending.kid);
        device.sign_in.returned(&back, 1);
        let directory = named(&device, handle);
        let acts = device.sign_in.read(&device.log.account(), &directory, 2);
        let Some(Step::ConfirmAccount(account)) = shown(&acts) else {
            panic!("{acts:?}");
        };
        assert_eq!(account.handle, called, "{is_known}, {directory:?}");
        assert_eq!(Account::read(&account.to_json()).as_ref(), Ok(account));
    }
    // And as its log is read again. A key that is gone from it is gone, whether
    // or not the name was read.
    let mut device = Device::signed_out();
    device.sign_in.confirm(1);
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
    device.log.add(device.offered(&pending));
    let back = device.done(&pending, pending.kid);
    device.sign_in.returned(&back, 1);
    let acts = device
        .sign_in
        .read(&device.log.account(), &Directory::Unreachable, 2);
    assert_eq!(acts, [Act::Show(Step::Failed(Failure::Unreachable))]);
    assert_eq!(device.holder.holds(), Holds::Pending);
    assert_eq!(device.sign_in.due(), Some(252));
    // Trying to begin again asks it at once.
    let acts = device.sign_in.start("Laptop", &device.draw, 100);
    assert_eq!(acts, [Act::Show(Step::Failed(Failure::Unreachable))]);
    assert_eq!(device.sign_in.tick(100), [Act::Read(device.log.account())]);
    // Within the attempt's time it is still the read the `done` prompted.
    assert!(is_confirming(&device.read(101)));

    // Past it, the key is settled and nobody is asked anything.
    let mut device = Device::new();
    let pending = device.start(0);
    device.log.add(device.offered(&pending));
    device
        .sign_in
        .returned(&device.done(&pending, pending.kid), 1);
    device
        .sign_in
        .read(&device.log.account(), &Directory::Unreachable, 2);
    let mut now = ATTEMPT_MS;
    let acts = device.sign_in.tick(now);
    assert_eq!(acts, [Act::Show(Step::Failed(Failure::Expired))]);
    while now < ATTEMPT_MS + 60_000 {
        now = now.max(device.sign_in.due().unwrap());
        assert_eq!(device.sign_in.tick(now), [Act::Read(device.log.account())]);
        assert!(
            device
                .sign_in
                .read(&device.log.account(), &Directory::Unreachable, now)
                .is_empty()
        );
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

#[test]
fn a_key_is_kept_a_day_for_its_directory_and_no_longer() {
    let mut device = Device::new();
    let pending = device.start(0);
    device
        .sign_in
        .returned(&device.done(&pending, pending.kid), 1);
    device
        .sign_in
        .read(&device.log.account(), &Directory::Unreachable, 2);
    device.sign_in.tick(ATTEMPT_MS);
    device.sign_in.tick(ATTEMPT_MS);
    device.sign_in.read(
        &device.log.account(),
        &Directory::Unreachable,
        ATTEMPT_MS + KEPT_MS - 1,
    );
    assert_eq!(device.holder.holds(), Holds::Pending);
    let due = device.sign_in.due().unwrap();
    assert_eq!(device.sign_in.tick(due), [Act::Forget]);
    assert_eq!(device.holder.holds(), Holds::Nothing);
}

/// Each way an attempt ends leaves a signed-out device signed out, however
/// its account lists the offered key and the known one.
#[test]
fn an_attempt_that_ends_signs_nobody_in() {
    type Ends = fn(&mut Device, &Pending) -> Vec<Act>;
    let ends: [(&str, Ends, Step); 4] = [
        ("cancelled", |it, _| it.sign_in.cancel(5), Step::Start),
        (
            "none",
            |it, pending| {
                let attempt = pending.attempt.id;
                it.sign_in.returned(&Return::None { attempt }, 5)
            },
            Step::Failed(Failure::NotAnswered),
        ),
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
        for enrolled in [true, false] {
            let mut device = Device::signed_out();
            let known = device.sign_in.known_kid().unwrap();
            let pending = device.start(0);
            if enrolled {
                device.log.add(device.offered(&pending));
            }
            let acts = end(&mut device, &pending);
            // A `done` may have been lost after the page had written.
            assert_eq!(
                acts,
                [Act::Show(says.clone()), Act::Read(device.log.account())],
                "{why}"
            );
            let acts = device.read(ATTEMPT_MS + 1);
            assert_eq!(shown(&acts), None, "{why}");
            let held = if enrolled { pending.kid } else { known };
            assert_eq!(device.sign_in.known_kid(), Some(held), "{why}");
            assert_eq!(device.holder.key().kid(), held, "{why}");
            assert_eq!(device.holder.holds(), Holds::Own, "{why}");
            assert!(!device.sign_in.is_signed_in(), "{why}");
            assert!(device.sign_in.confirm(6).is_empty(), "{why}");
        }
    }
}

#[test]
fn a_lost_first_return_ends_with_its_key() {
    type Ends = fn(&mut Device, &Pending) -> Vec<Act>;
    let ends: [Ends; 3] = [
        |it, _| it.sign_in.cancel(5),
        |it, _| it.sign_in.tick(ATTEMPT_MS),
        |it, pending| it.restarted(Some(pending.clone()), None, 5),
    ];
    for end in ends {
        let mut device = Device::new();
        let pending = device.start(0);
        // The page had enrolled it, and nobody here can know.
        device.log.add(device.offered(&pending));
        let acts = end(&mut device, &pending);
        assert_eq!(acts[0], Act::Forget);
        assert!(
            !acts.iter().any(|act| matches!(act, Act::Read(_))),
            "it guesses no account"
        );
        assert_eq!(device.holder.holds(), Holds::Nothing);
        let again = device.start(ATTEMPT_MS + 1);
        assert_ne!(
            (again.attempt.id, again.kid),
            (pending.attempt.id, pending.kid)
        );
    }
}

#[test]
fn a_return_that_starts_the_app_comes_before_anything_is_decided() {
    // A first enrollment, whose key would be destroyed without it.
    let mut device = Device::new();
    let pending = device.start(0);
    device.log.add(device.offered(&pending));
    let back = link(&pending, device.log.account());
    let acts = device.restarted(Some(pending.clone()), Some(&back), 5);
    assert!(
        matches!(&acts[..], [Act::Keep(_), Act::Read(_)]),
        "{acts:?}"
    );
    assert!(is_confirming(&device.read(6)));
    device.sign_in.confirm(7);
    assert!(device.sign_in.is_signed_in());

    // One that is not of the kept attempt, or comes too late, is no return.
    for (back, now) in [
        (
            back.replace(&pending.attempt.id.encoded(), &"A".repeat(43)),
            5,
        ),
        (back.clone(), ATTEMPT_MS),
        ("run.cyfr.app:/oauth?state=n.x&code=y".to_owned(), 5),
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
fn a_log_that_comes_after_the_attempt_asks_nobody() {
    let mut device = Device::new();
    let pending = device.start(0);
    device.log.add(device.offered(&pending));
    device
        .sign_in
        .returned(&device.done(&pending, pending.kid), 1);
    // Nothing has ticked since: the read itself looks at the time.
    let acts = device.read(ATTEMPT_MS);
    assert_eq!(shown(&acts), None);
    assert!(device.sign_in.confirm(ATTEMPT_MS).is_empty());
    assert_eq!(device.sign_in.known_kid(), Some(pending.kid));
    assert!(!device.sign_in.is_signed_in());
}

#[test]
fn an_account_is_confirmed_in_its_attempts_time() {
    let mut device = Device::new();
    let pending = device.start(0);
    device.log.add(device.offered(&pending));
    device
        .sign_in
        .returned(&device.done(&pending, pending.kid), 1);
    assert!(is_confirming(&device.read(2)));
    let acts = device.sign_in.confirm(ATTEMPT_MS);
    assert_eq!(acts, [Act::Show(Step::Failed(Failure::Expired))]);
    assert!(!device.sign_in.is_signed_in());
    // The person can say no as well.
    let mut device = Device::new();
    let pending = device.start(0);
    device.log.add(device.offered(&pending));
    device
        .sign_in
        .returned(&device.done(&pending, pending.kid), 1);
    device.read(2);
    assert_eq!(device.sign_in.cancel(3), [Act::Show(Step::Start)]);
    assert!(device.sign_in.confirm(4).is_empty());
    assert!(!device.sign_in.is_signed_in());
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
    assert_eq!(device.sign_in.drops_keys(), Err(HolderError::Locked));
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
    assert_eq!(acts, [Act::Forget, Act::Show(Step::Start)]);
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
        assert_eq!(device.sign_in.check_anyway(), reads);
        assert!(device.read(1).is_empty() && !device.sign_in.is_signed_in());
        device.log.remove(known);
        assert_eq!(device.sign_in.check_anyway(), reads);
        assert_eq!(device.read(1), [Act::Forget, Act::Show(Step::Start)]);
        assert_eq!(device.sign_in.account(), None);
    }
    // One that does not answer is asked again, and a sign-in goes before it.
    for begins in [SignIn::start, SignIn::start_another] {
        let mut device = Device::signed_out();
        device.sign_in.check_anyway();
        let (account, nothing) = (device.log.account(), Directory::Unreachable);
        assert!(device.sign_in.read(&account, &nothing, 1).is_empty());
        assert!(device.sign_in.due().is_some());
        begins(&mut device.sign_in, "Laptop", &device.draw, 2);
        assert!(device.sign_in.is_under_way());
    }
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
    // Nor does a key go that is offered as it closes: the log is read again
    // once it can be, and may list it.
    let pending = device.start(2);
    device.log.add(device.offered(&pending));
    let back = device.done(&pending, pending.kid);
    device.sign_in.returned(&back, 3);
    let acts = device
        .sign_in
        .read(&device.log.account(), &Directory::Closed, 4);
    assert_eq!(acts, [Act::Show(Step::Failed(Failure::Unreachable))]);
    assert_eq!(device.holder.holds(), Holds::Pending);
    let due = device.sign_in.due().unwrap();
    assert_eq!(device.sign_in.tick(due), [Act::Read(device.log.account())]);
    assert!(is_confirming(&device.read(due)));
    assert_eq!(device.sign_in.known_kid(), Some(pending.kid));
}

#[test]
fn what_is_kept_reads_back() {
    let mut device = Device::signed_out();
    let pending = device.start(0);
    assert_eq!(Pending::read(&pending.to_json()), Ok(pending.clone()));
    let first = Pending {
        account: None,
        ..pending
    };
    assert_eq!(Pending::read(&first.to_json()), Ok(first));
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
        let pending = device.start(0);
        device.log.add(device.offered(&pending));
        if adopted {
            device.holder.adopt().unwrap();
        } else {
            device.holder.destroy_pending().unwrap();
        }
        let known = Some(device.holder.key());
        let account = device.sign_in.account().cloned();
        device.sign_in = SignIn::new(device.holder.clone(), directory(), account);
        device.sign_in.started(Some(pending.clone()), None, 5);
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
        let acts = device.sign_in.start_another("Laptop", &device.draw, 10);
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
    device.sign_in.returned(&device.done(&pending, known), 12);
    assert!(is_confirming(&device.read(12)));
    device.sign_in.confirm(12);
    assert_eq!(device.sign_in.known_kid(), Some(known));
    // Nobody changes accounts who is signed in.
    let refused = device.sign_in.start_another("Laptop", &device.draw, 13);
    assert_eq!(refused, []);
    device.sign_in.sign_out();

    let pending = another(&mut device);
    device.log = FakeLog::new(2);
    device.log.add(device.offered(&pending));
    device
        .sign_in
        .returned(&device.done(&pending, pending.kid), 14);
    assert!(is_confirming(&device.read(14)));
    let account = device.sign_in.account().unwrap();
    assert_eq!(account.identifier, device.log.account());
    assert!(
        !account.signed_in,
        "its person has not said that it is theirs"
    );
    assert_eq!(device.sign_in.known_kid(), Some(pending.kid));
    device.sign_in.confirm(15);
    assert!(device.sign_in.is_signed_in());
}

#[test]
fn a_return_for_another_account_than_was_asked_for_is_told() {
    let mut device = Device::signed_out();
    let (alices, known) = (device.log.account(), device.sign_in.known_kid());
    let pending = device.start(10);
    let bobs = Return::Done {
        attempt: pending.attempt.id,
        account: FakeLog::new(2).account(),
        kid: pending.kid,
    };
    let acts = device.sign_in.returned(&bobs, 11);
    let told = Act::Show(Step::Failed(Failure::OtherAccount));
    assert_eq!(acts, [told, Act::Read(alices)]);
    // The key that was offered is not on the account this app is of.
    assert_eq!(device.read(12)[..1], [Act::Forget]);
    assert_eq!(device.holder.holds(), Holds::Own);
    assert_eq!(device.sign_in.known_kid(), known);
    assert!(!device.sign_in.is_signed_in());
}

#[test]
fn a_log_that_nobody_waits_for_any_more_says_nothing() {
    let mut device = Device::signed_out();
    let late = (device.log.account(), device.answered());
    // An attempt is cancelled, and its account asked after the key.
    device.start(10);
    assert_eq!(device.sign_in.cancel(11)[1..], [Act::Read(late.0)]);
    let acts = device.sign_in.start_another("Laptop", &device.draw, 12);
    let [Act::Forget, Act::Keep(pending), ..] = &acts[..] else {
        panic!("{acts:?}");
    };
    assert_eq!(device.sign_in.read(&late.0, &late.1, 13), []);
    device.log = FakeLog::new(2);
    device.log.add(device.offered(pending));
    let back = device.done(pending, pending.kid);
    assert_eq!(device.sign_in.returned(&back, 14).len(), 2);
    assert_eq!(device.sign_in.read(&late.0, &late.1, 15), []);
    assert!(is_confirming(&device.read(16)));
}

#[test]
fn a_key_that_does_not_open_is_named_to_nobody() {
    let mut device = Device::signed_out();
    let known = device.sign_in.known_kid().unwrap();
    assert_eq!(device.sign_in.shut(), [], "nobody is signed in");
    let acts = device.sign_in.start("Laptop", &device.draw, 10);
    let account = device.log.account();
    assert_eq!(asked(&acts, "account"), Some(account.to_string()));
    assert_eq!(asked(&acts, "known"), None);
    // The account lists it for the computer that has it: it is none of here.
    let [Act::Keep(pending), ..] = &acts[..] else {
        panic!("{acts:?}");
    };
    let back = device.done(pending, known);
    assert_eq!(device.sign_in.returned(&back, 11), []);
    device.log.add(device.offered(pending));
    device
        .sign_in
        .returned(&device.done(pending, pending.kid), 12);
    assert!(is_confirming(&device.read(12)));
    device.sign_in.confirm(12);
    assert!(device.sign_in.is_signed_in());
    assert_eq!(device.sign_in.known_kid(), Some(pending.kid));
}

#[test]
fn whoever_was_in_by_a_key_that_does_not_open_says_anew_that_the_account_is_theirs() {
    let mut device = Device::signed_out();
    device.sign_in.account.as_mut().unwrap().signed_in = true;
    let told = Act::Show(Step::Failed(Failure::KeyUnopened));
    assert_eq!(device.sign_in.shut(), [told]);
    assert!(!device.sign_in.is_signed_in() && device.sign_in.is_by_key());
    let acts = device.sign_in.start("Laptop", &device.draw, 10);
    let [Act::Remember(account), Act::Keep(pending), ..] = &acts[..] else {
        panic!("{acts:?}");
    };
    assert!(!account.signed_in);
    // The key opens now, which signs nobody in who has begun anew.
    assert_eq!(device.sign_in.opened(), []);
    device.log.add(device.offered(pending));
    device
        .sign_in
        .returned(&device.done(pending, pending.kid), 11);
    assert!(is_confirming(&device.read(11)));
    assert!(!device.sign_in.is_signed_in());
}

/// A keyring that is locked is no failure to have a key: its person can open
/// it, and begin again.
#[test]
fn a_key_store_that_is_locked_is_said() {
    let mut device = Device::signed_out();
    let locked = Some(Step::Failed(Failure::KeyLocked));
    device.holder.lock(true);
    let acts = device.sign_in.start("Laptop", &device.draw, 0);
    assert_eq!((acts.len(), shown(&acts)), (1, locked.as_ref()));
    assert!(!device.sign_in.is_under_way());

    // It was open as the key was made, and is locked as the account lists it.
    device.holder.lock(false);
    let pending = device.start(0);
    device.log.add(device.offered(&pending));
    let back = device.done(&pending, pending.kid);
    device.sign_in.returned(&back, 1);
    device.holder.lock(true);
    assert_eq!(shown(&device.read(2)), locked.as_ref());
    assert!(!device.sign_in.is_signed_in());
}
