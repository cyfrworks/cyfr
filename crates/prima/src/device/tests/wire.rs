// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `device.json`.

use std::collections::BTreeSet;

use crate::Secret;
use crate::digest::Digest;
use crate::identity::State;
use crate::identity::grammar::Home;
use crate::identity::sign_in::{DeviceAnswer, Purpose, Request, Unanswered};
use crate::json::Value;
use crate::testkit::{integer, text, vectors};

use super::{Curves, Json, Said, home, key, refusal, said, value};
use crate::device::came::Came;
use crate::device::hello;
use crate::device::whose::HomeKey;
use crate::device::wire::{
    Admission, CONTINUOUS_FIELDS, Close, DEVICE_TYPES, FromDevice, FromHome, HOME_TYPES,
    MAX_ARGS_BYTES, PROTOCOL, Unread, Ways, rate_limited, retry_after_s,
};
use crate::device::{Signer as _, code, shown_code};

/// Reads what `sender` sent, and answers its type and what it writes back to.
fn read(sender: &Json, message: &Value) -> Result<(&'static str, Value), Unread> {
    match text(sender) {
        "glass" => FromDevice::read(message).map(|read| {
            let shown = |code: &Secret<String>| code.expose_secret().clone();
            (read.kind(), read.to_json(&shown))
        }),
        "home" => FromHome::read(message).map(|read| (read.kind(), read.to_json())),
        other => panic!("{other}"),
    }
}

/// The message of its type, the first there is.
fn first(kind: &str) -> Value {
    let cases = vectors("device").cases("messages").iter();
    let mut of = cases.filter(|case| case["message"]["type"] == kind);
    value(&of.next().unwrap()["message"])
}

#[test]
fn a_device_reads_when_it_may_come_again() {
    assert_eq!(retry_after_s(&rate_limited(41)), Some(41));
    for other in [
        "",
        "rate_limited",
        "rate_limited; retry_after_s=",
        "rate_limited; retry_after_s=+4",
        "rate_limited; retry_after_s=4 ",
        "later; retry_after_s=4",
        "rate_limited; retry_after_s=99999999999999999999",
    ] {
        assert_eq!(retry_after_s(other), None, "{other}");
    }
    for close in Close::ALL {
        assert_eq!(Close::of(close.code()), Some(close));
    }
    assert_eq!(Close::of(1000), None);
}

#[test]
fn the_protocol_its_types_and_its_closes() {
    let vectors = vectors("device");
    vectors.assert_sections(
        &[
            "protocol",
            "types",
            "continuous_fields",
            "close_codes",
            "codes",
            "keys",
            "messages",
            "refusals",
            "openings",
            "admission",
            "ways_cases",
            // hello.rs.
            "hellos",
            "hello_cases",
        ],
        // What a home lists is Sanctum's to keep.
        &["tunnel_cases"],
    );
    assert_eq!(vectors.section("protocol"), PROTOCOL);
    let types = vectors.section("types");
    assert_eq!(types.as_object().unwrap().len(), 2);
    assert_eq!(types["glass"], Json::from(DEVICE_TYPES.to_vec()));
    assert_eq!(types["home"], Json::from(HOME_TYPES.to_vec()));
    assert_eq!(vectors.texts("continuous_fields"), CONTINUOUS_FIELDS);

    let closes = vectors.cases("close_codes");
    assert_eq!(closes.len(), 7);
    let named: Vec<(&str, u64)> = closes
        .iter()
        .map(|case| {
            // What the device does after it, `glass`, is the device's to do.
            assert_eq!(case.as_object().unwrap().len(), 3);
            (text(&case["name"]), integer(&case["code"]))
        })
        .collect();
    assert_eq!(
        Close::ALL.map(|it| (it.name(), u64::from(it.code()))),
        *named
    );
    let codes: BTreeSet<u16> = Close::ALL.map(Close::code).into();
    assert_eq!(codes.len(), 7);
}

