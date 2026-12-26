// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The listeners. Each connection is sealed with the one that accepted it,
//! here and nowhere else, so that nothing it says changes where it came in.

use std::collections::BTreeMap;
use std::collections::btree_map::Entry;
use std::convert::Infallible;
use std::io::{self, ErrorKind, IoSlice};
use std::net::IpAddr;
use std::os::unix::fs::{FileTypeExt as _, MetadataExt as _, PermissionsExt as _};
use std::os::unix::net::UnixListener as StdListener;
use std::path::Path;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::{Context, Poll};
use std::time::Duration;

use emissary::AsyncConn;
use prima::task::{BoxFuture, Exit, Tasks as _, Token};
use prima::{AcceptedIngress, Ingress, Peer};
use rustix::net::{SocketType, sockopt};
use rustix::process::{PidfdFlags, PidfdGetfdFlags, geteuid, getpid, pidfd_getfd, pidfd_open};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::{TcpListener, UnixListener};
use tokio::sync::{OwnedSemaphorePermit, Semaphore, watch};
use tokio::time::sleep;

use crate::description::{At, Description, Limits};
use crate::opening::Stop;
use crate::scope::Scope;

/// How long to wait after a connection could not be accepted.
pub(crate) const ACCEPT_AGAIN: Duration = Duration::from_millis(100);

/// The bytes of one connection, whichever kind of socket it is of.
pub(crate) type Connection = Box<dyn AsyncConn>;

/// How many connections are open, whoever has them by now: a WebSocket is one
/// for as long as it is.
#[derive(Clone, Default)]
pub(crate) struct Open(Arc<watch::Sender<usize>>);

/// One of them.
pub(crate) struct IsOpen(Open);

impl Open {
    pub(crate) fn one(&self) -> IsOpen {
        self.0.send_modify(|open| *open += 1);
        IsOpen(self.clone())
    }

    /// How many there are, and each time that changes.
    pub(crate) fn watch(&self) -> watch::Receiver<usize> {
        self.0.subscribe()
    }
}

impl Drop for IsOpen {
    fn drop(&mut self) {
        self.0.0.send_modify(|open| *open -= 1);
    }
}

/// A connection that was let in, with its places. Whoever it is handed on to
/// has them with it, and gives them back by closing it.
struct Held {
    connection: Connection,
    /// Ready once whoever reads it is to take its other end for gone.
    leaves: Option<BoxFuture<'static, ()>>,
    _places: (OwnedSemaphorePermit, OneOf, IsOpen),
}

impl AsyncRead for Held {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        into: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        if let Some(leaves) = &mut self.leaves
            && leaves.as_mut().poll(cx).is_ready()
        {
            // It stays gone: what is ready is not asked again.
            self.leaves = Some(Box::pin(std::future::ready(())));
            return Poll::Ready(Ok(()));
        }
        Pin::new(&mut self.connection).poll_read(cx, into)
    }
}

impl AsyncWrite for Held {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bytes: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.connection).poll_write(cx, bytes)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.connection).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.connection).poll_shutdown(cx)
    }

    fn poll_write_vectored(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bytes: &[IoSlice<'_>],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.connection).poll_write_vectored(cx, bytes)
    }

    fn is_write_vectored(&self) -> bool {
        self.connection.is_write_vectored()
    }
}

/// A connection that was let in.
pub(crate) enum LetIn {
    /// By a listener of the home's.
    Asker(AcceptedIngress<Connection>),
    /// Where the runners of the home's Locus call it back.
    Runner(Connection),
}

/// What answers each connection.
pub(crate) type Answers = Arc<dyn Fn(LetIn) -> BoxFuture<'static, ()> + Send + Sync>;

/// Every listener of a home, bound, with nobody let in yet.
pub(crate) struct Listeners {
    doors: Vec<Door>,
    limits: Limits,
}

/// One listener, and who may come by it.
struct Door {
    on: On,
    way: Way,
}

enum On {
    Tcp(TcpListener),
    Unix(UnixListener),
}

