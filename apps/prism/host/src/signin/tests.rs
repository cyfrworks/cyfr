// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::identity::sign_in::parse_fragment;

use super::*;
use crate::links::SCHEME;
use crate::testkit::{FakeDraw, FakeHolder, FakeLockWatch, FakeLog, Holds, directory};

/// A device, the log of its person's account, and what the app has kept of both.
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
            sign_in: SignIn::new(holder.clone(), directory()),
            holder,
            draw: FakeDraw::default(),
            log: FakeLog::new(1),
        }
    }

    /// One that alice was signed in on, and out again: it has its key still.
    fn signed_out() -> Self {
        let mut device = Self::new();
        device.signs_in(0);
        device.sign_in.sign_out();
        device
    }

    fn start(&mut self, now: Millis) -> Attempt {
        let acts = self.sign_in.start(&self.draw, now);
        let [Act::Keep(attempt), Act::Show(Step::Waiting), Act::Open(_)] = &acts[..] else {
            panic!("{acts:?}");
        };
        *attempt
    }

    /// What the pages hand back once the passkey signed for `attempt`.
    fn done(&self, attempt: &Attempt) -> Return {
        Return::Done(Box::new(self.log.signs_in(&attempt.id)))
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

    /// `back` comes, and the log of the account it names is read.
    fn goes_through(&mut self, back: &Return, now: Millis) -> Vec<Act> {
        let account = self.log.account();
        assert_eq!(self.sign_in.returned(back, now), goes_on(account));
        self.read(now)
    }

    /// The whole of it, which goes well.
    fn signs_in(&mut self, now: Millis) {
        let attempt = self.start(now);
        let acts = self.goes_through(&self.done(&attempt), now);
        assert!(is_in(&acts), "{acts:?}");
    }

    /// The process ends and another starts, with what was kept.
    fn restarted(&mut self, kept: Option<Attempt>, link: Option<&str>, now: Millis) -> Vec<Act> {
        let account = self.sign_in.account().cloned();
        let begun = self.sign_in.begun().to_vec();
        self.sign_in = SignIn::new(self.holder.clone(), directory());
        self.sign_in.belongs_to(account);
        self.sign_in.started(kept, begun, link, now)
    }
}

/// What a return that is looked at comes to: its person sees that it goes on,
/// and the log of `account` is read.
fn goes_on(account: Identifier) -> [Act; 2] {
    let is_held_up = false;
    [
        Act::Show(Step::SigningIn { is_held_up }),
        Act::Read(account),
    ]
}

fn held_up() -> Vec<Act> {
    vec![Act::Show(Step::SigningIn { is_held_up: true })]
}

/// What an attempt that failed comes to.
fn failed(why: Failure) -> [Act; 2] {
    [Act::Forget, Act::Show(Step::Failed(why))]
}

/// Whether that signs alice in, and is all.
fn is_in(acts: &[Act]) -> bool {
    matches!(acts, [Act::Forget, Act::Remember(it), Act::SignedIn(account)]
        if it.signed_in && it.identifier == *account && it.handle.as_deref() == Some("alice"))
}

/// The link the pages come back by, with what `back` brings.
fn link(back: &Return) -> String {
    let Return::Done(answer) = back else {
        panic!("{back:?}");
    };
    let answer = fragment(&answer.to_json());
    format!("{SCHEME}:/account/done?answer={answer}")
}

#[test]
fn the_request_names_the_attempt_and_when_it_ends_and_nothing_else() {
    let mut device = Device::signed_out();
    let acts = device.sign_in.start(&device.draw, 5_000);
    let [Act::Keep(attempt), Act::Show(Step::Waiting), Act::Open(url)] = &acts[..] else {
        panic!("{acts:?}");
    };
    assert_eq!(attempt.expires_at, 5_000 + ATTEMPT_MS);
    // What its page says of where the browser opens is where this one does.
    let pages = format!("https://{}/account/app#", device.sign_in.accounts());
    assert_eq!(pages, "https://account.example/account/app#");
    let request = url.0.strip_prefix(pages.as_str()).unwrap();
    let wanted = object([
        ("v", 3_u64.into()),
        ("attempt", attempt.id.encoded().as_str().into()),
        ("expires_at", attempt.expires_at.into()),
    ]);
    assert_eq!(parse_fragment(request), Ok(wanted));
    // One attempt is open at a time.
    assert!(device.sign_in.start(&device.draw, 5_001).is_empty());
}

/// One signature signs them in, and no account is changed by it.
#[test]
fn what_the_passkey_signed_signs_its_person_in() {
    let mut device = Device::new();
    let attempt = device.start(0);
    let back = device.done(&attempt);
    let account = device.log.account();
    assert_eq!(device.sign_in.returned(&back, 10), goes_on(account));
    assert_eq!(device.holder.holds(), Holds::Pending);
    assert!(!device.sign_in.is_signed_in());
    let acts = device.read(20);
    assert!(is_in(&acts), "{acts:?}");
    assert_eq!(device.holder.holds(), Holds::Own);
    assert!(device.sign_in.is_signed_in());
    assert!(device.sign_in.start(&device.draw, 32).is_empty());
}

