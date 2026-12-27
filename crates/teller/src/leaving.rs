// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A connection whose upstream has answered whole and may not have all of the
//! request yet. The rest is in the kernel, which is the teller's own memory,
//! and is there for as long as the upstream takes some of it.
//!
//! The kernel's own bound (`TCP_USER_TIMEOUT`) is no such rule: it runs from
//! when an upstream first had no room, and may end one that has taken some all
//! along. So the job stays with the connection until it is over, and asks the
//! kernel how much is left (`sock_diag(7)`, of this one socket). Where nobody
//! stays, or nobody can be asked, the kernel's bound is the one there is.

use std::io;
use std::net::{IpAddr, SocketAddr};
use std::os::fd::{AsFd, OwnedFd};
use std::time::Duration;

use rustix::net::{
    AddressFamily, RecvFlags, SendFlags, Shutdown, SocketFlags, SocketType, netlink, sockopt,
};
use tokio::net::TcpStream;
use tokio::sync::mpsc;
use tokio::time::{Instant, sleep};

/// How long an upstream has.
#[derive(Debug, Clone, Copy)]
struct Bounds {
    /// While it takes nothing: a lost packet or two are sent again in less.
    untaken: Duration,
    /// In all, however little it takes at a time. What is left for it is no
    /// more than the kernel holds of one request (`http::UNSENT_BYTES`), and
    /// its job is one of the few there may be until then.
    in_all: Duration,
    /// Between two looks.
    look: Duration,
}

const BOUNDS: Bounds = Bounds {
    untaken: Duration::from_secs(5),
    in_all: Duration::from_secs(60),
    look: Duration::from_millis(100),
};

/// Where a job's connections go as they end.
#[derive(Debug, Clone)]
pub(crate) struct Leave(mpsc::UnboundedSender<Leaving>);

/// Those that did.
#[derive(Debug)]
pub(crate) struct Left(mpsc::UnboundedReceiver<Leaving>);

/// For the connections of one job.
pub(crate) fn of_a_job() -> (Leave, Left) {
    let (leave, left) = mpsc::unbounded_channel();
    (Leave(leave), Left(left))
}

impl Leave {
    /// Takes over `stream`, which its owner drops next. One that nobody waits
    /// for, or that there is no second handle to, has the kernel's bound.
    pub(crate) fn take(&self, stream: &TcpStream) {
        bound(stream);
        // One without its two addresses is over already.
        if let (Ok(own), Ok(other)) = (stream.local_addr(), stream.peer_addr())
            && let Ok(socket) = stream.as_fd().try_clone_to_owned()
        {
            let _ = self.0.send(Leaving { socket, own, other });
        }
    }
}

impl Left {
    /// Stays until each connection of the job is over. Every `Leave` of it is
    /// to be gone, or this waits for the connection that has one.
    pub(crate) async fn over(mut self) {
        while let Some(leaving) = self.0.recv().await {
            leaving.over(BOUNDS).await;
        }
    }
}

/// The least there is: the kernel ends it by itself some time after nobody
/// here does.
fn bound(socket: impl AsFd) {
    let ms = u32::try_from(BOUNDS.untaken.as_millis()).unwrap_or(u32::MAX);
    // It does not fail for a socket that is open.
    let _ = sockopt::set_tcp_user_timeout(socket, ms);
}

/// One that has ended here, all but its socket.
#[derive(Debug)]
struct Leaving {
    socket: OwnedFd,
    own: SocketAddr,
    other: SocketAddr,
}

impl Drop for Leaving {
    fn drop(&mut self) {
        bound(&self.socket);
    }
}

impl Leaving {
    /// Says that nothing more comes, and stays while some of what did is
    /// taken. One that is given up on is reset, and nothing of it is left.
    async fn over(self, bounds: Bounds) {
        let Ok(mut left @ 1..) = self.untaken() else {
            return;
        };
        // The bound here is the nearer one, and is of what it says.
        if sockopt::set_tcp_user_timeout(&self.socket, 0).is_err()
            || rustix::net::shutdown(&self.socket, Shutdown::Write).is_err()
        {
            return;
        }
        let began = Instant::now();
        let mut taken = began;
        while taken.elapsed() < bounds.untaken && began.elapsed() < bounds.in_all {
            sleep(bounds.look).await;
            let now = match self.untaken() {
                Ok(now @ 1..) => now,
                Ok(0) | Err(_) => return,
            };
            // What says that nothing more comes is counted as one more.
            if now < left {
                taken = Instant::now();
            }
            left = now;
        }
        let _ = sockopt::set_socket_linger(&self.socket, Some(Duration::ZERO));
    }

