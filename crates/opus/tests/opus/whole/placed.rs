// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home with no Locus of its own, whose runs and builds go to the node its
//! person's programs are on. One node speaks for nothing that is on another.

use std::collections::BTreeMap;
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use compendium::{BuildRefusal, BuildRunner};
use opus::ops::{ProgramCreate, ProgramHandlers, ProgramSession};
use opus::ports::{LocusPlaces, NoPlace, Placed, Room};
use opus::testkit::locus::backends::Heard;
use opus::testkit::locus::builds::Reply;
use opus::testkit::locus::homes::Homes;
use opus::testkit::locus::pool::{Of, has};
use opus::testkit::locus::worker::report;
use opus::{
    DialedLocus, EgressPolicy, Loci, LocusClient, LocusDial, LocusEndpoint, LocusRole, NoLocus,
    RoleBytes,
};
use prima::entry::EntryKind;
use prima::locus::identity::Identities;
use prima::locus::pool::HolderKind;
use prima::task::{BoxFuture, Computing, Tasks, Token, Work};

use super::*;
use crate::builds::{made, order};
use crate::support::Runtime;

/// What a home starts goes on by itself.
struct Going;

#[expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]
impl Tasks for Going {
    fn effect(&self, _name: &'static str, work: BoxFuture<'static, ()>) {
        tokio::spawn(work);
    }

    fn computes(&self, _name: &'static str, work: Computing) {
        work();
    }

    fn run(&self, _name: &'static str, work: Work) {
        tokio::spawn(work(Token::default()));
    }
}

/// How much of all nodes together one home has a share of: a machine on each.
const SHARE: u64 = 2 << 30;

/// The nodes there are, each with room for one athanor.
struct Nodes {
    loci: BTreeMap<String, FakeLocus>,
    /// Which node each place that is held is on, and how much was asked for.
    held: Mutex<BTreeMap<String, (String, u64)>>,
    /// How often a place was asked for.
    asked: AtomicUsize,
}

impl LocusPlaces for Nodes {
    fn place<'a>(
        &'a self,
        handle: &'a str,
        room: Room,
        node: Option<&'a str>,
    ) -> BoxFuture<'a, Result<Placed, NoPlace>> {
        self.asked.fetch_add(1, Ordering::Relaxed);
        Box::pin(async move {
            let mut held = self.held.lock().unwrap();
            let is_free = |node: &&String| held.values().all(|(it, _)| it != *node);
            let node = node.map(str::to_owned);
            let node = node.or_else(|| self.loci.keys().find(is_free).cloned());
            let node = node.ok_or(NoPlace::Full)?;
            let taken: u64 = held.values().map(|(_, bytes)| bytes).sum();
            if taken + room.memory_bytes > SHARE {
                return Err(NoPlace::Full);
            }
            held.insert(handle.to_owned(), (node.clone(), room.memory_bytes));
            let endpoint = self.loci[&node].endpoint(home());
            Ok(Placed { node, endpoint })
        })
    }

    fn release<'a>(
        &'a self,
        handle: &'a str,
        _node: &'a str,
        _memory_bytes: u64,
        _last: bool,
    ) -> BoxFuture<'a, bool> {
        Box::pin(async move { self.held.lock().unwrap().remove(handle).is_some() })
    }
}

/// Such a home, and the Loci of its two nodes: the first who runs anything is on
/// the first.
async fn placed() -> (Home, [FakeLocus; 2], opus::ports::BuildClient) {
    let (home, loci, builds, _) = placed_by().await;
    (home, loci, builds)
}

/// The same, and who places it.
async fn placed_by() -> (Home, [FakeLocus; 2], opus::ports::BuildClient, Arc<Nodes>) {
    let node = |secret| Homes::of([(home(), [secret; 32])]);
    let loci = [
        FakeLocus::of(node(3), Default::default()).await,
        FakeLocus::of(node(4), Default::default()).await,
    ];
    let named = ["1", "2"].map(|n| n.repeat(32));
    let nodes = Arc::new(Nodes {
        loci: named.into_iter().zip(loci.clone()).collect(),
        held: Mutex::default(),
        asked: AtomicUsize::default(),
    });
    let (home, at) = hosted(None, nodes.clone()).await;
    (home, loci, opus::ports::BuildClient::new(at), nodes)
}

