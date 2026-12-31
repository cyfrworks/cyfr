// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::collections::BTreeSet;

use prima::chat::{Button, ChatVerdict, Inbound, Press, Said};
use prima::testkit::chat::{Transcript, names};
use prima::{CardId, StandingId};
use serde_json::json;

use super::*;

const TRANSCRIPTS: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/transcripts");

const ROBIN: (&str, &str) = ("D0MADEUP03", "U0MADEUP02");

fn bridge() -> Slack {
    Slack::new(Base::parse(API.to_owned()).unwrap())
}

fn transcript(name: &str) -> Transcript {
    Transcript::read(TRANSCRIPTS, name)
}

fn is_message(url: &str) -> bool {
    url.ends_with("/api/chat.postMessage")
}

fn press(verdict: ChatVerdict) -> Press {
    Press {
        channel: StandingId::parse("std_01a09fee-045b-770b-b745-a62792bb8799").unwrap(),
        card: CardId::parse("card_01a09fee-045b-770b-b745-a62792bb8798").unwrap(),
        revision: 3,
        verdict,
    }
}

fn wrote(message: &str, text: &str) -> Inbound {
    said(message, Said::Text(text.to_owned()))
}

fn said(message: &str, said: Said) -> Inbound {
    let (chat, user) = ROBIN;
    Inbound {
        chat: chat.to_owned(),
        user: user.to_owned(),
        message: message.to_owned(),
        said,
    }
}

fn text(body: &str) -> Outbound {
    Outbound {
        chat: ROBIN.0.to_owned(),
        body: body.to_owned(),
        buttons: Vec::new(),
        link: None,
    }
}

/// What a bridge does that is told to carry the bot: it connects, and then
/// comes what `name` has.
fn carries(name: &str) -> (Vec<Inbound>, Result<(), BridgeError>) {
    let played = transcript("connect-and-hello").then(transcript(name).without(is_message));
    let played = played.plays(&bridge());
    let ended = played.carries(&bridge(), None);
    played.is_over();
    assert!(played.kept.lock().unwrap().is_empty(), "{name}");
    (played.took(), ended)
}

fn sends(name: &str, out: Outbound) -> Result<Delivered, BridgeError> {
    let played = transcript(name).of(is_message).plays(&bridge());
    let sent = played.sends(&bridge(), out);
    played.is_over();
    sent
}

/// What each transcript of something that comes in has for a person, and how
/// it ends. `Ended` is the end of the transcript.
fn incoming() -> Vec<(&'static str, Vec<Inbound>, BridgeError)> {
    use BridgeError::{Ended, Unauthorized, Unavailable};
    let water = || wrote("1798365730.000100", "Remind me to water the plants");
    vec![
        (
            "pair-with-code",
            vec![wrote("1798365600.000100", "K7QM2XWP9R")],
            Ended,
        ),
        (
            "text-and-reply",
            vec![wrote(
                "1798365700.000100",
                "What is on my calendar tomorrow?",
            )],
            Ended,
        ),
        (
            "text-with-link-and-escapes",
            vec![wrote(
                "1798365710.000100",
                "Read https://example.com/notes?a=1&b=2 and check that 5 < 7 & 9 > 8",
            )],
            Ended,
        ),
        (
            "button-pressed",
            vec![said(
                "press 1798365750.840180",
                Said::Pressed(press(ChatVerdict::AllowOnce)),
            )],
            Ended,
        ),
        ("link-button-pressed", vec![], Ended),
        (
            "command-typed",
            vec![wrote(
                "command 1000000000001.1000000000002.made-up-trigger",
                "/stop",
            )],
            Ended,
        ),
        ("ignored-deleted-message", vec![], Ended),
        ("ignored-edited-message", vec![], Ended),
        ("ignored-member-joined", vec![], Ended),
        ("ignored-mention-in-a-channel", vec![], Ended),
        ("ignored-message-from-an-integration", vec![], Ended),
        ("ignored-message-from-the-bot-itself", vec![], Ended),
        ("ignored-message-in-a-channel", vec![], Ended),
        ("ignored-message-in-a-group-dm", vec![], Ended),
        ("ignored-picture", vec![], Ended),
        ("ignored-reaction", vec![], Ended),
        ("disconnect-warning", vec![], Ended),
        ("disconnect-refresh-requested", vec![], Ended),
        ("disconnect-link-disabled", vec![], Unauthorized),
        ("disconnect-too-many-websockets", vec![], Unavailable),
        // Its first envelope is never told to have been heard: see below.
        ("redelivered-event", vec![water(), water()], Ended),
    ]
}

