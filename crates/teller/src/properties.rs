// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What holds of any input: a credential's forms are in nothing that was
//! masked, however it was cut; an envelope is never sealed again for more;
//! and no bytes on a connection do anything but be refused.

#![expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]

use std::sync::LazyLock;

use prima::b64;
use prima::dest::{HostPattern, Method, PathPrefix, Scheme, Target};
use prima::placement::Placement;
use prima::teller::{Binding, CredentialKind};
use proptest::collection::vec;
use proptest::prelude::*;
use proptest::sample::{select, subsequence};
use tokio::io::AsyncWriteExt as _;
use tokio::net::UnixStream;

use crate::document::{self, Document};
use crate::envelope::{open, reseal, seal};
use crate::keyring::Keyring;
use crate::testing::binding;
use crate::websocket::Guard;
use crate::wire::Home;

/// The forms the specification names (teller.md §4.6), each written here.
fn forms(text: &str) -> Vec<String> {
    let encoded = b64::encode(text.as_bytes());
    let url = b64::encode_url(text.as_bytes());
    let hex = prima::testkit::hex(text.as_bytes());
    let percent = text.bytes().map(|b| match char::from(b) {
        c if c.is_ascii_alphanumeric() || "-._~".contains(c) => c.to_string(),
        _ => format!("%{b:02X}"),
    });
    let percent: String = percent.collect();
    let json = serde_json::to_string(text).unwrap();
    vec![
        text.to_owned(),
        encoded.trim_end_matches('=').to_owned(),
        encoded,
        url,
        hex.to_uppercase(),
        hex,
        percent.replace("%20", "+"),
        percent,
        json[1..json.len() - 1].to_owned(),
    ]
}

/// `text` in pieces that end at each of `cuts`.
fn pieces<'a>(text: &'a [u8], cuts: &[prop::sample::Index]) -> Vec<&'a [u8]> {
    let mut at: Vec<_> = cuts.iter().map(|cut| cut.index(text.len() + 1)).collect();
    at.extend([0, text.len()]);
    at.sort_unstable();
    at.windows(2).map(|ends| &text[ends[0]..ends[1]]).collect()
}

fn cuts() -> impl Strategy<Value = Vec<prop::sample::Index>> {
    vec(any::<prop::sample::Index>(), 0..12)
}

/// A bundle of `secret` alone, which takes any text.
fn bundle(secret: &str) -> Document {
    let document = document::written(&[("a", secret)]);
    Document::read(CredentialKind::Bundle, &document).expect("a bundle takes any text")
}

fn holds(text: &[u8], form: &str) -> bool {
    text.windows(form.len()).any(|part| part == form.as_bytes())
}

/// Bindings that are often one within another.
fn near() -> impl Strategy<Value = Binding> {
    (
        subsequence(vec!["a.com", "b.a.com", "*.a.com", "x.org"], 1..3),
        subsequence(vec![Method::Get, Method::Post, Method::Put], 1..3),
        subsequence(vec!["/v1", "/v1/chat", "/v10"], 0..3),
        (
            select(vec![Scheme::Https, Scheme::Https, Scheme::Http]),
            select(vec![443, 443, 8443]),
        ),
        (
            any::<bool>(),
            1..3u64,
            select(vec!["authorization: Bearer {}", "x-api-key: {}"]),
        ),
        prop::sample::select(vec![
            CredentialKind::ApiKey,
            CredentialKind::ApiKey,
            CredentialKind::Bundle,
        ]),
    )
        .prop_map(
            |(hosts, methods, paths, (scheme, port), (disclosable, revision, placement), kind)| {
                let mut near = binding();
                near.kind = kind;
                near.disclosable = disclosable;
                near.revision = revision;
                near.placement = Some(Placement::declared(placement));
                near.destination.scheme = scheme;
                near.destination.port = port;
                near.destination.methods = methods;
                let hosts = hosts
                    .into_iter()
                    .map(|host| HostPattern::parse(host).unwrap());
                near.destination.hosts = hosts.collect();
                let paths = paths
                    .into_iter()
                    .map(|path| PathPrefix::parse(path).unwrap());
                near.destination.paths = paths.collect();
                near
            },
        )
}

