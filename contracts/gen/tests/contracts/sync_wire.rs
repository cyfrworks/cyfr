// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `contracts/vectors/sync_wire.json`: every frame either end writes is read
//! and written back to the byte, none that is refused is read, and each
//! exchange is what the stub home says when it is played to it.

use std::collections::BTreeSet;
use std::time::Duration;

use contracts_gen::stub_home::session::{
    Closing, FRAME_BYTES, LANES, MAX_CREDIT, MAX_SOCKETS, MAX_STREAMS, MAX_SYSTEM_PENDING, Over,
    Saying, Session, fits,
};
use contracts_gen::stub_home::sync::{FromHome, FromKernel, VERSION};
use contracts_gen::stub_home::{
    CLASSES, Caller, Held, MAX_UNANSWERED, Opening, Pace, StubHome, spelled,
};
use serde::Deserialize;
use serde_json::{Value, json};

use crate::suite::{Suite, is_open_to_a_kernel};
use crate::support::{read, root};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Vectors {
    comment: String,
    version: u64,
    limits: Limits,
    frames: Ends<Vec<String>>,
    lanes: Vec<String>,
    ends: BTreeSet<String>,
    revokes: BTreeSet<String>,
    closes: Closes,
    kernel: Vec<Written>,
    kernel_read: Vec<Other>,
    kernel_refused: Vec<Refused>,
    home: Vec<Written>,
    home_refused: Vec<Refused>,
    rets_refused: Vec<NoAnswer>,
    order: Vec<Order>,
    exchanges: Vec<Exchange>,
}

/// Every bound there is, each by its name: one that goes, comes or is called
/// something else is not read.
#[derive(Debug, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
struct Limits {
    frame_bytes: usize,
    streams: usize,
    calls: usize,
    sockets: usize,
    credit: u32,
    system_pending: usize,
    hello_ms: u64,
    ping_ms: u64,
    unanswered_pings: u32,
    silence_ms: u64,
}

/// The same of the codes.
#[derive(Debug, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
struct Closes {
    done: u16,
    going_away: u16,
    protocol: u16,
    too_large: u16,
    overrun: u16,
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
    reads: Unread,
}

/// What a kernel ends a call with that was answered nothing it can read.
#[derive(Debug, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
struct Unread {
    class: String,
    reason: String,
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
    Asks(Asks),
    Says { stream: String, data: String },
    Forgets { stream: String, gone: u64 },
    Revokes(String),
    Ends(Ending),
    Tells(Vec<String>),
}

/// Who asks for the socket, where it is no session.
#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Asks {
    Chat,
    Nobody,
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
                "activation": it.activation, "catalog": it.catalog, "release": it.release,
                "session_id": it.session_id,
                "session_expires": it.session_expires, "app": it.app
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
        // It is a ret for all that, and says which call is over: with this,
        // whatever it holds.
        let ret: Value = serde_json::from_str(&case.frame).unwrap();
        assert_eq!((&ret["t"], &ret["id"]), (&json!("ret"), &json!(case.id)));
        let unread = ("corrupt", "unreadable_answer");
        assert_eq!(
            (&*case.reads.class, &*case.reads.reason),
            unread,
            "{}",
            case.why
        );
        assert!(CLASSES.iter().any(|(class, ..)| *class == case.reads.class));
    }
    let both = |ret: &Value| ret.get("ok").is_some() && ret.get("refusal").is_some();
    let rets = vectors.rets_refused.iter();
    let mut rets = rets.map(|case| serde_json::from_str::<Value>(&case.frame).unwrap());
    assert!(rets.any(|ret| both(&ret) && ret["refusal"]["card"].is_string()));
    // Every frame that has a member at all is refused for want of one, or for
    // one that is not what it says.
    let refused: Vec<&str> = vectors.kernel_refused.iter().map(|it| &*it.frame).collect();
    for kind in vectors.frames.kernel.iter().filter(|kind| *kind != "pong") {
        let named = format!(r#""t":"{kind}""#);
        assert!(refused.iter().any(|it| it.contains(&named)), "{kind}");
    }
}

/// What was read loosely before it was pinned: each is refused for the one
/// thing that is wrong with it.
#[test]
fn a_frame_with_that_one_thing_mended_is_read() {
    let vectors = vectors();
    let refused = |why: &str| -> Value {
        let case = vectors.kernel_refused.iter().find(|case| case.why == why);
        let case = case.unwrap_or_else(|| panic!("no case: {why}"));
        serde_json::from_str(&case.frame).unwrap()
    };
    let is_read = |frame: &Value| FromKernel::read(&frame.to_string()).is_some();
    for (why, member) in [
        ("a pong that says more", "at"),
        ("an opening that is null", "resume"),
        ("a cursor that is null", "cursor"),
        ("credit that is null", "credit"),
        ("a card that is null", "confirmation"),
    ] {
        let mut frame = refused(why);
        assert!(!is_read(&frame), "{why}");
        assert!(
            frame.as_object_mut().unwrap().remove(member).is_some(),
            "{why}"
        );
        assert!(is_read(&frame), "{why}, without it");
    }
    let mut keyless = refused("a call under no key");
    keyless["idem"] = json!("k");
    assert!(is_read(&keyless));
    let missing = |why: &str| {
        let case = vectors.home_refused.iter().find(|case| case.why == why);
        serde_json::from_str::<Value>(&case.unwrap().frame).unwrap()
    };
    for (why, member) in [
        ("an item that holds nothing", "data"),
        ("a frame's message that is none", "msg"),
    ] {
        let mut frame = missing(why);
        frame[member] = Value::Null;
        assert!(FromHome::read(&frame.to_string()).is_some(), "{why}");
    }
}

