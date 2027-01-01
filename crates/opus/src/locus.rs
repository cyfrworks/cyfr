// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The home's Locus, and the only code that speaks to it: what the home
//! asks of its worker service, and how its runners' calls are read and
//! answered.

pub(crate) mod authority;
#[cfg_attr(
    not(feature = "testkit"),
    expect(dead_code, reason = "a test's service speaks the other side of it")
)]
pub(crate) mod backends;
#[cfg_attr(
    not(feature = "testkit"),
    expect(dead_code, reason = "a test's driver speaks the other side of it")
)]
pub(crate) mod brain;
pub(crate) mod builds;
pub(crate) mod calls;
pub(crate) mod host;
pub(crate) mod http;
mod keep;
#[cfg_attr(
    not(test),
    expect(dead_code, reason = "no surface shows where a program signs in yet")
)]
pub(crate) mod logins;
mod members;
pub(crate) mod pool;
pub(crate) mod stream;

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use prima::locus::envelope::MAX_BODY_BYTES;
use prima::locus::stream::{GREETED_WITHIN_MS, Unwelcome};
use prima::locus::worker::{
    Callback, Dispatched, Refused, Root, Start, kill_body, read_dispatched,
};
use prima::{Class, HomeId, Reason, Refusal, RunId};
use tokio::sync::{OnceCell, watch};
use tokio::time::timeout;

use self::backends::BackendsKey;
use self::backends::answer::Greeting;
use self::backends::client::Backends;
use self::builds::Builds;
use self::http::Broken;
use self::stream::{Heard, Line};
use crate::ports::{LocusDial, LocusRole, NoLocus, RoleBytes};

/// Where a home's Locus is, and the secret it knows the home by. Its two
/// roles beside the runtime are each at a host and a port.
pub struct LocusEndpoint {
    /// What reaches its runtime, and each role that proves which one it is.
    pub dial: Arc<dyn LocusDial>,
    /// The runtime's configured id, which its keys are derived over.
    pub service: String,
    pub root: Root,
    /// Where its builds role listens. A home without it builds nothing.
    pub builds: Option<String>,
    /// Where the service that runs its people's programs does. None for a home
    /// whose programs run nowhere.
    pub backends: Option<String>,
}

/// Whether the home is on its Locus.
#[derive(Clone)]
pub(crate) enum At {
    /// It is not, and nobody dials: it has nothing to do there, or no more.
    Over,
    /// It is not, and nobody knows when it will be.
    Nowhere,
    /// It is about to be told.
    Dialing,
    On {
        line: Line,
        /// The runtime's own start, which every assignment is addressed to.
        boot: String,
    },
}

/// Whether a Locus may know the home by another secret now than the one it is
/// asked with, or no more, or may be another. Each role's client notes it where it
/// hears its answer. Clones are the same one.
#[derive(Clone, Default)]
pub(crate) struct Doubt(Arc<AtomicBool>);

impl Doubt {
    pub(crate) fn arises(&self) {
        self.0.store(true, Ordering::Relaxed);
    }

    /// Whether there was any, of which there is none after this.
    pub(crate) fn is_taken(&self) -> bool {
        self.0.swap(false, Ordering::Relaxed)
    }

    /// What is heard of the home's place at a Locus from why that is not reached.
    fn hears(&self, why: &NoLocus) {
        match why {
            NoLocus::Another(_) | NoLocus::Refused(Unwelcome::UnknownHome | Unwelcome::BadMac) => {
                self.arises();
            }
            NoLocus::Unreached(_) | NoLocus::Refused(_) | NoLocus::Silent => {}
        }
    }
}

/// The way to each role of a Locus that is asked over a connection for each
/// question. Clones are the same one.
#[derive(Clone)]
pub(crate) struct Way {
    dial: Arc<dyn LocusDial>,
    doubt: Doubt,
}

impl Way {
    /// A connection to the role `role`, which listens at `at`.
    pub(crate) async fn reaches(&self, role: LocusRole, at: &str) -> Result<RoleBytes, Broken> {
        let reached = self.dial.reaches(role, at).await;
        reached.map_err(|why| {
            self.doubt.hears(&why);
            Broken
        })
    }
}

