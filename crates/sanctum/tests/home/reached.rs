// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Which home it is, as it shows every device, how it is reached, as it tells
//! them, and who may knock at its link.

use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use prima::device::came::READS;
use prima::device::whose::{MOST_MS, NONCE_BYTES, NotIts, Question};
use prima::device::wire::{Admission, Ways};
use prima::identity::grammar::Home as Address;
use prima::link::PeerKey;
use prima::testkit::{text, vectors};
use sanctum::ops::{
    DoorDeny, DoorExpect, DoorHandlers, InvitationCreate, InvitationHandlers, PairingExpect,
    PairingHandlers, PairingWaiting, SettingsHandlers, SettingsWays,
};
use sanctum::testing::{carol, home_key, is_shown, linked, nonce, vouched};
use sanctum::{ANSWERS_WITHIN, Greeted, Knock, Moved, Opened, Reach};

use super::door::{invites, takes_back};
use super::sessions::{bob_and_device, device_of};
use super::setup::{led, opens, peer};
use super::*;

/// Makes one call of `$op` as `$caller`, answered by the home's own handler.
macro_rules! call {
    ($home:expr, $caller:expr, $op:ty, $handlers:ident::$first:ident, $args:expr) => {{
        let first = $home.sanctum.clone();
        let gate = $home.sanctum.gate();
        gate.answer::<$op>(
            $caller,
            $args,
            move |call| Box::pin(async move { $handlers::$first(&*first, call).await }),
            sanctum::unrepeatable,
        )
        .await
    }};
}

const HOUR_MS: u64 = 60 * 60 * 1_000;

/// A device's question at `home`, through the installation `by` or none.
fn question(home: &str, by: Option<PeerKey>, nonce: [u8; NONCE_BYTES]) -> Question {
    Question::new(Address::parse(home).unwrap(), by, nonce, READS).unwrap()
}

/// A home that is reached by a browser from anywhere and in its operator's own
/// network, and by the app.
fn home_with_ways(folder: Option<Folder>) -> Home {
    let directory = Directory::holding(&[&alice(), &bob_and_device()]);
    home_of_parts(folder, directory, |parts| Parts {
        ways: Opened {
            browser: Address::parse(ORIGIN),
            network: Address::parse(NETWORK),
            app: Address::parse(DIRECTORY),
            ..Opened::default()
        },
        ..parts
    })
}

const NETWORK: &str = "https://cyfr.tail1a2b3c.ts.net";
const DIRECTORY: &str = "https://cyfr.run";

/// The link to the tests' home by its tunnel at `address`, as it is handed out.
fn page(address: &str) -> String {
    format!("{DIRECTORY}/open#1/4000/{address}/{}", home_key())
}

fn not_let_in(greeted: Result<Greeted, Refusal>) {
    let why = greeted.map(drop).unwrap_err();
    assert_eq!(why.reason.as_str(), "device_not_let_in");
}

fn waits(greeted: Result<Greeted, Refusal>) {
    assert!(matches!(greeted, Ok(Greeted::Waits(_))));
}

#[tokio::test]
async fn a_home_shows_every_device_which_one_it_is_on_that_connection_alone() {
    let home = home();
    let whose = home.sanctum.home_proof();
    assert_eq!(whose.home_key().await, Ok(home_key()));
    let now = home.clock.now().0;
    let (first, second) = (nonce(), nonce());
    let asked = [
        question(ORIGIN, None, first),
        question("http://localhost:4000", None, first),
        question(&linked(), Some(peer(1)), first),
        question(&linked(), Some(peer(2)), first),
        question(ORIGIN, None, second),
    ];
    for (nth, one) in asked.iter().enumerate() {
        let answer = whose.answer(one).await.unwrap();
        for (other_nth, other) in asked.iter().enumerate() {
            // What it says of another address, another installation or another
            // connection is no answer here.
            let held = (nth == other_nth)
                .then_some(())
                .ok_or(NotIts::AnotherQuestion);
            assert_eq!(is_shown(&answer, other, now), held, "{nth} {other_nth}");
        }
    }
}

/// Its teller's word lasts a day, and the next is asked for after six hours.
/// Where the teller does not answer the last one goes on, and it is left in peace
/// for a minute. Once that is over, or a clock was put back before it, nothing is
/// shown that no device would take.
#[tokio::test]
async fn a_home_has_its_tellers_word_made_anew_long_before_the_last_is_over() {
    let home = home();
    let (clock, asked) = (home.clock.clone(), Arc::new(AtomicU64::new(0)));
    let silent = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let (times, quiet) = (asked.clone(), silent.clone());
    let said = clock.clone();
    home.teller.vouches_by(move |job| {
        times.fetch_add(1, Ordering::SeqCst);
        if quiet.load(Ordering::SeqCst) {
            return Err(Refusal::new(
                Class::Unavailable,
                prima::Reason::new("credentials_unavailable"),
                "Credentials can't be used right now. Try again in a moment.",
            ));
        }
        Ok(vouched(job, said.now().0).unwrap())
    });
    let one = question(ORIGIN, None, nonce());
    let shows = async || {
        let answer = home.sanctum.home_proof().answer(&one).await?;
        Ok::<_, Refusal>(is_shown(&answer, &one, clock.now().0))
    };
    let times = || asked.load(Ordering::SeqCst);
    assert_eq!((shows().await, times()), (Ok(Ok(())), 1));
    clock.advance_ms(6 * HOUR_MS - 1);
    assert_eq!((shows().await, times()), (Ok(Ok(())), 1));
    clock.advance_ms(1);
    assert_eq!((shows().await, times()), (Ok(Ok(())), 2));

    // From here on it is silent.
    silent.store(true, Ordering::SeqCst);
    clock.advance_ms(6 * HOUR_MS);
    assert_eq!((shows().await, times()), (Ok(Ok(())), 3));
    clock.advance_ms(MINUTE_MS - 1);
    assert_eq!((shows().await, times()), (Ok(Ok(())), 3));
    clock.advance_ms(1);
    assert_eq!((shows().await, times()), (Ok(Ok(())), 4));
    clock.advance_ms(MOST_MS - 6 * HOUR_MS - 2 * MINUTE_MS);
    assert_eq!(shows().await, Ok(Ok(())));
    clock.advance_ms(MINUTE_MS);
    let why = shows().await.unwrap_err();
    assert_eq!(why.class, Class::Unavailable);
    silent.store(false, Ordering::SeqCst);
    assert_eq!(shows().await, Ok(Ok(())));

    // A clock that ran a day ahead and was put right has another made.
    let before = times();
    clock.set_back_ms(2 * HOUR_MS);
    assert_eq!((shows().await, times()), (Ok(Ok(())), before + 1));
}

