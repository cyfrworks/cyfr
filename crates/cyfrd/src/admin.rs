// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home's operator asks of it from its own machine, as its own user:
//! `cyfrd admin`, and the socket by which two of its commands ask a home that
//! is open. The socket speaks no HTTP, takes no argument and tells counts,
//! ids and times. What each command prints is `cyfr`'s and `cyfr-hostd`'s to
//! read.

use std::collections::BTreeMap;
use std::convert::Infallible;
use std::io::{Read as _, Write as _};
use std::os::unix::net::UnixStream as StdStream;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use arca::{Holder, ReserveState, Store, WallTime, schema_fingerprint};
use prima::Ingress;
use rustix::process::geteuid;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt as _, AsyncReadExt as _, AsyncWriteExt as _, BufReader};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::watch;
use tokio::time::{sleep, timeout};

use crate::description::{At, Description};
use crate::listen::{ACCEPT_AGAIN, socket};
use crate::opening::{DOMAINS, Stop};
use crate::scope::Scope;
use crate::{USAGE, process, serve};

/// Which release this is.
const RELEASE: &str = env!("CARGO_PKG_VERSION");

/// How long the home takes to tell, and how long whoever asks waits.
const TELLS_WITHIN: Duration = Duration::from_secs(2);
const WAITS: Duration = Duration::from_secs(10);
/// The most that is read of what is asked.
const MAX_ASKED: u64 = 16;

const ROSTER: &str = "roster";
const DUMP: &str = "dump";

/// Where a home that has its file is at.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum State {
    Opening,
    Open,
    Closing,
}

/// What the socket tells of.
pub(crate) struct View {
    store: Store,
    root: Scope,
    state: watch::Sender<State>,
}

impl View {
    pub(crate) fn new(store: Store, root: Scope) -> Self {
        let state = watch::Sender::new(State::Opening);
        Self { store, root, state }
    }

    pub(crate) fn comes_to(&self, state: State) {
        self.state.send_replace(state);
    }

    fn roster(&self) -> Value {
        json!({
            "state": match *self.state.borrow() {
                State::Opening => "opening",
                State::Open => "open",
                State::Closing => "closing",
            },
            "activation": self.store.activation().to_string(),
            "generation": self.store.generation().get(),
        })
    }

    /// The same, with how many there are of each task by its scope, and what
    /// waits in each queue of its file's.
    fn dump(&self) -> Value {
        let mut scopes = BTreeMap::<String, usize>::new();
        for name in self.root.names() {
            *scopes.entry(name).or_default() += 1;
        }
        let waits = self.store.waits().into_iter().map(|(name, waits)| {
            let longest = u64::try_from(waits.longest.as_millis()).unwrap_or(u64::MAX);
            (name, json!({ "jobs": waits.jobs, "longest_ms": longest }))
        });
        let mut told = self.roster();
        told["at"] = utc(self.store.now()).into();
        told["scopes"] = json!(scopes);
        told["queues"] = json!(waits.collect::<BTreeMap<_, _>>());
        told["depleted"] = (self.store.reserve() == ReserveState::Depleted).into();
        told
    }
}

/// The home's end of its own socket.
pub(crate) struct Socket(UnixListener);

impl Socket {
    pub(crate) fn bind(at: &Path) -> Result<Self, Stop> {
        socket(at, 0o600).map(Self)
    }

    /// Tells this very user, one who asks after another.
    pub(crate) async fn serve(self, view: Arc<View>) -> Infallible {
        loop {
            let Ok((stream, _)) = self.0.accept().await else {
                sleep(ACCEPT_AGAIN).await;
                continue;
            };
            let who = stream.peer_cred().map(|peer| peer.uid());
            if who.is_ok_and(|uid| uid == geteuid().as_raw()) {
                let _ = timeout(TELLS_WITHIN, tells(stream, &view)).await;
            }
        }
    }
}

async fn tells(mut stream: UnixStream, view: &View) -> std::io::Result<()> {
    let mut asked = String::new();
    let mut asks = BufReader::new((&mut stream).take(MAX_ASKED));
    asks.read_line(&mut asked).await?;
    let told = match asked.trim_end() {
        ROSTER => view.roster(),
        DUMP => view.dump(),
        // Whatever else is asked is not answered.
        _ => return Ok(()),
    };
    stream.write_all(told.to_string().as_bytes()).await?;
    stream.shutdown().await
}

/// Does what `args` ask, those after `admin`.
pub(crate) fn admin(args: &[&str]) -> Result<(), Stop> {
    let usage = || Stop::Refused(USAGE.to_owned());
    if let ["schema"] = args {
        // Asked of an image, with no home and nothing there.
        let schema = schema_fingerprint(DOMAINS);
        return says(&format!("CYFR_SCHEMA={schema}\nCYFR_RELEASE={RELEASE}"));
    }
    let [what, "--description", source] = args else {
        return Err(usage());
    };
    let does: fn(&Description) -> Result<(), Stop> = match *what {
        "holders" => holders,
        "roster" => roster,
        "dump" => dump,
        "link-text" => link_text,
        "restore-declare" => restore_declare,
        "setup-link" => setup_link,
        "check" => check,
        _ => return Err(usage()),
    };
    process::harden()?;
    does(&Description::read(source)?)
}

