// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person always allows a tool, as another version of it is chosen, as
//! nobody chose one, as it is switched off or removed, and as what comes by its
//! name is from other hands. Compendium says whose tool a version is, and owes
//! Sanctum word of another that is chosen, each with its own declaration of what
//! the word says.

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use arca::{AthanorRead, Delivery, Lane};
use compendium::ops::{
    EntryActivate, EntryActivateAnswer, EntryActivateArgs, EntryDeactivate, EntryDeactivateArgs,
    EntryHandlers, EntryRemove, EntryRemoveArgs,
};
use compendium::ports::Facts;
use compendium::testkit::{FakeBuilds, fill, keeps};
use compendium::{Compendium, EntryActivated, Provenance, Shipped};
use prima::dest::{Method, Scheme};
use prima::digest::Digest;
use prima::{Actor, AthanorId, CardId, Generation, Operation, Refusal, RunId};
use sanctum::cards::{Chain, Checked, Code, Line, LineKind, Link};
use sanctum::ops::system::Verdict;
use sanctum::ops::{
    SystemAnswers, SystemAnswersAnswer, SystemAnswersArgs, SystemHandlers, SystemSettle,
    SystemSettleArgs,
};
use sanctum::testing::{
    Directory, LiveGate, NoQuota, Outside, Parts, alice, athanor_kept, card_stands, card_state,
    entry_changed, numbered,
};
use sanctum::{Admitted, Caller, Execution, ExecutionFences, RawCall, Sanctum};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};

use crate::seed::{release, signs_in};
use crate::support::entry;

/// Every run goes on.
struct UnderWay;

impl ExecutionFences for UnderWay {
    fn holds(&self, _: &AthanorRead<'_, '_>, execution: Execution) -> Result<bool, Refusal> {
        Ok(matches!(execution, Execution::Run { .. }))
    }
}

/// The reagent `named`, at its version, as a release ships it.
fn shipped(named: &str) -> Shipped {
    let named = entry(named);
    let root = release("activation", named.name(), named.version().unwrap(), "");
    Shipped::read(&root, &named).unwrap()
}

/// The version of the registry at `at` that is let in by the key `key`, or by
/// none.
fn pulled(at: &str, key: Option<&str>) -> Provenance {
    Provenance::Pulled {
        registry: format!("https://{at}"),
        repository: "alice/r/over".to_owned(),
        digest: Digest::of(b"its image"),
        signature: key.map(|_| "a bundle".to_owned()),
        signer: key.map(|key| Digest::of(key.as_bytes())),
    }
}

/// What a tool is told where its person said "always".
const ALWAYS: &str = "always.example";

/// What one version of a tool waits for.
struct Waits {
    open: CardId,
    left: CardId,
}

/// A home whose Gate decides by its own rows and whose every run goes on, and
/// somebody signed in to it.
struct Live {
    sanctum: Arc<Sanctum>,
    compendium: Arc<Compendium>,
    alice: Caller,
}

impl Live {
    async fn new() -> Self {
        let parts = Parts {
            entries: Arc::new(Facts),
            fences: Arc::new(UnderWay),
            directory: Arc::new(Directory::holding(&[&alice()])),
            catalog: compendium::ops::declare(sanctum::ops::declare(prima::Catalog::default())),
            ..Parts::default()
        };
        let sanctum = Arc::new(LiveGate.sanctum(parts.with_domains(&[compendium::DOMAIN])));
        let (builds, quota) = (Arc::new(FakeBuilds::default()), Arc::new(NoQuota));
        let compendium = Compendium::new(
            sanctum.clone(),
            builds,
            Arc::new(Outside::default()),
            quota,
            Vec::new(),
        );
        let alice = signs_in(&sanctum, &alice()).await;
        Self {
            sanctum,
            compendium: Arc::new(compendium),
            alice,
        }
    }

    async fn athanor(&self) -> AthanorId {
        athanor_kept(&self.sanctum, self.alice.person().unwrap()).await
    }

    async fn holds(&self, named: &str) {
        let athanor = self.athanor().await;
        let filled = fill(&self.compendium, athanor, &[shipped(named)]).await;
        assert_eq!(filled.unwrap().len(), 1);
    }

