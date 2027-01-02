// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `identity.json` and `sign_in.json`, every signature checked on its curve.

use p256::ecdsa::signature::Verifier as _;

use super::grammar::Home;
use super::sign_in::{
    CHALLENGE_BYTES, DeviceAnswer, FragmentRefusal, LIFETIME_MS, MAX_FRAGMENT_BYTES, PasskeyAnswer,
    Purpose, Request, Unanswered, fragment, parse_fragment,
};
use super::*;
use crate::json;
use crate::testkit::{Vectors, integer, text, vectors};

type Json = serde_json::Value;

/// Both curves, as whoever holds a signature checks it.
pub(crate) struct Curves;

impl Verifier for Curves {
    fn ed25519(&self, key: &[u8; 32], message: &[u8], signature: &[u8; 64]) -> bool {
        let signature = ed25519_dalek::Signature::from_bytes(signature);
        ed25519_dalek::VerifyingKey::from_bytes(key)
            .is_ok_and(|key| key.verify_strict(message, &signature).is_ok())
    }

    fn es256(&self, key: &[u8; 65], message: &[u8], signature: &[u8]) -> bool {
        let signature = p256::ecdsa::Signature::from_der(signature);
        let key = p256::ecdsa::VerifyingKey::from_sec1_bytes(key);
        matches!((key, signature), (Ok(key), Ok(signature)) if key.verify(message, &signature).is_ok())
    }

    fn is_point(&self, point: &[u8; 65]) -> bool {
        p256::PublicKey::from_sec1_bytes(point).is_ok()
    }
}

fn value(json: &Json) -> Value {
    json::read(json.to_string().as_bytes()).unwrap()
}

fn values(json: &Json) -> Vec<Value> {
    json.as_array().unwrap().iter().map(value).collect()
}

/// `sha256:` and what `text` says after it, or 32 bytes in base64url.
fn bare(text: &str) -> Digest {
    Digest::from_bytes(b64::decode_url(text).unwrap().try_into().unwrap())
}

fn point(key: &Json) -> [u8; 65] {
    bytes(&value(&key["public"])).unwrap()
}

/// The field a refusal names, where it names one.
fn field(why: &Invalid) -> Option<String> {
    match why {
        Invalid::UnknownField(name) => Some(name.clone()),
        Invalid::MissingField(name) => Some((*name).to_owned()),
        Invalid::InvalidField(name) => Some(name.clone().into_owned()),
        Invalid::WrongProtocol | Invalid::TooLarge | Invalid::UnknownKind(_) => None,
    }
}

#[test]
fn identity_bounds() {
    let vectors = vectors("identity");
    vectors.assert_sections(
        &[
            "protocol",
            "prefix",
            "kinds",
            "max_entry_bytes",
            "max_keys",
            "max_recovery",
            "directory",
            "entries",
            "chains",
            "identifiers",
            "user_ids",
            "keys",
            "webauthn",
        ],
        // A recovery key made from its seed, which no home holds.
        &["kits"],
    );
    assert_eq!(vectors.section("protocol"), PROTOCOL);
    assert_eq!(vectors.section("prefix"), Identifier::PREFIX);
    assert_eq!(vectors.texts("kinds"), KINDS);
    assert_eq!(vectors.section("max_entry_bytes"), MAX_ENTRY_BYTES);
    assert_eq!(vectors.section("max_keys"), MAX_KEYS);
    assert_eq!(vectors.section("max_recovery"), MAX_RECOVERY);
    let directory = text(vectors.section("directory"));
    assert_eq!(Address::parse(directory).unwrap().as_str(), directory);
}

#[test]
fn identity_entries() {
    let vectors = vectors("identity");
    let mut read = 0;
    for (name, case) in vectors.section("entries").as_object().unwrap() {
        let json = value(&case["entry"]);
        // One that is none of the protocol's is refused in its chain.
        let Ok(entry) = Entry::read(&json) else {
            continue;
        };
        read += 1;
        assert_eq!(entry.to_json(), json, "{name}");
        assert_eq!(entry.hash().to_string(), text(&case["hash"]), "{name}");
        let kind = text(&case["entry"]["kind"]);
        assert_eq!(entry.change.kind(), kind, "{name}");
        // Signed by the key the case names, or by none it holds.
        if let (Some(signer), Some(Signature::Ed25519(signature))) =
            (case["signer"].as_str(), &entry.signature)
        {
            let key = bytes(&value(&vectors.section("keys")[signer]["public"])).unwrap();
            let message = entry.signing_bytes();
            assert!(
                Curves.ed25519(&key, message.as_bytes(), signature),
                "{name}"
            );
        }
    }
    assert!(read > 40, "{read} entries");
}

