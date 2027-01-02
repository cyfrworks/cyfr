// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the registry beside an account's directory is asked as somebody is
//! new: to take that they accept its terms, and to give them a name
//! (`registry_wire.json`, `sign_up.json`).
//!
//! Each of the two is a `Request`, `cyfr-registry-request/v2`, good for two
//! minutes and signed by the account's recovery key or a passkey of it. What is
//! random and the time are handed in, and a signature is the caller's to make.
//! Once it is signed (`Signed`) there is one of it, and whoever sends it has it
//! no more: its number is taken once, so after a lost answer whose the name is
//! by then is asked instead (`directory::holder`).

use std::fmt;

use super::directory::Name;
use super::grammar::{Address, Home, encoded, number, text, written};
use super::{Identifier, Signature, Signer};
use crate::digest::Digest;
use crate::json::{self, Members, Value, object};

pub const PROTOCOL: &str = "cyfr-registry-request/v2";

/// The most bytes a signed request spans.
pub const MAX_BYTES: usize = 16_384;

/// How long a request is good for, in milliseconds.
pub const LIFETIME_MS: u64 = 120_000;

/// The bytes of the number that is in one request and no other.
pub const NONCE_BYTES: usize = 16;

/// The most bytes what names one version of the terms spans.
const MAX_VERSION_BYTES: usize = 128;

/// Where the account service says what it has.
pub const OFFER_PATH: &str = "/account/config.json";

/// The most bytes of what it has, and of its terms.
pub const MAX_OFFER_BYTES: usize = 16 * 1024;
pub const MAX_TERMS_BYTES: usize = 256 * 1024;

/// Why what was asked of an account service is not known to be done.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Undone<W> {
    /// It does not do it, and says why.
    Refused(W),
    /// It was asked too often, and does it again after so many seconds, where
    /// it says.
    TooOften(Option<u64>),
    /// Nothing came that is a word of its. It may be done all the same.
    Nothing,
}

/// The version of the terms that somebody new accepts, and where its text is.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Offered {
    pub version: String,
    /// At the account service's own host.
    pub path: String,
}

/// Why there are no terms to accept.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unoffered {
    /// It has none for now, and so nobody can make an account.
    Closed,
    /// It names another directory, registry or place for its terms than its own.
    Elsewhere,
    /// It is no answer of an account service's.
    Unread,
}

impl Offered {
    /// What `answer` offers, which has to be of `directory` itself: whoever asks
    /// knows where that is, and is led nowhere else.
    pub fn read(answer: &[u8], directory: &Address) -> Result<Self, Unoffered> {
        let answer = json::read(answer).map_err(|_| Unoffered::Unread)?;
        let said = |value: &Value, name| value.get(name)?.as_text().map(str::to_owned);
        let home = directory.home();
        let named = said(&answer, "directory").zip(said(&answer, "registry"));
        let policy = answer.get("policy");
        let (named, policy) = named.zip(policy).ok_or(Unoffered::Unread)?;
        if (named.0.as_str(), named.1.as_str()) != (directory.as_str(), home.as_str()) {
            return Err(Unoffered::Elsewhere);
        }
        if *policy == Value::Null {
            return Err(Unoffered::Closed);
        }
        let version = policy.get("version");
        let version = version.and_then(|version| text(version, MAX_VERSION_BYTES));
        let at = said(policy, "url").and_then(|url| Address::parse(&url));
        let (version, at) = version.zip(at).ok_or(Unoffered::Unread)?;
        let path = at.as_str().strip_prefix(home.as_str());
        match path.filter(|_| at.home() == home) {
            Some(path) if !path.is_empty() => Ok(Self {
                version,
                path: path.to_owned(),
            }),
            _ => Err(Unoffered::Elsewhere),
        }
    }
}

/// The terms of an account service, to be read by a person.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Terms {
    pub version: String,
    pub title: String,
    /// In Markdown.
    pub text: String,
}