/// A home with this Locus of its own, or none, that is given places by `nodes`.
async fn hosted(own: Option<LocusEndpoint>, nodes: Arc<dyn LocusPlaces>) -> (Home, Loci) {
    let parts = Parts {
        home: home(),
        tasks: Arc::new(Going),
        catalog: opus::ops::declare(sanctum::ops::declare(Catalog::default())),
        entries: Arc::new(compendium::ports::Facts),
        fences: Arc::new(RunFences::default()),
        ..Parts::default()
    };
    let parts = parts.with_domains(&[compendium::DOMAIN, opus::DOMAIN]);
    let gate = lines(vec![LineAnswer::Allow; 4]);
    let sanctum = Arc::new(gate.sanctum(parts));
    let own = Arc::new(LocusClient::new(home(), own));
    let at = Loci::new(sanctum.clone(), own, Some(nodes));
    let builds = Arc::new(compendium::testkit::FakeBuilds::default());
    let quota = Arc::new(NoQuota);
    let compendium = Compendium::new(
        sanctum.clone(),
        builds,
        Arc::new(Outside::default()),
        quota.clone(),
        Vec::new(),
    );
    let compendium = Arc::new(compendium);
    let shipped = Shipped::all(&seed()).unwrap();
    for of in [people().seated[0], people().seated[1]] {
        let filled = compendium::testkit::fill(&compendium, athanor_of(of), &shipped);
        filled.await.unwrap();
    }
    let opus = Arc::new(Opus::new(
        sanctum.clone(),
        compendium,
        at.clone(),
        EgressPolicy::default(),
        Arc::new(Outside::default()),
        quota,
        Arc::new(opus::testkit::NobodyWaits),
    ));
    opus.start();
    let home = Home {
        sanctum,
        opus,
        tasks: Arc::default(),
        me: people().seated[0],
    };
    (home, at)
}

impl Home {
    fn of_the_other(&self) -> Self {
        Self {
            sanctum: self.sanctum.clone(),
            opus: self.opus.clone(),
            tasks: self.tasks.clone(),
            me: people().seated[1],
        }
    }
}

#[tokio::test]
async fn runs_and_builds_go_to_the_node_of_their_athanor() {
    let (one, [first, second], builds) = placed().await;
    let other = one.of_the_other();
    for (locus, home) in [(&first, &one), (&second, &other)] {
        locus.is_called_by(&home.opus);
        locus.plays(HTTP, |guest| async move {
            let called = guest.called_with();
            // It is not over by itself.
            if json::write(&called).contains("returns") {
                guest.returns(&called).await.ok();
            } else {
                std::future::pending::<()>().await;
            }
        });
    }
    let run = one.starts(json!({ "url": "returns" })).await;
    assert!(matches!(one.ends(run).await, RunEnd::Completed(_)));
    let run = other.starts(json!({ "url": "returns" })).await;
    let goes_on = other.starts(json!({ "url": "goes on" })).await;
    assert_eq!((first.given().len(), second.given().len()), (1, 2));
    assert!(second.given()[0].ends_with(&run.to_string()));

    first.builds().replies(Reply::built(made()));
    assert!(builds.run(order(EntryKind::Reagent)).await.is_ok());
    let ordered = first.builds().ordered().await.unwrap();
    assert_eq!(ordered.athanor, athanor_of(one.me).to_string());

    // One that is stopped is ended where it runs.
    other.stops(goes_on).await;
    let told = async {
        while second.told_to_end().is_empty() {
            tokio::time::sleep(Duration::from_millis(2)).await;
        }
    };
    let told = tokio::time::timeout(Duration::from_secs(10), told).await;
    told.expect("its own node is told");
    assert!(first.told_to_end().is_empty());
}

/// What `of` is told that their builds are built with, by name. None where that is
/// not known yet.
async fn offered(builds: &opus::ports::BuildClient, of: &Home) -> Option<Vec<String>> {
    let offered = builds.toolchains(athanor_of(of.me)).await.unwrap();
    offered.map(|all| all.into_iter().map(|it| it.name).collect())
}