#[test]
fn identity_chains() {
    let vectors = vectors("identity");
    let entries = vectors.section("entries");
    for case in vectors.cases("chains") {
        let log: Vec<Value> = case["entries"]
            .as_array()
            .unwrap()
            .iter()
            .map(|name| value(&entries[text(name)]["entry"]))
            .collect();
        let walked = State::walk(&log, &Curves);
        let Some(error) = case.get("error") else {
            let state = walked.unwrap_or_else(|why| panic!("{}: {why:?}", case["name"]));
            let expected = value(&case["state"]);
            assert_eq!(state.to_json(), expected, "{}", case["name"]);
            assert_eq!(State::read(&expected), Ok(state), "{}", case["name"]);
            continue;
        };
        let Broken { index, why } = walked.expect_err(text(&case["name"]));
        assert_eq!(index as u64, integer(&error["index"]), "{}", case["name"]);
        assert_eq!(why.name(), text(&error["reason"]), "{}", case["name"]);
        let (named, kind) = match &why {
            Unfollowed::Invalid(Invalid::UnknownKind(kind)) => (None, Some(kind.clone())),
            Unfollowed::Invalid(why) => (field(why), None),
            Unfollowed::Empty
            | Unfollowed::NotGenesis
            | Unfollowed::UnexpectedGenesis
            | Unfollowed::BrokenLink
            | Unfollowed::WrongSigner
            | Unfollowed::DuplicateKey => (None, None),
        };
        let said = |member: &str| error.get(member).and_then(Json::as_str);
        assert_eq!(named.as_deref(), said("field"), "{}", case["name"]);
        assert_eq!(kind.as_deref(), said("kind"), "{}", case["name"]);
    }
    assert_eq!(
        State::walk(&[], &Curves).unwrap_err().why,
        Unfollowed::Empty
    );
}

#[test]
fn identity_names() {
    let vectors = vectors("identity");
    for (whose, case) in vectors.section("identifiers").as_object().unwrap() {
        let identifier = Identifier::parse(text(&case["identifier"])).unwrap();
        assert_eq!(identifier.to_string(), text(&case["identifier"]));
        assert_eq!(identifier.user_id(), text(&case["user_id"]));
        assert_eq!(
            Identifier::from_user_id(text(&case["user_id"])),
            Some(identifier)
        );
        let genesis = &vectors.section("entries")[format!("{whose}_genesis")];
        let hash = Entry::read(&value(&genesis["entry"])).unwrap().hash();
        assert_eq!(identifier, Identifier(hash), "{whose}");
    }
    let refused = vectors.section("user_ids");
    for name in refused["refused_identifiers"].as_array().unwrap() {
        assert_eq!(Identifier::parse(text(name)), None, "{name}");
    }
    for name in refused["refused_user_ids"].as_array().unwrap() {
        assert_eq!(Identifier::from_user_id(text(name)), None, "{name}");
    }
    for (name, key) in vectors.section("keys").as_object().unwrap() {
        let public = b64::decode_url(text(&key["public"])).unwrap();
        assert_eq!(Digest::of(&public).to_string(), text(&key["kid"]), "{name}");
    }
}

#[test]
fn identity_assertions() {
    let vectors = vectors("identity");
    for case in vectors.cases("webauthn") {
        let assertion = Assertion::read(&value(&case["assertion"])).unwrap();
        assert_eq!(assertion.to_json(), value(&case["assertion"]));
        let origin = Home::parse(text(&case["origin"])).unwrap();
        assert_eq!(origin.host(), text(&case["rp_id"]));
        let key = point(&vectors.section("keys")[text(&case["key"])]);
        let checked = assertion.verify(&key, &bare(text(&case["challenge"])), &origin, &Curves);
        let expected = match case.get("error") {
            Some(error) => Err(text(error)),
            None => Ok(()),
        };
        assert_eq!(
            checked.map_err(|why| why.name()),
            expected,
            "{}",
            case["name"]
        );
    }
}

