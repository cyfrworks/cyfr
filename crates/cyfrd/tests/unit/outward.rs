// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a request that carries no credential comes to: where it may go, whom
//! it takes the other end for, and what is said to have become of it.

use std::net::SocketAddr;

use prima::teller::{RequestHead, SendLimits};
use rustls::ServerConfig;
use rustls::pki_types::PrivateKeyDer;
use tokio::io::{AsyncRead, AsyncReadExt as _, AsyncWrite, AsyncWriteExt as _};
use tokio::net::TcpListener;
use tokio::sync::mpsc;
use tokio_rustls::TlsAcceptor;

use super::*;

const BODY: &str = "{\"jsonrpc\":\"2.0\"}";
const WHOLE: &str = "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\nmcp-session-id: s1\r\n\
                     transfer-encoding: chunked\r\n\r\n4\r\nwhol\r\n1\r\ne\r\n0\r\n\r\n";

/// The whole of one request, and `answer` to it, after which the connection
/// is kept until whoever asked lets go of it, or is `cut`.
async fn answers<S: AsyncRead + AsyncWrite + Unpin>(
    mut stream: S,
    (answer, cut): (&str, bool),
    asked: &mpsc::UnboundedSender<String>,
) {
    let mut request = Vec::new();
    while !request.ends_with(BODY.as_bytes()) {
        match stream.read_u8().await {
            Ok(byte) => request.push(byte),
            Err(_) => return,
        }
    }
    asked.send(String::from_utf8(request).unwrap()).unwrap();
    let _ = stream.write_all(answer.as_bytes()).await;
    let _ = stream.flush().await;
    if !cut {
        let _ = stream.read_u8().await;
    }
}

/// A server on this machine that is known as `localhost`, with TLS if it is
/// given a key, and what it is asked.
async fn server(
    answer: &'static str,
    cut: bool,
    tls: Option<Arc<ServerConfig>>,
) -> (SocketAddr, mpsc::UnboundedReceiver<String>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let at = listener.local_addr().unwrap();
    let (asks, asked) = mpsc::unbounded_channel();
    #[expect(
        clippy::disallowed_methods,
        reason = "a test starts work of its own, under no home's scope"
    )]
    tokio::spawn(async move {
        while let Ok((stream, _)) = listener.accept().await {
            let answer = (answer, cut);
            match &tls {
                None => answers(stream, answer, &asks).await,
                Some(tls) => {
                    if let Ok(stream) = TlsAcceptor::from(tls.clone()).accept(stream).await {
                        answers(stream, answer, &asks).await;
                    }
                }
            }
        }
    });
    (at, asked)
}

fn request(url: &str, address: SocketAddr) -> Unattached {
    Unattached {
        head: RequestHead {
            method: dest::Method::Post,
            url: url.to_owned(),
            headers: vec![("content-type".to_owned(), "application/json".to_owned())],
        },
        address,
        limits: SendLimits {
            request_bytes: BODY.len() as u64,
            response_bytes: 64,
            timeout_ms: 5_000,
        },
        body: BODY.as_bytes().to_vec(),
    }
}

fn egress(private: &[&str]) -> EgressPolicy {
    EgressPolicy {
        private_hosts: private.iter().map(|host| (*host).to_owned()).collect(),
        own: vec!["10.9.0.0/16".parse().unwrap()],
    }
}

fn outward(private: &[&str]) -> Outward {
    Outward::new(egress(private)).ok().unwrap()
}

fn sockets(private: &[&str], roots: &[String]) -> Sockets {
    Sockets::new(egress(private), roots).ok().unwrap()
}

/// What shows that whoever has it is `name`, by nobody's word but its own, and
/// its certificate as PEM.
fn shows(name: &str) -> (Arc<ServerConfig>, String) {
    let made = rcgen::generate_simple_self_signed(vec![name.to_owned()]).unwrap();
    let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    let key = PrivateKeyDer::try_from(made.signing_key.serialize_der()).unwrap();
    let tls = ServerConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(vec![made.cert.der().clone()], key)
        .unwrap();
    (Arc::new(tls), made.cert.pem())
}

