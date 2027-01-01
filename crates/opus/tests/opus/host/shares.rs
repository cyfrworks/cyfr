// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A run whose request goes out with a credential, its person's own or one that
//! somebody else shares with them, at a home whose Gate decides by its own
//! rows.

use arca::Lane;
use prima::teller::{CredentialKind, Envelope};
use prima::{EntryId, PersonId, ShareId, SharedThreadId};
use sanctum::ops::{
    ShareAudienceArgs, ShareCreateArgs, ShareHandlers, ShareList, VaultHandlers, VaultRevoke,
    VaultUpdate,
};
use sanctum::testing::{self, by_device};
use sanctum::{Caller, RawCall, VaultEntry};

use super::*;
use crate::support::settles;

/// Where a key for the model reagent's requests goes, below `path`.
fn below(path: &str) -> serde_json::Value {
    json!({
        "hosts": ["api.openai.com"], "scheme": "https", "port": 443,
        "methods": ["GET"], "paths": [path],
    })
}

/// A key for the model reagent's requests, by the name `name`.
fn key(number: u8, name: &str) -> VaultEntry {
    let destination = below("/v1");
    VaultEntry {
        entry: EntryId::mint(1, [number; 10]),
        revision: 1,
        name: name.to_owned(),
        destination: serde_json::from_value(destination).unwrap(),
        placement: Some(Placement::declared("authorization: Bearer {}")),
        disclosable: false,
        live: true,
        entered: 1,
        expires_at: None,
    }
}

/// Has `owner` keep `key` and share it with `audience`.
async fn lends(
    home: &Home,
    owner: PersonId,
    key: VaultEntry,
    audience: serde_json::Value,
) -> ShareId {
    let args = json!({ "subject": key.entry, "audience": audience });
    let args: ShareCreateArgs = serde_json::from_value(args).unwrap();
    testing::store(&home.sanctum, owner, CredentialKind::ApiKey, key).await;
    testing::lend(&home.sanctum, owner, args).await
}

/// Has the owner of `share` share it with `audience` from here on.
async fn lends_to(home: &Home, share: ShareId, audience: serde_json::Value) {
    let args = json!({ "share": share, "audience": audience });
    let args: ShareAudienceArgs = serde_json::from_value(args).unwrap();
    testing::lends_to(&home.sanctum, args).await;
}

/// How often what `owner` shares was used today, each share's in turn.
async fn used(home: &Home, owner: PersonId) -> Vec<serde_json::Value> {
    let first = home.sanctum.clone();
    let args = serde_json::value::to_raw_value(&json!({})).unwrap();
    let caller = by_device(owner);
    let listed = home.sanctum.gate().answer::<ShareList>(
        &caller,
        RawCall::new(args.into()),
        move |call| Box::pin(async move { ShareHandlers::list(&*first, call).await }),
        sanctum::unrepeatable,
    );
    let listed = listed.await.unwrap();
    let listed: serde_json::Value = serde_json::from_str(listed.get()).unwrap();
    let yours = listed["shares"]["yours"].as_array().unwrap().iter();
    yours.map(|share| share["used_today"].clone()).collect()
}

/// A run of the caller's that asked to send a request with a key, and was
/// allowed to once. The request is `models(1, …)`, made again.
async fn allowed(home: &Home, browser: &Caller, worker: &mut Worker) -> (prima::RunId, Runner) {
    let function = "model:chat/chat@1.0.0#models";
    let run = home.start_as(browser, None, OPENAI, function, json!({}));
    let run = run.await.unwrap();
    let started = worker.started.recv().await.unwrap();
    let mut runner = Runner::of(&home.opus, &started, "run_one");
    assert_eq!(runner.attach(&started).await, Reply::Ok(value("{}")));
    let asks = models(1, CALL_ONE, "");
    let asked = runner.call(Callback::AttachedFetch, &asks).await;
    assert_eq!(asked.refused().0, "asked");
    let RunState::Parked(card) = home.run(run).await.unwrap().state else {
        panic!("it waits at a card")
    };
    settles(&home.sanctum, browser, card, "allow_once").await;
    home.settle(card, true).await;
    (run, runner)
}

/// What a run is told of a request that was allowed and did not go out: it
/// failed.
fn unsent((kind, message): (&str, &str)) -> Reply {
    let (kind, message) = (kind.to_owned(), message.to_owned());
    Reply::Frames(vec![Frame::Error { kind, message }])
}

