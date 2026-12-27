// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a connection to an upstream ends: as any other once it has served, and
//! with a reset, and nothing left in the kernel, where it was let go of
//! before.

use std::io::ErrorKind;

use tokio::io::AsyncReadExt as _;

use crate::support::Authority;
use crate::*;

/// Longer than the kernel has room for at both ends of a connection.
const LONG: usize = 8 * 1024 * 1024;

/// How the other end of `stream` ended, once there is nothing more to read.
pub(super) async fn end_of(stream: &mut (impl Stream + ?Sized)) -> ErrorKind {
    let mut bytes = [0; 1024];
    loop {
        match stream.read(&mut bytes).await {
            // The teller says no last word of TLS's own, so this is none.
            Ok(0) => return ErrorKind::UnexpectedEof,
            Ok(_) => {}
            Err(why) => return why.kind(),
        }
    }
}

/// How many connections to `port` of this machine the kernel has that are not
/// over, and how many bytes it holds for them that were not taken. One that
/// no process has is among them.
pub(super) fn held(port: u16) -> (usize, u64) {
    const TIME_WAIT: &str = "06";
    let table = std::fs::read_to_string("/proc/net/tcp").unwrap();
    let to = format!(":{port:04X}");
    let rows = table.lines().skip(1).map(|row| row.split_whitespace());
    let rows = rows.filter_map(|mut row| {
        let (other, state, queues) = (row.nth(2)?, row.next()?, row.next()?);
        (other.ends_with(&to) && state != TIME_WAIT).then_some(queues)
    });
    rows.fold((0, 0), |(count, bytes), queues| {
        let sent = queues.split(':').next().unwrap();
        (count + 1, bytes + u64::from_str_radix(sent, 16).unwrap())
    })
}

#[test]
fn a_request_that_was_served_ends_with_no_reset() {
    run(async {
        let authority = Authority::new();
        for body in [&b""[..], b"{\"model\":\"m\"}", &vec![b'x'; 300 * 1024]] {
            let server = upstream(&authority, "api.openai.com", |mut stream| async move {
                request(&mut *stream).await;
                stream.write_all(OK.as_bytes()).await.unwrap();
                stream.flush().await.unwrap();
                end_of(&mut *stream).await
            })
            .await;
            let rig = Rig::new(Some(server.address), &authority);
            let reply = rig.send(rig.job().await, body).await;
            assert_eq!((reply.end, &*reply.body), (Heard::Whole, &b"ok"[..]));
            let ended = server.did.await.unwrap();
            assert_eq!(ended, ErrorKind::UnexpectedEof, "{} bytes", body.len());
        }
    });
}

/// Nothing is sent to one that TLS is not spoken with, and nothing is left.
#[test]
fn an_upstream_that_does_not_shake_hands_is_reset() {
    run(async {
        let authority = Authority::new();
        for (says, why) in [
            (&b""[..], TellerRefusal::Timeout),
            (
                b"HTTP/1.1 400 Bad Request\r\n\r\n",
                TellerRefusal::TlsFailed,
            ),
        ] {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let address = listener.local_addr().unwrap();
            let rig = Rig::new(Some(address), &authority);
            let job = with(rig.job().await, |job| job.limits.timeout_ms = 400);
            let mut client = rig.connect();
            client.say(job).await;
            client.say(Flow::End).await;
            let (mut stream, _) = listener.accept().await.unwrap();
            stream.write_all(says).await.unwrap();
            assert_eq!(client.hear_refusal().await, (why, false));
            gone(address.port(), Duration::from_secs(1)).await;
            assert_eq!(end_of(&mut stream).await, ErrorKind::ConnectionReset);
        }
    });
}

/// An upstream may answer whole, and never take the request.
#[test]
fn an_upstream_that_answers_and_does_not_take_the_request_is_reset() {
    run(async {
        let authority = Authority::new();
        let looked = Arc::new(tokio::sync::Notify::new());
        let look = looked.clone();
        let server = upstream(&authority, "api.openai.com", move |mut stream| {
            let look = look.clone();
            async move {
                stream.write_all(OK.as_bytes()).await.unwrap();
                stream.flush().await.unwrap();
                look.notified().await;
                end_of(&mut *stream).await
            }
        });
        let server = server.await;
        let rig = Rig::new(Some(server.address), &authority);
        let reply = rig.send(rig.job().await, &vec![b'x'; LONG]).await;
        assert_eq!(reply.end, Heard::Whole);
        gone(server.address.port(), Duration::from_secs(5)).await;
        looked.notify_one();
        assert_eq!(server.did.await.unwrap(), ErrorKind::ConnectionReset);
    });
}

