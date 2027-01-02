// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Pulling from a registry and publishing to one, through a teller that
//! answers as the registry would. What the teller was asked is what would
//! have gone out.

use std::collections::HashMap;

use compendium::Provenance;
use compendium::ops::entry::Content;
use compendium::ops::registry::{Kind, Namespace, Published, Registry, Standing};
use compendium::ops::{
    EntryHandlers, EntryInspect, EntryInspectAnswer, EntryInspectArgs, EntryPublish,
    EntryPublishAnswer, EntryPublishArgs, EntryPull, EntryPullAnswer, EntryPullArgs, RegistryAdd,
    RegistryAddAnswer, RegistryAddArgs, RegistryDefaults, RegistryDefaultsAnswer,
    RegistryDefaultsArgs, RegistryHandlers, RegistryInspect, RegistryInspectAnswer,
    RegistryInspectArgs, RegistryOffer, RegistryOfferAnswer, RegistryOfferArgs, RegistrySearch,
    RegistrySearchAnswer, RegistrySearchArgs, RegistrySet, RegistrySetAnswer, RegistrySetArgs,
};
use compendium::testkit::FakeBuilds;
use prima::dest::Method;
use prima::digest::Digest;
use prima::placement::Placement;
use prima::teller::{Answer, CredentialKind, Job};
use prima::{Class, EntryId, EntryRef, Refusal, RunId};
use sanctum::testing::{Asked, FakeCustody, Outside, athanor_of};

use crate::entries::At;
use crate::seed::release;
use crate::support::{Home, done, entry, me};

/// An address of the Internet's own, so that no name is looked up.
pub const AT: &str = "https://203.0.113.7:5000";
pub const OF: &str = "/v2/alice/r/weather";

pub fn credential() -> EntryId {
    EntryId::mint(1, [7; 10])
}

/// A registry that holds manifests and blobs by what they hash to.
#[derive(Clone, Default)]
pub struct Shelf {
    tags: HashMap<String, Digest>,
    held: HashMap<Digest, Vec<u8>>,
}

impl Shelf {
    /// What a home published there, by what its teller was asked to send.
    fn of(asked: &[Asked]) -> Self {
        let mut shelf = Self::default();
        for (job, body) in asked {
            let Job::Send { head, .. } = job else {
                continue;
            };
            if head.method != Method::Put {
                continue;
            }
            let digest = Digest::of(body);
            shelf.held.insert(digest, body.clone());
            if let Some((_, tag)) = head.url.split_once("/manifests/") {
                shelf.tags.insert(tag.to_owned(), digest);
            }
        }
        shelf
    }

    fn tag(&self, tag: &str) -> Digest {
        self.tags[tag]
    }

    /// From here on it sends other bytes for `part`, as many as there were.
    pub fn lies(&mut self, part: Digest) {
        self.held.get_mut(&part).unwrap()[0] ^= 1;
    }

    /// Everything a pull of `tag` asks for, in its order.
    pub fn pull(&self, custody: FakeCustody, tag: &str, more: &[Digest]) -> FakeCustody {
        let image = self.tag(tag);
        let mut script = custody.answers(Ok(head(200, &[("Docker-Content-Digest", &image)])));
        let held = &self.held[&image];
        script = script.answers_with(Ok(head(200, &[])), vec![held.clone()]);
        self.sends(script, more)
    }

    /// What it answers to whoever asks for each of `more`, in that order.
    pub fn sends(&self, mut script: FakeCustody, more: &[Digest]) -> FakeCustody {
        for digest in more {
            // In two pieces, as a socket brings them.
            let (one, two) = self.held[digest].split_at(self.held[digest].len() / 2);
            let pieces = vec![one.to_vec(), two.to_vec()];
            script = script.answers_with(Ok(head(200, &[])), pieces);
        }
        script
    }

    /// The same, where the registry is asked without a credential.
    pub fn gives(&self, outside: &Outside, tag: &str) {
        let image = self.tag(tag);
        let named = ("docker-content-digest".to_owned(), image.to_string());
        outside.answers(200, vec![named], Vec::new());
        for digest in std::iter::once(image).chain(self.parts(tag)) {
            let (one, two) = self.held[&digest].split_at(self.held[&digest].len() / 2);
            outside.answers(200, Vec::new(), vec![one.to_vec(), two.to_vec()]);
        }
    }

    /// The same, with the last part held back until that is told: every
    /// request of the pull has gone by then.
    fn gives_all_but_the_last(
        &self,
        outside: &Outside,
        tag: &str,
    ) -> tokio::sync::oneshot::Sender<()> {
        let image = self.tag(tag);
        let named = ("docker-content-digest".to_owned(), image.to_string());
        outside.answers(200, vec![named], Vec::new());
        let mut parts: Vec<Digest> = std::iter::once(image).chain(self.parts(tag)).collect();
        let last = parts.pop().unwrap();
        for digest in parts {
            outside.answers(200, Vec::new(), vec![self.held[&digest].clone()]);
        }
        outside.answers_once_with(200, Vec::new(), vec![self.held[&last].clone()])
    }

    /// The parts of the image `tag` names, in the order a pull reads them.
    pub fn parts(&self, tag: &str) -> Vec<Digest> {
        let image: serde_json::Value = serde_json::from_slice(&self.held[&self.tag(tag)]).unwrap();
        let digest =
            |of: &serde_json::Value| Digest::parse(of["digest"].as_str().unwrap()).unwrap();
        let (config, layers) = (digest(&image["config"]), &image["layers"]);
        match layers.as_array().unwrap().len() {
            1 => vec![config, digest(&layers[0])],
            _ => vec![
                config,
                digest(&layers[1]),
                digest(&layers[2]),
                digest(&layers[0]),
            ],
        }
    }
}

pub fn head(status: u16, headers: &[(&str, &dyn std::fmt::Display)]) -> Answer {
    let header =
        |(name, value): &(&str, &dyn std::fmt::Display)| ((*name).to_owned(), value.to_string());
    Answer::Head {
        status,
        headers: headers.iter().map(header).collect(),
    }
}

pub async fn settle(home: &Home, namespaces: Vec<Namespace>) -> Standing {
    uses(home, Some(credential()), namespaces).await
}

/// Its person uses the one registry, with `credential` or as anybody does.
async fn uses(home: &Home, credential: Option<EntryId>, namespaces: Vec<Namespace>) -> Standing {
    let used = vec![Registry {
        address: AT.to_owned(),
        credential,
    }];
    compendium::testkit::chooses(&home.compendium, athanor_of(me()), used.clone()).await;
    sets(home, stands(home).await.revision, used, namespaces)
        .await
        .unwrap()
}

/// What its person chose, and what holds where they chose nothing.
async fn stands(home: &Home) -> Standing {
    let call = home.admit::<RegistryInspect>(RegistryInspectArgs {}).await;
    let RegistryInspectAnswer::Registries(stands) =
        RegistryHandlers::inspect(&*home.compendium, call)
            .await
            .unwrap();
    stands
}

/// Has them be this whole, for somebody who saw them at `seen`.
async fn sets(
    home: &Home,
    seen: u64,
    registries: Vec<Registry>,
    namespaces: Vec<Namespace>,
) -> Result<Standing, Refusal> {
    let args = RegistrySetArgs {
        namespaces,
        registries,
        seen,
    };
    let call = home.admit::<RegistrySet>(args).await;
    match RegistryHandlers::set(&*home.compendium, call).await? {
        RegistrySetAnswer::Registries(stands) => Ok(stands),
        RegistrySetAnswer::Changed(_) => panic!("it was as they saw it"),
    }
}

pub fn signed_by(seed: u8) -> Vec<Namespace> {
    vec![Namespace {
        namespace: "alice".to_owned(),
        registry: AT.to_owned(),
        signer: Some(signer_of(seed)),
    }]
}

/// The public key of that number, as PEM.
fn signer_of(seed: u8) -> String {
    let key = p256::ecdsa::SigningKey::from_slice(&[seed; 32]).unwrap();
    let point = key.verifying_key().to_sec1_point(false);
    let spki = "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE";
    // Its point's first byte is the head's last: what follows is the rest.
    let der = [
        prima::b64::decode(spki).unwrap(),
        point.as_bytes()[1..].to_vec(),
    ]
    .concat();
    format!(
        "-----BEGIN PUBLIC KEY-----\n{}\n-----END PUBLIC KEY-----\n",
        prima::b64::encode(&der)
    )
}

/// A bundle by that key over what hashes to `digest`.
pub fn bundle(seed: u8, digest: Digest) -> String {
    use p256::ecdsa::signature::hazmat::PrehashSigner as _;
    let key = p256::ecdsa::SigningKey::from_slice(&[seed; 32]).unwrap();
    let signature: p256::ecdsa::Signature = key.sign_prehash(digest.as_bytes()).unwrap();
    let signature = prima::b64::encode(signature.to_der().as_bytes());
    format!(
        r#"{{"mediaType":"application/vnd.dev.sigstore.bundle.v0.3+json","messageSignature":{{"signature":"{signature}"}}}}"#
    )
}

/// A home that made `r:alice.weather:1.0.0` its own by a fork.
async fn author(custody: &FakeCustody) -> Home {
    let home = Home::with(FakeBuilds::default(), custody);
    let root = release(
        "registry",
        "weather",
        "1.0.0",
        r#","description":"Weather""#,
    );
    let shipped = compendium::Shipped::read(&root, &entry("r:local.weather:1.0.0")).unwrap();
    home.fill(athanor_of(me()), &[shipped]).await.unwrap();
    let args = compendium::ops::EntryForkArgs {
        entry: entry("r:local.weather"),
        into: entry("r:alice.weather"),
    };
    let call = home.admit::<compendium::ops::EntryFork>(args).await;
    done(home.compendium.entries().fork(call).await.unwrap());
    home
}

/// What came of publishing, or of looking at what would be published.
#[derive(Debug, PartialEq)]
pub enum Publication {
    /// Looked at: nothing was sent.
    Unpublished {
        digest: String,
        registry: String,
        to_sign: bool,
    },
    Published {
        digest: String,
        entry: EntryRef,
        registry: String,
        signed: bool,
    },
}

/// What publishing `named` would make public, and where, as its person looks
/// at it first.
async fn releases(home: &Home, named: &str) -> Result<Publication, Refusal> {
    let args = compendium::ops::EntryInspectArgs {
        entry: entry(named),
        after: None,
        digest: None,
        file: None,
        from: None,
        functions: None,
        log: None,
        release: Some(compendium::ops::entry::EntryInspectArgsRelease { registry: None }),
        webhook: None,
    };
    let call = home.admit::<compendium::ops::EntryInspect>(args).await;
    match EntryHandlers::inspect(&*home.compendium, call).await? {
        compendium::ops::EntryInspectAnswer::Release {
            digest,
            registry,
            to_sign,
            ..
        } => Ok(Publication::Unpublished {
            digest,
            registry,
            to_sign,
        }),
        _ => panic!("a release was asked for"),
    }
}

