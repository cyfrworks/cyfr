// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The connections whose upstream has answered whole and may not have all of
//! the request yet. The rest is in the kernel, which is the teller's own
//! memory, and is there for as long as the upstream takes some of it.
//!
//! The kernel's own bound (`TCP_USER_TIMEOUT`) is no such rule: it runs from
//! when an upstream first had no room, and may end one that has taken some all
//! along. So a few at once are stayed with until they are over, and the kernel
//! is asked how much is left (`sock_diag(7)`, of the one socket). They are no
//! job's any more: they take none of the places there are for jobs, and keep
//! no teller from forgetting its keys. Where there is no place, nobody to stay
//! or nobody to ask, the kernel's bound is the one there is.

use std::io;
use std::net::{IpAddr, SocketAddr};
use std::os::fd::{AsFd, OwnedFd};
use std::sync::Arc;
use std::time::Duration;

use rustix::net::{
    AddressFamily, RecvFlags, SendFlags, Shutdown, SocketFlags, SocketType, netlink, sockopt,
};
use tokio::net::TcpStream;
use tokio::sync::{OwnedSemaphorePermit, Semaphore, mpsc};
use tokio::time::{Instant, sleep_until};

/// The most that are stayed with at once, whoever's they are: what the kernel
/// holds of a request (`http::UNSENT_BYTES`), so many times.
const MAX_LEAVING: usize = 64;

/// How long an upstream has.
#[derive(Debug, Clone, Copy)]
struct Bounds {
    /// While it takes nothing: a lost packet or two are sent again in less.
    untaken: Duration,
    /// In all, however little it takes at a time.
    in_all: Duration,
    /// Until the first look. Each is twice as far from the last as that was,
    /// and no more than `FARTHEST` of these.
    look: Duration,
}

const FARTHEST: u32 = 5;

const BOUNDS: Bounds = Bounds {
    untaken: Duration::from_secs(5),
    in_all: Duration::from_secs(60),
    look: Duration::from_millis(100),
};

/// Where a connection goes as it ends.
#[derive(Debug, Clone)]
pub(crate) struct Leave {
    to: mpsc::UnboundedSender<Leaving>,
    places: Arc<Semaphore>,
}

/// Those that went there.
#[derive(Debug)]
pub(crate) struct Left {
    from: mpsc::UnboundedReceiver<Leaving>,
    asks: Asks,
}

/// For the connections of one teller.
pub(crate) fn places() -> (Leave, Left) {
    // No more are ever sent than there are places.
    let (to, from) = mpsc::unbounded_channel();
    let places = Arc::new(Semaphore::new(MAX_LEAVING));
    (
        Leave { to, places },
        Left {
            from,
            asks: Asks(None, 0),
        },
    )
}

impl Leave {
    /// Takes over `stream`, which its owner drops next, if there is a place.
    /// The kernel's bound is on it either way.
    pub(crate) fn take(&self, stream: &TcpStream) {
        bound(stream);
        let Ok(place) = self.places.clone().try_acquire_owned() else {
            return;
        };
        // One without its two addresses is over already.
        if let (Ok(own), Ok(other)) = (stream.local_addr(), stream.peer_addr())
            && let Ok(inode) = rustix::fs::fstat(stream).map(|stat| stat.st_ino)
            && let Ok(socket) = stream.as_fd().try_clone_to_owned()
        {
            let _ = self.to.send(Leaving {
                socket,
                inode,
                own,
                other,
                _place: place,
            });
        }
    }
}

impl Left {
    /// Stays with every connection that comes until it is over, and is done
    /// once no more can come.
    pub(crate) async fn over(self) {
        self.within(BOUNDS).await;
    }