fn requests(vectors: &Vectors) -> Vec<(&'static str, Request, &'static Json)> {
    vectors
        .section("requests")
        .as_object()
        .unwrap()
        .iter()
        .map(|(name, case)| {
            let read = Request::read(&value(&case["request"]));
            (name.as_str(), read.unwrap(), case)
        })
        .collect()
}

#[test]
fn sign_in_requests() {
    let vectors = vectors("sign_in");
    vectors.assert_sections(
        &[
            "protocol",
            "purposes",
            "challenge_bytes",
            "lifetime_ms",
            "max_fragment_bytes",
            "directory",
            "home",
            "identity",
            "keys",
            "requests",
            "request_refusals",
            "answers",
            "answer_refusals",
            "fragments",
            "verify",
            "apart",
            "shown",
        ],
        &[],
    );
    assert_eq!(vectors.section("protocol"), sign_in::PROTOCOL);
    assert_eq!(vectors.section("challenge_bytes"), CHALLENGE_BYTES);
    assert_eq!(vectors.section("lifetime_ms"), LIFETIME_MS);
    assert_eq!(vectors.section("max_fragment_bytes"), MAX_FRAGMENT_BYTES);
    assert_eq!(vectors.texts("purposes"), ["sign_in", "confirm", "let_in"]);

    let read = requests(&vectors);
    let mut names: Vec<_> = read.iter().map(|(name, ..)| *name).collect();
    names.sort_unstable();
    let all = [
        "another_sign_in",
        "confirm",
        "let_in",
        "let_in_back",
        "let_in_by_link",
        "sign_in",
    ];
    assert_eq!(names, all);
    for (name, request, case) in &read {
        assert_eq!(request.to_json(), value(&case["request"]), "{name}");
        assert_eq!(request.digest(), bare(text(&case["digest"])), "{name}");
        let carried = text(&vectors.section("fragments")["requests"][*name]);
        assert_eq!(fragment(&request.to_json()), carried, "{name}");
        assert_eq!(parse_fragment(carried), Ok(request.to_json()), "{name}");
    }

    for case in vectors.cases("request_refusals") {
        let why = Request::read(&value(&case["request"])).unwrap_err();
        assert_eq!(why.name(), text(&case["error"]), "{}", case["name"]);
        let named = case.get("field").and_then(Json::as_str);
        assert_eq!(field(&why).as_deref(), named, "{}", case["name"]);
    }
}

#[test]
fn sign_in_carries_the_record_it_confirms() {
    let vectors = vectors("sign_in");
    let confirmation = crate::testkit::vectors("confirmation");
    let read = requests(&vectors);
    let (_, bare, _) = read.iter().find(|(name, ..)| *name == "confirm").unwrap();
    let Purpose::Confirm { subject, .. } = bare.purpose else {
        panic!("{bare:?}")
    };
    let with = |members: &[(&str, Json)]| {
        let Value::Object(mut request) = bare.to_json() else {
            panic!("a request is an object")
        };
        for (name, json) in members {
            request.insert((*name).to_owned(), value(json));
        }
        Request::read(&Value::Object(request))
    };
    let record = confirmation.section("record");
    let title = Json::from("Keep a key");
    let carried = with(&[("record", record.clone()), ("title", title.clone())]).unwrap();
    let Purpose::Confirm {
        record: Some(shown),
        title: Some(_),
        ..
    } = &carried.purpose
    else {
        panic!("{carried:?}")
    };
    assert_eq!(shown.digest(), subject);
    assert_eq!(
        with(&[("record", record.clone())]),
        Err(Invalid::MissingField("title"))
    );
    let other = &confirmation.cases("variations")[0]["record"];
    assert_eq!(
        with(&[("record", other.clone()), ("title", title)]),
        Err(Invalid::field("record"))
    );
}