fn targets() -> impl Iterator<Item = Target<'static>> {
    let hosts = ["a.com", "b.a.com", "c.a.com", "x.org", "y.x.org"].into_iter();
    hosts.flat_map(|host| {
        let paths = ["/", "/v1", "/v1/chat", "/v1/x", "/v10"].into_iter();
        paths.flat_map(move |path| {
            let methods = [Method::Get, Method::Post, Method::Put].into_iter();
            methods.flat_map(move |method| {
                [
                    (Scheme::Https, 443),
                    (Scheme::Https, 8443),
                    (Scheme::Http, 443),
                ]
                .map(|(scheme, port)| Target {
                    scheme,
                    host,
                    port,
                    method,
                    path,
                })
            })
        })
    })
}

static KEYRING: LazyLock<Keyring> = LazyLock::new(Keyring::new);

proptest! {
    #![proptest_config(ProptestConfig::with_cases(96))]

    #[test]
    fn no_cut_of_an_output_lets_a_secret_through(
        secret in "[!-~é ]{4,24}",
        said in vec((any::<prop::sample::Index>(), "[a-z =%\\\\\"\n]{0,6}"), 1..8),
        cuts in cuts(),
    ) {
        let forms = forms(&secret);
        let mask = document::forms([&bundle(&secret)]);
        let mut text = String::new();
        for (form, between) in &said {
            text.push_str(between);
            text.push_str(form.get(&forms));
        }
        let mut lagging = mask.lagging();
        let mut masked = Vec::new();
        for piece in pieces(text.as_bytes(), &cuts) {
            masked.extend(lagging.push(piece));
        }
        masked.extend(lagging.finish());
        for form in &forms {
            prop_assert!(!holds(&masked, form), "a form of {} bytes is left", form.len());
        }
    }

    /// Where the platform's bytes are cut changes nothing of what comes
    /// through, and a token among them never comes through whole.
    #[test]
    fn no_cut_of_a_socket_lets_a_token_through(
        token in "[A-Za-z0-9._-]{8,24}",
        payloads in vec(vec(any::<u8>(), 0..160), 1..5),
        at in any::<prop::sample::Index>(),
        is_there in any::<bool>(),
        frames in 1..40usize,
        cuts in cuts(),
    ) {
        let mask = document::forms([&bundle(&token)]);
        let mut wire = Vec::new();
        let mut begins = usize::MAX;
        for (index, payload) in payloads.iter().enumerate() {
            let mut payload = payload.clone();
            let token_at = payload.len();
            let has_it = is_there && index == at.index(payloads.len());
            if has_it {
                payload.extend(token.as_bytes());
            }
            // One message in as many frames as it takes, a ping after each.
            let parts: Vec<_> = payload.chunks(frames).collect();
            let count = parts.len().max(1);
            for part in 0..count {
                let said = parts.get(part).copied().unwrap_or_default();
                let first = if part == 0 { 0x02 } else { 0x00 };
                let last = if part + 1 == count { 0x80 } else { 0x00 };
                wire.extend([first | last, u8::try_from(said.len()).unwrap()]);
                if has_it && (part * frames..part * frames + said.len()).contains(&token_at) {
                    begins = wire.len() + token_at - part * frames;
                }
                wire.extend(said);
                wire.extend([0x89, 1, 0]);
            }
        }
        let mut guard = Guard::new(&mask);
        let mut passed = Vec::new();
        let mut is_ended = false;
        for piece in pieces(&wire, &cuts) {
            match guard.push(piece) {
                Ok(bytes) => passed.extend(bytes),
                Err(_) => {
                    is_ended = true;
                    break;
                }
            }
        }
        prop_assert!(wire.starts_with(&passed));
        // Not so much as the token's first byte.
        prop_assert!(passed.len() <= begins, "{} past {}", passed.len(), begins);
        prop_assert_eq!(is_ended, is_there);
        prop_assert_eq!(passed.len() == wire.len(), !is_there);
    }

    #[test]
    fn an_envelope_is_never_sealed_again_for_more(wide in near(), narrow in near()) {
        let secret = document::written(&[("value", "s3cret")]);
        let envelope = seal(&KEYRING, &wide, &secret).unwrap();
        let Ok(resealed) = reseal(&KEYRING, &wide, &envelope, &narrow) else {
            prop_assert!(!narrow.is_within(&wide));
            return Ok(());
        };
        prop_assert!(open(&KEYRING, &narrow, &resealed).unwrap().eq_ct(&secret));
        for target in targets().filter(|target| narrow.destination.covers(target)) {
            prop_assert!(wide.destination.covers(&target), "{:?}", target);
        }
        prop_assert!(wide.disclosable || !narrow.disclosable);
        prop_assert!(narrow.revision >= wide.revision);
        prop_assert_eq!(
            (narrow.home, narrow.athanor, narrow.entry, narrow.kind, &narrow.oauth),
            (wide.home, wide.athanor, wide.entry, wide.kind, &wide.oauth)
        );
    }

    /// What an upstream answers, in whatever order it comes and however it
    /// was cut, with the credential wherever it can be.
    #[test]
    fn no_answer_tells_the_credential(
        credential in "[a-f0-9]{32}",
        headers in vec(("[a-z-]{0,8}", "[ -~]{0,12}", 0..3u8), 0..4),
        body in vec((vec(any::<u8>(), 0..40), any::<bool>()), 0..4),
        head in select(vec!["200 OK", "101 Switching Protocols", "307 Moved", "500 No"]),
        is_chunked in any::<bool>(),
        piece in 1..200usize,
    ) {
        let mut answer = format!("HTTP/1.1 {head}\r\n").into_bytes();
        for (name, value, place) in headers {
            let line = match place {
                0 => format!("x{name}: {value}\r\n"),
                1 => format!("x{name}: {value}{credential}\r\n"),
                _ => format!("x{name}{credential}: {value}\r\n"),
            };
            answer.extend(line.into_bytes());
        }
        let pieces = body.into_iter().map(|(mut piece, is_there)| {
            if is_there {
                piece.extend(credential.as_bytes());
            }
            piece
        });
        let pieces: Vec<_> = pieces.collect();
        if is_chunked {
            answer.extend(b"transfer-encoding: chunked\r\n\r\n");
            // The credential lies across two chunks of the answer.
            for part in pieces.concat().chunks(25) {
                answer.extend(format!("{:x}\r\n", part.len()).into_bytes());
                answer.extend(part);
                answer.extend(b"\r\n");
            }
            answer.extend(b"0\r\n\r\n");
        } else {
            answer.extend(b"\r\n");
            answer.extend(pieces.concat());
        }
        let told = crate::testkit::answer(&credential, &answer, piece);
        prop_assert!(!holds(&told, &credential));
        prop_assert!(!told.is_empty() || !is_chunked || pieces.concat().is_empty() || head != "200 OK");
    }

    /// Bytes that begin as frames do, so that some are read as one, and
    /// bytes that do not.
    #[test]
    fn no_bytes_do_anything_but_be_read_or_refused(
        frames in vec(
            (prop_oneof![Just(b'c'), Just(b'd'), any::<u8>()], vec(any::<u8>(), 0..64), any::<bool>()),
            0..6,
        ),
        cuts in cuts(),
    ) {
        let mut wire = Vec::new();
        for (kind, payload, is_whole) in &frames {
            let length = if *is_whole { payload.len() as u32 } else { u32::MAX };
            wire.extend(length.to_be_bytes());
            wire.push(*kind);
            wire.extend(payload);
        }
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        runtime.block_on(async {
            let (mut theirs, ours) = UnixStream::pair().unwrap();
            let pieces: Vec<_> = pieces(&wire, &cuts).into_iter().map(<[u8]>::to_vec).collect();
            tokio::spawn(async move {
                for piece in pieces {
                    if theirs.write_all(&piece).await.is_err() {
                        return;
                    }
                    tokio::task::yield_now().await;
                }
            });
            let mut home = Home::new(ours);
            while home.turn().await.is_ok() {}
        });
    }
}
