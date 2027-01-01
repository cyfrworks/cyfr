// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How a request to a server leaves the home, and what lets it.
//!
//! Each is decided by itself. In one transaction whoever it is for is found
//! to have the right still, the server and its tool to be as they were, and
//! the credential its person confirmed to have leave to go there once. An
//! account's token that is about to end is renewed then, its host is looked
//! up, every address it is at is judged by the one rule, and the request is
//! pinned to one that may be reached. All of that takes its time, so a
//! second transaction, of the writer, decides it over again, and what that
//! one gives leave to is what goes. Only after it has committed does the
//! teller send it. Until then nothing has left, and whatever goes wrong is
//! said to be so.
//!
//! One to a server that was connected without a credential is decided the
//! same, but for the credential, and goes by no teller (`OutwardHttp`).

use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use std::time::Duration;

use arca::{AthanorGrant, Lane, Tx, WriteTx};
use prima::dest::Method;
use prima::digest::Digest;
use prima::task::BoxFuture;
use prima::teller::{RequestHead, SendLimits};
use prima::{Class, PersonId, Reason, Refusal};
use sanctum::cards::Allowed;
use sanctum::{Attach, Attached as Answered, Unattached};
use tokio::time::{Instant, timeout, timeout_at};

use super::TOOL_CHANGED;
use super::allowed::Using;
use super::asks::entered;
use super::rows::{self, Server};
use crate::core::Url;
use crate::mcp::Transport;
use crate::mcp::http::{Http, Post, Posts};
use crate::ops::toolserver::At;
use crate::places::{Place, Use};
use crate::programs::entering;
use crate::{EgressPolicy, Opus};

/// How long the lookup of a host may take.
const FOUND_WITHIN: Duration = Duration::from_secs(10);

const NOT_FOUND: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("tool_server_not_found"),
    "There is nothing at the server's address.",
);
const NOT_REACHED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("tool_server_address_refused"),
    "CYFR doesn't send anything to the server's address.",
);
const IN_THE_CLEAR: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("tool_server_in_the_clear"),
    "Without https, CYFR only connects to a server at a private address that an administrator \
     listed. Use its https address.",
);
const NOT_IN_TIME: Refusal = Refusal::new(
    Class::Timeout,
    Reason::new("tool_server_not_asked_in_time"),
    "The server couldn't be reached in time.",
);
/// Whoever sends it has the request, and has not said what came of it.
const UNHEARD: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("send_uncertain"),
    "The request may or may not have been sent. Check before you send it again.",
);

/// On whose behalf a server is asked something.
#[derive(Clone)]
pub(super) enum Whose {
    /// A call, which uses a tool.
    Call(Arc<Using>),
    /// Whoever connected it, who need not be there.
    Asking(PersonId),
}

impl Whose {
    /// Whose server it is.
    fn person(&self) -> PersonId {
        match self {
            Self::Call(of) => of.op.person(),
            Self::Asking(person) => *person,
        }
    }

    /// Enters whose it is in a transaction before a request leaves, if
    /// everything it stands on is still so in it.
    pub(super) fn stands<'x>(
        &self,
        opus: &Opus,
        tx: &impl Tx<'x>,
        server: &Server,
    ) -> Result<AthanorGrant<'x>, Refusal> {
        match self {
            Self::Asking(person) => entered(opus, tx, *person, server.ask, server.revision),
            Self::Call(of) => {
                let owner = of.op.enter(tx)?;
                let rows = tx.read_athanor(&owner);
                let server = rows::asked(&rows, server.ask, server.revision)?;
                let server = server.ok_or(TOOL_CHANGED)?;
                let tool = rows::tool(&rows, &server, &of.op.args().tool)?;
                let as_it_was = tool.is_some_and(|tool| tool.digest == of.tool.digest);
                as_it_was.then_some(owner).ok_or(TOOL_CHANGED)
            }
        }
    }

    /// The same in the last transaction there is before the tool is used: the
    /// use goes out as this commits.
    fn goes<'x>(
        &self,
        opus: &Opus,
        tx: &WriteTx<'x>,
        server: &Server,
    ) -> Result<AthanorGrant<'x>, Refusal> {
        let owner = self.stands(opus, tx, server)?;
        if let Self::Call(of) = self {
            of.goes(opus, tx, &owner)?;
        }
        Ok(owner)
    }
}