/// The device's key is of whoever signed in last. They have it still when they come
/// again, and somebody else has one of their own.
#[test]
fn a_key_is_kept_for_its_own_account_alone() {
    let mut device = Device::signed_out();
    let (alices, key) = (device.log.account(), device.holder.key());
    device.signs_in(10);
    assert_eq!(device.holder.key(), key);
    device.sign_in.sign_out();

    // Until somebody else is signed in, the app is hers.
    device.log = FakeLog::new(2);
    let attempt = device.start(20);
    let back = device.done(&attempt);
    device.sign_in.returned(&back, 21);
    assert_eq!(device.sign_in.account().unwrap().identifier, alices);
    assert_eq!(device.sign_in.known(), Some(key));
    assert!(is_in(&device.read(22)));
    let account = device.sign_in.account().unwrap();
    assert_eq!(account.identifier, device.log.account());
    assert_ne!(device.holder.key(), key);

    // And for her it is another one once more.
    device.sign_in.sign_out();
    device.log = FakeLog::new(1);
    device.signs_in(30);
    assert_ne!(device.holder.key(), key);
}

#[test]
fn a_return_that_is_not_the_open_attempts_changes_nothing() {
    let mut device = Device::signed_out();
    let attempt = device.start(0);
    let id = attempt.id;
    let other = Attempt {
        id: AttemptId::draw(&device.draw),
        ..attempt
    };
    let none = |attempt| Return::None { attempt };
    let for_a_home = Return::LetIn(Box::new(device.log.signs_in(&id)));
    for (why, back, now, is_unasked) in [
        ("another attempt", device.done(&other), 1, true),
        ("too late", device.done(&attempt), ATTEMPT_MS, false),
        ("for a home", for_a_home, 1, false),
        ("none of another", none(other.id), 1, false),
        ("none too late", none(id), ATTEMPT_MS, false),
    ] {
        assert!(!device.sign_in.awaits(&back, now), "{why}");
        assert!(device.sign_in.returned(&back, now).is_empty(), "{why}");
        assert_eq!(device.sign_in.is_unasked(&back, now), is_unasked, "{why}");
    }
    // It is open still, and taken once.
    let back = device.done(&attempt);
    assert!(device.sign_in.awaits(&back, 2));
    assert!(!device.sign_in.returned(&back, 2).is_empty());
    assert!(!device.sign_in.awaits(&back, 2));
    assert!(device.sign_in.returned(&back, 2).is_empty());
}

/// What is signed is held to the log: another attempt's, another passkey's, one
/// that came off the account, and one that names an account that it is none of.
#[test]
fn what_no_passkey_of_the_account_signed_for_this_attempt_signs_nobody_in() {
    type Spoils = fn(&mut Device, &Attempt) -> PasskeyAnswer;
    let spoils: [(&str, Spoils); 4] = [
        ("for another attempt", |device, attempt| {
            let other = AttemptId::draw(&device.draw);
            let mut answer = device.log.signs_in(&other);
            answer.challenge = *attempt.id.bytes();
            answer
        }),
        ("by another passkey", |device, attempt| {
            let mut answer = FakeLog::new(9).signs_in(&attempt.id);
            answer.identifier = device.log.account();
            answer
        }),
        ("by one that came off", |device, attempt| {
            let answer = device.log.signs_in(&attempt.id);
            device.log.loses_passkey();
            answer
        }),
        ("under another's name", |device, attempt| {
            let mut answer = device.log.signs_in(&attempt.id);
            answer.credential_id = vec![9; 16];
            answer
        }),
    ];
    for (why, spoil) in spoils {
        let mut device = Device::signed_out();
        let key = device.sign_in.known();
        let attempt = device.start(0);
        let answer = spoil(&mut device, &attempt);
        let acts = device.goes_through(&Return::Done(Box::new(answer)), 1);
        assert_eq!(acts, failed(Failure::UnknownPasskey), "{why}");
        assert!(!device.sign_in.is_signed_in());
        assert_eq!(device.sign_in.known(), key, "{why}: it has what it had");
        assert_eq!(device.holder.holds(), Holds::Own, "{why}");
    }
}

#[test]
fn a_log_that_cannot_be_trusted_adopts_nothing() {
    type Spoils = fn(&mut Device) -> Vec<Value>;
    let spoils: [(&str, Spoils); 4] = [
        ("an entry that does not follow", |device| {
            device.log.goes_on(3);
            let mut log = device.log.values();
            log.swap(1, 2);
            log
        }),
        ("a log that is shorter than was seen", |device| {
            device.log.values()[..1].to_vec()
        }),
        ("another account's", |_| FakeLog::new(9).values()),
        ("no log", |_| Vec::new()),
    ];
    for (why, spoil) in spoils {
        let mut device = Device::signed_out();
        let key = device.sign_in.known();
        let attempt = device.start(0);
        device.sign_in.returned(&device.done(&attempt), 1);
        let log = spoil(&mut device);
        let handle = Called::Held("alice".to_owned());
        let answered = Directory::Answered { log, handle };
        let acts = device.sign_in.read(&device.log.account(), &answered, 2);
        assert_eq!(acts, failed(Failure::NotTrusted), "{why}");
        assert_eq!(device.sign_in.known(), key, "{why}");
        assert!(!device.sign_in.is_signed_in());
    }
}

