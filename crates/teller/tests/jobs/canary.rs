// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Secrets drawn for this test alone, put through every kind of job there
//! is, by upstreams that say them back wherever they can. None is in what
//! any connection to the home carried, nor in what was logged, in any form
//! a text is written in. What the same search finds at the upstreams says
//! that it would have found them.

use std::collections::BTreeSet;
use std::sync::{Arc, Mutex};

use prima::b64;
use prima::dest::Method;
use prima::locus::host_api::CallFields;
use prima::locus::worker::Attempt;
use prima::placement::Placement;
use prima::teller::{
    Answer, Binding, Control, CredentialKind, Disclosing, Flow, Frame, Grant, GrantCode, Held, Job,
    MacScheme, Recipient, RequestHead, TellerRefusal, Template,
};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};

use crate::support::{Authority, Reads, binding_of, home, opening, send_job};
use crate::{Rig, Upstream, request, run, upstream, with};

const HOST: &str = "canary.example.com";

/// 32 characters that every kind takes and that every encoding changes.
fn drawn() -> String {
    let mut bytes = [0; 30];
    getrandom::fill(&mut bytes).unwrap();
    // `=` and `@` are escaped by a form and a URL.
    format!("{}=@", &b64::encode_url(&bytes)[..30])
}

/// How a secret could be written, by nothing Teller masks with.
fn forms(secret: &str) -> Vec<Vec<u8>> {
    let raw = secret.as_bytes();
    let hex = prima::testkit::hex(raw);
    let percent = |keep: &str| {
        let one = |b: &u8| match char::from(*b) {
            c if c.is_ascii_alphanumeric() || keep.contains(c) => c.to_string(),
            _ => format!("%{b:02X}"),
        };
        raw.iter().map(one).collect::<String>()
    };
    let mut forms = vec![
        raw.to_vec(),
        hex.to_uppercase().into_bytes(),
        hex.into_bytes(),
        percent("-._~").to_lowercase().into_bytes(),
        percent("-._~").into_bytes(),
        percent("").into_bytes(),
        serde_json::to_string(secret)
            .unwrap()
            .trim_matches('"')
            .into(),
        raw.iter().rev().copied().collect(),
        // A listing of its bytes.
        format!("{raw:?}").trim_matches(['[', ']']).into(),
    ];
    // In base64, wherever in a longer text it begins.
    for before in 0..3 {
        let text = [&b"abc"[..before], raw].concat();
        let whole = text.len() - text.len() % 3;
        for encoded in [b64::encode(&text[..whole]), b64::encode_url(&text[..whole])] {
            forms.push(encoded.as_bytes()[(before * 4).div_ceil(3)..].to_vec());
        }
    }
    forms
}

fn holds(text: &[u8], secret: &str) -> bool {
    let mut forms = forms(secret).into_iter();
    forms.any(|form| text.windows(form.len()).any(|part| part == form))
}

/// All that was asked, as it is, in hexadecimal and each word in base64.
fn echo(status: &str, asked: &crate::Request) -> Vec<u8> {
    let body = [asked.head.as_bytes(), &asked.body].concat();
    let said = String::from_utf8_lossy(&body).replace(['\r', '\n'], " ");
    let words = said.split([' ', '?', '/']).map(|word| {
        // A query's own escapes undone, and what is before a value left out.
        let word = word.replace("%3D", "=").replace("%40", "@");
        let word = word.trim_start_matches("key=x").trim_start_matches("bot");
        b64::encode(word.as_bytes())
    });
    let words = words.collect::<Vec<_>>().join(" ");
    let body = format!("{said} {words} {}", prima::testkit::hex(&body));
    format!(
        "HTTP/1.1 {status}\r\nx-echo: {said}\r\ncontent-length: {}\r\n\r\n{body}",
        body.len()
    )
    .into_bytes()
}

/// What every upstream was sent, whoever it was.
type Seen = Arc<Mutex<Vec<u8>>>;