/// What each transcript of something the bot says sends, and what comes of
/// it.
fn outgoing() -> Vec<(&'static str, Outbound, Result<&'static str, BridgeError>)> {
    use BridgeError::{Refused, Unauthorized, Unavailable};
    let card = Outbound {
        buttons: vec![
            button("Deny", ChatVerdict::Deny),
            button("Cancel", ChatVerdict::Cancel),
            button("Allow once", ChatVerdict::AllowOnce),
        ],
        link: Some("https://assistant.example/cards/7Q2M".to_owned()),
        ..text(
            "Your assistant wants to add \"Lunch with Kim\" to your calendar for Friday at 12:30.",
        )
    };
    vec![
        (
            "pair-with-code",
            text("Paired. You can write to me here."),
            Ok("1798365601.000200"),
        ),
        (
            "text-and-reply",
            text("Two things: a call at 10:00 and lunch at 12:30."),
            Ok("1798365702.000200"),
        ),
        (
            "reply-kept-as-written",
            text("2 * 3 < 7 & a_b_c > 1, so tell @here: https://example.com/a_b*c"),
            Ok("1798365720.000200"),
        ),
        ("card-with-buttons", card, Ok("1798365740.000200")),
        (
            "refused-malformed",
            first_text("refused-malformed"),
            Err(Refused),
        ),
        (
            "refused-no-such-chat",
            first_text("refused-no-such-chat"),
            Err(Refused),
        ),
        (
            "refused-rate-limited",
            first_text("refused-rate-limited"),
            Err(Unavailable),
        ),
        (
            "refused-revoked-token",
            first_text("refused-revoked-token"),
            Err(Unauthorized),
        ),
        (
            "refused-server-error",
            first_text("refused-server-error"),
            Err(Unavailable),
        ),
    ]
}

fn button(label: &'static str, verdict: ChatVerdict) -> Button {
    let press = press(verdict);
    Button { label, press }
}

/// The message a transcript begins with, as the gateway has it.
fn first_text(name: &str) -> Outbound {
    let bodies = transcript(name).bodies();
    let of = |member: &str| bodies[0][member].as_str().unwrap().to_owned();
    Outbound {
        chat: of("channel"),
        ..text(&of("text"))
    }
}

#[test]
fn every_transcript_is_gone_through() {
    let gone_through: BTreeSet<_> = incoming()
        .into_iter()
        .map(|(name, ..)| name)
        .chain(outgoing().into_iter().map(|(name, ..)| name))
        .chain(["connect-and-hello", "refused-bad-token"])
        .collect();
    let there: BTreeSet<_> = names(TRANSCRIPTS).into_iter().collect();
    assert_eq!(there, gone_through.into_iter().map(str::to_owned).collect());
}

#[test]
fn what_comes_over_the_socket_is_handed_on_and_told_to_be_heard() {
    for (name, wanted, ended) in incoming() {
        if name == "redelivered-event" {
            continue;
        }
        assert_eq!(carries(name), (wanted, Err(ended)), "{name}");
    }
    assert!(names(TRANSCRIPTS).contains(&"redelivered-event".to_owned()));
}

/// Slack is told that something was heard only once it was taken, and says
/// it again where it was not: with the same id, so it is done once.
#[test]
fn what_is_not_taken_is_not_told_to_be_heard_and_comes_again() {
    let events = transcript("redelivered-event").frames();
    let [(false, first), (false, again), (true, heard)] = &events[..] else {
        panic!("{events:?}")
    };
    let one = |event: &serde_json::Value| serde_json::json!([{ "by": "platform", "frame": event }]);
    let refused = transcript("connect-and-hello").then(Transcript::of_steps("first", &one(first)));
    let refused = refused.plays(&bridge());
    *refused.refuses.lock().unwrap() = Some("1798365730.000100".to_owned());
    // Nothing is said to Slack: `is_over` holds the bridge to that.
    let ended = refused.carries(&bridge(), None);
    assert_eq!(ended, Err(BridgeError::Unavailable));
    refused.is_over();

    let steps = serde_json::json!([
        { "by": "platform", "frame": again },
        { "by": "bridge", "frame": heard },
    ]);
    let taken = transcript("connect-and-hello").then(Transcript::of_steps("again", &steps));
    let taken = taken.plays(&bridge());
    let ended = taken.carries(&bridge(), None);
    assert_eq!(ended, Err(BridgeError::Ended));
    taken.is_over();
    assert_eq!(
        taken.took(),
        [wrote("1798365730.000100", "Remind me to water the plants")]
    );
}