/// The same entries but for one that was replaced: a log that forks from the
/// head the host saw.
#[test]
fn a_log_that_forks_is_not_trusted() {
    let mut log = FakeLog::new(1);
    log.goes_on(3);
    let seen = log.head();
    let account = log.account();
    log.goes_on(4);
    let read = |log: &FakeLog, seen| {
        let directory = Directory::Answered {
            log: log.values(),
            handle: Called::Unread,
        };
        verified(&directory, &account, seen).map(|it| it.state.seq)
    };
    assert_eq!(read(&log, Some(seen)), Ok(3));
    let mut fork = FakeLog::new(1);
    fork.goes_on(5);
    fork.goes_on(4);
    assert_eq!(read(&fork, Some(seen)), Err(Unverified::NotTrusted));
    assert_eq!(read(&fork, None), Ok(3), "nobody saw the other");
}

/// A kind of entry that this release does not know says that the app is what
/// has to change, and breaks nothing: no key is adopted, and the one that is
/// here stays.
#[test]
fn an_account_of_a_later_release_is_told_to_update_the_app() {
    let mut device = Device::signed_out();
    let key = device.sign_in.known();
    let attempt = device.start(0);
    device.sign_in.returned(&device.done(&attempt), 1);
    let mut log = device.log.values();
    let Some(Value::Object(last)) = log.last_mut() else {
        panic!("an entry is an object")
    };
    last.insert("kind".to_owned(), "reclaim".into());
    let handle = Called::Held("alice".to_owned());
    let answered = Directory::Answered { log, handle };
    let acts = device.sign_in.read(&device.log.account(), &answered, 2);
    assert_eq!(acts, failed(Failure::AccountNewer));
    assert_eq!(device.sign_in.known(), key);
    assert!(!device.sign_in.is_signed_in());
}

/// The registry says what an account is called, and nothing else goes by it: a
/// name that is not to be read holds up no sign-in.
#[test]
fn a_name_is_what_was_read_last() {
    let alice = || Some("alice".to_owned());
    // By an app that knew it as alice's or did not.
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
        let attempt = device.start(0);
        device.sign_in.returned(&device.done(&attempt), 1);
        let directory = Directory::Answered {
            log: device.log.values(),
            handle,
        };
        let acts = device.sign_in.read(&device.log.account(), &directory, 2);
        let [Act::Forget, Act::Remember(account), Act::SignedIn(_)] = &acts[..] else {
            panic!("{acts:?}");
        };
        assert_eq!(account.handle, called, "{is_known}, {directory:?}");
        assert_eq!(Account::read(&account.to_json()).as_ref(), Ok(account));
    }
}

/// Their part is done, and nothing that they signed is lost by a directory that does
/// not answer, or says that the account is closed: nobody signs that, and it may be
/// open again. They are told once.
#[test]
fn a_directory_that_does_not_answer_decides_nothing() {
    for nothing in [Directory::Unreachable, Directory::Closed] {
        let mut device = Device::new();
        let attempt = device.start(0);
        let account = device.log.account();
        device.sign_in.returned(&device.done(&attempt), 1);
        let acts = device.sign_in.read(&account, &nothing, 2);
        assert_eq!(acts, held_up());
        assert_eq!(device.holder.holds(), Holds::Pending);
        // It is under way: it is not begun again.
        assert!(device.sign_in.start(&device.draw, 100).is_empty());
        let mut now = 2;
        for wait in [250, 500, 1_000, 2_000, 4_000, 8_000, 8_000] {
            assert_eq!(device.sign_in.due(), Some(now + wait));
            assert!(device.sign_in.tick(now + wait - 1).is_empty());
            now += wait;
            assert_eq!(device.sign_in.tick(now), [Act::Read(account)]);
            assert!(device.sign_in.read(&account, &nothing, now).is_empty());
        }
        // Within the attempt's time what the passkey signed is good still.
        now = device.sign_in.due().unwrap();
        device.sign_in.tick(now);
        assert!(is_in(&device.read(now)));
    }
}

/// A passkey of an account that there is none of, as of one that its person made and did
/// not finish, signs nobody in, and they hear that at once.
#[test]
fn a_passkey_of_no_account_says_so_at_once() {
    let mut device = Device::new();
    let attempt = device.start(0);
    let account = device.log.account();
    device.sign_in.returned(&device.done(&attempt), 1);
    let acts = device.sign_in.read(&account, &Directory::Unknown, 2);
    let failed = Act::Show(Step::Failed(Failure::NoSuchAccount));
    assert_eq!(acts, [Act::Forget, failed]);
    assert_eq!(device.holder.holds(), Holds::Nothing);
}