/// Waits until the kernel has nothing to `port` any more, for `within` at
/// most: far sooner than it gives up by itself on what nobody takes.
pub(super) async fn gone(port: u16, within: Duration) {
    let began = std::time::Instant::now();
    while held(port) != (0, 0) {
        let left = held(port);
        assert!(began.elapsed() < within, "{left:?}");
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
}

/// What the kernel takes whole for an upstream that takes none of it.
const SHORT: usize = 48 * 1024;

/// An upstream with next to no room, that answers once the kernel has all of
/// a request of `SHORT` bytes for it, and how it goes on after that.
async fn narrow<T: Send + 'static, F: Future<Output = T> + Send + 'static>(
    authority: &Authority,
    goes_on: impl FnOnce(Box<dyn Stream>) -> F + Send + 'static,
) -> (SocketAddr, tokio::task::JoinHandle<T>) {
    let socket = tokio::net::TcpSocket::new_v4().unwrap();
    socket.set_recv_buffer_size(2 * 1024).unwrap();
    socket.bind(SocketAddr::from(([127, 0, 0, 1], 0))).unwrap();
    let listener = socket.listen(1).unwrap();
    let address = listener.local_addr().unwrap();
    let acceptor = TlsAcceptor::from(Arc::new(authority.server("api.openai.com")));
    let did = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let mut stream = acceptor.accept(stream).await.unwrap();
        while held(address.port()).1 < SHORT as u64 * 3 / 4 {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        stream.write_all(OK.as_bytes()).await.unwrap();
        stream.flush().await.unwrap();
        goes_on(Box::new(stream)).await
    });
    (address, did)
}

/// It has answered whole, so nobody is let go of early, and what was sent to
/// it is in the kernel alone.
#[test]
fn what_an_upstream_that_answered_never_takes_is_given_up_on() {
    run(async {
        let authority = Authority::new();
        let keeps = |stream| async move {
            let _kept = stream;
            std::future::pending::<()>().await;
        };
        let (address, _) = narrow(&authority, keeps).await;
        let rig = Rig::new(Some(address), &authority);
        let reply = rig.send(rig.job().await, &[b'x'; SHORT]).await;
        assert_eq!((reply.end, &*reply.body), (Heard::Whole, &b"ok"[..]));
        // It is closed as any other is, and not at once.
        tokio::time::sleep(Duration::from_millis(500)).await;
        let (count, bytes) = held(address.port());
        assert!(count == 1 && bytes > 0, "{count} of {bytes} bytes");
        gone(address.port(), Duration::from_secs(12)).await;
    });
}

/// However long that takes it, as long as it takes some: far longer than one
/// that takes nothing has.
#[test]
fn an_upstream_that_answered_has_the_rest_of_the_request_as_it_takes_it() {
    run(async {
        let authority = Authority::new();
        let (address, did) = narrow(&authority, |mut stream| async move {
            let (began, mut taken, mut bytes) = (std::time::Instant::now(), 0, [0; 2 * 1024]);
            loop {
                match stream.read(&mut bytes).await {
                    Ok(0) => return (taken, None, began.elapsed()),
                    Ok(read) => taken += read,
                    Err(why) if why.kind() == ErrorKind::UnexpectedEof => {
                        return (taken, None, began.elapsed());
                    }
                    Err(why) => return (taken, Some(why.kind()), began.elapsed()),
                }
                tokio::time::sleep(Duration::from_millis(500)).await;
            }
        })
        .await;
        let rig = Rig::new(Some(address), &authority);
        let reply = rig.send(rig.job().await, &[b'x'; SHORT]).await;
        assert_eq!(reply.end, Heard::Whole);
        let (taken, broke, took) = did.await.unwrap();
        assert_eq!(broke, None, "after {taken} bytes");
        assert!(taken > SHORT, "{taken} bytes");
        assert!(took > Duration::from_secs(11), "{took:?}");
    });
}

/// An upstream that takes nothing, asked again and again by whoever gives up
/// on it: half of them have waited for as long as they said, and half are
/// gone before that.
#[test]
fn uploads_that_were_given_up_on_leave_nothing_in_the_kernel() {
    const AT_ONCE: usize = 12;
    run_within(Duration::from_secs(60), async {
        let authority = Authority::new();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let acceptor = TlsAcceptor::from(Arc::new(authority.server("api.openai.com")));
        tokio::spawn(async move {
            // It keeps each, and reads none.
            let mut kept = Vec::new();
            while let Ok((stream, _)) = listener.accept().await {
                kept.push(acceptor.accept(stream).await.unwrap());
            }
        });
        let rig = Rig::new(Some(address), &authority);
        let job = with(rig.job().await, |job| {
            job.limits.request_bytes = LONG as u64;
            job.limits.timeout_ms = 900;
        });
        for wave in 0..4 {
            let mut clients = Vec::new();
            for _ in 0..AT_ONCE {
                let mut client = rig.connect();
                client.say(job.clone()).await;
                clients.push(client);
            }
            // Each sends for as long as somebody takes it from the teller.
            for client in &mut clients {
                let soon = Duration::from_millis(30);
                let sends = client.send(&[b'x'; LONG / 8]);
                assert!(tokio::time::timeout(soon, sends).await.is_err());
            }
            let (count, bytes) = held(address.port());
            assert_eq!(count, AT_ONCE, "in wave {wave}");
            assert!(bytes > 0, "somebody took it");
            let waits = clients.split_off(AT_ONCE / 2);
            drop(clients);
            for mut client in waits {
                let (why, sent) = client.hear_refusal().await;
                assert_eq!((why, sent), (TellerRefusal::Timeout, true));
            }
            gone(address.port(), Duration::from_secs(5)).await;
        }
    });
}
