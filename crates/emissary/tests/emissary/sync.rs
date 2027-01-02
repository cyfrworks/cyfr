// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A kernel's socket: who is let on it, what is said over it in which order
//! and against what credit, and when it ends.

use std::time::{Duration, Instant};

use prima::Ingress;
use sanctum::testing::{FakeCustody, SESSION_MS, alice, bob, deny};
use serde_json::{Value, json};
use tokio::io::AsyncWriteExt as _;

use crate::support::{Ask, BUILT, Heard, House, Kernel, ORIGIN, THREAD, WITHIN, of_asset, piece};

fn reads(id: u64, credit: u32) -> Value {
    json!({
        "t": "sub", "id": id, "stream": "thread.events",
        "args": { "thread": THREAD }, "credit": credit,
    })
}

fn cards(id: u64) -> Value {
    json!({ "t": "sub", "id": id, "stream": "system.cards", "args": {} })
}

/// What the Aqua said in an `ev`.
fn body(ev: &Value) -> &str {
    ev["data"]["message"]["body"].as_str().unwrap()
}

#[tokio::test]
async fn a_kernel_is_told_which_opening_it_is_of_and_until_when() {
    let house = House::new();
    let cookie = house.alice().await;
    let ask = Kernel::asks().header("origin", ORIGIN);
    let ask = ask.header("cookie", &cookie);
    let opened = Kernel::opens(&house, Ingress::Loopback, ask).await;
    let mut kernel = opened.unwrap_or_else(|why| panic!("{why:?}"));
    kernel.hears_nothing().await;
    kernel
        .says(
            &json!({ "t": "hello", "v": 1, "resume": "act_01a09fee-045b-770b-b745-a62792bb8798" }),
        )
        .await;
    let ready = kernel.hears().await;
    assert_eq!(ready["t"], "ready");
    assert_eq!(ready["app"], "d5f8d387d67793f9");
    let activation = house.sanctum.store().activation().to_string();
    assert_eq!(ready["activation"], activation);
    assert_eq!(ready["catalog"], BUILT.catalog);
    assert_eq!(ready["release"], BUILT.version);
    let expires = ready["session_expires"].as_u64().unwrap();
    assert!(expires > house.clock.now().0 + SESSION_MS);
    // A control frame of the socket's own is answered as one.
    kernel.writes(0x89, b"still there?").await;
    assert_eq!(kernel.hears().await, json!({ "pong": "still there?" }));
}

/// A kernel that comes back, after its home was opened again or not, is told
/// what the home is built of before anything else.
#[tokio::test]
async fn every_ready_names_the_homes_catalog_and_its_release() {
    let house = House::new();
    let cookie = house.alice().await;
    for resume in [
        json!({}),
        json!({ "resume": "act_01a09fee-045b-770b-b745-a62792bb8798" }),
    ] {
        let ask = Kernel::asks().header("origin", ORIGIN);
        let ask = ask.header("cookie", &cookie);
        let opened = Kernel::opens(&house, Ingress::Loopback, ask).await;
        let mut kernel = opened.unwrap_or_else(|why| panic!("{why:?}"));
        let mut hello = json!({ "t": "hello", "v": 1 });
        hello
            .as_object_mut()
            .unwrap()
            .extend(resume.as_object().unwrap().clone());
        kernel.says(&hello).await;
        let ready = kernel.hears().await;
        let told = (&ready["t"], &ready["catalog"], &ready["release"]);
        assert_eq!(
            told,
            (
                &json!("ready"),
                &json!(BUILT.catalog),
                &json!(BUILT.version)
            )
        );
    }
}

/// One that the catalog gives `door: http` never stands in the first lane: it
/// is refused before the Gate hears of it, and answered over HTTP.
#[tokio::test]
async fn what_https_door_alone_takes_is_refused_on_a_socket_and_never_dispatched() {
    let house = House::new();
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    let before = sanctum::testing::decided(&house.sanctum).await.len();
    let ret = kernel.calls(1, "canvas.asset", of_asset()).await;
    assert_eq!(ret.get("ok"), None);
    let refusal = &ret["refusal"];
    assert_eq!(refusal["class"], "not_found");
    assert_eq!(refusal["reason"], "not_offered_here");
    assert_eq!(refusal["stage"], "known");
    assert_eq!(
        sanctum::testing::decided(&house.sanctum).await.len(),
        before
    );
    // Nothing is wrong with the socket, which takes every other call.
    let ret = kernel.calls(2, "thread.stop", json!({ "thread": THREAD }));
    assert_eq!(ret.await["ok"], json!({ "idle": {} }));

    let answered = house.calls(&cookie, "canvas.asset", &of_asset()).await;
    assert_eq!((answered.status, answered.json()), (200, piece()));
}