    /// Keeps `named` as one that is from other hands, which nobody chose.
    async fn keeps(&self, named: &str, from: Provenance) {
        let athanor = self.athanor().await;
        let kept = keeps(&self.compendium, athanor, shipped(named), from);
        kept.await.unwrap();
    }

    /// The code of `named`, as a run of it asks by.
    async fn code(&self, named: &str) -> Code {
        let (athanor, named) = (self.athanor().await, entry(named));
        let compendium = self.compendium.clone();
        let read = self.sanctum.store().read(move |tx| {
            let rows = tx.athanor(&arca::testkit::athanor(tx, athanor));
            let entries = compendium.entries();
            let runs = entries.runnable(&rows, &named)?;
            entries.code(&rows, &named, runs.manifest)
        });
        read.await.unwrap()
    }

    async fn admitted<O: Operation<Args: Serialize>>(&self, args: O::Args) -> Admitted<O> {
        let raw = RawCall::of(&args).unwrap();
        let admitted = self.sanctum.gate().admit(&self.alice, raw).await;
        admitted.unwrap_or_else(|why| panic!("{}: {why}", O::NAME))
    }

    /// A run of `code`, which is `named`, asks to reach `host`.
    async fn asks_as(&self, code: Code, named: &str, host: &str) -> Checked {
        self.asks_through([(code, named)], host).await
    }

    /// A run of the last of `links`, which each of the others started the next of,
    /// asks to reach `host`.
    async fn asks_through<const N: usize>(&self, links: [(Code, &str); N], host: &str) -> Checked {
        static RUNS: AtomicU64 = AtomicU64::new(0);
        let run = RunId::mint(1, numbered(RUNS.fetch_add(1, Ordering::Relaxed)));
        let links = links.map(|(code, named)| Link {
            code,
            entry: Some(entry(named)),
        });
        let mut above = Vec::from(links);
        let asks = above.pop().unwrap();
        let line = Line {
            by: Actor::Run {
                id: run,
                principal: self.alice.person().unwrap(),
            },
            fence: Generation::FIRST,
            number: 1,
            chain: Chain::of(above, asks),
            digest: Digest::of(host.as_bytes()),
            kind: LineKind::Http {
                host: host.to_owned(),
                schemes: vec![Scheme::Https],
                methods: vec![Method::Get],
            },
            facts: Vec::new(),
            until: None,
        };
        let cards = self.sanctum.cards();
        let store = self.sanctum.store();
        let checked = store.write(Lane::Normal, move |tx| cards.check(tx, line));
        checked.await.unwrap()
    }

    /// The same of `named` as it is there now.
    async fn asks(&self, named: &str, host: &str) -> Checked {
        self.asks_as(self.code(named).await, named, host).await
    }

    async fn is_allowed(&self, named: &str, host: &str) -> bool {
        match self.asks(named, host).await {
            Checked::Allowed(_) => true,
            Checked::Asked(_) => false,
            Checked::Refused(why) => panic!("{named}: {why}"),
        }
    }

    async fn raises(&self, named: &str, host: &str) -> CardId {
        match self.asks(named, host).await {
            Checked::Asked(card) => card,
            Checked::Allowed(_) => panic!("{named} was allowed {host}"),
            Checked::Refused(why) => panic!("{named}: {why}"),
        }
    }

    /// Its person answers `card` as it stands, or why that is not taken.
    async fn says(&self, card: CardId, verdict: Verdict) -> Result<(), String> {
        let settles = SystemSettleArgs {
            card,
            revision: card_stands(&self.sanctum, card).await.1,
            signed: None,
            verdict,
        };
        let call = self.admitted::<SystemSettle>(settles).await;
        let settled = self.sanctum.cards().settle(call).await;
        settled
            .map(drop)
            .map_err(|why| why.reason.as_str().to_owned())
    }

    /// `named` is told "always" once.
    async fn always(&self, named: &str) {
        let card = self.raises(named, ALWAYS).await;
        self.says(card, Verdict::AllowAlways).await.unwrap();
    }

    /// `named` waits for two answers, one of which was left for its person.
    async fn waits(&self, named: &str) -> Waits {
        let open = self.raises(named, "open.example").await;
        let left = self.raises(named, "left.example").await;
        let (cards, store) = (self.sanctum.cards(), self.sanctum.store());
        let leaves = store.write(Lane::Normal, move |tx| cards.leave(tx, left));
        leaves.await.unwrap();
        Waits { open, left }
    }