/// Looks at what publishing `named` would make public and, where it is said
/// to be `public`, publishes that, with `signature` beside it if there is one.
async fn publish(
    home: &Home,
    named: &str,
    public: bool,
    signature: Option<String>,
) -> Result<Publication, Refusal> {
    let shown = releases(home, named).await?;
    if !public {
        return Ok(shown);
    }
    let Publication::Unpublished {
        digest, registry, ..
    } = shown
    else {
        panic!("it was looked at")
    };
    let args = EntryPublishArgs {
        digest,
        entry: entry(named),
        registry,
        signature,
    };
    publishes(home, args).await
}

async fn publishes(home: &Home, args: EntryPublishArgs) -> Result<Publication, Refusal> {
    let call = home.admit::<EntryPublish>(args).await;
    match EntryHandlers::publish(&*home.compendium, call).await? {
        EntryPublishAnswer::Published {
            digest,
            entry,
            registry,
            signed,
        } => Ok(Publication::Published {
            digest,
            entry,
            registry,
            signed,
        }),
        EntryPublishAnswer::Asked { card } => panic!("{card} is asked"),
    }
}

/// Their yes is to what they were shown, and to nothing that took its place
/// meanwhile.
#[tokio::test]
async fn what_changed_since_it_was_shown_is_not_published() {
    let custody = FakeCustody::default();
    let home = author(&custody).await;
    settle(&home, Vec::new()).await;
    let named = "r:alice.weather:1.0.0";
    let shown = publish(&home, named, false, None).await.unwrap();
    let Publication::Unpublished { digest, .. } = shown else {
        panic!("nobody said it is to be public")
    };
    let says = |digest: String| EntryPublishArgs {
        digest,
        entry: entry(named),
        registry: AT.to_owned(),
        signature: None,
    };
    let reason =
        |came: Result<Publication, Refusal>| came.map(drop).unwrap_err().reason.as_str().to_owned();
    // Another digest than the release's is no yes to it.
    let other = format!("sha256:{}", "0".repeat(64));
    assert_eq!(
        reason(publishes(&home, says(other)).await),
        "release_changed"
    );

    // The fork goes, and another of its name takes its place.
    let args = compendium::ops::EntryRemoveArgs {
        entry: entry("r:alice.weather"),
    };
    let call = home.admit::<compendium::ops::EntryRemove>(args).await;
    done(home.compendium.entries().remove(call).await.unwrap());
    let root = release("another", "other", "1.0.0", "");
    let shipped = compendium::Shipped::read(&root, &entry("r:local.other:1.0.0")).unwrap();
    home.fill(athanor_of(me()), &[shipped]).await.unwrap();
    let args = compendium::ops::EntryForkArgs {
        entry: entry("r:local.other"),
        into: entry("r:alice.weather"),
    };
    let call = home.admit::<compendium::ops::EntryFork>(args).await;
    done(home.compendium.entries().fork(call).await.unwrap());
    let came = publishes(&home, says(digest)).await;
    assert_eq!(reason(came), "release_changed");
    assert!(custody.asked().is_empty(), "nothing left the home");
}

