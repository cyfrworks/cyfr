// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home's operator asks of it from its own machine, as its own user:
//! `cyfrd admin`, and the socket by which seven of its commands ask a home that
//! is open. The socket speaks no HTTP. `roster` and `dump` are told counts, ids
//! and times, the home's own names for why something failed, and `link-text` and
//! `expect` a credential: the link lets whoever has it knock. `expect` has a
//! computer of one person's do so for ten minutes, and lets nobody in, and
//! `link-moves` tells the home's devices where its tunnel is about to be. `retry` and
//! `dismiss` see to a record that a consumer gave up on, and take its place
//! among the home's records, which is a number and all that is ever taken. What
//! each command prints is `cyfr`'s and `cyfr-hostd`'s to read.

use std::collections::BTreeMap;
use std::convert::Infallible;
use std::fmt::Arguments;
use std::io::{BufRead as _, Read as _, Write as _};
use std::os::unix::net::UnixStream as StdStream;
use std::path::Path;
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use arca::{Holder, Opening, Parked, ReserveState, Store, Unseen, schema_fingerprint};
use prima::link::PlainLink;
use prima::secret::Secret;
use prima::{Generation, Ingress, Seq};
use rustix::process::geteuid;
use sanctum::{ANSWERS_WITHIN, Foundation, Knock, Link, Notice};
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
use crate::wiring::GivenUp;
use crate::{USAGE, process, serve};

/// Which release this is.
pub(crate) const RELEASE: &str = env!("CARGO_PKG_VERSION");

/// How long the home takes to hear what is asked, and again to answer, and how
/// long whoever asks waits. To `LINK_MOVES` the home's devices answer first.
const TELLS_WITHIN: Duration = Duration::from_secs(2);
const WAITS: Duration = Duration::from_secs(10);
const _: () = assert!(2 * TELLS_WITHIN.as_secs() + ANSWERS_WITHIN.as_secs() < WAITS.as_secs());
/// The most that is read of what is asked: a word, and a number of a record, a
/// name or a tunnel's address.
const MAX_ASKED: u64 = 2 * 1024;
/// How many records are listed of those that one consumer gave up on, the first
/// first. It is said how many there are.
const LISTED: usize = 20;

/// Of one that hung up on whoever asked, as on who says nothing for
/// `TELLS_WITHIN`.
const UNANSWERED: &str = "the home did not answer";

const ROSTER: &str = "roster";
const DUMP: &str = "dump";
const LINK_TEXT: &str = "link-text";
const LINK_MOVES: &str = "link-moves";
const EXPECT: &str = "expect";
const RETRY: &str = "retry";
const DISMISS: &str = "dismiss";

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
    given_up: OnceLock<watch::Receiver<GivenUp>>,
}

impl View {
    pub(crate) fn new(store: Store, root: Scope) -> Self {
        Self {
            store,
            root,
            state: watch::Sender::new(State::Opening),
            link: OnceLock::new(),
            notices: OnceLock::new(),
            given_up: OnceLock::new(),
        }
    }

    pub(crate) fn opens(
        &self,
        link: Link,
        notices: watch::Receiver<Option<Notice>>,
        given_up: watch::Receiver<GivenUp>,
    ) {
        self.link.get_or_init(|| link);
        self.notices.get_or_init(|| notices);
        self.given_up.get_or_init(|| given_up);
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
        let given_up = self.given_up.get().map(watch::Receiver::borrow);
        told["given_up"] = json!(given_up.as_deref().map_or_else(Vec::new, given_up_by));
        told["seen_to"] = json!(given_up.as_deref().map_or_else(Vec::new, seen_to));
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

    /// Does what `asked` says about a record that was given up on: a word, and
    /// the record's place. None where it says no such thing.
    async fn sees_to(&self, asked: &str) -> Option<Value> {
        let (what, seq) = asked.split_once(' ')?;
        let seq = place(seq)?;
        let done = match what {
            RETRY => self.store.retry(seq).await,
            DISMISS => self.store.dismiss(seq).await,
            _ => return None,
        };
        Some(match done {
            Ok(given) => {
                let of = given.into_iter();
                let of = of.map(|it| json!({ "consumer": it.consumer, "undone": it.undone }));
                json!({ "seen_to": of.collect::<Vec<_>>() })
            }
            Err(Unseen::Store(why)) => json!({ "unavailable": why.to_string() }),
            Err(why) => json!({ "refused": why.to_string() }),
        })
    }

    /// The link that the link service brought, which lets whoever has it reach
    /// the home: it is told to who asks for it by name, and in nothing else.
    fn link_text(&self) -> Value {
        let link = self.link.get().and_then(Link::link);
        json!({ "link": link.as_ref().map(PlainLink::as_str) })
    }
}

impl View {
    /// Has a computer knock at the link for a while that is of whoever is `named`,
    /// or of the one person who is here (`Link::expect`). None while the home is
    /// not open.
    async fn expects(&self, named: &str) -> Option<Value> {
        let named = Some(named.trim()).filter(|named| !named.is_empty());
        let named = named.map(|named| named.trim_start_matches('@').to_owned());
        Some(match self.link.get()?.expect(named).await {
            Ok(Knock::Expected {
                whose,
                link,
                page,
                until,
            }) => json!({
                "whose": whose,
                "link": link.as_ref().map(PlainLink::as_str),
                "page": page,
                "until": opus::utc(until),
            }),
            Ok(Knock::Whose(here)) => json!({ "here": here }),
            Err(why) => json!({ "unavailable": why.message }),
        })
    }

