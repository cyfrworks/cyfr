// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Asking a registry, over the OCI distribution protocol.
//!
//! Compendium opens no connection. Each request is one the caller's own call
//! allows. With a credential they keep for that registry it is sent by the
//! teller (`Cards::registry`), and without one, as what is public is pulled,
//! by the home itself (`Cards::registry_bare`). A turn's call allows none
//! until its person said that it may go out, and that is asked before the
//! registry's name is even looked up. What a tag names is what it hashes to
//! from then on, and nothing that comes is stored before all of it was
//! checked.

use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use std::time::Duration;

use arca::Lane;
use prima::dest::Method;
use prima::digest::Digest;
use prima::entry::{EntryKind, compare_versions};
use prima::placement::Placement;
use prima::task::BoxFuture;
use prima::teller::{RequestHead, SendLimits};
use prima::{Class, EntryId, EntryRef, Operation, Reason, Refusal};
use sanctum::cards::{Fact, Registry};
use sanctum::{Admitted, Attach, Attached, Repeat, Unattached, Unheard};
use tokio::time::{Instant, sleep};

use super::oci::{self, BUNDLE, EMPTY_BYTES, IMAGE, INDEX, Image, MAX_IMAGE_BYTES, Part};
use super::signature::{MAX_BUNDLE_BYTES, NOT_SIGNED, Signer, is_published_as};
use super::{Address, Chosen, LOCAL, Place};
use crate::Core;
use crate::asking::{Acted, about, goes_out, has_read};
use crate::bundle;
use crate::component::{self, MAX_FUNCTIONS_BYTES, MAX_REAGENT_BYTES, WIT_BOUNDS};
use crate::entries::{NO_VERSION, drew_on, publishable, tincture_files};
use crate::manifest::{MAX_MANIFEST_BYTES, Manifest};
use crate::ops::{EntryPublish, EntryPull};
use crate::rows::{self, CORRUPT};
use crate::scroll::SCROLL_BOUNDS;
use crate::version::{Content, Provenance, TINCTURE_BOUNDS, Version, wit_files};

const NEVER_LOCAL: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("local_stays_home"),
    "An entry named local stays on this CYFR. It can't be published or come from a registry.",
);
const NOT_YOURS: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("not_yours_to_publish"),
    "You can only publish a version you built or copied yourself.",
);
const NO_ADDRESS: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("registry_unreachable"),
    "The registry couldn't be found. Check its address under Settings → Registries.",
);
const ADDRESS_REFUSED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("registry_address_refused"),
    "This CYFR can't connect to the registry's address. Check it, or ask an administrator which \
     addresses are allowed.",
);
pub(super) const NO_CREDENTIAL: Refusal = Refusal::new(
    Class::SetupRequired,
    Reason::new("registry_credential_missing"),
    "The registry needs a credential for this. Choose one for it under Settings → Registries.",
);
const REFUSED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("registry_refused"),
    "The registry rejected the credential you chose for it. Choose another under Settings → \
     Registries.",
);
const TAKEN_DOWN: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("registry_took_down"),
    "The registry took this version down. Get another version.",
);
const NOT_THERE: Refusal = Refusal::new(
    Class::NotFound,
    Reason::new("registry_has_none"),
    "The registry doesn't have this version.",
);
const BUSY: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("registry_unavailable"),
    "The registry didn't respond. Try again later.",
);
const ANSWER_UNKNOWN: Refusal = Refusal::new(
    Class::Corrupt,
    Reason::new("registry_answer_unknown"),
    "The registry sent a response CYFR can't read.",
);
const NOT_WHAT_IT_SAYS: Refusal = Refusal::new(
    Class::Corrupt,
    Reason::new("registry_digest_wrong"),
    "What the registry sent doesn't match its fingerprint, so it wasn't stored.",
);
const UNSIGNED: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("signature_missing"),
    "Everything in this namespace has to be signed, and this isn't.",
);
const TAKEN: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("version_published"),
    "The registry already has a different one under this version number.",
);

const NOT_AS_SHOWN: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("release_changed"),
    "This has changed since you looked at it. Look at it again before you publish it.",
);
const BUILD_VERSION: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("version_not_published"),
    "A version number with + in it can't be published. Build it with a plain version number.",
);
const BUNDLE_VERSION: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("signature_version_refused"),
    "The signature has to be a Sigstore bundle, version 0.3.",
);
const KEEPS_NO_SIGNATURES: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("registry_keeps_no_signatures"),
    "This registry doesn't store signatures, so a signed version can't be published there.",
);
const NOT_LET: Refusal = Refusal::new(
    Class::Forbidden,
    Reason::new("publishing_refused"),
    "The registry didn't allow this credential to publish here. A publishing key is for one \
     namespace and may have been revoked, or the registry blocked the content.",
);
const NOT_TAKEN: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("release_not_taken"),
    "The registry took this version down. It isn't public there, and nothing can be added to it.",
);
const GONE: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("release_not_there"),
    "The registry accepted this version, and now says it doesn't have it. Its signature wasn't \
     added.",
);
const SIGNATURE_UNKNOWN: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("signature_unknown"),
    "This version is public. The registry didn't confirm its signature, so publish it again to \
     make sure the signature is there.",
);
const RELEASE_UNKNOWN: Refusal = Refusal::new(
    Class::Uncertain,
    Reason::new("release_unknown"),
    "The registry gave no clear answer, so this version may or may not be public. Check the \
     registry before you publish it again.",
);
const UNASKED: Refusal = Refusal::new(
    Class::InvalidArgument,
    Reason::new("signature_unasked"),
    "You set no signing key for this namespace, so its signature can't be checked. Publish it \
     without a signature, or set the key first.",
);
const SIGNATURES_FULL: Refusal = Refusal::new(
    Class::Conflict,
    Reason::new("signatures_full"),
    "This version is public, and already has as many signatures as the registry allows. This \
     one wasn't added.",
);
const SIGNATURE_NOT_PUBLISHED: Refusal = Refusal::new(
    Class::Unavailable,
    Reason::new("signature_not_published"),
    "This version is public, but its signature isn't there yet. Publish it again to finish.",
);

