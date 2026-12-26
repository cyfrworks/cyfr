// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a use of a tool comes to, by whatever its server answers and however
//! the answer fails. It leaves the home once: of an answer that says nothing
//! was done it is refused, and of any other that is none nobody knows. The
//! one it is made again after is the one the protocol says opens another
//! session.

use prima::Reason;

use super::*;

/// What becomes of a request to the server.
#[derive(Clone, Copy)]
enum Meets {
    /// It is answered so: a status, one header where there is one, and a
    /// body.
    Answered(u16, Option<(&'static str, &'static str)>, &'static str),
    /// The teller could not reach the server.
    NotSent,
    /// The connection was cut before the server answered.
    Cut,
}

use Meets::{Answered, Cut, NotSent};

const fn status(status: u16) -> Meets {
    Answered(status, None, "")
}

const UNCERTAIN: (Class, &str) = (Class::Uncertain, "tool_use_uncertain");
const TURNED_AWAY: (Class, &str) = (Class::Unavailable, "tool_server_turned_away");
const NOT_LET_IN: (Class, &str) = (Class::SetupRequired, "tool_server_not_let_in");
const TOO_OFTEN: (Class, &str) = (Class::RateLimited, "tool_server_asked_too_often");
const ELSEWHERE: (Class, &str) = (Class::Forbidden, "tool_server_sends_elsewhere");

/// Each case, and what whoever used the tool is told.
const CASES: [(&str, Meets, (Class, &str)); 47] = [
    // It is taken, and no answer is read.
    ("nothing said", status(200), UNCERTAIN),
    ("taken alone", status(202), UNCERTAIN),
    ("without a body", status(204), UNCERTAIN),
    (
        "cut within the answer",
        Answered(200, None, r#"{"jsonrpc":"2.0","id":4,"res"#),
        UNCERTAIN,
    ),
    (
        "cut within a stream",
        Answered(
            200,
            Some(("content-type", "text/event-stream")),
            ": hello\n\ndata: {\"jsonr",
        ),
        UNCERTAIN,
    ),
    (
        "another's answer",
        Answered(200, None, r#"{"jsonrpc":"2.0","id":1,"result":{}}"#),
        UNCERTAIN,
    ),
    // It was sent on, and a credential follows nowhere.
    (
        "moved",
        Answered(301, Some(("location", "/mcp/")), ""),
        ELSEWHERE,
    ),
    (
        "found",
        Answered(302, Some(("location", "/login")), ""),
        ELSEWHERE,
    ),
    (
        "for now",
        Answered(307, Some(("location", "/mcp/")), ""),
        ELSEWHERE,
    ),
    (
        "for good",
        Answered(308, Some(("location", "/mcp/")), ""),
        ELSEWHERE,
    ),
    // What was done is told somewhere else, or is as it was.
    (
        "see another",
        Answered(303, Some(("location", "/done")), ""),
        UNCERTAIN,
    ),
    ("as it was", status(304), UNCERTAIN),
    // It was not taken.
    ("not read", status(400), TURNED_AWAY),
    (
        "not read, in words",
        Answered(400, Some(("content-type", "text/plain")), "Bad Request"),
        TURNED_AWAY,
    ),
    (
        "not read, by its header",
        Answered(
            400,
            None,
            r#"{"jsonrpc":"2.0","id":4,"error":{"code":-32020,"message":"no"}}"#,
        ),
        TURNED_AWAY,
    ),
    (
        "no such tool, by a status",
        Answered(
            400,
            None,
            r#"{"jsonrpc":"2.0","id":4,"error":{"code":-32602,"message":"no"}}"#,
        ),
        TURNED_AWAY,
    ),
    (
        "no such method, by a status",
        Answered(
            400,
            None,
            r#"{"jsonrpc":"2.0","id":4,"error":{"code":-32601,"message":"no"}}"#,
        ),
        TURNED_AWAY,
    ),
    ("no credential", status(401), NOT_LET_IN),
    ("to be paid", status(402), TURNED_AWAY),
    ("not allowed", status(403), NOT_LET_IN),
    ("no such way", status(405), TURNED_AWAY),
    ("no such form", status(406), TURNED_AWAY),
    ("in the way", status(409), TURNED_AWAY),
    ("gone", status(410), TURNED_AWAY),
    ("too large", status(413), TURNED_AWAY),
    ("not that kind", status(415), TURNED_AWAY),
    ("not to be done", status(422), TURNED_AWAY),
    ("held", status(423), TURNED_AWAY),
    ("too early", status(425), TURNED_AWAY),
    ("too much of a head", status(431), TURNED_AWAY),
    ("not by law", status(451), TURNED_AWAY),
    ("too often", status(429), TOO_OFTEN),
    (
        "too often, with a wait",
        Answered(429, Some(("retry-after", "1")), ""),
        TOO_OFTEN,
    ),
    // Whoever answers waited for no more of it, and does not say what its
    // server had by then.
    ("not waited for", status(408), UNCERTAIN),
    ("hung up on", status(499), UNCERTAIN),
    (
        "not waited for, in words",
        Answered(
            408,
            None,
            r#"{"jsonrpc":"2.0","id":4,"error":{"code":-32000,"message":"late"}}"#,
        ),
        UNCERTAIN,
    ),
    // It met trouble, wherever it was by then.
    ("trouble", status(500), UNCERTAIN),
    ("not made", status(501), UNCERTAIN),
    ("a gateway's", status(502), UNCERTAIN),
    (
        "not now",
        Answered(503, Some(("retry-after", "1")), ""),
        UNCERTAIN,
    ),
    ("a gateway late", status(504), UNCERTAIN),
    ("a gateway lost", status(520), UNCERTAIN),
    (
        "trouble, in words",
        Answered(
            500,
            None,
            r#"{"jsonrpc":"2.0","id":4,"error":{"code":-32603,"message":"no"}}"#,
        ),
        UNCERTAIN,
    ),
    // No status is any of these.
    ("no answer to a request", status(100), UNCERTAIN),
    ("no status", status(999), UNCERTAIN),
    // It never left, and it left and was not answered.
    (
        "not reached",
        NotSent,
        (Class::Unavailable, "connect_failed"),
    ),
    ("cut before the answer", Cut, UNCERTAIN),
];

impl Home {
    /// The next request to the server meets this.
    fn meets(&self, what: Meets) {
        self.asked.fetch_add(1, Ordering::Relaxed);
        let refused = |class, reason| {
            let why = Refusal::new(class, Reason::new(reason), "Not this time.");
            drop(self.custody.clone().answers(Err(why)));
        };
        match what {
            Answered(status, header, body) => {
                self.responds(status, header.as_slice(), body.as_bytes());
            }
            NotSent => refused(Class::Unavailable, "connect_failed"),
            Cut => refused(Class::Uncertain, "send_uncertain"),
        }
    }

    /// The next request opens the session `name` of the older revision, and
    /// the server is told that whoever did is ready.
    fn shakes_hands(&self, name: &str) {
        let id = self.asked.fetch_add(1, Ordering::Relaxed) + 1;
        let result = json!({ "capabilities": { "tools": {} } });
        let answer = json!({ "jsonrpc": "2.0", "id": id, "result": result }).to_string();
        self.responds(200, &[("Mcp-Session-Id", name)], answer.as_bytes());
        self.responds(202, &[], b"");
    }

    /// A home whose `github` speaks the current revision, or the older one
    /// in a session, and offers `get`.
    async fn speaking(is_older: bool) -> Self {
        if !is_older {
            return Self::with(json!([tool("get")])).await;
        }
        let home = Self::open();
        let args = json!({ "server": "github", "at": home.at(URL) });
        home.connects(args).await.unwrap();
        home.meets(status(400));
        home.shakes_hands("session-0001");
        home.answers(json!({ "tools": [tool("get")] }));
        home.round().await;
        assert_eq!(home.stands(home.me, "github").await["state"], "connected");
        home
    }

    /// Uses `get`: what came of it, and the methods the server was sent.
    async fn used(&self) -> (Result<Value, GateRejection>, Vec<String>) {
        let before = self.sent().len();
        let call = uses(None, "get", json!({}));
        let came = self.call(&person(self.me), call).await;
        let sent = self.sent().split_off(before).into_iter();
        (came, sent.map(|(_, _, method)| method).collect())
    }

    /// The session the last request was made in.
    fn session(&self) -> Option<String> {
        let (job, _) = self.custody.asked().pop().unwrap();
        let Job::Send { head, .. } = job else {
            unreachable!("the teller is asked to send")
        };
        let mut headers = head.headers.into_iter();
        let found = headers.find(|(name, _)| name == "mcp-session-id");
        found.map(|(_, value)| value)
    }
}

/// A server that is asked for anything beside the use is asked by nobody
/// who used it: only a greeting finds which revision one speaks.
#[tokio::test]
async fn a_use_leaves_the_home_once_whatever_it_meets() {
    let mut wrong = Vec::new();
    for is_older in [false, true] {
        let home = Home::speaking(is_older).await;
        for (name, meets, expected) in CASES {
            home.meets(meets);
            let (came, sent) = home.used().await;
            let came = why(came);
            let told = (came.0, came.1.as_str());
            if told != expected || sent != ["tools/call"] {
                wrong.push(format!("{name}, older: {is_older}: {told:?} by {sent:?}"));
            }
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}

/// In the current revision nothing is a session, and a server that is not
/// there is one that turns the use away, in whatever words.
#[tokio::test]
async fn nothing_is_there_without_a_session_to_have_ended() {
    let method = r#"{"jsonrpc":"2.0","id":4,"error":{"code":-32601,"message":"no"}}"#;
    let home = Home::speaking(false).await;
    for body in ["", method] {
        home.meets(Answered(404, None, body));
        let (came, sent) = home.used().await;
        assert_eq!(why(came), (TURNED_AWAY.0, TURNED_AWAY.1.to_owned()));
        assert_eq!(sent, ["tools/call"]);
    }
}

/// A request that names a session is answered 404 once its server ended that
/// session, and whoever is told so opens another (MCP 2025-03-26, Transports,
/// Session Management, 3 and 4). The use is made in that one, once.
#[tokio::test]
async fn a_use_in_a_session_that_ended_is_made_in_the_next() {
    const AGAIN: [&str; 4] = [
        "tools/call",
        "initialize",
        "notifications/initialized",
        "tools/call",
    ];
    let home = Home::speaking(true).await;
    home.meets(status(404));
    home.shakes_hands("session-0002");
    home.answers(json!({ "content": [] }));
    let (came, sent) = home.used().await;
    assert_eq!(came.unwrap()["returned"]["failed"], false);
    assert_eq!(sent, AGAIN);
    assert_eq!(home.session().as_deref(), Some("session-0002"));
    // One that knows nobody in the session it has just opened is given up,
    // and so is one that opens none.
    home.meets(status(404));
    home.shakes_hands("session-0003");
    home.meets(status(404));
    let (came, sent) = home.used().await;
    assert_eq!(
        why(came),
        (Class::Unavailable, "tool_server_forgets".into())
    );
    assert_eq!(sent, AGAIN);
    let home = Home::speaking(true).await;
    home.meets(status(404));
    home.meets(status(500));
    let (came, sent) = home.used().await;
    assert_eq!(
        why(came),
        (Class::Unavailable, "tool_server_troubled".into())
    );
    assert_eq!(sent, AGAIN[..2]);
}

/// Its server holds the request and says nothing, and then the head of an
/// answer and nothing more.
#[tokio::test]
async fn a_use_that_is_never_answered_is_waited_for_as_long_as_it_may_take() {
    for begun in [
        None,
        Some((
            Answer::Head {
                status: 200,
                headers: Vec::new(),
            },
            vec![b"{".to_vec()],
        )),
    ] {
        let home = Home::speaking(false).await;
        let (_, let_go) = home.custody.clone().stalls(begun);
        let before = home.sent().len();
        let used = home.used();
        let waits = async {
            while home.custody.asked().len() == before {
                tokio::task::yield_now().await;
            }
            // From here only the clock ends it.
            tokio::time::pause();
            let began = tokio::time::Instant::now();
            let_go.cancelled().await;
            began.elapsed()
        };
        let ((came, sent), waited) = tokio::join!(used, waits);
        assert_eq!(why(came), (UNCERTAIN.0, UNCERTAIN.1.to_owned()));
        assert_eq!(sent, ["tools/call"]);
        assert!((100..=110).contains(&waited.as_secs()), "{waited:?}");
        tokio::time::resume();
    }
}
