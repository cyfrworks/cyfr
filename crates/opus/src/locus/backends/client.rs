// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The one client of a home's backends service. It remembers nothing of what
//! the service runs: whoever asks names the owner, its version and the start
//! of the service it knows, and hears whether what it asked was done, was
//! refused by name, or is known by nobody to have been either.

use std::collections::BTreeMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use prima::b64;
use prima::digest::Digest;
use prima::json::{self, Value};
use prima::locus::envelope::{self, AUTH_HEADER};
use prima::mac::InvalidField;
use prima::teller::{Recipient, RecipientKey, SessionOwner, Variable};
use prima::{Class, Reason, Refusal};

use super::answer::{
    Answer, Closed, DiskAnswer, DiskState, Greeting, Healthy, HomeAnswer, HomeState, KeptHome,
    KeptHomes, Opened, OwnerReport, PacksHeld, PacksTaken, Reading, Refused, Released, Renewal,
    Statuses, Synced, Written, read_answer,
};
use super::message::{
    Close, Control, Environment, HomeChange, Open, Owner, OwnerEpoch, Process, Say, Session, Size,
    Sync, Unread, health_body,
};
use super::{
    BackendsKey, Code, ControlHeader, InvokeHeader, MAX_RECV_WAIT_MS, NO_BOOT, Operation,
    OwnerVersion, Route,
};
use crate::locus::{http, now_ms, random};

/// Where a home's backends service answers, and the secret the two share.
pub struct BackendsEndpoint {
    /// Its base URL.
    pub url: String,
    pub key: BackendsKey,
}

/// Whose word a control message is: one opening of the home, to one start of
/// the service.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Controller {
    /// The opening's own, above every earlier one's. The service takes
    /// nothing of an earlier one once it heard of this.
    pub generation: u64,
    /// What the opening is called.
    pub opening: String,
    /// The start of the service, as it last greeted the home.
    pub boot: String,
}

/// Why nobody can say that what was asked was done.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Undone {
    /// The service said so, by name: or would have, of a message that is not
    /// one it reads, which is not sent.
    Refused(Refused),
    /// No answer of the service's came. It may have been done, and may still
    /// be.
    Lost,
}

pub type Asked<T> = Result<T, Undone>;

impl From<Code> for Undone {
    fn from(code: Code) -> Self {
        Self::Refused(code.into())
    }
}

impl From<Unread> for Undone {
    fn from(unread: Unread) -> Self {
        unread.code().into()
    }
}

/// A name that no header carries is one the service would not read.
impl From<InvalidField> for Undone {
    fn from(_: InvalidField) -> Self {
        Code::BadRequest.into()
    }
}

/// An environment for an owner whose name no seal carries.
const UNSEALED: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("environment_unsealed"),
    "Something went wrong.",
);

/// How the environment of an owner's programs comes to be sealed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Sealing {
    /// Nobody's secret is in it, so nobody is asked: it is sealed.
    Sealed(Environment),
    /// The teller seals it for this recipient, with the values it is shown
    /// for it. The home is shown neither.
    Disclose(Recipient),
}

/// How often a control message is numbered anew once a later one was applied
/// before it.
const OVERTAKEN: usize = 4;

/// The one client of a home's backends service.
pub struct Backends {
    endpoint: BackendsEndpoint,
    /// The last control message's number. The service applies them in this
    /// order, whoever sent them.
    numbered: AtomicU64,
}

impl Backends {
    pub fn new(endpoint: BackendsEndpoint) -> Self {
        Self {
            endpoint,
            numbered: AtomicU64::new(0),
        }
    }

    /// Posts `body` as `operation` and reads its answer. The service's
    /// listener is reached in the clear, on the island's own network.
    async fn post<A: Answer>(
        &self,
        route: Route,
        header: Option<&str>,
        body: &str,
        within_ms: u64,
    ) -> Asked<A> {
        let base = envelope::base_url(&self.endpoint.url).ok_or(Undone::Lost)?;
        let authority = base.strip_prefix("http://").ok_or(Undone::Lost)?;
        let mut headers = vec![("content-type", "application/json")];
        headers.extend(header.map(|header| (AUTH_HEADER, header)));
        let within = Duration::from_millis(within_ms);
        let posted = http::post_heard_early(
            authority,
            route.path(),
            &headers,
            body.as_bytes(),
            route.most(),
            within,
        );
        let (status, answer) = posted.await.map_err(|_| Undone::Lost)?;
        heard(status, &answer)
    }

