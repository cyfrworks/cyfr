// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The shipped seed entries, loaded as they are into an athanor.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use arca::ScopedRead;
use compendium::ops::{FrameHandlers, FrameOpen, FrameOpenArgs};
use compendium::ports::Facts;
use compendium::testkit::{FakeBuilds, seed_folder};
use compendium::{Compendium, SHIPPED, Shipped};
use prima::digest::Digest;
use prima::entry::EntryKind;
use prima::task::Exit;
use prima::teller::Placement;
use prima::{AthanorId, Class, FrameId, Ingress, Refusal};
use sanctum::testing::{Account, Directory, Inline, LiveGate, NoQuota, Parts, alice};
use sanctum::{Caller, EntryFacts, RawCall, Sanctum};

use crate::support::{Home, entry};

const HTTP: &str = "r:local.http:2.0.4";
const OPENAI: &str = "r:local.openai:2.0.3";
const WEATHER: &str = "t:local.weather-lookup:0.5.0";

/// A shipped file, as the release holds it.
fn shipped_file(path: &str) -> Vec<u8> {
    std::fs::read(seed_folder().join("entries/local").join(path)).unwrap()
}

/// An athanor no other test reads.
fn athanor(number: u8) -> AthanorId {
    AthanorId::mint(1, [number; 10])
}

/// A home whose `athanor` holds what the release fills one with.
async fn filled(athanor: AthanorId) -> Home {
    let home = Home::new();
    let shipped = Shipped::all(&seed_folder()).unwrap();
    assert_eq!(home.fill(athanor, &shipped).await, Ok(SHIPPED.len()));
    home
}

/// The entries of the seed folder, each at its version, by its folders.
fn in_the_folder() -> Vec<String> {
    let below = |folder: &Path| {
        let items = std::fs::read_dir(folder).unwrap();
        items.map(|item| item.unwrap().path()).collect::<Vec<_>>()
    };
    let name = |path: &Path| path.file_name().unwrap().to_str().unwrap().to_owned();
    let mut found = Vec::new();
    for namespace in below(&seed_folder().join("entries")) {
        for kind in below(&namespace) {
            for named in below(&kind) {
                for version in below(&named) {
                    let [of, kind, named, version] =
                        [&namespace, &kind, &named, &version].map(|it| name(it));
                    found.push(format!("{kind}:{of}.{named}:{version}"));
                }
            }
        }
    }
    found.sort();
    found
}

#[tokio::test]
async fn every_entry_the_release_ships_is_read_whole_and_runs_in_a_new_athanor() {
    assert_eq!(in_the_folder(), SHIPPED);
    let shipped = Shipped::all(&seed_folder()).unwrap();
    let athanor = athanor(15);
    let home = Home::new();
    assert_eq!(home.fill(athanor, &shipped).await, Ok(SHIPPED.len()));
    for one in shipped {
        let named = one.entry().clone();
        let read = home.read(athanor, move |compendium, rows| {
            // The one that is active, as the release has it.
            let unversioned = named.unversioned();
            let entries = compendium.entries();
            let view = entries.inspect(rows, &unversioned)?;
            assert_eq!(view.entry, named);
            assert_eq!(view.manifest, one.manifest());
            let version = entries.version(rows, &unversioned)?;
            match named.kind {
                EntryKind::Reagent => {
                    let runnable = entries.runnable(rows, &unversioned)?;
                    assert_eq!(runnable.artifact.digest, one.artifact());
                }
                EntryKind::Tincture => {
                    let policy = entries.frame_policy(rows, &version)?;
                    assert_eq!(policy.entry(), &named);
                }
            }
            Ok(())
        });
        read.await.unwrap();
    }
}

