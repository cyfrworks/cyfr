// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! An account's grant: begun, its code traded, its tokens renewed.

use std::collections::BTreeMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use prima::b64;
use prima::teller::{Answer, CredentialKind, Envelope, Grant, GrantCode, Held, Job, TellerRefusal};
use sha2::{Digest as _, Sha256};
use tokio::io::AsyncWriteExt as _;

use crate::support::{Authority, binding_of, opening, send_job};
use crate::{Heard, Rig, answering, request, run, upstream, with};

const HOSTS: &str = "oauth2.example.com www.example.com";
const SECRET: &str = "GOCSPX-a secret&=";

fn client() -> prima::teller::Binding {
    binding_of(CredentialKind::OauthClient, "oauth2.example.com", false)
}

fn account() -> prima::teller::Binding {
    binding_of(CredentialKind::Oauth, "www.example.com", true)
}

fn job(client: &Held, grant: Grant) -> Job {
    Job::Exchange {
        generation: opening(1),
        client: client.clone(),
        grant,
        timeout_ms: 10_000,
    }
}

async fn client_of(rig: &Rig) -> Held {
    rig.hold(&client(), &format!("{{\"client_secret\":\"{SECRET}\"}}"))
        .await
}

fn refresh(client: &Held, account: &Held) -> Job {
    job(
        client,
        Grant::Refresh {
            account: account.clone(),
            address: "104.18.6.192:443".parse().unwrap(),
        },
    )
}

fn says(status: &str, body: &str) -> String {
    format!(
        "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n{body}",
        body.len()
    )
}

/// The fields of a form, unescaped.
fn fields(body: &[u8]) -> BTreeMap<String, String> {
    let unescaped = |text: &str| {
        let mut out = Vec::new();
        let mut parts = text.split('%');
        out.extend(parts.next().unwrap().bytes());
        for part in parts {
            out.push(u8::from_str_radix(&part[..2], 16).unwrap());
            out.extend(part[2..].bytes());
        }
        String::from_utf8(out).unwrap()
    };
    let body = std::str::from_utf8(body).unwrap();
    body.split('&')
        .map(|field| {
            let (name, text) = field.split_once('=').unwrap();
            (unescaped(name), unescaped(text))
        })
        .collect()
}

/// The access token an envelope holds, as a request is given it.
async fn sent_with(rig: &Rig, held: Held) -> Answer {
    let job = with(send_job("https://www.example.com/", &[]), |job| {
        job.binding = held.binding;
        job.envelope = held.envelope;
    });
    let mut client = rig.connect();
    client.say(job).await;
    let reply = client.send(b"").await;
    assert_eq!(reply.end, Heard::Whole);
    Answer::Head {
        status: reply.head.unwrap().0,
        headers: vec![],
    }
}

#[test]
fn a_code_is_traded_with_the_verifier_only_the_teller_had() {
    run(async {
        let authority = Authority::new();
        let body = r#"{"access_token":"ya29.new","refresh_token":"1//new","expires_in":3600,"scope":"mail.read profile"}"#;
        let server = answering(&authority, HOSTS, &says("200 OK", body)).await;
        let rig = Rig::new(Some(server.address), &authority);
        let client = client_of(&rig).await;

        let begun = rig.ask(job(&client, Grant::Begin)).await;
        let Answer::Begun { attempt, challenge } = begun else {
            panic!("{begun:?}");
        };
        assert_eq!(server.connected.load(Ordering::Relaxed), 0);
        let before = std::time::SystemTime::now();
        let granted = rig
            .ask(job(
                &client,
                Grant::Code {
                    code: GrantCode("4/0A&x".to_owned()),
                    attempt,
                    redirect_uri: "https://home.example/auth/oauth/callback".to_owned(),
                    account: Box::new(account()),
                    address: "104.18.6.192:443".parse().unwrap(),
                },
            ))
            .await;
        let Answer::Granted {
            envelope,
            expires_at,
            scopes,
        } = granted
        else {
            panic!("{granted:?}");
        };
        assert_eq!(scopes.unwrap(), ["mail.read", "profile"]);
        let since = before
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_millis() as u64;
        let lasts = expires_at.unwrap() - since;
        assert!((3_590_000..3_610_000).contains(&lasts), "{lasts}");

        let asked = server.did.await.unwrap();
        assert!(asked.head.starts_with("POST /token HTTP/1.1\r\n"));
        assert!(
            asked
                .head
                .contains("\r\ncontent-type: application/x-www-form-urlencoded\r\n")
        );
        let mut form = fields(&asked.body);
        let verifier = form.remove("code_verifier").unwrap();
        assert_eq!(verifier.len(), 43);
        assert_eq!(b64::encode_url(&Sha256::digest(&verifier)), challenge);
        let expected = [
            ("client_id", "client-1"),
            ("client_secret", SECRET),
            ("code", "4/0A&x"),
            ("grant_type", "authorization_code"),
            ("redirect_uri", "https://home.example/auth/oauth/callback"),
        ];
        assert!(
            form.iter()
                .map(|(name, text)| (name.as_str(), text.as_str()))
                .eq(expected)
        );

        // It is kept as the account's, and is the account's to send.
        let held = Held {
            binding: Box::new(account()),
            envelope,
        };
        assert!(matches!(
            sent_with(&rig, held).await,
            Answer::Head { status: 200, .. }
        ));
    });
}

