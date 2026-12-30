// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::collections::BTreeSet;
use std::sync::Arc;

use prima::chat::{BridgeResponse, Button, ChatVerdict, Inbound, Press, Said, Sender};
use prima::dest::{Destination, Scheme, Target};
use prima::testkit::chat::{Played, Transcript, done, names};
use prima::{CardId, StandingId};
use serde_json::{Value as Json, json};

use super::*;

const TRANSCRIPTS: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/transcripts");

const CHAT: &str = "1300000000000000004";
const ROBIN: &str = "1300000000000000003";
const RESUMES_AT: &str = "wss://gateway-made-up-1.discord.gg";

fn bridge() -> Discord {
    let base = |at: &str| Base::parse(at.to_owned()).unwrap();
    Discord::new(base(API), base(GATEWAY))
}

fn transcript(name: &str) -> Transcript {
    Transcript::read(TRANSCRIPTS, name)
}

fn is_message(url: &str) -> bool {
    url.ends_with("/messages")
}

/// The session of the transcripts, as the home kept it.
fn place(seq: u64) -> String {
    let (session, url) = ("made-up-session".to_owned(), RESUMES_AT.to_owned());
    Place { session, url, seq }.write()
}

/// How a socket begins over which the session goes on, the last thing said
/// in it being 21: what comes before a transcript that begins in the middle.
fn goes_on() -> Transcript {
    let steps = json!([
        { "by": "bridge", "connect": { "url": format!("{RESUMES_AT}/?v=10&encoding=json") } },
        { "by": "platform", "frame": { "op": 10, "d": { "heartbeat_interval": 45000 } } },
        { "by": "bridge", "frame": { "op": 6, "d": {
            "token": "{}", "session_id": "made-up-session", "seq": 20,
        } } },
        { "by": "platform", "frame": { "op": 0, "t": "RESUMED", "s": 21, "d": {} } },
    ]);
    Transcript::of_steps("goes on", &steps)
}

fn press(verdict: ChatVerdict) -> Press {
    Press {
        channel: StandingId::parse("std_01a09fee-045b-770b-b745-a62792bb8799").unwrap(),
        card: CardId::parse("card_01a09fee-045b-770b-b745-a62792bb8798").unwrap(),
        revision: 3,
        verdict,
    }
}

fn said(message: &str, said: Said) -> Inbound {
    Inbound {
        chat: CHAT.to_owned(),
        user: ROBIN.to_owned(),
        message: message.to_owned(),
        said,
    }
}

fn wrote(message: u32, text: &str) -> Inbound {
    let message = format!("1310000000000000{message}");
    said(&message, Said::Text(text.to_owned()))
}

/// Where a transcript begins.
#[derive(Debug, Clone, Copy)]
enum Begins {
    /// With a session that is going on.
    Middle,
    /// With the socket that is to go on with one, from its last place.
    Resume(u64),
    /// With nothing.
    Start,
}

/// What each transcript of something that comes in has for a person, and how
/// it ends. `Ended` is the end of the transcript.
fn incoming() -> Vec<(&'static str, Begins, Vec<Inbound>, BridgeError)> {
    use Begins::{Middle, Resume, Start};
    use BridgeError::{Ended, Unauthorized};
    let pressed = |id: &str, verdict| {
        let press = Said::Pressed(press(verdict));
        said(&format!("press 1320000000000000{id}"), press)
    };
    let mut all = vec![
        (
            "pair-with-code",
            Middle,
            vec![wrote(101, "K7QM2XWP9R")],
            Ended,
        ),
        (
            "text-and-reply",
            Middle,
            vec![wrote(103, "What is on my calendar tomorrow?")],
            Ended,
        ),
        (
            "button-pressed",
            Middle,
            vec![pressed("201", ChatVerdict::AllowOnce)],
            Ended,
        ),
        (
            "button-answered-too-late",
            Middle,
            vec![pressed("203", ChatVerdict::Cancel)],
            Ended,
        ),
        (
            "heartbeat-and-ack",
            Middle,
            vec![wrote(120, "Good morning")],
            Ended,
        ),
        ("heartbeat-asked-for", Middle, vec![], Ended),
        ("heartbeat-not-acknowledged", Middle, vec![], Ended),
        ("reconnect-asked-for", Middle, vec![], Ended),
        ("invalid-session-resumable", Middle, vec![], Ended),
        ("close-4000-unknown-error", Middle, vec![], Ended),
        ("close-4009-session-timed-out", Middle, vec![], Ended),
        (
            "resume-and-resumed",
            Resume(21),
            vec![
                wrote(121, "Are you there?"),
                wrote(122, "I will try again later"),
            ],
            Ended,
        ),
        ("invalid-session-not-resumable", Resume(21), vec![], Ended),
        ("close-4007-invalid-seq", Resume(999_999), vec![], Ended),
        ("connect-identify-ready", Start, vec![], Ended),
        (
            "close-4004-authentication-failed",
            Start,
            vec![],
            Unauthorized,
        ),
        ("close-4010-invalid-shard", Start, vec![], Unauthorized),
        ("close-4011-sharding-required", Start, vec![], Unauthorized),
        (
            "close-4012-invalid-api-version",
            Start,
            vec![],
            Unauthorized,
        ),
        ("close-4013-invalid-intents", Start, vec![], Unauthorized),
        ("close-4014-disallowed-intents", Start, vec![], Unauthorized),
    ];
    all.extend(
        [
            "ignored-deleted-message",
            "ignored-edited-message",
            "ignored-member-joined",
            "ignored-message-from-a-webhook",
            "ignored-message-from-another-bot",
            "ignored-message-from-the-bot-itself",
            "ignored-message-in-a-server",
            "ignored-picture",
            "ignored-reaction",
            "ignored-typing",
        ]
        .map(|name| (name, Middle, vec![], Ended)),
    );
    all
}