impl Terms {
    /// The text that `answer` has of the `version` it was asked for.
    pub fn read(answer: &[u8], version: String) -> Option<Self> {
        let answer = json::read(answer).ok()?;
        let title = answer.get("title")?.as_text()?.trim();
        let text = answer.get("content_markdown")?.as_text()?;
        (!title.is_empty()).then(|| Self {
            version,
            title: title.to_owned(),
            text: text.to_owned(),
        })
    }
}

/// What a registry is asked to do for an account.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Operation {
    /// To keep that it accepts this version of the terms.
    Accept { version: String },
    /// To give it this name.
    Claim { name: Name },
}

impl Operation {
    /// That `version` is accepted. None for what names no version.
    pub fn accept(version: &str) -> Option<Self> {
        let version = text(&version.into(), MAX_VERSION_BYTES)?;
        Some(Self::Accept { version })
    }

    pub const fn name(&self) -> &'static str {
        match self {
            Self::Accept { .. } => "policy.accept",
            Self::Claim { .. } => "handle.claim",
        }
    }

    /// Where the registry takes it, at its host.
    pub const fn path(&self) -> &'static str {
        match self {
            Self::Accept { .. } => "/v1/legal/accept",
            Self::Claim { .. } => "/v1/namespaces/personal/claim",
        }
    }

    /// The one member of its body.
    fn said(&self) -> (&'static str, Value) {
        match self {
            Self::Accept { version } => ("policy_version", version.as_str().into()),
            Self::Claim { name } => ("handle", name.to_string().as_str().into()),
        }
    }
}

/// What is asked of a registry, to be signed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Request {
    registry: String,
    operation: Operation,
    identifier: Identifier,
    signer: Signer,
    nonce: [u8; NONCE_BYTES],
    expires_at: u64,
}

impl Request {
    /// That the registry at `registry` does `operation` for the account
    /// `identifier`, to be signed by `signer` `now`.
    pub fn new(
        registry: &Home,
        operation: Operation,
        identifier: Identifier,
        signer: Signer,
        nonce: [u8; NONCE_BYTES],
        now: u64,
    ) -> Self {
        Self {
            registry: registry.host().to_owned(),
            operation,
            identifier,
            signer,
            nonce,
            expires_at: now.saturating_add(LIFETIME_MS),
        }
    }

    pub const fn operation(&self) -> &Operation {
        &self.operation
    }

    /// Where the registry takes it, at its host.
    pub const fn path(&self) -> &'static str {
        self.operation.path()
    }

    /// When it is good no more.
    pub const fn expires_at(&self) -> u64 {
        self.expires_at
    }

    fn unsigned(&self) -> Members {
        let (name, said) = self.operation.said();
        let text = |text: &str| Value::from(text);
        Members::from([
            ("protocol".to_owned(), text(PROTOCOL)),
            ("registry".to_owned(), text(&self.registry)),
            ("operation".to_owned(), text(self.operation.name())),
            ("identifier".to_owned(), text(&self.identifier.to_string())),
            ("signer".to_owned(), text(&self.signer.to_string())),
            ("nonce".to_owned(), encoded(&self.nonce)),
            ("expires_at".to_owned(), number(self.expires_at)),
            ("body".to_owned(), object([(name, said)])),
        ])
    }

    /// What its signer signs.
    pub fn signing_bytes(&self) -> String {
        written(&Value::Object(self.unsigned()))
    }

    /// What a passkey that is its signer is asked for.
    pub fn challenge(&self) -> Digest {
        Digest::of(self.signing_bytes().as_bytes())
    }

    /// It and its `signature`, which a registry holds to the account's log. None
    /// where the signature makes it larger than any is taken.
    pub fn signed(self, signature: &Signature) -> Option<Signed> {
        let mut members = self.unsigned();
        members.insert("sig".to_owned(), signature.to_json());
        let bytes = written(&Value::Object(members));
        (bytes.len() <= MAX_BYTES).then_some(Signed {
            request: self,
            bytes,
        })
    }

    /// Whether `answer`, one that something was done, is that this was: it says
    /// again which version is accepted, or which name whose account has.
    pub fn is_done(&self, answer: &[u8]) -> bool {
        let Ok(answer) = json::read(answer) else {
            return false;
        };
        let says = |name, said: &Value| answer.get(name) == Some(said);
        let (name, said) = self.operation.said();
        let is_ours = match self.operation {
            // Whose acceptance it is, it does not say.
            Operation::Accept { .. } => true,
            Operation::Claim { .. } => {
                says("identifier", &self.identifier.to_string().as_str().into())
            }
        };
        says(name, &said) && is_ours
    }
}

