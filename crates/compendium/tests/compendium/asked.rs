// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a turn does for its person once they said that it may: each of these
//! operations asks them first, and does and sends nothing until then. The
//! Gate and the cards decide by a home's own rows, and the teller answers as
//! a registry would.

use std::collections::BTreeMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use arca::AthanorRead;
use arca::testkit::Clock;
use compendium::ops::registry::Registry;
use compendium::ops::{
    BuildCompile, BuildHandlers, BuildValidate, EntryActivate, EntryDeactivate,
    EntryDeactivateAnswer, EntryFork, EntryHandlers, EntryInspect, EntryPublish, EntryPull,
    EntryRemove, EntrySearch, RegistryAdd, RegistryHandlers, RegistryInspect, RegistrySearch,
    RegistrySet, SourceHandlers, SourceWrite,
};
use compendium::testkit::{FakeBuilds, keeps};
use compendium::{Provenance, Shipped};
use prima::dest::{Destination, HostPattern, Method, PathPrefix, Scheme};
use prima::digest::Digest;
use prima::op::{CameTo, TurnCard};
use prima::placement::Placement;
use prima::teller::{CredentialKind, Job};
use prima::{
    CardId, Catalog, EntryId, Generation, Refusal, ScopeId, ScopeSet, Seq, SharedThreadId, TurnId,
};
use sanctum::ops::{
    SystemAnswers, SystemCards, SystemForget, SystemHandlers, SystemSettle, system,
};
use sanctum::testing::{
    self, FakeCustody, Parts, answers_kept, athanor_of, card_state, person, store,
};
use sanctum::{
    Caller, Execution, ExecutionFences, Outcome, RawCall, RawSubject, TurnClaim, VaultEntry,
    unrepeatable,
};
use serde_json::value::to_raw_value;
use serde_json::{Value, json};

use crate::registry::{AT, OF, bundle, credential, head, published, signed_by, takes};
use crate::seed::{EMPTY_WIT, component, release, tincture};
use crate::support::{Home, entry, me};

/// The step of a turn that a test holds open, and the builds Compendium runs.
struct Fences(testing::Fences);

impl ExecutionFences for Fences {
    fn holds(&self, rows: &AthanorRead<'_, '_>, execution: Execution) -> Result<bool, Refusal> {
        match execution {
            Execution::Run { .. } => compendium::ports::Fences.holds(rows, execution),
            Execution::Turn { .. } => self.0.holds(rows, execution),
        }
    }

    fn read_scopes(
        &self,
        rows: &AthanorRead<'_, '_>,
        execution: Execution,
    ) -> Result<Option<ScopeSet>, Refusal> {
        self.0.read_scopes(rows, execution)
    }
}

/// Another credential of theirs for the first registry.
fn spare() -> EntryId {
    EntryId::mint(1, [9; 10])
}

/// Another registry its person has a credential for, and that credential.
const ELSEWHERE: &str = "https://203.0.113.8";

fn another() -> EntryId {
    EntryId::mint(1, [8; 10])
}

/// Has a source written at whichever revision it is at.
const NOW: u64 = u64::MAX;
/// Every entry a test touches.
const ENTRIES: [&str; 16] = [
    "r:local.kept",
    "r:local.other",
    "r:local.made",
    "r:local.more",
    "r:local.mine",
    "r:local.yours",
    "r:alice.sky",
    "r:alice.sea",
    "r:alice.weather",
    "t:local.page",
    "t:local.built",
    "t:local.mine",
    "t:local.yours",
    "t:local.longer",
    "s:local.kept",
    "s:local.pack",
];

fn manifest(name: &str, version: &str) -> String {
    format!(r#"{{"name":"{name}","publisher":"local","version":"{version}"}}"#)
}

/// A builder that makes both sources, at the first of their versions and at
/// the next.
fn builds() -> FakeBuilds {
    let mut builds = FakeBuilds::default();
    for name in ["made", "more"] {
        for version in ["1.0.0", "1.1.0"] {
            let source = manifest(name, version).into_bytes();
            let sources = FakeBuilds::sources(&[("cyfr-manifest.json".to_owned(), source)]);
            let outputs = vec![
                (
                    "reagent.wasm".to_owned(),
                    component(&format!("{name} {version}")),
                ),
                ("Cargo.lock".to_owned(), b"lock".to_vec()),
                ("wit/world.wit".to_owned(), EMPTY_WIT.as_bytes().to_vec()),
            ];
            builds = builds.builds(sources, Ok(outputs));
        }
    }
    let page = vec![("dist/index.html".to_owned(), b"<p>".to_vec())];
    for source in [
        BUILT.map(|(path, text)| (path, text.to_owned())).to_vec(),
        full(),
    ] {
        let source = source.into_iter();
        let source = source.map(|(path, text)| (path.to_owned(), text.into_bytes()));
        let source: Vec<_> = source.collect();
        builds = builds.builds(FakeBuilds::sources(&source), Ok(page.clone()));
    }
    builds
}

/// The same source with as much beside it as one holds, to the last byte.
fn full() -> Vec<(&'static str, String)> {
    let mut source = BUILT.map(|(path, text)| (path, text.to_owned())).to_vec();
    source.push(("src/more.ts", "/".repeat(900_000)));
    let bytes: usize = source.iter().map(|(_, text)| text.len()).sum();
    source.push(("src/rest.ts", "/".repeat(1024 * 1024 - bytes)));
    source
}

/// The source of a tincture that a tool builds.
const BUILT: [(&str, &str); 2] = [
    (
        "cyfr-manifest.json",
        r#"{"name":"built","publisher":"local","tincture":{"build":{"tool":"vite"},"entry":"dist/index.html"},"version":"1.0.0"}"#,
    ),
    ("src/main.ts", "let a: number;"),
];

/// A person at home, and their Aqua at work in one step of a turn.
struct Turned {
    home: Home,
    clock: Clock,
    me: Caller,
    turn: Caller,
    custody: FakeCustody,
    /// The step the turn is at.
    open: testing::Fences,
    step: Execution,
}

impl Turned {
    /// Two reagents and a tincture at several versions, two sources, two
    /// forks, and a credential for each of two registries.
    async fn new() -> Self {
        let (custody, open) = (FakeCustody::default(), testing::Fences::default());
        let clock = arca::testkit::clock();
        let parts = Parts {
            clock: clock.clone(),
            custody: custody.unkept(),
            fences: Arc::new(Fences(open.clone())),
            ..Home::parts()
        };
        let home = Home::live(Arc::new(builds()), parts);
        let caller = person(me());
        testing::known(&home.sanctum, &[&caller]).await;
        let (turn, fence) = (TurnId::mint(1, [1; 10]), Generation::FIRST);
        let step = Execution::Turn { turn, fence };
        open.open(me(), step);
        let turned = Self {
            me: caller,
            turn: Caller::Turn(TurnClaim::new(turn, fence, me(), None)),
            custody,
            open,
            step,
            clock,
            home,
        };
        for name in ["kept", "other"] {
            for version in ["1.0.0", "1.1.0", "1.2.0"] {
                turned.ships("asked", name, version).await;
            }
        }
        for version in ["1.0.0", "1.1.0"] {
            let named = entry(&format!("t:local.page:{version}"));
            let shipped = Shipped::read(&tincture("page", version), &named).unwrap();
            let filled = turned.home.fill(athanor_of(me()), &[shipped]).await;
            filled.unwrap();
        }
        for name in ["made", "more"] {
            turned.writes_manifest(name, 0, "1.0.0").await;
        }
        for into in ["r:alice.sky", "r:alice.sea"] {
            let forks = json!({ "entry": "r:local.kept:1.0.0", "into": into });
            turned.does("entry.fork", forks).await;
        }
        for (id, name, host, port) in [
            (credential(), "My registry", "203.0.113.7", 5_000),
            (spare(), "My spare", "203.0.113.7", 5_000),
            (another(), "The other one", "203.0.113.8", 443),
        ] {
            let kept = VaultEntry {
                entry: id,
                revision: 1,
                name: name.to_owned(),
                destination: Destination {
                    hosts: vec![HostPattern::parse(host).unwrap()],
                    scheme: Scheme::Https,
                    port,
                    methods: vec![Method::Get, Method::Head],
                    paths: Vec::new(),
                },
                placement: Some(Placement::declared("authorization: Bearer {}")),
                disclosable: false,
                live: true,
                entered: 1,
                expires_at: None,
            };
            store(&turned.home.sanctum, me(), CredentialKind::Registry, kept).await;
        }
        turned.uses(credential()).await;
        turned
    }

    /// Release `of` ships `r:local.{name}` at `version`.
    async fn ships(&self, of: &str, name: &str, version: &str) {
        let root = release(
            of,
            name,
            version,
            r#","defaults":{"days":3,"to":"https://a.example/"}"#,
        );
        let named = entry(&format!("r:local.{name}:{version}"));
        let shipped = Shipped::read(&root, &named).unwrap();
        self.home.fill(athanor_of(me()), &[shipped]).await.unwrap();
    }

    /// Its person has the source of `r:local.{name}` make `version`.
    async fn writes_manifest(&self, name: &str, at: u64, version: &str) {
        let writes = json!({
            "entry": format!("r:local.{name}"),
            "at": at,
            "path": "cyfr-manifest.json",
            "content": { "text": manifest(name, version) },
        });
        self.does("source.write", writes).await;
    }

    /// Its person uses both registries, the first with `credential`.
    async fn uses(&self, credential: EntryId) {
        let of = |address: &str, credential| Registry {
            address: address.to_owned(),
            credential: Some(credential),
        };
        let registries = vec![of(AT, credential), of(ELSEWHERE, another())];
        let compendium = &self.home.compendium;
        compendium::testkit::chooses(compendium, athanor_of(me()), registries).await;
    }

    /// The call of `named` that `who` makes, under a key of its own.
    async fn calls(&self, who: &Caller, named: &str, args: Value) -> Result<Value, Refusal> {
        let mut args = args;
        if args["at"] == NOW {
            let inspects = json!({ "entry": args["entry"] });
            let read = Box::pin(self.calls(&self.me, "entry.inspect", inspects)).await?;
            args["at"] = read["entry"]["source"]["revision"].clone();
        }
        static KEYS: AtomicU64 = AtomicU64::new(0);
        let key = format!("call-{}", KEYS.fetch_add(1, Ordering::Relaxed));
        self.calls_under(who, named, args, key).await
    }

    async fn calls_under(
        &self,
        who: &Caller,
        named: &str,
        args: Value,
        key: String,
    ) -> Result<Value, Refusal> {
        let answered = self.answers(who, named, args, key).await;
        let answered = answered.map_err(|why| why.refusal().clone())?;
        Ok(serde_json::from_str(answered.get()).unwrap())
    }

    /// Their turn has read `scope` too.
    fn has_read(&self, scope: ScopeId) {
        let read = ScopeSet::from_iter([scope]);
        self.open.reads(me(), self.step, &read);
    }

    /// What their turn has read by being answered.
    async fn reads(&self, named: &str, args: &Value) -> ScopeSet {
        let key = "reads".to_owned();
        let answered = self.answers(&self.turn, named, args.clone(), key).await;
        answered.unwrap().read
    }

    async fn answers(&self, who: &Caller, named: &str, args: Value, key: String) -> Outcome {
        let raw = RawCall {
            idem: Some(key),
            ..RawCall::new(to_raw_value(&args).unwrap().into())
        };
        let gate = self.home.sanctum.gate();
        let (first, again) = (self.home.compendium.clone(), self.home.compendium.clone());
        macro_rules! answer {
            ($of:ty, $handlers:ident :: $does:ident) => {
                gate.answer::<$of>(
                    who,
                    raw,
                    |call| Box::pin(async move { $handlers::$does(&*first, call).await }),
                    unrepeatable,
                )
                .await
            };
        }
        match named {
            "build.compile" => {
                let repeats = |call| -> prima::task::BoxFuture<'static, _> {
                    Box::pin(async move { BuildHandlers::compile_repeat(&*again, call).await })
                };
                let does = |call| -> prima::task::BoxFuture<'static, _> {
                    Box::pin(async move { BuildHandlers::compile(&*first, call).await })
                };
                gate.answer::<BuildCompile>(who, raw, does, repeats).await
            }
            "entry.activate" => answer!(EntryActivate, EntryHandlers::activate),
            "entry.deactivate" => answer!(EntryDeactivate, EntryHandlers::deactivate),
            "entry.fork" => answer!(EntryFork, EntryHandlers::fork),
            "entry.inspect" => answer!(EntryInspect, EntryHandlers::inspect),
            "entry.publish" => {
                let repeats = |call| -> prima::task::BoxFuture<'static, _> {
                    Box::pin(async move { EntryHandlers::publish_repeat(&*again, call).await })
                };
                let does = |call| -> prima::task::BoxFuture<'static, _> {
                    Box::pin(async move { EntryHandlers::publish(&*first, call).await })
                };
                gate.answer::<EntryPublish>(who, raw, does, repeats).await
            }
            "entry.pull" => answer!(EntryPull, EntryHandlers::pull),
            "entry.remove" => answer!(EntryRemove, EntryHandlers::remove),
            "registry.add" => answer!(RegistryAdd, RegistryHandlers::add),
            "registry.inspect" => answer!(RegistryInspect, RegistryHandlers::inspect),
            "registry.search" => answer!(RegistrySearch, RegistryHandlers::search),
            "registry.set" => answer!(RegistrySet, RegistryHandlers::set),
            "source.write" => answer!(SourceWrite, SourceHandlers::write),
            "build.validate" => answer!(BuildValidate, BuildHandlers::validate),
            "entry.search" => answer!(EntrySearch, EntryHandlers::search),
            _ => panic!("{named} is called by no test"),
        }
    }

    /// Their turn does it once its person said yes.
    async fn does_in_a_turn(&self, named: &str, args: &Value) {
        let asked = self.calls(&self.turn, named, args.clone()).await.unwrap();
        let card = CardId::parse(asked["asked"]["card"].as_str().unwrap()).unwrap();
        self.says(card, "allow_once").await.unwrap();
        self.goes(named, args).await;
    }

    /// Their registries with what `changes` says in place of what they have.
    async fn sets(&self, changes: Value) -> Result<Value, Refusal> {
        let there = self.does("registry.inspect", json!({})).await;
        let there = &there["registries"];
        let mut args = json!({
            "seen": there["revision"],
            "registries": there["registries"],
            "namespaces": there["namespaces"],
        });
        for (name, changed) in changes.as_object().unwrap() {
            args[name] = changed.clone();
        }
        self.calls(&self.me, "registry.set", args).await
    }

    /// Its person does it themselves, whom nobody asks.
    async fn does(&self, named: &str, args: Value) -> Value {
        let done = self.calls(&self.me, named, args).await;
        let done = done.unwrap_or_else(|why| panic!("{named}: {why}"));
        assert!(done.get("asked").is_none(), "{named} asks its own person");
        done
    }

    /// Their turn does it, and nobody is asked any more.
    async fn goes(&self, named: &str, args: &Value) -> Value {
        let done = self.calls(&self.turn, named, args.clone()).await;
        let done = done.unwrap_or_else(|why| panic!("{named} {args}: {why}"));
        assert!(done.get("asked").is_none(), "{named} {args} is asked about");
        done
    }

    /// The card a turn's call is answered with. Nothing was done: nothing is
    /// changed, nothing is stored for it, and nothing was sent.
    async fn asked(&self, named: &str, args: &Value) -> CardId {
        self.home.sanctum.store().collect().await.unwrap();
        let (before, sent) = (self.stands().await, self.custody.asked().len());
        let answer = self.calls(&self.turn, named, args.clone()).await;
        let answer = answer.unwrap_or_else(|why| panic!("{named} {args}: {why}"));
        let card = answer["asked"]["card"].as_str();
        let card = card.unwrap_or_else(|| panic!("{named} {args}: {answer}"));
        assert_eq!(self.stands().await, before, "{named} changed something");
        assert_eq!(self.custody.asked().len(), sent, "{named} was sent");
        let left = self.home.sanctum.store().collect().await.unwrap();
        assert_eq!(left, 0, "{named} put something there");
        assert!(self.home.tasks.settle().await.is_empty(), "{named} began");
        CardId::parse(card).unwrap()
    }

    /// Why a turn's call is refused.
    async fn refused(&self, named: &str, args: &Value) -> String {
        let answer = self.calls(&self.turn, named, args.clone()).await;
        match answer {
            Ok(answer) => panic!("{named} {args}: {answer}"),
            Err(why) => why.reason.as_str().to_owned(),
        }
    }

    /// Everything its person reads of every entry a test touches.
    async fn stands(&self) -> BTreeMap<&'static str, Result<Value, String>> {
        let mut all = BTreeMap::new();
        for named in ENTRIES {
            let read = self.calls(&self.me, "entry.inspect", json!({ "entry": named }));
            let read = read.await.map_err(|why| why.reason.as_str().to_owned());
            all.insert(named, read);
        }
        all
    }

    /// What `named` is like for its person: the version that runs, how many
    /// there are, and the revision of its source.
    async fn holds(&self, named: &'static str) -> (Option<String>, usize, Option<u64>) {
        let all = self.stands().await;
        let Ok(read) = &all[named] else {
            return (None, 0, None);
        };
        let entry = &read["entry"];
        (
            entry["active"].as_str().map(str::to_owned),
            entry["versions"].as_array().unwrap().len(),
            entry["source"]["revision"].as_u64(),
        )
    }

    /// Its person says so on `card`, or why they cannot.
    async fn says(&self, card: CardId, verdict: &str) -> Result<(), String> {
        let args = json!({ "card": card, "revision": 0, "verdict": verdict });
        let sanctum = self.home.sanctum.clone();
        let raw = RawCall::new(to_raw_value(&args).unwrap().into());
        let gate = self.home.sanctum.gate();
        let settles = gate.answer::<SystemSettle>(
            &self.me,
            raw,
            move |call| Box::pin(async move { SystemHandlers::settle(&*sanctum, call).await }),
            unrepeatable,
        );
        let said = settles.await.map(drop);
        said.map_err(|why| why.refusal().reason.as_str().to_owned())
    }

    async fn state(&self, card: CardId) -> &'static str {
        card_state(&self.home.sanctum, card).await
    }

    /// The first card its person is shown, of all there ever was.
    async fn first_card(&self) -> system::Card {
        let sanctum = &self.home.sanctum;
        let subject = RawSubject(to_raw_value(&json!({})).unwrap().into());
        let grant = sanctum.gate().open::<SystemCards>(&self.me, subject);
        let cards = SystemHandlers::cards(&**sanctum, grant.await.unwrap(), None::<Seq>);
        cards.await.unwrap().next().await.unwrap().data
    }

    /// What they are shown on the card that is the only one: its title, its
    /// sentence, and each fact as it is labelled, with a `?` where somebody
    /// else wrote it.
    async fn shown(&self, card: CardId) -> (String, Option<String>, Vec<(String, String)>) {
        let shown = self.first_card().await;
        assert_eq!(shown.card, card);
        let facts = shown.facts.into_iter().map(|fact| {
            let mark = if fact.untrusted { "?" } else { "" };
            (format!("{}{mark}", fact.label), fact.value)
        });
        (shown.title, shown.sentence, facts.collect())
    }

    /// Takes back every answer of theirs that stands.
    async fn forgets(&self) {
        let sanctum = self.home.sanctum.clone();
        let raw = RawCall::new(to_raw_value(&json!({})).unwrap().into());
        let gate = self.home.sanctum.gate();
        let of = sanctum.clone();
        let stands = gate.answer::<SystemAnswers>(
            &self.me,
            raw,
            move |call| Box::pin(async move { SystemHandlers::answers(&*of, call).await }),
            unrepeatable,
        );
        let stands: Value = serde_json::from_str(stands.await.unwrap().get()).unwrap();
        for answer in stands["answers"]["answers"].as_array().unwrap() {
            let args = json!({ "answer": answer["answer"] });
            let raw = RawCall::new(to_raw_value(&args).unwrap().into());
            let of = sanctum.clone();
            let forgets = gate.answer::<SystemForget>(
                &self.me,
                raw,
                move |call| Box::pin(async move { SystemHandlers::forget(&*of, call).await }),
                unrepeatable,
            );
            forgets.await.unwrap();
        }
    }

    /// What was sent since `from`, each by its method and its path below the
    /// registry. Every one carries the credential its person keeps for the
    /// registry it goes to, as their rows have it.
    fn sent(&self, from: usize) -> Vec<String> {
        let sent = self.custody.asked().into_iter().skip(from);
        sent.map(|(job, _)| {
            let Job::Send {
                head,
                binding,
                envelope,
                ..
            } = job
            else {
                panic!("a request")
            };
            assert_eq!((binding.entry, binding.revision), (credential(), 1));
            assert_eq!(binding.athanor, athanor_of(me()));
            assert_eq!(envelope.0, "test");
            let below = head.url.strip_prefix(AT).unwrap();
            format!("{:?} {below}", head.method)
        })
        .collect()
    }

    /// What the first asking shows its person of a release, which is what is
    /// to be published then.
    async fn publishes(&self, named: &str) -> Value {
        let looks = json!({ "entry": named, "release": {} });
        let shown = self.goes("entry.inspect", &looks).await;
        let (digest, registry) = (&shown["release"]["digest"], &shown["release"]["registry"]);
        json!({ "entry": named, "registry": registry, "digest": digest })
    }
}