/// Sends `request` to a server of a test's own, which is where no request may
/// go: whether it may is `where_a_request_may_go`'s to hold.
async fn sent(by: &Outward, request: Unattached) -> Result<Attached, Refusal> {
    let url: Uri = request.head.url.parse().unwrap();
    let name = ServerName::try_from(url.host().unwrap().to_owned()).unwrap();
    by.sends(url, name, request).await
}

async fn read(answer: &mut Attached) -> Result<String, Refusal> {
    let mut whole = Vec::new();
    while let Some(piece) = answer.body.next().await {
        whole.extend(piece?);
    }
    Ok(String::from_utf8(whole).unwrap())
}

/// Where an account's provider and a chat's platform are dialed.
#[tokio::test]
async fn a_name_is_dialed_where_a_request_may_go_and_nowhere_else() {
    let by = outward(&["10.0.0.7", "10.9.0.7", "127.0.0.1"]);
    for (host, found) in [
        ("93.184.215.14", Some("93.184.215.14:443")),
        ("10.0.0.7", Some("10.0.0.7:443")),
        // Not listed, one of the home's own services', and this machine.
        ("10.0.0.8", None),
        ("10.9.0.7", None),
        ("127.0.0.1", None),
        ("localhost", None),
        ("169.254.169.254", None),
    ] {
        let pinned = by.pin(host, 443).await;
        let expected = found.map(|at| at.parse().unwrap()).ok_or(ELSEWHERE);
        assert_eq!(pinned, expected, "{host}");
    }
    assert_eq!(by.pin("nowhere.invalid", 443).await, Err(UNSENT));
}

#[tokio::test]
async fn a_request_goes_out_whole_and_its_answer_comes_back_as_it_was() {
    let (at, mut asked) = server(WHOLE, false, None).await;
    let url = format!("http://localhost:{}/mcp?of=1", at.port());
    let mut answer = sent(&outward(&[]), request(&url, at)).await.unwrap();
    assert_eq!(answer.status, 200);
    let header = |name: &str, value: &str| (name.to_owned(), value.to_owned());
    let headers = [
        header("content-type", "application/json"),
        header("mcp-session-id", "s1"),
    ];
    // What framed its body is no part of it.
    assert_eq!(answer.headers, headers);
    assert_eq!(read(&mut answer).await.unwrap(), "whole");
    let asked = asked.recv().await.unwrap();
    assert!(asked.starts_with("POST /mcp?of=1 HTTP/1.1\r\n"), "{asked}");
    for line in [
        &format!("host: localhost:{}", at.port()),
        "content-type: application/json",
        "accept-encoding: identity",
        "connection: close",
        &format!("content-length: {}", BODY.len()),
    ] {
        assert!(
            asked.contains(&format!("\r\n{line}\r\n")),
            "{line}: {asked}"
        );
    }
}

/// By its certificate, for the name the request is to, or not at all.
#[tokio::test]
async fn a_server_is_known_before_it_is_asked_anything() {
    let (tls, root) = shows("localhost");
    let (at, mut asked) = server(WHOLE, false, Some(tls)).await;
    let url = |host: &str| format!("https://{host}:{}/", at.port());
    let vouched = Outward {
        egress: egress(&[]),
        tls: trusts("", &[root]).ok().unwrap(),
    };
    let mut answer = sent(&vouched, request(&url("localhost"), at)).await;
    assert_eq!(read(answer.as_mut().ok().unwrap()).await.unwrap(), "whole");
    drop(answer);
    asked.recv().await.unwrap();
    let another = request(&url("tools.example"), at);
    for (by, request) in [
        (&outward(&[]), request(&url("localhost"), at)),
        (&vouched, another),
    ] {
        assert_eq!(sent(by, request).await.err(), Some(UNSENT));
    }
    assert!(asked.try_recv().is_err(), "nothing was asked of it");
}

#[tokio::test]
async fn a_redirect_is_an_answer_and_is_followed_by_nobody() {
    let (elsewhere, mut found) = server(WHOLE, false, None).await;
    // The same in every test: it is where nobody is sent.
    let moved = format!(
        "HTTP/1.1 307 Temporary Redirect\r\nlocation: http://{elsewhere}/\r\ncontent-length: 0\r\n\r\n"
    );
    let (at, mut asked) = server(moved.leak(), false, None).await;
    let url = format!("http://localhost:{}/", at.port());
    let mut answer = sent(&outward(&[]), request(&url, at)).await.unwrap();
    assert_eq!(answer.status, 307);
    let to = ("location".to_owned(), format!("http://{elsewhere}/"));
    assert_eq!(answer.headers, [to]);
    assert_eq!(read(&mut answer).await.unwrap(), "");
    asked.recv().await.unwrap();
    assert!(asked.try_recv().is_err() && found.try_recv().is_err());
}

