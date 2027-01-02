// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What comes in by the tunnel's listener (`contracts/vectors/link.json`): the
//! link service's control channel, and what it passes on for each
//! installation, as far as that installation reaches.

use std::sync::LazyLock;

use prima::device::came::READS;
use prima::device::whose::{Answer, NotIts, Question};
use prima::device::wire::{Admission, Close};
use prima::identity::grammar::Home;
use prima::link::{CONTROL_HOST, FromEndpoint, FromService, Path, PeerKey, PlainLink};
use prima::secret::Secret;
use prima::testkit::{text, vectors};
use prima::{AdmissionEntry, Ingress};
use sanctum::ops::{SessionHandlers, SessionList};
use sanctum::testing::{FakeCustody, alice, bob, carol, is_shown, nonce};
use sanctum::{Greeted, RawCall, Reach};
use serde_json::json;

use ::emissary::routes::{Admission as Reaches, ROUTES};

use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};

use crate::support::{Ask, Heard, House, Kernel, LINK_SECRET, LINKED, Reply, peer};

static AT_LINK: LazyLock<String> = LazyLock::new(sanctum::testing::linked);

fn refused(class: &str, reason: &str) -> (String, String) {
    (class.to_owned(), reason.to_owned())
}

/// What the link service asks to open its control channel with.
fn control() -> Ask {
    Kernel::asks_at("/link/control")
        .host(CONTROL_HOST)
        .header("x-cyfr-link-secret", LINK_SECRET)
        .header("sec-websocket-protocol", "cyfr-link-control/v1")
}

/// What the home says next over the control channel.
async fn answers(channel: &mut Kernel) -> FromEndpoint {
    let said = channel.hears().await;
    FromEndpoint::read(&said.to_string()).unwrap_or_else(|| panic!("{said}"))
}

async fn closes(channel: &mut Kernel) -> Option<u16> {
    loop {
        match channel.next().await {
            Heard::Said(ping) if ping["t"] == "ping" => {}
            Heard::Said(said) => panic!("{said}"),
            Heard::Closed(code) => return code,
        }
    }
}

impl House {
    /// Sets the home up as Alice, whose device comes through the link by `peer`, and
    /// answers the cookie of a session of hers there.
    async fn set_up_through(&self, peer: PeerKey) -> String {
        let token = self.sanctum.mint_setup_token().await.unwrap();
        let devices = self.sanctum.devices().through(peer);
        let hello = alice().device_hello("Laptop", Some(Admission::Setup(token)));
        let asking = devices.hello(&AT_LINK, Ingress::Tunnel, hello).unwrap();
        let answer = alice().device_answers(asking.request(), Some(peer));
        let Ok(Greeted::Waits(waits)) = devices.answer(asking, &answer).await else {
            panic!("she signs there")
        };
        let asked = devices.asked(&waits, [7; 32]).await.unwrap();
        let signed = alice().passkey_answers(&asked);
        drop(devices.confirmed(&waits, &signed).await.unwrap());

        let at = |ask: Ask| self.linked(peer, ask.header("origin", &AT_LINK));
        let asked = at(Ask::post("/auth/sign-in", &json!({}))).await;
        assert_eq!(asked.status, 200, "{asked:?}");
        let asked = asked.json()["request"].as_str().unwrap().to_owned();
        let signed = json!({ "signed": alice().passkey_signs(&asked) });
        let opened = at(Ask::post("/auth/sign-in", &signed)).await;
        assert_eq!(opened.status, 200, "{opened:?}");
        let cookie = opened.header("set-cookie").unwrap();
        cookie.split(';').next().unwrap().to_owned()
    }
}