/// What its person does, one after the other.
type Steps = Vec<(&'static str, Value)>;

/// One of the operations that are done at home, called of one entry.
struct Done {
    named: &'static str,
    call: Value,
    /// What its person does to have the entry as it was before.
    undone: Steps,
    /// What they do before `version` is called.
    next: Steps,
    /// The same of another version of the entry, or of another file of it.
    version: Value,
    /// The same of another entry.
    other: Value,
}

fn at_home() -> Vec<Done> {
    let removes = |named: &str| ("entry.remove", json!({ "entry": named }));
    let file = |named: &str, at: u64, path: &str| json!({ "entry": named, "at": at, "path": path, "content": { "text": "one" } });
    let source = |at: u64, version: &str| {
        let content = json!({ "text": manifest("made", version) });
        let path = "cyfr-manifest.json";
        let writes = json!({ "entry": "r:local.made", "at": at, "path": path, "content": content });
        ("source.write", writes)
    };
    vec![
        Done {
            named: "build.compile",
            call: json!({ "entry": "r:local.made" }),
            undone: vec![removes("r:local.made"), source(0, "1.0.0")],
            next: vec![source(NOW, "1.1.0")],
            version: json!({ "entry": "r:local.made" }),
            other: json!({ "entry": "r:local.more" }),
        },
        Done {
            named: "entry.activate",
            call: json!({ "entry": "r:local.kept:1.1.0" }),
            undone: vec![("entry.activate", json!({ "entry": "r:local.kept:1.0.0" }))],
            next: Vec::new(),
            version: json!({ "entry": "r:local.kept:1.2.0" }),
            other: json!({ "entry": "r:local.other:1.1.0" }),
        },
        Done {
            named: "entry.deactivate",
            call: json!({ "entry": "r:local.kept" }),
            undone: vec![("entry.activate", json!({ "entry": "r:local.kept:1.0.0" }))],
            next: vec![("entry.activate", json!({ "entry": "r:local.kept:1.1.0" }))],
            version: json!({ "entry": "r:local.kept" }),
            other: json!({ "entry": "r:local.other" }),
        },
        Done {
            named: "entry.fork",
            // Of a tincture, whose source is another than any there is.
            call: json!({ "entry": "t:local.page:1.0.0", "into": "t:local.mine" }),
            undone: vec![removes("t:local.mine")],
            next: Vec::new(),
            version: json!({ "entry": "t:local.page:1.1.0", "into": "t:local.mine" }),
            other: json!({ "entry": "t:local.page:1.0.0", "into": "t:local.yours" }),
        },
        Done {
            named: "source.write",
            call: file("r:local.mine", 0, "a.txt"),
            undone: vec![removes("r:local.mine")],
            next: Vec::new(),
            version: file("r:local.mine", NOW, "b.txt"),
            other: file("r:local.yours", 0, "a.txt"),
        },
    ]
}

/// What is gone for good, asked of an entry and of another.
fn removal() -> Done {
    Done {
        named: "entry.remove",
        call: json!({ "entry": "r:local.mine" }),
        undone: vec![(
            "entry.fork",
            json!({ "entry": "r:local.kept:1.0.0", "into": "r:local.mine" }),
        )],
        next: Vec::new(),
        version: Value::Null,
        other: json!({ "entry": "r:local.other" }),
    }
}

impl Turned {
    async fn steps(&self, steps: &Steps) {
        for (named, args) in steps {
            self.does(named, args.clone()).await;
        }
    }

    /// The turn does it, and what it began ends.
    async fn is_done(&self, named: &str, args: &Value) {
        let before = self.stands().await;
        self.goes(named, args).await;
        self.home.tasks.settle().await;
        assert_ne!(self.stands().await, before, "{named} {args} did nothing");
    }
}

#[tokio::test]
async fn what_was_allowed_once_is_done_once_and_what_was_denied_is_not() {
    let mut all = at_home();
    all.push(removal());
    for Done {
        named,
        call,
        undone,
        other,
        ..
    } in all
    {
        let home = Turned::new().await;
        if named == "entry.remove" {
            home.steps(&undone).await;
        }
        let card = home.asked(named, &call).await;
        // Asked for again, it is the same question.
        assert_eq!(home.asked(named, &call).await, card, "{named}");
        let before = home.stands().await;
        home.says(card, "allow_once").await.unwrap();
        assert_eq!(home.stands().await, before, "a yes does nothing itself");
        // It was a yes to this, and to nothing else.
        let of_another = home.asked(named, &other).await;
        assert_ne!(of_another, card);
        home.is_done(named, &call).await;
        assert_eq!(home.state(card).await, "spent", "{named}");

        home.steps(&undone).await;
        let again = home.asked(named, &call).await;
        assert_ne!(again, card, "{named}");
        home.says(again, "deny").await.unwrap();
        let before = home.stands().await;
        for _ in 0..2 {
            assert_eq!(home.refused(named, &call).await, "line_denied");
        }
        assert_eq!(home.stands().await, before, "{named}");
        assert_eq!(answers_kept(&home.home.sanctum, me()).await, 0);
    }
}

/// It is so for as long as the entry is there, which is made once: a fork that
/// was allowed is of whatever is forked into that name.
#[tokio::test]
async fn what_was_allowed_for_good_is_so_of_every_version_of_that_entry_alone() {
    for Done {
        named,
        call,
        next,
        version,
        other,
        ..
    } in at_home()
    {
        let home = Turned::new().await;
        let card = home.asked(named, &call).await;
        home.says(card, "allow_always").await.unwrap();
        // Taken back, it is asked again.
        home.forgets().await;
        let again = home.asked(named, &call).await;
        assert_ne!(again, card, "{named}");
        home.says(again, "allow_always").await.unwrap();
        if named != "entry.fork" {
            home.is_done(named, &call).await;
            home.steps(&next).await;
        }
        home.is_done(named, &version).await;
        home.asked(named, &other).await;
    }
}

/// What was allowed for good is of the entry there was. Once that is removed,
/// also one that is a source alone, whatever is made by its name is another,
/// and is asked about before anything is done to it or by it. What waits to be
/// answered about it is withdrawn.
#[tokio::test]
async fn nothing_that_was_allowed_of_an_entry_outlives_it() {
    let home = Turned::new().await;
    let writes = |entry: &str| json!({ "entry": entry, "at": NOW, "path": "a.txt", "content": { "text": "one" } });
    let forks = json!({ "entry": "r:local.kept:1.0.0", "into": "r:local.mine" });
    let activates = |entry: &str| json!({ "entry": entry });
    let allowed = [
        ("entry.activate", activates("r:local.kept:1.1.0")),
        ("source.write", writes("r:local.made")),
        ("build.compile", json!({ "entry": "r:local.made" })),
        ("entry.fork", forks.clone()),
    ];
    let others = ("source.write", writes("r:local.more"));
    for (named, args) in allowed.iter().chain([&others]) {
        let card = home.asked(named, args).await;
        home.says(card, "allow_always").await.unwrap();
    }
    home.goes("entry.fork", &forks).await;
    let waits = home
        .asked("entry.activate", &activates("r:local.other:1.1.0"))
        .await;

    for entry in [
        "r:local.made",
        "r:local.mine",
        "r:local.kept",
        "r:local.other",
    ] {
        home.does("entry.remove", json!({ "entry": entry })).await;
    }
    assert_eq!(home.state(waits).await, "withdrawn");
    let late = home.says(waits, "allow_always").await;
    assert_eq!(late, Err("card_settled".to_owned()));
    for version in ["1.0.0", "1.1.0"] {
        home.ships("anew", "kept", version).await;
    }
    home.writes_manifest("made", 0, "1.0.0").await;
    for (named, args) in &allowed {
        home.asked(named, args).await;
    }
    // What was allowed of another entry is allowed still.
    home.goes(others.0, &others.1).await;
}

/// So was what they allowed once and nobody did yet. What is made by the name
/// of the one that was removed is asked about, though it is the same to the
/// byte, and what they allowed of another entry is still theirs to have done.
/// So it is where the time to use it was up by then, and is not any more once
/// a clock that was fast is set back.
#[tokio::test]
async fn a_yes_nobody_used_yet_ends_with_the_entry_it_was_of() {
    for is_late in [false, true] {
        a_yes_ends_with_its_entry(is_late).await;
    }
}

async fn a_yes_ends_with_its_entry(is_late: bool) {
    const USED_WITHIN_MS: u64 = 120_000;
    let home = Turned::new().await;
    let removes = |entry: &str| ("entry.remove", json!({ "entry": entry }));
    let writes = |entry: &str| {
        let content = json!({ "text": "one" });
        let args = json!({ "entry": entry, "at": NOW, "path": "a.txt", "content": content });
        ("source.write", args)
    };
    let of_it = [removes("r:local.made"), writes("r:local.made")];
    let of_another = writes("r:local.more");
    let mut cards = Vec::new();
    for (named, args) in of_it.iter().chain([&of_another]) {
        let card = home.asked(named, args).await;
        home.says(card, "allow_once").await.unwrap();
        cards.push(card);
    }

    if is_late {
        home.clock.advance_ms(USED_WITHIN_MS + 1);
    }
    let (named, args) = removes("r:local.made");
    home.does(named, args).await;
    home.writes_manifest("made", 0, "1.0.0").await;
    if is_late {
        home.clock.set_back_ms(2);
    }
    let there = home.stands().await;
    for ((named, args), card) in of_it.iter().zip(&cards) {
        assert_ne!(home.asked(named, args).await, *card, "{named}, {is_late}");
        assert_eq!(home.stands().await, there, "{named}, {is_late}");
    }
    home.goes(of_another.0, &of_another.1).await;
}

/// Nobody allows for good what cannot be taken back.
#[tokio::test]
async fn what_is_removed_or_made_public_is_asked_about_each_time() {
    let home = Turned::new().await;
    home.uses(credential()).await;
    let publishes = home.publishes("r:alice.sky:1.0.0").await;
    let removes = json!({ "entry": "r:local.other" });
    for (named, call) in [("entry.publish", publishes), ("entry.remove", removes)] {
        let card = home.asked(named, &call).await;
        let refused = home.says(card, "allow_always").await.unwrap_err();
        assert_eq!(refused, "asked_each_time", "{named}");
        assert_eq!(home.state(card).await, "open", "{named}");
        assert_eq!(answers_kept(&home.home.sanctum, me()).await, 0, "{named}");
        // It waits for them as it did.
        assert_eq!(home.asked(named, &call).await, card, "{named}");
        home.says(card, "allow_once").await.unwrap();
        if named == "entry.publish" {
            let custody = takes(home.custody.clone().answers(Ok(head(404, &[]))), 4);
            assert!(custody.asked().is_empty());
        }
        home.goes(named, &call).await;
        assert_eq!(home.state(card).await, "spent", "{named}");
    }
}

impl Turned {
    /// A release ships the scroll `s:local.{name}` at `version`, which has
    /// `files`. The first of its versions is in use.
    async fn ships_scroll(&self, name: &str, version: &str, files: &[(&str, &[u8])]) {
        let root = crate::seed::scroll(name, version, files);
        let named = entry(&format!("s:local.{name}:{version}"));
        let shipped = Shipped::read(&root, &named).unwrap();
        let filled = self.home.fill(athanor_of(me()), &[shipped]).await;
        assert_eq!(filled, Ok(1));
    }
}

fn activates(named: &str) -> Value {
    json!({ "entry": named })
}

/// Nobody allows for good that a scroll is used, though they may of any other
/// entry: what one version of it would run says nothing of the next. A yes is
/// to one version, by the very bytes of it, and to one use.
#[tokio::test]
async fn each_version_of_a_scroll_is_asked_about_for_itself() {
    const ASKS: &str = "entry.activate";
    let home = Turned::new().await;
    for version in ["1.0.0", "1.1.0", "1.2.0"] {
        let skill = [("SKILL.md", version.as_bytes())];
        home.ships_scroll("kept", version, &skill).await;
    }
    // What is allowed for good of a reagent of the same name is of that alone.
    let of_reagent = home.asked(ASKS, &activates("r:local.kept:1.1.0")).await;
    home.says(of_reagent, "allow_always").await.unwrap();
    home.goes(ASKS, &activates("r:local.kept:1.1.0")).await;
    // And so it is of whatever else is done to the scroll.
    let writes =
        json!({ "entry": "s:local.kept", "at": 0, "path": "a", "content": { "text": "a" } });
    let of_source = home.asked("source.write", &writes).await;
    home.says(of_source, "allow_always").await.unwrap();
    let kept = answers_kept(&home.home.sanctum, me()).await;
    assert_eq!(kept, 2);

    let next = activates("s:local.kept:1.1.0");
    let card = home.asked(ASKS, &next).await;
    let refused = home.says(card, "allow_always").await.unwrap_err();
    assert_eq!(refused, "asked_each_time");
    assert_eq!(home.state(card).await, "open");
    assert_eq!(answers_kept(&home.home.sanctum, me()).await, kept);

    // A yes to this version is none to the one after it.
    home.says(card, "allow_once").await.unwrap();
    let later = activates("s:local.kept:1.2.0");
    let of_later = home.asked(ASKS, &later).await;
    assert_ne!(of_later, card);
    home.goes(ASKS, &next).await;
    assert_eq!(home.state(card).await, "spent");
    // Now that it was used, nothing of it is left for any version.
    let of_later = home.asked(ASKS, &later).await;
    home.says(of_later, "deny").await.unwrap();
    assert_eq!(home.refused(ASKS, &later).await, "line_denied");
    home.does(ASKS, activates("s:local.kept:1.0.0")).await;
    let again = home.asked(ASKS, &next).await;
    assert_ne!(again, card);
    assert_eq!(answers_kept(&home.home.sanctum, me()).await, kept);

    // Nor for other bytes of the same version, once the scroll was removed and
    // is there again.
    home.says(again, "allow_once").await.unwrap();
    home.does("entry.remove", json!({ "entry": "s:local.kept" }))
        .await;
    home.ships_scroll("kept", "1.0.0", &[("SKILL.md", b"1.0.0")])
        .await;
    let other: [(&str, &[u8]); 2] = [("SKILL.md", b"1.1.0"), ("hooks/hooks.json", b"{}")];
    home.ships_scroll("kept", "1.1.0", &other).await;
    let anew = home.asked(ASKS, &next).await;
    assert!(![card, again].contains(&anew));
}

/// Whoever is asked whether a scroll may be used sees what of it a program
/// would run, by its path, and that there is none where there is none.
#[tokio::test]
async fn a_card_shows_what_of_a_scroll_would_run() {
    let skill: (&str, &[u8]) = ("skills/a/SKILL.md", b"---\nname: a\n---\nRead b.");
    let runs: [(&str, &[u8]); 8] = [
        (
            ".claude-plugin/plugin.json",
            br#"{"name":"a","hooks":{},"mcpServers":{}}"#,
        ),
        (".mcp.json", b"{}"),
        ("hooks/hooks.json", b"{}"),
        ("hooks/pre.sh", b"#!/bin/sh\n"),
        skill,
        (
            "skills/a/agents/openai.yaml",
            b"dependencies:\n  tools:\n    - type: mcp\n      value: a\n",
        ),
        ("skills/a/go.py", b"print()"),
        ("skills/a/broken.json", b"{"),
    ];
    let bytes: usize = runs.iter().map(|(_, bytes)| bytes.len()).sum();
    let all = format!("8, {bytes} bytes in total");
    let one = format!("1, {} bytes in total", skill.1.len());
    let cases = [
        (
            &runs[..],
            vec![
                ("Files", all.as_str()),
                ("Hooks", "3"),
                (
                    "Hooks?",
                    ".claude-plugin/plugin.json, hooks/hooks.json, hooks/pre.sh",
                ),
                ("Files that may start a tool server", "3"),
                (
                    "Files that may start a tool server?",
                    ".claude-plugin/plugin.json, .mcp.json, skills/a/agents/openai.yaml",
                ),
                ("Scripts", "2"),
                ("Scripts?", "hooks/pre.sh, skills/a/go.py"),
                ("Settings CYFR can't read", "1"),
                ("Settings CYFR can't read?", "skills/a/broken.json"),
            ],
        ),
        (
            &[skill][..],
            vec![
                ("Files", one.as_str()),
                ("Hooks", "None"),
                ("Files that may start a tool server", "None"),
                ("Scripts", "None"),
            ],
        ),
    ];
    for (files, expected) in cases {
        let home = Turned::new().await;
        home.ships_scroll("pack", "1.0.0", &[("SKILL.md", b"")])
            .await;
        home.ships_scroll("pack", "1.1.0", files).await;
        let named = entry("s:local.pack:1.1.0");
        let root = crate::seed::scroll("pack", "1.1.0", files);
        let digest = Shipped::read(&root, &named).unwrap().artifact().to_string();
        let call = activates("s:local.pack:1.1.0");
        let card = home.asked("entry.activate", &call).await;
        let (title, sentence, facts) = home.shown(card).await;
        assert_eq!(title, "Use this version");
        // It asks for nothing by itself: nobody is told that it will.
        assert_eq!(sentence, None);
        let facts: Vec<_> = facts
            .iter()
            .skip(1)
            .map(|(label, value)| (label.as_str(), value.as_str()))
            .collect();
        let of_any = vec![
            ("Entry?", "s:local.pack"),
            ("Version?", "1.1.0"),
            ("From", "CYFR's own release"),
            ("Until now: version?", "1.0.0"),
            ("Digest", digest.as_str()),
        ];
        assert_eq!(facts, [of_any, expected].concat());
        let may = home.first_card().await.verdicts;
        assert!(!may.contains(&system::Verdict::AllowAlways), "{may:?}");
    }
}

/// The card on which a turn has a version used says whose that is, and whether
/// what its person always allowed goes on with it. From another maker it asks for
/// everything, or for what they had allowed no version from there before.
#[tokio::test]
async fn a_card_says_whose_a_version_is_and_whether_what_was_allowed_goes_on() {
    let pulled = |key: Option<&[u8]>| Provenance::Pulled {
        registry: "https://registry.example".to_owned(),
        repository: "local/r/whose".to_owned(),
        digest: Digest::of(b"its image"),
        signature: key.map(|_| "a bundle".to_owned()),
        signer: key.map(Digest::of),
    };
    let (open, held) = (pulled(None), pulled(Some(b"a key")));
    let by_none = "https://registry.example, signature not checked".to_owned();
    let key = &Digest::of(b"a key").hex()[..16];
    let by_key = format!("https://registry.example, signed by the key {key}");
    let goes_on = "Still counts: the version you use now is from the same maker.";
    let ends = "No longer counts: the version you use now is not from the same makers. This one asks you for everything.";
    let holds_again = "No longer counts: the version you use now is not from the same makers. What you always allowed for these makers' versions earlier counts again.";
    for (versions, whose, said) in [
        (vec![&open, &open], &by_none, goes_on),
        (vec![&held, &held], &by_key, goes_on),
        (vec![&open, &held], &by_key, ends),
        (vec![&held, &open], &by_none, ends),
        (vec![&open, &held, &open], &by_none, holds_again),
    ] {
        let home = Turned::new().await;
        let last = versions.len() - 1;
        for (nth, from) in versions.into_iter().enumerate() {
            let version = format!("{nth}.1.0");
            let named = format!("r:local.whose:{version}");
            let root = release("whose", "whose", &version, "");
            let shipped = Shipped::read(&root, &entry(&named)).unwrap();
            let kept = keeps(
                &home.home.compendium,
                athanor_of(me()),
                shipped,
                from.clone(),
            );
            kept.await.unwrap();
            if nth < last {
                home.does("entry.activate", activates(&named)).await;
                continue;
            }
            let card = home.asked("entry.activate", &activates(&named)).await;
            let (_, sentence, facts) = home.shown(card).await;
            let of = |label: &str| facts.iter().find(|(it, _)| it == label).unwrap();
            assert_eq!(of("From").1, *whose);
            assert_eq!(of("What you always allowed").1, said);
            assert!(sentence.unwrap().contains("from the same maker"));
        }
    }
}

/// The card counts the files that may bring a server, not the servers, and says
/// that there is none only of a pack whose settings all read.
#[tokio::test]
async fn a_card_says_no_more_of_a_scroll_than_was_read() {
    let servers = "Files that may start a tool server";
    let untold = "None found, but some settings couldn't be read";
    let two = "tools:\n  - {type: mcp, value: a}\n  - {type: mcp, value: b}\n";
    let cases = [
        ("a.yaml", "a: &b mcp\ntype: *b\n", untold),
        ("agents/openai.yaml", "description: !custom note\n", untold),
        ("a.json", "{", untold),
        ("a.json", r#"{"example":{"type":"mcp"}}"#, "1"),
        ("a.toml", "[lsp_servers.a]\n", "1"),
        ("agents/openai.yaml", two, "1"),
    ];
    for (path, text, said) in cases {
        let home = Turned::new().await;
        home.ships_scroll("pack", "1.0.0", &[("SKILL.md", b"")])
            .await;
        let files: [(&str, &[u8]); 2] = [("SKILL.md", b"a"), (path, text.as_bytes())];
        home.ships_scroll("pack", "1.1.0", &files).await;
        let call = activates("s:local.pack:1.1.0");
        let card = home.asked("entry.activate", &call).await;
        let (_, _, facts) = home.shown(card).await;
        let of = |label: &str| {
            let fact = facts.iter().find(|(it, _)| it == label);
            fact.map(|(_, value)| value.as_str())
        };
        let (others, unread) = match said {
            "1" => ("None", None),
            _ => (untold, Some(path)),
        };
        assert_eq!(of(servers), Some(said), "{text}");
        assert_eq!(
            (of("Hooks"), of("Scripts")),
            (Some(others), Some(others)),
            "{text}"
        );
        assert_eq!(of("Settings CYFR can't read?"), unread, "{text}");
        let listed = (said == "1").then_some(path);
        assert_eq!(of(&format!("{servers}?")), listed, "{text}");
    }
}

/// A pack that has as many of each as it can, at paths as long as they may be,
/// is asked about all the same, and what is not shown is counted.
#[tokio::test]
async fn a_scroll_with_more_that_runs_than_a_card_shows_is_asked_about() {
    let long = |folder: &str, at: usize, ends: &str| {
        format!("{folder}/{at:03}{}{ends}", "\u{202e}".repeat(70))
    };
    let mut paths = vec!["SKILL.md".to_owned()];
    for at in 0..200 {
        paths.push(long("hooks", at, ".sh"));
        paths.push(long("mcpservers", at, "/mcp.json"));
        paths.push(long("unread", at, ".yaml"));
    }
    let files: Vec<(&str, &[u8])> = paths.iter().map(|it| (&**it, &b"? a"[..])).collect();
    let home = Turned::new().await;
    home.ships_scroll("pack", "1.0.0", &[("SKILL.md", b"")])
        .await;
    home.ships_scroll("pack", "1.1.0", &files).await;
    let call = activates("s:local.pack:1.1.0");
    let card = home.asked("entry.activate", &call).await;
    let (_, _, facts) = home.shown(card).await;
    let of = |label: &str| {
        let named = facts.iter().filter(|(it, _)| it == label);
        named.map(|(_, value)| value.as_str()).collect::<Vec<_>>()
    };
    for label in ["Hooks", "Files that may start a tool server", "Scripts"] {
        assert_eq!(of(label), ["200"], "{label}");
        assert!(!of(&format!("{label}?")).is_empty(), "{label}");
    }
    assert_eq!(of("Not shown").len(), 4);
}

/// What `r:local.sends` says at a version that sends a key to `hosts`, and
/// leaves its person the default `name`, `at` as it ships.
fn sending(hosts: &[&str], name: &str, at: &str) -> Value {
    json!({
        "caps": { "egress": { "domains": hosts } },
        "needs": { "key": {
            "type": "api_key:a", "reason": "r", "hosts": hosts,
            "attach": { "in": "header", "name": "Authorization", "template": "{value}" },
        } },
        "defaults": { name: at },
    })
}

impl Turned {
    async fn ships_sending(&self, version: &str, says: &Value) {
        let named = entry(&format!("r:local.sends:{version}"));
        let says = says.to_string();
        let more = format!(",{}", &says[1..says.len() - 1]);
        let shipped = Shipped::read(&release("sends", "sends", version, &more), &named).unwrap();
        let filled = self.home.fill(athanor_of(me()), &[shipped]).await;
        filled.unwrap();
    }

    /// What a card says of where its entry would send: the new places, those
    /// it has no more, and whether a key goes with it.
    async fn says_of_places(&self, card: CardId) -> (Vec<String>, Vec<String>, bool) {
        let (_, _, facts) = self.shown(card).await;
        let of = |labels: &[&str]| {
            let named = facts.iter().filter(|(it, _)| labels.contains(&it.as_str()));
            named.map(|(_, value)| value.clone()).collect::<Vec<_>>()
        };
        (
            of(&["Sends requests to?"]),
            of(&["Instead of?", "No longer sends to?"]),
            !of(&["Your credential"]).is_empty(),
        )
    }
}

fn sends(version: &str, at: Option<Value>) -> Value {
    let entry = format!("r:local.sends:{version}");
    match at {
        Some(changes) => json!({ "entry": entry, "changes": changes }),
        None => json!({ "entry": entry }),
    }
}

/// A turn that would have an entry send somewhere else than now says so on its
/// card, whichever of the version and the defaults makes it so, and however
/// each of the two versions names the place.
#[tokio::test]
async fn a_card_says_every_other_place_an_entry_would_send_to() {
    const A: &str = "https://a.example";
    const B: &str = "https://b.example";
    const GW: &str = "https://gw.example/x";
    let versions = [
        ("1.0.0", sending(&["a.example"], "at", A)),
        ("1.1.0", sending(&["{at}"], "at", A)),
        ("1.2.0", sending(&["{at}"], "at", B)),
        ("1.3.0", sending(&["{to}"], "to", B)),
        ("1.4.0", sending(&["c.example"], "at", A)),
        ("1.5.0", sending(&["{at}", "c.example"], "at", A)),
    ];
    let at = |at: &str| Some(json!({ "at": at }));
    let (to, none) = (Some(json!({ "to": GW })), Some(json!({})));
    let cases = [
        // A host by its name, and the same as an address, as each ships.
        (sends("1.0.0", None), sends("1.1.0", None), vec![], vec![]),
        (sends("1.1.0", None), sends("1.0.0", None), vec![], vec![]),
        // A host by its name, and an address of another.
        (
            sends("1.0.0", None),
            sends("1.2.0", None),
            vec![B],
            vec!["a.example"],
        ),
        (
            sends("1.2.0", None),
            sends("1.0.0", None),
            vec!["a.example"],
            vec![B],
        ),
        (
            sends("1.0.0", None),
            sends("1.4.0", None),
            vec!["c.example"],
            vec!["a.example"],
        ),
        // What was changed while it did nothing does something from then on.
        (
            sends("1.0.0", at(GW)),
            sends("1.1.0", None),
            vec![GW],
            vec!["a.example"],
        ),
        (
            sends("1.1.0", at(GW)),
            sends("1.0.0", None),
            vec!["a.example"],
            vec![GW],
        ),
        // A default of another name.
        (sends("1.2.0", None), sends("1.3.0", None), vec![], vec![]),
        (sends("1.1.0", None), sends("1.3.0", to), vec![GW], vec![A]),
        (
            sends("1.1.0", at(GW)),
            sends("1.3.0", None),
            vec![B],
            vec![GW],
        ),
        (
            sends("1.1.0", at(GW)),
            sends("1.3.0", none.clone()),
            vec![B],
            vec![GW],
        ),
        // The same default, which another version ships elsewhere.
        (sends("1.1.0", None), sends("1.2.0", None), vec![B], vec![A]),
        (sends("1.1.0", at(GW)), sends("1.2.0", None), vec![], vec![]),
        // Another path of one host may be somebody else's, also where the
        // version before it named the host.
        (
            sends("1.1.0", at(GW)),
            sends("1.1.0", at("https://gw.example/y")),
            vec!["https://gw.example/y"],
            vec![GW],
        ),
        (
            sends("1.0.0", None),
            sends("1.1.0", at("https://a.example/y")),
            vec!["https://a.example/y"],
            vec!["a.example"],
        ),
        (
            sends("1.1.0", at(GW)),
            sends("1.1.0", none),
            vec![A],
            vec![GW],
        ),
        // One more place, and one fewer.
        (
            sends("1.1.0", None),
            sends("1.5.0", None),
            vec!["c.example"],
            vec![],
        ),
        (
            sends("1.5.0", None),
            sends("1.1.0", None),
            vec![],
            vec!["c.example"],
        ),
    ];
    let home = Turned::new().await;
    for (version, says) in &versions {
        home.ships_sending(version, says).await;
    }
    for (first, next, to, from) in cases {
        home.does("entry.activate", first.clone()).await;
        let card = home.asked("entry.activate", &next).await;
        let of = (to.clone(), from, !to.is_empty());
        let of = (
            of.0.iter().map(|it| (*it).to_owned()).collect(),
            of.1.iter().map(|it| (*it).to_owned()).collect(),
            of.2,
        );
        assert_eq!(home.says_of_places(card).await, of, "{first} {next}");
        home.says(card, "deny").await.unwrap();
        home.does("entry.remove", json!({ "entry": "r:local.sends" }))
            .await;
        for (version, says) in &versions {
            home.ships_sending(version, says).await;
        }
    }
}

/// An entry that is held to less than a pattern of hosts sends on to what is
/// left of that, and its card says to which, beside what it sends to no more.
#[tokio::test]
async fn a_card_says_what_stays_of_a_pattern_that_is_narrowed() {
    let (all, one, other) = ("*.fam.example", "x.fam.example", "y.other.example");
    let any = "Any public host";
    let versions = [
        ("1.0.0", vec![all]),
        ("1.1.0", vec![one]),
        ("1.2.0", vec![one, other]),
        ("1.3.0", vec!["*"]),
        ("1.4.0", vec![other]),
        ("1.5.0", vec!["*.x.fam.example", all]),
    ];
    let home = Turned::new().await;
    for (version, hosts) in &versions {
        let says = json!({ "caps": { "egress": { "domains": hosts } } });
        home.ships_sending(version, &says).await;
    }
    let (sends_to, less, instead, stays) = (
        "Sends requests to?",
        "No longer sends to?",
        "Instead of?",
        "Still sends to?",
    );
    for (first, next, says) in [
        ("1.0.0", "1.1.0", vec![(less, all), (stays, one)]),
        (
            "1.0.0",
            "1.2.0",
            vec![(sends_to, other), (instead, all), (stays, one)],
        ),
        // Of nothing that stays nothing is said, nor of what never went.
        ("1.0.0", "1.4.0", vec![(sends_to, other), (instead, all)]),
        ("1.2.0", "1.1.0", vec![(less, other)]),
        ("1.5.0", "1.0.0", vec![]),
        (
            "1.3.0",
            "1.1.0",
            vec![("No longer sends to", any), (stays, one)],
        ),
    ] {
        home.does("entry.activate", sends(first, None)).await;
        let card = home.asked("entry.activate", &sends(next, None)).await;
        let (_, _, facts) = home.shown(card).await;
        let labels = [sends_to, "No longer sends to", less, instead, stays];
        let places = facts.iter().filter(|(it, _)| labels.contains(&&**it));
        let places: Vec<_> = places.map(|(it, value)| (&**it, &**value)).collect();
        assert_eq!(places, says, "{first} {next}");
        home.says(card, "deny").await.unwrap();
    }

    // However many stay, their person is asked as they were.
    let part = "m".repeat(55);
    let many: Vec<_> = (10..74)
        .map(|nth| format!("x{nth}.{part}.{part}.{part}.fam.example"))
        .collect();
    let says = json!({ "caps": { "egress": { "domains": many } } });
    home.ships_sending("2.0.0", &says).await;
    home.does("entry.activate", sends("1.0.0", None)).await;
    let card = home.asked("entry.activate", &sends("2.0.0", None)).await;
    let (_, _, facts) = home.shown(card).await;
    let said: Vec<_> = facts.iter().filter(|(it, _)| it == stays).collect();
    let more = "and 62 more it could send to before";
    assert_eq!(said.len(), 1);
    assert_eq!(said[0].1, format!("{}, {}, {more}", many[0], many[1]));
}

/// What stays is said where the card has a fact left for it, and keeps nobody
/// from being asked where it has none.
#[tokio::test]
async fn a_card_with_no_room_for_what_stays_is_put_without_it() {
    let home = Turned::new().await;
    for (version, host) in [("1.0.0", "*.fam.example"), ("2.0.0", "x.fam.example")] {
        let says = json!({
            "caps": { "egress": { "domains": [host] } },
            "defaults": { "memo": "short" },
        });
        home.ships_sending(version, &says).await;
    }
    home.does("entry.activate", sends("1.0.0", None)).await;
    // What was changed fills so many facts, whole.
    for (pieces, stays) in [(22, 1), (23, 0)] {
        let memo = json!({ "memo": "a".repeat((pieces - 1) * 512 + 200) });
        let next = sends("2.0.0", Some(memo.clone()));
        let card = home.asked("entry.activate", &next).await;
        let (_, _, facts) = home.shown(card).await;
        let of = |label: &str| -> Vec<&str> {
            let named = facts.iter();
            let named = named.filter(|(it, _)| it.replace(", continued", "") == label);
            named.map(|(_, value)| value.as_str()).collect()
        };
        assert_eq!(facts.len(), 32);
        assert_eq!(of("Changed defaults?").len(), pieces);
        assert_eq!(
            of("Changed defaults?").concat(),
            format!("memo: {}", memo["memo"])
        );
        assert_eq!(of("No longer sends to?"), ["*.fam.example"]);
        assert_eq!(of("Still sends to?"), vec!["x.fam.example"; stays]);
        // The same asked again is the same question.
        let again = home
            .calls(&home.turn, "entry.activate", next)
            .await
            .unwrap();
        assert_eq!(again["asked"]["card"], json!(card.to_string()));
        home.says(card, "deny").await.unwrap();
    }
    // Of all else nothing is left out.
    let memo = json!({ "memo": "a".repeat(23 * 512 + 200) });
    let longer = sends("2.0.0", Some(memo));
    let why = home.refused("entry.activate", &longer).await;
    assert_eq!(why, "line_not_shown");
}

/// No card says that an entry sends to a place no more while a wider name of
/// the version it would run has that in it: a run may go there all the same.
#[tokio::test]
async fn a_card_says_of_no_place_that_it_goes_while_it_may_be_sent_to() {
    let (a, b) = ("https://a.example", "https://b.example");
    let (x, x1) = ("https://x.fam.example", "https://x.fam.example/v1");
    let (all, one) = ("*.fam.example", "x.fam.example");
    let home = Turned::new().await;
    for (version, hosts, at) in [
        ("1.0.0", vec!["{at}", all], x),
        ("1.1.0", vec![all], x),
        ("2.0.0", vec!["{at}", one], a),
        ("3.0.0", vec!["{at}", "*"], a),
        ("3.1.0", vec!["*"], a),
        ("4.0.0", vec!["{at}"], a),
        ("4.1.0", vec!["{at}", "{to}"], a),
        ("4.2.0", vec!["{to}"], a),
    ] {
        let says = json!({
            "caps": { "egress": { "domains": hosts } },
            "defaults": { "at": at, "to": x },
        });
        home.ships_sending(version, &says).await;
    }
    let (sends_to, less, instead, stays) = (
        "Sends requests to?",
        "No longer sends to?",
        "Instead of?",
        "Still sends to?",
    );
    let at = |at: &str| Some(json!({ "at": at }));
    for (first, next, says) in [
        // A pattern has it in it, its host is there by its own name, and any
        // host is.
        (sends("1.0.0", None), sends("1.1.0", None), vec![]),
        (
            sends("2.0.0", at(x1)),
            sends("2.0.0", Some(json!({}))),
            vec![(sends_to, a)],
        ),
        (
            sends("3.0.0", at(x1)),
            sends("3.0.0", at(b)),
            vec![(sends_to, b)],
        ),
        (sends("3.0.0", at(x)), sends("3.1.0", None), vec![]),
        // So it is with a wider one that is new itself.
        (
            sends("4.0.0", at(x1)),
            sends("1.1.0", None),
            vec![(sends_to, all)],
        ),
        // Another address of the same host stays, and is said to.
        (
            sends("4.1.0", at(x1)),
            sends("4.2.0", None),
            vec![(less, x1), (stays, x)],
        ),
        // Of what goes for good it is said as ever.
        (
            sends("4.0.0", at(x1)),
            sends("4.0.0", at(b)),
            vec![(sends_to, b), (instead, x1)],
        ),
    ] {
        home.does("entry.activate", first.clone()).await;
        let card = home.asked("entry.activate", &next).await;
        let (_, _, facts) = home.shown(card).await;
        let labels = [
            sends_to,
            less,
            instead,
            stays,
            "No longer sends to",
            "Instead of",
        ];
        let places = facts.iter().filter(|(it, _)| labels.contains(&&**it));
        let places: Vec<_> = places.map(|(it, value)| (&**it, &**value)).collect();
        assert_eq!(places, says, "{first} {next}");
        home.says(card, "deny").await.unwrap();
        home.does("entry.activate", sends("4.0.0", Some(json!({}))))
            .await;
    }
}

/// A version nobody was told the places of is not run by its name while the
/// entry is switched off either, and says what helps then: it is chosen.
#[tokio::test]
async fn a_version_of_an_entry_that_is_switched_off_is_run_once_it_is_chosen() {
    let home = Turned::new().await;
    let (ships, changed) = ("https://gw.example/a", "https://gw.example/b");
    home.ships_sending("1.0.0", &sending(&["gw.example"], "at", ships))
        .await;
    let changes = json!({ "at": changed });
    home.does("entry.activate", sends("1.0.0", Some(changes)))
        .await;
    home.ships_sending("2.0.0", &sending(&["{at}"], "at", ships))
        .await;
    home.does("entry.deactivate", json!({ "entry": "r:local.sends" }))
        .await;
    let runs = async || {
        let named = entry("r:local.sends:2.0.0");
        let read = home.home.read(athanor_of(me()), move |compendium, rows| {
            Ok(compendium.entries().runnable(rows, &named)?.addresses)
        });
        read.await
    };
    let why = runs().await.unwrap_err();
    assert_eq!(why.reason.as_str(), "changes_do_not_fit");
    // Its page has no form for the changes until a version is in use.
    let helps = "Choose that version on its page under Entries to run it. If a version is in use, \
                 you can also save the changes there again.";
    assert!(why.message.ends_with(helps), "{}", why.message);
    home.does("entry.activate", sends("2.0.0", None)).await;
    assert_eq!(runs().await.unwrap(), [changed]);
}

/// Having an entry send somewhere else is asked about each time, whatever was
/// allowed for good, and only its person in CYFR may let it.
#[tokio::test]
async fn an_entry_sends_nowhere_else_by_what_was_allowed_for_good() {
    let home = Turned::new().await;
    let addressed = sending(&["{at}"], "at", "https://a.example");
    for version in ["1.0.0", "1.1.0"] {
        home.ships_sending(version, &addressed).await;
    }
    home.does("entry.activate", sends("1.0.0", None)).await;
    let at = |version: &str, at: &str| sends(version, Some(json!({ "at": at })));
    let card = home.asked("entry.activate", &sends("1.1.0", None)).await;
    home.says(card, "allow_always").await.unwrap();
    home.goes("entry.activate", &sends("1.1.0", None)).await;
    home.goes("entry.activate", &sends("1.0.0", None)).await;

    // The last is another path of one host, where somebody else may answer.
    for to in ["https://gw.example/team-a", "https://gw.example/team-b"] {
        let card = home.asked("entry.activate", &at("1.0.0", to)).await;
        assert_eq!(home.says_of_places(card).await.0, [to]);
        assert!(home.says(card, "allow_always").await.is_err());
        home.says(card, "allow_once").await.unwrap();
        home.goes("entry.activate", &at("1.0.0", to)).await;
        // It is let once, and what else is done to it goes on.
        home.goes("entry.activate", &sends("1.1.0", None)).await;
        home.does("entry.activate", sends("1.0.0", Some(json!({}))))
            .await;
        let again = home.asked("entry.activate", &at("1.0.0", to)).await;
        assert_ne!(again, card);
        home.says(again, "deny").await.unwrap();
    }
}

/// What is changed of the version in use is changed of one that is run by its
/// name too. Where that takes for an address what the other does not, its new
/// place is on the card, whole, and it goes to no place that was on none.
#[tokio::test]
async fn a_card_says_where_a_version_that_is_named_would_send() {
    const LABEL: &str = "Another version sends to?";
    let home = Turned::new().await;
    let a = "https://gw.example/team-a";
    home.ships_sending("1.0.0", &sending(&["gw.example"], "at", a))
        .await;
    home.ships_sending("1.1.0", &sending(&["gw.example"], "at", a))
        .await;
    home.ships_sending("2.0.0", &sending(&["{at}"], "at", a))
        .await;
    let goes_to = async |version: &str| {
        let named = entry(&format!("r:local.sends:{version}"));
        let read = home.home.read(athanor_of(me()), move |compendium, rows| {
            Ok(compendium.entries().runnable(rows, &named)?.addresses)
        });
        read.await.map_err(|why| why.reason.as_str().to_owned())
    };
    home.does("entry.activate", sends("1.0.0", None)).await;
    let card = home.asked("entry.activate", &sends("1.1.0", None)).await;
    home.says(card, "allow_always").await.unwrap();
    home.goes("entry.activate", &sends("1.1.0", None)).await;
    home.goes("entry.activate", &sends("1.0.0", None)).await;

    // The version in use sends where it did, and so does nothing on the card
    // but the other's place.
    let at = |to: &str| sends("1.0.0", Some(json!({ "at": to })));
    let b = "https://gw.example/team-b";
    let no_places = (vec![], vec![], true);
    for (change, to) in [(at(b), b), (sends("1.0.0", Some(json!({}))), a)] {
        let card = home.asked("entry.activate", &change).await;
        let (_, _, facts) = home.shown(card).await;
        let others = facts.iter().filter(|(label, _)| label == LABEL);
        let others: Vec<_> = others.map(|(_, value)| value.as_str()).collect();
        assert_eq!(others, [to]);
        assert_eq!(home.says_of_places(card).await, no_places);
        assert!(home.says(card, "allow_always").await.is_err());
        home.says(card, "allow_once").await.unwrap();
        home.goes("entry.activate", &change).await;
        assert_eq!(goes_to("2.0.0").await.unwrap(), [to]);
    }

    // It is chosen itself with its defaults put back. The version in use names
    // the very host, and it went to another address there.
    let card = home.asked("entry.activate", &at(b)).await;
    home.says(card, "allow_once").await.unwrap();
    home.goes("entry.activate", &at(b)).await;
    let back = sends("2.0.0", Some(json!({})));
    let card = home.asked("entry.activate", &back).await;
    let (_, _, facts) = home.shown(card).await;
    let places = facts
        .iter()
        .filter(|(_, value)| value.contains("gw.example/"));
    let places: Vec<_> = places.map(|(label, value)| (&**label, &**value)).collect();
    assert_eq!(places, [("Sends requests to?", a)]);
    assert!(home.says(card, "allow_always").await.is_err());
    home.says(card, "allow_once").await.unwrap();
    home.goes("entry.activate", &back).await;
    assert_eq!(goes_to("2.0.0").await.unwrap(), [a]);

    // One that comes after the change was on no card, and is not run until its
    // place was. Its person is asked of the very same change again.
    home.does("entry.remove", json!({ "entry": "r:local.sends" }))
        .await;
    home.ships_sending("1.0.0", &sending(&["gw.example"], "at", a))
        .await;
    home.does("entry.activate", sends("1.0.0", None)).await;
    let card = home.asked("entry.activate", &at(b)).await;
    home.says(card, "allow_once").await.unwrap();
    home.goes("entry.activate", &at(b)).await;
    home.ships_sending("2.0.0", &sending(&["{at}"], "at", a))
        .await;
    assert_eq!(goes_to("2.0.0").await.unwrap_err(), "changes_do_not_fit");
    assert_eq!(goes_to("1.0.0").await.unwrap(), Vec::<String>::new());
    let card = home.asked("entry.activate", &at(b)).await;
    home.says(card, "allow_once").await.unwrap();
    home.goes("entry.activate", &at(b)).await;
    assert_eq!(goes_to("2.0.0").await.unwrap(), [b]);
}

/// What a version that cannot run takes for an address is on no card, so one
/// that comes later and can is not run until it was on one.
#[tokio::test]
async fn a_place_that_was_on_no_card_is_not_sent_to_by_a_later_version() {
    let home = Turned::new().await;
    let (a, b) = ("https://gw.example/a", "https://gw.example/b");
    let says = |hosts: &[&str]| {
        let mut says = sending(hosts, "base", a);
        says["defaults"]["at"] = json!(a);
        says
    };
    home.ships_sending("1.0.0", &says(&["{base}"])).await;
    home.ships_sending("1.1.0", &says(&["{base}"])).await;
    home.ships_sending("2.0.0", &says(&["{at}"])).await;
    let moved = "https://gw.example/moved";
    let first = json!({ "base": moved });
    home.does("entry.activate", sends("1.0.0", Some(first)))
        .await;
    let card = home.asked("entry.activate", &sends("1.1.0", None)).await;
    home.says(card, "allow_always").await.unwrap();
    home.goes("entry.activate", &sends("1.1.0", None)).await;

    // 2.0.0 sends to no address its person moved, and is not run. So nobody
    // is asked, whatever is made of what it alone sends to.
    let change = sends("1.0.0", Some(json!({ "base": moved, "at": b })));
    home.goes("entry.activate", &change).await;
    let runs = async |version: &str| {
        let named = entry(&format!("r:local.sends:{version}"));
        let read = home.home.read(athanor_of(me()), move |compendium, rows| {
            Ok(compendium.entries().runnable(rows, &named)?.addresses)
        });
        read.await.map_err(|why| why.reason.as_str().to_owned())
    };
    assert_eq!(runs("2.0.0").await.unwrap_err(), "changes_do_not_fit");
    home.ships_sending("3.0.0", &says(&["{base}", "{at}"]))
        .await;
    assert_eq!(runs("3.0.0").await.unwrap_err(), "changes_do_not_fit");
    assert_eq!(runs("1.0.0").await.unwrap(), [moved]);

    let card = home.asked("entry.activate", &change).await;
    let (_, _, facts) = home.shown(card).await;
    let others = facts.iter().filter(|(it, _)| it.starts_with("Another"));
    assert!(others.into_iter().any(|(_, places)| places.contains(b)));
    home.says(card, "allow_once").await.unwrap();
    home.goes("entry.activate", &change).await;
    assert_eq!(runs("3.0.0").await.unwrap(), [b, moved]);
}

/// The version that is chosen is no other one, and each of its places is on the
/// card once: as many as there is room for so.
#[tokio::test]
async fn a_card_of_an_entry_with_one_version_speaks_of_no_other() {
    let home = Turned::new().await;
    let at = |n: usize, path: &str| format!("https://gw{n}.example/{path}");
    let names: Vec<_> = (0..11).map(|n| format!("{{at{n}}}")).collect();
    let names: Vec<_> = names.iter().map(String::as_str).collect();
    let mut says = sending(&names, "at0", &at(0, "v1"));
    let mut all = json!({});
    for n in 0..11 {
        says["defaults"][format!("at{n}")] = json!(at(n, "v1"));
        all[format!("at{n}")] = json!(at(n, &"p".repeat(300)));
    }
    home.ships_sending("1.0.0", &says).await;
    for changes in [json!({ "at0": at(0, "v2") }), all] {
        let change = sends("1.0.0", Some(changes.clone()));
        let card = home.asked("entry.activate", &change).await;
        let (_, _, facts) = home.shown(card).await;
        assert!(facts.iter().all(|(label, _)| !label.starts_with("Another")));
        let places = facts.iter().filter(|(it, _)| it == "Sends requests to?");
        let changed = changes.as_object().unwrap().len();
        assert_eq!(places.count(), changed);
        home.says(card, "deny").await.unwrap();
    }
}

/// Every place is on the card, each of them whole, and a card that has no room
/// for one is not put.
#[tokio::test]
async fn a_card_leaves_out_no_place_an_entry_would_send_to() {
    let home = Turned::new().await;
    let long = |at: usize| format!("https://gw{at}.example/{}", "p".repeat(300));
    let addressed = |many: usize| {
        let names: Vec<_> = (0..many).map(|at| format!("{{at{at}}}")).collect();
        let names: Vec<_> = names.iter().map(String::as_str).collect();
        let mut says = sending(&names, "at0", &long(0));
        for at in 1..many {
            says["defaults"][format!("at{at}")] = json!(long(at));
        }
        says
    };
    home.ships_sending("1.0.0", &addressed(4)).await;
    home.ships_sending("2.0.0", &addressed(40)).await;
    home.does("entry.deactivate", json!({ "entry": "r:local.sends" }))
        .await;
    let card = home.asked("entry.activate", &sends("1.0.0", None)).await;
    let (_, _, facts) = home.shown(card).await;
    let places = facts.iter().filter(|(it, _)| it == "Sends requests to?");
    let places: Vec<_> = places.map(|(_, value)| value.clone()).collect();
    assert_eq!(places, (0..4).map(long).collect::<Vec<_>>());
    assert!(facts.iter().all(|(label, _)| label != "Not shown"));

    let all = home.calls(&home.turn, "entry.activate", sends("2.0.0", None));
    let refused = all.await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "line_not_shown");
}

/// A secret that code reads is held to no host by CYFR, and the card does not
/// say that it is. What a version has no use for is said too.
#[tokio::test]
async fn a_card_says_what_becomes_of_a_secret_that_is_read_and_of_what_is_unused() {
    let home = Turned::new().await;
    let mut reads = sending(&["{at}"], "at", "https://a.example");
    reads["needs"]["key"]
        .as_object_mut()
        .unwrap()
        .remove("attach");
    home.ships_sending("1.0.0", &reads).await;
    reads["defaults"]["days"] = json!(3);
    home.ships_sending("1.1.0", &reads).await;
    let changes = json!({ "at": "https://gw.example", "days": 4 });
    home.does("entry.activate", sends("1.1.0", Some(json!({ "days": 4 }))))
        .await;
    let card = home
        .asked("entry.activate", &sends("1.1.0", Some(changes)))
        .await;
    let (_, _, facts) = home.shown(card).await;
    let of = |facts: &[(String, String)], label: &str| {
        let mut facts = facts.iter().filter(|(it, _)| it == label);
        facts.next().map(|(_, value)| value.clone())
    };
    assert_eq!(of(&facts, "Your credential"), None);
    let secret = "Could be sent there too: nothing limits where it goes";
    assert_eq!(
        of(&facts, "A credential it can read").as_deref(),
        Some(secret)
    );
    assert_eq!(of(&facts, "Changed, and unused by this version"), None);
    home.says(card, "deny").await.unwrap();

    let card = home.asked("entry.activate", &sends("1.0.0", None)).await;
    let (_, _, facts) = home.shown(card).await;
    assert_eq!(of(&facts, "A credential it can read"), None);
    let unused = facts
        .iter()
        .filter(|(it, _)| it.starts_with("Changed, and unused"));
    assert!(unused.into_iter().any(|(_, value)| value == "days"));
}

/// What a turn writes into a default it wrote from all it had read, and that
/// is said of it wherever it lies, to whoever reads it or runs with it.
#[tokio::test]
async fn a_changed_default_says_what_it_was_written_from() {
    let home = Turned::new().await;
    home.ships_sending("1.0.0", &sending(&["{at}"], "at", "https://a.example"))
        .await;
    home.ships_sending("1.1.0", &sending(&["{at}"], "at", "https://a.example"))
        .await;
    let shared = ScopeId::Shared(SharedThreadId::mint(1, [7; 10]));
    home.has_read(shared);
    let sources = async || {
        let at = shared;
        let read = home.home.read(athanor_of(me()), move |compendium, rows| {
            let runs = compendium
                .entries()
                .runnable(rows, &entry("r:local.sends:1.0.0"))?;
            Ok(runs.sources.contains(&at))
        });
        read.await.unwrap()
    };
    home.does("entry.activate", sends("1.0.0", None)).await;
    assert!(!sources().await);
    let writes = sends("1.0.0", Some(json!({ "at": "https://gw.example" })));
    let card = home.asked("entry.activate", &writes).await;
    home.says(card, "allow_once").await.unwrap();
    home.goes("entry.activate", &writes).await;
    assert!(sources().await);
    let inspects = json!({ "entry": "r:local.sends" });
    assert!(
        home.reads("entry.inspect", &inspects)
            .await
            .contains(&shared)
    );

    // Its person has another version run and says nothing of the defaults,
    // and switches the entry off and on.
    home.does("entry.activate", sends("1.1.0", None)).await;
    assert!(sources().await);
    home.does("entry.deactivate", json!({ "entry": "r:local.sends" }))
        .await;
    assert!(sources().await);
    assert!(
        home.reads("entry.inspect", &inspects)
            .await
            .contains(&shared)
    );
    home.does("entry.activate", sends("1.0.0", None)).await;
    assert!(sources().await);
    // What they write themselves is theirs.
    let own = sends("1.0.0", Some(json!({ "at": "https://own.example" })));
    home.does("entry.activate", own).await;
    assert!(!sources().await);
    assert!(
        !home
            .reads("entry.inspect", &inspects)
            .await
            .contains(&shared)
    );
}

/// A turn that asks its person whether to switch an entry off, and goes before
/// it is answered, switched nothing off: what is kept of its call says that
/// they are asked first.
#[tokio::test]
async fn a_turn_that_goes_as_its_person_is_asked_did_not_do_it() {
    let home = Turned::new().await;
    let sanctum = &home.home.sanctum;
    let before = testing::last_decision(sanctum).await;
    let compendium = home.home.compendium.clone();
    let (at_work, asked) = tokio::sync::oneshot::channel();
    let asks = |call| -> prima::task::BoxFuture<'static, _> {
        Box::pin(async move {
            let answer = EntryHandlers::deactivate(&*compendium, call).await;
            at_work
                .send(answer.map(|answer| matches!(answer, EntryDeactivateAnswer::Asked { .. })))
                .unwrap();
            std::future::pending().await
        })
    };
    let args = to_raw_value(&json!({ "entry": "r:local.kept" })).unwrap();
    let args = RawCall::new(args.into());
    let gate = sanctum.gate();
    let call = gate.answer::<EntryDeactivate>(&home.turn, args, asks, unrepeatable);
    let was_asked = tokio::select! {
        _ = call => panic!("nobody answers it"),
        asked = asked => asked.unwrap(),
    };
    assert_eq!(was_asked, Ok(true));
    let kept = testing::decisions(sanctum, before).await;
    let kept: Vec<_> = kept.iter().map(|it| (&*it.named, it.came_to)).collect();
    assert_eq!(kept, [("entry.deactivate", Some(CameTo::Asked))]);
    assert!(home.holds("r:local.kept").await.0.is_some());
}

