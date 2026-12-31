// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A server that is connected with no credential. What it is asked goes by no
//! teller, and is held to all that a request with one is held to.

use opus::ops::{RunHandlers, RunStart};
use prima::Reason;
use sanctum::Unattached;

use super::*;

const TOOLS: &str = r#"[{"name":"get","inputSchema":{"type":"object"}}]"#;

fn at(url: &str) -> Value {
    json!({ "url": { "url": url } })
}

fn as_json(status: u16, home: &Home, body: &Value) {
    let headers = vec![("content-type".to_owned(), "application/json".to_owned())];
    // In two pieces, as a body comes.
    let body = body.to_string().into_bytes();
    let (one, other) = body.split_at(body.len() / 2);
    let pieces = vec![one.to_vec(), other.to_vec()];
    home.hosts.outside().answers(status, headers, pieces);
}

/// The next request is answered `result`.
fn answers(home: &Home, result: &Value) {
    let id = home.asked.fetch_add(1, Ordering::Relaxed) + 1;
    let body = json!({ "jsonrpc": "2.0", "id": id, "result": result });
    as_json(200, home, &body);
}

/// A home whose `github` is at `url`, takes no credential and offers a tool.
async fn connected(url: &str, hosts: Hosts, egress: EgressPolicy) -> Home {
    let home = Home::on(hosts, egress);
    let args = json!({ "server": "github", "at": at(url) });
    home.connects(args).await.unwrap();
    answers(&home, &json!({ "capabilities": { "tools": {} } }));
    let tools: Value = serde_json::from_str(TOOLS).unwrap();
    answers(&home, &json!({ "tools": tools }));
    home.round().await;
    let stands = home.stands(home.me, "github").await;
    assert_eq!(stands["state"], "connected", "{stands}");
    home
}

async fn over_tls() -> Home {
    connected(URL, hosts(), listed(&[])).await
}

fn method(request: &Unattached) -> String {
    let body: Value = serde_json::from_slice(&request.body).unwrap();
    body["method"].as_str().unwrap().to_owned()
}

#[tokio::test]
async fn it_is_asked_and_used_with_no_teller_and_no_credential() {
    let home = over_tls().await;
    let said = json!({ "content": [{ "type": "text", "text": "Hello." }] });
    answers(&home, &said);
    let me = person(home.me);
    let used = home.call(&me, uses(None, "get", json!({}))).await;
    let returned = used.unwrap()["returned"]["content"].clone();
    let returned: Value = serde_json::from_str(returned.as_str().unwrap()).unwrap();
    assert_eq!(returned, said);

    let sent = home.hosts.outside().sent();
    let methods: Vec<_> = sent.iter().map(method).collect();
    assert_eq!(methods, ["server/discover", "tools/list", "tools/call"]);
    for request in &sent {
        assert_eq!(request.head.url, URL);
        assert_eq!(request.address, (public(), 443).into());
        assert_eq!(request.limits.request_bytes, request.body.len() as u64);
        assert!(request.limits.response_bytes > 0 && request.limits.timeout_ms > 0);
        let named = |name: &str| request.head.headers.iter().any(|(it, _)| it == name);
        assert!(named("content-type") && !named("authorization"));
    }
    assert!(home.custody.asked().is_empty());
}

/// Where a request may go is no word of the Locus's: a home that has none
/// uses its people's servers, with a credential and with none. What would run
/// on one is refused.
#[tokio::test]
async fn a_home_with_no_locus_uses_its_servers_and_runs_nothing() {
    let home = over_tls().await;
    home.has("other", URL, serde_json::from_str(TOOLS).unwrap())
        .await;
    let me = person(home.me);
    let said = json!({ "content": [] });
    answers(&home, &said);
    let used = home.call(&me, uses(None, "get", json!({}))).await;
    assert!(used.is_ok(), "{used:?}");
    home.answers(said);
    let with_one = json!({ "server": "other", "tool": "get", "arguments": {} });
    let used = home.call(&me, raw(None, &with_one)).await;
    assert!(used.is_ok(), "{used:?}");
    assert!(!home.custody.asked().is_empty());

    let start = json!({ "entry": "r:local.http", "function": "api#fetch", "input": {} });
    let first = home.opus.clone();
    let started = home.sanctum.gate().answer::<RunStart>(
        &me,
        raw(None, &start),
        |call| Box::pin(async move { RunHandlers::start(&*first, call).await }),
        unrepeatable,
    );
    let no = started.await.expect_err("nothing would run it");
    assert_eq!(no.class(), Class::Unavailable);
    assert_eq!(no.refusal().reason.as_str(), "locus_unavailable");
}