/// What a version was built with says nothing of whether it is a release.
#[tokio::test]
async fn the_latest_release_is_asked_for_however_it_was_built() {
    for (tags, expected) in [
        (
            r#"["1.0.0","2.0.0_build-one","3.0.0-rc.1"]"#,
            "2.0.0_build-one",
        ),
        (
            r#"["1.0.0-rc.1","1.0.0-rc.2_build-one"]"#,
            "1.0.0-rc.2_build-one",
        ),
        (r#"["1.0.0_a-b","1.0.1"]"#, "1.0.1"),
    ] {
        let list = format!(r#"{{"name":"alice/r/weather","tags":{tags}}}"#);
        let custody = FakeCustody::default()
            .answers_with(Ok(head(200, &[])), vec![list.into_bytes()])
            .answers(Ok(head(404, &[])));
        let home = Home::with(FakeBuilds::default(), &custody);
        settle(&home, Vec::new()).await;
        pull(&home, "r:alice.weather").await.map(drop).unwrap_err();
        let asked = custody.asked();
        let (Job::Send { head, .. }, _) = asked.last().unwrap() else {
            panic!("a request")
        };
        assert_eq!(head.url, format!("{AT}{OF}/manifests/{expected}"));
    }
}

pub async fn pull(home: &Home, named: &str) -> Result<EntryPullAnswer, Refusal> {
    pull_as(home, &home.me, named).await
}

pub async fn pull_as(
    home: &Home,
    caller: &sanctum::Caller,
    named: &str,
) -> Result<EntryPullAnswer, Refusal> {
    let args = EntryPullArgs {
        entry: entry(named),
        registry: None,
    };
    let call = home.admit_as::<EntryPull>(caller, args).await;
    EntryHandlers::pull(&*home.compendium, call).await
}

/// What the page of `named` says of where its one version is from: the digest
/// its maker published it under, and whether that was signed.
async fn from_a_registry(home: &Home, named: &str) -> Option<(String, bool)> {
    let args = EntryInspectArgs {
        entry: entry(named),
        after: None,
        digest: None,
        file: None,
        from: None,
        functions: None,
        log: None,
        release: None,
        webhook: None,
    };
    let call = home.admit::<EntryInspect>(args).await;
    let read = EntryHandlers::inspect(&*home.compendium, call).await;
    let EntryInspectAnswer::Entry {
        described,
        versions,
        ..
    } = read.unwrap()
    else {
        panic!("an entry")
    };
    let [version] = &versions[..] else {
        panic!("one version")
    };
    // The version that is looked at says it itself, wherever it stands among
    // the others and whether or not the list has it.
    assert!(described.unwrap().pulled == version.pulled);
    let pulled = version.pulled.as_ref()?;
    assert_ne!(pulled.digest, version.digest);
    Some((pulled.digest.clone(), pulled.signed))
}

/// Answers a push of `parts` new blobs and the manifest under its tag.
pub fn takes(custody: FakeCustody, parts: usize) -> FakeCustody {
    let blobs = (0..parts).fold(custody, |custody, _| {
        custody
            .answers(Ok(head(404, &[])))
            .answers(Ok(head(
                202,
                &[("Location", &format!("{OF}/blobs/uploads/1?s=2"))],
            )))
            .answers(Ok(head(201, &[])))
    });
    blobs.answers(Ok(head(201, &[])))
}

/// What `r:alice.weather:1.0.0` is once it is published, unsigned.
pub async fn published() -> (Shelf, String) {
    let custody = takes(FakeCustody::default().answers(Ok(head(404, &[]))), 4);
    let home = author(&custody).await;
    settle(&home, Vec::new()).await;
    let answer = publish(&home, "r:alice.weather:1.0.0", true, None)
        .await
        .unwrap();
    let Publication::Published { digest, .. } = answer else {
        panic!("it was said to be public")
    };
    (Shelf::of(&custody.asked()), digest)
}

#[tokio::test]
async fn a_version_is_public_once_its_person_said_so_knowing_it() {
    let custody = FakeCustody::default();
    let home = author(&custody).await;
    settle(&home, Vec::new()).await;
    let asked = publish(&home, "r:alice.weather:1.0.0", false, None)
        .await
        .unwrap();
    let Publication::Unpublished {
        digest,
        registry,
        to_sign,
    } = asked
    else {
        panic!("nobody said it is to be public")
    };
    assert!(!to_sign);
    assert_eq!(registry, AT);
    assert!(custody.asked().is_empty(), "nothing left the home");

    // What was shown is what is published, byte for byte.
    let custody = takes(custody.answers(Ok(head(404, &[]))), 4);
    let answer = publish(&home, "r:alice.weather:1.0.0", true, None)
        .await
        .unwrap();
    let there = Publication::Published {
        digest: digest.clone(),
        entry: entry("r:alice.weather:1.0.0"),
        registry: AT.to_owned(),
        signed: false,
    };
    assert!(answer == there);
    let shelf = Shelf::of(&custody.asked());
    assert_eq!(shelf.tag("1.0.0").to_string(), digest);

    for (job, _) in custody.asked() {
        let Job::Send {
            head,
            binding,
            address,
            ..
        } = job
        else {
            panic!("a request")
        };
        // Each carries the credential its person keeps there, placed by the
        // teller, and the home wrote no token of its own.
        assert!(head.url.starts_with(&format!("{AT}{OF}/")), "{}", head.url);
        assert_eq!(address.to_string(), "203.0.113.7:5000");
        assert_eq!(
            (binding.entry, binding.kind),
            (credential(), CredentialKind::Registry)
        );
        let placement = binding.placement.as_ref().map(Placement::as_str);
        assert_eq!(placement, Some("authorization: Bearer {}"));
        assert!(!head.headers.iter().any(|(name, _)| name == "authorization"));
    }
    // It is there: the same again sends nothing, and another version under
    // its name is refused.
    let at = Digest::parse(&digest).unwrap();
    let custody = custody.answers(Ok(head(200, &[("docker-content-digest", &at)])));
    assert!(
        publish(&home, "r:alice.weather:1.0.0", true, None)
            .await
            .unwrap()
            == there
    );
    let other = Digest::of(b"another");
    let _custody = custody.answers(Ok(head(200, &[("docker-content-digest", &other)])));
    let taken = publish(&home, "r:alice.weather:1.0.0", true, None)
        .await
        .map(drop);
    assert_eq!(taken.unwrap_err().reason.as_str(), "version_published");
}

#[tokio::test]
async fn what_is_local_or_somebody_elses_is_not_published() {
    let custody = FakeCustody::default();
    let home = author(&custody).await;
    settle(&home, Vec::new()).await;
    let refused = async |named: &str| {
        let refused = publish(&home, named, true, None)
            .await
            .map(drop)
            .unwrap_err();
        refused.reason.as_str().to_owned()
    };
    assert_eq!(refused("r:local.weather:1.0.0").await, "local_stays_home");
    assert_eq!(refused("r:alice.weather").await, "version_missing");
    assert_eq!(refused("r:alice.gone:1.0.0").await, "entry_not_found");
    assert_eq!(
        pull(&home, "r:local.http:2.0.4")
            .await
            .map(drop)
            .unwrap_err()
            .reason
            .as_str(),
        "local_stays_home"
    );

    // One that was pulled is its publisher's to publish.
    let (shelf, _) = published().await;
    let custody = shelf.pull(FakeCustody::default(), "1.0.0", &shelf.parts("1.0.0"));
    let other = Home::with(FakeBuilds::default(), &custody);
    settle(&other, Vec::new()).await;
    pull(&other, "r:alice.weather:1.0.0").await.unwrap();
    let theirs = publish(&other, "r:alice.weather:1.0.0", true, None)
        .await
        .map(drop);
    assert_eq!(theirs.unwrap_err().reason.as_str(), "not_yours_to_publish");
}

#[tokio::test]
async fn what_was_published_is_pulled_into_another_home_whole() {
    let (shelf, digest) = published().await;
    let tags = br#"{"name":"alice/r/weather","tags":["0.9.0","1.0.0","1.1.0-rc.1","latest"]}"#;
    let custody = FakeCustody::default().answers_with(Ok(head(200, &[])), vec![tags.to_vec()]);
    let custody = shelf.pull(custody, "1.0.0", &shelf.parts("1.0.0"));
    let home = Home::with(FakeBuilds::default(), &custody);
    settle(&home, Vec::new()).await;
    // Without a version it is the latest release, and no candidate for one.
    let pulled = pull(&home, "r:alice.weather").await.unwrap();
    let expected = EntryPullAnswer::Pulled {
        digest: digest.clone(),
        entry: entry("r:alice.weather:1.0.0"),
        registry: AT.to_owned(),
        signed: false,
    };
    assert!(pulled == expected);
    // It is found by the digest its maker published, which is not that of what
    // is stored here.
    let kept = from_a_registry(&home, "r:alice.weather:1.0.0").await;
    assert!(kept == Some((digest.clone(), false)));
    let read = home.read(athanor_of(me()), |compendium, rows| {
        let entries = compendium.entries();
        assert!(entries.runnable(rows, &entry("r:alice.weather")).is_err());
        entries.inspect(rows, &entry("r:alice.weather:1.0.0"))
    });
    let view = read.await.unwrap();
    assert_eq!(view.description, "Weather");
    let Provenance::Pulled {
        registry,
        repository,
        digest: from,
        signature,
        signer,
    } = view.provenance
    else {
        panic!("it was pulled")
    };
    assert_eq!(
        (registry.as_str(), repository.as_str()),
        (AT, "alice/r/weather")
    );
    assert_eq!((from.to_string(), signature, signer), (digest, None, None));
}

/// What a registry gives to anybody is got from it with no credential, and
/// no teller has anything to do with it.
#[tokio::test]
async fn what_is_public_is_pulled_without_a_credential() {
    let (shelf, digest) = published().await;
    let custody = FakeCustody::default();
    let home = Home::with(FakeBuilds::default(), &custody);
    uses(&home, None, Vec::new()).await;
    shelf.gives(&home.outside, "1.0.0");
    let pulled = pull(&home, "r:alice.weather:1.0.0").await.unwrap();
    let expected = EntryPullAnswer::Pulled {
        digest,
        entry: entry("r:alice.weather:1.0.0"),
        registry: AT.to_owned(),
        signed: false,
    };
    assert!(pulled == expected);
    assert!(custody.asked().is_empty());
    let sent = home.outside.sent();
    assert_eq!(sent.len(), 2 + shelf.parts("1.0.0").len());
    for request in sent {
        let head = request.head;
        assert!(matches!(head.method, Method::Get | Method::Head));
        assert!(head.url.starts_with(&format!("{AT}{OF}/")), "{}", head.url);
        assert_eq!(request.address.to_string(), "203.0.113.7:5000");
        assert!(head.headers.iter().all(|(name, _)| name == "accept"));
    }

    // A registry that asks who it is says so, and that is what its person is
    // told to mend.
    for (status, reason) in [
        (401, "registry_credential_missing"),
        (403, "registry_credential_missing"),
        (404, "registry_has_none"),
        (410, "registry_took_down"),
        (503, "registry_unavailable"),
        (307, "registry_answer_unknown"),
    ] {
        home.outside.answers(status, Vec::new(), Vec::new());
        let refused = pull(&home, "r:alice.weather:2.0.0").await.map(drop);
        assert_eq!(refused.unwrap_err().reason.as_str(), reason, "{status}");
    }
    // Nobody there, or nobody who said what became of it: it is only read,
    // and may be asked for again.
    for class in [Class::Unavailable, Class::Uncertain] {
        let why = Refusal::new(class, prima::Reason::new("outside"), "It did not come.");
        home.outside.refuses(why);
        let refused = pull(&home, "r:alice.weather:2.0.0").await.map(drop);
        assert_eq!(refused.unwrap_err().reason.as_str(), "registry_unavailable");
    }
}

/// A manifest spans what one may, by either way it comes, and is read no
/// further.
#[tokio::test]
async fn a_manifest_is_read_as_far_as_one_may_span() {
    const MOST: usize = 256 * 1024;
    for (spans, reason) in [
        (MOST, "registry_image_invalid"),
        (MOST + 1, "registry_answer_unknown"),
    ] {
        let manifest = vec![b' '; spans];
        let named = Digest::of(&manifest);
        // As a socket brings them.
        let pieces: Vec<_> = manifest.chunks(16 * 1024).map(<[u8]>::to_vec).collect();
        for with in [None, Some(credential())] {
            let custody = FakeCustody::default()
                .answers(Ok(head(200, &[("docker-content-digest", &named)])))
                .answers_with(Ok(head(200, &[])), pieces.clone());
            let home = Home::with(FakeBuilds::default(), &custody);
            uses(&home, with, Vec::new()).await;
            let tag = ("docker-content-digest".to_owned(), named.to_string());
            home.outside.answers(200, vec![tag], Vec::new());
            home.outside
                .answers(200, Vec::new(), vec![manifest.clone()]);
            let refused = pull(&home, "r:alice.weather:1.0.0").await.map(drop);
            let refused = refused.unwrap_err();
            assert_eq!(refused.reason.as_str(), reason, "{spans} {with:?}");
        }
    }
}

/// What is said of a registry that gave no whole answer is the same by either
/// way it is asked, before its answer begins and once it has.
#[tokio::test]
async fn an_answer_that_does_not_come_whole_is_said_to_be_the_registrys() {
    use sanctum::outward::ELSEWHERE;
    let named = Digest::of(b"a manifest");
    let tag = ("docker-content-digest".to_owned(), named.to_string());
    // Its manifest begins, and breaks off or goes silent for too long.
    let home = Home::new();
    uses(&home, None, Vec::new()).await;
    let gets = async |home: &Home| {
        let refused = pull(home, "r:alice.weather:1.0.0").await;
        refused.map(drop).unwrap_err().reason.as_str().to_owned()
    };
    home.outside.answers(200, vec![tag], Vec::new());
    home.outside.breaks_off(200, vec![b"{".to_vec()]);
    assert_eq!(gets(&home).await, "registry_unavailable");
    // The home sends nothing there, which its operator can mend.
    home.outside.refuses(ELSEWHERE);
    assert_eq!(gets(&home).await, "registry_address_refused");

    let of = |class, reason| Refusal::new(class, prima::Reason::new(reason), "So it is.");
    for (why, reason) in [
        (
            of(Class::Uncertain, "send_uncertain"),
            "registry_unavailable",
        ),
        (of(Class::Timeout, "send_timeout"), "registry_unavailable"),
        (
            of(Class::Forbidden, "address_refused"),
            "registry_address_refused",
        ),
        (
            of(Class::InvalidArgument, "too_large"),
            "registry_answer_unknown",
        ),
        (sanctum::ANSWER_UNMASKABLE, "registry_answer_unknown"),
        // The home's own teller is down: no registry is blamed for it.
        (
            of(Class::Unavailable, "credentials_unavailable"),
            "credentials_unavailable",
        ),
    ] {
        let custody = FakeCustody::default().answers(Err(why));
        let home = Home::with(FakeBuilds::default(), &custody);
        settle(&home, Vec::new()).await;
        assert_eq!(gets(&home).await, reason);
    }
    // By the teller too, a manifest that goes on for longer than is passed on.
    let custody = FakeCustody::default()
        .answers(Ok(head(200, &[("docker-content-digest", &named)])))
        .answers_with(Ok(head(200, &[])), vec![vec![b' '; 16 * 1024]; 40]);
    let home = Home::with(FakeBuilds::default(), &custody);
    settle(&home, Vec::new()).await;
    assert_eq!(gets(&home).await, "registry_answer_unknown");
}

/// Each request is let out by what is chosen as it goes. A registry that is
/// taken away while a pull of it is under way is asked nothing more, and so
/// is one that was given a credential meanwhile.
#[tokio::test]
async fn a_pull_goes_on_only_by_what_is_still_chosen() {
    let (shelf, _) = published().await;
    let kept = Registry {
        address: AT.to_owned(),
        credential: Some(credential()),
    };
    for (now, reason) in [
        (Vec::new(), "registry_not_chosen"),
        (vec![kept], "registry_changed"),
    ] {
        let custody = FakeCustody::default();
        let home = Home::with(FakeBuilds::default(), &custody);
        uses(&home, None, Vec::new()).await;
        let tag = shelf.tag("1.0.0").to_string();
        let tag = ("docker-content-digest".to_owned(), tag);
        let comes = home.outside.answers_once(200, vec![tag]);
        let changes = async {
            while home.outside.sent().is_empty() {
                tokio::task::yield_now().await;
            }
            compendium::testkit::chooses(&home.compendium, athanor_of(me()), now).await;
            comes.send(()).unwrap();
        };
        let (refused, ()) = tokio::join!(pull(&home, "r:alice.weather:1.0.0"), changes);
        let refused = refused.map(drop).unwrap_err();
        assert_eq!(refused.reason.as_str(), reason);
        assert_eq!(home.outside.sent().len(), 1);
        assert!(custody.asked().is_empty());
    }
}

/// Whose key a namespace is held to is asked as each request goes, and once
/// more in the write that keeps the version. A namespace that is held to a key
/// while a pull of it is under way, or to another, is not stored unsigned, nor
/// by the key that was: the pull ends, and is asked for anew.
#[tokio::test]
async fn a_pull_is_kept_only_by_the_key_its_namespace_is_still_held_to() {
    let (shelf, _) = published().await;
    for (before, now, in_the_write) in [
        (Vec::new(), signed_by(7), false),
        (Vec::new(), signed_by(7), true),
        (signed_by(7), signed_by(8), false),
        (signed_by(7), Vec::new(), false),
    ] {
        let label = format!("{} to {}, {in_the_write}", before.len(), now.len());
        let custody = FakeCustody::default();
        let home = Home::with(FakeBuilds::default(), &custody);
        uses(&home, None, before).await;
        let comes = if in_the_write {
            shelf.gives_all_but_the_last(&home.outside, "1.0.0")
        } else {
            let tag = shelf.tag("1.0.0").to_string();
            let tag = ("docker-content-digest".to_owned(), tag);
            home.outside.answers_once(200, vec![tag])
        };
        let asked = if in_the_write {
            2 + shelf.parts("1.0.0").len()
        } else {
            1
        };
        let changes = async {
            while home.outside.sent().len() < asked {
                tokio::task::yield_now().await;
            }
            uses(&home, None, now).await;
            comes.send(()).unwrap();
        };
        let (refused, ()) = tokio::join!(pull(&home, "r:alice.weather:1.0.0"), changes);
        let refused = refused.map(drop).unwrap_err();
        assert_eq!(refused.reason.as_str(), "registry_changed", "{label}");
        assert_eq!(home.outside.sent().len(), asked, "{label}");
        // Nothing of it is there.
        let inspects = compendium::ops::EntryInspectArgs {
            entry: entry("r:alice.weather"),
            after: None,
            digest: None,
            file: None,
            from: None,
            functions: None,
            log: None,
            release: None,
            webhook: None,
        };
        let call = home.admit::<compendium::ops::EntryInspect>(inspects).await;
        let found = EntryHandlers::inspect(&*home.compendium, call).await;
        assert!(found.is_err(), "{label}");
    }
}

/// What one person has on its way is counted for them, and one more waits.
#[tokio::test]
async fn one_person_gets_so_many_entries_at_once() {
    let home = Home::new();
    uses(&home, None, Vec::new()).await;
    let mut open = Vec::new();
    let mut polls = std::task::Context::from_waker(std::task::Waker::noop());
    for begun in 1..=4 {
        home.outside.keeps_silent();
        let args = EntryPullArgs {
            entry: entry("r:alice.weather:1.0.0"),
            registry: None,
        };
        let call = home.admit::<EntryPull>(args).await;
        let mut pull = EntryHandlers::pull(&*home.compendium, call);
        // Its registry was asked, and says nothing.
        while home.outside.sent().len() < begun {
            assert!(pull.as_mut().poll(&mut polls).is_pending());
            tokio::task::yield_now().await;
        }
        open.push(pull);
    }
    let one_more = pull(&home, "r:alice.weather:1.0.0").await;
    let one_more = one_more.map(drop).unwrap_err();
    assert_eq!(
        (one_more.class, one_more.reason.as_str()),
        (Class::RateLimited, "pulls_open")
    );
    drop(open);
    home.outside.answers(404, Vec::new(), Vec::new());
    let again = pull(&home, "r:alice.weather:1.0.0").await;
    let again = again.map(drop).unwrap_err();
    assert_eq!(again.reason.as_str(), "registry_has_none");
}

/// What is asked of a registry goes where its address says, so an address
/// that was not there before is added by itself, and nothing else brings one
/// in. What is there is ordered, changed and taken away without that.
#[tokio::test]
async fn an_address_that_was_not_there_is_added_and_comes_in_no_other_way() {
    let home = Home::new();
    let sets = async |registries: Option<Vec<Registry>>, namespaces: Option<Vec<Namespace>>| {
        let there = stands(&home).await;
        let registries = registries.unwrap_or(there.registries);
        let namespaces = namespaces.unwrap_or(there.namespaces);
        let set = sets(&home, there.revision, registries, namespaces).await;
        set.map(|stands| stands.registries)
    };
    let adds = async |address: &str| {
        let args = RegistryAddArgs {
            address: address.to_owned(),
            entry: None,
        };
        let call = home.admit::<RegistryAdd>(args).await;
        let added = RegistryHandlers::add(&*home.compendium, call).await;
        added.map(|RegistryAddAnswer::Registries(stands)| stands.registries)
    };
    let one = |address: &str| Registry {
        address: address.to_owned(),
        credential: None,
    };
    let placed = |registry: &str| Namespace {
        namespace: "alice".to_owned(),
        registry: registry.to_owned(),
        signer: None,
    };
    let not_chosen = |came: Result<Vec<Registry>, Refusal>| {
        assert_eq!(
            came.map(drop).unwrap_err().reason.as_str(),
            "registry_not_chosen"
        );
    };
    let new = "https://new.example";
    not_chosen(sets(Some(vec![one(new)]), None).await);
    not_chosen(sets(None, Some(vec![placed(new)])).await);
    // What the home has for everyone is anybody's to use.
    sets(None, Some(vec![placed("https://registry.cyfr.run")]))
        .await
        .unwrap();

    assert!(adds("https://New.Example/").await.unwrap() == [one(new)]);
    assert!(adds("https://more.example").await.unwrap().len() == 2);
    // Added again it is the same one.
    assert!(adds(new).await.unwrap().len() == 2);
    let turned = vec![one("https://more.example"), one(new)];
    assert!(sets(Some(turned.clone()), None).await.unwrap() == turned);
    sets(None, Some(vec![placed(new)])).await.unwrap();
    // It is not taken away under a namespace that comes from it: that one is
    // placed elsewhere in the same step, or let go of.
    let in_use = sets(Some(Vec::new()), None).await.map(drop).unwrap_err();
    assert_eq!(in_use.reason.as_str(), "registry_in_use");
    let elsewhere = vec![placed("https://registry.cyfr.run")];
    sets(Some(Vec::new()), Some(elsewhere)).await.unwrap();
    // Taken away, it is to be added again.
    not_chosen(sets(Some(vec![one(new)]), None).await);
    for number in 0..16 {
        adds(&format!("https://{number}.example")).await.unwrap();
    }
    let full = adds(new).await.map(drop).unwrap_err();
    assert_eq!(full.reason.as_str(), "registries_full");
}

/// What a registry says it has is asked of the one that is named, as its
/// person uses it, and one that says nothing is told apart from an empty one.
#[tokio::test]
async fn what_there_is_to_get_is_listed_a_page_at_a_time() {
    let custody = FakeCustody::default();
    let home = Home::with(FakeBuilds::default(), &custody);
    uses(&home, None, Vec::new()).await;
    let searches = async |text: Option<&str>, from: Option<u64>| {
        let args = RegistrySearchArgs {
            from,
            kind: Some(Kind::Reagent),
            registry: AT.to_owned(),
            text: text.map(str::to_owned),
        };
        let call = home.admit::<RegistrySearch>(args).await;
        RegistryHandlers::search(&*home.compendium, call).await
    };
    let listed = |entries: &str, total: u64| {
        format!(r#"{{"entries":[{entries}],"total":{total}}}"#).into_bytes()
    };
    let weather = r#"{"kind":"r","namespace_slug":"alice","name":"weather","version":"1.0.0",
        "description":"Weather","status":"deprecated","status_reason":"use 2.0.0"}"#;
    home.outside
        .answers(200, Vec::new(), vec![listed(weather, 60)]);
    let found = searches(Some("rain & wind"), Some(49)).await.unwrap();
    let expected = RegistrySearchAnswer::Published {
        entries: vec![Published {
            deprecated: Some("use 2.0.0".to_owned()),
            description: "Weather".to_owned(),
            entry: entry("r:alice.weather:1.0.0"),
        }],
        next: Some(50),
        registry: AT.to_owned(),
    };
    assert!(found == expected);
    let asked = home.outside.sent().pop().unwrap().head;
    let query = "q=rain%20%26%20wind&kind=r&limit=50&offset=49";
    assert_eq!(asked.url, format!("{AT}/v1/entries?{query}"));
    assert_eq!(asked.method, Method::Get);

    home.outside.answers(200, Vec::new(), vec![listed("", 0)]);
    let RegistrySearchAnswer::Published { entries, next, .. } = searches(None, None).await.unwrap();
    assert!(entries.is_empty() && next.is_none());
    for (status, body, reason) in [
        (404, "", "registry_has_no_list"),
        (200, "<!doctype html>", "registry_has_no_list"),
        (401, "", "registry_credential_missing"),
        (429, "", "registry_unavailable"),
    ] {
        let body = vec![body.as_bytes().to_vec()];
        home.outside.answers(status, Vec::new(), body);
        let refused = searches(None, None).await.map(drop).unwrap_err();
        assert_eq!(refused.reason.as_str(), reason, "{status}");
    }
    assert!(custody.asked().is_empty());

    // With the credential they chose for it, where they chose one.
    uses(&home, Some(credential()), Vec::new()).await;
    let sent = home.outside.sent().len();
    let _custody = custody
        .clone()
        .answers_with(Ok(head(200, &[])), vec![listed("", 0)]);
    searches(None, None).await.map(drop).unwrap();
    assert_eq!(
        (custody.asked().len(), home.outside.sent().len()),
        (1, sent)
    );
}

/// Two pages read the same, and each changes a thing of its own. The second
/// is told that it was changed, and brings back nothing the first took away.
#[tokio::test]
async fn what_another_page_changed_meanwhile_is_not_undone() {
    let home = Home::new();
    let [one, other] = [AT, "https://other.example"].map(|address| Registry {
        address: address.to_owned(),
        credential: Some(credential()),
    });
    let both = vec![one.clone(), other.clone()];
    compendium::testkit::chooses(&home.compendium, athanor_of(me()), both).await;
    let seen = stands(&home).await.revision;
    let bare = |of: &Registry| Registry {
        credential: None,
        ..of.clone()
    };
    let sets = async |registries: Vec<Registry>| {
        let args = RegistrySetArgs {
            namespaces: Vec::new(),
            registries,
            seen,
        };
        let call = home.admit::<RegistrySet>(args).await;
        let set = RegistryHandlers::set(&*home.compendium, call).await;
        set.unwrap()
    };
    let first = sets(vec![one.clone(), bare(&other)]).await;
    let RegistrySetAnswer::Registries(first) = first else {
        panic!("it was as it was seen")
    };
    assert_eq!(first.revision, seen + 1);
    let second = sets(vec![bare(&one), other.clone()]).await;
    let RegistrySetAnswer::Changed(changed) = second else {
        panic!("it was changed since")
    };
    assert_eq!(changed.revision, first.revision);
    let now = stands(&home).await;
    assert!(now.registries == [one, bare(&other)] && now.revision == first.revision);

    // So it is of what holds for everyone.
    let administrator = sanctum::testing::person(sanctum::testing::people().administrator);
    let keeps = async |seen: u64, registries: Vec<String>| {
        let args = RegistryDefaultsArgs {
            namespaces: Vec::new(),
            registries,
            seen,
        };
        let call = home
            .admit_as::<RegistryDefaults>(&administrator, args)
            .await;
        let set = RegistryHandlers::defaults(&*home.compendium, call).await;
        set.unwrap()
    };
    let RegistryDefaultsAnswer::Defaults(none) = keeps(0, Vec::new()).await else {
        panic!("nobody said anything yet")
    };
    let again = keeps(0, now.defaults.registries).await;
    let RegistryDefaultsAnswer::Changed(changed) = again else {
        panic!("it was changed since")
    };
    assert_eq!(changed.revision, none.revision);
    assert!(stands(&home).await.defaults.registries.is_empty());
}

/// A registry of the home's that is taken away is asked nothing more, also
/// where a person had a namespace come from there: that one says so, and the
/// rest can be changed all the same.
#[tokio::test]
async fn a_registry_that_was_taken_away_is_asked_nothing() {
    let home = Home::new();
    let placed = vec![Namespace {
        namespace: "alice".to_owned(),
        registry: "https://registry.cyfr.run".to_owned(),
        signer: None,
    }];
    sets(&home, 0, Vec::new(), placed.clone()).await.unwrap();
    let administrator = sanctum::testing::person(sanctum::testing::people().administrator);
    let args = RegistryDefaultsArgs {
        namespaces: Vec::new(),
        registries: Vec::new(),
        seen: 0,
    };
    let call = home
        .admit_as::<RegistryDefaults>(&administrator, args)
        .await;
    let set = RegistryHandlers::defaults(&*home.compendium, call).await;
    set.map(drop).unwrap();
    let refused = pull(&home, "r:alice.weather:1.0.0").await.map(drop);
    let refused = refused.unwrap_err();
    assert_eq!(refused.reason.as_str(), "registry_not_chosen");
    assert!(home.outside.sent().is_empty());

    let used = Registry {
        address: AT.to_owned(),
        credential: None,
    };
    let args = RegistryAddArgs {
        address: AT.to_owned(),
        entry: None,
    };
    let call = home.admit::<RegistryAdd>(args).await;
    let added = RegistryHandlers::add(&*home.compendium, call).await;
    let RegistryAddAnswer::Registries(added) = added.unwrap();
    assert!(added.registries == [used.clone()] && added.namespaces == placed);
    sets(&home, added.revision, vec![used], placed)
        .await
        .unwrap();
}

/// Nobody publishes as anybody: it is refused at the first asking, before
/// there is a release to agree to, and nothing leaves the home.
#[tokio::test]
async fn nothing_is_published_without_a_credential() {
    let custody = FakeCustody::default();
    let home = author(&custody).await;
    uses(&home, None, Vec::new()).await;
    let named = "r:alice.weather:1.0.0";
    let shown = publish(&home, named, false, None).await.map(drop);
    let digest = format!("sha256:{}", "0".repeat(64));
    let agreed = publishes(
        &home,
        EntryPublishArgs {
            digest,
            entry: entry(named),
            registry: AT.to_owned(),
            signature: None,
        },
    );
    for refused in [shown, agreed.await.map(drop)] {
        let refused = refused.unwrap_err();
        assert_eq!(
            (refused.class, refused.reason.as_str()),
            (Class::SetupRequired, "registry_credential_missing")
        );
    }
    assert!(custody.asked().is_empty() && home.outside.sent().is_empty());
}

/// CYFR's own registry is published to as any other is.
#[tokio::test]
async fn cyfrs_own_registry_is_published_to_as_any_other() {
    let custody = FakeCustody::default();
    let home = author(&custody).await;
    for address in ["https://registry.cyfr.run", "https://cyfr.run"] {
        let chosen = vec![Registry {
            address: address.to_owned(),
            credential: Some(credential()),
        }];
        compendium::testkit::chooses(&home.compendium, athanor_of(me()), chosen).await;
        let shown = publish(&home, "r:alice.weather:1.0.0", false, None).await;
        let Publication::Unpublished { registry, .. } = shown.unwrap() else {
            panic!("nobody said it is to be public")
        };
        assert_eq!(registry, address);
    }
    assert!(custody.asked().is_empty());
}

/// One blob that is new there: asked for, begun and put.
fn takes_one(custody: FakeCustody) -> FakeCustody {
    custody
        .answers(Ok(head(404, &[])))
        .answers(Ok(head(
            202,
            &[("Location", &format!("{OF}/blobs/uploads/1?s=2"))],
        )))
        .answers(Ok(head(201, &[])))
}

/// What a signed release asks first, where nothing of the entry is there yet:
/// the empty part of a signature is put, so that there is a repository, and
/// the list of what refers to the release is asked for, which lists nothing.
fn no_referrers(custody: FakeCustody) -> FakeCustody {
    takes_one(custody).answers_with(Ok(head(200, &[])), vec![br#"{"manifests":[]}"#.to_vec()])
}

/// The same, where the entry is there already.
fn no_referrers_again(custody: FakeCustody) -> FakeCustody {
    let custody = custody.answers(Ok(head(200, &[])));
    custody.answers_with(Ok(head(200, &[])), vec![br#"{"manifests":[]}"#.to_vec()])
}

/// Answers the two blobs of a signature: the empty one, which is there by
/// then, and the bundle, which is new.
fn takes_bundle(custody: FakeCustody) -> FakeCustody {
    takes_one(custody.answers(Ok(head(200, &[]))))
}

/// How often each kind of thing was put there: blobs, the release under its
/// version, and manifests by what they hash to.
fn puts(custody: &FakeCustody) -> (usize, usize, usize) {
    let mut puts = (0, 0, 0);
    for (job, _) in custody.asked() {
        let Job::Send { head, .. } = job else {
            continue;
        };
        match head.method == Method::Put {
            true if head.url.contains("/blobs/") => puts.0 += 1,
            true if head.url.ends_with("/manifests/1.0.0") => puts.1 += 1,
            true => puts.2 += 1,
            false => {}
        }
    }
    puts
}

/// A registry lists a release a moment after it took it, and takes no
/// signature of it before. The home asks again for a quarter of a minute,
/// hands it the release once more, asks a last time, and then says that the
/// release is public without its signature. Publishing it again finishes it,
/// and sends no part a second time.
#[tokio::test(start_paused = true)]
async fn a_signature_waits_for_its_release_to_be_listed_and_is_taken_up_again() {
    let named = "r:alice.weather:1.0.0";
    let not_yet = || Ok(head(503, &[("Retry-After", &1)]));
    let begins = async |custody: &FakeCustody| {
        let home = author(custody).await;
        settle(&home, signed_by(7)).await;
        let Publication::Unpublished { digest, .. } =
            publish(&home, named, false, None).await.unwrap()
        else {
            panic!("it is to be signed")
        };
        let digest = Digest::parse(&digest).unwrap();
        (home, bundle(7, digest), digest)
    };

    // Listed after three askings: it is published, signed.
    let custody = FakeCustody::default();
    let (home, signature, _) = begins(&custody).await;
    let script = takes(no_referrers(custody.clone()).answers(Ok(head(404, &[]))), 4);
    let script = takes_bundle(script);
    let script = (0..3).fold(script, |script, _| script.answers(not_yet()));
    let _script = script.answers(Ok(head(201, &[])));
    let done = publish(&home, named, true, Some(signature)).await;
    assert!(matches!(
        done,
        Ok(Publication::Published { signed: true, .. })
    ));
    assert_eq!(puts(&custody), (6, 1, 4));

    // Never listed: sixteen askings a second apart, the release once more, and
    // a last asking.
    let custody = FakeCustody::default();
    let (home, signature, digest) = begins(&custody).await;
    let script = takes(no_referrers(custody.clone()).answers(Ok(head(404, &[]))), 4);
    let script = takes_bundle(script);
    let script = (0..16).fold(script, |script, _| script.answers(not_yet()));
    let _script = script.answers(Ok(head(201, &[]))).answers(not_yet());
    let began = tokio::time::Instant::now();
    let refused = publish(&home, named, true, Some(signature.clone())).await;
    let refused = refused.map(drop).unwrap_err();
    assert_eq!(
        (refused.class, refused.reason.as_str()),
        (Class::Unavailable, "signature_not_published")
    );
    assert_eq!(began.elapsed().as_secs(), 15);
    assert_eq!(puts(&custody), (6, 2, 17));

    // Taken up again: the release is there, and so are its parts and the
    // bundle. Only the signature's manifest is put.
    let script = no_referrers_again(custody.clone());
    let script = script.answers(Ok(head(200, &[("docker-content-digest", &digest)])));
    let _script = script
        .answers(Ok(head(200, &[])))
        .answers(Ok(head(200, &[])))
        .answers(Ok(head(201, &[])));
    let done = publish(&home, named, true, Some(signature.clone())).await;
    assert!(matches!(done, Ok(Publication::Published { .. })));
    assert_eq!(puts(&custody), (6, 2, 18));

    // What the registry says of the release as its signature is put is said
    // as that: that it has as many as it keeps, that it took the release down,
    // that it has none such. Where no answer comes, nothing is said of the
    // signature but that it is not known.
    let lost = Refusal::new(
        Class::Unavailable,
        prima::Reason::new("no_answer"),
        "Nothing came.",
    );
    for (answer, reason) in [
        (Ok(head(409, &[])), "signatures_full"),
        (Ok(head(410, &[])), "release_not_taken"),
        (Ok(head(404, &[])), "release_not_there"),
        (Ok(head(400, &[])), "signature_not_published"),
        (Err(lost), "signature_unknown"),
    ] {
        let script = no_referrers_again(custody.clone());
        let script = script.answers(Ok(head(200, &[("docker-content-digest", &digest)])));
        let _script = script
            .answers(Ok(head(200, &[])))
            .answers(Ok(head(200, &[])))
            .answers(answer);
        let refused = publish(&home, named, true, Some(signature.clone())).await;
        assert_eq!(refused.map(drop).unwrap_err().reason.as_str(), reason);
    }
    // A release that was taken down while its signature waited says so as it
    // is put once more.
    let script = no_referrers_again(custody.clone());
    let script = script.answers(Ok(head(200, &[("docker-content-digest", &digest)])));
    let script = script
        .answers(Ok(head(200, &[])))
        .answers(Ok(head(200, &[])));
    let script = (0..16).fold(script, |script, _| script.answers(not_yet()));
    let _script = script.answers(Ok(head(410, &[])));
    let refused = publish(&home, named, true, Some(signature)).await;
    let refused = refused.map(drop).unwrap_err();
    assert_eq!(refused.reason.as_str(), "release_not_taken");
}

/// What cannot be published is refused before anything of it is public: a
/// version with a build in it, a signature of another bundle version, and a
/// signed release where the registry keeps no signatures. A registry's no to
/// a push is said as that, and not as a credential to choose anew.
#[tokio::test]
async fn what_cannot_be_published_whole_is_not_published_in_part() {
    let custody = FakeCustody::default();
    let home = author(&custody).await;
    settle(&home, signed_by(7)).await;
    let named = "r:alice.weather:1.0.0";
    let with_build = publish(&home, "r:alice.weather:1.0.0+linux", false, None).await;
    assert_eq!(
        with_build.map(drop).unwrap_err().reason.as_str(),
        "version_not_published"
    );
    let Publication::Unpublished { digest, .. } = publish(&home, named, false, None).await.unwrap()
    else {
        panic!("it is to be signed")
    };
    let good = bundle(7, Digest::parse(&digest).unwrap());
    let older = good.replace("v0.3", "v0.1");
    let refused = publish(&home, named, true, Some(older)).await;
    assert_eq!(
        refused.map(drop).unwrap_err().reason.as_str(),
        "signature_version_refused"
    );
    assert!(custody.asked().is_empty(), "nothing left the home");

    // No list of what refers to a release, or an answer that is none, once
    // the registry has something of the entry: before that it knows no
    // repository, and says so of any list.
    let none = [None, Some("<html>Welcome</html>"), Some("{}")];
    for (nth, no_list) in none.into_iter().enumerate() {
        let _script = match no_list {
            None => takes_one(custody.clone()).answers(Ok(head(404, &[]))),
            Some(page) => {
                let page = vec![page.as_bytes().to_vec()];
                takes_one(custody.clone()).answers_with(Ok(head(200, &[])), page)
            }
        };
        let refused = publish(&home, named, true, Some(good.clone())).await;
        let refused = refused.map(drop).unwrap_err();
        assert_eq!(refused.reason.as_str(), "registry_keeps_no_signatures");
        // Nothing of the release went: only the empty part of a signature,
        // which says nothing of it.
        assert_eq!(puts(&custody), (nth + 1, 0, 0));
    }
    // A bundle is taken only under a key it can be checked by.
    settle(&home, Vec::new()).await;
    let refused = publish(&home, named, true, Some(good.clone())).await;
    let refused = refused.map(drop).unwrap_err();
    assert_eq!(refused.reason.as_str(), "signature_unasked");
    assert_eq!(puts(&custody), (3, 0, 0));
    settle(&home, signed_by(7)).await;

    for (status, reason) in [(403, "publishing_refused"), (410, "release_not_taken")] {
        let script = no_referrers(custody.clone()).answers(Ok(head(404, &[])));
        let _script = script
            .answers(Ok(head(404, &[])))
            .answers(Ok(head(
                202,
                &[("Location", &format!("{OF}/blobs/uploads/1?s=2"))],
            )))
            .answers(Ok(head(status, &[])));
        let refused = publish(&home, named, true, Some(good.clone())).await;
        assert_eq!(refused.map(drop).unwrap_err().reason.as_str(), reason);
    }
}

#[tokio::test]
async fn nothing_is_stored_unless_all_of_it_is_what_it_says() {
    let (shelf, _) = published().await;
    let parts = shelf.parts("1.0.0");
    let refused = async |custody: FakeCustody| {
        let home = Home::with(FakeBuilds::default(), &custody);
        settle(&home, Vec::new()).await;
        let refused = pull(&home, "r:alice.weather:1.0.0")
            .await
            .map(drop)
            .unwrap_err();
        let held = home.read(athanor_of(me()), |compendium, rows| {
            Ok(compendium
                .entries()
                .inspect(rows, &entry("r:alice.weather:1.0.0"))
                .is_ok())
        });
        assert!(!held.await.unwrap());
        refused.reason.as_str().to_owned()
    };
    // Each part in turn is another's bytes, and so is the image itself.
    for part in std::iter::once(shelf.tag("1.0.0")).chain(parts.iter().copied()) {
        let mut lying = shelf.clone();
        lying.lies(part);
        let custody = lying.pull(FakeCustody::default(), "1.0.0", &parts);
        assert_eq!(refused(custody).await, "registry_digest_wrong");
    }
    let answers = |status: u16| FakeCustody::default().answers(Ok(head(status, &[])));
    for (status, reason) in [
        (401, "registry_refused"),
        (404, "registry_has_none"),
        (503, "registry_unavailable"),
        // The credential follows no redirect.
        (307, "registry_answer_unknown"),
        // A tag whose digest it does not say.
        (200, "registry_answer_unknown"),
    ] {
        assert_eq!(refused(answers(status)).await, reason, "{status}");
    }
}

#[tokio::test]
async fn a_version_that_is_stored_is_never_another_ones() {
    let (shelf, _) = published().await;
    let parts = shelf.parts("1.0.0");
    let custody = shelf.pull(FakeCustody::default(), "1.0.0", &parts);
    let custody = shelf.pull(custody, "1.0.0", &parts);
    let custody = shelf.pull(custody, "1.0.0", &parts);
    let home = Home::with(FakeBuilds::default(), &custody);
    settle(&home, Vec::new()).await;
    pull(&home, "r:alice.weather:1.0.0").await.unwrap();
    // The same again is the same version, which takes no more room.
    let builds = std::sync::Arc::new(FakeBuilds::default());
    let quota = std::sync::Arc::new(At(1));
    let full = compendium::Compendium::new(
        home.sanctum.clone(),
        builds,
        std::sync::Arc::new(Outside::default()),
        quota,
        Vec::new(),
    );
    let pulls = async || {
        let args = EntryPullArgs {
            entry: entry("r:alice.weather:1.0.0"),
            registry: None,
        };
        let call = home.admit::<EntryPull>(args).await;
        EntryHandlers::pull(&full, call).await.map(drop)
    };
    assert_eq!(pulls().await, Ok(()));
    let args = compendium::ops::EntryRemoveArgs {
        entry: entry("r:alice.weather"),
    };
    let call = home.admit::<compendium::ops::EntryRemove>(args).await;
    EntryHandlers::remove(&*home.compendium, call)
        .await
        .map(drop)
        .unwrap();
    let refused = pulls().await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "storage_quota_reached");

    // And one built here under that name is not it.
    let custody = shelf.pull(FakeCustody::default(), "1.0.0", &parts);
    let other = Home::with(FakeBuilds::default(), &custody);
    settle(&other, Vec::new()).await;
    let root = release("another", "weather", "1.0.0", "");
    let shipped = compendium::Shipped::read(&root, &entry("r:local.weather:1.0.0")).unwrap();
    other.fill(athanor_of(me()), &[shipped]).await.unwrap();
    let args = compendium::ops::EntryForkArgs {
        entry: entry("r:local.weather"),
        into: entry("r:alice.weather"),
    };
    let call = other.admit::<compendium::ops::EntryFork>(args).await;
    done(other.compendium.entries().fork(call).await.unwrap());
    let refused = pull(&other, "r:alice.weather:1.0.0")
        .await
        .map(drop)
        .unwrap_err();
    assert_eq!(refused.reason.as_str(), "version_immutable");
}

#[tokio::test]
async fn a_namespace_that_signs_is_let_in_signed_and_in_no_other_way() {
    // Its author is told what to sign, and refused without it.
    let custody = FakeCustody::default();
    let home = author(&custody).await;
    settle(&home, signed_by(7)).await;
    let asked = publish(&home, "r:alice.weather:1.0.0", false, None)
        .await
        .unwrap();
    let Publication::Unpublished {
        digest,
        to_sign: true,
        ..
    } = asked
    else {
        panic!("it is to be signed")
    };
    let digest = Digest::parse(&digest).unwrap();
    for (signature, reason) in [
        (None, "signature_missing"),
        (Some(bundle(8, digest)), "signature_refused"),
        (Some(bundle(7, Digest::of(b"another"))), "signature_refused"),
    ] {
        let refused = publish(&home, "r:alice.weather:1.0.0", true, signature).await;
        assert_eq!(refused.map(drop).unwrap_err().reason.as_str(), reason);
    }
    assert!(custody.asked().is_empty());
    let custody = takes(no_referrers(custody).answers(Ok(head(404, &[]))), 4);
    let custody = takes_bundle(custody).answers(Ok(head(201, &[])));
    let good = bundle(7, digest);
    publish(&home, "r:alice.weather:1.0.0", true, Some(good.clone()))
        .await
        .unwrap();
    let shelf = Shelf::of(&custody.asked());

    // Whoever holds the namespace to its key finds the signature beside the
    // image, by what the registry says refers to it.
    let of_signature = shelf
        .held
        .iter()
        .find(|(_, bytes)| String::from_utf8_lossy(bytes).contains("\"subject\""));
    let (signature, manifest) = of_signature.unwrap();
    let list = format!(
        r#"{{"manifests":[{{"artifactType":"application/vnd.dev.sigstore.bundle.v0.3+json",
            "digest":"{signature}","size":{}}}]}}"#,
        manifest.len()
    );
    // Another that is listed beside it and is not there, or is not what it
    // hashes to.
    let gone = Digest::of(b"gone");
    let beside = list.replace(
        r#"{"manifests":["#,
        &format!(
            r#"{{"manifests":[{{"artifactType":"application/vnd.dev.sigstore.bundle.v0.3+json",
            "digest":"{gone}","size":4}},"#
        ),
    );
    // And one whose manifest is what it hashes to, and reads as nothing.
    let torn = Digest::of(b"not json");
    let beside_torn = beside.replace(&gone.to_string(), &torn.to_string());
    let pulls = async |seed: u8, list: Option<&str>| {
        let mut custody = shelf.pull(FakeCustody::default(), "1.0.0", &[]);
        custody = match list {
            Some(list) => {
                let custody =
                    custody.answers_with(Ok(head(200, &[])), vec![list.as_bytes().to_vec()]);
                let custody = match list.contains(&gone.to_string()) {
                    true => custody.answers_with(Ok(head(200, &[])), vec![b"lied".to_vec()]),
                    false => custody,
                };
                let custody = match list.contains(&torn.to_string()) {
                    true => custody.answers_with(Ok(head(200, &[])), vec![b"not json".to_vec()]),
                    false => custody,
                };
                match list.contains(&signature.to_string()) {
                    true => custody
                        .answers_with(Ok(head(200, &[])), vec![manifest.clone()])
                        .answers_with(Ok(head(200, &[])), vec![good.clone().into_bytes()]),
                    false => custody,
                }
            }
            // No list of what refers to it.
            None => custody.answers(Ok(head(404, &[]))),
        };
        for part in shelf.parts("1.0.0") {
            custody = custody.answers_with(Ok(head(200, &[])), vec![shelf.held[&part].clone()]);
        }
        let home = Home::with(FakeBuilds::default(), &custody);
        settle(&home, signed_by(seed)).await;
        let pulled = pull(&home, "r:alice.weather:1.0.0").await;
        let signed = pulled.map(|answer| match answer {
            EntryPullAnswer::Pulled { signed, .. } => signed,
            EntryPullAnswer::Asked { card } => panic!("{card} is asked"),
        })?;
        // It is said of what is kept, for as long as it is.
        let kept = from_a_registry(&home, "r:alice.weather:1.0.0").await;
        assert_eq!(kept, Some((digest.to_string(), signed)));
        // And by whose key, which is told from any other.
        let read = home.read(athanor_of(me()), |compendium, rows| {
            let entries = compendium.entries();
            entries.inspect(rows, &entry("r:alice.weather:1.0.0"))
        });
        let Provenance::Pulled { signer, .. } = read.await?.provenance else {
            panic!("it was pulled")
        };
        let pem = signer_of(seed);
        let der = pem.lines().filter(|line| !line.starts_with('-'));
        let der = prima::b64::decode(&der.collect::<String>()).unwrap();
        assert_eq!(signer, Some(Digest::of(&der)));
        Ok(signed)
    };
    assert_eq!(pulls(7, Some(&list)).await, Ok(true));
    let reason = |refused: Result<bool, Refusal>| refused.unwrap_err().reason.as_str().to_owned();
    assert_eq!(reason(pulls(8, Some(&list)).await), "signature_refused");
    assert_eq!(reason(pulls(7, None).await), "signature_missing");
    // A signature that does not read is passed over for the good one beside
    // it. Alone, it is as one of another key.
    assert_eq!(pulls(7, Some(&beside)).await, Ok(true));
    let alone = format!(
        r#"{{"manifests":[{{"artifactType":"application/vnd.dev.sigstore.bundle.v0.3+json",
            "digest":"{gone}","size":4}}]}}"#
    );
    assert_eq!(reason(pulls(7, Some(&alone)).await), "signature_refused");
    assert_eq!(pulls(7, Some(&beside_torn)).await, Ok(true));
    let alone = alone.replace(&gone.to_string(), &torn.to_string());
    assert_eq!(reason(pulls(7, Some(&alone)).await), "signature_refused");
    // A list of nothing is that it is not signed. An answer that is no list
    // says nothing of it.
    let none = r#"{"manifests":[]}"#;
    assert_eq!(reason(pulls(7, Some(none)).await), "signature_missing");
    let page = "<html>Welcome</html>";
    assert_eq!(
        reason(pulls(7, Some(page)).await),
        "registry_answer_unknown"
    );
}