/// What a turn writes into an entry it wrote from all it had read. That is said
/// of the source, of what is built of it and how that went, and of what its
/// person makes from it by their own hand, to whoever finds any of it.
#[tokio::test]
async fn an_entry_says_what_it_was_written_from_whatever_is_made_of_it() {
    let home = Turned::new().await;
    let own = ScopeId::Athanor(athanor_of(me()));
    let shared = ScopeId::Shared(SharedThreadId::mint(1, [7; 10]));
    let [clean, told] = [vec![own], vec![own, shared]].map(ScopeSet::from_iter);
    let finds = async |of: Value| home.reads("entry.inspect", &of).await;
    let made = json!({ "entry": "r:local.made" });
    let file = json!({ "entry": "r:local.made", "file": "cyfr-manifest.json" });
    for of in [&made, &file] {
        assert_eq!(finds(of.clone()).await, clean);
    }

    home.has_read(shared);
    let writes = json!({
        "entry": "r:local.made", "at": NOW, "path": "cyfr-manifest.json",
        "content": { "text": manifest("made", "1.1.0") },
    });
    let card = home.asked("source.write", &writes).await;
    home.says(card, "allow_once").await.unwrap();
    home.goes("source.write", &writes).await;
    assert_eq!(finds(file).await, told);
    assert_eq!(home.reads("build.validate", &made).await, told);

    // From here on its person does everything.
    let ordered = home.does("build.compile", made.clone()).await;
    home.home.tasks.settle().await;
    let log = json!({ "entry": "r:local.made", "log": ordered["build"]["build"] });
    assert_eq!(finds(log.clone()).await, told);
    // Nor is whoever asks for it under another entry told that it is none of that.
    let mut another = log;
    another["entry"] = json!("r:local.kept");
    let refused = home
        .answers(&home.turn, "entry.inspect", another, "another".to_owned())
        .await;
    let refused = refused.map(drop).unwrap_err();
    assert_eq!(refused.refusal().reason.as_str(), "build_not_found");
    assert_eq!(*refused.read(), told);
    let version = "r:local.made:1.1.0";
    let functions = json!({ "entry": version, "functions": true });
    assert_eq!(finds(functions).await, told);
    let forks = json!({ "entry": version, "into": "r:alice.made" });
    home.does("entry.fork", forks).await;
    assert_eq!(finds(json!({ "entry": "r:alice.made" })).await, told);
    for (text, read) in [("alice.made", &told), ("alice.sky", &clean)] {
        let found = home.reads("entry.search", &json!({ "text": text })).await;
        assert_eq!(found, *read, "{text}");
    }
    let runs = home.home.read(athanor_of(me()), |compendium, rows| {
        let entry = entry("r:alice.made:1.1.0");
        Ok(compendium.entries().runnable(rows, &entry)?.sources)
    });
    assert_eq!(runs.await.unwrap(), told);

    // The other files of a source stay where they are from, whoever writes one
    // more, and nothing is left of an entry that was removed.
    let more = json!({ "entry": "r:local.made", "at": NOW, "path": "a.txt", "content": { "text": "Mine." } });
    home.does("source.write", more).await;
    assert_eq!(finds(made.clone()).await, told);
    home.does("entry.remove", made.clone()).await;
    home.writes_manifest("made", 0, "1.0.0").await;
    assert_eq!(finds(made).await, clean);
}