    async fn within(mut self, bounds: Bounds) {
        let mut all: Vec<Staying> = Vec::new();
        let mut may_come = true;
        loop {
            let next = all.iter().map(|it| it.looks_at).min();
            tokio::select! {
                leaving = self.from.recv(), if may_come => match leaving {
                    Some(leaving) => all.extend(Staying::with(leaving, &mut self.asks, bounds)),
                    None => may_come = false,
                },
                () = sleep_until(next.unwrap_or_else(Instant::now)), if next.is_some() => {
                    let now = Instant::now();
                    let asks = &mut self.asks;
                    all.retain_mut(|it| it.looks_at > now || it.goes_on(asks, bounds));
                }
                else => return,
            }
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
    inode: u64,
    own: SocketAddr,
    other: SocketAddr,
    _place: OwnedSemaphorePermit,
}

impl Drop for Leaving {
    fn drop(&mut self) {
        bound(&self.socket);
    }
}

/// One that is stayed with.
struct Staying {
    of: Leaving,
    /// The least that was left for it so far.
    left: u32,
    began: Instant,
    /// When it last had taken some.
    taken: Instant,
    looks_at: Instant,
    /// How far that is from the look before.
    apart: Duration,
}

impl Staying {
    /// Says that nothing more comes. There is nothing to stay with where the
    /// other end has it all, or where the kernel does not say.
    fn with(of: Leaving, asks: &mut Asks, bounds: Bounds) -> Option<Self> {
        let left = asks.untaken(&of).ok().filter(|left| *left > 0)?;
        // The bound here is the nearer one, and is of what it says.
        sockopt::set_tcp_user_timeout(&of.socket, 0).ok()?;
        rustix::net::shutdown(&of.socket, Shutdown::Write).ok()?;
        let now = Instant::now();
        Some(Self {
            of,
            left,
            began: now,
            taken: now,
            looks_at: now + bounds.look,
            apart: bounds.look,
        })
    }

    /// Whether it is stayed with after this look. One that is given up on is
    /// reset, and nothing of it is left.
    fn goes_on(&mut self, asks: &mut Asks, bounds: Bounds) -> bool {
        let Ok(left @ 1..) = asks.untaken(&self.of) else {
            return false;
        };
        let now = Instant::now();
        // What says that nothing more comes is counted as one more.
        if left < self.left {
            (self.left, self.taken) = (left, now);
        }
        if now - self.taken >= bounds.untaken || now - self.began >= bounds.in_all {
            let _ = sockopt::set_socket_linger(&self.of.socket, Some(Duration::ZERO));
            return false;
        }
        self.apart = (self.apart * 2).min(bounds.look * FARTHEST);
        self.looks_at = now + self.apart;
        true
    }
}

/// Whom the kernel is asked by: one socket for them all, and how many
/// questions there were. One that failed is not asked by again.
#[derive(Debug)]
struct Asks(Option<OwnedFd>, u32);

impl Asks {
    /// How many bytes the kernel holds that the other end has not said it has.
    /// There are none of a connection that is over.
    fn untaken(&mut self, of: &Leaving) -> io::Result<u32> {
        let by = match self.0.take() {
            Some(by) => by,
            None => rustix::net::socket_with(
                AddressFamily::NETLINK,
                SocketType::RAW,
                SocketFlags::CLOEXEC,
                Some(netlink::SOCK_DIAG),
            )?,
        };
        self.1 = self.1.wrapping_add(1);
        let asked = question(self.1, of.own, of.other);
        rustix::net::send(&by, &asked, SendFlags::empty())?;
        let mut answer = [0; ANSWER_BYTES];
        // It is there once the question was sent.
        let (read, _) = rustix::net::recv(&by, &mut answer[..], RecvFlags::DONTWAIT)?;
        let told = read_answer(self.1, &answer[..read]).ok_or(io::ErrorKind::InvalidData)?;
        self.0 = Some(by);
        Ok(match told {
            Told::Holds { inode, untaken } if u64::from(inode) == of.inode => untaken,
            // Another one has its addresses, or none has.
            Told::Holds { .. } | Told::Nobody => 0,
        })
    }
}

// What is said over a `sock_diag` socket: `struct nlmsghdr` (linux/netlink.h),
// and behind it `struct inet_diag_req_v2` one way and `struct inet_diag_msg`
// or `struct nlmsgerr` the other (linux/inet_diag.h). Numbers are the
// machine's own, and ports and addresses the network's.
const HEAD_BYTES: usize = 16;
const HOLDS_BYTES: usize = HEAD_BYTES + 72;
const ERROR_BYTES: usize = HEAD_BYTES + 4;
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

/// Asks of the one TCP socket between `own` and `other`, as question `number`.
fn question(number: u32, own: SocketAddr, other: SocketAddr) -> Vec<u8> {
    let family = match own {
        SocketAddr::V4(_) => AddressFamily::INET,
        SocketAddr::V6(_) => AddressFamily::INET6,
    };
    let mut asked = Vec::with_capacity(QUESTION_BYTES);
    asked.extend((QUESTION_BYTES as u32).to_ne_bytes());
    asked.extend(SOCK_DIAG_BY_FAMILY.to_ne_bytes());
    asked.extend(NLM_F_REQUEST.to_ne_bytes());
    asked.extend(number.to_ne_bytes());
    // Whose it is, which the kernel knows.
    asked.extend([0; 4]);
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

/// What `answer` says to question `asked`: nothing where it is to another, or
/// is not as long as it says or as such an answer is.
fn read_answer(asked: u32, answer: &[u8]) -> Option<Told> {
    fn number(answer: &[u8], at: usize) -> Option<u32> {
        let bytes = answer.get(at..)?.first_chunk()?;
        Some(u32::from_ne_bytes(*bytes))
    }
    let length = usize::try_from(number(answer, 0)?).ok()?;
    let answer = answer.get(..length)?;
    let kind = u16::from_ne_bytes(*answer.get(4..)?.first_chunk()?);
    if number(answer, 8)? != asked {
        return None;
    }
    match kind {
        SOCK_DIAG_BY_FAMILY if length >= HOLDS_BYTES => Some(Told::Holds {
            inode: number(answer, INODE_AT)?,
            untaken: number(answer, WQUEUE_AT)?,
        }),
        NLMSG_ERROR if length >= ERROR_BYTES => {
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
    use tokio::time::sleep;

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
    /// room.
    async fn connection(at: &str) -> (TcpStream, TcpStream) {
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
        (stream, other)
    }

    /// `many` of them as their owner lets go of them, with nobody else to
    /// come, and the other end of each.
    async fn left(many: usize) -> (Left, Vec<TcpStream>) {
        let (leave, left) = places();
        let mut others = Vec::new();
        for _ in 0..many {
            let (stream, other) = connection("127.0.0.1:0").await;
            leave.take(&stream);
            others.push(other);
        }
        (left, others)
    }

    /// What `other` reads from now on, a little each `rests`, and how its
    /// connection ends.
    async fn reads(mut other: TcpStream, rests: Duration) -> (usize, Result<(), io::ErrorKind>) {
        let (mut read, mut bytes) = (0, [0; 2 * 1024]);
        loop {
            match other.read(&mut bytes).await {
                Ok(0) => return (read, Ok(())),
                Ok(more) => read += more,
                Err(why) => return (read, Err(why.kind())),
            }
            sleep(rests).await;
        }
    }

    const RESET: Result<(), io::ErrorKind> = Err(io::ErrorKind::ConnectionReset);

    #[test]
    fn what_is_untaken_is_what_the_other_end_did_not_say_it_has() {
        run(async {
            for at in ["127.0.0.1:0", "[::1]:0"] {
                let (stream, mut other) = connection(at).await;
                let (leave, mut left) = places();
                leave.take(&stream);
                drop(stream);
                let leaving = left.from.recv().await.unwrap();
                let before = left.asks.untaken(&leaving).unwrap() as usize;
                assert!(before > SENT / 2 && before < SENT, "{before} bytes");
                let by = |asks: &Asks| std::os::fd::AsRawFd::as_raw_fd(asks.0.as_ref().unwrap());
                let first = by(&left.asks);
                let mut bytes = vec![0; SENT];
                other.read_exact(&mut bytes).await.unwrap();
                while left.asks.untaken(&leaving).unwrap() > 0 {
                    sleep(SHORT.look).await;
                }
                assert_eq!(by(&left.asks), first, "asked by the same socket");
                // One that has failed is asked by no more.
                let (broken, _) = std::os::unix::net::UnixStream::pair().unwrap();
                left.asks.0 = Some(broken.into());
                assert!(left.asks.untaken(&leaving).is_err());
                assert!(left.asks.0.is_none());
                assert_eq!(left.asks.untaken(&leaving).unwrap(), 0);
                // Of one that is gone there is nothing.
                other.set_zero_linger().unwrap();
                drop(other);
                while sockopt::socket_error(&leaving.socket).unwrap().is_ok() {
                    sleep(SHORT.look).await;
                }
                assert_eq!(left.asks.untaken(&leaving).unwrap(), 0);
            }
        });
    }

    /// In all it takes longer than one that takes nothing has.
    #[test]
    fn one_that_takes_a_little_at_a_time_has_all_of_it() {
        run(async {
            let (left, mut others) = left(1).await;
            let began = Instant::now();
            let rests = Duration::from_millis(30);
            let other = others.remove(0);
            let ((), end) = tokio::join!(left.within(SHORT), reads(other, rests));
            assert_eq!(end, (SENT, Ok(())));
            assert!(began.elapsed() > SHORT.untaken);
        });
    }

    #[test]
    fn one_that_takes_no_more_is_reset_that_long_after_it_last_did() {
        run(async {
            for takes in [0, SENT / 2] {
                let (left, mut others) = left(1).await;
                let mut other = others.remove(0);
                let ended = async {
                    left.within(SHORT).await;
                    Instant::now()
                };
                let last = async {
                    other.read_exact(&mut vec![0; takes]).await.unwrap();
                    Instant::now()
                };
                let (ended, last) = tokio::join!(ended, last);
                let had = ended - last;
                assert!(had > SHORT.untaken / 2 && had < SHORT.in_all, "{had:?}");
                assert_eq!(reads(other, Duration::ZERO).await.1, RESET);
            }
        });
    }

    /// Whoever keeps connections by taking next to nothing has none of them
    /// longer than any may: they are not one after another.
    #[test]
    fn those_that_never_have_done_are_reset_in_the_end_and_at_once() {
        run(async {
            let (left, others) = left(4).await;
            let began = Instant::now();
            let rests = Duration::from_millis(150);
            let took = async {
                left.within(SHORT).await;
                began.elapsed()
            };
            let mut others = others.into_iter().map(|other| reads(other, rests));
            let mut other = || others.next().unwrap();
            let (took, a, b, c, d) = tokio::join!(took, other(), other(), other(), other());
            assert!(took >= SHORT.in_all && took < SHORT.in_all * 2, "{took:?}");
            for (read, end) in [a, b, c, d] {
                assert!(read < SENT, "{read} bytes");
                assert_eq!(end, RESET);
            }
        });
    }

    /// One more than there are places has the kernel's bound, as each has while
    /// nobody stays with it. A place is free again once its connection is over.
    #[test]
    fn there_are_so_many_places_and_no_more() {
        run(async {
            let (leave, mut left) = places();
            let mut kept = Vec::new();
            for nth in 0..=MAX_LEAVING {
                let (stream, other) = connection("127.0.0.1:0").await;
                leave.take(&stream);
                let bound = sockopt::tcp_user_timeout(&stream).unwrap();
                assert_eq!(u128::from(bound), BOUNDS.untaken.as_millis());
                let came = left.from.try_recv().ok();
                assert_eq!(came.is_some(), nth < MAX_LEAVING, "the {nth}th");
                kept.push((came, stream, other));
            }
            let (_, stream, _) = &kept[MAX_LEAVING];
            leave.take(stream);
            assert!(left.from.try_recv().is_err());
            drop(kept.remove(0));
            let (_, stream, _) = &kept[MAX_LEAVING - 1];
            leave.take(stream);
            assert!(left.from.try_recv().is_ok());
        });
    }

    #[test]
    fn an_answer_that_is_none_says_nothing() {
        let told = |kind: u16, length: usize, numbers: &[(usize, u32)]| {
            let mut answer = vec![0; length];
            answer[..4].copy_from_slice(&u32::try_from(length).unwrap().to_ne_bytes());
            answer[4..6].copy_from_slice(&kind.to_ne_bytes());
            for (at, number) in [&[(8, 3)], numbers].concat() {
                answer[at..at + 4].copy_from_slice(&number.to_ne_bytes());
            }
            answer
        };
        let numbers = [(WQUEUE_AT, 7), (INODE_AT, 9)];
        let mut holds = told(SOCK_DIAG_BY_FAMILY, HOLDS_BYTES, &numbers);
        let read = Told::Holds {
            inode: 9,
            untaken: 7,
        };
        assert_eq!(read_answer(3, &holds), Some(read));
        assert_eq!(read_answer(4, &holds), None, "to another question");
        for short in 0..holds.len() {
            assert_eq!(read_answer(3, &holds[..short]), None, "{short} bytes");
        }
        // One that says it is shorter than such an answer is, or longer than it is.
        for says in [
            0,
            15,
            16,
            HOLDS_BYTES - 1,
            HOLDS_BYTES + 1,
            usize::MAX >> 32,
        ] {
            holds[..4].copy_from_slice(&u32::try_from(says).unwrap().to_ne_bytes());
            assert_eq!(read_answer(3, &holds), None, "says {says} bytes");
        }
        let error = |why: i32, length| {
            let why = why.cast_unsigned();
            told(NLMSG_ERROR, length, &[(HEAD_BYTES, why)])
        };
        let nobody = error(-ENOENT, ERROR_BYTES + 16);
        assert_eq!(read_answer(3, &nobody), Some(Told::Nobody));
        assert_eq!(read_answer(4, &nobody), None);
        assert_eq!(read_answer(3, &error(-1, ERROR_BYTES + 16)), None);
        assert_eq!(read_answer(3, &told(NLMSG_ERROR, HEAD_BYTES, &[])), None);
        assert_eq!(read_answer(3, &told(3, HOLDS_BYTES, &[])), None);
    }
}
