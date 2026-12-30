// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::collections::BTreeSet;

use hmac::{Hmac, KeyInit as _, Mac as _};
use prima::chat::{Button, ChatVerdict, Inbound, Press, Said};
use prima::dest::{Destination, Scheme, Target};
use prima::testkit::chat::{Transcript, done, names};
use prima::{CardId, StandingId};

use super::*;

const TRANSCRIPTS: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/transcripts");

const ROBIN: &str = "12025550143";
const KIM: &str = "12025550144";
/// Someone who goes by a name, and has no number to be known by.
const NAMELESS: &str = "US.10000000000000000002";

fn bridge() -> WhatsApp {
    WhatsApp::new(Base::parse(API.to_owned()).unwrap())
}

fn transcript(name: &str) -> Transcript {
    Transcript::read(TRANSCRIPTS, name)
}

fn press(verdict: ChatVerdict) -> Press {
    Press {
        channel: StandingId::parse("std_01a09fee-045b-770b-b745-a62792bb8799").unwrap(),
        card: CardId::parse("card_01a09fee-045b-770b-b745-a62792bb8798").unwrap(),
        revision: 3,
        verdict,
    }
}

fn said(whom: &str, message: u32, said: Said) -> Pushed {
    Pushed::Said(Inbound {
        chat: format!("100000000000002:{whom}"),
        user: whom.to_owned(),
        message: format!("wamid.MADEUP{message:023}"),
        said,
    })
}

fn wrote(whom: &str, message: u32, text: &str) -> Pushed {
    said(whom, message, Said::Text(text.to_owned()))
}

/// What each transcript that has a delivery hands on, of all of them.
fn posted() -> Vec<(&'static str, Vec<Pushed>)> {
    let water = || wrote(ROBIN, 5, "Remind me to water the plants");
    vec![
        ("pair-with-code", vec![wrote(ROBIN, 1, "K7QM2XWP9R")]),
        (
            "pair-from-a-person-with-no-number",
            vec![wrote(NAMELESS, 2, "K7QM2XWP9R")],
        ),
        (
            "text-and-reply",
            vec![wrote(ROBIN, 3, "What is on my calendar tomorrow?")],
        ),
        ("redelivered-push", vec![water(), water()]),
        (
            "button-pressed",
            vec![said(ROBIN, 8, Said::Pressed(press(ChatVerdict::AllowOnce)))],
        ),
        (
            "several-messages-in-one-push",
            vec![
                wrote(ROBIN, 9, "First this"),
                wrote(ROBIN, 10, "and then this"),
                wrote(KIM, 12, "Is the café open? ☕"),
            ],
        ),
        ("signed-push", vec![wrote(ROBIN, 14, "Meet at 5")]),
        (
            "refused-outside-the-service-window-later",
            vec![Pushed::Undelivered(format!("wamid.MADEUP{:023}", 131))],
        ),
        ("refused-undeliverable", vec![]),
        ("only-delivery-statuses", vec![]),
        ("ignored-another-field", vec![]),
        ("ignored-changed-number", vec![]),
        ("ignored-deleted-message", vec![]),
        ("ignored-document", vec![]),
        ("ignored-edited-message", vec![]),
        ("ignored-error-notice", vec![]),
        ("ignored-message-from-the-business", vec![]),
        ("ignored-message-in-a-group", vec![]),
        ("ignored-picture", vec![]),
        ("ignored-reaction", vec![]),
        ("ignored-unsupported-message", vec![]),
    ]
}

/// Whom each transcript of something the bot says writes to, what comes of
/// it, and its buttons.
fn outgoing() -> Vec<(&'static str, &'static str, Result<u32, BridgeError>)> {
    use BridgeError::{CannotWriteNow, Malformed, Unauthorized, Unavailable};
    vec![
        ("pair-with-code", ROBIN, Ok(101)),
        ("pair-from-a-person-with-no-number", NAMELESS, Ok(102)),
        ("text-and-reply", ROBIN, Ok(103)),
        ("reply-with-formatting-characters", ROBIN, Ok(104)),
        ("card-with-buttons", ROBIN, Ok(106)),
        ("refused-undeliverable", ROBIN, Ok(130)),
        ("refused-outside-the-service-window-later", ROBIN, Ok(131)),
        (
            "refused-outside-the-service-window",
            ROBIN,
            Err(CannotWriteNow),
        ),
        ("refused-bad-token", ROBIN, Err(Unauthorized)),
        ("refused-malformed", ROBIN, Err(Malformed)),
        ("refused-rate-limited", ROBIN, Err(Unavailable)),
        ("refused-too-many-to-one-person", ROBIN, Err(Unavailable)),
        ("refused-server-error", ROBIN, Err(Unavailable)),
    ]
}

