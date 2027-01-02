// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A device's own channel (`contracts/vectors/device.json`): how one is let
//! in, what it asks as its person, how it unlocks the browser beside it,
//! and how its channel ends.

use std::sync::LazyLock;

use prima::device::Id;
use prima::device::came::READS;
use prima::device::cert::Certificate;
use prima::device::proof::Challenge;
use prima::device::whose::{Answer, Question};
use prima::device::wire::{Admission, Close, FromDevice, FromHome, Intent, Ways, retry_after_s};
use prima::digest::Digest;
use prima::identity::grammar::Home as Address;
use prima::identity::sign_in::{Purpose, Request};
use prima::json::{self, Members};
use prima::link::PeerKey;
use prima::secret::Secret;
use prima::testkit::{integer, text, vectors};
use prima::{Class, Ingress, OpName};
use sanctum::testing::{Account, alice, bob, carol, is_shown, nonce};
use sanctum::{ANSWERS_WITHIN, Moved};
use serde_json::{Value, json};

use crate::support::{
    ACCOUNTS, Ask, Heard, House, Kernel, ORIGIN, Reply, THREAD, WITHIN, of_asset, peer, piece,
};

/// A device at the other end of its channel.
struct Device {
    socket: Kernel,
    account: Account,
    /// The home's address where its channel reached it.
    home: &'static str,
    /// The installation it came through the link by.
    peer: Option<PeerKey>,
    /// How the home is reached, as it was told since it stands.
    ways: Vec<Ways>,
}

/// The home's address as the proxy in front of it serves it.
const BEHIND: &str = "https://proxied.example";

/// The home's address through the link.
static AT_LINK: LazyLock<String> = LazyLock::new(sanctum::testing::linked);

/// What a device says it can do, which asks nothing.
fn capabilities() -> Value {
    json!({ "protocol": "cyfr-device/v1", "type": "capabilities", "capabilities": [] })
}

/// What the home calls the device of `account`.
fn client_of(account: &Account) -> Id {
    Id::parse(&format!("pcl_{}", account.device_kid().hex())).unwrap()
}

fn document(value: &Value) -> json::Value {
    json::read(value.to_string().as_bytes()).unwrap()
}

fn plain(value: &json::Value) -> Value {
    serde_json::from_str(&json::write(value)).unwrap()
}

fn intent(id: &str, operation: &str, args: Value) -> FromDevice {
    let args: Members = document(&args).as_object().unwrap().clone();
    FromDevice::Intent(Box::new(Intent {
        id: Id::parse(id).unwrap(),
        operation: OpName::parse(operation).unwrap(),
        args,
        confirmation: None,
    }))
}

impl Device {
    async fn opens(house: &House, account: Account) -> Self {
        let ask = Kernel::asks_at("/device/websocket");
        let socket = Kernel::opens(house, Ingress::Loopback, ask).await;
        let socket = socket.unwrap_or_else(|why| panic!("{why:?}"));
        Self {
            socket,
            account,
            home: ORIGIN,
            peer: None,
            ways: Vec::new(),
        }
    }

    /// The same behind the proxy in front of the home, which says the
    /// scheme it serves the home under.
    async fn opens_behind(house: &House, account: Account, scheme: &str) -> Self {
        let ask = Kernel::asks_at("/device/websocket").host("proxied.example");
        let ask = ask.header("x-forwarded-proto", scheme);
        let socket = Kernel::opens(house, Ingress::Proxy, ask).await;
        let socket = socket.unwrap_or_else(|why| panic!("{why:?}"));
        Self {
            socket,
            account,
            home: BEHIND,
            peer: None,
            ways: Vec::new(),
        }
    }

    /// The same through the link, by the installation `by`.
    async fn opens_through(house: &House, account: Account, by: PeerKey) -> Self {
        let ask = Kernel::asks_at("/device/websocket").through(by);
        let socket = Kernel::opens(house, Ingress::Tunnel, ask).await;
        let socket = socket.unwrap_or_else(|why| panic!("{why:?}"));
        Self {
            socket,
            account,
            home: &AT_LINK,
            peer: Some(by),
            ways: Vec::new(),
        }
    }

    async fn says(&mut self, message: FromDevice) {
        let reveal = |code: &Secret<String>| code.expose_secret().clone();
        let written = json::write(&message.to_json(&reveal));
        self.socket.says_text(&written).await;
    }

    /// The next that the home says to it, but for how the home is reached, which
    /// it is told whenever that changes.
    async fn hears(&mut self) -> FromHome {
        loop {
            match self.hears_any().await {
                FromHome::Ways(ways) => self.ways.push(ways),
                said => return said,
            }
        }
    }

    async fn hears_any(&mut self) -> FromHome {
        let said = self.socket.hears().await;
        // What it says may hold a certificate, and is not written out.
        let said = FromHome::read(&document(&said));
        said.unwrap_or_else(|why| panic!("{why:?}"))
    }

    /// When the home last changed, as it tells of its link at `address`.
    async fn is_told(&mut self, address: &str) -> u64 {
        loop {
            if let FromHome::Ways(ways) = self.hears_any().await
                && let Some(link) = &ways.link
                && link.as_str().contains(&format!("/{address}/"))
            {
                return ways.at;
            }
        }
    }

    /// The code the home closes its channel with.
    async fn closes(&mut self) -> u16 {
        loop {
            match self.socket.next().await {
                Heard::Said(ping) if ping["t"] == "ping" => {}
                Heard::Closed(Some(code)) => return code,
                other => panic!("{other:?}"),
            }
        }
    }

    /// Says hello with what it brings, and signs what it is asked to.
    async fn signs_in(&mut self, admission: Option<Admission>) {
        let hello = self.account.device_hello("Laptop", admission);
        self.says(FromDevice::Hello(Box::new(hello))).await;
        let FromHome::SignInRequest(request) = self.hears().await else {
            panic!("it is asked to sign in")
        };
        assert_eq!(request.audience.as_str(), self.home);
        let answer = self.account.device_answers(&request, self.peer);
        self.says(FromDevice::SignInAnswer(Box::new(answer))).await;
    }

    /// The same, and its person signs there that it is let in, with what it brings.
    async fn comes_in(&mut self, admission: Option<Admission>) {
        self.signs_in(admission).await;
        self.waits().await;
        self.confirmed().await;
    }

    /// What it is told that it waits for.
    async fn waits(&mut self) -> String {
        match self.hears().await {
            FromHome::Waits(said) => said,
            _ => panic!("it is told that it waits"),
        }
    }

    /// What its person is to sign, that it is let in.
    async fn asks_to_be_let_in(&mut self) -> Request {
        let attempt = [7; 32];
        self.says(FromDevice::LetIn { attempt }).await;
        let FromHome::LetInRequest(request) = self.hears().await else {
            panic!("it is told what they sign")
        };
        assert!(matches!(&request.purpose, Purpose::LetIn { attempt: of, .. } if *of == attempt));
        *request
    }

    /// Its person signs that, with their passkey.
    async fn confirmed(&mut self) {
        let asked = self.asks_to_be_let_in().await;
        let answer = Box::new(self.account.passkey_answers(&asked));
        self.says(FromDevice::LetInAnswer(answer)).await;
    }

    /// The certificate it is let in with.
    async fn admitted(&mut self) -> (Id, Certificate) {
        match self.hears().await {
            FromHome::Admitted {
                client_id,
                certificate,
                standing,
                home_key,
            } => {
                assert_eq!(home_key, sanctum::testing::home_key());
                assert_eq!(standing.client_id, client_id);
                assert_eq!(standing.expires_at, certificate.terms().expires_at);
                (client_id, *certificate)
            }
            _ => panic!("it is let in with a certificate"),
        }
    }

    /// Connects under `certificate`, and proves its key.
    async fn connects(&mut self, client_id: &Id, certificate: &Certificate) -> FromHome {
        self.says(FromDevice::Connect {
            client_id: client_id.clone(),
            certificate: Box::new(certificate.clone()),
            reads: READS,
        })
        .await;
        self.proves().await;
        self.hears().await
    }

