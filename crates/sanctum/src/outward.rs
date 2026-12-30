// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What leaves the home without a credential. Whatever carries one goes by
//! the teller (`Custody::send`).

use std::net::SocketAddr;

use prima::Refusal;
use prima::task::BoxFuture;
use prima::teller::{RequestHead, SendLimits};

use crate::custody::Attached;

/// One request that carries no credential, as the domain that makes it decided
/// that it goes.
#[derive(Clone, PartialEq, Eq)]
pub struct Unattached {
    /// Its URL is an http or https one, whose host is the name the other end
    /// is to be known by.
    pub head: RequestHead,
    /// The one address it goes to, of those its host is at.
    pub address: SocketAddr,
    pub limits: SendLimits,
    pub body: Vec<u8>,
}

/// What is sent, and never what it says.
impl std::fmt::Debug for Unattached {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{:?} and a body of {} bytes", self.head, self.body.len())
    }
}

/// What sends a request out of the home that carries no credential. No domain
/// speaks TLS to anybody, and `cyfrd` implements it.
pub trait OutwardHttp: Send + Sync {
    /// Sends `request` once, to its address if the home's one rule lets its
    /// host be there and nowhere else, and answers what came back as it came:
    /// a redirect is an answer like any other. A refusal of class `uncertain`
    /// says that it may have left, and any other that it did not.
    fn send(&self, request: Unattached) -> BoxFuture<'_, Result<Attached, Refusal>>;
}
