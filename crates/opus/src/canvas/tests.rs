// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::collections::BTreeSet;
use std::time::Duration;

use arca::{ScopedTx, Value};
use prima::json::write;
use sanctum::RawSubject;
use sanctum::testing::{people, person};
use serde_json::{Value as Json, json};

use super::*;
use crate::ops::{RunsHandlers, ScheduleRunsHandlers, SchedulesHandlers};
use crate::tables::{PAST_OCCURRENCES, SCHEDULE_CAME_DUE};
use crate::triggers::tests::{Home, every_minute, fetching, noting};

const MINUTE: u64 = 60_000;

#[test]
fn only_a_run_whose_function_returned_is_drawn_as_completed() {
    let refused = |class| Refusal::new(class, Reason::new("x"), "Its own words.");
    let ends = [
        (
            RunEnd::Completed(prima::json::Value::Null),
            "completed",
            None,
            false,
        ),
        (
            RunEnd::Failed(refused(Class::Timeout)),
            "failed",
            Some("timed_out"),
            true,
        ),
        (
            RunEnd::Failed(refused(Class::InvalidArgument)),
            "failed",
            Some("bad_input"),
            false,
        ),
        (RunEnd::Stopped, "cancelled", Some("cancelled"), false),
        (RunEnd::Lapsed, "failed", Some("stopped_at_question"), false),
        (RunEnd::Uncertain, "failed", Some("uncertain"), true),
    ];
    for (end, kind, cause, failure) in ends {
        let (drawn, why) = drawn(&end);
        assert_eq!((drawn, why.map(|it| it.cause)), (kind, cause), "{end:?}");
        assert_eq!(is_failure(&end), failure, "{end:?}");
    }
}

/// What a stream sends next, which there is: an item, and whether it is of a
/// picture, or none for whatever else is said.
async fn next(items: &mut Items) -> Option<(bool, Json)> {
    let next = tokio::time::timeout(Duration::from_secs(10), items.next()).await;
    match next.expect("it comes").expect("it goes on").data {
        Projected::Item { refresh, data } => {
            Some((refresh, serde_json::from_str(&write(data.value())).unwrap()))
        }
        Projected::Snapshot { .. } | Projected::Resync {} => None,
    }
}

/// The picture `items` begins with.
async fn picture(items: &mut Items) -> Vec<Json> {
    let mut picture = Vec::new();
    while let Some((refresh, item)) = next(items).await {
        assert!(refresh, "{item}");
        picture.push(item);
    }
    picture
}

/// The item that is sent next, which is a change.
async fn change(items: &mut Items) -> Json {
    let (refresh, item) = next(items).await.expect("an item");
    assert!(!refresh, "{item}");
    item
}

fn names(item: &Json) -> BTreeSet<&str> {
    item.as_object()
        .unwrap()
        .keys()
        .map(String::as_str)
        .collect()
}

/// The three streams, as their person reads them.
struct Streams {
    runs: Items,
    schedules: Items,
    occurrences: Items,
}

impl Streams {
    async fn of(home: &Home) -> Self {
        let caller = person(people().seated[0]);
        let gate = home.sanctum.gate();
        let nothing = || RawSubject(serde_json::value::to_raw_value(&json!({})).unwrap().into());
        let runs = gate.open::<RunsChanges>(&caller, nothing()).await;
        let schedules = gate.open::<SchedulesChanges>(&caller, nothing()).await;
        let occurrences = gate.open::<ScheduleRunsChanges>(&caller, nothing()).await;
        let opus = &home.opus;
        Self {
            runs: RunsHandlers::changes(opus, runs.unwrap(), None)
                .await
                .unwrap(),
            schedules: SchedulesHandlers::changes(opus, schedules.unwrap(), None)
                .await
                .unwrap(),
            occurrences: ScheduleRunsHandlers::changes(opus, occurrences.unwrap(), None)
                .await
                .unwrap(),
        }
    }
}

const RUN: [&str; 14] = [
    "kind",
    "execution_id",
    "parent_execution_id",
    "reference",
    "function",
    "duration_ms",
    "started_at",
    "ended_at",
    "error",
    "origin",
    "retryable",
    "answered",
    "revision",
    "at",
];
const SCHEDULE: [&str; 12] = [
    "kind",
    "schedule_id",
    "name",
    "reference",
    "cron_expression",
    "status",
    "next_run_at",
    "last_run_at",
    "run_count",
    "error_count",
    "revision",
    "at",
];
const OCCURRENCE: [&str; 8] = [
    "kind",
    "schedule_id",
    "occurrence_id",
    "execution_id",
    "scheduled_for",
    "reason",
    "revision",
    "at",
];