#[tokio::test]
async fn the_link_service_opens_its_channel_by_the_links_secret_and_as_no_peer() {
    let house = House::new();
    let named = vectors("link").section("control");
    let route = ROUTES
        .iter()
        .find(|route| route.path == text(&named["path"]));
    let route = route.expect("the control channel is a route");
    assert_eq!(route.listener(), Some(Ingress::Tunnel));
    assert_eq!(route.admission, Reaches::Entry(AdmissionEntry::LinkAdmit));
    let opened = Kernel::opens(&house, Ingress::Tunnel, control())
        .await
        .unwrap();
    assert_eq!(opened.protocol.as_deref(), Some(text(&named["protocol"])));
    // It is told how many connections there are for all it passes on.
    let says = |house: &House| {
        let mut stream = house.connects(Ingress::Tunnel);
        async move {
            let head = format!("{}\r\n", control().head());
            stream.write_all(head.as_bytes()).await.unwrap();
            let mut answer = Vec::new();
            while !answer.ends_with(b"\r\n\r\n") {
                answer.push(stream.read_u8().await.unwrap());
            }
            let answer = Reply::read(&answer);
            let named = text(&vectors("link").section("control")["connections_header"]).to_owned();
            answer.header(&named).map(str::to_owned)
        }
    };
    assert_eq!(says(&house).await.as_deref(), Some("512"));
    let few = House::taking(8, FakeCustody::default(), Vec::new());
    assert_eq!(says(&few).await.as_deref(), Some("8"));

    let key = peer(1).to_string();
    for ask in [
        Kernel::asks_at("/link/control")
            .host(CONTROL_HOST)
            .header("sec-websocket-protocol", "cyfr-link-control/v1"),
        control().header("x-cyfr-link-secret", LINK_SECRET),
        control().header("x-cyfr-link-peer", &key),
        Kernel::asks_at("/link/control")
            .host(CONTROL_HOST)
            .header("x-cyfr-link-secret", &LINK_SECRET.replace('0', "1"))
            .header("sec-websocket-protocol", "cyfr-link-control/v1"),
        Kernel::asks_at("/link/control")
            .host(CONTROL_HOST)
            .header("x-cyfr-link-secret", LINK_SECRET),
        Kernel::asks_at("/link/control")
            .host(CONTROL_HOST)
            .header("x-cyfr-link-secret", LINK_SECRET)
            .header("sec-websocket-protocol", "cyfr-link-control/v2"),
    ] {
        let reply = Kernel::opens(&house, Ingress::Tunnel, ask)
            .await
            .err()
            .unwrap();
        assert_eq!(reply.status, 403);
        assert_eq!(reply.why(), refused("forbidden", "link_refused"));
    }
    // It is there on no other listener, whatever is carried.
    let elsewhere = control().host("localhost:4000");
    let elsewhere = Kernel::opens(&house, Ingress::Loopback, elsewhere).await;
    assert_eq!(elsewhere.err().unwrap().status, 404);
}

