// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home's operator asks of it from its own machine, as its own user:
//! `cyfrd admin`, and the socket by which three of its commands ask a home
//! that is open. The socket speaks no HTTP and takes no argument. `roster` and
//! `dump` are told counts, ids and times, and `link-text` a credential: the
//! link lets whoever has it reach the home. What each command prints is
//! `cyfr`'s and `cyfr-hostd`'s to read.

use std::collections::BTreeMap;
use std::convert::Infallible;
use std::fmt::Arguments;
use std::io::{Read as _, Write as _};
use std::os::unix::net::UnixStream as StdStream;
use std::path::Path;
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use arca::{Holder, Opening, ReserveState, Store, schema_fingerprint};
use prima::secret::Secret;
use prima::{Generation, Ingress};
use rustix::process::geteuid;
use sanctum::{Foundation, Link, Notice};
use serde::Serialize;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt as _, AsyncReadExt as _, AsyncWriteExt as _, BufReader};
use tokio::net::{UnixListener, UnixStream};
use tokio::runtime::Builder;
use tokio::sync::watch;
use tokio::time::{sleep, timeout};

use crate::description::{At, Description};
use crate::listen::{ACCEPT_AGAIN, socket};
use crate::opening::{DOMAINS, Stop, floor};
use crate::scope::Scope;
use crate::{USAGE, process, serve};

/// Which release this is.
pub(crate) const RELEASE: &str = env!("CARGO_PKG_VERSION");

/// How long the home takes to tell, and how long whoever asks waits.
const TELLS_WITHIN: Duration = Duration::from_secs(2);
const WAITS: Duration = Duration::from_secs(10);
/// The most that is read of what is asked.
const MAX_ASKED: u64 = 16;

const ROSTER: &str = "roster";
const DUMP: &str = "dump";
const LINK_TEXT: &str = "link-text";

/// Where a home that has its file is at.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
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
    /// Once the home is open.
    link: OnceLock<Link>,
    notices: OnceLock<watch::Receiver<Option<Notice>>>,
}

impl View {
    pub(crate) fn new(store: Store, root: Scope) -> Self {
        Self {
            store,
            root,
            state: watch::Sender::new(State::Opening),
            link: OnceLock::new(),
            notices: OnceLock::new(),
        }
    }

    pub(crate) fn opens(&self, link: Link, notices: watch::Receiver<Option<Notice>>) {
        self.link.get_or_init(|| link);
        self.notices.get_or_init(|| notices);
        self.comes_to(State::Open);
    }

    pub(crate) fn comes_to(&self, state: State) {
        self.state.send_replace(state);
    }

    fn roster(&self) -> Value {
        json!({
            "state": *self.state.borrow(),
            "activation": self.store.activation().to_string(),
            "generation": self.store.generation().get(),
        })
    }

    /// The same, with how many there are of each task by its scope, what waits
    /// in each queue of its file's, and what whoever looks after the home is to
    /// know of it.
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
        told["at"] = opus::utc(self.store.now().0).into();
        told["scopes"] = json!(scopes);
        told["queues"] = json!(waits.collect::<BTreeMap<_, _>>());
        told["depleted"] = (self.store.reserve() == ReserveState::Depleted).into();
        told["unwitnessed_since"] = self.unwitnessed_since().into();
        told["replication"] = self.store.copy_status().map_or(Value::Null, |status| {
            json!({
                "claim_bytes": status.claim_bytes,
                "copy_required_above_bytes": status.serving_limit_bytes,
                "last_copy_at": status.last_copy_at.map(|at| opus::utc(at.0)),
            })
        });
        told
    }

    /// Since when the home's rollback witness has not taken what it was told.
    /// None while it has all that was taken away.
    fn unwitnessed_since(&self) -> Option<String> {
        let notice = *self.notices.get()?.borrow();
        let Notice::Unwitnessed { since, .. } = notice?;
        Some(opus::utc(since.0))
    }

    /// The link that the link service brought, which lets whoever has it reach
    /// the home: it is told to who asks for it by name, and in nothing else.
    fn link_text(&self) -> Value {
        json!({ "link": self.link.get().and_then(Link::link) })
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
        LINK_TEXT => view.link_text(),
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
        return says(format_args!("CYFR_SCHEMA={schema}\nCYFR_RELEASE={RELEASE}"));
    }
    let [what, "--description", source] = args else {
        return Err(usage());
    };
    let does: fn(&Description) -> Result<(), Stop> = match *what {
        "holders" => holders,
        ROSTER => roster,
        DUMP => dump,
        LINK_TEXT => link_text,
        "restore-declare" => restore_declare,
        "setup-link" => setup_link,
        "check" => check,
        _ => return Err(usage()),
    };
    process::harden()?;
    does(&Description::read(source)?)
}

