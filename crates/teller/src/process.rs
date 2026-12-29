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
use tokio::runtime::Runtime;
use tokio::signal::unix::{SignalKind, signal};
#[expect(
    clippy::disallowed_types,
    reason = "the teller is a process of its own, under no home's scope: a set ends its tasks when it is dropped"
)]
use tokio::task::JoinSet;
use tokio::time::{Instant, sleep, sleep_until, timeout};

use crate::control::{self, MAX_ASKING};
use crate::folder::Folder;
use crate::leaving::{self, Left};
use crate::loci::Loci;
use crate::policy::Policy;
use crate::teller::Teller;
use crate::{Config, Refused, Stop, log, transfer};

/// The most connections at once. The rest wait to be accepted.
const MAX_CONNECTIONS: usize = 512;

/// How long a teller waits before it ends.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Waits {
    /// After its last job, once it has read its keys.
    pub(crate) idle: Duration,
    /// For the jobs under way, once it is told to stop.
    pub(crate) stop: Duration,
}

const WAITS: Waits = Waits {
    idle: Duration::from_secs(60),
    stop: Duration::from_secs(5),
};

/// How long to wait after a connection could not be accepted.
const ACCEPT_AGAIN: Duration = Duration::from_millis(100);

/// Nobody but its owner connects, and those of the group of the socket's
/// folder, where the home is.
const SOCKET_UMASK: Mode = Mode::from_raw_mode(0o117);

/// Before any key is read: no memory of this process goes to a file or to
/// another process of its user, and nothing it could start would hold more
/// rights. A core limit of 0 still hands a core to a handler; 1 does not.
pub(crate) fn harden() -> Result<(), Stop> {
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

/// As many files as the system lets this have. A job that sends something has
/// a connection of its own beside the home's, and those that are let finish
/// have one each and one more socket between them (`leaving.rs`): twice
/// `MAX_CONNECTIONS`, `MAX_LEAVING` and one, which may be more than a process
/// begins with.
fn widen() -> Result<(), Stop> {
    let files = rustix::process::getrlimit(Resource::Nofile);
    let files = Rlimit {
        current: files.maximum,
        ..files
    };
    rustix::process::setrlimit(Resource::Nofile, files).map_err(Stop::failed("opening files"))
}

/// The user this runs as, which is never the home's: a home that could read
/// this process would hold every key it does.
pub(crate) fn own_user(home: u32) -> Result<u32, Refused> {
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

/// What everything here waits on, in the one thread there is.
pub(crate) fn runtime() -> Result<Runtime, Stop> {
    let mut runtime = tokio::runtime::Builder::new_current_thread();
    let built = runtime.enable_all().build();
    built.map_err(Stop::failed("starting"))
}

/// Whether the kernel says the other end is the home's (`SO_PEERCRED`). The
/// home is in a container of its own, so its process id reads as 0 here:
/// `rustix`'s reading of the same answer holds no such id and fails.
fn is_home(stream: &UnixStream, home: u32) -> bool {
    let uid = stream.peer_cred().ok().map(|peer| peer.uid());
    if uid != Some(home) {
        log::stranger("not_the_home", uid);
    }
    uid == Some(home)
}

/// Does the home's jobs until there was none for a while.
pub fn serve(config: &Config) -> Result<(), Stop> {
    harden()?;
    widen()?;
    let own = own_user(config.home_uid)?;
    let folder = Folder::open(&config.dir, own)?;
    transfer::is_over(&folder)?;
    let policy = Policy::load(&folder)?;
    let loci = Loci::at(config.locus_identities.clone());
    let (leave, left) = leaving::places();
    runtime()?.block_on(accept(
        config,
        Teller::new(folder, policy, loci, leave),
        left,
        WAITS,
    ))
}

/// Takes connections until it is told to stop, or until no job was under
/// way for as long as it waits. A teller that has read no key has nothing
/// to forget and waits as long as it takes. No connection that is `left` is a
/// job: what is still there as this ends has the kernel's bound.
pub(crate) async fn accept(
    config: &Config,
    teller: Teller,
    left: Left,
    waits: Waits,
) -> Result<(), Stop> {
    let teller = Arc::new(teller);
    let mut stop =
        signal(SignalKind::terminate()).map_err(Stop::failed("listening for SIGTERM"))?;
    let door = control::listen(&teller.folder)?;
    let listener = listen(&config.socket)?;
    #[expect(
        clippy::disallowed_types,
        reason = "every job under way, each waited for and all ended with the process"
    )]
    let mut jobs = JoinSet::new();
    #[expect(
        clippy::disallowed_types,
        reason = "the one task that stays with what is left, and whoever asks of its files: they are no jobs, keep no teller awake and end with the process"
    )]
    let (mut leaving, mut asking) = (JoinSet::new(), JoinSet::new());
    leaving.spawn(left.over());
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
            asked = door.accept(), if asking.len() < MAX_ASKING => match asked {
                Ok((stream, _)) => {
                    let teller = teller.clone();
                    asking.spawn(async move { control::answers(&teller, stream).await });
                }
                Err(_) => sleep(ACCEPT_AGAIN).await,
            },
            Some(_) = asking.join_next() => {}
            () = sleep_until(last + waits.idle), if is_idle => break,
        }
    }
    drop((listener, door));
    let _ = std::fs::remove_file(&config.socket);
    let _ = teller.folder.remove(control::SOCKET);
    let _ = timeout(waits.stop, async {
        while jobs.join_next().await.is_some() {}
    })
    .await;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing;

    #[test]
    fn the_homes_own_user_is_refused() {
        let own = testing::own_user();
        assert_eq!(own_user(own), Err(Refused::SameUser(own)));
        assert_eq!(own_user(own + 1), Ok(own));
    }
}
