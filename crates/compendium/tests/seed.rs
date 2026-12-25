// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The shipped seed entries, loaded as they are into an athanor.

#![expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use arca::{Lane, ScopedRead};
use compendium::ops::{FrameHandlers, FrameOpen, FrameOpenArgs};
use compendium::ports::Facts;
use compendium::testkit::FakeBuilds;
use compendium::{Compendium, Shipped};
use prima::digest::Digest;
use prima::task::Exit;
use prima::teller::Placement;
use prima::{AthanorId, Class, EntryRef, FrameId, Ingress, Refusal};
use sanctum::testing::{Account, AllowGate, Directory, Inline, LiveGate, NoQuota, Parts, alice};
use sanctum::{Caller, EntryFacts, RawCall, Sanctum, SignInAnswer};

const HTTP: &str = "r:local.http:2.0.4";
const OPENAI: &str = "r:local.openai:2.0.3";
const WEATHER: &str = "t:local.weather-lookup:0.5.0";

fn entry(text: &str) -> EntryRef {
    EntryRef::parse(text).unwrap()
}

/// The release's seed folder.
fn seed() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../seed")
}

/// A shipped file, as the release holds it.
fn shipped_file(path: &str) -> Vec<u8> {
    std::fs::read(seed().join("entries/local").join(path)).unwrap()
}

/// An athanor no other test reads.
fn athanor(number: u8) -> AthanorId {
    AthanorId::mint(1, [number; 10])
}

struct Home {
    sanctum: Arc<Sanctum>,
    compendium: Arc<Compendium>,
}

impl Home {
    fn new() -> Self {
        let parts = Parts {
            entries: Arc::new(Facts),
            ..Parts::default()
        };
        let parts = parts.with_domains(&[compendium::DOMAIN]);
        let sanctum = Arc::new(AllowGate::default().sanctum(parts));
        let builds = Arc::new(FakeBuilds::default());
        let compendium = Compendium::new(sanctum.clone(), builds, Arc::new(NoQuota), Vec::new());
        Self {
            sanctum,
            compendium: Arc::new(compendium),
        }
    }

    /// Fills `athanor` with what the release ships.
    async fn filled(athanor: AthanorId) -> Self {
        let home = Self::new();
        let shipped = Shipped::all(&seed()).unwrap();
        assert_eq!(home.fill(athanor, shipped).await.unwrap(), 3);
        home
    }

    async fn fill(&self, athanor: AthanorId, shipped: Vec<Shipped>) -> Result<usize, Refusal> {
        let compendium = self.compendium.clone();
        let filled = self.sanctum.store().write(Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            let filled = compendium.seed().fill(&tx.athanor(&grant), &shipped)?;
            Ok::<_, Refusal>(filled.len())
        });
        filled.await
    }

    /// `f` over the rows of `athanor`.
    async fn read<T: Send + 'static>(
        &self,
        athanor: AthanorId,
        f: impl FnOnce(&Compendium, &arca::AthanorRead<'_, '_>) -> Result<T, Refusal> + Send + 'static,
    ) -> Result<T, Refusal> {
        let compendium = self.compendium.clone();
        let read = self.sanctum.store().read(move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            f(&compendium, &tx.athanor(&grant))
        });
        read.await
    }
}

