// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What each route answers over HTTP, under which headers, and to a request
//! from where.

use std::sync::Arc;
use std::time::Duration;

use emissary::testkit::prism;
use emissary::{Emissary, ShellBundle, Unsaid};
use prima::testkit::contracts_json;
use prima::{AcceptedIngress, Ingress, Peer};
use serde::Deserialize;
use serde_json::json;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _, duplex};
use tokio::time::timeout;

use crate::support::{
    ACCOUNTS, Ask, BUILT, House, KEPT_FOR, ORIGIN, Reply, Spawned, THREAD, unreached,
};

const APP: &str = "/_app/d5f8d387d67793f9";
const KERNEL_JS: &str = "/_k/404fabe7b6d099cf.js";

fn refused(class: &str, reason: &str) -> (String, String) {
    (class.to_owned(), reason.to_owned())
}

/// What every answer of a home says of itself.
fn plain(reply: &Reply) {
    assert_eq!(reply.header("x-content-type-options"), Some("nosniff"));
    assert_eq!(reply.header("referrer-policy"), Some("no-referrer"));
}

#[tokio::test]
async fn the_kernel_document_is_the_same_for_everyone_and_held_to_its_policy() {
    let house = House::new();
    let cookie = house.alice().await;
    let page = house.asks(Ingress::Loopback, Ask::get("/")).await;
    assert_eq!(page.status, 200);
    plain(&page);
    assert_eq!(
        page.header("cross-origin-opener-policy"),
        Some("same-origin")
    );
    assert_eq!(page.header("cache-control"), Some("no-cache"));
    assert_eq!(page.header("access-control-allow-origin"), None);
    let named = format!(r#"data-account-directory="{ACCOUNTS}""#);
    assert!(page.text().contains(&named), "{}", page.text());

    let signed_in = Ask::get("/login").header("cookie", &cookie);
    assert_eq!(house.asks(Ingress::Loopback, signed_in).await, page);
    let hosted = Ask::get("/login").host("home.example");
    assert_eq!(house.asks(Ingress::HomeSocket, hosted).await, page);
}

#[tokio::test]
async fn a_script_is_served_at_its_own_hash_for_good() {
    let house = House::new();
    let script = house.asks(Ingress::Loopback, Ask::get(KERNEL_JS)).await;
    assert_eq!((script.status, script.text()), (200, "\"the kernel\";"));
    plain(&script);
    for (name, value) in [
        ("content-type", Some("text/javascript; charset=utf-8")),
        ("cache-control", Some("public, max-age=31536000, immutable")),
        // No page but the home's own reads it.
        ("access-control-allow-origin", None),
    ] {
        assert_eq!(script.header(name), value);
    }
    for path in ["/_k/0000000000000000.js", "/_k/index.html", "/_k/"] {
        let gone = house.asks(Ingress::Loopback, Ask::get(path)).await;
        assert_eq!(gone.status, 404, "{path}");
        plain(&gone);
    }
}

#[tokio::test]
async fn the_application_is_served_below_its_hash_in_a_sandbox() {
    let house = House::new();
    for (file, content_type) in [
        ("index.html", "text/html; charset=utf-8"),
        ("app.js", "text/javascript; charset=utf-8"),
        ("app.css", "text/css; charset=utf-8"),
        ("inventory.json", "application/json"),
    ] {
        let ask = Ask::get(&format!("{APP}/{file}")).header("sec-fetch-dest", "iframe");
        let served = house.asks(Ingress::Loopback, ask).await;
        assert_eq!(served.status, 200, "{file}");
        plain(&served);
        assert_eq!(served.header("content-type"), Some(content_type));
        assert_eq!(served.header("access-control-allow-origin"), Some("*"));
        assert_eq!(
            served.header("cache-control"),
            Some("public, max-age=31536000, immutable")
        );
        assert_eq!(served.header("set-cookie"), None);
    }
    for path in [
        format!("{APP}/manifest.json"),
        format!("{APP}/../manifest.json"),
        "/_app/0000000000000000/index.html".to_owned(),
    ] {
        let gone = house.asks(Ingress::Loopback, Ask::get(&path)).await;
        assert_eq!(gone.status, 404, "{path}");
    }
}

#[tokio::test]
async fn the_application_font_is_served_at_its_hash_for_the_sandbox() {
    let folder = prism();
    let path = format!("{APP}/nunito.woff2");
    let bytes = b"wOF2 fixture";

    let house = House::new();
    let mut site = unreached();
    site.hosts = vec![(Ingress::Loopback, vec!["localhost".to_owned()])];
    site.shell = Some(ShellBundle::read(folder.path()).unwrap());
    let emissary = Emissary::new(
        house.sanctum,
        house.opus,
        Vec::new(),
        Arc::new(Spawned::default()),
        site,
        BUILT,
    );
    let (mut client, server) = duplex(64 * 1024);
    let accepted = AcceptedIngress::seal(Ingress::Loopback, Peer::Process { uid: 0 }, server);
    let ask = Ask::get(&path)
        .header("sec-fetch-dest", "font")
        .header("origin", "null");
    let requested = async {
        let request = format!("{}connection: close\r\n\r\n", ask.head());
        client.write_all(request.as_bytes()).await.unwrap();
        let mut answer = Vec::new();
        client.read_to_end(&mut answer).await.unwrap();
        Reply::read(&answer)
    };
    let (_, font) = timeout(Duration::from_secs(5), async {
        tokio::join!(emissary.serve(accepted), requested)
    })
    .await
    .unwrap();
    assert_eq!((font.status, font.body.as_slice()), (200, bytes.as_slice()));
    plain(&font);
    assert_eq!(font.header("content-type"), Some("font/woff2"));
    assert_eq!(font.header("access-control-allow-origin"), Some("*"));
    let policy = policies();
    let expected = policy
        .at
        .with_fixture_app(&policy.application_frame.content_security_policy)
        .replace(&policy.at.origin, ORIGIN);
    assert_eq!(
        font.header("content-security-policy"),
        Some(expected.as_str())
    );
}

/// `contracts/vectors/frame_policy.json`, each member of it read.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Policies {
    #[serde(rename = "comment")]
    _comment: String,
    at: At,
    kernel_document: Document,
    application_frame: Frame,
    in_a_frame: InAFrame,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct At {
    origin: String,
    application: String,
}

impl At {
    /// Reuse the wire fixture's expectations with the test build's app path.
    fn with_fixture_app(&self, text: &str) -> String {
        text.replace(&self.application, &format!("{APP}/"))
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Document {
    content_security_policy: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Frame {
    sandbox: String,
    /// What the kernel's frame is allowed, which is the kernel's to say.
    #[serde(rename = "allow")]
    _allow: String,
    content_security_policy: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct InAFrame {
    opens: Vec<String>,
    refused: Vec<String>,
    answer: Refused,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Refused {
    status: u16,
    class: String,
    reason: String,
}

fn policies() -> Policies {
    let written = contracts_json("vectors/frame_policy.json").clone();
    serde_json::from_value(written).unwrap()
}

/// A home serves a browser two policies, each to the letter, and no page of
/// its own under any other.
#[tokio::test]
async fn the_two_policies_a_browser_is_served_are_the_ones_written() {
    let Policies {
        at,
        kernel_document,
        application_frame,
        ..
    } = policies();
    let house = House::new();
    let policy = async |path: &str| {
        let hosted = Ask::get(path)
            .host(at.origin.strip_prefix("https://").unwrap())
            .header("x-forwarded-proto", "https");
        let served = house.asks(Ingress::HomeSocket, hosted).await;
        assert_eq!(served.status, 200, "{path}");
        served.header("content-security-policy").unwrap().to_owned()
    };
    for page in ["/", "/login", "/setup", "/invite", "/auth/oauth/callback"] {
        let served = policy(page).await;
        assert_eq!(served, kernel_document.content_security_policy, "{page}");
    }
    let expected = at.with_fixture_app(&application_frame.content_security_policy);
    for file in ["index.html", "app.js", "app.css", "inventory.json"] {
        let served = policy(&format!("{APP}/{file}")).await;
        assert_eq!(served, expected, "{file}");
    }
    // Opened by itself, the application is in the sandbox its frame has.
    let sandbox = format!("sandbox {};", application_frame.sandbox);
    let below = &expected;
    assert!(below.starts_with(&sandbox), "{below}");

    // On this machine the application's names this machine's address.
    let here = house.asks(Ingress::Loopback, Ask::get(&format!("{APP}/app.js")));
    assert_eq!(
        here.await.header("content-security-policy").unwrap(),
        below.replace(&at.origin, ORIGIN)
    );
}

#[tokio::test]
async fn a_request_for_another_host_is_nobodys_here() {
    let house = House::new();
    for host in [
        "evil.example",
        "localhost.evil.example:4000",
        "home.example",
    ] {
        for ask in [
            Ask::get("/"),
            Ask::get(KERNEL_JS),
            Ask::post("/auth/sign-in", &json!({})),
        ] {
            let elsewhere = house.asks(Ingress::Loopback, ask.host(host)).await;
            assert_eq!(elsewhere.status, 421, "{host}");
            assert_eq!(elsewhere.why(), refused("not_found", "another_host"));
        }
    }
}

#[tokio::test]
async fn nothing_but_the_application_opens_inside_another_page() {
    let house = House::new();
    let cookie = house.alice().await;
    let Policies {
        at,
        in_a_frame: written,
        ..
    } = policies();
    let answer = written.answer;
    let posts = [
        Ask::post("/auth/sign-in", &json!({})),
        Ask::post("/api/v2/call/message.send", &json!({ "body": "Hi" })),
    ];
    let asks = written.refused.iter().map(|path| {
        Ask::get(if path.starts_with("/_k/") {
            KERNEL_JS
        } else {
            path
        })
    });
    let asks: Vec<Ask> = asks.chain(posts).collect();
    for destination in ["iframe", "frame"] {
        let framed = |ask: &Ask| {
            let ask = ask.clone().header("sec-fetch-dest", destination);
            house.page(ask.header("cookie", &cookie))
        };
        for ask in &asks {
            let framed = framed(ask).await;
            assert_eq!(framed.status, answer.status);
            assert_eq!(framed.why(), refused(&answer.class, &answer.reason));
            plain(&framed);
        }
        for path in &written.opens {
            let path = at.with_fixture_app(path);
            assert_eq!(framed(&Ask::get(&path)).await.status, 200, "{path}");
        }
    }
    assert!(house.thread.sent.lock().unwrap().is_empty());
}

#[tokio::test]
async fn a_browser_signs_in_from_the_homes_own_page_and_from_no_other() {
    let house = House::new();
    house.alice().await;
    let asks = Ask::post("/auth/sign-in", &json!({}));
    // Refused by its head: the body, of any length, is not waited for.
    let elsewhere = refused("forbidden", "another_origin");
    for origin in [
        None,
        Some("null"),
        Some("http://localhost:4002"),
        Some("http://evil.example"),
        Some("http://localhost"),
    ] {
        let ask = match origin {
            None => asks.clone(),
            Some(origin) => asks.clone().header("origin", origin),
        };
        let reply = house.asks(Ingress::Loopback, ask.clone()).await;
        assert_eq!((reply.status, reply.why()), (403, elsewhere.clone()));
        let unsent = ask.header("content-length", "50000").body("");
        let reply = house.asks(Ingress::Loopback, unsent).await;
        assert_eq!((reply.status, reply.why()), (403, elsewhere.clone()));
    }

    let asked = house.page(asks.clone()).await;
    assert_eq!((asked.status, asked.header("set-cookie")), (200, None));
    assert_eq!(asked.header("cache-control"), Some("no-store"));
    let request = asked.json()["request"].as_str().unwrap().to_owned();
    let signed = sanctum::testing::alice().passkey_signs(&request);
    let signed = json!({ "signed": signed });
    let signs = Ask::post("/auth/sign-in", &signed);
    let answer = house.page(signs.clone()).await;
    assert_eq!((answer.status, answer.text()), (200, "{}"));
    let cookie = answer.header("set-cookie").unwrap();
    let (kept, rest) = cookie.split_once(';').unwrap();
    assert!(kept.strip_prefix("cyfr_session=").unwrap().len() >= 43);
    // The browser keeps it for as long as the home does, also closed meanwhile.
    assert_eq!(
        rest,
        format!(" HttpOnly; SameSite=Strict; Path=/{KEPT_FOR}")
    );
    // It is good for the page it was signed in at.
    let args = json!({ "body": "Hi" });
    assert_eq!(house.calls(kept, "message.send", &args).await.status, 200);

    // An answer is taken once, and a body that is none is not.
    let again = house.page(signs).await;
    assert_eq!(again.status, 401);
    assert_eq!(again.header("set-cookie"), None);
    let json = |body: &str| {
        Ask::verb("POST", "/auth/sign-in")
            .header("content-type", "application/json")
            .body(body)
    };
    for ask in [
        json("[]"),
        json(r#"{"signed":null}"#),
        json(r#"{"signed":"x","more":1}"#),
        json("{"),
        Ask::verb("POST", "/auth/sign-in")
            .header("content-type", "text/plain")
            .body("{}"),
        Ask::verb("POST", "/auth/sign-in").body("{}"),
        json(&format!(r#"{{"signed":"{}"}}"#, "x".repeat(65_536))),
    ] {
        let reply = house.page(ask).await;
        assert_eq!(reply.status, 400, "{reply:?}");
    }
}

#[tokio::test]
async fn a_hosted_homes_cookie_is_one_no_other_page_can_set() {
    let house = House::new();
    house.alice().await;
    let https = |ask: Ask| {
        ask.host("home.example")
            .header("x-forwarded-proto", "https")
            .header("origin", "https://home.example")
    };
    let asks = https(Ask::post("/auth/sign-in", &json!({})));
    let asked = house.asks(Ingress::HomeSocket, asks).await.json();
    let signed = sanctum::testing::alice().passkey_signs(asked["request"].as_str().unwrap());
    let signs = https(Ask::post("/auth/sign-in", &json!({ "signed": signed })));
    let answer = house.asks(Ingress::HomeSocket, signs).await;
    let cookie = answer.header("set-cookie").unwrap().to_owned();
    assert!(cookie.starts_with("__Host-cyfr_session="), "{cookie}");
    let (kept, more) = cookie.split_once(';').unwrap();
    let secure = format!(" HttpOnly; SameSite=Strict; Path=/; Secure{KEPT_FOR}");
    assert_eq!(more, secure);

    let says = |kept: &str| {
        let ask = Ask::post("/api/v2/call/message.send", &json!({ "body": "Hi" }));
        house.asks(Ingress::HomeSocket, https(ask.header("cookie", kept)))
    };
    assert_eq!(says(kept).await.status, 200);
    let renamed = kept.replace("__Host-", "");
    assert_eq!(says(&renamed).await.status, 401);
    // The session is that address's, and the same cookie is nothing at
    // another of the home's.
    let hi = json!({ "body": "Hi" });
    let here = house.calls(&renamed, "message.send", &hi).await;
    assert_eq!(here.status, 401);
}

#[tokio::test]
async fn a_call_is_made_by_one_credential_from_the_homes_own_page() {
    let house = House::new();
    let cookie = house.alice().await;
    let hi = Ask::post("/api/v2/call/message.send", &json!({ "body": "Hi" }));
    let args = json!({ "body": "Hi" });
    let sent = house.calls(&cookie, "message.send", &args).await;
    assert_eq!(
        (sent.status, sent.header("cache-control")),
        (200, Some("no-store"))
    );
    assert_eq!(sent.json()["sent"]["thread"], THREAD);

    // A cookie the browser sent along with another page's request.
    let with = hi.clone().header("cookie", &cookie);
    let elsewhere = refused("forbidden", "another_origin");
    let ours = |ask: Ask| house.asks(Ingress::Loopback, ask);
    for ask in [
        with.clone(),
        with.clone().header("origin", "http://evil.example"),
        with.clone().header("origin", "null"),
    ] {
        let reply = ours(ask).await;
        assert_eq!((reply.status, reply.why()), (403, elsewhere.clone()));
    }
    // A token is looked at alone: the cookie beside it lends it nothing. It
    // needs no page, and is refused from another.
    let nobody = refused("unauthenticated", "not_signed_in");
    let borne = with.bearer("sk-1");
    for ask in [borne.clone(), borne.clone().header("origin", ORIGIN)] {
        let reply = ours(ask).await;
        assert_eq!((reply.status, reply.why()), (401, nobody.clone()));
    }
    let reply = ours(borne.header("origin", "http://evil.example")).await;
    assert_eq!((reply.status, reply.why()), (403, elsewhere));
    let reply = ours(hi).await;
    assert_eq!((reply.status, reply.why()), (401, nobody));
    assert_eq!(*house.thread.sent.lock().unwrap(), ["Hi"]);
}

/// A key that is no key is refused where it comes in: nobody's call under
/// one is written down nowhere, whatever it holds, and neither is the same
/// call under a key.
#[tokio::test]
async fn a_key_that_is_none_is_refused_before_the_home_reads_it() {
    let house = House::new();
    let cookie = house.alice().await;
    let hi = json!({ "body": "Hi" });
    let call = || Ask::post("/api/v2/call/message.send", &hi);
    let unreadable = refused("invalid_argument", "idempotency_key_unreadable");
    let before = sanctum::testing::decided(&house.sanctum).await;
    for key in [
        "k".repeat(4 * 1024),
        "k".repeat(129),
        "k\tk".to_owned(),
        "k 1".to_owned(),
        "cl\u{e9}".to_owned(),
    ] {
        for ask in [call(), call().header("cookie", &cookie)] {
            let reply = house.page(ask.header("idempotency-key", &key)).await;
            assert_eq!((reply.status, reply.why()), (400, unreadable.clone()));
        }
    }
    // A key given twice is no one key, whether the two agree or not.
    for second in ["k1", "k2"] {
        for ask in [call(), call().header("cookie", &cookie)] {
            let twice = ask
                .header("idempotency-key", "k1")
                .header("idempotency-key", second);
            let reply = house.page(twice).await;
            assert_eq!((reply.status, reply.why()), (400, unreadable.clone()));
        }
    }
    assert!(house.thread.sent.lock().unwrap().is_empty());
    assert_eq!(sanctum::testing::decided(&house.sanctum).await, before);

    // The longest key there is, by nobody: refused by the Gate, which counts
    // the call and keeps nothing of it.
    let longest = "k".repeat(128);
    let reply = house.page(call().header("idempotency-key", &longest)).await;
    assert_eq!(reply.status, 401);
    assert_eq!(sanctum::testing::decided(&house.sanctum).await, before);
    assert_eq!(house.sanctum.refused_of_nobody(), 1);
    // And by its person, done.
    let keyed = call()
        .header("cookie", &cookie)
        .header("idempotency-key", &longest);
    assert_eq!(house.page(keyed).await.status, 200);
    assert_eq!(*house.thread.sent.lock().unwrap(), ["Hi"]);
}

#[tokio::test]
async fn a_call_carries_its_key_and_its_confirmation_beside_its_arguments() {
    let house = House::new();
    let cookie = house.alice().await;
    let call = |name: &str, args: &serde_json::Value| {
        Ask::post(&format!("/api/v2/call/{name}"), args).header("cookie", &cookie)
    };
    // The same call twice under one key is one.
    let hi = json!({ "body": "Hi" });
    for _ in 0..2 {
        let keyed = call("message.send", &hi).header("idempotency-key", "k1");
        assert_eq!(house.page(keyed).await.status, 200);
    }
    assert_eq!(*house.thread.sent.lock().unwrap(), ["Hi"]);
    let other = call("message.send", &json!({ "body": "Ho" })).header("idempotency-key", "k1");
    let other = house.page(other).await;
    assert_eq!(other.status, 409);
    assert_eq!(other.why(), refused("conflict", "idempotency_key_reused"));

    // A change its person signs for is answered with its card.
    let chat = json!({ "label": "WeChat" });
    let asked = house.page(call("channel.create", &chat)).await;
    assert_eq!(asked.status, 428);
    let card = asked.json()["card"].as_str().unwrap().to_owned();
    let unsigned = call("channel.create", &chat).header("cyfr-confirmation", &card);
    let unsigned = house.page(unsigned).await;
    assert_eq!(
        (unsigned.status, unsigned.json()["card"].as_str()),
        (428, Some(&*card))
    );

    for (ask, status) in [
        (call("message.gone", &json!({})), 404),
        (call("nothing", &json!({})), 404),
        (call("message.send", &json!({ "text": "Hi" })), 400),
        (call("message.send", &json!([])), 400),
        (
            call("channel.create", &chat).header("cyfr-confirmation", "7"),
            400,
        ),
        (
            call("message.send", &json!({ "body": "x".repeat(1024 * 1024) })),
            400,
        ),
    ] {
        let reply = house.page(ask).await;
        assert_eq!(reply.status, status, "{reply:?}");
    }
}

/// A call is taken by the bytes it comes to, whatever its arguments may each
/// be: a message that is within every bound of its own goes through up to the
/// last byte of 1 MiB, and one character more has all of it refused.
#[tokio::test]
async fn a_message_of_more_bytes_than_a_call_may_be_is_refused_whole() {
    const CALL_BYTES: usize = 1024 * 1024;
    let house = House::new();
    let cookie = house.alice().await;
    let file = json!({ "name": "a", "media_type": "image/png", "base64": "A".repeat(458_752) });
    let args = |body: &str| json!({ "body": body, "attachments": [file, file] });
    let empty = args("").to_string().len();
    // Four bytes each, and what is left of them one by one.
    let (wide, rest) = ((CALL_BYTES - empty) / 4, (CALL_BYTES - empty) % 4);
    let body = "\u{1f30a}".repeat(wide) + &"x".repeat(rest);
    assert!(body.chars().count() < 32_768);
    let sends = async |key: &str, body: &str| {
        let ask = Ask::post("/api/v2/call/message.send", &args(body));
        let ask = ask.header("cookie", &cookie);
        house.page(ask.header("idempotency-key", key)).await
    };
    assert_eq!(args(&body).to_string().len(), CALL_BYTES);
    let whole = sends("k1", &body).await;
    assert_eq!(whole.status, 200, "{whole:?}");
    assert_eq!(*house.thread.sent.lock().unwrap(), [&*body]);
    let longest = "\u{1f30a}".repeat(32_768);
    for (key, over) in [("k2", &*format!("{body}x")), ("k3", &longest)] {
        let refused_whole = sends(key, over).await;
        let why = refused("invalid_argument", "body_too_large");
        assert_eq!((refused_whole.status, refused_whole.why()), (400, why));
    }
    assert_eq!(house.thread.sent.lock().unwrap().len(), 1);
}

/// The head alone of what a chat app posts to nobody's address, unsigned,
/// with `bytes` of a body behind it.
fn unsigned(bytes: usize) -> String {
    let posts = Ask::verb("POST", "/chat/whatsapp/77").body("x".repeat(bytes));
    format!("{}\r\n", posts.head())
}

/// A home that closed the connection on what a head alone is refused for
/// would cut its sender off in the body, who then never reads why.
#[tokio::test]
async fn what_its_head_is_refused_for_is_answered_once_its_small_body_came() {
    let house = House::new();
    let mut connection = house.connects(Ingress::Loopback);
    let elsewhere = Ask::post("/api/v2/call/athanor.get", &json!({}));
    let elsewhere = elsewhere.header("origin", "https://elsewhere.example");
    for (head, bytes, status) in [
        (unsigned(1), 1, 401),
        (unsigned(8 * 1024), 8 * 1024, 401),
        (format!("{}\r\n", elsewhere.head()), 2, 403),
        (unsigned(2), 2, 401),
    ] {
        connection.write_all(head.as_bytes()).await.unwrap();
        let early = timeout(Duration::from_millis(80), connection.read_u8()).await;
        assert!(early.is_err(), "it is answered before its body came");
        connection.write_all(&vec![b'x'; bytes]).await.unwrap();
        // The next is asked on the same connection.
        assert_eq!(Reply::next(&mut connection).await.status, status);
    }
}

/// Nobody who has no right here holds a home up by a body that is long, or
/// by one that never comes.
#[tokio::test]
async fn what_its_head_is_refused_for_is_answered_though_its_body_never_comes() {
    let house = House::new();
    for bytes in [2, 8 * 1024 + 1] {
        let mut connection = house.connects(Ingress::Loopback);
        connection
            .write_all(unsigned(bytes).as_bytes())
            .await
            .unwrap();
        assert_eq!(Reply::next(&mut connection).await.status, 401, "{bytes}");
    }
}

/// Whoever's body was begun and given up on was waited for as it was read, and
/// is not waited for again. The clock stands still but for what is waited for.
#[tokio::test]
async fn a_body_that_was_given_up_on_is_not_waited_for_again() {
    const CALL_BYTES: usize = 1024 * 1024;
    let house = House::new();
    let mut connection = house.connects(Ingress::Loopback);
    let sends = Ask::verb("POST", "/api/v2/call/message.send")
        .header("origin", ORIGIN)
        .header("content-type", "application/json")
        .header("transfer-encoding", "chunked");
    let head = format!("{}\r\n{:x}\r\n", sends.head(), 2 * CALL_BYTES);
    tokio::time::pause();
    let began = tokio::time::Instant::now();
    connection.write_all(head.as_bytes()).await.unwrap();
    // As much as is too much, and never the rest.
    let over = vec![b'x'; CALL_BYTES + 1];
    connection.write_all(&over).await.unwrap();
    let reply = Reply::next(&mut connection).await;
    let why = refused("invalid_argument", "body_too_large");
    assert_eq!((reply.status, reply.why()), (400, why));
    assert_eq!(began.elapsed(), Duration::ZERO);
}

#[tokio::test]
async fn a_path_that_is_none_and_a_verb_it_does_not_take_are_told_apart() {
    let house = House::new();
    for path in [
        "/nothing",
        "/api/v2/call/",
        "/api/healthz",
        "/mcp",
        // What answers on another listener alone is nothing on this one.
        "/link/control",
    ] {
        let gone = house.asks(Ingress::Loopback, Ask::get(path)).await;
        assert_eq!(
            (gone.status, gone.why()),
            (404, refused("not_found", "not_found"))
        );
    }
    let wrong = Ask::get("/api/v2/call/message.send");
    let wrong = house.asks(Ingress::Loopback, wrong).await;
    assert_eq!((wrong.status, wrong.header("allow")), (405, Some("POST")));
    let wrong = Ask::verb("DELETE", "/login");
    let wrong = house.asks(Ingress::Loopback, wrong).await;
    assert_eq!((wrong.status, wrong.header("allow")), (405, Some("GET")));
    let plain = house.page(Ask::get("/sync")).await;
    assert_eq!(
        (plain.status, plain.header("upgrade")),
        (426, Some("websocket"))
    );
}

/// A browser that came by TLS is told to come by nothing else, once, with
/// whatever it is answered, wherever TLS ends. One that came without, one that
/// is on the home's own machine and one that asked for no name of the home's
/// are told nothing.
#[tokio::test]
async fn a_browser_that_came_by_tls_is_kept_to_it() {
    const KEEPS: &str = "strict-transport-security";
    let vectors = prima::testkit::own_vectors("transport_security");
    let value = vectors.section("value").as_str();
    let house = House::new();
    let asks = || {
        [
            (200, Ask::get("/")),
            (200, Ask::get(KERNEL_JS)),
            (404, Ask::get("/_k/0000000000000000.js")),
            (404, Ask::get("/nothing/is/here")),
            (405, Ask::get("/auth/sign-in")),
            (403, Ask::get("/").header("sec-fetch-dest", "iframe")),
            (401, Ask::post("/api/v2/call/athanor.get", &json!({}))),
            (426, Ask::get("/sync")),
        ]
    };
    for (ingress, host) in [
        (Ingress::HomeSocket, "home.example"),
        (Ingress::HomeSocket, "HOME.example:8443"),
        (Ingress::Proxy, "proxied.example"),
    ] {
        for (status, ask) in asks() {
            let ask = ask.host(host).header("x-forwarded-proto", "https");
            let reply = house.asks(ingress, ask).await;
            assert_eq!(
                (reply.status, reply.header(KEEPS)),
                (status, value),
                "{host}"
            );
        }
        for (status, ask) in asks() {
            let ask = ask.host(host).header("x-forwarded-proto", "http");
            let reply = house.asks(ingress, ask).await;
            assert_eq!(
                (reply.status, reply.header(KEEPS)),
                (status, None),
                "{host}"
            );
        }
    }
    for (ingress, host, status) in [
        // A listener that believes nobody about how a request came.
        (Ingress::Loopback, "localhost", 200),
        // This machine's own names, to which nobody comes through a proxy.
        (Ingress::Proxy, "home.localhost:4000", 421),
        (Ingress::Proxy, "127.0.0.1:4000", 421),
        // No name of the home's there.
        (Ingress::HomeSocket, "proxied.example", 421),
        (Ingress::Proxy, "evil.example", 421),
    ] {
        let ask = Ask::get("/")
            .host(host)
            .header("x-forwarded-proto", "https");
        let reply = house.asks(ingress, ask).await;
        assert_eq!(
            (reply.status, reply.header(KEEPS)),
            (status, None),
            "{host}"
        );
    }
}

/// A proxy that leaves out by which scheme a browser came, or for which host,
/// serves nobody, whatever is asked, and whoever runs it reads there and in the
/// home's log what is missing. nginx writes where it goes to as the host until it
/// is told otherwise. At the computer's own names and port nothing stands between.
#[tokio::test]
async fn a_proxy_that_leaves_out_what_it_was_asked_serves_nobody_and_its_operator_is_told() {
    const FROM: [&str; 2] = ["x-forwarded-for", "203.0.113.9"];
    const HTTPS: [&str; 2] = ["x-forwarded-proto", "https"];
    const FTP: [&str; 2] = ["x-forwarded-proto", "ftp"];
    let house = House::new();
    let answers = prima::testkit::vectors("login_directory").section("unsaid");
    let mut unsaid = house.emissary.unsaid();
    for host in ["127.0.0.1:4000", "home.localhost:4000"] {
        let here = house.asks(Ingress::Proxy, Ask::get("/login").host(host));
        assert_eq!(here.await.status, 200, "{host}");
    }
    let elsewhere = Ask::get("/login").host("evil.example");
    assert_eq!(house.asks(Ingress::Proxy, elsewhere).await.status, 421);
    assert!(
        !unsaid.has_changed().unwrap(),
        "it brought nothing of that yet"
    );

    let asks = [
        Ask::get("/login"),
        Ask::get("/sync"),
        Ask::get("/nothing/is/here"),
        Ask::post("/auth/sign-in", &json!({})),
        Ask::post("/api/v2/call/athanor.get", &json!({})),
    ];
    for (left_out, lacks, names, host, said) in [
        (
            Unsaid::Scheme,
            "scheme",
            "X-Forwarded-Proto",
            "proxied.example",
            [vec![], vec![FROM], vec![FROM, FTP]],
        ),
        (
            Unsaid::Host,
            "host",
            "proxy_set_header Host $http_host",
            "127.0.0.1:4001",
            [vec![], vec![HTTPS], vec![FROM, HTTPS]],
        ),
    ] {
        for said in said {
            for ask in asks.clone() {
                let add = |ask: Ask, [name, value]: &[&str; 2]| ask.header(name, value);
                let ask = said.iter().fold(ask.host(host), add);
                let reply = house.asks(Ingress::Proxy, ask).await;
                assert_eq!(json!(reply.status), answers["status"], "{host} {said:?}");
                let reason = answers[lacks].as_str().unwrap();
                assert_eq!(reply.why(), refused("unavailable", reason));
                let message = reply.json()["message"].as_str().unwrap().to_owned();
                assert!(message.contains(names) && message.contains("README"));
            }
        }
        // It is told of once.
        assert!(unsaid.has_changed().unwrap());
        assert!(unsaid.borrow_and_update().contains(&left_out));
        let again = Ask::get("/").host(host);
        assert_eq!(house.asks(Ingress::Proxy, again).await.status, 503);
        assert!(!unsaid.has_changed().unwrap());
    }
}

/// What ends TLS on a machine of a home's own says the same in the home's
/// place.
#[test]
fn the_shipped_proxy_says_the_same() {
    let vectors = prima::testkit::own_vectors("transport_security");
    let value = vectors.section("value").as_str().unwrap();
    let file = concat!(env!("CARGO_MANIFEST_DIR"), "/../../Caddyfile");
    let file = std::fs::read_to_string(file).unwrap();
    let says = |line: String| file.lines().filter(|it| it.trim() == line).count();
    let set = format!("header @hsts Strict-Transport-Security \"{value}\"");
    assert_eq!(says(set), 1);
    assert_eq!(says("header_down -Strict-Transport-Security".to_owned()), 1);
}