    /// Whom its person always allows something, in order.
    async fn allowed(&self) -> Vec<String> {
        let args = SystemAnswersArgs { after: None };
        let call = self.admitted::<SystemAnswers>(args).await;
        let SystemAnswersAnswer::Answers { answers, .. } =
            SystemHandlers::answers(&*self.sanctum, call).await.unwrap();
        let mut callers: Vec<_> = answers.into_iter().map(|it| it.caller).collect();
        callers.sort();
        callers
    }

    async fn stand(&self, waits: &Waits) -> [&'static str; 2] {
        let state = |card| card_state(&self.sanctum, card);
        [state(waits.open).await, state(waits.left).await]
    }

    async fn activates(&self, named: &str) {
        let args = EntryActivateArgs {
            entry: entry(named),
            changes: None,
        };
        let call = self.admitted::<EntryActivate>(args).await;
        let activated = EntryHandlers::activate(&*self.compendium, call).await;
        let activated = activated.unwrap();
        assert!(matches!(activated, EntryActivateAnswer::Activated { .. }));
    }

    async fn switches_off(&self, named: &str) {
        let args = EntryDeactivateArgs {
            entry: entry(named),
        };
        let call = self.admitted::<EntryDeactivate>(args).await;
        let off = EntryHandlers::deactivate(&*self.compendium, call).await;
        drop(off.unwrap());
    }

    async fn removes(&self, named: &str) {
        let args = EntryRemoveArgs {
            entry: entry(named),
        };
        let call = self.admitted::<EntryRemove>(args).await;
        let removed = EntryHandlers::remove(&*self.compendium, call).await;
        drop(removed.unwrap());
    }

    /// A newer release ships `named`, and the athanor follows it.
    async fn follows(&self, named: &str) {
        let athanor = self.athanor().await;
        let (compendium, ships) = (self.compendium.clone(), [shipped(named)]);
        let staged = compendium.seed().stage(athanor, &ships).await.unwrap();
        let followed = self.sanctum.store().write(Lane::Normal, move |tx| {
            let grant = arca::testkit::athanor(tx, athanor);
            compendium.seed().follow(tx, &grant, &ships, staged)
        });
        assert_eq!(followed.await.unwrap().len(), 1);
    }

    /// Sanctum hears all that Compendium owes it: so many records.
    async fn hears(&self) -> usize {
        let mut heard = 0;
        loop {
            match entry_changed(&self.sanctum).await.unwrap() {
                Delivery::Passed(_) => heard += 1,
                Delivery::Idle => return heard,
                other => panic!("{other:?}"),
            }
        }
    }
}

const TOOL: &str = "r:local.over";
const ONE: &str = "r:local.over:1.0.0";
const NEXT: &str = "r:local.over:2.0.0";
const BESIDE: &str = "r:local.beside:1.0.0";

const WAITS: [&str; 2] = ["open", "left"];
const WITHDRAWN: [&str; 2] = ["withdrawn", "withdrawn"];

/// A person allows a tool something for good. Another version of it is chosen,
/// by them or by a release: that goes on without asking, what it asks for beyond
/// that asks them, and so does the version before, wherever that is named still.
#[tokio::test]
async fn what_a_tool_is_always_allowed_goes_on_with_every_version_that_is_chosen() {
    for how in ["chosen", "shipped"] {
        let home = Live::new().await;
        for named in [ONE, BESIDE] {
            home.holds(named).await;
            home.always(named).await;
        }
        let (waits, beside) = (home.waits(ONE).await, home.waits(BESIDE).await);
        home.hears().await;

        match how {
            "chosen" => {
                home.holds(NEXT).await;
                home.activates(NEXT).await;
            }
            _ => home.follows(NEXT).await,
        }
        // Whether or not Sanctum has heard of it yet.
        for heard in [0, 1] {
            assert!(home.is_allowed(TOOL, ALWAYS).await, "{how}");
            for named in [ONE, NEXT, BESIDE] {
                assert!(home.is_allowed(named, ALWAYS).await, "{how}: {named}");
                assert!(
                    !home.is_allowed(named, "new.example").await,
                    "{how}: {named}"
                );
            }
            assert_eq!(home.hears().await, 1 - heard, "{how}");
        }
        // What the one before waited for is asked by nobody any more.
        assert_eq!(home.stand(&waits).await, WITHDRAWN, "{how}");
        assert_eq!(home.stand(&beside).await, WAITS, "{how}");

        // Back to it: nothing is asked again.
        home.activates(ONE).await;
        home.hears().await;
        assert!(home.is_allowed(TOOL, ALWAYS).await, "{how}");
    }
}

