// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a run or a session may read: sealed to it, and masked out of what
//! it writes.

use std::collections::BTreeMap;

use prima::locus::host_api::{CallFields, Half};
use prima::locus::worker::Attempt;
use prima::mac::{Field, Key};
use prima::teller::{
    Answer, Control, CredentialKind, Disclosing, End, Flow, Frame, Held, Job, MAX_DATA_BYTES,
    MAX_IN_FLIGHT_BYTES, Recipient, RecipientKey, SessionOwner, TellerRefusal, Variable,
};
use prima::{Secret, seal};

use crate::support::{Authority, binding_of, opening};
use crate::{Client, Rig, run};

const BUNDLE: &str = r#"{"id":"AKIA-canary","key":"Bearer s3cr3t-canary"}"#;

fn bundle() -> prima::teller::Binding {
    binding_of(CredentialKind::Bundle, "s3.example.com", true)
}

fn key() -> Key {
    let mut key = [0; 32];
    getrandom::fill(&mut key).unwrap();
    Secret::new(key)
}

fn call() -> CallFields {
    CallFields {
        attempt: Attempt {
            athanor_id: format!("{}/{}", bundle().home, bundle().athanor),
            execution_id: format!("{}/exec_1", bundle().home),
            attempt: "att_1".to_owned(),
            fence: 2,
            generation: 7,
            service: "wrk_1".to_owned(),
        },
        boot: "boot_1".to_owned(),
        runner: "run_1".to_owned(),
        member: "cyfr@10.0.0.1".to_owned(),
        ts: 1,
        nonce: "n_1".to_owned(),
    }
}

fn value(held: &Held, field: &str) -> Disclosing {
    Disclosing {
        binding: held.binding.clone(),
        envelope: held.envelope.clone(),
        field: field.to_owned(),
    }
}

async fn disclosed(rig: &Rig, values: Vec<Disclosing>, to: Recipient) -> String {
    let job = Job::Disclose {
        generation: opening(1),
        values,
        to,
    };
    match rig.ask(job).await {
        Answer::Disclosed { sealed } => sealed,
        other => panic!("{other:?}"),
    }
}

