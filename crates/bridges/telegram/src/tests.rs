// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::collections::{BTreeSet, VecDeque};
use std::sync::{Arc, Mutex};

use prima::chat::{
    BridgeResponse, Button, ChatVerdict, Inbound, Press, Said, Sender, Sink, Socket, SocketRequest,
};
use prima::testkit::chat::{Transcript, done, names};
use prima::{CardId, StandingId};

use super::*;

const TRANSCRIPTS: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/transcripts");

/// Answers each request from its script, and remembers what was asked.
#[derive(Default)]
struct Api {
    answers: Mutex<VecDeque<Result<BridgeResponse, BridgeError>>>,
    asked: Mutex<Vec<BridgeRequest>>,
}

impl Api {
    fn of(answers: impl IntoIterator<Item = (u16, String)>) -> Arc<Self> {
        let answers = answers.into_iter().map(|(status, body)| {
            let body = body.into_bytes();
            Ok(BridgeResponse { status, body })
        });
        Arc::new(Self {
            answers: Mutex::new(answers.collect()),
            ..Self::default()
        })
    }

    /// The method, and the body as JSON text, of every request so far.
    fn asked(&self) -> Vec<(String, String)> {
        let asked = self.asked.lock().unwrap();
        let read = |request: &BridgeRequest| {
            assert_eq!(request.url, "https://telegram.test/");
            assert_eq!(request.method, Method::Post);
            let Placement::Path { template } = &request.placement else {
                panic!("the token goes in the path")
            };
            let (before, after) = template.halves();
            assert_eq!(before, "/bot");
            let body = String::from_utf8(request.body.clone()).unwrap();
            (after.to_owned(), body)
        };
        asked.iter().map(read).collect()
    }
}

impl Sender for Api {
    fn send(
        &self,
        _channel: StandingId,
        request: BridgeRequest,
    ) -> BoxFuture<'_, Result<BridgeResponse, BridgeError>> {
        self.asked.lock().unwrap().push(request);
        // The channel ends once the script has.
        let answer = self.answers.lock().unwrap().pop_front();
        Box::pin(async { answer.unwrap_or(Err(BridgeError::Ended)) })
    }

    fn tells(&self, channel: StandingId, request: BridgeRequest) {
        drop(self.send(channel, request));
    }

    fn open(
        &self,
        _channel: StandingId,
        _request: SocketRequest,
    ) -> BoxFuture<'_, Result<Box<dyn Socket>, BridgeError>> {
        panic!("Telegram has none")
    }
}

/// Keeps what it is handed, and refuses the message of `refuses`.
#[derive(Default)]
struct Kept {
    taken: Mutex<Vec<(Inbound, String)>>,
    refuses: Option<&'static str>,
}

impl Sink for Kept {
    fn take(
        &self,
        message: Inbound,
        offset: Option<String>,
    ) -> BoxFuture<'_, Result<(), BridgeError>> {
        if self.refuses == Some(message.message.as_str()) {
            return Box::pin(async { Err(BridgeError::Unavailable) });
        }
        let offset = offset.expect("Telegram keeps a queue");
        self.taken.lock().unwrap().push((message, offset));
        Box::pin(async { Ok(()) })
    }

    fn keeps(&self, _offset: String) -> BoxFuture<'_, Result<(), BridgeError>> {
        panic!("a place is kept with a message")
    }
}

fn bridge_of(api: &str) -> Telegram {
    Telegram::new(Base::parse(api.to_owned()).unwrap())
}

fn bridge() -> Telegram {
    bridge_of("https://telegram.test/")
}

fn cx(api: &Arc<Api>, offset: Option<&str>) -> BridgeCx {
    let channel = StandingId::mint(1, [1; 10]);
    BridgeCx::new(channel, offset.map(str::to_owned), api.clone())
}