/// A tool that is switched off or removed is allowed nothing from that commit
/// on, by any of its versions, and asks for all of it once it is there again.
#[tokio::test]
async fn a_tool_that_is_switched_off_or_removed_asks_for_everything_again() {
    for how in ["switched off", "removed"] {
        let home = Live::new().await;
        for named in [ONE, BESIDE] {
            home.holds(named).await;
            home.always(named).await;
        }
        home.holds(NEXT).await;
        home.activates(NEXT).await;
        home.hears().await;
        let codes = [home.code(ONE).await, home.code(NEXT).await];
        let (waits, beside) = (home.waits(NEXT).await, home.waits(BESIDE).await);
        let before = home.waits(ONE).await;

        match how {
            "switched off" => home.switches_off(TOOL).await,
            _ => home.removes(TOOL).await,
        }
        // Nobody has to hear of it first.
        for waits in [&waits, &before] {
            assert_eq!(home.stand(waits).await, WITHDRAWN, "{how}");
        }
        for code in codes {
            let asked = home.asks_as(code, ONE, ALWAYS).await;
            assert!(matches!(asked, Checked::Asked(_)), "{how}");
        }
        assert_eq!(home.stand(&beside).await, WAITS, "{how}");
        assert!(home.is_allowed(BESIDE, ALWAYS).await, "{how}");

        // The very same versions are there again.
        if how == "removed" {
            home.holds(ONE).await;
            home.holds(NEXT).await;
        }
        for named in [NEXT, ONE] {
            home.activates(named).await;
            assert!(!home.is_allowed(named, ALWAYS).await, "{how}: {named}");
        }
        home.always(TOOL).await;
        home.hears().await;
        assert!(home.is_allowed(TOOL, ALWAYS).await, "{how}");
    }
}

/// A version that is stored and that nobody chose has nothing of what its tool
/// is always allowed, and can be allowed nothing for good itself: it asks each
/// time. Once it is chosen it is the tool, and what it waits for may be allowed
/// as any is.
#[tokio::test]
async fn a_version_that_nobody_chose_asks_each_time() {
    let home = Live::new().await;
    home.holds(ONE).await;
    home.always(ONE).await;
    home.holds(NEXT).await;
    assert_eq!(home.code(NEXT).await.tool, None);

    for _ in 0..2 {
        let card = home.raises(NEXT, ALWAYS).await;
        let refused = home.says(card, Verdict::AllowAlways).await;
        assert_eq!(refused, Err("version_not_chosen".to_owned()));
        home.says(card, Verdict::AllowOnce).await.unwrap();
    }
    let waits = home.waits(NEXT).await;
    assert!(home.is_allowed(TOOL, ALWAYS).await);

    // From that commit on, before anybody has heard of it.
    home.activates(NEXT).await;
    assert!(home.is_allowed(NEXT, ALWAYS).await);
    assert_eq!(home.stand(&waits).await, WAITS);
    home.says(waits.left, Verdict::AllowAlways).await.unwrap();
    home.hears().await;
    // The one before was chosen too, and is the tool wherever it is named.
    for named in [ONE, NEXT] {
        assert!(home.is_allowed(named, ALWAYS).await, "{named}");
        assert!(home.is_allowed(named, "left.example").await, "{named}");
    }
}