/// Two nodes need not build with the same. Whoever has a place is told of the node
/// that is on, and whoever has none that it is not known yet, wherever else the home
/// is.
#[tokio::test]
async fn everybody_is_told_what_their_own_node_builds_with() {
    let (one, [first, second], builds, nodes) = placed_by().await;
    let other = one.of_the_other();
    first.builds().lacks("javascript");
    let told = async || [offered(&builds, &one).await, offered(&builds, &other).await];
    let of_first = Some(vec!["rust".to_owned()]);
    let of_second = Some(vec!["rust".to_owned(), "javascript".to_owned()]);
    assert_eq!(told().await, [None, None]);
    first.builds().replies(Reply::built(made()));
    assert!(builds.run(order(EntryKind::Reagent)).await.is_ok());
    // The other's first build is not theirs to be told of by this one's node.
    assert_eq!(told().await, [of_first.clone(), None]);
    assert_eq!(nodes.asked.load(Ordering::Relaxed), 1);
    second.builds().replies(Reply::built(made()));
    assert!(builds.run(of_the(&other)).await.is_ok());
    assert_eq!(told().await, [of_first, of_second]);
    assert_eq!(nodes.asked.load(Ordering::Relaxed), 2);
}

/// A build of a reagent of `of`.
fn of_the(of: &Home) -> compendium::BuildOrder {
    compendium::BuildOrder {
        athanor: athanor_of(of.me),
        ..order(EntryKind::Reagent)
    }
}

/// Looking keeps no place, and takes nothing of the home's share: as many machines
/// are had after it as there is room for.
#[tokio::test(start_paused = true)]
async fn whoever_looks_what_builds_holds_no_place_for_it() {
    let (one, loci, builds, nodes) = placed_by().await;
    let other = one.of_the_other();
    let all_build = async || {
        for (locus, of) in loci.iter().zip([&one, &other]) {
            locus.builds().replies(Reply::built(made()));
            assert!(builds.run(of_the(of)).await.is_ok());
        }
    };
    all_build().await;
    assert_eq!(nodes.held.lock().unwrap().len(), 2);
    // A page with the list is open, and is looked at again and again.
    for _ in 0..8 {
        tokio::time::sleep(Duration::from_secs(10)).await;
        offered(&builds, &one).await;
        offered(&builds, &other).await;
    }
    assert_eq!(nodes.held.lock().unwrap().len(), 0);
    assert_eq!(offered(&builds, &one).await, None);
    assert_eq!(nodes.asked.load(Ordering::Relaxed), 2);
    all_build().await;
}

/// What the first node says of a run that is on the second is nobody's word: not
/// that its runner is gone, nor any call for it, whatever secret it is by.
#[tokio::test]
async fn a_node_speaks_for_no_run_of_another() {
    let (one, [first, second], _builds) = placed().await;
    let other = one.of_the_other();
    first.is_called_by(&one.opus);
    // The first has a place, and is the one whatever is said here comes from.
    first.plays(HTTP, |guest| async move {
        let called = guest.called_with();
        guest.returns(&called).await.ok();
    });
    let run = one.starts(json!({})).await;
    one.ends(run).await;
    let run = other.starts(json!({})).await;
    assert_eq!(second.given().len(), 1);
    let attempt = format!("{}/{run}.1", home());
    let member = one.sanctum.store().activation();
    let gone = json!({ "runner": "r", "member": member.to_string(), "attempts": [attempt] });
    let (status, _) = report(&one.opus, Callback::RunnerExited, &gone.to_string()).await;
    assert_eq!(status, 200);
    assert!(!matches!(other.stands(run).await, RunState::Ended(_)));
}

/// The way to a Locus, and how often it was gone.
struct Counts {
    dial: Arc<dyn LocusDial>,
    dials: Arc<AtomicUsize>,
}

impl LocusDial for Counts {
    fn dial(&self) -> BoxFuture<'_, Result<DialedLocus, NoLocus>> {
        self.dials.fetch_add(1, Ordering::Relaxed);
        self.dial.dial()
    }

    fn reaches<'a>(
        &'a self,
        role: LocusRole,
        at: &'a str,
    ) -> BoxFuture<'a, Result<RoleBytes, NoLocus>> {
        self.dial.reaches(role, at)
    }

    fn comes_to(&self, told: Result<(), &NoLocus>) {
        self.dial.comes_to(told);
    }

    fn vouches(&self, name: &str, statement: &str, signature: &[u8]) -> bool {
        self.dial.vouches(name, statement, signature)
    }
}