/// An upstream that says back all it is asked, grants the tokens it is
/// given, and opens a socket to say its first message back.
async fn repeating(authority: &Authority, seen: &Seen, tokens: [String; 2]) -> Upstream<()> {
    let seen = seen.clone();
    upstream(authority, HOST, move |mut stream| {
        let (seen, [access, refresh]) = (seen.clone(), tokens.clone());
        async move {
            let asked = request(&mut *stream).await;
            let whole = [asked.head.as_bytes(), &asked.body].concat();
            seen.lock().unwrap().extend(&whole);
            if asked.head.contains("sec-websocket-key") {
                let opened = b"HTTP/1.1 101 Switching Protocols\r\nconnection: upgrade\r\n\
                               upgrade: websocket\r\n\r\n";
                stream.write_all(opened).await.unwrap();
                // One masked text shorter than 126 bytes, however it comes:
                // its head, and then its key and all the head says is there.
                let mut head = [0; 2];
                stream.read_exact(&mut head).await.unwrap();
                let mut rest = vec![0; 4 + usize::from(head[1] & 0x7f)];
                stream.read_exact(&mut rest).await.unwrap();
                let (key, said) = rest.split_at(4);
                let said = said.iter().zip(key.iter().cycle());
                let said: Vec<_> = said.map(|(byte, key)| byte ^ key).collect();
                seen.lock().unwrap().extend(&said);
                let head = [0x81, u8::try_from(said.len()).unwrap()];
                stream.write_all(&[&head, said.as_slice()].concat()).await.unwrap();
            } else if asked.head.starts_with("POST /token") {
                // Every credential it was given is a scope of its own.
                let said = String::from_utf8(asked.body).unwrap();
                let said = said.replace(['&', '='], " ");
                let body = format!(
                    r#"{{"access_token":"{access}","refresh_token":"{refresh}","scope":"mail {refresh} {said}"}}"#
                );
                let head = format!("HTTP/1.1 200 OK\r\ncontent-length: {}\r\n\r\n", body.len());
                stream.write_all((head + &body).as_bytes()).await.unwrap();
            } else {
                stream.write_all(&echo("200 OK", &asked)).await.unwrap();
            }
            stream.shutdown().await.unwrap();
        }
    })
    .await
}

fn recipient(binding: &Binding) -> Recipient {
    let text = |text: &str| text.to_owned();
    Recipient::Runner {
        key: Reads::new().key(),
        call: Box::new(CallFields {
            attempt: Attempt {
                athanor_id: format!("{}/{}", binding.home, binding.athanor),
                execution_id: text("e"),
                attempt: text("a"),
                fence: 1,
                generation: 1,
                service: text("s"),
            },
            boot: text("b"),
            runner: text("r"),
            member: text("m"),
            ts: 1,
            nonce: text("n"),
        }),
    }
}

