// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What carries the native client's traffic: each home's `/sync` socket and
//! HTTP door, the proofs of the device's key there, and the account
//! service's logs. The rules of all of it are `prism-host`'s: this does
//! what it is told, and tells the `Program` what came.
#![forbid(unsafe_code)]

use std::sync::Arc;

use prism_host::oauth::Redeem;
use prism_host::prima::identity::Identifier;
use prism_host::prima::identity::grammar::Home;
use prism_host::signin::Directory;
use prism_host::transport::{Errand, Post, Program, Socket, Transport};

pub struct Network {
    program: Arc<dyn Program>,
}

impl Network {
    pub fn new(program: Arc<dyn Program>) -> Self {
        Self { program }
    }

    /// Reads an account's log. `Homes::account_read` is told what came.
    pub fn read(&self, _account: &Identifier) {
        self.program.tell(Box::new(|homes, now| {
            homes.account_read(&Directory::Unreachable, now)
        }));
    }

    /// Posts a provider's code to its home, under its session.
    pub fn redeem(&self, _code: Redeem) {}
}

/// It has no way to any home: one that is dialed falls silent, and is lost.
impl Transport for Network {
    fn look(&self, _: &Home) {}
    fn dial(&self, _: &Home, _: Socket) {}
    fn send(&self, _: &Home, _: Socket, _: &str) {}
    fn close(&self, _: &Home, _: Socket) {}
    fn redeem(&self, _: &Home, _: u64, _: &str) {}
    fn post(&self, _: &Home, _: &Post) {}
    fn abort(&self, _: &Home, _: Errand) {}
    fn leave(&self, _: &Home) {}
}