#[tokio::test]
async fn the_model_reagent_loads_with_its_key_attached_at_its_own_host() {
    let athanor = athanor(1);
    let home = Home::filled(athanor).await;
    let read = home.read(athanor, |compendium, rows| {
        let entries = compendium.entries();
        let runnable = entries.runnable(rows, &entry("r:local.openai"))?;
        // The active version is the one shipped, found at its version too.
        assert_eq!(runnable, entries.runnable(rows, &entry(OPENAI))?);
        assert_eq!(runnable.entry, entry(OPENAI));
        let bytes = entries.artifact(rows, runnable.artifact.digest)?;
        let view = entries.inspect(rows, &entry(OPENAI))?;
        assert_eq!(view.manifest, runnable.manifest);
        assert!(view.description.starts_with("OpenAI's models"));
        assert_eq!(runnable.artifact.scope, rows.scope());
        Ok((runnable, bytes))
    });
    let (runnable, bytes) = read.await.unwrap();

    // Its blob is the shipped bytes, named by what they hash to.
    let shipped = shipped_file("r/openai/2.0.3/reagent.wasm");
    assert_eq!(bytes, shipped);
    assert_eq!(runnable.artifact.digest, Digest::of(&shipped));
    assert_eq!(runnable.artifact.size, shipped.len() as u64);

    // Its manifest's digest is of the canonical text of the shipped file.
    let manifest = shipped_file("r/openai/2.0.3/cyfr-manifest.json");
    let canonical = prima::jcs::canonical(&prima::json::read(&manifest).unwrap()).unwrap();
    assert_eq!(runnable.manifest, Digest::of(canonical.as_bytes()));

    // The key is never the reagent's to read: it is placed in the request.
    let [need] = runnable.needs.as_slice() else {
        panic!("one need")
    };
    assert_eq!((need.name.as_str(), need.required), ("api_key", true));
    assert_eq!(need.hosts, ["api.openai.com"]);
    let Some(Placement::Header { name, template }) = &need.attach else {
        panic!("attached in a header")
    };
    assert_eq!(name, "Authorization");
    assert_eq!(template.halves(), ("Bearer ", ""));
    assert_eq!(runnable.egress.domains, ["api.openai.com"]);
    assert_eq!(runnable.egress.schemes, ["https"]);
    assert_eq!(runnable.limits.timeout, "3m");
}

#[tokio::test]
async fn the_web_reagent_loads_and_asks_for_no_credential() {
    let athanor = athanor(2);
    let home = Home::filled(athanor).await;
    let read = home.read(athanor, |compendium, rows| {
        let entries = compendium.entries();
        let runnable = entries.runnable(rows, &entry("r:local.http"))?;
        let bytes = entries.artifact(rows, runnable.artifact.digest)?;
        Ok((runnable, bytes))
    });
    let (runnable, bytes) = read.await.unwrap();
    assert_eq!(runnable.entry, entry(HTTP));
    assert_eq!(bytes, shipped_file("r/http/2.0.4/reagent.wasm"));
    assert!(runnable.needs.is_empty());
    assert_eq!(runnable.egress.domains, ["*"]);
    assert_eq!(runnable.egress.schemes, ["https", "http"]);
    assert_eq!(runnable.egress.methods, ["GET", "POST", "HEAD"]);
    assert!(runnable.egress.allows("https", "example.com", "GET"));
    assert!(!runnable.egress.allows("https", "example.com", "DELETE"));
    assert_eq!(runnable.limits.timeout, "30s");
    assert_eq!(runnable.limits.rate_requests, 60);
}

#[tokio::test]
async fn both_reagents_are_runnable_and_a_tincture_is_not() {
    let athanor = athanor(3);
    let home = Home::filled(athanor).await;
    let read = home.read(athanor, |compendium, rows| {
        let entries = compendium.entries();
        let reagents = [HTTP, OPENAI].map(|named| entries.runnable(rows, &entry(named)));
        let others = [WEATHER, "r:local.http:9.9.9", "r:local.gone"]
            .map(|named| entries.runnable(rows, &entry(named)).unwrap_err().class);
        Ok((reagents, others))
    });
    let (reagents, others) = read.await.unwrap();
    let [http, openai] = reagents.map(Result::unwrap);
    assert_eq!((http.entry, openai.entry), (entry(HTTP), entry(OPENAI)));
    assert_eq!(others, [Class::NotFound; 3]);

    // An athanor nobody filled holds none of them.
    let empty = home.read(self::athanor(4), |compendium, rows| {
        let entries = compendium.entries();
        Ok([HTTP, OPENAI].map(|named| entries.runnable(rows, &entry(named)).is_err()))
    });
    assert_eq!(empty.await, Ok([true, true]));
}