/// A request as it is sent, once.
pub struct Signed {
    request: Request,
    bytes: String,
}

impl fmt::Debug for Signed {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "a signed {}", self.request.operation.name())
    }
}

impl Signed {
    /// What was asked, and the bytes that are sent there.
    pub fn into_parts(self) -> (Request, String) {
        (self.request, self.bytes)
    }
}

/// Why a registry does not do what it was asked, as it says itself: of its
/// refusals those that the two requests and a look-up of a name have. That it
/// cannot tell for now (`DIRECTORY_UNAVAILABLE`, as any 5xx) is none.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Refused {
    Malformed,
    WrongProtocol,
    WrongRegistry,
    UnknownOperation,
    Expired,
    ExpiryTooFar,
    /// The directory has no such account.
    UnknownIdentity,
    WrongDirectory,
    BadSignature,
    /// Its number was taken before.
    Replayed,
    Banned,
    /// The name is another's.
    Taken,
    /// The account has another name.
    HasOther,
    /// The name is none.
    NoName,
    /// The name is given to nobody: no account ever gets it, or it is held back
    /// for now, which a look-up of it says nothing of.
    Reserved,
    /// There are newer terms than were accepted, or none were.
    PolicyRequired,
    TooOften,
    /// Nobody has the name, or the account has none.
    NotFound,
}

impl Refused {
    /// Each with the registry's code for it and its name: two codes where whoever
    /// is refused does the same about both, by the first name of them.
    pub const ALL: [(Self, &str, &str); 19] = [
        (Self::Malformed, "REQUEST_MALFORMED", "request_malformed"),
        (Self::WrongProtocol, "WRONG_PROTOCOL", "wrong_protocol"),
        (Self::WrongRegistry, "WRONG_REGISTRY", "wrong_registry"),
        (
            Self::UnknownOperation,
            "UNKNOWN_OPERATION",
            "unknown_operation",
        ),
        (Self::Expired, "REQUEST_EXPIRED", "expired"),
        (Self::ExpiryTooFar, "EXPIRY_TOO_FAR", "expiry_too_far"),
        (
            Self::UnknownIdentity,
            "UNKNOWN_IDENTITY",
            "unknown_identity",
        ),
        (Self::WrongDirectory, "WRONG_DIRECTORY", "wrong_directory"),
        (Self::BadSignature, "BAD_SIGNATURE", "bad_signature"),
        (Self::Replayed, "REPLAYED", "replayed"),
        (Self::Banned, "IDENTITY_BANNED", "banned"),
        (Self::Taken, "SLUG_TAKEN", "handle_taken"),
        (Self::HasOther, "ALREADY_CLAIMED", "has_other_handle"),
        (Self::NoName, "INVALID_USERNAME", "handle_invalid"),
        (Self::Reserved, "RESERVED", "handle_reserved"),
        (Self::Reserved, "NAMESPACE_RESERVED", "namespace_reserved"),
        (
            Self::PolicyRequired,
            "POLICY_ACCEPTANCE_REQUIRED",
            "policy_required",
        ),
        (Self::TooOften, "RATE_LIMITED", "rate_limited"),
        (Self::NotFound, "HANDLE_NOT_FOUND", "handle_not_found"),
    ];