/// Whoever goes back to a version turns away from every later one: that asks for
/// everything again, wherever it is named, until it is chosen anew. What waits
/// for it is allowed once alone from then on. An older one goes on.
#[tokio::test]
async fn a_version_that_its_person_went_back_from_is_allowed_nothing_any_more() {
    const LAST: &str = "r:local.over:10.0.0";
    let home = Live::new().await;
    for named in [ONE, NEXT, LAST] {
        home.holds(named).await;
        home.activates(named).await;
        home.hears().await;
    }
    home.always(ONE).await;
    let waits = home.waits(LAST).await;

    home.activates(NEXT).await;
    let refused = home.says(waits.open, Verdict::AllowAlways).await;
    assert_eq!(refused, Err("version_not_chosen".to_owned()));
    home.hears().await;
    for (named, goes_on) in [(TOOL, true), (ONE, true), (NEXT, true), (LAST, false)] {
        assert_eq!(home.is_allowed(named, ALWAYS).await, goes_on, "{named}");
    }
    // What is allowed since is allowed to none of what was turned away from.
    home.activates(ONE).await;
    let since = home.raises(ONE, "since.example").await;
    home.says(since, Verdict::AllowAlways).await.unwrap();
    for named in [NEXT, LAST] {
        assert!(!home.is_allowed(named, "since.example").await, "{named}");
        assert!(!home.is_allowed(named, ALWAYS).await, "{named}");
    }
    home.activates(LAST).await;
    for (named, goes_on) in [(LAST, true), (ONE, true), (NEXT, false)] {
        assert_eq!(
            home.is_allowed(named, "since.example").await,
            goes_on,
            "{named}"
        );
    }
}

/// What is built or forked in its person's athanor is their own, where their
/// Aqua makes versions of it too. What ships and what comes from a registry is
/// not, whatever its name.
#[tokio::test]
async fn a_version_is_its_athanors_own_only_where_it_was_made_there() {
    let forked = Provenance::Forked {
        from: entry(ONE),
        manifest: Digest::of(b"what it was forked from"),
        others: Default::default(),
    };
    let built = Provenance::Built {
        build: RunId::mint(1, numbered(1)),
        source_revision: 1,
        toolchain: "a toolchain".to_owned(),
        toolchain_digest: None,
        libraries: Vec::new(),
        others: Default::default(),
    };
    let home = Live::new().await;
    for (minor, from, is_own) in [
        (0, Provenance::Seed {}, false),
        (1, pulled("registry.example", None), false),
        (2, built, true),
        (3, forked, true),
    ] {
        let named = format!("{TOOL}:1.{minor}.0");
        home.keeps(&named, from).await;
        assert_eq!(home.code(&named).await.is_own, is_own, "{named}");
        home.activates(&named).await;
        assert_eq!(home.code(TOOL).await.is_own, is_own, "{named}");
    }
}

/// Where versions from two makers were chosen by one name, the list of what is
/// always allowed says whose each is, and says it of no other entry.
#[tokio::test]
async fn two_tools_of_one_name_are_told_apart_by_whose_they_are() {
    let home = Live::new().await;
    home.holds(BESIDE).await;
    home.always(BESIDE).await;
    home.keeps(ONE, pulled("registry.example", None)).await;
    home.activates(ONE).await;
    home.always(ONE).await;
    assert_eq!(home.allowed().await, ["r:local.beside", TOOL]);
    home.keeps(NEXT, pulled("registry.example", Some("one")))
        .await;
    assert_eq!(home.allowed().await, ["r:local.beside", TOOL]);
    home.activates(NEXT).await;
    home.always(NEXT).await;
    let key = &Digest::of(b"one").hex()[..16];
    assert_eq!(
        home.allowed().await,
        [
            "r:local.beside".to_owned(),
            format!("{TOOL}, from https://registry.example, signature not checked,"),
            format!("{TOOL}, from https://registry.example, signed by the key {key},"),
        ]
    );
}

/// What a person always allows is kept for as long as its tool has a version
/// that is chosen. Whoever goes back past the only one of another maker ends all
/// that this one was allowed: it is listed no more, and however that version is
/// chosen again it asks for everything.
#[tokio::test]
async fn what_the_last_chosen_version_of_a_maker_was_allowed_goes_with_it() {
    let (open, held) = (
        pulled("registry.example", None),
        pulled("registry.example", Some("one")),
    );
    for how in ["gone back from", "switched off", "removed"] {
        let home = Live::new().await;
        for (named, from) in [(ONE, &open), (NEXT, &held)] {
            home.keeps(named, from.clone()).await;
            home.activates(named).await;
            home.always(named).await;
        }
        assert_eq!(home.allowed().await.len(), 2, "{how}");

        home.activates(ONE).await;
        assert_eq!(home.allowed().await, [TOOL], "{how}");
        assert!(home.is_allowed(ONE, ALWAYS).await, "{how}");
        match how {
            "switched off" => home.switches_off(TOOL).await,
            "removed" => {
                home.removes(TOOL).await;
                home.keeps(ONE, open.clone()).await;
                home.keeps(NEXT, held.clone()).await;
            }
            _ => {}
        }
        let is_there = how == "gone back from";
        assert_eq!(home.allowed().await.len(), usize::from(is_there), "{how}");
        home.activates(NEXT).await;
        assert!(!home.is_allowed(NEXT, ALWAYS).await, "{how}");
        // The one before was never turned away from.
        home.activates(ONE).await;
        assert_eq!(home.is_allowed(ONE, ALWAYS).await, is_there, "{how}");
    }
}

