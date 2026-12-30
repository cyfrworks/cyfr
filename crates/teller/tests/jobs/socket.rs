// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A chat platform's WebSocket, whose first message has the bot's token.

use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;

use prima::mask::MIN_LAG_BYTES;
use prima::placement::Placement;
use prima::teller::{
    Answer, Control, CredentialKind, Flow, Frame, Job, MAX_DATA_BYTES, MAX_IN_FLIGHT_BYTES,
    RequestHead, TellerRefusal, Template,
};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::sync::Notify;

use crate::ending::{end_of, gone, held};
use crate::support::{Authority, binding_of, opening};
use crate::{Client, Rig, Stream, TOKEN, Upstream, request, run, run_within, upstream};

const GATEWAY: &str = "gateway.discord.gg";
const OPENED: &str = "HTTP/1.1 101 Switching Protocols\r\nconnection: Upgrade\r\n\
                      upgrade: websocket\r\nsec-websocket-accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n";

fn gateway() -> prima::teller::Binding {
    let mut gateway = binding_of(CredentialKind::Chat, GATEWAY, false);
    gateway.destination.methods = vec![prima::dest::Method::Get];
    gateway.placement = Some(Placement::declared(
        "socket /d/token + authorization: Bot {}",
    ));
    gateway
}

async fn job(rig: &Rig) -> Job {
    job_of(rig, &gateway()).await
}

