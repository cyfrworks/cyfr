// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The home's Locus, and the only code that speaks to it: what the home
//! asks of its worker service, and how its runners' calls are read and
//! answered.

pub(crate) mod authority;
#[cfg_attr(
    not(feature = "testkit"),
    expect(dead_code, reason = "no program's process is run in this release")
)]
pub(crate) mod backends;
#[cfg_attr(not(test), expect(dead_code, reason = "no program session is run yet"))]
pub(crate) mod brain;
#[cfg_attr(
    not(test),
    expect(dead_code, reason = "no person's browser is driven yet")
)]
pub(crate) mod browser;
pub(crate) mod builds;
pub(crate) mod calls;
pub(crate) mod host;
pub(crate) mod http;
#[cfg_attr(
    not(test),
    expect(dead_code, reason = "no program's process is run in this release")
)]
pub(crate) mod logins;
mod members;
pub(crate) mod pool;

use std::net::IpAddr;
use std::sync::{Mutex, PoisonError};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use ipnet::IpNet;
use prima::locus::envelope::{self, AUTH_HEADER, MAX_BODY_BYTES};
use prima::locus::worker::{
    Callback, Dispatch, DispatchKind, Dispatched, Refused, Reported, Root, Start, kill_body,
    read_dispatched, read_reported, status_body,
};
use prima::net::{self, Reach, Verdict};
use prima::{Class, HomeId, Reason, Refusal, RunId, b64};

pub use self::backends::BackendsKey;
use self::backends::client::Backends;
pub use self::backends::client::BackendsEndpoint;
pub use builds::BuildsEndpoint;

/// What the operator says of where a run's requests may go.
#[derive(Debug, Clone, Default)]
pub struct EgressPolicy {
    /// The hosts whose private addresses a request may reach. A person's
    /// answer adds none.
    pub private_hosts: Vec<String>,
    /// The networks this home's own services answer on, which no request
    /// reaches.
    pub own: Vec<IpNet>,
}

impl EgressPolicy {
    /// The `addresses` of `host`, each as the one rule judges it.
    pub(crate) fn judge(
        &self,
        host: &str,
        addresses: impl IntoIterator<Item = IpAddr>,
    ) -> Vec<(IpAddr, Verdict)> {
        let listed = |private: &String| private.eq_ignore_ascii_case(host);
        let reach = Reach {
            own: &self.own,
            private_host: self.private_hosts.iter().any(listed),
        };
        let judge = |address| (address, net::judge(address, reach));
        addresses.into_iter().map(judge).collect()
    }

    /// The one of the `addresses` of `host` that a request there is sent
    /// to, or none when it may reach none of them.
    pub fn pick(&self, host: &str, addresses: impl IntoIterator<Item = IpAddr>) -> Option<IpAddr> {
        chosen(&self.judge(host, addresses))
    }
}

/// The address a request is pinned to, among those `judged`: one that may
/// be reached, and an IPv4 one where there is one, since the island's guard
/// forwards nothing else from the role.
pub(crate) fn chosen(judged: &[(IpAddr, Verdict)]) -> Option<IpAddr> {
    let reached =
        |(_, verdict): &&(IpAddr, Verdict)| matches!(verdict, Verdict::Public | Verdict::Private);
    let mut reached = judged.iter().filter(reached).map(|(address, _)| *address);
    let first = reached.next()?;
    Some(if first.is_ipv4() {
        first
    } else {
        reached.find(IpAddr::is_ipv4).unwrap_or(first)
    })
}

/// Where a home's Locus answers, and the secret it knows the home by.
pub struct LocusEndpoint {
    /// The worker service's base URL.
    pub worker: String,
    /// Its configured id, which its keys are derived over.
    pub service: String,
    /// The base URL its runners call this home back at.
    pub host_api: String,
    pub root: Root,
    /// Where its builds role is. A home without it builds nothing.
    pub builds: Option<BuildsEndpoint>,
    pub egress: EgressPolicy,
    /// The service that runs its people's programs. None for a home whose
    /// programs run nowhere.
    pub backends: Option<BackendsEndpoint>,
}

/// The one client of a home's Locus. A home may have none: it opens, and
/// refuses to run anything.
pub struct LocusClient {
    endpoint: Option<LocusEndpoint>,
    /// The worker service's own start, as it last said.
    boot: Mutex<Option<String>>,
    backends: Option<Backends>,
}

pub(crate) const UNAVAILABLE: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("locus_unavailable"),
    "Nothing can run just now.",
);
const NO_ENTROPY: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("no_entropy"),
    "Something went wrong.",
);

/// What a worker service answers a kill of a run that no runner of its boot
/// holds or held, and the status it answers it at. The same word at another
/// status is of a request it did not read as one of this home's.
const NOT_HELD: (u16, &str) = (200, "not_found");