/// What becomes of each transcript of something the bot says.
fn outgoing() -> Vec<(&'static str, Result<u32, BridgeError>)> {
    use BridgeError::{Refused, Unauthorized, Unavailable};
    vec![
        ("pair-with-code", Ok(102)),
        ("text-and-reply", Ok(104)),
        ("reply-with-no-mentions", Ok(105)),
        ("card-with-buttons", Ok(107)),
        ("refused-bad-token", Err(Unauthorized)),
        ("refused-blocked-by-user", Err(Refused)),
        ("refused-malformed", Err(Refused)),
        ("refused-rate-limited", Err(Unavailable)),
        ("refused-rate-limited-everywhere", Err(Unavailable)),
        ("refused-server-error", Err(Unavailable)),
    ]
}

#[test]
fn every_transcript_is_gone_through() {
    let gone_through: BTreeSet<_> = incoming()
        .into_iter()
        .map(|(name, ..)| name)
        .chain(outgoing().into_iter().map(|(name, _)| name))
        .chain(["message-replayed-on-resume"])
        .map(str::to_owned)
        .collect();
    let there: BTreeSet<_> = names(TRANSCRIPTS).into_iter().collect();
    assert_eq!(there, gone_through);
}

#[test]
fn a_session_goes_on_over_one_socket_after_another() {
    for (name, from, wanted, ended) in incoming() {
        let played = transcript(name).without(is_message);
        let (played, offset) = match from {
            Begins::Middle => (goes_on().then(played), Some(place(20))),
            Begins::Resume(seq) => (played, Some(place(seq))),
            Begins::Start => (played, None),
        };
        let played = played.plays(&bridge());
        let came_to = played.carries(&bridge(), offset.as_deref());
        assert_eq!((played.took(), came_to), (wanted, Err(ended)), "{name}");
        played.is_over();
    }
}

/// A place is kept with each message, and as soon as a session begins: the
/// next opening goes on with it though nobody wrote.
#[test]
fn where_a_session_is_is_kept_with_what_was_taken() {
    let kept = |name: &str, offset: Option<&str>| {
        let played = transcript(name).plays(&bridge());
        let _ = played.carries(&bridge(), offset);
        let kept = played.kept.lock().unwrap();
        kept.iter()
            .map(|it| Place::read(it).unwrap())
            .collect::<Vec<_>>()
    };
    let begun = kept("connect-identify-ready", None);
    let [begun] = &begun[..] else {
        panic!("{begun:?}")
    };
    assert_eq!((&*begun.session, begun.seq), ("made-up-session", 1));
    let went_on = kept("resume-and-resumed", Some(&place(21)));
    let went_on: Vec<_> = went_on.iter().map(|place| place.seq).collect();
    assert_eq!(went_on, [22, 23]);
    // What was kept by nobody's rule is no place, and a session begins.
    for strange in ["", "21", "{}", r#"{"seq":"1","session":"a","url":"b"}"#] {
        assert_eq!(Place::read(strange), None, "{strange}");
        assert_eq!(kept("connect-identify-ready", Some(strange)).len(), 1);
    }
}