/// Two that ask at once, and one that asks again: the provider is asked
/// once, and all three have the one answer.
#[test]
fn a_refresh_token_is_spent_once() {
    run(async {
        let authority = Authority::new();
        let server = upstream(&authority, HOSTS, |mut stream| async move {
            let asked = request(&mut *stream).await;
            // Long enough for whoever else asks to be there.
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
            let body = r#"{"access_token":"ya29.next","refresh_token":"1//next"}"#;
            stream
                .write_all(says("200 OK", body).as_bytes())
                .await
                .unwrap();
            stream.shutdown().await.unwrap();
            asked
        })
        .await;
        let rig = Rig::new(Some(server.address), &authority);
        let client = client_of(&rig).await;
        let document = r#"{"access_token":"ya29.old","refresh_token":"1//old"}"#;
        let old = rig.hold(&account(), document).await;

        let ask = || rig.ask(refresh(&client, &old));
        let (one, two) = tokio::join!(ask(), ask());
        assert_eq!(one, two);
        assert_eq!(ask().await, one);
        assert_eq!(server.connected.load(Ordering::Relaxed), 1);
        let form = fields(&server.did.await.unwrap().body);
        assert_eq!(form["grant_type"], "refresh_token");
        assert_eq!(form["refresh_token"], "1//old");

        // What it came to is the entry's next revision, and is renewed in
        // its turn.
        let Answer::Granted {
            envelope,
            expires_at: None,
            scopes: None,
        } = one
        else {
            panic!("{one:?}");
        };
        let mut next = account();
        next.revision += 1;
        let next = Held {
            binding: Box::new(next),
            envelope,
        };
        assert!(matches!(
            rig.ask(refresh(&client, &next)).await,
            Answer::Granted { .. }
        ));
        assert_eq!(server.connected.load(Ordering::Relaxed), 2);
    });
}

/// Whatever envelopes are asked with, one refresh of an entry is under way
/// at a time, and the one behind another revision's is answered as the
/// first was.
#[test]
fn an_entry_is_renewed_once_at_a_time() {
    run(async {
        let authority = Authority::new();
        let (under_way, most) = (Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)));
        let counted = (under_way.clone(), most.clone());
        let server = Arc::new(authority.server(HOSTS));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let asked = Arc::new(AtomicUsize::new(0));
        let count = asked.clone();
        // Each connection is served beside the others, unlike `upstream`'s.
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let acceptor = tokio_rustls::TlsAcceptor::from(server.clone());
                let (under_way, most) = counted.clone();
                let count = count.clone();
                tokio::spawn(async move {
                    let mut stream = acceptor.accept(stream).await.unwrap();
                    let now = under_way.fetch_add(1, Ordering::SeqCst) + 1;
                    most.fetch_max(now, Ordering::SeqCst);
                    let at = count.fetch_add(1, Ordering::SeqCst);
                    request(&mut stream).await;
                    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
                    let body =
                        format!(r#"{{"access_token":"ya29.{at}","refresh_token":"1//{at}"}}"#);
                    under_way.fetch_sub(1, Ordering::SeqCst);
                    stream
                        .write_all(says("200 OK", &body).as_bytes())
                        .await
                        .unwrap();
                    stream.shutdown().await.unwrap();
                });
            }
        });
        let rig = Rig::new(Some(address), &authority);
        let client = client_of(&rig).await;
        let mut later = account();
        later.revision = 2;
        let one = rig
            .hold(
                &account(),
                r#"{"access_token":"ya29.a","refresh_token":"1//a"}"#,
            )
            .await;
        let two = rig
            .hold(
                &later,
                r#"{"access_token":"ya29.b","refresh_token":"1//b"}"#,
            )
            .await;
        let ask = |held| rig.ask(refresh(&client, held));
        let (first, second, third) = tokio::join!(ask(&one), ask(&two), ask(&one));
        assert!(matches!(second, Answer::Granted { .. }));
        assert_eq!(first, third, "the token of the first is spent once");
        assert_ne!(first, second);
        assert_eq!(asked.load(Ordering::SeqCst), 2);
        assert_eq!(most.load(Ordering::SeqCst), 1, "one at a time");
    });
}