#[tokio::test]
async fn what_became_of_a_request_is_said_as_far_as_it_is_known() {
    let by = outward(&[]);
    // Nobody is there, so nothing left.
    let nobody = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let at = nobody.local_addr().unwrap();
    drop(nobody);
    let url = |at: SocketAddr| format!("http://localhost:{}/", at.port());
    let unsent = sent(&by, request(&url(at), at)).await.err();
    assert_eq!(unsent.map(|why| why.class), Some(Class::Unavailable));
    // It has it, and says nothing that reads.
    for (answer, cut) in [("", true), ("no HTTP", true), ("", false)] {
        let (at, _asked) = server(answer, cut, None).await;
        let mut request = request(&url(at), at);
        request.limits.timeout_ms = 200;
        let lost = sent(&by, request).await.err();
        assert_eq!(lost, Some(UNCERTAIN), "{answer:?}, cut: {cut}");
    }
    // It answers, and not all of it.
    let long = "HTTP/1.1 200 OK\r\ncontent-length: 65\r\n\r\n\
                xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";
    let short = "HTTP/1.1 200 OK\r\ncontent-length: 9\r\n\r\ncut";
    for (answer, cut, why) in [
        (long, false, ANSWER_TOO_LARGE),
        (short, true, CUT),
        (short, false, CUT),
    ] {
        let (at, _asked) = server(answer, cut, None).await;
        let mut request = request(&url(at), at);
        request.limits.timeout_ms = 200;
        let mut answer = sent(&by, request).await.unwrap();
        assert_eq!(read(&mut answer).await, Err(why));
        // After that there is nothing more of it.
        assert!(answer.body.next().await.is_none());
    }
}

/// Whoever decided so before, no request is sent to an address its host may
/// not be reached at.
#[tokio::test]
async fn where_a_request_may_go_is_held_to_once_more() {
    let by = outward(&["tools.lan"]);
    for (url, address, may) in [
        ("https://tools.example/", "93.184.216.34:443", true),
        ("https://[2606:4700::1]/", "[2606:4700::1]:443", true),
        ("http://tools.lan/", "10.0.0.7:80", true),
        ("http://TOOLS.LAN/", "10.0.0.7:80", true),
        ("https://tools.lan/", "93.184.216.34:443", true),
        // In the clear it goes to nobody but a private address that is listed.
        ("http://tools.lan/", "93.184.216.34:80", false),
        ("http://tools.lan/", "[::ffff:10.0.0.7]:80", true),
        ("http://tools.lan/", "[fd00::7]:80", true),
        // Each carries a private address, and leads elsewhere.
        ("http://tools.lan/", "[2606:4700::5efe:a00:7]:80", false),
        ("http://tools.lan/", "[2002:a00:7::1]:80", false),
        ("http://tools.lan/", "[64:ff9b::a00:7]:80", false),
        ("http://tools.lan/", "[2001:0:a00:7::1]:80", false),
        ("http://tools.lan/", "[fd00::5efe:808:808]:80", false),
        ("https://tools.lan/", "[2606:4700::5efe:a00:7]:443", true),
        ("http://tools.example/", "93.184.216.34:80", false),
        ("http://tools.example/", "10.0.0.7:80", false),
        ("https://tools.example/", "10.0.0.7:443", false),
        ("https://tools.example/", "127.0.0.1:443", false),
        ("https://tools.example/", "[::1]:443", false),
        ("https://tools.example/", "169.254.169.254:443", false),
        ("https://tools.example/", "[::ffff:127.0.0.1]:443", false),
        // The home's own, whatever its operator listed.
        ("http://tools.lan/", "10.9.0.3:80", false),
        ("http://tools.lan/", "127.0.0.1:80", false),
        ("not a url", "93.184.216.34:443", false),
    ] {
        let request = request(url, address.parse().unwrap());
        let reached = match url.parse::<Uri>() {
            Ok(url) => by.reaches(&url, &request).map(drop),
            Err(_) => Err(ELSEWHERE),
        };
        assert_eq!(reached.is_ok(), may, "{url} at {address}");
        if !may {
            // So it is for whoever asks, who hears it at once.
            assert_eq!(by.send(request).await.err(), Some(ELSEWHERE));
        }
    }
}

