// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How much of a person's may start by itself.

use sanctum::testing::people;

use super::*;

/// A person has so much start by itself and no more, whatever starts it.
/// What is paused is kept a place, and changing one takes none.
#[tokio::test]
async fn a_person_has_so_much_start_by_itself_and_no_more() {
    const MOST: usize = 128;
    let home = home(&Runtime::nowhere(), FakeCustody::default()).await;
    let daily = || note(cron("0 8 * * *", 0));
    let (first, _) = sets(&home, Some("k1"), daily()).await.unwrap();
    let (paused, _) = sets(&home, None, daily()).await.unwrap();
    pauses(&home, json!({ "schedule": paused }), None)
        .await
        .unwrap();
    feeds(&home, counts("many")).await.unwrap();
    for _ in 3..MOST {
        creates(&home, None, webhooks::noting()).await.unwrap();
    }
    let full = |refused: GateRejection| {
        let met = (refused.class(), refused.refusal().reason.as_str());
        assert_eq!(met, (Class::Conflict, "trigger_limit"));
    };
    full(sets(&home, None, daily()).await.unwrap_err());
    full(feeds(&home, counts("more")).await.unwrap_err());
    full(creates(&home, None, webhooks::noting()).await.unwrap_err());

    let mut changed = daily();
    changed["schedule"] = json!(first);
    changed["title"] = json!("Say it again");
    assert_eq!(sets(&home, None, changed).await.unwrap().0, first);
    let mut otherwise = counts("many");
    otherwise["every_minutes"] = json!(30);
    otherwise["seen"] = inspected(&home, json!({ "name": "many" })).await.unwrap()["seen"].clone();
    otherwise["seen_paused"] = json!(false);
    feeds(&home, otherwise).await.unwrap();
    // One that was made is answered as it was, and nobody else is full.
    assert_eq!(sets(&home, Some("k1"), daily()).await.unwrap().0, first);
    let other = person(people().seated[1]);
    sets_by(&home, &other, None, daily()).await.unwrap();

    ends_schedule(&home, first).await.unwrap();
    feeds(&home, counts("more")).await.unwrap();
    full(sets(&home, None, daily()).await.unwrap_err());
}