#[tokio::test]
async fn the_control_channel_says_who_is_let_in_and_who_is_to_be_dropped() {
    let house = House::new();
    let link = house.sanctum.link();
    let messages = vectors("link").cases("messages");
    let said = |kind: &str| {
        let of_kind = |case: &&serde_json::Value| case["message"]["type"] == kind;
        messages.iter().find(of_kind).unwrap()["message"].to_string()
    };
    let mut channel = Kernel::opens(&house, Ingress::Tunnel, control())
        .await
        .unwrap();
    assert_eq!(link.link(), None);
    house.sanctum.mint_setup_token().await.unwrap();
    channel.says_text(&said("link")).await;
    let Some(FromService::Link { port, address }) = FromService::read(&said("link")) else {
        panic!("a link")
    };
    // Nobody is set up, and the home has a token to be set up by: whoever
    // comes may come to set it up.
    channel.says_text(&said("admit")).await;
    let Some(FromService::Admit(key)) = FromService::read(&said("admit")) else {
        panic!("an admit")
    };
    assert_eq!(
        answers(&mut channel).await,
        FromEndpoint::Answer { key, admit: true }
    );
    // The home writes its link of where the tunnel is, with its own key.
    let linked = PlainLink::of(port, &address, sanctum::testing::home_key());
    assert_eq!(link.link(), linked);

    // Once someone is, a key the home does not list is refused, and one
    // the service reports is dropped.
    house.set_up_through(peer(9)).await;
    channel.says_text(&said("admit")).await;
    assert_eq!(
        answers(&mut channel).await,
        FromEndpoint::Answer { key, admit: false }
    );
    channel.says_text(&said("peers")).await;
    let Some(FromService::Peers(peers)) = FromService::read(&said("peers")) else {
        panic!("a report")
    };
    let mut dropped = Vec::new();
    for _ in &peers {
        let FromEndpoint::Drop(key) = answers(&mut channel).await else {
            panic!("a key to drop")
        };
        dropped.push(key);
    }
    dropped.sort_unstable();
    let reported: Vec<_> = peers.iter().map(|(key, _)| *key).collect();
    assert_eq!(dropped, reported);
    assert!(peers.iter().any(|(_, path)| *path == Path::Away));
    channel.hears_nothing().await;

    // A second link is no message of an open channel, and nothing is one
    // before the first.
    channel.says_text(&said("link")).await;
    assert_eq!(closes(&mut channel).await, Some(1008));
    assert_eq!(link.link(), None);
    for first in [
        said("admit"),
        said("peers"),
        said("answer"),
        "{}".to_owned(),
    ] {
        let mut channel = Kernel::opens(&house, Ingress::Tunnel, control())
            .await
            .unwrap();
        channel.says_text(&first).await;
        assert_eq!(closes(&mut channel).await, Some(1008), "{first}");
    }
}