/// In the clear only to a host its operator listed, whose address is a
/// private one.
#[tokio::test]
async fn one_of_the_operators_own_network_is_reached_in_the_clear() {
    let private: IpAddr = "10.0.0.7".parse().unwrap();
    let hosts = Hosts::default().at("tools.lan", private);
    let url = "http://tools.lan:8080/mcp";
    let home = connected(url, hosts, listed(&["tools.lan"])).await;
    let sent = home.hosts.outside().sent();
    assert!(sent.iter().all(|it| it.address == (private, 8080).into()));
    let home = Home::open();
    let args = json!({ "server": "github", "at": at("http://tools.example/mcp") });
    let refused = home.create(&person(home.me), raw(None, &args)).await;
    assert_eq!(reason(refused), "server_address_invalid");
}

/// A name that is at an address nobody may reach: the machine's own, one of a
/// private network, the home's own services'.
#[tokio::test]
async fn no_address_that_is_not_everybodys_is_asked_anything() {
    for address in [
        "127.0.0.1",
        "10.0.0.7",
        "169.254.169.254",
        "93.184.216.7",
        "::1",
    ] {
        let home = Home::on(
            Hosts::default().at(HOST, address.parse().unwrap()),
            listed(&["tools.lan"]),
        );
        let args = json!({ "server": "github", "at": at(URL) });
        home.connects(args).await.unwrap();
        home.round().await;
        let stands = home.stands(home.me, "github").await;
        assert_eq!(stands["state"], "failing", "{address}");
        assert_eq!(home.hosts.looked_up(), [HOST], "{address}");
        assert!(home.hosts.outside().sent().is_empty(), "{address}");
    }
}

#[tokio::test]
async fn it_is_sent_on_nowhere_and_asked_once_whatever_comes_of_it() {
    let refusal = |class| Refusal::new(class, Reason::new("outside"), "No.");
    let used = async |meets: fn(&Outside, Refusal), why_not: Refusal| {
        let home = over_tls().await;
        meets(home.hosts.outside(), why_not);
        let me = person(home.me);
        let came = why(home.call(&me, uses(None, "get", json!({}))).await);
        assert_eq!(home.hosts.outside().sent().len(), 3);
        came
    };
    let sent_on = |outside: &Outside, _| {
        let to = ("location".to_owned(), "http://10.0.0.7/".to_owned());
        outside.answers(307, vec![to], vec![]);
    };
    let (class, why) = used(sent_on, refusal(Class::Internal)).await;
    assert_eq!(
        (class, &*why),
        (Class::Forbidden, "tool_server_sends_elsewhere")
    );
    // It never left, or it may have.
    let unsent = used(Outside::refuses, refusal(Class::Unavailable)).await;
    assert_eq!(unsent, (Class::Unavailable, "outside".to_owned()));
    let cut = used(Outside::refuses, refusal(Class::Uncertain)).await;
    assert_eq!(cut.0, Class::Uncertain);
}

/// The server is changed while its host is looked up: what would be asked
/// was decided of one that is no more.
#[tokio::test]
async fn it_is_not_asked_once_it_is_not_what_it_was() {
    let home = Home::on(hosts().holding(HOST), listed(&[]));
    let args = json!({ "server": "github", "at": at(URL) });
    home.connects(args).await.unwrap();
    home.opus.start();
    let (cancel, rounds) = home.tasks.take("opus.tool_servers").unwrap();
    cancel.cancel();
    rounds.await;
    let settles = home.tasks.settle();
    tokio::pin!(settles);
    while home.hosts.looked_up().is_empty() {
        let soon = tokio::time::timeout(std::time::Duration::from_millis(1), &mut settles);
        assert!(soon.await.is_err(), "it waits for the lookup");
    }
    home.delete(home.me, "github").await.unwrap();
    home.hosts.release(HOST);
    settles.await;
    assert!(home.hosts.outside().sent().is_empty());
}