/// What a person does to their own key while a request that it was allowed for
/// waits, and what the run is told of that. One that they ended, or narrowed,
/// goes out with nothing.
#[tokio::test]
async fn a_request_goes_out_with_its_persons_key_as_it_was_allowed_or_not_at_all() {
    const GONE: &str = "No credential you can use fits this request.";
    const CHANGED: &str = "This credential changed. Look at it again.";
    for (does, told) in [
        ("ends it", Some(("setup_required", GONE))),
        ("narrows it", Some(("request_failed", CHANGED))),
        ("nothing", None),
    ] {
        let head = Answer::Head {
            status: 200,
            headers: Vec::new(),
        };
        let mut custody = FakeCustody::default();
        if does == "narrows it" {
            let envelope = Envelope("sealed again".to_owned());
            custody = custody.answers(Ok(Answer::Sealed { envelope }));
        }
        let custody = custody.answers(Ok(head));
        let teller = custody.unkept();
        // The lookup waits until the test lets it go.
        let hosts = Hosts::default()
            .at("api.openai.com", public())
            .holding("api.openai.com");
        let mut worker = Worker::serve();
        let opened = Home::open_with(&worker.runtime, hosts, listed(&[]), custody, teller);
        let (home, browser) = opened.await;
        let mine = key(1, "Mine");
        let entry = mine.entry;
        testing::store(&home.sanctum, home.me, CredentialKind::ApiKey, mine).await;
        let (_, mut runner) = allowed(&home, &browser, &mut worker).await;

        let changes = async {
            while home.hosts.looked_up().is_empty() {
                tokio::task::yield_now().await;
            }
            let (sanctum, gate) = (home.sanctum.clone(), home.sanctum.gate());
            let raw = |args: serde_json::Value| {
                RawCall::new(serde_json::value::to_raw_value(&args).unwrap().into())
            };
            let changed = match does {
                "ends it" => {
                    gate.answer::<VaultRevoke>(
                        &browser,
                        raw(json!({ "entry": entry })),
                        move |call| {
                            Box::pin(async move { VaultHandlers::revoke(&*sanctum, call).await })
                        },
                        sanctum::unrepeatable,
                    )
                    .await
                }
                "narrows it" => {
                    gate.answer::<VaultUpdate>(
                        &browser,
                        raw(json!({ "entry": entry, "destination": below("/v1/models") })),
                        move |call| {
                            Box::pin(async move { VaultHandlers::update(&*sanctum, call).await })
                        },
                        sanctum::unrepeatable,
                    )
                    .await
                }
                _ => return home.hosts.release("api.openai.com"),
            };
            changed.unwrap_or_else(|why| panic!("{does}: {why}"));
            home.hosts.release("api.openai.com");
        };
        let sends = models(1, CALL_TWO, "");
        let (answered, ()) = tokio::join!(runner.call(Callback::AttachedFetch, &sends), changes);
        match told {
            Some(told) => assert_eq!(answered, unsent(told), "{does}"),
            None => assert!(matches!(answered, Reply::Frames(_)), "{answered:?}"),
        }
        let asked = home.custody.asked().into_iter();
        let sent = asked.filter(|(job, _)| matches!(job, Job::Send { .. }));
        assert_eq!(sent.count(), usize::from(told.is_none()), "{does}");
    }
}

/// What comes between a request's being allowed and its being sent.
#[derive(Debug, Clone, Copy, PartialEq)]
enum Meanwhile {
    OwnerLeaves,
    /// The account of whoever shares is closed.
    OwnerCloses,
    /// It cannot be read, and all of theirs waits.
    OwnerWaits,
    /// It was read too long ago by now, and the home has not asked since.
    OwnerIsBelievedNoMore,
    /// It is shared with others than before, whoever uses it among them.
    OthersToo,
    /// The same, and it is with whom it was again by the time it is sent.
    OthersForAWhile,
    SomebodyElseLeaves,
}