/// Both sides of a device that waits show its code, and people compare the two.
#[test]
fn a_device_is_told_by_the_code_of_its_key() {
    let vectors = vectors("device");
    for case in vectors.cases("codes") {
        let kid = Digest::parse(text(&case["kid"])).unwrap();
        assert_eq!(code(&kid), case["code"]);
        assert_eq!(shown_code(&kid), case["shown"]);
    }
}

#[test]
fn a_message_reads_and_writes_back_to_itself() {
    let vectors = vectors("device");
    let cases = vectors.cases("messages");
    assert_eq!(cases.len(), 40);
    let mut seen = BTreeSet::new();
    for case in cases {
        let message = value(&case["message"]);
        let read = read(&case["sender"], &message);
        let (kind, written) = read.unwrap_or_else(|why| panic!("{}: {why:?}", case["name"]));
        assert_eq!(kind, text(&case["message"]["type"]), "{}", case["name"]);
        assert_eq!(written, message, "{}", case["name"]);
        seen.insert(kind);
    }
    let all: BTreeSet<&str> = DEVICE_TYPES.into_iter().chain(HOME_TYPES).collect();
    assert_eq!(seen, all);
}

#[test]
fn what_is_no_message_of_its_sender_is_refused() {
    let vectors = vectors("device");
    let cases = vectors.cases("refusals");
    assert_eq!(cases.len(), 102);
    let mut filled = 0;
    for case in cases {
        let (sender, message) = match case.get("args_filler_length") {
            None => (case["sender"].clone(), value(&case["message"])),
            Some(length) => {
                filled += 1;
                let length = usize::try_from(integer(length)).unwrap();
                ("glass".into(), with_args("a".repeat(length)))
            }
        };
        let why = read(&sender, &message).map(drop).unwrap_err();
        let came: Said = match &why {
            Unread::Invalid(why) => said(why),
            // Each of these names the message's own type.
            Unread::UnknownType(kind) => {
                assert_eq!(case["message"]["type"], kind.as_str());
                (why.name().to_owned(), None)
            }
            Unread::WrongSender(kind) => {
                assert_eq!(case["message"]["type"], *kind);
                (why.name().to_owned(), None)
            }
            Unread::ContinuousPayload => (why.name().to_owned(), None),
        };
        assert_eq!(came, refusal(case), "{}", case["name"]);
    }
    assert_eq!(filled, 1);
}

/// The valid intent, with these arguments.
fn with_args(blob: String) -> Value {
    let Value::Object(mut intent) = first("intent") else {
        panic!("an intent is an object");
    };
    let args = crate::json::object([("blob", Value::Text(blob))]);
    intent.insert("args".to_owned(), args);
    Value::Object(intent)
}

#[test]
fn an_intents_arguments_end_at_their_most() {
    let around = r#"{"blob":""}"#.len();
    let most = "a".repeat(MAX_ARGS_BYTES - around);
    assert!(FromDevice::read(&with_args(most.clone())).is_ok());
    let why = FromDevice::read(&with_args(most + "a")).unwrap_err();
    assert_eq!(why.name(), "too_large");
}

#[test]
fn every_continuous_field_is_refused_in_an_intent() {
    for field in CONTINUOUS_FIELDS {
        let Value::Object(mut intent) = first("intent") else {
            panic!("an intent is an object");
        };
        intent.insert(field.to_owned(), Value::Null);
        let why = FromDevice::read(&Value::Object(intent)).unwrap_err();
        assert_eq!(why, Unread::ContinuousPayload, "{field}");
    }
}

