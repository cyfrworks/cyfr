// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The doors beside sign-in, and what every route is held to: a home set up
//! by its token, an invitation brought to its own door, a session that is
//! signed out, what comes back from a provider, a webhook's delivery, and
//! what a home says of itself.

use std::collections::BTreeSet;

use ::emissary::routes::{Admission, Door, ROUTES, Route, Verb};
use prima::link::CONTROL_HOST;
use prima::testkit::{own_vectors, text};
use prima::{AdmissionEntry, Ingress, OriginRule};
use sanctum::testing::{Account, alice, carol};
use serde_json::{Value, json};

use crate::support::{Ask, House, KEPT_FOR, Kernel, LINK_SECRET, ORIGIN, Reply, THREAD};

const ELSEWHERE: &str = "http://evil.example";

fn refused(class: &str, reason: &str) -> (String, String) {
    (class.to_owned(), reason.to_owned())
}

impl House {
    /// What `account` signs at the door `door`, asked for from the home's
    /// own page.
    async fn signs_at(&self, door: &str, account: &Account) -> String {
        let asked = self.page(Ask::post(door, &json!({}))).await;
        assert_eq!(asked.status, 200, "{asked:?}");
        let asked = asked.json()["request"].as_str().unwrap().to_owned();
        account.passkey_signs(&asked)
    }

    /// The cookie a door's answer has its page keep, if it let anyone in.
    async fn comes_in(&self, door: &str, body: Value) -> Result<String, Reply> {
        let answer = self.page(Ask::post(door, &body)).await;
        if answer.status != 200 {
            return Err(answer);
        }
        assert_eq!(answer.json(), json!({}));
        let cookie = answer.header("set-cookie").unwrap();
        let (cookie, more) = cookie.split_once(';').unwrap();
        assert_eq!(
            more,
            format!(" HttpOnly; SameSite=Strict; Path=/{KEPT_FOR}")
        );
        Ok(cookie.to_owned())
    }

    /// Whether `cookie` is somebody's here.
    async fn is_in(&self, cookie: &str) -> bool {
        let args = json!({ "thread": THREAD });
        self.calls(cookie, "thread.stop", &args).await.status == 200
    }
}

#[tokio::test]
async fn a_home_is_set_up_at_its_own_door_by_its_token_once() {
    let house = House::new();
    let token = house.sanctum.mint_setup_token().await.unwrap();
    let token = token.expose_secret().clone();

    // Whoever signs in at a home that waits for its token is told so.
    let signed = house.signs_at("/auth/sign-in", &alice()).await;
    let plain = house
        .comes_in("/auth/sign-in", json!({ "signed": signed }))
        .await;
    let plain = plain.unwrap_err();
    assert_eq!(plain.status, 503);
    assert_eq!(plain.why(), refused("setup_required", "not_set_up"));

    // Each door takes what is its own, and nothing of another's.
    for (door, body) in [
        ("/auth/setup", json!({ "token": token })),
        ("/auth/setup", json!({ "signed": "x" })),
        ("/auth/setup", json!({ "signed": "x", "code": "y" })),
        (
            "/auth/setup",
            json!({ "signed": "x", "token": token, "code": "y" }),
        ),
        ("/auth/setup", json!({ "signed": "x", "token": null })),
        ("/auth/sign-in", json!({ "signed": "x", "token": token })),
        ("/auth/invite", json!({ "signed": "x", "token": token })),
        ("/auth/invite", json!({ "signed": "x" })),
    ] {
        let unread = house.comes_in(door, body.clone()).await.unwrap_err();
        assert_eq!(unread.status, 400, "{door} {body}");
        assert_eq!(unread.why(), refused("invalid_argument", "body_unreadable"));
    }
    let other = "0".repeat(64);
    let signed = house.signs_at("/auth/setup", &alice()).await;
    let closed = json!({ "signed": signed, "token": other });
    let closed = house.comes_in("/auth/setup", closed).await.unwrap_err();
    assert_eq!(closed.status, 403);
    assert_eq!(closed.why(), refused("forbidden", "setup_closed"));

    let signed = house.signs_at("/auth/setup", &alice()).await;
    let opened = json!({ "signed": signed, "token": token });
    let cookie = house.comes_in("/auth/setup", opened).await.unwrap();
    assert!(house.is_in(&cookie).await);
    // It was good once.
    let signed = house.signs_at("/auth/setup", &carol()).await;
    let again = json!({ "signed": signed, "token": token });
    let again = house.comes_in("/auth/setup", again).await.unwrap_err();
    assert_eq!(again.why(), refused("forbidden", "setup_closed"));
    // Nothing of a token is said back, whatever became of it.
    assert!(!again.text().contains(&token) && !closed.text().contains(&other));
}

