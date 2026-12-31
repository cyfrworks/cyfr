// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a run or a session may read: sealed to it, and masked out of what
//! it writes.

use std::collections::BTreeMap;

use prima::locus::host_api::CallFields;
use prima::locus::recipient::Disclosed;
use prima::locus::worker::Attempt;
use prima::teller::{
    Answer, Control, CredentialKind, Disclosing, End, Flow, Frame, Held, Job, MAX_DATA_BYTES,
    MAX_IN_FLIGHT_BYTES, Recipient, SessionOwner, TellerRefusal, Variable,
};

use crate::support::{Authority, Locus, Reads, binding_of, opening};
use crate::{Client, Rig, loci_of, run};

const BUNDLE: &str = r#"{"id":"AKIA-canary","key":"Bearer s3cr3t-canary"}"#;

fn bundle() -> prima::teller::Binding {
    binding_of(CredentialKind::Bundle, "s3.example.com", true)
}

/// What each kind of recipient opens as: HPKE's `info`.
const RUNNER: &str = "cyfr-teller/v1/runner";
const SESSION: &str = "cyfr-teller/v1/session";

const REFUSED: Answer = Answer::Refused {
    why: TellerRefusal::RecipientRefused,
    sent: false,
};

fn call() -> CallFields {
    CallFields {
        attempt: Attempt {
            athanor_id: format!("{}/{}", bundle().home, bundle().athanor),
            execution_id: format!("{}/exec_1", bundle().home),
            attempt: "att_1".to_owned(),
            fence: 2,
            generation: 1,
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

async fn asked(rig: &Rig, values: Vec<Disclosing>, to: Recipient) -> Answer {
    asked_at(rig, 1, values, to).await
}

/// The same, by the home's opening `generation`.
async fn asked_at(rig: &Rig, generation: u64, values: Vec<Disclosing>, to: Recipient) -> Answer {
    rig.ask(Job::Disclose {
        generation: opening(generation),
        values,
        to,
    })
    .await
}

async fn disclosed(rig: &Rig, values: Vec<Disclosing>, to: Recipient) -> Disclosed {
    match asked(rig, values, to).await {
        Answer::Disclosed(disclosed) => disclosed,
        other => panic!("{other:?}"),
    }
}

#[test]
fn a_runner_reads_its_value_as_the_answer_to_its_call_alone() {
    run(async {
        let rig = Rig::new(None, &Authority::new());
        let held = rig.hold(&bundle(), BUNDLE).await;
        let reads = Reads::new();
        let to = |call: CallFields| Recipient::Runner {
            key: reads.key(),
            call: Box::new(call),
        };
        let vouched = || rig.locus.vouches_for(to(call()));
        let sealed = disclosed(&rig, vec![value(&held, "id")], vouched()).await;
        let context = |call: CallFields| to(call).context(bundle().home).unwrap();
        let opened = reads.open(RUNNER, &context(call()), &sealed);
        assert_eq!(opened.as_deref(), Some(&b"AKIA-canary"[..]));
        // Nobody else opens it, and it is no session's.
        assert_eq!(Reads::new().open(RUNNER, &context(call()), &sealed), None);
        assert_eq!(reads.open(SESSION, &context(call()), &sealed), None);
        // Nor is it the answer to another call, whatever that differs in.
        let differs: [fn(&mut CallFields); 11] = [
            |it| it.attempt.athanor_id = "bbbbbbbbbbbbbbbb/ath_1".to_owned(),
            |it| it.attempt.execution_id.push('2'),
            |it| it.attempt.attempt.push('2'),
            |it| it.attempt.fence += 1,
            |it| it.attempt.generation += 1,
            |it| it.attempt.service.push('2'),
            |it| it.boot.push('2'),
            |it| it.runner.push('2'),
            |it| it.member.push('2'),
            |it| it.ts += 1,
            |it| it.nonce.push('2'),
        ];
        for (at, differs) in differs.into_iter().enumerate() {
            let mut other = call();
            differs(&mut other);
            assert_eq!(reads.open(RUNNER, &context(other), &sealed), None, "{at}");
        }
        // The same value is never sealed to the same bytes.
        assert_ne!(
            disclosed(&rig, vec![value(&held, "id")], vouched()).await,
            sealed
        );
    });
}

fn session_owner() -> SessionOwner {
    SessionOwner {
        athanor: bundle().athanor,
        server: "mcp_1".to_owned(),
        generation: 1,
        epoch: 7,
        boot: "bb_1".to_owned(),
    }
}

fn session(reads: &Reads, owner: SessionOwner) -> Recipient {
    let variables = [
        ("KEY", Variable::Value(1)),
        ("MODE", Variable::Text("production".to_owned())),
        ("USER", Variable::Value(0)),
    ];
    let variables = variables.map(|(name, variable)| (name.to_owned(), variable));
    Recipient::Session {
        key: reads.key(),
        service: Locus::NAME.to_owned(),
        owner,
        programs: BTreeMap::from([("fetch".to_owned(), BTreeMap::from(variables))]),
    }
}

#[test]
fn a_session_reads_its_environment_in_its_lifetime_alone() {
    run(async {
        let rig = Rig::new(None, &Authority::new());
        let held = rig.hold(&bundle(), BUNDLE).await;
        let reads = Reads::new();
        let to = rig.locus.vouches_for(session(&reads, session_owner()));
        let values = vec![value(&held, "id"), value(&held, "key")];
        let sealed = disclosed(&rig, values, to.clone()).await;
        let home = bundle().home;
        let opened = reads.open(SESSION, &to.context(home).unwrap(), &sealed);
        assert_eq!(
            opened.unwrap(),
            br#"{"fetch":{"KEY":"Bearer s3cr3t-canary","MODE":"production","USER":"AKIA-canary"}}"#
        );
        assert_eq!(
            reads.open(RUNNER, &to.context(home).unwrap(), &sealed),
            None
        );
        let differs: [fn(&mut SessionOwner); 5] = [
            |it| it.athanor = prima::AthanorId::mint(1, [9; 10]),
            |it| it.server.push('2'),
            |it| it.generation += 1,
            |it| it.epoch += 1,
            |it| it.boot.push('2'),
        ];
        for (at, differs) in differs.into_iter().enumerate() {
            let mut other = session_owner();
            differs(&mut other);
            let context = session(&reads, other).context(home).unwrap();
            assert_eq!(reads.open(SESSION, &context, &sealed), None, "{at}");
        }
        let elsewhere = to.context(prima::HomeId::mint([9; 10])).unwrap();
        assert_eq!(reads.open(SESSION, &elsewhere, &sealed), None);
    });
}

/// A home that is not itself any more asks for what it could read: under a key
/// of its own, by whatever it can say for that. It is refused before any
/// envelope is opened.
#[test]
fn a_home_has_nothing_sealed_to_a_key_of_its_own() {
    run(async {
        let rig = Rig::new(None, &Authority::new());
        let held = rig.hold(&bundle(), BUNDLE).await;
        let (its, runners) = (Reads::new(), Reads::new());
        let runner = |reads: &Reads| Recipient::Runner {
            key: reads.key(),
            call: Box::new(call()),
        };
        let one = || vec![value(&held, "id")];
        // One the Locus never signed, one the home signed itself, and one with
        // what the Locus signed for the runner's.
        assert_eq!(asked(&rig, one(), runner(&its)).await, REFUSED);
        let forged = Locus::new(2).vouches_for(runner(&its));
        assert_eq!(asked(&rig, one(), forged).await, REFUSED);
        let mut swapped = rig.locus.vouches_for(runner(&runners));
        let Recipient::Runner { key, .. } = &mut swapped else {
            unreachable!()
        };
        key.public_key = its.key().public_key;
        assert_eq!(asked(&rig, one(), swapped).await, REFUSED);

        // An envelope that opens for nothing is not even looked at.
        let mut spoilt = value(&held, "id");
        spoilt.envelope.0.push('A');
        assert_eq!(asked(&rig, vec![spoilt], runner(&its)).await, REFUSED);

        // Who its Locus is it cannot say either. The file is read each time:
        // one that is gone, or another's, has nothing disclosed.
        let vouched = || rig.locus.vouches_for(runner(&runners));
        disclosed(&rig, one(), vouched()).await;
        std::fs::write(loci_of(&rig.scratch), Locus::new(2).public()).unwrap();
        assert_eq!(asked(&rig, one(), vouched()).await, REFUSED);
        std::fs::remove_file(loci_of(&rig.scratch)).unwrap();
        assert_eq!(asked(&rig, one(), vouched()).await, REFUSED);
        std::fs::write(loci_of(&rig.scratch), rig.locus.public()).unwrap();
        disclosed(&rig, one(), vouched()).await;
    });
}

/// What a Locus once signed for a key it signed for good, and the home may have
/// kept it. A runner or a session of an opening that is over reads nothing by a
/// later one all the same, and one of an opening to come nothing yet.
#[test]
fn a_value_is_sealed_to_nobody_of_another_opening() {
    run(async {
        let rig = Rig::new(None, &Authority::new());
        let held = rig.hold(&bundle(), BUNDLE).await;
        let reads = Reads::new();
        let runner = |generation: u64| {
            let mut call = call();
            call.attempt.generation = generation;
            rig.locus.vouches_for(Recipient::Runner {
                key: reads.key(),
                call: Box::new(call),
            })
        };
        let environment = |generation: u64| {
            let owner = SessionOwner {
                generation,
                ..session_owner()
            };
            rig.locus.vouches_for(session(&reads, owner))
        };
        let values = [
            vec![value(&held, "id")],
            vec![value(&held, "id"), value(&held, "key")],
        ];
        let to = |generation| [runner(generation), environment(generation)];
        for (values, to) in values.iter().zip(to(1)) {
            disclosed(&rig, values.clone(), to).await;
        }
        rig.open(3).await;
        for of in [1, 2, 3, 4] {
            for (values, to) in values.iter().zip(to(of)) {
                let answer = asked_at(&rig, 3, values.clone(), to.clone()).await;
                assert_eq!(matches!(answer, Answer::Disclosed(_)), of == 3, "{of}");
                assert_eq!(answer == REFUSED, of != 3, "{of}: {answer:?}");
                // It is said before an envelope is opened.
                let mut spoilt = values.clone();
                spoilt[0].envelope.0.push('A');
                let answer = asked_at(&rig, 3, spoilt, to).await;
                assert_eq!(answer == REFUSED, of != 3, "{of}: {answer:?}");
            }
        }
        // By its own opening it asks no more either.
        let stale = Answer::Refused {
            why: TellerRefusal::StaleGeneration,
            sent: false,
        };
        for (values, to) in values.iter().zip(to(1)) {
            assert_eq!(asked(&rig, values.clone(), to).await, stale);
        }
    });
}

/// Whoever the Locus vouches for reads what is their own athanor's and home's,
/// and nobody else's.
#[test]
fn a_value_is_sealed_to_nobody_of_another_athanor() {
    run(async {
        let rig = Rig::new(None, &Authority::new());
        let held = rig.hold(&bundle(), BUNDLE).await;
        let reads = Reads::new();
        let one = || vec![value(&held, "id"), value(&held, "key")];
        let binding = bundle();
        let another = prima::AthanorId::mint(1, [9; 10]);
        for (athanor, answered) in [
            (format!("{}/{}", binding.home, binding.athanor), true),
            (format!("{}/{another}", binding.home), false),
            (
                format!("{}/{}", prima::HomeId::mint([9; 10]), binding.athanor),
                false,
            ),
            (binding.athanor.to_string(), false),
        ] {
            let mut call = call();
            call.attempt.athanor_id = athanor;
            let to = rig.locus.vouches_for(Recipient::Runner {
                key: reads.key(),
                call: Box::new(call),
            });
            let answer = asked(&rig, one()[..1].to_vec(), to).await;
            assert_eq!(matches!(answer, Answer::Disclosed(_)), answered);
            assert_eq!(answer == REFUSED, !answered);
        }
        for (athanor, answered) in [(binding.athanor, true), (another, false)] {
            let owner = SessionOwner {
                athanor,
                ..session_owner()
            };
            let to = rig.locus.vouches_for(session(&reads, owner));
            let answer = asked(&rig, one(), to).await;
            assert_eq!(matches!(answer, Answer::Disclosed(_)), answered);
            assert_eq!(answer == REFUSED, !answered);
        }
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
        let reads = Reads::new();
        let in_places = |places: usize| {
            let variables = (0..places).map(|at| (format!("{at:x}"), Variable::Value(0)));
            Job::Disclose {
                generation: opening(1),
                values: vec![value(&held, "value")],
                to: rig.locus.vouches_for(Recipient::Session {
                    key: reads.key(),
                    service: Locus::NAME.to_owned(),
                    owner: SessionOwner {
                        athanor: api_key.athanor,
                        server: "s".to_owned(),
                        generation: 1,
                        epoch: 1,
                        boot: "b".to_owned(),
                    },
                    programs: BTreeMap::from([("p".to_owned(), variables.collect())]),
                }),
            }
        };
        // As much as there is room for, and then one more.
        let answer = rig.ask(in_places(6)).await;
        assert!(matches!(answer, Answer::Disclosed(_)), "{answer:?}");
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
    mask_all(rig, vec![held.clone()]).await
}

async fn mask_all(rig: &Rig, disclosed: Vec<Held>) -> Client {
    let mut client = rig.connect();
    client
        .say(Job::Mask {
            generation: opening(1),
            disclosed,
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
        let key = binding_of(CredentialKind::ApiKey, "api.example.com", true);
        let mut secrets = Vec::new();
        for secret in case["secrets"].as_array().unwrap() {
            secrets.push(rig.hold(&key, &format!("{{\"value\":{secret}}}")).await);
        }
        let mut client = mask_all(&rig, secrets).await;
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