/// What comes by the name of a tool from another place, or signed by another key,
/// is another tool: it asks for everything itself. The one before keeps what it
/// is always allowed, and has it once it is chosen again.
#[tokio::test]
async fn a_version_from_other_hands_is_allowed_nothing_that_the_tool_before_was() {
    let here = "registry.example";
    let froms = [
        ("the release", Provenance::Seed {}),
        ("a registry", pulled(here, None)),
        ("the same, held to a key", pulled(here, Some("one"))),
        ("the same, held to another", pulled(here, Some("other"))),
        ("another registry", pulled("other.example", Some("one"))),
    ];
    for (whose, first) in &froms {
        for (others, second) in &froms {
            let home = Live::new().await;
            home.keeps(ONE, first.clone()).await;
            home.activates(ONE).await;
            home.always(TOOL).await;
            home.keeps(NEXT, second.clone()).await;
            home.activates(NEXT).await;
            home.hears().await;
            let goes_on = home.is_allowed(TOOL, ALWAYS).await;
            assert_eq!(goes_on, whose == others, "{whose}, then {others}");
            home.activates(ONE).await;
            home.hears().await;
            assert!(
                home.is_allowed(TOOL, ALWAYS).await,
                "{whose}, then {others}"
            );
            // Whoever made what, all of it goes with the name.
            home.removes(TOOL).await;
            for (named, from) in [(ONE, first), (NEXT, second)] {
                home.keeps(named, from.clone()).await;
                home.activates(named).await;
                assert!(
                    !home.is_allowed(TOOL, ALWAYS).await,
                    "{whose}, then {others}"
                );
            }
        }
    }
}

/// Choosing the version that runs already changes nothing of what it waits for,
/// though its person chose it from then on.
#[tokio::test]
async fn a_version_that_is_chosen_again_waits_on() {
    let home = Live::new().await;
    home.holds(ONE).await;
    home.always(ONE).await;
    let waits = home.waits(ONE).await;
    home.hears().await;
    for _ in 0..2 {
        home.activates(ONE).await;
        assert_eq!(home.hears().await, 0);
        assert_eq!(home.stand(&waits).await, WAITS);
        assert!(home.is_allowed(TOOL, ALWAYS).await);
    }
}

/// `said`, as Sanctum reads it. It reads nothing that says less, or more.
fn read<T: DeserializeOwned>(said: &impl Serialize) -> T {
    let said = serde_json::to_value(said).unwrap();
    let reads = |said: Value| serde_json::from_value::<T>(said);
    let members = said.as_object().unwrap();
    for member in members.keys() {
        let mut less = members.clone();
        less.remove(member);
        assert!(reads(less.into()).is_err(), "it reads without {member}");
    }
    let mut more = members.clone();
    more.insert("more".to_owned(), json!(null));
    assert!(reads(more.into()).is_err(), "it reads with more");
    reads(said).unwrap()
}

#[test]
fn sanctum_reads_all_that_compendium_says_of_an_entry() {
    let [manifest, before] = ["now", "before"].map(|text| Digest::of(text.as_bytes()));
    for replaced in [None, Some(before)] {
        let owed = EntryActivated {
            entry: entry("r:local.kept:2.0.0"),
            manifest,
            replaced,
        };
        let sanctum::EntryActivated {
            entry,
            manifest,
            replaced,
        } = read(&owed);
        let heard = EntryActivated {
            entry,
            manifest,
            replaced,
        };
        assert_eq!(heard, owed);
    }
}
