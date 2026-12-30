// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A typed secret, sealed here to the home's teller, so that neither the
//! application nor `cyfrd` ever holds it.
//!
//! It is HPKE's base mode (RFC 9180) under the suite `teller_intake.json`
//! pins. What is sealed opens under one `Binding` alone, and the arguments
//! of `vault.put` spell that very binding: each fact both hold is written
//! once here and used in both.

use std::collections::BTreeMap;

use hpke::aead::AesGcm256;
use hpke::kdf::HkdfSha256;
use hpke::kem::DhP256HkdfSha256;
use hpke::rand_core::{TryCryptoRng, TryRng};
use hpke::{Deserializable as _, Kem, OpModeS, Serializable as _, single_shot_seal_with_rng};
use prima::dest::Destination;
use prima::json::Value;
use prima::op::IdempotencyKey;
use prima::placement::Placement;
use prima::teller::{Binding, CredentialKind, OauthBinding, Sealed};
use prima::{AthanorId, EntryId, GateRejection, HomeId, Secret, b64};
use serde::Serialize;
use zeroize::Zeroizing;

use crate::outside::Draw;
use crate::wire::{Fields, Raw, Unfit, written};

/// What the intake key's name follows in HPKE's `info`.
const INFO: &str = "cyfr-teller/v1/intake";

/// The reason a home gives for a secret that does not open: it was sealed to
/// another key, or for other facts.
const NOT_OPENED: &str = "binding_mismatch";

/// The answer of `vault.intake`: the key a secret is sealed to, and whose
/// vault it goes in.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Intake {
    pub home: HomeId,
    pub athanor: AthanorId,
    pub kid: String,
    /// The uncompressed P-256 point.
    public_key: [u8; 65],
}

impl Intake {
    /// The intake `answer` holds, as `vault.intake` answers it.
    pub fn read(answer: &Value) -> Result<Self, Unfit> {
        let answer = Fields::of(answer, "answer")?.only("answer", &["intake"], &[])?;
        let fields = Fields::of(answer.need("intake", Some)?, "intake")?;
        fields.only("intake", &["home", "athanor", "kid", "public_key"], &[])?;
        Ok(Self {
            home: fields.need("home", |it| HomeId::parse(it.as_text()?).ok())?,
            athanor: fields.need("athanor", |it| AthanorId::parse(it.as_text()?).ok())?,
            kid: fields.need("kid", |it| crate::wire::text(it, 64).map(str::to_owned))?,
            public_key: fields.need("public_key", |it| {
                b64::decode_url(it.as_text()?)?.try_into().ok()
            })?,
        })
    }
}

/// What a client at a provider is, beside its secret.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Client {
    pub id: String,
    pub sign_in_url: String,
    pub exchange_url: String,
}

/// The secret itself, by the kind it is of. An account its person signed in
/// to (`oauth`) is none: the teller seals what it redeemed.
pub enum Typed {
    ApiKey(Secret<String>),
    Chat(Secret<String>),
    Signing(Secret<String>),
    Registry(Secret<String>),
    /// Each field of the page, by its key.
    Bundle(BTreeMap<String, Secret<String>>),
    OauthClient {
        client: Client,
        client_secret: Secret<String>,
    },
}

impl Typed {
    pub const fn kind(&self) -> CredentialKind {
        match self {
            Self::ApiKey(_) => CredentialKind::ApiKey,
            Self::Chat(_) => CredentialKind::Chat,
            Self::Signing(_) => CredentialKind::Signing,
            Self::Registry(_) => CredentialKind::Registry,
            Self::Bundle(_) => CredentialKind::Bundle,
            Self::OauthClient { .. } => CredentialKind::OauthClient,
        }
    }

    /// The canonical JSON of the kind's own document. It is written at once
    /// into one buffer that is zeroed when it is dropped: the members go in
    /// the order of their names, which a `BTreeMap` of ASCII keys has.
    fn document(&self) -> Zeroizing<String> {
        let one = |name: &str, secret: &Secret<String>| {
            document(&[(name, secret.expose_secret().as_str())])
        };
        match self {
            Self::ApiKey(value)
            | Self::Chat(value)
            | Self::Signing(value)
            | Self::Registry(value) => one("value", value),
            Self::Bundle(fields) => {
                let members: Vec<(&str, &str)> = fields
                    .iter()
                    .map(|(name, value)| (name.as_str(), value.expose_secret().as_str()))
                    .collect();
                document(&members)
            }
            Self::OauthClient { client_secret, .. } => one("client_secret", client_secret),
        }
    }

