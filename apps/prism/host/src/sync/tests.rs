// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use prima::Class;
use prima::testkit::{integer, own_vectors, text};
use serde_json::{Value as Json, json};

use super::*;
use crate::testkit::{CATALOG_DIGEST, FakeDraw};

const ACT: &str = "act_01a09fee-045b-770b-b745-a62792bb8800";
const OTHER_ACT: &str = "act_01a09fee-07cc-791f-a598-e7f90608c9e2";
const SES: &str = "ses_01a09fee-045b-770b-b745-a62792bb8801";
const OTHER_SES: &str = "ses_01a09fee-07cc-791f-a598-e7f90608c9e3";

fn sync() -> Sync {
    let release = Version::new(2, 1, 0);
    Sync::new(Catalog::GENERATED, release, Arc::new(FakeDraw::default()))
}

fn ready_as(activation: &str, session: &str) -> String {
    json!({"t": "ready", "activation": activation, "session_id": session,
        "session_expires": 1, "app": "", "catalog": CATALOG_DIGEST, "release": "2.1.0"})
    .to_string()
}

fn ready() -> String {
    ready_as(ACT, SES)
}

fn raw(value: &Json) -> Raw {
    Raw::parse(&value.to_string()).unwrap()
}

fn call(op: &str) -> Call {
    Call {
        op: op.to_owned(),
        args: raw(&json!({})),
        idem: IdempotencyKey::parse("k1").unwrap(),
        confirmation: None,
    }
}

/// One that names the card its person signed for it.
fn signed(op: &str) -> Call {
    let card = CardId::parse("card_01a09fee-045b-770b-b745-a62792bb8701").unwrap();
    Call {
        confirmation: Some(card),
        ..call(op)
    }
}

fn reading(stream: &str, credit: u32) -> Reading {
    Reading {
        stream: stream.to_owned(),
        args: raw(&json!({})),
        cursor: None,
        credit,
    }
}

/// The frames of `out` that are sent, each by its kind and its number.
fn sent(out: &[Out]) -> Vec<(String, u64)> {
    let frame = |out: &Out| match out {
        Out::Send(Text(text)) => {
            let frame: Json = serde_json::from_str(text).unwrap();
            Some((
                frame["t"].as_str()?.to_owned(),
                frame["id"].as_u64().unwrap_or(0),
            ))
        }
        _ => None,
    };
    out.iter().filter_map(frame).collect()
}

fn live(sync: &mut Sync) -> Vec<Out> {
    assert_eq!(sync.start(0), [Out::Dial]);
    sync.opened(0);
    sync.text(&ready(), 0)
}

/// Loses the socket and has another open, up to its `ready`.
fn reopened(sync: &mut Sync, now: Millis) -> Vec<Out> {
    let out = sync.closed(now);
    let due = sync.due().unwrap();
    assert_eq!(sync.tick(due), [Out::Dial]);
    sync.opened(due);
    out
}

#[test]
fn the_bounds_are_the_wires() {
    let vectors = own_vectors("sync_wire");
    let limits = vectors.section("limits");
    assert_eq!(integer(&limits["silence_ms"]), SILENCE_MS);
    assert_eq!(integer(&limits["credit"]), u64::from(MAX_CREDIT));
    assert_eq!(integer(&limits["system_pending"]), LANE_0_FRAMES as u64);
    // The host's own answers alone never fill the lane.
    const { assert!(MAX_CALLS < LANE_0_FRAMES) };
}