#[tokio::test]
async fn an_invitation_is_brought_to_its_own_door() {
    let house = House::new();
    let admin = house.alice().await;
    let code = house.invites(&admin).await;
    // An account nobody let in comes in by no other door.
    let signed = house.signs_at("/auth/sign-in", &carol()).await;
    let plain = house
        .comes_in("/auth/sign-in", json!({ "signed": signed }))
        .await;
    assert_eq!(
        plain.unwrap_err().why(),
        refused("forbidden", "not_admitted")
    );

    let signed = house.signs_at("/auth/invite", &carol()).await;
    let invited = json!({ "signed": signed, "code": code });
    let cookie = house.comes_in("/auth/invite", invited.clone()).await;
    let cookie = cookie.unwrap();
    assert!(house.is_in(&cookie).await);
    assert_ne!(house.person(&cookie).await, house.person(&admin).await);
    // Its code is used up.
    let again = house.comes_in("/auth/invite", invited).await.unwrap_err();
    assert_eq!(again.status, 401);
}

#[tokio::test]
async fn whoever_signs_out_keeps_the_sessions_cookie_no_more() {
    let house = House::new();
    let cookie = house.alice().await;
    let mut kernel = Kernel::ready(&house, &cookie).await;
    // It ends none but its own: of another it is told so, and keeps its cookie.
    let other = house.signs_in(&alice()).await;
    let ends_other = house.ends(&other).await;
    let refused = house.calls(&cookie, "session.end", &ends_other).await;
    assert_eq!((refused.status, refused.header("set-cookie")), (409, None));
    assert_eq!(refused.why().1.as_str(), "not_this_session");
    assert!(house.is_in(&cookie).await && house.is_in(&other).await);
    let ends = house.ends(&cookie).await;
    let ended = house.calls(&cookie, "session.end", &ends).await;
    assert_eq!((ended.status, ended.json()), (200, json!({ "ended": {} })));
    assert_eq!(
        ended.header("set-cookie"),
        Some("cyfr_session=; Max-Age=0; HttpOnly; SameSite=Strict; Path=/")
    );
    // The session is over wherever it was open.
    assert_eq!(
        kernel.hears().await,
        json!({ "t": "revoke", "reason": "ended" })
    );
    assert!(!house.is_in(&cookie).await);
    // Nothing else a call answers takes the cookie away.
    let cookie = house.signs_in(&alice()).await;
    let of_thread = json!({ "thread": THREAD });
    let stopped = house.calls(&cookie, "thread.stop", &of_thread).await;
    assert_eq!(stopped.header("set-cookie"), None);

    // At an address with TLS it is the cookie of that address.
    let secure = "https://home.example";
    let hosted = |ask: Ask| {
        let ask = ask.host("home.example").header("origin", secure);
        house.asks(
            Ingress::HomeSocket,
            ask.header("x-forwarded-proto", "https"),
        )
    };
    let asked = hosted(Ask::post("/auth/sign-in", &json!({}))).await;
    let asked = asked.json()["request"].as_str().unwrap().to_owned();
    let signed = alice().passkey_signs(&asked);
    let opened = hosted(Ask::post("/auth/sign-in", &json!({ "signed": signed }))).await;
    let kept = opened.header("set-cookie").unwrap().to_owned();
    assert!(kept.starts_with("__Host-cyfr_session=") && kept.contains("; Secure; "));
    let cookie = kept.split(';').next().unwrap();
    let token = prima::Secret::new(cookie.split_once('=').unwrap().1.to_owned());
    let people = house.sanctum.people();
    let here = people.session(&token, secure, Ingress::HomeSocket).await;
    let ends = json!({ "session": here.unwrap().session().unwrap().id() });
    let ended = Ask::post("/api/v2/call/session.end", &ends).header("cookie", cookie);
    assert_eq!(
        hosted(ended).await.header("set-cookie"),
        Some("__Host-cyfr_session=; Max-Age=0; HttpOnly; SameSite=Strict; Path=/; Secure")
    );
}

