// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every rule of `contracts/vectors/teller_wire.json`, held to a teller
//! that has the keys, the floor and the Locus the file says.

use prima::teller::{Answer, Control, Frame, Job};

use crate::support::{Authority, Scratch};
use crate::{Rig, loci_of, run};

/// Shows a teller of `scratch` the Locus whose word the vectors' keys have.
fn shows_the_vectors_locus(scratch: &Scratch) {
    let homes = prima::testkit::vectors("locus_homes");
    let public = homes.cases("public")[0]["text"].as_str().unwrap();
    std::fs::write(loci_of(scratch), public).unwrap();
}

#[test]
fn every_job_is_refused_by_the_one_rule_it_breaks() {
    run(async {
        let scratch = Scratch::new();
        scratch.hold_the_vectors_keyring();
        let floor = r#"{"home":"abcdefghijklmnop","generation":7}"#;
        std::fs::write(scratch.path().join("floor"), floor).unwrap();
        shows_the_vectors_locus(&scratch);
        let rig = Rig::of(scratch, None, &Authority::new());

        let vectors = prima::testkit::own_vectors("teller_wire");
        let mut jobs = std::collections::BTreeSet::new();
        for case in vectors.cases("rules") {
            let job: Job = serde_json::from_value(case["job"].clone()).unwrap();
            jobs.insert(case["job"]["job"].as_str().unwrap());
            if let Some(key) = case.get("vouched") {
                let Job::Vouch {
                    generation, home, ..
                } = job
                else {
                    panic!("{}", case["why"]);
                };
                let key = key.as_str().unwrap().to_owned();
                let first = Job::Vouch {
                    generation,
                    home,
                    key,
                };
                let said = rig.ask(first).await;
                assert!(matches!(said, Answer::Vouched { .. }), "{said:?}");
            }
            let mut client = rig.connect();
            client.say(job).await;
            // The first word and the last: nothing was begun.
            let said = match client.hear_word().await {
                Control::Answer(Answer::Refused { why, sent: false }) => {
                    serde_json::to_value(why).unwrap()
                }
                other => panic!("{}: {other:?}", case["why"]),
            };
            assert_eq!(said, case["refused"], "{}", case["why"]);
        }
        assert_eq!(
            jobs.len(),
            vectors.texts("jobs").len(),
            "of every kind of job"
        );
    });
}

/// The jobs of the vectors that break no rule are done, those that send
/// nothing: what the rules differ from is a job that is well.
#[test]
fn the_jobs_the_rules_are_made_from_are_done() {
    run(async {
        let scratch = Scratch::new();
        scratch.hold_the_vectors_keyring();
        let floor = r#"{"home":"abcdefghijklmnop","generation":7}"#;
        std::fs::write(scratch.path().join("floor"), floor).unwrap();
        shows_the_vectors_locus(&scratch);
        let rig = Rig::of(scratch, None, &Authority::new());
        let vectors = prima::testkit::own_vectors("teller_wire");
        let mut done = Vec::new();
        for case in vectors.cases("frames") {
            let name = case["control"]["job"].as_str().unwrap_or_default();
            if !["rewrap", "disclose", "mask", "verify", "vouch"].contains(&name) {
                continue;
            }
            let job: Job = serde_json::from_value(case["control"].clone()).unwrap();
            let mut client = rig.connect();
            client.say(job).await;
            if name == "verify" {
                client
                    .say(Frame::Data(br#"{"event":"push"}"#.to_vec()))
                    .await;
                client.say(prima::teller::Flow::End).await;
            }
            done.push(match client.hear_word().await {
                Control::Answer(Answer::Sealed { .. }) => "sealed",
                Control::Answer(Answer::Disclosed(_)) => "disclosed",
                Control::Answer(Answer::Masking) => "masking",
                Control::Answer(Answer::Verified { valid: true }) => "valid",
                Control::Answer(Answer::Vouched { .. }) => "vouched",
                other => panic!("{}: {other:?}", case["why"]),
            });
        }
        assert_eq!(
            done,
            [
                "sealed",
                "disclosed",
                "disclosed",
                "masking",
                "valid",
                "vouched"
            ]
        );
    });
}