/// The one client of one Locus of a home's: of its own, which it may have none
/// of, or of a node where it was given a place (`crate::loci`).
///
/// A Locus may have many homes. Whatever is asked of it says which one asks,
/// and is signed with what comes of that one's secret.
pub struct LocusClient {
    home: HomeId,
    /// The node it is on. None for the home's own.
    node: Option<String>,
    /// Whether the home keeps a stream to it, for its runs.
    has_runs: bool,
    endpoint: Option<LocusEndpoint>,
    at: watch::Sender<At>,
    builds: Option<Builds>,
    backends: Option<Backends>,
    /// Whether the home's place there is to be asked for again.
    doubt: Doubt,
    /// What its backends service greeted this opening with. Whoever comes first
    /// greets it, and the others wait for that.
    greeting: Mutex<Arc<OnceCell<Arc<Greeting>>>>,
}

/// The runtime as it is since one start of its own.
pub(crate) struct Runtime {
    line: Line,
    pub(crate) boot: String,
}

/// Why something that was asked has no answer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum NoAnswer {
    /// It was never asked.
    Unasked,
    /// It was, and may have been done.
    Lost,
}

/// How long whoever needs the runtime waits for a dial that is under way.
const DIALED_WITHIN: Duration = Duration::from_millis(GREETED_WITHIN_MS);
/// How long a run waits for a Locus that is not there: one that comes up with
/// the home, or that is started again, is back by then.
const COMES_WITHIN: Duration = Duration::from_secs(10);

pub(crate) const UNAVAILABLE: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("locus_unavailable"),
    "Nothing can run right now. Try again in a moment.",
);
const NO_ENTROPY: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("no_entropy"),
    "Something went wrong.",
);

/// What a worker service answers a kill of a run that no runner of its boot
/// holds or held, and the status it answers it at.
const NOT_HELD: (u16, &str) = (200, "not_found");

/// What became of a kill.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Killed {
    /// The service runs it no more: it ended the run, or holds none of the
    /// name.
    Ended,
    /// The service answered, and nothing says the run is ended.
    Owed,
    /// The service said nothing.
    Unreached,
}

/// What a kill's answer at `status` says of its run.
fn killed(status: u16, body: &[u8]) -> Killed {
    match read_dispatched(status, body) {
        Dispatched::Done => Killed::Ended,
        Dispatched::Refused(Refused::Named(why)) if (status, why.as_str()) == NOT_HELD => {
            Killed::Ended
        }
        Dispatched::Refused(_) | Dispatched::Lost => Killed::Owed,
    }
}

/// Unix milliseconds by the machine's clock, which both ends of a Locus
/// wire hold a header's time to.
pub(crate) fn now_ms() -> u64 {
    let since = SystemTime::now().duration_since(UNIX_EPOCH);
    since.map_or(0, |since| since.as_millis() as u64)
}

/// Bytes nobody can guess: an IV, a nonce, the random part of an id. Every
/// one of them is the system's own.
pub(crate) fn random<const N: usize>() -> Result<[u8; N], Refusal> {
    let mut drawn = Vec::with_capacity(N + 8);
    while drawn.len() < N {
        let word = getrandom::u64().map_err(|_| NO_ENTROPY)?;
        drawn.extend(word.to_le_bytes());
    }
    drawn.truncate(N);
    drawn.try_into().map_err(|_| NO_ENTROPY)
}

/// A run's id as the wire writes it under this home.
pub(crate) fn execution_id(home: HomeId, run: RunId) -> String {
    format!("{home}/{run}")
}

/// The id of a run's attempt at `fence`.
pub(crate) fn attempt_id(home: HomeId, run: RunId, fence: u64) -> String {
    format!("{home}/{run}.{fence}")
}

/// The run and the fence an attempt's id names, if it is this home's.
pub(crate) fn read_attempt_id(home: HomeId, wire: &str) -> Option<(RunId, u64)> {
    let (of, local) = prima::locus::instance::decode(wire).ok()?;
    let (run, fence) = local.rsplit_once('.')?;
    let fence = fence.parse().ok().filter(|fence| *fence > 0)?;
    (of == home).then_some((RunId::parse(run).ok()?, fence))
}

impl LocusClient {
    /// The client of `home`, whose Locus is at `endpoint` if it has one.
    pub fn new(home: HomeId, endpoint: Option<LocusEndpoint>) -> Self {
        let has_runs = endpoint.is_some();
        Self::of(home, None, endpoint, has_runs)
    }

    /// The client of `home` for the Locus of the node `node`, to which its runs
    /// go or not.
    pub(crate) fn placed(
        home: HomeId,
        node: String,
        endpoint: LocusEndpoint,
        has_runs: bool,
    ) -> Self {
        Self::of(home, Some(node), Some(endpoint), has_runs)
    }

