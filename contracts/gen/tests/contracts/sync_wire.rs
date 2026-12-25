// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `contracts/vectors/sync_wire.json`: every frame either end writes is read
//! and written back to the byte, none that is refused is read, and each
//! exchange is what the stub home says when it is played to it.

use std::collections::{BTreeMap, BTreeSet};

use contracts_gen::stub_home::session::{
    Closing, FRAME_BYTES, LANES, MAX_CREDIT, MAX_STREAMS, MAX_SYSTEM_PENDING, Over, Saying, Session,
};
use contracts_gen::stub_home::sync::{FromHome, FromKernel, VERSION};
use contracts_gen::stub_home::{Caller, Held, Opening, StubHome};
use serde::Deserialize;
use serde_json::{Value, json};

use crate::support::{read, root};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Vectors {
    comment: String,
    version: u64,
    limits: BTreeMap<String, u64>,
    frames: Ends<Vec<String>>,
    lanes: Vec<String>,
    ends: BTreeSet<String>,
    revokes: BTreeSet<String>,
    closes: BTreeMap<String, u16>,
    kernel: Vec<Written>,
    kernel_read: Vec<Other>,
    kernel_refused: Vec<Refused>,
    home: Vec<Written>,
    home_refused: Vec<Refused>,
    rets_refused: Vec<NoAnswer>,
    order: Vec<Order>,
    exchanges: Vec<Exchange>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Ends<T> {
    kernel: T,
    home: T,
}

/// A frame as its end writes it.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Written {
    why: String,
    frame: String,
    reads: Value,
}

