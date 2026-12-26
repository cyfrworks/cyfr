// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Who may have something start by itself, and how much of it.

use prima::op::Effect;
use prima::{EntryId, Ingress, Secret, Stage};
use sanctum::authority::StandingKind;
use sanctum::testing::{Made, people, stands};

use super::*;

/// The key of `home`'s person that was made with `effects`, as whoever has
/// its token calls.
async fn by_key(home: &Home, number: u64, effects: &[Effect]) -> Caller {
    let made = Made {
        number,
        kind: StandingKind::Key,
        effects: effects.to_vec(),
        suspended: None,
        revoked: false,
    };
    let bot = EntryId::mint(1, [9; 10]);
    let key = stands(&home.sanctum, home.me, bot, made).await;
    let token = Secret::new(key.to_string());
    let standings = home.sanctum.standings();
    standings.key(&token, Ingress::Loopback).await.unwrap()
}

/// What a schedule and a feed start is started for whoever set them: a key
/// that may start nothing sets neither, whatever it would start.
#[tokio::test]
async fn a_key_that_may_run_nothing_has_nothing_start_by_itself() {
    let hosts = Hosts::default();
    let (home, _) = Home::open_live(NOWHERE, NOWHERE, hosts, listed(&[])).await;
    let may = [Effect::Read, Effect::Write];
    let writes = by_key(&home, 1, &may).await;
    let runs = by_key(&home, 2, &[Effect::Execute]).await;
    let daily = || cron("0 8 * * *", 0);
    let above = |refused: GateRejection| {
        let met = (
            refused.class(),
            refused.refusal().reason.as_str(),
            refused.stage(),
        );
        assert_eq!(met, (Class::Forbidden, "above_ceiling", Stage::May));
    };
    above(
        sets_by(&home, &writes, None, fetches(daily()))
            .await
            .unwrap_err(),
    );
    above(
        sets_by(&home, &writes, None, note(daily()))
            .await
            .unwrap_err(),
    );
    above(feeds_by(&home, &writes, counts("many")).await.unwrap_err());
    assert_eq!(home.opus.schedules().next_due().await, Ok(None));

    sets_by(&home, &runs, None, fetches(daily())).await.unwrap();
    sets_by(&home, &runs, None, note(daily())).await.unwrap();
    feeds_by(&home, &runs, counts("many")).await.unwrap();
    assert!(home.opus.schedules().next_due().await.unwrap().is_some());
}

/// A person has so much start by itself and no more, whatever starts it.
/// What is paused is kept a place, and changing one takes none.
#[tokio::test]
async fn a_person_has_so_much_start_by_itself_and_no_more() {
    const MOST: usize = 128;
    let home = home(NOWHERE, FakeCustody::default()).await;
    let daily = || note(cron("0 8 * * *", 0));
    let (first, _) = sets(&home, Some("k1"), daily()).await.unwrap();
    let mut paused = daily();
    paused["paused"] = json!(true);
    sets(&home, None, paused).await.unwrap();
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
    feeds(&home, otherwise).await.unwrap();
    // One that was made is answered as it was, and nobody else is full.
    assert_eq!(sets(&home, Some("k1"), daily()).await.unwrap().0, first);
    let other = person(people().seated[1]);
    sets_by(&home, &other, None, daily()).await.unwrap();

    ends_schedule(&home, first).await.unwrap();
    feeds(&home, counts("more")).await.unwrap();
    full(sets(&home, None, daily()).await.unwrap_err());
}