/// Where in a request a registry reads its credential.
pub(super) fn bearer() -> Placement {
    Placement::declared("authorization: Bearer {}")
}

/// What of these the person of a pull or of a publication can do something
/// about.
#[cfg(test)]
pub(super) const MET: &[Refusal] = &[
    NOT_YOURS,
    TAKEN,
    NOT_AS_SHOWN,
    BUILD_VERSION,
    BUNDLE_VERSION,
    KEEPS_NO_SIGNATURES,
    NOT_LET,
    NOT_TAKEN,
    SIGNATURES_FULL,
    SIGNATURE_NOT_PUBLISHED,
    GONE,
    SIGNATURE_UNKNOWN,
    RELEASE_UNKNOWN,
    UNASKED,
    NEVER_LOCAL,
    NO_ADDRESS,
    ADDRESS_REFUSED,
    NO_CREDENTIAL,
    REFUSED,
    TAKEN_DOWN,
    NOT_THERE,
    BUSY,
    ANSWER_UNKNOWN,
    NOT_WHAT_IT_SAYS,
    UNSIGNED,
];

/// How long the registry may take over a request, and over one that carries
/// a layer.
const SOON_MS: u64 = 30_000;
const LONG_MS: u64 = 5 * 60_000;
pub(super) const MAX_LIST_BYTES: usize = 1024 * 1024;
/// More than one piece of an answer spans as it comes.
const MAX_PIECE_BYTES: usize = 64 * 1024;
/// The signatures of one image that are looked at.
const MAX_SIGNATURES: usize = 8;
/// How long a registry is given to list a release before it takes the
/// signature of it, and how long it is waited between two askings where it
/// names no time.
const LISTED_WITHIN: Duration = Duration::from_secs(15);
const ASKED_AGAIN: Duration = Duration::from_secs(1);

/// Where a host's name is looked up before a request is pinned to one of
/// its addresses. Whoever sends it decides whether it goes there.
pub(crate) trait Names: Send + Sync {
    fn lookup<'a>(&'a self, host: &'a str) -> BoxFuture<'a, Vec<IpAddr>>;
}

/// The machine's own resolver.
pub(crate) struct SystemNames;

impl Names for SystemNames {
    fn lookup<'a>(&'a self, host: &'a str) -> BoxFuture<'a, Vec<IpAddr>> {
        Box::pin(async move {
            let found = tokio::net::lookup_host((host, 0)).await;
            found.map_or_else(|_| Vec::new(), |found| found.map(|at| at.ip()).collect())
        })
    }
}

pub(super) struct Answer {
    pub(super) status: u16,
    headers: Vec<(String, String)>,
    pub(super) body: Vec<u8>,
}

impl Answer {
    fn header(&self, name: &str) -> Option<&str> {
        let of = |(named, _): &&(String, String)| named.eq_ignore_ascii_case(name);
        self.headers
            .iter()
            .find(of)
            .map(|(_, value)| value.as_str())
    }

    /// The answer, if it is one of `good`.
    pub(super) fn expect(self, good: &[u16]) -> Result<Self, Refusal> {
        match self.status {
            status if good.contains(&status) => Ok(self),
            401 | 403 => Err(REFUSED),
            404 => Err(NOT_THERE),
            410 => Err(TAKEN_DOWN),
            408 | 429 | 500..=599 => Err(BUSY),
            // A redirect among them: what is asked is asked of this registry,
            // and nothing is sent where it points.
            _ => Err(ANSWER_UNKNOWN),
        }
    }
}

/// One request, before it has a credential or is found to need none.
pub(super) struct Request<'a> {
    method: Method,
    /// Below the registry's address.
    path: String,
    accept: Option<&'a str>,
    /// What is sent, and what it is.
    body: Option<(&'a str, Vec<u8>)>,
    /// The most its body may span. Of an answer that has it none more is
    /// read, and of one that says why it has not nothing is.
    most: usize,
    within_ms: u64,
}

impl<'a> Request<'a> {
    pub(super) fn get(path: String, accept: &'a str, most: usize) -> Self {
        Self {
            method: Method::Get,
            path,
            accept: Some(accept),
            body: None,
            most,
            within_ms: SOON_MS,
        }
    }

    fn head(path: String, accept: &'a str) -> Self {
        Self {
            method: Method::Head,
            ..Self::get(path, accept, 0)
        }
    }
}