enum Way {
    Loopback,
    /// These alone may forward to the home.
    Proxy(Vec<IpAddr>),
    Tunnel,
    /// The machine's own user, as which the daemon that starts homes runs,
    /// and the home's, which this is.
    Home(u32),
    Runners,
}

pub(crate) fn unbound(what: String) -> impl FnOnce(io::Error) -> Stop {
    move |why| Stop::Unavailable(format!("{what} cannot be listened at: {why}"))
}

/// Listens at `path`, in the place of a socket an earlier opening left. This
/// one holds the home by now, so no other still answers there. `mode` is who
/// may connect.
pub(crate) fn socket(path: &Path, mode: u32) -> Result<UnixListener, Stop> {
    let named = || path.display().to_string();
    match std::fs::symlink_metadata(path) {
        Ok(there) if there.file_type().is_socket() => {
            std::fs::remove_file(path).map_err(unbound(named()))?;
        }
        Ok(_) => {
            let why = format!("the description: {} is no socket", named());
            return Err(Stop::Refused(why));
        }
        Err(why) if why.kind() == ErrorKind::NotFound => {}
        Err(why) => return Err(unbound(named())(why)),
    }
    let listener = UnixListener::bind(path).map_err(unbound(named()))?;
    let shut = std::fs::Permissions::from_mode(mode);
    std::fs::set_permissions(path, shut).map_err(unbound(named()))?;
    Ok(listener)
}

/// The socket that whoever started this process listens at for it, by the
/// number of its descriptor. A socket is no file that could be opened anew,
/// as a pipe is, so the process has the kernel copy its own descriptor.
pub(crate) fn given(number: u32) -> Result<StdListener, Stop> {
    let refused =
        |why: String| Stop::Refused(format!("the description: descriptor {number} {why}"));
    let copied = i32::try_from(number)
        .map_err(|_| rustix::io::Errno::BADF)
        .and_then(|number| {
            let own = pidfd_open(getpid(), PidfdFlags::empty())?;
            pidfd_getfd(own, number, PidfdGetfdFlags::empty())
        });
    let copy = copied.map_err(|why| match why {
        rustix::io::Errno::BADF => refused("was not handed over".to_owned()),
        why => refused(format!("cannot be copied (pidfd_getfd): {why}")),
    })?;
    let streams = sockopt::socket_type(&copy) == Ok(SocketType::STREAM);
    let listens = streams && sockopt::socket_acceptconn(&copy) == Ok(true);
    let listener = StdListener::from(copy);
    if !listens || listener.local_addr().is_err() {
        let why = "is no Unix stream socket that is listened at";
        return Err(refused(why.to_owned()));
    }
    Ok(listener)
}

/// Whether both name one place in one folder, however each spells the
/// folder.
fn is_one_place(one: &Path, other: &Path) -> bool {
    let folder = |path: &Path| {
        let about = std::fs::metadata(path.parent()?).ok()?;
        Some((about.dev(), about.ino()))
    };
    let (its, others) = (folder(one), folder(other));
    one == other || (one.file_name() == other.file_name() && its.is_some() && its == others)
}

/// Fails if two of the sockets `description` names are one, or is where the
/// home's own for its user is, whichever was made already: a home that makes
/// its own takes the place of what is there, which would be the teller's, or
/// the one it was handed.
pub(crate) fn apart(description: &Description) -> Result<(), Stop> {
    let mut places = vec![
        ("teller".to_owned(), description.teller.clone()),
        ("admin.sock".to_owned(), description.admin()),
    ];
    if is_one_place(&places[0].1, &places[1].1) {
        let why = "the description: teller is where admin.sock is";
        return Err(Stop::Refused(why.to_owned()));
    }
    for listener in &description.listeners {
        let member = listener.member();
        let path = match &listener.at {
            At::Address(_) => continue,
            At::Socket(path) => path.clone(),
            At::Given(number) => {
                let handed = given(*number)?.local_addr().ok();
                let bound = handed.as_ref().and_then(|at| at.as_pathname());
                // One in no folder is anybody's to connect to.
                let Some(bound) = bound.filter(|at| at.is_absolute()) else {
                    let why = "is of a socket that has no path from the root";
                    return Err(Stop::Refused(format!("the description: {member} {why}")));
                };
                bound.to_owned()
            }
        };
        if let Some((other, _)) = places.iter().find(|(_, it)| is_one_place(it, &path)) {
            let why = format!("the description: {member} is where {other} is");
            return Err(Stop::Refused(why));
        }
        places.push((member, path));
    }
    Ok(())
}