/// What a device signs on one connection, whoever passes it on, is good on no
/// other: another's installation, and another address.
#[tokio::test]
async fn what_a_device_signs_as_it_says_hello_is_good_as_it_came_alone() {
    let home = home_with_ways(None);
    let me = home.alice().await;
    invites(&home, &me).await;
    for (signed_by, came_by) in [(peer(1), peer(2)), (peer(2), peer(2))] {
        let devices = home.sanctum.devices().through(came_by);
        let hello = alice().device_hello("Laptop", None);
        let asking = devices.hello(&linked(), Ingress::Tunnel, hello).unwrap();
        let answer = alice().device_answers(asking.request(), Some(signed_by));
        let greeted = devices.answer(asking, &answer).await;
        if signed_by == came_by {
            waits(greeted);
        } else {
            not_let_in(greeted);
        }
    }
    // A link's address without an installation, and one with it at another.
    let hello = || alice().device_hello("Laptop", None);
    let devices = home.sanctum.devices();
    let bare = devices.hello(&linked(), Ingress::Tunnel, hello());
    assert!(bare.is_err());
    let devices = devices.through(peer(1));
    assert!(devices.hello(ORIGIN, Ingress::Proxy, hello()).is_err());
}

#[tokio::test]
async fn devices_are_told_the_ways_that_are_open_and_when_they_last_changed() {
    let home = home_with_ways(Some(Folder::new()));
    let told = async |home: &Home| home.sanctum.ways().told().await.unwrap();
    let addresses = [ORIGIN, NETWORK].map(|at| Address::parse(at).unwrap());
    let mut changed = home.sanctum.ways().changed();
    let first = told(&home).await;
    let at = home.clock.now().0;
    let want = Ways {
        at,
        addresses: addresses.to_vec(),
        link: None,
    };
    assert_eq!(first, want);
    changed.borrow_and_update();

    // The link service says where the tunnel is, and the home writes its link.
    home.clock.advance_ms(5);
    let channel = opens(&home.sanctum.link(), "tcfirst").await;
    let linked = told(&home).await;
    let want = Ways {
        at: at + 5,
        link: Some(led("tcfirst")),
        ..want
    };
    assert_eq!(linked, want);
    assert!(changed.has_changed().unwrap());
    changed.borrow_and_update();
    // While the service is away the link stays, and so it does for the same one.
    drop(channel);
    home.clock.advance_ms(5);
    assert_eq!(told(&home).await, linked);
    drop(opens(&home.sanctum.link(), "tcfirst").await);
    assert_eq!(told(&home).await, linked);
    assert!(!changed.has_changed().unwrap());

    // Another tunnel is another link, though the clock was put back.
    home.clock.set_back_ms(HOUR_MS);
    drop(opens(&home.sanctum.link(), "tcsecond").await);
    let second = told(&home).await;
    assert_eq!((second.at, &second.link), (at + 6, &Some(led("tcsecond"))));
    assert!(second.is_news(&home_key(), Some(&linked), at + 6));

    // A home that opens again, and is reached by its link no more, says so.
    let folder = restore::closed(home).await;
    let again = home_with(Some(folder), Directory::holding(&[&alice()]), &[]);
    let ways = told(&again).await;
    assert_eq!((&ways.addresses[..], &ways.link), (&[][..], &None));
    assert!(ways.at > second.at);
}

/// The home of `folder`, whose listeners answer to `names`, and which is reached by
/// its link where that is on. Nobody is let in before it is settled.
fn unsettled(folder: Folder, names: &[&str], is_linked: bool) -> Home {
    let directory = Directory::holding(&[&alice(), &bob_and_device()]);
    home_of_parts(Some(folder), directory, |parts| Parts {
        ways: Opened {
            names: names.iter().map(|&name| name.to_owned()).collect(),
            app: Address::parse(DIRECTORY).filter(|_| is_linked),
            ..Opened::default()
        },
        ..parts
    })
}

/// The same, once it is open.
async fn opened_at(folder: Folder, names: &[&str], is_linked: bool) -> Home {
    let home = unsettled(folder, names, is_linked);
    home.sanctum.settle().await.unwrap();
    home
}

/// Whether the session of `token` lets in whoever brings it `at` that address.
async fn lets_in(home: &Home, token: &SessionToken, at: &str) -> bool {
    let people = home.sanctum.people();
    people.session(token, at, Ingress::Loopback).await.is_ok()
}

const HERE: &str = "http://localhost:4000";
const BY_NUMBER: &str = "http://127.0.0.1:4000";
const SHED: &str = "https://shed.example";

