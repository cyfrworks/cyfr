// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::Secret;
use prima::device::wire::rate_limited;

use super::*;
use crate::lock::DeviceState;
use crate::testkit::{
    CERTIFICATE_MS, FakeDraw, FakeHolder, FakeHome, FakeLockWatch, FakeLog, Lets, directory,
    signed_in,
};

fn home() -> Home {
    Home::parse("https://alice.example").unwrap()
}

/// A device's end of a channel, and the home at the other.
struct Rig {
    channel: Channel,
    keys: Keys,
    watch: Arc<FakeLockWatch>,
    home: FakeHome,
    now: Steady,
    /// What there was to do that is neither end's own, each in a word.
    did: Vec<String>,
}

impl Rig {
    /// One whose home calls the device what it always does, or has not let it
    /// in.
    fn new(is_known: bool) -> Self {
        let watch = Arc::new(FakeLockWatch::unlocked());
        let holder = Arc::new(FakeHolder::new([3; 32], watch.clone()));
        let home = FakeHome::new(home(), holder.key());
        let client = is_known.then(|| home.client());
        Self {
            channel: Channel::new(client, Arc::new(FakeDraw::default())),
            keys: signed_in(&holder, &watch),
            watch,
            home,
            now: 0,
            did: Vec::new(),
        }
    }

    /// One that is let in and has a session.
    fn unlocked() -> Self {
        let mut rig = Self::new(true);
        assert_eq!(rig.starts(None), ["dial", "unlocked"]);
        rig
    }