/// A path of `route`, with something where each of its names stands.
fn path_of(route: &Route) -> String {
    let named = [
        ("<hash>", "0123456789abcdef"),
        ("<name>", "thread.stop"),
        ("<slug>", "a-hook"),
        ("<platform>", "telegram"),
        ("<channel_id>", "std_01a09fee-045b-770b-b745-a62792bb8798"),
        ("*", "index.html"),
    ];
    let filled = |path: String, (name, with): (&str, &str)| path.replace(name, with);
    named.into_iter().fold(route.path.to_owned(), filled)
}

/// A request for `route` as whoever its entry is for would make it.
fn asks(route: &Route) -> Ask {
    let path = path_of(route);
    let ask = match route.verb {
        Verb::Get => Ask::get(&path),
        Verb::Post => Ask::post(&path, &json!({})),
    };
    let socket = ["/sync", "/device/websocket", "/link/control"].contains(&route.path);
    if !socket {
        return ask;
    }
    let ask = Kernel::asks_at(&path);
    if route.path == "/link/control" {
        return ask
            .host(CONTROL_HOST)
            .header("x-cyfr-link-secret", LINK_SECRET)
            .header("sec-websocket-protocol", "cyfr-link-control/v1");
    }
    ask
}

fn another_origin(reply: &Reply) -> bool {
    reply.status == 403 && reply.why() == refused("forbidden", "another_origin")
}

/// Every route there is, held to what its entry says of where a request was
/// made from: a browser is given a credential at the home's own page alone,
/// what attaches its own says no page or that one, and what reads none is
/// answered alike wherever it was asked from.
#[tokio::test]
async fn each_route_is_held_to_where_its_request_says_it_was_made() {
    let house = House::new();
    let mut held = BTreeSet::new();
    for route in &ROUTES {
        let by = route.listener().unwrap_or(Ingress::Loopback);
        let own = if by == Ingress::Tunnel {
            format!("http://{CONTROL_HOST}")
        } else {
            ORIGIN.to_owned()
        };
        let asked = async |origin: Option<&str>| {
            let ask = asks(route);
            let ask = origin.map_or(ask.clone(), |origin| ask.header("origin", origin));
            if ["/sync", "/device/websocket", "/link/control"].contains(&route.path) {
                return match Kernel::opens(&house, by, ask).await {
                    Ok(_) => Reply::read(b"HTTP/1.1 101 Switching\r\n\r\n"),
                    Err(reply) => reply,
                };
            }
            house.asks(by, ask).await
        };
        let (none, ours, other) = (
            asked(None).await,
            asked(Some(&own)).await,
            asked(Some(ELSEWHERE)).await,
        );
        let rule = match route.admission {
            Admission::Entry(entry) => entry.origin(),
            // A door goes by what is presented. Nothing is, here.
            Admission::Door(Door::Call | Door::Sync) => Some(OriginRule::Machine),
        };
        let said = match (rule, route.verb) {
            (Some(OriginRule::Browser), Verb::Post) => {
                assert!(another_origin(&none), "{}", route.path);
                assert!(another_origin(&other), "{}", route.path);
                assert!(!another_origin(&ours), "{}", route.path);
                "the home's own page"
            }
            (Some(OriginRule::Machine), _) => {
                assert!(!another_origin(&none), "{}", route.path);
                assert!(another_origin(&other), "{}", route.path);
                assert!(!another_origin(&ours), "{}", route.path);
                "no page, or the home's own"
            }
            (Some(OriginRule::Browser), Verb::Get) | (None, _) => {
                // What the home counts is more with each that asks.
                let counted = route.admission == Admission::Entry(AdmissionEntry::Telemetry);
                let said = |reply: &Reply| (!counted).then(|| reply.clone());
                let status = [none.status, ours.status, other.status];
                assert_eq!(status, [none.status; 3], "{}", route.path);
                assert_eq!(said(&none), said(&other), "{}", route.path);
                assert_eq!(said(&none), said(&ours), "{}", route.path);
                "any"
            }
        };
        held.insert(said);
    }
    assert_eq!(held.len(), 3);

    // And nothing but the application opens in a frame, whatever it is.
    for route in &ROUTES {
        let by = route.listener().unwrap_or(Ingress::Loopback);
        let framed = asks(route).header("sec-fetch-dest", "iframe");
        let framed = house.asks(by, framed.header("origin", ORIGIN)).await;
        let refused = framed.status == 403 && framed.why().1 == "not_in_a_frame";
        assert_eq!(refused, !route.opens_in_a_frame(), "{}", route.path);
    }
}