/// After that time it signs nobody in, whoever looks first.
#[test]
fn a_log_that_comes_after_the_attempt_signs_nobody_in() {
    type Ends = fn(&mut Device) -> Vec<Act>;
    let ends: [(&str, Ends); 4] = [
        ("the clock", |it| it.sign_in.tick(ATTEMPT_MS)),
        ("the log", |it| it.read(ATTEMPT_MS)),
        ("no log", |it| {
            let account = it.log.account();
            (it.sign_in).read(&account, &Directory::Unreachable, ATTEMPT_MS)
        }),
        ("the clock, after a try", |it| {
            let account = it.log.account();
            (it.sign_in).read(&account, &Directory::Unreachable, ATTEMPT_MS - 1);
            assert_eq!(it.sign_in.due(), Some(ATTEMPT_MS));
            it.sign_in.tick(ATTEMPT_MS)
        }),
    ];
    for (why, end) in ends {
        let mut device = Device::new();
        let attempt = device.start(0);
        device.sign_in.returned(&device.done(&attempt), 1);
        assert_eq!(end(&mut device), failed(Failure::HeldUp), "{why}");
        assert_eq!(device.holder.holds(), Holds::Nothing, "{why}");
        assert_eq!(device.sign_in.account(), None);
        assert_eq!(device.sign_in.due(), None);
        assert!(device.read(ATTEMPT_MS + 1).is_empty(), "{why}");
    }
}

/// Each way an attempt ends leaves the app signed out, with the key that it had. The
/// one that was made goes at once.
#[test]
fn an_attempt_that_ends_signs_nobody_in() {
    type Ends = fn(&mut Device, Attempt) -> Vec<Act>;
    let ends: [(&str, Ends, Step); 3] = [
        ("called off", |it, _| it.sign_in.cancel(), Step::Start),
        (
            "over",
            |it, _| it.sign_in.tick(ATTEMPT_MS),
            Step::Failed(Failure::Expired),
        ),
        (
            "a restart",
            |it, attempt| it.restarted(Some(attempt), None, 5),
            Step::Start,
        ),
    ];
    for (why, end, says) in ends {
        for is_signed in [true, false] {
            let mut device = Device::signed_out();
            let (key, before) = (device.sign_in.known(), device.sign_in.account().cloned());
            device.log = FakeLog::new(2);
            let attempt = device.start(0);
            if is_signed {
                device.sign_in.returned(&device.done(&attempt), 1);
            }
            let acts = end(&mut device, attempt);
            // Whoever signed had done their part in time.
            let says = match &says {
                Step::Failed(_) if is_signed => Step::Failed(Failure::HeldUp),
                other => other.clone(),
            };
            assert_eq!(acts, [Act::Forget, Act::Show(says)], "{why}");
            // What is heard of it later changes nothing.
            assert!(device.read(6).is_empty(), "{why}");
            assert_eq!(device.sign_in.account().cloned(), before, "{why}");
            assert_eq!(device.sign_in.known(), key, "{why}");
            assert_eq!(device.holder.holds(), Holds::Own, "{why}");
            assert!(!device.sign_in.is_signed_in(), "{why}");
            // Whoever presses next begins at once.
            device.signs_in(7);
        }
    }
    // None came back: nothing was signed, or nobody said so.
    let mut device = Device::new();
    let attempt = device.start(0).id;
    let acts = device.sign_in.returned(&Return::None { attempt }, 5);
    assert_eq!(acts, failed(Failure::NotAnswered));
    assert_eq!(device.holder.holds(), Holds::Nothing);
}

/// A log that was asked for by an attempt before says nothing to the next one.
#[test]
fn a_log_that_nobody_waits_for_any_more_says_nothing() {
    let mut device = Device::signed_out();
    let attempt = device.start(10);
    device.sign_in.returned(&device.done(&attempt), 11);
    let late = (device.log.account(), device.answered());
    device.sign_in.cancel();
    let attempt = device.start(12);
    assert_eq!(device.sign_in.read(&late.0, &late.1, 13), []);
    device.log = FakeLog::new(2);
    device.sign_in.returned(&device.done(&attempt), 14);
    assert_eq!(device.sign_in.read(&late.0, &late.1, 15), []);
    assert!(is_in(&device.read(16)));
}

