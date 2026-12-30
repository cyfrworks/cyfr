// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How much a caller has the home write down of what no rate holds back: a
//! call that is refused, a subscription, and one that only takes authority
//! away. Past so many of each the rest is one row that counts them, and a
//! call that takes away is done though nothing of it can be written.

use sanctum::ops::{ChannelRevoke, DecisionHandlers, DecisionList};
use sanctum::testing::{Decision, decisions, tallied};

use super::*;

/// The most rows of each sort a caller has in an hour.
const ROWS: usize = 100;
const MORE: usize = 30;

/// It only takes authority away, and is one call's under its key.
pub(super) struct LetGo;

impl Operation for LetGo {
    const NAME: OpName = OpName::declared("test.let_go");
    const DECL: &'static OpDecl = &{
        let mut decl = declared(Self::NAME, Effect::Write, &[Plane::External], None);
        decl.reduces_authority = Reduces::Yes;
        decl
    };
    type Args = ProbeArgs;
    type Answer = ();

    fn thread(_args: &ProbeArgs) -> Option<ThreadRef> {
        None
    }
}

impl Home {
    async fn revokes(&self, caller: &Caller, channel: StandingId) -> Outcome {
        let first = self.sanctum.clone();
        let gate = self.sanctum.gate();
        gate.answer::<ChannelRevoke>(
            caller,
            raw(json!({ "channel": channel })),
            move |call| Box::pin(async move { ChannelHandlers::revoke(&*first, call).await }),
            sanctum::unrepeatable,
        )
        .await
    }

    /// The newest decision `caller` is told of.
    async fn newest(&self, caller: &Caller) -> Value {
        let first = self.sanctum.clone();
        let gate = self.sanctum.gate();
        let listed = gate.answer::<DecisionList>(
            caller,
            raw(json!({ "limit": 1 })),
            move |call| Box::pin(async move { DecisionHandlers::list(&*first, call).await }),
            sanctum::unrepeatable,
        );
        answer(listed.await)["decisions"]["decisions"][0].take()
    }

    /// Every decision written since the number `since`.
    async fn since(&self, since: u64) -> Vec<Decision> {
        decisions(&self.sanctum, since).await
    }
}

fn nobodys() -> StandingId {
    StandingId::mint(1, [9; 10])
}

fn classes(written: &[Decision]) -> Vec<(bool, Option<Class>, u64)> {
    let of = |it: &Decision| {
        (
            it.admitted,
            it.refusal.as_ref().map(|why| why.class),
            it.more,
        )
    };
    written.iter().map(of).collect()
}

/// Whoever is refused again and again, for whatever and at whichever step,
/// has so many rows of it and one that says how many more there were. What
/// they do besides is written down as ever, and so is what others are
/// refused. An hour later they have as many again.
#[tokio::test]
async fn whoever_is_refused_again_and_again_has_so_many_rows_and_one_that_counts_the_rest() {
    let home = home();
    let me = home.alice().await;
    let other = testing::by_device(testing::neighbour(&home.sanctum, 1).await);
    let gate = home.sanctum.gate();
    let before = home.last().await;
    let from = home.clock.now().0;
    for nth in 0..ROWS + MORE {
        home.clock.advance_ms(10);
        let refused = match nth % 3 {
            0 => home.probe(&me, raw(json!(7))).await,
            1 => home.probe(&me, keyed(&"k".repeat(300), json!({}))).await,
            _ => {
                let unknown = OpName::parse("nobody.knows").unwrap();
                gate.dispatch(&me, unknown, raw(json!({}))).await
            }
        };
        assert!(refused.is_err(), "{nth}");
    }
    let until = home.clock.now().0;
    assert_eq!(home.since(before).await.len(), ROWS);

    answer(home.probe(&me, raw(json!({}))).await);
    assert!(home.probe(&other, raw(json!(7))).await.is_err());
    let malformed = Some(Class::InvalidArgument);
    let last = home.since(before + ROWS as u64).await;
    assert_eq!(classes(&last), [(true, None, 0), (false, malformed, 0)]);

    // The hour is over.
    let before = home.last().await;
    assert_eq!(tallied(&home.sanctum).await, 1);
    let rest = home.since(before).await;
    let first_left_out = (false, malformed, MORE as u64 - 1);
    assert_eq!(classes(&rest), [first_left_out]);
    assert_eq!(
        (rest[0].person, rest[0].idem.as_ref()),
        (person_of(&me), None)
    );
    // Its person is told so.
    let told = home.newest(&me).await;
    assert_eq!(told["more"], json!(MORE - 1));
    assert_eq!(told["admitted"], json!(false));
    let first = from + 10 * (ROWS as u64 + 1);
    assert_eq!(
        (&told["at"], &told["ended_at"]),
        (&json!(first), &json!(until))
    );

    // They have rows again, and nothing is counted twice.
    let before = home.last().await;
    assert!(home.probe(&me, raw(json!(7))).await.is_err());
    assert_eq!(classes(&home.since(before).await), [(false, malformed, 0)]);
    assert_eq!(home.newest(&me).await["more"], Value::Null);
    assert_eq!(tallied(&home.sanctum).await, 0);
}