/// What became of a kill.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Killed {
    /// The service runs it no more: it ended the run, or holds none of the
    /// name.
    Ended,
    /// The service answered, and nothing says the run is ended.
    Owed,
    /// The service said nothing that reads, of this run or of its own start.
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
    pub fn new(mut endpoint: Option<LocusEndpoint>) -> Self {
        let backends = endpoint.as_mut().and_then(|it| it.backends.take());
        Self {
            endpoint,
            boot: Mutex::new(None),
            backends: backends.map(Backends::new),
        }
    }

    /// The service that runs the home's programs, or the refusal of a home
    /// that has none.
    #[cfg_attr(
        not(feature = "testkit"),
        expect(dead_code, reason = "no program's process is run in this release")
    )]
    pub(crate) fn backends(&self) -> Result<&Backends, Refusal> {
        self.backends.as_ref().ok_or(UNAVAILABLE)
    }

    /// The home's Locus, or the refusal of a home that has none.
    pub(crate) fn endpoint(&self) -> Result<&LocusEndpoint, Refusal> {
        self.endpoint.as_ref().ok_or(UNAVAILABLE)
    }

    /// Posts `body` as `callback`, signed with the service's dispatch key.
    async fn ask(&self, callback: Callback, boot: &str, body: &str) -> Option<(u16, Vec<u8>)> {
        let endpoint = self.endpoint.as_ref()?;
        if body.len() > MAX_BODY_BYTES {
            return None;
        }
        // Its listener is reached in the clear, on the island's own network.
        let base = envelope::base_url(&endpoint.worker)?;
        let authority = base.strip_prefix("http://")?;
        let dispatch = Dispatch {
            service: endpoint.service.clone(),
            boot: boot.to_owned(),
            ts: now_ms(),
            nonce: b64::encode_url(&random::<18>().ok()?),
        };
        let key = endpoint.root.worker_key(&endpoint.service).ok()?.dispatch();
        let header = dispatch.sign(DispatchKind::Request, &key, body.as_bytes());
        let headers = [
            (AUTH_HEADER, header.ok()?.as_str().to_owned()),
            ("content-type", "application/json".to_owned()),
        ];
        let headers = headers
            .each_ref()
            .map(|(name, value)| (*name, value.as_str()));
        let within = Duration::from_millis(callback.timeout_ms());
        let posted = http::post(
            authority,
            callback.route(),
            &headers,
            body.as_bytes(),
            MAX_BODY_BYTES,
            within,
        );
        posted.await.ok()
    }

    /// What the worker service holds.
    pub(crate) async fn status(&self) -> Reported {
        // A status names no boot of the service: it is how one is learned.
        match self
            .ask(Callback::Status, "boot_unknown", &status_body())
            .await
        {
            Some((status, body)) => read_reported(status, &body),
            None => Reported::Lost,
        }
    }

    /// The service's own start, which an assignment is addressed to.
    pub(crate) async fn boot(&self) -> Result<String, Refusal> {
        let Reported::Status(status) = self.status().await else {
            return Err(UNAVAILABLE);
        };
        let mut boot = self.boot.lock().unwrap_or_else(PoisonError::into_inner);
        *boot = Some(status.boot.clone());
        Ok(status.boot)
    }

    /// Starts an attempt on the service whose start is `boot`.
    pub(crate) async fn start(&self, boot: &str, start: &Start) -> Dispatched {
        let body = start.body();
        // What the service would not read is not sent.
        if body.len() > MAX_BODY_BYTES {
            let too_large = prima::locus::worker::Refused::Named("too_large".to_owned());
            return Dispatched::Refused(too_large);
        }
        match self.ask(Callback::Start, boot, &body).await {
            Some((status, body)) => read_dispatched(status, &body),
            None => Dispatched::Lost,
        }
    }

    /// Ends a run on the service, whatever its runner is doing. A home that
    /// has started nothing since it opened was told no start of the service,
    /// and asks for it: a run an earlier opening gave out is ended as one of
    /// this opening is.
    pub(crate) async fn kill(&self, execution_id: &str) -> Killed {
        let known = {
            let boot = self.boot.lock().unwrap_or_else(PoisonError::into_inner);
            boot.clone()
        };
        let boot = match known {
            Some(boot) => boot,
            None => match self.boot().await {
                Ok(boot) => boot,
                Err(_) => return Killed::Unreached,
            },
        };
        let answer = match self
            .ask(Callback::Kill, &boot, &kill_body(execution_id))
            .await
        {
            Some((status, body)) => killed(status, &body),
            None => Killed::Unreached,
        };
        // The service may have started again since it said its start: the
        // next kill asks for it anew.
        if answer != Killed::Ended {
            let mut boot = self.boot.lock().unwrap_or_else(PoisonError::into_inner);
            *boot = None;
        }
        answer
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A run is ended on its service by the two answers that say so, at the
    /// status they are given at, and by no other.
    #[test]
    fn a_kill_is_ended_by_what_says_so_at_its_own_status() {
        let ok = envelope::write_ok(&prima::json::Value::Bool(true));
        let refused = |why: &str| envelope::write_error(why, &prima::json::Members::default());
        assert_eq!(killed(200, ok.as_bytes()), Killed::Ended);
        assert_eq!(killed(200, refused("not_found").as_bytes()), Killed::Ended);
        for status in [401, 400, 404, 500, 503] {
            let answer = refused("not_found");
            assert_eq!(killed(status, answer.as_bytes()), Killed::Owed, "{status}");
            assert_eq!(killed(status, ok.as_bytes()), Killed::Owed, "{status}");
        }
        for why in ["bad_mac", "replayed", "unknown_version", "malformed"] {
            for status in [200, 401] {
                let answer = refused(why);
                assert_eq!(killed(status, answer.as_bytes()), Killed::Owed, "{why}");
            }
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