    /// Tells the channel something, and has the home answer all it says.
    fn told(&mut self, then: impl FnOnce(&mut Channel, &Device<'_>, Steady) -> Vec<Out>) {
        let (home, directory) = (home(), directory());
        let device = Device {
            keys: &self.keys,
            home: &home,
            account: FakeLog::new(1).account(),
            directory: &directory,
            name: "Laptop",
        };
        let mut out = std::collections::VecDeque::from(then(&mut self.channel, &device, self.now));
        while let Some(next) = out.pop_front() {
            match next {
                Out::Look => {
                    self.did.push("look".to_owned());
                    let page = Some(Ok(directory.clone()));
                    out.extend(self.channel.looked(page, &device, self.now));
                }
                Out::Dial => {
                    self.did.push("dial".to_owned());
                    out.extend(self.channel.opened(&device, self.now));
                }
                Out::Send(Text(text)) => {
                    for said in self.home.hears(&text) {
                        out.extend(self.channel.text(&said, &device, self.now));
                    }
                }
                Out::Redeem(Text(ticket)) => {
                    let came = self.home.redeems(&ticket);
                    out.extend(self.channel.redeemed(came, self.now));
                }
                Out::Close => self.did.push("close".to_owned()),
                Out::Unlocked => self.did.push("unlocked".to_owned()),
                Out::Leave => self.did.push("leave".to_owned()),
                Out::Door(door) => self.did.push(format!("{door:?}")),
                Out::Revoked => self.did.push("revoked".to_owned()),
            }
        }
    }

    fn did(&mut self) -> Vec<String> {
        std::mem::take(&mut self.did)
    }

    fn starts(&mut self, admission: Option<Admission>) -> Vec<String> {
        self.told(|channel, device, now| channel.start(admission, device, now));
        self.did()
    }

    fn closes(&mut self, code: u16, reason: &str) -> Vec<String> {
        let why = Closed {
            code,
            reason: reason.to_owned(),
        };
        self.told(|channel, _, now| channel.closed(Some(&why), now));
        self.did()
    }

    /// The next thing that is due comes, and how long that took.
    fn waits(&mut self) -> (Millis, Vec<String>) {
        let due = self.channel.due().expect("something is due");
        let waited = due - self.now;
        self.now = due;
        self.told(Channel::tick);
        (waited, self.did())
    }

    fn admitted(&self) -> String {
        format!("{:?}", Door::Admitted(self.home.client()))
    }
}

#[test]
fn a_device_that_is_new_says_hello_and_unlocks_a_session() {
    let mut rig = Rig::new(false);
    let setup = Admission::Setup(Secret::new("5".repeat(64)));
    let admitted = rig.admitted();
    assert_eq!(
        rig.starts(Some(setup)),
        ["look", "dial", &admitted, "unlocked"]
    );
    let said = ["hello", "the setup token", "sign_in_answer"];
    assert_eq!(rig.home.heard[..3], said);
    assert_eq!(rig.home.open.len(), 1);
    // It is started once.
    assert!(rig.starts(None).is_empty());
}

#[test]
fn a_device_that_was_let_in_proves_its_key_and_brings_nothing_else() {
    let mut rig = Rig::unlocked();
    let said = ["renew", "proof", "intent", UNLOCK, "intent", UNLOCK];
    assert_eq!(rig.home.heard, said);
    // The next certificate is asked for halfway through this one, and what
    // was unlocked goes on.
    rig.home.heard.clear();
    assert_eq!(rig.waits(), (CERTIFICATE_MS / 2, vec![]));
    assert_eq!(rig.home.heard, ["renew", "proof"]);
    assert_eq!(rig.waits(), (CERTIFICATE_MS / 2, vec![]));
    assert_eq!(rig.home.open.len(), 1);
}

#[test]
fn a_device_waits_for_its_person_for_as_long_as_they_take() {
    let mut rig = Rig::new(false);
    rig.home.lets = Lets::Wait;
    let waits = format!("{:?}", Door::Waits("Let it in under Security.".to_owned()));
    assert_eq!(rig.starts(None), ["look", "dial", &waits]);
    assert_eq!(rig.channel.due(), None);
    // The home has it come again now and then.
    assert!(rig.closes(Close::TryAgain.code(), "").is_empty());
    let (waited, did) = rig.waits();
    assert!(waited <= 250);
    assert_eq!(did, ["look", "dial", &waits]);
    let (said, admitted) = (rig.home.admits(), rig.admitted());
    rig.told(|channel, device, now| channel.text(&said, device, now));
    assert_eq!(rig.did(), [&admitted, "unlocked"]);
}

#[test]
fn a_home_that_lets_nobody_in_is_asked_once() {
    let mut rig = Rig::new(false);
    rig.home.lets = Lets::Nobody;
    assert_eq!(rig.starts(None), ["look", "dial"]);
    let refused = Door::Refused {
        class: Class::Forbidden,
        message: "This CYFR lets nobody in.".to_owned(),
    };
    let refused = format!("{refused:?}");
    assert_eq!(rig.closes(Close::Unproven.code(), ""), ["leave", &refused]);
    assert!(rig.channel.is_off() && rig.channel.due().is_none());
    rig.told(Channel::wake);
    assert!(rig.did().is_empty());

    // One that takes the key of a device it let in no more is said hello to,
    // and says why.
    let mut rig = Rig::unlocked();
    rig.home.lets = Lets::Nobody;
    assert!(rig.closes(Close::Unproven.code(), "").is_empty());
    assert_eq!(rig.waits().1, ["look", "dial"]);
    assert_eq!(rig.closes(Close::Unproven.code(), ""), ["leave", &refused]);
}

#[test]
fn a_device_goes_to_homes_of_its_accounts_directory_alone() {
    let other = Address::parse("https://other.example").unwrap();
    for (page, door) in [
        (Some(Ok(other)), Door::OtherDirectory),
        (Some(Err(Unnamed::Missing)), Door::NoHome),
        (None, Door::Unreached),
    ] {
        let mut rig = Rig::new(false);
        let is_tried_again = door == Door::Unreached;
        rig.told(|channel, device, now| {
            assert_eq!(channel.start(None, device, now), [Out::Look]);
            channel.looked(page, device, now)
        });
        let mut did = rig.did();
        assert_eq!(did.pop(), Some(format!("{door:?}")));
        // Of one it does not go to nothing is left.
        assert_eq!(did.len(), usize::from(!is_tried_again));
        assert!(rig.home.heard.is_empty(), "nothing is said to it");
        assert_eq!(rig.channel.is_off(), !is_tried_again);
    }
}

#[test]
fn what_a_home_closes_with_says_when_it_is_gone_to_again() {
    // It ended the device.
    let mut rig = Rig::unlocked();
    assert_eq!(
        rig.closes(Close::StandingEnded.code(), ""),
        ["leave", "revoked"]
    );
    assert!(rig.channel.is_off() && rig.channel.due().is_none());

    let code = Close::code;
    for (code, reason, least, most) in [
        (code(Close::TryAgain), rate_limited(41), 41_000, 41_000),
        (code(Close::TryAgain), String::new(), 0, 250),
        (
            code(Close::TryAgain),
            rate_limited(u64::MAX),
            LONGEST_MS,
            LONGEST_MS,
        ),
        (code(Close::Malformed), String::new(), LATER_MS, LATER_MS),
        (code(Close::Renew), String::new(), 0, 250),
        (code(Close::Closing), String::new(), 0, 250),
        (1006, String::new(), 0, 250),
    ] {
        let mut rig = Rig::unlocked();
        assert!(rig.closes(code, &reason).is_empty());
        let (waited, did) = rig.waits();
        assert!(
            (least..=most).contains(&waited),
            "{code} {reason}: {waited}"
        );
        // The session is the home's to end, and no other is asked for.
        assert_eq!(did, ["dial"], "{code}");
        assert_eq!(rig.home.open.len(), 1);
    }
}

#[test]
fn a_session_that_is_over_is_followed_by_another() {
    let mut rig = Rig::unlocked();
    let mut waited = Vec::new();
    for _ in 0..3 {
        rig.told(|channel, _, now| channel.session_over(now));
        let (wait, did) = rig.waits();
        assert_eq!(did, ["unlocked"]);
        waited.push(wait);
    }
    // One that never holds is not asked for without end.
    assert!(waited[0] <= 250 && waited[2] >= 500, "{waited:?}");
    rig.now += SILENCE_MS;
    rig.told(|channel, _, now| channel.session_over(now));
    assert!(rig.waits().0 <= 250);
    // Nor is one before the channel is there again.
    rig.closes(1006, "");
    rig.told(|channel, _, now| channel.session_over(now));
    assert!(rig.did().is_empty());
    rig.now += 250;
    rig.told(Channel::tick);
    assert_eq!(rig.did()[0], "dial");
}

#[test]
fn a_locked_device_locks_what_it_unlocked_and_signs_nothing() {
    let mut rig = Rig::unlocked();
    rig.watch.set(DeviceState::Locked);
    rig.home.heard.clear();
    rig.told(|channel, _, _| channel.rest());
    // By what was signed before: the key signs nothing any more.
    assert_eq!(rig.did(), ["leave"]);
    assert_eq!(rig.home.heard, ["intent", LOCK]);
    assert!(rig.home.open.is_empty());
    assert_eq!(rig.channel.due(), None);
    // It is told of the network, and of an unlock that is over again.
    rig.told(Channel::wake);
    assert!(rig.did().is_empty());
    rig.told(|channel, _, _| channel.rest());
    assert!(rig.did().is_empty());
    rig.watch.set(DeviceState::Unlocked);
    rig.told(Channel::wake);
    assert_eq!(rig.did(), ["dial", "unlocked"]);

    // One that is started while it is locked goes nowhere until it is not.
    let mut rig = Rig::new(true);
    rig.watch.set(DeviceState::Unknown);
    assert!(rig.starts(None).is_empty());
    rig.watch.set(DeviceState::Unlocked);
    rig.told(Channel::wake);
    assert_eq!(rig.did(), ["dial", "unlocked"]);
    // Whoever leaves for good comes back by nothing but a start.
    rig.told(|channel, _, _| channel.stop());
    assert_eq!(rig.did(), ["leave"]);
    rig.told(Channel::wake);
    assert!(rig.did().is_empty() && rig.channel.is_off());
}

/// The key does not sign, since the device is locked by then, and only after
/// that the host is told of it: what the network has of the home goes all the
/// same, once.
#[test]
fn a_home_is_left_whatever_stopped_its_channel() {
    let mut rig = Rig::unlocked();
    rig.closes(1006, "");
    rig.now += 250;
    let watch = rig.watch.clone();
    rig.told(|channel, device, now| {
        let mut out = channel.tick(device, now);
        watch.set(DeviceState::Locked);
        out.clear();
        out
    });
    rig.told(Channel::opened);
    assert_eq!(rig.did(), ["close"]);
    assert_eq!(rig.channel.due(), None);
    rig.told(|channel, _, _| channel.rest());
    assert_eq!(rig.did(), ["leave"]);
    rig.told(|channel, _, _| channel.stop());
    assert!(rig.did().is_empty());
}

#[test]
fn a_home_that_does_not_answer_is_given_up() {
    let mut rig = Rig::new(true);
    rig.told(|channel, device, now| {
        channel.start(None, device, now);
        // The socket never opens.
        Vec::new()
    });
    assert_eq!(rig.waits(), (STEP_MS, vec!["close".to_owned()]));
    assert_eq!(rig.waits().1, ["dial", "unlocked"]);
    // It does not answer one that is let in.
    rig.told(|channel, _, now| {
        channel.certify(now + STEP_MS);
        Vec::new()
    });
    assert_eq!(rig.waits(), (STEP_MS, vec!["close".to_owned()]));
}

/// The key signs what this home asks of this device as it opens its channel
/// or unlocks, and nothing else a home may think of.
#[test]
fn a_home_has_signed_what_it_may_ask_and_nothing_else() {
    let renewal = |home: &str, client: &str, purpose| {
        let rig = Rig::new(true);
        let binding = prima::device::proof::Binding {
            home: Home::parse(home).unwrap(),
            athanor: Id::parse("ath_1").unwrap(),
            client_id: Id::parse(client).unwrap(),
            device_key: rig.keys.key().unwrap().0,
        };
        let challenge = Challenge::issue(binding, purpose, [1; 32], 0);
        json::write(&FromHome::Challenge(Box::new(challenge)).to_json())
    };
    use prima::device::proof::Purpose;
    let own = Rig::new(true).home.client();
    let (at, client) = ("https://alice.example", own.as_str());
    let session = Id::parse("ses_1").unwrap();
    for (challenge, signs) in [
        (renewal(at, client, Purpose::Renew), true),
        (
            renewal("https://bob.example", client, Purpose::Renew),
            false,
        ),
        (renewal(at, "pcl_other", Purpose::Renew), false),
        (renewal(at, client, Purpose::Connect), false),
        (renewal(at, client, Purpose::Unlock { session }), false),
    ] {
        let mut rig = Rig::new(true);
        rig.told(|channel, device, now| {
            channel.start(None, device, now);
            channel.opened(device, now);
            let out = channel.text(&challenge, device, now);
            assert_eq!(matches!(out[..], [Out::Send(_)]), signs, "{challenge}");
            assert_eq!(out == [Out::Close], !signs, "{challenge}");
            Vec::new()
        });
        // Out of turn it is passed over.
        let mut rig = Rig::unlocked();
        rig.told(|channel, device, now| channel.text(&challenge, device, now));
        assert!(rig.did().is_empty());
    }
}