#[tokio::test]
async fn what_comes_back_from_a_provider_is_posted_by_the_homes_own_page_signed_in() {
    let house = House::new();
    let cookie = house.alice().await;
    let vectors = own_vectors("oauth_return");
    let callback = text(vectors.section("callback_path"));
    // The page a provider sends a person back to is the same for everyone,
    // whatever its address carries and whoever holds a cookie.
    let page = house.asks(Ingress::Loopback, Ask::get("/")).await;
    for case in vectors.cases("pages") {
        let came = format!("{callback}?{}", text(&case["query"]));
        let back = Ask::get(&came).header("cookie", &cookie);
        let back = house.asks(Ingress::Loopback, back).await;
        assert_eq!(back, page, "{}", case["why"]);
    }

    let posted = |body: Value| Ask::post(callback, &body);
    let mut posts = vectors.cases("pages").iter();
    let brought = posts.find_map(|case| case.get("posts")).unwrap().clone();
    let (state, code) = (text(&brought["state"]), text(&brought["code"]));
    // Nobody waits for it: whoever is signed in is told so, and so is
    // whoever is not, and a chat's token brings nothing back.
    let signed_in = house.page(posted(brought.clone()).header("cookie", &cookie));
    let signed_in = signed_in.await;
    assert_eq!(signed_in.status, 404);
    assert_eq!(signed_in.why(), refused("not_found", "grant_not_found"));
    let nobody = house.page(posted(brought.clone())).await;
    assert_eq!(nobody.why(), refused("not_found", "grant_not_found"));
    let (_, token) = house.chat(&cookie).await;
    let chat = house.page(posted(brought.clone()).bearer(&token)).await;
    assert_eq!(chat.why(), refused("not_found", "grant_not_found"));
    // Its code is said to nobody.
    for reply in [&signed_in, &nobody, &chat] {
        assert!(!reply.text().contains(code) && !reply.text().contains(state));
    }
    // No provider was looked up for a grant nobody waits for.
    assert!(house.pinned.asked().is_empty());

    for unread in [
        json!({ "state": state }),
        json!({ "code": code }),
        json!({ "state": state, "code": code, "scope": "mail" }),
        json!({ "state": 1, "code": code }),
    ] {
        let unread = house.page(posted(unread).header("cookie", &cookie)).await;
        assert_eq!(unread.why(), refused("invalid_argument", "body_unreadable"));
    }
    // Another site's page that posts it is refused before it is read.
    let cross = posted(brought).header("cookie", &cookie);
    let cross = house.asks(Ingress::Loopback, cross.header("origin", ELSEWHERE));
    assert!(another_origin(&cross.await));
}

#[tokio::test]
async fn a_delivery_goes_to_whoever_owns_the_webhook_as_it_came() {
    let house = House::new();
    // What nothing takes is told what a delivery with no signature is.
    let sent = Ask::verb("POST", "/hooks/nobodys").body("{\"ref\":\"main\"}");
    let sent = house.asks(Ingress::Loopback, sent).await;
    assert_eq!(sent.status, 401);
    assert_eq!(sent.why(), refused("unauthenticated", "delivery_refused"));
    // It needs say no type, and is text within what a body holds.
    let bytes = Ask::verb("POST", "/hooks/nobodys").body(vec![0xff, 0xfe]);
    let bytes = house.asks(Ingress::Loopback, bytes).await;
    assert_eq!(bytes.why(), refused("invalid_argument", "body_not_text"));
    let large = Ask::verb("POST", "/hooks/nobodys").body(vec![b'x'; 1024 * 1024 + 1]);
    let large = house.asks(Ingress::Loopback, large).await;
    assert_eq!(large.why(), refused("invalid_argument", "body_too_large"));
    let most = Ask::verb("POST", "/hooks/nobodys").body(vec![b'x'; 1024 * 1024]);
    let most = house.asks(Ingress::Loopback, most).await;
    assert_eq!(most.why(), refused("unauthenticated", "delivery_refused"));

    // No bridge's platform posts to a home: whatever is posted for a chat is
    // told the same, and none of it is read.
    for body in [b"{}".to_vec(), vec![b'x'; 1024 * 1024 + 1]] {
        let pushed = Ask::verb("POST", "/chat/telegram/std_1").body(body);
        let pushed = house.asks(Ingress::Loopback, pushed).await;
        assert_eq!(pushed.status, 401);
        assert_eq!(pushed.why(), refused("unauthenticated", "delivery_refused"));
    }
}