/// A page of what is found says whether there is more, and a build that is
/// refused says that its version is there: whoever is told either has read what
/// the entry it is of was written from.
#[tokio::test]
async fn whoever_is_told_that_there_is_more_or_of_a_version_has_read_what_that_is_from() {
    let home = Turned::new().await;
    let own = ScopeId::Athanor(athanor_of(me()));
    let shared = ScopeId::Shared(SharedThreadId::mint(1, [7; 10]));
    let [clean, told] = [vec![own], vec![own, shared]].map(ScopeSet::from_iter);
    let forks = |into: &str| json!({ "entry": "r:local.kept:1.0.0", "into": into });
    for n in 0..50 {
        home.does("entry.fork", forks(&format!("r:alice.n{n:02}")))
            .await;
    }
    let found = json!({ "text": "alice.n" });
    assert_eq!(home.reads("entry.search", &found).await, clean);
    home.has_read(shared);
    home.does_in_a_turn("entry.fork", &forks("r:alice.n50"))
        .await;
    assert_eq!(home.reads("entry.search", &found).await, told);

    // So has whoever is told that it has no source, or no such build.
    let of = json!({ "entry": "r:alice.n50" });
    let file = json!({ "entry": "r:alice.n50", "file": "no-such-file" });
    for (at, (op, args)) in [
        ("build.compile", of.clone()),
        ("build.validate", of),
        ("entry.inspect", file),
    ]
    .into_iter()
    .enumerate()
    {
        let refused = home
            .answers(&home.turn, op, args, format!("sourceless-{at}"))
            .await;
        let refused = refused.map(drop).unwrap_err();
        assert!(refused.read().contains(&shared), "{op}: {refused}");
    }

    // And that a scroll has no such version.
    home.ships_scroll("kept", "1.0.0", &[("SKILL.md", b"a")])
        .await;
    let scroll = json!({ "entry": "s:local.kept:1.0.0", "into": "s:alice.kept" });
    home.does_in_a_turn("entry.fork", &scroll).await;
    let version = json!({ "entry": "s:alice.kept:9.9.9" });
    let refused = home
        .answers(&home.turn, "entry.activate", version, "none".to_owned())
        .await;
    let refused = refused.map(drop).unwrap_err();
    assert!(refused.read().contains(&shared), "{refused}");

    // Its person writes a source for it that is from nowhere.
    let text = manifest("n50", "1.0.0").replace("local", "alice");
    let writes = json!({
        "entry": "r:alice.n50", "at": 0, "path": "cyfr-manifest.json",
        "content": { "text": text },
    });
    home.does("source.write", writes).await;
    let compiles = json!({ "entry": "r:alice.n50" });
    let key = "stored".to_owned();
    let refused = home
        .answers(&home.turn, "build.compile", compiles, key)
        .await;
    let refused = refused.map(drop).unwrap_err();
    assert_eq!(refused.refusal().reason.as_str(), "version_exists");
    assert!(refused.read().contains(&shared));
}

