// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What one client that has proven nothing may hold of a home at once, by
//! whichever way it holds it, and one session as well, and who finds the home
//! as it was meanwhile.
//! Everyone here comes by the one proxy, whose connections are all its own.

use std::time::Duration;

use prima::Ingress;
use sanctum::testing::{Account, FakeCustody, alice};
use serde_json::json;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _, DuplexStream};
use tokio::time::{Instant, sleep, timeout};

use crate::support::{Ask, House, Kernel, Reply, THREAD, WITHIN, peer};

const PROXY: Ingress = Ingress::HomeSocket;
const ORIGIN: &str = "https://home.example";
/// The most one client holds before it has proven anything, of a listener
/// that takes 512 connections of one peer.
const MOST: usize = 32;
/// A file of the application that is longer than a connection holds of it.
const STAGE: &str = "/_app/d5f8d387d67793f9/stage.js";

const CROWDS: &str = "203.0.113.9";
const ELSEWHERE: &str = "203.0.113.10";

/// `ask` as the proxy passes it on for whoever is at `client`.
fn from(client: &str, ask: Ask) -> Ask {
    ask.host("home.example")
        .header("x-forwarded-proto", "https")
        .header("x-forwarded-for", client)
}

fn sync() -> Ask {
    Kernel::asks().header("origin", ORIGIN)
}

fn device() -> Ask {
    Kernel::asks_at("/device/websocket")
}

fn asks_to_sign_in() -> Ask {
    Ask::post("/auth/sign-in", &json!({})).header("origin", ORIGIN)
}

fn stops() -> Ask {
    Ask::post("/api/v2/call/thread.stop", &json!({ "thread": THREAD })).header("origin", ORIGIN)
}

/// A call that takes nothing away.
fn says() -> Ask {
    Ask::post("/api/v2/call/message.send", &json!({ "body": "Hi" }))
        .header("origin", ORIGIN)
        .header("idempotency-key", "k")
}

/// That `reply` says to come again in a moment.
fn is_crowded(reply: &Reply) {
    assert_eq!(reply.status, 429, "{reply:?}");
    let why = ("rate_limited".to_owned(), "too_many_at_once".to_owned());
    assert_eq!(reply.why(), why);
    assert_eq!(reply.header("retry-after"), None);
}

impl House {
    /// Signs `account` in behind the proxy, from `client`.
    async fn signs_in_from(&self, client: &str, account: &Account) -> String {
        let asked = self.asks(PROXY, from(client, asks_to_sign_in())).await;
        let asked = asked.json()["request"].as_str().unwrap().to_owned();
        let signed = json!({ "signed": account.passkey_signs(&asked) });
        let signs = Ask::post("/auth/sign-in", &signed).header("origin", ORIGIN);
        let answer = self.asks(PROXY, from(client, signs)).await;
        let cookie = answer.header("set-cookie").unwrap();
        cookie.split(';').next().unwrap().to_owned()
    }

    async fn opens_from(&self, client: &str, ask: Ask) -> Result<Kernel, Reply> {
        Kernel::opens(self, PROXY, from(client, ask)).await
    }

    /// Sends `ask` from `client` without its body, or without reading what is
    /// answered.
    async fn begins(&self, client: &str, ask: Ask) -> DuplexStream {
        let mut connection = self.connects(PROXY);
        let head = format!("{}\r\n", from(client, ask).head());
        connection.write_all(head.as_bytes()).await.unwrap();
        connection
    }

    /// Waits until a socket is opened from `client`, once one of its places
    /// is free.
    async fn opens_again(&self, client: &str) -> Kernel {
        let until = Instant::now() + WITHIN;
        loop {
            match self.opens_from(client, device()).await {
                Ok(socket) => return socket,
                Err(refused) => is_crowded(&refused),
            }
            assert!(Instant::now() < until, "no place is free again");
            sleep(Duration::from_millis(2)).await;
        }
    }