#[tokio::test]
async fn the_model_reagent_loads_with_its_key_attached_at_its_own_host() {
    let athanor = athanor(1);
    let home = filled(athanor).await;
    let read = home.read(athanor, |compendium, rows| {
        let entries = compendium.entries();
        let runnable = entries.runnable(rows, &entry("r:local.openai"))?;
        // The active version is the one shipped, found at its version too.
        assert_eq!(runnable, entries.runnable(rows, &entry(OPENAI))?);
        assert_eq!(runnable.entry, entry(OPENAI));
        let view = entries.inspect(rows, &entry(OPENAI))?;
        assert_eq!(view.manifest, runnable.manifest);
        assert!(view.description.starts_with("OpenAI's models"));
        assert_eq!(runnable.artifact.scope, rows.scope());
        Ok(runnable)
    });
    let runnable = read.await.unwrap();
    let bytes = home
        .compendium
        .entries()
        .artifact(&runnable.artifact)
        .await
        .unwrap();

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
    let home = filled(athanor).await;
    let read = home.read(athanor, |compendium, rows| {
        compendium.entries().runnable(rows, &entry("r:local.http"))
    });
    let runnable = read.await.unwrap();
    let bytes = home
        .compendium
        .entries()
        .artifact(&runnable.artifact)
        .await
        .unwrap();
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
    let home = filled(athanor).await;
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
    let home = filled(athanor).await;
    let told = Facts;
    let read = home.read(athanor, move |compendium, rows| {
        let entries = compendium.entries();
        let version = entries.version(rows, &entry("t:local.weather-lookup"))?;
        let policy = entries.frame_policy(rows, &version)?;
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
    assert!(policy.allows(&compendium::Ask::Invoke(&entry(HTTP))));
    for undeclared in [
        OPENAI,
        "r:local.http:2.0.5",
        "r:local.http",
        "r:local.files:1.0.3",
    ] {
        assert!(
            !policy.allows(&compendium::Ask::Invoke(&entry(undeclared))),
            "{undeclared}"
        );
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

/// A component that does nothing, told from every other by `mark`.
pub fn component(mark: &str) -> Vec<u8> {
    let section = [&[4][..], b"mark", mark.as_bytes()].concat();
    let length = u8::try_from(section.len()).unwrap();
    assert!(length < 128);
    [b"\0asm\x0d\0\x01\0\0", &[length][..], &section].concat()
}

/// The WIT of such a component.
pub const EMPTY_WIT: &str = "package local:empty;\nworld empty {}\n";

/// The seed folder of the release `release`, holding one reagent at
/// `version`, whose manifest says `more`. Another release's has other bytes.
/// Each call makes a folder of its own, which goes with what it answers.
pub fn release(release: &str, name: &str, version: &str, more: &str) -> Folder {
    let manifest =
        format!(r#"{{"name":"{name}","publisher":"local","version":"{version}"{more}}}"#);
    let files = [
        ("cyfr-manifest.json", manifest.as_bytes()),
        ("reagent.wasm", &component(&format!("{release} {version}"))),
        ("wit/world.wit", EMPTY_WIT.as_bytes()),
    ];
    holding(&format!("r/{name}/{version}"), &files)
}

/// The same, holding one tincture of one page.
pub fn tincture(name: &str, version: &str) -> Folder {
    let manifest = format!(
        r#"{{"name":"{name}","publisher":"local","version":"{version}","tincture":{{"entry":"index.html"}}}}"#
    );
    let page = format!("<!doctype html><title>{name} {version}</title>");
    let files = [
        ("cyfr-manifest.json", manifest.as_bytes()),
        ("index.html", page.as_bytes()),
    ];
    holding(&format!("t/{name}/{version}"), &files)
}

/// A seed folder with `files` in the local entry's folder `at`.
pub fn holding(at: &str, files: &[(&str, &[u8])]) -> Folder {
    static MADE: AtomicU64 = AtomicU64::new(0);
    let (process, made) = (std::process::id(), MADE.fetch_add(1, Ordering::Relaxed));
    let root = std::env::temp_dir().join(format!("cyfr-seed-{process}-{made}"));
    for (path, bytes) in files {
        let file = root.join("entries/local").join(at).join(path);
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(file, bytes).unwrap();
    }
    Folder(root)
}

/// A folder of a test's own.
pub struct Folder(PathBuf);

impl std::ops::Deref for Folder {
    type Target = Path;

    fn deref(&self) -> &Path {
        &self.0
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        drop(std::fs::remove_dir_all(&self.0));
    }
}

#[test]
fn a_release_is_read_whole_while_others_are_made() {
    let made = || {
        for _ in 0..40 {
            let root = release("first", "raced", "1.0.0", "");
            let read = Shipped::read(&root, &entry("r:local.raced:1.0.0"));
            assert!(read.is_ok(), "{:?}", read.map(drop));
        }
    };
    std::thread::scope(|scope| {
        for _ in 0..4 {
            scope.spawn(made);
        }
    });
}

fn read(of: &str, name: &str, version: &str) -> Shipped {
    let named = entry(&format!("r:local.{name}:{version}"));
    Shipped::read(&release(of, name, version, ""), &named).unwrap()
}

#[tokio::test]
async fn a_stored_version_never_changes_in_any_athanor() {
    let home = Home::new();
    let first = read("first", "fixed", "1.0.0");
    // The same bytes again, here or in another athanor, are the same version.
    for athanor in [athanor(7), athanor(7), athanor(8)] {
        assert_eq!(
            home.fill(athanor, std::slice::from_ref(&first)).await,
            Ok(1)
        );
    }
    let changed = read("second", "fixed", "1.0.0");
    assert_ne!(first.artifact(), changed.artifact());
    for athanor in [athanor(7), athanor(8)] {
        let refused = home
            .fill(athanor, std::slice::from_ref(&changed))
            .await
            .unwrap_err();
        assert_eq!(refused.reason.as_str(), "version_immutable");
    }
    let kept = home.read(athanor(7), move |compendium, rows| {
        compendium.entries().runnable(rows, &entry("r:local.fixed"))
    });
    let kept = kept.await.unwrap().artifact;
    assert_eq!(kept.digest, first.artifact());
    let bytes = home.compendium.entries().artifact(&kept).await.unwrap();
    assert_eq!(bytes, component("first 1.0.0"));
}

#[test]
fn bytes_that_are_no_component_and_a_manifest_of_another_entry_are_not_read() {
    let module = release("first", "module", "1.0.0", "");
    let named = entry("r:local.module:1.0.0");
    assert!(Shipped::read(&module, &named).is_ok());
    let folder = module.join("entries/local/r/module/1.0.0");
    std::fs::write(folder.join("reagent.wasm"), b"\0asm\x01\0\0\0").unwrap();
    let refused = Shipped::read(&module, &named).map(drop);
    assert_eq!(refused.unwrap_err().reason.as_str(), "reagent_invalid");
    // The folder of one version read as another's.
    let refused = Shipped::read(&module, &entry("r:local.module:1.0.1")).map(drop);
    assert_eq!(refused.unwrap_err().class, Class::Corrupt);
    let none = std::env::temp_dir().join("cyfr-seed-of-none");
    let refused = Shipped::read(&none, &entry(HTTP)).map(drop);
    assert_eq!(refused.unwrap_err().reason.as_str(), "seed_unreadable");
}

/// A link, whichever part of an entry it stands for, is not followed: the rest
/// of a release is not read without it either.
#[cfg(unix)]
#[test]
fn a_link_in_a_release_is_not_read() {
    use std::os::unix::fs::symlink;

    let page = |tag: &str| {
        let folder = tincture("linked", "1.0.0");
        std::fs::write(folder.join("outside.html"), tag).unwrap();
        folder
    };
    let refused = |root: &Path, named: &str| {
        let refused = Shipped::read(root, &entry(named)).map(drop);
        assert_eq!(refused.unwrap_err().reason.as_str(), "seed_unreadable");
    };
    let at = "entries/local/t/linked/1.0.0";
    for path in ["index.html", "cyfr-manifest.json", "beside.js", "assets"] {
        let root = page("outside");
        let link = root.join(at).join(path);
        drop(std::fs::remove_file(&link));
        symlink(root.join("outside.html"), link).unwrap();
        refused(&root, "t:local.linked:1.0.0");
    }
    // The folder of a version, of an entry, or of a kind.
    for part in [at, "entries/local/t/linked", "entries/local/t"] {
        let root = page("outside");
        std::fs::rename(root.join(part), root.join("elsewhere")).unwrap();
        symlink(root.join("elsewhere"), root.join(part)).unwrap();
        refused(&root, "t:local.linked:1.0.0");
    }
    let root = release("first", "linked", "1.0.0", "");
    let component = root.join("entries/local/r/linked/1.0.0/reagent.wasm");
    std::fs::rename(&component, root.join("elsewhere.wasm")).unwrap();
    symlink(root.join("elsewhere.wasm"), component).unwrap();
    refused(&root, "r:local.linked:1.0.0");
    // Its `wit` folder, whole.
    let root = release("first", "linked", "1.0.0", "");
    let wit = root.join("entries/local/r/linked/1.0.0/wit");
    std::fs::rename(&wit, root.join("elsewhere")).unwrap();
    symlink(root.join("elsewhere"), wit).unwrap();
    refused(&root, "r:local.linked:1.0.0");
    // What a build fetched is passed by, and a link that is called so is a
    // link.
    let root = page("outside");
    std::fs::create_dir(root.join("elsewhere")).unwrap();
    symlink(root.join("elsewhere"), root.join(at).join("node_modules")).unwrap();
    refused(&root, "t:local.linked:1.0.0");
}

/// What a tincture's build fetched beside its sources, links and all, is none
/// of what is shipped, and stops nothing of it.
#[cfg(unix)]
#[test]
fn the_packages_a_build_fetched_are_passed_by() {
    let named = entry("t:local.built:1.0.0");
    let root = tincture("built", "1.0.0");
    let as_shipped = Shipped::read(&root, &named).unwrap().artifact();
    let fetched = root.join("entries/local/t/built/1.0.0/node_modules");
    let deep = fetched.join("a/1/2/3/4/5/6/7/8/9");
    for folder in [&deep, &fetched.join(".bin")] {
        std::fs::create_dir_all(folder).unwrap();
    }
    std::os::unix::fs::symlink("../a/run.js", fetched.join(".bin/a")).unwrap();
    for nth in 0..300 {
        std::fs::write(fetched.join(format!("a/{nth}.js")), "0").unwrap();
    }
    assert_eq!(Shipped::read(&root, &named).unwrap().artifact(), as_shipped);
}

/// A name that is no text is no name a release gives a file.
#[cfg(target_os = "linux")]
#[test]
fn a_file_whose_name_is_no_text_is_not_read() {
    use std::os::unix::ffi::OsStrExt;

    let root = tincture("named", "1.0.0");
    let name = std::ffi::OsStr::from_bytes(b"a\xff.js");
    std::fs::write(root.join("entries/local/t/named/1.0.0").join(name), "0").unwrap();
    let refused = Shipped::read(&root, &entry("t:local.named:1.0.0")).map(drop);
    assert_eq!(refused.unwrap_err().reason.as_str(), "seed_unreadable");
}

#[tokio::test]
async fn two_copies_of_one_version_with_other_bytes_fill_nothing() {
    let home = Home::new();
    let (one, other) = (
        read("one", "twice", "1.0.0"),
        read("other", "twice", "1.0.0"),
    );
    // Neither of the two is stored, and nothing that came with them.
    let batch = [read("one", "beside", "1.0.0"), one.clone(), other];
    let refused = home.fill(athanor(10), &batch).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "version_immutable");
    let held = home.read(athanor(10), |compendium, rows| {
        let entries = compendium.entries();
        let missing = |named: &str| entries.inspect(rows, &entry(named)).is_err();
        Ok(missing("r:local.twice:1.0.0") && missing("r:local.beside:1.0.0"))
    });
    assert_eq!(held.await, Ok(true));
    // The same copy twice is one version.
    assert_eq!(home.fill(athanor(10), &[one.clone(), one]).await, Ok(2));
}

#[tokio::test]
async fn a_fill_never_changes_the_version_an_athanor_runs() {
    let home = Home::new();
    let [old, new] = ["1.0.0", "1.1.0"].map(|version| [read("first", "held", version)]);
    assert_eq!(home.fill(athanor(11), &old).await, Ok(1));
    // A later release ships a newer version: it is held, and offered.
    assert_eq!(home.fill(athanor(11), &new).await, Ok(1));
    let read = home.read(athanor(11), |compendium, rows| {
        let entries = compendium.entries();
        let active = entries.runnable(rows, &entry("r:local.held"))?.entry;
        let newer = entries.runnable(rows, &entry("r:local.held:1.1.0"))?.entry;
        Ok((active, newer))
    });
    let (active, newer) = read.await.unwrap();
    assert_eq!(active, entry("r:local.held:1.0.0"));
    assert_eq!(newer, entry("r:local.held:1.1.0"));
    // An athanor that runs none of it runs the one it is filled with.
    assert_eq!(home.fill(athanor(12), &new).await, Ok(1));
    let fresh = home.read(athanor(12), |compendium, rows| {
        Ok(compendium
            .entries()
            .runnable(rows, &entry("r:local.held"))?
            .entry)
    });
    assert_eq!(fresh.await, Ok(entry("r:local.held:1.1.0")));
}

#[tokio::test]
async fn the_gate_of_one_opening_is_told_nothing_of_another_s_entries() {
    // Two openings whose athanors share an id.
    let (first, second) = (filled(athanor(13)).await, Home::new());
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
    let shipped = Shipped::all(&seed_folder()).unwrap();
    let filling = home
        .compendium
        .seed()
        .stage(athanor(14), &shipped)
        .await
        .unwrap();
    let compendium = home.compendium.clone();
    let undone = home.sanctum.store().write(arca::Lane::Normal, move |tx| {
        let grant = arca::testkit::athanor(tx, athanor(14));
        let rows = tx.athanor(&grant);
        compendium.seed().fill(tx, &grant, filling)?;
        // Within the transaction it is all there.
        assert!(compendium.entries().runnable(&rows, &entry(HTTP)).is_ok());
        let undone = prima::Reason::new("undone");
        Err::<(), _>(Refusal::new(Class::Conflict, undone, "No."))
    });
    assert!(undone.await.is_err());
    // Nothing of it is: no entry runs, and none is told of.
    let left = home.read(athanor(14), |compendium, rows| {
        let entries = compendium.entries();
        let gone = |named: &str| entries.inspect(rows, &entry(named)).is_err();
        Ok([HTTP, OPENAI, WEATHER].map(gone))
    });
    assert_eq!(left.await, Ok([true; 3]));
    // And the same fill, committed, is whole.
    assert_eq!(home.fill(athanor(14), &shipped).await, Ok(SHIPPED.len()));
}

/// Signs `account` in at a home whose Gate decides by its own rows.
pub async fn signs_in(sanctum: &Sanctum, account: &Account) -> Caller {
    const ORIGIN: &str = "https://home.example";
    let session = sanctum::testing::signs_in(sanctum, account, ORIGIN);
    let (people, session) = (sanctum.people(), session.await.unwrap());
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
    let shipped = Shipped::all(&seed_folder()).unwrap();
    let builds = Arc::new(FakeBuilds::default());
    let compendium = Compendium::new(sanctum.clone(), builds, Arc::new(NoQuota), shipped);
    let compendium = Arc::new(compendium);

    let me = signs_in(&sanctum, &alice()).await;
    // Whoever signed in opens a frame of the tincture, once they hold it.
    let opens = async || {
        let call = RawCall::of(&FrameOpenArgs {
            subject: None,
            entry: entry("t:local.weather-lookup"),
            thread: None,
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