/// The node that serves the home, which runs virtual machines too: it is known
/// there as it is by its own Locus.
struct OwnNode {
    locus: FakeLocus,
    dials: Arc<AtomicUsize>,
    released: Mutex<Vec<bool>>,
}

impl OwnNode {
    fn endpoint(&self) -> LocusEndpoint {
        let endpoint = self.locus.endpoint(home());
        let dial = Arc::new(Counts {
            dial: endpoint.dial,
            dials: self.dials.clone(),
        });
        LocusEndpoint { dial, ..endpoint }
    }
}

impl LocusPlaces for OwnNode {
    fn place<'a>(
        &'a self,
        _handle: &'a str,
        _room: Room,
        _node: Option<&'a str>,
    ) -> BoxFuture<'a, Result<Placed, NoPlace>> {
        Box::pin(async move {
            Ok(Placed {
                node: "1".repeat(32),
                endpoint: self.endpoint(),
            })
        })
    }

    fn release<'a>(
        &'a self,
        _handle: &'a str,
        _node: &'a str,
        _memory_bytes: u64,
        last: bool,
    ) -> BoxFuture<'a, bool> {
        Box::pin(async move {
            self.released.lock().unwrap().push(last);
            true
        })
    }
}

/// A home that is placed on its own node is on its Locus once, before, meanwhile and
/// after.
#[tokio::test(start_paused = true)]
async fn a_home_that_is_placed_at_home_stays_on_its_own_locus() {
    let locus = FakeLocus::of(Homes::of([(home(), [3; 32])]), Default::default()).await;
    let node = Arc::new(OwnNode {
        locus: locus.clone(),
        dials: Arc::default(),
        released: Mutex::default(),
    });
    let (one, _at) = hosted(Some(node.endpoint()), node.clone()).await;
    locus.is_called_by(&one.opus);
    locus.plays(HTTP, |guest| async move {
        let called = guest.called_with();
        guest.returns(&called).await.ok();
    });
    locus.backends().gives_vms();
    locus
        .backends()
        .plays("the-shell", || |_: Heard<'_>| Vec::new());
    let runs = async || {
        let run = one.starts(json!({})).await;
        assert!(matches!(one.ends(run).await, RunEnd::Completed(_)));
        assert_eq!(node.dials.load(Ordering::Relaxed), 1);
    };
    runs().await;

    let shell = json!({
        "program": "shell", "way": "terminal", "command": "the-shell",
        "folder": { "kept": { "megabytes": 64 } },
    });
    let created = one.does::<ProgramCreate>(shell, |opus, call| {
        Box::pin(async move { ProgramHandlers::create(&*opus, call).await })
    });
    created.await;
    let acts = async |act: serde_json::Value| {
        let args = json!({ "program": "shell", "act": act });
        let acted = one.does::<ProgramSession>(args, |opus, call| {
            Box::pin(async move { ProgramHandlers::session(&*opus, call).await })
        });
        acted.await
    };
    let opened = acts(json!({ "open": { "columns": 80, "rows": 24 } })).await;
    assert_eq!(locus.backends().running().len(), 1);
    tokio::time::sleep(Duration::from_secs(30)).await;
    runs().await;
    let session = opened["opened"]["session"].as_str().unwrap();
    acts(json!({ "close": { "session": session } })).await;
    tokio::time::sleep(Duration::from_secs(200)).await;
    assert_eq!(*node.released.lock().unwrap(), [true]);
    runs().await;
    tokio::time::sleep(Duration::from_secs(120)).await;
    runs().await;
}

/// One node, which may come to know the home by another secret.
struct Renews {
    locus: FakeLocus,
    /// Whether its runtime is to be reached.
    has_runtime: bool,
    asked: AtomicUsize,
}

impl Renews {
    async fn new(has_runtime: bool) -> Arc<Self> {
        let locus = FakeLocus::of(Homes::of([(home(), [3; 32])]), Default::default()).await;
        let asked = AtomicUsize::default();
        Arc::new(Self {
            locus,
            has_runtime,
            asked,
        })
    }
}

impl LocusPlaces for Renews {
    fn place<'a>(
        &'a self,
        _handle: &'a str,
        _room: Room,
        _node: Option<&'a str>,
    ) -> BoxFuture<'a, Result<Placed, NoPlace>> {
        self.asked.fetch_add(1, Ordering::Relaxed);
        let mut endpoint = self.locus.endpoint(home());
        if !self.has_runtime {
            endpoint.dial = Arc::new(Runtime::nowhere());
        }
        let node = "1".repeat(32);
        Box::pin(async move { Ok(Placed { node, endpoint }) })
    }

    fn release<'a>(
        &'a self,
        _handle: &'a str,
        _node: &'a str,
        _memory_bytes: u64,
        _last: bool,
    ) -> BoxFuture<'a, bool> {
        Box::pin(async { true })
    }
}