#[tokio::test]
async fn a_schedule_and_what_comes_of_it_are_told_as_they_change() {
    let home = Home::open().await;
    let set = json!({ "title": "Fetch", "when": every_minute(), "starts": fetching() });
    let (id, due) = home.sets(set).await.unwrap();
    let mut streams = Streams::of(&home).await;
    assert!(picture(&mut streams.runs).await.is_empty());
    assert!(picture(&mut streams.occurrences).await.is_empty());
    let [stands] = &picture(&mut streams.schedules).await[..] else {
        panic!("one schedule")
    };
    assert_eq!(names(stands), BTreeSet::from(SCHEDULE));
    let of = |item: &Json, names: &[&str]| -> Json {
        names.iter().map(|name| item[*name].clone()).collect()
    };
    let shown = [
        "kind",
        "name",
        "reference",
        "cron_expression",
        "status",
        "run_count",
    ];
    let expected = json!(["changed", "Fetch", "r:local.http", "* * * * *", "active", 0]);
    assert_eq!(of(stands, &shown), expected);
    assert_eq!(stands["next_run_at"], utc(due.unwrap()));
    assert_eq!(stands["last_run_at"], Json::Null);

    home.clock.advance_ms(MINUTE);
    let [run] = home.claims().await[..] else {
        panic!("one run")
    };
    let fired = change(&mut streams.occurrences).await;
    assert_eq!(names(&fired), BTreeSet::from(OCCURRENCE));
    let shown = [
        "kind",
        "schedule_id",
        "occurrence_id",
        "execution_id",
        "reason",
    ];
    let occurrence = format!("{id}/{}", due.unwrap());
    let expected = json!(["fired", id, occurrence, run, null]);
    assert_eq!(of(&fired, &shown), expected);
    assert_eq!(fired["scheduled_for"], utc(due.unwrap()));
    let now = change(&mut streams.schedules).await;
    assert_eq!(
        of(&now, &["run_count", "error_count", "status"]),
        json!([1, 0, "active"])
    );
    assert!(now["revision"].as_u64() > stands["revision"].as_u64());
    let started = change(&mut streams.runs).await;
    assert_eq!(names(&started), BTreeSet::from(RUN));
    let shown = [
        "kind",
        "execution_id",
        "origin",
        "error",
        "ended_at",
        "retryable",
        "answered",
    ];
    let expected = json!(["started", run, "schedule", null, null, false, null]);
    assert_eq!(of(&started, &shown), expected);

    // It fails: that is counted, and why is said without its words.
    home.clock.advance_ms(1_500);
    let words = "Its own words, of a page";
    home.ends(
        run,
        RunEnd::Failed(Refusal::new(Class::Timeout, Reason::new("x"), words)),
    )
    .await;
    let why = json!({ "class": "timeout", "cause": "timed_out" });
    let failed = change(&mut streams.runs).await;
    let shown = ["kind", "error", "duration_ms"];
    assert_eq!(of(&failed, &shown), json!(["failed", why, 1_500]));
    assert!(failed["revision"].as_u64() > started["revision"].as_u64());
    let came = change(&mut streams.occurrences).await;
    let shown = ["kind", "occurrence_id", "reason"];
    assert_eq!(of(&came, &shown), json!(["failed", occurrence, why]));
    assert!(came["revision"].as_u64() > fired["revision"].as_u64());
    let counted = change(&mut streams.schedules).await;
    assert_eq!(of(&counted, &["run_count", "error_count"]), json!([1, 1]));
    for item in [&failed, &came, &counted] {
        assert!(!item.to_string().contains("words"), "{item}");
    }
    home.deletes(id).await;
    let removed = change(&mut streams.schedules).await;
    assert_eq!(
        names(&removed),
        BTreeSet::from(["kind", "schedule_id", "revision", "at"])
    );
    assert_eq!(
        of(&removed, &["kind", "schedule_id"]),
        json!(["removed", id])
    );
    assert!(removed["revision"].as_u64() > counted["revision"].as_u64());
}