#[test]
fn a_return_that_starts_the_app_comes_before_anything_is_decided() {
    // The key would be destroyed without it.
    let mut device = Device::new();
    let attempt = device.start(0);
    let done = device.done(&attempt);
    let back = link(&done);
    let acts = device.restarted(Some(attempt), Some(&back), 5);
    assert_eq!(acts, goes_on(device.log.account()));
    assert!(!device.sign_in.is_unasked(&done, 5));
    // The process ends once more, and the same link comes again.
    device.restarted(Some(attempt), Some(&back), 7);
    assert!(is_in(&device.read(8)));

    // One that is not of the kept attempt, or comes too late, is no return.
    let other = FakeDraw::default();
    other.fill(&mut [0; 32]);
    let other = device.log.signs_in(&AttemptId::draw(&other));
    for (back, now) in [
        (link(&Return::Done(Box::new(other))), 5),
        (back.clone(), ATTEMPT_MS),
        (format!("{SCHEME}:/oauth?state=n.x&code=y"), 5),
    ] {
        let mut device = Device::new();
        let attempt = device.start(0);
        let acts = device.restarted(Some(attempt), Some(&back), now);
        assert_eq!(acts, [Act::Forget, Act::Show(Step::Start)], "{back}");
        assert_eq!(device.holder.holds(), Holds::Nothing);
    }
}

#[test]
fn a_restart_with_nothing_open_does_nothing() {
    let mut device = Device::signed_out();
    assert!(device.restarted(None, None, 5).is_empty());
    assert!(!device.sign_in.is_signed_in());
}

/// Whoever comes back late, to another process of the app, comes back from a
/// sign-in of its own: for a day past its end, where sixteen others did not
/// begin since.
#[test]
fn a_late_return_is_known_by_its_attempt() {
    let mut device = Device::new();
    let first = device.start(0);
    let of_first = device.done(&first);
    let is_unasked = |device: &Device, back: &Return, now| device.sign_in.is_unasked(back, now);
    assert!(!is_unasked(&device, &of_first, 1), "it is open");
    device.sign_in.cancel();
    assert!(!is_unasked(&device, &of_first, 2), "it is over");
    device.restarted(None, None, 2);
    device.restarted(None, None, 3);
    let day = first.expires_at + KEPT_MS;
    assert!(!is_unasked(&device, &of_first, day - 1));
    assert!(is_unasked(&device, &of_first, day), "a day later");

    for _ in 1..MAX_BEGUN {
        device.start(4);
        device.sign_in.cancel();
    }
    assert!(!is_unasked(&device, &of_first, 5), "the sixteenth");
    let last = device.start(5);
    assert!(is_unasked(&device, &of_first, 5), "pushed out");
    assert!(!is_unasked(&device, &device.done(&last), 5));
    assert_eq!(device.sign_in.begun().len(), MAX_BEGUN);
    // What is past its day goes with the next that begins.
    device.sign_in.cancel();
    device.start(last.expires_at + KEPT_MS);
    assert_eq!(device.sign_in.begun().len(), 1);
}

#[test]
fn what_is_kept_reads_back() {
    let mut device = Device::signed_out();
    let attempt = device.start(0);
    assert_eq!(Attempt::read(&attempt.to_json()), Ok(attempt));
    let account = device.sign_in.account().unwrap();
    assert_eq!(Account::read(&account.to_json()).as_ref(), Ok(account));
    assert_eq!(Attempt::read(&account.to_json()), Err(Unfit("attempt")));
}

/// A process that ended at any moment of an adoption leaves a record behind. The key
/// that it names is theirs still, and one that was taken in its place and never written
/// down is nobody's. Nothing is asked.
#[test]
fn a_key_that_the_record_does_not_name_is_nobodys() {
    for is_adopted in [true, false] {
        let mut device = Device::signed_out();
        let attempt = device.start(0);
        if is_adopted {
            device.holder.adopt().unwrap();
        } else {
            device.holder.destroy_pending().unwrap();
        }
        let key = Some(device.holder.key());
        let acts = device.restarted(Some(attempt), None, 5);
        assert_eq!(acts, [Act::Forget, Act::Show(Step::Start)]);
        assert_eq!(device.sign_in.known(), key.filter(|_| !is_adopted));
        let holds = [Holds::Own, Holds::Nothing][usize::from(is_adopted)];
        assert_eq!(device.holder.holds(), holds);
    }
}

/// Nor is one theirs that came in the place of theirs as the app ran, as where its
/// folder was put back from elsewhere.
#[test]
fn a_key_that_came_in_the_place_of_theirs_is_nobodys() {
    let mut device = Device::new();
    device.signs_in(0);
    let theirs = device.holder.key();
    assert_eq!(device.sign_in.known(), Some(theirs));
    device.holder.create_pending().unwrap();
    device.holder.adopt().unwrap();
    assert_eq!(device.sign_in.known(), None);
    let others = device.holder.key();
    device.sign_in.sign_out();
    device.signs_in(2);
    assert_eq!(device.sign_in.known(), Some(device.holder.key()));
    assert!(![theirs, others].contains(&device.holder.key()));
}