/// A message that was not taken when the socket broke is said again to
/// whoever goes on from the last that was, with the same id.
#[test]
fn what_was_not_taken_is_said_again() {
    let (before, after) = transcript("message-replayed-on-resume").at_connect();
    let water = wrote(106, "Remind me to water the plants");
    let [(false, first)] = &before.frames()[..] else {
        panic!("one message comes first")
    };
    let first = json!([{ "by": "platform", "frame": first }]);
    let refused = goes_on()
        .then(Transcript::of_steps("refused", &first))
        .plays(&bridge());
    *refused.refuses.lock().unwrap() = Some(water.message.clone());
    let ended = refused.carries(&bridge(), Some(&place(20)));
    assert_eq!(ended, Err(BridgeError::Unavailable));
    assert!(refused.kept.lock().unwrap().is_empty());
    let again = after.plays(&bridge());
    let ended = again.carries(&bridge(), Some(&place(5)));
    assert_eq!(
        (again.took(), ended),
        (vec![water], Err(BridgeError::Ended))
    );
    again.is_over();
}

/// Discord takes the token of a bot away that begins too many sessions in a
/// day. One is begun at most each time a channel is carried, and none after
/// a socket that was no use.
#[test]
fn no_more_than_one_session_is_begun_at_a_time() {
    let begins = |then: &[Json]| {
        let mut steps = vec![
            json!({ "by": "bridge", "connect": {
                "url": "wss://gateway.discord.gg/?v=10&encoding=json",
            } }),
            json!({ "by": "platform", "frame": { "op": 10, "d": { "heartbeat_interval": 9 } } }),
            json!({ "by": "bridge", "frame": serde_json::from_str::<Json>(&wire::identifies()).unwrap() }),
        ];
        steps.extend_from_slice(then);
        Transcript::of_steps("begins", &Json::Array(steps)).plays(&bridge())
    };
    let ready = json!({ "by": "platform", "frame": { "op": 0, "s": 1, "t": "READY", "d": {
        "session_id": "s", "resume_gateway_url": "wss://r.discord.gg",
    } } });
    let closes = |code: u16| json!({ "by": "platform", "close": { "code": code } });
    let lost = json!({ "by": "platform", "close": {} });
    let no_session = json!({ "by": "platform", "frame": { "op": 9, "d": false } });
    for then in [
        vec![lost],
        vec![closes(4000)],
        vec![no_session.clone()],
        vec![json!({ "by": "platform", "frame": { "op": 7, "d": null } })],
        vec![ready.clone(), closes(4009)],
        vec![ready, no_session],
    ] {
        let played = begins(&then);
        let ended = played.carries(&bridge(), None);
        assert_eq!(ended, Err(BridgeError::Unavailable), "{then:?}");
        played.is_over();
    }
}

#[test]
fn what_the_bot_says_is_sent_as_it_is_and_what_is_refused_is_told_apart() {
    for (name, wanted) in outgoing() {
        let played = transcript(name).of(is_message);
        let asked = &played.bodies()[0];
        let text = asked["content"].as_str().unwrap().replace('\\', "");
        let is_card = asked.get("components").is_some();
        let link = "https://assistant.example/cards/7Q2M";
        let (body, link) = match text.strip_suffix(&format!("\n{link}")) {
            Some(body) => (body, Some(link.to_owned())),
            None => (&*text, None),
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
            chat: CHAT.to_owned(),
            body: body.to_owned(),
            buttons: buttons
                .into_iter()
                .filter(|_| is_card)
                .map(button)
                .collect(),
            link,
        };
        let played = played.plays(&bridge());
        let sent = played.sends(&bridge(), out);
        let wanted = wanted.map(|id| Delivered {
            messages: vec![format!("1310000000000000{id}")],
            missing: None,
        });
        assert_eq!(sent, wanted, "{name}");
        played.is_over();
    }
}

#[test]
fn nothing_that_is_said_is_taken_for_markup() {
    for (text, sent) in [
        ("plain", "plain"),
        ("**bold** _x_ ~~y~~", r"\*\*bold\*\* \_x\_ \~\~y\~\~"),
        ("`code` ||hidden||", r"\`code\` \|\|hidden\|\|"),
        ("<@1> <#2>", r"\<@1> \<#2>"),
        (r"a\b", r"a\\b"),
        // At the head of a line alone.
        ("# head\n- item\n> said", "\\# head\n\\- item\n\\> said"),
        ("  - item", "  \\- item"),
        ("a - b > c #d", "a - b > c #d"),
        // An address is one still, and one that is dressed as another is
        // shown for what it is.
        (
            "https://a.example/x_y*z see_this",
            r"https://a.example/x_y*z see\_this",
        ),
        (
            "[your bank](https://a.example)",
            r"\[your bank](https://a.example)",
        ),
    ] {
        assert_eq!(Platform::Discord.text(text, None), sent, "{text}");
    }
}