/// A build that such a node refuses has its place asked for again before the next.
#[tokio::test]
async fn a_build_asks_again_for_a_node_that_does_not_know_the_home() {
    let node = Renews::new(false).await;
    let (_one, at) = hosted(None, node.clone()).await;
    let builds = opus::ports::BuildClient::new(at);
    let role = node.locus.builds();
    role.replies(Reply::built(made()));
    assert!(builds.run(order(EntryKind::Reagent)).await.is_ok());
    node.locus.homes().has(home(), [7; 32]);
    let refused = builds.run(order(EntryKind::Reagent)).await;
    assert_eq!(refused.unwrap_err(), BuildRefusal::Unavailable);
    role.replies(Reply::built(made()));
    assert!(builds.run(order(EntryKind::Reagent)).await.is_ok());
    assert_eq!(node.asked.load(Ordering::Relaxed), 2);
}

/// A node that comes to know the home by another secret cuts a build that is under
/// way short, and says nothing of why. The next is no worse for it.
#[tokio::test]
async fn a_build_asks_again_for_a_node_that_cut_the_last_one_short() {
    let node = Renews::new(false).await;
    let (_one, at) = hosted(None, node.clone()).await;
    let builds = opus::ports::BuildClient::new(at);
    let role = node.locus.builds();
    role.replies(Reply::cut().saying("compiling", "Compiling made"));
    let cut = builds.run(order(EntryKind::Reagent)).await;
    assert_eq!(cut.unwrap_err(), BuildRefusal::Unavailable);
    node.locus.homes().has(home(), [7; 32]);
    role.replies(Reply::built(made()));
    assert!(builds.run(order(EntryKind::Reagent)).await.is_ok());
    assert_eq!(node.asked.load(Ordering::Relaxed), 2);
}

/// What such a node would say it builds with is no word of the one the next build
/// goes to, and whoever looks takes nothing of the doubt away.
#[tokio::test]
async fn a_node_in_doubt_says_nothing_of_what_builds() {
    let node = Renews::new(false).await;
    let (one, at) = hosted(None, node.clone()).await;
    let builds = opus::ports::BuildClient::new(at);
    let role = node.locus.builds();
    role.replies(Reply::built(made()));
    assert!(builds.run(order(EntryKind::Reagent)).await.is_ok());
    assert_eq!(offered(&builds, &one).await.unwrap().len(), 2);
    role.replies(Reply::cut());
    assert!(builds.run(order(EntryKind::Reagent)).await.is_err());
    node.locus.homes().has(home(), [7; 32]);
    for _ in 0..2 {
        assert_eq!(offered(&builds, &one).await, None);
    }
    assert_eq!(node.asked.load(Ordering::Relaxed), 1);
    role.lacks("javascript");
    role.replies(Reply::built(made()));
    assert!(builds.run(order(EntryKind::Reagent)).await.is_ok());
    assert_eq!(offered(&builds, &one).await.unwrap(), ["rust"]);
    assert_eq!(node.asked.load(Ordering::Relaxed), 2);
}

