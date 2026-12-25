// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The process: its checks before it starts, its socket, and when it ends.

use std::io;
use std::os::unix::fs::FileTypeExt as _;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use rustix::fs::Mode;
use rustix::process::{DumpableBehavior, Resource, Rlimit};
use tokio::net::{UnixListener, UnixStream};
use tokio::signal::unix::{SignalKind, signal};
use tokio::task::JoinSet;
use tokio::time::{Instant, sleep, sleep_until, timeout};

use crate::folder::Folder;
use crate::policy::Policy;
use crate::teller::Teller;
use crate::{Config, Refused, Stop, log};

/// The most connections at once. The rest wait to be accepted.
const MAX_CONNECTIONS: usize = 64;

/// How long the jobs under way have once the process is told to stop.
const STOP_WITHIN: Duration = Duration::from_secs(5);

/// How long to wait after a connection could not be accepted.
const ACCEPT_AGAIN: Duration = Duration::from_millis(100);

/// Nobody but its owner connects, and those of the group of the socket's
/// folder, where the home is.
const SOCKET_UMASK: Mode = Mode::from_raw_mode(0o117);

/// Before any key is read: no memory of this process goes to a file or to
/// another process of its user, and nothing it could start would hold more
/// rights. A core limit of 0 still hands a core to a handler; 1 does not.
fn harden() -> Result<(), Stop> {
    let core = Rlimit {
        current: Some(1),
        maximum: Some(1),
    };
    rustix::process::setrlimit(Resource::Core, core).map_err(Stop::failed("limiting cores"))?;
    rustix::process::set_dumpable_behavior(DumpableBehavior::NotDumpable)
        .map_err(Stop::failed("refusing dumps"))?;
    rustix::thread::set_no_new_privs(true).map_err(Stop::failed("refusing privileges"))?;
    Ok(())
}

/// The user this runs as, which is never the home's: a home that could read
/// this process would hold every key it does.
fn own_user(home: u32) -> Result<u32, Refused> {
    let real = rustix::process::getuid().as_raw();
    let effective = rustix::process::geteuid().as_raw();
    if real == home || effective == home {
        Err(Refused::SameUser(home))
    } else {
        Ok(effective)
    }
}

/// Listens at `path`, in the place of a socket an earlier teller left. The
/// folder is held by now, so no teller of this home still answers there.
fn listen(path: &Path) -> Result<UnixListener, Stop> {
    match std::fs::symlink_metadata(path) {
        Ok(there) if there.file_type().is_socket() => {
            std::fs::remove_file(path).map_err(Stop::failed("removing the old socket"))?;
        }
        Ok(_) => return Err(Refused::Socket.into()),
        Err(why) if why.kind() == io::ErrorKind::NotFound => {}
        Err(why) => return Err(Stop::failed("looking at --socket")(why)),
    }
    rustix::process::umask(SOCKET_UMASK);
    UnixListener::bind(path).map_err(Stop::failed("binding --socket"))
}

/// Whether the kernel says the other end is the home's (`SO_PEERCRED`). The
/// home is in a container of its own, so its process id reads as 0 here:
/// `rustix`'s reading of the same answer holds no such id and fails.
fn is_home(stream: &UnixStream, home: u32) -> bool {
    let uid = stream.peer_cred().ok().map(|peer| peer.uid());
    if uid != Some(home) {
        log::stranger(uid);
    }
    uid == Some(home)
}

/// Does the home's jobs until there was none for a while.
pub fn serve(config: &Config) -> Result<(), Stop> {
    harden()?;
    let own = own_user(config.home_uid)?;
    let folder = Folder::open(&config.dir, own)?;
    let policy = Policy::load(&folder)?;
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(Stop::failed("starting"))?;
    runtime.block_on(accept(config, Teller::new(folder, policy)))
}

