// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The listeners. Each connection is sealed with the one that accepted it,
//! here and nowhere else, so that nothing it says changes where it came in.

use std::collections::BTreeMap;
use std::collections::btree_map::Entry;
use std::convert::Infallible;
use std::io::ErrorKind;
use std::net::IpAddr;
use std::os::unix::fs::{FileTypeExt as _, PermissionsExt as _};
use std::os::unix::net::UnixListener as StdListener;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use emissary::AsyncConn;
use prima::task::{BoxFuture, Exit, Tasks as _, Token};
use prima::{AcceptedIngress, Ingress, Peer};
use rustix::process::{PidfdFlags, PidfdGetfdFlags, geteuid, getpid, pidfd_getfd, pidfd_open};
use tokio::net::{TcpListener, UnixListener};
use tokio::sync::Semaphore;
use tokio::time::sleep;

use crate::description::{At, Description, Limits};
use crate::opening::Stop;
use crate::scope::Scope;

/// How long to wait after a connection could not be accepted.
const ACCEPT_AGAIN: Duration = Duration::from_millis(100);

/// The bytes of one connection, whichever kind of socket it is of.
pub(crate) type Connection = Box<dyn AsyncConn>;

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
    Home,
    Runners,
}

fn unbound(what: String) -> impl FnOnce(std::io::Error) -> Stop {
    move |why| Stop::Unavailable(format!("{what} cannot be listened at: {why}"))
}

/// Listens at `path`, in the place of a socket an earlier opening left. This
/// one holds the home by now, so no other still answers there.
fn socket(path: &Path) -> Result<UnixListener, Stop> {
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
    // Its user and its group, which is the way in of whoever is at the
    // other end.
    let shut = std::fs::Permissions::from_mode(0o660);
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
    let listens = rustix::net::sockopt::socket_acceptconn(&copy).unwrap_or(false);
    let listener = StdListener::from(copy);
    if !listens || listener.local_addr().is_err() {
        return Err(refused("is no socket that is listened at".to_owned()));
    }
    Ok(listener)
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
            At::Socket(path) => Self::Unix(socket(path)?),
            At::Given(number) => Self::Unix(adopted(*number)?),
        })
    }

    /// The next connection, and who is at its other end as the kernel has
    /// it.
    async fn next(&self) -> std::io::Result<(Connection, Peer)> {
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
                Ingress::HomeSocket => Way::Home,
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
    /// `answers` answers.
    pub(crate) fn serve(self, scope: &Scope, connections: &Scope, answers: &Answers) {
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
            Self::Home => "home",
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
            // The daemon that starts homes as users of their own runs as the
            // machine's.
            (Self::Home, Peer::Process { uid }) => *uid == 0 || *uid == geteuid().as_raw(),
            (Self::Proxy(_), Peer::Process { .. }) | (Self::Home, Peer::Address(_)) => false,
            (Self::Loopback | Self::Tunnel | Self::Runners, _) => true,
        }
    }

    /// `connection` as what this listener let in.
    fn seals(&self, peer: Peer, connection: Connection) -> LetIn {
        let ingress = match self {
            Self::Loopback => Ingress::Loopback,
            Self::Proxy(_) => Ingress::Proxy,
            Self::Tunnel => Ingress::Tunnel,
            Self::Home => Ingress::HomeSocket,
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
            let answered = (self.answers)(way.seals(peer, connection));
            let work = async move {
                answered.await;
                drop((room, one));
            };
            self.connections.effect("connection", Box::pin(work));
        }
    }
}

#[cfg(test)]
#[path = "../tests/unit/listen.rs"]
mod tests;