#[test]
fn an_admission_says_no_code_of_itself() {
    let vectors = vectors("device");
    let hellos = vectors.cases("messages").iter();
    let hellos = hellos.filter(|case| case["message"]["type"] == "hello");
    let mut brought = Vec::new();
    for case in hellos {
        let read = FromDevice::read(&value(&case["message"])).unwrap();
        let shown = format!("{read:?}");
        let FromDevice::Hello(hello) = read else {
            panic!("{read:?}");
        };
        let given = &case["message"]["admission"];
        let (name, code) = match &hello.admission {
            Some(Admission::Setup(code)) => ("setup", code),
            Some(Admission::Invitation(code)) => ("invitation", code),
            None => {
                assert!(given.is_null());
                brought.push("none");
                continue;
            }
        };
        assert_eq!(code.expose_secret(), text(&given[name]));
        assert!(!shown.contains(text(&given[name])), "{shown}");
        brought.push(name);
    }
    assert_eq!(brought, ["setup", "invitation", "none"]);
}

#[test]
fn a_first_connection_is_one_devices() {
    let vectors = vectors("device");
    assert_eq!(vectors.section("keys").as_object().unwrap().len(), 1);
    let device = key(&vectors.section("keys")["device_1"]);
    let public = device.verifying_key().to_bytes();
    let kid = Digest::of(&public);

    let Ok(FromDevice::Hello(said)) = FromDevice::read(&first("hello")) else {
        panic!("a hello");
    };
    let Ok(FromHome::SignInRequest(request)) = FromHome::read(&first("sign_in_request")) else {
        panic!("a request");
    };
    let Ok(FromDevice::SignInAnswer(answer)) = FromDevice::read(&first("sign_in_answer")) else {
        panic!("an answer");
    };
    assert_eq!((said.key, said.kid()), (public, kid));
    assert_eq!(request.purpose, Purpose::SignIn);
    // The request is sign_in.json's own.
    let requests = crate::testkit::vectors("sign_in").section("requests");
    assert_eq!(request.to_json(), value(&requests["sign_in"]["request"]));
    let came = Came::to(&request.audience, None, said.reads).unwrap();
    let signed = DeviceAnswer {
        challenge: request.challenge,
        kid,
        signature: device.sign(hello::signing_bytes(&request, &came).as_bytes()),
    };
    assert_eq!(*answer, signed);

    let Ok(FromHome::Admitted {
        client_id,
        certificate,
        standing,
        home_key,
    }) = FromHome::read(&first("admitted"))
    else {
        panic!("an admission");
    };
    // It is the key that home_proof.json's home shows itself by.
    let proof = crate::testkit::vectors("home_proof");
    let home = key(&proof.section("keys")["home_1"]);
    assert_eq!(home_key.as_bytes(), &home.verifying_key().to_bytes());
    // The certificate is device_cert.json's own.
    let issued = crate::testkit::vectors("device_cert").section("certificates");
    assert_eq!(
        certificate.to_json(),
        value(&issued["issued"]["certificate"])
    );
    let terms = certificate.terms();
    assert_eq!(terms.kid, kid);
    assert_eq!(client_id, terms.client_id);
    assert_eq!(standing.client_id, terms.client_id);
    assert_eq!(standing.athanor, terms.athanor);
    assert_eq!(standing.expires_at, terms.expires_at);
    assert_eq!(
        FromHome::read(&first("standing")),
        Ok(FromHome::Standing(standing))
    );
}

/// An older release is told that it is that, whatever else it says, and whichever way it
/// begins. Nothing else is said so.
#[test]
fn what_opens_a_channel_is_looked_at_for_its_release_first() {
    let mut came = BTreeSet::new();
    for case in vectors("device").cases("openings") {
        let message = value(&case["message"]);
        let (wanted, name) = match case.get("close") {
            Some(close) => (Err(text(close)), &case["name"]),
            None => (Ok(text(&case["opens"])), &case["name"]),
        };
        let opens = FromDevice::opens(&message);
        let said = opens.as_ref().map(FromDevice::kind).map_err(|it| it.name());
        assert_eq!(said, wanted, "{name}");
        if let Ok(opens) = opens {
            let shown = |code: &Secret<String>| code.expose_secret().clone();
            assert_eq!(opens.to_json(&shown), message, "{name}");
        }
        came.insert(wanted);
    }
    let all = [Ok("connect"), Ok("hello"), Ok("renew")];
    let all = all.into_iter().chain([Err("malformed"), Err("too_old")]);
    assert_eq!(came, all.collect());
}

