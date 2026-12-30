// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The same with the teller that is shipped, as a user of its own, and a
//! server at the end of a real TLS connection: what the server answers is
//! heard as the teller passes it on.

use std::net::{SocketAddrV4, TcpListener};

use prima::Activation;
use prima::teller::{Binding, Opening};
use sanctum::ops::{VaultHandlers, VaultPut};
use sanctum::testing::athanor_kept;
use sanctum::testing::recipient::seal_as_a_browser;

use super::*;
use crate::live_teller::{Authority, Secured, Teller, UPSTREAM, own_address};

const SECRET: &str = "sk-tools-canary/0123+456789";

impl Home {
    /// Has its person keep the server's key, which their browser sealed for
    /// the teller alone, and which may go to `to`.
    async fn keeps_sealed(&self, who: &Caller, to: &Destination) {
        let store = self.sanctum.store();
        let opening = Opening {
            activation: Activation::mint(1, [1; 10]),
            generation: store.generation(),
            authority_rev: 0,
        };
        let custody = self.sanctum.custody();
        let greeted = custody.hello(store.home(), Some(opening)).await.unwrap();
        let binding = Binding {
            home: store.home(),
            athanor: athanor_kept(&self.sanctum, self.me).await,
            entry: self.key,
            revision: 1,
            kind: CredentialKind::ApiKey,
            destination: to.clone(),
            placement: Some(Placement::declared("authorization: Bearer {}")),
            disclosable: false,
            oauth: None,
        };
        let document = json!({ "value": SECRET }).to_string();
        let args = json!({
            "entry": self.key, "revision": 1, "name": "Tools", "kind": "api_key",
            "disclosable": false, "destination": to, "placement": binding.placement,
            "sealed": seal_as_a_browser(&greeted.intake, &binding, &document),
        });
        let puts = async |raw| {
            let first = self.sanctum.clone();
            let answered = self.sanctum.gate().answer::<VaultPut>(
                who,
                raw,
                move |call| Box::pin(async move { VaultHandlers::put(&*first, call).await }),
                unrepeatable,
            );
            answered.await.map(drop)
        };
        let card = puts(raw(None, &args)).await.unwrap_err().card().unwrap();
        signs(&self.sanctum, who, card).await;
        let signed = RawCall {
            confirmation: Some(card),
            ..raw(None, &args)
        };
        puts(signed).await.unwrap();
    }
}

/// Reads the server's next request, and answers it with what `answer` makes
/// of its number. The connection is the server's to end.
fn serves(server: &mut Secured, answer: impl FnOnce(&Value) -> String) -> Vec<String> {
    let asked = server.answers("");
    let (head, body) = asked.split_once("\r\n\r\n").unwrap();
    let body: Value = serde_json::from_str(body).unwrap();
    server.goes_on(&answer(&body["id"]));
    head.split("\r\n").map(str::to_owned).collect()
}

/// `result` as the answer to the request `id`.
fn answer(id: &Value, result: &Value) -> String {
    json!({ "jsonrpc": "2.0", "id": id, "result": result }).to_string()
}

/// An answer that is whole, and says how long it is.
fn whole(id: &Value, result: &Value) -> String {
    let body = answer(id, result);
    format!(
        "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n{body}",
        body.len()
    )
}

/// An answer that is one event of a stream, which does not end with it.
fn streamed(id: &Value, result: &Value) -> String {
    let event = format!("event: message\ndata: {}\n\n", answer(id, result));
    format!(
        "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n\
         transfer-encoding: chunked\r\n\r\n{:x}\r\n{event}\r\n",
        event.len()
    )
}

/// A server may answer in a stream and keep it open for whatever it says
/// next. Its answer is heard as it ends, though it holds the beginning of the
/// key it was asked with. This holds the teller to letting a line out as it
/// ends: were all of an answer kept back a set length, the end of this one
/// would wait for bytes that never come.
#[tokio::test]
async fn a_server_that_keeps_its_stream_open_is_heard_as_it_answers() {
    let authority = Authority::new();
    let teller = Teller::start(&[&authority.root()]);
    // Nobody else takes the port between.
    let free = TcpListener::bind((own_address(), 0)).unwrap();
    let port = free.local_addr().unwrap().port();
    drop(free);
    let mut server = authority.serves(SocketAddrV4::new(own_address(), port), 3);

    let egress = EgressPolicy {
        private_hosts: vec![UPSTREAM.to_owned()],
        own: Vec::new(),
    };
    let hosts = Hosts::default().at(UPSTREAM, own_address().into());
    let custody = Custody::new(&teller.socket());
    let gate = |parts| LiveGate.sanctum(parts);
    let mut home = Home::of(None, hosts, egress, |_| custody, gate);
    let (browser, me, _) = signed_in(&home.sanctum).await;
    home.me = me;
    let to = Destination {
        hosts: vec![HostPattern::parse(UPSTREAM).unwrap()],
        scheme: Scheme::Https,
        port,
        methods: vec![Method::Post],
        paths: Vec::new(),
    };
    home.keeps_sealed(&browser, &to).await;

    let url = format!("https://{UPSTREAM}:{port}/mcp");
    let args = json!({ "server": "github", "at": home.at(&url), "tools": ["get"] });
    let card = home.create(&browser, raw(None, &args)).await.unwrap_err();
    let card = card.card().unwrap();
    signs(&home.sanctum, &browser, card).await;
    let signed = RawCall {
        confirmation: Some(card),
        ..raw(None, &args)
    };
    home.create(&browser, signed).await.unwrap();

    // It says what it offers, each answer whole.
    let offers = tokio::task::spawn_blocking(move || {
        let capabilities = json!({ "capabilities": { "tools": {} } });
        serves(&mut server, |id| whole(id, &capabilities));
        let tools = json!({ "tools": [tool("get")] });
        serves(&mut server, |id| whole(id, &tools));
        server
    });
    home.round().await;
    let mut server = offers.await.unwrap();
    let listed = home.list_by(&browser, json!({})).await.unwrap();
    assert_eq!(listed["servers"]["servers"][0]["state"], "connected");

    // The use is answered in a stream that the server does not end.
    let said = json!({ "content": [{ "type": "text", "text": &SECRET[..12] }] });
    let result = said.clone();
    let asked = tokio::task::spawn_blocking(move || {
        let asked = serves(&mut server, |id| streamed(id, &result));
        (server, asked)
    });
    let used = home.call(&browser, uses(None, "get", json!({}))).await;
    let (server, asked) = asked.await.unwrap();
    assert!(
        asked.contains(&format!("authorization: Bearer {SECRET}")),
        "{asked:?}"
    );
    let ToolserverCallAnswer::Returned {
        content,
        cut,
        failed,
    } = serde_json::from_value(used.unwrap()).unwrap()
    else {
        panic!("nobody is asked here");
    };
    assert_eq!(serde_json::from_str::<Value>(&content).unwrap(), said);
    assert!(!cut && !failed);
    drop(server);
}