/// Whoever turns an address off shuts out whoever signed in there, also once it is
/// on again. What was signed in at an address that stays goes on, and so does what
/// was at the home's own computer and every device.
#[tokio::test]
async fn a_sign_in_ends_with_its_address_and_does_not_come_back_with_it() {
    let home = opened_at(Folder::new(), &["localhost", "home.example"], true).await;
    let me = home.alice().await;
    home.bob_comes(&me).await;
    home.lets_device_in(&alice()).await;
    let link = linked();
    let signs_in = async |home: &Home, account: &Account, at: &str| {
        let signed = testing::signs_in(&home.sanctum, account, at).await;
        signed.unwrap().token
    };
    let hers = signs_in(&home, &alice(), ORIGIN).await;
    let his = signs_in(&home, &bob_and_device(), ORIGIN).await;
    let here = signs_in(&home, &alice(), HERE).await;
    let by_number = signs_in(&home, &alice(), BY_NUMBER).await;
    let by_link = signs_in(&home, &alice(), &link).await;
    let at_all = async |home: &Home| {
        [
            lets_in(home, &hers, ORIGIN).await,
            lets_in(home, &his, ORIGIN).await,
            lets_in(home, &here, HERE).await,
            lets_in(home, &by_number, BY_NUMBER).await,
            lets_in(home, &by_link, &link).await,
        ]
    };
    let mark = async |home: &Home| home.sanctum.store().mark().await.unwrap().authority_rev;
    assert_eq!(at_all(&home).await, [true; 5]);

    // It opens again at the address it had, as also after a change that came to
    // nothing. No other listener and no other name beside it is a change of that.
    let was = mark(&home).await;
    let home = opened_at(
        restore::closed(home).await,
        &["home.example", "other.example"],
        true,
    )
    .await;
    assert_eq!((at_all(&home).await, mark(&home).await), ([true; 5], was));

    // At another one, what was signed in at the first is over, and she sees it no more.
    let home = opened_at(restore::closed(home).await, &["shed.example"], true).await;
    let left = [false, false, true, true, true];
    assert_eq!(at_all(&home).await, left);
    assert!(mark(&home).await > was, "a file of before it is an old one");
    let people = home.sanctum.people();
    let me = people
        .session(&here, HERE, Ingress::Loopback)
        .await
        .unwrap();
    let listed = home.listed(&me.into()).await;
    let places = listed["sessions"].as_array().unwrap().iter();
    let mut places: Vec<_> = places.map(|it| text(&it["address"])).collect();
    places.sort_unstable();
    assert_eq!(places, [BY_NUMBER, link.as_str(), HERE]);
    let devices = listed["devices"].as_array().unwrap();
    assert_eq!(devices.len(), 1);
    assert_eq!(devices[0]["state"], "admitted");
    let at_shed = signs_in(&home, &alice(), SHED).await;

    // The first is back, and nobody with it. So is none that came between.
    let home = opened_at(restore::closed(home).await, &["home.example"], false).await;
    assert_eq!(at_all(&home).await, [false, false, true, true, false]);
    let home = opened_at(
        restore::closed(home).await,
        &["home.example", "shed.example"],
        true,
    )
    .await;
    assert_eq!(at_all(&home).await, [false, false, true, true, false]);
    assert!(!lets_in(&home, &at_shed, SHED).await);
    // Whoever signs in there again is in.
    let anew = signs_in(&home, &alice(), ORIGIN).await;
    assert!(lets_in(&home, &anew, ORIGIN).await);
}

/// A sign-in whose time was over as its address went is over for good with it, also
/// where the address comes back with a clock that is behind.
#[tokio::test]
async fn a_sign_in_that_had_run_out_ends_with_its_address_too() {
    for names in [&[][..], &["home.example"]] {
        let home = opened_at(Folder::new(), &["home.example"], false).await;
        let (_, token) = home.signs_in(&alice()).await.unwrap();
        let home = unsettled(restore::closed(home).await, names, false);
        home.clock.advance_ms(15 * 24 * HOUR_MS);
        home.sanctum.settle().await.unwrap();
        assert!(!lets_in(&home, &token, ORIGIN).await);
        // The next opening begins at the time at which the first one did.
        let home = opened_at(restore::closed(home).await, &["home.example"], false).await;
        assert_eq!(lets_in(&home, &token, ORIGIN).await, !names.is_empty());
    }
}

/// The home of `folder` once it is open behind somebody's proxy, whose listener
/// knows the names of these addresses and nothing of their ports.
async fn proxied_at(folder: Folder, browser: &str, network: Option<&str>) -> Home {
    let [browser, network] = [Some(browser), network].map(|it| it.and_then(Address::parse));
    let of_each = [&browser, &network].into_iter().flatten();
    let names = of_each.map(|it| it.host().to_owned());
    let names = names.chain(["localhost".to_owned()]).collect();
    let directory = Directory::holding(&[&alice(), &bob_and_device()]);
    let home = home_of_parts(Some(folder), directory, |parts| Parts {
        ways: Opened {
            names,
            browser,
            network,
            app: None,
        },
        ..parts
    });
    home.sanctum.settle().await.unwrap();
    home
}

const PORTED: &str = "https://home.example:8443";

/// Another port is another address, to and fro: a listener knows the name alone, and
/// what the home is told of its address is the whole of it.
#[tokio::test]
async fn a_sign_in_ends_with_the_port_of_its_address() {
    for (first, second) in [(PORTED, ORIGIN), (ORIGIN, PORTED)] {
        let home = proxied_at(Folder::new(), first, None).await;
        let signed = testing::signs_in(&home.sanctum, &alice(), first).await;
        let token = signed.unwrap().token;
        let here = testing::signs_in(&home.sanctum, &alice(), HERE).await;
        let here = here.unwrap().token;
        let mut home = proxied_at(restore::closed(home).await, first, None).await;
        assert!(lets_in(&home, &token, first).await, "it stayed");
        for at in [second, first] {
            home = proxied_at(restore::closed(home).await, at, None).await;
            assert!(!lets_in(&home, &token, first).await, "{first}, {at}");
            let people = home.sanctum.people();
            let me = people
                .session(&here, HERE, Ingress::Loopback)
                .await
                .unwrap();
            let listed = home.listed(&me.into()).await;
            let places = listed["sessions"].as_array().unwrap();
            assert_eq!(places.len(), 1);
            assert_eq!(places[0]["address"], HERE);
        }
    }
}

/// An address stays the same whichever listener has it, in whichever order, and
/// whether it is said to be for everybody or for a network.
#[tokio::test]
async fn a_sign_in_stays_where_its_address_is_told_another_way() {
    const OTHER: &str = "https://shed.example:8443";
    const OF_THIS_COMPUTER: &str = "http://my.localhost:4400";
    let home = proxied_at(Folder::new(), ORIGIN, Some(OTHER)).await;
    let mut signed = Vec::new();
    for at in [ORIGIN, OTHER, OF_THIS_COMPUTER] {
        let session = testing::signs_in(&home.sanctum, &alice(), at).await;
        signed.push((session.unwrap().token, at));
    }
    let revision = home.counts().await[0];
    let home = proxied_at(restore::closed(home).await, OTHER, Some(ORIGIN)).await;
    assert_eq!(home.counts().await[0], revision);
    for (token, at) in &signed {
        assert!(lets_in(&home, token, at).await, "{at}");
    }
    // An address that is told for one name says nothing of another that a listener has.
    let home = opened_at(
        restore::closed(home).await,
        &["home.example", "shed.example"],
        false,
    )
    .await;
    for (token, at) in &signed {
        assert!(lets_in(&home, token, at).await, "{at}");
    }
}