    /// That whoever is where `CROWDS` is finds every way in taken but by what
    /// proves who they are, that nobody else does, and that a call by
    /// `cookie` is answered from anywhere. What a page begins with is there
    /// for everyone: a page that did not begin could not try again.
    async fn is_crowded_there_alone(&self, cookie: &str) {
        for ask in [sync(), sync().header("cookie", cookie), device()] {
            is_crowded(&self.opens_from(CROWDS, ask).await.err().unwrap());
        }
        for ask in [asks_to_sign_in(), stops(), Ask::get(STAGE)] {
            is_crowded(&self.asks(PROXY, from(CROWDS, ask)).await);
        }
        for path in ["/", "/invite", "/_k/404fabe7b6d099cf.js"] {
            let page = self.asks(PROXY, from(CROWDS, Ask::get(path))).await;
            assert_eq!(page.status, 200, "{path}: {page:?}");
        }
        for client in [CROWDS, ELSEWHERE] {
            let stops = stops().header("cookie", cookie);
            let stopped = self.asks(PROXY, from(client, stops)).await;
            assert_eq!(stopped.status, 200, "{client}: {stopped:?}");
        }
        for ask in [sync(), device()] {
            assert!(self.opens_from(ELSEWHERE, ask).await.is_ok());
        }
        for ask in [asks_to_sign_in(), Ask::get(STAGE)] {
            let answered = self.asks(PROXY, from(ELSEWHERE, ask)).await;
            assert_eq!(answered.status, 200, "{answered:?}");
        }
    }
}

/// A home that knows Alice, and her session behind the proxy.
async fn home() -> (House, String) {
    let house = House::new();
    house.alice().await;
    let cookie = house.signs_in_from(ELSEWHERE, &alice()).await;
    (house, cookie)
}

#[tokio::test]
async fn sockets_that_say_nothing_crowd_out_nobody_but_their_own_client() {
    let (house, cookie) = home().await;
    let mut held = Vec::new();
    for nth in 0..MOST {
        let ask = if nth % 2 == 0 { sync() } else { device() };
        held.push(house.opens_from(CROWDS, ask).await.unwrap());
    }
    house.is_crowded_there_alone(&cookie).await;
    // One that goes makes room for another.
    held.pop();
    held.push(house.opens_again(CROWDS).await);
}

#[tokio::test]
async fn a_socket_that_says_whose_it_is_leaves_its_place_to_another() {
    let (house, cookie) = home().await;
    let mut held = Vec::new();
    let mine = house
        .opens_from(CROWDS, sync().header("cookie", &cookie))
        .await;
    let mut mine = mine.unwrap();
    for _ in 1..MOST {
        held.push(house.opens_from(CROWDS, device()).await.unwrap());
    }
    let refused = house.opens_from(CROWDS, device()).await;
    is_crowded(&refused.err().unwrap());
    mine.says(&json!({ "t": "hello", "v": 1 })).await;
    assert_eq!(mine.hears().await["t"], "ready");
    held.push(house.opens_from(CROWDS, device()).await.unwrap());
    // It is as it was, whoever crowds there again.
    let stopped = mine.calls(1, "thread.stop", json!({ "thread": THREAD }));
    assert_eq!(stopped.await["ok"], json!({ "idle": {} }));
}

#[tokio::test]
async fn bodies_that_do_not_come_crowd_out_nobody_but_their_own_client() {
    let (house, cookie) = home().await;
    let mut held = Vec::new();
    for nth in 0..MOST {
        let ask = if nth % 2 == 0 {
            asks_to_sign_in()
        } else {
            stops()
        };
        held.push(house.begins(CROWDS, ask).await);
    }
    settles(&house).await;
    house.is_crowded_there_alone(&cookie).await;
    // One whose body comes is answered, and makes room for another.
    let mut first = held.remove(0);
    first.write_all(b"{}").await.unwrap();
    assert_eq!(Reply::next(&mut first).await.status, 200);
    house.opens_again(CROWDS).await;
}

#[tokio::test]
async fn answers_that_are_not_read_crowd_out_nobody_but_their_own_client() {
    let (house, cookie) = home().await;
    let mut held = Vec::new();
    for _ in 0..MOST {
        held.push(house.begins(CROWDS, Ask::get(STAGE)).await);
    }
    settles(&house).await;
    house.is_crowded_there_alone(&cookie).await;
    // One that is read to its end makes room, though its connection stays.
    let read = Reply::next(&mut held[0]).await;
    assert_eq!((read.status, read.body.len()), (200, 1024 * 1024));
    house.opens_again(CROWDS).await;
    let more = timeout(Duration::from_millis(20), held[0].read_u8());
    assert!(more.await.is_err(), "its connection is open");
}

/// Waits until whoever is at `CROWDS` finds no place more.
async fn settles(house: &House) {
    let until = Instant::now() + WITHIN;
    while house
        .asks(PROXY, from(CROWDS, asks_to_sign_in()))
        .await
        .status
        == 200
    {
        assert!(Instant::now() < until, "there is always a place more");
        sleep(Duration::from_millis(2)).await;
    }
}