#[test]
fn sign_in_fragments() {
    let vectors = vectors("sign_in");
    let fragments = vectors.section("fragments");
    for (name, carried) in fragments["answers"].as_object().unwrap() {
        let answer = &vectors.section("answers")[name]["answer"];
        assert_eq!(fragment(&value(answer)), text(carried), "{name}");
        assert_eq!(parse_fragment(text(carried)), Ok(value(answer)), "{name}");
    }
    for case in fragments["parse"].as_array().unwrap() {
        let carried = match case.get("repeat") {
            Some(repeat) => {
                text(&repeat["char"]).repeat(usize::try_from(integer(&repeat["length"])).unwrap())
            }
            None => text(&case["fragment"]).to_owned(),
        };
        assert_eq!(
            parse_fragment(&carried).map_err(FragmentRefusal::name),
            Err(text(&case["error"])),
            "{}",
            case["name"]
        );
    }
}

/// An answer of whichever kind, as a home reads it.
enum Answer {
    Passkey(PasskeyAnswer),
    Device(DeviceAnswer),
}

fn answer(kind: &Json, json: &Json) -> Result<Answer, Invalid> {
    let json = value(json);
    match text(kind) {
        "device" => DeviceAnswer::read(&json).map(Answer::Device),
        "passkey" => PasskeyAnswer::read(&json).map(Answer::Passkey),
        other => panic!("{other}"),
    }
}

#[test]
fn sign_in_answers() {
    let vectors = vectors("sign_in");
    for (name, case) in vectors.section("answers").as_object().unwrap() {
        let json = value(&case["answer"]);
        let written = match answer(&case["kind"], &case["answer"]).unwrap() {
            Answer::Device(answer) => answer.to_json(),
            Answer::Passkey(answer) => answer.to_json(),
        };
        assert_eq!(written, json, "{name}");
    }
    for case in vectors.cases("answer_refusals") {
        let why = answer(&case["kind"], &case["answer"])
            .map(drop)
            .unwrap_err();
        assert_eq!(why.name(), text(&case["error"]), "{}", case["name"]);
        let named = case.get("field").and_then(Json::as_str);
        assert_eq!(field(&why).as_deref(), named, "{}", case["name"]);
    }
}

/// What a passkey signed for one thing is good for no other, whoever brings it where.
#[test]
fn each_thing_that_a_passkey_signs_is_apart() {
    let vectors = vectors("sign_in");
    let public = &vectors.section("keys")["passkey_1"]["public"];
    let point = crate::b64::decode_url(text(public)).unwrap();
    let point: [u8; 65] = point.try_into().unwrap();
    let directory = Address::parse(text(vectors.section("directory"))).unwrap();
    let all = vectors.cases("apart");
    assert_eq!(all.len(), 6);
    for made in all {
        let assertion = web_authn::Assertion::read(&value(&made["assertion"])).unwrap();
        for asked in all {
            let digest = Digest::of(text(&asked["text"]).as_bytes());
            assert_eq!(digest, bare(text(&asked["digest"])), "{}", asked["name"]);
            let came = assertion.verify(&point, &digest, &directory.home(), &Curves);
            let came = came.map_err(|why| why.name());
            let wanted = if made["name"] == asked["name"] {
                Ok(())
            } else {
                Err("wrong_challenge")
            };
            assert_eq!(came, wanted, "{} for {}", made["name"], asked["name"]);
        }
    }
}