    /// Whether the service is there. It says so to anybody.
    pub async fn health(&self) -> Asked<()> {
        let (body, within) = (health_body(), Operation::Health.within_ms());
        let healthy = self.post(Route::Health, None, &body, within).await;
        healthy.map(|Healthy| ())
    }

    /// Says `control`, under a number of its own. A message that a later one
    /// overtook was applied nowhere, and is said again under the next; one
    /// that is refused so every time is an opening's that is over.
    async fn control<A: Answer>(
        &self,
        generation: u64,
        opening: &str,
        boot: &str,
        control: &Control,
    ) -> Asked<A> {
        let body = control.body()?;
        let key = self.endpoint.key.control()?;
        let within = control.operation().within_ms();
        let mut answer = Err(Code::StaleControl.into());
        for _ in 0..OVERTAKEN {
            let header = ControlHeader {
                generation,
                seq: self.numbered.fetch_add(1, Ordering::Relaxed) + 1,
                opening: opening.to_owned(),
                boot: boot.to_owned(),
                ts: now_ms(),
            };
            let header = header.sign(&key, body.as_bytes())?;
            answer = self
                .post(Route::Control, Some(&header), &body, within)
                .await;
            let Err(Undone::Refused(refused)) = &answer else {
                break;
            };
            if refused.code != Code::StaleControl {
                break;
            }
        }
        answer
    }

    async fn said<A: Answer>(&self, by: &Controller, control: &Control) -> Asked<A> {
        self.control(by.generation, &by.opening, &by.boot, control)
            .await
    }

    /// Asks the service which start of it this is, and tells it whose
    /// generation it hears.
    pub async fn hello(&self, generation: u64, opening: &str) -> Asked<Greeting> {
        let hello = Control::Hello {
            generation,
            opening: opening.to_owned(),
        };
        self.control(generation, opening, NO_BOOT, &hello).await
    }

    /// Has the service run one owner's programs at one version, in the place
    /// of an earlier one. Said again it is the same, and its lease anew.
    pub async fn sync(&self, by: &Controller, sync: Sync) -> Asked<Synced> {
        self.said(by, &Control::Sync(sync)).await
    }

    /// Renews the lease of each owner. One that is `unknown` runs nothing
    /// any more, whatever became of it.
    pub async fn renew(
        &self,
        by: &Controller,
        lease_ms: u64,
        owners: Vec<OwnerEpoch>,
    ) -> Asked<Renewal> {
        self.said(by, &Control::Renew { lease_ms, owners }).await
    }

    /// Lets go of each owner, at this version of it and at every earlier
    /// one. What it runs is ended.
    pub async fn release(
        &self,
        by: &Controller,
        owners: Vec<OwnerEpoch>,
    ) -> Asked<Vec<OwnerVersion>> {
        let released: Released = self.said(by, &Control::Release { owners }).await?;
        Ok(released.0)
    }

    /// Lets go of every owner but those of `keep`, whichever home it was.
    pub async fn reconcile(
        &self,
        by: &Controller,
        keep: Vec<OwnerEpoch>,
    ) -> Asked<Vec<OwnerVersion>> {
        let released: Released = self.said(by, &Control::Reconcile { keep }).await?;
        Ok(released.0)
    }

    /// How each owner fares that the service runs, of `MAX_STATUS_OWNERS`
    /// at the most.
    pub async fn status(&self, by: &Controller, owners: Vec<Owner>) -> Asked<Vec<OwnerReport>> {
        let statuses: Statuses = self.said(by, &Control::Status { owners }).await?;
        Ok(statuses.0)
    }

    /// Empties one kept home or takes it away, once what runs in it is
    /// ended. A home that is being made or changed is `conflict`.
    pub async fn home(
        &self,
        by: &Controller,
        change: HomeChange,
        home: KeptHome,
        athanor_memory_bytes: Option<u64>,
    ) -> Asked<HomeState> {
        let control = Control::Home {
            change,
            athanor: home.athanor,
            home_id: home.home_id,
            athanor_memory_bytes,
        };
        let changed: HomeAnswer = self.said(by, &control).await?;
        Ok(changed.state)
    }

    /// Every kept home the service has, whichever home of ours it is of.
    pub async fn homes(&self, by: &Controller) -> Asked<Vec<KeptHome>> {
        let homes: KeptHomes = self.said(by, &Control::Homes).await?;
        Ok(homes.0)
    }