/// A fork that is there already is answered with its source as it is now, and
/// one into a name that a source has is refused: whoever is told either has
/// read what that source was written from.
#[tokio::test]
async fn whoever_is_told_what_a_fork_finds_under_its_name_has_read_what_that_is_from() {
    let home = Turned::new().await;
    let shared = ScopeId::Shared(SharedThreadId::mint(1, [7; 10]));
    let forks = |into: &str| json!({ "entry": "r:local.kept:1.0.0", "into": into });
    let (made, taken) = (forks("r:alice.made"), forks("r:alice.taken"));
    let there = home.does("entry.fork", made.clone()).await;
    assert!(!home.reads("entry.fork", &made).await.contains(&shared));

    home.has_read(shared);
    for name in ["made", "taken"] {
        let writes = json!({
            "entry": format!("r:alice.{name}"), "at": 0, "path": "cyfr-manifest.json",
            "content": { "text": manifest(name, "1.1.0").replace("local", "alice") },
        });
        home.does_in_a_turn("source.write", &writes).await;
    }
    assert_ne!(home.goes("entry.fork", &made).await, there);
    assert!(home.reads("entry.fork", &made).await.contains(&shared));
    let key = "taken".to_owned();
    let refused = home.answers(&home.turn, "entry.fork", taken, key).await;
    let refused = refused.map(drop).unwrap_err();
    assert_eq!(refused.refusal().reason.as_str(), "entry_exists");
    assert!(refused.read().contains(&shared));
}

/// That an entry runs at no version says that it is there, which whoever made
/// it wrote from what they had read. One that never was says nothing.
#[tokio::test]
async fn whoever_is_told_that_an_entry_is_switched_off_has_read_what_it_is_from() {
    let home = Turned::new().await;
    let shared = ScopeId::Shared(SharedThreadId::mint(1, [7; 10]));
    home.has_read(shared);
    let made = json!({ "entry": "r:local.kept:1.0.0", "into": "r:alice.off" });
    home.does_in_a_turn("entry.fork", &made).await;
    for (entry, reason) in [
        ("r:alice.off", "entry_not_active"),
        ("r:alice.never", "entry_not_found"),
    ] {
        let functions = json!({ "entry": entry, "functions": true });
        let forks = json!({ "entry": entry, "into": "r:alice.next" });
        for (named, args) in [("entry.inspect", functions), ("entry.fork", forks)] {
            let key = format!("{named}-{reason}");
            let refused = home.answers(&home.turn, named, args, key).await;
            let refused = refused.map(drop).unwrap_err();
            assert_eq!(refused.refusal().reason.as_str(), reason, "{named}");
            let is_told = entry == "r:alice.off";
            assert_eq!(refused.read().contains(&shared), is_told, "{named} {entry}");
        }
    }
    // Nor does what a webhook may start of it say less.
    let webhook = json!({ "entry": "r:alice.off", "webhook": "api#fetch" });
    let read = home.reads("entry.inspect", &webhook).await;
    assert!(read.contains(&shared));
}