/// A home with no room writes down nothing of whom it refuses: its file is
/// as it was, and what is left of the disk is there for what takes authority
/// away. Once it has room, one row says how often each was refused.
#[tokio::test]
async fn a_home_with_no_room_only_counts_whom_it_refuses_until_it_has_some() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let kept = || {
        let (folder, _) = home.file.as_ref().unwrap();
        let size = |name| std::fs::metadata(folder.0.join(name)).map_or(0, |it| it.len());
        ["home.db", "home.db-wal"].map(size)
    };
    let last = home.last().await;
    home.has_room(false);
    let before = kept();
    let no_room = at(Class::Unavailable, "storage_depleted", Stage::Room);
    for _ in 0..2 * ROWS {
        assert_eq!(why(home.probe(&me, raw(json!({}))).await), no_room);
    }
    assert_eq!(tallied(&home.sanctum).await, 0);
    assert_eq!(kept(), before);

    home.has_room(true);
    assert_eq!(tallied(&home.sanctum).await, 1);
    let counted = (false, Some(Class::Unavailable), 2 * ROWS as u64 - 1);
    assert_eq!(classes(&home.since(last).await), [counted]);
}

/// What only takes authority away is let in however often it is asked for,
/// and has so many rows all the same: whoever takes away what never was fills
/// nothing by it, with room or without. What they take that is theirs is
/// taken after any number of those.
#[tokio::test]
async fn whoever_takes_away_what_never_was_has_so_many_rows_and_is_let_in_still() {
    let home = home();
    let me = home.alice().await;
    let (chat, _) = home.connects_chat(&me, "WeChat").await;
    let before = home.last().await;
    home.has_room(false);
    for nth in 0..ROWS + MORE {
        let refused = why(home.revokes(&me, nobodys()).await);
        assert_eq!(
            (refused.0, refused.2),
            (Class::NotFound, Stage::Handler),
            "{nth}"
        );
    }
    let written = home.since(before).await;
    assert_eq!(written.len(), ROWS);
    assert!(written.iter().all(|it| it.admitted && it.ended));
    assert_eq!(tallied(&home.sanctum).await, 0);

    answer(home.revokes(&me, chat).await);
    assert_eq!(home.since(before).await.len(), ROWS);
    home.has_room(true);
    assert_eq!(tallied(&home.sanctum).await, 1);
    let rest = home.since(before + ROWS as u64).await;
    // The last of them is the one that took something.
    assert_eq!(classes(&rest), [(true, None, MORE as u64)]);
    assert_eq!(rest[0].named, "channel.revoke");
}

/// A subscription is let in as often as it is asked for, and has so many rows
/// of its own: whoever subscribes again and again is written down for what
/// they are refused as before.
#[tokio::test]
async fn whoever_subscribes_again_and_again_has_so_many_rows_of_it() {
    let home = home();
    let me = home.alice().await;
    let before = home.last().await;
    for _ in 0..ROWS + MORE {
        drop(home.cards(&me).await);
    }
    assert_eq!(home.since(before).await.len(), ROWS);
    assert!(home.probe(&me, raw(json!(7))).await.is_err());
    assert_eq!(home.since(before).await.len(), ROWS + 1);
    assert_eq!(tallied(&home.sanctum).await, 1);
    let rest = home.since(before + ROWS as u64 + 1).await;
    assert_eq!(classes(&rest), [(true, None, MORE as u64 - 1)]);
    assert!(rest[0].stream);
}