/// The one of `at`, where the host of `to` is, that a request there is sent
/// to.
pub(super) fn picked(egress: &EgressPolicy, to: &Url, at: &[IpAddr]) -> Result<IpAddr, Refusal> {
    let pick = |is_over_tls| egress.pick_server(is_over_tls, to.name(), at.iter().copied());
    let is_over_tls = to.scheme == "https";
    pick(is_over_tls).ok_or_else(|| {
        let with_tls = !is_over_tls && pick(true).is_some();
        if with_tls { IN_THE_CLEAR } else { NOT_REACHED }
    })
}

impl Opus {
    /// The address a request to `to` is pinned to: one its host is at that
    /// may be reached.
    async fn pins(&self, to: &Url) -> Result<SocketAddr, Refusal> {
        let at = match to.literal() {
            Some(address) => vec![address],
            None => {
                let found = timeout(FOUND_WITHIN, self.names.lookup(to.name())).await;
                found.unwrap_or_default()
            }
        };
        if at.is_empty() {
            return Err(NOT_FOUND);
        }
        Ok(SocketAddr::new(picked(&self.egress, to, &at)?, to.port))
    }

    /// What carries messages to `server`, for whoever `whose` is.
    pub(super) fn reaches(
        &self,
        server: &Server,
        whose: Whose,
    ) -> Result<Box<dyn Transport>, Refusal> {
        match &server.at {
            At::Url(address) => Ok(Box::new(Http(Arc::new(Outward {
                opus: self.clone(),
                to: Url::parse(&address.url).ok_or(rows::CORRUPT)?,
                is_attached: address.attached.is_some(),
                server: server.clone(),
                whose,
            })))),
            At::Program(name) => {
                let person = whose.person();
                let (uses, of) = (whose.clone(), (self.clone(), server.clone()));
                let uses = entering(move |tx| uses.goes(&of.0, tx, &of.1));
                let (opus, server) = (self.clone(), server.clone());
                let enter = entering(move |tx| whose.stands(&opus, tx, &server));
                let programs = self.programs();
                let program = programs.as_server(name.clone(), person, enter, uses);
                Ok(Box::new(program))
            }
        }
    }
}

/// What lets out the requests to one server for one of whom it serves.
struct Outward {
    opus: Opus,
    to: Url,
    /// Whether a credential goes with each.
    is_attached: bool,
    server: Server,
    whose: Whose,
}