#[tokio::test]
async fn a_tincture_is_published_and_pulled_with_the_files_of_its_page() {
    let custody = FakeCustody::default().answers(Ok(head(404, &[])));
    let blob = |custody: FakeCustody| {
        custody
            .answers(Ok(head(404, &[])))
            .answers(Ok(head(
                202,
                &[("location", &format!("{AT}/v2/alice/t/sky/up/1"))],
            )))
            .answers(Ok(head(201, &[])))
    };
    let custody = blob(blob(custody)).answers(Ok(head(201, &[])));
    let home = Home::with(FakeBuilds::default(), &custody);
    let shipped = compendium::Shipped::read(
        &compendium::testkit::seed_folder(),
        &entry("t:local.weather-lookup:0.5.0"),
    );
    home.fill(athanor_of(me()), &[shipped.unwrap()])
        .await
        .unwrap();
    let args = compendium::ops::EntryForkArgs {
        entry: entry("t:local.weather-lookup"),
        into: entry("t:alice.sky"),
    };
    let call = home.admit::<compendium::ops::EntryFork>(args).await;
    done(home.compendium.entries().fork(call).await.unwrap());
    settle(&home, Vec::new()).await;
    publish(&home, "t:alice.sky:0.5.0", true, None)
        .await
        .unwrap();

    let shelf = Shelf::of(&custody.asked());
    let custody = shelf.pull(FakeCustody::default(), "0.5.0", &shelf.parts("0.5.0"));
    let other = Home::with(FakeBuilds::default(), &custody);
    settle(&other, Vec::new()).await;
    pull(&other, "t:alice.sky:0.5.0").await.unwrap();
    // A fork of what came is changed by its files, which are those that were
    // published.
    let args = compendium::ops::EntryForkArgs {
        entry: entry("t:alice.sky:0.5.0"),
        into: entry("t:local.mine"),
    };
    let call = other.admit::<compendium::ops::EntryFork>(args).await;
    done(other.compendium.entries().fork(call).await.unwrap());
    // The fork is its person's own, and nobody published that.
    assert!(from_a_registry(&other, "t:alice.sky:0.5.0").await.is_some());
    assert_eq!(from_a_registry(&other, "t:local.mine:0.5.0").await, None);
    let args = EntryInspectArgs {
        entry: entry("t:local.mine"),
        after: None,
        digest: None,
        file: Some("index.html".to_owned()),
        from: None,
        functions: None,
        log: None,
        release: None,
        webhook: None,
    };
    let call = other.admit::<EntryInspect>(args).await;
    let file = EntryHandlers::inspect(&*other.compendium, call).await;
    let EntryInspectAnswer::File {
        content: Content::Text(came),
        next: None,
        ..
    } = file.unwrap()
    else {
        panic!("a file, whole")
    };
    let shipped = "entries/local/t/weather-lookup/0.5.0/index.html";
    let shipped = std::fs::read_to_string(compendium::testkit::seed_folder().join(shipped));
    assert_eq!(came, shipped.unwrap());
}