/// The connection of a chat's socket goes to the one platform that makes an
/// address for each, at its own port, and is held to the same rule as a
/// request. A bridge that names any other is refused here, whatever let it.
#[tokio::test]
async fn a_socket_is_dialed_to_its_platform_and_nowhere_else() {
    for host in ["wss.slack.com", "wss-primary.slack.com"] {
        assert!(takes_sockets(host, 443), "{host}");
    }
    let by = sockets(&["wss.slack.com", "chat.lan"], &[]);
    for (host, address) in [
        // Another host, or one that only looks alike.
        ("wss.chat.example", "93.184.216.34:443"),
        ("gateway.discord.gg", "93.184.216.34:443"),
        ("evilslack.com", "93.184.216.34:443"),
        ("wss.slack.com.evil.example", "93.184.216.34:443"),
        ("slack.com", "93.184.216.34:443"),
        ("chat.lan", "10.0.0.7:443"),
        ("93.184.216.34", "93.184.216.34:443"),
        ("", "93.184.216.34:443"),
        // Its own, at another port.
        ("wss.slack.com", "93.184.216.34:80"),
        ("wss.slack.com", "93.184.216.34:8443"),
        // And where nothing goes, whoever is said to be there: not even
        // where its operator listed the name, on this machine and among the
        // home's own services.
        ("wss-primary.slack.com", "10.0.0.7:443"),
        ("wss-primary.slack.com", "169.254.169.254:443"),
        ("wss.slack.com", "127.0.0.1:443"),
        ("wss.slack.com", "[::1]:443"),
        ("wss.slack.com", "10.9.0.3:443"),
    ] {
        let dialed = by.dial(host, address.parse().unwrap()).await;
        assert_eq!(dialed.err(), Some(ELSEWHERE), "{host} at {address}");
    }
}

/// Where a platform's socket goes, and whom it is taken for there, are asked
/// one after the other. The first lets nothing go to this machine, where the
/// test's own platform is, so each is asked for by itself.
#[tokio::test]
async fn a_chats_socket_trusts_whom_its_operator_names_for_it_and_nothing_else_does() {
    const PLATFORM: &str = "wss.slack.com";
    let (tls, root) = shows(PLATFORM);
    let (at, mut asked) = server(WHOLE, false, Some(tls)).await;
    let usual = sockets(&[PLATFORM], &[]);
    let told = sockets(&[PLATFORM], &[root]);
    let private = "10.0.0.7:443".parse().unwrap();

    // By the root it was given, and for the very name.
    let name = told.reaches(PLATFORM, private).unwrap();
    let mut socket = told.connects(name.clone(), at).await.ok().unwrap();
    socket.write_all(BODY.as_bytes()).await.unwrap();
    socket.flush().await.unwrap();
    let mut answer = vec![0; WHOLE.len()];
    socket.read_exact(&mut answer).await.unwrap();
    assert_eq!(answer, WHOLE.as_bytes());
    assert_eq!(asked.recv().await.unwrap(), BODY);
    drop(socket);
    // The public authorities vouch for no such platform.
    assert_eq!(usual.reaches(PLATFORM, private), Ok(name.clone()));
    assert_eq!(usual.connects(name, at).await.err(), Some(UNSENT));
    // Another name of the platform's is not who is there.
    let another = "wss-primary.slack.com";
    let public = "93.184.216.34:443".parse().unwrap();
    let name = told.reaches(another, public).unwrap();
    assert_eq!(told.connects(name, at).await.err(), Some(UNSENT));

    // What a person's tool server is asked goes by no root of a chat's, though
    // it be at the same name.
    let url = format!("https://{PLATFORM}:{}/", at.port());
    let sent = sent(&outward(&[PLATFORM]), request(&url, at)).await;
    assert_eq!(sent.err(), Some(UNSENT));
    assert!(asked.try_recv().is_err(), "nothing more was asked of it");
}
