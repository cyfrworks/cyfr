// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use super::*;
use crate::locus::host_api;
use crate::testkit::{hex, integer, text, unhex, vectors};

type Json = serde_json::Value;

fn number(value: &Json) -> u32 {
    integer(value).try_into().unwrap()
}

fn end(value: &Json) -> End {
    match text(value) {
        "home" => End::Home,
        "locus" => End::Locus,
        other => panic!("no end: {other}"),
    }
}

/// The document `value` is, as a control frame says it.
fn control(value: &Json) -> Control {
    serde_json::from_value(value.clone()).unwrap()
}

fn read(bytes: &[u8]) -> Result<Frame, Broken> {
    let (head, payload) = bytes.split_first_chunk().unwrap();
    let head = Head::read(head)?;
    Frame::read(head, payload.to_vec())
}

#[test]
fn locus_stream_sections() {
    let vectors = vectors("locus_stream");
    vectors.assert_sections(
        &[
            "version",
            "alpn",
            "exporter_label",
            "label",
            "bounds",
            "timers_ms",
            "home_asks",
            "locus_asks",
            "reserved",
            "worker_hex",
            "hello",
            "hellos_unverified",
            "fences",
            "frames",
            "frames_refused",
            "streams",
        ],
        &[],
    );
    assert_eq!(vectors.section("version"), VERSION);
    assert_eq!(text(vectors.section("alpn")).as_bytes(), ALPN);
    assert_eq!(vectors.section("exporter_label"), EXPORTER);
    assert_eq!(vectors.section("label"), HELLO);
    let bounds = serde_json::json!({
        "head_bytes": HEAD_BYTES, "max_control_bytes": MAX_CONTROL_BYTES,
        "max_data_bytes": MAX_DATA_BYTES, "exchange_first": EXCHANGE_FIRST,
        "exchange_credit": EXCHANGE_CREDIT, "connection_credit": CONNECTION_CREDIT,
        "max_exchanges": MAX_EXCHANGES, "reserved_exchanges": RESERVED_EXCHANGES,
        "max_welcomed": MAX_WELCOMED,
    });
    assert_eq!(*vectors.section("bounds"), bounds);
    let timers = serde_json::json!({
        "ping_every": PING_EVERY_MS, "silent_for": SILENT_FOR_MS, "ends_after": ENDS_AFTER_MS,
        "greeted_within": GREETED_WITHIN_MS, "again_after_least": AGAIN_AFTER_MS.0,
        "again_after_most": AGAIN_AFTER_MS.1,
    });
    assert_eq!(*vectors.section("timers_ms"), timers);

    let asks = vectors.texts("home_asks");
    assert_eq!(asks, ["start", "kill", "status", "pool"]);
    let names: Vec<_> = host_api::Callback::ALL.map(host_api::Callback::name).into();
    assert_eq!(vectors.texts("locus_asks"), names);
    let reserved = names.into_iter().filter(|name| is_reserved(name));
    let mut kept = vectors.texts("reserved");
    kept.sort_unstable();
    let mut reserved: Vec<_> = reserved.collect();
    reserved.sort_unstable();
    assert_eq!(reserved, kept);
}

#[test]
fn locus_stream_hellos() {
    let vectors = vectors("locus_stream");
    let key: [u8; 32] = unhex(vectors.section("worker_hex")).try_into().unwrap();
    let key = WorkerKey::given(crate::Secret::new(key));
    let exporter = |case: &Json| <[u8; 32]>::try_from(unhex(&case["exporter_hex"])).unwrap();
    let said = |case: &Json| Hello {
        v: VERSION,
        home: HomeId::parse(text(&case["home"])).unwrap(),
        activation: text(&case["activation"]).to_owned(),
        generation: integer(&case["generation"]),
        mac: text(&case["mac"]).to_owned(),
    };
    let case = vectors.section("hello");
    let hello = said(case);
    let signed = Hello::sign(
        &key,
        hello.home,
        &hello.activation,
        hello.generation,
        &exporter(case),
    );
    assert_eq!(signed, Ok(hello.clone()));
    assert!(hello.is_of(&key, &exporter(case)));
    let unverified = vectors.cases("hellos_unverified");
    assert!(unverified.len() >= 8);
    for case in unverified {
        assert!(!said(case).is_of(&key, &exporter(case)), "{}", case["why"]);
    }
}

#[test]
fn locus_stream_fences() {
    for case in vectors("locus_stream").cases("fences") {
        let opening = |value: &'static Json| Opening {
            generation: integer(&value["generation"]),
            activation: text(&value["activation"]),
        };
        let held = (!case["held"].is_null()).then(|| opening(&case["held"]));
        let comes_to = match fence(held, opening(&case["hello"])) {
            Fenced::Welcome => "welcome".to_owned(),
            Fenced::TakesOver => "takes_over".to_owned(),
            Fenced::Refused(why) => serde_json::to_value(why).unwrap().as_str().unwrap().into(),
        };
        assert_eq!(case["comes_to"], comes_to, "{}", case["why"]);
    }
}