/// What is pulled is held, with every file its author published, and is not
/// used until its person says so.
#[tokio::test]
async fn a_scroll_is_published_and_pulled_with_every_file_of_its_pack() {
    let files: [(&str, &[u8]); 3] = [
        (".mcp.json", b"{}"),
        ("skills/a/SKILL.md", b"---\nname: a\n---\n"),
        ("skills/a/go.sh", b"#!/bin/sh\n"),
    ];
    let custody = FakeCustody::default().answers(Ok(head(404, &[])));
    let blob = |custody: FakeCustody| {
        let place = format!("{AT}/v2/alice/s/pack/up/1");
        custody
            .answers(Ok(head(404, &[])))
            .answers(Ok(head(202, &[("location", &place)])))
            .answers(Ok(head(201, &[])))
    };
    let custody = blob(blob(custody)).answers(Ok(head(201, &[])));
    let home = Home::with(FakeBuilds::default(), &custody);
    let root = crate::seed::scroll("pack", "1.0.0", &files);
    let shipped = compendium::Shipped::read(&root, &entry("s:local.pack:1.0.0"));
    let filled = home.fill(athanor_of(me()), &[shipped.unwrap()]).await;
    assert_eq!(filled, Ok(1));
    let args = compendium::ops::EntryForkArgs {
        entry: entry("s:local.pack"),
        into: entry("s:alice.pack"),
    };
    let call = home.admit::<compendium::ops::EntryFork>(args).await;
    done(home.compendium.entries().fork(call).await.unwrap());
    settle(&home, Vec::new()).await;
    let named = "s:alice.pack:1.0.0";
    publish(&home, named, true, None).await.unwrap();

    let shelf = Shelf::of(&custody.asked());
    let image: serde_json::Value =
        serde_json::from_slice(&shelf.held[&shelf.tag("1.0.0")]).unwrap();
    let layers = image["layers"].as_array().unwrap();
    assert_eq!(layers.len(), 1);
    let kind = "application/vnd.cyfr.scroll.v1.tar+gzip";
    assert_eq!(layers[0]["mediaType"], kind);

    let custody = shelf.pull(FakeCustody::default(), "1.0.0", &shelf.parts("1.0.0"));
    let other = Home::with(FakeBuilds::default(), &custody);
    settle(&other, Vec::new()).await;
    pull(&other, named).await.unwrap();
    assert!(other.scrolls().await.is_empty());
    other.activate(named).await.unwrap();
    let [scroll] = &other.scrolls().await[..] else {
        panic!("one scroll")
    };
    assert_eq!(
        (scroll.entry.to_string().as_str(), &*scroll.mount),
        (named, "alice.pack")
    );
    let archive = other.compendium.entries().artifact(&scroll.archive).await;
    let came: Vec<_> = scroll
        .unpack(&archive.unwrap())
        .unwrap()
        .into_iter()
        .collect();
    let written = files.map(|(path, bytes)| (path.to_owned(), bytes.to_vec()));
    assert_eq!(came, written);

    // The same image is no tincture, whatever it is asked for as.
    let custody = shelf.pull(FakeCustody::default(), "1.0.0", &[]);
    let third = Home::with(FakeBuilds::default(), &custody);
    settle(&third, Vec::new()).await;
    let refused = pull(&third, "t:alice.pack:1.0.0").await.map(drop);
    let refused = refused.unwrap_err();
    assert_eq!(refused.reason.as_str(), "registry_image_invalid");
}