#[tokio::test]
async fn whoever_has_no_session_is_told_so_over_the_socket() {
    let house = House::new();
    let cookie = house.alice().await;
    let page = || Kernel::asks().header("origin", ORIGIN);
    for ask in [
        page(),
        page().header("cookie", "cyfr_session=nobody"),
        page().header("cookie", &format!("{cookie}; {cookie}")),
        // A token is looked at alone, and there is no chat it is of.
        page()
            .header("cookie", &cookie)
            .header("authorization", "Bearer sk-1"),
        Kernel::asks().header("authorization", "Bearer sk-1"),
        Kernel::asks(),
    ] {
        let mut kernel = Kernel::opens(&house, Ingress::Loopback, ask).await.unwrap();
        kernel.says(&json!({ "t": "hello", "v": 1 })).await;
        let told = json!({ "t": "revoke", "reason": "no_session" });
        assert_eq!(kernel.next().await, Heard::Said(told));
        assert_eq!(kernel.next().await, Heard::Closed(Some(1000)));
        assert_eq!(kernel.next().await, Heard::Closed(None));
    }
}

#[tokio::test]
async fn no_other_page_opens_a_socket_with_the_homes_cookie() {
    let house = House::new();
    let cookie = house.alice().await;
    let with = || Kernel::asks().header("cookie", &cookie);
    for ask in [
        with(),
        with().header("origin", "http://evil.example"),
        with().header("origin", "null"),
        Kernel::asks().header("origin", "http://evil.example"),
        Kernel::asks()
            .header("origin", "http://evil.example")
            .header("authorization", "Bearer sk-1"),
    ] {
        let refused = Kernel::opens(&house, Ingress::Loopback, ask).await;
        let refused = refused.map(drop).unwrap_err();
        assert_eq!(refused.status, 403);
        assert_eq!(refused.why().1, "another_origin");
    }
}

#[tokio::test]
async fn what_is_no_frame_closes_the_socket() {
    let house = House::new();
    let cookie = house.alice().await;
    // Before a hello nothing else is heard.
    for first in [
        cards(1),
        json!({ "t": "hello", "v": 2 }),
        json!({ "t": "hello" }),
    ] {
        let ask = Kernel::asks().header("origin", ORIGIN);
        let ask = ask.header("cookie", &cookie);
        let mut kernel = Kernel::opens(&house, Ingress::Loopback, ask).await.unwrap();
        kernel.says(&first).await;
        assert_eq!(kernel.next().await, Heard::Closed(Some(1002)), "{first}");
    }
    for wrong in [
        json!({ "t": "hello", "v": 1 }),
        json!({ "t": "settle", "card": "x" }),
        json!({ "t": "call", "id": 1, "op": "message.send", "args": {}, "frame": "x" }),
        json!([]),
    ] {
        let mut kernel = Kernel::ready(&house, &cookie).await;
        kernel.says(&wrong).await;
        assert_eq!(kernel.next().await, Heard::Closed(Some(1002)), "{wrong}");
    }
    // Its numbers are its own to give, once each.
    let mut kernel = Kernel::ready(&house, &cookie).await;
    kernel.says(&cards(1)).await;
    kernel.says(&cards(1)).await;
    assert_eq!(kernel.next().await, Heard::Closed(Some(1002)));
    let mut kernel = Kernel::ready(&house, &cookie).await;
    kernel.writes(0x81, &vec![b' '; 256 * 1024 + 1]).await;
    assert_eq!(kernel.next().await, Heard::Closed(Some(1009)));
}

