// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::Secret;
use prima::device::wire::rate_limited;
use prima::digest::Digest;

use super::*;
use crate::lock::DeviceState;
use crate::testkit::{
    CERTIFICATE_MS, FakeDraw, FakeHolder, FakeHome, FakeLockWatch, FakeLog, Lets, directory, drawn,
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
    is_somebodys: bool,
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
        let known = is_known.then(|| home.known());
        Self {
            channel: Channel::new(known, Arc::new(FakeDraw::default())),
            keys: signed_in(&holder, &watch),
            watch,
            home,
            is_somebodys: true,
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
            directory: &directory,
            name: "Laptop",
            is_somebodys: self.is_somebodys,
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
                    let met = self.home.met(self.now);
                    out.extend(self.channel.opened(met, &device, self.now));
                }
                Out::Send(Text(ref text)) => {
                    for said in self.home.hears(text, self.now) {
                        out.extend(self.channel.text(&said, &device, self.now));
                    }
                }
                Out::Redeem(Text(ref ticket)) => {
                    let came = self.home.redeems(ticket);
                    out.extend(self.channel.redeemed(came, self.now));
                }
                Out::Close => self.did.push("close".to_owned()),
                Out::Unlocked => self.did.push("unlocked".to_owned()),
                Out::Leave => self.did.push("leave".to_owned()),
                Out::Knows(key) => assert_eq!(key, self.home.home_key()),
                Out::Door(door) => self.did.push(format!("{door:?}")),
                Out::Stands => {}
                Out::Ways(ways) => self.did.push(format!("ways {}", ways.at)),
                Out::Listed(is_its) => self.did.push(format!("listed {is_its}")),
                Out::Confirm(_) => self.did.push("confirm".to_owned()),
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

/// No home says who is here. One that lets the device in before anybody has said that is
/// left, whenever it does, and nothing that it says is taken.
#[test]
fn a_home_that_lets_in_a_device_that_is_nobodys_is_left() {
    let unusable = format!("{:?}", Door::Unusable);
    for waits in [false, true] {
        let mut rig = Rig::new(false);
        rig.is_somebodys = false;
        rig.home.lets = if waits { Lets::Wait } else { Lets::In };
        rig.starts(None);
        if waits {
            rig.told(Channel::asks_to_confirm);
            rig.did();
            let admits = rig.home.admits();
            rig.told(|channel, device, now| channel.text(&admits, device, now));
            assert_eq!(rig.did(), ["leave", &unusable]);
        }
        assert!(rig.channel.is_off() && rig.channel.due().is_none());
        assert!(rig.channel.client.is_none() && rig.channel.key.is_none());
        assert!(rig.home.open.is_empty(), "nothing is unlocked there");
    }
}

/// A home lets nobody sit at its door for long. Nothing is dialed for somebody who has
/// not pressed, and as they do it is gone to at once.
#[test]
fn a_device_waits_for_its_person_without_a_channel() {
    let waits = format!(
        "{:?}",
        Door::Waits("Confirm with your passkey, on this device, to let it in.".to_owned())
    );
    let waiting = || {
        let mut rig = Rig::new(false);
        rig.home.lets = Lets::Wait;
        assert_eq!(rig.starts(None), ["look", "dial", &waits]);
        assert_eq!(rig.channel.due(), None);
        assert!(rig.closes(Close::TryAgain.code(), "").is_empty());
        assert_eq!(rig.channel.due(), None, "nobody has done anything");
        rig
    };
    let mut rig = waiting();
    rig.told(Channel::asks_to_confirm);
    assert_eq!(rig.did(), ["look", "dial", &waits, "confirm"]);
    let attempt = |rig: &Rig| match rig.home.confirms.as_ref().unwrap().purpose {
        Purpose::LetIn { attempt, .. } => attempt,
        ref other => panic!("{other:?}"),
    };
    // They take their time over it, and the home closes the channel meanwhile. What
    // they signed is brought over the next one, which is there for that.
    assert!(rig.closes(Close::TryAgain.code(), "").is_empty());
    assert_eq!(rig.channel.due(), None);
    let request = rig.home.confirms.clone().unwrap();
    let answer = FakeLog::new(1).lets_in(&request);
    rig.told(|channel, device, now| channel.confirmed(answer, device, now));
    let admitted = rig.admitted();
    assert_eq!(rig.did(), ["look", "dial", &waits, &admitted, "unlocked"]);

    // Each press has a number of its own.
    let mut rig = waiting();
    rig.told(Channel::asks_to_confirm);
    let first = attempt(&rig);
    rig.told(|channel, _, _| {
        channel.waits_for_nothing();
        Vec::new()
    });
    rig.told(Channel::asks_to_confirm);
    assert_ne!(attempt(&rig), first);

    // The system's word that the network is back is looked into once.
    let mut rig = waiting();
    rig.told(Channel::wake);
    assert_eq!(rig.did(), ["look", "dial", &waits]);
}

/// What they pressed for, or signed, and the home has not answered is not lost with
/// its channel.
#[test]
fn what_its_person_did_for_it_has_a_home_gone_to_again() {
    for is_signed in [false, true] {
        let mut rig = Rig::new(false);
        rig.home.lets = Lets::Wait;
        rig.starts(None);
        rig.home.is_mute = true;
        if is_signed {
            rig.home.is_mute = false;
            rig.told(Channel::asks_to_confirm);
            rig.home.is_mute = true;
            let request = rig.home.confirms.clone().unwrap();
            let answer = FakeLog::new(1).lets_in(&request);
            rig.told(|channel, device, now| channel.confirmed(answer, device, now));
        } else {
            rig.told(Channel::asks_to_confirm);
        }
        rig.did();
        assert!(rig.closes(Close::TryAgain.code(), "").is_empty());
        rig.home.is_mute = false;
        rig.home.heard.clear();
        let (waited, did) = rig.waits();
        assert!(waited <= 250 && did[..2] == ["look", "dial"], "{did:?}");
        let said = if is_signed { "let_in_answer" } else { "let_in" };
        assert_eq!(rig.home.heard[..3], ["hello", "sign_in_answer", said]);
    }
}

/// A home asks for the passkey's word as its person pressed for that, over this
/// device's key and the number that was drawn for it, and for nothing else.
#[test]
fn what_a_home_has_signed_to_let_the_device_in_is_what_was_asked_for() {
    for (why, is_its) in [("its own", true), ("a key", false), ("a number", false)] {
        let mut rig = Rig::new(false);
        (rig.home.lets, rig.home.is_mute) = (Lets::Wait, true);
        rig.starts(None);
        let kid = rig.keys.key().unwrap().kid();
        let says = |attempt| {
            let request = Request {
                audience: home(),
                challenge: [1; 32],
                expires_at: 1,
                return_to: None,
                purpose: Purpose::LetIn {
                    kid: if why == "a key" {
                        Digest::of(b"x")
                    } else {
                        kid
                    },
                    attempt: if why == "a number" { [1; 32] } else { attempt },
                    removed: false,
                },
            };
            json::write(&FromHome::LetInRequest(Box::new(request)).to_json())
        };
        // Nobody pressed.
        let early = says([0; 32]);
        rig.told(|channel, device, now| channel.text(&early, device, now));
        assert!(rig.did().is_empty());
        rig.told(Channel::asks_to_confirm);
        let attempt = rig.channel.asks.unwrap();
        rig.told(|channel, device, now| channel.text(&says(attempt), device, now));
        let did = rig.did();
        assert_eq!(
            did.contains(&"confirm".to_owned()),
            is_its,
            "{why}: {did:?}"
        );
        // It is asked once for each press.
        let again = says(attempt);
        rig.told(|channel, device, now| channel.text(&again, device, now));
        assert!(!rig.did().contains(&"confirm".to_owned()), "{why}");
    }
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

/// Somebody waits at the device to be let in there: they are told each time it
/// comes to nothing, by the home's own words where it said any.
#[test]
fn a_home_that_did_not_let_the_device_in_this_time_is_told_of_and_tried_again() {
    let failed = |why: Option<&str>| {
        let why = why.map(|it| (Class::Unavailable, it.to_owned()));
        format!("{:?}", Door::Failed(why))
    };
    let says = failed(Some("Your account could not be read just now."));
    let mut rig = Rig::new(false);
    rig.home.lets = Lets::Later;
    assert_eq!(rig.starts(None), ["look", "dial"]);
    assert_eq!(rig.closes(Close::TryAgain.code(), ""), [says.as_str()]);
    assert_eq!(rig.waits().1, ["look", "dial"]);
    assert_eq!(rig.closes(Close::Renew.code(), ""), [says.as_str()]);

    // It says nothing: its socket never opens, or closes, or stays silent.
    let (client, silent) = (rig.home.client(), failed(None));
    let met = rig.home.met(0);
    rig.told(|channel, device, now| {
        let mut now = now;
        for _ in 0..3 {
            now = channel.due().unwrap_or(now);
            assert_eq!(channel.tick(device, now), [Out::Look]);
            let page = Some(Ok(directory()));
            assert_eq!(channel.looked(page, device, now), [Out::Dial]);
            assert_eq!(channel.closed(None, now), [Out::Door(Door::Failed(None))]);
        }
        now = channel.due().unwrap();
        channel.tick(device, now);
        channel.looked(Some(Ok(directory())), device, now);
        channel.opened(met, device, now);
        // A device it gave no name to is not let in.
        let standing = prima::device::wire::Standing {
            client_id: client,
            athanor: Id::parse("ath_1").unwrap(),
            expires_at: 1,
        };
        let standing = json::write(&FromHome::Standing(standing).to_json());
        assert!(channel.text(&standing, device, now).is_empty());
        channel.tick(device, now + STEP_MS)
    });
    assert_eq!(rig.did(), ["close", silent.as_str()]);

    // One that waits hears why it does no longer.
    let mut rig = Rig::new(false);
    rig.home.lets = Lets::Wait;
    rig.starts(None);
    let refused = FromHome::Refused {
        class: Class::Unavailable,
        message: "Your account could not be read just now.".to_owned(),
    };
    let refused = json::write(&refused.to_json());
    rig.told(|channel, device, now| channel.text(&refused, device, now));
    assert_eq!(rig.closes(Close::TryAgain.code(), ""), [says.as_str()]);

    // One that was let in before is told of what the home said, and not of its
    // silence: nobody waits for that.
    let mut rig = Rig::new(true);
    rig.home.lets = Lets::Later;
    rig.starts(None);
    assert_eq!(rig.closes(Close::TryAgain.code(), ""), [says.as_str()]);
    let mut rig = Rig::new(true);
    rig.told(|channel, device, now| {
        channel.start(None, device, now);
        channel.closed(None, now)
    });
    assert!(rig.did().is_empty());
}

/// What stands before the home tells it another address than the one its
/// person came by. Nothing is signed for that one, they are told which it is,
/// and it is asked again: it may be put right.
#[test]
fn a_home_that_goes_by_another_address_is_told_of_and_nothing_is_signed_for_it() {
    let mut rig = Rig::new(false);
    let own = rig.home.goes_by.clone();
    let other = Home::parse(&own.as_str().replace("https://", "http://")).unwrap();
    rig.home.goes_by = other.clone();
    let told = format!("{:?}", Door::Elsewhere(other));
    let tried = ["look", "dial", "close", told.as_str()];
    assert_eq!(rig.starts(None), tried);
    assert_eq!(rig.waits().1, tried);
    assert_eq!(rig.home.heard, ["hello", "hello"]);
    rig.home.goes_by = own;
    let admitted = rig.admitted();
    assert_eq!(rig.waits().1, ["look", "dial", &admitted, "unlocked"]);
}

/// The same of a home that let the device in before: what stands before it was
/// changed since. It proves nothing there, and goes on once that is put right.
#[test]
fn a_home_that_goes_by_another_address_since_is_told_of_and_nothing_is_proved_to_it() {
    let mut rig = Rig::unlocked();
    let own = rig.home.goes_by.clone();
    let other = Home::parse(&own.as_str().replace("https://", "http://")).unwrap();
    rig.home.goes_by = other.clone();
    rig.home.heard.clear();
    assert!(rig.closes(Close::TryAgain.code(), "").is_empty());
    let told = format!("{:?}", Door::Elsewhere(other));
    for _ in 0..3 {
        assert_eq!(rig.waits().1, ["dial", "close", told.as_str()]);
    }
    assert_eq!(rig.home.heard, ["renew"; 3]);
    rig.home.goes_by = own;
    assert_eq!(rig.waits().1, ["dial"]);
    assert_eq!(rig.home.heard[3..5], ["renew", "proof"]);
}

/// Nobody vouches for who answers: that is told each time, of a home that let
/// the device in before too, and nothing is said to them.
#[test]
fn who_is_not_vouched_for_is_told_of_every_home() {
    let told = format!("{:?}", Door::Untrusted);
    // As the page is read, and as the socket opens.
    let mut rig = Rig::new(false);
    for _ in 0..2 {
        rig.told(|channel, device, now| {
            let now = channel.due().unwrap_or(now);
            assert_eq!(
                [channel.start(None, device, now), channel.tick(device, now)].concat(),
                [Out::Look]
            );
            channel.unmet(Unmet::Untrusted, now)
        });
        assert_eq!(rig.did(), [told.as_str()]);
    }
    let mut rig = Rig::new(true);
    rig.told(|channel, device, now| {
        assert_eq!(channel.start(None, device, now), [Out::Dial]);
        channel.unmet(Unmet::Untrusted, now)
    });
    assert_eq!(rig.did(), [told.as_str()]);
    assert!(rig.home.heard.is_empty());
    // The home is as it was once somebody does.
    let (waited, did) = rig.waits();
    assert!(waited <= 250);
    assert_eq!(did, ["dial", "unlocked"]);
    // A channel that is there is none that did not open.
    rig.told(|channel, _, now| channel.unmet(Unmet::Untrusted, now));
    assert!(rig.did().is_empty());
}

/// A number that the contract says.
struct Said([u8; 32]);

impl Draw for Said {
    fn fill(&self, bytes: &mut [u8]) {
        bytes.copy_from_slice(&self.0[..bytes.len()]);
    }
}

/// A first admission is said word for word as `device.json` has it. What the home asks
/// for another device, another number or another address, nobody is asked to sign.
#[test]
fn a_first_admission_is_said_as_the_contract_has_it() {
    type Case = serde_json::Value;
    let value = |it: &Case| json::read(it.to_string().as_bytes()).unwrap();
    let bytes = |it: &Case| -> [u8; 32] {
        let bytes = prima::b64::decode_url(it.as_str().unwrap()).unwrap();
        bytes.try_into().unwrap()
    };
    let vectors = prima::testkit::vectors("device");
    let all = vectors.section("admission");
    let (steps, refused) = (&all["steps"], all["refused"].as_array().unwrap());
    let word = |nth: usize| &steps[nth]["message"];
    let own = prima::testkit::vectors("sign_in");
    let own = &own.section("keys")[all["device"].as_str().unwrap()];
    assert_eq!(home().as_str(), all["home"]);
    let first = || match FromDevice::read(&value(word(0))) {
        Ok(FromDevice::Hello(first)) => *first,
        other => panic!("{other:?}"),
    };
    let Ok(FromDevice::LetInAnswer(answer)) = FromDevice::read(&value(word(6))) else {
        panic!("{}", word(6));
    };
    let home_key = HomeKey::parse(word(7)["home_key"].as_str().unwrap()).unwrap();

    // All of it, or as far as the word that stands in the place of one of the home's, with
    // what comes of that.
    let walks = |other: Option<&Case>| -> Vec<Out> {
        let is_other = |nth: usize| other.is_some_and(|it| it["step"] == nth);
        let heard = |nth: usize| match other.filter(|_| is_other(nth)) {
            Some(other) => other["message"].to_string(),
            None => word(nth).to_string(),
        };
        let watch = Arc::new(FakeLockWatch::unlocked());
        let holder = Arc::new(FakeHolder::new(bytes(&own["seed"]), watch.clone()));
        let known = Known {
            key: home_key,
            client: None,
        };
        let draw = Arc::new(Said(bytes(&word(4)["attempt"])));
        let mut channel = Channel::new(Some(known), draw);
        let keys = signed_in(&holder, &watch);
        let (home, directory, first) = (home(), directory(), first());
        let mut device = Device {
            keys: &keys,
            home: &home,
            directory: &directory,
            name: &first.display_name,
            is_somebodys: false,
        };
        let says = |out: Vec<Out>, nth: usize| {
            let [Out::Send(Text(said))] = &out[..] else {
                panic!("the channel says one word, and does nothing beside");
            };
            let said: Case = serde_json::from_str(said).unwrap();
            let mut wanted = word(nth).clone();
            if nth == 0 {
                // What seals its key is this test's holder's to say.
                wanted["holder_kind"] = "chip".into();
            }
            assert_eq!(said, wanted);
        };
        let met = FakeHome::new(home.clone(), holder.key()).met(0);
        assert_eq!(channel.start(first.admission, &device, 0), [Out::Look]);
        channel.looked(Some(Ok(directory.clone())), &device, 0);
        says(channel.opened(met, &device, 0), 0);
        says(channel.text(&heard(1), &device, 0), 2);
        let waits = channel.text(&heard(3), &device, 0);
        if is_other(3) {
            return waits;
        }
        assert!(
            matches!(waits[..], [Out::Door(Door::Waits(_))]),
            "{waits:?}"
        );
        says(channel.asks_to_confirm(&device, 0), 4);
        let asked = channel.text(&heard(5), &device, 0);
        if is_other(5) {
            return asked;
        }
        assert!(matches!(asked[..], [Out::Confirm(_)]), "{asked:?}");
        // What they signed says who they are, before the home hears of it.
        device.is_somebodys = true;
        says(channel.confirmed((*answer).clone(), &device, 0), 6);
        channel.text(&heard(7), &device, 0)
    };
    let all = walks(None);
    let is_in = |it: &Out| matches!(it, Out::Door(Door::Admitted(_)));
    assert!(all.iter().any(is_in), "{all:?}");
    let others = refused.iter().filter(|it| it["by"] == "glass");
    let mut words = 0;
    for other in others {
        let (out, name) = (walks(Some(other)), &other["name"]);
        let is_asked = out.iter().any(|it| matches!(it, Out::Confirm(_)));
        assert!(!is_asked && !out.iter().any(is_in), "{name}: {out:?}");
        let is_left = out == [Out::Leave, Out::Door(Door::Unusable)];
        assert_eq!(
            is_left,
            other["error"] == "unknown_person",
            "{name}: {out:?}"
        );
        words += 1;
    }
    assert_eq!(words, 5);
}

/// What lets a new person in is used up by their passkey's word alone, so every hello
/// brings it until the device is let in, and none after that.
#[test]
fn what_lets_a_new_person_in_goes_with_every_hello_until_they_are_in() {
    let setup = || Some(Admission::Setup(Secret::new("5".repeat(64))));
    let brought = "the setup token".to_owned();
    let mut rig = Rig::new(false);
    (rig.home.lets, rig.home.is_by_link_alone) = (Lets::Wait, true);
    rig.starts(setup());
    assert_eq!(rig.home.heard, ["hello", &brought, "sign_in_answer"]);
    rig.closes(Close::TryAgain.code(), "");
    rig.home.heard.clear();
    rig.told(Channel::asks_to_confirm);
    assert_eq!(rig.home.heard[..2], ["hello", &brought]);
    let request = rig.home.confirms.clone().unwrap();
    rig.closes(1006, "");
    rig.home.heard.clear();
    let answer = FakeLog::new(1).lets_in(&request);
    rig.told(|channel, device, now| channel.confirmed(answer, device, now));
    assert_eq!(rig.home.heard[..2], ["hello", &brought]);
    assert!(rig.did().contains(&rig.admitted()));
    // Its key is taken no more, and it says hello without it.
    rig.closes(Close::Unproven.code(), "");
    rig.home.heard.clear();
    rig.waits();
    assert_eq!(rig.home.heard[..2], ["hello", "sign_in_answer"]);
}

/// A word of a channel that is no more is nothing of the next one's.
#[test]
fn a_refusal_counts_for_its_own_channel_alone() {
    let mut rig = Rig::unlocked();
    rig.closes(1006, "");
    let refused = FromHome::Refused {
        class: Class::Forbidden,
        message: "This CYFR lets nobody in.".to_owned(),
    };
    let refused = json::write(&refused.to_json());
    rig.told(|channel, device, now| channel.text(&refused, device, now));
    assert_eq!(rig.waits().1, ["dial"]);
    // The next closes without a word: the device says hello.
    assert!(rig.closes(Close::Unproven.code(), "").is_empty());
    assert_eq!(rig.waits().1[..2], ["look", "dial"]);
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
        rig.channel.session_over(rig.now);
        let (wait, did) = rig.waits();
        assert_eq!(did, ["unlocked"]);
        waited.push(wait);
    }
    // One that never holds is not asked for without end.
    assert!(waited[0] <= 250 && waited[2] >= 500, "{waited:?}");
    rig.now += SILENCE_MS;
    rig.channel.session_over(rig.now);
    assert!(rig.waits().0 <= 250);
    // Nor is one before the channel is there again.
    rig.closes(1006, "");
    rig.channel.session_over(rig.now);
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

/// The device is locked, and its channel finds that before the host is told:
/// what the network has of the home goes all the same, once.
#[test]
fn a_home_is_left_whatever_stopped_its_channel() {
    // As it asks for another certificate, and as it dials again.
    for (is_cut, finds) in [(false, &["close"][..]), (true, &[])] {
        let mut rig = Rig::unlocked();
        if is_cut {
            rig.closes(1006, "");
        }
        rig.watch.set(DeviceState::Locked);
        assert_eq!(rig.waits().1, finds);
        assert_eq!(rig.channel.due(), None);
        rig.told(|channel, _, _| channel.rest());
        assert_eq!(rig.did(), ["leave"]);
        rig.told(|channel, _, _| channel.stop());
        assert!(rig.did().is_empty());
    }
}

/// Whoever carries it says that a line died (`Transport`), and nobody says why.
/// It is dialed again, by a device that waits as by one that is let in, whose
/// session goes on.
#[test]
fn a_line_that_died_is_dialed_again() {
    let mut rig = Rig::unlocked();
    rig.told(|channel, _, now| channel.closed(None, now));
    assert!(rig.did().is_empty());
    let (waited, did) = rig.waits();
    assert!(waited <= 250);
    assert_eq!(did, ["dial"]);
    assert_eq!(rig.home.open.len(), 1);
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
        let challenge = Challenge::issue(binding, purpose, drawn(), 0);
        json::write(&FromHome::Challenge(Box::new(challenge)).to_json())
    };
    use prima::device::proof::Purpose;
    let own = Rig::new(true).home.client();
    let (at, client) = ("https://alice.example", own.as_str());
    let session = Id::parse("ses_1").unwrap();
    let came = |reads| Came::to(&home(), None, reads).unwrap();
    let renew = || Purpose::Renew(came(READS));
    for (challenge, signs) in [
        (renewal(at, client, renew()), true),
        (renewal("https://bob.example", client, renew()), false),
        (renewal(at, "pcl_other", renew()), false),
        // Somebody else came there so, and passes it on.
        (renewal(at, client, Purpose::Renew(came(READS + 1))), false),
        (renewal(at, client, Purpose::Connect(came(READS))), false),
        (renewal(at, client, Purpose::Unlock { session }), false),
    ] {
        let mut rig = Rig::new(true);
        let met = rig.home.met(0);
        rig.told(|channel, device, now| {
            channel.start(None, device, now);
            channel.opened(met, device, now);
            let out = channel.text(&challenge, device, now);
            assert_eq!(matches!(out[..], [Out::Send(_)]), signs, "{challenge}");
            assert_eq!(out.first() == Some(&Out::Close), !signs, "{challenge}");
            Vec::new()
        });
        // Out of turn it is passed over.
        let mut rig = Rig::unlocked();
        rig.told(|channel, device, now| channel.text(&challenge, device, now));
        assert!(rig.did().is_empty());
    }
}

/// However often a home asks, the key is opened once for each hello, and once
/// for each certificate that is asked for.
#[test]
fn what_the_device_asked_for_is_signed_once() {
    use prima::device::proof::{Binding, Purpose};
    let hellos = |nth: u8| {
        FromHome::SignInRequest(Box::new(Request {
            audience: home(),
            challenge: [nth; 32],
            expires_at: 1,
            return_to: Some(Address::parse("https://alice.example/login").unwrap()),
            purpose: sign_in::Purpose::SignIn,
        }))
    };
    let known = Rig::new(true);
    let (client_id, device_key) = (known.home.client(), known.keys.key().unwrap().0);
    let renewals = |nth: u8| {
        let binding = Binding {
            home: home(),
            athanor: Id::parse("ath_1").unwrap(),
            client_id: client_id.clone(),
            device_key,
        };
        let came = Came::to(&home(), None, READS).unwrap();
        let challenge = Challenge::issue(binding, Purpose::Renew(came), [nth; 32], 0);
        FromHome::Challenge(Box::new(challenge))
    };
    let asks: [(bool, &dyn Fn(u8) -> FromHome); 2] = [(false, &hellos), (true, &renewals)];
    for (is_known, asks) in asks {
        let mut rig = Rig::new(is_known);
        let met = rig.home.met(0);
        rig.told(|channel, device, now| {
            channel.start(None, device, now);
            channel.looked(Some(Ok(directory())), device, now);
            // Nothing is asked for yet.
            let early = json::write(&asks(0).to_json());
            assert!(channel.text(&early, device, now).is_empty());
            channel.opened(met, device, now);
            let signed = (1..=5).filter(|nth| {
                let asked = json::write(&asks(*nth).to_json());
                match channel.text(&asked, device, now)[..] {
                    [Out::Send(_)] => true,
                    [] => false,
                    ref other => panic!("{other:?}"),
                }
            });
            assert_eq!(signed.collect::<Vec<_>>(), [1]);
            Vec::new()
        });
    }
}

/// Who asks to unlock proves nothing but that, whatever the home answers.
#[test]
fn an_unlock_is_proved_by_a_challenge_to_unlock() {
    use prima::device::proof::{Binding, Purpose};
    let session = Id::parse("ses_1").unwrap();
    for (is_unlock, sent) in [(true, 1), (false, 0)] {
        let mut rig = Rig::unlocked();
        let binding = Binding {
            home: home(),
            athanor: Id::parse("ath_1").unwrap(),
            client_id: rig.home.client(),
            device_key: rig.keys.key().unwrap().0,
        };
        let challenge = if is_unlock {
            let session = session.clone();
            Challenge::issue(binding, Purpose::Unlock { session }, drawn(), 0)
        } else {
            Challenge::lock(binding, session.clone())
        };
        rig.told(|channel, device, now| {
            channel.session_over(now);
            let now = channel.due().unwrap();
            assert!(matches!(channel.tick(device, now)[..], [Out::Send(_)]));
            let answer = FromHome::Answer {
                id: call_id(channel.calls),
                outcome: Ok(prima::json::object([("challenge", challenge.to_json())])),
            };
            let out = channel.text(&json::write(&answer.to_json()), device, now);
            assert_eq!(out.len(), sent, "{out:?}");
            Vec::new()
        });
        assert!(rig.did().is_empty());
    }
}

/// A home that the host knows no key of names it as it lets the device in, and
/// is held to what it showed before. From then on it is that one.
#[test]
fn a_home_is_the_one_it_showed_itself_to_be() {
    let mut rig = Rig::new(false);
    rig.starts(None);
    assert_eq!(rig.channel.key(), Some(&rig.home.home_key()));

    // Whoever shows one home and names another is neither.
    let bob = Home::parse("https://bob.example").unwrap();
    let another = FakeHome::new(bob, rig.keys.key().unwrap());
    let mut rig = Rig::new(false);
    rig.home.lets = Lets::Unheard;
    assert_eq!(rig.starts(None), ["look", "dial"]);
    let said = json::read(rig.home.admits().as_bytes()).unwrap();
    let Ok(FromHome::Admitted {
        client_id,
        certificate,
        standing,
        ..
    }) = FromHome::read(&said)
    else {
        panic!("{said:?}");
    };
    let named = FromHome::Admitted {
        client_id,
        certificate,
        standing,
        home_key: another.home_key(),
    };
    let named = json::write(&named.to_json());
    rig.told(|channel, device, now| channel.text(&named, device, now));
    assert_eq!(rig.did(), ["close", "Another"]);
    assert_eq!(rig.channel.key(), None);
    // And a known home is known by no other key for its saying so.
    let mut rig = Rig::new(true);
    rig.starts(None);
    rig.closes(Close::Unproven.code(), "");
    rig.home.lets = Lets::Unheard;
    rig.waits();
    rig.told(|channel, device, now| channel.text(&named, device, now));
    assert_eq!(rig.did(), ["close", "Another"]);
    assert_eq!(rig.channel.key(), Some(&rig.home.home_key()));
}

#[test]
fn who_does_not_show_that_it_is_the_home_is_told_of() {
    let mut rig = Rig::new(true);
    for (why, door, within) in [
        (Unmet::Another, Door::Another, 250),
        (Unmet::NoHome, Door::Another, 500),
        (Unmet::TooOld, Door::TooOld(Older::Home), LATER_MS),
    ] {
        rig.told(|channel, device, now| {
            channel.start(None, device, now);
            let out = channel.unmet(why, now);
            assert_eq!(out, [Out::Door(door)]);
            let due = channel.due().unwrap();
            assert!(due - now <= within && !channel.is_off());
            channel.stop();
            Vec::new()
        });
    }
    // Where no home is known yet, somebody else's page is none. What answers as
    // one and is none is told of, and tried again: this computer's date may be
    // wrong.
    let mut rig = Rig::new(false);
    rig.told(|channel, device, now| {
        channel.start(None, device, now);
        let out = channel.unmet(Unmet::Another, now);
        assert_eq!(out, [Out::Door(Door::Another)]);
        channel.stop();
        channel.start(None, device, now);
        let out = channel.unmet(Unmet::NoHome, now);
        assert_eq!(out, [Out::Leave, Out::Door(Door::NoHome)]);
        assert!(channel.is_off());
        Vec::new()
    });
}

#[test]
fn a_home_that_is_too_new_for_this_app_is_told_of_and_tried_again() {
    let mut rig = Rig::unlocked();
    let too_old = format!("{:?}", Door::TooOld(Older::Host));
    assert_eq!(rig.closes(Close::TooOld.code(), ""), [too_old]);
    let (waited, did) = rig.waits();
    assert!(waited >= LATER_MS);
    assert_eq!(did, ["dial"]);
}

/// On one line, with nothing in it that nobody sees, and cut to its bytes at a
/// character.
#[test]
fn a_computer_is_called_what_its_person_can_read() {
    for (why, written, sent) in [
        ("one that is shown as it is", "Laptop", "Laptop"),
        (
            "one that is no ASCII",
            "Zo\u{eb}\u{2019}s \u{96fb}\u{8166}",
            "Zo\u{eb}\u{2019}s \u{96fb}\u{8166}",
        ),
        (
            "as long as one is",
            "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",
            "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",
        ),
        (
            "a byte longer",
            "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",
            "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",
        ),
        (
            "a character is not cut in two",
            "\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}",
            "\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}",
        ),
        (
            "no space is left at the end",
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa b",
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        ),
        (
            "lines and more spaces than one",
            "My\nMac\t Pro ",
            "My Mac Pro",
        ),
        (
            "what turns the text around, and what is no letter",
            "Lap\u{202e}pot\u{7}",
            "Lappot",
        ),
        ("none", "", "This computer"),
        ("nothing anybody sees", "\u{200b} \u{202e}", "This computer"),
    ] {
        assert_eq!(super::device_name(written), sent, "{why}");
        assert!(prima::device::wire::is_name(sent), "{why}");
    }
}