/// All of them end, and the home's record says so once, or none does: an opening that
/// fails at it lets nobody in, and the next one begins with what was.
#[tokio::test]
async fn sign_ins_at_addresses_that_went_end_all_at_once() {
    let home = opened_at(Folder::new(), &["home.example", "shed.example"], false).await;
    for at in [ORIGIN, SHED, HERE] {
        testing::signs_in(&home.sanctum, &alice(), at)
            .await
            .unwrap();
    }
    let going_on = |home: &Home| {
        let (folder, _) = home.file.as_ref().unwrap();
        arca::testkit::read_by_hand(
            &folder.0,
            "SELECT address FROM sanctum_sessions WHERE ended = 0",
        )
        .len()
    };
    let home = unsettled(restore::closed(home).await, &[], false);
    let was = home.counts().await;
    home.sessions_commit(false);
    assert!(home.sanctum.settle().await.is_err());
    assert_eq!((home.counts().await, going_on(&home)), (was, 3));
    home.sessions_commit(true);

    let home = unsettled(restore::closed(home).await, &[], false);
    let [revision, told] = home.counts().await;
    home.sanctum.settle().await.unwrap();
    assert_eq!(home.counts().await, [revision + 1, told + 1]);
    assert_eq!(going_on(&home), 1);
    let home = opened_at(
        restore::closed(home).await,
        &["shed.example", "home.example"],
        false,
    )
    .await;
    assert_eq!((home.counts().await[0], going_on(&home)), (revision + 1, 1));
}

/// A device that says by which installation it would come has that one and no
/// other, and another device's is not taken from it (`device.json`).
#[tokio::test]
async fn a_device_says_by_which_installation_it_comes_through_the_link() {
    for case in vectors("device").cases("tunnel_cases") {
        let home = home_with_ways(None);
        let me = home.alice().await;
        let him = home.bob_comes(&me).await;
        let hers = device_of(&home.lets_device_in(&alice()).await);
        let his = device_of(&home.lets_device_in(&bob_and_device()).await);
        let says = async |device: &Caller, key: &str| {
            let Caller::Person(device) = device else {
                panic!("a device is its person's")
            };
            let key = PeerKey::parse(key).unwrap();
            home.sanctum.devices().tunnel(device, key).await.unwrap()
        };
        for (key, of) in case["listed"].as_object().unwrap() {
            let by = if text(of) == "a" { &hers } else { &his };
            assert!(says(by, key).await);
            if text(of) == "b, removed" {
                home.removes_device(&him, &bob_and_device()).await;
            }
        }
        let is = says(&hers, text(&case["key"])).await;
        assert_eq!(json!(is), case["is"], "{}", case["why"]);
        let (her, his) = (person_of(&me), person_of(&him));
        for (key, of) in case["then"].as_object().unwrap() {
            let reach = match text(of) {
                "a" => Reach::Standing(her),
                "b" => Reach::Standing(his),
                // It may say hello, and hears that it was removed.
                "b, removed" => Reach::Kept,
                other => panic!("{other}"),
            };
            let key = PeerKey::parse(key).unwrap();
            assert_eq!(home.reach(&key).await, reach, "{}", case["why"]);
        }
        for key in case["listed"].as_object().unwrap().keys() {
            if case["then"].get(key).is_none() {
                let key = PeerKey::parse(key).unwrap();
                assert_eq!(home.reach(&key).await, Reach::Refused, "{}", case["why"]);
            }
        }
    }
}

#[tokio::test]
async fn whoever_invites_gets_a_link_for_each_way_that_is_open() {
    let home = home_with_ways(None);
    let me = home.alice().await;
    let invited = async |home: &Home, me: &Caller| {
        let args = raw(json!({ "label": "Bob" }));
        answer(call!(
            home,
            me,
            InvitationCreate,
            InvitationHandlers::create,
            args
        ))["invited"]
            .clone()
    };
    // No link was brought yet: the two addresses are all there is.
    let first = invited(&home, &me).await;
    assert_eq!(first["links"].get("app"), None);
    let _channel = opens(&home.sanctum.link(), "tc1").await;
    let said = invited(&home, &me).await;
    let code = text(&said["code"]);
    let links = json!({
        "app": format!("{}/invite/{code}", page("tc1")),
        "browser": format!("{ORIGIN}/invite#{code}"),
        "network": format!("{NETWORK}/invite#{code}"),
    });
    assert_eq!(said["links"], links);
    // The name that the home has by its link leads nobody there but the app.
    assert!(!said.to_string().contains(".localhost"));

    let ways = answer(call!(
        home,
        &me,
        SettingsWays,
        SettingsHandlers::ways,
        raw(json!({}))
    ));
    let opened = json!({ "app": true, "browser": ORIGIN, "network": NETWORK });
    assert_eq!(ways["ways"], opened);

    // A home that is reached from its own computer alone has no link for anybody.
    let alone = super::home();
    let me = alone.alice().await;
    assert_eq!(invited(&alone, &me).await["links"], json!({}));
}