    async fn proves(&mut self) {
        let FromHome::Challenge(challenge) = self.hears().await else {
            panic!("it is asked to prove its key")
        };
        let proof = self.account.device_proves(&challenge);
        self.says(FromDevice::Proof(Box::new(proof))).await;
    }

    /// Asks for one call, and waits for no answer.
    async fn asks(&mut self, id: &str, operation: &str, args: Value) {
        self.says(intent(id, operation, args)).await;
    }

    /// Makes one call, and answers what it came to.
    async fn calls(&mut self, id: &str, operation: &str, args: Value) -> Result<Value, Value> {
        self.asks(id, operation, args).await;
        match self.hears().await {
            FromHome::Answer { id: of, outcome } => {
                assert_eq!(of.as_str(), id);
                let error = |error| plain(&json::Value::Object(error));
                outcome.map(|result| plain(&result)).map_err(error)
            }
            _ => panic!("it is answered"),
        }
    }

    /// The ticket that unlocks the browser beside it.
    async fn ticket(&mut self) -> String {
        let begun = self.calls("int_1", "session.unlock", json!({})).await;
        let begun = begun.unwrap();
        let challenge = Challenge::read(&document(&begun["challenge"])).unwrap();
        let proof = self.account.device_proves(&challenge);
        let proof = json!({ "proof": plain(&proof.to_json()) });
        let ticketed = self.calls("int_2", "session.unlock", proof).await;
        let ticketed = ticketed.unwrap();
        ticketed["ticketed"]["ticket"].as_str().unwrap().to_owned()
    }
}

/// Where a device's browser is unlocked, as every device's shell reads it
/// (`contracts/vectors/device_unlock.json`).
fn unlock_at() -> &'static Value {
    &vectors("device_unlock").section("exchange")["http"]["unlock_complete"]
}

/// What a device's browser posts to be unlocked.
fn completes(ticket: &str) -> Ask {
    Ask::verb("POST", text(&unlock_at()["post"]))
        .header("content-type", "application/x-www-form-urlencoded")
        .body(format!("ticket={ticket}"))
}

impl House {
    /// Whether `cookie` is somebody's here.
    async fn lets(&self, cookie: &str) -> bool {
        let args = json!({ "thread": THREAD });
        self.calls(cookie, "thread.stop", &args).await.status == 200
    }

    /// Waits until `cookie` is nobody's here: whoever it was of is told
    /// that they are not signed in, and nothing else.
    async fn locks(&self, cookie: &str) {
        let locked = async {
            let args = json!({ "thread": THREAD });
            while self.calls(cookie, "thread.stop", &args).await.status != 401 {
                tokio::time::sleep(std::time::Duration::from_millis(100)).await;
            }
        };
        tokio::time::timeout(WITHIN, locked)
            .await
            .expect("it is locked");
    }
}