    fn of(
        home: HomeId,
        node: Option<String>,
        endpoint: Option<LocusEndpoint>,
        has_runs: bool,
    ) -> Self {
        // A role holds the one key that was made for it of the home's secret,
        // and is asked under that.
        let (given, doubt) = (endpoint.as_ref(), Doubt::default());
        let way = |its: &LocusEndpoint| Way {
            dial: its.dial.clone(),
            doubt: doubt.clone(),
        };
        let builds = given.and_then(|its| {
            let key = its.root.builds_key();
            Some(Builds::new(its.builds.clone()?, key, way(its)))
        });
        let backends = given.and_then(|its| {
            let key = BackendsKey::new(its.root.backends_key());
            let address = its.backends.clone()?;
            Some(Backends::new(home, address, key, way(its)))
        });
        // Whoever needs it before the first dial is answered waits for that.
        let at = if has_runs { At::Dialing } else { At::Over };
        Self {
            home,
            node,
            has_runs,
            endpoint,
            at: watch::Sender::new(at),
            builds,
            backends,
            doubt,
            greeting: Mutex::default(),
        }
    }

    pub(crate) const fn home(&self) -> HomeId {
        self.home
    }

    /// The node it is on, for one that is not the home's own.
    pub(crate) fn node(&self) -> Option<&str> {
        self.node.as_deref()
    }

    pub(crate) const fn has_runs(&self) -> bool {
        self.has_runs
    }

    /// Whether the home is known to it by `root`.
    pub(crate) fn is_known_by(&self, root: &Root) -> bool {
        self.endpoint.as_ref().is_some_and(|its| its.root.is(root))
    }

    /// Whether this is the client for `endpoint`: the home is known there by the
    /// same secret, the Locus is who it was, and each role is where it was.
    pub(crate) fn is_at(&self, endpoint: &LocusEndpoint) -> bool {
        self.is_known_by(&endpoint.root)
            && self.endpoint.as_ref().is_some_and(|its| {
                its.service == endpoint.service
                    && its.builds == endpoint.builds
                    && its.backends == endpoint.backends
                    && its.dial.whom() == endpoint.dial.whom()
            })
    }

    pub(crate) const fn doubt(&self) -> &Doubt {
        &self.doubt
    }

    pub(crate) fn greeting(&self) -> Arc<OnceCell<Arc<Greeting>>> {
        self.greeted().clone()
    }

    /// Greets its service anew, if that is still the one that was started as
    /// `boot`.
    pub(crate) fn forgets(&self, boot: &str) {
        let mut greeting = self.greeted();
        if greeting.get().is_some_and(|it| it.boot == boot) {
            *greeting = Arc::default();
        }
    }

    fn greeted(&self) -> MutexGuard<'_, Arc<OnceCell<Arc<Greeting>>>> {
        // Nothing panics while it holds this.
        self.greeting.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The service that runs the home's programs, or the refusal of a home
    /// that has none.
    pub(crate) fn backends(&self) -> Result<&Backends, Refusal> {
        self.backends.as_ref().ok_or(UNAVAILABLE)
    }

    /// The home's Locus, or the refusal of a home that has none.
    pub(crate) fn endpoint(&self) -> Result<&LocusEndpoint, Refusal> {
        self.endpoint.as_ref().ok_or(UNAVAILABLE)
    }

    pub(crate) fn is(&self, at: At) {
        self.at.send_replace(at);
    }

    /// The runtime the home is on, or the refusal of a home that is on none.
    /// It waits for a dial that is under way.
    pub(crate) async fn runtime(&self) -> Result<Runtime, Refusal> {
        let is_told = |at: &At| !matches!(at, At::Dialing);
        self.on(is_told, DIALED_WITHIN).await
    }

    /// The same for a run that is to begin, which waits for the home to be on
    /// one, whatever the last dial came to, and for none that nobody dials.
    pub(crate) async fn runtime_to_begin(&self) -> Result<Runtime, Refusal> {
        let is_told = |at: &At| matches!(at, At::On { .. } | At::Over);
        self.on(is_told, COMES_WITHIN).await
    }

    /// The runtime it is on once `is_so` of where it is, if that is `within`.
    async fn on(
        &self,
        is_so: impl FnMut(&At) -> bool,
        within: Duration,
    ) -> Result<Runtime, Refusal> {
        let mut at = self.at.subscribe();
        let told = timeout(within, at.wait_for(is_so)).await;
        match told.ok().and_then(Result::ok).as_deref() {
            Some(At::On { line, boot }) => Ok(Runtime {
                line: line.clone(),
                boot: boot.clone(),
            }),
            Some(At::Over | At::Nowhere | At::Dialing) | None => Err(UNAVAILABLE),
        }
    }