#[test]
fn one_too_long_goes_in_pieces_and_the_last_has_the_buttons() {
    let long = "word ".repeat(900);
    let steps: Vec<_> = (1..=3)
        .flat_map(|nth| {
            let text = pieces(&long, 2_000, |_| 1)[nth - 1];
            let mut body = json!({
                "content": text, "allowed_mentions": { "parse": [] }, "flags": 4,
            });
            if nth == 3 {
                body["components"] = json!([{ "type": 1, "components": [{
                    "type": 2, "style": 4, "label": "Deny",
                    "custom_id": press(ChatVerdict::Deny).to_string(),
                }] }]);
            }
            [
                json!({ "by": "bridge", "http": {
                    "method": "POST",
                    "url": format!("https://discord.com/api/v10/channels/{CHAT}/messages"),
                    "headers": {
                        "authorization": "Bot {}", "content-type": "application/json",
                        "user-agent": AGENT,
                    },
                    "body": body,
                } }),
                json!({ "by": "platform", "http": {
                    "status": if nth == 3 { 200 } else { 201 },
                    "body": { "id": nth.to_string() },
                } }),
            ]
        })
        .collect();
    let out = Outbound {
        chat: CHAT.to_owned(),
        body: long.clone(),
        buttons: vec![Button {
            label: "Deny",
            press: press(ChatVerdict::Deny),
        }],
        link: None,
    };
    let played = Transcript::of_steps("long", &json!(steps)).plays(&bridge());
    let sent = played.sends(&bridge(), out.clone()).unwrap();
    assert_eq!((sent.messages.concat(), sent.missing), ("123".into(), None));
    played.is_over();
    let played = Transcript::of_steps("the rest", &json!(steps[4..])).plays(&bridge());
    let sent = played.sends_after(2, &bridge(), out.clone()).unwrap();
    assert_eq!((sent.messages.concat(), sent.missing), ("3".into(), None));
    played.is_over();
    // What stops the second leaves the first where it is, and says why.
    for (status, why) in [
        (500, BridgeError::Unavailable),
        (400, BridgeError::Refused),
        (202, BridgeError::Malformed),
    ] {
        let mut stopped = steps[..4].to_vec();
        stopped[3]["http"] = json!({ "status": status, "body_text": "" });
        let played = Transcript::of_steps("stopped", &json!(stopped)).plays(&bridge());
        let sent = played.sends(&bridge(), out.clone()).unwrap();
        assert_eq!(
            (sent.messages.concat(), sent.missing),
            ("1".into(), Some(why))
        );
        played.is_over();
    }
    let nothing = Outbound {
        body: String::new(),
        ..out
    };
    let played = Transcript::of_steps("nothing", &json!([])).plays(&bridge());
    assert_eq!(played.sends(&bridge(), nothing), Err(BridgeError::Refused));
}

/// Discord says that it did a thing in one way. What it answers in any other
/// may have been done, unless it says that it was not.
#[test]
fn a_refusal_is_told_apart_from_an_answer_that_says_nothing() {
    use BridgeError::{Malformed, Refused, Unauthorized, Unavailable};
    for (status, body, why) in [
        (200, "", Malformed),
        (201, r#"{"content":"x"}"#, Malformed),
        (202, r#"{"id":"1"}"#, Malformed),
        (204, "", Malformed),
        (299, "<html>", Malformed),
        (302, "", Refused),
        (400, "", Refused),
        (401, "", Unauthorized),
        (403, "", Refused),
        (429, "", Unavailable),
        (503, "", Unavailable),
    ] {
        let body = body.as_bytes().to_vec();
        let read = wire::sent(&prima::chat::BridgeResponse { status, body });
        assert_eq!(read, Err(why), "{status}");
    }
}

#[test]
fn it_is_a_bridge_the_gateway_can_hold() {
    let held: Box<dyn ChatBridge> = Box::new(bridge());
    assert_eq!(held.platform(), Platform::Discord);
    assert_eq!(held.transport(), Transport::Socket);
    let push = RawPush { body: vec![] };
    assert_eq!(held.parse_push(&push), Err(BridgeError::Malformed));
}

/// The token a press is answered with lets whoever has it speak for the bot
/// there. Nothing that is made of the event prints it.
#[test]
fn the_token_of_a_press_is_printed_by_nothing() {
    let frames = transcript("button-pressed").frames();
    let (false, event) = &frames[0] else {
        panic!("the press comes first")
    };
    let token = event["d"]["token"].as_str().unwrap();
    let (heard, _) = wire::heard(&event.to_string()).unwrap();
    let shown = format!("{heard:?} {heard:#?}");
    assert!(shown.contains("[redacted]"), "{shown}");
    assert!(!shown.contains(token), "{shown}");
    let Heard::Said {
        answers: Some(answers),
        ..
    } = heard
    else {
        panic!("a press is answered")
    };
    // It goes where it is for, and only there.
    assert!(answers.path().contains(token));
    let request = bridge().request(answers.path(), &object([]));
    assert!(request.url.contains(token));
    assert!(!format!("{request:?}").contains(token));
}

/// A platform that never answers a request, and says over its socket what
/// a transcript has.
struct Silent(Arc<Played>);

impl Sender for Silent {
    fn send(
        &self,
        _: StandingId,
        _: BridgeRequest,
    ) -> BoxFuture<'_, Result<BridgeResponse, BridgeError>> {
        Box::pin(std::future::pending())
    }

    fn tells(&self, channel: StandingId, request: BridgeRequest) {
        self.0.tells(channel, request);
    }

    fn open(
        &self,
        channel: StandingId,
        request: SocketRequest,
    ) -> BoxFuture<'_, Result<Box<dyn Socket>, BridgeError>> {
        self.0.open(channel, request)
    }
}

