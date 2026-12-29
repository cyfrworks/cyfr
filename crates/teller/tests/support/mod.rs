// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the crate's own tests and those of a whole teller both stand on.
#![allow(dead_code, reason = "each kind of test uses a part of it")]

use std::fs::Permissions;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};

use ed25519_dalek::{Signer as _, SigningKey};
use hpke::aead::AesGcm256;
use hpke::kdf::HkdfSha256;
use hpke::kem::DhP256HkdfSha256;
use hpke::rand_core::{TryCryptoRng, TryRng};
use hpke::{
    Deserializable as _, Kem, OpModeR, OpModeS, Serializable as _, single_shot_open,
    single_shot_seal_with_rng,
};
use prima::dest::{Destination, HostPattern, Method, PathPrefix, Scheme};
use prima::locus::recipient::{Disclosed, Vouched};
use prima::teller::{
    Binding, CredentialKind, Envelope, IntakeKey, Job, OauthBinding, Placement, Recipient,
    RequestHead, Sealed, SendLimits, Template,
};
use prima::{AthanorId, EntryId, Generation, HomeId, b64};
use rcgen::{BasicConstraints, CertificateParams, CertifiedIssuer, IsCa, KeyPair};

/// A private folder of the test's own, removed with it.
pub struct Scratch(PathBuf);

impl Scratch {
    pub fn new() -> Self {
        static MADE: AtomicUsize = AtomicUsize::new(0);
        let name = format!(
            "cyfr-teller-{}-{}",
            std::process::id(),
            MADE.fetch_add(1, Ordering::Relaxed)
        );
        let path = std::env::temp_dir().join(name);
        std::fs::create_dir(&path).unwrap();
        std::fs::set_permissions(&path, Permissions::from_mode(0o700)).unwrap();
        Self(path)
    }

    pub fn path(&self) -> &Path {
        &self.0
    }

    /// Puts the keyring of the vectors in it.
    pub fn hold_the_vectors_keyring(&self) {
        let vectors = prima::testkit::own_vectors("teller_intake");
        let text = vectors.section("keyring").to_string();
        std::fs::write(self.0.join("keyring.json"), text).unwrap();
    }
}