#[tokio::test]
async fn a_call_is_answered_by_its_number_and_once_under_its_key() {
    let house = House::new();
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    let sent = kernel
        .calls(1, "message.send", json!({ "body": "Hi" }))
        .await;
    assert_eq!(sent["ok"]["sent"]["seq"], 1);
    let gone = kernel.calls(2, "message.gone", json!({})).await;
    assert_eq!(gone["refusal"]["class"], "not_found");
    let nameless = kernel.calls(3, "nothing", json!({})).await;
    assert_eq!(nameless["refusal"]["reason"], "not_offered_here");

    // The answer was lost with the socket: asked again, it is the same.
    let keyed = json!({
        "t": "call", "id": 4, "op": "message.send", "args": { "body": "Ho" }, "idem": "k1",
    });
    kernel.says(&keyed).await;
    kernel.hears().await;
    drop(kernel);
    let mut kernel = Kernel::ready(&house, &cookie).await;
    kernel.says(&keyed).await;
    assert!(kernel.hears().await["ok"]["sent"].is_object());
    assert_eq!(*house.thread.sent.lock().unwrap(), ["Hi", "Ho"]);

    // What needs its person's signature names the card that asks for it.
    let chat = json!({ "label": "WeChat" });
    let asked = kernel.calls(5, "channel.create", chat).await;
    assert_eq!(asked["refusal"]["class"], "confirmation_required");
    assert!(asked["refusal"]["card"].is_string());
}

#[tokio::test]
async fn a_stream_says_no_more_than_its_reader_gave_it_room_for() {
    let house = House::new();
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    for n in 1..=10 {
        house.thread.aqua_says(&n.to_string());
    }
    kernel.says(&reads(1, 0)).await;
    kernel.hears_nothing().await;
    let mut seen = 0;
    for room in [1, 3, 2] {
        let credit = json!({ "t": "credit", "id": 1, "n": room });
        kernel.says(&credit).await;
        for _ in 0..room {
            seen += 1;
            let ev = kernel.hears().await;
            assert_eq!((&ev["t"], &ev["id"]), (&json!("ev"), &json!(1)));
            assert_eq!(
                (ev["seq"].as_u64(), body(&ev)),
                (Some(seen), &*seen.to_string())
            );
        }
        kernel.hears_nothing().await;
    }
    // Room for a stream that is not read any more is nothing.
    kernel.says(&json!({ "t": "unsub", "id": 1 })).await;
    kernel
        .says(&json!({ "t": "credit", "id": 1, "n": 9 }))
        .await;
    kernel.hears_nothing().await;

    // From a place on, which it may give as a number or as its digits.
    for (id, cursor) in [(2, json!(8)), (3, json!("8"))] {
        let mut sub = reads(id, 64);
        sub["cursor"] = cursor;
        kernel.says(&sub).await;
        for seq in [9, 10] {
            let ev = kernel.hears().await;
            assert_eq!((&ev["id"], &ev["seq"]), (&json!(id), &json!(seq)));
        }
        kernel.says(&json!({ "t": "unsub", "id": id })).await;
    }
    // Its number is free again.
    kernel.says(&reads(1, 1)).await;
    assert_eq!(kernel.hears().await["seq"], 1);
}

#[tokio::test]
async fn cards_need_no_room_and_a_stream_nobody_may_read_ends() {
    let house = House::new();
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    kernel.says(&cards(1)).await;
    // More of them than there is any credit for.
    for n in 0..5 {
        let chat = json!({ "label": format!("Chat {n}") });
        house.calls(&cookie, "channel.create", &chat).await;
        let ev = kernel.hears().await;
        assert_eq!((&ev["t"], &ev["id"]), (&json!("ev"), &json!(1)));
        assert_eq!(ev["data"]["state"], "open");
    }
    for (id, stream) in [(2, "system.nothing"), (3, "no stream")] {
        let sub = json!({ "t": "sub", "id": id, "stream": stream, "args": {}, "credit": 1 });
        kernel.says(&sub).await;
        let end = json!({ "t": "end", "id": id, "reason": "refused" });
        assert_eq!(kernel.hears().await, end);
    }
    let elsewhere = json!({
        "t": "sub", "id": 4, "stream": "thread.events", "args": { "thread": 1 }, "credit": 1,
    });
    kernel.says(&elsewhere).await;
    assert_eq!(kernel.hears().await["reason"], "refused");
}