#[tokio::test]
async fn the_weather_tincture_gets_a_frame_that_may_invoke_the_web_reagent_alone() {
    let athanor = athanor(5);
    let home = Home::filled(athanor).await;
    let told = Facts;
    let read = home.read(athanor, move |compendium, rows| {
        let policy = compendium
            .entries()
            .frame_policy(rows, &entry("t:local.weather-lookup"))?;
        let facts = told.frame(rows, &entry(WEATHER))?;
        let manifests =
            [WEATHER, HTTP, "t:local.gone"].map(|named| told.manifest(rows, &entry(named)));
        // A reagent has no frame.
        assert_eq!(told.frame(rows, &entry(HTTP))?, None);
        Ok((policy, facts, manifests))
    });
    let (policy, facts, manifests) = read.await.unwrap();
    assert_eq!(policy.entry(), &entry(WEATHER));
    assert_eq!(policy.page(), "index.html");
    assert_eq!(policy.title(), "weather-lookup");
    // An opaque origin: scripts, and nothing else a sandbox can allow.
    assert_eq!(policy.sandbox(), "allow-scripts");

    // What it invokes is within its policy, and nothing else is.
    assert!(policy.may_invoke(&entry(HTTP)));
    for undeclared in [
        OPENAI,
        "r:local.http:2.0.5",
        "r:local.http",
        "r:local.files:1.0.3",
    ] {
        assert!(!policy.may_invoke(&entry(undeclared)), "{undeclared}");
    }
    let facts = facts.unwrap();
    assert_eq!(facts.invokes, [entry(HTTP)]);
    assert_eq!(facts.manifest, policy.manifest());
    assert!(facts.requests.is_empty());
    let [weather, http, gone] = manifests.map(Result::unwrap);
    assert_eq!(weather, Some(policy.manifest()));
    assert!(http.is_some() && gone.is_none());

    let frame = FrameId::mint(1, [7; 10]);
    // The SDK is one script, named by its hash: nothing else of the
    // kernel's is a frame's to load.
    for unread in [
        "/_k/",
        "/_k/a/b.js",
        "/_k/abc.css",
        "/_t/abc.js",
        "/_k/../x.js",
    ] {
        assert_eq!(compendium::SdkScript::parse(unread), None, "{unread}");
    }
    let sdk = compendium::SdkScript::parse("/_k/3f9a0c.js").unwrap();
    let policy = policy.content_security_policy("https://home.example", frame, &sdk);
    let own = format!("https://home.example/_t/{frame}/");
    assert_eq!(
        policy,
        format!(
            "default-src 'none'; script-src {own} https://home.example/_k/3f9a0c.js; style-src {own}; \
             img-src {own} data: blob:; font-src {own}; connect-src 'none'; frame-src 'none'; \
             form-action 'none'; base-uri 'none'; sandbox allow-scripts"
        )
    );
}

/// A seed folder of a test's own, holding one reagent.
fn folder(name: &str, component: &[u8]) -> PathBuf {
    release("first", name, "1.0.0", component)
}

/// The seed folder of the release `release`, holding one reagent at
/// `version`.
fn release(release: &str, name: &str, version: &str, component: &[u8]) -> PathBuf {
    let process = std::process::id();
    let root = std::env::temp_dir().join(format!("cyfr-seed-{process}-{release}-{name}"));
    let version = root.join("entries/local/r").join(name).join(version);
    std::fs::create_dir_all(&version).unwrap();
    let named = version.file_name().unwrap().to_str().unwrap();
    let manifest = format!(r#"{{"name":"{name}","publisher":"local","version":"{named}"}}"#);
    std::fs::write(version.join("cyfr-manifest.json"), manifest).unwrap();
    std::fs::write(version.join("reagent.wasm"), component).unwrap();
    root
}

#[tokio::test]
async fn a_stored_version_never_changes_in_any_athanor() {
    const COMPONENT: &[u8] = b"\0asm\x0d\0\x01\0 one";
    let home = Home::new();
    let named = entry("r:local.fixed:1.0.0");
    let first = Shipped::read(&folder("fixed", COMPONENT), &named);
    let first = first.unwrap();
    assert_eq!(home.fill(athanor(7), vec![first.clone()]).await, Ok(1));
    // The same bytes again, here or in another athanor, are the same version.
    assert_eq!(home.fill(athanor(7), vec![first.clone()]).await, Ok(1));
    assert_eq!(home.fill(athanor(8), vec![first]).await, Ok(1));

    let changed = release("second", "fixed", "1.0.0", b"\0asm\x0d\0\x01\0 two");
    let changed = Shipped::read(&changed, &named).unwrap();
    for athanor in [athanor(7), athanor(9)] {
        let refused = home.fill(athanor, vec![changed.clone()]).await.unwrap_err();
        assert_eq!(refused.reason.as_str(), "version_immutable");
    }
    let kept = home.read(athanor(7), move |compendium, rows| {
        let entries = compendium.entries();
        let runnable = entries.runnable(rows, &named)?;
        entries.artifact(rows, runnable.artifact.digest)
    });
    assert_eq!(kept.await.unwrap(), COMPONENT);
}

#[test]
fn bytes_that_are_no_component_and_a_manifest_of_another_entry_are_not_read() {
    let module = folder("module", b"\0asm\x01\0\0\0");
    let refused = Shipped::read(&module, &entry("r:local.module:1.0.0")).map(drop);
    assert_eq!(refused.unwrap_err().reason.as_str(), "reagent_invalid");
    // The folder of one version read as another's.
    let refused = Shipped::read(&module, &entry("r:local.module:1.0.1")).map(drop);
    assert_eq!(refused.unwrap_err().class, Class::Corrupt);
    let refused = Shipped::read(&seed_root_of_none(), &entry(HTTP)).map(drop);
    assert_eq!(refused.unwrap_err().reason.as_str(), "seed_unreadable");
}

fn seed_root_of_none() -> PathBuf {
    std::env::temp_dir().join("cyfr-seed-of-none")
}

#[tokio::test]
async fn two_copies_of_one_version_with_other_bytes_fill_nothing() {
    let home = Home::new();
    let named = entry("r:local.twice:1.0.0");
    let one = Shipped::read(
        &release("one", "twice", "1.0.0", b"\0asm\x0d\0\x01\0 one"),
        &named,
    );
    let other = Shipped::read(
        &release("other", "twice", "1.0.0", b"\0asm\x0d\0\x01\0 other"),
        &named,
    );
    let (one, other) = (one.unwrap(), other.unwrap());
    let beside = Shipped::read(
        &folder("beside", b"\0asm\x0d\0\x01\0"),
        &entry("r:local.beside:1.0.0"),
    );
    // Neither of the two is stored, and nothing that came with them.
    let batch = vec![beside.unwrap(), one.clone(), other];
    let refused = home.fill(athanor(10), batch).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "version_immutable");
    let held = home.read(athanor(10), |compendium, rows| {
        let entries = compendium.entries();
        let missing = |named: &str| entries.inspect(rows, &entry(named)).is_err();
        Ok(missing("r:local.twice:1.0.0") && missing("r:local.beside:1.0.0"))
    });
    assert_eq!(held.await, Ok(true));
    // The same copy twice is one version.
    assert_eq!(home.fill(athanor(10), vec![one.clone(), one]).await, Ok(2));
}