fn adopted(number: u32) -> Result<UnixListener, Stop> {
    let listener = given(number)?;
    let adopted = listener.set_nonblocking(true);
    adopted
        .and_then(|()| UnixListener::from_std(listener))
        .map_err(unbound(format!("descriptor {number}")))
}

impl On {
    async fn bind(at: &At) -> Result<Self, Stop> {
        Ok(match at {
            At::Address(at) => {
                let bound = TcpListener::bind(at).await;
                Self::Tcp(bound.map_err(unbound(at.to_string()))?)
            }
            // Its user and its group, which is the way in of whoever is at
            // the other end.
            At::Socket(path) => Self::Unix(socket(path, 0o660)?),
            At::Given(number) => Self::Unix(adopted(*number)?),
        })
    }

    /// The next connection, and who is at its other end as the kernel has
    /// it.
    async fn next(&self) -> io::Result<(Connection, Peer)> {
        match self {
            Self::Tcp(listener) => {
                let (stream, peer) = listener.accept().await?;
                let _ = stream.set_nodelay(true);
                Ok((Box::new(stream), Peer::Address(peer)))
            }
            Self::Unix(listener) => {
                let (stream, _) = listener.accept().await?;
                let uid = stream.peer_cred()?.uid();
                Ok((Box::new(stream), Peer::Process { uid }))
            }
        }
    }
}

impl Listeners {
    pub(crate) async fn bind(description: &Description) -> Result<Self, Stop> {
        let mut doors = Vec::new();
        for listener in &description.listeners {
            let way = match listener.ingress {
                Ingress::Loopback => Way::Loopback,
                Ingress::Proxy => Way::Proxy(description.trusted_proxies.clone()),
                Ingress::Tunnel => Way::Tunnel,
                Ingress::HomeSocket => Way::Home(geteuid().as_raw()),
            };
            let on = On::bind(&listener.at).await?;
            doors.push(Door { on, way });
        }
        if let Some(bind) = description.host_bind {
            let (on, way) = (On::bind(&At::Address(bind)).await?, Way::Runners);
            doors.push(Door { on, way });
        }
        let limits = description.limits;
        Ok(Self { doors, limits })
    }

    /// Lets people in, and the runners of the home's Locus: each listener is
    /// one task of `scope`, and each connection one of `connections`, that
    /// `answers` answers and `open` counts. A runner is taken for gone once
    /// `leaves` is cancelled, which whoever answers it hears of in no other
    /// way.
    pub(crate) fn serve(
        self,
        (scope, connections): (&Scope, &Scope),
        answers: &Answers,
        (open, leaves): (&Open, &Token),
    ) {
        for door in self.doors {
            let name = door.way.name();
            let accepts = Arc::new(Accepts {
                door,
                room: Arc::new(Semaphore::new(self.limits.connections)),
                peers: Arc::new(Peers {
                    most: self.limits.of_a_peer,
                    open: Mutex::default(),
                }),
                connections: connections.clone(),
                answers: answers.clone(),
                open: open.clone(),
                leaves: leaves.clone(),
            });
            let work = move |token: Token| -> BoxFuture<'static, Exit> {
                let accepts = accepts.clone();
                Box::pin(async move {
                    tokio::select! {
                        () = token.cancelled() => Exit::Done,
                        never = accepts.each() => match never {},
                    }
                })
            };
            scope.run(name, Box::new(work));
        }
    }
}