/// Takes connections until it is told to stop, or until no job was under
/// way for a while. A teller that has read no key has nothing to forget and
/// waits as long as it takes.
async fn accept(config: &Config, teller: Teller) -> Result<(), Stop> {
    let teller = Arc::new(teller);
    let mut stop =
        signal(SignalKind::terminate()).map_err(Stop::failed("listening for SIGTERM"))?;
    let listener = listen(&config.socket)?;
    let mut jobs = JoinSet::new();
    let mut last = Instant::now();
    loop {
        let is_idle = teller.is_warm() && jobs.is_empty();
        tokio::select! {
            // A home that is already waiting is served before this ends.
            biased;
            _ = stop.recv() => break,
            accepted = listener.accept(), if jobs.len() < MAX_CONNECTIONS => match accepted {
                Ok((stream, _)) if is_home(&stream, config.home_uid) => {
                    let teller = teller.clone();
                    jobs.spawn(async move { teller.serve(stream).await });
                }
                Ok(_) => {}
                Err(_) => sleep(ACCEPT_AGAIN).await,
            },
            Some(_) = jobs.join_next() => last = Instant::now(),
            () = sleep_until(last + config.idle), if is_idle => break,
        }
    }
    drop(listener);
    let _ = std::fs::remove_file(&config.socket);
    let _ = timeout(STOP_WITHIN, async {
        while jobs.join_next().await.is_some() {}
    })
    .await;
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use prima::teller::{Control, FRAME_HEAD_BYTES, Frame, Job, VERSION};
    use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};

    use super::*;
    use crate::testing::{Scratch, home};

    /// A probe's answer, or none from a teller that hung up.
    async fn probe(socket: &Path) -> Option<Vec<u8>> {
        let mut stream = UnixStream::connect(socket).await.unwrap();
        let job = Job::Hello {
            v: VERSION.to_owned(),
            home: home(),
            opening: None,
        };
        let frame = Frame::from(job).write().unwrap();
        let _ = stream.write_all(&frame).await;
        let mut answer = Vec::new();
        let _ = stream.read_to_end(&mut answer).await;
        (!answer.is_empty()).then_some(answer)
    }

    fn started(scratch: &Scratch, home_uid: u32) -> (PathBuf, impl Future<Output = ()>) {
        let config = Config {
            dir: scratch.path().to_owned(),
            socket: scratch.path().join("teller.sock"),
            home_uid,
            idle: Duration::from_millis(200),
        };
        let folder = scratch.folder();
        let policy = Policy::load(&folder).unwrap();
        let socket = config.socket.clone();
        let serving = async move {
            accept(&config, Teller::new(folder, policy)).await.unwrap();
        };
        (socket, serving)
    }

    fn own() -> u32 {
        rustix::process::getuid().as_raw()
    }

    #[test]
    fn the_homes_own_user_is_refused() {
        assert_eq!(own_user(own()), Err(Refused::SameUser(own())));
        assert_eq!(own_user(own() + 1), Ok(own()));
    }

    #[tokio::test]
    async fn it_waits_cold_and_ends_once_it_was_warm_and_idle() {
        let scratch = Scratch::new();
        let (socket, serving) = started(&scratch, own());
        tokio::pin!(serving);
        let cold = Duration::from_millis(600);
        assert!(timeout(cold, &mut serving).await.is_err(), "cold, it waits");
        assert!(!scratch.path().join("keyring.json").exists());

        let (answer, ()) = tokio::join!(probe(&socket), &mut serving);
        let answer = answer.unwrap();
        assert!(matches!(
            Control::decode(&answer[FRAME_HEAD_BYTES..]),
            Ok(Control::Answer(_))
        ));
        assert!(scratch.path().join("keyring.json").exists());
        assert!(!socket.exists());
    }

    #[tokio::test]
    async fn another_user_is_hung_up_on_before_it_is_heard() {
        let scratch = Scratch::new();
        let (socket, serving) = started(&scratch, own() + 1);
        tokio::select! {
            () = serving => panic!("it was cold"),
            answer = async {
                sleep(Duration::from_millis(50)).await;
                probe(&socket).await
            } => assert_eq!(answer, None),
        }
        assert!(!scratch.path().join("keyring.json").exists());
    }

    #[tokio::test]
    async fn a_socket_left_behind_is_replaced_and_nothing_else_is() {
        let scratch = Scratch::new();
        let path = scratch.path().join("teller.sock");
        drop(listen(&path).unwrap());
        assert!(path.exists());
        listen(&path).unwrap();
        std::fs::remove_file(&path).unwrap();
        std::fs::write(&path, "a file").unwrap();
        assert!(matches!(listen(&path), Err(Stop::Refused(Refused::Socket))));
    }
}