#[test]
fn a_runner_reads_its_value_as_the_answer_to_its_call_alone() {
    run(async {
        let rig = Rig::new(None, &Authority::new());
        let held = rig.hold(&bundle(), BUNDLE).await;
        let key = key();
        let to = || Recipient::Runner {
            key: RecipientKey::new(&key),
            call: Box::new(call()),
        };
        let sealed = disclosed(&rig, vec![value(&held, "id")], to()).await;
        let opened = call().open(&key, Half::Answer, &sealed).unwrap();
        assert_eq!(*opened, br#"{"v":4,"ok":"AKIA-canary"}"#);
        // Another call of the same attempt, and the call's own body.
        let other = CallFields {
            nonce: "n_2".to_owned(),
            ..call()
        };
        assert!(other.open(&key, Half::Answer, &sealed).is_err());
        assert!(call().open(&key, Half::Body, &sealed).is_err());
        // The same value is never sealed to the same bytes.
        assert_ne!(
            disclosed(&rig, vec![value(&held, "id")], to()).await,
            sealed
        );
    });
}

#[test]
fn a_session_reads_its_environment_in_its_lifetime_alone() {
    run(async {
        let rig = Rig::new(None, &Authority::new());
        let held = rig.hold(&bundle(), BUNDLE).await;
        let key = key();
        let owner = SessionOwner {
            athanor: bundle().athanor,
            server: "mcp_1".to_owned(),
            generation: 3,
            epoch: 7,
            boot: "bb_1".to_owned(),
        };
        let variables = [
            ("KEY", Variable::Value(1)),
            ("MODE", Variable::Text("production".to_owned())),
            ("USER", Variable::Value(0)),
        ];
        let variables = variables.map(|(name, variable)| (name.to_owned(), variable));
        let to = Recipient::Session {
            key: RecipientKey::new(&key),
            owner: owner.clone(),
            programs: BTreeMap::from([("fetch".to_owned(), BTreeMap::from(variables))]),
        };
        let values = vec![value(&held, "id"), value(&held, "key")];
        let sealed = disclosed(&rig, values, to).await;
        let open = |boot: &str| {
            let athanor = owner.athanor.to_string();
            let fields = [
                Field::Text(&athanor),
                Field::Text(&owner.server),
                Field::Integer(owner.generation),
                Field::Integer(owner.epoch),
                Field::Text(boot),
            ];
            seal::open(&key, "cyfr-locus/v1/backends/seal", &fields, &sealed)
        };
        assert_eq!(
            *open("bb_1").unwrap(),
            br#"{"fetch":{"KEY":"Bearer s3cr3t-canary","MODE":"production","USER":"AKIA-canary"}}"#
        );
        assert!(open("bb_2").is_err());
    });
}

/// The most address space this process has had, in KiB: a buffer is in it
/// once it is made, written to or not.
fn most_taken() -> usize {
    let status = std::fs::read_to_string("/proc/self/status").unwrap();
    let line = status.lines().find_map(|line| line.strip_prefix("VmPeak:"));
    let taken = line.unwrap().trim().trim_end_matches(" kB");
    taken.parse().unwrap()
}

/// One value of 7 KiB in 3,000 places, which one frame can ask for: 21 MB
/// of values, and 129 MB if every byte were an escape.
#[test]
fn an_environment_past_its_frame_is_refused_before_a_buffer_is_made_for_it() {
    const ALONE: &str = "CYFR_TELLER_TEST_ALONE";
    // What is measured is the whole process, so it is one with no other test.
    if std::env::var_os(ALONE).is_none() {
        let name = "disclosing::\
                    an_environment_past_its_frame_is_refused_before_a_buffer_is_made_for_it";
        let alone = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", name])
            .env(ALONE, "1")
            .output()
            .unwrap();
        let said = String::from_utf8_lossy(&alone.stdout);
        assert!(alone.status.success(), "{said}");
        assert!(said.contains("1 passed"), "{said}");
        return;
    }
    run(async {
        let rig = Rig::new(None, &Authority::new());
        let api_key = binding_of(CredentialKind::ApiKey, "a.example", true);
        let document = format!("{{\"value\":\"{}\"}}", "k".repeat(7 * 1024));
        let held = rig.hold(&api_key, &document).await;
        let in_places = |places: usize| {
            let variables = (0..places).map(|at| (format!("{at:x}"), Variable::Value(0)));
            Job::Disclose {
                generation: opening(1),
                values: vec![value(&held, "value")],
                to: Recipient::Session {
                    key: RecipientKey::new(&key()),
                    owner: SessionOwner {
                        athanor: api_key.athanor,
                        server: "s".to_owned(),
                        generation: 1,
                        epoch: 1,
                        boot: "b".to_owned(),
                    },
                    programs: BTreeMap::from([("p".to_owned(), variables.collect())]),
                },
            }
        };
        // As much as there is room for, and then one more.
        let answer = rig.ask(in_places(6)).await;
        assert!(matches!(answer, Answer::Disclosed { .. }), "{answer:?}");
        let refused = Answer::Refused {
            why: TellerRefusal::TooLarge,
            sent: false,
        };
        assert_eq!(rig.ask(in_places(7)).await, refused);

        let before = most_taken();
        assert_eq!(rig.ask(in_places(3_000)).await, refused);
        let more = most_taken() - before;
        assert!(more < 8 * 1024, "{more} KiB more");
    });
}

async fn mask(rig: &Rig, held: &Held) -> Client {
    let mut client = rig.connect();
    client
        .say(Job::Mask {
            generation: opening(1),
            disclosed: vec![held.clone()],
        })
        .await;
    assert_eq!(client.hear_word().await, Control::Answer(Answer::Masking));
    client
}

/// The next piece the mask lets out.
async fn piece(client: &mut Client) -> Vec<u8> {
    match client.hear().await {
        Some(Frame::Data(bytes)) => bytes,
        other => panic!("{other:?}"),
    }
}

/// The carried rule for an output that is still being written, piece by
/// piece (`locus_backends.json`).
#[test]
fn a_mask_lets_out_what_the_carried_one_does() {
    run(async {
        let rig = Rig::new(None, &Authority::new());
        let vectors = prima::testkit::vectors("locus_backends");
        let case = vectors.section("masking_stream");
        let [secret] = case["secrets"].as_array().unwrap().as_slice() else {
            panic!("one secret");
        };
        let key = binding_of(CredentialKind::ApiKey, "api.example.com", true);
        let held = rig.hold(&key, &format!("{{\"value\":{secret}}}")).await;
        let mut client = mask(&rig, &held).await;
        let texts = |name: &str| {
            let texts = case[name].as_array().unwrap().iter();
            texts.map(|text| text.as_str().unwrap()).collect::<Vec<_>>()
        };
        for (chunk, released) in texts("chunks").into_iter().zip(texts("released")) {
            client.say(Frame::Data(chunk.as_bytes().to_vec())).await;
            if !released.is_empty() {
                assert_eq!(piece(&mut client).await, released.as_bytes());
            }
        }
        client.say(Flow::Cut).await;
        assert_eq!(
            client.hear_rest().await,
            case["end"].as_str().unwrap().as_bytes()
        );
    });
}

/// A text that ended is whole: what began a secret at its end is none.
#[test]
fn a_text_that_ended_keeps_its_end_and_one_cut_short_does_not() {
    run(async {
        let rig = Rig::new(None, &Authority::new());
        let held = rig.hold(&bundle(), BUNDLE).await;
        for (how, end) in [(Flow::End, "AKIA-c"), (Flow::Cut, "[REDACTED]")] {
            let mut client = mask(&rig, &held).await;
            // A value that was kept with its scheme is found without it.
            let said = b"s3cr3t-canary, AKIA-canary, AKIA-c";
            client.say(Frame::Data(said.to_vec())).await;
            client.say(how).await;
            let masked = client.hear_rest().await;
            let expected = format!("[REDACTED], [REDACTED], {end}");
            assert_eq!(String::from_utf8(masked).unwrap(), expected);
        }
    });
}

/// What a mask holds back tells how each of its forms begins, and the home
/// says what is masked: a refresh token, which is never disclosed, is none
/// of them. No guess at how it begins is held, and it is not masked.
#[test]
fn a_mask_tells_nothing_of_a_refresh_token() {
    run(async {
        let rig = Rig::new(None, &Authority::new());
        let account = binding_of(CredentialKind::Oauth, "www.example.com", true);
        let document = r#"{"access_token":"ya29.canary","refresh_token":"1//0g-RFCANARY"}"#;
        let held = rig.hold(&account, document).await;
        let mut client = mask(&rig, &held).await;
        for said in ["1", "1//0g-R", "1//0g-X", "1//0g-RF", "1//0g-RFCANARY"] {
            client.say(Frame::Data(said.as_bytes().to_vec())).await;
            assert_eq!(
                piece(&mut client).await,
                said.as_bytes(),
                "at once and whole"
            );
        }
        client.say(Frame::Data(b"ya29.c".to_vec())).await;
        client.say(Frame::Data(b"anary.".to_vec())).await;
        assert_eq!(piece(&mut client).await, b"[REDACTED].");
    });
}

/// Longer than either side may have in flight, and longer masked than it
/// was: the credit of both holds, and nothing is lost.
#[test]
fn a_long_text_is_masked_within_its_credit() {
    run(async {
        let rig = Rig::new(None, &Authority::new());
        let key = binding_of(CredentialKind::ApiKey, "api.example.com", true);
        let held = rig.hold(&key, r#"{"value":"k3y"}"#).await;
        let mut client = mask(&rig, &held).await;
        let mut text = b"k3y ".repeat(600_000);
        let mut masked: Vec<u8> = Vec::new();
        while !client.exchange.done() {
            let next = text.len().min(MAX_DATA_BYTES);
            if next > 0 && client.exchange.room(End::Home) >= next {
                let rest = text.split_off(next);
                client
                    .say(Frame::Data(std::mem::replace(&mut text, rest)))
                    .await;
                if text.is_empty() {
                    client.say(Flow::End).await;
                }
                continue;
            }
            if let Some(Frame::Data(bytes)) = client.hear().await {
                masked.extend(&bytes);
                if let Some(ack) = client.owed.take(bytes.len()) {
                    client.say(ack).await;
                }
            }
        }
        assert!(masked == b"[REDACTED] ".repeat(600_000));
    });
}

/// The most masks and sockets there may be at once.
const SESSIONS: usize = 256;

/// Says as much to be masked as there is credit for.
async fn fill(client: &mut Client) -> usize {
    let mut said = 0;
    while client.exchange.room(End::Home) >= MAX_DATA_BYTES {
        client.say(Frame::Data(vec![b'x'; MAX_DATA_BYTES])).await;
        said += MAX_DATA_BYTES;
    }
    said
}

/// Whoever reads nothing of what is masked is held up by their own credit, and
/// nobody else is: however many there are, what the others say is masked as it
/// comes. Once they read on nothing of theirs is lost.
#[test]
fn a_mask_nobody_reads_from_holds_up_no_other() {
    run(async {
        let rig = Rig::new(None, &Authority::new());
        let held = rig.hold(&bundle(), BUNDLE).await;
        let mut unread = Vec::new();
        for _ in 0..SESSIONS - 3 {
            let mut client = mask(&rig, &held).await;
            let mut said = fill(&mut client).await;
            assert_eq!(said, MAX_IN_FLIGHT_BYTES);
            // What it took of that it gives back credit for, and what is said
            // for that is not taken: neither end moves any more.
            while client.exchange.room(End::Home) < MAX_DATA_BYTES {
                client.hear().await.unwrap();
            }
            said += fill(&mut client).await;
            unread.push((client, said));
        }
        for _ in 0..3 {
            let mut read = mask(&rig, &held).await;
            for _ in 0..4 * MAX_IN_FLIGHT_BYTES / 1024 {
                read.say(Frame::Data(vec![b'y'; 1024])).await;
                let came = loop {
                    if let Some(Frame::Data(came)) = read.hear().await {
                        break came;
                    }
                };
                assert_eq!(came, [b'y'; 1024]);
                if let Some(ack) = read.owed.take(came.len()) {
                    read.say(ack).await;
                }
            }
        }
        for (mut client, said) in unread {
            client.say(Flow::End).await;
            client.hear_rest().await;
            let masked = client.heard.iter().filter(|it| **it == b'x').count();
            assert_eq!(masked, said);
        }
    });
}

/// A session stays for as long as its program does, and there is room for
/// the jobs that end beside as many as there may be.
#[test]
fn as_many_masks_as_may_be_open_leave_room_for_every_other_job() {
    run(async {
        let rig = Rig::new(None, &Authority::new());
        let held = rig.hold(&bundle(), BUNDLE).await;
        let mut open = Vec::new();
        for _ in 0..SESSIONS {
            open.push(mask(&rig, &held).await);
        }
        let one_more = || Job::Mask {
            generation: opening(1),
            disclosed: vec![held.clone()],
        };
        let why = TellerRefusal::Busy;
        let busy = Answer::Refused { why, sent: false };
        assert_eq!(rig.ask(one_more()).await, busy);
        rig.hold(&bundle(), BUNDLE).await;
        let mut ended = open.pop().unwrap();
        ended.say(Flow::End).await;
        ended.hear_rest().await;
        assert_eq!(rig.ask(one_more()).await, Answer::Masking);
    });
}

/// The home was opened again: what the opening before it still has masked is
/// over, wherever it stood, and gives its place back.
#[test]
fn a_mask_ends_with_the_opening_that_asked_for_it() {
    run(async {
        let rig = Rig::new(None, &Authority::new());
        let held = rig.hold(&bundle(), BUNDLE).await;
        let mut open = Vec::new();
        for _ in 0..SESSIONS {
            open.push(mask(&rig, &held).await);
        }
        rig.open(1).await;
        open[0].say(Frame::Data(b"as before".to_vec())).await;
        assert_eq!(piece(&mut open[0]).await, b"as before");

        rig.open(2).await;
        for client in &mut open {
            assert_eq!(
                client.hear_refusal().await,
                (TellerRefusal::StaleGeneration, false)
            );
        }
        let of_the_last = Job::Mask {
            generation: opening(2),
            disclosed: vec![held],
        };
        assert_eq!(rig.ask(of_the_last).await, Answer::Masking);
    });
}

/// A teller that was started since masks as the one before it did.
#[test]
fn a_mask_is_made_of_the_envelopes_alone() {
    run(async {
        let rig = Rig::new(None, &Authority::new());
        let held = rig.hold(&bundle(), BUNDLE).await;
        let rig = rig.started_again().await;
        let mut client = mask(&rig, &held).await;
        client.say(Frame::Data(b"AKIA-canary".to_vec())).await;
        client.say(Flow::End).await;
        assert_eq!(client.hear_rest().await, b"[REDACTED]");
    });
}
