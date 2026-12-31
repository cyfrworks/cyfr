// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Everybody a disclosed value passes, beside the home that carries it: the
//! Locus that says whose a key is, whoever reads by it, and the teller, as far
//! as it seals; and a browser, which seals to the teller what its person types.
//! They are for tests, and no release has them.
//!
//! ```
//! use sanctum::testing::recipient::{Locus, Reads, seal};
//! # use prima::teller::{Recipient, SessionOwner};
//! # let home = prima::HomeId::mint([1; 10]);
//! let reads = Reads::new();
//! let to = Locus::new(1).vouches_for(Recipient::Session {
//!     key: reads.key(),
//!     service: Locus::NAME.to_owned(),
//! #   owner: SessionOwner {
//! #       athanor: prima::AthanorId::mint(1, [1; 10]),
//! #       server: "mcp_1".to_owned(),
//! #       generation: 1,
//! #       epoch: 1,
//! #       boot: "bb_1".to_owned(),
//! #   },
//! #   programs: Default::default(),
//!     // Its owner, and its programs.
//! });
//! let sealed = seal(home, &to, b"{}");
//! assert_eq!(reads.opens(home, &to, &sealed).as_deref(), Some(&b"{}"[..]));
//! ```

use ed25519_dalek::{Signer as _, SigningKey};
use hpke::aead::AesGcm256;
use hpke::kdf::HkdfSha256;
use hpke::kem::DhP256HkdfSha256;
use hpke::rand_core::UnwrapErr;
use hpke::{
    Deserializable as _, Kem, OpModeR, OpModeS, Serializable as _, single_shot_open,
    single_shot_seal_with_rng,
};

use prima::locus::recipient::{Disclosed, Vouched};
use prima::teller::{Binding, IntakeKey, Recipient, Sealed};
use prima::{HomeId, b64};

/// What a value is sealed as to a runner, and to the backends service.
pub const RUNNER: &str = "cyfr-teller/v1/runner";
pub const SESSION: &str = "cyfr-teller/v1/session";

const fn label(to: &Recipient) -> &'static str {
    match to {
        Recipient::Runner { .. } => RUNNER,
        Recipient::Session { .. } => SESSION,
    }
}

/// A Locus, by the key it signs with.
pub struct Locus(SigningKey);

impl Locus {
    /// What each is called.
    pub const NAME: &str = "loc_test";

    /// The one that has the key `seed` makes.
    pub fn new(seed: u8) -> Self {
        Self(SigningKey::from_bytes(&[seed; 32]))
    }

    /// The file it says who it is in.
    pub fn public(&self) -> String {
        let (name, key) = (Self::NAME, self.0.verifying_key());
        let key = b64::encode_url(key.as_bytes());
        format!(r#"{{"loci":{{"{name}":{{"tls_key":"{key}"}}}},"v":1}}"#)
    }

    pub fn signs(&self, statement: &str) -> String {
        b64::encode_url(&self.0.sign(statement.as_bytes()).to_bytes())
    }

    /// `to`, with its word for the key that has.
    pub fn vouches_for(&self, mut to: Recipient) -> Recipient {
        let signature = self.signs(&to.statement().expect("its facts have lines"));
        match &mut to {
            Recipient::Runner { key, .. } | Recipient::Session { key, .. } => {
                key.signature = signature;
            }
        }
        to
    }
}

/// Whoever reads what is disclosed, by a key pair of its own.
pub struct Reads {
    private: <DhP256HkdfSha256 as Kem>::PrivateKey,
    pub public_key: String,
}

impl Default for Reads {
    fn default() -> Self {
        Self::new()
    }
}

impl Reads {
    pub fn new() -> Self {
        let mut draws = UnwrapErr(getrandom::SysRng);
        Self::of(DhP256HkdfSha256::gen_keypair_with_rng(&mut draws).0)
    }

    /// The one that has the private key `bytes` are, as a vector says it.
    pub fn with(bytes: &[u8]) -> Self {
        let private = <DhP256HkdfSha256 as Kem>::PrivateKey::from_bytes(bytes);
        Self::of(private.expect("a private key"))
    }

    fn of(private: <DhP256HkdfSha256 as Kem>::PrivateKey) -> Self {
        let public = DhP256HkdfSha256::sk_to_pk(&private);
        let public_key = b64::encode_url(&public.to_bytes());
        Self {
            private,
            public_key,
        }
    }

    /// Its key, for which nobody has vouched.
    pub fn key(&self) -> Vouched {
        Vouched {
            public_key: self.public_key.clone(),
            signature: String::new(),
        }
    }

    /// What `disclosed` holds, if it was sealed to it as `label` and is bound
    /// to `context`.
    pub fn open(&self, label: &str, context: &str, disclosed: &Disclosed) -> Option<Vec<u8>> {
        let enc = b64::decode_url(&disclosed.enc)?;
        let enc = <DhP256HkdfSha256 as Kem>::EncappedKey::from_bytes(&enc).ok()?;
        single_shot_open::<AesGcm256, HkdfSha256, DhP256HkdfSha256>(
            &OpModeR::Base,
            &self.private,
            &enc,
            label.as_bytes(),
            &b64::decode_url(&disclosed.ciphertext)?,
            context.as_bytes(),
        )
        .ok()
    }

    /// What `home` had sealed to it as `to`.
    pub fn opens(&self, home: HomeId, to: &Recipient, disclosed: &Disclosed) -> Option<Vec<u8>> {
        self.open(label(to), &to.context(home).ok()?, disclosed)
    }
}

/// `plain`, as the teller of `home` seals it to `to`. It asks nobody whose the
/// key is.
pub fn seal(home: HomeId, to: &Recipient, plain: &[u8]) -> Disclosed {
    let context = to.context(home).expect("its facts have lines");
    let (enc, ciphertext) = sealed(&to.key().public_key, label(to), &context, plain);
    Disclosed { enc, ciphertext }
}

/// `document` as the kernel's form seals it to a teller's intake key
/// (`teller_intake.json`), to be kept as `binding` says.
pub fn seal_as_a_browser(key: &IntakeKey, binding: &Binding, document: &str) -> Sealed {
    let label = format!("cyfr-teller/v1/intake{}", key.kid);
    let context = binding.canonical().expect("it is written");
    let (enc, ciphertext) = sealed(&key.public_key, &label, &context, document.as_bytes());
    Sealed {
        kid: key.kid.clone(),
        enc,
        ciphertext,
    }
}

/// `plain` sealed to `public` as `label`, bound to `context`: what opens it, and
/// it.
fn sealed(public: &str, label: &str, context: &str, plain: &[u8]) -> (String, String) {
    let public = b64::decode_url(public).expect("base64url");
    let (enc, ciphertext) = single_shot_seal_with_rng::<AesGcm256, HkdfSha256, DhP256HkdfSha256>(
        &OpModeS::Base,
        &<DhP256HkdfSha256 as Kem>::PublicKey::from_bytes(&public).expect("a public key"),
        label.as_bytes(),
        plain,
        context.as_bytes(),
        &mut UnwrapErr(getrandom::SysRng),
    )
    .expect("it is sealed");
    (
        b64::encode_url(&enc.to_bytes()),
        b64::encode_url(&ciphertext),
    )
}
