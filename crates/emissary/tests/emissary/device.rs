// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A device's own channel (`tests/fixtures/device.json`): how one is let
//! in, what it asks as its person, how it unlocks the browser beside it,
//! and how its channel ends.

use prima::json::{self, Members};
use prima::secret::Secret;
use prima::testkit::{integer, text, vectors};
use prima::{Ingress, OpName};
use sanctum::device::Id;
use sanctum::device::cert::Certificate;
use sanctum::device::proof::Challenge;
use sanctum::device::wire::{Admission, Close, FromDevice, FromHome, Intent};
use sanctum::testing::{Account, alice, bob};
use serde_json::{Value, json};

use crate::support::{ACCOUNTS, Ask, Heard, House, Kernel, ORIGIN, THREAD, WITHIN, bob_and_device};

/// A device at the other end of its channel.
struct Device {
    socket: Kernel,
    account: Account,
}

fn document(value: &Value) -> json::Value {
    json::read(value.to_string().as_bytes()).unwrap()
}

fn plain(value: &json::Value) -> Value {
    serde_json::from_str(&json::write(value)).unwrap()
}

impl Device {
    async fn opens(house: &House, account: Account) -> Self {
        let ask = Kernel::asks_at("/device/websocket");
        let socket = Kernel::opens(house, Ingress::Loopback, ask).await;
        let socket = socket.unwrap_or_else(|why| panic!("{why:?}"));
        Self { socket, account }
    }

    async fn says(&mut self, message: FromDevice) {
        let reveal = |code: &Secret<String>| code.expose_secret().clone();
        let written = json::write(&message.to_json(&reveal));
        self.socket.says_text(&written).await;
    }

    async fn hears(&mut self) -> FromHome {
        let said = self.socket.hears().await;
        FromHome::read(&document(&said)).unwrap_or_else(|why| panic!("{why:?}: {said}"))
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
        assert_eq!(request.audience.as_str(), ORIGIN);
        let answer = self.account.device_answers(&request);
        self.says(FromDevice::SignInAnswer(Box::new(answer))).await;
    }

    /// The certificate it is let in with.
    async fn admitted(&mut self) -> (Id, Certificate) {
        match self.hears().await {
            FromHome::Admitted {
                client_id,
                certificate,
                standing,
            } => {
                assert_eq!(standing.client_id, client_id);
                assert_eq!(standing.expires_at, certificate.terms().expires_at);
                (client_id, *certificate)
            }
            other => panic!("{other:?}"),
        }
    }

    /// Connects under `certificate`, and proves its key.
    async fn connects(&mut self, client_id: &Id, certificate: &Certificate) -> FromHome {
        self.says(FromDevice::Connect {
            client_id: client_id.clone(),
            certificate: Box::new(certificate.clone()),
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

    /// Makes one call, and answers what it came to.
    async fn calls(&mut self, id: &str, operation: &str, args: Value) -> Result<Value, Value> {
        let args: Members = document(&args).as_object().unwrap().clone();
        let intent = Intent {
            id: Id::parse(id).unwrap(),
            operation: OpName::parse(operation).unwrap(),
            args,
            confirmation: None,
        };
        self.says(FromDevice::Intent(Box::new(intent))).await;
        match self.hears().await {
            FromHome::Answer { id: of, outcome } => {
                assert_eq!(of.as_str(), id);
                let error = |error| plain(&json::Value::Object(error));
                outcome.map(|result| plain(&result)).map_err(error)
            }
            other => panic!("{other:?}"),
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
/// (`tests/fixtures/device_unlock.json`).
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
}

#[tokio::test]
async fn a_first_device_sets_the_home_up_and_unlocks_the_browser_beside_it() {
    let house = House::new();
    let token = house.sanctum.mint_setup_token().await.unwrap();
    let mut device = Device::opens(&house, alice()).await;
    device.signs_in(Some(Admission::Setup(token))).await;
    let (client, certificate) = device.admitted().await;
    assert_eq!(certificate.terms().client_id, client);
    assert_eq!(certificate.terms().audience.as_str(), ORIGIN);

    // The page the device's shell sends its browser to is the kernel's own,
    // and the ticket is posted from it.
    let page = house.asks(Ingress::Loopback, Ask::get("/")).await;
    let lands = Ask::get(text(&unlock_at()["get"]));
    assert_eq!(house.asks(Ingress::Loopback, lands).await, page);
    // The page a device reads its CYFR's directory from names it where the
    // device looks (`tests/fixtures/login_directory.json`).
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
    assert_eq!(fields, sanctum::device::unlock::COMPLETE_FORM);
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
    let cookie = unlocked.header("set-cookie").unwrap();
    let cookie = cookie.split(';').next().unwrap().to_owned();
    assert!(house.lets(&cookie).await);
    // A ticket is good once.
    let again = house.page(completes(&ticket)).await;
    assert_eq!(again.status, 401);
    assert_eq!(again.why().1, "ticket_refused");

    // What the device unlocked ends with its channel.
    drop(device);
    let locked = async {
        while house.lets(&cookie).await {
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
        }
    };
    tokio::time::timeout(WITHIN, locked)
        .await
        .expect("it is locked");
}

#[tokio::test]
async fn a_device_of_someone_the_home_knows_waits_on_its_channel_until_they_answer() {
    let house = House::new();
    let cookie = house.alice().await;
    let mut device = Device::opens(&house, alice()).await;
    device.signs_in(None).await;
    device.socket.hears_nothing().await;
    let admit = json!({ "device": alice().device_kid(), "verdict": "admit" });
    let settled = house.calls(&cookie, "pairing.settle", &admit).await;
    assert_eq!(settled.status, 200, "{settled:?}");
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

    // It asks for another certificate, and goes on under that one.
    again
        .says(FromDevice::Renew {
            client_id: client.clone(),
            certificate: None,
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

    // Someone the home does not let in is told why, and the channel closes.
    let mut stranger = Device::opens(&house, bob_and_device()).await;
    stranger.signs_in(None).await;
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
    let answer = bob_and_device().device_answers(&request);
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
    };
    let early = held.calls("int_0", "thread.stop", json!({ "thread": THREAD }));
    assert_eq!(early.await.unwrap_err()["class"], "unauthenticated");
}