/// A build takes a library as it was when it was ordered. One that was made
/// anew from more, though its component is the same, is not built in.
#[tokio::test]
async fn a_library_that_was_made_anew_from_more_is_not_built_in() {
    let shared = ScopeId::Shared(SharedThreadId::mint(1, [7; 10]));
    let forks = json!({ "entry": "r:local.kept:1.0.0", "into": "r:alice.lib" });
    for (is_replaced, state) in [(true, "refused"), (false, "built")] {
        let home = Turned::new().await;
        home.has_read(shared);
        home.does("entry.fork", forks.clone()).await;
        let compiles = json!({ "entry": "r:local.made", "libraries": ["r:alice.lib:1.0.0"] });
        let ordered = home.does("build.compile", compiles).await;
        assert_eq!(ordered["build"]["state"], "queued");
        if is_replaced {
            home.does("entry.remove", json!({ "entry": "r:alice.lib" }))
                .await;
            home.does_in_a_turn("entry.fork", &forks).await;
        }
        home.home.tasks.settle().await;
        let inspects = json!({ "entry": "r:local.made" });
        let made = home.does("entry.inspect", inspects).await;
        let build = &made["entry"]["build"];
        assert_eq!(build["build"], ordered["build"]["build"]);
        assert_eq!(build["state"], state, "{build}");
    }
}

/// Which entry a turn pulls it chose from all it had read.
#[tokio::test]
async fn what_a_turn_pulls_says_what_the_turn_had_read() {
    let (shelf, _) = published().await;
    let home = Turned::new().await;
    let shared = ScopeId::Shared(SharedThreadId::mint(1, [7; 10]));
    home.has_read(shared);
    let args = json!({ "entry": "r:alice.weather:1.0.0" });
    let card = home.asked("entry.pull", &args).await;
    home.says(card, "allow_once").await.unwrap();
    drop(shelf.pull(home.custody.clone(), "1.0.0", &shelf.parts("1.0.0")));
    home.goes("entry.pull", &args).await;
    let inspects = json!({ "entry": "r:alice.weather" });
    let read = home.reads("entry.inspect", &inspects).await;
    assert!(read.contains(&shared));
}

/// The card for a file that goes says which, and that the source is to be read,
/// which is what stays.
#[tokio::test]
async fn whoever_is_asked_to_remove_a_file_of_a_source_is_told_what_is_left_to_read() {
    let home = Turned::new().await;
    let entry = "r:local.mine";
    let writes = json!({ "entry": entry, "at": 0, "path": "a.txt", "content": { "text": "a" } });
    home.does("source.write", writes).await;
    let removes = json!({ "entry": entry, "at": NOW, "path": "a.txt", "remove": true });
    let card = home.asked("source.write", &removes).await;
    let (_, said, facts) = home.shown(card).await;
    assert!(
        facts.contains(&("Removes the file?".to_owned(), "a.txt".to_owned())),
        "{facts:?}"
    );
    let said = said.unwrap();
    assert!(said.contains("Read the source under Entries"), "{said}");
}

/// What was allowed for good that would have an entry run again is over once
/// its person switched it off, and so is a yes nobody used. The rest of what
/// was allowed of it stands.
#[tokio::test]
async fn nothing_that_was_allowed_before_switches_an_entry_on_again() {
    const NOTHING_RUNS: &str =
        "This runs nothing. Read the source under Entries before you let it be used.";
    let off = json!({ "entry": "r:local.kept" });
    let next = activates("r:local.kept:1.1.0");
    for verdict in ["allow_always", "allow_once"] {
        let home = Turned::new().await;
        let writes = |at: u64| json!({ "entry": "r:local.kept", "at": at, "path": "a", "content": { "text": "a" } });
        let of_source = home.asked("source.write", &writes(0)).await;
        // Whoever is asked is told that code they have not read runs nowhere yet.
        let (_, said, _) = home.shown(of_source).await;
        assert_eq!(said.as_deref(), Some(NOTHING_RUNS));
        home.says(of_source, "allow_always").await.unwrap();
        let of_other = home
            .asked("entry.activate", &activates("r:local.other:1.1.0"))
            .await;
        home.says(of_other, "allow_always").await.unwrap();
        let card = home.asked("entry.activate", &next).await;
        home.says(card, verdict).await.unwrap();
        let waits = home.asked("entry.deactivate", &off).await;

        home.does("entry.deactivate", off.clone()).await;
        assert_eq!(home.holds("r:local.kept").await.0, None);
        assert_ne!(home.asked("entry.activate", &next).await, card, "{verdict}");
        assert_eq!(home.holds("r:local.kept").await.0, None);
        // Nor is it once the entry stands just as it did when they said so.
        home.does("entry.activate", activates("r:local.kept:1.0.0"))
            .await;
        assert_ne!(home.asked("entry.activate", &next).await, card, "{verdict}");
        // What waits to be answered of anything else done to it waits still.
        home.says(waits, "deny").await.unwrap();
        home.goes("source.write", &writes(0)).await;
        home.goes("entry.activate", &activates("r:local.other:1.1.0"))
            .await;
    }
}

/// A yes to removing an entry is to it as it was used then. Another version
/// that is used by now is not what they said may go, nor is the same one that
/// was switched off since and is used again.
#[tokio::test]
async fn a_yes_to_remove_an_entry_ends_as_that_is_switched_off_and_on() {
    let off = json!({ "entry": "r:local.kept" });
    let removes = ("entry.remove", off.clone());
    for next in ["r:local.kept:1.1.0", "r:local.kept:1.0.0"] {
        let home = Turned::new().await;
        let card = home.asked(removes.0, &removes.1).await;
        home.says(card, "allow_once").await.unwrap();
        home.does("entry.deactivate", off.clone()).await;
        let unused = home.asked(removes.0, &removes.1).await;
        assert_ne!(unused, card);
        home.says(unused, "allow_once").await.unwrap();
        home.does("entry.activate", activates(next)).await;
        let anew = home.asked(removes.0, &removes.1).await;
        assert!(![card, unused].contains(&anew), "{next}");
        // Nor is one to it as none was used, at another time that none is.
        home.does("entry.deactivate", off.clone()).await;
        let again = home.asked(removes.0, &removes.1).await;
        assert!(![card, unused, anew].contains(&again), "{next}");
        assert_eq!(home.state(card).await, "settled");
    }
}

/// Switching off what is off already takes back what would switch it on, for
/// a person and for their turn, which is asked nothing: it only takes away.
#[tokio::test]
async fn what_is_off_already_is_switched_on_by_no_answer_from_before() {
    let sky = json!({ "entry": "r:alice.sky" });
    let on = activates("r:alice.sky:1.0.0");
    for (verdict, by_turn) in [
        ("allow_always", false),
        ("allow_always", true),
        ("allow_once", false),
        ("allow_once", true),
    ] {
        let home = Turned::new().await;
        assert_eq!(home.holds("r:alice.sky").await.0, None);
        let card = home.asked("entry.activate", &on).await;
        home.says(card, verdict).await.unwrap();
        let other = activates("r:alice.sea:1.0.0");
        let waits = home.asked("entry.activate", &other).await;
        if by_turn {
            home.goes("entry.deactivate", &sky).await;
        } else {
            home.does("entry.deactivate", sky.clone()).await;
        }
        assert_eq!(answers_kept(&home.home.sanctum, me()).await, 0);
        assert_ne!(home.asked("entry.activate", &on).await, card, "{verdict}");
        assert_eq!(home.holds("r:alice.sky").await.0, None);
        assert_eq!(home.state(waits).await, "open", "another entry's");
    }
}

/// Whoever acts for a person and is no turn of theirs has no scroll used:
/// neither what they left to act by itself nor code that runs.
#[tokio::test]
async fn nobody_but_a_person_and_their_turn_has_a_scroll_used() {
    let home = Turned::new().await;
    for version in ["1.0.0", "1.1.0"] {
        let skill = [("SKILL.md", version.as_bytes())];
        home.ships_scroll("kept", version, &skill).await;
    }
    let chat = testing::chat_of(&home.home.sanctum, me()).await;
    testing::allows_once(&home.home.sanctum, chat, true).await;
    let run = sanctum::RunClaim::new(
        prima::RunId::mint(1, [1; 10]),
        Generation::FIRST,
        me(),
        None,
    );
    let next = activates("s:local.kept:1.1.0");
    for (who, class) in [
        (testing::channel(chat, me()), prima::Class::Forbidden),
        (Caller::Run(run), prima::Class::NotFound),
    ] {
        let refused = home.calls(&who, "entry.activate", next.clone()).await;
        assert_eq!(refused.unwrap_err().class, class);
        assert_eq!(home.holds("s:local.kept").await.0.as_deref(), Some("1.0.0"));
    }
}

/// A yes is to exactly what they were asked about.
#[tokio::test]
async fn what_is_asked_of_one_thing_allows_no_other_done_to_the_same_entry() {
    let file = |more: Value| {
        let mut args = json!({ "entry": "r:local.made", "at": NOW, "path": "cyfr-manifest.json" });
        let members = args.as_object_mut().unwrap();
        members.extend(more.as_object().unwrap().clone());
        args
    };
    let text = |text: &str| json!({ "content": { "text": text } });
    let cases = [
        (
            "source.write",
            file(text("one")),
            vec![
                file(text("two")),
                file(json!({ "remove": true })),
                file(json!({ "path": "a.txt", "content": { "text": "one" } })),
            ],
        ),
        (
            "entry.activate",
            json!({ "entry": "r:local.kept:1.1.0" }),
            vec![
                json!({ "entry": "r:local.kept:1.2.0" }),
                json!({ "entry": "r:local.kept:1.1.0", "changes": { "days": 5 } }),
            ],
        ),
        (
            "entry.fork",
            json!({ "entry": "r:local.kept:1.0.0", "into": "r:local.mine" }),
            vec![
                json!({ "entry": "r:local.kept:1.1.0", "into": "r:local.mine" }),
                json!({ "entry": "r:local.other:1.0.0", "into": "r:local.mine" }),
            ],
        ),
        (
            "build.compile",
            json!({ "entry": "r:local.made" }),
            vec![json!({ "entry": "r:local.made", "libraries": ["r:local.kept:1.0.0"] })],
        ),
        (
            "entry.pull",
            json!({ "entry": "r:alice.weather:1.0.0" }),
            vec![
                json!({ "entry": "r:alice.weather:2.0.0" }),
                json!({ "entry": "r:alice.weather" }),
                json!({ "entry": "r:alice.weather:1.0.0", "registry": ELSEWHERE }),
            ],
        ),
    ];
    for (named, call, others) in cases {
        let home = Turned::new().await;
        let card = home.asked(named, &call).await;
        home.says(card, "allow_once").await.unwrap();
        let mut asked = vec![card];
        for other in others {
            let of_it = home.asked(named, &other).await;
            assert!(!asked.contains(&of_it), "{named} {other}");
            asked.push(of_it);
        }
        assert_eq!(home.state(card).await, "settled", "{named}");
    }
}

/// A yes is to what stood as they were asked.
#[tokio::test]
async fn what_changed_since_they_were_asked_is_asked_about_anew() {
    let activates = |named: &str| ("entry.activate", json!({ "entry": named }));
    let removes = |named: &str| ("entry.remove", json!({ "entry": named }));
    let writes = |named: &str, at: u64, text: &str| {
        let content = json!({ "text": text });
        let args = json!({ "entry": named, "at": at, "path": "a.txt", "content": content });
        ("source.write", args)
    };
    let forks = |from: &str, into: &str| ("entry.fork", json!({ "entry": from, "into": into }));
    let made = |at: u64, more: &str| {
        let content = json!({ "text": more });
        let args =
            json!({ "entry": "r:local.made", "at": at, "path": "notes", "content": content });
        ("source.write", args)
    };
    let changes = json!({ "entry": "r:local.kept:1.1.0", "changes": { "days": 5 } });
    let cases: Vec<(Steps, (&str, Value), Steps)> = vec![
        // Another version runs than did.
        (
            Vec::new(),
            activates("r:local.kept:1.2.0"),
            vec![activates("r:local.kept:1.1.0")],
        ),
        // The same runs, with other defaults than it did.
        (
            vec![activates("r:local.kept:1.1.0")],
            activates("r:local.kept:1.2.0"),
            vec![("entry.activate", changes)],
        ),
        // It has a source, and with it goes more than they were shown.
        (
            Vec::new(),
            removes("r:local.other"),
            vec![writes("r:local.other", 0, "one")],
        ),
        (
            Vec::new(),
            removes("r:local.other"),
            vec![activates("r:local.other:1.1.0")],
        ),
        // Another source of its name.
        (
            vec![writes("r:local.mine", 0, "one")],
            writes("r:local.mine", NOW, "two"),
            vec![removes("r:local.mine"), writes("r:local.mine", 0, "three")],
        ),
        // What is forked is the version that runs.
        (
            Vec::new(),
            forks("r:local.kept", "r:local.mine"),
            vec![activates("r:local.kept:1.1.0")],
        ),
        (
            Vec::new(),
            ("build.compile", json!({ "entry": "r:local.made" })),
            vec![made(NOW, "one")],
        ),
    ];
    for (first, (named, call), changed) in cases {
        let home = Turned::new().await;
        home.steps(&first).await;
        let card = home.asked(named, &call).await;
        home.says(card, "allow_once").await.unwrap();
        home.steps(&changed).await;
        let anew = home.asked(named, &call).await;
        assert_ne!(anew, card, "{named} {call}");
        // What they allowed was used by nothing.
        assert_eq!(home.state(card).await, "settled");
        home.says(anew, "allow_once").await.unwrap();
        home.is_done(named, &call).await;
    }

    // A version it did not have is no part of what they said may go.
    let home = Turned::new().await;
    let (named, call) = removes("r:local.other");
    let card = home.asked(named, &call).await;
    home.says(card, "allow_once").await.unwrap();
    home.ships("asked", "other", "1.3.0").await;
    assert_ne!(home.asked(named, &call).await, card);
}

/// Nothing that a turn's person is asked about by its declaration is done
/// for them with nothing said: whatever is declared so has to be here.
#[tokio::test]
async fn every_operation_that_asks_a_turns_person_asks_them() {
    let home = Turned::new().await;
    let mut calls: BTreeMap<&str, Value> = at_home()
        .into_iter()
        .map(|done| (done.named, done.call))
        .collect();
    calls.insert("entry.remove", json!({ "entry": "r:local.other" }));
    calls.insert("entry.pull", json!({ "entry": "r:alice.weather:1.0.0" }));
    calls.insert("entry.publish", home.publishes("r:alice.sky:1.0.0").await);
    let catalog = compendium::ops::declare(Catalog::default());
    let asking = catalog
        .operations()
        .filter(|decl| !matches!(decl.turn_card, None | Some(TurnCard::None)));
    let mut asked = Vec::new();
    for decl in asking {
        let name = decl.name.to_string();
        let call = calls.remove(name.as_str());
        let call = call.unwrap_or_else(|| panic!("{name} is asked about by no test"));
        asked.push(home.asked(&name, &call).await);
    }
    assert!(calls.is_empty(), "{calls:?}");
    let cards = asked.len();
    asked.sort_unstable();
    asked.dedup();
    assert_eq!((cards, asked.len()), (8, 8), "each on a card of its own");
}

#[tokio::test]
async fn what_a_person_does_themselves_raises_no_card() {
    let (shelf, _) = published().await;
    let home = Turned::new().await;
    for done in at_home() {
        home.does(done.named, done.call).await;
        home.home.tasks.settle().await;
    }
    home.does("entry.remove", json!({ "entry": "t:local.mine" }))
        .await;
    drop(shelf.pull(home.custody.clone(), "1.0.0", &shelf.parts("1.0.0")));
    home.does("entry.pull", json!({ "entry": "r:alice.weather:1.0.0" }))
        .await;
    assert!(!home.sent(0).is_empty());
    // The first there ever was is of a turn's.
    let removes = json!({ "entry": "r:local.other" });
    let card = home.asked("entry.remove", &removes).await;
    assert_eq!(home.first_card().await.card, card);
}