#[test]
fn what_the_bot_says_is_sent_as_it_is_and_what_is_refused_is_told_apart() {
    for (name, out, wanted) in outgoing() {
        let wanted = wanted.map(|id| Delivered {
            messages: vec![id.to_owned()],
            missing: None,
        });
        assert_eq!(sends(name, out), wanted, "{name}");
    }
    // A token Slack does not know opens no socket.
    let played = transcript("refused-bad-token").plays(&bridge());
    let ended = played.carries(&bridge(), None);
    assert_eq!(ended, Err(BridgeError::Unauthorized));
    played.is_over();
}

/// A socket that ends before Slack said a word over it is no reason to ask
/// for the next one at once.
#[test]
fn a_socket_that_was_no_use_is_not_followed_by_another_at_once() {
    let opened = || transcript("connect-and-hello").at_connect();
    for first in [
        serde_json::json!({ "by": "platform", "close": { "code": 1006 } }),
        serde_json::json!({ "by": "platform", "frame": {
            "type": "disconnect", "reason": "refresh_requested",
        } }),
    ] {
        let (asks, connects) = opened();
        let steps = connects.frames();
        assert_eq!(steps.len(), 1, "it says hello");
        let connects = serde_json::json!([
            { "by": "bridge", "connect": {
                "url": "wss://wss.slack.com/link/?ticket=1234-5678&app_id=5678",
            } },
            first,
        ]);
        let played = asks
            .then(Transcript::of_steps("no use", &connects))
            .plays(&bridge());
        let ended = played.carries(&bridge(), None);
        assert_eq!(ended, Err(BridgeError::Unavailable));
        played.is_over();
    }
}

#[test]
fn what_is_marked_up_is_read_as_it_was_typed() {
    for (text, typed) in [
        ("plain", "plain"),
        (
            "<https://a.example/?x=1&amp;y=2|a.example>",
            "https://a.example/?x=1&y=2",
        ),
        (
            "<mailto:kim@a.example|kim@a.example>",
            "mailto:kim@a.example",
        ),
        (
            "ask <@U0MADEUP05> or <@U0MADEUP06|kim>",
            "ask @U0MADEUP05 or @kim",
        ),
        ("in <#C0MADEUP01|plants>, <!here>", "in #plants, @here"),
        // What was typed as an entity is one still, and nothing twice.
        ("&amp;lt; &lt;b&gt;", "&lt; <b>"),
        ("a &lt; b <", "a < b <"),
    ] {
        let event = serde_json::json!({
            "envelope_id": "e", "type": "events_api", "payload": { "event": {
                "type": "message", "channel_type": "im", "channel": "D1", "user": "U1",
                "ts": "1.2", "text": text,
            } },
        });
        let Ok(Heard::Envelope {
            message: Some(message),
            ..
        }) = wire::heard(&event.to_string())
        else {
            panic!("{text}")
        };
        assert_eq!(message.said, Said::Text(typed.to_owned()), "{text}");
    }
}