#[test]
fn both_ends_count_on_the_same_bounds() {
    let vectors = vectors();
    assert_eq!(vectors.version, VERSION);
    assert_eq!(vectors.lanes, LANES);
    let pace = Pace::default();
    let ms = |wait: Duration| u64::try_from(wait.as_millis()).unwrap();
    let own = Limits {
        frame_bytes: FRAME_BYTES,
        streams: MAX_STREAMS,
        // A call is answered here before the next is heard, and a kernel is
        // no home: these two are the wire's word alone.
        calls: 64,
        silence_ms: 10_000,
        sockets: MAX_SOCKETS,
        credit: MAX_CREDIT,
        system_pending: MAX_SYSTEM_PENDING,
        hello_ms: ms(pace.hello),
        ping_ms: ms(pace.ping),
        unanswered_pings: MAX_UNANSWERED,
    };
    assert_eq!(vectors.limits, own);
    // A quiet home asks sooner than its kernel gives it up. It gives a kernel
    // up after 15 seconds, and not before that kernel would have come back.
    assert!(own.ping_ms < own.silence_ms);
    assert_eq!(own.ping_ms * u64::from(own.unanswered_pings), 15_000);
    assert!(own.silence_ms < 15_000);
    let codes = Closes {
        done: Closing::Done as u16,
        going_away: Closing::GoingAway as u16,
        protocol: Closing::Protocol as u16,
        too_large: Closing::TooLarge as u16,
        overrun: Closing::Overrun as u16,
    };
    assert_eq!(vectors.closes, codes);
    // One called something else is no bound of the wire's.
    let mut other = read("contracts/vectors/sync_wire.json");
    let limits = other["limits"].as_object_mut().unwrap();
    let calls = limits.remove("calls").unwrap();
    limits.insert("unknown".to_owned(), calls);
    assert!(serde_json::from_value::<Vectors>(other).is_err());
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
        session_id: text("session_id"),
        session_expires: ready["session_expires"].as_u64().unwrap(),
        app: text("app"),
        catalog: text("catalog"),
        release: text("release"),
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
        // The catalog the vector names stands for the one there is.
        home.opens_as(opening(&vectors.home[0].reads));
        for kept in held {
            let held = Held {
                gone: kept.gone,
                items: kept.items.clone(),
                is_revoked: false,
            };
            home.holds(&kept.stream, held);
        }
        let asks = steps.iter().find_map(|step| match step {
            Step::Happens(Happens::Asks(who)) => Some(*who),
            _ => None,
        });
        let caller = match asks {
            None => Caller::Person,
            Some(Asks::Chat) => Caller::Channel,
            Some(Asks::Nobody) => Caller::Nobody,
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
                        // It does so from the first.
                        Happens::Asks(_) => assert_eq!(at, 0, "{why}"),
                        Happens::Says { stream, data } => home.says(stream, data.clone()),
                        Happens::Forgets { stream, gone } => home.forgets(stream, *gone),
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
    assert!(vectors.exchanges.len() >= 29 && happened >= 14);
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
    let call = |id: usize| {
        format!(r#"{{"t":"call","id":{id},"op":"message.gone","args":{{}},"idem":"k"}}"#)
    };
    for id in 0..=MAX_SYSTEM_PENDING {
        session.heard(&call(id));
    }
    assert_eq!(all(&mut session), [Saying::Close(Closing::Overrun)]);

    let mut session = ready(&home);
    let sub = |id: usize| format!(r#"{{"t":"sub","id":{id},"stream":"system.cards","args":{{}}}}"#);
    for id in 1..=MAX_STREAMS {
        session.heard(&sub(id));
        let said = all(&mut session);
        let is_item = |it: &Saying| matches!(it, Saying::Text(it) if it.contains(r#""t":"ev""#));
        assert!(!said.is_empty() && said.iter().all(is_item), "{said:?}");
    }
    let one_more = MAX_STREAMS + 1;
    session.heard(&sub(one_more));
    let end = vectors
        .home
        .iter()
        .find(|it| it.reads["reason"] == "too_many");
    assert_eq!(all(&mut session), [said(&end.unwrap().frame)]);
}

/// The ninth socket of a session is told to come back, and has its place once
/// one is gone.
#[test]
fn a_session_has_so_many_sockets() {
    let home = StubHome::read(&root()).unwrap();
    let opens = || {
        let mut session = Session::new(&home, Caller::Person);
        session.heard(r#"{"t":"hello","v":1}"#);
        let said = all(&mut session);
        (session, said)
    };
    let mut held: Vec<_> = (0..MAX_SOCKETS).map(|_| opens()).collect();
    assert!(
        held.iter()
            .all(|(_, said)| matches!(said[..], [Saying::Text(_)]))
    );
    assert_eq!(opens().1, [Saying::Close(Closing::Overrun)]);
    drop(held.pop());
    assert!(matches!(opens().1[..], [Saying::Text(_)]));
}

/// A person's socket that has said hello and been told so.
fn greeted(home: &StubHome) -> Session<'_> {
    let mut session = Session::new(home, Caller::Person);
    session.heard(r#"{"t":"hello","v":1}"#);
    assert_eq!(all(&mut session).len(), 1);
    session
}

/// Neither end sends what the other would not take: an item no frame holds is
/// one its reader has to fetch, and an answer that none does is a refusal.
#[test]
fn no_frame_of_a_homes_is_past_the_bound() {
    // Every stream as it is by default, at its most, by every subject there is
    // of it. A kernel's own person may not read them all.
    let (mut sent, mut refused) = (BTreeSet::new(), BTreeSet::new());
    for suite in Suite::both() {
        let mut session = greeted(&suite.home);
        let mut id = 0;
        for (stream, examples) in suite.streams() {
            for case in examples["subjects"].as_array().unwrap() {
                id += 1;
                let sub = json!({
                    "t": "sub", "id": id, "stream": stream.name,
                    "args": spelled(&case["args"]), "credit": 9
                });
                session.heard(&sub.to_string());
                let said = all(&mut session);
                let why = format!("{}: {}", stream.name, case["why"]);
                let is_read = case["expect"] == "accepted" && is_open_to_a_kernel(stream);
                if !is_read {
                    let end = json!({ "t": "end", "id": id, "reason": "refused" });
                    let [Saying::Text(text)] = &said[..] else {
                        panic!("{why}: {said:?}")
                    };
                    assert_eq!(serde_json::from_str::<Value>(text).unwrap(), end, "{why}");
                    if case["expect"] == "accepted" {
                        refused.insert(stream.name.clone());
                    }
                    continue;
                }
                assert!(!said.is_empty(), "{why}");
                for saying in said {
                    let Saying::Text(text) = saying else {
                        panic!("{why}: {saying:?}")
                    };
                    assert!(text.len() <= FRAME_BYTES, "{why}: {}", text.len());
                    let Some(FromHome::Ev(ev)) = FromHome::read(&text) else {
                        panic!("{why}: {text:.80}")
                    };
                    assert_eq!(ev.id, id, "{why}");
                }
                sent.insert(stream.name.clone());
                session.heard(&json!({ "t": "unsub", "id": id }).to_string());
            }
        }
    }
    for name in [
        "system.cards",
        "thread.events",
        "note.sound",
        "note.changes",
    ] {
        assert!(sent.contains(name), "{name}: {sent:?}");
    }
    // A chat's alone, and a turn's.
    for name in ["note.words", "note.tags"] {
        assert!(refused.contains(name), "{name}: {refused:?}");
    }

    let home = StubHome::read(&root()).unwrap();
    let ready = || greeted(&home);
    // One byte more than an item may be, between two that are not.
    let of = |bytes: usize| format!(r#""{}""#, "x".repeat(bytes - 2));
    let most = (0..FRAME_BYTES)
        .rev()
        .find(|bytes| fits(&of(*bytes)))
        .unwrap();
    let held = Held {
        items: vec![of(9), of(most), of(most + 1), of(9)],
        ..Held::default()
    };
    home.holds("system.cards", held);
    let mut session = ready();
    session.heard(r#"{"t":"sub","id":18446744073709551615,"stream":"system.cards","args":{}}"#);
    let said = all(&mut session);
    let texts: Vec<&String> = said
        .iter()
        .map(|saying| match saying {
            Saying::Text(text) => text,
            Saying::Close(why) => panic!("{why:?}"),
        })
        .collect();
    assert_eq!(texts.len(), 3);
    assert!(texts.iter().all(|text| text.len() <= FRAME_BYTES));
    assert!(texts[1].len() > FRAME_BYTES - 64);
    assert_eq!(
        texts[2],
        r#"{"t":"end","id":18446744073709551615,"reason":"gap"}"#
    );

    let mut session = ready();
    home.answers("message.send", Ok(of(FRAME_BYTES)));
    session.heard(r#"{"t":"call","id":1,"op":"message.send","args":{"body":"Hi"},"idem":"k"}"#);
    let [Saying::Text(text)] = &all(&mut session)[..] else {
        panic!("one answer")
    };
    let Some(FromHome::Ret(ret)) = FromHome::read(text) else {
        panic!("a ret: {text}")
    };
    assert_eq!(ret.refusal.unwrap().reason, "answer_too_large");
}