/// Nobody is asked about what cannot be done, and none about what would
/// change nothing, which is answered as it is to its person.
#[tokio::test]
async fn nobody_is_asked_about_what_cannot_be_done_or_changes_nothing() {
    let home = Turned::new().await;
    let file = |named: &str, at: u64, path: &str, text: &str| json!({ "entry": named, "at": at, "path": path, "content": { "text": text } });
    home.does("source.write", file("r:local.mine", 0, "a.txt", "one"))
        .await;
    home.does(
        "source.write",
        file("r:local.yours", 0, "cyfr-manifest.json", "{"),
    )
    .await;
    home.does("entry.activate", json!({ "entry": "r:local.kept:1.0.0" }))
        .await;
    // One version is made, and another is still being built.
    home.does("build.compile", json!({ "entry": "r:local.made" }))
        .await;
    home.home.tasks.settle().await;
    home.does("build.compile", json!({ "entry": "r:local.more" }))
        .await;
    let before = home.stands().await;
    for (named, args, reason) in [
        (
            "entry.activate",
            json!({ "entry": "r:local.kept" }),
            "version_missing",
        ),
        // Whether or not there is one, and before any of it is read.
        (
            "entry.activate",
            json!({ "entry": "s:local.gone" }),
            "version_missing",
        ),
        (
            "entry.activate",
            json!({ "entry": "r:local.kept:9.9.9" }),
            "entry_not_found",
        ),
        (
            "entry.activate",
            json!({ "entry": "r:local.kept:1.1.0", "changes": { "weeks": 1 } }),
            "default_unknown",
        ),
        (
            "entry.deactivate",
            json!({ "entry": "r:local.gone" }),
            "entry_not_found",
        ),
        (
            "entry.deactivate",
            json!({ "entry": "r:local.kept:1.0.0" }),
            "version_not_wanted",
        ),
        (
            "entry.remove",
            json!({ "entry": "r:local.gone" }),
            "entry_not_found",
        ),
        (
            "entry.remove",
            json!({ "entry": "r:local.kept:1.0.0" }),
            "version_not_wanted",
        ),
        (
            "entry.fork",
            json!({ "entry": "r:local.kept", "into": "r:local.other" }),
            "entry_exists",
        ),
        (
            "entry.fork",
            json!({ "entry": "r:local.kept", "into": "t:local.kept" }),
            "fork_name_wrong",
        ),
        (
            "source.write",
            file("r:local.mine", NOW, "../a", "two"),
            "path_invalid",
        ),
        (
            "source.write",
            json!({ "entry": "r:local.mine", "at": NOW, "path": "b.txt", "remove": true }),
            "file_not_found",
        ),
        (
            "entry.remove",
            json!({ "entry": "r:local.more" }),
            "entry_building",
        ),
        (
            "build.compile",
            json!({ "entry": "r:local.gone" }),
            "entry_not_found",
        ),
        (
            "build.compile",
            json!({ "entry": "r:local.made" }),
            "version_exists",
        ),
        (
            "build.compile",
            json!({ "entry": "r:local.yours" }),
            "manifest_invalid",
        ),
        (
            "entry.pull",
            json!({ "entry": "r:local.kept" }),
            "local_stays_home",
        ),
        (
            "entry.pull",
            json!({ "entry": "r:alice.weather", "registry": "https://203.0.113.9" }),
            "registry_not_chosen",
        ),
        (
            "entry.publish",
            json!({
                "entry": "r:alice.sky:1.0.0",
                "registry": AT,
                "digest": format!("sha256:{}", "0".repeat(64)),
            }),
            "release_changed",
        ),
    ] {
        assert_eq!(home.refused(named, &args).await, reason, "{named} {args}");
    }
    let forks = json!({ "entry": "r:local.kept:1.0.0", "into": "r:alice.sky" });
    for (named, args, answer) in [
        (
            "entry.activate",
            json!({ "entry": "r:local.kept:1.0.0" }),
            json!({ "activated": { "entry": "r:local.kept:1.0.0", "revision": 2 } }),
        ),
        // It runs none of these.
        (
            "entry.deactivate",
            json!({ "entry": "r:alice.sky" }),
            json!({ "deactivated": { "entry": "r:alice.sky" } }),
        ),
        (
            "entry.fork",
            forks,
            json!({ "forked": { "entry": "r:alice.sky:1.0.0" } }),
        ),
        // Two of what is there already, whichever it was seen at, and one that
        // comes too late.
        (
            "source.write",
            file("r:local.mine", 0, "a.txt", "one"),
            json!({ "written": { "revision": 3 } }),
        ),
        (
            "source.write",
            file("r:local.mine", 1, "a.txt", "one"),
            json!({ "written": { "revision": 3 } }),
        ),
        (
            "source.write",
            file("r:local.mine", 0, "a.txt", "two"),
            json!({ "changed": { "revision": 3 } }),
        ),
    ] {
        assert_eq!(home.goes(named, &args).await, answer, "{named} {args}");
    }
    assert_eq!(home.stands().await, before);
    assert!(home.custody.asked().is_empty());
    assert_eq!(home.home.tasks.settle().await, ["compendium.build"]);
    let removes = json!({ "entry": "r:local.other" });
    let card = home.asked("entry.remove", &removes).await;
    assert_eq!(home.first_card().await.card, card);
}

/// Changed defaults say where an entry goes with what it is given, so they are on
/// the card to the last letter, or nobody is asked.
#[tokio::test]
async fn changed_defaults_are_shown_whole_or_nobody_is_asked() {
    let home = Turned::new().await;
    let goes = |letters: usize| {
        let to = format!("https://a.example:{}@b.example/", "x".repeat(letters));
        json!({ "entry": "r:local.kept:1.1.0", "changes": { "to": to } })
    };
    let long = goes(5_000);
    let card = home.asked("entry.activate", &long).await;
    let (_, _, facts) = home.shown(card).await;
    let changed = facts
        .iter()
        .filter(|(label, _)| label.replace(", continued", "") == "Changed defaults?");
    let changed: String = changed.map(|(_, value)| value.as_str()).collect();
    assert_eq!(changed, format!("to: {}", long["changes"]["to"]));
    let longer = goes(20_000);
    let why = home.refused("entry.activate", &longer).await;
    assert_eq!(why, "line_not_shown");
}

/// What tells one such call from another is on its card, and what a file is
/// to hold is not. What a model or an outsider wrote is marked as such.
/// What a copy of a tincture is changed by is the source it was built from, or
/// its pages once that is another. Which of them is said, and a yes to one is
/// none to the other.
#[tokio::test]
async fn what_is_copied_of_a_built_tincture_is_part_of_what_was_allowed() {
    let built = async || {
        let home = Turned::new().await;
        for (at, (path, text)) in [0, NOW].into_iter().zip(BUILT) {
            let content = json!({ "text": text });
            let file =
                json!({ "entry": "t:local.built", "at": at, "path": path, "content": content });
            home.does("source.write", file).await;
        }
        home.does("build.compile", json!({ "entry": "t:local.built" }))
            .await;
        home.home.tasks.settle().await;
        home
    };
    let edits = async |home: &Turned| {
        let content = json!({ "text": "let b: string;" });
        let file = json!({ "entry": "t:local.built", "at": NOW, "path": "src/main.ts", "content": content });
        home.does("source.write", file).await;
    };
    let forks = json!({ "entry": "t:local.built:1.0.0", "into": "t:local.mine" });
    let copied = async |home: &Turned| {
        home.goes("entry.fork", &forks).await;
        let inspects = json!({ "entry": "t:local.mine" });
        let read = home.does("entry.inspect", inspects).await;
        let files = read["entry"]["source"]["files"].as_array().unwrap().iter();
        let paths = files.map(|file| file["path"].as_str().unwrap().to_owned());
        paths.collect::<Vec<_>>()
    };
    let (source, pages) = (
        ["cyfr-manifest.json", "src/main.ts"],
        ["cyfr-manifest.json", "dist/index.html"],
    );
    for (is_edited, says, holds) in [
        (false, "The source it was built from", source),
        (true, "Its pages, which are not built from a source", pages),
    ] {
        let home = built().await;
        if is_edited {
            edits(&home).await;
        }
        let card = home.asked("entry.fork", &forks).await;
        let (_, _, facts) = home.shown(card).await;
        assert!(
            facts.contains(&("Copies".to_owned(), says.to_owned())),
            "{facts:?}"
        );
        home.says(card, "allow_once").await.unwrap();
        assert_eq!(copied(&home).await, holds);
    }

    let home = built().await;
    let card = home.asked("entry.fork", &forks).await;
    home.says(card, "allow_once").await.unwrap();
    edits(&home).await;
    let anew = home.asked("entry.fork", &forks).await;
    assert_ne!(anew, card);
    assert_eq!(home.state(card).await, "settled");
    home.says(anew, "allow_once").await.unwrap();
    assert_eq!(copied(&home).await, pages);

    // One that its new name alone makes too large is said to be that, and
    // not its pages, which are a few letters.
    let home = Turned::new().await;
    for (at, (path, text)) in [0, NOW, NOW, NOW].into_iter().zip(full()) {
        let content = json!({ "text": text });
        let file = json!({ "entry": "t:local.built", "at": at, "path": path, "content": content });
        home.does("source.write", file).await;
    }
    home.does("build.compile", json!({ "entry": "t:local.built" }))
        .await;
    home.home.tasks.settle().await;
    for (into, says) in [
        ("t:local.mine", "The source it was built from"),
        (
            "t:local.longer",
            "Its pages. The source it was built from is too large under its new name to be \
             changed here",
        ),
    ] {
        let forks = json!({ "entry": "t:local.built:1.0.0", "into": into });
        let card = home.asked("entry.fork", &forks).await;
        let (_, _, facts) = home.shown(card).await;
        let copies = facts.iter().find(|(label, _)| label == "Copies");
        assert_eq!(copies.unwrap().1, says, "{into}");
        home.says(card, "deny").await.unwrap();
    }

    // A copy of a reagent is of its version, whatever its source is by then.
    let home = Turned::new().await;
    home.does("build.compile", json!({ "entry": "r:local.made" }))
        .await;
    home.home.tasks.settle().await;
    let forks = json!({ "entry": "r:local.made:1.0.0", "into": "r:local.mine" });
    let card = home.asked("entry.fork", &forks).await;
    home.says(card, "allow_once").await.unwrap();
    let content = json!({ "text": "another" });
    let file = json!({ "entry": "r:local.made", "at": NOW, "path": "notes", "content": content });
    home.does("source.write", file).await;
    home.goes("entry.fork", &forks).await;
}

#[tokio::test]
async fn a_card_shows_what_would_be_done() {
    let digest = |home: &Value| home["digest"].as_str().unwrap().to_owned();
    let home = Turned::new().await;
    let publishes = home.publishes("r:alice.sky:1.0.0").await;
    let release = digest(&publishes);
    let whole = "Always allow covers";
    let hidden = "src/a\\u{202e}b.rs";
    let cases = [
        (
            "entry.activate",
            json!({ "entry": "r:local.kept:1.1.0", "changes": { "days": 5 } }),
            "Use this version",
            vec![
                ("Entry?", "r:local.kept"),
                ("Version?", "1.1.0"),
                ("From", "CYFR's own release"),
                ("Until now: version?", "1.0.0"),
                ("Changed defaults?", "days: 5"),
                (
                    "What you always allowed",
                    "Still counts: the version you use now is from the same maker.",
                ),
                (whole, "Use this version: r:local.kept"),
            ],
        ),
        (
            "entry.deactivate",
            json!({ "entry": "r:local.kept" }),
            "Switch this off",
            vec![
                ("Entry?", "r:local.kept"),
                ("Version in use?", "1.0.0"),
                (whole, "Switch this off: r:local.kept"),
            ],
        ),
        (
            "entry.fork",
            json!({ "entry": "r:local.kept", "into": "r:local.mine" }),
            "Make your own copy",
            vec![
                ("Your copy?", "r:local.mine"),
                ("Copied from?", "r:local.kept:1.0.0"),
                (whole, "Make your own copy: r:local.mine"),
            ],
        ),
        (
            "entry.remove",
            json!({ "entry": "r:local.kept" }),
            "Remove this",
            vec![
                ("Entry?", "r:local.kept"),
                ("Versions", "3"),
                ("Version in use?", "1.0.0"),
            ],
        ),
        (
            "entry.remove",
            json!({ "entry": "r:local.made" }),
            "Remove this",
            vec![
                ("Entry?", "r:local.made"),
                ("Versions", "0"),
                ("Source", "At revision 1"),
            ],
        ),
        (
            "source.write",
            json!({
                "entry": "r:local.mine",
                "at": 0,
                "path": "src/a\u{202e}b.rs",
                "content": { "text": "four" },
            }),
            "Write this source",
            vec![
                ("Entry?", "r:local.mine"),
                ("File?", hidden),
                ("Size", "4 bytes"),
                (whole, "Write this source: r:local.mine"),
            ],
        ),
        (
            "source.write",
            json!({ "entry": "r:local.made", "at": 1, "path": "cyfr-manifest.json", "remove": true }),
            "Write this source",
            vec![
                ("Entry?", "r:local.made"),
                ("Removes the file?", "cyfr-manifest.json"),
                (whole, "Write this source: r:local.made"),
            ],
        ),
        (
            "build.compile",
            json!({ "entry": "r:local.made", "libraries": ["r:local.kept:1.0.0"] }),
            "Build this",
            vec![
                ("Entry?", "r:local.made"),
                ("New version?", "1.0.0"),
                ("Source", "At revision 1"),
                ("Library?", "r:local.kept:1.0.0"),
                ("Library from", "CYFR's own release"),
                (whole, "Build this: r:local.made"),
            ],
        ),
        (
            "entry.pull",
            json!({ "entry": "r:alice.weather" }),
            "Get this",
            vec![
                ("Entry?", "r:alice.weather"),
                ("Registry", AT),
                ("Credential", "My registry"),
                ("Version", "The latest release it has"),
                (
                    whole,
                    "Get this with the credential “My registry”: r:alice.weather at https://203.0.113.7:5000",
                ),
            ],
        ),
        (
            "entry.pull",
            json!({ "entry": "r:alice.weather:1.0.0", "registry": ELSEWHERE }),
            "Get this",
            vec![
                ("Entry?", "r:alice.weather"),
                ("Registry", ELSEWHERE),
                ("Credential", "The other one"),
                ("Version?", "1.0.0"),
                (
                    whole,
                    "Get this with the credential “The other one”: r:alice.weather at https://203.0.113.8",
                ),
            ],
        ),
        (
            "entry.publish",
            publishes,
            "Publish this",
            vec![
                ("Entry?", "r:alice.sky"),
                ("Registry", AT),
                ("Credential", "My registry"),
                ("Version?", "1.0.0"),
                ("Digest", release.as_str()),
            ],
        ),
    ];
    for (named, args, title, mut facts) in cases {
        if facts.iter().any(|(label, _)| *label == whole) {
            facts.push((
                "Always allow counts for",
                "Your Aqua and everyone in your crew, and cards already waiting for the same",
            ));
        }
        let home = Turned::new().await;
        let card = home.asked(named, &args).await;
        let (said, _, shown) = home.shown(card).await;
        assert_eq!(said, title);
        let shown: Vec<_> = shown
            .iter()
            .map(|(label, value)| (label.as_str(), value.as_str()))
            .collect();
        assert_eq!(shown[0], ("Asked by", "Your Aqua"));
        assert_eq!(shown[1..], facts, "{named}");
    }
}

/// The build that a turn orders is ordered once its person said yes, by the
/// call that comes after. The call that asked them made none.
#[tokio::test]
async fn a_build_that_was_asked_about_is_ordered_by_none_of_its_repeats() {
    let home = Turned::new().await;
    let args = json!({ "entry": "r:local.made" });
    let under = async |key: &str| {
        let key = key.to_owned();
        home.calls_under(&home.turn, "build.compile", args.clone(), key)
            .await
    };
    let first = under("one").await.unwrap();
    let card = CardId::parse(first["asked"]["card"].as_str().unwrap()).unwrap();
    home.says(card, "allow_once").await.unwrap();
    // Made again under its key it is what it was, whatever was said since,
    // and nothing is ordered by it.
    let again = under("one").await.unwrap_err();
    assert_eq!(again, sanctum::Repeat::<BuildCompile>::unanswerable());
    assert_eq!(home.holds("r:local.made").await, (None, 0, Some(1)));
    assert!(home.home.tasks.settle().await.is_empty());

    let ordered = under("two").await.unwrap();
    assert_eq!(ordered["build"]["state"], "queued");
    assert_eq!(home.home.tasks.settle().await, ["compendium.build"]);
    let again = under("two").await.unwrap();
    assert_eq!(again["build"]["build"], ordered["build"]["build"]);
    assert_eq!(again["build"]["state"], "built");
    assert_eq!(home.holds("r:local.made").await, (None, 1, Some(1)));
}

/// What a turn's call may have sent, one of its own that was never let out.
#[tokio::test]
async fn a_registry_is_asked_by_a_turn_once_its_person_let_it_and_not_before() {
    let (shelf, _) = published().await;
    let home = Turned::new().await;
    let args = json!({ "entry": "r:alice.weather:1.0.0" });
    let allowed = async |credential: EntryId| {
        let raw = RawCall::new(to_raw_value(&args).unwrap().into());
        let call = home.home.sanctum.gate().admit::<EntryPull>(&home.turn, raw);
        let (call, sanctum) = (call.await.unwrap(), home.home.sanctum.clone());
        let read = home.home.sanctum.store().read(move |tx| {
            let allowed = sanctum.cards().registry(
                tx,
                &call,
                credential,
                &Placement::declared("authorization: Bearer {}"),
            );
            Ok::<_, Refusal>(
                allowed
                    .map(drop)
                    .map_err(|why| why.reason.as_str().to_owned()),
            )
        });
        read.await.unwrap()
    };
    let never = Err("registry_not_its_person".to_owned());
    assert_eq!(allowed(credential()).await, never);
    let card = home.asked("entry.pull", &args).await;
    assert_eq!(allowed(credential()).await, never);
    home.says(card, "allow_once").await.unwrap();
    // It is let out by the very call that used the yes up, and by no other.
    assert_eq!(allowed(credential()).await, never);
    assert_eq!(home.state(card).await, "settled");

    let parts = shelf.parts("1.0.0");
    drop(shelf.pull(home.custody.clone(), "1.0.0", &parts));
    let pulled = home.goes("entry.pull", &args).await;
    assert_eq!(pulled["pulled"]["entry"], "r:alice.weather:1.0.0");
    let sent = home.sent(0);
    assert_eq!(sent.len(), 2 + parts.len());
    assert_eq!(sent[0], format!("Head {OF}/manifests/1.0.0"));
    assert_eq!(home.holds("r:alice.weather").await, (None, 1, None));
    assert_eq!(home.state(card).await, "spent");
    assert_eq!(allowed(credential()).await, never);

    // The same again is asked again, and a yes is used up by what is sent,
    // whatever comes of it.
    let again = home.asked("entry.pull", &args).await;
    assert_ne!(again, card);
    home.says(again, "allow_once").await.unwrap();
    drop(home.custody.clone().answers(Ok(head(404, &[]))));
    assert_eq!(home.refused("entry.pull", &args).await, "registry_has_none");
    assert_eq!(home.sent(sent.len()).len(), 1);
    let denied = home.asked("entry.pull", &args).await;
    home.says(denied, "deny").await.unwrap();
    assert_eq!(home.refused("entry.pull", &args).await, "line_denied");
    assert_eq!(home.sent(sent.len()).len(), 1);
}

