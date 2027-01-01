// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `device.json`'s hellos, and what becomes of whatever a device signs that
//! somebody passes on.

use std::num::NonZeroU16;

use super::{Curve, Json, bytes, key, value};
use crate::device::Id;
use crate::device::came::{Came, READS};
use crate::device::hello::{self, PROTOCOL};
use crate::device::proof::{Binding, Challenge, Purpose, Unproven};
use crate::device::whose::{HomeKey, Question, Statement};
use crate::device::{Signer, came};
use crate::identity::grammar::Home;
use crate::identity::sign_in::{DeviceAnswer, Request, Unanswered};
use crate::identity::{Key, State};
use crate::link::{PeerKey, private_address};
use crate::testkit::{Vectors, integer, text, vectors};

/// The account of `sign_in.json`, which lists its `device_1`.
fn account() -> State {
    let vectors = vectors("sign_in");
    let entries = vectors.section("identity")["entries"].as_array().unwrap();
    let log: Vec<_> = entries.iter().map(value).collect();
    State::walk(&log, &Curve).unwrap()
}

/// How a device came to `home`, as `case` has it.
fn came_to(home: &Home, case: &Json) -> Came {
    let peer = case.get("peer").map(|it| PeerKey::parse(text(it)).unwrap());
    Came::to(home, peer, integer(&case["reads"])).unwrap()
}

/// What `device` signs that is asked for `request` and came as it says.
fn greets(
    device: &dyn Signer,
    kid: crate::digest::Digest,
    asked: (&Request, &Came),
) -> DeviceAnswer {
    let (request, came) = asked;
    DeviceAnswer {
        challenge: request.challenge,
        kid,
        signature: device.sign(hello::signing_bytes(request, came).as_bytes()),
    }
}

#[test]
fn a_hello_is_signed_with_how_the_device_came() {
    let (vectors, account) = (vectors("device"), account());
    let sign_in = crate::testkit::vectors("sign_in");
    let device = key(&sign_in.section("keys")["device_1"]);
    let public = device.verifying_key().to_bytes();
    let hellos = vectors.section("hellos");
    let request = |name: &Json| Request::read(&value(&hellos[text(name)]["request"])).unwrap();
    for (name, case) in hellos.as_object().unwrap() {
        let Some(signed) = case.get("signed") else {
            continue;
        };
        assert!(text(signed).contains(PROTOCOL));
        let asked = request(&name.as_str().into());
        let came = came_to(&asked.audience, case);
        assert_eq!(hello::signing_bytes(&asked, &came), text(signed), "{name}");
        let made = greets(&device, Key::Device { public }.kid(), (&asked, &came));
        assert_eq!(made.to_json(), value(&case["answer"]), "{name}");
    }
    for case in vectors.cases("hello_cases") {
        let asked = request(&case["asked"]);
        let given = &hellos[text(&case["hello"])]["answer"];
        let given = DeviceAnswer::read(&value(given)).unwrap();
        let seen = came_to(&asked.audience, case);
        let now = integer(&case["now_ms"]);
        let came = hello::verify(&given, (&asked, &seen), &account, now, &Curve);
        let came = came.map(Key::kid).map_err(Unanswered::name);
        let expected = match case.get("error") {
            Some(error) => Err(text(error)),
            None => Ok(given.kid),
        };
        assert_eq!(came, expected, "{}", case["name"]);
    }
}

/// What the two of a passed-on connection are, by `home_proof.json` and
/// `link.json`.
struct Between {
    vectors: Vectors,
    /// The address the true home has by its link.
    its: Home,
    alice: PeerKey,
    thief: PeerKey,
}

impl Between {
    fn new() -> Self {
        let vectors = vectors("home_proof");
        let asked = |name: &str| &vectors.section("questions")[name]["peer"];
        let peer = |name: &str| PeerKey::parse(text(asked(name))).unwrap();
        let (alice, thief) = (peer("link"), peer("link_by_another"));
        let its = by_link(&vectors, "home_1");
        Self {
            vectors,
            its,
            alice,
            thief,
        }
    }
}

/// The address that the home `name` has by a link.
fn by_link(vectors: &Vectors, name: &str) -> Home {
    let key = HomeKey::parse(text(&vectors.section("keys")[name]["public"])).unwrap();
    Home::parse(&private_address(&key, NonZeroU16::new(4000).unwrap())).unwrap()
}

/// A home's request to sign in at `at`.
fn asks_at(at: &Home) -> Request {
    let mut asked = vectors("sign_in").section("requests")["sign_in"]["request"].clone();
    asked["audience"] = at.as_str().into();
    asked["return"] = format!("{}/login", at.as_str()).into();
    Request::read(&value(&asked)).unwrap()
}

