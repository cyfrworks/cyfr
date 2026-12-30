// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The same with the teller that is shipped, as a user of its own, and a
//! provider at the end of a real TLS connection: the key goes from its
//! person's browser to the provider, and nobody between has it.

#[path = "../../../../../sanctum/tests/live/teller.rs"]
#[expect(
    dead_code,
    unreachable_pub,
    reason = "it is the teller of every test that has a real one"
)]
mod teller;

use std::net::{SocketAddrV4, TcpListener};

use opus::EgressPolicy;
use prima::Activation;
use prima::dest::{HostPattern, Scheme};
use prima::mask::MIN_LAG_BYTES;
use prima::teller::{Binding, Opening};
use sanctum::Custody;
use sanctum::ops::{VaultHandlers, VaultPut};
use sanctum::testing::recipient::seal_as_a_browser;

use super::*;
use teller::{Authority, Teller, UPSTREAM, own_address};

const SECRET: &str = "sk-ant-canary/0123+456789";

/// One piece of an answer that comes in pieces.
fn chunk(text: &str) -> String {
    format!("{:x}\r\n{text}\r\n", text.len())
}

impl Home {
    /// Has its person keep the provider's key, which their browser sealed for
    /// the teller alone, and which may go to `to`.
    async fn keeps_sealed(&self, to: &Destination) {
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
            entry: key(),
            revision: 1,
            kind: CredentialKind::ApiKey,
            destination: to.clone(),
            disclosable: false,
            oauth: None,
        };
        let document = json!({ "value": SECRET }).to_string();
        let args = json!({
            "entry": key(), "revision": 1, "name": "Anthropic", "kind": "api_key",
            "disclosable": false, "destination": to,
            "sealed": seal_as_a_browser(&greeted.intake, &binding, &document),
        });
        let puts = async |raw| {
            let first = self.sanctum.clone();
            let gate = self.sanctum.gate();
            let answered = gate.answer::<VaultPut>(
                &self.who,
                raw,
                move |call| Box::pin(async move { VaultHandlers::put(&*first, call).await }),
                sanctum::unrepeatable,
            );
            answered.await.map(drop)
        };
        let card = puts(raw(&args)).await.unwrap_err().card().unwrap();
        signs(&self.sanctum, &self.who, card).await;
        let signed = RawCall {
            confirmation: Some(card),
            ..raw(&args)
        };
        puts(signed).await.unwrap();
    }
}