    /// How many bytes the kernel holds that the other end has not said it has.
    /// There are none of a connection that is over.
    fn untaken(&self) -> io::Result<u32> {
        let asks = rustix::net::socket_with(
            AddressFamily::NETLINK,
            SocketType::RAW,
            SocketFlags::CLOEXEC,
            Some(netlink::SOCK_DIAG),
        )?;
        rustix::net::send(&asks, &question(self.own, self.other), SendFlags::empty())?;
        let mut answer = [0; ANSWER_BYTES];
        // It is there once the question was sent.
        let (read, _) = rustix::net::recv(&asks, &mut answer[..], RecvFlags::DONTWAIT)?;
        let own = rustix::fs::fstat(&self.socket)?.st_ino;
        match read_answer(&answer[..read]) {
            Some(Told::Holds { inode, untaken }) if u64::from(inode) == own => Ok(untaken),
            // Another one has its addresses, or none has.
            Some(Told::Holds { .. } | Told::Nobody) => Ok(0),
            None => Err(io::ErrorKind::InvalidData.into()),
        }
    }
}

// What is said over a `sock_diag` socket: `struct nlmsghdr` (linux/netlink.h),
// and behind it `struct inet_diag_req_v2` one way and `struct inet_diag_msg`
// or `struct nlmsgerr` the other (linux/inet_diag.h). Numbers are the
// machine's own, and ports and addresses the network's.
const HEAD_BYTES: usize = 16;
const QUESTION_BYTES: usize = HEAD_BYTES + 56;
/// More than either answer has.
const ANSWER_BYTES: usize = 1024;
const NLMSG_ERROR: u16 = 2;
const SOCK_DIAG_BY_FAMILY: u16 = 20;
const NLM_F_REQUEST: u16 = 1;
const IPPROTO_TCP: u8 = 6;
const ENOENT: i32 = 2;
/// Where an `inet_diag_msg` has `idiag_wqueue` and `idiag_inode`.
const WQUEUE_AT: usize = HEAD_BYTES + 60;
const INODE_AT: usize = HEAD_BYTES + 68;

#[derive(Debug, PartialEq, Eq)]
enum Told {
    Holds { inode: u32, untaken: u32 },
    Nobody,
}

/// Asks of the one TCP socket between `own` and `other`.
fn question(own: SocketAddr, other: SocketAddr) -> Vec<u8> {
    let family = match own {
        SocketAddr::V4(_) => AddressFamily::INET,
        SocketAddr::V6(_) => AddressFamily::INET6,
    };
    let mut asked = Vec::with_capacity(QUESTION_BYTES);
    asked.extend((QUESTION_BYTES as u32).to_ne_bytes());
    asked.extend(SOCK_DIAG_BY_FAMILY.to_ne_bytes());
    asked.extend(NLM_F_REQUEST.to_ne_bytes());
    // Its number, and whose it is.
    asked.extend([0; 8]);
    // Nothing beside the message itself, and in whatever state.
    asked.extend([family.as_raw() as u8, IPPROTO_TCP, 0, 0]);
    asked.extend(u32::MAX.to_ne_bytes());
    asked.extend(own.port().to_be_bytes());
    asked.extend(other.port().to_be_bytes());
    for end in [own, other] {
        let mut address = [0; 16];
        match end.ip() {
            IpAddr::V4(ip) => address[..4].copy_from_slice(&ip.octets()),
            IpAddr::V6(ip) => address = ip.octets(),
        }
        asked.extend(address);
    }
    // At any interface, and by no cookie.
    asked.extend(0_u32.to_ne_bytes());
    asked.extend([u8::MAX; 8]);
    asked
}

