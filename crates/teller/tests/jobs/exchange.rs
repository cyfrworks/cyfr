// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! An account's grant: begun, its code traded, its tokens renewed.

use std::collections::BTreeMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use prima::b64;
use prima::teller::{
    Answer, Control, CredentialKind, Envelope, Frame, Grant, GrantCode, Held, Job, TellerRefusal,
};
use sha2::{Digest as _, Sha256};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};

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

const TOKENS: &str = r#"{"access_token":"ya29.old","refresh_token":"1//old"}"#;

/// What `job` is answered, or nothing where the connection ends without.
async fn answered(rig: &Rig, job: Job) -> Option<Answer> {
    let mut home = rig.connect();
    home.say(job).await;
    match home.hear().await? {
        Frame::Control(control) => match *control {
            Control::Answer(answer) => Some(answer),
            other => panic!("{other:?}"),
        },
        other => panic!("{other:?}"),
    }
}

/// A provider that says no or sends it elsewhere has taken nothing: the
/// token is good for another asking.
#[test]
fn what_a_provider_does_not_take_is_said_and_asked_again() {
    run(async {
        for (status, body, why) in [
            (
                "400 Bad Request",
                r#"{"error":"invalid_grant"}"#,
                TellerRefusal::GrantRefused,
            ),
            (
                "200 OK",
                r#"{"error":"bad_refresh_token"}"#,
                TellerRefusal::GrantRefused,
            ),
            ("429 Too Many", "wait", TellerRefusal::GrantFailed),
            ("302 Found", "", TellerRefusal::GrantFailed),
        ] {
            let authority = Authority::new();
            let server = answering(&authority, HOSTS, &says(status, body)).await;
            let rig = Rig::new(Some(server.address), &authority);
            let client = client_of(&rig).await;
            let old = rig.hold(&account(), TOKENS).await;
            for asked in 1..3 {
                let answer = rig.ask(refresh(&client, &old)).await;
                assert_eq!(answer, Answer::Refused { why, sent: true }, "{status}");
                assert_eq!(server.connected.load(Ordering::Relaxed), asked);
            }
        }
    });
}