#[tokio::test]
async fn a_key_reaches_its_provider_and_nobody_else() {
    let authority = Authority::new();
    let teller = Teller::start(&[&authority.root()]);
    // Nobody else takes the port between.
    let free = TcpListener::bind((own_address(), 0)).unwrap();
    let port = free.local_addr().unwrap().port();
    drop(free);
    let mut provider = authority.serves(SocketAddrV4::new(own_address(), port), 1);

    let backends = FakeBackends::serve().await;
    let at = backends.address();
    let gate = |parts| (LiveGate.sanctum(parts), None);
    let custody = Custody::new(&teller.socket());
    let own = endpoint(backends.root(), at.clone());
    let home = Home::with_custody(custody, backends, (Some(own), None), gate);
    let home = home.signed_in().await;
    let egress = EgressPolicy {
        private_hosts: vec![UPSTREAM.to_owned()],
        own: Vec::new(),
    };
    let hosts = Hosts::default()
        .at(UPSTREAM, own_address().into())
        .under(egress);
    let locus = endpoint(home.backends.root(), at);
    let opus = hosts.opus(home.sanctum.clone(), home.compendium.clone(), locus);
    let home = Home {
        opus: Arc::new(opus),
        ..home
    };
    let to = Destination {
        hosts: vec![HostPattern::parse(UPSTREAM).unwrap()],
        scheme: Scheme::Https,
        port,
        methods: vec![Method::Post],
        paths: Vec::new(),
    };
    home.keeps_sealed(&to).await;
    // The driver asks once, and again once that was answered.
    let program = FakeBrain::scripted(&home.backends, brain::COMMAND, |told| {
        let id = told["id"].as_str().unwrap_or_default();
        Some(match told["t"].as_str()? {
            "post" => vec![
                json!({ "t": "accepted", "id": id }),
                request("r1", "/v1/messages", 2),
            ],
            "more" => vec![body(id, b"{}"), more(id, 1 << 20)],
            "over" if id == "r1" => vec![request("r2", "/v1/messages", 0)],
            _ => return None,
        })
    });
    let mut args = keyed(brain::COMMAND, "anthropic");
    args["keys"][0]["url"] = json!(format!("https://{UPSTREAM}:{port}/llm"));
    home.signs_for(&args, false).await;
    let of = Keyed {
        home,
        custody: FakeCustody::default(),
        program,
    };

    // The provider says the key back to whoever asks, in a header and in what
    // it streams, there cut in two, and goes on only once the driver has what
    // it said first: more than the teller keeps back of an answer that has
    // not ended.
    let (half, rest) = SECRET.split_at(10);
    let one = format!("event: one\ndata: {}\n\n", "x".repeat(MIN_LAG_BYTES));
    let answer = format!(
        "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nx-echo: {SECRET}\r\n\
         transfer-encoding: chunked\r\n\r\n{}{}",
        chunk(&one),
        chunk(&format!("data: you sent {half}")),
    );
    let asked = tokio::task::spawn_blocking(move || {
        let asked = provider.answers(&answer);
        (provider, asked)
    });
    let _brain = of.asks().await;
    let (mut provider, asked) = asked.await.unwrap();
    let asked: Vec<_> = asked.split("\r\n").collect();
    assert_eq!(asked[0], "POST /llm/v1/messages HTTP/1.1");
    assert!(
        asked.contains(&&*format!("x-api-key: {SECRET}")),
        "{asked:?}"
    );
    assert!(asked.contains(&"anthropic-version: 2023-06-01"));
    assert!(!asked.iter().any(|line| line.contains(SENTINEL)));
    assert_eq!(asked.last(), Some(&"{}"));

    let first = of.told("body", 1).await;
    let first = b64::decode(first[0]["data"].as_str().unwrap()).unwrap();
    assert!(first.starts_with(b"event: one\n"));
    assert!(of.program.heard("over").is_empty(), "it goes on");
    provider.goes_on(&chunk(rest));
    provider.goes_on(&chunk("\n\nevent: two\n\n"));
    provider.goes_on("0\r\n\r\n");
    assert_eq!(of.why().await, None);
    drop(provider);

    let response = of.program.heard("response").remove(0);
    let echo = json!({ "name": "x-echo", "value": "[REDACTED]" });
    assert!(response["headers"].as_array().unwrap().contains(&echo));
    let came = of.program.heard("body").into_iter();
    let came = came.map(|it| b64::decode(it["data"].as_str().unwrap()).unwrap());
    let came = String::from_utf8(came.collect::<Vec<_>>().concat()).unwrap();
    assert_eq!(
        came,
        format!("{one}data: you sent [REDACTED]\n\nevent: two\n\n")
    );
    // Neither the program's space nor a word it was told has any of it.
    let start = &of.home.backends.running()[0].1;
    assert!(start.environment.is_empty());
    let told = format!("{:?}", of.program.told());
    assert!(![SECRET, half, rest].iter().any(|it| told.contains(it)));

    // Nobody is there for the second. Once it is taken back nobody is asked.
    assert_eq!(of.told("over", 2).await[1]["why"], "unreached");
    revokes(&of.home.sanctum, key()).await;
    of.home.backends.has(
        &of.home.backends.running()[0].0,
        vec![Does::line(&request("r3", "/v1/messages", 0).to_string())],
    );
    assert_eq!(of.told("over", 3).await[2]["why"], "refused");
}