/// The bot says that it is there however long Discord takes over an answer:
/// a press is answered beside what is read, and the beat after it is sent.
#[test]
fn an_answer_that_is_slow_holds_up_no_beat() {
    let beats = json!([
        { "by": "bridge", "frame": { "op": 1, "d": 9 } },
        { "by": "platform", "frame": { "op": 11 } },
        { "by": "bridge", "frame": { "op": 1, "d": 9 } },
    ]);
    let played = goes_on()
        .then(transcript("button-pressed"))
        .then(Transcript::of_steps("beats", &beats))
        .plays(&bridge());
    let sender = Arc::new(Silent(played.clone()));
    let cx = BridgeCx::new(StandingId::mint(1, [1; 10]), Some(place(20)), sender);
    // `done` fails where the bridge waits for anything.
    assert_eq!(
        done(bridge().run(&cx, played.clone())),
        Err(BridgeError::Ended)
    );
    assert_eq!(played.took().len(), 1);
    played.is_over();
}

/// Its API, its Gateway, and whichever name below it a session is come back to
/// at.
#[test]
fn it_needs_a_token_that_may_go_wherever_a_session_is_come_back_to() {
    let needs = bridge().needs();
    for need in &needs {
        assert_eq!(need.with, Credential::Bot);
        assert_eq!(
            need.placement.as_str(),
            "socket /d/token + authorization: Bot {}"
        );
    }
    let [says, opens] = [0, 1].map(|nth| serde_json::to_value(&needs[nth].to).unwrap());
    assert_eq!(
        (&says["hosts"], &says["methods"], &says["paths"]),
        (
            &json!(["discord.com"]),
            &json!(["POST"]),
            &json!(["/api/v10"])
        )
    );
    // It says something in a channel, and answers a press where that is
    // answered: neither is known as a chat is paired.
    let mut bound = says.clone();
    let mut bound = |path: &str| -> Destination {
        bound["paths"] = json!([path]);
        serde_json::from_value(bound.clone()).unwrap()
    };
    let channel = format!("/api/v10/channels/{CHAT}/messages");
    for path in [&*channel, "/api/v10/interactions/1/token/callback"] {
        let sent = Target {
            scheme: Scheme::Https,
            host: "discord.com",
            port: 443,
            method: Method::Post,
            path,
        };
        assert!(needs[0].to.covers(&sent), "{path}");
    }
    assert!(needs[0].to.is_within(&bound("/api/v10")));
    for path in [
        "/api/v10/channels/0/messages",
        "/api/v10/channels",
        "/api/v9",
    ] {
        assert!(!needs[0].to.is_within(&bound(path)), "{path}");
    }
    assert_eq!(
        (&opens["hosts"], &opens["methods"], &opens["paths"]),
        (
            &json!(["gateway.discord.gg", "*.discord.gg"]),
            &json!(["GET"]),
            &json!(["/"])
        )
    );
    for host in [
        "gateway.discord.gg",
        RESUMES_AT.strip_prefix("wss://").unwrap(),
    ] {
        let target = Target {
            scheme: Scheme::Https,
            host,
            port: 443,
            method: Method::Get,
            path: "/",
        };
        assert!(needs[1].to.covers(&target), "{host}");
    }
}