#[tokio::test]
async fn a_socket_reads_so_many_streams_and_a_session_has_so_many_sockets() {
    let house = House::new();
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    for id in 0..=64 {
        kernel.says(&reads(id, 0)).await;
    }
    let end = json!({ "t": "end", "id": 64, "reason": "too_many" });
    assert_eq!(kernel.hears().await, end);
    let mut kernels = vec![kernel];
    for _ in 1..8 {
        kernels.push(Kernel::ready(&house, &cookie).await);
    }
    let one_more = async || {
        let ask = Kernel::asks().header("origin", ORIGIN);
        let ask = ask.header("cookie", &cookie);
        let mut kernel = Kernel::opens(&house, Ingress::Loopback, ask).await.unwrap();
        kernel.says(&json!({ "t": "hello", "v": 1 })).await;
        kernel.next().await
    };
    assert_eq!(one_more().await, Heard::Closed(Some(1013)));
    // One that is gone leaves its place.
    drop(kernels.pop());
    let let_in = async {
        while matches!(one_more().await, Heard::Closed(_)) {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    };
    tokio::time::timeout(WITHIN, let_in).await.unwrap();
}

/// A kernel over a poor line gave room for all of it: it is sent every item,
/// however slowly it takes them, and the home holds no more than its bound.
#[tokio::test(start_paused = true)]
async fn a_kernel_that_reads_slowly_is_sent_all_it_gave_room_for() {
    let house = House::new();
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    kernel.says(&reads(1, 1_024)).await;
    // More than waits for anybody.
    let long = "x".repeat(60_000);
    for _ in 0..200 {
        house.thread.aqua_says(&long);
    }
    for seq in 1..=200 {
        assert_eq!(kernel.hears().await["seq"], seq);
        tokio::time::sleep(Duration::from_secs(5)).await;
    }
    // One that takes nothing at all is let go of.
    for _ in 0..200 {
        house.thread.aqua_says(&long);
    }
    let open = house.emissary.open_connections();
    tokio::time::sleep(Duration::from_secs(19)).await;
    assert_eq!(*open.borrow(), 1);
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert_eq!(*open.borrow(), 0);
}

/// A stream that does not open is said to be over whatever room there is for
/// it. Whoever asks for one after another and reads none of it is let go, by
/// a session or by the token of one chat.
#[tokio::test(start_paused = true)]
async fn whoever_asks_for_what_does_not_open_and_reads_nothing_is_let_go() {
    let house = House::new();
    let cookie = house.alice().await;
    let (_, token) = house.chat(&cookie).await;
    let (carrier, first) = Kernel::carries(&house, &token).await;
    assert!(matches!(first, Heard::Said(ready) if ready["t"] == "ready"));
    let nothing = json!({ "t": "sub", "id": 1, "stream": "no stream", "args": {} });
    for mut kernel in [Kernel::ready(&house, &cookie).await, carrier] {
        kernel.says_over_and_over(&nothing, 150_000).await;
        let mut said = 0;
        let closed = loop {
            match kernel.next().await {
                Heard::Said(end) if end["t"] == "end" => said += 1,
                Heard::Said(said) => panic!("{said}"),
                Heard::Closed(code) => break code,
            }
        };
        assert_eq!(closed, Some(1013));
        // No more than its connection held.
        assert!(said < 2_000, "{said}");
    }
}

#[tokio::test]
async fn a_session_that_ends_is_said_so_at_once_and_nothing_after() {
    type Ends = for<'h> fn(&'h House, &'h str) -> prima::task::BoxFuture<'h, ()>;
    let signs_out: Ends = |house, cookie| {
        Box::pin(async move {
            let token = cookie.split_once('=').unwrap().1.to_owned();
            let people = house.sanctum.people();
            people
                .sign_out(&prima::Secret::new(token), ORIGIN)
                .await
                .unwrap();
        })
    };
    let lets_go: Ends = |house, cookie| {
        Box::pin(async move {
            let decided = sanctum::testing::decided(&house.sanctum).await;
            assert!(!decided.is_empty());
            deny(&house.sanctum, house.person(cookie).await).await;
        })
    };
    for ends in [signs_out, lets_go] {
        let house = House::new();
        let cookie = house.alice().await;
        let mut kernel = Kernel::ready(&house, &cookie).await;
        kernel.says(&reads(1, 1)).await;
        house.thread.aqua_says("one");
        assert_eq!(kernel.hears().await["seq"], 1);
        // Nothing is said of what comes next: there is no room for it.
        house.thread.aqua_says("two");
        ends(&house, &cookie).await;
        house.thread.aqua_says("three");
        kernel
            .says(&json!({ "t": "credit", "id": 1, "n": 9 }))
            .await;
        // The stream ends with the right it was read by, and so does the
        // socket. Which of the two is said first is nobody's to know.
        let mut last = kernel.next().await;
        if let Heard::Said(said) = &last
            && said["t"] == "end"
        {
            assert_eq!(said["reason"], "revoked");
            last = kernel.next().await;
        }
        let told = json!({ "t": "revoke", "reason": "ended" });
        assert_eq!(last, Heard::Said(told));
        assert_eq!(kernel.next().await, Heard::Closed(Some(1000)));
        let ask = Kernel::asks().header("origin", ORIGIN);
        let ask = ask.header("cookie", &cookie);
        let mut kernel = Kernel::opens(&house, Ingress::Loopback, ask).await.unwrap();
        kernel.says(&json!({ "t": "hello", "v": 1 })).await;
        assert_eq!(kernel.hears().await["reason"], "no_session");
    }
}

/// A kernel that reads nothing any more of a stream it was sent more of than
/// its connection holds, 64 KiB: the home is writing one of its items, and has
/// others that wait.
async fn stops_reading(house: &House, cookie: &str) -> Kernel {
    let mut kernel = Kernel::ready(house, cookie).await;
    kernel.says(&reads(1, 64)).await;
    for _ in 0..8 {
        house.thread.aqua_says(&"x".repeat(60_000));
    }
    assert_eq!(kernel.hears().await["seq"], 1);
    tokio::time::sleep(Duration::from_millis(100)).await;
    kernel
}

/// What a kernel was slow to take is not there for it later. An item was read
/// by a seat, and is theirs for as long as that is, whether or not they still
/// read its stream and whether or not there is more of it. Once the seat is
/// over they have one second for what is on its way, and the socket goes with
/// what they did not take.
#[tokio::test(start_paused = true)]
async fn an_item_is_let_go_of_a_second_after_the_seat_it_was_read_by() {
    for what in ["it is read", "it is let go", "there is no more"] {
        let house = House::new();
        let cookie = house.alice().await;
        let mut kernel = stops_reading(&house, &cookie).await;
        match what {
            "it is let go" => kernel.says(&json!({ "t": "unsub", "id": 1 })).await,
            "there is no more" => {
                house.thread.forgets(100);
                house.thread.aqua_says("wakes whoever reads");
            }
            _ => {}
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
        let open = house.emissary.open_connections();
        assert_eq!(*open.borrow(), 1, "{what}");
        house.thread.revokes();
        tokio::time::sleep(Duration::from_millis(990)).await;
        assert_eq!(*open.borrow(), 1, "{what}");
        tokio::time::sleep(Duration::from_millis(20)).await;
        assert_eq!(*open.borrow(), 0, "{what}");
        let left = kernel.ends_within(Duration::from_secs(1)).await;
        assert!(left <= 64 * 1024, "{what}: {left}");
    }
    // One that reads what it is sent has its socket still.
    let house = House::new();
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    kernel.says(&reads(1, 64)).await;
    house.thread.aqua_says("one");
    assert_eq!(kernel.hears().await["seq"], 1);
    house.thread.revokes();
    let end = json!({ "t": "end", "id": 1, "reason": "revoked" });
    assert_eq!(kernel.hears().await, end);
    tokio::time::sleep(Duration::from_secs(4)).await;
    let gone = kernel.calls(2, "message.gone", json!({})).await;
    assert_eq!(gone["refusal"]["class"], "not_found");
}

/// The same of all a socket has, once its session or the right of its chat is
/// over: the second is for what is on its way, for the answer to a sign-out
/// that ended it, for being told and for the closing, all together.
#[tokio::test]
async fn a_socket_is_gone_a_second_after_what_it_is_had_by() {
    for how in ["let in no more", "signed out here", "signed out elsewhere"] {
        let house = House::new();
        let cookie = house.alice().await;
        let mut kernel = stops_reading(&house, &cookie).await;
        let mut open = house.emissary.open_connections();
        let ends = house.ends(&cookie).await;
        let began = Instant::now();
        match how {
            "let in no more" => deny(&house.sanctum, house.person(&cookie).await).await,
            "signed out here" => {
                let call = json!({
                    "t": "call", "id": 9, "op": "session.end", "args": ends, "idem": "k",
                });
                kernel.says(&call).await;
            }
            _ => house.is_signed_out(&cookie).await,
        }
        let gone = open.wait_for(|open| *open == 0);
        let gone = tokio::time::timeout(Duration::from_secs(10), gone).await;
        assert!(gone.is_ok(), "{how}");
        let took = began.elapsed().as_millis();
        assert!((900..3_000).contains(&took), "{how}: {took} ms");
    }
}

/// What waited when a session ended is written to nobody, though its reader
/// takes all there is within the second that is left: what was on its way by
/// then, the answer to whoever ended it by this socket, and that it is over.
#[tokio::test]
async fn nothing_that_waited_is_said_once_a_session_is_over() {
    for signs_out_here in [true, false] {
        let house = House::new();
        let cookie = house.alice().await;
        let mut kernel = stops_reading(&house, &cookie).await;
        let ends = house.ends(&cookie).await;
        let stops = json!({
            "t": "call", "id": 7, "op": "thread.stop", "args": { "thread": THREAD }, "idem": "a",
        });
        kernel.says(&stops).await;
        tokio::time::sleep(Duration::from_millis(100)).await;
        if signs_out_here {
            let call = json!({
                "t": "call", "id": 9, "op": "session.end", "args": ends, "idem": "k",
            });
            kernel.says(&call).await;
            tokio::time::sleep(Duration::from_millis(100)).await;
        } else {
            house.is_signed_out(&cookie).await;
        }
        let mut said = Vec::new();
        loop {
            match kernel.next().await {
                Heard::Said(frame) => said.push(frame),
                Heard::Closed(code) => {
                    assert_eq!(code, Some(1000));
                    break;
                }
            }
        }
        // The stream's own items were on their way before.
        said.retain(|frame| frame["t"] != "ev");
        let told = json!({ "t": "revoke", "reason": "ended" });
        assert_eq!(said.pop(), Some(told));
        let answered: Vec<_> = said.iter().map(|frame| &frame["id"]).collect();
        let wanted = if signs_out_here { vec![9] } else { Vec::new() };
        assert_eq!(answered, wanted, "{said:?}");
    }
}

/// Many streams at once find no more room than one: whatever is written out
/// for them is within the one bound, and each item is said once.
#[tokio::test(start_paused = true)]
async fn many_streams_wait_within_the_same_bound() {
    let house = House::new();
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    for id in 1..=64 {
        kernel.says(&reads(id, 1_024)).await;
    }
    let long = "x".repeat(60_000);
    for _ in 0..4 {
        house.thread.aqua_says(&long);
    }
    tokio::time::sleep(Duration::from_secs(5)).await;
    let mut said = std::collections::BTreeSet::new();
    for _ in 0..64 * 4 {
        let frame = kernel.hears().await;
        assert!(
            said.insert((frame["id"].as_u64(), frame["seq"].as_u64())),
            "{}",
            frame["id"]
        );
    }
}

/// A place is its connection's, and is given back with it: whoever closes one
/// end while the home still writes to the other has it still.
#[tokio::test(start_paused = true)]
async fn a_socket_has_its_place_until_its_connection_is_gone() {
    let house = House::new();
    let cookie = house.alice().await;
    let mut kernel = stops_reading(&house, &cookie).await;
    let holders = async || {
        let counts = crate::support::Ask::get("/api/health/metrics");
        house.asks(Ingress::Loopback, counts).await.json()["holders"].clone()
    };
    // It says that it closes, and reads nothing of what is on its way.
    kernel.writes(0x88, &1000_u16.to_be_bytes()).await;
    tokio::time::sleep(Duration::from_secs(10)).await;
    assert_eq!(
        (holders().await, *house.emissary.open_connections().borrow()),
        (json!(1), 1)
    );
    tokio::time::sleep(Duration::from_secs(11)).await;
    assert_eq!(
        (holders().await, *house.emissary.open_connections().borrow()),
        (json!(0), 0)
    );
}

/// Of a home that takes few connections of one peer one session has no more
/// than half, sockets and calls together, and its sockets leave it a place to
/// read an asset by. Another finds the rest, and what ends that session is let
/// through.
#[tokio::test]
async fn a_session_leaves_room_for_another_of_a_home_that_takes_few() {
    let house = House::taking(8, FakeCustody::default(), Vec::new());
    let crowds = house.alice().await;
    let other = house.signs_in(&sanctum::testing::alice()).await;
    let stops = json!({ "thread": THREAD });
    let mut held = Vec::new();
    for _ in 0..3 {
        held.push(Kernel::ready(&house, &crowds).await);
    }
    let ask = Kernel::asks().header("origin", ORIGIN);
    let mut one_more = Kernel::opens(&house, Ingress::Loopback, ask.header("cookie", &crowds))
        .await
        .unwrap();
    one_more.says(&json!({ "t": "hello", "v": 1 })).await;
    assert_eq!(one_more.next().await, Heard::Closed(Some(1013)));
    let asset = house.calls(&crowds, "canvas.asset", &of_asset()).await;
    assert_eq!((asset.status, asset.json()), (200, piece()));
    // One call that waits for its body has that place.
    let says = json!({ "body": "Hi" });
    let waits = Ask::post("/api/v2/call/message.send", &says)
        .header("origin", ORIGIN)
        .header("idempotency-key", "k")
        .header("cookie", &crowds);
    let mut waiting = house.connects(Ingress::Loopback);
    let head = format!("{}\r\n", waits.head());
    waiting.write_all(head.as_bytes()).await.unwrap();
    let until = tokio::time::Instant::now() + WITHIN;
    while house.calls(&crowds, "message.send", &says).await.status == 200 {
        assert!(
            tokio::time::Instant::now() < until,
            "there is always a place more"
        );
        tokio::time::sleep(Duration::from_millis(2)).await;
    }
    let refused = house.calls(&crowds, "message.send", &says).await;
    assert_eq!(
        (refused.status, refused.why().1.as_str()),
        (429, "too_many_at_once")
    );

    let mut mine = Kernel::ready(&house, &other).await;
    let stopped = mine.calls(1, "thread.stop", stops.clone()).await;
    assert_eq!(stopped["ok"], json!({ "idle": {} }));
    let ends = house.ends(&crowds).await;
    let ended = house.calls(&crowds, "session.end", &ends).await;
    assert_eq!(ended.status, 200, "{ended:?}");
    for mut kernel in held {
        let told = json!({ "t": "revoke", "reason": "ended" });
        assert_eq!(kernel.hears().await, told);
    }
}

#[tokio::test(start_paused = true)]
async fn a_quiet_socket_and_its_streams_end_at_the_sessions_own_time() {
    let house = House::new();
    let cookie = house.alice().await;
    // The home's clock is the test's. It is set to just before the end.
    let mut kernel = Kernel::ready(&house, &cookie).await;
    drop(kernel);
    house.clock.advance_ms(14 * 24 * 60 * 60 * 1_000 - 2_000);
    kernel = Kernel::ready(&house, &cookie).await;
    kernel.says(&reads(1, 9)).await;
    let clock = house.clock.clone();
    tokio::spawn(async move {
        for _ in 0..30 {
            tokio::time::sleep(Duration::from_millis(100)).await;
            clock.advance_ms(100);
        }
    });
    let mut said = Vec::new();
    loop {
        match kernel.next().await {
            Heard::Said(frame) if frame["t"] == "ping" => {}
            Heard::Said(frame) => said.push(frame),
            Heard::Closed(code) => {
                assert_eq!(code, Some(1000));
                break;
            }
        }
    }
    assert_eq!(
        said.pop().unwrap(),
        json!({ "t": "revoke", "reason": "expired" })
    );
    for end in said {
        assert_eq!(end, json!({ "t": "end", "id": 1, "reason": "revoked" }));
    }
}

/// A session on a computer that isn't its person's goes on by what its page says over
/// its socket, and ends ten minutes after the last of that.
#[tokio::test]
async fn a_borrowed_computers_session_goes_on_while_its_page_is_there() {
    let house = House::new();
    let alices = house.alice().await;
    let code = house.invites(&alices).await;
    let minutes = |many: u64| house.clock.advance_ms(many * 60_000);
    let stops = json!({ "thread": THREAD });
    for (door, account, brings) in [
        ("/auth/sign-in", alice(), json!({})),
        ("/auth/invite", bob(), json!({ "code": code })),
    ] {
        let asked = house.page(Ask::post(door, &json!({ "borrowed": true })));
        let asked = asked.await.json()["request"].as_str().unwrap().to_owned();
        let mut signed = brings;
        signed["signed"] = account.passkey_signs(&asked).into();
        // That is said as what to sign is asked for, and not after.
        let mut late = signed.clone();
        late["borrowed"] = true.into();
        let late = house.page(Ask::post(door, &late)).await;
        assert_eq!(late.why().1, "body_unreadable");
        let answer = house.page(Ask::post(door, &signed)).await;
        let (cookie, rest) = answer
            .header("set-cookie")
            .and_then(|it| it.split_once(';'))
            .unwrap();
        assert!(!rest.contains("Max-Age"), "the browser drops it: {rest}");
        let cookie = cookie.to_owned();

        let mut kernel = Kernel::ready(&house, &cookie).await;
        for n in 1..=4 {
            minutes(8);
            let said = kernel.calls(n, "thread.stop", stops.clone()).await;
            assert_eq!(said["ok"], json!({ "idle": {} }));
        }
        drop(kernel);
        minutes(9);
        let there = house.calls(&cookie, "thread.stop", &stops).await;
        assert_eq!(there.status, 200);
        // What is asked at a door without a page is no page that is open.
        minutes(1);
        let gone = house.calls(&cookie, "thread.stop", &stops).await;
        assert_eq!(gone.status, 401);
    }
}

#[tokio::test(start_paused = true)]
async fn a_quiet_kernel_is_asked_whether_it_is_there_and_let_go_when_it_is_not() {
    let house = House::new();
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    let began = tokio::time::Instant::now();
    let after = |seconds| Duration::from_secs(seconds);
    // For as long as it answers it stays.
    for n in 1..=5 {
        assert_eq!(kernel.next().await, Heard::Said(json!({ "t": "ping" })));
        assert_eq!(began.elapsed().as_secs(), 5 * n);
        kernel.says(&json!({ "t": "pong" })).await;
    }
    for n in 6..=8 {
        assert_eq!(kernel.next().await, Heard::Said(json!({ "t": "ping" })));
        assert_eq!(began.elapsed().as_secs(), 5 * n);
    }
    assert_eq!(kernel.next().await, Heard::Closed(None));
    assert!(began.elapsed() >= after(45) && began.elapsed() < after(46));
}

#[tokio::test]
async fn a_home_that_closes_takes_nothing_new_and_lets_its_kernels_come_back() {
    let house = House::new();
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    kernel.says(&reads(1, 9)).await;
    house.thread.aqua_says("one");
    assert_eq!(kernel.hears().await["seq"], 1);
    let began = Instant::now();
    house.emissary.drain(began + WITHIN).await;
    assert!(began.elapsed() < WITHIN / 2, "nothing was waited out");
    // Closed and not told that anything is over: it reads on from where it
    // was once the home is open again.
    assert_eq!(kernel.next().await, Heard::Closed(Some(1001)));
    let mut late = house.connects(Ingress::Loopback);
    let mut nothing = Vec::new();
    let read = tokio::io::AsyncReadExt::read_to_end(&mut late, &mut nothing);
    tokio::time::timeout(WITHIN, read).await.unwrap().unwrap();
    assert!(nothing.is_empty());
}

#[tokio::test(start_paused = true)]
async fn a_kernel_that_takes_nothing_as_it_signs_out_keeps_nothing_of_the_home_going() {
    let house = House::new();
    let cookie = house.alice().await;
    let ends = house.ends(&cookie).await;
    let at_rest = house.working();
    let mut kernel = Kernel::ready(&house, &cookie).await;
    // More is said to it than its connection holds, and it reads none.
    kernel.says(&reads(1, 64)).await;
    for _ in 0..8 {
        house.thread.aqua_says(&"x".repeat(60_000));
    }
    tokio::time::sleep(Duration::from_secs(1)).await;
    // It ends its session by a call it never hears the answer to: the
    // home's writer waits for it to take what was said before.
    let ends = json!({ "t": "call", "id": 9, "op": "session.end", "args": ends, "idem": "k" });
    kernel.says(&ends).await;
    // The home gives its socket up, and nothing that waited for it to take
    // something goes on waiting.
    let done = async {
        while house.working() > at_rest {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    };
    let done = tokio::time::timeout(Duration::from_secs(600), done).await;
    assert!(done.is_ok(), "{} of {at_rest} go on", house.working());
    drop(kernel);
}