/// The same, by a token that is bound so.
async fn job_of(rig: &Rig, binding: &prima::teller::Binding) -> Job {
    let held = rig
        .hold(binding, &format!("{{\"value\":\"{TOKEN}\"}}"))
        .await;
    let header = |name: &str, value: &str| (name.to_owned(), value.to_owned());
    Job::Socket {
        generation: opening(1),
        binding: held.binding,
        envelope: held.envelope,
        head: RequestHead {
            method: prima::dest::Method::Get,
            url: format!("https://{GATEWAY}/?v=10&encoding=json"),
            headers: vec![
                header("sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="),
                header("sec-websocket-version", "13"),
            ],
        },
        address: "162.159.135.234:443".parse().unwrap(),
        message: Template::parse(r#"{"op":2,"d":{"token":"{}"}}"#).unwrap(),
        timeout_ms: 10_000,
    }
}

/// A server's text frame.
fn text(said: &str) -> Vec<u8> {
    [&[0x81, u8::try_from(said.len()).unwrap()], said.as_bytes()].concat()
}

/// A frame of the home's own, whose key is nothing.
fn own(said: &str) -> Frame {
    let head = [0x81, 0x80 | u8::try_from(said.len()).unwrap(), 0, 0, 0, 0];
    Frame::Data([&head, said.as_bytes()].concat())
}

/// The text of the next frame of a client's.
async fn message(stream: &mut (impl Stream + ?Sized)) -> String {
    let mut head = [0; 2];
    stream.read_exact(&mut head).await.unwrap();
    assert_eq!((head[0], head[1] & 0x80), (0x81, 0x80));
    let mut rest = vec![0; 4 + usize::from(head[1] & 0x7f)];
    stream.read_exact(&mut rest).await.unwrap();
    let (key, said) = rest.split_at(4);
    let said = said
        .iter()
        .zip(key.iter().cycle())
        .map(|(byte, key)| byte ^ key);
    String::from_utf8(said.collect()).unwrap()
}

/// A platform that opens a socket, does `then` with it and says what of it.
async fn platform<T, F>(
    authority: &Authority,
    then: impl Fn(Box<dyn Stream>) -> F + Send + Sync + Clone + 'static,
) -> Upstream<(String, T)>
where
    T: Send + 'static,
    F: Future<Output = T> + Send + 'static,
{
    upstream(authority, GATEWAY, move |mut stream| {
        let then = then.clone();
        async move {
            let request = request(&mut *stream).await;
            stream.write_all(OPENED.as_bytes()).await.unwrap();
            (request.head, then(stream).await)
        }
    })
    .await
}

/// The socket `rig` opened.
async fn opened(rig: &Rig) -> Client {
    let mut client = rig.connect();
    client.say(job(rig).await).await;
    match client.hear_word().await {
        Control::Answer(Answer::Head {
            status: 101,
            headers,
        }) => assert_eq!(
            headers,
            [(
                "sec-websocket-accept".to_owned(),
                "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=".to_owned()
            )]
        ),
        other => panic!("{other:?}"),
    }
    client
}

async fn exactly(client: &mut Client, bytes: usize) -> Vec<u8> {
    let mut heard = Vec::new();
    while heard.len() < bytes {
        match client.hear().await {
            Some(Frame::Data(piece)) => heard.extend(&piece),
            other => panic!("{other:?}"),
        }
    }
    heard
}

#[test]
fn a_token_goes_out_in_the_one_message_that_asks_for_it() {
    run(async {
        let authority = Authority::new();
        let server = platform(&authority, |mut stream| async move {
            stream.write_all(&text("hello")).await.unwrap();
            let identify = message(&mut *stream).await;
            let after = message(&mut *stream).await;
            stream.write_all(&text("ready")).await.unwrap();
            // Until the home ends its side.
            assert_eq!(stream.read(&mut [0; 9]).await.unwrap(), 0);
            stream.shutdown().await.unwrap();
            [identify, after]
        })
        .await;
        let rig = Rig::new(Some(server.address), &authority);
        let mut client = opened(&rig).await;
        assert_eq!(exactly(&mut client, 7).await, text("hello"));
        client.say(Flow::Inject).await;
        client.say(own("after")).await;
        assert_eq!(exactly(&mut client, 7).await, text("ready"));
        client.say(Flow::End).await;
        assert!(client.hear_rest().await.is_empty());

        let (head, said) = server.did.await.unwrap();
        assert!(
            head.starts_with("GET /?v=10&encoding=json HTTP/1.1\r\n"),
            "{head}"
        );
        for line in [
            "connection: upgrade",
            "upgrade: websocket",
            "sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==",
            "sec-websocket-version: 13",
        ] {
            assert!(head.contains(&format!("\r\n{line}\r\n")), "{line}");
        }
        assert!(!head.contains(TOKEN), "in no part of the request");
        let identify = format!(r#"{{"op":2,"d":{{"token":"{TOKEN}"}}}}"#);
        assert_eq!(said, [&identify, "after"]);
    });
}

/// The message with the token is the first that a platform is sent: a home
/// that sends anything before it, a whole message or one it leaves open for
/// the token to fall into, breaks the wire's order. Not a byte is passed on,
/// and neither is the token.
#[test]
fn nothing_of_the_homes_goes_before_the_token() {
    run(async {
        let authority = Authority::new();
        for early in [own("one"), Frame::Data(vec![0x01, 0xfe, 0x7f, 0xff])] {
            let server = platform(&authority, |mut stream| async move {
                let mut said = Vec::new();
                let _ = stream.read_to_end(&mut said).await;
                said
            })
            .await;
            let rig = Rig::new(Some(server.address), &authority);
            let mut client = opened(&rig).await;
            for frame in [early, Flow::Inject.into()] {
                let _ = client.stream.write_all(&frame.write().unwrap()).await;
            }
            assert!(client.hear().await.is_none());
            assert_eq!(server.did.await.unwrap().1, b"");
        }
    });
}

/// A token opens a socket where its person was shown that it does: not one
/// that goes in a header alone or in a path, and not one that goes in no
/// request. The platform hears of none.
#[test]
fn a_token_that_is_not_bound_to_open_a_socket_opens_none() {
    run(async {
        let authority = Authority::new();
        let server = platform(&authority, |_| async {}).await;
        let rig = Rig::new(Some(server.address), &authority);
        for placement in [Some("authorization: Bot {}"), Some("/bot{}"), None] {
            let binding = prima::teller::Binding {
                placement: placement.map(Placement::declared),
                ..gateway()
            };
            let mut client = rig.connect();
            client.say(job_of(&rig, &binding).await).await;
            assert_eq!(
                client.hear_refusal().await,
                (TellerRefusal::KindRefused, false),
                "{placement:?}"
            );
        }
        assert_eq!(server.connected.load(Ordering::Relaxed), 0);
    });
}

#[test]
fn a_platform_that_sends_the_token_back_is_hung_up_on() {
    run(async {
        let authority = Authority::new();
        let encoded = prima::b64::encode(TOKEN.as_bytes());
        for said in [TOKEN.to_owned(), encoded] {
            let echo = said.clone();
            let server = platform(&authority, move |mut stream| {
                let echo = echo.clone();
                async move {
                    let frame = text(&format!("you are {echo}"));
                    let (one, two) = frame.split_at(20);
                    stream.write_all(one).await.unwrap();
                    stream.flush().await.unwrap();
                    stream.write_all(two).await.unwrap();
                    // Until the teller hangs up.
                    stream.read_u8().await.is_err()
                }
            })
            .await;
            let rig = Rig::new(Some(server.address), &authority);
            let mut client = opened(&rig).await;
            assert_eq!(
                client.hear_refusal().await,
                (TellerRefusal::CredentialEchoed, true)
            );
            // Not so much as its beginning came through.
            let heard = client.heard.windows(4);
            let beginning = &said.as_bytes()[..4];
            assert!(heard.clone().all(|part| part != beginning), "{said}");
            assert!(server.did.await.unwrap().1);
        }
    });
}

/// The home that asks twice breaks the wire's order, and is hung up on.
#[test]
fn a_second_message_ends_the_connection() {
    run(async {
        let authority = Authority::new();
        let server = platform(&authority, |mut stream| async move {
            // Whether the first one was still sent is nobody's to know.
            while stream.read_u8().await.is_ok() {}
            true
        })
        .await;
        let rig = Rig::new(Some(server.address), &authority);
        let mut client = opened(&rig).await;
        client.say(Flow::Inject).await;
        let again = Frame::from(Flow::Inject).write().unwrap();
        client.stream.write_all(&again).await.unwrap();
        assert!(client.hear().await.is_none());
        assert!(server.did.await.unwrap().1);
    });
}

#[test]
fn a_message_is_asked_for_within_30_seconds() {
    run_within(Duration::from_secs(300), async {
        for (after, is_sent) in [(29, true), (31, false)] {
            let authority = Authority::new();
            let server = platform(&authority, |mut stream| async move {
                stream.read_u8().await.is_ok()
            })
            .await;
            let rig = Rig::new(Some(server.address), &authority);
            let mut client = opened(&rig).await;
            tokio::time::pause();
            tokio::time::advance(Duration::from_secs(after)).await;
            tokio::time::resume();
            client.say(Flow::Inject).await;
            if !is_sent {
                assert_eq!(client.hear_refusal().await, (TellerRefusal::Timeout, true));
            }
            assert_eq!(
                server.did.await.unwrap().1,
                is_sent,
                "after {after} seconds"
            );
        }
    });
}

/// The home was opened again since: what the old opening still holds open
/// is given no token.
#[test]
fn a_message_of_an_opening_that_ended_is_not_sent() {
    run(async {
        let authority = Authority::new();
        let server = platform(&authority, |mut stream| async move {
            stream.read_u8().await.is_err()
        })
        .await;
        let rig = Rig::new(Some(server.address), &authority);
        let mut client = opened(&rig).await;
        rig.open(2).await;
        client.say(Flow::Inject).await;
        assert_eq!(
            client.hear_refusal().await,
            (TellerRefusal::StaleGeneration, true)
        );
        assert!(server.did.await.unwrap().1, "not a byte of it was sent");
    });
}

/// Nothing more passes over a socket of an opening before the last one,
/// though neither end says a word.
#[test]
fn a_socket_ends_with_the_opening_that_asked_for_it() {
    run(async {
        let authority = Authority::new();
        let server = platform(&authority, |mut stream| async move {
            stream.read_u8().await.is_err()
        })
        .await;
        let rig = Rig::new(Some(server.address), &authority);
        let mut client = opened(&rig).await;
        // The same opening, greeting again.
        rig.open(1).await;
        client.say(Flow::Inject).await;
        assert!(!server.did.await.unwrap().1, "it is still passed on");

        let server = platform(&authority, |mut stream| async move {
            stream.read_u8().await.is_err()
        })
        .await;
        let rig = Rig::new(Some(server.address), &authority);
        let mut client = opened(&rig).await;
        rig.open(2).await;
        assert_eq!(
            client.hear_refusal().await,
            (TellerRefusal::StaleGeneration, true)
        );
        assert!(
            server.did.await.unwrap().1,
            "and the platform is hung up on"
        );
    });
}

/// Its status is all that is told of an answer that opens nothing.
#[test]
fn a_platform_that_does_not_open_says_why() {
    run(async {
        let authority = Authority::new();
        let text = format!(
            "HTTP/1.1 429 Too Many\r\nretry-after: 7\r\nx-you: {TOKEN}\r\n\
                            content-length: 4\r\n\r\nwait"
        );
        let server = crate::answering(&authority, GATEWAY, &text).await;
        let rig = Rig::new(Some(server.address), &authority);
        let mut client = rig.connect();
        client.say(job(&rig).await).await;
        let Control::Answer(Answer::Head { status, headers }) = client.hear_word().await else {
            panic!("a head");
        };
        assert_eq!(status, 429);
        assert!(headers.contains(&("retry-after".to_owned(), "7".to_owned())));
        assert!(headers.contains(&("x-you".to_owned(), "[REDACTED]".to_owned())));
        assert!(client.hear_rest().await.is_empty());
    });
}

/// What an extension changes, no token is found in.
#[test]
fn a_socket_with_an_extension_is_none() {
    run(async {
        let authority = Authority::new();
        for more in [
            "sec-websocket-extensions: permessage-deflate",
            "upgrade: h2c",
        ] {
            let text = if more.starts_with("upgrade") {
                OPENED.replace("upgrade: websocket", more)
            } else {
                OPENED.replace("\r\n\r\n", &format!("\r\n{more}\r\n\r\n"))
            };
            let server = crate::answering(&authority, GATEWAY, &text).await;
            let rig = Rig::new(Some(server.address), &authority);
            let mut client = rig.connect();
            client.say(job(&rig).await).await;
            assert_eq!(
                client.hear_refusal().await,
                (TellerRefusal::Unmaskable, true),
                "{more}"
            );
        }
    });
}

/// An answer that is a part is none here either, whether it opens a socket or
/// says that it opens none.
#[test]
fn a_platform_that_answers_with_a_part_is_not_heard() {
    run(async {
        let authority = Authority::new();
        let ranged = OPENED.replace("\r\n\r\n", "\r\nContent-Range: bytes 0-9/20\r\n\r\n");
        for text in [
            "HTTP/1.1 206 Partial Content\r\ncontent-length: 0\r\n\r\n",
            "HTTP/1.1 200 OK\r\ncontent-range: bytes 0-9/20\r\ncontent-length: 0\r\n\r\n",
            &ranged,
        ] {
            let text = text.to_owned();
            let server = upstream(&authority, GATEWAY, move |mut stream| {
                let text = text.clone();
                async move {
                    request(&mut *stream).await;
                    let _ = stream.write_all(text.as_bytes()).await;
                    end_of(&mut *stream).await
                }
            });
            let server = server.await;
            let rig = Rig::new(Some(server.address), &authority);
            let mut client = rig.connect();
            client.say(job(&rig).await).await;
            assert_eq!(
                client.hear_refusal().await,
                (TellerRefusal::Unmaskable, true)
            );
        }
    });
}

/// What is no socket is let go of at once, and an answer that says so is one
/// like any other.
#[test]
fn a_platform_whose_socket_is_refused_is_reset() {
    run(async {
        let authority = Authority::new();
        let extended = OPENED.replace("\r\n\r\n", "\r\nsec-websocket-extensions: x\r\n\r\n");
        let no = "HTTP/1.1 429 Too Many\r\ncontent-length: 0\r\n\r\n";
        for (text, end) in [
            (extended.as_str(), std::io::ErrorKind::ConnectionReset),
            (no, std::io::ErrorKind::UnexpectedEof),
        ] {
            let text = text.to_owned();
            let server = upstream(&authority, GATEWAY, move |mut stream| {
                let text = text.clone();
                async move {
                    request(&mut *stream).await;
                    stream.write_all(text.as_bytes()).await.unwrap();
                    end_of(&mut *stream).await
                }
            });
            let server = server.await;
            let rig = Rig::new(Some(server.address), &authority);
            let mut client = rig.connect();
            client.say(job(&rig).await).await;
            client.hear().await.unwrap();
            assert_eq!(server.did.await.unwrap(), end);
        }
    });
}

/// A home that leaves while its platform takes nothing leaves nothing behind.
#[test]
fn a_socket_that_is_left_is_reset_whatever_was_on_its_way() {
    run(async {
        let authority = Authority::new();
        let looked = Arc::new(Notify::new());
        let look = looked.clone();
        let server = platform(&authority, move |mut stream| {
            let look = look.clone();
            async move {
                look.notified().await;
                end_of(&mut *stream).await
            }
        })
        .await;
        let rig = Rig::new(Some(server.address), &authority);
        let port = server.address.port();
        let mut client = opened(&rig).await;
        client.say(Flow::Inject).await;
        // Until the kernel has some of it that the platform has no room for.
        while held(port).1 == 0 {
            if client.exchange.room(prima::teller::End::Home) >= MAX_DATA_BYTES {
                client.say(Frame::Data(vec![b'x'; MAX_DATA_BYTES])).await;
            } else {
                client.hear().await.unwrap();
            }
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
        drop(client);
        gone(port, Duration::from_secs(1)).await;
        looked.notify_one();
        assert_eq!(
            server.did.await.unwrap().1,
            std::io::ErrorKind::ConnectionReset
        );
    });
}

/// Both ways, longer than either may have in flight.
#[test]
fn a_socket_passes_long_messages_both_ways() {
    run(async {
        let authority = Authority::new();
        let server = platform(&authority, |mut stream| async move {
            message(&mut *stream).await;
            let (mut from, mut to) = tokio::io::split(stream);
            // Every byte after it is sent back as it comes.
            tokio::io::copy(&mut from, &mut to).await.unwrap();
            to.shutdown().await.unwrap();
        })
        .await;
        let rig = Rig::new(Some(server.address), &authority);
        let mut client = opened(&rig).await;
        client.say(Flow::Inject).await;
        // Frames a server could have sent, since they come back as one's.
        let payload = vec![b'x'; 60_000];
        let head = [0x82, 126, 0xea, 0x60];
        let all = [&head, payload.as_slice()].concat().repeat(50);
        let mut left = all.chunks(MAX_DATA_BYTES).peekable();
        let (mut heard, mut ended) = (Vec::<u8>::new(), false);
        while !client.exchange.done() {
            let room = client.exchange.room(prima::teller::End::Home);
            if let Some(next) = left.next_if(|next| next.len() <= room) {
                client.say(Frame::Data(next.to_vec())).await;
                continue;
            }
            if left.peek().is_none() && !ended {
                client.say(Flow::End).await;
                ended = true;
            }
            if let Some(Frame::Data(bytes)) = client.hear().await {
                heard.extend(&bytes);
                if let Some(ack) = client.owed.take(bytes.len()) {
                    client.say(ack).await;
                }
            }
        }
        assert!(heard == all);
    });
}

/// Why a platform hung up is the last thing it says, and is heard whatever
/// the home was still sending.
#[test]
fn a_platform_that_hangs_up_is_heard_out() {
    run(async {
        let authority = Authority::new();
        let close = [&[0x88, 0x14, 0x0f, 0xa4], b"not authenticated.".as_slice()].concat();
        let said = close.clone();
        let server = platform(&authority, move |mut stream| {
            let said = said.clone();
            async move {
                stream.write_all(&said).await.unwrap();
                stream.shutdown().await.unwrap();
            }
        })
        .await;
        let rig = Rig::new(Some(server.address), &authority);
        let mut client = opened(&rig).await;
        // The platform is gone before any of this could be written to it.
        server.did.await.unwrap();
        client.say(Flow::Inject).await;
        for _ in 0..MAX_IN_FLIGHT_BYTES / MAX_DATA_BYTES {
            client.say(Frame::Data(vec![0; MAX_DATA_BYTES])).await;
        }
        assert_eq!(client.hear_rest().await, close);
    });
}

/// A home that leaves takes the platform's connection with it.
#[test]
fn a_home_that_leaves_closes_the_socket() {
    run(async {
        let authority = Authority::new();
        let server = platform(&authority, |mut stream| async move {
            stream.read_u8().await.is_err()
        })
        .await;
        let rig = Rig::new(Some(server.address), &authority);
        drop(opened(&rig).await);
        assert!(server.did.await.unwrap().1);
    });
}

/// Whoever has the platform say what they choose guesses at the token's next
/// byte, in a message that is not over when its first bytes are read. A right
/// guess and a wrong one come through alike: all that came but a set length
/// of its end, and that once the message has ended.
#[test]
fn how_much_of_a_message_came_through_says_nothing_of_the_token() {
    run(async {
        for guess in [&TOKEN[..10], &format!("{}?", &TOKEN[..9])] {
            let authority = Authority::new();
            // A text message of which the last forty bytes come later.
            let said = format!("{}{guess}", "x".repeat(1_500));
            let mut first = vec![0x81, 126];
            first.extend(((said.len() + 40) as u16).to_be_bytes());
            first.extend(said.as_bytes());
            let end = Arc::new(Notify::new());
            let (came, until) = (first.clone(), end.clone());
            let server = platform(&authority, move |mut stream| {
                let (came, until) = (came.clone(), until.clone());
                async move {
                    stream.write_all(&came).await.unwrap();
                    stream.flush().await.unwrap();
                    until.notified().await;
                    stream.write_all(&[b'x'; 40]).await.unwrap();
                    stream.flush().await.unwrap();
                    let _ = stream.read(&mut [0; 9]).await;
                }
            })
            .await;
            let rig = Rig::new(Some(server.address), &authority);
            let mut client = opened(&rig).await;

            let (clear, kept) = first.split_at(first.len() - MIN_LAG_BYTES);
            assert_eq!(exactly(&mut client, clear.len()).await, clear, "{guess}");
            end.notify_one();
            let rest = [kept, &[b'x'; 40]].concat();
            assert_eq!(exactly(&mut client, rest.len()).await, rest, "{guess}");
        }
    });
}