    /// Removes the disk of `athanor` and every home on it, once all it runs
    /// is ended. Only `conflict` says that nothing was begun: of any other
    /// refusal nobody knows, and it may be asked again.
    pub async fn remove_disk(&self, by: &Controller, athanor: &str) -> Asked<DiskState> {
        let control = Control::RemoveDisk {
            athanor: athanor.to_owned(),
        };
        let removed: DiskAnswer = self.said(by, &control).await?;
        Ok(removed.state)
    }

    /// Posts `body` as this version of an owner's, once and for this once
    /// alone.
    async fn signed<A: Answer>(
        &self,
        of: &SessionOwner,
        route: Route,
        body: &str,
        within_ms: u64,
    ) -> Asked<A> {
        let version = OwnerVersion::from(of);
        let key = self.endpoint.key.owner(&version)?;
        let header = InvokeHeader {
            of: version,
            boot: of.boot.clone(),
            ts: now_ms(),
            // With none to draw there is nothing to send.
            nonce: b64::encode_url(&random::<18>().map_err(|_| Undone::Lost)?),
        };
        let header = header.sign(&key, body.as_bytes())?;
        self.post(route, Some(&header), body, within_ms).await
    }

    async fn say<A: Answer>(&self, of: &SessionOwner, say: Say, waits_ms: u64) -> Asked<A> {
        let within = say.operation().within_ms() + waits_ms;
        let session = Session {
            of: epoch_of(of),
            say,
        };
        let body = session.body()?;
        self.signed(of, Route::Session, &body, within).await
    }

    /// Starts the process `open` names, or finds it running. While its
    /// answer is lost it may start yet: asked for again it is the same
    /// process, and closed it is none.
    pub async fn open(&self, of: &SessionOwner, open: Open) -> Asked<Opened> {
        self.say(of, Say::Open(open), 0).await
    }

    /// Writes `lines` to a process. `rests` says that its program waits for
    /// its next work after them, and may give its place to other work until
    /// then: it is then `unknown_session`, with nothing written.
    pub async fn send(
        &self,
        of: &SessionOwner,
        session: &str,
        lines: Vec<String>,
        rests: bool,
    ) -> Asked<Written> {
        let session = session.to_owned();
        let send = Say::Send {
            session,
            lines,
            rests,
        };
        self.say(of, send, 0).await
    }

    /// The lines a process wrote past `after`, once there is one or it
    /// ended, and none after `max_wait_ms` of neither, of which there are
    /// `MAX_RECV_WAIT_MS` at the most. Asked again it answers the same.
    pub async fn recv(
        &self,
        of: &SessionOwner,
        session: &str,
        after: u64,
        max_wait_ms: u64,
    ) -> Asked<Reading<String>> {
        let max_wait_ms = max_wait_ms.min(MAX_RECV_WAIT_MS);
        let recv = Say::Recv {
            session: session.to_owned(),
            after,
            max_wait_ms,
        };
        self.say(of, recv, max_wait_ms).await
    }

    /// Writes 1 to `MAX_CHUNK_BYTES` bytes to a process's terminal.
    pub async fn input(&self, of: &SessionOwner, session: &str, bytes: Vec<u8>) -> Asked<Written> {
        let session = session.to_owned();
        self.say(of, Say::Input { session, bytes }, 0).await
    }

    /// The chunks a terminal wrote past `after`, as `recv` answers lines.
    pub async fn output(
        &self,
        of: &SessionOwner,
        session: &str,
        after: u64,
        max_wait_ms: u64,
    ) -> Asked<Reading<Vec<u8>>> {
        let max_wait_ms = max_wait_ms.min(MAX_RECV_WAIT_MS);
        let output = Say::Output {
            session: session.to_owned(),
            after,
            max_wait_ms,
        };
        self.say(of, output, max_wait_ms).await
    }

    pub async fn resize(&self, of: &SessionOwner, session: &str, size: Size) -> Asked<Written> {
        let session = session.to_owned();
        self.say(of, Say::Resize { session, size }, 0).await
    }

    /// Whether the service holds the packs `digest` names, now for
    /// `process`. What it says it holds is what its open names.
    pub async fn packs_hold(
        &self,
        of: &SessionOwner,
        process: Process,
        digest: Digest,
    ) -> Asked<PacksHeld> {
        self.say(of, Say::PacksHold { process, digest }, 0).await
    }