#[tokio::test]
async fn a_fill_never_changes_the_version_an_athanor_runs() {
    let home = Home::new();
    let version = |version: &str| {
        let named = entry(&format!("r:local.kept:{version}"));
        let root = release(
            version,
            "kept",
            version,
            format!("\0asm\x0d\0\x01\0 {version}").as_bytes(),
        );
        Shipped::read(&root, &named).unwrap()
    };
    assert_eq!(home.fill(athanor(11), vec![version("1.0.0")]).await, Ok(1));
    // A later release ships a newer version: it is held, and offered.
    assert_eq!(home.fill(athanor(11), vec![version("1.1.0")]).await, Ok(1));
    let read = home.read(athanor(11), |compendium, rows| {
        let entries = compendium.entries();
        let active = entries.runnable(rows, &entry("r:local.kept"))?.entry;
        let newer = entries.runnable(rows, &entry("r:local.kept:1.1.0"))?.entry;
        Ok((active, newer))
    });
    let (active, newer) = read.await.unwrap();
    assert_eq!(active, entry("r:local.kept:1.0.0"));
    assert_eq!(newer, entry("r:local.kept:1.1.0"));
    // An athanor that runs none of it runs the one it is filled with.
    assert_eq!(home.fill(athanor(12), vec![version("1.1.0")]).await, Ok(1));
    let fresh = home.read(athanor(12), |compendium, rows| {
        Ok(compendium
            .entries()
            .runnable(rows, &entry("r:local.kept"))?
            .entry)
    });
    assert_eq!(fresh.await, Ok(entry("r:local.kept:1.1.0")));
}

#[tokio::test]
async fn the_gate_of_one_opening_is_told_nothing_of_another_s_entries() {
    // Two openings whose athanors share an id.
    let (first, second) = (Home::filled(athanor(13)).await, Home::new());
    async fn told(home: &Home) -> Result<(bool, bool, bool), Refusal> {
        let facts = Facts;
        let read = home.read(athanor(13), move |compendium, rows| {
            let manifest = facts.manifest(rows, &entry(HTTP))?;
            let frame = facts.frame(rows, &entry(WEATHER))?;
            let runnable = compendium.entries().runnable(rows, &entry(HTTP)).is_ok();
            Ok((manifest.is_some(), frame.is_some(), runnable))
        });
        read.await
    }
    assert_eq!(told(&first).await, Ok((true, true, true)));
    assert_eq!(told(&second).await, Ok((false, false, false)));
}

