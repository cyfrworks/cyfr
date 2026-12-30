// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the account directory is asked, and what of its answers is a log or
//! a name.

use std::sync::Arc;

use rustls::ServerConfig;
use rustls::pki_types::PrivateKeyDer;
use tokio::io::{AsyncRead, AsyncReadExt as _, AsyncWrite, AsyncWriteExt as _};
use tokio::net::TcpListener;
use tokio::sync::mpsc;
use tokio_rustls::TlsAcceptor;

use super::*;

const ACCOUNT: &str = "per_55517eb2";

async fn answers<S: AsyncRead + AsyncWrite + Unpin>(
    mut stream: S,
    answer: &str,
    asked: &mpsc::UnboundedSender<String>,
) {
    let mut request = Vec::new();
    while !request.ends_with(b"\r\n\r\n") {
        match stream.read_u8().await {
            Ok(byte) => request.push(byte),
            Err(_) => return,
        }
    }
    asked.send(String::from_utf8(request).unwrap()).unwrap();
    let _ = stream.write_all(answer.as_bytes()).await;
    let _ = stream.shutdown().await;
}

/// A directory that answers every request so, with TLS if it is given a
/// key. It answers its port and what it is asked.
async fn directory(
    answer: &'static str,
    tls: Option<Arc<ServerConfig>>,
) -> (u16, mpsc::UnboundedReceiver<String>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let (asks, asked) = mpsc::unbounded_channel();
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            match &tls {
                None => answers(stream, answer, &asks).await,
                Some(tls) => {
                    let accepted = TlsAcceptor::from(tls.clone()).accept(stream).await;
                    if let Ok(stream) = accepted {
                        answers(stream, answer, &asks).await;
                    }
                }
            }
        }
    });
    (port, asked)
}

fn at(address: &str, roots: &[String]) -> PinnedDirectory {
    let address = Address::parse(address).unwrap();
    PinnedDirectory::new(address, roots).ok().unwrap()
}

const PAGE: &str = "HTTP/1.1 200 OK\r\ncontent-length: 4\r\n\r\npage";

#[tokio::test]
async fn a_page_is_asked_for_by_the_entry_before_it() {
    let (port, mut asked) = directory(PAGE, None).await;
    let directory = at(&format!("http://127.0.0.1:{port}/at"), &[]);
    for (from, after) in [(0, "-1"), (1, "0"), (7, "6")] {
        let page = directory.log(ACCOUNT, from).await.unwrap();
        assert_eq!(page, Logged::Page(b"page".to_vec()));
        let request = asked.recv().await.unwrap();
        let line = format!("GET /at/directory/v1/{ACCOUNT}?after={after} HTTP/1.1\r\n");
        assert!(request.starts_with(&line), "{request}");
        assert!(request.contains(&format!("host: 127.0.0.1:{port}\r\n")));
    }
    // A name that would be another path is nobody's.
    for account in ["", "per_1/../x", "per_1?after=0", "per 1"] {
        let refused = directory.log(account, 0).await.unwrap_err();
        assert_eq!(refused.class, Class::NotFound);
    }
    assert!(asked.try_recv().is_err());
}

#[tokio::test]
async fn a_name_is_asked_of_the_registry_beside_the_directory_by_the_account() {
    let (port, mut asked) = directory(PAGE, None).await;
    let directory = at(&format!("http://127.0.0.1:{port}/at"), &[]);
    // Its answer comes with the host that was asked, which it has to name.
    let answer = Naming::Answer {
        registry: "127.0.0.1".to_owned(),
        answer: b"page".to_vec(),
    };
    assert_eq!(directory.name(ACCOUNT).await, Ok(answer));
    let request = asked.recv().await.unwrap();
    let line = format!("GET /at/v1/identities/{ACCOUNT}/handle HTTP/1.1\r\n");
    assert!(request.starts_with(&line), "{request}");
    // An account that would be another path is asked of nobody.
    for account in ["", "per_1/../x", "per_1?after=0", "per 1"] {
        let refused = directory.name(account).await.unwrap_err();
        assert_eq!(refused.class, Class::NotFound);
    }
    assert!(asked.try_recv().is_err());
}

/// A page that is not found, said so.
fn not_found(said: &str) -> &'static str {
    let head = format!("HTTP/1.1 404 No\r\ncontent-length: {}\r\n\r\n", said.len());
    format!("{head}{said}").leak()
}