/// One registry, asked for one call.
pub(super) struct Client<O: Operation> {
    core: Arc<Core>,
    call: Arc<Admitted<O>>,
    address: Address,
    pinned: SocketAddr,
    /// What its requests are let out by, and what of that goes with one: a
    /// list may be asked for without what is for the entries alone.
    chosen: Chosen,
    credential: Option<EntryId>,
}

/// One entry's repository there.
struct Repository<O: Operation> {
    client: Client<O>,
    name: String,
}

impl<O: Operation<Args: Sync>> Client<O> {
    pub(super) async fn new(
        core: &Arc<Core>,
        call: &Arc<Admitted<O>>,
        place: &Place,
        credential: Option<EntryId>,
    ) -> Result<Self, Refusal> {
        let (host, port) = (place.address.host(), place.address.port());
        let found = match host.parse::<IpAddr>() {
            Ok(address) => Some(address),
            Err(_) => core.names.lookup(host).await.into_iter().next(),
        };
        Ok(Self {
            core: core.clone(),
            call: call.clone(),
            address: place.address.clone(),
            pinned: SocketAddr::new(found.ok_or(NO_ADDRESS)?, port),
            chosen: place.chosen(),
            credential,
        })
    }

    pub(super) async fn send(&self, request: Request<'_>) -> Result<Answer, Refusal> {
        let (kind, body) = request.body.unzip();
        let named = |name: &str, value: Option<&str>| {
            value.map(|value| (name.to_owned(), value.to_owned()))
        };
        let headers = [named("accept", request.accept), named("content-type", kind)];
        let body = body.unwrap_or_default();
        let sends = Unattached {
            head: RequestHead {
                method: request.method,
                url: format!("{}{}", self.address, request.path),
                headers: headers.into_iter().flatten().collect(),
            },
            address: self.pinned,
            limits: SendLimits {
                request_bytes: body.len() as u64,
                // Past what is read, so that whoever carries it leaves it to
                // this end to say that it is too long.
                response_bytes: (request.most + MAX_PIECE_BYTES) as u64,
                timeout_ms: request.within_ms,
            },
            body,
        };
        let answer = match self.credential {
            Some(credential) => self.attached(credential, sends).await,
            None => self.bare(sends).await,
        };
        // What is only read may be asked for again, whatever became of it.
        let is_read = matches!(request.method, Method::Get | Method::Head);
        let heard = |why: Refusal| match Unheard::of(&why) {
            Some(Unheard::Elsewhere) => ADDRESS_REFUSED,
            Some(Unheard::TooLong | Unheard::NotPassedOn) if is_read => ANSWER_UNKNOWN,
            Some(Unheard::NoAnswer) if is_read => BUSY,
            _ => why,
        };
        let mut answer = answer.map_err(heard)?;
        let mut body = Vec::new();
        let reads = request.most > 0 && (200..300).contains(&answer.status);
        while reads && let Some(chunk) = answer.body.next().await {
            body.extend(chunk.map_err(heard)?);
            if body.len() > request.most {
                return Err(ANSWER_UNKNOWN);
            }
        }
        Ok(Answer {
            status: answer.status,
            headers: answer.headers,
            body,
        })
    }

    /// Sends `request` with `credential`. Each is allowed by itself, by the
    /// right and by what is chosen for the registry as they stand now.
    async fn attached(
        &self,
        credential: EntryId,
        request: Unattached,
    ) -> Result<Attached, Refusal> {
        let (sanctum, call) = (self.core.sanctum.clone(), self.call.clone());
        let chosen = self.chosen.clone();
        let allowed = self.core.store().read(move |tx| {
            super::still_chosen(tx, &call, &chosen)?;
            sanctum.cards().registry(tx, &call, credential, &bearer())
        });
        let allowed = allowed.await?;
        let attach = Attach {
            line: allowed.line(),
            head: request.head,
            address: request.address,
            limits: request.limits,
            body: request.body,
        };
        self.core.sanctum.custody().send(allowed, attach).await
    }

    /// Sends `request` as it is, allowed the same way.
    async fn bare(&self, request: Unattached) -> Result<Attached, Refusal> {
        let (sanctum, call) = (self.core.sanctum.clone(), self.call.clone());
        let chosen = self.chosen.clone();
        let allowed = self.core.store().read(move |tx| {
            super::still_chosen(tx, &call, &chosen)?;
            sanctum.cards().registry_bare(tx, &call)
        });
        allowed.await?;
        let answer = self.core.outward.send(request).await?;
        match answer.status {
            401 | 403 => Err(NO_CREDENTIAL),
            _ => Ok(answer),
        }
    }
}

impl<O: Operation<Args: Sync>> Repository<O> {
    async fn new(
        core: &Arc<Core>,
        call: &Arc<Admitted<O>>,
        place: &Place,
        entry: &EntryRef,
    ) -> Result<Self, Refusal> {
        Ok(Self {
            client: Client::new(core, call, place, place.credential).await?,
            name: oci::repository(entry),
        })
    }

    /// Below this repository.
    fn at(&self, rest: &str) -> String {
        format!("/v2/{}/{rest}", self.name)
    }