/// Somebody hands out a link with a tunnel address of their own and the key of a
/// true CYFR, and has what shows them as that CYFR: an old copy of its folder, or
/// the key that answers for it today. The device finds the CYFR it was told of.
/// What it signs there they pass on to the live one, which comes to nothing: it
/// names the tunnel key the device came by, and they come by their own.
#[test]
fn what_lets_a_device_in_is_good_on_no_other_connection() {
    let it = Between::new();
    let keys = it.vectors.section("keys");
    let (lasting, stolen) = (key(&keys["home_1"]), key(&keys["opening_1"]));
    let nonce = bytes(&it.vectors.section("questions")["link"]["nonce"]);
    let now = 1_790_000_000_000;

    // The thief answers the device's question as the CYFR itself would.
    let asked = Question::new(it.its.clone(), Some(it.alice), nonce, READS).unwrap();
    let named = stolen.verifying_key().to_bytes();
    let stated = Statement::make(named, now + 1, &lasting);
    let shown = asked.answer(stated, READS, &stolen);
    let known = HomeKey::of(lasting.verifying_key().to_bytes());
    assert_eq!(shown.is_of(&known, &asked, now, &Curve), Ok(()));

    // So the device says hello, and signs in where it was asked to.
    let sign_in = vectors("sign_in");
    let device = key(&sign_in.section("keys")["device_1"]);
    let public = device.verifying_key().to_bytes();
    let kid = Key::Device { public }.kid();
    let (account, minted) = (account(), asks_at(&it.its));
    assert_eq!(minted.audience, *asked.home());
    let signed = greets(&device, kid, (&minted, asked.came()));
    let seen = |peer| Came::to(&it.its, Some(peer), READS).unwrap();
    let lets_in = |by| {
        let now = minted.expires_at - 1;
        let came = hello::verify(&signed, (&minted, &seen(by)), &account, now, &Curve);
        came.map(Key::kid)
    };
    assert_eq!(lets_in(it.thief), Err(Unanswered::BadSignature));
    assert_eq!(lets_in(it.alice), Ok(kid));

    // Nor does the device connect or renew for them.
    for purpose in [Purpose::Connect, Purpose::Renew] {
        let binding = Binding {
            home: it.its.clone(),
            athanor: Id::parse("ath_1").unwrap(),
            client_id: Id::parse("pcl_1").unwrap(),
            device_key: public,
        };
        let asks = |by| Challenge::issue(binding.clone(), purpose(seen(by)), nonce, now);
        let held = asks(it.thief);
        assert!(!held.is_for(asked.home(), asked.came()));
        // Nor is one that another home asks, though the device came so.
        let mut others = binding.clone();
        others.home = by_link(&it.vectors, "home_2");
        let others = Challenge::issue(others, purpose(seen(it.alice)), nonce, now);
        assert!(!others.is_for(asked.home(), asked.came()));
        // The thief asks the device as the CYFR would that it came to.
        let forged = asks(it.alice);
        assert!(forged.is_for(asked.home(), asked.came()));
        let proof = forged.prove(&device);
        let why = proof.verify(Some(&held), now, &Curve).unwrap_err();
        assert_eq!(why, Unproven::ChallengeMismatch("peer"));
        // And writes their own key into what it signed.
        let mut passed = proof.to_json();
        if let crate::json::Value::Object(members) = &mut passed {
            members.insert("peer".to_owned(), it.thief.hex().as_str().into());
        }
        let passed = crate::device::proof::Proof::read(&passed).unwrap();
        let why = passed.verify(Some(&held), now, &Curve).unwrap_err();
        assert_eq!(why, Unproven::BadSignature);
    }
}

/// Somebody hands out a link of their own making, by which they show themselves
/// as the home they are. It names their key, so a request that they pass on from
/// another home names another address than the device went to, and one they change
/// is none of that home's.
#[test]
fn a_sign_in_at_one_home_is_good_at_no_other() {
    let it = Between::new();
    let sign_in = vectors("sign_in");
    let device = key(&sign_in.section("keys")["device_1"]);
    let public = device.verifying_key().to_bytes();
    let kid = Key::Device { public }.kid();
    let account = account();
    let went_to = asks_at(&by_link(&it.vectors, "home_2"));
    let by = Came::to(&went_to.audience, Some(it.alice), READS).unwrap();
    for (home, peer) in [
        (it.its.clone(), Some(it.alice)),
        (Home::parse("https://alice.example").unwrap(), None),
        (Home::parse("http://localhost:4000").unwrap(), None),
    ] {
        let minted = asks_at(&home);
        assert_ne!(minted.audience, went_to.audience);
        let mut changed = went_to.clone();
        changed.challenge = minted.challenge;
        let signed = greets(&device, kid, (&changed, &by));
        let seen = Came::to(&home, peer, READS).unwrap();
        let now = minted.expires_at - 1;
        let came = hello::verify(&signed, (&minted, &seen), &account, now, &Curve);
        assert_eq!(came, Err(Unanswered::BadSignature), "{home:?}");
    }
}

#[test]
fn two_speak_the_lower_of_their_numbers_or_say_that_one_is_too_old() {
    let vectors = vectors("home_proof");
    assert_eq!(integer(vectors.section("reads")), READS);
    assert_eq!(integer(vectors.section("least")), came::LEAST);
    for case in vectors.cases("spoken") {
        let own = (integer(&case["reads"]), integer(&case["least"]));
        let speaks = came::both(own, integer(&case["theirs"]));
        let expected = match case.get("error") {
            Some(error) => Err(text(error)),
            None => Ok(integer(&case["speaks"])),
        };
        assert_eq!(speaks.map_err(came::TooOld::name), expected, "{case}");
    }
    assert_eq!(came::spoken(u64::MAX), Ok(READS));
}

#[test]
fn a_device_comes_by_a_tunnel_at_a_links_address_alone() {
    let it = Between::new();
    let own = Some(it.alice);
    for (at, peer, comes) in [
        (it.its.as_str(), own, true),
        (it.its.as_str(), None, false),
        ("https://alice.example", None, true),
        ("https://alice.example", own, false),
        ("http://localhost:4000", own, false),
    ] {
        let home = Home::parse(at).unwrap();
        assert_eq!(Came::to(&home, peer, READS).is_some(), comes, "{at}");
        assert_eq!(Came::to(&home, peer, 0), None, "{at}");
    }
}