    /// Hands over one part of the packs that `packs_hold` found missing:
    /// each of `MAX_PACK_PART_BYTES` at the most, numbered from 0, and each
    /// once the one before was taken.
    pub async fn packs_put(
        &self,
        of: &SessionOwner,
        process: Process,
        digest: Digest,
        seq: u64,
        last: bool,
        part: Vec<u8>,
    ) -> Asked<PacksTaken> {
        let put = Say::PacksPut {
            process,
            digest,
            seq,
            last,
            part,
        };
        self.say(of, put, 0).await
    }

    /// Ends the lifetime of `process`, started or not, and answers once its
    /// place is back. `of` is the version it was asked for by, whatever
    /// became of that, at the start of the service there is now. Refused
    /// `unavailable` its place is still held, and it is closed again.
    pub async fn close(&self, of: &SessionOwner, process: Process) -> Asked<()> {
        let close = Close {
            of: epoch_of(of),
            process,
        };
        let (body, within) = (close.body()?, Operation::Close.within_ms());
        let closed = self.signed(of, Route::Close, &body, within).await;
        closed.map(|Closed| ())
    }

    /// How the environment of `programs` is sealed, for the start of the
    /// service `of` names and no other: each program, and what each variable
    /// of its environment holds.
    pub fn sealing(
        &self,
        of: SessionOwner,
        programs: BTreeMap<String, BTreeMap<String, Variable>>,
    ) -> Result<Sealing, Refusal> {
        let texts = texts(&programs);
        let key = self.endpoint.key.seal().map_err(|_| UNSEALED)?;
        let to = Recipient::Session {
            key: RecipientKey::new(&key),
            owner: of,
            programs,
        };
        let Some(texts) = texts else {
            return Ok(Sealing::Disclose(to));
        };
        let sealed = to.seal(json::write(&texts).as_bytes(), &random()?);
        let sealed = sealed.map_err(|_| UNSEALED)?;
        Ok(Sealing::Sealed(Environment::sealed(sealed)))
    }
}

fn epoch_of(of: &SessionOwner) -> OwnerEpoch {
    OwnerEpoch {
        owner: OwnerVersion::from(of).owner,
        epoch: of.epoch,
    }
}

/// The environment of `programs` where all of it is texts, nobody's secret
/// among them.
fn texts(programs: &BTreeMap<String, BTreeMap<String, Variable>>) -> Option<Value> {
    let text = |variable: &Variable| match variable {
        Variable::Text(text) => Some(Value::Text(text.clone())),
        Variable::Value(_) => None,
    };
    let environment = |variables: &BTreeMap<String, Variable>| {
        let texts = variables.iter();
        let texts = texts.map(|(name, variable)| Some((name.clone(), text(variable)?)));
        texts.collect::<Option<_>>().map(Value::Object)
    };
    let each = programs.iter();
    let each = each.map(|(program, variables)| Some((program.clone(), environment(variables)?)));
    each.collect::<Option<_>>().map(Value::Object)
}

/// What the answer `body` at `status` says of what was asked. A refusal at a
/// status that is not its own is some other's than the service's.
fn heard<A: Answer>(status: u16, body: &[u8]) -> Asked<A> {
    if status == 200 {
        return read_answer(body).map_err(|_| Undone::Lost);
    }
    let refused = Refused::read(body).ok();
    let refused = refused.filter(|refused| refused.code.status() == status);
    Err(refused.map_or(Undone::Lost, Undone::Refused))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_answer_is_done_refused_by_name_or_nobodys() {
        let closed = |status, body: &str| heard::<Closed>(status, body.as_bytes());
        let done = r#"{"status":"closed","version":10}"#;
        assert_eq!(closed(200, done), Ok(Closed));
        let refused = r#"{"error":"unavailable","version":10}"#;
        assert_eq!(closed(503, refused), Err(Code::Unavailable.into()));
        for (status, body) in [
            // The right word, of somebody else.
            (502, refused),
            (200, refused),
            (503, done),
            (503, r#"{"error":"unavailable","version":9}"#),
            (503, r#"{"error":"out_of_order","version":10}"#),
            (503, "<html>unavailable</html>"),
            (200, r#"{"status":"closed","version":9}"#),
            (200, r#"{"status":"closed"}"#),
            (200, ""),
        ] {
            assert_eq!(closed(status, body), Err(Undone::Lost), "{status} {body}");
        }
    }
}