impl Meanwhile {
    async fn comes(
        self,
        home: &Home,
        [owner, other]: [PersonId; 2],
        (share, thread): (ShareId, SharedThreadId),
    ) {
        let sanctum = home.sanctum.clone();
        match self {
            Self::OwnerLeaves => testing::unseated(&sanctum, owner).await,
            Self::SomebodyElseLeaves => testing::unseated(&sanctum, other).await,
            Self::OwnerWaits => testing::pauses(&sanctum, owner).await,
            Self::OwnerIsBelievedNoMore => home.clock.advance_ms(1),
            Self::OthersToo => lends_to(home, share, json!({ "everyone": {} })).await,
            Self::OthersForAWhile => {
                lends_to(home, share, json!({ "everyone": {} })).await;
                lends_to(home, share, json!({ "thread": thread })).await;
            }
            Self::OwnerCloses => {
                let account = testing::account(&sanctum, owner).await;
                let store = home.sanctum.store();
                let closed = store.write(Lane::Control, move |tx| {
                    testing::closes_account(&sanctum, tx, &account)
                });
                closed.await.unwrap();
            }
        }
    }
}

/// A request that was allowed waits while its host is looked up. It is sent by
/// the very share it was allowed by, as that was then, where its owner sits with
/// whoever uses it still and their account is believed. It is not sent where any
/// of that is not so, though another shares a key that would do as well. Whoever
/// else leaves the thread changes nothing of it. It was used once, as it was
/// allowed.
#[tokio::test]
async fn a_request_goes_out_by_the_share_it_was_allowed_by_or_not_at_all() {
    for meanwhile in [
        Meanwhile::OwnerLeaves,
        Meanwhile::OwnerCloses,
        Meanwhile::OwnerWaits,
        Meanwhile::OwnerIsBelievedNoMore,
        Meanwhile::OthersToo,
        Meanwhile::OthersForAWhile,
        Meanwhile::SomebodyElseLeaves,
    ] {
        let head = Answer::Head {
            status: 200,
            headers: Vec::new(),
        };
        let custody = FakeCustody::default().answers(Ok(head));
        let teller = custody.unkept();
        // The lookup waits until the test lets it go.
        let hosts = Hosts::default()
            .at("api.openai.com", public())
            .holding("api.openai.com");
        let mut worker = Worker::serve();
        let opened = Home::open_with(&worker.runtime, hosts, listed(&[]), custody, teller);
        let (home, browser) = opened.await;
        let [owner, other] = [1, 2].map(|number| PersonId::mint(1, [number; 10]));
        let thread = SharedThreadId::mint(1, [1; 10]);
        for person in [owner, other] {
            testing::resident(&home.sanctum, person).await;
        }
        for person in [owner, other, home.me] {
            testing::seat(&home.sanctum, thread, person).await;
        }
        let with_them = json!({ "thread": thread });
        let share = lends(&home, owner, key(1, "A key"), with_them).await;
        lends(&home, other, key(2, "Beside"), json!({ "person": home.me })).await;

        if meanwhile == Meanwhile::OwnerIsBelievedNoMore {
            let all_but_one = sanctum::Freshness::LASTS_MS.end() - 1;
            testing::read_before(&home.sanctum, owner, all_but_one).await;
        }

        let (run, mut runner) = allowed(&home, &browser, &mut worker).await;
        let leaves = async {
            // Allowed, and its host being looked up.
            while home.hosts.looked_up().is_empty() {
                tokio::task::yield_now().await;
            }
            assert_eq!(used(&home, owner).await, [json!(1)]);
            let of = (share, thread);
            meanwhile.comes(&home, [owner, other], of).await;
            home.hosts.release("api.openai.com");
        };
        let sends = models(1, CALL_TWO, "");
        let (answered, ()) = tokio::join!(runner.call(Callback::AttachedFetch, &sends), leaves);
        if meanwhile == Meanwhile::SomebodyElseLeaves {
            assert!(matches!(answered, Reply::Frames(_)), "{answered:?}");
            assert_eq!(home.custody.asked().len(), 1);
            assert_eq!(used(&home, owner).await, [json!(1)]);
        } else {
            let told = (
                "setup_required",
                "No credential you can use fits this request.",
            );
            assert_eq!(answered, unsent(told), "{meanwhile:?}");
            // The teller was asked nothing: the key went nowhere.
            assert!(home.custody.asked().is_empty(), "{meanwhile:?}");
        }
        assert_eq!(used(&home, other).await, [json!(0)]);
        assert_eq!(home.run(run).await.unwrap().state, RunState::Running);
    }
}