/// Another way to write one.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Other {
    why: String,
    frame: String,
    r#as: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Refused {
    why: String,
    frame: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct NoAnswer {
    why: String,
    id: u64,
    frame: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Order {
    why: String,
    waiting: Vec<Waiting>,
    written: Vec<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Waiting {
    lane: String,
    frame: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Exchange {
    why: String,
    #[serde(default)]
    held: Vec<Kept>,
    steps: Vec<Step>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Kept {
    stream: String,
    gone: u64,
    items: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum Step {
    Kernel(String),
    Home(String),
    Happens(Happens),
    Closes(u16),
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase", deny_unknown_fields)]
enum Happens {
    Opens(Value),
    Session(bool),
    Says { stream: String, data: String },
    Revokes(String),
    Ends(Ending),
    Tells(Vec<String>),
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum Ending {
    Ended,
    Expired,
    Closing,
}

fn vectors() -> Vectors {
    let vectors = read("contracts/vectors/sync_wire.json");
    serde_json::from_value(vectors).unwrap_or_else(|why| panic!("sync_wire.json: {why}"))
}

/// What a frame of a kernel's says, as the vectors spell it.
fn kernels(frame: &FromKernel) -> (&'static str, Value) {
    match frame {
        FromKernel::Hello(it) => ("hello", json!({ "v": it.v, "resume": it.resume })),
        FromKernel::Sub(it) => {
            let cursor = it.cursor.map(|place| place.0);
            let credit = it.credit.unwrap_or(0);
            let said = json!({
                "id": it.id, "stream": it.stream, "args": it.args.get(),
                "cursor": cursor, "credit": credit
            });
            ("sub", said)
        }
        FromKernel::Unsub(it) => ("unsub", json!({ "id": it.id })),
        FromKernel::Credit(it) => ("credit", json!({ "id": it.id, "n": it.n })),
        FromKernel::Call(it) => {
            let said = json!({
                "id": it.id, "op": it.op, "args": it.args.get(),
                "idem": it.idem, "confirmation": it.confirmation
            });
            ("call", said)
        }
        FromKernel::Frame(it) => {
            let said = json!({ "frame_id": it.frame_id, "msg": it.msg.get() });
            ("frame", said)
        }
        FromKernel::Pong(_) => ("pong", json!({})),
    }
}

/// The same of a home's.
fn homes(frame: &FromHome) -> (&'static str, Value) {
    match frame {
        FromHome::Ready(it) => {
            let said = json!({
                "activation": it.activation, "session_expires": it.session_expires, "app": it.app
            });
            ("ready", said)
        }
        FromHome::Ev(it) => {
            let said = json!({ "id": it.id, "seq": it.seq, "data": it.data.get() });
            ("ev", said)
        }
        FromHome::End(it) => ("end", json!({ "id": it.id, "reason": it.reason })),
        FromHome::Ret(it) => {
            let ok = it.ok.as_ref().map(|ok| ok.get());
            let said = json!({ "id": it.id, "ok": ok, "refusal": it.refusal });
            ("ret", said)
        }
        FromHome::Frame(it) => {
            let said = json!({ "frame_id": it.frame_id, "msg": it.msg.get() });
            ("frame", said)
        }
        FromHome::Revoke(it) => ("revoke", json!({ "reason": it.reason })),
        FromHome::Ping(_) => ("ping", json!({})),
    }
}

#[test]
fn every_frame_is_read_as_what_it_says_and_written_back_to_the_byte() {
    let vectors = vectors();
    assert!(vectors.comment.contains("/sync"));
    let mut kinds = BTreeSet::new();
    for case in &vectors.kernel {
        let frame = FromKernel::read(&case.frame).unwrap_or_else(|| panic!("{}", case.why));
        let (kind, reads) = kernels(&frame);
        assert_eq!(reads, case.reads, "{}", case.why);
        assert_eq!(frame.write(), case.frame, "{}", case.why);
        kinds.insert(kind.to_owned());
    }
    assert_eq!(kinds, vectors.frames.kernel.into_iter().collect());
    for case in &vectors.kernel_read {
        let frame = FromKernel::read(&case.frame).unwrap_or_else(|| panic!("{}", case.why));
        assert_eq!(frame.write(), case.r#as, "{}", case.why);
        assert_ne!(case.frame, case.r#as, "{}", case.why);
    }

    let (mut kinds, mut ends, mut revokes) = (BTreeSet::new(), BTreeSet::new(), BTreeSet::new());
    for case in &vectors.home {
        let frame = FromHome::read(&case.frame).unwrap_or_else(|| panic!("{}", case.why));
        let (kind, reads) = homes(&frame);
        assert_eq!(reads, case.reads, "{}", case.why);
        assert_eq!(frame.write(), case.frame, "{}", case.why);
        kinds.insert(kind.to_owned());
        match frame {
            FromHome::End(end) => ends.insert(end.reason),
            FromHome::Revoke(revoke) => revokes.insert(revoke.reason),
            _ => false,
        };
    }
    assert_eq!(kinds, vectors.frames.home.into_iter().collect());
    // Each reason there is has a frame that gives it, and no other has one.
    assert_eq!((ends, revokes), (vectors.ends, vectors.revokes));
}

#[test]
fn what_is_no_frame_of_that_end_is_not_read() {
    let vectors = vectors();
    for case in &vectors.kernel_refused {
        assert!(FromKernel::read(&case.frame).is_none(), "{}", case.why);
    }
    for case in &vectors.home_refused {
        assert!(FromHome::read(&case.frame).is_none(), "{}", case.why);
    }
    for case in &vectors.rets_refused {
        assert!(FromHome::read(&case.frame).is_none(), "{}", case.why);
        // It is a ret for all that, and says which call is over.
        let ret: Value = serde_json::from_str(&case.frame).unwrap();
        assert_eq!((&ret["t"], &ret["id"]), (&json!("ret"), &json!(case.id)));
    }
    // Every frame that has a member at all is refused for want of one, or for
    // one that is not what it says.
    let refused: Vec<&str> = vectors.kernel_refused.iter().map(|it| &*it.frame).collect();
    for kind in vectors.frames.kernel.iter().filter(|kind| *kind != "pong") {
        let named = format!(r#""t":"{kind}""#);
        assert!(refused.iter().any(|it| it.contains(&named)), "{kind}");
    }
}

#[test]
fn both_ends_count_on_the_same_bounds() {
    let vectors = vectors();
    assert_eq!(vectors.version, VERSION);
    assert_eq!(vectors.lanes, LANES);
    let limit = |name: &str| usize::try_from(vectors.limits[name]).unwrap();
    assert_eq!(limit("frame_bytes"), FRAME_BYTES);
    assert_eq!(limit("streams"), MAX_STREAMS);
    assert_eq!(limit("credit"), MAX_CREDIT as usize);
    assert_eq!(limit("system_pending"), MAX_SYSTEM_PENDING);
    // A home that is quiet asks sooner than its kernel gives it up, and gives
    // the kernel up no sooner than the kernel would have asked again.
    let ms = |name: &str| vectors.limits[name];
    assert!(ms("ping_ms") < ms("silence_ms"));
    assert!(ms("ping_ms") * ms("unanswered_pings") > ms("silence_ms"));
    for (name, why) in [
        ("done", Closing::Done),
        ("going_away", Closing::GoingAway),
        ("protocol", Closing::Protocol),
        ("too_large", Closing::TooLarge),
        ("overrun", Closing::Overrun),
    ] {
        assert_eq!(vectors.closes[name], why as u16, "{name}");
    }
    assert_eq!((vectors.limits.len(), vectors.closes.len()), (10, 5));
}

/// Everything `session` has to say now.
fn all(session: &mut Session<'_>) -> Vec<Saying> {
    std::iter::from_fn(|| session.take()).collect()
}

fn said(frame: &str) -> Saying {
    Saying::Text(frame.to_owned())
}

#[test]
fn the_first_lane_that_holds_something_is_written() {
    let home = StubHome::read(&root()).unwrap();
    for case in vectors().order {
        let mut session = Session::new(&home, Caller::Person);
        for Waiting { lane, frame } in &case.waiting {
            let lane = LANES.iter().position(|it| it == lane).unwrap();
            session.say(lane, &FromHome::read(frame).unwrap());
        }
        let written: Vec<Saying> = case.written.iter().map(|it| said(it)).collect();
        assert_eq!(all(&mut session), written, "{}", case.why);
        assert_eq!(case.written.len(), case.waiting.len(), "{}", case.why);
    }
}

fn opening(ready: &Value) -> Opening {
    let text = |name: &str| ready[name].as_str().unwrap().to_owned();
    Opening {
        activation: text("activation"),
        session_expires: ready["session_expires"].as_u64().unwrap(),
        app: text("app"),
    }
}

/// Has `home` answer the call `frame` is with what the exchange says it was
/// answered.
fn answers(home: &StubHome, frame: &str, steps: &[Step]) {
    let Some(FromKernel::Call(call)) = FromKernel::read(frame) else {
        return;
    };
    let answered = steps.iter().find_map(|step| match step {
        Step::Home(frame) => match FromHome::read(frame)? {
            FromHome::Ret(ret) if ret.id == call.id => ret.ok,
            _ => None,
        },
        _ => None,
    });
    if let Some(ok) = answered {
        home.answers(&call.op, Ok(ok.get().to_owned()));
    }
}

#[test]
fn every_exchange_is_what_a_home_says() {
    let vectors = vectors();
    let (mut closed, mut happened) = (BTreeSet::new(), 0);
    for Exchange { why, held, steps } in &vectors.exchanges {
        let home = StubHome::read(&root()).unwrap();
        for kept in held {
            let held = Held {
                gone: kept.gone,
                items: kept.items.clone(),
                is_revoked: false,
            };
            home.holds(&kept.stream, held);
        }
        let has_session = !steps
            .iter()
            .any(|step| matches!(step, Step::Happens(Happens::Session(false))));
        let caller = if has_session {
            Caller::Person
        } else {
            Caller::Nobody
        };
        let mut session = Session::new(&home, caller);
        let mut left = Vec::new();
        for (at, step) in steps.iter().enumerate() {
            let expected = |saying: Saying, left: &mut Vec<Saying>| {
                assert!(!left.is_empty(), "{why}: step {at}: nothing more is said");
                assert_eq!(left.remove(0), saying, "{why}: step {at}");
            };
            match step {
                Step::Home(frame) => expected(said(frame), &mut left),
                Step::Closes(code) => {
                    closed.insert(*code);
                    let closing = vectors.closes.iter().find(|(_, it)| *it == code);
                    assert!(closing.is_some(), "{why}: {code}");
                    let Saying::Close(last) = left.remove(0) else {
                        panic!("{why}: it does not close");
                    };
                    assert_eq!(last as u16, *code, "{why}");
                }
                Step::Kernel(frame) => {
                    assert_eq!(left, [], "{why}: before step {at}");
                    answers(&home, frame, &steps[at..]);
                    session.heard(frame);
                    left = all(&mut session);
                }
                Step::Happens(happens) => {
                    assert_eq!(left, [], "{why}: before step {at}");
                    happened += 1;
                    match happens {
                        Happens::Opens(ready) => home.opens_as(opening(ready)),
                        Happens::Session(has) => assert!(!has),
                        Happens::Says { stream, data } => home.says(stream, data.clone()),
                        Happens::Revokes(stream) => home.revokes(stream),
                        Happens::Ends(Ending::Ended) => home.ends(Over::Ended),
                        Happens::Ends(Ending::Expired) => home.ends(Over::Expired),
                        Happens::Ends(Ending::Closing) => home.ends(Over::Closing),
                        Happens::Tells(hears) => home.tells_frames(hears.clone()),
                    }
                    left = all(&mut session);
                }
            }
        }
        assert_eq!(left, [], "{why}: after the last step");
    }
    // What no exchange shows is only what takes a bound's worth of frames.
    assert_eq!(closed, BTreeSet::from([1000, 1001, 1002]));
    assert!(vectors.exchanges.len() >= 20 && happened >= 8);
}

/// The two closings that take more frames than an exchange would show.
#[test]
fn a_bound_that_is_passed_closes_the_socket() {
    let vectors = vectors();
    let home = StubHome::read(&root()).unwrap();
    let ready = |home| {
        let mut session = Session::new(home, Caller::Person);
        session.heard(r#"{"t":"hello","v":1}"#);
        assert_eq!(all(&mut session).len(), 1);
        session
    };
    let mut session = ready(&home);
    let pong = r#"{"t":"pong"}"#;
    let padded = |bytes: usize| pong.to_owned() + &" ".repeat(bytes - pong.len());
    session.heard(&padded(FRAME_BYTES));
    assert_eq!(all(&mut session), []);
    session.heard(&padded(FRAME_BYTES + 1));
    assert_eq!(all(&mut session), [Saying::Close(Closing::TooLarge)]);

    let mut session = ready(&home);
    let call = |id: usize| format!(r#"{{"t":"call","id":{id},"op":"message.gone","args":{{}}}}"#);
    for id in 0..=MAX_SYSTEM_PENDING {
        session.heard(&call(id));
    }
    assert_eq!(all(&mut session), [Saying::Close(Closing::Overrun)]);

    let mut session = ready(&home);
    let sub = |id: usize| format!(r#"{{"t":"sub","id":{id},"stream":"system.cards","args":{{}}}}"#);
    for id in 1..=MAX_STREAMS {
        session.heard(&sub(id));
        assert_eq!(all(&mut session).len(), 2);
    }
    let one_more = MAX_STREAMS + 1;
    session.heard(&sub(one_more));
    let end = vectors
        .home
        .iter()
        .find(|it| it.reads["reason"] == "too_many");
    assert_eq!(all(&mut session), [said(&end.unwrap().frame)]);
}