/// Nobody knocks at the link where nobody is invited. Once its person, or an
/// administrator, expects a computer of theirs, one of that account may, for ten
/// minutes or until one has come, and it waits for its person alone.
#[tokio::test]
async fn a_computer_that_is_expected_knocks_once_and_waits_for_its_person() {
    let home = home_with_ways(None);
    let me = home.alice().await;
    let him = home.bob_comes(&me).await;
    let expects = async |open: bool| {
        let args = raw(json!({ "open": open }));
        answer(call!(
            home,
            &him,
            PairingExpect,
            PairingHandlers::expect,
            args
        ))
    };
    assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
    not_let_in(home.greets_through(peer(1), &bob_and_device(), None).await);

    let expected = expects(true).await;
    let until = json!(home.clock.now().0 + 10 * MINUTE_MS);
    assert_eq!(expected["expected"]["expires_at"], until);
    let links = json!({ "browser": ORIGIN, "network": NETWORK });
    assert_eq!(expected["expected"]["links"], links);
    assert_eq!(home.reach(&peer(1)).await, Reach::Joining);
    // It is his that is expected: hers is not heard, and neither is a stranger's.
    not_let_in(home.greets_through(peer(1), &alice(), None).await);
    // He reads that for as long as it is so.
    let read = async || {
        let args = raw(json!({}));
        let waiting = call!(home, &him, PairingWaiting, PairingHandlers::waiting, args);
        answer(waiting)["waiting"]["expected"].clone()
    };
    let at = home.clock.now().0;
    let his = json!({ "at": at, "by": "you", "until": until });
    assert_eq!(read().await, his);
    // Called off, nobody is.
    assert_eq!(expects(false).await, json!({ "called_off": {} }));
    assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
    assert_eq!(read().await, Value::Null);
    // And nobody is once the time is up.
    expects(true).await;
    home.clock.advance_ms(10 * MINUTE_MS - 1);
    assert_eq!(home.reach(&peer(1)).await, Reach::Joining);
    home.clock.advance_ms(1);
    assert_eq!(home.reach(&peer(1)).await, Reach::Refused);

    // One comes, and none after it. It keeps its place: it may have lost its
    // connection while its person was in a browser.
    expects(true).await;
    waits(home.greets_through(peer(1), &bob_and_device(), None).await);
    assert_eq!(home.reach(&peer(2)).await, Reach::Refused);
    assert_eq!(home.reach(&peer(1)).await, Reach::Kept);
    waits(home.greets_through(peer(1), &bob_and_device(), None).await);
    // Nobody else comes by it, whatever they bring, and that they are here as well
    // is told to nobody who has not shown who they are.
    let (invitation, code) = invites(&home, &me).await;
    let invited = Some(Admission::Invitation(Secret::new(code)));
    let hers = home.greets_through(peer(1), &alice(), invited).await;
    let why = hers.map(drop).unwrap_err();
    assert_eq!(why.reason.as_str(), "installation_anothers");
    not_let_in(home.greets_through(peer(1), &alice(), None).await);
    takes_back(&home, &me, &invitation).await;
    let here = home.greets_through(peer(1), &bob_and_device(), None).await;
    let Ok(Greeted::Waits(here)) = here else {
        panic!("it waits for him")
    };
    home.confirms(&here, &bob_and_device()).await.unwrap();
    let back = home.greets_through(peer(1), &bob_and_device(), None).await;
    assert!(matches!(back, Ok(Greeted::LetIn(_))));
    assert_eq!(home.reach(&peer(1)).await, Reach::Standing(person_of(&him)));
}

#[tokio::test]
async fn an_administrator_has_a_computer_of_anybodys_here_knock_and_lets_none_in() {
    let home = home_with_ways(None);
    let me = home.alice().await;
    let him = home.bob_comes(&me).await;
    let expects = async |by: &Caller, account: &str, open: bool| {
        let args = raw(json!({ "account": account, "open": open }));
        call!(home, by, DoorExpect, DoorHandlers::expect, args)
    };
    let his = bob().identifier;
    let expected = answer(expects(&me, &his, true).await);
    assert_eq!(expected["expected"]["account"], json!(his));
    waits(home.greets_through(peer(1), &bob_and_device(), None).await);
    // She answers for it by nothing: it is no device of hers.
    let by_her = home.refuses_device(&me, &bob_and_device()).await;
    assert_eq!(why(by_her).1, "device_not_found");
    let off = answer(expects(&me, &his, false).await);
    assert_eq!(off, json!({ "called_off": { "account": his } }));
    // Whoever administers nothing has nobody knock but their own, and is told that
    // as of anything of the home's. Nobody does for an account it does not let in.
    let refused = why(expects(&him, &alice().identifier, true).await);
    let named = json!({ "account": alice().identifier });
    let another = call!(home, &him, DoorDeny, DoorHandlers::deny, raw(named));
    assert_eq!(refused, why(another));
    let nobody = why(expects(&me, &carol().identifier, true).await);
    assert_eq!(nobody.1, "person_not_found");
}

/// Whoever's computer an administrator has be expected reads that one did and when,
/// and no name. Nobody but they puts the end off, and it is done for them six times
/// a day at the most, but by whoever runs the home.
#[tokio::test]
async fn an_opened_door_is_read_of_and_is_kept_open_by_no_administrator() {
    let home = home_with_ways(None);
    let me = home.alice().await;
    let him = home.bob_comes(&me).await;
    let his = bob().identifier;
    let by_her = async || {
        let args = raw(json!({ "account": his, "open": true }));
        call!(home, &me, DoorExpect, DoorHandlers::expect, args)
    };
    let read = async || {
        let args = raw(json!({}));
        let waiting = call!(home, &him, PairingWaiting, PairingHandlers::waiting, args);
        answer(waiting)["waiting"]["expected"].clone()
    };
    let began = home.clock.now().0;
    for nth in 0..6 {
        let at = home.clock.now().0;
        let until = at + 10 * MINUTE_MS;
        answer(by_her().await);
        home.clock.advance_ms(MINUTE_MS);
        let again = answer(by_her().await);
        assert_eq!(again["expected"]["expires_at"], json!(until), "{nth}");
        let told = json!({ "at": at, "by": "administrator", "until": until });
        assert_eq!(read().await, told, "{nth}");
        home.clock.advance_ms(9 * MINUTE_MS);
        assert_eq!(read().await, Value::Null, "{nth}");
    }
    assert_eq!(why(by_her().await).1, "opened_often");
    // Whoever runs the home, and he himself, do all the same, each by their own
    // word. He reads the one that lasts longest.
    let knocks = home.sanctum.link().expect(Some(his.clone())).await;
    assert!(matches!(knocks, Ok(Knock::Expected { .. })));
    assert_eq!(read().await["by"], "server");
    home.clock.advance_ms(MINUTE_MS);
    let args = raw(json!({ "open": true }));
    let anew = call!(home, &him, PairingExpect, PairingHandlers::expect, args);
    let until = json!(home.clock.now().0 + 10 * MINUTE_MS);
    assert_eq!(answer(anew)["expected"]["expires_at"], until);
    assert_eq!(read().await["by"], "you");
    // A day after the first time, she may once more.
    let passed = home.clock.now().0 - began;
    home.clock.advance_ms(24 * HOUR_MS - passed);
    answer(by_her().await);
    assert_eq!(read().await["by"], "administrator");
}