fn ok(result: &str) -> (u16, String) {
    (200, format!(r#"{{"ok":true,"result":{result}}}"#))
}

fn failed(status: u16) -> (u16, String) {
    let body = format!(r#"{{"ok":false,"error_code":{status},"description":"between us"}}"#);
    (status, body)
}

fn update(id: u64, kind: &str, text: &str) -> String {
    format!(
        r#"{{"update_id":{id},"message":{{"message_id":{},"date":1,"chat":{{"id":77,"type":"{kind}"}},"from":{{"id":88,"is_bot":false}},"text":"{text}"}}}}"#,
        id + 1_000
    )
}

/// Carries a channel from `offset` until it ends, and answers how it did.
fn carries(api: &Arc<Api>, offset: Option<&str>, sink: &Arc<Kept>) -> Result<(), BridgeError> {
    done(bridge().run(&cx(api, offset), sink.clone()))
}

#[test]
fn it_is_a_bridge_the_gateway_can_hold() {
    let bridge: Box<dyn ChatBridge> = Box::new(bridge());
    assert_eq!(bridge.platform(), Platform::Telegram);
    assert_eq!(bridge.transport(), Transport::Poll);
    let push = RawPush { body: vec![] };
    assert_eq!(bridge.parse_push(&push), Err(BridgeError::Malformed));
}

#[test]
fn each_message_is_handed_on_in_order_and_the_next_request_is_from_after_it() {
    let picture = r#"{"update_id":12,"message":{"message_id":3,"chat":{"id":77,"type":"private"},"from":{"id":88},"photo":[]}}"#;
    let edited = r#"{"update_id":13,"edited_message":{}}"#;
    let first = format!("[{},{picture},{edited}]", update(11, "private", "Hi"));
    let second = format!("[{}]", update(20, "private", "and again"));
    let api = Api::of([ok("[]"), ok(&first), ok(&second)]);
    let sink = Arc::new(Kept::default());
    assert_eq!(carries(&api, None, &sink), Err(BridgeError::Ended));

    let taken = sink.taken.lock().unwrap();
    let said: Vec<_> = taken
        .iter()
        .map(|(it, offset)| {
            let Said::Text(text) = &it.said else {
                panic!("nothing was pressed")
            };
            (&*it.chat, &*it.user, &*it.message, &**text, &**offset)
        })
        .collect();
    assert_eq!(
        said,
        [
            ("77", "88", "1011", "Hi", "12"),
            ("77", "88", "1020", "and again", "21"),
        ]
    );
    let asked = |offset: &str| {
        let body =
            format!(r#"{{"allowed_updates":["message","callback_query"],{offset}"timeout":25}}"#);
        ("/getUpdates".to_owned(), body)
    };
    assert_eq!(
        api.asked(),
        [
            asked(""),
            asked(""),
            // Past the picture and the edit too, which nobody was handed.
            asked(r#""offset":14,"#),
            asked(r#""offset":21,"#),
        ]
    );
}

#[test]
fn it_goes_on_from_the_place_that_was_kept() {
    let (api, sink) = (Api::of([]), Arc::new(Kept::default()));
    assert_eq!(carries(&api, Some("42"), &sink), Err(BridgeError::Ended));
    assert!(api.asked()[0].1.contains(r#""offset":42,"#));
    let strange = carries(&api, Some("forty-two"), &sink);
    assert_eq!(strange, Err(BridgeError::Malformed));
    assert_eq!(api.asked().len(), 1);
}

#[test]
fn a_message_that_is_not_taken_holds_back_every_one_after_it() {
    let both = [1, 2, 3].map(|id| update(id, "private", "Hi")).join(",");
    let api = Api::of([ok(&format!("[{both}]"))]);
    let sink = Arc::new(Kept {
        refuses: Some("1002"),
        ..Kept::default()
    });
    assert_eq!(carries(&api, None, &sink), Err(BridgeError::Unavailable));
    let taken = sink.taken.lock().unwrap();
    assert_eq!(taken.len(), 1);
    assert_eq!(taken[0].1, "2");
}

#[test]
fn only_a_person_writing_to_the_bot_alone_is_heard() {
    let from_a_bot = update(5, "private", "beep").replace("false", "true");
    let others = [
        update(1, "group", "a"),
        update(2, "supergroup", "b"),
        update(3, "channel", "c"),
        from_a_bot,
        // Shapes of no message this bridge knows, which hold nobody back.
        r#"{"update_id":6,"message":{"text":"no chat"}}"#.to_owned(),
        r#"{"update_id":7,"message":7}"#.to_owned(),
    ];
    let api = Api::of([ok(&format!("[{}]", others.join(",")))]);
    let sink = Arc::new(Kept::default());
    assert_eq!(carries(&api, None, &sink), Err(BridgeError::Ended));
    assert!(sink.taken.lock().unwrap().is_empty());
    assert!(api.asked()[1].1.contains(r#""offset":8,"#));
}

#[test]
fn what_telegram_refuses_is_told_apart() {
    use BridgeError::{Malformed, Refused, Unauthorized, Unavailable};
    for (answer, why) in [
        (failed(401), Unauthorized),
        (failed(404), Unauthorized),
        ((401, "<html>".to_owned()), Unauthorized),
        (failed(409), Unavailable),
        (failed(429), Unavailable),
        (failed(500), Unavailable),
        ((502, "<html>".to_owned()), Unavailable),
        (failed(400), Refused),
        (failed(403), Refused),
        ((302, String::new()), Refused),
        ((200, "not json".to_owned()), Malformed),
        ((200, r#"{"result":[]}"#.to_owned()), Malformed),
        ((200, r#"{"ok":true}"#.to_owned()), Malformed),
        ((200, r#"{"ok":"true","result":[]}"#.to_owned()), Malformed),
        ((201, ok("[]").1), Malformed),
        ((202, String::new()), Malformed),
        ((204, String::new()), Malformed),
        (ok("{}"), Malformed),
        (ok(r#"[{"message":{}}]"#), Malformed),
        (ok(r#"[{"update_id":-1}]"#), Malformed),
    ] {
        let api = Api::of([answer.clone()]);
        let sink = Arc::new(Kept::default());
        assert_eq!(carries(&api, None, &sink), Err(why), "{answer:?}");
        let out = Outbound {
            chat: "77".to_owned(),
            body: "Hi".to_owned(),
            buttons: Vec::new(),
            link: None,
        };
        let api = Api::of([answer.clone()]);
        let sent = done(bridge().send(&cx(&api, None), out, 0));
        assert_eq!(sent, Err(why), "{answer:?}");
    }
}

fn sends(api: &Arc<Api>, body: &str) -> Result<Delivered, BridgeError> {
    sends_after(0, api, body)
}

/// The same but for the first `taken` parts of it.
fn sends_after(taken: usize, api: &Arc<Api>, body: &str) -> Result<Delivered, BridgeError> {
    let out = Outbound {
        chat: "77".to_owned(),
        body: body.to_owned(),
        buttons: Vec::new(),
        link: None,
    };
    done(bridge().send(&cx(api, None), out, taken))
}

#[test]
fn a_message_is_sent_as_it_is_to_the_chat_it_names() {
    let api = Api::of([ok(r#"{"message_id":9,"chat":{"id":77}}"#)]);
    let said = "It said \"no\".\nTwice. ☂";
    let delivered = sends(&api, said).unwrap();
    assert_eq!(delivered.messages, ["9"]);
    let [(method, body)] = &api.asked()[..] else {
        panic!("one request")
    };
    assert_eq!(method, "/sendMessage");
    let body = json::read(body.as_bytes()).unwrap();
    assert_eq!(body.get("chat_id").and_then(Value::as_integer), Some(77));
    assert_eq!(body.get("text").and_then(Value::as_text), Some(said));
    assert_eq!(body.as_object().unwrap().len(), 3);
}

#[test]
fn one_too_long_for_telegram_goes_in_pieces_and_never_twice() {
    // Each is two units of UTF-16.
    let line = format!("{}\n", "🌧".repeat(1_000));
    let long = format!("{}{}", line.repeat(3), "word ".repeat(1_000));
    let pieces = pieces(&long, wire::MAX_MESSAGE_UNITS, char::len_utf16);
    let sent = |id: u64| ok(&format!(r#"{{"message_id":{id}}}"#));
    let api = Api::of((1..=9).map(sent));
    let delivered = sends(&api, &long).unwrap();
    let all: Vec<_> = (1..=pieces.len()).map(|id| id.to_string()).collect();
    assert_eq!((delivered.messages, delivered.missing), (all, None));
    let (all, api) = (api.asked(), Api::of((2..=9).map(sent)));
    sends_after(1, &api, &long).unwrap();
    assert_eq!(api.asked(), all[1..]);
    // What stops the second leaves the first where it is, and says why.
    for (status, why) in [(500, BridgeError::Unavailable), (400, BridgeError::Refused)] {
        let api = Api::of([sent(1), failed(status), sent(3)]);
        let delivered = sends(&api, &long).unwrap();
        let first = vec!["1".to_owned()];
        assert_eq!((delivered.messages, delivered.missing), (first, Some(why)));
        assert_eq!(api.asked().len(), 2);
    }
    let api = Api::of([]);
    assert_eq!(sends(&api, ""), Err(BridgeError::Refused));
    assert!(api.asked().is_empty());
}

#[test]
fn nothing_it_says_of_itself_repeats_what_was_said() {
    let api = Api::of([ok(&format!("[{}]", update(1, "private", "between us")))]);
    let sink = Arc::new(Kept::default());
    let ended = carries(&api, None, &sink);
    let refused = sends(&Api::of([failed(400)]), "between us");
    let taken = sink.taken.lock().unwrap();
    let asked = api.asked.lock().unwrap();
    for shown in [
        format!("{ended:?} {refused:?} {taken:?} {asked:?}"),
        prima::chat::InvalidBase.to_string(),
    ] {
        assert!(!shown.contains("between"), "{shown}");
        assert!(!shown.contains("telegram.test"), "{shown}");
    }
}

const ROBIN: &str = "7000000001";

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
        chat: ROBIN.to_owned(),
        user: ROBIN.to_owned(),
        message: message.to_owned(),
        said,
    }
}

fn wrote(message: &str, text: &str) -> Inbound {
    said(message, Said::Text(text.to_owned()))
}

fn is_message(url: &str) -> bool {
    url.ends_with("/sendMessage")
}

/// What each transcript of something that comes in has for a person, and how
/// it ends. `Ended` is the end of the transcript.
fn incoming() -> Vec<(&'static str, Vec<Inbound>, BridgeError)> {
    use BridgeError::{Ended, Unauthorized, Unavailable};
    let pressed = |id: &str, verdict| {
        let message = format!("press 3000000000000000{id}");
        said(&message, Said::Pressed(press(verdict)))
    };
    let mut all = vec![
        ("pair-with-code", vec![wrote("41", "K7QM2XWP9R")], Ended),
        (
            "pair-by-start-link",
            vec![wrote("43", "/start K7QM2XWP9R")],
            Ended,
        ),
        (
            "text-and-reply",
            vec![wrote("45", "What is on my calendar tomorrow? See #work")],
            Ended,
        ),
        (
            "button-pressed",
            vec![pressed("101", ChatVerdict::AllowOnce)],
            Ended,
        ),
        (
            "button-pressed-on-an-unreachable-message",
            vec![pressed("102", ChatVerdict::Deny)],
            Ended,
        ),
        (
            "button-answered-too-late",
            vec![pressed("103", ChatVerdict::AllowOnce)],
            Ended,
        ),
        ("empty-poll", vec![], Ended),
        ("refused-bad-token", vec![], Unauthorized),
        ("refused-server-error", vec![], Unavailable),
        ("second-reader", vec![], Unavailable),
        ("webhook-is-set", vec![], Unavailable),
    ];
    all.extend(
        [
            "ignored-bot-blocked-notice",
            "ignored-document",
            "ignored-edited-message",
            "ignored-member-joined",
            "ignored-message-from-a-bot",
            "ignored-message-in-a-group",
            "ignored-photo",
            "ignored-post-in-a-channel",
            "ignored-reaction",
        ]
        .map(|name| (name, vec![], Ended)),
    );
    all
}

/// What becomes of each transcript of something the bot says.
fn outgoing() -> Vec<(&'static str, Result<&'static str, BridgeError>)> {
    use BridgeError::{Refused, Unavailable};
    vec![
        ("pair-with-code", Ok("42")),
        ("pair-by-start-link", Ok("44")),
        ("text-and-reply", Ok("46")),
        ("reply-kept-as-written", Ok("47")),
        ("card-with-buttons", Ok("50")),
        ("refused-blocked-by-user", Err(Refused)),
        ("refused-malformed", Err(Refused)),
        ("refused-rate-limited", Err(Unavailable)),
    ]
}

#[test]
fn every_transcript_is_gone_through() {
    let gone_through: BTreeSet<_> = incoming()
        .into_iter()
        .map(|(name, ..)| name)
        .chain(outgoing().into_iter().map(|(name, _)| name))
        .chain(["redelivered-update"])
        .map(str::to_owned)
        .collect();
    let there: BTreeSet<_> = names(TRANSCRIPTS).into_iter().collect();
    assert_eq!(there, gone_through);
}

/// The place a transcript's first request asks from.
fn asked_from(transcript: &Transcript) -> Option<String> {
    let offset = transcript.bodies()[0]["offset"].as_u64();
    offset.map(|offset| offset.to_string())
}

#[test]
fn what_is_written_is_handed_on_and_what_is_not_for_it_is_passed_by() {
    for (name, wanted, ended) in incoming() {
        let transcript = Transcript::read(TRANSCRIPTS, name).without(is_message);
        let offset = asked_from(&transcript);
        let played = transcript.plays();
        let came_to = played.carries(&bridge_of(API), offset.as_deref());
        assert_eq!((played.took(), came_to), (wanted, Err(ended)), "{name}");
        played.is_over();
    }
}

/// An update that was not taken is asked for again from the same place, and
/// has the same id.
#[test]
fn what_was_not_taken_is_asked_for_again() {
    let transcript = Transcript::read(TRANSCRIPTS, "redelivered-update");
    let offset = asked_from(&transcript);
    let played = transcript.plays();
    let water = wrote("48", "Remind me to water the plants");
    *played.refuses.lock().unwrap() = Some("48".to_owned());
    let ended = played.carries(&bridge_of(API), offset.as_deref());
    assert_eq!(ended, Err(BridgeError::Unavailable));
    assert!(played.took().is_empty());
    *played.refuses.lock().unwrap() = None;
    let ended = played.carries(&bridge_of(API), offset.as_deref());
    assert_eq!(
        (played.took(), ended),
        (vec![water], Err(BridgeError::Ended))
    );
    played.is_over();
}

#[test]
fn what_the_bot_says_is_sent_as_it_is_with_its_buttons_below() {
    for (name, wanted) in outgoing() {
        let played = Transcript::read(TRANSCRIPTS, name).of(is_message);
        let asked = &played.bodies()[0];
        let text = asked["text"].as_str().unwrap();
        let is_card = asked.get("reply_markup").is_some();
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
            chat: ROBIN.to_owned(),
            body: body.to_owned(),
            buttons: buttons
                .into_iter()
                .filter(|_| is_card)
                .map(button)
                .collect(),
            link,
        };
        let played = played.plays();
        let sent = played.sends(&bridge_of(API), out);
        assert_eq!(
            sent.map(|it| it.messages),
            wanted.map(|id| vec![id.to_owned()]),
            "{name}"
        );
        played.is_over();
    }
}

#[test]
fn it_needs_a_token_that_may_go_to_any_path_of_the_bot_api() {
    let [Need { with, to }] = &bridge_of("https://bots.example:8443/").needs()[..] else {
        panic!("it has one token")
    };
    assert_eq!(*with, Credential::Bot);
    let to = serde_json::to_value(to).unwrap();
    let anywhere = serde_json::json!({
        "hosts": ["bots.example"], "scheme": "https", "port": 8443, "methods": ["POST"], "paths": [],
    });
    assert_eq!(to, anywhere);
}