impl Outward {
    /// Leave to attach the credential its person signed for to the one
    /// request of the digest `line`, if all it stands on is so in `tx`.
    fn leave<'x>(&self, tx: &impl Tx<'x>, line: Digest) -> Result<Allowed, Refusal> {
        let owner = self.whose.stands(&self.opus, tx, &self.server)?;
        let signed = self.server.as_signed()?.ok_or(rows::CORRUPT)?;
        let cards = self.opus.sanctum.cards();
        cards.tool_server(tx, &owner, &signed, Method::Post, line)
    }

    /// `post` as it is to be sent, and a place for it. It has not left.
    async fn readies(self: Arc<Self>, mut post: Post) -> Result<(Place, Going), Refusal> {
        let left = post.until.saturating_duration_since(Instant::now());
        let place = self.opus.place(self.whose.person(), Use::Ask, left).await?;
        let head = RequestHead {
            method: Method::Post,
            url: self.to.form(),
            headers: std::mem::take(&mut post.headers),
        };
        let going = if self.is_attached {
            self.readies_attached(post, head).await?
        } else {
            self.readies_bare(post, head).await?
        };
        Ok((place, going))
    }

    /// The same for one that carries no credential.
    async fn readies_bare(
        self: Arc<Self>,
        post: Post,
        head: RequestHead,
    ) -> Result<Going, Refusal> {
        let store = self.opus.sanctum.store();
        let of = self.clone();
        let stands = store.read(move |tx| {
            let owner = of.whose.stands(&of.opus, tx, &of.server);
            owner.map(drop)
        });
        stands.await?;
        let address = self.opus.pins(&self.to).await?;
        let of = self.clone();
        let goes = store.write(Lane::Normal, move |tx| {
            let owner = if post.is_use {
                of.whose.goes(&of.opus, tx, &of.server)
            } else {
                of.whose.stands(&of.opus, tx, &of.server)
            };
            owner.map(drop)
        });
        goes.await?;
        Ok(Going::Bare(Unattached {
            head,
            address,
            limits: post.limits(),
            body: post.body,
        }))
    }

    /// The same for one with the credential its person signed for, and the
    /// leave to attach it.
    async fn readies_attached(
        self: Arc<Self>,
        post: Post,
        head: RequestHead,
    ) -> Result<Going, Refusal> {
        let request = rows::json(&(&head, Digest::of(&post.body)))?;
        let line = Digest::of(request.as_bytes());
        let store = self.opus.sanctum.store();
        let of = self.clone();
        let allowed = store.read(move |tx| of.leave(tx, line)).await?;
        let within = Duration::from_millis(post.limits().timeout_ms);
        let renewed = self.opus.renewed_for(allowed, within).await?;
        let address = self.opus.pins(&self.to).await?;
        // The renewal and the lookup took their time. The credential is
        // handed over, as it is by now, for what a transaction of the writer
        // finds so, and commits.
        let of = self.clone();
        let (is_use, mut limits) = (post.is_use, post.limits());
        let allowed = store.write(Lane::Normal, move |tx| {
            if is_use {
                drop(of.whose.goes(&of.opus, tx, &of.server)?);
            }
            let allowed = of.leave(tx, line)?;
            // It lasts as what goes with it does: another call may have renewed
            // that meanwhile.
            if allowed.attaches() == renewed.attaches() {
                limits.timeout_ms = renewed.lasts(limits.timeout_ms, tx.now())?;
            }
            Ok::<_, Refusal>((allowed, limits))
        });
        let (allowed, limits) = allowed.await?;
        let attach = Attach {
            line,
            head,
            address,
            limits,
            body: post.body,
        };
        Ok(Going::Attached(Box::new((allowed, attach))))
    }
}

/// A request that may go, by whom it does.
enum Going {
    /// By the teller, with a credential.
    Attached(Box<(Allowed, Attach)>),
    /// By nobody but the home itself, with none.
    Bare(Unattached),
}

impl Post {
    /// How much it may be, and take, from now on.
    fn limits(&self) -> SendLimits {
        let left = self.until.saturating_duration_since(Instant::now());
        SendLimits {
            request_bytes: self.body.len() as u64,
            response_bytes: self.most as u64,
            timeout_ms: u64::try_from(left.as_millis()).unwrap_or(u64::MAX),
        }
    }
}

impl Posts for Arc<Outward> {
    fn post(&self, post: Post) -> BoxFuture<'_, Result<Answered, Refusal>> {
        Box::pin(async move {
            let until = post.until;
            let ready = timeout_at(until, self.clone().readies(post)).await;
            let (place, going) = ready.map_err(|_| NOT_IN_TIME)??;
            // From here it may be on its way.
            let sends = async {
                match going {
                    Going::Attached(going) => place.sends(going.0, going.1).await,
                    Going::Bare(request) => place.sends_bare(&*self.opus.outward, request).await,
                }
            };
            timeout_at(until, sends).await.map_err(|_| UNHEARD)?
        })
    }
}
