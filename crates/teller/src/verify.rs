// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `verify`: whether whoever signed a body has the secret it is signed
//! with. The body goes by and is not kept.

use std::time::Duration;

use hmac::{Hmac, KeyInit as _, Mac as _};
use prima::teller::{Control, CredentialKind, Flow, Frame, Held, MacScheme, Owed, TellerRefusal};
use prima::{Generation, b64};
use sha2::Sha256;
use tokio::time::timeout;

use crate::log::Entry;
use crate::teller::{Ended, Teller};
use crate::wire::{Home, Turn};

/// How long the home may take to send all of what was signed.
const WITHIN: Duration = Duration::from_secs(30);

/// A signature to check, as its job says it.
pub(crate) struct Verify {
    pub(crate) generation: Generation,
    pub(crate) held: Held,
    pub(crate) scheme: MacScheme,
    pub(crate) signature: String,
}

impl Teller {
    pub(crate) async fn verify(
        &self,
        home: &mut Home,
        job: &Verify,
        entry: &mut Entry,
    ) -> Result<bool, Ended> {
        let binding = &job.held.binding;
        self.admits(binding.home, job.generation)?;
        if binding.kind != CredentialKind::Signing {
            return Err(TellerRefusal::KindRefused.into());
        }
        let secret = self.opened(job.generation, &job.held)?;
        let key = secret.attached(None).ok_or(TellerRefusal::KindRefused)?;
        let mut mac = match job.scheme {
            MacScheme::HmacSha256 => Hmac::<Sha256>::new_from_slice(key.as_bytes())
                .expect("HMAC takes a key of any length"),
        };
        let mut owed = Owed::default();
        let signed = async {
            loop {
                match home.turn().await? {
                    Turn::Took(Frame::Data(bytes)) => {
                        entry.request_bytes += bytes.len() as u64;
                        mac.update(&bytes);
                        if let Some(ack) = owed.take(bytes.len()) {
                            home.say(ack)?;
                        }
                    }
                    Turn::Took(Frame::Control(control)) => {
                        if *control == Control::Flow(Flow::End) {
                            return Ok::<(), Ended>(());
                        }
                    }
                    Turn::Written => {}
                }
            }
        };
        timeout(WITHIN, signed)
            .await
            .unwrap_or(Err(TellerRefusal::Timeout.into()))?;
        // One of another length is another one: it is compared to its end.
        let given = b64::decode_url(&job.signature);
        Ok(given.is_some_and(|given| mac.verify_slice(&given).is_ok()))
    }
}