/// Whoever runs the home has a computer knock by the name of whoever it is of, and
/// without one where there is one person. It lets nobody in either.
#[tokio::test]
async fn whoever_runs_the_home_has_a_computer_knock_by_a_persons_name() {
    let home = home_with_ways(None);
    home.directory.names(&alice().identifier, "alice");
    let me = home.alice().await;
    testing::reads_names(&home.sanctum).await;
    let link = home.sanctum.link();
    let _channel = opens(&link, "tc1").await;
    let until = home.clock.now().0 + 10 * MINUTE_MS;
    let expected = |whose: &str| Knock::Expected {
        whose: whose.to_owned(),
        link: Some(led("tc1")),
        page: Some(page("tc1")),
        until,
    };
    assert_eq!(link.expect(None).await, Ok(expected("alice")));
    waits(home.greets_through(peer(1), &alice(), None).await);

    // Of two it asks which, and one it does not know is none.
    home.bob_comes(&me).await;
    let his = bob().identifier;
    let here = Knock::Whose(vec!["alice".to_owned(), his.clone()]);
    for named in [None, Some("carol".to_owned())] {
        let Ok(Knock::Whose(mut whose)) = link.expect(named).await else {
            panic!("nobody is expected")
        };
        whose.sort();
        assert_eq!(Knock::Whose(whose), here);
    }
    assert_eq!(home.reach(&peer(2)).await, Reach::Refused);
    assert_eq!(link.expect(Some(his.clone())).await, Ok(expected(&his)));
    waits(home.greets_through(peer(2), &bob_and_device(), None).await);

    // A name that both have as their accounts were last read is nobody's: each is
    // told by their account, and by that one is meant.
    let hers = alice().identifier;
    home.directory.names(&his, "alice");
    testing::reads_names(&home.sanctum).await;
    for named in [None, Some("alice".to_owned())] {
        let Ok(Knock::Whose(mut whose)) = link.expect(named).await else {
            panic!("nobody is expected")
        };
        whose.sort();
        let mut both = vec![hers.clone(), his.clone()];
        both.sort();
        assert_eq!(whose, both);
    }
    assert_eq!(link.expect(Some(hers.clone())).await, Ok(expected(&hers)));
}

/// Before the tunnel moves, whoever is connected is told where to, and the home
/// says how many say that they have it and who has to hear it otherwise: also
/// whose connection looks open and has nobody at its other end. An installation
/// stays its device's.
#[tokio::test]
async fn devices_are_told_a_new_link_before_the_old_one_ends() {
    for has_address in [true, false] {
        let directory = Directory::holding(&[&alice(), &bob_and_device()]);
        let home = home_of_parts(None, directory, |parts| Parts {
            ways: Opened {
                browser: Address::parse(ORIGIN).filter(|_| has_address),
                network: None,
                app: Address::parse(DIRECTORY),
                ..Opened::default()
            },
            ..parts
        });
        let me = home.alice().await;
        home.bob_comes(&me).await;
        let link = home.sanctum.link();
        // There is no link yet that could lead anywhere.
        assert_eq!(link.moves("tcnew").await, Ok(None));
        let old = opens(&link, "tcold").await;
        let hers = home.lets_device_in(&alice()).await;
        // His computer was switched off a moment ago.
        let his = home.lets_device_in(&bob_and_device()).await;
        let another = home.adds_device(alice(), "alice-recovery");
        drop(home.waits(&another).await);
        let Caller::Person(device) = device_of(&hers) else {
            panic!("it is hers")
        };
        let devices = home.sanctum.devices();
        assert_eq!(devices.tunnel(&device, peer(1)).await, Ok(true));

        let ways = home.sanctum.ways();
        let mut changed = ways.changed();
        changed.borrow_and_update();
        let moved = Moved {
            told: 1,
            later: usize::from(has_address),
            by_hand: usize::from(!has_address),
        };
        // That they had the last one says nothing of this one, nor does it take
        // anything back where she says so by a slower channel. His says no more.
        let had = ways.told().await.unwrap().at;
        devices.has_ways(&device, had);
        devices.has_ways(&his.caller, had);
        let says = async {
            changed.changed().await.unwrap();
            devices.has_ways(&device, ways.told().await.unwrap().at);
            devices.has_ways(&device, had);
            devices.has_ways(&his.caller, had);
            // Nothing is to come but the end of the wait for his.
            tokio::time::pause();
            tokio::time::Instant::now()
        };
        let (told, began) = tokio::join!(link.moves("tcnew"), says);
        assert_eq!(told, Ok(Some(moved)));
        assert!(began.elapsed() > ANSWERS_WITHIN / 2);
        // Once his connection is over nobody waits for it, and she said it before.
        devices.closed(&his.caller).await.unwrap();
        let began = tokio::time::Instant::now();
        assert_eq!(link.moves("tcnew").await, Ok(Some(moved)));
        assert_eq!(began.elapsed(), Duration::ZERO);
        tokio::time::resume();
        let told = async || home.sanctum.ways().told().await.unwrap().link;
        assert_eq!(told().await, Some(led("tcnew")));
        // One that is none moves nothing.
        assert_eq!(link.moves("no address").await, Ok(None));
        // The service comes back at the new one, and nothing is news by that.
        drop(old);
        changed.borrow_and_update();
        let _new = opens(&link, "tcnew").await;
        assert_eq!(told().await, Some(led("tcnew")));
        assert!(!changed.has_changed().unwrap());
        let hers = Reach::Standing(person_of(&me));
        assert_eq!(home.reach(&peer(1)).await, hers);
        // Where it came back at the old one all the same, that is told again.
        let _old = opens(&link, "tcold").await;
        assert_eq!(told().await, Some(led("tcold")));
    }
}