/// The provider had the request, and whether it took the token nobody can
/// say. It is not sent the token again, and whoever asks with it is told
/// what the first was. Another entry's, and one kept for this entry since,
/// are nothing to do with it.
#[test]
fn a_token_the_provider_may_have_taken_is_not_sent_again() {
    run(async {
        let long = says("200 OK", &" ".repeat(64 * 1024 + 1));
        let refused = |why| Some(Answer::Refused { why, sent: true });
        for (text, answer) in [
            // Nothing, and then half an answer: the connection says so.
            (String::new(), None),
            (
                "HTTP/1.1 200 OK\r\ncontent-length: 9\r\n\r\n{".to_owned(),
                None,
            ),
            (
                "HTTP/1.1 200 OK\r\ncontent-encoding: gzip\r\ncontent-length: 0\r\n\r\n".to_owned(),
                refused(TellerRefusal::Unmaskable),
            ),
            (long, refused(TellerRefusal::TooLarge)),
            (
                says("200 OK", r#"{"access_token":"a b"}"#),
                refused(TellerRefusal::GrantFailed),
            ),
            (says("200 OK", "{}"), refused(TellerRefusal::GrantFailed)),
            (
                says("502 Bad Gateway", ""),
                refused(TellerRefusal::GrantFailed),
            ),
        ] {
            let authority = Authority::new();
            let server = answering(&authority, HOSTS, &text).await;
            let rig = Rig::new(Some(server.address), &authority);
            let client = client_of(&rig).await;
            let old = rig.hold(&account(), TOKENS).await;
            let asked = || server.connected.load(Ordering::Relaxed);
            for _ in 0..3 {
                assert_eq!(answered(&rig, refresh(&client, &old)).await, answer);
                assert_eq!(asked(), 1, "{answer:?}");
            }
            let mut another = account();
            another.entry = prima::EntryId::mint(1, [0; 10]);
            let another = rig.hold(&another, TOKENS).await;
            assert_eq!(answered(&rig, refresh(&client, &another)).await, answer);
            assert_eq!(asked(), 2);
            // The same tokens, sealed once more, are not told apart from new
            // ones.
            let since = rig.hold(&account(), TOKENS).await;
            assert_eq!(answered(&rig, refresh(&client, &since)).await, answer);
            assert_eq!(asked(), 3);
            assert_eq!(answered(&rig, refresh(&client, &old)).await, answer);
            assert_eq!(asked(), 3, "the one before is remembered beside it");
        }
    });
}

/// A 503 may come of whoever is in front of a provider that has the request:
/// those who ask at once are answered by the one that went out, as after any
/// other failure of the provider's own.
#[test]
fn a_provider_that_fails_is_asked_once_by_all_who_ask_at_once() {
    run(async {
        for status in [
            "500 Internal Server Error",
            "502 Bad Gateway",
            "503 Service Unavailable",
            "504 Gateway Timeout",
        ] {
            let authority = Authority::new();
            let server = answering(&authority, HOSTS, &says(status, "down")).await;
            let rig = Rig::new(Some(server.address), &authority);
            let client = client_of(&rig).await;
            let old = rig.hold(&account(), TOKENS).await;
            let ask = || rig.ask(refresh(&client, &old));
            let (one, two, three) = tokio::join!(ask(), ask(), ask());
            let why = TellerRefusal::GrantFailed;
            for answer in [one, two, three] {
                assert_eq!(answer, Answer::Refused { why, sent: true }, "{status}");
            }
            assert_eq!(server.connected.load(Ordering::Relaxed), 1, "{status}");
        }
    });
}

/// The clock ends a refresh its provider sits on, and the token may be
/// spent as after any other end.
#[test]
fn a_refresh_the_clock_ends_is_not_sent_again() {
    run(async {
        let authority = Authority::new();
        let server = upstream(&authority, HOSTS, |mut stream| async move {
            request(&mut *stream).await;
            // Until the teller hangs up.
            stream.read_u8().await.is_err()
        })
        .await;
        let rig = Rig::new(Some(server.address), &authority);
        let client = client_of(&rig).await;
        let old = rig.hold(&account(), TOKENS).await;
        let soon = || {
            let Job::Exchange { client, grant, .. } = refresh(&client, &old) else {
                panic!("an exchange");
            };
            Job::Exchange {
                generation: opening(1),
                client,
                grant,
                timeout_ms: 300,
            }
        };
        let why = TellerRefusal::Timeout;
        // The second waits for the first, and has its answer or its own
        // clock's.
        let (first, second) = tokio::join!(rig.ask(soon()), rig.ask(soon()));
        assert_eq!(first, Answer::Refused { why, sent: true });
        assert!(matches!(second, Answer::Refused { why: it, .. } if it == why));
        assert!(server.did.await.unwrap());
        assert_eq!(rig.ask(refresh(&client, &old)).await, first);
        assert_eq!(server.connected.load(Ordering::Relaxed), 1);
    });
}

/// One that never reached its provider spent nothing.
#[test]
fn a_refresh_that_did_not_go_out_is_asked_again() {
    run(async {
        let authority = Authority::new();
        let server = answering(&authority, "another.example.com", "").await;
        let rig = Rig::new(Some(server.address), &authority);
        let client = client_of(&rig).await;
        let old = rig.hold(&account(), TOKENS).await;
        let why = TellerRefusal::TlsFailed;
        for asked in 1..3 {
            let answer = rig.ask(refresh(&client, &old)).await;
            assert_eq!(answer, Answer::Refused { why, sent: false });
            assert_eq!(server.connected.load(Ordering::Relaxed), asked);
        }
    });
}

/// Whatever its binding allows, no step of a grant is taken with a provider
/// whose token endpoint is asked in the clear.
#[test]
fn a_token_endpoint_is_asked_over_tls_or_not_at_all() {
    run(async {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let rig = Rig::new(Some(address), &Authority::new());
        let in_the_clear = |mut binding: prima::teller::Binding| {
            let oauth = binding.oauth.as_mut().unwrap();
            oauth.token_endpoint = "http://oauth2.example.com/token".to_owned();
            binding.destination.scheme = prima::dest::Scheme::Http;
            binding.destination.port = 80;
            binding
        };
        let secret = format!("{{\"client_secret\":\"{SECRET}\"}}");
        let client = rig.hold(&in_the_clear(client()), &secret).await;
        let old = rig.hold(&in_the_clear(account()), TOKENS).await;
        let address = "104.18.6.192:80".parse().unwrap();
        for grant in [
            Grant::Begin,
            Grant::Code {
                code: GrantCode("4/0A".to_owned()),
                attempt: client.envelope.clone(),
                redirect_uri: "https://home.example/auth/oauth/callback".to_owned(),
                account: old.binding.clone(),
                address,
            },
            Grant::Refresh {
                account: old,
                address,
            },
        ] {
            let mut asked = std::pin::pin!(rig.ask(job(&client, grant)));
            let answer = tokio::select! {
                answer = &mut asked => answer,
                _ = listener.accept() => panic!("it is asked"),
            };
            let why = TellerRefusal::DestinationMismatch;
            assert_eq!(answer, Answer::Refused { why, sent: false });
        }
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
        assert_eq!(answer, Answer::Refused { why, sent: false });
    });
}