/// The least a document needs to be one of `kind`, around `secret`.
fn document(kind: CredentialKind, secret: &str, other: &str) -> String {
    match kind {
        CredentialKind::Bundle => format!(r#"{{"id":"{other}","key":"{secret}"}}"#),
        CredentialKind::Oauth => {
            format!(r#"{{"access_token":"{secret}","refresh_token":"{other}"}}"#)
        }
        CredentialKind::OauthClient => format!(r#"{{"client_secret":"{secret}"}}"#),
        CredentialKind::ApiKey
        | CredentialKind::Registry
        | CredentialKind::Chat
        | CredentialKind::Signing => format!(r#"{{"value":"{secret}"}}"#),
    }
}

const KINDS: [CredentialKind; 7] = [
    CredentialKind::ApiKey,
    CredentialKind::Bundle,
    CredentialKind::Oauth,
    CredentialKind::OauthClient,
    CredentialKind::Registry,
    CredentialKind::Chat,
    CredentialKind::Signing,
];

#[test]
fn no_secret_leaves_by_any_job() {
    run(async {
        let authority = Authority::new();
        let seen = Seen::default();
        let tokens = [drawn(), drawn()];
        let server = repeating(&authority, &seen, tokens.clone()).await;
        let rig = Rig::new(Some(server.address), &authority);
        let mut secrets = tokens.to_vec();
        let mut jobs = BTreeSet::new();

        // Kept, and sealed again. Every kind is said to be disclosable,
        // which some are not whatever is said.
        let mut held = Vec::new();
        for kind in KINDS {
            let mut binding = binding_of(kind, HOST, true);
            binding.destination.methods = vec![Method::Get, Method::Post];
            if let Some(oauth) = &mut binding.oauth {
                oauth.token_endpoint = format!("https://{HOST}/token");
            }
            let (secret, other) = (drawn(), drawn());
            let kept = rig.hold(&binding, &document(kind, &secret, &other)).await;
            secrets.push(secret);
            if matches!(kind, CredentialKind::Bundle | CredentialKind::Oauth) {
                secrets.push(other);
            }
            let rewrap = Job::Rewrap {
                generation: opening(1),
                binding: kept.binding.clone(),
                envelope: kept.envelope.clone(),
                narrower: kept.binding.clone(),
            };
            let Answer::Sealed { envelope } = rig.ask(rewrap).await else {
                panic!("{kind:?} is sealed again");
            };
            held.push(Held { envelope, ..kept });
        }
        jobs.extend(["hello", "seal", "rewrap"]);
        let [key, bundle, account, client, registry, bot, signing] = held.as_slice() else {
            panic!("one of each kind");
        };

        // Sent, in every place there is, to one that says it back.
        let mut placed = Vec::new();
        for (held, place) in [(key, "?key=x{}"), (bot, "?key=x{}"), (bot, "/bot{}")] {
            let mut binding = (*held.binding).clone();
            binding.placement = Some(Placement::declared(place));
            let (secret, other) = (drawn(), drawn());
            let document = document(binding.kind, &secret, &other);
            placed.push(rig.hold(&binding, &document).await);
            secrets.push(secret);
        }
        let everywhere = [key, account, registry, bot].into_iter();
        for held in everywhere.chain(&placed) {
            let job = with(send_job(&format!("https://{HOST}/"), &[]), |job| {
                *job.binding = (*held.binding).clone();
                job.envelope = held.envelope.clone();
            });
            let reply = rig.send(job, b"body").await;
            let body = String::from_utf8(reply.body).unwrap();
            assert!(body.contains("[REDACTED]"), "{body}");
        }
        // And refused everywhere a kind has no place.
        for held in [client, signing, bundle] {
            let job = with(send_job(&format!("https://{HOST}/"), &[]), |job| {
                *job.binding = (*held.binding).clone();
                job.envelope = held.envelope.clone();
            });
            let why = TellerRefusal::KindRefused;
            assert_eq!(rig.send(job, b"").await.end, crate::Heard::Refused(why));
        }
        jobs.insert("send");

        // Granted and renewed.
        let exchange = |grant| Job::Exchange {
            generation: opening(1),
            client: client.clone(),
            grant,
            timeout_ms: 10_000,
        };
        let Answer::Begun { attempt, .. } = rig.ask(exchange(Grant::Begin)).await else {
            panic!("a grant is begun");
        };
        let address = "104.18.6.192:443".parse().unwrap();
        let code = Grant::Code {
            code: GrantCode("the-code".to_owned()),
            attempt,
            redirect_uri: "https://home.example/".to_owned(),
            account: account.binding.clone(),
            address,
        };
        let refresh = Grant::Refresh {
            account: account.clone(),
            address,
        };
        for grant in [code, refresh] {
            let answer = rig.ask(exchange(grant)).await;
            assert!(
                matches!(&answer, Answer::Granted { scopes: Some(scopes), .. }
                if scopes.contains(&"mail".to_owned())),
                "{answer:?}"
            );
        }
        let verifier = {
            let seen = String::from_utf8(seen.lock().unwrap().clone()).unwrap();
            let (_, after) = seen.split_once("code_verifier=").unwrap();
            after[..43].to_owned()
        };
        secrets.push(verifier);
        jobs.insert("exchange");

        // Disclosed, or absent, or of a kind that never is.
        let mut sealed = BTreeSet::new();
        for (held, field) in held.iter().flat_map(|held| {
            let fields = [
                "value",
                "id",
                "key",
                "access_token",
                "refresh_token",
                "client_secret",
            ];
            fields.map(|field| (held, field))
        }) {
            let disclosed = rig
                .ask(Job::Disclose {
                    generation: opening(1),
                    values: vec![Disclosing {
                        binding: held.binding.clone(),
                        envelope: held.envelope.clone(),
                        field: field.to_owned(),
                    }],
                    to: rig.locus.vouches_for(recipient(&held.binding)),
                })
                .await;
            match disclosed {
                Answer::Disclosed(_) => {
                    sealed.insert(format!("{:?}", held.binding.kind));
                }
                Answer::Refused {
                    why: TellerRefusal::FieldAbsent | TellerRefusal::NotDisclosable,
                    ..
                } => {}
                other => panic!("{field}: {other:?}"),
            }
        }
        assert_eq!(Vec::from_iter(sealed), ["ApiKey", "Bundle", "Oauth"]);
        jobs.insert("disclose");

        // Masked, whatever a program writes of it.
        let disclosed = [key, bundle, account].map(Held::clone).to_vec();
        let mut mask = rig.connect();
        mask.say(Job::Mask {
            generation: opening(1),
            disclosed,
        })
        .await;
        assert_eq!(mask.hear_word().await, Control::Answer(Answer::Masking));
        // The account's refresh token is the one past these, and is none of them.
        for secret in &secrets[2..6] {
            let percent = secret.replace('=', "%3D").replace('@', "%40");
            let encoded = b64::encode(secret.as_bytes());
            for said in [
                secret,
                &percent,
                &encoded,
                &prima::testkit::hex(secret.as_bytes()),
            ] {
                let (one, two) = said.split_at(said.len() / 3);
                for piece in [one, two] {
                    mask.say(Frame::Data(piece.as_bytes().to_vec())).await;
                }
            }
        }
        mask.say(Flow::End).await;
        assert_eq!(mask.hear_rest().await, b"[REDACTED]".repeat(16));
        drop(mask);
        jobs.insert("mask");

        // Verified, with a body that is no secret and a wrong signature.
        let mut verify = rig.connect();
        verify
            .say(Job::Verify {
                generation: opening(1),
                binding: signing.binding.clone(),
                envelope: signing.envelope.clone(),
                scheme: MacScheme::HmacSha256,
                signature: b64::encode_url(&[0; 32]),
            })
            .await;
        verify.say(Flow::End).await;
        let valid = Control::Answer(Answer::Verified { valid: false });
        assert_eq!(verify.hear_word().await, valid);
        drop(verify);
        jobs.insert("verify");

        // Vouched for, by a key that nobody is given either.
        let vouched = Job::Vouch {
            generation: opening(1),
            home: home(),
            key: b64::encode_url(&[7; 32]),
        };
        let answer = rig.ask(vouched).await;
        assert!(matches!(answer, Answer::Vouched { .. }), "{answer:?}");
        let keyring = std::fs::read(rig.scratch.path().join("keyring.json")).unwrap();
        let keyring: serde_json::Value = serde_json::from_slice(&keyring).unwrap();
        secrets.push(keyring["home_key"].as_str().unwrap().to_owned());
        jobs.insert("vouch");

        // Said over a socket, and said back.
        let mut binding = (*bot.binding).clone();
        binding.placement = Some(Placement::declared(
            "socket /d/token + authorization: Bot {}",
        ));
        let secret = drawn();
        let opens = document(binding.kind, &secret, "");
        let opens = rig.hold(&binding, &opens).await;
        secrets.push(secret);
        let mut socket = rig.connect();
        socket
            .say(Job::Socket {
                generation: opening(1),
                binding: opens.binding,
                envelope: opens.envelope,
                head: RequestHead {
                    method: Method::Get,
                    url: format!("https://{HOST}/"),
                    headers: vec![("sec-websocket-key".to_owned(), "a".to_owned())],
                },
                address,
                message: Template::parse(r#"{"d":{"token":"{}"}}"#).unwrap(),
                timeout_ms: 10_000,
            })
            .await;
        socket.hear_word().await;
        socket.say(Flow::Inject).await;
        assert_eq!(
            socket.hear_refusal().await,
            (TellerRefusal::CredentialEchoed, true)
        );
        drop(socket);
        jobs.insert("socket");

        let vectors = prima::testkit::own_vectors("teller_wire");
        let every: BTreeSet<_> = vectors.texts("jobs").into_iter().collect();
        assert_eq!(jobs, every, "every kind of job there is");

        // No upstream was sent the tokens a provider granted, the signing
        // secret, either field of the bundle, or the home's own key.
        let seen = seen.lock().unwrap();
        let sent = secrets.iter().filter(|secret| holds(&seen, secret)).count();
        assert_eq!(
            sent,
            secrets.len() - tokens.len() - 4,
            "the search finds what is there"
        );
        let logged = teller::testkit::logged();
        let log = String::from_utf8_lossy(&logged);
        for job in every {
            assert!(
                log.contains(&format!(r#""job":"{job}""#)),
                "{job} is logged"
            );
        }
        let heard = rig.heard.lock().unwrap();
        assert!(heard.len() > 60, "every connection was kept");
        for (at, secret) in secrets.iter().enumerate() {
            assert!(!holds(&logged, secret), "secret {at} was logged");
            for heard in heard.iter() {
                assert!(!holds(heard, secret), "secret {at} was said");
            }
        }
    });
}