    /// What the tag `version` names now, or none where it names nothing.
    async fn resolve(&self, version: &str) -> Result<Option<Digest>, Refusal> {
        let path = self.at(&format!("manifests/{}", tag(version)));
        let answer = self.client.send(Request::head(path, IMAGE)).await?;
        if answer.status == 404 {
            return Ok(None);
        }
        let answer = answer.expect(&[200])?;
        let digest = answer.header("docker-content-digest");
        let digest = digest.and_then(|digest| Digest::parse(digest).ok());
        digest.map(Some).ok_or(ANSWER_UNKNOWN)
    }

    /// The manifest that hashes to `digest`.
    async fn manifest(&self, digest: Digest) -> Result<Vec<u8>, Refusal> {
        let path = self.at(&format!("manifests/{digest}"));
        let request = Request::get(path, IMAGE, MAX_IMAGE_BYTES);
        let bytes = self.client.send(request).await?.expect(&[200])?.body;
        (Digest::of(&bytes) == digest)
            .then_some(bytes)
            .ok_or(NOT_WHAT_IT_SAYS)
    }

    /// The part of an image, which spans no more than `most` and is soon gone
    /// through.
    async fn part(&self, part: Part, most: usize) -> Result<Vec<u8>, Refusal> {
        self.layer(part, most).await?.checked()
    }

    /// The same of one that may be large: whoever goes through it checks it.
    async fn layer(&self, part: Part, most: usize) -> Result<Layer, Refusal> {
        if part.size > most as u64 {
            return Err(bundle::TOO_LARGE);
        }
        let path = self.at(&format!("blobs/{}", part.digest));
        let request = Request {
            within_ms: LONG_MS,
            ..Request::get(path, "application/octet-stream", most)
        };
        let bytes = self.client.send(request).await?.expect(&[200])?.body;
        Ok(Layer { part, bytes })
    }

    /// The latest release the registry has of the entry, or its latest
    /// version where none is one.
    async fn latest(&self) -> Result<String, Refusal> {
        let request = Request::get(self.at("tags/list"), "application/json", MAX_LIST_BYTES);
        let list = self.client.send(request).await?.expect(&[200])?.body;
        let is_version = |tag: &String| EntryRef::parse(&format!("r:a.b:{tag}")).is_ok();
        let versions = oci::tags(&list)
            .into_iter()
            .map(|tag| tag.replace('_', "+"));
        // What follows a `+` says how it was built, whatever is in it.
        let is_release = |version: &String| {
            let ordered = version.split_once('+').map_or(&**version, |(it, _)| it);
            !ordered.contains('-')
        };
        let (releases, others): (Vec<_>, Vec<_>) =
            versions.filter(is_version).partition(is_release);
        let last = |them: Vec<String>| them.into_iter().max_by(|a, b| compare_versions(a, b));
        last(releases).or(last(others)).ok_or(NOT_THERE)
    }

    /// The signatures the registry keeps of `image`.
    async fn signatures(&self, image: Digest) -> Result<(Vec<Vec<u8>>, bool), Refusal> {
        let Some(listed) = self.referrers(image).await? else {
            return Ok((Vec::new(), false));
        };
        // A list that does not read is not one that lists nothing.
        let listed = oci::signatures(&listed, MAX_SIGNATURES).ok_or(ANSWER_UNKNOWN)?;
        // One that is not there, is not what it hashes to or does not read is
        // passed over: another beside it may be good. A registry that gives
        // no answer is not taken for one that has no signature.
        let unread = |why: &Refusal| {
            [
                TAKEN_DOWN,
                NOT_THERE,
                NOT_WHAT_IT_SAYS,
                ANSWER_UNKNOWN,
                bundle::TOO_LARGE,
            ]
            .contains(why)
        };
        let (mut found, mut is_any_unread) = (Vec::new(), false);
        for signature in listed {
            let bundle = match self.manifest(signature.digest).await {
                Ok(manifest) => match oci::bundle(&manifest, image) {
                    Ok(Some(bundle)) => self.part(bundle, MAX_BUNDLE_BYTES).await,
                    // Of another release: no signature of this one.
                    Ok(None) => continue,
                    Err(()) => Err(ANSWER_UNKNOWN),
                },
                Err(why) => Err(why),
            };
            match bundle {
                Ok(bundle) => found.push(bundle),
                Err(why) if unread(&why) => is_any_unread = true,
                Err(why) => return Err(why),
            }
        }
        Ok((found, is_any_unread))
    }

    /// The list of what refers to `image`, or none where the registry keeps no
    /// such list.
    async fn referrers(&self, image: Digest) -> Result<Option<Vec<u8>>, Refusal> {
        let path = self.at(&format!("referrers/{image}"));
        let listed = self
            .client
            .send(Request::get(path, INDEX, MAX_LIST_BYTES))
            .await?;
        if listed.status == 404 {
            return Ok(None);
        }
        Ok(Some(listed.expect(&[200])?.body))
    }