impl Way {
    fn name(&self) -> &'static str {
        match self {
            Self::Loopback => "loopback",
            Self::Proxy(_) => "proxy",
            Self::Tunnel => "tunnel",
            Self::Home(_) => "home",
            Self::Runners => "host",
        }
    }

    /// Whether `peer` may come this way, whatever it says.
    fn lets_in(&self, peer: &Peer) -> bool {
        match (self, peer) {
            (Self::Proxy(trusted), Peer::Address(peer)) => {
                let peer = peer.ip().to_canonical();
                trusted.iter().any(|it| it.to_canonical() == peer)
            }
            (Self::Home(own), Peer::Process { uid }) => *uid == 0 || uid == own,
            (Self::Proxy(_), Peer::Process { .. }) | (Self::Home(_), Peer::Address(_)) => false,
            (Self::Loopback | Self::Tunnel | Self::Runners, _) => true,
        }
    }

    /// `connection` as what this listener let in.
    fn seals(&self, peer: Peer, connection: Connection) -> LetIn {
        let ingress = match self {
            Self::Loopback => Ingress::Loopback,
            Self::Proxy(_) => Ingress::Proxy,
            Self::Tunnel => Ingress::Tunnel,
            Self::Home(_) => Ingress::HomeSocket,
            Self::Runners => return LetIn::Runner(connection),
        };
        LetIn::Asker(AcceptedIngress::seal(ingress, peer, connection))
    }
}

/// Who a peer is, whichever port it comes from.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Who {
    Address(IpAddr),
    User(u32),
}

impl From<&Peer> for Who {
    fn from(peer: &Peer) -> Self {
        match peer {
            Peer::Address(at) => Self::Address(at.ip().to_canonical()),
            Peer::Process { uid } => Self::User(*uid),
        }
    }
}

/// How many connections each peer has at one listener.
struct Peers {
    most: usize,
    open: Mutex<BTreeMap<Who, usize>>,
}

/// One connection of a peer's, while it is open.
struct OneOf(Arc<Peers>, Who);

impl Peers {
    fn open(&self) -> MutexGuard<'_, BTreeMap<Who, usize>> {
        self.open.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// One more of `who`'s, or none once it has as many as it may.
    fn one(self: &Arc<Self>, who: Who) -> Option<OneOf> {
        let mut open = self.open();
        let count = open.entry(who).or_default();
        if *count >= self.most {
            return None;
        }
        *count += 1;
        Some(OneOf(self.clone(), who))
    }
}

impl Drop for OneOf {
    fn drop(&mut self) {
        if let Entry::Occupied(mut count) = self.0.open().entry(self.1) {
            *count.get_mut() -= 1;
            if *count.get() == 0 {
                count.remove();
            }
        }
    }
}

/// One listener at work.
struct Accepts {
    door: Door,
    room: Arc<Semaphore>,
    peers: Arc<Peers>,
    connections: Scope,
    answers: Answers,
    open: Open,
    leaves: Token,
}

impl Accepts {
    /// Accepts one connection after another, for as long as it is asked to.
    /// Past the listener's room the rest wait to be accepted, and past a
    /// peer's its next is closed: whoever is behind it waits for nobody.
    async fn each(&self) -> Infallible {
        let mut said = false;
        loop {
            let Ok(room) = self.room.clone().acquire_owned().await else {
                // Nobody closes it.
                std::future::pending::<()>().await;
                continue;
            };
            let Ok((connection, peer)) = self.door.on.next().await else {
                sleep(ACCEPT_AGAIN).await;
                continue;
            };
            let way = &self.door.way;
            if !way.lets_in(&peer) {
                // Once, so that whoever keeps asking fills no log.
                if !std::mem::replace(&mut said, true) {
                    eprintln!("cyfrd: somebody asked at {} who may not", way.name());
                }
                continue;
            }
            let Some(one) = self.peers.one(Who::from(&peer)) else {
                continue;
            };
            let held = Box::new(Held {
                connection,
                leaves: matches!(way, Way::Runners).then(|| {
                    let leaves = self.leaves.clone();
                    Box::pin(async move { leaves.cancelled().await }) as BoxFuture<'static, ()>
                }),
                _places: (room, one, self.open.one()),
            });
            let answered = (self.answers)(way.seals(peer, held));
            self.connections.effect(way.name(), answered);
        }
    }
}

#[cfg(test)]
#[path = "../tests/unit/listen.rs"]
mod tests;