fn read_answer(answer: &[u8]) -> Option<Told> {
    fn number(answer: &[u8], at: usize) -> Option<u32> {
        let bytes = answer.get(at..)?.first_chunk()?;
        Some(u32::from_ne_bytes(*bytes))
    }
    let kind = u16::from_ne_bytes(*answer.get(4..)?.first_chunk()?);
    match kind {
        SOCK_DIAG_BY_FAMILY => Some(Told::Holds {
            inode: number(answer, INODE_AT)?,
            untaken: number(answer, WQUEUE_AT)?,
        }),
        NLMSG_ERROR => {
            let why = number(answer, HEAD_BYTES)?.cast_signed();
            (why == -ENOENT).then_some(Told::Nobody)
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use tokio::io::AsyncReadExt as _;
    use tokio::net::TcpListener;

    use super::*;

    const SHORT: Bounds = Bounds {
        untaken: Duration::from_millis(400),
        in_all: Duration::from_millis(1_600),
        look: Duration::from_millis(10),
    };
    const SENT: usize = 48 * 1024;

    fn run(test: impl Future<Output = ()>) {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build();
        runtime.unwrap().block_on(async {
            let ends = tokio::time::timeout(Duration::from_secs(20), test);
            ends.await.expect("the test ends");
        });
    }

    /// A connection with `SENT` bytes for its other end, which has next to no
    /// room, as its owner lets go of it.
    async fn leaving(at: &str) -> (Leaving, TcpStream) {
        let at: SocketAddr = at.parse().unwrap();
        let socket = if at.is_ipv4() {
            tokio::net::TcpSocket::new_v4()
        } else {
            tokio::net::TcpSocket::new_v6()
        };
        let socket = socket.unwrap();
        socket.set_recv_buffer_size(2 * 1024).unwrap();
        socket.bind(at).unwrap();
        let listener: TcpListener = socket.listen(1).unwrap();
        let stream = TcpStream::connect(listener.local_addr().unwrap());
        let stream = stream.await.unwrap();
        let (other, _) = listener.accept().await.unwrap();
        assert_eq!(stream.try_write(&[b'x'; SENT]).unwrap(), SENT);
        let (leave, mut left) = of_a_job();
        leave.take(&stream);
        drop(stream);
        (left.0.recv().await.unwrap(), other)
    }

    /// What `other` reads from now on, a little each `rests`, and how its
    /// connection ends.
    async fn reads(mut other: TcpStream, rests: Duration) -> (usize, io::Result<()>) {
        let (mut read, mut bytes) = (0, [0; 2 * 1024]);
        loop {
            match other.read(&mut bytes).await {
                Ok(0) => return (read, Ok(())),
                Ok(more) => read += more,
                Err(why) => return (read, Err(why)),
            }
            sleep(rests).await;
        }
    }

    #[test]
    fn what_is_untaken_is_what_the_other_end_did_not_say_it_has() {
        run(async {
            for at in ["127.0.0.1:0", "[::1]:0"] {
                let (leaving, mut other) = leaving(at).await;
                let before = leaving.untaken().unwrap() as usize;
                assert!(before > SENT / 2 && before < SENT, "{before} bytes");
                let mut bytes = vec![0; SENT];
                other.read_exact(&mut bytes).await.unwrap();
                while leaving.untaken().unwrap() > 0 {
                    sleep(SHORT.look).await;
                }
                // Of one that is gone there is nothing, and nothing of it is
                // told of another that has its place.
                other.set_zero_linger().unwrap();
                drop(other);
                while rustix::net::sockopt::socket_error(&leaving.socket)
                    .unwrap()
                    .is_ok()
                {
                    sleep(SHORT.look).await;
                }
                assert_eq!(leaving.untaken().unwrap(), 0);
            }
        });
    }

    /// In all it takes longer than one that takes nothing has.
    #[test]
    fn one_that_takes_a_little_at_a_time_has_all_of_it() {
        run(async {
            let (leaving, other) = leaving("127.0.0.1:0").await;
            let began = Instant::now();
            let rests = Duration::from_millis(30);
            let ((), (read, end)) = tokio::join!(leaving.over(SHORT), reads(other, rests));
            assert_eq!((read, end.map_err(|why| why.kind())), (SENT, Ok(())));
            assert!(began.elapsed() > SHORT.untaken);
        });
    }

    #[test]
    fn one_that_takes_no_more_is_reset_that_long_after_it_last_did() {
        run(async {
            for takes in [0, SENT / 2] {
                let (leaving, mut other) = leaving("127.0.0.1:0").await;
                let some = async {
                    other.read_exact(&mut vec![0; takes]).await.unwrap();
                    Instant::now()
                };
                let (ended, last) = tokio::join!(
                    async {
                        leaving.over(SHORT).await;
                        Instant::now()
                    },
                    some
                );
                let had = ended - last;
                assert!(had > SHORT.untaken / 2 && had < SHORT.in_all, "{had:?}");
                let (_, end) = reads(other, Duration::ZERO).await;
                assert_eq!(end.unwrap_err().kind(), io::ErrorKind::ConnectionReset);
            }
        });
    }

    /// Whoever keeps a connection by taking next to nothing has it no longer
    /// than any may.
    #[test]
    fn one_that_never_has_done_is_reset_in_the_end() {
        run(async {
            let (leaving, other) = leaving("127.0.0.1:0").await;
            let began = Instant::now();
            let rests = Duration::from_millis(150);
            let (took, (read, end)) = tokio::join!(
                async {
                    leaving.over(SHORT).await;
                    began.elapsed()
                },
                reads(other, rests)
            );
            assert!(took >= SHORT.in_all && took < SHORT.in_all * 2, "{took:?}");
            assert!(read < SENT, "{read} bytes");
            assert_eq!(end.unwrap_err().kind(), io::ErrorKind::ConnectionReset);
        });
    }

    #[test]
    fn an_answer_that_is_none_says_nothing() {
        let told = |kind: u16, numbers: &[(usize, u32)]| {
            let mut answer = vec![0; HEAD_BYTES + 72];
            answer[4..6].copy_from_slice(&kind.to_ne_bytes());
            for (at, number) in numbers {
                answer[*at..at + 4].copy_from_slice(&number.to_ne_bytes());
            }
            answer
        };
        let holds = told(SOCK_DIAG_BY_FAMILY, &[(WQUEUE_AT, 7), (INODE_AT, 9)]);
        let read = Told::Holds {
            inode: 9,
            untaken: 7,
        };
        assert_eq!(read_answer(&holds), Some(read));
        for short in 0..holds.len() {
            assert_eq!(read_answer(&holds[..short]), None, "{short} bytes");
        }
        let error = |why: i32| told(NLMSG_ERROR, &[(HEAD_BYTES, why.cast_unsigned())]);
        assert_eq!(read_answer(&error(-ENOENT)), Some(Told::Nobody));
        assert_eq!(read_answer(&error(-1)), None);
        assert_eq!(read_answer(&told(3, &[])), None);
    }
}