#[tokio::test]
async fn so_many_deliveries_are_posted_from_one_place_in_a_minute() {
    let house = House::new();
    let delivery = || Ask::verb("POST", "/hooks/nobodys").body("{}");
    for _ in 0..120 {
        let sent = house.asks(Ingress::Loopback, delivery()).await;
        assert_eq!(sent.why(), refused("unauthenticated", "delivery_refused"));
    }
    // One more is refused before it is read, whichever webhook it names.
    for slug in ["nobodys", "another"] {
        let large = vec![b'x'; 1024 * 1024 + 1];
        let often = Ask::verb("POST", &format!("/hooks/{slug}")).body(large);
        let often = house.asks(Ingress::Loopback, often).await;
        assert_eq!(often.status, 429);
        assert_eq!(often.why(), refused("rate_limited", "rate_limited"));
    }
    // Whoever is elsewhere is not counted with them.
    let elsewhere = delivery().header("x-forwarded-for", "203.0.113.9");
    let elsewhere = elsewhere.host("home.example");
    let elsewhere = house.asks(Ingress::HomeSocket, elsewhere).await;
    assert_eq!(elsewhere.status, 401, "{elsewhere:?}");
}

#[tokio::test]
async fn a_home_says_whether_it_answers_and_its_counts_on_its_own_machine_alone() {
    let house = House::new();
    for path in ["/api/health", "/api/health/ready"] {
        let well = house.asks(Ingress::Loopback, Ask::get(path)).await;
        assert_eq!((well.status, well.json()), (200, json!({ "ok": true })));
        let hosted = Ask::get(path).host("home.example");
        assert_eq!(house.asks(Ingress::HomeSocket, hosted).await, well);
    }
    let cookie = house.alice().await;
    let kernel = Kernel::ready(&house, &cookie).await;
    let of_thread = json!({ "thread": THREAD });
    for _ in 0..2 {
        let stopped = house.calls(&cookie, "thread.stop", &of_thread).await;
        assert_eq!(stopped.status, 200);
    }
    house.asks(Ingress::Loopback, Ask::get("/nothing")).await;

    let counts = Ask::get("/api/health/metrics");
    let counts = house.asks(Ingress::Loopback, counts).await;
    assert_eq!(counts.status, 200);
    assert_eq!(counts.header("cache-control"), Some("no-store"));
    let said = counts.json();
    let names: Vec<_> = said.as_object().unwrap().keys().cloned().collect();
    assert_eq!(names, ["holders", "open", "refused_of_nobody", "requests"]);
    assert_eq!(said["holders"], 1);
    let requests = said["requests"].as_object().unwrap();
    assert_eq!(requests["Health"]["answered"], 4);
    assert_eq!(requests["sync"]["answered"], 1);
    assert_eq!(requests["nothing"]["refused"], 1);
    assert_eq!(requests["call"]["answered"], 2);
    // Every way in there is a name for is one of the contract's, or a door.
    let known: BTreeSet<_> = AdmissionEntry::ALL.map(AdmissionEntry::name).into();
    for (admitted, counted) in requests {
        let named = known.contains(admitted.as_str());
        assert!(named || ["call", "sync", "nothing"].contains(&&**admitted));
        let counted: Vec<_> = counted.as_object().unwrap().keys().cloned().collect();
        assert_eq!(counted, ["answered", "micros", "refused"]);
    }
    // It names nobody, and nothing that was asked.
    let person = house.person(&cookie).await.to_string();
    for word in [
        &*person,
        THREAD,
        "thread.stop",
        "alice",
        "/nothing",
        "localhost",
    ] {
        assert!(!counts.text().contains(word), "{word}");
    }
    drop(kernel);

    // Whoever is not on this machine finds nothing there.
    let hosted = Ask::get("/api/health/metrics").host("home.example");
    let hosted = house.asks(Ingress::HomeSocket, hosted).await;
    assert_eq!((hosted.status, hosted.why().1.as_str()), (404, "not_found"));
}