    fn client(&self) -> Option<&Client> {
        match self {
            Self::OauthClient { client, .. } => Some(client),
            Self::ApiKey(_)
            | Self::Chat(_)
            | Self::Signing(_)
            | Self::Registry(_)
            | Self::Bundle(_) => None,
        }
    }
}

/// An object of texts in RFC 8785's form, of members in their order.
fn document(members: &[(&str, &str)]) -> Zeroizing<String> {
    // A character takes six bytes at the most, so the buffer never moves and
    // leaves nothing behind.
    let most: usize = members
        .iter()
        .map(|(name, value)| 6 * (name.len() + value.len()) + 6)
        .sum();
    let mut out = Zeroizing::new(String::with_capacity(most + 2));
    out.push('{');
    for (at, (name, value)) in members.iter().enumerate() {
        if at > 0 {
            out.push(',');
        }
        push_text(name, &mut out);
        out.push(':');
        push_text(value, &mut out);
    }
    out.push('}');
    out
}

/// `text` as RFC 8785 §3.2.2.2 has a string.
fn push_text(text: &str, out: &mut String) {
    use std::fmt::Write as _;
    out.push('"');
    for c in text.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\u{8}' => out.push_str("\\b"),
            '\t' => out.push_str("\\t"),
            '\n' => out.push_str("\\n"),
            '\u{c}' => out.push_str("\\f"),
            '\r' => out.push_str("\\r"),
            c if c < ' ' => {
                // Writing to a text cannot fail.
                let _ = write!(out, "\\u{:04x}", u32::from(c));
            }
            c => out.push(c),
        }
    }
    out.push('"');
}

/// A credential as its person entered it.
pub struct Entered {
    pub entry: EntryId,
    pub revision: u64,
    pub name: String,
    pub provider: Option<String>,
    pub destination: Destination,
    pub placement: Option<Placement>,
    pub disclosable: bool,
    pub typed: Typed,
}

/// Which entry it is and never what is in it.
impl std::fmt::Debug for Entered {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "a {:?} for {}", self.typed.kind(), self.entry)
    }
}

/// A call of `vault.put`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Put {
    pub args: Raw,
    /// Drawn for this message alone: one sealed again is another call.
    pub idem: IdempotencyKey,
}

/// A secret that cannot be sealed: the intake key is no key, or the entry's
/// revision is none a binding holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Unsealable;

impl Entered {
    /// What the message opens under, and nothing else opens it.
    pub fn binding(&self, intake: &Intake) -> Binding {
        Binding {
            home: intake.home,
            athanor: intake.athanor,
            entry: self.entry,
            revision: self.revision,
            kind: self.typed.kind(),
            destination: self.destination.clone(),
            placement: self.placement.clone(),
            disclosable: self.disclosable,
            oauth: self.typed.client().map(|client| OauthBinding {
                token_endpoint: client.exchange_url.clone(),
                client_id: client.id.clone(),
            }),
        }
    }

    /// The call that stores it, sealed to `intake`'s key.
    pub fn seal(&self, intake: &Intake, draw: &dyn Draw) -> Result<Put, Unsealable> {
        #[derive(Serialize)]
        struct Args<'a> {
            entry: EntryId,
            revision: u64,
            name: &'a str,
            kind: CredentialKind,
            #[serde(skip_serializing_if = "Option::is_none")]
            provider: Option<&'a str>,
            #[serde(skip_serializing_if = "Option::is_none")]
            client: Option<&'a Client>,
            destination: &'a Destination,
            #[serde(skip_serializing_if = "Option::is_none")]
            placement: Option<&'a Placement>,
            disclosable: bool,
            sealed: Sealed,
        }
        let binding = self.binding(intake);
        let aad = binding.canonical().map_err(|_| Unsealable)?;
        let sealed = sealed(
            intake,
            aad.as_bytes(),
            self.typed.document().as_bytes(),
            draw,
        )?;
        let args = Args {
            entry: binding.entry,
            revision: binding.revision,
            name: &self.name,
            kind: binding.kind,
            provider: self.provider.as_deref(),
            client: self.typed.client(),
            destination: &binding.destination,
            placement: binding.placement.as_ref(),
            disclosable: binding.disclosable,
            sealed,
        };
        Ok(Put {
            args: Raw::parse(&written(&args)).map_err(|_| Unsealable)?,
            idem: fresh_key(draw),
        })
    }
}