#[tokio::test]
async fn a_run_is_handed_no_registrys_credential() {
    let custody = FakeCustody::default();
    let home = Home::with(FakeBuilds::default(), &custody);
    settle(&home, Vec::new()).await;
    // It is not offered the operation at all.
    let (run, first) = (RunId::mint(1, [1; 10]), prima::Generation::FIRST);
    let caller = sanctum::Caller::Run(sanctum::RunClaim::new(run, first, me(), None));
    let args = EntryPullArgs {
        entry: entry("r:alice.weather:1.0.0"),
        registry: None,
    };
    let raw = sanctum::RawCall::of(&args).unwrap();
    let refused = home.sanctum.gate().admit::<EntryPull>(&caller, raw).await;
    assert_eq!(refused.map(drop).unwrap_err().class(), Class::NotFound);
    assert!(custody.asked().is_empty());
}

/// An offer that is made again under its key, as by whoever was not answered,
/// is answered as it was, and offers nothing anew.
#[tokio::test]
async fn an_offer_that_is_made_again_is_answered_again() {
    let home = Home::new();
    let administrator = sanctum::testing::person(sanctum::testing::people().administrator);
    let offers = async || {
        let args = RegistryOfferArgs {
            address: "https://cyfr.example".to_owned(),
        };
        let raw = sanctum::RawCall {
            idem: Some("once".to_owned()),
            ..sanctum::RawCall::of(&args).unwrap()
        };
        let (first, again) = (home.compendium.clone(), home.compendium.clone());
        let answered = home.sanctum.gate().answer::<RegistryOffer>(
            &administrator,
            raw,
            |call| Box::pin(async move { RegistryHandlers::offer(&*first, call).await }),
            |call| Box::pin(async move { RegistryHandlers::offer_repeat(&*again, call).await }),
        );
        let answered = answered.await.map_err(|why| why.refusal().clone());
        answered.map(|it| (it.is_repeat, it.answer.get().to_owned()))
    };
    let (is_repeat, first) = offers().await.unwrap();
    assert!(!is_repeat && first.contains("cyfr.example"), "{first}");
    assert_eq!(offers().await, Ok((true, first)));
}

