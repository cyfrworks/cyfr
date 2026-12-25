// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The stub home over real connections: how long it waits for whoever is at
//! the other end, what it takes in pieces, and that it is gone when it is
//! closed, whoever still holds on to it.

use std::io::{Read, Write};
use std::net::TcpStream;
use std::time::{Duration, Instant};

use contracts_gen::stub_home::sync::{FromHome, FromKernel, Hello, Pong};
use contracts_gen::stub_home::websocket::Incoming;
use contracts_gen::stub_home::{MAX_UNANSWERED, Pace, StubHome};

use crate::support::{As, Http, Kernel, root};

fn home() -> StubHome {
    StubHome::read(&root()).unwrap()
}

/// Whether nothing more comes over `stream`, which waits for no more than it
/// is let.
fn is_over(mut stream: TcpStream) -> bool {
    stream
        .set_read_timeout(Some(Duration::from_secs(10)))
        .unwrap();
    let mut rest = Vec::new();
    // Cut off is over too.
    stream.read_to_end(&mut rest).is_ok_and(|_| rest.is_empty()) || rest.is_empty()
}

/// Every way there is to hold on: a connection kept for the next request, one
/// with half a request, one that said nothing, a socket whose kernel does not
/// read, and one that never says hello.
#[test]
fn a_home_that_closes_waits_for_nobody() {
    let home = home();
    let began = Instant::now();
    let (kept, half, silent, mut kernel, hushed) = home
        .while_served(|host| {
            let mut kept = Http::connects(host);
            assert_eq!(kept.asks(As::Key, "GET /nothing", &[], "").status, 404);
            let mut half = TcpStream::connect(host).unwrap();
            half.write_all(b"POST /mcp HTTP/1.1\r\nhost: a\r\ncontent-length: 9\r\n\r\n{")
                .unwrap();
            let silent = TcpStream::connect(host).unwrap();
            let mut kernel = Kernel::connects(host, As::Person);
            assert!(matches!(kernel.frame(), FromHome::Ready(_)));
            let hushed = Kernel::opens(host, As::Person);
            (kept, half, silent, kernel, hushed)
        })
        .unwrap();
    let took = began.elapsed();
    assert!(took < Duration::from_secs(3), "{took:?}");
    // Each was hung up on, and a kernel was told why.
    assert_eq!(kernel.next(), Some(Incoming::Close(Some(1001))));
    assert_eq!(kernel.next(), None);
    for stream in [kept.from.into_inner(), half, silent] {
        assert!(is_over(stream));
    }
    drop(hushed);
}

/// The home closes when the work under it fails, too.
#[test]
fn a_home_closes_however_the_work_ends() {
    let home = home();
    let mut kept = None;
    let began = Instant::now();
    let ended = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        home.while_served(|host| {
            kept = Some(TcpStream::connect(host).unwrap());
            std::panic::resume_unwind(Box::new("the work failed"));
        })
    }));
    assert!(ended.is_err() && kept.is_some());
    assert!(began.elapsed() < Duration::from_secs(3));
}

/// A pace a test can wait for, and a busy machine can keep.
const EVERY: Duration = Duration::from_millis(250);

#[test]
fn a_kernel_that_nothing_is_heard_of_is_given_up_in_time() {
    let home = home();
    home.waits(Pace {
        hello: Duration::from_secs(10),
        ping: EVERY,
    });
    let served = home.while_served(|host| {
        let mut kernel = Kernel::connects(host, As::Person);
        assert!(matches!(kernel.frame(), FromHome::Ready(_)));
        // For as long as it answers it is asked again.
        let mut last = Instant::now();
        for _ in 0..3 {
            assert!(matches!(kernel.frame(), FromHome::Ping(_)));
            last = Instant::now();
            kernel.says(&FromKernel::Pong(Pong::of()));
        }
        let mut asked = 0;
        while let Some(incoming) = kernel.next() {
            assert_eq!(incoming, Incoming::Text(r#"{"t":"ping"}"#.to_owned()));
            asked += 1;
        }
        // Not before its time, and asked in between: once each time but the
        // last, or less often where this machine had no time for it.
        assert!(last.elapsed() >= EVERY * MAX_UNANSWERED);
        assert!((1..MAX_UNANSWERED).contains(&asked), "{asked}");
    });
    served.unwrap();
    // As it is by default: every five seconds, and given up after fifteen.
    let pace = Pace::default();
    assert_eq!(pace.ping, Duration::from_secs(5));
    assert_eq!(pace.ping * MAX_UNANSWERED, Duration::from_secs(15));
}

#[test]
fn a_socket_that_never_says_hello_is_closed() {
    let home = home();
    home.waits(Pace {
        hello: EVERY,
        ping: Duration::from_secs(5),
    });
    let served = home.while_served(|host| {
        let mut kernel = Kernel::opens(host, As::Person);
        assert_eq!(kernel.next(), Some(Incoming::Close(Some(1002))));
        // One that did may be as quiet as it likes.
        let mut kernel = Kernel::connects(host, As::Person);
        assert!(matches!(kernel.frame(), FromHome::Ready(_)));
        std::thread::sleep(EVERY + EVERY / 2);
        kernel.says(&FromKernel::Hello(Hello::of(1, None)));
        assert_eq!(kernel.next(), Some(Incoming::Close(Some(1002))));
    });
    served.unwrap();
}

/// A message in two pieces with a ping between them, as any client may send
/// one: the ping is answered, and the message is read whole.
#[test]
fn a_message_in_pieces_is_heard_whole() {
    let home = home();
    let served = home.while_served(|host| {
        let mut kernel = Kernel::connects(host, As::Person);
        assert!(matches!(kernel.frame(), FromHome::Ready(_)));
        let call = r#"{"t":"call","id":1,"op":"message.gone","args":{},"idem":"k"}"#;
        let (first, last) = call.as_bytes().split_at(17);
        // Masked with nothing, which is a mask.
        for (head, piece) in [(0x01, first), (0x89, &b"there?"[..]), (0x80, last)] {
            let length = u8::try_from(piece.len()).unwrap();
            let frame = [&[head, 0x80 | length, 0, 0, 0, 0][..], piece].concat();
            kernel.wire().write_all(&frame).unwrap();
        }
        assert_eq!(kernel.next(), Some(Incoming::Pong));
        let FromHome::Ret(ret) = kernel.frame() else {
            panic!("a call is answered with a ret")
        };
        assert_eq!(
            (ret.id, ret.refusal.unwrap().reason.as_str()),
            (1, "not_offered_here")
        );
    });
    served.unwrap();
}