/// A key for one call and no other.
pub(crate) fn fresh_key(draw: &dyn Draw) -> IdempotencyKey {
    IdempotencyKey::parse(&b64::encode_url(&draw.bytes::<16>()))
        .expect("base64url is of the characters a key has")
}

fn sealed(
    intake: &Intake,
    aad: &[u8],
    document: &[u8],
    draw: &dyn Draw,
) -> Result<Sealed, Unsealable> {
    let public = <DhP256HkdfSha256 as Kem>::PublicKey::from_bytes(&intake.public_key)
        .map_err(|_| Unsealable)?;
    let info = [INFO, &intake.kid].concat();
    let (enc, ciphertext) = single_shot_seal_with_rng::<AesGcm256, HkdfSha256, DhP256HkdfSha256>(
        &OpModeS::Base,
        &public,
        info.as_bytes(),
        document,
        aad,
        &mut Drawn(draw),
    )
    .map_err(|_| Unsealable)?;
    Ok(Sealed {
        kid: intake.kid.clone(),
        enc: b64::encode_url(&enc.to_bytes()),
        ciphertext: b64::encode_url(&ciphertext),
    })
}

/// The host's own draw, as `hpke` asks for it.
struct Drawn<'a>(&'a dyn Draw);

impl TryRng for Drawn<'_> {
    type Error = std::convert::Infallible;

    fn try_next_u32(&mut self) -> Result<u32, Self::Error> {
        Ok(u32::from_le_bytes(self.0.bytes()))
    }

    fn try_next_u64(&mut self) -> Result<u64, Self::Error> {
        Ok(u64::from_le_bytes(self.0.bytes()))
    }

    fn try_fill_bytes(&mut self, bytes: &mut [u8]) -> Result<(), Self::Error> {
        self.0.fill(bytes);
        Ok(())
    }
}

impl TryCryptoRng for Drawn<'_> {}

/// An entry of a secret, from the page's submission until it is stored or
/// the page closes. The plaintext is gone when this is dropped.
#[derive(Debug)]
pub struct Entering {
    entered: Entered,
    /// The key it was sealed to last.
    sealed_to: Option<String>,
    resealed: bool,
}

impl Entering {
    pub fn new(entered: Entered) -> Self {
        Self {
            entered,
            sealed_to: None,
            resealed: false,
        }
    }

    /// The call to make, now that `intake` was answered. The first seals it.
    /// After a refusal that `asks_again` said yes to, a teller that has
    /// another key now has it sealed again, once; one with the same key
    /// refused it for something else, and there is no call.
    pub fn seal(&mut self, intake: &Intake, draw: &dyn Draw) -> Result<Option<Put>, Unsealable> {
        if let Some(before) = &self.sealed_to {
            if self.resealed || *before == intake.kid {
                return Ok(None);
            }
            self.resealed = true;
        }
        let put = self.entered.seal(intake, draw)?;
        self.sealed_to = Some(intake.kid.clone());
        Ok(Some(put))
    }