    pub fn name(self) -> &'static str {
        let mut all = Self::ALL.iter();
        all.find(|(it, _, _)| *it == self).map_or("", |it| it.2)
    }

    /// The refusal `answer` is: an object whose `errors` begin with one of a code
    /// of these and a message, and that holds no null. What anything else on the
    /// way answers is none.
    pub fn read(answer: &[u8]) -> Option<Self> {
        let answer = json::read(answer).ok()?;
        let first = answer.get("errors")?.as_list()?.first()?;
        let text = |name| first.get(name)?.as_text();
        let code = text("code").filter(|_| text("message").is_some() && !holds_null(&answer))?;
        let mut all = Self::ALL.iter();
        all.find(|(_, it, _)| *it == code).map(|it| it.0)
    }
}

fn holds_null(value: &Value) -> bool {
    match value {
        Value::Null => true,
        Value::List(items) => items.iter().any(holds_null),
        Value::Object(members) => members.iter().any(|(_, it)| holds_null(it)),
        Value::Bool(_) | Value::Integer(_) | Value::Float(_) | Value::Text(_) => false,
    }
}

#[cfg(test)]
mod tests {
    use ed25519_dalek::Signer as _;

    use super::*;
    use crate::b64;
    use crate::identity::recovery::{self, Recovery};
    use crate::identity::tests::Curves;
    use crate::identity::web_authn::{Assertion, Registration};
    use crate::identity::{Change, Entry, State};
    use crate::testkit::{integer, own_vectors, text, vectors};

    type Json = serde_json::Value;

    fn bytes<const N: usize>(json: &Json) -> [u8; N] {
        b64::decode_url(text(json)).unwrap().try_into().unwrap()
    }

    fn part(json: &Json) -> Vec<u8> {
        b64::decode_url(text(json)).unwrap()
    }

    /// The operation named `name` whose body has `said`.
    fn operation(name: &str, said: &str) -> Operation {
        match name {
            "policy.accept" => Operation::accept(said).unwrap(),
            "handle.claim" => Operation::Claim {
                name: Name::parse(said).unwrap(),
            },
            other => panic!("{other}"),
        }
    }

    fn assertion(json: &Json) -> Assertion {
        Assertion {
            authenticator_data: part(&json["authenticator_data"]),
            client_data: part(&json["client_data"]),
            signature: part(&json["signature"]),
        }
    }