#[tokio::test]
async fn a_person_chooses_their_registries_and_the_home_the_rest() {
    let home = Home::new();
    let administrator = sanctum::testing::person(sanctum::testing::people().administrator);
    let offers = async |address: &str| {
        let args = RegistryOfferArgs {
            address: address.to_owned(),
        };
        let call = home.admit_as::<RegistryOffer>(&administrator, args).await;
        RegistryHandlers::offer(&*home.compendium, call).await
    };
    let holds = async |registries: &[&str]| {
        let args = RegistryDefaultsArgs {
            namespaces: Vec::new(),
            registries: registries.iter().map(|it| (*it).to_owned()).collect(),
            seen: stands(&home).await.defaults.revision,
        };
        let call = home
            .admit_as::<RegistryDefaults>(&administrator, args)
            .await;
        let set = RegistryHandlers::defaults(&*home.compendium, call).await;
        set.map(drop)
    };
    // A home whose administrator said nothing gets what it is asked for from
    // CYFR's own.
    let Standing { defaults, .. } = settle(&home, Vec::new()).await;
    assert_eq!(defaults.registries, ["https://registry.cyfr.run"]);
    // Another is offered, and only then said to be the one there is.
    let unchosen = holds(&["https://CYFR.example/"]).await.unwrap_err();
    assert_eq!(unchosen.reason.as_str(), "registry_not_chosen");
    let RegistryOfferAnswer::Defaults(both) = offers("https://CYFR.example/").await.unwrap();
    let both_of_them = ["https://registry.cyfr.run", "https://cyfr.example"];
    assert_eq!(both.registries, both_of_them);
    holds(&["https://CYFR.example/"]).await.unwrap();

    let Standing {
        registries,
        defaults,
        ..
    } = settle(&home, signed_by(7)).await;
    assert_eq!(registries.len(), 1);
    assert_eq!(defaults.registries, ["https://cyfr.example"]);
    let still = stands(&home).await;
    assert!(still.registries == registries && still.namespaces == signed_by(7));
    // An administrator who wants none has none, and nothing takes its place.
    holds(&[]).await.unwrap();
    let none = sets(&home, still.revision, Vec::new(), Vec::new()).await;
    let Standing { defaults, .. } = none.unwrap();
    assert!(defaults.registries.is_empty());
    let refused = pull(&home, "r:alice.weather:1.0.0")
        .await
        .map(drop)
        .unwrap_err();
    assert_eq!(
        (refused.class, refused.reason.as_str()),
        (Class::SetupRequired, "registry_missing")
    );
}