#[tokio::test]
async fn what_the_link_passes_on_is_its_peers_and_reaches_as_far_as_that_peer_does() {
    let house = House::new();
    let key = peer(1).to_string();
    // A home nobody is set up in, and that has nothing to be set up by,
    // lets no peer reach anything.
    let closed = house.linked(peer(1), Ask::get("/setup")).await;
    assert_eq!(closed.why(), refused("forbidden", "link_refused"));
    house.sanctum.mint_setup_token().await.unwrap();
    // What names no peer, or two, is nobody's.
    for ask in [
        Ask::get("/setup").host(&LINKED),
        Ask::get("/setup")
            .through(peer(1))
            .header("x-cyfr-link-peer", &key),
        Ask::get("/setup")
            .host(&LINKED)
            .header("x-cyfr-link-peer", "nodekey:1"),
        Ask::get("/no/such/page").host(&LINKED),
    ] {
        let unnamed = house.asks(Ingress::Tunnel, ask).await;
        assert_eq!(unnamed.status, 400);
        assert_eq!(
            unnamed.why(),
            refused("invalid_argument", "link_peer_unnamed")
        );
    }

    // Nobody is set up: any peer's device may come to set the home up, and reaches
    // nothing else. What there is not is refused as what there is.
    let page = house.linked(peer(1), Ask::get("/login")).await;
    assert_eq!(page.status, 200);
    let hello = Kernel::asks_at("/device/websocket").through(peer(1));
    assert!(Kernel::opens(&house, Ingress::Tunnel, hello).await.is_ok());
    let sync = Kernel::asks().through(peer(1));
    for ask in [
        Ask::get("/").through(peer(1)),
        Ask::get("/setup").through(peer(1)),
        Ask::get("/_k/404fabe7b6d099cf.js").through(peer(1)),
        Ask::post("/auth/setup", &json!({})).through(peer(1)),
        Ask::post("/api/v2/call/thread.stop", &json!({})).through(peer(1)),
        Ask::post("/auth/sign-in", &json!({})).through(peer(1)),
        Ask::get("/api/health").through(peer(1)),
        Ask::get("/no/such/page").through(peer(1)),
        Ask::verb("DELETE", "/setup").through(peer(1)),
        sync.clone(),
    ] {
        let kept_out = house.asks(Ingress::Tunnel, ask).await;
        assert_eq!(kept_out.status, 403);
        assert_eq!(kept_out.why(), refused("forbidden", "link_refused"));
    }

    // Whoever sets the home up through a peer has it listed as theirs, and
    // reaches all of the home by it. Every other peer reaches nothing.
    let cookie = house.set_up_through(peer(1)).await;
    let at = |ask: Ask| ask.header("origin", &AT_LINK).header("cookie", &cookie);
    let stopped = Ask::post(
        "/api/v2/call/thread.stop",
        &json!({ "thread": crate::support::THREAD }),
    );
    assert_eq!(house.linked(peer(1), at(stopped.clone())).await.status, 200);
    assert_eq!(
        house
            .linked(peer(1), Ask::get("/no/such/page"))
            .await
            .status,
        404
    );
    let opened = Kernel::opens(&house, Ingress::Tunnel, at(sync.clone())).await;
    let mut kernel = opened.unwrap();
    kernel.says(&json!({ "t": "hello", "v": 1 })).await;
    assert_eq!(kernel.hears().await["t"], "ready");
    for ask in [
        Ask::get("/setup"),
        Ask::get("/login"),
        stopped,
        Ask::get("/nothing"),
    ] {
        let kept_out = house.linked(peer(2), at(ask)).await;
        assert_eq!(kept_out.why(), refused("forbidden", "link_refused"));
    }

    // While an invitation is open a stranger may learn where accounts live
    // and say a device's hello, and asks only so often.
    house.invites_as(&cookie).await;
    assert_eq!(house.linked(peer(2), Ask::get("/login")).await, page);
    let hello = Kernel::asks_at("/device/websocket").through(peer(2));
    assert!(Kernel::opens(&house, Ingress::Tunnel, hello).await.is_ok());
    for ask in [
        Ask::get("/"),
        Ask::get("/invite"),
        Ask::post("/auth/invite", &json!({})),
    ] {
        let kept_out = house.linked(peer(2), ask).await;
        assert_eq!(kept_out.why(), refused("forbidden", "link_refused"));
    }
    for _ in 0..25 {
        house.linked(peer(2), Ask::get("/login")).await;
    }
    let often = house.linked(peer(2), Ask::get("/login")).await;
    assert_eq!(often.status, 429);
    assert_eq!(often.why(), refused("rate_limited", "asking_too_often"));
    // Nobody who stands is counted with them.
    assert_eq!(house.linked(peer(1), Ask::get("/login")).await.status, 200);
}

/// Whoever may say a device's hello is shown first which home this is, by the
/// tunnel key that they came by and nobody else's. Whoever may not is shown
/// nothing.
#[tokio::test]
async fn a_stranger_who_may_say_hello_is_shown_which_home_it_is() {
    let house = House::new();
    let same = nonce();
    let asks = |by: PeerKey| {
        let home = Home::parse(&AT_LINK).unwrap();
        Question::new(home, Some(by), same, READS).unwrap()
    };
    let shown = async |by: PeerKey, asked: &Question| {
        let reply = house.linked(by, Ask::get(&asked.target())).await;
        let answer = (reply.status == 200).then(|| {
            let said = prima::json::read(&reply.body).unwrap();
            Answer::read(&said).unwrap()
        });
        answer.ok_or_else(|| reply.why())
    };
    let none = refused("forbidden", "link_refused");
    assert_eq!(
        shown(peer(1), &asks(peer(1))).await.err(),
        Some(none.clone())
    );
    house.sanctum.mint_setup_token().await.unwrap();
    let cookie = house.set_up_through(peer(1)).await;
    assert_eq!(shown(peer(2), &asks(peer(2))).await.err(), Some(none));
    house.invites_as(&cookie).await;
    let question = asks(peer(2));
    let answer = shown(peer(2), &question).await.unwrap();
    let now = house.clock.now().0;
    assert_eq!(is_shown(&answer, &question, now), Ok(()));
    let by_another = is_shown(&answer, &asks(peer(3)), now);
    assert_eq!(by_another, Err(NotIts::AnotherQuestion));
}

