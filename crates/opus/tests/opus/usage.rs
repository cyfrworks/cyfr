// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a home reads of its Locus's counters over the wire, and what each of
//! its people is told of them.

use std::sync::Arc;

use compendium::Compendium;
use compendium::ports::Facts;
use compendium::testkit::FakeBuilds;
use opus::Opus;
use opus::ops::usage::{TheirsKind, UsedKind};
use opus::ops::{UsageHandlers, UsageRead, UsageReadAnswer};
use opus::testkit::Scripted;
use opus::testkit::locus::homes::Homes;
use opus::testkit::locus::pool::{Of, Pool, has, uses};
use prima::locus::pool::HolderKind;
use prima::{Catalog, GateRejection, HomeId, PersonId};
use sanctum::testing::{
    AllowGate, NoQuota, Outside, Parts, athanor_of, bob, channel, chat_of, lets_in, people, person,
};
use sanctum::{Caller, RawCall, Sanctum};
use serde_json::json;
use serde_json::value::to_raw_value;

use crate::support;

/// A home that has the athanor of each of `with`.
struct Home {
    sanctum: Arc<Sanctum>,
    opus: Arc<Opus>,
    this: HomeId,
    today: u64,
}

/// What somebody is told: theirs, by day, kind and amount, and everyone
/// else's.
pub(crate) type Told = (Vec<(u64, &'static str, u64)>, Vec<(u64, u64)>);

impl Home {
    async fn open(with: &[PersonId]) -> Self {
        let parts = Parts {
            catalog: opus::ops::declare(Catalog::default()),
            entries: Arc::new(Facts),
            ..Parts::default()
        };
        let today = parts.clock.now().0 / (24 * 60 * 60 * 1_000);
        let parts = parts.with_domains(&[compendium::DOMAIN, opus::DOMAIN]);
        let sanctum = Arc::new(AllowGate::default().sanctum(parts));
        let (builds, quota) = (Arc::new(FakeBuilds::default()), Arc::new(NoQuota));
        let compendium = Compendium::new(
            sanctum.clone(),
            builds,
            Arc::new(Outside::default()),
            quota,
            Vec::new(),
        );
        let opus = Scripted::default().opus(sanctum.clone(), Arc::new(compendium));
        for with in with {
            has(&opus, *with).await.unwrap();
        }
        Self {
            this: sanctum.store().home(),
            opus: Arc::new(opus),
            sanctum,
            today,
        }
    }

    fn work(&self, of: PersonId, kind: HolderKind) -> Of {
        Of::one(self.this, athanor_of(of), self.today, kind)
    }

    async fn told(&self, who: &Caller, args: serde_json::Value) -> Told {
        told(&self.sanctum, &self.opus, who, args).await
    }

    /// What `who` is told of today.
    async fn today(&self, who: PersonId) -> (Vec<(&'static str, u64)>, Vec<u64>) {
        let (yours, others) = self.told(&person(who), json!({ "days": 1 })).await;
        let yours = yours.into_iter().map(|(_, kind, amount)| (kind, amount));
        let others = others.into_iter().map(|(_, amount)| amount);
        (yours.collect(), others.collect())
    }
}

/// `usage.read` by `who`, through the Gate.
async fn asks(
    sanctum: &Sanctum,
    opus: &Arc<Opus>,
    who: &Caller,
    args: serde_json::Value,
) -> Result<UsageReadAnswer, GateRejection> {
    let call = RawCall::new(to_raw_value(&args).unwrap().into());
    let first = opus.clone();
    let answered = sanctum.gate().answer::<UsageRead>(
        who,
        call,
        |call| Box::pin(async move { UsageHandlers::read(&*first, call).await }),
        |_| unreachable!("a read has no key"),
    );
    let answered = answered.await?;
    Ok(serde_json::from_str(answered.get()).unwrap())
}

/// The same by one who may.
async fn reads(
    sanctum: &Sanctum,
    opus: &Arc<Opus>,
    who: &Caller,
    args: serde_json::Value,
) -> UsageReadAnswer {
    asks(sanctum, opus, who, args).await.unwrap()
}

/// What `who`, who is no administrator, is told.
pub(crate) async fn told(
    sanctum: &Sanctum,
    opus: &Arc<Opus>,
    who: &Caller,
    args: serde_json::Value,
) -> Told {
    let UsageReadAnswer::Usage {
        yours,
        others,
        people,
    } = reads(sanctum, opus, who, args).await;
    assert!(people.is_none());
    let yours = yours.into_iter().map(|it| {
        let kind = match it.kind {
            UsedKind::Run => "run",
            UsedKind::Build => "build",
            UsedKind::Program => "program",
            UsedKind::Terminal => "terminal",
            UsedKind::Computer => "computer",
        };
        assert_eq!(it.program, None);
        (it.day, kind, it.amount)
    });
    let others = others.into_iter().map(|it| (it.day, it.amount));
    (yours.collect(), others.collect())
}

/// Each role answers its own report under its own key, and what they counted
/// of a person is told together.
#[tokio::test]
async fn each_role_is_read_and_a_person_is_told_of_their_own_by_kind() {
    let [me, ..] = people().seated;
    let home = Home::open(&[me]).await;
    let roles = [
        Pool::runtime(Homes::default()),
        Pool::builds(Homes::default()),
        Pool::backends(Homes::default()),
    ];
    let [runtime, builds, backends] = &roles;
    runtime.counts(home.work(me, HolderKind::Run), 40_999);
    builds.counts(home.work(me, HolderKind::Build), 900_000);
    let program = |server| home.work(me, HolderKind::Program).of(server);
    backends.counts(program("mcp_1"), 5_000);
    backends.counts(program("mcp_2"), 6_000);
    let shell = home.work(me, HolderKind::Terminal).of("mcp_1");
    backends.counts(shell, 2_000);
    backends.counts(home.work(me, HolderKind::Computer), 1_000);
    for role in &roles {
        role.read_by(&home.opus).await;
    }
    let mine = [
        ("build", 900),
        ("run", 40),
        ("program", 11),
        ("terminal", 2),
        ("computer", 1),
    ];
    assert_eq!(home.today(me).await, (mine.to_vec(), vec![]));
    // What changed is asked for after what was read, and is not added to it.
    runtime.counts(home.work(me, HolderKind::Run), 50_000);
    for role in &roles {
        role.read_by(&home.opus).await;
    }
    assert_eq!(home.today(me).await.0[1], ("run", 50));
    assert_eq!(runtime.asked(), [0, 1]);
    assert_eq!(backends.asked(), [0, 4]);
}

/// Two people never learn of each other's use, on a day one of them has none
/// of included, and nobody of three or more learns whose it is.
#[tokio::test]
async fn a_person_is_told_of_the_others_together_or_not_at_all() {
    let [me, one, other] = people().seated;
    let home = Home::open(&[me, one, other]).await;
    let runtime = Pool::runtime(Homes::default());
    let on = |of, day| Of {
        day,
        ..home.work(of, HolderKind::Run)
    };
    let (today, before) = (home.today, home.today - 1);
    runtime.counts(on(me, today), 1_000);
    runtime.counts(on(one, today), 20_000);
    runtime.read_by(&home.opus).await;
    // There are two of them so far.
    let run = |amount| vec![("run", amount)];
    assert_eq!(home.today(me).await, (run(1), vec![]));
    assert_eq!(home.today(one).await, (run(20), vec![]));
    // Who used nothing is told no more: there are two others.
    assert_eq!(home.today(other).await, (vec![], vec![21]));

    runtime.counts(on(other, today), 300_000);
    runtime.counts(on(other, before), 4_000);
    runtime.read_by(&home.opus).await;
    assert_eq!(home.today(me).await, (run(1), vec![320]));
    assert_eq!(home.today(other).await, (run(300), vec![21]));
    let (yours, others) = home.told(&person(me), json!({})).await;
    assert_eq!(yours, [(today, "run", 1)]);
    // The day before was one person's alone, and is not said to be there.
    assert_eq!(others, [(today, 320)]);
    let theirs = home.told(&person(other), json!({ "until": before })).await;
    assert_eq!(theirs, (vec![(before, "run", 4)], vec![]));
}

/// What a report says of nobody, and of an athanor this home does not have, is
/// read past, and is in no total. What is another home's is in no report of
/// this one's.
#[tokio::test]
async fn what_is_not_of_this_home_is_not_kept() {
    let [me, stranger, _] = people().seated;
    let home = Home::open(&[me]).await;
    let runtime = Pool::runtime(Homes::default());
    let mine = home.work(me, HolderKind::Run);
    let elsewhere = HomeId::mint([8; 10]);
    assert_ne!(elsewhere, home.this);
    let there = Of::one(elsewhere, athanor_of(me), home.today, HolderKind::Run);
    let nobodys = Of {
        athanor: None,
        ..mine.clone()
    };
    runtime.counts(there.clone(), 7_000);
    runtime.counts(nobodys, 7_000);
    runtime.counts(home.work(stranger, HolderKind::Run), 7_000);
    runtime.counts(mine.clone(), 1_000);
    let warm = home.work(me, HolderKind::Warm);
    runtime.counts(warm, 7_000);
    runtime.read_by(&home.opus).await;
    assert_eq!(home.today(me).await, (vec![("run", 1)], vec![]));
    let [_, _, onlooker] = people().seated;
    assert_eq!(home.today(onlooker).await, (vec![], vec![]));
    // Nothing of its own follows, though another home's does.
    runtime.counts(there, 8_000);
    runtime.read_by(&home.opus).await;
    runtime.read_by(&home.opus).await;
    assert_eq!(runtime.asked(), [0, 5, 5]);
}

/// A Locus that tells a home of another's is believed in nothing: no counter of
/// the page is kept, its own among them, and it is asked for again from the same
/// place, until it is this home's alone.
#[tokio::test]
async fn a_report_that_says_anything_of_another_home_is_none() {
    let [me, ..] = people().seated;
    let home = Home::open(&[me]).await;
    let of = |it: &Home, home, kind| Of::one(home, athanor_of(me), it.today, kind);
    let stray = |athanor: String| Of {
        athanor: Some(athanor),
        ..of(&home, home.this, HolderKind::Build)
    };
    for role in [Pool::runtime, Pool::builds, Pool::backends] {
        let (home, role) = (Home::open(&[me]).await, role(Homes::default()));
        role.counts(of(&home, home.this, HolderKind::Run), 1_000);
        role.read_by(&home.opus).await;
        role.counts(of(&home, home.this, HolderKind::Run), 2_000);
        role.counts(of(&home, HomeId::mint([8; 10]), HolderKind::Run), 7_000);
        role.leaks(true);
        role.read_by(&home.opus).await;
        role.read_by(&home.opus).await;
        assert_eq!(home.today(me).await, (vec![("run", 1)], vec![]));
        role.leaks(false);
        role.read_by(&home.opus).await;
        assert_eq!(home.today(me).await, (vec![("run", 2)], vec![]));
        assert_eq!(role.asked(), [0, 1, 1, 1]);
    }
    // Nor is one that names nobody whom a home could have.
    for athanor in [athanor_of(me).to_string(), format!("{}/thr_1", home.this)] {
        let builds = Pool::builds(Homes::default());
        builds.leaks(true);
        builds.counts(of(&home, home.this, HolderKind::Build), 9_000);
        builds.counts(stray(athanor), 7_000);
        builds.read_by(&home.opus).await;
        assert_eq!(home.today(me).await, (vec![], vec![]));
    }
}

/// What counts starts again between two pages of one turn. The first page
/// stays, the one asked for by the old start's number is not taken for all
/// the new one has, and that is read from its first.
#[tokio::test]
async fn a_new_start_between_two_pages_loses_nothing() {
    let [me, ..] = people().seated;
    let home = Home::open(&[me]).await;
    let backends = Pool::backends(Homes::default());
    let program = |n: u32| home.work(me, HolderKind::Program).of(&format!("mcp_{n}"));
    (0..300).for_each(|n| backends.counts(program(n), 1_000));
    // It answers a page of 256, and forgets them all.
    backends.restarts_after(1);
    let one = backends.read_by(&home.opus);
    one.await;
    assert_eq!(backends.asked(), [0, 256, 0]);
    assert_eq!(home.today(me).await.0, [("program", 256)]);
    // More than the old start was read to, so that its number means something
    // else now: all of it is counted beside what was.
    (0..600).for_each(|n| backends.counts(program(n), 2_000));
    backends.read_by(&home.opus).await;
    assert_eq!(backends.asked()[3..], [0, 256, 512]);
    assert_eq!(home.today(me).await.0, [("program", 256 + 1_200)]);
    backends.restarts();
    backends.counts(program(1), 3_000);
    backends.read_by(&home.opus).await;
    assert_eq!(backends.asked()[6..], [600, 0]);
    assert_eq!(home.today(me).await.0, [("program", 256 + 1_200 + 3)]);
}

/// A role that does not answer leaves what was read as it is, and is read on
/// from there once it does.
#[tokio::test]
async fn a_role_that_says_nothing_is_read_on_when_it_does() {
    let [me, ..] = people().seated;
    let home = Home::open(&[me]).await;
    let builds = Pool::builds(Homes::default());
    builds.counts(home.work(me, HolderKind::Build), 1_000);
    builds.read_by(&home.opus).await;
    builds.counts(home.work(me, HolderKind::Build), 2_000);
    builds.silent(true);
    builds.read_by(&home.opus).await;
    assert_eq!(home.today(me).await.0, [("build", 1)]);
    builds.silent(false);
    builds.read_by(&home.opus).await;
    assert_eq!(home.today(me).await.0, [("build", 2)]);
    assert_eq!(builds.asked(), [0, 1, 1]);
}

/// Counters at the most a wire's numbers go to add up to that and no
/// further, in one's own and in a total.
#[tokio::test]
async fn an_amount_past_the_wire_s_numbers_is_the_most_they_say() {
    const MOST: u64 = (1 << 53) - 1;
    let [me, one, other] = people().seated;
    let home = Home::open(&[me, one, other]).await;
    let backends = Pool::backends(Homes::default());
    backends.counts(home.work(me, HolderKind::Computer), MOST);
    for n in 0..1_001 {
        let whose = [me, one][n % 2];
        let program = home.work(whose, HolderKind::Program);
        backends.counts(program.of(&format!("mcp_{n}")), MOST);
    }
    backends.read_by(&home.opus).await;
    let (yours, _) = home.today(me).await;
    let each = MOST / 1_000;
    assert_eq!(yours, [("program", 501 * each), ("computer", each)]);
    // 1,002 of them come to more than the wire's numbers go to.
    assert!(1_002 * each > MOST);
    assert_eq!(home.today(other).await.1, [MOST]);
}

/// In a home as one opens: the athanor its first person was made is counted
/// once Opus heard of it, and not before.
#[tokio::test]
async fn whoever_signs_in_is_counted_from_then_on() {
    let hosts = opus::testkit::Hosts::default();
    let nowhere = support::Runtime::nowhere();
    let opened = support::Home::open_live(&nowhere, hosts, Default::default());
    let (home, me) = opened.await;
    let this = home.sanctum.store().home();
    let today = home.clock.now().0 / (24 * 60 * 60 * 1_000);
    let runtime = Pool::runtime(Homes::default());
    let work = || Of::one(this, home.athanor, today, HolderKind::Run);
    runtime.counts(work(), 1_000);
    runtime.read_by(&home.opus).await;
    let told = async || {
        let UsageReadAnswer::Usage { yours, .. } =
            reads(&home.sanctum, &home.opus, &me, json!({})).await;
        let yours = yours.into_iter().map(|it| (it.day, it.kind, it.amount));
        yours.collect::<Vec<_>>()
    };
    assert!(told().await.is_empty());
    home.opus.start();
    let (stop, hears) = home.tasks.take("opus.usage").unwrap();
    // It hears of all there is as it is first looked at, and waits for more.
    let once = tokio::time::timeout(std::time::Duration::ZERO, hears);
    assert!(once.await.is_err());
    drop(stop);
    runtime.counts(work(), 2_000);
    runtime.read_by(&home.opus).await;
    assert!(told().await == [(today, UsedKind::Run, 2)]);
}

/// Whoever administers the home, at their own browser, is told of everyone
/// else by who they are, day and kind, and of no program's name. Nobody else
/// is, and neither is what acts for the administrator.
#[tokio::test]
async fn an_administrator_is_told_of_each_person_and_nobody_else_is() {
    let hosts = opus::testkit::Hosts::default();
    let nowhere = support::Runtime::nowhere();
    let opened = support::Home::open_live(&nowhere, hosts, Default::default());
    let (home, admin) = opened.await;
    let sanctum = &home.sanctum;
    lets_in(sanctum, &bob()).await;
    let (theirs, them, their_athanor) = support::signs_in(sanctum, &bob()).await;
    let today = home.clock.now().0 / (24 * 60 * 60 * 1_000);
    for (of, day, kind, subject, amount) in [
        ((home.athanor, home.me), today, HolderKind::Run, "", 100),
        ((their_athanor, them), today, HolderKind::Run, "", 1),
        (
            (their_athanor, them),
            today,
            HolderKind::Program,
            "mcp_1",
            4,
        ),
        (
            (their_athanor, them),
            today,
            HolderKind::Program,
            "mcp_2",
            5,
        ),
        (
            (their_athanor, them),
            today - 1,
            HolderKind::Computer,
            "",
            6,
        ),
        (
            (their_athanor, them),
            today - 9,
            HolderKind::Computer,
            "",
            7,
        ),
    ] {
        let used = uses(sanctum.store(), of, day, (kind, subject), amount);
        used.await.unwrap();
    }
    let people = async |who: &Caller| {
        let UsageReadAnswer::Usage { people, .. } =
            reads(sanctum, &home.opus, who, json!({})).await;
        people.map(|people| {
            let each = people.into_iter();
            let each = each.map(|it| (it.person, it.day, it.kind, it.amount));
            each.collect::<Vec<_>>()
        })
    };
    let expected = [
        (them, today, TheirsKind::Program, 9),
        (them, today, TheirsKind::Run, 1),
        (them, today - 1, TheirsKind::Computer, 6),
    ];
    assert!(people(&admin).await.is_some_and(|told| told == expected));
    assert!(people(&theirs).await.is_none());
    // Nor is the administrator's own chat, which is told of nobody's.
    let chat = channel(chat_of(sanctum, home.me).await, home.me);
    let refused = asks(sanctum, &home.opus, &chat, json!({})).await;
    let refused = refused.unwrap_err();
    assert_eq!(refused.refusal().reason.as_str(), "caller_not_allowed");
}