#[test]
fn locus_stream_frames() {
    let vectors = vectors("locus_stream");
    for case in vectors.cases("frames") {
        let exchange = number(&case["exchange"]);
        let frame = match case.get("control") {
            Some(says) => Frame::Control {
                exchange,
                says: control(says),
            },
            None => Frame::Data {
                exchange,
                bytes: unhex(&case["data_hex"]),
            },
        };
        let bytes = frame.write().unwrap();
        assert_eq!(hex(&bytes), case["frame_hex"], "{}", case["why"]);
        assert_eq!(read(&bytes), Ok(frame), "{}", case["why"]);
    }
    let refused = vectors.cases("frames");
    let mut whys: Vec<_> = refused
        .iter()
        .filter_map(|case| case["control"]["refused"]["why"].as_str())
        .collect();
    whys.sort_unstable();
    let mut all: Vec<_> = Unwelcome::ALL
        .map(|why| serde_json::to_value(why).unwrap())
        .into();
    all.sort_unstable_by_key(|why| why.to_string());
    assert_eq!(whys, all);
}

#[test]
fn locus_stream_frames_refused() {
    let cases = vectors("locus_stream").cases("frames_refused");
    assert!(cases.len() > 25);
    for case in cases {
        let refused = read(&unhex(&case["frame_hex"])).map_err(Broken::name);
        assert_eq!(refused.err(), case["error"].as_str(), "{}", case["why"]);
    }
}

/// The frames one row of a stream is.
fn frames(row: &Json) -> Vec<Frame> {
    if let Some(opens) = row.get("opens") {
        let open = |at: u32| Frame::Control {
            exchange: number(&row["first"]) + 2 * at,
            says: Control::Open(Open {
                op: text(&row["op"]).to_owned(),
                bytes: 0,
                header: None,
            }),
        };
        return (0..number(opens)).map(open).collect();
    }
    let exchange = number(&row["exchange"]);
    if let Some(says) = row.get("control") {
        let says = control(says);
        return vec![Frame::Control { exchange, says }];
    }
    let bytes = vec![b'x'; integer(&row["data_bytes"]) as usize];
    let times = row.get("times").map_or(1, integer) as usize;
    vec![Frame::Data { exchange, bytes }; times]
}

#[test]
fn locus_stream_streams() {
    let mut refused = 0;
    for case in vectors("locus_stream").cases("streams") {
        let name = text(&case["name"]);
        let (mut home, mut locus) = (Ledger::new(End::Home), Ledger::new(End::Locus));
        let rows = case["frames"].as_array().unwrap();
        let all = rows.iter().flat_map(|row| {
            frames(row)
                .into_iter()
                .map(|frame| (end(&row["from"]), frame))
        });
        let all: Vec<_> = all.collect();
        for (at, (from, frame)) in all.iter().enumerate() {
            let (sends, takes) = match from {
                End::Home => (&mut home, &mut locus),
                End::Locus => (&mut locus, &mut home),
            };
            let took = takes.takes(frame).map(drop).map_err(Broken::name);
            let is_last = at + 1 == all.len();
            let expected = case["refused"].as_str().filter(|_| is_last);
            assert_eq!(took.err(), expected, "{name}: frame {at}");
            // Whoever sends one that is refused would have known.
            let sent = sends.sends(frame).map_err(Broken::name);
            assert_eq!(sent.err(), expected, "{name}: frame {at}, as it is sent");
            refused += usize::from(expected.is_some());
        }
        if let Some(open) = case["open"].as_array() {
            let left: Vec<_> = open.iter().map(number).collect();
            for ledger in [&home, &locus] {
                assert_eq!(
                    ledger.open.keys().copied().collect::<Vec<_>>(),
                    left,
                    "{name}"
                );
            }
        }
    }
    assert!(refused >= 18, "{refused}");
}

/// Neither end is ever let send more than the other has room for, whatever
/// is given back and in whatever order.
#[test]
fn what_may_be_sent_is_never_more_than_either_credit() {
    let mut home = Ledger::new(End::Home);
    let open = |exchange, bytes| Frame::Control {
        exchange,
        says: Control::Open(Open {
            op: "start".to_owned(),
            bytes,
            header: None,
        }),
    };
    assert_eq!(home.may_send(1), 0);
    assert_eq!(home.next(), Some(1));
    home.sends(&open(1, 1 << 40)).unwrap();
    assert_eq!(home.next(), Some(3));
    assert_eq!(home.may_send(1), EXCHANGE_FIRST);
    let data = |bytes: u64| Frame::Data {
        exchange: 1,
        bytes: vec![0; bytes as usize],
    };
    home.sends(&data(EXCHANGE_FIRST)).unwrap();
    assert_eq!(home.may_send(1), 0);
    assert_eq!(home.sends(&data(1)), Err(Broken::PastCredit));
    let credit = |exchange, bytes| Frame::Control {
        exchange,
        says: Control::credit(bytes),
    };
    assert_eq!(home.takes(&credit(1, 5)), Ok(Took::Its { is_whole: false }));
    assert_eq!(home.may_send(1), 5);
    // The last number there is has none after it.
    home.sends(&open(u32::MAX, 0)).unwrap();
    assert_eq!(home.next(), None);
}