/// The user the tests run as.
pub fn own_user() -> u32 {
    rustix::process::getuid().as_raw()
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

pub fn home() -> HomeId {
    HomeId::parse("abcdefghijklmnop").unwrap()
}

pub fn opening(generation: u64) -> Generation {
    Generation::new(generation).unwrap()
}

pub fn binding() -> Binding {
    Binding {
        home: home(),
        athanor: AthanorId::parse("ath_01a09fee-045b-770b-b745-a62792bb8798").unwrap(),
        entry: EntryId::parse("ent_01a09fee-045b-770b-b745-a62792bb8799").unwrap(),
        revision: 1,
        kind: CredentialKind::ApiKey,
        destination: Destination {
            hosts: vec![HostPattern::parse("api.openai.com").unwrap()],
            scheme: Scheme::Https,
            port: 443,
            methods: vec![Method::Post],
            paths: vec![PathPrefix::parse("/v1").unwrap()],
        },
        disclosable: false,
        oauth: None,
    }
}

/// A chat platform's bot.
pub fn bot() -> Binding {
    let mut bot = binding();
    bot.kind = CredentialKind::Chat;
    bot.destination.hosts = vec![HostPattern::parse("api.telegram.org").unwrap()];
    bot.destination.paths = vec![];
    bot
}

/// A binding of another kind than an API key's, to `host`.
pub fn binding_of(kind: CredentialKind, host: &str, disclosable: bool) -> Binding {
    let is_of_an_account = matches!(kind, CredentialKind::Oauth | CredentialKind::OauthClient);
    let mut binding = binding();
    binding.kind = kind;
    binding.disclosable = disclosable;
    binding.destination.hosts = vec![HostPattern::parse(host).unwrap()];
    binding.destination.paths = vec![];
    binding.oauth = is_of_an_account.then(|| OauthBinding {
        token_endpoint: "https://oauth2.example.com/token".to_owned(),
        client_id: "client-1".to_owned(),
    });
    binding
}

pub fn header() -> Placement {
    Placement::Header {
        name: "authorization".to_owned(),
        template: Template::parse("Bearer {}").unwrap(),
    }
}

pub fn path() -> Placement {
    Placement::Path {
        template: Template::parse("/bot{}/sendMessage").unwrap(),
    }
}

/// One without a body.
pub fn send_job(url: &str, headers: &[(&str, &str)]) -> Job {
    Job::Send {
        generation: opening(1),
        binding: Box::new(binding()),
        envelope: Envelope(String::new()),
        head: RequestHead {
            method: Method::Post,
            url: url.to_owned(),
            headers: headers
                .iter()
                .map(|(name, value)| ((*name).to_owned(), (*value).to_owned()))
                .collect(),
        },
        address: "104.18.6.192:443".parse().unwrap(),
        placement: header(),
        field: None,
        limits: SendLimits {
            request_bytes: 0,
            response_bytes: 8 * 1024 * 1024,
            timeout_ms: 20_000,
        },
    }
}

/// The system's random bytes, as `hpke` asks for them.
pub struct Draws;

impl TryRng for Draws {
    type Error = std::convert::Infallible;

    fn try_next_u32(&mut self) -> Result<u32, Self::Error> {
        let mut bytes = [0; 4];
        self.try_fill_bytes(&mut bytes)?;
        Ok(u32::from_le_bytes(bytes))
    }

    fn try_next_u64(&mut self) -> Result<u64, Self::Error> {
        let mut bytes = [0; 8];
        self.try_fill_bytes(&mut bytes)?;
        Ok(u64::from_le_bytes(bytes))
    }

    fn try_fill_bytes(&mut self, bytes: &mut [u8]) -> Result<(), Self::Error> {
        getrandom::fill(bytes).unwrap();
        Ok(())
    }
}

impl TryCryptoRng for Draws {}

/// `document` as the kernel's form seals it.
pub fn seal_as_a_browser(key: &IntakeKey, binding: &Binding, document: &[u8]) -> Sealed {
    let public = b64::decode_url(&key.public_key).unwrap();
    let (enc, ciphertext) = single_shot_seal_with_rng::<AesGcm256, HkdfSha256, DhP256HkdfSha256>(
        &OpModeS::Base,
        &<DhP256HkdfSha256 as Kem>::PublicKey::from_bytes(&public).unwrap(),
        format!("cyfr-teller/v1/intake{}", key.kid).as_bytes(),
        document,
        binding.canonical().unwrap().as_bytes(),
        &mut Draws,
    )
    .unwrap();
    Sealed {
        kid: key.kid.clone(),
        enc: b64::encode_url(&enc.to_bytes()),
        ciphertext: b64::encode_url(&ciphertext),
    }
}

/// A Locus of the test's own, by the key it signs with.
pub struct Locus(SigningKey);

impl Locus {
    /// What each is called.
    pub const NAME: &str = "loc_test";

    /// One with a key of its own, and always the same for the same `seed`.
    pub fn new(seed: u8) -> Self {
        Self(SigningKey::from_bytes(&[seed; 32]))
    }

    /// The file that says who it is.
    pub fn public(&self) -> String {
        let (name, key) = (Self::NAME, self.0.verifying_key());
        let key = b64::encode_url(key.as_bytes());
        format!(r#"{{"loci":{{"{name}":{{"tls_key":"{key}"}}}},"v":1}}"#)
    }

    /// `to`, with this Locus's word for the key it has.
    pub fn vouches_for(&self, mut to: Recipient) -> Recipient {
        let signed = self.0.sign(to.statement().unwrap().as_bytes());
        match &mut to {
            Recipient::Runner { key, .. } | Recipient::Session { key, .. } => {
                key.signature = b64::encode_url(&signed.to_bytes());
            }
        }
        to
    }
}

/// Who reads what is disclosed, by the key pair it drew.
pub struct Reads {
    private: <DhP256HkdfSha256 as Kem>::PrivateKey,
    public: Vec<u8>,
}

impl Reads {
    pub fn new() -> Self {
        let (private, public) = DhP256HkdfSha256::gen_keypair_with_rng(&mut Draws);
        let public = public.to_bytes().to_vec();
        Self { private, public }
    }

    /// Its key, for which nobody has vouched.
    pub fn key(&self) -> Vouched {
        Vouched {
            public_key: b64::encode_url(&self.public),
            signature: String::new(),
        }
    }

    /// What `disclosed` holds, if it was sealed to it for `label` and as what
    /// `context` says.
    pub fn open(&self, label: &str, context: &str, disclosed: &Disclosed) -> Option<Vec<u8>> {
        let bytes = |text: &str| b64::decode_url(text).unwrap();
        let enc = <DhP256HkdfSha256 as Kem>::EncappedKey::from_bytes(&bytes(&disclosed.enc));
        single_shot_open::<AesGcm256, HkdfSha256, DhP256HkdfSha256>(
            &OpModeR::Base,
            &self.private,
            &enc.unwrap(),
            label.as_bytes(),
            &bytes(&disclosed.ciphertext),
            context.as_bytes(),
        )
        .ok()
    }
}

/// A certificate authority of the test's own.
pub struct Authority(CertifiedIssuer<'static, KeyPair>);

impl Authority {
    pub fn new() -> Self {
        let mut params = CertificateParams::new(vec![]).unwrap();
        params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        let key = KeyPair::generate().unwrap();
        Self(CertifiedIssuer::self_signed(params, key).unwrap())
    }

    pub fn pem(&self) -> String {
        self.0.pem()
    }

    /// What a server that is each host `name` spells presents.
    pub fn server(&self, name: &str) -> rustls::ServerConfig {
        let key = KeyPair::generate().unwrap();
        let hosts: Vec<_> = name.split(' ').map(str::to_owned).collect();
        let params = CertificateParams::new(hosts).unwrap();
        let certificate = params.signed_by(&key, &self.0).unwrap();
        let provider = std::sync::Arc::new(rustls::crypto::aws_lc_rs::default_provider());
        rustls::ServerConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(
                vec![certificate.der().clone()],
                key.serialize_der().try_into().unwrap(),
            )
            .unwrap()
    }
}