/// The same author, in a home where a person signs for what is signed for.
async fn signing_author(custody: &FakeCustody) -> (Home, sanctum::testing::Signatures) {
    let signatures = sanctum::testing::Signatures::default();
    let gate = sanctum::testing::AllowGate {
        signatures: Some(signatures.clone()),
        ..Default::default()
    };
    let tasks = std::sync::Arc::new(sanctum::testing::Inline::default());
    let parts = sanctum::testing::Parts {
        custody: custody.custody(),
        tasks: tasks.clone(),
        ..Home::parts()
    };
    let builds = std::sync::Arc::new(FakeBuilds::default());
    let home = Home::started_by(tasks, builds, parts, |parts| gate.sanctum(parts));
    let root = release(
        "registry",
        "weather",
        "1.0.0",
        r#","description":"Weather""#,
    );
    let shipped = compendium::Shipped::read(&root, &entry("r:local.weather:1.0.0")).unwrap();
    home.fill(athanor_of(me()), &[shipped]).await.unwrap();
    let args = compendium::ops::EntryForkArgs {
        entry: entry("r:local.weather"),
        into: entry("r:alice.weather"),
    };
    let call = home.admit::<compendium::ops::EntryFork>(args).await;
    done(home.compendium.entries().fork(call).await.unwrap());
    (home, signatures)
}

/// Has its person sign for `args`, and says what their card said.
async fn signs_for(
    home: &Home,
    signatures: &sanctum::testing::Signatures,
    args: &EntryPublishArgs,
) -> (prima::CardId, Vec<String>) {
    let raw = sanctum::RawCall::of(args).unwrap();
    let unsigned = home.sanctum.gate().admit::<EntryPublish>(&home.me, raw);
    assert!(unsigned.await.is_err());
    let card = *signatures.raised().last().unwrap();
    let preview = signatures.preview(card).unwrap();
    let said = preview.labels.iter().map(|(name, label)| {
        let prima::confirm::Detail::Text(text) = &preview.details[name] else {
            panic!("{label} is a list")
        };
        format!("{label}: {text}")
    });
    assert!(signatures.sign(card));
    (card, said.collect())
}

/// Makes the call its person signed `card` for, under `key`: for the first
/// time, or again where it was made under that key before.
async fn once_signed(
    home: &Home,
    card: prima::CardId,
    args: &EntryPublishArgs,
    key: &str,
) -> Result<(serde_json::Value, bool), String> {
    let raw = sanctum::RawCall {
        confirmation: Some(card),
        idem: Some(key.to_owned()),
        ..sanctum::RawCall::of(args).unwrap()
    };
    let (first, again) = (home.compendium.clone(), home.compendium.clone());
    let does = |call| -> prima::task::BoxFuture<'static, _> {
        Box::pin(async move { EntryHandlers::publish(&*first, call).await })
    };
    let repeats = |call| -> prima::task::BoxFuture<'static, _> {
        Box::pin(async move { EntryHandlers::publish_repeat(&*again, call).await })
    };
    let gate = home.sanctum.gate();
    let came = gate.answer::<EntryPublish>(&home.me, raw, does, repeats);
    let came = came
        .await
        .map_err(|why| why.refusal().reason.as_str().to_owned())?;
    let answer = serde_json::from_str(came.answer.get()).unwrap();
    Ok((answer, came.is_repeat))
}

/// What its person's card says of a signature is what the call carries, and
/// what goes is so: a release goes signed with a signature that was checked,
/// unsigned where its namespace is held to no key, and in no other way.
#[tokio::test]
async fn a_card_says_whether_a_signature_came_and_the_release_goes_as_it_says() {
    let named = "r:alice.weather:1.0.0";
    for (held, signs, on_card, came) in [
        (Vec::new(), false, "no", Ok(false)),
        (Vec::new(), true, "yes", Err("signature_unasked")),
        (signed_by(7), false, "no", Err("signature_missing")),
        (signed_by(7), true, "yes", Ok(true)),
    ] {
        let custody = FakeCustody::default();
        let (home, signatures) = signing_author(&custody).await;
        settle(&home, held).await;
        let Publication::Unpublished {
            digest, registry, ..
        } = releases(&home, named).await.unwrap()
        else {
            panic!("it was looked at")
        };
        let signature = signs.then(|| bundle(7, Digest::parse(&digest).unwrap()));
        let args = EntryPublishArgs {
            digest: digest.clone(),
            entry: entry(named),
            registry: registry.clone(),
            signature,
        };
        let (card, said) = signs_for(&home, &signatures, &args).await;
        let shown = [
            format!("Digest: {digest}"),
            format!("Entry: {named}"),
            format!("Registry: {registry}"),
            format!("Signed: {on_card}"),
        ];
        assert_eq!(said, shown);
        let before = custody.asked().len();
        let script = if signs {
            let script = takes(no_referrers(custody.clone()).answers(Ok(head(404, &[]))), 4);
            takes_bundle(script).answers(Ok(head(201, &[])))
        } else {
            takes(custody.clone().answers(Ok(head(404, &[]))), 4)
        };
        let answered = once_signed(&home, card, &args, "one").await;
        let answered = answered.map(|(answer, _)| answer["published"]["signed"] == true);
        assert_eq!(answered, came.map_err(str::to_owned), "{said:?}");
        let (_, _, signatures_put) = puts(&script);
        assert_eq!(signatures_put, usize::from(came == Ok(true)), "{said:?}");
        if came.is_err() {
            assert_eq!(custody.asked().len(), before, "nothing left the home");
        }
    }
}

/// The same call again under its key, as the kernel makes it where the
/// connection was lost before the answer came, is answered what the first
/// came to and sends nothing: that it is public, or the registry's no.
#[tokio::test]
async fn a_publication_asked_again_under_its_key_says_what_the_first_came_to() {
    let named = "r:alice.weather:1.0.0";
    for status in [201, 403] {
        let custody = FakeCustody::default();
        let (home, signatures) = signing_author(&custody).await;
        settle(&home, Vec::new()).await;
        let Publication::Unpublished {
            digest, registry, ..
        } = releases(&home, named).await.unwrap()
        else {
            panic!("it was looked at")
        };
        let args = EntryPublishArgs {
            digest,
            entry: entry(named),
            registry,
            signature: None,
        };
        let (card, _) = signs_for(&home, &signatures, &args).await;
        let _script = match status {
            201 => takes(custody.clone().answers(Ok(head(404, &[]))), 4),
            no => (custody.clone())
                .answers(Ok(head(404, &[])))
                .answers(Ok(head(404, &[])))
                .answers(Ok(head(no, &[]))),
        };
        let first = once_signed(&home, card, &args, "one").await;
        let sent = custody.asked().len();
        let again = once_signed(&home, card, &args, "one").await;
        assert_eq!(custody.asked().len(), sent, "nothing is sent twice");
        match status {
            201 => {
                let ((first, _), (again, is_repeat)) = (first.unwrap(), again.unwrap());
                assert!(is_repeat && first == again, "{first} {again}");
                assert_eq!(again["published"]["signed"], false);
            }
            _ => {
                assert_eq!(first.unwrap_err(), "publishing_refused");
                assert_eq!(again.unwrap_err(), "publishing_refused");
            }
        }
        // Under another key it is another call, and its signature was used.
        let other = once_signed(&home, card, &args, "two").await;
        assert_eq!(other.unwrap_err(), "confirmation_used");
    }
}

/// The release's manifest under its version is what makes it public. Once it
/// was handed over, only that the registry took it or a plain no is an answer:
/// anything else is not known, and never that nothing was done.
#[tokio::test]
async fn a_release_that_was_handed_over_and_not_plainly_answered_is_not_known() {
    let named = "r:alice.weather:1.0.0";
    let unknown = (Class::Uncertain, "release_unknown");
    for (status, came) in [
        (200, unknown),
        (202, unknown),
        (301, unknown),
        (500, unknown),
        (502, unknown),
        (503, unknown),
        (504, unknown),
        (400, (Class::Corrupt, "registry_answer_unknown")),
        (403, (Class::Forbidden, "publishing_refused")),
        (404, (Class::NotFound, "registry_has_none")),
        (410, (Class::Conflict, "release_not_taken")),
        (429, (Class::Unavailable, "registry_unavailable")),
    ] {
        let custody = FakeCustody::default();
        let home = author(&custody).await;
        settle(&home, Vec::new()).await;
        let script = custody.clone().answers(Ok(head(404, &[])));
        let script = (0..4).fold(script, |script, _| takes_one(script));
        let _script = script.answers(Ok(head(status, &[])));
        let why = publish(&home, named, true, None).await;
        let why = why.map(drop).unwrap_err();
        assert_eq!((why.class, why.reason.as_str()), came, "{status}");
        assert_eq!(puts(&custody), (4, 1, 0), "{status}");
    }
}