/// Nobody at an address has to read what others there left lying: the home
/// gives up an answer of which nothing was taken for a minute. One that is
/// taken slowly goes on.
#[tokio::test(start_paused = true)]
async fn an_answer_nobody_takes_is_given_up_and_one_taken_slowly_is_not() {
    let (house, _) = home().await;
    let mut held = Vec::new();
    for _ in 0..MOST {
        held.push(house.begins(CROWDS, Ask::get(STAGE)).await);
    }
    settles(&house).await;
    let mut slow = held.pop().unwrap();
    let mut read = 0;
    let mut piece = vec![0; 4 * 1024];
    for _ in 0..4 {
        sleep(Duration::from_secs(40)).await;
        slow.read_exact(&mut piece).await.unwrap();
        read += piece.len();
    }
    // Every other one is over by now, though none of them has closed.
    let mut again = Vec::new();
    for _ in 1..MOST {
        again.push(house.opens_from(CROWDS, device()).await.unwrap());
    }
    is_crowded(&house.opens_from(CROWDS, device()).await.err().unwrap());
    let mut rest = vec![0; 1024 * 1024 - read];
    slow.read_exact(&mut rest).await.unwrap();
}

/// Of a request that is refused the rest is waited for, so that whoever
/// writes it can read why. Past a few of those the home waits for none.
#[tokio::test(start_paused = true)]
async fn what_is_left_of_a_refused_request_is_waited_for_by_so_many_alone() {
    let house = House::taking(8, FakeCustody::default(), Vec::new());
    let mut held = Vec::new();
    for client in [CROWDS, CROWDS, ELSEWHERE, ELSEWHERE] {
        held.push(house.opens_from(client, device()).await.unwrap());
    }
    // One more client finds none of what this home has for strangers.
    let another = "203.0.113.11";
    let ask = || house.begins(another, asks_to_sign_in());
    let (mut first, mut second) = (ask().await, ask().await);
    let began = Instant::now();
    is_crowded(&Reply::next(&mut second).await);
    assert_eq!(began.elapsed(), Duration::ZERO);
    is_crowded(&Reply::next(&mut first).await);
    assert_eq!(began.elapsed().as_secs(), 1);
}

/// Whoever was heard too often is told when they are heard again. It is another
/// thing than to find no place, for which nothing was heard.
#[tokio::test]
async fn who_asks_too_often_is_told_for_how_long() {
    let house = House::new();
    let often = loop {
        let asked = house.asks(PROXY, from(CROWDS, asks_to_sign_in())).await;
        if asked.status != 200 {
            break asked;
        }
    };
    let why = ("rate_limited".to_owned(), "rate_limited".to_owned());
    assert_eq!((often.status, often.why()), (429, why));
    let after: u64 = often.header("retry-after").unwrap().parse().unwrap();
    assert!((1..=60).contains(&after), "{after}");
}

#[tokio::test]
async fn a_client_is_its_whole_network_and_an_installation_is_itself() {
    let house = House::new();
    house.alice().await;
    let mut held = Vec::new();
    for nth in 0..MOST {
        let client = format!("2001:db8:1:2::{nth:x}");
        held.push(house.opens_from(&client, device()).await.unwrap());
    }
    let refused = house.opens_from("2001:db8:1:2:ffff::1", device()).await;
    is_crowded(&refused.err().unwrap());
    assert!(house.opens_from("2001:db8:1:3::1", device()).await.is_ok());

    // Nobody has set this one up: whoever has its link reaches it.
    let house = House::new();
    house.sanctum.mint_setup_token().await.unwrap();
    let opens = |by: u8| Kernel::opens(&house, Ingress::Tunnel, device().through(peer(by)));
    let mut held = Vec::new();
    for _ in 0..MOST {
        held.push(opens(1).await.unwrap());
    }
    is_crowded(&opens(1).await.err().unwrap());
    assert!(opens(2).await.is_ok());
}