/// Those that are the home's own to answer, and no bridge's: what they say
/// is asked before a message comes, or refused before one is read.
const OF_THE_HOME: [&str; 3] = [
    "signed-push-with-one-byte-changed",
    "verify-handshake",
    "verify-handshake-refused",
];

#[test]
fn every_transcript_is_gone_through() {
    let gone_through: BTreeSet<_> = posted()
        .into_iter()
        .map(|(name, _)| name)
        .chain(outgoing().into_iter().map(|(name, ..)| name))
        .chain(OF_THE_HOME)
        .map(str::to_owned)
        .collect();
    let there: BTreeSet<_> = names(TRANSCRIPTS).into_iter().collect();
    assert_eq!(there, gone_through);
}

#[test]
fn whatever_is_for_a_chat_is_handed_on_in_its_order_and_nothing_else_is() {
    let bridge = bridge();
    for (name, wanted) in posted() {
        let pushes = transcript(name).pushes();
        assert!(!pushes.is_empty(), "{name}");
        let read = pushes
            .iter()
            .map(|(_, raw)| bridge.parse_push(raw).unwrap());
        assert_eq!(read.collect::<Vec<_>>().concat(), wanted, "{name}");
    }
}

/// Each delivery is signed where this bridge says a signature is, over the
/// very bytes that were posted.
#[test]
fn a_delivery_is_signed_where_it_is_said_to_be() {
    let Transport::Webhook(Signed { header, prefix }) = bridge().transport() else {
        panic!("Meta posts what is written")
    };
    let signs = |secret: &str, headers: &serde_json::Value, body: &[u8]| {
        let signature = headers[header].as_str().unwrap();
        let signature = signature.strip_prefix(prefix).unwrap();
        let mut mac = Hmac::<sha2::Sha256>::new_from_slice(secret.as_bytes()).unwrap();
        mac.update(body);
        let mac = mac.finalize().into_bytes();
        signature == mac.iter().map(|b| format!("{b:02x}")).collect::<String>()
    };
    let all = names(TRANSCRIPTS);
    let mut signed = 0;
    for name in &all {
        let transcript = transcript(name);
        for (headers, raw) in transcript.pushes() {
            let is_changed = name == "signed-push-with-one-byte-changed";
            let secret = transcript.signed_with().expect("it says what signed it");
            assert_eq!(signs(secret, &headers, &raw.body), !is_changed, "{name}");
            signed += 1;
        }
    }
    assert!(signed > 20, "{signed}");
}

#[test]
fn what_the_bot_says_is_sent_as_it_is_and_what_is_refused_is_told_apart() {
    for (name, whom, wanted) in outgoing() {
        let played = transcript(name).of(|url| url.ends_with("/messages"));
        let asked = &played.bodies()[0];
        let is_card = asked["type"] == "interactive";
        let text = if is_card {
            asked["interactive"]["body"]["text"].as_str().unwrap()
        } else {
            asked["text"]["body"].as_str().unwrap()
        };
        // What the gateway has apart is one text by the time it is sent.
        let link = "https://assistant.example/cards/7Q2M";
        let (body, link) = match text.strip_suffix(&format!("\n{link}")) {
            Some(body) => (body, Some(link.to_owned())),
            None => (text, None),
        };
        assert_eq!(link.is_some(), is_card);
        let button = |(label, verdict)| Button {
            label,
            press: press(verdict),
        };
        let buttons = [
            ("Deny", ChatVerdict::Deny),
            ("Cancel", ChatVerdict::Cancel),
            ("Allow once", ChatVerdict::AllowOnce),
        ];
        let out = Outbound {
            chat: format!("100000000000002:{whom}"),
            body: body.to_owned(),
            buttons: buttons
                .into_iter()
                .filter(|_| is_card)
                .map(button)
                .collect(),
            link,
        };
        let played = played.plays(&bridge());
        let sent = played.sends(&bridge(), out).map(|sent| sent.message);
        let wanted = wanted.map(|id| format!("wamid.MADEUP{id:023}"));
        assert_eq!(sent, wanted, "{name}");
        played.is_over();
    }
}