    /// Puts the manifest that says `bundle` signs the release `image`, which
    /// is under `version` there already. A registry may list a release a
    /// moment after it took it, and says until then that it is not ready:
    /// it is asked again for so long, then handed the release once more and
    /// asked a last time. Whatever else comes of it, the release is public
    /// by now and its signature is not beside it.
    async fn signs(&self, version: &str, image: &[u8], bundle: Vec<u8>) -> Result<(), Refusal> {
        let signed = Part::to(&bundle);
        let manifest = oci::signature(signed, Part::to(image))?;
        let named = Digest::of(&manifest).to_string();
        let empty = EMPTY_BYTES.to_vec();
        let sent = async {
            self.push(Digest::of(&empty), empty).await?;
            self.push(signed.digest, bundle).await?;
            let until = Instant::now() + LISTED_WITHIN;
            loop {
                let answer = self.puts(&named, manifest.clone()).await?;
                let Some(after) = waits(&answer) else {
                    return Ok(answer.status);
                };
                if Instant::now() + after > until {
                    break;
                }
                sleep(after).await;
            }
            self.put(&tag(version), image.to_vec()).await?;
            Ok::<_, Refusal>(self.puts(&named, manifest).await?.status)
        };
        match sent.await {
            Ok(201) => Ok(()),
            Ok(409) => Err(SIGNATURES_FULL),
            // What the registry said of the release is said as that. Where it
            // answered and did not take the signature, that is not beside the
            // release. Where no answer came, nobody here knows whether it is.
            Ok(410) => Err(NOT_TAKEN),
            Ok(404) => Err(GONE),
            Ok(_) => Err(SIGNATURE_NOT_PUBLISHED),
            Err(why) if why == NOT_TAKEN => Err(NOT_TAKEN),
            Err(why) if why == NOT_THERE => Err(GONE),
            Err(why) if [NOT_LET, BUSY, ANSWER_UNKNOWN].contains(&why) => {
                Err(SIGNATURE_NOT_PUBLISHED)
            }
            Err(_) => Err(SIGNATURE_UNKNOWN),
        }
    }

    /// Puts `bytes`, which hash to `digest`, in the repository, unless it has
    /// them.
    async fn push(&self, digest: Digest, bytes: Vec<u8>) -> Result<(), Refusal> {
        const KIND: &str = "application/octet-stream";
        let there = Request::head(self.at(&format!("blobs/{digest}")), KIND);
        match self.client.send(there).await? {
            answer if answer.status == 404 => {}
            answer => return taken(answer, 200).map(drop),
        }
        let begins = Request {
            method: Method::Post,
            path: self.at("blobs/uploads/"),
            accept: None,
            body: Some((KIND, Vec::new())),
            most: 0,
            within_ms: SOON_MS,
        };
        let begun = taken(self.client.send(begins).await?, 202)?;
        let place = begun.header("location").ok_or(ANSWER_UNKNOWN)?;
        let here = self.client.address.to_string();
        // The credential goes nowhere but to this registry.
        let path = match place.strip_prefix(&here) {
            Some(path) if path.starts_with('/') => path,
            None if place.starts_with('/') && !place.starts_with("//") => place,
            _ => return Err(ANSWER_UNKNOWN),
        };
        let joined = if path.contains('?') { '&' } else { '?' };
        let ends = Request {
            method: Method::Put,
            path: format!("{path}{joined}digest={digest}"),
            accept: None,
            body: Some((KIND, bytes)),
            most: 0,
            within_ms: LONG_MS,
        };
        taken(self.client.send(ends).await?, 201).map(drop)
    }

    /// Puts a manifest under `named`: a tag, or what it hashes to.
    async fn put(&self, named: &str, manifest: Vec<u8>) -> Result<(), Refusal> {
        taken(self.puts(named, manifest).await?, 201).map(drop)
    }

    /// Puts a release's manifest under its version, which makes it public.
    /// Only that the registry took it, or a plain no, is an answer: of anything
    /// else, an answer that the registry could not give among it, nobody knows
    /// whether the release is there.
    async fn releases(&self, version: &str, image: Vec<u8>) -> Result<(), Refusal> {
        let answer = self.puts(&tag(version), image).await?;
        match answer.status {
            201 | 400..=499 => taken(answer, 201).map(drop),
            _ => Err(RELEASE_UNKNOWN),
        }
    }

    /// The same, and what the registry answered.
    async fn puts(&self, named: &str, manifest: Vec<u8>) -> Result<Answer, Refusal> {
        let puts = Request {
            method: Method::Put,
            path: self.at(&format!("manifests/{named}")),
            accept: None,
            body: Some((IMAGE, manifest)),
            most: 0,
            within_ms: SOON_MS,
        };
        self.client.send(puts).await
    }
}

/// Fails unless the registry took what was sent to be published, with `good`.
/// A no to that is not a no to the credential alone: a key publishes under one
/// namespace, and a registry refuses what it blocked or took down.
fn taken(answer: Answer, good: u16) -> Result<Answer, Refusal> {
    match answer.status {
        401 | 403 => Err(NOT_LET),
        410 => Err(NOT_TAKEN),
        _ => answer.expect(&[good]),
    }
}

/// What a registry's no to something that is only read comes to for whoever
/// publishes: the same no, in a publisher's words.
fn of_publishing(why: Refusal) -> Refusal {
    match why {
        why if why == REFUSED => NOT_LET,
        why if why == TAKEN_DOWN => NOT_TAKEN,
        why => why,
    }
}

/// How long to wait before asking again, where `answer` says that the registry
/// is not ready: as long as it names, within a second and five.
fn waits(answer: &Answer) -> Option<Duration> {
    matches!(answer.status, 408 | 429 | 500..=599).then(|| {
        let named = answer.header("retry-after").and_then(|it| it.parse().ok());
        named.map_or(ASKED_AGAIN, |seconds: u64| {
            Duration::from_secs(seconds.clamp(1, 5))
        })
    })
}