/// What the home asks the device's person, where that is for this very device: its own
/// key, the number that it drew, and the address it went to.
fn is_its(request: &Request, said: &FromDevice, attempt: &FromDevice, at: &Home) -> Json {
    let (FromDevice::Hello(hello), FromDevice::LetIn { attempt }) = (said, attempt) else {
        panic!("{said:?}, {attempt:?}");
    };
    let Purpose::LetIn {
        kid, attempt: its, ..
    } = request.purpose
    else {
        return "purpose".into();
    };
    if request.audience != *at {
        "audience".into()
    } else if kid != hello.kid() {
        "kid".into()
    } else if its != *attempt {
        "attempt".into()
    } else {
        Json::Null
    }
}

/// From the hello to the certificate it is one device, one person and one home, and a
/// message of another in the place of one of these is refused by whoever hears it.
#[test]
fn a_first_admission_is_of_one_device_and_one_person() {
    use FromDevice as Glass;
    use FromHome as AtHome;
    let vectors = vectors("device");
    let all = vectors.section("admission");
    let sign_in = crate::testkit::vectors("sign_in");
    let log: Vec<Value> = sign_in.section("identity")["entries"]
        .as_array()
        .unwrap()
        .iter()
        .map(value)
        .collect();
    let account = State::walk(&log, &Curves).unwrap();
    assert_eq!(account.identifier.to_string(), text(&all["account"]));
    let (at, now) = (home(&all["home"]), integer(&all["now_ms"]));
    let device = key(&sign_in.section("keys")[text(&all["device"])]);

    let steps = all["steps"].as_array().unwrap();
    let said = |nth: usize| {
        assert_eq!(steps[nth]["sender"], "glass", "{nth}");
        FromDevice::read(&value(&steps[nth]["message"])).unwrap()
    };
    let heard = |nth: usize| {
        assert_eq!(steps[nth]["sender"], "home", "{nth}");
        FromHome::read(&value(&steps[nth]["message"])).unwrap()
    };
    assert_eq!(steps.len(), 8);
    let (hello, lets, answer) = (said(0), said(4), said(6));
    let (
        Glass::Hello(first),
        AtHome::SignInRequest(asked),
        Glass::SignInAnswer(proof),
        AtHome::Waits(_),
        AtHome::LetInRequest(request),
        Glass::LetInAnswer(answered),
        AtHome::Admitted {
            client_id,
            certificate,
            standing,
            home_key,
        },
    ) = (
        &hello,
        heard(1),
        said(2),
        heard(3),
        heard(5),
        &answer,
        heard(7),
    )
    else {
        panic!("{steps:?}");
    };
    assert_eq!(first.key, device.verifying_key().to_bytes());
    assert!(matches!(first.admission, Some(Admission::Invitation(_))));
    let came = Came::to(&at, None, first.reads).unwrap();
    assert_eq!(
        hello::verify(&proof, (&asked, &came), &first.key, now, &Curves),
        Ok(())
    );
    assert_eq!(is_its(&request, &hello, &lets, &at), Json::Null);
    let by = answered.verify(&request, &account, &at, now, &Curves);
    assert!(by.is_ok(), "{by:?}");

    // The certificate is of that key, and of whoever that passkey is of.
    let issued = crate::testkit::vectors("device_cert");
    let installation = key(&issued.section("keys")["installation"]);
    let terms = certificate.terms();
    let of = (terms.kid, terms.identifier, terms.head);
    assert_eq!(of, (first.kid(), answered.identifier, account.head));
    assert_eq!(terms.audience, at);
    assert_eq!(*certificate, terms.clone().issue(&installation).unwrap());
    let same = (&client_id, &standing.client_id, standing.expires_at);
    assert_eq!(same, (&terms.client_id, &terms.client_id, terms.expires_at));
    let proof = crate::testkit::vectors("home_proof");
    let known = key(&proof.section("keys")["home_1"]).verifying_key();
    assert_eq!(home_key.as_bytes(), &known.to_bytes());

    for case in all["refused"].as_array().unwrap() {
        let (name, message) = (&case["name"], value(&case["message"]));
        let why: Json = match text(&case["by"]) {
            "glass" => {
                match FromHome::read(&message) {
                    Ok(FromHome::LetInRequest(other)) => {
                        assert_eq!(case["step"], 5);
                        is_its(&other, &hello, &lets, &at)
                    }
                    // Before its person's answer, and before anybody has said who they are.
                    Ok(FromHome::Admitted { .. }) => {
                        assert!(integer(&case["step"]) < 6, "{name}");
                        "unknown_person".into()
                    }
                    other => panic!("{name}: {other:?}"),
                }
            }
            _ => match FromDevice::read(&message) {
                Ok(FromDevice::LetInAnswer(other)) => {
                    assert_eq!(case["step"], 6);
                    let asked = case
                        .get("asked")
                        .map(|it| Request::read(&value(it)).unwrap());
                    let asked = asked.as_ref().unwrap_or(&request);
                    let now = case.get("now_ms").map_or(now, integer);
                    let why = other.verify(asked, &account, &at, now, &Curves);
                    why.map(drop).map_err(Unanswered::name).unwrap_err().into()
                }
                Ok(other) => panic!("{name}: {other:?}"),
                Err(_) => "malformed".into(),
            },
        };
        assert_eq!(why, case["error"], "{name}");
    }
}