    /// Whether `vault.intake` is asked again after `why`: the message did
    /// not open, and has not been sealed again yet.
    pub fn asks_again(&self, why: &GateRejection) -> bool {
        !self.resealed && why.refusal().reason.as_str() == NOT_OPENED
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testkit::FakeDraw;
    use hpke::{OpModeR, single_shot_open};
    use prima::testkit::{own_vectors, text};
    use prima::{Class, Reason, Refusal};
    use serde_json::{Value as Json, json};
    use std::sync::Mutex;

    /// The one draw a sender of the vectors made.
    struct Once(Mutex<Vec<u8>>);

    impl Draw for Once {
        fn fill(&self, bytes: &mut [u8]) {
            bytes.copy_from_slice(&std::mem::take(&mut *self.0.lock().unwrap()));
        }
    }

    fn intake_of(kid: &str, public_key: &str) -> Intake {
        let answer = json!({"intake": {
            "home": "abcdefghijklmnop",
            "athanor": "ath_01a09fee-045b-770b-b745-a62792bb8798",
            "kid": kid, "public_key": public_key}});
        Intake::read(&prima::json::read(answer.to_string().as_bytes()).unwrap()).unwrap()
    }

    fn secret(document: &Json, name: &str) -> Secret<String> {
        Secret::new(text(&document[name]).to_owned())
    }

    /// A case of the vectors as its person would have entered it, or none
    /// for the kind no person enters.
    fn entered(case: &Json) -> Option<Entered> {
        let document: Json = serde_json::from_str(text(&case["document"])).unwrap();
        let binding: Binding = serde_json::from_value(case["binding"].clone()).unwrap();
        let typed = match binding.kind {
            CredentialKind::ApiKey => Typed::ApiKey(secret(&document, "value")),
            CredentialKind::Chat => Typed::Chat(secret(&document, "value")),
            CredentialKind::Signing => Typed::Signing(secret(&document, "value")),
            CredentialKind::Registry => Typed::Registry(secret(&document, "value")),
            CredentialKind::Bundle => {
                let fields = document.as_object().unwrap().keys();
                let field = |name: &String| (name.clone(), secret(&document, name));
                Typed::Bundle(fields.map(field).collect())
            }
            CredentialKind::OauthClient => {
                let oauth = binding.oauth.clone().unwrap();
                Typed::OauthClient {
                    client: Client {
                        id: oauth.client_id,
                        sign_in_url: "https://oauth2.example.com/auth".to_owned(),
                        exchange_url: oauth.token_endpoint,
                    },
                    client_secret: secret(&document, "client_secret"),
                }
            }
            CredentialKind::Oauth => return None,
        };
        Some(Entered {
            entry: binding.entry,
            revision: binding.revision,
            name: "A name".to_owned(),
            provider: None,
            destination: binding.destination,
            placement: binding.placement,
            disclosable: binding.disclosable,
            typed,
        })
    }

    /// Every kind a person enters, sealed to the very bytes another
    /// implementation sealed it to, from the same draw.
    #[test]
    fn teller_intake() {
        let vectors = own_vectors("teller_intake");
        let key = vectors.section("intake");
        let mut kinds = Vec::new();
        for case in vectors.cases("cases") {
            let Some(entered) = entered(case) else {
                assert_eq!(case["binding"]["kind"], "oauth");
                continue;
            };
            kinds.push(text(&case["binding"]["kind"]));
            let binding = &case["binding"];
            assert_eq!(binding["home"], "abcdefghijklmnop");
            let intake = intake_of(text(&key["kid"]), text(&key["public_key"]));
            assert_eq!(entered.typed.document().as_str(), text(&case["document"]));
            let aad = entered.binding(&intake).canonical().unwrap();
            assert_eq!(aad, text(&case["aad"]), "{}", case["why"]);
            let ikm = b64::decode_url(text(&case["ephemeral"]["ikm"])).unwrap();
            let document = entered.typed.document();
            let sealed = sealed(
                &intake,
                aad.as_bytes(),
                document.as_bytes(),
                &Once(Mutex::new(ikm)),
            );
            let sealed = serde_json::to_value(sealed.unwrap()).unwrap();
            assert_eq!(sealed, case["sealed"], "{}", case["why"]);
        }
        kinds.sort_unstable();
        kinds.dedup();
        let every = [
            "api_key",
            "bundle",
            "chat",
            "oauth_client",
            "registry",
            "signing",
        ];
        assert_eq!(kinds, every);
    }

    /// What is sealed is bound to the arguments beside it: the home builds
    /// the binding from those alone, and the message opens under it.
    #[test]
    fn the_arguments_spell_the_binding() {
        let vectors = own_vectors("teller_intake");
        let key = vectors.section("intake");
        let (private, public) =
            DhP256HkdfSha256::derive_keypair(b"a key of this test's own 32bytes");
        let intake = intake_of(text(&key["kid"]), &b64::encode_url(&public.to_bytes()));
        for case in vectors.cases("cases") {
            let Some(entered) = entered(case) else {
                continue;
            };
            let put = entered.seal(&intake, &FakeDraw::default()).unwrap();
            let mut args: Json = serde_json::from_str(put.args.as_str()).unwrap();
            let sealed: Sealed = serde_json::from_value(args["sealed"].take()).unwrap();
            let client = args["client"].take();
            let mut binding = json!({"home": "abcdefghijklmnop",
                "athanor": "ath_01a09fee-045b-770b-b745-a62792bb8798"});
            for name in ["entry", "revision", "kind", "destination", "disclosable"] {
                binding[name] = args[name].take();
            }
            if let Some(placement) = args.get_mut("placement") {
                binding["placement"] = placement.take();
            }
            assert_eq!(client.is_null(), binding["kind"] != "oauth_client");
            if !client.is_null() {
                binding["oauth"] = json!({"client_id": client["id"],
                    "token_endpoint": client["exchange_url"]});
            }
            assert_eq!(binding, case["binding"], "{}", case["why"]);
            let binding: Binding = serde_json::from_value(binding).unwrap();
            let enc = b64::decode_url(&sealed.enc).unwrap();
            let opened = single_shot_open::<AesGcm256, HkdfSha256, DhP256HkdfSha256>(
                &OpModeR::Base,
                &private,
                &<DhP256HkdfSha256 as Kem>::EncappedKey::from_bytes(&enc).unwrap(),
                [INFO, text(&key["kid"])].concat().as_bytes(),
                &b64::decode_url(&sealed.ciphertext).unwrap(),
                binding.canonical().unwrap().as_bytes(),
            );
            assert_eq!(opened.unwrap(), text(&case["document"]).as_bytes());
        }
    }

    /// A document is what Prima's own canonical form of it is, whatever a
    /// person types.
    #[test]
    fn a_document_is_canonical() {
        let every: String = ('\0'..='\u{ff}')
            .chain("é\u{2028}\u{fffd}😀".chars())
            .collect();
        for value in ["", "plain", "a \"quote\" and a \\", &every] {
            let ours = document(&[("a", value), ("b_2", "x")]);
            let read = prima::json::read(ours.as_bytes()).unwrap();
            assert_eq!(prima::jcs::canonical(&read).unwrap(), *ours);
            assert_eq!(read.get("a").and_then(Value::as_text), Some(value));
        }
    }

    fn refused(reason: &'static str) -> GateRejection {
        Refusal::new(Class::InvalidArgument, Reason::new(reason), "No.").into()
    }

    #[test]
    fn a_key_that_changed_has_it_sealed_again_once() {
        let vectors = own_vectors("teller_intake");
        let public = text(&vectors.section("intake")["public_key"]);
        let case = &vectors.cases("cases")[0];
        let (one, two, three) = (
            intake_of("one", public),
            intake_of("two", public),
            intake_of("three", public),
        );
        let draw = FakeDraw::default();
        let mut entering = Entering::new(entered(case).unwrap());
        let first = entering.seal(&one, &draw).unwrap().unwrap();
        assert!(!entering.asks_again(&refused("no_room")));
        assert!(entering.asks_again(&refused(NOT_OPENED)));
        // The same key: it was refused for something else.
        assert_eq!(entering.seal(&one, &draw), Ok(None));
        let second = entering.seal(&two, &draw).unwrap().unwrap();
        assert_ne!(second.idem, first.idem);
        assert!(second.args.as_str().contains("\"kid\":\"two\""));
        assert!(!entering.asks_again(&refused(NOT_OPENED)));
        assert_eq!(entering.seal(&three, &draw), Ok(None));
    }

    #[test]
    fn an_intake_is_read_whole() {
        let vectors = own_vectors("teller_intake");
        let key = vectors.section("intake");
        let answer = |change: &dyn Fn(&mut Json)| {
            let mut answer = json!({"intake": {"home": "abcdefghijklmnop",
                "athanor": "ath_01a09fee-045b-770b-b745-a62792bb8798",
                "kid": key["kid"], "public_key": key["public_key"]}});
            change(&mut answer);
            Intake::read(&prima::json::read(answer.to_string().as_bytes()).unwrap())
        };
        assert!(answer(&|_| ()).is_ok());
        type Change<'a> = &'a dyn Fn(&mut Json);
        let refusals: [(&str, Change<'_>); 5] = [
            ("home", &|it| it["intake"]["home"] = "HOME".into()),
            ("athanor", &|it| it["intake"]["athanor"] = "usr_1".into()),
            ("kid", &|it| it["intake"]["kid"] = "".into()),
            ("public_key", &|it| {
                it["intake"]["public_key"] = "BGzT".into()
            }),
            ("intake", &|it| it["intake"]["more"] = 1.into()),
        ];
        for (field, change) in refusals {
            assert_eq!(answer(change), Err(Unfit(field)));
        }
        // A point that is none on the curve seals nothing.
        let off = intake_of("k", &b64::encode_url(&[4; 65]));
        let entered = entered(&vectors.cases("cases")[0]).unwrap();
        assert_eq!(entered.seal(&off, &FakeDraw::default()), Err(Unsealable));
    }

    #[test]
    fn nothing_typed_is_printed() {
        let entered = entered(&own_vectors("teller_intake").cases("cases")[0]).unwrap();
        assert!(!format!("{:?}", Entering::new(entered)).contains("sk-example"));
    }
}
