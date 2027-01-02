// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The system's own window for a passkey, one that there is or a new one, where it
//! gives this app those of the account pages' site: then no browser is opened for it.
//!
//! What is asked is always drawn up here, by whoever asks, and never brought in
//! from elsewhere: a passkey signs whatever it is given, and its person reads
//! the site's name over it and no more.

use prima::digest::Digest;
use prima::identity::Identifier;
use prima::identity::sign_in::PasskeyAnswer;
use prima::identity::web_authn::Assertion;
use prima::task::BoxFuture;

/// How much of its page the host keeps free above the system's window, which
/// names the site and no more: what a person is asked for stands there.
pub const ROOM_PX: u32 = 200;

/// One signature of a passkey's.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ask {
    /// The host of the account pages, whose passkeys are asked.
    pub site: String,
    pub challenge: Digest,
    /// The name of the one that is asked, or none where its person picks.
    pub by: Option<Vec<u8>>,
    /// Whether one may sign that is on a phone or a tablet, by a code which the
    /// system shows for it. Else the system has one at hand, or none.
    pub elsewhere: bool,
}

/// What a passkey signed. Nothing of it is held to anything yet.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Given {
    pub credential_id: Vec<u8>,
    /// What the passkey keeps of whose it is.
    pub user_id: Vec<u8>,
    pub assertion: Assertion,
}

impl Given {
    /// The answer to whoever drew `challenge`. None of a passkey that names no
    /// account of CYFR's.
    pub fn answers(self, challenge: [u8; 32]) -> Option<PasskeyAnswer> {
        Some(PasskeyAnswer {
            challenge,
            identifier: Identifier::from_user_id(&prima::b64::encode_url(&self.user_id))?,
            credential_id: self.credential_id,
            assertion: self.assertion,
        })
    }
}

/// A new passkey for an account.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Make {
    /// The host of the account pages, whose passkey it is to be.
    pub site: String,
    pub challenge: [u8; 32],
    /// What the passkey keeps of whose it is.
    pub user_id: [u8; 32],
    /// What its person finds it by among theirs.
    pub name: String,
}

/// The passkey that was made, as the system gave it. Nothing of it is held to
/// anything yet.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Made {
    pub credential_id: Vec<u8>,
    pub attestation: Vec<u8>,
    pub client_data: Vec<u8>,
}

/// Why none signed, or none was made.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Ungiven {
    /// Its person closed the window.
    Closed,
    /// The system says that it has none to give, or none to make one with.
    Nothing,
    /// It went wrong, as where the system can't yet tell whether the site names this
    /// app. Whether one is there nobody knows, and the next try may find it.
    Failed,
}

/// The system, where it has such a window for this app.
pub trait Passkeys: Send + Sync {
    /// Asks the person for it. Dropped before that is answered, the window is
    /// taken away.
    fn ask<'a>(&'a self, ask: &'a Ask) -> BoxFuture<'a, Result<Given, Ungiven>>;

    /// Has the person make one, in the same way.
    fn make<'a>(&'a self, make: &'a Make) -> BoxFuture<'a, Result<Made, Ungiven>>;
}