    /// Tells the home's devices that its tunnel is about to be at `address`
    /// (`Link::moves`).
    async fn link_moves(&self, address: &str) -> Option<Value> {
        Some(match self.link.get()?.moves(address).await {
            Ok(Some(moved)) => json!({
                "told": moved.told,
                "later": moved.later,
                "by_hand": moved.by_hand,
            }),
            Ok(None) => json!({ "refused": "the home has no link that could lead there" }),
            Err(why) => json!({ "unavailable": why.message }),
        })
    }
}

/// A record's place as it is written: a number, and nothing beside it.
fn place(text: &str) -> Option<Seq> {
    let seq = text.parse::<u64>().ok()?;
    (seq.to_string() == text).then_some(Seq(seq))
}

/// Which consumers gave up on any, on how many and since when, and the first of
/// them.
fn given_up_by(of: &GivenUp) -> Vec<Value> {
    let mut by = BTreeMap::<&str, Vec<&Parked>>::new();
    for parked in &of.parked {
        by.entry(&parked.consumer).or_default().push(parked);
    }
    let told = by.into_iter().map(|(consumer, all)| {
        let listed = all.iter().take(LISTED).map(|it| {
            json!({
                "record": it.seq.0,
                "kind": it.kind,
                "scope": it.scope.map(|scope| scope.to_string()),
                "at": opus::utc(it.at.0),
                "reason": it.reason,
                "dismissible": !it.erases,
            })
        });
        json!({
            "consumer": consumer,
            "records": all.len(),
            "since": all.iter().map(|it| it.at.0).min().map(opus::utc),
            "undone": all.first().map(|it| it.undone),
            "first": listed.collect::<Vec<_>>(),
        })
    });
    told.collect()
}

/// What was done about them last, and what came of that.
fn seen_to(of: &GivenUp) -> Vec<Value> {
    let told = of.seen_to.iter().map(|it| {
        json!({
            "record": it.seq.0,
            "consumer": it.consumer,
            "kind": it.kind,
            "scope": it.scope.map(|scope| scope.to_string()),
            "what": it.what.name(),
            "at": opus::utc(it.at.0),
        })
    });
    told.collect()
}

/// Where the image of a release has the home's description, which its container
/// is started with (`Dockerfile`).
const IN_THE_IMAGE: &str = "/srv/cyfr/home/home.json";

/// What whoever looks after the home that `d` describes types to read `dump`: in
/// CYFR's folder, where the home is in the container of a release. None where
/// nobody can, as of a home that is hosted, whose description only it has read.
pub(crate) fn dumps(d: &Description) -> Option<String> {
    let path = d.path.as_deref()?;
    let within = if path == IN_THE_IMAGE {
        "docker compose exec cyfrd "
    } else {
        ""
    };
    Some(format!("{within}cyfrd admin {DUMP} --description {path}"))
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
                let _ = tells(stream, &view).await;
            }
        }
    }
}

async fn tells(mut stream: UnixStream, view: &View) -> std::io::Result<()> {
    let mut asked = String::new();
    let mut asks = BufReader::new((&mut stream).take(MAX_ASKED));
    timeout(TELLS_WITHIN, asks.read_line(&mut asked)).await??;
    let others = if asked.starts_with(LINK_MOVES) {
        ANSWERS_WITHIN
    } else {
        Duration::ZERO
    };
    let answers = answers(stream, asked.trim_end(), view);
    timeout(TELLS_WITHIN + others, answers).await?
}

