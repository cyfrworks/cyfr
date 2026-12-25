// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::collections::VecDeque;
use std::pin::pin;
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll, Waker};

use prima::StandingId;
use prima::chat::{BridgeResponse, Sender, Sink};

use super::*;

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
}

/// Keeps what it is handed, and refuses the message of `refuses`.
#[derive(Default)]
struct Kept {
    taken: Mutex<Vec<(Inbound, String)>>,
    refuses: Option<&'static str>,
}

impl Sink for Kept {
    fn take(&self, message: Inbound, offset: String) -> BoxFuture<'_, Result<(), BridgeError>> {
        if self.refuses == Some(message.message.as_str()) {
            return Box::pin(async { Err(BridgeError::Unavailable) });
        }
        self.taken.lock().unwrap().push((message, offset));
        Box::pin(async { Ok(()) })
    }
}

/// `work`, which waits for nothing in a test.
fn done<T>(work: impl Future<Output = T>) -> T {
    match pin!(work).poll(&mut Context::from_waker(Waker::noop())) {
        Poll::Ready(done) => done,
        Poll::Pending => panic!("it waits"),
    }
}

fn bridge() -> Telegram {
    Telegram::new("https://telegram.test/".to_owned()).unwrap()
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
fn it_speaks_https_to_one_host_and_nothing_else() {
    for base in [API, "https://127.0.0.1:8443/", "https://bots.example:443/"] {
        assert!(Telegram::new(base.to_owned()).is_ok(), "{base}");
    }
    for base in [
        "http://api.telegram.org/",
        "https://api.telegram.org",
        "https://api.telegram.org/bot/",
        "https://api.telegram.org/?q=/",
        "https://user@api.telegram.org/",
        "https:///",
        "api.telegram.org/",
        "",
    ] {
        let refused = Telegram::new(base.to_owned()).map(drop);
        assert_eq!(refused, Err(InvalidBase), "{base}");
    }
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
        .map(|(it, offset)| (&*it.chat, &*it.user, &*it.message, &*it.body, &**offset))
        .collect();
    assert_eq!(
        said,
        [
            ("77", "88", "1011", "Hi", "12"),
            ("77", "88", "1020", "and again", "21"),
        ]
    );
    let asked = |offset: &str| {
        let body = format!(r#"{{"allowed_updates":["message"],{offset}"timeout":25}}"#);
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
    use BridgeError::{Malformed, Unauthorized, Unavailable};
    for (answer, why) in [
        (failed(401), Unauthorized),
        (failed(404), Unauthorized),
        ((401, "<html>".to_owned()), Unauthorized),
        (failed(409), Unavailable),
        (failed(429), Unavailable),
        (failed(500), Unavailable),
        ((502, "<html>".to_owned()), Unavailable),
        (failed(400), Malformed),
        (failed(403), Malformed),
        ((302, String::new()), Malformed),
        ((200, "not json".to_owned()), Malformed),
        ((200, r#"{"result":[]}"#.to_owned()), Malformed),
        ((200, r#"{"ok":true}"#.to_owned()), Malformed),
        ((200, r#"{"ok":"true","result":[]}"#.to_owned()), Malformed),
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
        };
        let api = Api::of([answer.clone()]);
        let sent = done(bridge().send(&cx(&api, None), out));
        assert_eq!(sent, Err(why), "{answer:?}");
    }
}

fn sends(api: &Arc<Api>, body: &str) -> Result<Delivered, BridgeError> {
    let out = Outbound {
        chat: "77".to_owned(),
        body: body.to_owned(),
    };
    done(bridge().send(&cx(api, None), out))
}

#[test]
fn a_message_is_sent_as_it_is_to_the_chat_it_names() {
    let api = Api::of([ok(r#"{"message_id":9,"chat":{"id":77}}"#)]);
    let said = "It said \"no\".\nTwice. ☂";
    let delivered = sends(&api, said).unwrap();
    assert_eq!(delivered.message, "9");
    let [(method, body)] = &api.asked()[..] else {
        panic!("one request")
    };
    assert_eq!(method, "/sendMessage");
    let body = json::read(body.as_bytes()).unwrap();
    let member = |name| body.get(name).and_then(Value::as_text);
    assert_eq!(
        (member("chat_id"), member("text")),
        (Some("77"), Some(said))
    );
    assert_eq!(body.as_object().unwrap().len(), 2);
}

#[test]
fn one_too_long_for_telegram_goes_in_pieces_and_never_twice() {
    // Each is two units of UTF-16.
    let line = format!("{}\n", "🌧".repeat(1_000));
    let long = format!("{}{}", line.repeat(3), "word ".repeat(1_000));
    let pieces = wire::messages(&long);
    assert_eq!(pieces.concat(), long);
    let units = |text: &str| text.encode_utf16().count();
    assert!(pieces.iter().all(|piece| units(piece) <= 4_096));
    assert!(pieces[0].ends_with('\n') && pieces[2].ends_with(' '));
    // A text with no place to cut it is cut all the same.
    assert_eq!(wire::messages(&"x".repeat(5_000)).len(), 2);

    let sent = |id: u64| ok(&format!(r#"{{"message_id":{id}}}"#));
    let api = Api::of((1..=9).map(sent));
    let delivered = sends(&api, &long).unwrap();
    assert_eq!(delivered.message, pieces.len().to_string());
    // What stops the second leaves the first where it is.
    let api = Api::of([sent(1), failed(500)]);
    assert_eq!(sends(&api, &long), Err(BridgeError::Uncertain));
    let api = Api::of([]);
    assert_eq!(sends(&api, ""), Err(BridgeError::Malformed));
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
        InvalidBase.to_string(),
    ] {
        assert!(!shown.contains("between"), "{shown}");
        assert!(!shown.contains("telegram.test"), "{shown}");
    }
}