/// A key that does not open proves nothing, and whoever signs in by their passkey has
/// another one.
#[test]
fn whoever_was_in_by_a_key_that_does_not_open_signs_in_anew() {
    let mut device = Device::signed_out();
    assert_eq!(device.sign_in.shut(), [], "nobody is signed in");
    assert_eq!(device.sign_in.opened(), []);
    device.signs_in(5);
    let key = device.holder.key();
    let told = Act::Show(Step::Failed(Failure::KeyUnopened));
    assert_eq!(device.sign_in.shut(), [told]);
    assert!(!device.sign_in.is_signed_in() && device.sign_in.is_by_key());
    assert_eq!(device.sign_in.known(), None);
    let acts = device.sign_in.start(&device.draw, 10);
    let [Act::Remember(account), Act::Keep(attempt), ..] = &acts[..] else {
        panic!("{acts:?}");
    };
    assert!(!account.signed_in);
    let back = device.done(attempt);
    assert!(is_in(&device.goes_through(&back, 11)));
    assert_ne!(device.holder.key(), key);

    // One that opens after they began signs nobody in by itself, and stays.
    device.sign_in.shut();
    let key = device.holder.key();
    let acts = device.sign_in.start(&device.draw, 20);
    let [Act::Remember(_), Act::Keep(attempt), ..] = &acts[..] else {
        panic!("{acts:?}");
    };
    assert_eq!(device.sign_in.opened(), []);
    assert!(!device.sign_in.is_signed_in());
    let back = device.done(attempt);
    assert!(is_in(&device.goes_through(&back, 21)));
    assert_eq!(device.holder.key(), key);
}

/// A keyring that is locked is no failure to have a key: its person can open
/// it, and begin again.
#[test]
fn a_key_store_that_is_locked_is_said() {
    let mut device = Device::new();
    device.holder.lock(true);
    let acts = device.sign_in.start(&device.draw, 0);
    assert_eq!(acts, [Act::Show(Step::Failed(Failure::KeyLocked))]);
    assert!(!device.sign_in.is_under_way());

    // It was open as the key was made, and is locked as they are signed in.
    device.holder.lock(false);
    let attempt = device.start(0);
    device.sign_in.returned(&device.done(&attempt), 1);
    device.holder.lock(true);
    assert_eq!(device.read(2), failed(Failure::KeyLocked));
    assert!(!device.sign_in.is_signed_in());
    assert_eq!(device.sign_in.account(), None);
}

// ----- Whoever comes by a home first.

/// What they sign to let this computer in there says who they are: the key that the
/// home had of it is theirs.
#[test]
fn whoever_comes_by_a_home_first_is_signed_in_by_what_they_sign_there() {
    let mut device = Device::new();
    device.sign_in.comes_by_a_home().unwrap();
    assert!(device.sign_in.is_arriving());
    let key = device.holder.key();
    assert_eq!(device.sign_in.known(), Some(key));
    assert!(!device.sign_in.is_signed_in());
    assert_eq!(device.sign_in.account(), None);
    // It is one and the same for every home they give.
    device.sign_in.comes_by_a_home().unwrap();
    assert_eq!(device.sign_in.known(), Some(key));

    let state = State::walk(&device.log.values(), &Curves).unwrap();
    let called = Called::Held("alice".to_owned());
    let acts = device.sign_in.came_as(&state, &called);
    let [Act::Remember(account)] = &acts[..] else {
        panic!("{acts:?}");
    };
    assert_eq!(account.identifier, device.log.account());
    assert_eq!(account.handle.as_deref(), Some("alice"));
    assert!(device.sign_in.is_signed_in() && !device.sign_in.is_arriving());
    assert_eq!(device.sign_in.known(), Some(key));
    // That is said once, and of nobody whom this computer knows.
    assert_eq!(device.sign_in.came_as(&state, &called), []);
    device.sign_in.sign_out();
    device.sign_in.comes_by_a_home().unwrap();
    assert!(!device.sign_in.is_arriving());
}

/// Nobody said whose it is: that key is nobody's, and signs nothing more.
#[test]
fn a_key_that_nobody_said_was_theirs_goes() {
    type Ends = fn(&mut Device);
    let ends: [(&str, Ends); 3] = [
        ("they let go of it", |it| it.sign_in.comes_no_more()),
        ("everything is removed", |it| {
            it.sign_in.removed();
        }),
        ("they sign in to CYFR instead", |it| it.signs_in(1)),
    ];
    for (why, end) in ends {
        let mut device = Device::new();
        device.sign_in.comes_by_a_home().unwrap();
        let key = device.holder.key();
        end(&mut device);
        assert!(!device.sign_in.is_arriving(), "{why}");
        assert_ne!(device.sign_in.known(), Some(key), "{why}");
    }
    let mut device = Device::new();
    device.holder.lock(true);
    let came = device.sign_in.comes_by_a_home();
    assert_eq!(came, Err(HolderError::Locked));
    assert!(!device.sign_in.is_arriving());
}

// ----- A device whose system gives this app the passkeys of the account pages.

impl Device {
    fn with_passkeys(self) -> Self {
        Self {
            sign_in: self.sign_in.with_passkeys(true),
            ..self
        }
    }

    /// Whoever presses is asked for their passkey.
    fn asks(&mut self, now: Millis) -> (Attempt, Ask) {
        let acts = self.sign_in.start(&self.draw, now);
        let [Act::Keep(attempt), Act::Show(Step::Passkey), Act::Ask(ask)] = &acts[..] else {
            panic!("{acts:?}");
        };
        (*attempt, ask.clone())
    }
}