/// What a registry sent for a part of an image, and nobody checked yet.
struct Layer {
    part: Part,
    bytes: Vec<u8>,
}

impl Layer {
    /// Its bytes, if they are the part's.
    fn checked(self) -> Result<Vec<u8>, Refusal> {
        (Part::to(&self.bytes) == self.part)
            .then_some(self.bytes)
            .ok_or(NOT_WHAT_IT_SAYS)
    }
}

/// A version as a tag: a tag has no `+`.
fn tag(version: &str) -> String {
    version.replace('+', "_")
}

/// Where a call about `entry` goes.
async fn place<O: Operation<Args: Sync>>(
    core: &Core,
    call: &Arc<Admitted<O>>,
    entry: &EntryRef,
    asked: Option<String>,
) -> Result<Place, Refusal> {
    if entry.namespace() == LOCAL {
        return Err(NEVER_LOCAL);
    }
    let (call, namespace) = (call.clone(), entry.namespace().to_owned());
    let placed = core.store().read(move |tx| {
        let (own, _) = super::own(&tx.athanor(&call.enter(tx)?))?;
        let (home, _) = super::defaults(&tx.home())?;
        super::place(&own, &home, &namespace, asked.as_deref())
    });
    placed.await
}

impl Place {
    /// It, as a person is asked whether something may be sent there.
    fn asked(&self) -> Registry {
        Registry {
            address: self.address.to_string(),
            credential: self.credential,
        }
    }
}

/// A version that came from a registry.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Pulled {
    /// At its version.
    pub entry: EntryRef,
    pub registry: String,
    /// Of its image manifest.
    pub digest: Digest,
    /// Whether its namespace is held to a signer, who signed it.
    pub signed: bool,
}

/// Gets a version, checks all of it and stores it.
pub(crate) async fn pull(
    core: &Arc<Core>,
    op: Admitted<EntryPull>,
) -> Result<Acted<Pulled>, Refusal> {
    let _open = core.pulls.open(op.person())?;
    let op = Arc::new(op);
    let asked = op.args().entry.clone();
    let place = place(core, &op, &asked, op.args().registry.clone()).await?;
    let version = match asked.version() {
        Some(version) => Fact::written("Version", version),
        None => Fact::said("Version", "The latest release it has"),
    };
    let asks = about(&asked, Some(place.asked()), asked.version(), vec![version])?;
    if let Some(card) = goes_out(core, &op, asks).await? {
        return Ok(Acted::Asked(card));
    }
    let there = Repository::new(core, &op, &place, &asked).await?;
    let version = match asked.version() {
        Some(version) => version.to_owned(),
        None => there.latest().await?,
    };
    let entry = format!("{}:{version}", asked.unversioned());
    let entry = EntryRef::parse(&entry).map_err(|_| ANSWER_UNKNOWN)?;
    let digest = there.resolve(&version).await?.ok_or(NOT_THERE)?;
    let image = Image::read(entry.kind, &there.manifest(digest).await?)?;
    let signature = match &place.signer {
        None => None,
        Some(signer) => {
            let (bundles, is_any_unread) = there.signatures(digest).await?;
            // A signature that does not read is as one of another key: nothing
            // it says of itself is believed.
            let mut refused = if is_any_unread { NOT_SIGNED } else { UNSIGNED };
            let mut good = None;
            for bundle in bundles {
                match signer.verify(&bundle, digest) {
                    Ok(()) => good = String::from_utf8(bundle).ok(),
                    Err(why) => refused = why,
                }
            }
            Some(good.ok_or(refused)?)
        }
    };
    let config = there.part(image.config, MAX_MANIFEST_BYTES).await?;
    let manifest = Manifest::read(&entry, &config)?;
    // Given back once what comes was gone through, though whoever asked may be
    // gone before.
    let taken = core.takes(op.person()).await?;
    let version = match image.reagent {
        None if entry.kind == EntryKind::Scroll => {
            let most = SCROLL_BOUNDS.archive();
            let packed = there.layer(image.content, most).await?;
            let checks = move || {
                let _taken = taken;
                let files = bundle::unpack(&packed.checked()?, most)?;
                let content = Content::Scroll(bundle::read(&files, SCROLL_BOUNDS)?);
                Version::of(manifest, content)
            };
            core.computes(checks).await?
        }
        None => {
            let most = TINCTURE_BOUNDS.archive();
            let packed = there.layer(image.content, TINCTURE_BOUNDS.bytes).await?;
            let checks = move || {
                let _taken = taken;
                let files = bundle::unpack(&packed.checked()?, most)?;
                let content = Content::Tincture(tincture_files(&files)?);
                Version::of(manifest, content)
            };
            core.computes(checks).await?
        }
        Some((functions, wit)) => {
            let functions = there.layer(functions, MAX_FUNCTIONS_BYTES).await?;
            let wit = there.layer(wit, WIT_BOUNDS.bytes).await?;
            let component = there.layer(image.content, MAX_REAGENT_BYTES).await?;
            let checks = move || {
                let _taken = taken;
                let (functions, component) = (functions.checked()?, component.checked()?);
                let wit = bundle::unpack(&wit.checked()?, WIT_BOUNDS.archive())?;
                let wit = bundle::read(&wit, WIT_BOUNDS)?;
                let version = Version::of(manifest, Content::Reagent { component, wit })?;
                // What its publisher says it does is what its bytes do.
                let made = version.functions.as_ref().ok_or(CORRUPT)?;
                component::same_functions(&functions, made)?;
                Ok(version)
            };
            core.computes(checks).await?
        }
    };
    let provenance = Provenance::Pulled {
        registry: there.client.address.to_string(),
        repository: there.name.clone(),
        digest,
        signature,
        signer: place.signer.as_ref().map(Signer::key),
    };
    let pulled = Pulled {
        entry,
        registry: there.client.address.to_string(),
        digest,
        signed: place.signer.is_some(),
    };
    let version = Arc::new(version);
    let found = core.store().read({
        let (op, version) = (op.clone(), version.clone());
        move |tx| {
            let grant = op.enter(tx)?;
            let rows = tx.athanor(&grant);
            // It may be told that this version is stored already, or is another.
            has_read(&op, &drew_on(&rows, &version.manifest.entry)?);
            let has = rows::holds(&rows, &version)?;
            Ok::<_, Refusal>((grant.athanor(), has))
        }
    });
    let (athanor, has) = found.await?;
    // What they have already takes no room.
    if has {
        return Ok(Acted::Done(pulled));
    }
    let staged = core.stage_version(athanor, &version, provenance).await?;
    let chosen = place.chosen();
    let stored = core.store().write(Lane::Normal, move |tx| {
        let rows = tx.athanor(&op.enter(tx)?);
        // Whose key it had to be signed by was asked before the first request
        // and as each went. It is asked once more where the version is kept.
        super::chosen_as_kept(tx, &rows, &chosen)?;
        // The same, of what came meanwhile.
        has_read(&op, &drew_on(&rows, &version.manifest.entry)?);
        // Which one it is was chosen from whatever a turn has read.
        let read = op.read_scopes(tx)?;
        rows::store(&rows, &version, staged, &read)
    });
    stored.await?;
    Ok(Acted::Done(pulled))
}