async fn answers(mut stream: UnixStream, asked: &str, view: &View) -> std::io::Result<()> {
    let told = match asked {
        ROSTER => view.roster(),
        DUMP => view.dump(),
        LINK_TEXT => view.link_text(),
        // Whatever else is asked is not answered.
        asked => {
            let (what, of) = asked.split_once(' ').unwrap_or((asked, ""));
            let told = match what {
                EXPECT => view.expects(of).await,
                LINK_MOVES => view.link_moves(of).await,
                _ => view.sees_to(asked).await,
            };
            match told {
                Some(told) => told,
                None => return Ok(()),
            }
        }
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
    if let [
        what @ (RETRY | DISMISS),
        "--description",
        source,
        "--record",
        seq,
    ] = args
    {
        let seq = place(seq).ok_or_else(usage)?;
        process::harden()?;
        return sees_to(&Description::read(source)?, what, seq);
    }
    if let [EXPECT, "--description", source, "--whose", named] = args {
        process::harden()?;
        return expects(&Description::read(source)?, named);
    }
    let [what, "--description", source] = args else {
        return Err(usage());
    };
    let does: fn(&Description) -> Result<(), Stop> = match *what {
        "holders" => holders,
        ROSTER => roster,
        DUMP => dump,
        LINK_TEXT => link_text,
        LINK_MOVES => link_moves,
        EXPECT => |d| expects(d, ""),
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
    let unread = |_| Stop::Unavailable(UNANSWERED.to_owned());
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

/// Has the home that is open here do `what` about the record at `seq`, and says
/// for whom, and what is not done of one that is let go of.
fn sees_to(d: &Description, what: &str, seq: Seq) -> Result<(), Stop> {
    let told = asks(d, &format!("{what} {}", seq.0)).map_err(|why| match why {
        // It may have been done all the same.
        Stop::Unavailable(why) if why == UNANSWERED => Stop::Unavailable(format!(
            "{why}: `cyfrd admin dump` says whether it was done"
        )),
        why => why,
    })?;
    if let Some(why) = told["refused"].as_str() {
        return Err(Stop::Refused(why.to_owned()));
    }
    let Some(given) = told["seen_to"].as_array() else {
        let why = told["unavailable"]
            .as_str()
            .unwrap_or("it does not say why");
        return Err(Stop::Unavailable(format!("nothing was done: {why}")));
    };
    let mut lines = vec![match what {
        RETRY => format!("record {} is tried again by:", seq.0),
        _ => format!("record {} is let go of, and this stays undone:", seq.0),
    }];
    lines.extend(given.iter().map(|it| {
        let consumer = it["consumer"].as_str().unwrap_or_default();
        if what == RETRY {
            return format!("  {consumer}");
        }
        let undone = it["undone"].as_str().unwrap_or_default();
        format!("  {consumer}: {undone}")
    }));
    says(format_args!("{}", lines.join("\n")))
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
    is_linked(d)?;
    let told = asks(d, LINK_TEXT)?;
    let link = told["link"].as_str().unwrap_or_default();
    // Whoever reads the answer reads it by its lines.
    if link.contains(char::is_control) {
        let why = "the home has a link that is not one line, which is not repeated";
        return Err(Stop::Faulted(why.to_owned()));
    }
    says(format_args!("CYFR_LINK_TEXT={link}"))
}

/// Fails where the home is told of no tunnel.
fn is_linked(d: &Description) -> Result<(), Stop> {
    if d.link_secret.is_some() {
        return Ok(());
    }
    let why = "the description: listeners.tunnel is missing: no link service is let in";
    Err(Stop::Refused(why.to_owned()))
}

/// What `told` says went wrong, if anything did.
fn is_done(told: Value) -> Result<Value, Stop> {
    if let Some(why) = told["refused"].as_str() {
        return Err(Stop::Refused(why.to_owned()));
    }
    match told["unavailable"].as_str() {
        Some(why) => Err(Stop::Unavailable(format!("nothing was done: {why}"))),
        None => Ok(told),
    }
}

/// Has a computer of whoever is `named` knock at the link, or says who is here.
/// The link in its answer is a credential, as `link-text`'s is.
fn expects(d: &Description, named: &str) -> Result<(), Stop> {
    is_linked(d)?;
    if named.contains(char::is_control) {
        return Err(Stop::Refused("that is no name".to_owned()));
    }
    let told = is_done(asks(d, &format!("{EXPECT} {named}"))?)?;
    says(format_args!("CYFR_EXPECTED={told}"))
}

/// Tells the home's devices where its tunnel is about to be, which comes by
/// standard input: whoever lists the programs here would read it in an argument.
fn link_moves(d: &Description) -> Result<(), Stop> {
    is_linked(d)?;
    let mut address = String::new();
    let read = std::io::stdin().lock().take(MAX_ASKED);
    let read = std::io::BufReader::new(read).read_line(&mut address);
    read.map_err(|why| Stop::Refused(format!("no address was read: {why}")))?;
    let told = asks(d, &format!("{LINK_MOVES} {}", address.trim_end()))?;
    says(format_args!("CYFR_LINK_TOLD={}", is_done(told)?))
}

#[cfg(test)]
#[path = "../tests/unit/admin.rs"]
mod tests;