#[tokio::test]
async fn what_a_peer_holds_ends_once_the_home_lists_it_no_more() {
    let house = House::new();
    house.sanctum.mint_setup_token().await.unwrap();
    // Two installations come while nobody is set up, each with a device's
    // channel open.
    let channel = |by: PeerKey| Kernel::asks_at("/device/websocket").through(by);
    let mut stays = Kernel::opens(&house, Ingress::Tunnel, channel(peer(1)))
        .await
        .unwrap();
    let mut goes = Kernel::opens(&house, Ingress::Tunnel, channel(peer(2)))
        .await
        .unwrap();
    let mut control = Kernel::opens(&house, Ingress::Tunnel, control())
        .await
        .unwrap();
    control
        .says(&json!({ "type": "link", "port": 4000, "address": "tc1" }))
        .await;
    goes.hears_nothing().await;

    // The home is set up through one: the other's channel closes at once,
    // and the link service is told to drop it.
    house.set_up_through(peer(1)).await;
    assert_eq!(closes(&mut goes).await, Some(Close::TryAgain.code()));
    assert_eq!(answers(&mut control).await, FromEndpoint::Drop(peer(2)));
    stays.hears_nothing().await;
    control.hears_nothing().await;
}

#[tokio::test]
async fn each_installation_is_counted_by_itself_and_none_with_whoever_is_at_home() {
    let house = House::new();
    let cookie = house.alice().await;
    house.invites(&cookie).await;
    // A stranger's installation asks as often as anyone may in a minute.
    let asks = |by: PeerKey| house.linked(by, Ask::get("/login"));
    for _ in 0..30 {
        assert_eq!(asks(peer(1)).await.status, 200);
    }
    let often = asks(peer(1)).await;
    assert_eq!(often.status, 429);
    assert_eq!(often.why(), refused("rate_limited", "asking_too_often"));
    // Nobody else is kept waiting by it: another installation, and whoever
    // is at the home's own listener.
    assert_eq!(asks(peer(2)).await.status, 200);
    let at_home = house.page(Ask::post("/auth/sign-in", &json!({}))).await;
    assert_eq!(at_home.status, 200);
}

/// An installation says how far whoever comes by it reaches, and nothing of who they are.
/// Somebody else who signs in at a browser there is who they are by their own session: it
/// stays its person's, neither is shown anything of the other's, and it goes as her
/// device does, whoever is signed in.
#[tokio::test]
async fn whoever_signs_in_at_a_browser_over_anothers_installation_has_nothing_of_theirs() {
    let house = House::new();
    let hers = house.set_up_through(peer(1)).await;
    let link = house.sanctum.link();
    let stands = link.reach(&peer(1)).await.unwrap();
    assert!(matches!(stands, Reach::Standing(_)));
    let code = house.invites_as(&hers).await;
    let at = |ask: Ask| house.linked(peer(1), ask.header("origin", &AT_LINK));
    let asked = at(Ask::post("/auth/invite", &json!({}))).await;
    let asked = asked.json()["request"].as_str().unwrap().to_owned();
    let signed = json!({ "signed": bob().passkey_signs(&asked), "code": code });
    let opened = at(Ask::post("/auth/invite", &signed)).await;
    assert_eq!(opened.status, 200);
    let his = opened.header("set-cookie").unwrap();
    let his = his.split(';').next().unwrap().to_owned();
    assert_eq!(link.reach(&peer(1)).await.unwrap(), stands);

    // Each is listed where they are signed in themselves, with the devices of their own.
    let lists = async |cookie: &str| {
        let token = Secret::new(cookie.split_once('=').unwrap().1.to_owned());
        let people = house.sanctum.people();
        let caller = people.session(&token, &AT_LINK, Ingress::Tunnel).await;
        let caller = caller.unwrap().into();
        let (gate, home) = (house.sanctum.gate(), house.sanctum.clone());
        let args = serde_json::value::to_raw_value(&json!({})).unwrap();
        let said = gate.answer::<SessionList>(
            &caller,
            RawCall::new(args.into()),
            move |call| Box::pin(async move { SessionHandlers::list(&*home, call).await }),
            sanctum::unrepeatable,
        );
        let said = said.await.unwrap().answer;
        let said: serde_json::Value = serde_json::from_str(said.get()).unwrap();
        let many = |of: &str| said["listed"][of].as_array().unwrap().len();
        (many("sessions"), many("devices"))
    };
    assert_eq!((lists(&hers).await, lists(&his).await), ((1, 1), (1, 0)));

    // It is hers to end, and nothing that he has keeps it.
    let Reach::Standing(person) = stands else {
        unreachable!("it stands")
    };
    let sanctum = house.sanctum.clone();
    let departs = move |tx: &arca::WriteTx<'_>| sanctum::testing::departs(&sanctum, tx, person);
    let store = house.sanctum.store();
    store.write(arca::Lane::Control, departs).await.unwrap();
    let gone = at(Ask::get("/").header("cookie", &his)).await;
    assert_eq!(gone.why(), refused("forbidden", "link_refused"));
}