/// Nor is whatever comes after such a node was asked what it counted, and refused
/// to say.
#[tokio::test(start_paused = true)]
async fn a_node_that_refuses_to_say_what_it_counted_is_asked_for_again() {
    let node = Renews::new(false).await;
    let (_one, at) = hosted(None, node.clone()).await;
    let builds = opus::ports::BuildClient::new(at);
    let role = node.locus.builds();
    role.replies(Reply::built(made()));
    assert!(builds.run(order(EntryKind::Reagent)).await.is_ok());
    node.locus.homes().has(home(), [7; 32]);
    // It is asked for its counters, and has the home's place still.
    tokio::time::sleep(Duration::from_secs(30)).await;
    assert_eq!(node.asked.load(Ordering::Relaxed), 1);
    role.replies(Reply::built(made()));
    assert!(builds.run(order(EntryKind::Reagent)).await.is_ok());
    assert_eq!(node.asked.load(Ordering::Relaxed), 2);
}

/// And so has a stream that it does not welcome, before the next run.
#[tokio::test(start_paused = true)]
async fn a_run_asks_again_for_a_node_that_does_not_know_the_home() {
    let node = Renews::new(true).await;
    let (one, _at) = hosted(None, node.clone()).await;
    node.locus.is_called_by(&one.opus);
    node.locus.plays(HTTP, |guest| async move {
        let called = guest.called_with();
        guest.returns(&called).await.ok();
    });
    let run = one.starts(json!({})).await;
    assert!(matches!(one.ends(run).await, RunEnd::Completed(_)));
    node.locus.homes().has(home(), [7; 32]);
    // Its stream is over, and it is dialed again.
    tokio::time::sleep(Duration::from_secs(5)).await;
    let run = one.starts(json!({})).await;
    assert!(matches!(one.ends(run).await, RunEnd::Completed(_)));
    assert_eq!(node.asked.load(Ordering::Relaxed), 2);
}

/// What ran on such a node went with the secret, and nobody there says so. It ends
/// as soon as what runs at a Locus that is gone, whether the home asks for the
/// place by itself or for another run.
#[tokio::test(start_paused = true)]
async fn a_run_ends_soon_where_its_node_does_not_know_the_home() {
    for is_another_begun in [false, true] {
        let node = Renews::new(true).await;
        let (one, _at) = hosted(None, node.clone()).await;
        node.locus.is_called_by(&one.opus);
        node.locus.plays(HTTP, |guest| async move {
            let called = guest.called_with();
            // It is not over by itself.
            if json::write(&called).contains("returns") {
                guest.returns(&called).await.ok();
            } else {
                std::future::pending::<()>().await;
            }
        });
        let run = one.starts(json!({ "url": "goes on" })).await;
        tokio::time::sleep(Duration::from_secs(3)).await;
        node.locus.homes().has(home(), [7; 32]);
        if is_another_begun {
            tokio::time::sleep(Duration::from_secs(5)).await;
            let other = one.starts(json!({ "url": "returns" })).await;
            assert!(matches!(one.ends(other).await, RunEnd::Completed(_)));
        }
        let ended = async {
            loop {
                if let RunState::Ended(end) = one.stands(run).await {
                    return end;
                }
                tokio::time::sleep(Duration::from_millis(200)).await;
            }
        };
        let ended = tokio::time::timeout(Duration::from_secs(20), ended).await;
        let RunEnd::Failed(why) = ended.expect("it is over") else {
            panic!("nobody ended it")
        };
        assert_eq!(why.reason.as_str(), "runner_exited");
        assert_eq!(node.asked.load(Ordering::Relaxed), 2);
    }
}

/// What dials a node, whose Locus is whoever it is just now. It takes the one it
/// was told of and nobody else.
struct Knows {
    dial: Arc<dyn LocusDial>,
    whom: Identities,
    is: Arc<Mutex<Identities>>,
}

impl LocusDial for Knows {
    fn dial(&self) -> BoxFuture<'_, Result<DialedLocus, NoLocus>> {
        self.dial.dial()
    }

    fn reaches<'a>(
        &'a self,
        role: LocusRole,
        at: &'a str,
    ) -> BoxFuture<'a, Result<RoleBytes, NoLocus>> {
        if *self.is.lock().unwrap() == self.whom {
            return self.dial.reaches(role, at);
        }
        Box::pin(async { Err(NoLocus::Another("its key is another's".to_owned())) })
    }

    fn whom(&self) -> Option<&Identities> {
        Some(&self.whom)
    }

    fn comes_to(&self, told: Result<(), &NoLocus>) {
        self.dial.comes_to(told);
    }

    fn vouches(&self, name: &str, statement: &str, signature: &[u8]) -> bool {
        self.dial.vouches(name, statement, signature)
    }
}