#[tokio::test]
async fn a_fill_whose_transaction_does_not_commit_leaves_no_entry() {
    let home = Home::new();
    let shipped = Shipped::all(&seed()).unwrap();
    let compendium = home.compendium.clone();
    let undone = home.sanctum.store().write(Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor(14));
        let rows = tx.athanor(&grant);
        compendium.seed().fill(&rows, &shipped)?;
        // Within the transaction it is all there.
        assert!(compendium.entries().runnable(&rows, &entry(HTTP)).is_ok());
        Err::<(), _>(Refusal::new(
            Class::Conflict,
            prima::Reason::new("undone"),
            "No.",
        ))
    });
    assert!(undone.await.is_err());
    // Nothing of it is: no entry runs, in this athanor or as a version of
    // the home another could be told it holds.
    let left = home.read(athanor(14), |compendium, rows| {
        let entries = compendium.entries();
        let gone = |named: &str| entries.inspect(rows, &entry(named)).is_err();
        Ok([HTTP, OPENAI, WEATHER].map(gone))
    });
    assert_eq!(left.await, Ok([true; 3]));
    // And the same fill, committed, is whole.
    let shipped = Shipped::all(&seed()).unwrap();
    assert_eq!(home.fill(athanor(14), shipped).await, Ok(3));
}

/// Signs `account` in at a home whose Gate decides by its own rows.
async fn signs_in(sanctum: &Sanctum, account: &Account) -> Caller {
    const ORIGIN: &str = "https://home.example";
    let people = sanctum.people();
    let asked = people.challenge(ORIGIN).await.unwrap();
    let answer = SignInAnswer {
        signed: account.passkey_signs(&asked.request),
        origin: ORIGIN.to_owned(),
        ingress: Ingress::Loopback,
    };
    let session = people.sign_in(answer).await.unwrap();
    let browser = people.session(&session.token, ORIGIN, Ingress::Loopback);
    browser.await.unwrap().into()
}

#[tokio::test]
async fn an_athanor_is_filled_as_it_is_made_and_never_again() {
    let tasks = Arc::new(Inline::default());
    let parts = Parts {
        entries: Arc::new(Facts),
        directory: Arc::new(Directory::holding(&[&alice()])),
        catalog: compendium::ops::declare(prima::Catalog::default()),
        tasks: tasks.clone(),
        ..Parts::default()
    };
    let sanctum = Arc::new(LiveGate.sanctum(parts.with_domains(&[compendium::DOMAIN])));
    let shipped = Shipped::all(&seed()).unwrap();
    let builds = Arc::new(FakeBuilds::default());
    let compendium = Compendium::new(sanctum.clone(), builds, Arc::new(NoQuota), shipped);
    let compendium = Arc::new(compendium);

    let me = signs_in(&sanctum, &alice()).await;
    // Whoever signed in opens a frame of the tincture, once they hold it.
    let opens = async || {
        let call = RawCall::of(&FrameOpenArgs {
            entry: entry("t:local.weather-lookup"),
        });
        let call = call.unwrap();
        let first = compendium.clone();
        let opened = sanctum.gate().answer::<FrameOpen>(
            &me,
            call,
            |call| Box::pin(async move { FrameHandlers::open(&*first, call).await }),
            sanctum::unrepeatable,
        );
        opened.await.map(|answer| answer.get().to_owned())
    };
    // The record is owed, and nobody has reacted to it yet.
    assert!(opens().await.is_err());
    compendium.start();
    let (ends, fills) = tasks.take("compendium.fill").unwrap();
    let fills = tokio::spawn(fills);
    let opened = tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            if let Ok(opened) = opens().await {
                return opened;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    });
    let opened = opened.await.expect("it is filled");
    assert!(opened.contains("t:local.weather-lookup:0.5.0"), "{opened}");
    ends.cancel();
    assert_eq!(fills.await.unwrap(), Exit::Done);

    // A consumer that starts again goes on from its place, and one who
    // signs in again makes no second athanor.
    signs_in(&sanctum, &alice()).await;
    compendium.start();
    let (ends, fills) = tasks.take("compendium.fill").unwrap();
    ends.cancel();
    assert_eq!(fills.await, Exit::Done);
    assert!(opens().await.is_ok());
}
