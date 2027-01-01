// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a request that carries a credential may say itself, and what of its
//! answer is passed on.

use prima::teller::{RequestHead, TellerRefusal};

use super::children::guest;
use super::*;

pub(super) const SENDER: &str = "r:local.sender";

/// Its person holds a reagent with a key placed in a query, and one placed in
/// a header that no rule knows for a credential's.
pub(super) async fn holds_sender(home: &Home) {
    let need = |place: &str, name: &str| {
        json!({
            "type": "api_key:example.com", "reason": "to send", "fields": [],
            "hosts": ["example.com"],
            "attach": { "in": place, "name": name, "template": "{value}" },
        })
    };
    let declares = json!({
        "caps": { "egress": { "domains": ["example.com"] } },
        "needs": { "asked": need("query", "api_key"), "said": need("header", "X-Tenant") },
    });
    home.holds_reagent("sender", declares).await;
}

async fn sender(lines: Vec<LineAnswer>, custody: FakeCustody) -> (Home, Worker, Runner) {
    let (home, mut worker) = home(lines, custody).await;
    holds_sender(&home).await;
    let (_, _, runner) = attached(&home, &mut worker, SENDER, "api#go").await;
    (home, worker, runner)
}

pub(super) fn request(
    ask_no: u8,
    connection: &str,
    query: &str,
    headers: &[(&str, &str)],
) -> String {
    let request = json!({
        "ask_no": ask_no, "call_id": call_id(ask_no), "connection": connection,
        "headers": headers, "method": "GET", "purpose": "fetch",
        "url": format!("https://example.com/items{query}"),
    });
    request.to_string()
}

/// Every request the teller was handed.
fn heads(home: &Home) -> Vec<RequestHead> {
    let asked = home.custody.asked().into_iter();
    let head = |(job, _)| match job {
        Job::Send { head, .. } => head,
        _ => panic!("a request is sent"),
    };
    asked.map(head).collect()
}

/// A part of an answer could hold a part of a credential that it echoes.
#[tokio::test]
async fn no_part_of_an_answer_is_asked_for() {
    let custody = FakeCustody::default().answers(Ok(head()));
    let (home, _worker, mut runner) = sender(vec![LineAnswer::Allow], custody).await;
    let parts = [
        ("Range", "bytes=0-9"),
        ("if-range", "\"v1\""),
        ("Request-Range", "bytes=0-9"),
        ("accept", "text/plain"),
    ];
    let sent = request(1, "said", "", &parts);
    let sent = runner.call(Callback::AttachedFetch, &sent).await;
    assert!(matches!(sent, Reply::Frames(_)), "{sent:?}");
    let [sent] = heads(&home).try_into().ok().unwrap();
    assert_eq!(
        sent.headers,
        [("accept".to_owned(), "text/plain".to_owned())]
    );
}

/// Where the credential goes is the home's to fill, and nobody is asked
/// about a request that fills it itself.
#[tokio::test]
async fn a_guest_says_nothing_where_the_credential_goes() {
    let custody = FakeCustody::default().answers(Ok(head()));
    let (home, _worker, mut runner) = sender(vec![LineAnswer::Allow], custody).await;
    let mut call = async |request: String| runner.call(Callback::AttachedFetch, &request).await;
    for query in [
        "?api_key=mine",
        "?api_key",
        "?q=1&api_key=mine&api_key=again",
        "?q=1;api_key=mine",
        "?API_Key=mine",
        "?api%5Fkey=mine",
        "?%61%70%69_%4b%45%59=mine",
        "?+api_key=mine",
        "?api_key[]=mine",
        // One nobody can read may be it.
        "?api%5=mine",
        "?api%ff=mine",
    ] {
        let refused = call(request(1, "asked", query, &[])).await;
        assert_eq!(guest(refused), "invalid_request", "{query}");
    }
    let refused = call(request(1, "said", "", &[("x-tenant", "mine")])).await;
    assert_eq!(guest(refused), "credential_header_refused");
    assert!(home.custody.asked().is_empty());
    // The number is still the call's, and what only looks alike is sent.
    let alike = "?my_api_key=1&api_keys=2&q=api_key&q=api_key%3D3";
    let sent = call(request(1, "asked", alike, &[])).await;
    assert!(matches!(sent, Reply::Frames(_)), "{sent:?}");
    let [sent] = heads(&home).try_into().ok().unwrap();
    assert_eq!(sent.url, format!("https://example.com/items{alike}"));
}

/// Whoever answers in parts unasked, or compressed, is not passed on. The run
/// is told so, and its request is one that was answered: nobody has to wonder
/// whether it was sent.
#[tokio::test]
async fn a_run_is_told_why_an_answer_is_not_passed_on() {
    let custody = FakeCustody::default().answers(Ok(Answer::Refused {
        why: TellerRefusal::Unmaskable,
        sent: true,
    }));
    let (home, mut worker) = home(vec![LineAnswer::Allow], custody).await;
    holds_sender(&home).await;
    let (run, _, mut runner) = attached(&home, &mut worker, SENDER, "api#go").await;
    let sent = request(1, "said", "", &[]);
    let Reply::Frames(frames) = runner.call(Callback::AttachedFetch, &sent).await else {
        panic!("it is answered by frames")
    };
    let [Frame::Error { kind, message, .. }] = frames.as_slice() else {
        panic!("one error frame, of {frames:?}")
    };
    assert_eq!(kind, "http_error");
    assert_eq!(
        message,
        "The response came in parts or compressed, which CYFR can't check, so it isn't passed on."
    );
    assert_eq!(home.run(run).await.unwrap().uncertain_posts, []);
}