/// Every exchange of a session's that opens a stream, replayed with this
/// end in the kernel's place: what it writes is what the vectors have a
/// kernel write, and it takes each thing a home says.
#[test]
fn sync_wire_exchanges() {
    let vectors = own_vectors("sync_wire");
    let mut replayed = 0;
    for exchange in vectors.cases("exchanges") {
        let steps = exchange["steps"].as_array().unwrap();
        let is_streams = |step: &Json| {
            step["kernel"]
                .as_str()
                .is_some_and(|it| it.contains("\"sub\""))
        };
        let ordinary = exchange.get("held").is_some()
            && steps.iter().any(is_streams)
            && !steps.iter().any(|step| step["happens"].get("asks").is_some())
            // Two streams of one number, and a number given again, are what
            // this end never writes.
            && !exchange["why"].as_str().unwrap().contains("number")
            && !exchange["why"].as_str().unwrap().contains("falls behind");
        if !ordinary {
            continue;
        }
        replayed += 1;
        let mut sync = sync();
        sync.start(0);
        let mut written = sent_text(&sync.opened(0));
        let mut heard = Vec::new();
        for step in steps {
            if let Some(frame) = step["kernel"].as_str() {
                let said: Json = serde_json::from_str(frame).unwrap();
                let id = said["id"].as_u64().unwrap_or(0);
                let owner = Owner::App(id);
                let out = match text(&said["t"]) {
                    "hello" => Vec::new(),
                    "sub" => {
                        let lane = match text(&said["stream"]) {
                            "system.cards" => Lane::System,
                            _ => Lane::Interactive,
                        };
                        let reading = Reading {
                            stream: text(&said["stream"]).to_owned(),
                            args: raw(&said["args"]),
                            cursor: said["cursor"].as_u64(),
                            credit: u32::try_from(said["credit"].as_u64().unwrap_or(0)).unwrap(),
                        };
                        sync.sub(owner, lane, reading)
                    }
                    "credit" => sync.credit(owner, u32::try_from(integer(&said["n"])).unwrap()),
                    other => panic!("{other}"),
                };
                written.extend(sent_text(&out));
                // A stream that ended is given no more credit by this end.
                let ended = heard.contains(&(id, "end"));
                if !(ended && text(&said["t"]) == "credit") {
                    let wrote: Json = serde_json::from_str(&written.remove(0)).unwrap();
                    // A credit of none is written by this end, and left out
                    // by the vectors.
                    let mut wrote = wrote;
                    if said.get("credit").is_none() && wrote["credit"] == 0 {
                        wrote.as_object_mut().unwrap().remove("credit");
                    }
                    assert_eq!(wrote, said, "{}", exchange["why"]);
                }
            }
            if let Some(frame) = step["home"].as_str() {
                // The catalog of the vectors is none there is, and stands for
                // the one both ends were built of.
                let mut said: Json = serde_json::from_str(frame).unwrap();
                if said["t"] == "ready" {
                    said["catalog"] = CATALOG_DIGEST.into();
                    said["release"] = "2.1.0".into();
                }
                let out = sync.text(&said.to_string(), 0);
                for out in &out {
                    match out {
                        Out::Item {
                            to: Owner::App(id),
                            seq,
                            data,
                        } => {
                            heard.push((*id, "ev"));
                            assert_eq!(*seq, integer(&said["seq"]));
                            assert_eq!(*data, raw(&said["data"]));
                        }
                        Out::End {
                            to: Owner::App(id),
                            reason,
                        } => {
                            heard.push((*id, "end"));
                            assert_eq!(reason, text(&said["reason"]));
                        }
                        _ => {}
                    }
                }
                if matches!(text(&said["t"]), "ev" | "end") {
                    let id = integer(&said["id"]);
                    let kind = if said["t"] == "ev" { "ev" } else { "end" };
                    assert_eq!(heard.last(), Some(&(id, kind)), "{}", exchange["why"]);
                }
            }
        }
        assert!(written.is_empty(), "{}: {written:?}", exchange["why"]);
    }
    assert!(replayed >= 8, "{replayed}");
}

fn sent_text(out: &[Out]) -> Vec<String> {
    let text = |out: &Out| match out {
        Out::Send(Text(text)) => Some(text.clone()),
        _ => None,
    };
    out.iter().filter_map(text).collect()
}