/// Where no credential goes with it, a turn's pull is asked about all the
/// same, and leave to send one is no leave to send none.
#[tokio::test]
async fn a_turn_pulls_without_a_credential_once_its_person_let_it() {
    let (shelf, _) = published().await;
    let home = Turned::new().await;
    let args = json!({ "entry": "r:alice.weather:1.0.0" });
    let before = home.asked("entry.pull", &args).await;
    home.says(before, "allow_always").await.unwrap();
    home.sets(json!({ "registries": [{ "address": AT }] }))
        .await
        .unwrap();
    let card = home.asked("entry.pull", &args).await;
    let (title, _, facts) = home.shown(card).await;
    assert_eq!(title, "Get this");
    assert!(
        facts
            .iter()
            .any(|it| it == &("Registry".to_owned(), AT.to_owned()))
    );
    assert!(facts.iter().all(|(label, _)| label != "Credential"));
    assert!(home.home.outside.sent().is_empty());

    home.says(card, "allow_once").await.unwrap();
    shelf.gives(&home.home.outside, "1.0.0");
    let pulled = home.goes("entry.pull", &args).await;
    assert_eq!(pulled["pulled"]["entry"], "r:alice.weather:1.0.0");
    let sent = home.home.outside.sent().len();
    assert_eq!(sent, 2 + shelf.parts("1.0.0").len());
    assert!(home.custody.asked().is_empty());
    assert_eq!(home.state(card).await, "spent");
    home.asked("entry.pull", &args).await;
    assert_eq!(home.home.outside.sent().len(), sent);
}

/// A registry takes the credential its person keeps for it. Whatever else is
/// chosen for one is refused as it is chosen, not once something is pulled.
#[tokio::test]
async fn a_registry_is_given_a_credential_for_registries_that_goes_there() {
    let home = Turned::new().await;
    let there = "203.0.113.9";
    let at = format!("https://{there}");
    let uses = |credential| {
        let registry = Registry {
            address: at.clone(),
            credential,
        };
        let compendium = home.home.compendium.clone();
        async move { compendium::testkit::chooses(&compendium, athanor_of(me()), vec![registry]).await }
    };
    uses(None).await;
    let kept = |number: u8, host: &str, methods: &[Method], paths: &[&str], live| VaultEntry {
        entry: EntryId::mint(1, [number; 10]),
        revision: 1,
        name: format!("Number {number}"),
        destination: Destination {
            hosts: vec![HostPattern::parse(host).unwrap()],
            scheme: Scheme::Https,
            port: 443,
            methods: methods.to_vec(),
            paths: paths
                .iter()
                .map(|path| PathPrefix::parse(path).unwrap())
                .collect(),
        },
        placement: Some(Placement::declared("authorization: Bearer {}")),
        disclosable: false,
        live,
        entered: 1,
        expires_at: None,
    };
    let reads = &[Method::Get, Method::Head];
    let registry = CredentialKind::Registry;
    let placed_elsewhere = VaultEntry {
        placement: Some(Placement::declared("x-api-key: {}")),
        ..kept(30, there, reads, &[], true)
    };
    let other = testing::people().seated[1];
    testing::known(&home.home.sanctum, &[&person(other)]).await;
    for (whose, kind, entry) in [
        (
            me(),
            CredentialKind::ApiKey,
            kept(20, there, reads, &[], true),
        ),
        (me(), registry, kept(21, "203.0.113.10", reads, &[], true)),
        (me(), registry, kept(22, there, &reads[..1], &[], true)),
        (me(), registry, kept(23, there, reads, &[], false)),
        (other, registry, kept(24, there, reads, &[], true)),
        (
            me(),
            registry,
            kept(25, there, reads, &["/v1", "/v2x"], true),
        ),
        (
            me(),
            registry,
            kept(26, there, reads, &["/v1", "/v2/alice"], true),
        ),
        (me(), registry, kept(27, there, reads, &["/"], true)),
        (me(), registry, kept(28, there, reads, &[], true)),
        (me(), registry, placed_elsewhere),
    ] {
        store(&home.home.sanctum, whose, kind, entry).await;
    }
    let with = |number: u8| {
        let credential = EntryId::mint(1, [number; 10]);
        json!({ "registries": [{ "address": at, "credential": credential }] })
    };
    // Number 29 is nobody's.
    for number in [20, 21, 22, 23, 24, 25, 29, 30] {
        let refused = home.sets(with(number)).await;
        let refused = refused.map(drop).unwrap_err();
        assert_eq!(
            refused.reason.as_str(),
            "registry_credential_unfit",
            "{number}"
        );
    }
    let stands = home.does("registry.inspect", json!({})).await;
    let stands = &stands["registries"]["registries"];
    assert_eq!(*stands, json!([{ "address": at }]));
    for number in [26, 27, 28] {
        home.sets(with(number)).await.unwrap();
    }

    // One that is gone by now is said to be, where it is to be used, and
    // keeps nothing else from being changed.
    let sanctum = home.home.sanctum.clone();
    let store = home.home.sanctum.store();
    let ends = store.write(arca::Lane::Normal, move |tx| {
        let owner = arca::testkit::athanor(tx, athanor_of(me()));
        sanctum
            .vault()
            .revoke(tx, &owner, EntryId::mint(1, [28; 10]))
    });
    ends.await.unwrap();
    let mut more = with(28);
    more["namespaces"] = json!([{ "namespace": "alice", "registry": at }]);
    home.sets(more).await.unwrap();
    let pulls = json!({ "entry": "r:alice.weather:1.0.0" });
    let refused = home.calls(&home.me, "entry.pull", pulls.clone()).await;
    let gone = "registry_credential_gone";
    assert_eq!(refused.unwrap_err().reason.as_str(), gone);
    assert_eq!(home.refused("entry.pull", &pulls).await, gone);
    // Taken off, it is asked for as anybody would.
    home.sets(json!({ "registries": [{ "address": at }] }))
        .await
        .unwrap();
    home.home.outside.answers(404, Vec::new(), Vec::new());
    let refused = home.calls(&home.me, "entry.pull", pulls).await;
    assert_eq!(refused.unwrap_err().reason.as_str(), "registry_has_none");
    assert!(home.custody.asked().is_empty());
}

/// A credential goes to a registry's list only where it may. One for the
/// entries alone stays, and a list that nobody sees without one says so.
#[tokio::test]
async fn a_list_is_asked_with_the_credential_that_may_go_there() {
    for (number, path, goes) in [(40, "/v2", false), (41, "/v1", true), (42, "/", true)] {
        let home = Turned::new().await;
        let entry = VaultEntry {
            entry: EntryId::mint(1, [number; 10]),
            revision: 1,
            name: format!("Number {number}"),
            destination: Destination {
                hosts: vec![HostPattern::parse("203.0.113.7").unwrap()],
                scheme: Scheme::Https,
                port: 5_000,
                methods: vec![Method::Get, Method::Head],
                paths: vec![PathPrefix::parse(path).unwrap()],
            },
            placement: Some(Placement::declared("authorization: Bearer {}")),
            disclosable: false,
            live: true,
            entered: 1,
            expires_at: None,
        };
        let credential = entry.entry;
        store(&home.home.sanctum, me(), CredentialKind::Registry, entry).await;
        home.uses(credential).await;
        let list = br#"{"entries":[],"total":0}"#.to_vec();
        home.home
            .outside
            .answers(200, Vec::new(), vec![list.clone()]);
        drop(
            home.custody
                .clone()
                .answers_with(Ok(head(200, &[])), vec![list]),
        );
        home.does("registry.search", json!({ "registry": AT }))
            .await;
        let (by_teller, bare) = (home.custody.asked(), home.home.outside.sent());
        assert_eq!(
            (by_teller.len(), bare.len()),
            if goes { (1, 0) } else { (0, 1) },
            "{path}"
        );
        if !goes {
            home.home.outside.answers(401, Vec::new(), Vec::new());
            let refused = home.calls(&home.me, "registry.search", json!({ "registry": AT }));
            let refused = refused.await.unwrap_err();
            assert_eq!(refused.reason.as_str(), "registry_list_credential_unfit");
        }
        let elsewhere = json!({ "registry": "https://203.0.113.9" });
        let refused = home.calls(&home.me, "registry.search", elsewhere).await;
        assert_eq!(refused.unwrap_err().reason.as_str(), "registry_not_chosen");
    }
}

/// Whoever names it, a registry that nobody chose is not asked: neither a
/// person's own call has it be, nor a turn's, which its person is not even
/// asked about. An address that was not there before is signed for.
#[tokio::test]
async fn a_registry_that_nobody_chose_is_asked_nothing() {
    let home = Turned::new().await;
    let unchosen = "https://203.0.113.9";
    let pulls = json!({ "entry": "r:alice.weather:1.0.0", "registry": unchosen });
    let refused = home.calls(&home.me, "entry.pull", pulls.clone()).await;
    let not_chosen = "registry_not_chosen";
    assert_eq!(refused.unwrap_err().reason.as_str(), not_chosen);
    assert_eq!(home.refused("entry.pull", &pulls).await, not_chosen);
    for sets in [
        json!({ "registries": [{ "address": unchosen }] }),
        json!({ "namespaces": [{ "namespace": "alice", "registry": unchosen }] }),
    ] {
        let refused = home.sets(sets).await;
        assert_eq!(refused.unwrap_err().reason.as_str(), not_chosen);
    }
    for adds in [
        json!({ "address": unchosen }),
        json!({ "address": unchosen, "entry": credential() }),
    ] {
        let unsigned = home.calls(&home.me, "registry.add", adds).await;
        let unsigned = unsigned.unwrap_err();
        assert_eq!(unsigned.class, prima::Class::ConfirmationRequired);
    }
    assert!(home.custody.asked().is_empty() && home.home.outside.sent().is_empty());
}

#[tokio::test]
async fn a_pull_allowed_for_good_is_so_of_that_entry_at_that_registry() {
    let home = Turned::new().await;
    let pulls = |named: &str| json!({ "entry": named });
    let first = home
        .asked("entry.pull", &pulls("r:alice.weather:1.0.0"))
        .await;
    home.says(first, "allow_always").await.unwrap();
    // Any version of it, and the latest there is.
    for (sent, named) in [
        "r:alice.weather:1.0.0",
        "r:alice.weather:2.0.0",
        "r:alice.weather",
    ]
    .into_iter()
    .enumerate()
    {
        drop(home.custody.clone().answers(Ok(head(404, &[]))));
        let refused = home.refused("entry.pull", &pulls(named)).await;
        assert_eq!(refused, "registry_has_none", "{named}");
        assert_eq!(home.sent(0).len(), sent + 1);
    }
    home.asked("entry.pull", &pulls("r:alice.other:1.0.0"))
        .await;
    let elsewhere = json!({ "entry": "r:alice.weather:1.0.0", "registry": ELSEWHERE });
    home.asked("entry.pull", &elsewhere).await;
    // It is to send that credential, and is asked again while another is
    // chosen for the same place.
    home.uses(spare()).await;
    let args = pulls("r:alice.weather:1.0.0");
    assert_ne!(home.asked("entry.pull", &args).await, first);
    home.uses(credential()).await;
    drop(home.custody.clone().answers(Ok(head(404, &[]))));
    let refused = home.refused("entry.pull", &args).await;
    assert_eq!(refused, "registry_has_none");
    // So is a yes to one use.
    let args = pulls("r:alice.other:1.0.0");
    let once = home.asked("entry.pull", &args).await;
    home.says(once, "allow_once").await.unwrap();
    home.uses(spare()).await;
    assert_ne!(home.asked("entry.pull", &args).await, once);
    home.uses(credential()).await;
    home.forgets().await;
    home.asked("entry.pull", &pulls("r:alice.weather:2.0.0"))
        .await;
}

/// Under a key, a turn's release is asked about with its signature, which was
/// checked before anybody is asked, and another signature is another asking.
#[tokio::test]
async fn a_turn_publishes_a_signed_release_under_the_key_its_namespace_is_held_to() {
    let home = Turned::new().await;
    compendium::testkit::places(&home.home.compendium, athanor_of(me()), signed_by(7)).await;
    let looks = json!({ "entry": "r:alice.sky:1.0.0", "release": {} });
    let shown = home.goes("entry.inspect", &looks).await;
    let digest = shown["release"]["digest"].as_str().unwrap().to_owned();
    assert_eq!(shown["release"]["to_sign"], true);
    let call = |signature: Option<String>| {
        let mut call = json!({ "entry": "r:alice.sky:1.0.0", "registry": AT, "digest": digest });
        if let Some(signature) = signature {
            call["signature"] = signature.into();
        }
        call
    };
    let of = Digest::parse(&digest).unwrap();
    for (signature, reason) in [
        (None, "signature_missing"),
        (Some(bundle(8, of)), "signature_refused"),
    ] {
        assert_eq!(
            home.refused("entry.publish", &call(signature)).await,
            reason
        );
    }
    let card = home
        .asked("entry.publish", &call(Some(bundle(7, of))))
        .await;
    let (_, _, facts) = home.shown(card).await;
    let signed = (
        "Signature".to_owned(),
        "Valid, and published with it".to_owned(),
    );
    assert!(facts.contains(&signed), "{facts:?}");
    assert!(home.custody.asked().is_empty());
}

#[tokio::test]
async fn a_turn_publishes_the_release_its_person_was_shown_once_they_said_yes() {
    let home = Turned::new().await;
    // Nothing leaves by the first asking, and nobody is asked about it.
    let publishes = home.publishes("r:alice.sky:1.0.0").await;
    assert!(home.custody.asked().is_empty());
    let card = home.asked("entry.publish", &publishes).await;
    home.says(card, "allow_once").await.unwrap();
    // What is put beside a release is its signature. A bundle is taken only
    // where the namespace is held to a key that it can be checked by: with
    // none, nobody is even asked.
    let mut signed = publishes.clone();
    signed["signature"] =
        r#"{"mediaType":"application/vnd.dev.sigstore.bundle.v0.3+json","messageSignature":{"signature":"another"}}"#.into();
    assert_eq!(
        home.refused("entry.publish", &signed).await,
        "signature_unasked"
    );
    // Nor is it sent with another credential than they were shown.
    home.uses(spare()).await;
    assert_ne!(home.asked("entry.publish", &publishes).await, card);
    home.uses(credential()).await;

    drop(takes(home.custody.clone().answers(Ok(head(404, &[]))), 4));
    let done = home.goes("entry.publish", &publishes).await;
    assert_eq!(done["published"]["digest"], publishes["digest"]);
    let sent = home.sent(0);
    assert_eq!(sent.len(), 1 + 4 * 3 + 1);
    assert_eq!(sent[0], "Head /v2/alice/r/sky/manifests/1.0.0");
    assert_eq!(home.state(card).await, "spent");
    home.asked("entry.publish", &publishes).await;
    // A turn's call again under its key is not told that it is public: its
    // person may have been asked instead, and which it was is kept nowhere.
    let under = |key: &str| {
        home.calls_under(
            &home.turn,
            "entry.publish",
            publishes.clone(),
            key.to_owned(),
        )
    };
    assert!(under("kept").await.unwrap()["asked"]["card"].is_string());
    assert_eq!(
        under("kept").await.unwrap_err().reason.as_str(),
        "answer_lost"
    );

    // What takes the release's place meanwhile is not what they allowed.
    let next = home.asked("entry.publish", &publishes).await;
    home.says(next, "allow_once").await.unwrap();
    home.does("entry.remove", json!({ "entry": "r:alice.sky" }))
        .await;
    home.ships("another", "third", "1.0.0").await;
    let forks = json!({ "entry": "r:local.third:1.0.0", "into": "r:alice.sky" });
    home.does("entry.fork", forks).await;
    let refused = home.refused("entry.publish", &publishes).await;
    assert_eq!(refused, "release_changed");
    assert_eq!(home.sent(0).len(), sent.len());
    // Their person's own call of the same is signed for, and sends nothing
    // before it is.
    let before = home.sent(0).len();
    let publishes = home.publishes("r:alice.sky:1.0.0").await;
    let unsigned = home.calls(&home.me, "entry.publish", publishes).await;
    assert_eq!(
        unsigned.unwrap_err().class,
        prima::Class::ConfirmationRequired
    );
    assert_eq!(home.sent(0).len(), before);
}