/// What publishing a version would make public, and where: nothing was sent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Released {
    pub entry: EntryRef,
    pub registry: String,
    /// Of the image manifest it would have: what its namespace signs.
    pub digest: Digest,
    /// Whether its namespace has to sign it first.
    pub to_sign: bool,
}

/// What was published, and where.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Published {
    pub entry: EntryRef,
    pub registry: String,
    pub digest: Digest,
    /// Whether this call put its signature beside it. One that is there from
    /// a call before is not said.
    pub signed: bool,
}

/// The parts of a version's image, each beside what it hashes to, and the image
/// itself.
struct Release {
    parts: Vec<(Digest, Vec<u8>)>,
    image: Vec<u8>,
}

fn release(held: &rows::Held, artifact: Vec<u8>) -> Result<Release, Refusal> {
    let entry = &held.manifest.entry;
    let config = held.manifest.canonical.clone().into_bytes();
    let (parts, image) = match entry.kind {
        EntryKind::Tincture | EntryKind::Scroll => {
            let content = bundle::pack(&artifact)?;
            let image = Image {
                config: Part::to(&config),
                content: Part::to(&content),
                reagent: None,
            };
            let parts = vec![
                (image.config.digest, config),
                (image.content.digest, content),
            ];
            (parts, image)
        }
        EntryKind::Reagent => {
            let functions = held.functions.clone().ok_or(CORRUPT)?.into_bytes();
            let wit = held.wit.as_deref().and_then(wit_files).ok_or(CORRUPT)?;
            let wit = bundle::pack(&bundle::write(&wit))?;
            let made = (Part::to(&functions), Part::to(&wit));
            let image = Image {
                config: Part::to(&config),
                content: Part::to(&artifact),
                reagent: Some(made),
            };
            let parts = vec![
                (image.config.digest, config),
                (image.content.digest, artifact),
                (made.0.digest, functions),
                (made.1.digest, wit),
            ];
            (parts, image)
        }
    };
    let image = image.write(entry, &held.manifest.description)?;
    Ok(Release { parts, image })
}

/// The release of `entry`, a version its person built or forked, and where it
/// would go: `asked` for, or where its namespace does. Nothing is sent.
async fn released<O: Operation<Args: Sync>>(
    core: &Arc<Core>,
    op: &Arc<Admitted<O>>,
    entry: &EntryRef,
    asked: Option<String>,
) -> Result<(Place, Release), Refusal> {
    let version = entry.version().ok_or(NO_VERSION)?;
    if entry.namespace() == LOCAL {
        return Err(NEVER_LOCAL);
    }
    // A tag has no `+`, and a registry takes no tag that is not a version.
    if version.contains('+') {
        return Err(BUILD_VERSION);
    }
    let read = core.store().read({
        let (core, op, entry) = (core.clone(), op.clone(), entry.clone());
        move |tx| {
            let rows = tx.athanor(&op.enter(tx)?);
            let held = core.held_for(&op, &rows, &entry)?;
            let blob = held.blob(&rows);
            Ok::<_, Refusal>((held, blob))
        }
    });
    let (held, blob) = read.await?;
    if !publishable(&held) {
        return Err(NOT_YOURS);
    }
    let place = place(core, op, entry, asked).await?;
    // Nobody publishes without saying who they are.
    if place.credential.is_none() {
        return Err(NO_CREDENTIAL);
    }
    let released = core.opens(&blob, move |artifact| release(&held, artifact));
    Ok((place, released.await?))
}