/// A provider that gives no new refresh token means the old one to go on.
#[test]
fn a_refresh_token_that_is_not_replaced_is_kept() {
    run(async {
        let authority = Authority::new();
        let text = says("200 OK", r#"{"access_token":"ya29.next"}"#);
        let server = answering(&authority, HOSTS, &text).await;
        let rig = Rig::new(Some(server.address), &authority);
        let client = client_of(&rig).await;
        let document = r#"{"access_token":"ya29.old","refresh_token":"1//old"}"#;
        let mut held = rig.hold(&account(), document).await;
        for renewed in 1..3 {
            let answer = rig.ask(refresh(&client, &held)).await;
            let Answer::Granted { envelope, .. } = answer else {
                panic!("{answer:?}");
            };
            held.envelope = envelope;
            held.binding.revision += 1;
            assert_eq!(server.connected.load(Ordering::Relaxed), renewed);
        }
    });
}

#[test]
fn what_a_provider_does_not_grant_is_said_and_asked_again() {
    run(async {
        for (status, body, why) in [
            (
                "400 Bad Request",
                r#"{"error":"invalid_grant"}"#,
                TellerRefusal::GrantRefused,
            ),
            (
                "503 Service Unavailable",
                "down",
                TellerRefusal::GrantFailed,
            ),
            (
                "200 OK",
                r#"{"access_token":"a b"}"#,
                TellerRefusal::GrantFailed,
            ),
        ] {
            let authority = Authority::new();
            let server = answering(&authority, HOSTS, &says(status, body)).await;
            let rig = Rig::new(Some(server.address), &authority);
            let client = client_of(&rig).await;
            let document = r#"{"access_token":"ya29.old","refresh_token":"1//old"}"#;
            let old = rig.hold(&account(), document).await;
            for asked in 1..3 {
                let answer = rig.ask(refresh(&client, &old)).await;
                assert_eq!(answer, Answer::Refused { why }, "{status}");
                assert_eq!(server.connected.load(Ordering::Relaxed), asked);
            }
        }
    });
}

/// The provider had the request and its answer is lost: whether the token
/// was spent nobody can say, and the home is told nothing.
#[test]
fn a_provider_that_breaks_off_leaves_no_answer() {
    run(async {
        let authority = Authority::new();
        let server = answering(
            &authority,
            HOSTS,
            "HTTP/1.1 200 OK\r\ncontent-length: 9\r\n\r\n{",
        )
        .await;
        let rig = Rig::new(Some(server.address), &authority);
        let client = client_of(&rig).await;
        let document = r#"{"access_token":"ya29.old","refresh_token":"1//old"}"#;
        let old = rig.hold(&account(), document).await;
        let mut home = rig.connect();
        home.say(refresh(&client, &old)).await;
        assert!(home.hear().await.is_none());
    });
}

/// The account's access token goes where the account may be sent, and its
/// refresh token is masked where it comes back.
#[test]
fn an_account_is_sent_by_its_access_token() {
    run(async {
        let authority = Authority::new();
        let body = "ya29.old and 1//0g-old-refresh";
        let server = answering(&authority, HOSTS, &says("200 OK", body)).await;
        let rig = Rig::new(Some(server.address), &authority);
        let document = r#"{"access_token":"ya29.old","refresh_token":"1//0g-old-refresh"}"#;
        let held = rig.hold(&account(), document).await;
        let job = with(send_job("https://www.example.com/", &[]), |job| {
            job.binding = held.binding;
            job.envelope = held.envelope;
        });
        let reply = rig.send(job, b"").await;
        assert_eq!(reply.body, b"[REDACTED] and [REDACTED]");
        let sent = server.did.await.unwrap();
        assert!(sent.head.contains("\r\nauthorization: Bearer ya29.old\r\n"));
    });
}

#[test]
fn a_client_without_a_secret_is_asked_for_without_one() {
    run(async {
        let authority = Authority::new();
        let text = says("200 OK", r#"{"access_token":"ya29.next"}"#);
        let server = answering(&authority, HOSTS, &text).await;
        let rig = Rig::new(Some(server.address), &authority);
        let client = rig.hold(&client(), "{}").await;
        let document = r#"{"access_token":"ya29.old","refresh_token":"1//old"}"#;
        let old = rig.hold(&account(), document).await;
        assert!(matches!(
            rig.ask(refresh(&client, &old)).await,
            Answer::Granted { .. }
        ));
        let form = fields(&server.did.await.unwrap().body);
        assert!(!form.contains_key("client_secret") && form["client_id"] == "client-1");
        // Nor is it one that holds nothing at all.
        let nothing = Held {
            envelope: Envelope(String::new()),
            ..client
        };
        let answer = rig.ask(refresh(&nothing, &old)).await;
        let why = TellerRefusal::BindingMismatch;
        assert_eq!(answer, Answer::Refused { why });
    });
}