#[tokio::test]
async fn a_first_device_sets_the_home_up_and_unlocks_the_browser_beside_it() {
    let house = House::new();
    let token = house.sanctum.mint_setup_token().await.unwrap();
    let mut device = Device::opens(&house, alice()).await;
    device.comes_in(Some(Admission::Setup(token))).await;
    let (client, certificate) = device.admitted().await;
    assert_eq!(certificate.terms().client_id, client);
    assert_eq!(certificate.terms().audience.as_str(), ORIGIN);

    // The ticket is posted by the native host itself: there is no page where
    // it is redeemed.
    let lands = Ask::get(text(&unlock_at()["post"]));
    let lands = house.asks(Ingress::Loopback, lands).await;
    assert_eq!((lands.status, lands.header("allow")), (405, Some("POST")));
    // The page a device reads its CYFR's directory from names it where the
    // device looks (`contracts/vectors/login_directory.json`).
    let directory = vectors("login_directory");
    let login = Ask::get(text(directory.section("path")));
    let login = house.asks(Ingress::Loopback, login).await;
    let named = format!(r#"{}="{ACCOUNTS}""#, text(directory.section("attribute")));
    assert!(login.text().contains(&named), "{}", login.text());

    let ticket = device.ticket().await;
    // A form holds the fields the vectors name, and no other.
    let fields: Vec<&str> = unlock_at()["form"]
        .as_array()
        .unwrap()
        .iter()
        .map(text)
        .collect();
    assert_eq!(fields, prima::device::unlock::COMPLETE_FORM);
    for (unread, why) in [
        (
            Ask::post(text(&unlock_at()["post"]), &json!({ "ticket": ticket })),
            "body_unreadable",
        ),
        (completes(&format!("{ticket}&next=%2F")), "form_unreadable"),
        (completes(&format!("{ticket}%3D")), "form_unreadable"),
    ] {
        assert_eq!(house.page(unread).await.why().1, why);
    }
    // No page of another site, and no request that names none, is let in.
    for elsewhere in [Some("http://evil.example"), None] {
        let cross = completes(&ticket);
        let cross = elsewhere.map_or(cross.clone(), |it| cross.header("origin", it));
        let cross = house.asks(Ingress::Loopback, cross).await;
        assert_eq!(cross.why().1, "another_origin");
    }
    let unlocked = house.page(completes(&ticket)).await;
    assert_eq!((unlocked.status, unlocked.json()), (200, json!({})));
    // It goes on while its device is there, so its cookie says no time of its own.
    let (cookie, rest) = unlocked
        .header("set-cookie")
        .and_then(|it| it.split_once(';'))
        .unwrap();
    assert_eq!(rest, " HttpOnly; SameSite=Strict; Path=/");
    let cookie = cookie.to_owned();
    assert!(house.lets(&cookie).await);
    // A ticket is good once.
    let again = house.page(completes(&ticket)).await;
    assert_eq!(again.status, 401);
    assert_eq!(again.why().1, "ticket_refused");

    // What the device unlocked ends with its channel.
    drop(device);
    house.locks(&cookie).await;
}

#[tokio::test]
async fn a_device_waits_on_its_channel_until_its_person_signs_there() {
    let house = House::new();
    let cookie = house.alice().await;
    let mut device = Device::opens(&house, alice()).await;
    device.signs_in(None).await;
    // It is told what lets it in, and then nothing until it asks.
    let said = device.waits().await;
    assert!(said.starts_with("This device is new here. Confirm with your passkey"));
    device.socket.hears_nothing().await;
    device.confirmed().await;
    let (client, certificate) = device.admitted().await;

    // On another channel it connects under that certificate. What it asks
    // before it has proven its key is answered, and not done.
    let mut again = Device::opens(&house, alice()).await;
    let early = again.calls("int_0", "thread.stop", json!({ "thread": THREAD }));
    let early = early.await.unwrap_err();
    assert_eq!(early["class"], "unauthenticated");
    let FromHome::Standing(standing) = again.connects(&client, &certificate).await else {
        panic!("it is told how it stands")
    };
    assert_eq!(standing.client_id, client);
    let stopped = again.calls("int_1", "thread.stop", json!({ "thread": THREAD }));
    assert_eq!(stopped.await, Ok(json!({ "idle": {} })));
    // What its person may not do, it may not, and is told as anyone is.
    let nothing = again.calls("int_2", "message.gone", json!({})).await;
    assert_eq!(nothing.unwrap_err()["reason"], "not_offered_here");
    // Nor is what HTTP's door alone takes asked for here.
    let piece = again.calls("int_4", "canvas.asset", of_asset());
    assert_eq!(piece.await.unwrap_err()["reason"], "not_offered_here");

    // It asks for another certificate, and goes on under that one.
    again
        .says(FromDevice::Renew {
            client_id: client.clone(),
            certificate: None,
            reads: READS,
        })
        .await;
    again.proves().await;
    let FromHome::Certificate(renewed) = again.hears().await else {
        panic!("it is issued another")
    };
    assert_eq!(renewed.terms().client_id, client);
    assert!(matches!(again.hears().await, FromHome::Standing(_)));
    let stopped = again.calls("int_3", "thread.stop", json!({ "thread": THREAD }));
    assert_eq!(stopped.await, Ok(json!({ "idle": {} })));

    // Once its person is let in no more, it is told so and let go.
    let (sanctum, person) = (house.sanctum.clone(), house.person(&cookie).await);
    let departs = move |tx: &arca::WriteTx<'_>| sanctum::testing::departs(&sanctum, tx, person);
    let store = house.sanctum.store();
    store.write(arca::Lane::Control, departs).await.unwrap();
    for device in [&mut device, &mut again] {
        let FromHome::Revoke {
            client_id,
            grant_id,
        } = device.hears().await
        else {
            panic!("it is told that it is let in no more")
        };
        assert_eq!((client_id, grant_id), (client.clone(), None));
        assert_eq!(device.closes().await, Close::StandingEnded.code());
    }
}

/// Through the link it waits for as long as the door is open and no longer: nobody has
/// shown whose it is.
#[tokio::test]
async fn a_device_that_waits_through_the_link_goes_as_nobody_new_may_come() {
    let house = House::new();
    let cookie = house.alice().await;
    let code = house.invites(&cookie).await;
    let mut device = Device::opens_through(&house, alice(), peer(2)).await;
    device.signs_in(None).await;
    device.waits().await;
    device.socket.hears_nothing().await;
    house.joins_by(&code, &carol()).await;
    assert_eq!(device.closes().await, Close::TryAgain.code());

    // By one that is open she lets it in, and the installation is hers.
    house.invites(&cookie).await;
    let mut device = Device::opens_through(&house, alice(), peer(2)).await;
    device.comes_in(None).await;
    device.admitted().await;
    let reach = house.sanctum.link().reach(&peer(2)).await.unwrap();
    assert!(matches!(reach, sanctum::Reach::Standing(_)));
}

/// Somebody new who takes longer with their passkey than a stranger may stay is told
/// to come again, and not that they are let in no more: so their app brings the
/// invitation again, and what they signed lets them in by that.
#[tokio::test]
async fn whoever_is_longer_at_their_passkey_comes_again_with_their_invitation() {
    let house = House::new();
    let cookie = house.alice().await;
    let code = house.invites(&cookie).await;
    let brings = || Some(Admission::Invitation(Secret::new(code.clone())));
    let port = std::num::NonZeroU16::new(4000).unwrap();
    let link = house.sanctum.link().channel_open(port, "tc1").await;
    let link = link.unwrap().unwrap();
    let report = || vec![(peer(2), prima::link::Path::Relay)];

    let mut device = Device::opens_through(&house, bob(), peer(2)).await;
    device.signs_in(brings()).await;
    device.waits().await;
    let asked = device.asks_to_be_let_in().await;
    link.reconcile(report()).await;
    house.clock.advance_ms(30_000);
    link.reconcile(report()).await;
    assert_eq!(device.closes().await, Close::TryAgain.code());

    let mut device = Device::opens_through(&house, bob(), peer(2)).await;
    device.signs_in(brings()).await;
    device.waits().await;
    let answer = Box::new(bob().passkey_answers(&asked));
    device.says(FromDevice::LetInAnswer(answer)).await;
    device.admitted().await;
}

/// A device proves its key by itself, and nobody is asked for anything by then: it has a
/// minute for that, as any that nobody knows, and holds a stranger's place for no longer.
#[tokio::test(start_paused = true)]
async fn a_device_that_does_not_prove_its_key_is_let_go_after_a_minute() {
    let house = House::new();
    house.alice().await;
    let mut device = Device::opens(&house, alice()).await;
    let hello = alice().device_hello("Laptop", None);
    device.says(FromDevice::Hello(Box::new(hello))).await;
    assert!(matches!(device.hears().await, FromHome::SignInRequest(_)));
    tokio::time::sleep(std::time::Duration::from_secs(59)).await;
    device.socket.hears_nothing().await;
    assert_eq!(device.closes().await, Close::Unproven.code());
}

/// What a home has to say as it lets a device in it finds before anything comes of the
/// device's answer: where its teller does not say which home it is, nobody is asked for
/// their passkey, and no connection is left that nobody has.
#[tokio::test]
async fn a_home_that_cannot_say_which_it_is_lets_no_device_come_further() {
    let house = House::new();
    house.alice().await;
    let away = prima::Reason::new("teller_away");
    let away = prima::Refusal::new(Class::Unavailable, away, "Try again later.");
    house.custody.vouches_by(move |_| Err(away.clone()));
    let mut device = Device::opens(&house, alice()).await;
    device.signs_in(None).await;
    let FromHome::Refused { class, .. } = device.hears().await else {
        panic!("it is told to come again")
    };
    assert_eq!(class, Class::Unavailable);
    assert_eq!(device.closes().await, Close::TryAgain.code());
}

/// Whoever comes to set a home up by the private link says hello and nothing else: what
/// is asked under a certificate is not looked up there, and counts for nobody's tries.
#[tokio::test]
async fn by_an_installation_that_is_not_listed_a_device_says_hello_alone() {
    let house = House::new();
    house.sanctum.mint_setup_token().await.unwrap();
    for _ in 0..40 {
        let mut device = Device::opens_through(&house, alice(), peer(1)).await;
        let renew = FromDevice::Renew {
            client_id: client_of(&alice()),
            certificate: None,
            reads: READS,
        };
        device.says(renew).await;
        assert_eq!(device.closes().await, Close::Unproven.code());
    }
}

/// A device that waits says two things and nothing else. What was signed on one
/// channel lets it in on the next, and an answer to what it asked before does not.
#[tokio::test]
async fn a_device_that_waits_is_let_in_on_any_channel_by_the_last_it_asked() {
    let house = House::new();
    house.alice().await;
    let renew = FromDevice::Renew {
        client_id: client_of(&alice()),
        certificate: None,
        reads: READS,
    };
    for other in [FromDevice::Capabilities(Vec::new()), renew] {
        let mut device = Device::opens(&house, alice()).await;
        device.signs_in(None).await;
        device.waits().await;
        device.says(other).await;
        assert_eq!(device.closes().await, Close::Unproven.code());
    }

    let mut device = Device::opens(&house, alice()).await;
    device.signs_in(None).await;
    let told = device.waits().await;
    let first = device.asks_to_be_let_in().await;
    let last = device.asks_to_be_let_in().await;
    assert_ne!(first.challenge, last.challenge);
    drop(device);

    for (asked, is_last) in [(first, false), (last, true)] {
        let mut device = Device::opens(&house, alice()).await;
        device.signs_in(None).await;
        assert_eq!(device.waits().await, told);
        let answer = Box::new(alice().passkey_answers(&asked));
        device.says(FromDevice::LetInAnswer(answer)).await;
        if is_last {
            device.admitted().await;
        } else {
            let FromHome::Refused { message, .. } = device.hears().await else {
                panic!("it asked again since")
            };
            assert!(message.ends_with("Confirm with your passkey again."));
        }
    }
}

/// An app that is too old for the home is told so, whatever else its channel's first
/// message says and whether it is known here or comes to join: told anything else it
/// would come again and again.
#[tokio::test]
async fn an_app_that_is_too_old_hears_that_before_anything_else() {
    let house = House::new();
    let cookie = house.alice().await;
    house.invites(&cookie).await;
    let openings = vectors("device").section("openings").as_array().unwrap();
    for (peers, opening) in (2..).zip(openings) {
        let here = Device::opens(&house, bob()).await;
        let joins = Device::opens_through(&house, bob(), peer(peers)).await;
        for mut device in [here, joins] {
            device.socket.says(&opening["message"]).await;
            let name = &opening["name"];
            let close = match (
                opening.get("close"),
                text(opening.get("opens").unwrap_or(name)),
            ) {
                (Some(close), _) => Close::ALL.into_iter().find(|it| it.name() == text(close)),
                (None, "hello") => None,
                // By no certificate does anybody connect whom the home does not know.
                (None, _) => Some(Close::Unproven),
            };
            match close {
                Some(close) => assert_eq!(device.closes().await, close.code(), "{name}"),
                None => assert!(
                    matches!(device.hears().await, FromHome::SignInRequest(_)),
                    "{name}"
                ),
            }
        }
    }
}

#[tokio::test]
async fn a_channel_lets_in_nobody_the_home_does_not_and_reads_no_cookie() {
    let house = House::new();
    let cookie = house.alice().await;
    // The codes a channel is closed with are the ones a device reads.
    let codes = vectors("device").section("close_codes");
    let code = |name: &str| {
        let named = codes.as_array().unwrap().iter();
        let found = named.clone().find(|it| text(&it["name"]) == name);
        u16::try_from(integer(&found.unwrap()["code"])).unwrap()
    };
    for close in Close::ALL {
        assert_eq!(close.code(), code(close.name()));
    }

    // Someone the home does not let in is told why once they have shown who they
    // are, and the channel closes.
    let mut stranger = Device::opens(&house, bob()).await;
    stranger.comes_in(None).await;
    let FromHome::Refused { class, .. } = stranger.hears().await else {
        panic!("it is refused")
    };
    assert_eq!(class, prima::Class::Forbidden);
    assert_eq!(stranger.closes().await, code("unproven"));

    // What is no message closes it, and so does what is said out of turn.
    let mut garbled = Device::opens(&house, alice()).await;
    garbled.socket.says_text("{\"type\":\"hello\"}").await;
    assert_eq!(garbled.closes().await, code("malformed"));
    let mut hasty = Device::opens(&house, alice()).await;
    let proof = json!({ "protocol": "cyfr-device/v1", "type": "capabilities", "capabilities": [] });
    hasty.socket.says(&proof).await;
    assert_eq!(hasty.closes().await, code("unproven"));
    // A key that signs for another account's device is nobody's.
    let mut forged = Device::opens(&house, bob()).await;
    let hello = alice().device_hello("Laptop", None);
    forged.says(FromDevice::Hello(Box::new(hello))).await;
    let FromHome::SignInRequest(request) = forged.hears().await else {
        panic!("it is asked to sign in")
    };
    let answer = bob().device_answers(&request, None);
    forged
        .says(FromDevice::SignInAnswer(Box::new(answer)))
        .await;
    assert!(matches!(forged.hears().await, FromHome::Refused { .. }));
    assert_eq!(forged.closes().await, code("unproven"));

    // A page of another site opens none, and a cookie lets nobody in.
    let cross = Kernel::asks_at("/device/websocket").header("origin", "http://evil.example");
    let cross = Kernel::opens(&house, Ingress::Loopback, cross).await;
    assert_eq!(cross.err().unwrap().why().1, "another_origin");
    let with_cookie = Kernel::asks_at("/device/websocket")
        .header("origin", ORIGIN)
        .header("cookie", &cookie);
    let socket = Kernel::opens(&house, Ingress::Loopback, with_cookie).await;
    let mut held = Device {
        socket: socket.unwrap(),
        account: alice(),
        home: ORIGIN,
        peer: None,
        ways: Vec::new(),
    };
    let early = held.calls("int_0", "thread.stop", json!({ "thread": THREAD }));
    assert_eq!(early.await.unwrap_err()["class"], "unauthenticated");
}

/// A device that leaves without an answer may have been given another address
/// by its person, and the home says at which it asked: once for each name and
/// scheme, whatever ports strangers say, since those are theirs to choose.
#[tokio::test]
async fn an_address_no_device_signs_for_is_told_of_once_and_no_stranger_keeps_it_out() {
    let house = House::new();
    let token = house.sanctum.mint_setup_token().await.unwrap();
    let mut device = Device::opens_behind(&house, alice(), "https").await;
    device.comes_in(Some(Admission::Setup(token))).await;
    let (client, certificate) = device.admitted().await;
    device.connects(&client, &certificate).await;
    let mut unsigned = house.emissary.unsigned();
    assert!(unsigned.borrow().is_empty());

    // Strangers, whom the home has never seen.
    for port in 1..=20 {
        let ask = Kernel::asks_at("/device/websocket").host(&format!("proxied.example:{port}"));
        let ask = ask.header("x-forwarded-proto", "https");
        let mut gone = Device {
            socket: Kernel::opens(&house, Ingress::Proxy, ask).await.unwrap(),
            account: bob(),
            home: BEHIND,
            peer: None,
            ways: Vec::new(),
        };
        let hello = bob().device_hello("Laptop", None);
        gone.says(FromDevice::Hello(Box::new(hello))).await;
        assert!(matches!(gone.hears().await, FromHome::SignInRequest(_)));
    }
    let known = unsigned.wait_for(|known| !known.is_empty()).await.unwrap();
    assert_eq!(known.len(), 1);
    drop(known);

    // The proxy says another scheme, to one that was let in before.
    for _ in 0..2 {
        let mut again = Device::opens_behind(&house, alice(), "http").await;
        let renews = FromDevice::Renew {
            client_id: client.clone(),
            certificate: None,
            reads: READS,
        };
        again.says(renews).await;
        assert!(matches!(again.hears().await, FromHome::Challenge(_)));
        drop(again);
        let known = unsigned.wait_for(|known| known.len() > 1).await.unwrap();
        assert_eq!(known.len(), 2);
        assert_eq!(known[1].as_str(), "http://proxied.example");
    }
}

/// What the CYFR application's first connection says, in its order: its
/// hello and what it signs, then at once its connection under the
/// certificate it was just issued, its proof, what it can do, and a call.
/// What the home calls it is answered.
async fn comes_first(device: &mut Device, admission: Admission) -> Id {
    device.comes_in(Some(admission)).await;
    let (client, certificate) = device.admitted().await;
    let FromHome::Standing(standing) = device.connects(&client, &certificate).await else {
        panic!("it is told how it stands")
    };
    assert_eq!(standing.client_id, client);
    assert_eq!(standing.expires_at, certificate.terms().expires_at);
    device.socket.says(&capabilities()).await;
    let stopped = device.calls("int_1", "thread.stop", json!({ "thread": THREAD }));
    assert_eq!(stopped.await, Ok(json!({ "idle": {} })));
    // It connected once: a second is no message of a channel that stands.
    device
        .says(FromDevice::Connect {
            client_id: client.clone(),
            certificate: Box::new(certificate),
            reads: READS,
        })
        .await;
    assert_eq!(device.closes().await, Close::Malformed.code());
    client
}

#[tokio::test]
async fn a_first_device_connects_on_the_channel_that_let_it_in() {
    // By the home's own listener, with the token that sets it up.
    let house = House::new();
    let token = house.sanctum.mint_setup_token().await.unwrap();
    let mut device = Device::opens(&house, alice()).await;
    let hers = comes_first(&mut device, Admission::Setup(token)).await;
    assert_eq!(hers, client_of(&alice()));

    // And through the link, by an installation that is only joining: what
    // it may not begin with, it does once its hello let it in.
    let cookie = house.alice().await;
    let code = Secret::new(house.invites(&cookie).await);
    let by = peer(7);
    let mut early = Device::opens_through(&house, alice(), by).await;
    early
        .says(FromDevice::Renew {
            client_id: hers,
            certificate: None,
            reads: READS,
        })
        .await;
    assert_eq!(early.closes().await, Close::Unproven.code());
    let mut device = Device::opens_through(&house, bob(), by).await;
    let his = comes_first(&mut device, Admission::Invitation(code)).await;
    assert_eq!(his, client_of(&bob()));
    // The installation is his from then on.
    let reach = house.sanctum.link().reach(&by).await.unwrap();
    assert!(matches!(reach, sanctum::Reach::Standing(_)));
}

/// What the home calls a device is of that device's key. Whoever comes by
/// that name with another key is asked for the first one and gets no further;
/// by a hello they are another device.
#[tokio::test]
async fn a_device_with_a_new_key_is_a_new_device_whatever_it_was_called() {
    let house = House::new();
    house.alice().await;
    let lets_in = async |device: &mut Device| {
        device.waits().await;
        device.confirmed().await;
        device.admitted().await.0
    };
    let mut device = Device::opens(&house, alice()).await;
    device.signs_in(None).await;
    let before = lets_in(&mut device).await;

    let anew = alice().at_device(2);
    let mut device = Device::opens(&house, anew.clone()).await;
    let renew = FromDevice::Renew {
        client_id: before.clone(),
        certificate: None,
        reads: READS,
    };
    device.says(renew).await;
    let FromHome::Challenge(challenge) = device.hears().await else {
        panic!("it is asked to prove a key")
    };
    let asked = Digest::of(&challenge.binding().device_key);
    assert_eq!(asked, alice().device_kid(), "the one it has no more");
    device.socket.hears_nothing().await;

    let mut device = Device::opens(&house, anew.clone()).await;
    device.signs_in(None).await;
    let now = lets_in(&mut device).await;
    assert_ne!(now, before);
    assert_eq!(now, client_of(&anew));
}

#[tokio::test]
async fn a_device_is_answered_while_it_has_yet_to_prove_its_key_again() {
    let house = House::new();
    let token = house.sanctum.mint_setup_token().await.unwrap();
    let mut device = Device::opens(&house, alice()).await;
    device.comes_in(Some(Admission::Setup(token))).await;
    let (client, _) = device.admitted().await;
    let ticket = device.ticket().await;
    let unlocked = house.page(completes(&ticket)).await;
    let cookie = unlocked.header("set-cookie").unwrap();
    let cookie = cookie.split(';').next().unwrap().to_owned();

    // It asks for another certificate, and before it has answered the
    // challenge says what it can do and calls.
    let renew = || FromDevice::Renew {
        client_id: client.clone(),
        certificate: None,
        reads: READS,
    };
    device.says(renew()).await;
    let FromHome::Challenge(challenge) = device.hears().await else {
        panic!("it is asked to prove its key")
    };
    device.socket.says(&capabilities()).await;
    let stopped = device.calls("int_3", "thread.stop", json!({ "thread": THREAD }));
    assert_eq!(stopped.await, Ok(json!({ "idle": {} })));
    let proof = device.account.device_proves(&challenge);
    device.says(FromDevice::Proof(Box::new(proof))).await;
    let FromHome::Certificate(renewed) = device.hears().await else {
        panic!("it is issued another")
    };
    assert_eq!(renewed.terms().client_id, client);
    assert!(matches!(device.hears().await, FromHome::Standing(_)));
    // The channel goes on, and so does what the device unlocked.
    let stopped = device.calls("int_4", "thread.stop", json!({ "thread": THREAD }));
    assert_eq!(stopped.await, Ok(json!({ "idle": {} })));
    assert!(house.lets(&cookie).await);

    // The last challenge it was given is the one it answers, and a proof
    // of one before it proves nothing and ends nothing.
    device.says(renew()).await;
    let FromHome::Challenge(stale) = device.hears().await else {
        panic!("it is asked to prove its key")
    };
    device.says(renew()).await;
    let FromHome::Challenge(challenge) = device.hears().await else {
        panic!("it is asked again")
    };
    let proof = device.account.device_proves(&challenge);
    device.says(FromDevice::Proof(Box::new(proof))).await;
    assert!(matches!(device.hears().await, FromHome::Certificate(_)));
    assert!(matches!(device.hears().await, FromHome::Standing(_)));
    let late = device.account.device_proves(&stale);
    device.says(FromDevice::Proof(Box::new(late))).await;
    let stopped = device.calls("int_5", "thread.stop", json!({ "thread": THREAD }));
    assert_eq!(stopped.await, Ok(json!({ "idle": {} })));
    assert!(house.lets(&cookie).await);
}

#[tokio::test]
async fn a_channel_that_is_cut_as_its_device_is_let_in_keeps_nothing_unlocked() {
    let house = House::new();
    let token = house.sanctum.mint_setup_token().await.unwrap();
    let mut device = Device::opens(&house, alice()).await;
    device.comes_in(Some(Admission::Setup(token))).await;
    let (client, certificate) = device.admitted().await;
    let ticket = device.ticket().await;
    let unlocked = house.page(completes(&ticket)).await;
    let cookie = unlocked.header("set-cookie").unwrap();
    let cookie = cookie.split(';').next().unwrap().to_owned();
    assert!(house.lets(&cookie).await);

    // Another channel of the device is gone before the home has told it
    // that it is let in: its key is proven, and nobody is there to hear.
    let mut cut = Device::opens(&house, alice()).await;
    cut.says(FromDevice::Connect {
        client_id: client.clone(),
        certificate: Box::new(certificate),
        reads: READS,
    })
    .await;
    cut.proves().await;
    drop(cut);
    // The home has let it in by now, and found nobody there.
    tokio::time::sleep(std::time::Duration::from_millis(300)).await;
    assert!(house.lets(&cookie).await);

    // The channel that is left asks for another certificate, proves its
    // key, and is gone before it is issued one. It was the device's last:
    // what the device unlocked ends with it.
    device
        .says(FromDevice::Renew {
            client_id: client,
            certificate: None,
            reads: READS,
        })
        .await;
    device.proves().await;
    drop(device);
    house.locks(&cookie).await;
}

#[tokio::test]
async fn a_stranger_tries_only_so_often_to_be_let_in_as_a_device_or_by_a_ticket() {
    let house = House::new();
    house.alice().await;
    // Nobody the home lets in: each proves the key it has, and waits. Nobody's
    // account is asked for.
    house.directory.asked();
    for number in 0..30 {
        let mut stranger = Device::opens(&house, bob().at_device(number)).await;
        stranger.signs_in(None).await;
        stranger.waits().await;
    }
    // One more is told to come later, whatever key it comes with.
    let mut stranger = Device::opens(&house, bob()).await;
    stranger.signs_in(None).await;
    let FromHome::Refused { class, .. } = stranger.hears().await else {
        panic!("it is refused")
    };
    assert_eq!(class, prima::Class::RateLimited);
    assert_eq!(stranger.closes().await, Close::TryAgain.code());
    assert_eq!(house.directory.asked(), [] as [String; 0]);
    // And so is whoever connects or renews from there.
    let mut known = Device::opens(&house, alice()).await;
    known
        .says(FromDevice::Renew {
            client_id: client_of(&alice()),
            certificate: None,
            reads: READS,
        })
        .await;
    assert_eq!(known.closes().await, Close::TryAgain.code());

    // A ticket nobody was issued is tried only so often too.
    let ticket = "A".repeat(43);
    for _ in 0..20 {
        let refused = house.page(completes(&ticket)).await;
        assert_eq!(
            (refused.status, refused.why().1),
            (401, "ticket_refused".to_owned())
        );
    }
    let often = house.page(completes(&ticket)).await;
    assert_eq!(
        (often.status, often.why().1),
        (429, "rate_limited".to_owned())
    );
}

/// Each piece of a canvas's asset is asked for over HTTP by whoever is signed
/// in, from the home's own origin: a browser by the cookie of its sign-in, and
/// a native host by the session it unlocked and keeps, which names the home's
/// origin itself. To the home the two are one request.
#[tokio::test]
async fn an_asset_is_read_by_a_browsers_session_and_by_a_native_hosts_alike() {
    let house = House::new();
    let (_device, _, unlocked) = set_up(&house).await;
    let signed_in = house.alice().await;
    assert_ne!(unlocked, signed_in);
    let asks = || Ask::post("/api/v2/call/canvas.asset", &of_asset());
    for session in [&signed_in, &unlocked] {
        let with = || asks().header("cookie", session);
        let read = house.asks(Ingress::Loopback, with().header("origin", ORIGIN));
        let read = read.await;
        assert_eq!((read.status, read.json()), (200, piece()));
        assert_eq!(read.header("cache-control"), Some("no-store"));
        assert_eq!(read.header("set-cookie"), None);
        // Its session is good from no other origin, and from none.
        for elsewhere in [
            None,
            Some("null"),
            Some("http://evil.example"),
            Some("http://localhost"),
        ] {
            let ask = elsewhere.map_or(with(), |it| with().header("origin", it));
            let refused = house.asks(Ingress::Loopback, ask).await;
            assert_eq!(refused.status, 403, "{elsewhere:?}");
            assert_eq!(refused.why().1, "another_origin");
        }
    }
    // The origin alone lets nobody in.
    let nobody = house.page(asks()).await;
    assert_eq!(
        (nobody.status, nobody.why().1.as_str()),
        (401, "not_signed_in")
    );
}

/// The session of the native host's `/sync` at the home, by `cookie`.
async fn synced(house: &House, cookie: &str) -> (Kernel, String) {
    let ask = Kernel::asks()
        .header("origin", ORIGIN)
        .header("cookie", cookie);
    let mut socket = Kernel::opens(house, Ingress::Loopback, ask).await.unwrap();
    socket.says(&json!({ "t": "hello", "v": 1 })).await;
    let ready = socket.hears().await;
    assert_eq!(ready["t"], "ready", "{ready}");
    (socket, ready["session_id"].as_str().unwrap().to_owned())
}

/// `/sync` under a session that a device unlocked is as good as any: its cards
/// come over it and are answered there. It goes on over whichever channel the
/// device has, and is over with the last of them.
#[tokio::test]
async fn a_native_hosts_sync_goes_on_for_as_long_as_its_device_is_there() {
    let house = House::new();
    let (first, client, cookie) = set_up(&house).await;
    let (mut socket, session) = synced(&house, &cookie).await;
    socket
        .says(&json!({ "t": "sub", "id": 1, "stream": "system.cards", "args": {} }))
        .await;
    let card = house.asks_leave(&cookie, "example.com").await.to_string();
    let shown = socket.hears().await;
    assert_eq!(
        (&shown["t"], &shown["data"]["card"]),
        (&json!("ev"), &json!(card))
    );
    let deny = json!({ "card": card, "revision": shown["data"]["revision"], "verdict": "deny" });
    socket
        .says(&json!({ "t": "call", "id": 2, "op": "system.settle", "args": deny, "idem": "k1" }))
        .await;
    let (mut is_answered, mut is_settled) = (false, false);
    while !(is_answered && is_settled) {
        let said = socket.hears().await;
        match said["t"].as_str() {
            Some("ret") => {
                assert!(said.get("ok").is_some(), "{said}");
                is_answered = true;
            }
            Some("ev") => is_settled = said["data"]["state"] == "settled",
            _ => panic!("{said}"),
        }
    }

    // The channel was lost on the way, and the device has another before the
    // home knows that. What it unlocked is not over, for this `/sync` and for
    // one that is dialed anew.
    let mut second = Device::opens(&house, alice()).await;
    let renew = FromDevice::Renew {
        client_id: client,
        certificate: None,
        reads: READS,
    };
    second.says(renew).await;
    second.proves().await;
    assert!(matches!(second.hears().await, FromHome::Certificate(_)));
    assert!(matches!(second.hears().await, FromHome::Standing(_)));
    drop(first);
    socket.hears_nothing().await;
    let (mut again, same) = synced(&house, &cookie).await;
    assert_eq!(same, session);

    // With the last channel both are told that it is over, and whoever comes
    // back by it is nobody.
    drop(second);
    let ended = json!({ "t": "revoke", "reason": "ended" });
    for socket in [&mut socket, &mut again] {
        assert_eq!(socket.hears().await, ended);
        assert!(matches!(socket.next().await, Heard::Closed(_)));
    }
    let ask = Kernel::asks()
        .header("origin", ORIGIN)
        .header("cookie", &cookie);
    let mut nobody = Kernel::opens(&house, Ingress::Loopback, ask).await.unwrap();
    nobody.says(&json!({ "t": "hello", "v": 1 })).await;
    let none = json!({ "t": "revoke", "reason": "no_session" });
    assert_eq!(nobody.hears().await, none);
}

/// A device that is locked ends what it unlocked by what it signed then, and
/// nothing else of its person's. The next session it unlocks is another.
#[tokio::test]
async fn a_device_that_locks_ends_the_sync_it_unlocked_and_no_other() {
    let house = House::new();
    let (mut device, _, _) = set_up(&house).await;
    let browser = house.alice().await;
    let (mut beside, _) = synced(&house, &browser).await;
    let mut sessions = Vec::new();
    for _ in 0..2 {
        let begun = device.calls("int_3", "session.unlock", json!({})).await;
        let challenge = Challenge::read(&document(&begun.unwrap()["challenge"])).unwrap();
        let binding = challenge.binding().clone();
        let locks = Challenge::lock(binding, challenge.session().unwrap().clone());
        let signed = |challenge: &Challenge| json!({ "proof": plain(&device.account.device_proves(challenge).to_json()) });
        let (unlock, lock) = (signed(&challenge), signed(&locks));
        let ticketed = device.calls("int_4", "session.unlock", unlock).await;
        let ticketed = ticketed.unwrap();
        let ticket = ticketed["ticketed"]["ticket"].as_str().unwrap();
        let unlocked = house.page(completes(ticket)).await;
        let cookie = unlocked.header("set-cookie").unwrap();
        let cookie = cookie.split(';').next().unwrap();
        let (mut socket, session) = synced(&house, cookie).await;
        assert_eq!(session, challenge.session().unwrap().as_str());
        sessions.push(session);
        let locked = device.calls("int_5", "session.lock", lock).await;
        assert_eq!(locked, Ok(json!({ "locked": {} })));
        let ended = json!({ "t": "revoke", "reason": "ended" });
        assert_eq!(socket.hears().await, ended);
    }
    assert_ne!(sessions[0], sessions[1]);
    beside.hears_nothing().await;
}

/// A device that set the home up over its channel, with the browser beside
/// it unlocked: what the home calls it, and the cookie the browser keeps.
async fn set_up(house: &House) -> (Device, Id, String) {
    let token = house.sanctum.mint_setup_token().await.unwrap();
    let mut device = Device::opens(house, alice()).await;
    device.comes_in(Some(Admission::Setup(token))).await;
    let (client, _) = device.admitted().await;
    let ticket = device.ticket().await;
    let unlocked = house.page(completes(&ticket)).await;
    let cookie = unlocked.header("set-cookie").unwrap();
    let cookie = cookie.split(';').next().unwrap().to_owned();
    (device, client, cookie)
}

#[tokio::test]
async fn a_device_reaches_a_home_behind_a_proxy_at_the_address_the_proxy_serves() {
    let house = House::new();
    let token = house.sanctum.mint_setup_token().await.unwrap();
    // The proxy says the scheme it serves the home under, and the device is
    // asked to sign for the home at that address: its own.
    let mut device = Device::opens_behind(&house, alice(), "https").await;
    device.comes_in(Some(Admission::Setup(token))).await;
    let (client, certificate) = device.admitted().await;
    assert_eq!(certificate.terms().audience.as_str(), BEHIND);
    let FromHome::Standing(_) = device.connects(&client, &certificate).await else {
        panic!("it is told how it stands")
    };
    device
        .says(FromDevice::Renew {
            client_id: client.clone(),
            certificate: None,
            reads: READS,
        })
        .await;
    device.proves().await;
    let FromHome::Certificate(renewed) = device.hears().await else {
        panic!("it is issued another")
    };
    assert_eq!(renewed.terms().audience.as_str(), BEHIND);
    assert!(matches!(device.hears().await, FromHome::Standing(_)));
    // On another channel it connects under that one.
    // Traefik says the scheme of a WebSocket by that one's name.
    let mut again = Device::opens_behind(&house, alice(), "wss").await;
    let stands = again.connects(&client, &renewed).await;
    assert!(matches!(stands, FromHome::Standing(_)));

    // By the other scheme it is another address. A proxy that says none, or what
    // is none, serves nobody.
    let mut plain = Device::opens_behind(&house, alice(), "http").await;
    plain.home = "http://proxied.example";
    plain.signs_in(None).await;
    let silent = Kernel::asks_at("/device/websocket").host("proxied.example");
    for ask in [silent.clone(), silent.header("x-forwarded-proto", "ftp")] {
        let refused = Kernel::opens(&house, Ingress::Proxy, ask).await;
        let why = refused.err().unwrap().why();
        assert_eq!(why, ("unavailable".to_owned(), "scheme_unsaid".to_owned()));
    }
}

#[tokio::test]
async fn what_a_device_began_before_it_proved_its_key_again_goes_on() {
    let house = House::new();
    let (mut device, client, cookie) = set_up(&house).await;
    let ticket = device.ticket().await;

    // It asks for another certificate, and its proof comes with calls it
    // made just before: each is answered as its person's.
    device
        .says(FromDevice::Renew {
            client_id: client.clone(),
            certificate: None,
            reads: READS,
        })
        .await;
    let FromHome::Challenge(challenge) = device.hears().await else {
        panic!("it is asked to prove its key")
    };
    for n in 0..12 {
        device
            .asks(
                &format!("int_c{n}"),
                "thread.stop",
                json!({ "thread": THREAD }),
            )
            .await;
    }
    let proof = device.account.device_proves(&challenge);
    device.says(FromDevice::Proof(Box::new(proof))).await;
    let (mut answered, mut issued, mut stands) = (0, 0, 0);
    while answered + issued + stands < 14 {
        match device.hears().await {
            FromHome::Answer { outcome, .. } => {
                assert_eq!(
                    outcome.map(|it| plain(&it)).ok(),
                    Some(json!({ "idle": {} }))
                );
                answered += 1;
            }
            FromHome::Certificate(_) => issued += 1,
            FromHome::Standing(_) => stands += 1,
            _ => panic!("it is answered, issued a certificate and told how it stands"),
        }
    }
    assert_eq!((answered, issued, stands), (12, 1, 1));
    // The ticket it was issued before opens its session, and the one it
    // unlocked before goes on.
    let unlocked = house.page(completes(&ticket)).await;
    assert_eq!(unlocked.status, 200, "{unlocked:?}");
    assert!(house.lets(&cookie).await);

    // Once its person is let in no more, all of it ends at once.
    let ticket = device.ticket().await;
    let (sanctum, person) = (house.sanctum.clone(), house.person(&cookie).await);
    let departs = move |tx: &arca::WriteTx<'_>| sanctum::testing::departs(&sanctum, tx, person);
    let store = house.sanctum.store();
    store.write(arca::Lane::Control, departs).await.unwrap();
    assert!(matches!(device.hears().await, FromHome::Revoke { .. }));
    assert_eq!(device.closes().await, Close::StandingEnded.code());
    let refused = house.page(completes(&ticket)).await;
    assert_eq!(refused.status, 401, "{refused:?}");
    house.locks(&cookie).await;
}

#[tokio::test]
async fn strangers_where_a_device_is_keep_it_from_nothing_it_has() {
    let house = House::new();
    let (mut device, client, cookie) = set_up(&house).await;
    // Whoever else is where it is says hello as often as anyone may there.
    let mut told_later = false;
    for _ in 0..30 {
        let mut stranger = Device::opens(&house, bob()).await;
        stranger.signs_in(None).await;
        told_later |= match stranger.hears().await {
            FromHome::Refused { class, .. } => class == prima::Class::RateLimited,
            _ => false,
        };
    }
    assert!(told_later);
    // The next is told when to come again, as a device reads it.
    let mut stranger = Device::opens(&house, bob()).await;
    stranger.signs_in(None).await;
    assert!(matches!(stranger.hears().await, FromHome::Refused { .. }));
    assert_eq!(stranger.closes().await, Close::TryAgain.code());
    let after = retry_after_s(&stranger.socket.reason).expect("it says when");
    assert!((1..=60).contains(&after), "{after}");

    // The device that is let in proves its key again by tries of its own.
    device
        .says(FromDevice::Renew {
            client_id: client,
            certificate: None,
            reads: READS,
        })
        .await;
    device.proves().await;
    assert!(matches!(device.hears().await, FromHome::Certificate(_)));
    assert!(matches!(device.hears().await, FromHome::Standing(_)));
    assert!(house.lets(&cookie).await);
    // As another device it proves nothing here.
    device
        .says(FromDevice::Renew {
            client_id: client_of(&bob()),
            certificate: None,
            reads: READS,
        })
        .await;
    assert_eq!(device.closes().await, Close::Unproven.code());
}

#[tokio::test(start_paused = true)]
async fn a_challenge_a_device_never_answers_is_forgotten_and_its_channel_goes_on() {
    let house = House::new();
    let (mut device, client, cookie) = set_up(&house).await;
    let renew = || FromDevice::Renew {
        client_id: client.clone(),
        certificate: None,
        reads: READS,
    };
    device.says(renew()).await;
    let FromHome::Challenge(unanswered) = device.hears().await else {
        panic!("it is asked to prove its key")
    };
    // It says nothing of it for longer than a proof is good, and goes on
    // saying that it is there.
    for _ in 0..9 {
        tokio::time::sleep(std::time::Duration::from_secs(10)).await;
        device.socket.says(&capabilities()).await;
    }
    let stopped = device.calls("int_5", "thread.stop", json!({ "thread": THREAD }));
    assert_eq!(stopped.await, Ok(json!({ "idle": {} })));
    assert!(house.lets(&cookie).await);
    // A proof that comes after proves nothing, and ends nothing.
    let late = device.account.device_proves(&unanswered);
    device.says(FromDevice::Proof(Box::new(late))).await;
    let stopped = device.calls("int_6", "thread.stop", json!({ "thread": THREAD }));
    assert_eq!(stopped.await, Ok(json!({ "idle": {} })));
    // It asks again, and is issued another as before.
    device.says(renew()).await;
    device.proves().await;
    assert!(matches!(device.hears().await, FromHome::Certificate(_)));
    assert!(matches!(device.hears().await, FromHome::Standing(_)));
    assert!(house.lets(&cookie).await);
}

/// A device comes back over a channel of its own while the home still holds
/// the one it lost, so it has a few. One past those is told to come again,
/// and ends nothing the others have.
#[tokio::test]
async fn a_device_has_so_many_channels_and_the_next_waits_for_one_to_close() {
    let house = House::new();
    let (mut device, client, cookie) = set_up(&house).await;
    device
        .says(FromDevice::Renew {
            client_id: client.clone(),
            certificate: None,
            reads: READS,
        })
        .await;
    device.proves().await;
    let FromHome::Certificate(certificate) = device.hears().await else {
        panic!("it is issued another")
    };
    assert!(matches!(device.hears().await, FromHome::Standing(_)));
    let mut held = Vec::new();
    for _ in 1..8 {
        let mut another = Device::opens(&house, alice()).await;
        let stands = another.connects(&client, &certificate).await;
        assert!(matches!(stands, FromHome::Standing(_)));
        held.push(another);
    }
    let one_more = async || {
        let mut one_more = Device::opens(&house, alice()).await;
        let connects = FromDevice::Connect {
            client_id: client.clone(),
            certificate: certificate.clone(),
            reads: READS,
        };
        one_more.says(connects).await;
        one_more.proves().await;
        one_more
    };
    assert_eq!(one_more().await.closes().await, Close::TryAgain.code());
    assert!(house.lets(&cookie).await);
    let stopped = device.calls("int_7", "thread.stop", json!({ "thread": THREAD }));
    assert_eq!(stopped.await, Ok(json!({ "idle": {} })));
    // One that is gone leaves its place.
    let at_rest = *house.emissary.open_connections().borrow();
    drop(held.pop());
    let mut open = house.emissary.open_connections();
    let gone = open.wait_for(|open| *open < at_rest);
    drop(tokio::time::timeout(WITHIN, gone).await.unwrap().unwrap());
    let stands = one_more().await.hears().await;
    assert!(matches!(stands, FromHome::Standing(_)));
}

/// A device that takes nothing of its answers is let go all the same, a second
/// after it is let in no more: its person is gone, or its certificate has come
/// to its end while the home was writing to it. Whatever it does not take the
/// home would write for 20 seconds.
#[tokio::test]
async fn a_device_that_reads_nothing_is_let_go_as_its_right_ends() {
    for how in ["departed", "expired"] {
        let house = House::new();
        let token = house.sanctum.mint_setup_token().await.unwrap();
        let mut device = Device::opens(&house, alice()).await;
        device.comes_in(Some(Admission::Setup(token))).await;
        let (_, certificate) = device.admitted().await;
        let cookie = house.alice().await;
        let person = house.person(&cookie).await;
        let asks = intent("int_9", "thread.stop", json!({ "thread": THREAD }));
        let asks = plain(&asks.to_json(&|code: &Secret<String>| code.expose_secret().clone()));
        // The home's clock is the test's, and goes on as time does.
        let ends_in = |ms: u64| certificate.terms().expires_at - house.clock.now().0 - ms;
        if how == "expired" {
            house.clock.advance_ms(ends_in(2_000));
        }
        let clock = house.clock.clone();
        let ticks = tokio::spawn(async move {
            loop {
                tokio::time::sleep(std::time::Duration::from_millis(50)).await;
                clock.advance_ms(50);
            }
        });
        // The home hears no more of it once it cannot answer.
        let soon = std::time::Duration::from_secs(1);
        let heard = device.socket.says_over_and_over(&asks, 5_000);
        assert!(tokio::time::timeout(soon, heard).await.is_err());
        let mut open = house.emissary.open_connections();
        assert_eq!(*open.borrow(), 1, "{how}");
        if how == "departed" {
            let sanctum = house.sanctum.clone();
            let departs =
                move |tx: &arca::WriteTx<'_>| sanctum::testing::departs(&sanctum, tx, person);
            let store = house.sanctum.store();
            store.write(arca::Lane::Control, departs).await.unwrap();
        }
        // Its channel is over before it reads another word.
        let over = open.wait_for(|open| *open == 0);
        let over = tokio::time::timeout(6 * soon, over).await;
        assert!(over.is_ok(), "{how}: it is still written to");
        ticks.abort();
    }
}

/// Every connection of a device's begins with the question which home this is,
/// before it says a word of its own (`contracts/vectors/home_proof.json`). By the
/// link it is among the little that a stranger reaches.
#[tokio::test]
async fn whoever_asks_is_shown_which_home_it_is_at_every_address_it_has() {
    let house = House::new();
    let proof = vectors("home_proof");
    let now = house.clock.now().0;
    let same = nonce();
    let asks = async |by: Ingress, home: &str, through: Option<PeerKey>| {
        let at = Address::parse(home).unwrap();
        let question = Question::new(at, through, same, READS).unwrap();
        let ask = Ask::get(&question.target());
        let ask = match (by, through) {
            (_, Some(peer)) => ask.through(peer),
            (Ingress::Proxy, None) => ask
                .host("proxied.example")
                .header("x-forwarded-proto", "https"),
            _ => ask,
        };
        (question, house.asks(by, ask).await)
    };
    let shown = |(question, reply): (Question, Reply)| {
        assert_eq!(reply.status, 200, "{reply:?}");
        assert_eq!(reply.header("cache-control"), Some("no-store"));
        let answer = Answer::read(&document(&reply.json())).unwrap();
        assert_eq!(is_shown(&answer, &question, now), Ok(()));
    };
    shown(asks(Ingress::Loopback, ORIGIN, None).await);
    shown(asks(Ingress::Proxy, BEHIND, None).await);
    // Through the link whoever may come at all may ask, and is answered as the
    // installation it is; nobody else is.
    let (_, closed) = asks(Ingress::Tunnel, &AT_LINK, Some(peer(1))).await;
    assert_eq!(closed.why().1, "link_refused");
    house.sanctum.mint_setup_token().await.unwrap();
    shown(asks(Ingress::Tunnel, &AT_LINK, Some(peer(1))).await);
    let (_, answer) = asks(Ingress::Tunnel, &AT_LINK, Some(peer(2))).await;
    let anothers = Address::parse(&AT_LINK).unwrap();
    let anothers = Question::new(anothers, Some(peer(1)), same, READS).unwrap();
    let answer = Answer::read(&document(&answer.json())).unwrap();
    assert!(is_shown(&answer, &anothers, now).is_err());

    for case in proof.cases("no_queries") {
        let path = format!("{}?{}", text(proof.section("path")), text(&case["query"]));
        let none = house.asks(Ingress::Loopback, Ask::get(&path)).await;
        let why = (none.status, none.why().1);
        assert_eq!(
            why,
            (400, "question_unreadable".to_owned()),
            "{}",
            case["name"]
        );
    }
}

/// Of two channels of one device what it says over the one that began later counts,
/// whichever way each came and whichever says something first.
#[tokio::test]
async fn of_two_channels_of_a_device_the_one_that_began_later_counts() {
    let house = House::new();
    let (_device, _, cookie) = set_up(&house).await;
    house.invites(&cookie).await;
    let mut at_address = Device::opens(&house, alice()).await;
    let mut by_link = Device::opens_through(&house, alice(), peer(1)).await;
    for device in [&mut at_address, &mut by_link] {
        device.signs_in(None).await;
        device.admitted().await;
    }

    // By which installation it comes the later one says.
    let mut by_link = Device::opens_through(&house, alice(), peer(2)).await;
    let mut at_address = Device::opens(&house, alice()).await;
    at_address.signs_in(None).await;
    let (client, certificate) = at_address.admitted().await;
    at_address.connects(&client, &certificate).await;
    at_address.says(FromDevice::Tunnel(peer(1))).await;
    assert!(matches!(at_address.hears().await, FromHome::Listed(true)));
    by_link.signs_in(None).await;
    let FromHome::Refused { class, .. } = by_link.hears().await else {
        panic!("it has come again since")
    };
    assert_eq!(class, Class::Unavailable);
    assert_eq!(by_link.closes().await, 1013);
}

/// How the home is reached is the first thing a device hears that stands, and it
/// hears it again when that changes. What it says of the link is answered.
#[tokio::test]
async fn a_device_that_stands_hears_how_the_home_is_reached_before_anything_else() {
    let house = House::new();
    let (mut device, client, _) = set_up(&house).await;
    device.says(FromDevice::Tunnel(peer(3))).await;
    assert!(matches!(device.hears().await, FromHome::Listed(true)));
    assert_eq!(device.ways.len(), 1, "once, and before the answer");
    let reach = house.sanctum.link().reach(&peer(3)).await;
    assert!(matches!(reach, Ok(sanctum::Reach::Standing(_))));

    // On another channel it is told anew, after how it stands.
    let mut again = Device::opens(&house, alice()).await;
    again
        .says(FromDevice::Renew {
            client_id: client,
            certificate: None,
            reads: READS,
        })
        .await;
    again.proves().await;
    assert!(matches!(again.hears().await, FromHome::Certificate(_)));
    assert!(matches!(again.hears().await, FromHome::Standing(_)));
    assert!(again.ways.is_empty());
    let called = again.calls("int_1", "thread.stop", json!({ "thread": THREAD }));
    called.await.unwrap();
    assert_eq!(again.ways, device.ways);
}

/// Who has the home's new link says so over their channel. One whose channel is
/// open and that says nothing, as a computer that was switched off a moment ago,
/// does not have it, and nobody waits for it for long.
#[tokio::test]
async fn a_device_has_a_new_link_once_it_says_so_and_not_by_an_open_channel() {
    let house = House::new();
    let (mut device, _, _) = set_up(&house).await;
    let link = house.sanctum.link();
    let port = 4000.try_into().unwrap();
    let _channel = link.channel_open(port, "tcold").await.unwrap();
    let moved = |told| Moved {
        told,
        later: 0,
        by_hand: 1 - told,
    };
    let silent = async {
        device.is_told("tcgone").await;
        // Nothing is to come but the end of the wait for it.
        tokio::time::pause();
        tokio::time::Instant::now()
    };
    let (told, began) = tokio::join!(link.moves("tcgone"), silent);
    assert_eq!(told, Ok(Some(moved(0))));
    assert!(began.elapsed() > ANSWERS_WITHIN / 2);
    tokio::time::resume();

    let has = async {
        let at = device.is_told("tcnew").await;
        device.says(FromDevice::HasWays(at)).await;
    };
    let (told, ()) = tokio::join!(link.moves("tcnew"), has);
    assert_eq!(told, Ok(Some(moved(1))));
    // Its channel goes on.
    let called = device.calls("int_1", "thread.stop", json!({ "thread": THREAD }));
    called.await.unwrap();
}