#[test]
fn nothing_goes_out_before_the_two_agree() {
    let mut sync = sync();
    let cards = Owner::Host(1);
    assert!(
        sync.sub(cards, Lane::System, reading("system.cards", 0))
            .is_empty()
    );
    assert!(
        sync.sub(
            Owner::App(1),
            Lane::Interactive,
            reading("thread.events", 4)
        )
        .is_empty()
    );
    assert!(sync.call(Owner::App(2), call("message.send")).is_empty());
    assert!(sync.call(Owner::App(3), call("canvas.asset")).is_empty());
    assert!(sync.call(Owner::Host(2), call("vault.intake")).is_empty());
    sync.start(0);
    assert_eq!(sent(&sync.opened(0)), [("hello".to_owned(), 0)]);
    assert!(sync.credit(Owner::App(1), 1).is_empty());
    assert!(!sync.is_agreed());
    let out = sync.text(&ready(), 5);
    // The cards first, then the host's own calls, then the rest.
    let order: Vec<_> = sent(&out);
    let numbers = [("sub", 1), ("call", 5), ("call", 3), ("sub", 2)];
    assert_eq!(order, numbers.map(|(kind, id)| (kind.to_owned(), id)));
    assert!(
        matches!(
            &out[..],
            [
                Out::Activation(_),
                Out::State(State::Live),
                Out::Send(_),
                Out::Send(_),
                Out::Send(_),
                Out::Post { number: 4, .. },
                Out::Send(_),
                Out::Agreed,
            ]
        ),
        "{out:?}"
    );
    assert!(sync.is_agreed());
}

#[test]
fn a_home_on_another_catalog_is_left() {
    const ANOTHER: &str = "sha256:0000000000000000000000000000000000000000000000000000000000000001";
    let mut other: Json = serde_json::from_str(&ready()).unwrap();
    for (catalog, release, older) in [
        (json!(ANOTHER), json!("2.0.9"), Older::Home),
        (json!(ANOTHER), json!("2.1.0-rc.1"), Older::Home),
        (json!(ANOTHER), json!("3.0.0"), Older::Host),
        (json!(ANOTHER), json!("2.1.0+build"), Older::Unknown),
        (json!(ANOTHER), json!("0.0.0"), Older::Unknown),
        (json!(ANOTHER), json!("new"), Older::Unknown),
        (
            json!(CATALOG_DIGEST.to_uppercase()),
            json!("2.1.0"),
            Older::Unknown,
        ),
        (Json::Null, json!("2.1.0"), Older::Unknown),
    ] {
        other["catalog"] = catalog;
        other["release"] = release;
        let mut sync = sync();
        sync.sub(Owner::Host(1), Lane::System, reading("system.cards", 0));
        sync.call(Owner::App(1), call("message.send"));
        sync.start(0);
        sync.opened(0);
        let out = sync.text(&other.to_string(), 0);
        assert_eq!(out[0], Out::Close);
        assert_eq!(sent(&out), []);
        assert_eq!(out.last(), Some(&Out::Mismatch(older)));
        assert_eq!((sync.state(), sync.is_agreed()), (State::Mismatch, false));
        // Its session was never looked at, and nothing is asked of it.
        assert_eq!((sync.session(), sync.due()), (None, None));
        let refused = sync.call(Owner::App(2), call("message.send"));
        let [
            Out::Answer {
                answer: Err(why), ..
            },
        ] = &refused[..]
        else {
            panic!("{refused:?}");
        };
        assert_eq!(why.refusal().reason.as_str(), "catalog_mismatch");
        // Asked again once the system says something changed.
        assert_eq!(sync.wake(9), [Out::Dial]);
    }
    // One that says none at all is no better.
    other.as_object_mut().unwrap().remove("catalog");
    let mut sync = sync();
    sync.start(0);
    sync.opened(0);
    sync.text(&other.to_string(), 0);
    assert_eq!(sync.state(), State::Mismatch);
}

#[test]
fn the_catalog_is_looked_at_before_the_session() {
    let mut sync = sync();
    live(&mut sync);
    sync.sub(
        Owner::App(1),
        Lane::Interactive,
        reading("thread.events", 4),
    );
    reopened(&mut sync, 100);
    let mut other: Json = serde_json::from_str(&ready_as(ACT, OTHER_SES)).unwrap();
    other["catalog"] = "sha256:0".into();
    let out = sync.text(&other.to_string(), 400);
    assert!(!out.contains(&Out::SessionChanged));
    assert_eq!(sync.state(), State::Mismatch);
}