/// What the passkey of `log` signs for `ask`, as the system hands it on.
fn gives(log: &FakeLog, ask: &Ask) -> Result<Given, Ungiven> {
    assert_eq!(ask.site, "account.example");
    assert_eq!(ask.by, None, "it may be any of theirs");
    Ok(log.gives(&ask.challenge))
}

/// One touch says whose account it is and that they are here, whether or not this
/// computer has a key already, and no browser is opened.
#[test]
fn the_systems_passkey_signs_once() {
    for is_known in [true, false] {
        let device = if is_known {
            Device::signed_out()
        } else {
            Device::new()
        };
        let mut device = device.with_passkeys();
        let (_, ask) = device.asks(0);
        let came = gives(&device.log, &ask);
        let acts = device.sign_in.given(&ask.challenge, came.clone(), 1);
        assert_eq!(acts, goes_on(device.log.account()));
        // What the system says of it again changes nothing.
        assert_eq!(device.sign_in.given(&ask.challenge, came, 1), []);
        assert!(is_in(&device.read(2)));
    }
}

/// As its person asks for it: what comes back by the link is of that very attempt.
#[test]
fn the_same_attempt_goes_on_in_the_browser() {
    let mut device = Device::new().with_passkeys();
    let (attempt, ask) = device.asks(0);
    let acts = device.sign_in.browse(&device.draw, 3);
    let [Act::Unask, Act::Show(Step::Waiting), Act::Open(pages)] = &acts[..] else {
        panic!("{acts:?}");
    };
    let id = attempt.id.encoded();
    let request = parse_fragment(pages.0.split_once('#').unwrap().1).unwrap();
    assert_eq!(request.get("attempt").and_then(Value::as_text), Some(&*id));
    // What the system still says of its own changes nothing.
    let late = gives(&device.log, &ask);
    assert_eq!(device.sign_in.given(&ask.challenge, late, 4), []);
    assert!(device.sign_in.browse(&device.draw, 4).is_empty());
    let back = device.done(&attempt);
    assert!(is_in(&device.goes_through(&back, 5)));
    // Nobody has to be asked for a passkey first.
    let mut device = Device::new().with_passkeys();
    let acts = device.sign_in.browse(&device.draw, 0);
    assert!(matches!(
        acts[..],
        [Act::Keep(_), Act::Show(Step::Waiting), Act::Open(_)]
    ));
}

/// Where the system has none to give its person says where theirs is, and each way is a
/// new attempt: one that is over takes no answer.
#[test]
fn whoever_has_no_passkey_here_says_where_theirs_is() {
    let asks_where = |device: &mut Device, now| {
        let (_, ask) = device.asks(now);
        let acts = device
            .sign_in
            .given(&ask.challenge, Err(Ungiven::Nothing), now);
        let over = [Act::Unask, Act::Forget, Act::Show(Step::Elsewhere)];
        assert_eq!(acts, over);
        assert!(!device.sign_in.is_under_way());
        ask
    };
    // On their phone. Whoever closes that window is asked again.
    for came in [Ungiven::Closed, Ungiven::Nothing] {
        let mut device = Device::new().with_passkeys();
        let first = asks_where(&mut device, 0);
        let acts = device.sign_in.start_elsewhere(&device.draw, 1);
        let [Act::Keep(_), Act::Show(Step::Passkey), Act::Ask(ask)] = &acts[..] else {
            panic!("{acts:?}");
        };
        assert!(ask.elsewhere && !first.elsewhere && ask.challenge != first.challenge);
        let acts = device.sign_in.given(&ask.challenge, Err(came), 2);
        assert_eq!(acts.last(), Some(&Act::Show(Step::Elsewhere)));
        let acts = device.sign_in.start_elsewhere(&device.draw, 3);
        let Some(Act::Ask(ask)) = acts.last() else {
            panic!("{acts:?}");
        };
        let given = Ok(device.log.gives(&ask.challenge));
        device.sign_in.given(&ask.challenge, given, 4);
        assert!(is_in(&device.read(5)));
    }
    // They lost it: the page for that has the same request with it, and comes back alike.
    let mut device = Device::new().with_passkeys();
    asks_where(&mut device, 0);
    let acts = device.sign_in.recover(&device.draw, 1);
    let [
        Act::Keep(attempt),
        Act::Show(Step::Waiting),
        Act::Open(page),
    ] = &acts[..]
    else {
        panic!("{acts:?}");
    };
    let attempt = *attempt;
    let carried = page
        .0
        .strip_prefix("https://account.example/account/recover#app=");
    let request = parse_fragment(carried.unwrap()).unwrap();
    let id = attempt.id.encoded();
    assert_eq!(request.get("attempt").and_then(Value::as_text), Some(&*id));
    let back = device.done(&attempt);
    assert!(is_in(&device.goes_through(&back, 2)));
}