/// Who has the new link is counted by what they say of that one alone. So it makes no
/// difference that one said so of another by a clock that ran a day ahead, or that it
/// has come again as new since: its app had taken this CYFR off its list.
#[tokio::test]
async fn who_has_the_new_link_is_counted_though_a_clock_was_put_right() {
    let home = home_with_ways(None);
    home.alice().await;
    let (link, ways) = (home.sanctum.link(), home.sanctum.ways());
    let devices = home.sanctum.devices();
    let before = home.lets_device_in(&alice()).await;
    home.clock.advance_ms(25 * HOUR_MS);
    let _channel = opens(&link, "tcold").await;
    let ahead = ways.told().await.unwrap();
    devices.has_ways(&before.caller, ahead.at);
    devices.closed(&before.caller).await.unwrap();

    home.clock.set_back_ms(25 * HOUR_MS);
    let Ok(Greeted::LetIn(back)) = home.says_hello(&alice(), ORIGIN, None).await else {
        panic!("it is let in")
    };
    let anew = ways.told().await.unwrap();
    assert!(anew.at < ahead.at);
    devices.has_ways(&back.caller, anew.at);
    let mut changed = ways.changed();
    changed.borrow_and_update();
    let says = async {
        changed.changed().await.unwrap();
        let newest = ways.told().await.unwrap();
        assert!(newest.is_news(&home_key(), Some(&anew), home.clock.now().0));
        for at in [newest.at, ahead.at, anew.at] {
            devices.has_ways(&back.caller, at);
        }
    };
    let (moved, ()) = tokio::join!(link.moves("tcnew"), says);
    let moved = moved.unwrap().unwrap();
    assert_eq!((moved.told, moved.later, moved.by_hand), (1, 0, 0));
}

/// Of two control channels that are open at once the newest leads. Where that one
/// closes first it is the other's link again, for whoever is handed one and for the
/// devices that were told.
#[tokio::test]
async fn devices_and_whoever_is_handed_a_link_have_the_same_one() {
    let home = home_with_ways(None);
    let me = home.alice().await;
    let link = home.sanctum.link();
    let told = async || home.sanctum.ways().told().await.unwrap().link;
    let handed = async || {
        let args = raw(json!({ "open": true }));
        let expected = call!(home, &me, PairingExpect, PairingHandlers::expect, args);
        answer(expected)["expected"]["links"]["app"].clone()
    };
    let mut changed = home.sanctum.ways().changed();
    let first = opens(&link, "tcfirst").await;
    let second = opens(&link, "tcsecond").await;
    assert_eq!(told().await, Some(led("tcsecond")));
    changed.borrow_and_update();
    drop(second);
    assert!(changed.has_changed().unwrap());
    assert_eq!(told().await, Some(led("tcfirst")));
    assert_eq!(handed().await, page("tcfirst"));
    // One that closes behind another, and the last one, change nothing.
    let second = opens(&link, "tcsecond").await;
    assert_eq!(told().await, Some(led("tcsecond")));
    changed.borrow_and_update();
    drop(first);
    drop(second);
    assert!(!changed.has_changed().unwrap());
    assert_eq!(told().await, Some(led("tcsecond")));
    assert_eq!(handed().await, page("tcsecond"));
}

/// Has `him` expect another computer of his.
async fn expects_his(home: &Home, him: &Caller) {
    let args = raw(json!({ "open": true }));
    answer(call!(
        home,
        him,
        PairingExpect,
        PairingHandlers::expect,
        args
    ));
}

/// One of his waits already, which its home has say hello again every ten minutes.
/// It is none that he expects, nor one of the six that an administrator has knock.
#[tokio::test]
async fn a_computer_that_waits_already_leaves_the_door_to_the_next_one() {
    let home = home_with_ways(None);
    let me = home.alice().await;
    let him = home.bob_comes(&me).await;
    expects_his(&home, &him).await;
    waits(home.greets_through(peer(1), &bob_and_device(), None).await);
    let args = json!({ "account": bob().identifier, "open": true });
    let by_her = call!(home, &me, DoorExpect, DoorHandlers::expect, raw(args));
    answer(by_her);
    for _ in 0..2 {
        waits(home.greets_through(peer(1), &bob_and_device(), None).await);
        assert_eq!(home.reach(&peer(2)).await, Reach::Joining);
    }
    // Nor is one that waits at an address, and comes by the link as well.
    let another = home.adds_device(bob(), "bob-recovery");
    drop(home.waits(&another).await);
    waits(home.greets_through(peer(2), &another, None).await);
    assert_eq!(home.reach(&peer(3)).await, Reach::Joining);
    let another = home.adds_device(another, "bob-recovery");
    waits(home.greets_through(peer(3), &another, None).await);
    assert_eq!(home.reach(&peer(4)).await, Reach::Refused);
    for byte in 1..=3 {
        assert_eq!(home.reach(&peer(byte)).await, Reach::Kept);
    }
}

/// Whoever opened the door for somebody closes what they opened and nothing else,
/// and is told nothing of what that person opened. The person closes it all.
#[tokio::test]
async fn each_who_opens_the_door_closes_their_own_and_its_person_all() {
    let home = home_with_ways(None);
    let me = home.alice().await;
    let him = home.bob_comes(&me).await;
    let by_her = async |open: bool| {
        let args = raw(json!({ "account": bob().identifier, "open": open }));
        let expected = call!(home, &me, DoorExpect, DoorHandlers::expect, args);
        answer(expected)["expected"]["expires_at"].clone()
    };
    let by_him = async |open: bool| {
        let args = raw(json!({ "open": open }));
        answer(call!(
            home,
            &him,
            PairingExpect,
            PairingHandlers::expect,
            args
        ));
    };
    by_him(true).await;
    home.clock.advance_ms(MINUTE_MS);
    // His ends in nine minutes, and she is told of ten of her own.
    let hers = json!(home.clock.now().0 + 10 * MINUTE_MS);
    assert_eq!(by_her(true).await, hers);
    by_her(false).await;
    assert_eq!(home.reach(&peer(1)).await, Reach::Joining);
    home.clock.advance_ms(9 * MINUTE_MS);
    assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
    by_her(true).await;
    by_him(true).await;
    by_him(false).await;
    assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
}