#[tokio::test]
async fn an_invitation_that_is_used_up_ends_what_a_stranger_held_by_it() {
    let house = House::new();
    let cookie = house.alice().await;
    let code = house.invites(&cookie).await;
    let mut control = Kernel::opens(&house, Ingress::Tunnel, control())
        .await
        .unwrap();
    control
        .says(&json!({ "type": "link", "port": 4000, "address": "tc1" }))
        .await;
    // A stranger's device has its channel open, and has said nothing yet.
    let channel = Kernel::asks_at("/device/websocket").through(peer(2));
    let mut joining = Kernel::opens(&house, Ingress::Tunnel, channel)
        .await
        .unwrap();
    joining.hears_nothing().await;
    control.hears_nothing().await;

    // Someone else comes in by the invitation, in a browser at home: the
    // home is open to nobody new, the channel closes at once, and the link
    // service is told to drop the installation.
    house.joins_by(&code, &carol()).await;
    assert_eq!(closes(&mut joining).await, Some(Close::TryAgain.code()));
    assert_eq!(answers(&mut control).await, FromEndpoint::Drop(peer(2)));
}

#[tokio::test]
async fn a_peer_is_let_go_whatever_else_its_channels_carry_meanwhile() {
    for _ in 0..2 {
        let house = House::new();
        let cookie = house.alice().await;
        let code = house.invites(&cookie).await;
        let mut control = Kernel::opens(&house, Ingress::Tunnel, control())
            .await
            .unwrap();
        control
            .says(&json!({ "type": "link", "port": 4000, "address": "tc1" }))
            .await;
        let channel = Kernel::asks_at("/device/websocket").through(peer(2));
        let mut joining = Kernel::opens(&house, Ingress::Tunnel, channel)
            .await
            .unwrap();
        joining.hears_nothing().await;

        // While the invitation is used up, the device's channel and the
        // link service's keep saying things of their own.
        let key = peer(2).to_string();
        let report = json!({ "type": "peers", "keys": [key], "paths": ["direct"] });
        let chatter = async {
            let mut dropped = false;
            for _ in 0..200 {
                joining.writes(0x89, b"there?").await;
                control.says(&report).await;
                tokio::task::yield_now().await;
            }
            // What the home said meanwhile is read to the end of each.
            let closed = loop {
                match joining.next().await {
                    Heard::Said(_) => {}
                    Heard::Closed(code) => break code,
                }
            };
            while !dropped {
                dropped = answers(&mut control).await == FromEndpoint::Drop(peer(2));
            }
            closed
        };
        let comes = carol();
        let (_, closed) = tokio::join!(house.joins_by(&code, &comes), chatter);
        assert_eq!(closed, Some(Close::TryAgain.code()));
    }
}