    /// Everything `sign_up.json` has of one account, made from what it is made
    /// of: what the pages make in a browser from the same.
    #[test]
    fn an_account_is_made_byte_for_byte_as_the_pages_make_it() {
        let vectors = own_vectors("sign_up");
        vectors.assert_sections(
            &[
                "directory",
                "name",
                "policy_version",
                "recovery",
                "times",
                "registration",
                "registrations",
                "refused",
                "identifier",
                "user_id",
                "code",
                "entries",
                "requests",
                "by_passkey",
            ],
            &[],
        );
        let directory = Address::parse(text(vectors.section("directory"))).unwrap();
        let home = directory.home();
        let recovery = vectors.section("recovery");
        let seed = bytes::<32>(&recovery["seed"]);
        let key = ed25519_dalek::SigningKey::from_bytes(&seed);
        let public = key.verifying_key().to_bytes();
        assert_eq!(public, bytes(&recovery["public"]));
        let signer = Signer::Recovery(Digest::of(&public));
        let signs = |bytes: String| Signature::Ed25519(key.sign(bytes.as_bytes()).to_bytes());
        let times = vectors.section("times");

        let mut first = Entry {
            prev: None,
            seq: 0,
            at: integer(&times["genesis"]),
            signer,
            change: Change::Genesis {
                directory: directory.clone(),
                recovery: vec![public],
            },
            signature: None,
        };
        first.signature = Some(signs(first.signing_bytes()));
        let account = Identifier::of(&first);
        assert_eq!(account.to_string(), text(vectors.section("identifier")));
        assert_eq!(account.user_id(), text(vectors.section("user_id")));

        let asked = vectors.section("registration");
        // What its attestation ends with is what a browser has for itself.
        let attestation = part(&asked["attestation"]);
        assert!(attestation.ends_with(&part(&asked["authenticator_data"])));
        let made = Registration {
            credential_id: part(&asked["credential_id"]),
            attestation,
            client_data: part(&asked["client_data"]),
        };
        let made = made.verify(&bytes(&asked["challenge"]), &home, &Curves);
        let made = made.unwrap();
        let point = made.key.point;
        let mut second = Entry {
            prev: Some(first.hash()),
            seq: 1,
            at: integer(&times["passkey"]),
            signer,
            change: Change::AddKey {
                key: made.key,
                aaguid: made.aaguid,
            },
            signature: None,
        };
        second.signature = Some(signs(second.signing_bytes()));
        let log = [first.to_json(), second.to_json()];
        let sent: Vec<String> = log.iter().map(written).collect();
        assert_eq!(sent, vectors.texts("entries"));
        let state = State::walk(&log, &Curves).unwrap();
        assert_eq!((state.identifier, state.seq), (account, 1));

        let code = text(vectors.section("code"));
        assert_eq!(recovery::compose(&account, &seed).expose_secret(), code);
        assert_eq!(Recovery::read(code).unwrap().identifier, account);

        let said = [vectors.section("policy_version"), vectors.section("name")];
        let requests = vectors.cases("requests");
        assert_eq!(requests.len(), 2);
        for (case, said) in requests.iter().zip(said) {
            let operation = operation(text(&case["operation"]), text(said));
            let (nonce, now) = (bytes(&case["nonce"]), integer(&case["now"]));
            let request = Request::new(&home, operation, account, signer, nonce, now);
            assert_eq!(request.path(), text(&case["path"]));
            assert_eq!(request.expires_at(), now + LIFETIME_MS);
            let signature = signs(request.signing_bytes());
            let (of, sent) = request.clone().signed(&signature).unwrap().into_parts();
            assert_eq!((of, sent.as_str()), (request, text(&case["bytes"])));
        }
        // Whoever comes back later signs by the passkey.
        let again = vectors.cases("by_passkey");
        assert_eq!(again.len(), 2);
        for (case, said) in again.iter().zip(said) {
            let operation = operation(text(&case["operation"]), text(said));
            let (nonce, now) = (bytes(&case["nonce"]), integer(&case["now"]));
            let signer = Signer::Key(Digest::of(&point));
            let request = Request::new(&home, operation, account, signer, nonce, now);
            let assertion = assertion(&case["assertion"]);
            let asserts = assertion.verify(&point, &request.challenge(), &home, &Curves);
            assert_eq!(asserts, Ok(()));
            let signed = request.signed(&Signature::Passkey(assertion)).unwrap();
            assert_eq!(signed.into_parts().1, text(&case["bytes"]));
        }
    }

    /// The request that `whole` is, signed by whomever it says.
    fn request(whole: &Json) -> Request {
        let said = whole["body"].as_object().unwrap().values().next().unwrap();
        Request::new(
            &Home::parse(&format!("https://{}", text(&whole["registry"]))).unwrap(),
            operation(text(&whole["operation"]), text(said)),
            Identifier::parse(text(&whole["identifier"])).unwrap(),
            Signer::parse(text(&whole["signer"])).unwrap(),
            bytes(&whole["nonce"]),
            integer(&whole["expires_at"]) - LIFETIME_MS,
        )
    }