fn says(lines: &str) -> Result<(), Stop> {
    let mut out = std::io::stdout().lock();
    let said = writeln!(out, "{lines}").and_then(|()| out.flush());
    said.map_err(|why| Stop::Faulted(format!("what was asked cannot be answered: {why}")))
}

/// Whoever has the home open by its file, as `cyfr update` reads it.
fn slots(d: &Description) -> Result<Value, Stop> {
    let slot = |holder: Holder| {
        json!({
            "instance": d.home_id.to_string(),
            "node": holder.boot_id,
            "owner": holder.activation.to_string(),
            "generation": holder.generation.get(),
            "release": holder.release,
            "lease_until": utc(holder.until),
        })
    };
    let holder = Store::holder(&d.folder, d.home_id)?;
    Ok(holder.into_iter().map(slot).collect())
}

fn holders(d: &Description) -> Result<(), Stop> {
    let held = json!({ "release": RELEASE, "slots": slots(d)? });
    says(&format!("CYFR_LIVE_SLOTS={held}"))
}

/// What the home that is open answers to `what`.
fn asks(d: &Description, what: &str) -> Result<Value, Stop> {
    let asked = || -> std::io::Result<String> {
        let mut stream = StdStream::connect(d.admin())?;
        stream.set_read_timeout(Some(WAITS))?;
        stream.write_all(format!("{what}\n").as_bytes())?;
        let mut told = String::new();
        stream.read_to_string(&mut told)?;
        Ok(told)
    };
    let told = asked().map_err(|why| Stop::Unavailable(format!("no home answers here: {why}")))?;
    let unread = |_| Stop::Unavailable("the home did not answer".to_owned());
    serde_json::from_str(&told).map_err(unread)
}

/// The home that is open here, beside whoever has its file: one that is not
/// this one is a home of somewhere else.
fn roster(d: &Description) -> Result<(), Stop> {
    let mut told = asks(d, ROSTER)?;
    told["owners"] = json!([told["activation"]]);
    told["release"] = RELEASE.into();
    told["slots"] = slots(d)?;
    says(&format!("CYFR_ROSTER={told}"))
}

fn dump(d: &Description) -> Result<(), Stop> {
    says(&asks(d, DUMP)?.to_string())
}

fn restore_declare(d: &Description) -> Result<(), Stop> {
    let id = Store::declare_restore(&d.folder, d.home_id, DOMAINS)?;
    says(&format!(
        "CYFR_RESTORE_ID={}:{id}\nCYFR_RESTORE_DECLARED=1",
        d.home_id
    ))
}

fn check(d: &Description) -> Result<(), Stop> {
    Store::check(&d.folder, d.home_id, DOMAINS)?;
    says("the home is whole")
}

/// Where a browser finds the home that `d` describes: by the name whoever is
/// before it answers to, or on this machine.
fn front(d: &Description) -> Option<String> {
    let by = |ingress| d.listeners.iter().find(|it| it.ingress == ingress);
    let ahead = by(Ingress::HomeSocket).or_else(|| by(Ingress::Proxy));
    if let Some(ahead) = ahead {
        return Some(format!("https://{}", ahead.hosts.first()?));
    }
    let here = by(Ingress::Loopback)?;
    let At::Address(at) = here.at else {
        return None;
    };
    let port = Some(at.port()).filter(|port| *port != 80);
    let port = port.map(|port| format!(":{port}")).unwrap_or_default();
    Some(format!("http://{}{port}", here.hosts.first()?))
}

fn setup_link(d: &Description) -> Result<(), Stop> {
    serve::unbarred()?;
    let front = front(d).ok_or_else(|| Stop::Refused("no browser finds this home".to_owned()))?;
    Err(Stop::Refused(format!(
        "this release makes no setup link for {front}. {USAGE}"
    )))
}

fn link_text(d: &Description) -> Result<(), Stop> {
    let why = match d.link_secret {
        None => "the description: listeners.tunnel.secret is missing: no link service is let in",
        Some(_) => "this release is told no link by its link service",
    };
    Err(Stop::Refused(format!("{why}. {USAGE}")))
}

/// `at` as an ISO 8601 time in UTC, to the second (H. Hinnant's
/// `civil_from_days`).
fn utc(at: WallTime) -> String {
    let seconds = at.0 / 1_000;
    let (days, of_day) = (seconds / 86_400 + 719_468, seconds % 86_400);
    let (era, of_era) = (days / 146_097, days % 146_097);
    let year = (of_era - of_era / 1_460 + of_era / 36_524 - of_era / 146_096) / 365;
    let of_year = of_era - (365 * year + year / 4 - year / 100);
    let from_march = (5 * of_year + 2) / 153;
    let day = of_year - (153 * from_march + 2) / 5 + 1;
    let month = (from_march + 2) % 12 + 1;
    let year = year + era * 400 + u64::from(month <= 2);
    let (hour, minute, second) = (of_day / 3_600, of_day / 60 % 60, of_day % 60);
    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}Z")
}

#[cfg(test)]
#[path = "../tests/unit/admin.rs"]
mod tests;