#[test]
fn one_too_long_goes_in_pieces_and_the_last_has_the_buttons() {
    let long = format!("{}\n{}", "&".repeat(1_500), "word ".repeat(1_000));
    let sent = |ts: &str| serde_json::json!({ "status": 200, "body": { "ok": true, "ts": ts } });
    let steps = |bodies: &[serde_json::Value]| {
        let each = bodies.iter().enumerate().flat_map(|(nth, body)| {
            [
                serde_json::json!({ "by": "bridge", "http": {
                    "method": "POST", "url": "https://slack.com/api/chat.postMessage",
                    "headers": {
                        "authorization": "Bearer {}",
                        "content-type": "application/json; charset=utf-8",
                    },
                    "body": body,
                } }),
                serde_json::json!({ "by": "platform", "http": sent(&nth.to_string()) }),
            ]
        });
        serde_json::Value::Array(each.collect())
    };
    let plain = |text: &str| {
        serde_json::from_str::<serde_json::Value>(&json::write(&wire::message("D1", text, None)))
            .unwrap()
    };
    // As Slack counts it, once three characters are five.
    let texts = pieces(&long, 4_000, wire::escaped_len);
    assert!(texts.len() > 1);
    let bodies: Vec<_> = texts.iter().map(|text| plain(text)).collect();
    assert!(
        bodies
            .iter()
            .all(|it| it["text"].as_str().unwrap().len() <= 4_000)
    );
    let played = Transcript::of_steps("long", &steps(&bodies)).plays(&bridge());
    let out = Outbound {
        chat: "D1".to_owned(),
        ..text(&long)
    };
    let sent = played.sends(&bridge(), out.clone()).unwrap();
    let all: Vec<_> = (0..texts.len()).map(|nth| nth.to_string()).collect();
    assert_eq!((sent.messages, sent.missing), (all, None));
    played.is_over();
    let whole = steps(&bodies);
    let rest = serde_json::json!(whole.as_array().unwrap()[2..]);
    let played = Transcript::of_steps("the rest", &rest).plays(&bridge());
    let sent = played.sends_after(1, &bridge(), out.clone()).unwrap();
    assert_eq!((sent.messages.len(), sent.missing), (texts.len() - 1, None));
    played.is_over();
    // What stops the second leaves the first where it is, and says why.
    let mut stopped = steps(&bodies[..2]);
    stopped[3]["http"] = serde_json::json!({
        "status": 200, "body": { "ok": false, "error": "is_archived" },
    });
    let played = Transcript::of_steps("stopped", &stopped).plays(&bridge());
    let sent = played.sends(&bridge(), out.clone()).unwrap();
    let refused = Some(BridgeError::Refused);
    assert_eq!(
        (sent.messages, sent.missing),
        (vec!["0".to_owned()], refused)
    );
    played.is_over();

    let card = Outbound {
        buttons: vec![button("Deny", ChatVerdict::Deny)],
        ..out
    };
    let texts = pieces(&long, 3_000, |_| 1);
    let mut bodies: Vec<_> = texts.iter().map(|text| plain(text)).collect();
    let last = wire::message("D1", texts.last().unwrap(), Some(&card));
    *bodies.last_mut().unwrap() = serde_json::from_str(&json::write(&last)).unwrap();
    assert!(bodies.last().unwrap()["blocks"].is_array());
    let played = Transcript::of_steps("long card", &steps(&bodies)).plays(&bridge());
    played.sends(&bridge(), card).unwrap();
    played.is_over();
    // One with nothing in it is none.
    let nothing = Transcript::of_steps("nothing", &steps(&[])).plays(&bridge());
    assert_eq!(
        nothing.sends(&bridge(), text("")),
        Err(BridgeError::Refused)
    );
}

/// Slack says that it did not do a thing. What it says nothing of may have
/// been done.
#[test]
fn a_refusal_is_told_apart_from_an_answer_that_says_nothing() {
    use BridgeError::{Malformed, Refused};
    let read = |status, body: &str| {
        let body = body.as_bytes().to_vec();
        wire::result(&prima::chat::BridgeResponse { status, body }).map(drop)
    };
    for (status, body, why) in [
        (200, r#"{"ok":false,"error":"is_archived"}"#, Refused),
        (200, r#"{"ok":false}"#, Refused),
        (302, "", Refused),
        (404, "<html>", Refused),
        (200, "", Malformed),
        (200, "<html>", Malformed),
        (200, r#"{"ts":"1"}"#, Malformed),
        (201, r#"{"ok":true,"ts":"1"}"#, Malformed),
        (202, "", Malformed),
        (204, "", Malformed),
    ] {
        assert_eq!(read(status, body), Err(why), "{status} {body}");
    }
}

#[test]
fn it_is_a_bridge_the_gateway_can_hold() {
    let bridge: Box<dyn ChatBridge> = Box::new(bridge());
    assert_eq!(bridge.platform(), Platform::Slack);
    assert_eq!(bridge.transport(), Transport::Socket);
    let push = RawPush { body: vec![] };
    assert_eq!(bridge.parse_push(&push), Err(BridgeError::Malformed));
}

#[test]
fn it_needs_each_token_where_it_sends_that() {
    let needs = bridge().needs();
    let needs = needs.iter().map(|need| {
        let Need {
            with,
            to,
            placement,
        } = need;
        assert_eq!(placement.as_str(), "authorization: Bearer {}");
        let to = serde_json::to_value(to).unwrap();
        (
            *with,
            to["hosts"][0].clone(),
            to["methods"].clone(),
            to["paths"].clone(),
        )
    });
    let to = |with, path: &str| {
        let [host, methods, paths] = [json!("slack.com"), json!(["POST"]), json!([path])];
        (with, host, methods, paths)
    };
    let expected = [
        to(Credential::Bot, "/api/chat.postMessage"),
        to(Credential::Opener, "/api/apps.connections.open"),
    ];
    assert!(needs.eq(expected));
}