/// A device that was removed while its channel still goes lists no installation.
#[tokio::test]
async fn a_device_that_was_removed_lists_no_installation() {
    let home = home_with_ways(None);
    let me = home.alice().await;
    let let_in = home.lets_device_in(&alice()).await;
    let Caller::Person(device) = device_of(&let_in) else {
        panic!("it is hers")
    };
    home.removes_device(&me, &alice()).await;
    let refused = home.sanctum.devices().tunnel(&device, peer(1)).await;
    assert_eq!(refused.unwrap_err().reason.as_str(), "device_not_let_in");
    assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
}

/// A computer that was given a new key has the place it had, and needs nobody to
/// open a door for it: the one that is open is for another.
#[tokio::test]
async fn a_computer_that_comes_under_a_new_key_leaves_the_door_open_too() {
    let home = home_with_ways(None);
    let me = home.alice().await;
    let him = home.bob_comes(&me).await;
    expects_his(&home, &him).await;
    let here = home.greets_through(peer(1), &bob_and_device(), None).await;
    let Ok(Greeted::Waits(here)) = here else {
        panic!("it waits for him")
    };
    home.confirms(&here, &bob_and_device()).await.unwrap();
    let let_in = home.greets_through(peer(1), &bob_and_device(), None).await;
    assert!(matches!(let_in, Ok(Greeted::LetIn(_))));
    home.removes_device(&him, &bob_and_device()).await;
    let anew = home.adds_device(bob_and_device(), "bob-recovery");
    expects_his(&home, &him).await;
    for _ in 0..3 {
        waits(home.greets_through(peer(1), &anew, None).await);
        assert_eq!(home.reach(&peer(2)).await, Reach::Joining);
    }
}

/// Nobody is expected for longer than was said, though the clock was put back.
#[tokio::test]
async fn a_clock_that_is_put_back_keeps_no_door_open() {
    let home = home_with_ways(None);
    let me = home.alice().await;
    let him = home.bob_comes(&me).await;
    home.clock.advance_ms(72 * HOUR_MS);
    expects_his(&home, &him).await;
    assert_eq!(home.reach(&peer(1)).await, Reach::Joining);
    home.clock.set_back_ms(72 * HOUR_MS);
    assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
    not_let_in(home.greets_through(peer(1), &bob_and_device(), None).await);

    // Nor again once its ten minutes were over, which he alone has looked at.
    let read = async || {
        let args = raw(json!({}));
        let waiting = call!(home, &him, PairingWaiting, PairingHandlers::waiting, args);
        answer(waiting)["waiting"]["expected"].clone()
    };
    expects_his(&home, &him).await;
    assert!(read().await.is_object());
    home.clock.advance_ms(10 * MINUTE_MS);
    assert_eq!(read().await, Value::Null);
    home.clock.set_back_ms(MINUTE_MS);
    assert_eq!(read().await, Value::Null);
    assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
}

/// Nobody is heard any more for somebody whose account is closed.
#[tokio::test]
async fn nobody_knocks_for_somebody_whose_account_is_closed() {
    let home = home_with_ways(None);
    let me = home.alice().await;
    let him = home.bob_comes(&me).await;
    expects_his(&home, &him).await;
    home.directory.close(&bob().identifier);
    testing::follow_all(&home.sanctum).await;
    assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
}

/// Nobody is heard any more for somebody who was removed.
#[tokio::test]
async fn nobody_knocks_for_somebody_who_was_removed() {
    let home = home_with_ways(None);
    let me = home.alice().await;
    let him = home.bob_comes(&me).await;
    expects_his(&home, &him).await;
    assert_eq!(home.reach(&peer(1)).await, Reach::Joining);
    super::door::keeps_out(&home, &me, &bob()).await;
    assert_eq!(home.reach(&peer(1)).await, Reach::Refused);
    let args = json!({ "account": bob().identifier, "open": true });
    let by_her = call!(home, &me, DoorExpect, DoorHandlers::expect, raw(args));
    assert_eq!(why(by_her).1, "person_not_found");
    let here = vec![alice().identifier];
    let by_server = home.sanctum.link().expect(Some(bob().identifier)).await;
    assert_eq!(by_server, Ok(Knock::Whose(here)));
}

/// A computer that the home had told before it was restored takes what it says
/// afterwards, though it runs on a machine whose clock is behind.
#[tokio::test]
async fn ways_of_a_home_that_was_restored_by_a_slower_clock_are_news() {
    let home = home_with_ways(Some(Folder::new()));
    let set_back = home.clock.now().0;
    home.clock.advance_ms(HOUR_MS);
    home.alice().await;
    drop(opens(&home.sanctum.link(), "tcfirst").await);
    let had = home.sanctum.ways().told().await.unwrap();
    let folder = restore::closed(home).await;
    let id = restore::declared();
    restore::declare(&folder.0, id);
    restore::restores(&folder.0, id).await.unwrap();
    let home = home_with_ways(Some(folder));
    assert_eq!(home.clock.now().0, set_back);
    let told = async || home.sanctum.ways().told().await.unwrap();
    // The link that the snapshot has is none of this home's until its service
    // says so.
    let anew = told().await;
    assert_eq!(anew.link, None);
    assert!(anew.is_news(&home_key(), Some(&had), had.at));
    drop(opens(&home.sanctum.link(), "tcsecond").await);
    let linked = told().await;
    assert_eq!(linked.link, Some(led("tcsecond")));
    assert!(linked.is_news(&home_key(), Some(&anew), had.at));
}

/// What was told by a clock that was days ahead is taken by no device, and is told
/// anew once that was put right.
#[tokio::test]
async fn ways_that_no_device_takes_are_told_anew() {
    let home = home_with_ways(None);
    let told = async || home.sanctum.ways().told().await.unwrap();
    home.clock.advance_ms(72 * HOUR_MS);
    drop(opens(&home.sanctum.link(), "tc1").await);
    let ahead = told().await;
    home.clock.set_back_ms(72 * HOUR_MS);
    let now = home.clock.now().0;
    assert!(!ahead.is_news(&home_key(), None, now));
    let mut changed = home.sanctum.ways().changed();
    changed.borrow_and_update();
    let anew = told().await;
    assert!(anew.is_news(&home_key(), None, now));
    assert_eq!(anew.link, ahead.link);
    assert!(changed.has_changed().unwrap());
    assert_eq!(told().await, anew);
}