#[tokio::test]
async fn a_schedule_that_starts_nothing_says_why_and_one_of_a_note_has_no_run() {
    let home = Home::open().await;
    let gone = json!({ "reagent": { "entry": "r:local.gone", "function": "a#b", "input": {} } });
    let gone = home
        .places(sanctum::authority::StandingKind::Schedule, gone)
        .await;
    let note = home
        .places(sanctum::authority::StandingKind::Schedule, noting())
        .await;
    assert!(home.claims().await.is_empty());
    let mut streams = Streams::of(&home).await;
    let mut came: Vec<_> = picture(&mut streams.occurrences).await;
    came.sort_by_key(|it| it["kind"].to_string());
    let [failed, fired] = &came[..] else {
        panic!("{came:?}")
    };
    assert_eq!(
        (&failed["schedule_id"], &fired["schedule_id"]),
        (&json!(gone), &json!(note))
    );
    let why = json!({ "class": "not_found", "cause": "not_found" });
    assert_eq!((&failed["reason"], &fired["reason"]), (&why, &Json::Null));
    let came = home.among(move |rows| {
        let of = |id| {
            let is = crate::schedules::find(rows, id)?.unwrap();
            Ok::<_, arca::StoreError>(is.ran(rows)?.unwrap().0.came_to)
        };
        Ok((of(gone)?, of(note)?))
    });
    use crate::ops::schedule::CameTo;
    assert_eq!(came.await, (CameTo::Unstarted, CameTo::Done));
    assert_eq!(
        (&failed["execution_id"], &fired["execution_id"]),
        (&Json::Null, &Json::Null)
    );
    for item in picture(&mut streams.schedules).await {
        let is_gone = item["schedule_id"] == json!(gone);
        let expected = if is_gone {
            ("paused", 1)
        } else {
            ("active", 0)
        };
        assert_eq!(
            (&item["status"], &item["error_count"]),
            (&json!(expected.0), &json!(expected.1))
        );
        assert_eq!(item["run_count"], 1);
    }
}

/// A time at which nothing could be started is an error, whatever kept it
/// from it: the row that says so and the count beside it are one.
#[tokio::test]
async fn a_time_that_was_refused_is_counted_as_it_is_drawn() {
    let home = Home::open().await;
    // No run is given so much, which is said as input that cannot be used.
    let much = json!({ "text": "x".repeat(crate::runs::MAX_INPUT_BYTES) });
    let starts = json!({ "reagent": {
        "entry": "r:local.http", "function": "api#fetch", "input": much,
    } });
    let kind = sanctum::authority::StandingKind::Schedule;
    home.places(kind, starts).await;
    assert!(home.claims().await.is_empty());
    let mut streams = Streams::of(&home).await;
    let [drawn] = &picture(&mut streams.occurrences).await[..] else {
        panic!("one time")
    };
    assert_eq!(
        (&drawn["kind"], &drawn["reason"]["class"]),
        (&json!("failed"), &json!("invalid_argument"))
    );
    let schedule = &picture(&mut streams.schedules).await[0];
    let counts = (&schedule["run_count"], &schedule["error_count"]);
    assert_eq!(counts, (&json!(1), &json!(1)));
}

/// So many of the times schedules came due are kept and no more, and the
/// last of them are drawn.
#[tokio::test]
async fn only_the_last_times_are_kept() {
    let home = Home::open().await;
    let kind = sanctum::authority::StandingKind::Schedule;
    let kept = crate::schedules::OCCURRENCES_KEPT;
    // Whoever reads them is still signed in after so many minutes.
    home.clock.set_back_ms((kept + 1) * MINUTE);
    home.places(kind, noting()).await;
    for _ in 0..=kept {
        home.claims().await;
        home.clock.advance_ms(MINUTE);
    }
    let count = home.among(|rows| {
        struct Due(u64);
        impl Record for Due {
            fn read(row: &Row<'_>) -> Result<Self, StoreError> {
                number(row, "due_at")?.ok_or(CORRUPT).map(Self)
            }
        }
        let all: Vec<Due> = ScopedRead::many(rows, OCCURRENCES, [("most", stored(1_000))])?;
        Ok(all.into_iter().map(|Due(at)| at).collect::<Vec<_>>())
    });
    let due = count.await;
    assert_eq!(due.len() as u64, kept);
    let mut streams = Streams::of(&home).await;
    let drawn = picture(&mut streams.occurrences).await;
    assert_eq!(drawn.len() as u64, RECENT);
    assert_eq!(drawn.last().unwrap()["scheduled_for"], utc(due[0]));
    assert_eq!(
        picture(&mut streams.schedules).await[0]["run_count"],
        kept + 1
    );

    // The last of a schedule stays, however many others came after it.
    let left = home.among(|rows| {
        struct One(String, u64);
        impl Record for One {
            fn read(row: &Row<'_>) -> Result<Self, StoreError> {
                let at = number(row, "fired_at")?.ok_or(CORRUPT)?;
                Ok(Self(row.text("standing_id")?.to_owned(), at))
            }
        }
        let all = |most| ScopedRead::many::<_, One>(rows, OCCURRENCES, [("most", stored(most))]);
        let One(id, at) = all(1_000)?.pop().unwrap();
        let last = [
            ("last_at", stored(at)),
            ("last_run", Value::Null),
            ("failed", stored(0)),
            ("now", stored(at)),
            ("standing_id", Value::Text(&id)),
        ];
        ScopedTx::run(rows, SCHEDULE_CAME_DUE, last)?;
        ScopedTx::run(rows, PAST_OCCURRENCES, [("most", stored(3))])?;
        Ok((all(1_000)?.len(), all(1_000)?.pop().unwrap().1 == at))
    });
    assert_eq!(left.await, (4, true));
}