#[test]
fn a_delivery_that_is_none_of_metas_is_malformed_and_one_with_nothing_is_empty() {
    let read = |body: &str| {
        let body = body.as_bytes().to_vec();
        bridge().parse_push(&RawPush { body })
    };
    for body in [
        "",
        "[]",
        "{}",
        r#"{"object":"page","entry":[]}"#,
        "not json",
    ] {
        assert_eq!(read(body), Err(BridgeError::Malformed), "{body}");
    }
    // Whatever shape a part of it has that nobody knows holds back none of
    // the others.
    let strange = r#"{"object":"whatsapp_business_account","entry":[7,{"changes":"none"},
        {"changes":[{"field":"messages"},{"field":"messages","value":{"messages":[{}]}},
        {"field":"messages","value":{"metadata":{"phone_number_id":"1"},"messages":[null,
        {"from":"2","id":"w","type":"text","text":{"body":""}},
        {"from":"2","id":"w","type":"interactive","interactive":{"button_reply":{"id":"x"}}},
        {"from":"2","id":"w","type":"text","text":{"body":"Hi"}}]}}]}]}"#;
    let [Pushed::Said(one)] = &read(strange).unwrap()[..] else {
        panic!("one message is one")
    };
    assert_eq!(
        (&*one.chat, &one.said),
        ("1:2", &Said::Text("Hi".to_owned()))
    );
}

#[test]
fn a_chat_is_named_by_a_number_of_the_business_and_a_person() {
    assert_eq!(wire::parties("1:2"), Some(("1", "2")));
    assert_eq!(wire::parties("1:US.2"), Some(("1", "US.2")));
    for chat in ["", "1", "1:", ":2", "../1:2", "1/2:3", "x:2"] {
        assert_eq!(wire::parties(chat), None, "{chat}");
    }
}

/// Numbers Meta gives for a failure go before the status it comes with.
#[test]
fn a_failure_is_told_apart_by_its_number() {
    use BridgeError::{CannotWriteNow, Malformed, Unauthorized, Unavailable};
    let sent = |status, body: &str| {
        let body = body.as_bytes().to_vec();
        wire::sent(&prima::chat::BridgeResponse { status, body })
    };
    let failed = |code: u32| format!(r#"{{"error":{{"code":{code},"message":"between us"}}}}"#);
    for (code, why) in [
        (131_047, CannotWriteNow),
        (0, Unauthorized),
        (10, Unauthorized),
        (200, Unauthorized),
        (299, Unauthorized),
        (4, Unavailable),
        (131_048, Unavailable),
        (100, Malformed),
        (131_026, Malformed),
    ] {
        for status in [400, 403] {
            assert_eq!(sent(status, &failed(code)), Err(why), "{code} {status}");
        }
    }
    for (status, body, why) in [
        (401, "", Unauthorized),
        (429, "", Unavailable),
        (503, "<html>", Unavailable),
        (302, "", Malformed),
        (200, "", Malformed),
        (200, r#"{"messages":[]}"#, Malformed),
    ] {
        assert_eq!(sent(status, body), Err(why), "{status}");
    }
}

#[test]
fn it_is_a_bridge_the_gateway_can_hold_and_is_asked_for_nothing() {
    let bridge: Box<dyn ChatBridge> = Box::new(bridge());
    assert_eq!(bridge.platform(), Platform::WhatsApp);
    let played = Transcript::of_steps("nothing", &serde_json::json!([])).plays(&*bridge);
    assert_eq!(played.carries(&*bridge, None), Err(BridgeError::Malformed));
    assert_eq!(done(async { 1 }), 1);
}

/// The number a message is sent from is in its path, and no pairing knows it:
/// a token that may go to one number alone is not one for every other.
#[test]
fn it_needs_a_token_that_may_go_where_it_sends_any_number_s_messages() {
    let needs = bridge().needs();
    let [
        Need {
            with,
            to,
            placement,
        },
    ] = &needs[..]
    else {
        panic!("it has one token")
    };
    assert_eq!(*with, Credential::Bot);
    assert_eq!(placement.as_str(), "authorization: Bearer {}");
    let mut to_value = serde_json::to_value(to).unwrap();
    assert_eq!(to_value["hosts"], serde_json::json!(["graph.facebook.com"]));
    assert_eq!(to_value["methods"], serde_json::json!(["POST"]));
    let mut bound = |paths: &[&str]| -> Destination {
        to_value["paths"] = serde_json::json!(paths);
        serde_json::from_value(to_value.clone()).unwrap()
    };
    let sent = Target {
        scheme: Scheme::Https,
        host: "graph.facebook.com",
        port: 443,
        method: Method::Post,
        path: "/v27.0/100000000000002/messages",
    };
    for paths in [&["/v27.0"][..], &["/"], &[]] {
        let bound = bound(paths);
        assert!(to.is_within(&bound) && bound.covers(&sent), "{paths:?}");
    }
    for path in ["/v27.0/0/messages", "/v27.0/0", "/v21.0", "/v27"] {
        let bound = bound(&[path]);
        assert!(!to.is_within(&bound) && !bound.covers(&sent), "{path}");
    }
}