fn ways(message: &Json) -> Ways {
    match FromHome::read(&value(message)) {
        Ok(FromHome::Ways(ways)) => ways,
        other => panic!("{other:?}"),
    }
}

#[test]
fn a_device_takes_no_older_ways_none_from_far_ahead_and_none_to_another_home() {
    let vectors = vectors("device");
    let cases = vectors.section("ways_cases");
    assert_eq!(cases.as_object().unwrap().len(), 4);
    for case in cases["next_at"].as_array().unwrap() {
        let at = Ways::next_at(case["last"].as_u64(), integer(&case["now"]));
        assert_eq!(at, integer(&case["at"]), "{case}");
    }
    let proof = crate::testkit::vectors("home_proof");
    let known = &proof.section("keys")[text(&cases["key"])]["public"];
    let known = HomeKey::parse(text(known)).unwrap();
    for case in cases["is_news"].as_array().unwrap() {
        let had = case.get("had").filter(|had| !had.is_null()).map(ways);
        let told = ways(&case["ways"]);
        let is_news = told.is_news(&known, had.as_ref(), integer(&case["now"]));
        assert_eq!(Some(is_news), case["is_news"].as_bool(), "{case}");
    }
}

#[test]
fn a_device_goes_into_a_private_network_where_its_person_went_there() {
    let vectors = vectors("device");
    for case in vectors.section("ways_cases")["open_to"].as_array().unwrap() {
        let told = Ways {
            at: 0,
            addresses: case["addresses"]
                .as_array()
                .unwrap()
                .iter()
                .map(home)
                .collect(),
            link: None,
        };
        let first = home(&case["first"]);
        let goes: Vec<&str> = told.open_to(&first).map(|it| it.as_str()).collect();
        assert_eq!(Json::from(goes), case["goes"], "{case}");
    }
}

#[test]
fn a_way_by_a_link_says_nothing_of_it() {
    for case in vectors("device").cases("messages") {
        if let Some(link) = case["message"]["link"].as_str() {
            let read = FromHome::read(&value(&case["message"])).unwrap();
            assert!(!format!("{read:?}").contains(&link[20..]), "{case}");
        }
    }
}