#[tokio::test]
async fn an_account_holds_no_name_only_where_the_registry_says_so_in_its_own_words() {
    let its_own = r#"{"errors":[{"code":"HANDLE_NOT_FOUND","message":"handle not found"}]}"#;
    let (port, _asked) = directory(not_found(its_own), None).await;
    let nameless = at(&format!("http://127.0.0.1:{port}"), &[]);
    assert_eq!(nameless.name(ACCOUNT).await, Ok(Naming::Nameless));
    for answer in [
        // What is not found by something on the way, or for another reason.
        not_found(""),
        not_found("<h1>Not Found</h1>"),
        not_found(r#"{"error":"not_found"}"#),
        not_found(r#"{"errors":[]}"#),
        not_found(r#"{"errors":[{"code":"NOT_FOUND","message":"not found"}]}"#),
        not_found(r#"{"errors":[{"code":"HANDLE_NOT_FOUND"}]}"#),
        "HTTP/1.1 404 No\r\ncontent-length: 80\r\n\r\n{\"errors\":[{\"code\":\"HANDLE_NOT_FOUND\"",
        // A registry in trouble, or one that has heard enough for now.
        "HTTP/1.1 410 No\r\ncontent-length: 0\r\n\r\n",
        "HTTP/1.1 302 Found\r\nlocation: http://127.0.0.1/\r\ncontent-length: 0\r\n\r\n",
        "HTTP/1.1 429 No\r\ncontent-length: 0\r\n\r\n",
        "HTTP/1.1 503 No\r\ncontent-length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\ncontent-length: 9\r\n\r\ncut",
        "HTTP/1.1 200 OK\r\ncontent-length: 4097\r\n\r\n",
        "no HTTP",
        "",
    ] {
        let (port, _asked) = directory(answer, None).await;
        let directory = at(&format!("http://127.0.0.1:{port}"), &[]);
        assert_eq!(directory.name(ACCOUNT).await, Err(UNREAD), "{answer}");
    }
}

#[tokio::test]
async fn a_directory_that_answers_no_log_is_one_that_cannot_be_read() {
    for (answer, class) in [
        (
            "HTTP/1.1 404 No\r\ncontent-length: 0\r\n\r\n",
            Class::NotFound,
        ),
        (
            "HTTP/1.1 410 No\r\ncontent-length: 0\r\n\r\n",
            Class::NotFound,
        ),
        (
            "HTTP/1.1 302 Found\r\nlocation: http://127.0.0.1/\r\ncontent-length: 0\r\n\r\n",
            Class::Unavailable,
        ),
        (
            "HTTP/1.1 429 No\r\ncontent-length: 0\r\n\r\n",
            Class::Unavailable,
        ),
        (
            "HTTP/1.1 503 No\r\ncontent-length: 0\r\n\r\n",
            Class::Unavailable,
        ),
        (
            "HTTP/1.1 200 OK\r\ncontent-length: 9\r\n\r\ncut",
            Class::Unavailable,
        ),
        (
            "HTTP/1.1 200 OK\r\ncontent-length: 262145\r\n\r\n",
            Class::Unavailable,
        ),
        ("no HTTP", Class::Unavailable),
        ("", Class::Unavailable),
    ] {
        let (port, _asked) = directory(answer, None).await;
        let directory = at(&format!("http://127.0.0.1:{port}"), &[]);
        let refused = directory.log(ACCOUNT, 0).await.unwrap_err();
        assert_eq!(refused.class, class, "{answer}");
    }
    let nobody = at("http://127.0.0.1:1", &[]);
    assert_eq!(nobody.log(ACCOUNT, 0).await.unwrap_err(), UNREAD);
}

/// An account is closed where its directory says so in its own words. Another
/// answer of the kind, or one that is cut short, says of it what a name that
/// is nobody's does.
#[tokio::test]
async fn an_account_is_closed_by_its_directorys_word_alone() {
    let says = |status: &str, body: &str, length: usize| -> &'static str {
        let head = format!("HTTP/1.1 {status}\r\ncontent-length: {length}\r\n\r\n");
        Box::leak((head + body).into_boxed_str())
    };
    let gone = r#"{"error":"gone"}"#;
    for (answer, is_closed) in [
        (says("410 Gone", gone, 16), true),
        (says("410 Gone", r#"{"error":"gone","at":1}"#, 23), true),
        (says("410 Gone", "", 0), false),
        (says("410 Gone", "gone", 4), false),
        (says("410 Gone", r#""gone""#, 6), false),
        (says("410 Gone", r#"{"error":"moved"}"#, 17), false),
        (says("410 Gone", gone, 17), false),
        (says("404 Not Found", gone, 16), false),
    ] {
        let (port, _asked) = directory(answer, None).await;
        let directory = at(&format!("http://127.0.0.1:{port}"), &[]);
        let said = directory.log(ACCOUNT, 0).await;
        let expected = is_closed.then_some(Logged::Closed).ok_or(ACCOUNT_UNKNOWN);
        assert_eq!(said, expected, "{answer}");
    }
}

#[tokio::test]
async fn a_directory_is_known_by_its_certificate_or_not_at_all() {
    let made = rcgen::generate_simple_self_signed(vec!["localhost".to_owned()]).unwrap();
    let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    let key = PrivateKeyDer::try_from(made.signing_key.serialize_der()).unwrap();
    let tls = ServerConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(vec![made.cert.der().clone()], key)
        .unwrap();
    let (port, mut asked) = directory(PAGE, Some(Arc::new(tls))).await;
    let address = format!("https://localhost:{port}");
    let vouched = at(&address, &[made.cert.pem()]);
    let page = vouched.log(ACCOUNT, 0).await.unwrap();
    assert_eq!(page, Logged::Page(b"page".to_vec()));
    asked.recv().await.unwrap();
    // Nobody vouches for it, or it is vouched for under another name.
    let elsewhere = format!("https://127.0.0.1:{port}");
    for unknown in [at(&address, &[]), at(&elsewhere, &[made.cert.pem()])] {
        assert_eq!(unknown.log(ACCOUNT, 0).await.unwrap_err(), UNREAD);
    }
    assert!(asked.try_recv().is_err(), "nothing was asked of it");
}

#[test]
fn a_root_that_is_none_is_refused() {
    let empty = "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----";
    for root in ["", "a certificate", empty] {
        let address = Address::parse("http://127.0.0.1:1").unwrap();
        let refused = PinnedDirectory::new(address, &[root.to_owned()]);
        assert!(matches!(refused, Err(Stop::Refused(_))), "{root}");
    }
}