/// Where the system's window went wrong nobody is asked where theirs is, which may be
/// here: they are told, and the next try is as any other.
#[test]
fn a_window_that_went_wrong_is_asked_for_once_more() {
    for elsewhere in [false, true] {
        let mut device = Device::new().with_passkeys();
        let acts = if elsewhere {
            device.sign_in.start_elsewhere(&device.draw, 0)
        } else {
            device.sign_in.start(&device.draw, 0)
        };
        let Some(Act::Ask(ask)) = acts.last() else {
            panic!("{acts:?}");
        };
        let failed = Err(Ungiven::Failed);
        let acts = device.sign_in.given(&ask.challenge, failed, 1);
        let says = Step::Failed(Failure::WindowFailed);
        assert_eq!(acts, [Act::Unask, Act::Forget, Act::Show(says)]);
        let (_, ask) = device.asks(2);
        let given = gives(&device.log, &ask);
        device.sign_in.given(&ask.challenge, given, 3);
        assert!(is_in(&device.read(4)));
    }
}

/// Whoever had their account made here is in by that, with a key of the device's own.
#[test]
fn whoever_had_an_account_made_here_is_signed_in() {
    let mut device = Device::new();
    let state = State::walk(&device.log.values(), &Curves).unwrap();
    device.sign_in.can_have_a_key().unwrap();
    assert_eq!(device.sign_in.known(), None, "it is nobody's yet");
    let acts = device.sign_in.has_made(&state, "ada".to_owned());
    let acts = acts.unwrap();
    assert!(matches!(acts[..], [Act::Remember(_), Act::SignedIn(_)]));
    assert!(device.sign_in.is_signed_in());
    let account = device.sign_in.account().unwrap();
    assert_eq!(account.handle.as_deref(), Some("ada"));
    assert_eq!(device.sign_in.known(), Some(device.holder.key()));
    // Where it can have none, nobody is.
    let mut device = Device::new();
    device.holder.goes_away();
    assert!(device.sign_in.can_have_a_key().is_err());
    let acts = device.sign_in.has_made(&state, "ada".to_owned());
    assert!(acts.is_err() && !device.sign_in.is_signed_in());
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
                let closed = Err(Ungiven::Closed);
                device.sign_in.given(&ask.challenge, closed, 1)
            },
            Step::Start,
        ),
        (
            "called off",
            |device, _| device.sign_in.cancel(),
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
        let (_, ask) = device.asks(0);
        let acts = ends(&mut device, &ask);
        assert_eq!(acts, [Act::Unask, Act::Forget, Act::Show(shown)], "{why}");
        assert_eq!(device.holder.holds(), Holds::Nothing, "{why}");
        let late = gives(&device.log, &ask);
        assert_eq!(device.sign_in.given(&ask.challenge, late, 2), [], "{why}");
    }
    // What is signed at the end of its time is too late, though nothing ticked.
    let mut device = Device::new().with_passkeys();
    let (_, ask) = device.asks(0);
    let came = gives(&device.log, &ask);
    assert_eq!(device.sign_in.given(&ask.challenge, came, ATTEMPT_MS), []);
}

/// What the system hands on is held to the log as what a link brings is, and one that
/// names no account of CYFR's is looked up nowhere.
#[test]
fn what_the_system_hands_on_is_held_to_the_log() {
    let mut device = Device::new().with_passkeys();
    let (_, ask) = device.asks(0);
    let mut came = gives(&device.log, &ask).unwrap();
    came.assertion.signature = FakeLog::new(2).gives(&ask.challenge).assertion.signature;
    device.sign_in.given(&ask.challenge, Ok(came), 1);
    assert_eq!(device.read(2), failed(Failure::UnknownPasskey));
    assert_eq!(device.holder.holds(), Holds::Nothing);

    let (_, ask) = device.asks(3);
    let mut came = gives(&device.log, &ask).unwrap();
    came.user_id = b"somebody".to_vec();
    let acts = device.sign_in.given(&ask.challenge, Ok(came), 4);
    let [Act::Unask, rest @ ..] = &acts[..] else {
        panic!("{acts:?}");
    };
    assert_eq!(rest, failed(Failure::UnknownPasskey));
}

/// What comes back by a link for the attempt that the system asks for is taken
/// as it is anywhere, and the system asks no more. A browser that did not open ends
/// nothing that it was not asked for.
#[test]
fn a_return_while_the_system_asks_takes_its_question_away() {
    let mut device = Device::new().with_passkeys();
    let (attempt, ask) = device.asks(0);
    let pages = "https://account.example";
    assert!(device.sign_in.unopened(pages).is_empty());
    let back = device.done(&attempt);
    let acts = device.sign_in.returned(&back, 1);
    let [Act::Unask, rest @ ..] = &acts[..] else {
        panic!("{acts:?}");
    };
    assert_eq!(rest, goes_on(device.log.account()));
    let late = gives(&device.log, &ask);
    assert_eq!(device.sign_in.given(&ask.challenge, late, 2), []);
}