/// What `entry.publish` would make public of a version, and where, for whoever
/// is about to agree to it.
pub(crate) async fn would_release<O: Operation<Args: Sync>>(
    core: &Arc<Core>,
    op: &Arc<Admitted<O>>,
    entry: &EntryRef,
    asked: Option<String>,
) -> Result<Released, Refusal> {
    let (place, release) = released(core, op, entry, asked).await?;
    Ok(Released {
        entry: entry.clone(),
        registry: place.address.to_string(),
        digest: Digest::of(&release.image),
        to_sign: place.signer.is_some(),
    })
}

/// Publishes a version its person built or forked, the release of the digest
/// they agreed to and no other, signed where its namespace is held to a key.
/// Its person signed for it; of a turn's they are asked once everything about
/// it is so.
pub(crate) async fn publish(
    core: &Arc<Core>,
    op: Admitted<EntryPublish>,
) -> Result<Acted<Published>, Refusal> {
    let _open = core.pulls.open(op.person())?;
    let op = Arc::new(op);
    let entry = op.args().entry.clone();
    let asked = Address::parse(&op.args().registry)?.to_string();
    let (place, Release { parts, image }) = released(core, &op, &entry, Some(asked)).await?;
    let version = entry.version().ok_or(NO_VERSION)?.to_owned();
    let digest = Digest::of(&image);
    let registry = place.address.to_string();
    // Their yes is to the very release they were shown.
    if op.args().digest != digest.to_string() {
        return Err(NOT_AS_SHOWN);
    }
    // And to whether it goes signed, which their card said by whether a
    // signature came: one does exactly where its namespace is held to a key.
    let signature = op.args().signature.clone().map(String::into_bytes);
    match &place.signer {
        Some(signer) => signer.verify(signature.as_deref().ok_or(UNSIGNED)?, digest)?,
        // What is put beside a release is its signature, and one that nobody
        // here could check is none.
        None if signature.is_some() => return Err(UNASKED),
        None => {}
    }
    // It is told to the registry as a bundle of one version, whoever checks it.
    if signature
        .as_deref()
        .is_some_and(|it| !is_published_as(it, BUNDLE))
    {
        return Err(BUNDLE_VERSION);
    }
    let mut facts = vec![
        Fact::written("Version", &version),
        Fact::said("Digest", digest),
    ];
    if signature.is_some() {
        facts.push(Fact::said("Signature", "Valid, and published with it"));
    }
    let said = (&version, digest, signature.as_deref().map(Digest::of));
    let asks = about(&entry, Some(place.asked()), said, facts)?;
    if let Some(card) = goes_out(core, &op, asks).await? {
        return Ok(Acted::Asked(card));
    }
    // A person signed for this very call. Everything here that could refuse it
    // has: the signature is used up before anything is sent, and what is sent
    // is not sent twice for one.
    if op.execution().is_none() {
        let signed = op.clone();
        let used = core.store().write(Lane::Normal, move |tx| {
            signed.consume_confirmation(tx).map(drop)
        });
        used.await?;
    }
    let there = Repository::new(core, &op, &place, &entry).await?;
    // Where a signature would be found by nobody, the release it signs is not
    // made public either: the registry keeps a list of what refers to it, and
    // what it answers is such a list.
    if signature.is_some() {
        // A registry knows no repository that nothing was put in, and has no
        // list for one. So the empty part of a signature, which says nothing
        // of the release, goes there first.
        let empty = EMPTY_BYTES.to_vec();
        there.push(Digest::of(&empty), empty).await?;
        let listed = there.referrers(digest).await.map_err(of_publishing)?;
        if listed.is_none_or(|it| oci::signatures(&it, MAX_SIGNATURES).is_none()) {
            return Err(KEEPS_NO_SIGNATURES);
        }
    }
    match there.resolve(&version).await.map_err(of_publishing)? {
        Some(there) if there != digest => return Err(TAKEN),
        Some(_) => {}
        None => {
            for (digest, part) in parts {
                there.push(digest, part).await?;
            }
            there.releases(&version, image.clone()).await?;
        }
    }
    let signed = signature.is_some();
    if let Some(bundle) = signature {
        there.signs(&version, &image, bundle).await?;
    }
    Ok(Acted::Done(Published {
        entry,
        registry,
        digest,
        signed,
    }))
}

/// What the same call came to before, which the Gate says was answered and
/// not refused: its person's is public as they agreed to it, with its
/// signature where one came. A turn's may have had its person asked instead,
/// and which of the two it was is kept nowhere.
pub(crate) fn published(op: &Repeat<EntryPublish>) -> Result<Published, Refusal> {
    if op.is_by_a_turn() {
        return Err(Repeat::<EntryPublish>::unanswerable());
    }
    let args = op.args();
    Ok(Published {
        entry: args.entry.clone(),
        registry: Address::parse(&args.registry)?.to_string(),
        digest: Digest::parse(&args.digest).map_err(|_| Repeat::<EntryPublish>::unanswerable())?,
        signed: args.signature.is_some(),
    })
}