/// A node that says who its Locus is as it gives a place.
struct Says {
    node: Arc<Renews>,
    is: Arc<Mutex<Identities>>,
}

impl LocusPlaces for Says {
    fn place<'a>(
        &'a self,
        handle: &'a str,
        room: Room,
        node: Option<&'a str>,
    ) -> BoxFuture<'a, Result<Placed, NoPlace>> {
        Box::pin(async move {
            let Placed { node, endpoint } = self.node.place(handle, room, node).await?;
            let dial = Arc::new(Knows {
                dial: endpoint.dial,
                whom: self.is.lock().unwrap().clone(),
                is: self.is.clone(),
            });
            let endpoint = LocusEndpoint { dial, ..endpoint };
            Ok(Placed { node, endpoint })
        })
    }

    fn release<'a>(
        &'a self,
        handle: &'a str,
        node: &'a str,
        memory_bytes: u64,
        last: bool,
    ) -> BoxFuture<'a, bool> {
        self.node.release(handle, node, memory_bytes, last)
    }
}

/// A node whose Locus is another than it was, as one is that was set up anew, is
/// taken for that once whoever placed the home there says so, by the same secret
/// and at the same place.
#[tokio::test]
async fn a_node_whose_locus_is_another_is_asked_for_and_taken_for_that() {
    let who = |key: u8| {
        let key = prima::b64::encode_url(&[key; 32]);
        let text = format!(r#"{{"loci":{{"loc_a":{{"tls_key":"{key}"}}}},"v":1}}"#);
        Identities::read(text.as_bytes()).unwrap()
    };
    let node = Renews::new(false).await;
    let is = Arc::new(Mutex::new(who(1)));
    let says = Arc::new(Says {
        node: node.clone(),
        is: is.clone(),
    });
    let (_one, at) = hosted(None, says).await;
    let builds = opus::ports::BuildClient::new(at);
    let role = node.locus.builds();
    role.replies(Reply::built(made()));
    assert!(builds.run(order(EntryKind::Reagent)).await.is_ok());
    *is.lock().unwrap() = who(2);
    let refused = builds.run(order(EntryKind::Reagent)).await;
    assert_eq!(refused.unwrap_err(), BuildRefusal::Unavailable);
    role.replies(Reply::built(made()));
    assert!(builds.run(order(EntryKind::Reagent)).await.is_ok());
    assert_eq!(node.asked.load(Ordering::Relaxed), 2);
}

/// What a node counts is believed of those whose work it has, and of nobody else.
#[tokio::test(start_paused = true)]
async fn a_node_counts_for_whom_it_has_and_for_nobody_else() {
    let (one, [first, second], _builds) = placed().await;
    let other = one.of_the_other();
    for (locus, home) in [(&first, &one), (&second, &other)] {
        has(&home.opus, home.me).await.unwrap();
        locus.is_called_by(&home.opus);
        locus.plays(HTTP, |guest| async move {
            let called = guest.called_with();
            guest.returns(&called).await.ok();
        });
        let run = home.starts(json!({})).await;
        home.ends(run).await;
    }
    let today = one.sanctum.store().now().0 / 86_400_000;
    let work = |of: &Home| Of::one(home(), athanor_of(of.me), today, HolderKind::Run);
    let told = async |of: &Home| {
        let days = json!({ "days": 1 });
        crate::usage::told(&of.sanctum, &of.opus, &person(of.me), days).await
    };
    let read = || tokio::time::sleep(Duration::from_secs(12));
    first.runs().counts(work(&one), 5_000);
    second.runs().counts(work(&other), 7_000);
    read().await;
    let is = |amount| (vec![(today, "run", amount)], Vec::new());
    assert_eq!((told(&one).await, told(&other).await), (is(5), is(7)));
    // The second never had anything of the first person's.
    second.runs().counts(work(&one), 9_000_000);
    read().await;
    assert_eq!((told(&one).await, told(&other).await), (is(5), is(7)));
}