#[tokio::test]
async fn a_session_waits_for_so_many_calls_and_every_other_calls_on() {
    let (house, crowds) = home().await;
    let other = house.signs_in_from(ELSEWHERE, &alice()).await;
    let calls = |cookie: &str| says().header("cookie", cookie);
    let mut held = Vec::new();
    for _ in 0..64 {
        held.push(house.begins(CROWDS, calls(&crowds)).await);
    }
    let until = Instant::now() + WITHIN;
    while house.asks(PROXY, from(CROWDS, calls(&crowds))).await.status == 200 {
        assert!(Instant::now() < until, "there is always a place more");
        sleep(Duration::from_millis(2)).await;
    }
    is_crowded(&house.asks(PROXY, from(ELSEWHERE, calls(&crowds))).await);
    // Another of the same person's is not kept from anything.
    let answered = house.asks(PROXY, from(CROWDS, calls(&other))).await;
    assert_eq!(answered.status, 200, "{answered:?}");
    // One whose body comes is answered, and makes room for another.
    let mut first = held.remove(0);
    let body = json!({ "body": "Hi" }).to_string();
    first.write_all(body.as_bytes()).await.unwrap();
    assert_eq!(Reply::next(&mut first).await.status, 200);
    let until = Instant::now() + WITHIN;
    while house.asks(PROXY, from(CROWDS, calls(&crowds))).await.status != 200 {
        assert!(Instant::now() < until, "no place is free again");
        sleep(Duration::from_millis(2)).await;
    }
}

/// Whoever has all the places they may ends their session all the same, and
/// whatever else only takes authority away goes through: by a few places
/// beside, which are counted as any other. Which call that is goes by what it
/// says, and not by its name.
#[tokio::test]
async fn what_only_takes_away_has_a_few_places_of_its_own() {
    const TAKES: usize = 8;
    let house = House::taking(TAKES, FakeCustody::default(), Vec::new());
    let local = house.alice().await;
    let crowds = house.signs_in_from(ELSEWHERE, &alice()).await;
    let other = house.signs_in_from(ELSEWHERE, &alice()).await;
    let (chat, _) = house.chat(&local).await;
    // Which session it is its socket says, which is gone before it crowds.
    let own = sync().header("cookie", &crowds);
    let mut socket = house.opens_from(ELSEWHERE, own).await.unwrap();
    socket.says(&json!({ "t": "hello", "v": 1 })).await;
    let ends = json!({ "session": socket.hears().await["session_id"] });
    drop(socket);
    let mut open = house.emissary.open_connections();
    let gone = open.wait_for(|open| *open == 0);
    timeout(WITHIN, gone).await.unwrap().unwrap();
    let calls = |cookie: &str, name: &str, args: &serde_json::Value| {
        let ask = Ask::post(&format!("/api/v2/call/{name}"), args);
        from(
            CROWDS,
            ask.header("origin", ORIGIN).header("cookie", cookie),
        )
    };
    let mut held = Vec::new();
    for _ in 0..TAKES / 2 {
        held.push(house.begins(CROWDS, says().header("cookie", &crowds)).await);
    }
    let until = Instant::now() + WITHIN;
    while house
        .asks(PROXY, from(CROWDS, says().header("cookie", &crowds)))
        .await
        .status
        == 200
    {
        assert!(Instant::now() < until, "there is always a place more");
        sleep(Duration::from_millis(2)).await;
    }
    // One of them pauses the chat, and the other has it go on.
    let pauses = json!({ "channel": chat, "paused": true });
    let goes_on = json!({ "channel": chat, "paused": false });
    let paused = house
        .asks(PROXY, calls(&crowds, "channel.update", &pauses))
        .await;
    assert_eq!(paused.status, 200, "{paused:?}");
    is_crowded(
        &house
            .asks(PROXY, calls(&crowds, "channel.update", &goes_on))
            .await,
    );

    // Those that say nothing have the two places there are beside, and no
    // more of the listener than that. They are free again once they were
    // waited for.
    let mut slow = Vec::new();
    for _ in 0..TAKES {
        slow.push(
            house
                .begins(CROWDS, calls(&crowds, "session.end", &ends))
                .await,
        );
    }
    let mut refused = 0;
    for mut one in slow {
        let reply = timeout(WITHIN, Reply::next(&mut one)).await.unwrap();
        match reply.why().1.as_str() {
            "too_many_at_once" => refused += 1,
            why => assert_eq!(why, "body_too_slow"),
        }
    }
    assert_eq!(refused, TAKES - 2);
    let answered = house
        .asks(PROXY, from(CROWDS, says().header("cookie", &other)))
        .await;
    assert_eq!(answered.status, 200, "{answered:?}");
    let ended = house
        .asks(PROXY, calls(&crowds, "session.end", &ends))
        .await;
    assert_eq!(ended.status, 200, "{ended:?}");
}
