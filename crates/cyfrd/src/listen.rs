// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The listeners. Each connection is sealed with the one that accepted it,
//! here and nowhere else, so that nothing it says changes where it came in.

use std::convert::Infallible;
use std::net::SocketAddr;
use std::os::unix::fs::{FileTypeExt as _, PermissionsExt as _};
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use emissary::Emissary;
use opus::Opus;
use prima::task::{BoxFuture, Exit, Tasks as _, Token};
use prima::{AcceptedIngress, Ingress, Peer};
use tokio::net::{TcpListener, UnixListener};
use tokio::sync::Semaphore;
use tokio::time::sleep;

use crate::description::{Description, HomeSocket, Loopback};
use crate::opening::Stop;
use crate::scope::Scope;

/// The most connections of one listener at once. The rest wait to be
/// accepted.
const MAX_CONNECTIONS: usize = 1_024;
/// How long to wait after a connection could not be accepted.
const ACCEPT_AGAIN: Duration = Duration::from_millis(100);

/// Every listener of a home, bound, with nobody let in yet.
pub(crate) struct Listeners {
    loopback: Option<TcpListener>,
    home: Option<UnixListener>,
    /// Where the runners of this home's Locus call it back.
    host: Option<TcpListener>,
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
        Err(why) if why.kind() == std::io::ErrorKind::NotFound => {}
        Err(why) => return Err(unbound(named())(why)),
    }
    let listener = UnixListener::bind(path).map_err(unbound(named()))?;
    // Its user and its group, which is the daemon's way in.
    let shut = std::fs::Permissions::from_mode(0o660);
    std::fs::set_permissions(path, shut).map_err(unbound(named()))?;
    Ok(listener)
}

async fn tcp(at: SocketAddr) -> Result<TcpListener, Stop> {
    TcpListener::bind(at).await.map_err(unbound(at.to_string()))
}

impl Listeners {
    pub(crate) async fn bind(description: &Description) -> Result<Self, Stop> {
        let mut bound = Self {
            loopback: None,
            home: None,
            host: None,
        };
        if let Some(Loopback { bind, .. }) = &description.loopback {
            bound.loopback = Some(tcp(*bind).await?);
        }
        if let Some(HomeSocket { socket: path, .. }) = &description.home {
            bound.home = Some(socket(path)?);
        }
        if let Some(bind) = description.host_bind {
            bound.host = Some(tcp(bind).await?);
        }
        Ok(bound)
    }

    /// Lets people in, and the runners of the home's Locus: each listener is
    /// one task of `scope`, and each connection one of `connections`.
    pub(crate) fn serve(
        self,
        scope: &Scope,
        connections: &Scope,
        emissary: &Arc<Emissary>,
        opus: &Arc<Opus>,
    ) {
        let answers = |on| Answers {
            on,
            emissary: emissary.clone(),
            opus: opus.clone(),
            connections: connections.clone(),
            room: Arc::new(Semaphore::new(MAX_CONNECTIONS)),
        };
        let loopback = self.loopback.map(|it| ("loopback", On::Loopback(it)));
        let home = self.home.map(|it| ("home", On::Home(it)));
        let host = self.host.map(|it| ("host", On::Host(it)));
        for (name, on) in [loopback, home, host].into_iter().flatten() {
            let answers = Arc::new(answers(on));
            let work = move |token: Token| -> BoxFuture<'static, Exit> {
                let answers = answers.clone();
                Box::pin(async move {
                    tokio::select! {
                        () = token.cancelled() => Exit::Done,
                        never = answers.accept() => match never {},
                    }
                })
            };
            scope.run(name, Box::new(work));
        }
    }
}

enum On {
    Loopback(TcpListener),
    Home(UnixListener),
    Host(TcpListener),
}

/// One listener, and what answers whoever comes by it.
struct Answers {
    on: On,
    emissary: Arc<Emissary>,
    opus: Arc<Opus>,
    connections: Scope,
    room: Arc<Semaphore>,
}

impl Answers {
    /// Accepts one connection after another, for as long as it is asked to.
    async fn accept(&self) -> Infallible {
        loop {
            let Ok(room) = self.room.clone().acquire_owned().await else {
                // Nobody closes it.
                std::future::pending::<()>().await;
                continue;
            };
            match self.one().await {
                Ok(Some(answers)) => {
                    let work = async move {
                        answers.await;
                        drop(room);
                    };
                    self.connections.effect("connection", Box::pin(work));
                }
                Ok(None) => {}
                Err(_) => sleep(ACCEPT_AGAIN).await,
            }
        }
    }

    /// The next connection, and what answers it. None for one that is not
    /// let in.
    async fn one(&self) -> std::io::Result<Option<BoxFuture<'static, ()>>> {
        let emissary = self.emissary.clone();
        Ok(match &self.on {
            On::Loopback(listener) => {
                let (stream, peer) = listener.accept().await?;
                let _ = stream.set_nodelay(true);
                let peer = Peer::Address(peer);
                let sealed = AcceptedIngress::seal(Ingress::Loopback, peer, stream);
                Some(Box::pin(async move { emissary.serve(sealed).await }))
            }
            On::Home(listener) => {
                let (stream, _) = listener.accept().await?;
                // The daemon that starts homes as users of their own runs as
                // the machine's. Whoever else can reach the socket is not it.
                let uid = stream.peer_cred()?.uid();
                if uid != 0 && uid != rustix::process::geteuid().as_raw() {
                    eprintln!(
                        "cyfrd: whoever asked at the home's socket is not the hosting daemon"
                    );
                    return Ok(None);
                }
                let peer = Peer::Process { uid };
                let sealed = AcceptedIngress::seal(Ingress::HomeSocket, peer, stream);
                Some(Box::pin(async move { emissary.serve(sealed).await }))
            }
            On::Host(listener) => {
                let (stream, _) = listener.accept().await?;
                let _ = stream.set_nodelay(true);
                let opus = self.opus.clone();
                Some(Box::pin(async move { opus.serve_host(stream).await }))
            }
        })
    }
}