/// However many calls wait to be written down, one that only takes authority
/// away waits for none of them and is done. Any other is refused, as nothing
/// can be written of it.
#[tokio::test]
async fn a_flood_of_calls_keeps_nobody_from_taking_authority_away() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let (chat, _) = home.connects_chat(&me, "WeChat").await;
    let before = home.last().await;
    let (release, busy) = home.keeps_the_writer().await;
    // The lane of the record is as full as it gets.
    let store = home.sanctum.store();
    let mut waiting = Vec::new();
    for _ in 0..1_024 {
        let mut asked = Box::pin(store.write(Lane::Audit, |_| Ok::<_, Refusal>(())));
        // It is asked for as it is first polled.
        assert!(ready(asked.as_mut()).is_none());
        waiting.push(asked);
    }
    let full = Refusal::from(arca::StoreError::Unavailable);
    let refused = home.probe(&me, raw(json!({}))).await;
    assert_eq!(refused.map(drop).unwrap_err().refusal(), &full);

    let revokes = home.revokes(&me, chat);
    let releases = async {
        // It waits for the writer alone.
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        release.send(()).unwrap();
    };
    let (revoked, ()) = tokio::join!(revokes, releases);
    answer(revoked);
    busy.await.unwrap();
    for asked in waiting {
        asked.await.unwrap();
    }
    let written = home.since(before).await;
    assert_eq!(classes(&written), [(true, None, 0)]);
    assert_eq!(
        (written[0].named.as_str(), written[0].ended),
        ("channel.revoke", true)
    );
    // The refusal had no room there either, and is counted.
    assert_eq!(tallied(&home.sanctum).await, 1);
    let refused = home.since(before + 1).await;
    assert_eq!(classes(&refused), [(false, Some(Class::Unavailable), 0)]);
}

/// Where the home cannot write down what is asked of it, authority is taken
/// away all the same, and what could not be written is once it can. Any other
/// call is refused.
#[tokio::test]
async fn authority_is_taken_away_though_nothing_can_be_written_of_it() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let (chat, token) = home.connects_chat(&me, "WeChat").await;
    assert!(home.by_token(&token).await.is_ok());
    let before = home.last().await;
    let by_hand = |sql| arca::testkit::by_hand(&home.file.as_ref().unwrap().0.0, sql);
    by_hand(
        "CREATE TRIGGER no_decision BEFORE INSERT ON sanctum_decisions BEGIN
             SELECT RAISE(ABORT, 'none'); END;",
    );
    assert!(home.probe(&me, raw(json!({}))).await.is_err());
    answer(home.revokes(&me, chat).await);
    assert!(home.by_token(&token).await.is_err());
    assert_eq!(home.last().await, before);

    by_hand("DROP TRIGGER no_decision;");
    assert_eq!(tallied(&home.sanctum).await, 2);
    let written = home.since(before).await;
    let named: Vec<_> = written.iter().map(|it| (&*it.named, it.admitted)).collect();
    let expected = [("channel.revoke", true), ("test.probe", false)];
    assert_eq!(named.len(), 2);
    assert!(expected.iter().all(|it| named.contains(it)), "{named:?}");
}

/// A key that another call holds is refused of one that only takes away as of
/// any, though its caller has no rows left.
#[tokio::test]
async fn a_key_is_one_calls_though_its_caller_has_no_rows_left() {
    let home = home();
    let me = home.alice().await;
    answer(home.probe(&me, keyed("k1", json!({}))).await);
    for _ in 0..ROWS {
        assert!(home.revokes(&me, nobodys()).await.is_err());
    }
    let gate = home.sanctum.gate();
    let reused = done::<LetGo>(gate, &me, keyed("k1", json!({}))).await;
    let taken = at(Class::Conflict, "idempotency_key_reused", Stage::Once);
    assert_eq!(why(reused), taken);
    answer(done::<LetGo>(gate, &me, keyed("k2", json!({}))).await);
}