#[test]
fn a_home_that_names_no_release_is_not_gone_on_with() {
    let mut sync = sync();
    sync.start(0);
    sync.opened(0);
    let mut said: Json = serde_json::from_str(&ready()).unwrap();
    said.as_object_mut().unwrap().remove("release").unwrap();
    assert!(sync.text(&said.to_string(), 0).is_empty());
    assert_eq!((sync.state(), sync.is_agreed()), (State::Lost, false));
    // The next that is whole is read as the first.
    sync.text(&ready(), 1);
    assert!(sync.is_agreed());
}

#[test]
fn a_reconnect_repeats_and_resumes() {
    let mut sync = sync();
    sync.sub(Owner::Host(1), Lane::System, reading("system.cards", 0));
    live(&mut sync);
    sync.sub(
        Owner::App(1),
        Lane::Interactive,
        reading("thread.events", 4),
    );
    sync.text(r#"{"t":"ev","id":1,"seq":3,"data":{}}"#, 1);
    sync.text(r#"{"t":"ev","id":2,"seq":7,"data":{}}"#, 1);
    sync.call(Owner::App(2), call("message.send"));
    sync.call(Owner::Host(3), call("invitation.create"));
    // What is signed for the home does once by itself.
    sync.call(Owner::Host(4), signed("channel.create"));
    let out = reopened(&mut sync, 100);
    // One that is made once is over, and is never made again.
    let [
        Out::Answer {
            to: Owner::Host(3),
            answer: Err(why),
        },
        Out::State(State::Lost),
    ] = &out[..]
    else {
        panic!("{out:?}");
    };
    assert_eq!(why.class(), Class::Uncertain);
    let out = sent_text(&sync.text(&ready(), 400));
    let frames: Vec<Json> = out
        .iter()
        .map(|it| serde_json::from_str(it).unwrap())
        .collect();
    let [cards, asks, message, events] = &frames[..] else {
        panic!("{frames:?}");
    };
    assert_eq!(asks["op"], "channel.create");
    assert_eq!(
        (&cards["stream"], &cards["cursor"]),
        (&json!("system.cards"), &json!(3))
    );
    assert_eq!(
        (&message["op"], &message["idem"]),
        (&json!("message.send"), &json!("k1"))
    );
    assert_eq!(
        (&events["cursor"], &events["credit"]),
        (&json!(7), &json!(3))
    );
}

#[test]
fn another_opening_ends_the_streams_and_reads_the_cards_anew() {
    let mut sync = sync();
    sync.sub(Owner::Host(1), Lane::System, reading("system.cards", 0));
    live(&mut sync);
    sync.sub(
        Owner::App(1),
        Lane::Interactive,
        reading("thread.events", 4),
    );
    sync.call(Owner::App(2), call("message.send"));
    sync.text(r#"{"t":"ev","id":1,"seq":3,"data":{}}"#, 1);
    reopened(&mut sync, 100);
    let out = sync.text(&ready_as(OTHER_ACT, SES), 400);
    let reason = ACTIVATION_CHANGED.to_owned();
    assert_eq!(
        out[0],
        Out::End {
            to: Owner::App(1),
            reason
        }
    );
    assert_eq!(
        out[1],
        Out::Activation(Activation::parse(OTHER_ACT).unwrap())
    );
    let frames = sent_text(&out);
    assert!(frames[0].contains("system.cards") && !frames[0].contains("cursor"));
    assert!(frames[1].contains("message.send"));
    assert_eq!(frames.len(), 2);
}

#[test]
fn another_session_ends_all_of_the_one_before() {
    let mut sync = sync();
    live(&mut sync);
    sync.sub(
        Owner::App(1),
        Lane::Interactive,
        reading("thread.events", 4),
    );
    sync.call(Owner::App(2), call("message.send"));
    reopened(&mut sync, 100);
    let out = sync.text(&ready_as(ACT, OTHER_SES), 400);
    assert_eq!(
        out[1],
        Out::End {
            to: Owner::App(1),
            reason: SESSION.to_owned()
        }
    );
    assert_eq!(
        out[2],
        Out::Unanswered {
            to: Owner::App(2),
            call: call("message.send"),
            may_be_done: true,
            once: false,
        }
    );
    assert_eq!(out[0], Out::SessionChanged);
    assert_eq!(sent(&out), []);
}

/// Whoever asked is told of each call whether it may have been done, which one
/// that only asks for its card was not, and whether it can be made again.
#[test]
fn a_session_that_ends_says_what_may_have_been_done() {
    let mut sync = sync();
    // Whether the home does something for it, and whether it is made once.
    let calls = [
        (call("invitation.create"), true, true),
        (signed("channel.pair"), true, false),
        (call("channel.pair"), false, false),
        (signed("vault.put"), true, false),
        (call("message.send"), true, false),
    ];
    let ends = |sync: &mut Sync, was_sent: bool| {
        for (nth, (call, ..)) in (1..).zip(&calls) {
            sync.call(Owner::Host(nth), call.clone());
        }
        let out = sync.stop(State::Lost).into_iter();
        let said: Vec<_> = out
            .filter(|it| matches!(it, Out::Unanswered { .. } | Out::Answer { .. }))
            .collect();
        let expected: Vec<_> = (1..)
            .zip(&calls)
            .map(|(nth, (call, does, once))| Out::Unanswered {
                to: Owner::Host(nth),
                call: call.clone(),
                may_be_done: was_sent && *does,
                once: *once,
            })
            .collect();
        assert_eq!(said, expected);
    };
    // Nobody is there yet, and nothing is sent.
    ends(&mut sync, false);
    live(&mut sync);
    ends(&mut sync, true);
}

/// A call that is taken back is not sent, by this line or the next, and whether
/// it was before is known though that line fell.
#[test]
fn a_call_that_is_taken_back_is_never_sent_after() {
    let calls = |out: &[Out]| sent(out).iter().filter(|(kind, _)| kind == "call").count();
    let (one, other) = (Owner::Host(1), Owner::Host(2));
    let mut sync = sync();
    live(&mut sync);
    // It is on its way, and waits for nobody then.
    sync.call(one, signed("vault.put"));
    assert!(sync.take_back(one));
    assert!(!sync.take_back(one), "nobody has it any more");
    // One is made as the line is there, and one as it is not.
    sync.call(one, signed("vault.put"));
    sync.closed(100);
    sync.call(other, signed("channel.pair"));
    assert!(sync.may_be_done(one) && !sync.may_be_done(other));
    assert!(sync.take_back(one));
    assert!(!sync.take_back(other));
    let due = sync.due().unwrap();
    sync.tick(due);
    sync.opened(due);
    assert_eq!(calls(&sync.text(&ready(), due)), 0);
    // One that only asked for its card did nothing.
    sync.call(one, call("vault.put"));
    assert!(!sync.take_back(one));
}

#[test]
fn eight_calls_wait_on_the_socket_and_the_hosts_go_first() {
    let mut sync = sync();
    live(&mut sync);
    for id in 1..=8 {
        assert_eq!(sync.call(Owner::App(id), call("message.send")).len(), 1);
    }
    assert!(sync.call(Owner::App(9), call("message.send")).is_empty());
    assert!(sync.call(Owner::App(10), call("message.send")).is_empty());
    assert!(sync.call(Owner::Host(1), call("vault.intake")).is_empty());
    // One at the HTTP door takes no room on the socket.
    assert!(matches!(
        sync.call(Owner::App(11), call("canvas.asset"))[..],
        [Out::Post { .. }]
    ));
    let next = |sync: &mut Sync, id: u64| {
        sent(&sync.text(&json!({"t": "ret", "id": id, "ok": null}).to_string(), 1))
    };
    assert_eq!(next(&mut sync, 1), [("call".to_owned(), 11)]);
    assert_eq!(next(&mut sync, 2), [("call".to_owned(), 9)]);
    assert_eq!(next(&mut sync, 3), [("call".to_owned(), 10)]);
    assert_eq!(next(&mut sync, 4), []);
    // One nobody asked is nobody's answer.
    assert!(sync.text(r#"{"t":"ret","id":1,"ok":null}"#, 1).is_empty());
}

#[test]
fn a_call_past_a_frame_goes_over_http() {
    let mut sync = sync();
    live(&mut sync);
    let sized = |bytes: usize| Call {
        args: raw(&json!({"body": "a".repeat(bytes)})),
        ..call("message.send")
    };
    let beside = Sync::frame(1, &sized(0)).len();
    let out = sync.call(Owner::App(1), sized(MAX_FRAME_BYTES - beside));
    assert!(matches!(&out[..], [Out::Send(Text(text))] if text.len() == MAX_FRAME_BYTES));
    let out = sync.call(Owner::App(2), sized(MAX_FRAME_BYTES - beside + 1));
    let [Out::Post { number, .. }] = out[..] else {
        panic!("{out:?}");
    };
    let out = sync.posted(number, None);
    assert!(
        matches!(&out[..], [Out::Answer { to: Owner::App(2), answer: Err(why) }]
        if why.class() == Class::Uncertain)
    );
    assert!(sync.posted(number, None).is_empty());
}

/// The connection a post went by may lead nowhere without saying so, and what
/// says that is `/sync`: a home that is lost is lost at both doors.
#[test]
fn a_post_is_given_up_with_its_home() {
    let large = |op: &str| Call {
        args: raw(&json!({"body": "a".repeat(MAX_FRAME_BYTES)})),
        ..call(op)
    };
    let mut sync = sync();
    live(&mut sync);
    let posted = |out: &[Out]| match out {
        [Out::Post { number, call }] => (*number, call.idem.clone()),
        other => panic!("{other:?}"),
    };
    let (again, idem) = posted(&sync.call(Owner::App(1), large("message.send")));
    let (once, _) = posted(&sync.call(Owner::App(2), large("invitation.create")));
    let out = sync.closed(1);
    let given_up = [again, once].map(|number| Out::GiveUp { number });
    assert_eq!(out[..2], given_up);
    // What is made once is over, and the other is made again as it was.
    let answers = |out: &[Out]| -> Vec<Owner> {
        let answers = out.iter().filter_map(|it| match it {
            Out::Answer { to, answer } => {
                assert_eq!(answer.as_ref().unwrap_err().class(), Class::Uncertain);
                Some(*to)
            }
            _ => None,
        });
        answers.collect()
    };
    assert_eq!(answers(&out), [Owner::App(2)]);
    let due = sync.due().unwrap();
    assert_eq!(sync.tick(due), [Out::Dial]);
    sync.opened(due);
    let out = sync.text(&ready(), due);
    let posts: Vec<_> = out
        .iter()
        .filter(|it| matches!(it, Out::Post { .. }))
        .collect();
    assert_eq!(posted(&[posts[0].clone()]), (again, idem));
    assert_eq!(posts.len(), 1);
    // What the session asked goes with the session.
    let out = sync.stop(State::SignedOut);
    assert!(out.contains(&Out::GiveUp { number: again }), "{out:?}");
    let is_unanswered = |it: &Out| {
        matches!(
            it,
            Out::Unanswered {
                to: Owner::App(1),
                ..
            }
        )
    };
    assert!(out.iter().any(is_unanswered), "{out:?}");
    assert!(sync.posted(again, None).is_empty());
}

#[test]
fn a_stream_is_read_against_its_credit() {
    let mut sync = sync();
    live(&mut sync);
    let app = Owner::App(1);
    sync.sub(app, Lane::Interactive, reading("thread.events", 1));
    let ev = |seq: u64| json!({"t": "ev", "id": 1, "seq": seq, "data": {}}).to_string();
    assert!(matches!(
        sync.text(&ev(1), 1)[..],
        [Out::Item { seq: 1, .. }]
    ));
    assert_eq!(sent(&sync.credit(app, 5_000)), [("credit".to_owned(), 1)]);
    assert!(sync.credit(app, 1).is_empty(), "it has the most there is");
    for seq in 2..2 + u64::from(MAX_CREDIT) {
        assert!(matches!(sync.text(&ev(seq), 1)[..], [Out::Item { .. }]));
    }
    let out = sync.text(&ev(9_999), 1);
    assert_eq!(sent(&out), [("unsub".to_owned(), 1)]);
    assert_eq!(
        out[1],
        Out::End {
            to: app,
            reason: GAP.to_owned()
        }
    );
    // The cards' lane counts none.
    sync.sub(Owner::Host(1), Lane::System, reading("system.cards", 0));
    for seq in 0..50 {
        let card = json!({"t": "ev", "id": 2, "seq": seq, "data": {}}).to_string();
        assert!(matches!(sync.text(&card, 1)[..], [Out::Item { .. }]));
    }
    assert!(sync.credit(Owner::Host(1), 1).is_empty());
}

#[test]
fn a_silent_home_is_lost_and_dialed_again() {
    let mut sync = sync();
    live(&mut sync);
    assert_eq!(
        sync.text(r#"{"t":"ping"}"#, 4_000),
        [Out::Send(Text(r#"{"t":"pong"}"#.to_owned()))]
    );
    assert_eq!(sync.due(), Some(14_000));
    assert!(sync.tick(13_999).is_empty());
    assert_eq!(sync.tick(14_000), [Out::Close, Out::State(State::Lost)]);
    // It held, so the next is soon; each after that waits twice as long.
    let mut now = 14_000;
    let mut most = 250;
    for _ in 0..8 {
        let due = sync.due().unwrap();
        assert!(
            (most / 2..=most).contains(&(due - now)),
            "{} of {most}",
            due - now
        );
        assert_eq!(sync.tick(due), [Out::Dial]);
        assert_eq!(sync.closed(due), []);
        now = due;
        most = (most * 2).min(8_000);
    }
    assert_eq!(sync.wake(now), [Out::Dial]);
    // One that never opens is given up too.
    assert_eq!(sync.tick(now + SILENCE_MS), [Out::Close]);
}

#[test]
fn a_revoke_ends_the_session_and_dials_no_more() {
    let mut sync = sync();
    live(&mut sync);
    sync.sub(
        Owner::App(1),
        Lane::Interactive,
        reading("thread.events", 1),
    );
    let out = sync.text(r#"{"t":"revoke","reason":"ended"}"#, 1);
    assert_eq!(
        out,
        [
            Out::Close,
            Out::Revoked,
            Out::End {
                to: Owner::App(1),
                reason: SESSION.to_owned()
            },
            Out::State(State::Lost),
        ]
    );
    assert_eq!((sync.due(), sync.session()), (None, None));
    assert!(sync.wake(2).is_empty());
    // To a home that names no session, this host has none.
    sync.start(3);
    let nobody = json!({"t": "ready", "activation": ACT, "catalog": CATALOG_DIGEST}).to_string();
    assert!(sync.text(&nobody, 3).contains(&Out::Revoked));
}

#[test]
fn an_application_that_is_gone_is_told_nothing() {
    let mut sync = sync();
    live(&mut sync);
    sync.sub(Owner::Host(1), Lane::System, reading("system.cards", 0));
    sync.sub(
        Owner::App(1),
        Lane::Interactive,
        reading("thread.events", 1),
    );
    for id in 1..=9 {
        sync.call(Owner::App(id), call("message.send"));
    }
    assert_eq!(sent(&sync.drop_app()), [("unsub".to_owned(), 2)]);
    // Its place on the socket is kept until the home has answered.
    assert!(sync.text(r#"{"t":"ret","id":3,"ok":null}"#, 1).is_empty());
    for (number, sends) in [(1, 1), (2, 0)] {
        assert_eq!(
            sync.call(Owner::Host(number), call("vault.intake")).len(),
            sends
        );
    }
    assert!(
        sync.text(r#"{"t":"ev","id":2,"seq":1,"data":{}}"#, 1)
            .is_empty()
    );
}

#[test]
fn what_comes_before_the_first_word_is_nobodys() {
    let mut sync = sync();
    sync.sub(Owner::Host(1), Lane::System, reading("system.cards", 0));
    sync.start(0);
    sync.opened(0);
    for frame in [
        r#"{"t":"ev","id":1,"seq":1,"data":{}}"#,
        r#"{"t":"end","id":1,"reason":"ended"}"#,
        r#"{"t":"ret","id":1,"ok":null}"#,
        "nothing",
    ] {
        assert!(sync.text(frame, 0).is_empty(), "{frame}");
    }
    assert_eq!(sent(&sync.text(&ready(), 0)), [("sub".to_owned(), 1)]);
}