    /// Ends a run on the runtime, whatever its runner is doing.
    pub(crate) async fn kill(&self, execution_id: &str) -> Killed {
        let Ok(runtime) = self.runtime().await else {
            return Killed::Unreached;
        };
        match runtime.asks(Callback::Kill, kill_body(execution_id)).await {
            Ok((status, body)) => killed(status, &body),
            Err(NoAnswer::Unasked | NoAnswer::Lost) => Killed::Unreached,
        }
    }
}

impl Runtime {
    /// Starts an attempt. None where it was never asked to.
    pub(crate) async fn start(&self, start: &Start) -> Option<Dispatched> {
        let body = start.body();
        // What the service would not read is not sent.
        if body.len() > MAX_BODY_BYTES {
            let too_large = Refused::Named("too_large".to_owned());
            return Some(Dispatched::Refused(too_large));
        }
        match self.asks(Callback::Start, body).await {
            Ok((status, body)) => Some(read_dispatched(status, &body)),
            Err(NoAnswer::Lost) => Some(Dispatched::Lost),
            Err(NoAnswer::Unasked) => None,
        }
    }

    async fn asks(&self, callback: Callback, body: String) -> Result<(u16, Vec<u8>), NoAnswer> {
        let within = Duration::from_millis(callback.timeout_ms());
        let (op, body) = (callback.name(), body.into_bytes());
        self.ask(op, body, MAX_BODY_BYTES, within).await
    }

    /// Asks for `op` and reads its answer whole: its status and at most
    /// `most` bytes. Whatever else comes, and nothing at all within `within`,
    /// is an answer that is lost.
    pub(crate) async fn ask(
        &self,
        op: &str,
        body: Vec<u8>,
        most: usize,
        within: Duration,
    ) -> Result<(u16, Vec<u8>), NoAnswer> {
        let asked = self.line.opens(op, None, body).ok_or(NoAnswer::Unasked)?;
        let answered = timeout(within, answer(asked, most)).await;
        answered.ok().flatten().ok_or(NoAnswer::Lost)
    }
}

/// The status and the bytes `asked` is answered.
async fn answer(mut asked: stream::Exchange, most: usize) -> Option<(u16, Vec<u8>)> {
    let Heard::Answer(answer) = asked.next().await? else {
        return None;
    };
    Some((answer.status, asked.whole(most).await?))
}

#[cfg(test)]
mod tests {
    use prima::locus::envelope::{write_error, write_ok};

    use super::*;

    /// A run is ended on its service by the two answers that say so, at the
    /// status they are given at, and by no other.
    #[test]
    fn a_kill_is_ended_by_what_says_so_at_its_own_status() {
        let ok = write_ok(&prima::json::Value::Bool(true));
        let refused = |why: &str| write_error(why, &prima::json::Members::default());
        assert_eq!(killed(200, ok.as_bytes()), Killed::Ended);
        assert_eq!(killed(200, refused("not_found").as_bytes()), Killed::Ended);
        for status in [400, 404, 500, 503] {
            let answer = refused("not_found");
            assert_eq!(killed(status, answer.as_bytes()), Killed::Owed, "{status}");
            assert_eq!(killed(status, ok.as_bytes()), Killed::Owed, "{status}");
        }
        for why in ["unknown_version", "malformed"] {
            let answer = refused(why);
            assert_eq!(killed(200, answer.as_bytes()), Killed::Owed, "{why}");
        }
        assert_eq!(killed(200, b"{}"), Killed::Owed);
    }

    #[test]
    fn an_attempt_s_id_names_its_run_and_its_fence_under_its_home() {
        let (home, other) = (HomeId::mint([1; 10]), HomeId::mint([2; 10]));
        let run = RunId::mint(1, [3; 10]);
        let wire = attempt_id(home, run, 2);
        assert_eq!(read_attempt_id(home, &wire), Some((run, 2)));
        assert_eq!(read_attempt_id(other, &wire), None);
        for unread in [
            execution_id(home, run),
            format!("{home}/{run}.0"),
            format!("{run}.1"),
        ] {
            assert_eq!(read_attempt_id(home, &unread), None, "{unread}");
        }
        // What the wire signs is a value it carries.
        assert!(prima::mac::is_value(&wire));
        assert!(prima::locus::instance::decode(&execution_id(home, run)).is_ok());
    }
}
