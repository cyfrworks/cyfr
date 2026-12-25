// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The teller's one client. What it is asked to do with a credential it
//! takes an `Allowed` for, by value.
//!
//! What crosses the socket is `prima::teller`'s and nothing of this file's:
//! both ends pass every frame through one `Exchange`, which has the order of
//! a job, the end of each body and the credit each side has.

use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use prima::task::BoxFuture;
use prima::teller::{
    Answer, Binding, Envelope, IntakeKey, Job, Opening, Placement, RequestHead, Sealed, SendLimits,
    TellerRefusal, VERSION,
};
use prima::{Class, Generation, HomeId, Reason, Refusal};

use crate::cards::{Allowed, Attachable};
use crate::source::Source;

/// What answers a job: the teller's socket, or a test's script. Either way
/// the job, its body and the answer cross as frames.
pub(crate) trait Courier: Send + Sync {
    /// The job's answer, and the body that follows a head.
    fn job(&self, job: Job, body: Vec<u8>) -> BoxFuture<'_, Result<Reply, Refusal>>;
}

pub(crate) struct Reply {
    pub(crate) answer: Answer,
    pub(crate) body: Source<Result<Vec<u8>, Refusal>>,
}

/// The teller at the other end of its socket.
struct Socket {
    path: PathBuf,
}

impl Courier for Socket {
    fn job(&self, job: Job, body: Vec<u8>) -> BoxFuture<'_, Result<Reply, Refusal>> {
        let _ = &self.path;
        todo!()
    }
}

#[derive(Clone)]
pub struct Custody {
    pub(crate) courier: Arc<dyn Courier>,
}

/// What the teller said when it was greeted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Floor {
    /// The highest generation it had served, or none yet.
    pub floor: Option<Generation>,
    pub intake: IntakeKey,
}

/// One request to send with a credential placed in it.
#[derive(Clone, PartialEq, Eq)]
pub struct Attach {
    pub head: RequestHead,
    /// The address the caller pinned for the URL's host.
    pub address: SocketAddr,
    pub placement: Placement,
    pub limits: SendLimits,
    pub body: Vec<u8>,
}

/// What is sent, and never what it says.
impl std::fmt::Debug for Attach {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{:?} and a body of {} bytes", self.head, self.body.len())
    }
}

/// The response, with the credential masked wherever it was.
pub struct Attached {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: Source<Result<Vec<u8>, Refusal>>,
}

impl Custody {
    /// The client of the teller that listens at `socket`.
    pub fn new(socket: &Path) -> Self {
        Self {
            courier: Arc::new(Socket {
                path: socket.to_owned(),
            }),
        }
    }

    /// Greets the teller. With an `opening` it raises the floor, and serves
    /// nothing older again; without one it only answers.
    pub async fn hello(&self, home: HomeId, opening: Option<Opening>) -> Result<Floor, Refusal> {
        let job = Job::Hello {
            v: VERSION.to_owned(),
            home,
            opening,
        };
        match self.ask(job, Vec::new()).await?.answer {
            Answer::Hello { v, floor, intake } if v == VERSION => Ok(Floor { floor, intake }),
            _ => Err(NOT_ITS_ANSWER),
        }
    }

    /// Sends one request with the credential `allowed` names.
    pub async fn send(&self, allowed: Allowed, request: Attach) -> Result<Attached, Refusal> {
        let Attachable {
            generation,
            binding,
            envelope,
        } = *allowed.credential.ok_or(NOTHING_TO_ATTACH)?;
        let Attach {
            head,
            address,
            placement,
            limits,
            body,
        } = request;
        let binding = Box::new(binding);
        let job = Job::Send {
            generation,
            binding,
            envelope,
            head,
            address,
            placement,
            limits,
        };
        let Reply { answer, body } = self.ask(job, body).await?;
        match answer {
            Answer::Head { status, headers } => Ok(Attached {
                status,
                headers,
                body,
            }),
            _ => Err(NOT_ITS_ANSWER),
        }
    }

    /// Seals a secret for keeping, under what the call itself said of it.
    pub(crate) async fn seal(
        &self,
        generation: Generation,
        binding: Binding,
        sealed: Sealed,
    ) -> Result<Envelope, Refusal> {
        match self
            .ask(
                Job::Seal {
                    generation,
                    binding,
                    sealed,
                },
                Vec::new(),
            )
            .await?
            .answer
        {
            Answer::Sealed { envelope } => Ok(envelope),
            _ => Err(NOT_ITS_ANSWER),
        }
    }

    async fn ask(&self, job: Job, body: Vec<u8>) -> Result<Reply, Refusal> {
        let reply = self.courier.job(job, body).await?;
        match reply.answer {
            Answer::Refused { why } => Err(refusal(why)),
            _ => Ok(reply),
        }
    }
}

pub(crate) const NOT_ITS_ANSWER: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("teller_answer_unknown"),
    "Credentials cannot be used just now.",
);
const NOTHING_TO_ATTACH: Refusal = Refusal::new(
    Class::Internal,
    Reason::new("no_credential_allowed"),
    "This request was not allowed a credential.",
);

/// What the teller's refusal is to the call that met it.
fn refusal(why: TellerRefusal) -> Refusal {
    use TellerRefusal as Why;
    let (class, reason, message) = match why {
        Why::BindingMismatch => (
            Class::InvalidArgument,
            "binding_mismatch",
            "The secret was sealed for something else. Enter it again.",
        ),
        Why::DestinationMismatch => (
            Class::Forbidden,
            "destination_mismatch",
            "The request goes outside the destination its credential is bound to.",
        ),
        Why::AddressRefused => (
            Class::Forbidden,
            "address_refused",
            "That address is not one CYFR sends to.",
        ),
        Why::HeaderRefused => (
            Class::InvalidArgument,
            "header_refused",
            "The request sets a header it may not set.",
        ),
        Why::KindRefused => (
            Class::Forbidden,
            "kind_refused",
            "This kind of credential is not used that way.",
        ),
        Why::TooLarge => (
            Class::InvalidArgument,
            "too_large",
            "The request or its answer is too large.",
        ),
        Why::Timeout => (
            Class::Timeout,
            "send_timeout",
            "The other side took too long.",
        ),
        Why::TlsFailed | Why::ConnectFailed => (
            Class::Unavailable,
            "connect_failed",
            "The other side could not be reached.",
        ),
        Why::Unmaskable => (
            Class::Internal,
            "unmaskable",
            "The answer came back in a form a credential could hide in.",
        ),
        Why::StaleGeneration => (
            Class::NotOwner,
            "stale_generation",
            "This home was opened again. Try once more.",
        ),
        Why::Malformed | Why::UnknownVersion | Why::OtherHome | Why::Internal => (
            Class::Internal,
            "teller_refused",
            "Credentials cannot be used just now.",
        ),
    };
    Refusal::new(class, Reason::new(reason), message)
}
