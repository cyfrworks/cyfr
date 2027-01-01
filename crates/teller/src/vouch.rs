// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `vouch`: the key the home is known by for life, and all it ever signs:
//! which key answers for the home for now (`prima::device::whose`). Neither
//! the home nor anybody else is given it, and no other job uses it.

use aws_lc_rs::signature::{Ed25519KeyPair, KeyPair as _};
use prima::device::Signer;
use prima::device::whose::{HomeKey, MOST_MS, Statement};
use prima::teller::{Answer, TellerRefusal};
use prima::{Generation, HomeId, b64, mac};

use crate::keyring;
use crate::log;
use crate::teller::Teller;

/// How long the key that was named answers for the home. The home asks again
/// hours before that is over.
const LASTS_MS: u64 = 6 * 60 * 60 * 1_000;
const _: () = assert!(LASTS_MS <= MOST_MS);

/// The home's lasting key, for as long as one statement takes.
struct Lasting(Ed25519KeyPair);

impl Lasting {
    fn of(seed: &mac::Key) -> Option<Self> {
        let pair = Ed25519KeyPair::from_seed_unchecked(seed.expose_secret());
        pair.ok().map(Self)
    }

    fn public(&self) -> Option<HomeKey> {
        let public = self.0.public_key().as_ref().try_into();
        public.ok().map(HomeKey::of)
    }
}

impl Signer for Lasting {
    fn sign(&self, message: &[u8]) -> [u8; 64] {
        let signature = self.0.sign(message);
        signature
            .as_ref()
            .try_into()
            .expect("an Ed25519 signature has 64 bytes")
    }
}

impl Teller {
    /// Says, by the home's lasting key, that `key` answers for it for now. An
    /// opening has one key that does, and whoever asks for another is refused:
    /// it is of no use to take the home's place for a while and name one's own.
    pub(crate) fn vouch(
        &self,
        home: HomeId,
        generation: Generation,
        key: &str,
    ) -> Result<Answer, TellerRefusal> {
        let named = b64::decode_url(key).and_then(|key| key.try_into().ok());
        let named = named.ok_or(TellerRefusal::Malformed)?;
        self.with_keys(|folder, warm| {
            warm.floor.vouch(folder, home, generation, key)?;
            let lasting = warm.keyring.home_key(folder).map_err(|why| {
                log::trouble(keyring::FILE, &why);
                TellerRefusal::Internal
            })?;
            let lasting = Lasting::of(lasting).ok_or(TellerRefusal::Internal)?;
            let home_key = lasting.public().ok_or(TellerRefusal::Internal)?;
            let until = keyring::now() * 1_000 + LASTS_MS;
            let statement = Statement::make(named, until, &lasting);
            // Whoever keeps a copy of the folder is told of a key it lacks.
            self.served.send_replace(Some(generation));
            Ok(Answer::Vouched {
                home_key: home_key.to_string(),
                until,
                sig: b64::encode_url(statement.sig()),
            })
        })
    }
}