/// Prints `lines` as they are made up: one that has a secret is kept nowhere
/// whole.
fn says(lines: Arguments<'_>) -> Result<(), Stop> {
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
            "generation": holder.generation.map_or(0, Generation::get),
            "release": holder.release,
            "lease_until": opus::utc(holder.until.0),
        })
    };
    let holder = Store::holder(&d.folder, d.home_id)?;
    Ok(holder.into_iter().map(slot).collect())
}

fn holders(d: &Description) -> Result<(), Stop> {
    let held = json!({ "release": RELEASE, "slots": slots(d)? });
    says(format_args!("CYFR_LIVE_SLOTS={held}"))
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
    says(format_args!("CYFR_ROSTER={told}"))
}

fn dump(d: &Description) -> Result<(), Stop> {
    says(format_args!("{}", asks(d, DUMP)?))
}

fn restore_declare(d: &Description) -> Result<(), Stop> {
    let id = Store::declare_restore(&d.folder, d.home_id, DOMAINS)?;
    says(format_args!(
        "CYFR_RESTORE_ID={}:{id}\nCYFR_RESTORE_DECLARED=1",
        d.home_id
    ))
}

fn check(d: &Description) -> Result<(), Stop> {
    Store::check(&d.folder, d.home_id, DOMAINS)?;
    says(format_args!("the home is whole"))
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

/// A token that makes whoever opens it an administrator of the home `opening`
/// has aside, and its first person where there is none. With it the one before
/// is none any more. It is answered once it is kept wherever the home is.
async fn setup_token(opening: Opening) -> Result<Secret<String>, Stop> {
    let base = Foundation::new(opening.store, opening.cap);
    let unmade = |why| Stop::Faulted(format!("no setup link can be made: {why}"));
    let token = base.mint_setup_token().await.map_err(unmade);
    // Let go of whatever came of it, so that the home may be opened at once.
    let released = opening.lease.release().await;
    let token = token?;
    released?;
    Ok(token)
}

fn setup_link(d: &Description) -> Result<(), Stop> {
    serve::unbarred()?;
    let front = front(d).ok_or_else(|| Stop::Refused("no browser finds this home".to_owned()))?;
    let own = Builder::new_current_thread().enable_all().build();
    let own = own.map_err(|why| Stop::Faulted(format!("no runtime: {why}")))?;
    let token = own.block_on(async {
        // One that is kept in object storage as well is claimed for this, or
        // nothing is changed: another node may have it. Its teller and its
        // witness say whether it is old, which the claim would hide.
        let floor = match &d.replica {
            Some(_) => floor(d.home_id, &d.outside()).await?,
            None => None,
        };
        let aside = Store::open_aside(&d.folder, d.home_id, floor, DOMAINS, d.replica.as_ref());
        setup_token(aside.await?).await
    })?;
    says(format_args!("{front}/setup#{}", token.expose_secret()))
}

/// Nothing yet where the link service is let in and has not brought it: who
/// waits for it asks again.
fn link_text(d: &Description) -> Result<(), Stop> {
    if d.link_secret.is_none() {
        let why = "the description: listeners.tunnel is missing: no link service is let in";
        return Err(Stop::Refused(why.to_owned()));
    }
    let told = asks(d, LINK_TEXT)?;
    let link = told["link"].as_str().unwrap_or_default();
    // Whoever reads the answer reads it by its lines.
    if link.contains(char::is_control) {
        let why = "the home has a link that is not one line, which is not repeated";
        return Err(Stop::Faulted(why.to_owned()));
    }
    says(format_args!("CYFR_LINK_TEXT={link}"))
}

#[cfg(test)]
#[path = "../tests/unit/admin.rs"]
mod tests;