    /// The registry's own vectors of these two operations, by each kind of key
    /// that may sign one.
    #[test]
    fn a_request_is_what_the_registry_reads() {
        let vectors = vectors("registry_wire");
        let requests = vectors.section("requests");
        let named = [
            "birth_policy_accept",
            "birth_handle_claim",
            "policy_accept",
            "handle_claim",
            "after_recovery",
        ];
        for name in named {
            let whole = &requests[name]["request"];
            let (request, sig) = (request(whole), &whole["sig"]);
            let signature = match sig.as_str() {
                Some(_) => Signature::Ed25519(bytes(sig)),
                None => Signature::Passkey(assertion(sig)),
            };
            let (_, sent) = request.signed(&signature).unwrap().into_parts();
            let whole = json::read(whole.to_string().as_bytes()).unwrap();
            assert_eq!(sent, written(&whole), "{name}");
        }
    }

    #[test]
    fn what_is_larger_than_any_is_taken_is_not_sent() {
        let home = Home::parse("https://cyfr.run").unwrap();
        let vectors = vectors("registry_wire");
        let nonce = bytes(&vectors.section("requests")["policy_accept"]["request"]["nonce"]);
        let signed = |version: &str, bytes: usize| {
            let (account, signer) = (Identifier(Digest::of(b"")), Signer::Key(Digest::of(b"")));
            let operation = Operation::accept(version).unwrap();
            let request = Request::new(&home, operation, account, signer, nonce, 1);
            let signature = vec![0; bytes];
            request.signed(&Signature::Passkey(Assertion {
                authenticator_data: vec![0; 37],
                client_data: vec![0; 64],
                signature,
            }))
        };
        let sent = signed("v1", 11_000).unwrap();
        assert_eq!(format!("{sent:?}"), "a signed policy.accept");
        let beside = sent.into_parts().1.len() - b64::encode_url(&[0; 11_000]).len();
        let most = (MAX_BYTES - beside) * 3 / 4;
        assert_eq!(signed("v1", most).unwrap().into_parts().1.len(), MAX_BYTES);
        assert!(signed("v1+", most).is_none());
    }

    #[test]
    fn a_version_of_the_terms_is_one_line_of_text() {
        for version in ["v1", "2026-12-22-51d2361f", &"v".repeat(128)] {
            assert!(Operation::accept(version).is_some(), "{version}");
        }
        for none in ["", "v1\n", "v\u{202e}1", &"v".repeat(129)] {
            assert!(Operation::accept(none).is_none(), "{none:?}");
        }
    }