#[test]
fn sign_in_verify() {
    let vectors = vectors("sign_in");
    let log = values(&vectors.section("identity")["entries"]);
    let account = State::walk(&log, &Curves).unwrap();
    assert_eq!(
        account.identifier.to_string(),
        text(&vectors.section("identity")["identifiers"]["alice"])
    );
    assert_eq!(
        account.directory.as_str(),
        text(vectors.section("directory"))
    );
    let requests = requests(&vectors);
    for case in vectors.cases("verify") {
        let (_, request, _) = requests
            .iter()
            .find(|(name, ..)| case["request"] == *name)
            .unwrap();
        let home = Home::parse(text(&case["home"])).unwrap();
        let now = integer(&case["now_ms"]);
        let given = &vectors.section("answers")[text(&case["answer"])];
        let checked =
            match answer(&given["kind"], &given["answer"]).unwrap() {
                Answer::Device(answer) => {
                    let key = &vectors.section("keys")[text(&case["key"])]["public"];
                    let key = bytes(&value(key)).unwrap();
                    answer.verify(request, &key, &home, now, &Curves)
                }
                Answer::Passkey(answer) => answer
                    .verify(request, &account, &home, now, &Curves)
                    .map(|key| {
                        let listed = account.passkey(&answer.credential_id).unwrap();
                        assert_eq!(key, listed);
                    }),
            };
        let expected = match case.get("error") {
            Some(error) => Err(text(error)),
            None => Ok(()),
        };
        assert_eq!(
            checked.map_err(Unanswered::name),
            expected,
            "{}",
            case["name"]
        );
    }
}