    /// Every refusal of these has the code and the name the registry's table
    /// gives it, and each of the others there is read as none.
    #[test]
    fn a_refusal_is_the_registrys_own_word() {
        let vectors = vectors("registry_wire");
        let codes = vectors.cases("codes");
        for (_, code, name) in Refused::ALL {
            let listed = codes.iter().find(|it| it["code"] == code).unwrap();
            assert_eq!(text(&listed["refusal"]), name);
        }
        let named = |name: &str| Refused::ALL.iter().find(|it| it.2 == name);
        let envelopes = vectors.cases("envelopes");
        assert_eq!(envelopes.len(), 42);
        let mut read = 0;
        for case in envelopes {
            let expected = case["refusal"].as_str().and_then(named).map(|it| it.0);
            let came = Refused::read(text(&case["bytes"]).as_bytes());
            assert_eq!(came, expected, "{}", case["name"]);
            if let Some(came) = came {
                let first = Refused::ALL.iter().find(|it| it.0 == came);
                assert_eq!(first.unwrap().2, came.name());
                read += 1;
            }
        }
        assert_eq!(read, Refused::ALL.len() + 2);
        // A name that is held back is as much nobody's as one that never was to
        // be had.
        for code in ["RESERVED", "NAMESPACE_RESERVED"] {
            let answer = format!(r#"{{"errors":[{{"code":"{code}","message":"no"}}]}}"#);
            let came = Refused::read(answer.as_bytes());
            assert_eq!(came.map(Refused::name), Some("handle_reserved"), "{code}");
        }
    }

    #[test]
    fn what_was_done_says_what_was_asked_for_and_whose() {
        let vectors = vectors("registry_wire");
        let requests = vectors.section("requests");
        let answers = vectors.cases("done");
        let mut done = 0;
        for case in answers {
            let asked = request(&requests[text(&case["request"])]["request"]);
            let is_done = asked.is_done(text(&case["bytes"]).as_bytes());
            assert_eq!(is_done, case.get("result").is_some(), "{}", case["name"]);
            done += usize::from(is_done);
        }
        assert_eq!((answers.len(), done), (13, 4));
    }

    #[test]
    fn what_is_offered_is_of_the_very_directory_that_was_asked() {
        let directory = Address::parse("https://cyfr.run").unwrap();
        let read = |answer: Json| Offered::read(answer.to_string().as_bytes(), &directory);
        let policy =
            serde_json::json!({"version": "v1/2", "url": "https://cyfr.run/v1/legal/terms/v1%2F2"});
        let whole = serde_json::json!({"directory": "https://cyfr.run", "registry": "https://cyfr.run", "policy": policy});
        let offered = read(whole.clone()).unwrap();
        assert_eq!(offered.version, "v1/2");
        assert_eq!(offered.path, "/v1/legal/terms/v1%2F2");
        let with = |at: &str, value: Json| {
            let mut other = whole.clone();
            *other.pointer_mut(at).unwrap() = value;
            read(other).unwrap_err()
        };
        for (at, value) in [
            ("/directory", "https://cyfr.run/elsewhere"),
            ("/directory", "https://evil.example"),
            ("/directory", "http://cyfr.run"),
            ("/registry", "https://registry.cyfr.run"),
            ("/registry", "https://cyfr.run:8443"),
            ("/policy/url", "https://evil.example/terms"),
            ("/policy/url", "http://cyfr.run/terms"),
            ("/policy/url", "https://cyfr.run.evil.example/terms"),
            ("/policy/url", "https://cyfr.run"),
        ] {
            assert_eq!(with(at, value.into()), Unoffered::Elsewhere, "{value}");
        }
        assert_eq!(with("/policy", Json::Null), Unoffered::Closed);
        for (at, value) in [
            ("/directory", Json::Null),
            ("/registry", 1.into()),
            ("/policy", "v1".into()),
            ("/policy/version", "".into()),
            ("/policy/version", 1.into()),
            ("/policy/url", "/terms".into()),
            ("/policy/url", "https://cyfr.run/terms?v=1".into()),
        ] {
            assert_eq!(with(at, value.clone()), Unoffered::Unread, "{at} {value}");
        }
        let mut less = whole.clone();
        less.as_object_mut().unwrap().remove("policy");
        assert_eq!(read(less), Err(Unoffered::Unread));
        assert_eq!(Offered::read(b"<html>", &directory), Err(Unoffered::Unread));
        // One below a path has its registry at its host.
        let below = Address::parse("https://cyfr.run/accounts").unwrap();
        let mut under = whole;
        under["directory"] = "https://cyfr.run/accounts".into();
        assert!(Offered::read(under.to_string().as_bytes(), &below).is_ok());
    }

    #[test]
    fn terms_have_a_title_and_a_text() {
        let read = |answer: Json| Terms::read(answer.to_string().as_bytes(), "v1".to_owned());
        let whole =
            serde_json::json!({"name": "terms", "title": " Terms ", "content_markdown": "# One"});
        let terms = read(whole.clone()).unwrap();
        let said = (&*terms.version, &*terms.title, &*terms.text);
        assert_eq!(said, ("v1", "Terms", "# One"));
        for (name, value) in [
            ("title", Json::from("  ")),
            ("title", 1.into()),
            ("content_markdown", Json::Null),
        ] {
            let mut other = whole.clone();
            other[name] = value;
            assert_eq!(read(other), None, "{name}");
        }
        assert_eq!(Terms::read(b"# One", "v1".to_owned()), None);
    }
}