/// An account whose passkey somebody has who writes as much by it as the
/// directory takes, each entry as long as one may be, and whose recovery code
/// then writes as much as is left: what the directory serves of it is read
/// whole, and the code opens it.
#[test]
fn a_log_as_long_as_one_goes_is_read_and_recovered() {
    use p256::ecdsa::signature::Signer as _;
    use serde_json::json;

    let wire = vectors("directory_wire");
    let (keys, limits) = (wire.section("keys"), wire.section("limits"));
    let entry = |name: &str| -> Json {
        serde_json::from_str(text(&wire.section("entries")[name])).unwrap()
    };
    let (genesis, added) = (entry("genesis-alice"), entry("add-passkey"));
    let secret = |whose: &str, part: &str| -> [u8; 32] {
        let bytes = b64::decode_url(text(&keys[whose][part])).unwrap();
        bytes.try_into().unwrap()
    };
    let passkey = secret("alice-passkey", "private").into();
    let passkey = p256::ecdsa::SigningKey::from_bytes(&passkey).unwrap();
    let recovery = ed25519_dalek::SigningKey::from_bytes(&secret("alice-recovery", "seed"));
    let origin = Home::parse("https://dir.test").unwrap();

    let canonical = |entry: &Json| crate::jcs::canonical(&value(entry)).unwrap();
    let digest = |entry: &Json| Digest::of(canonical(entry).as_bytes());
    let asserts = |entry: &Json, padding: usize| {
        let client = json!({
            "type": "webauthn.get",
            "challenge": b64::encode_url(digest(entry).as_bytes()),
            "origin": origin.as_str(),
            "other": "x".repeat(padding),
        });
        let client = client.to_string();
        let mut data = Digest::of(origin.host().as_bytes()).as_bytes().to_vec();
        data.extend([5, 0, 0, 0, 7]);
        let over = [data.as_slice(), Digest::of(client.as_bytes()).as_bytes()].concat();
        let signature: p256::ecdsa::Signature = passkey.sign(&over);
        let mut signed = entry.clone();
        signed["sig"] = json!({
            "authenticator_data": b64::encode_url(&data),
            "client_data": b64::encode_url(client.as_bytes()),
            "signature": b64::encode_url(signature.to_der().as_bytes()),
        });
        signed
    };
    let recovers = |entry: &Json, padding: usize| {
        let mut signed = entry.clone();
        for key in signed["keys"].as_array_mut().unwrap().iter_mut().take(4) {
            key["credential_id"] = b64::encode_url(&vec![0; 1 + padding / 4]).into();
        }
        let signature = recovery.sign(canonical(&signed).as_bytes());
        signed["sig"] = b64::encode_url(&signature.to_bytes()).into();
        signed
    };

    let mut log = vec![genesis.clone(), added.clone()];
    let mut size: usize = log.iter().map(|it| canonical(it).len()).sum();
    // Puts entries of one signer's after the log until `most` takes no more.
    let fill = |log: &mut Vec<Json>,
                size: &mut usize,
                most: &Json,
                signs: &dyn Fn(&Json, usize) -> Json,
                made: &dyn Fn(usize) -> Json| {
        loop {
            let (mut entry, seq) = (made(log.len()), log.len());
            entry["protocol"] = PROTOCOL.into();
            entry["seq"] = seq.into();
            entry["at"] = (1_790_000_000_000_u64 + seq as u64).into();
            entry["prev"] = digest(log.last().unwrap()).to_string().into();
            let room = MAX_ENTRY_BYTES - canonical(&signs(&entry, 0)).len();
            let entry = signs(&entry, (room * 3 / 4).saturating_sub(8));
            let bytes = canonical(&entry).len();
            assert!(
                (MAX_ENTRY_BYTES - 64..=MAX_ENTRY_BYTES).contains(&bytes),
                "{bytes}"
            );
            if (*size + bytes) as u64 > integer(&most["bytes"]) {
                return;
            }
            *size += bytes;
            log.push(entry);
        }
    };
    let (own, other) = (&added["key"], &keys["alice-passkey-2"]);
    let kid = |key: &Json| Digest::of(&b64::decode_url(text(&key["public"])).unwrap()).to_string();
    let listed = |key: &Json| {
        json!({
            "alg": "es256", "kind": "passkey", "kid": kid(key),
            "pub": key["public"], "credential_id": key["credential_id"],
        })
    };
    fill(
        &mut log,
        &mut size,
        &limits["by_passkey"],
        &asserts,
        &|seq| match seq % 2 {
            0 => json!({"kind": "add_key", "signer": own["kid"], "key": listed(other)}),
            _ => json!({"kind": "remove_key", "signer": own["kid"], "kid": kid(other)}),
        },
    );
    let by_passkey = log.len();
    let many: Vec<_> = (0..48)
        .map(|n| listed(&keys[format!("page-key-{n:02}")]))
        .collect();
    fill(&mut log, &mut size, limits, &recovers, &|_| {
        json!({
            "kind": "recover", "signer": genesis["signer"],
            "recovery": genesis["recovery"], "keys": many,
        })
    });
    assert!(
        by_passkey > 60 && log.len() > by_passkey + 60,
        "{}",
        log.len()
    );

    // As the directory serves it: in pages of 100 entries and 64 KiB.
    let account = digest(&genesis).to_string().replace("sha256:", "per_");
    let (mut pages, mut asked) = (super::directory::Pages::new(&account, 0), 0);
    let read = loop {
        asked += 1;
        let from = usize::try_from(pages.from()).unwrap();
        let (mut to, mut used) = (from, 0);
        while to < log.len() && to - from < 100 {
            used += canonical(&log[to]).len() + 1;
            if to > from && used > 64 * 1024 - 1024 {
                break;
            }
            to += 1;
        }
        let next = if to < log.len() {
            json!(to - 1)
        } else {
            Json::Null
        };
        let page = json!({
            "identifier": account, "from": from, "entries": log[from..to], "next": next,
            "head": digest(log.last().unwrap()).to_string(), "length": log.len(),
        });
        match pages.take(page.to_string().as_bytes()).expect("a page") {
            super::directory::Came::Part(part) => pages = part,
            super::directory::Came::Whole(all) => break all,
        }
    };
    assert!((33..=64).contains(&asked), "{asked} pages");
    let state = State::walk(&read, &Curves).unwrap();
    assert_eq!(
        (state.seq as usize, state.keys.len()),
        (log.len() - 1, many.len())
    );
    let filled = State::walk(&read[..by_passkey], &Curves).unwrap();
    assert!(
        filled
            .recovery
            .contains(&recovery.verifying_key().to_bytes())
    );
}

/// Each encoding that is refused is one of a point of small order, as the
/// curve's own library says, and it knows of no other.
#[test]
fn a_point_of_small_order_is_no_key_of_an_account() {
    use ed25519_dalek::VerifyingKey;
    for point in SMALL_ORDER {
        for sign in [0x00, 0x80] {
            let mut key = point;
            key[31] |= sign;
            assert!(is_small_order(&key));
            assert!(VerifyingKey::from_bytes(&key).is_ok_and(|key| key.is_weak()));
        }
    }
    for seed in 0..32 {
        let key = ed25519_dalek::SigningKey::from_bytes(&[seed; 32]).verifying_key();
        assert!(!is_small_order(key.as_bytes()) && !key.is_weak());
    }
}
