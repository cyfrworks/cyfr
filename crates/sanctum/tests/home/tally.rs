// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the home writes down of what no rate holds back. What takes authority
//! away has a decision of its own each time it does, made with what it takes,
//! and is held up by nothing. What is refused, what finds nothing to take and
//! what is subscribed to has so many rows an hour, and the rest is one row for
//! each name and class.

use std::sync::mpsc;
use std::time::Duration;

use prima::Reason;
use prima::confirm::Reference;
use prima::op::{CallerClass, Effect, Reduces, TurnCard};
use prima::task::Exit;
use sanctum::asking::Leave;
use sanctum::ops::{
    AthanorErase, ChannelRevoke, DecisionHandlers, DecisionList, DoorDemote, DoorHandlers,
    PairingHandlers, PairingRemove, SystemCard,
};
use sanctum::testing::{Decision, decisions, tallied};

use super::restore::closed;
use super::*;

/// The most rows a caller has in an hour, and the most of subscriptions.
const ROWS: usize = 100;
const MORE: usize = 30;

macro_rules! ask {
    ($home:expr, $caller:expr, $op:ty, $handlers:ident::$first:ident, $args:expr) => {{
        let first = $home.sanctum.clone();
        let gate = $home.sanctum.gate();
        gate.answer::<$op>(
            $caller,
            $args,
            move |call| Box::pin(async move { $handlers::$first(&*first, call).await }),
            sanctum::unrepeatable,
        )
        .await
    }};
}

impl Home {
    async fn revokes(&self, caller: &Caller, channel: StandingId) -> Outcome {
        let args = raw(json!({ "channel": channel }));
        ask!(self, caller, ChannelRevoke, ChannelHandlers::revoke, args)
    }

    async fn demotes(&self, caller: &Caller, account: &str) -> Outcome {
        let args = raw(json!({ "account": account }));
        ask!(self, caller, DoorDemote, DoorHandlers::demote, args)
    }

    /// Removes a device under `key`, as the `card` that was signed for it allows.
    async fn turns_away(
        &self,
        caller: &Caller,
        (key, card): (&str, Option<CardId>),
        device: &str,
    ) -> Outcome {
        let (first, again) = (self.sanctum.clone(), self.sanctum.clone());
        let gate = self.sanctum.gate();
        let args = RawCall {
            confirmation: card,
            ..keyed(key, json!({ "device": device }))
        };
        let first = move |call| -> BoxFuture<'static, _> {
            Box::pin(async move { PairingHandlers::remove(&*first, call).await })
        };
        let again = move |call| -> BoxFuture<'static, _> {
            Box::pin(async move { PairingHandlers::remove_repeat(&*again, call).await })
        };
        gate.answer::<PairingRemove>(caller, args, first, again)
            .await
    }

    /// What `caller` is told was decided, the newest first: of `operation`, if
    /// it is named.
    async fn told(&self, caller: &Caller, operation: Option<&str>) -> Vec<Value> {
        let args = match operation {
            Some(operation) => json!({ "limit": 200, "operation": operation }),
            None => json!({ "limit": 200 }),
        };
        let listed = ask!(
            self,
            caller,
            DecisionList,
            DecisionHandlers::list,
            raw(args)
        );
        let listed = answer(listed)["decisions"]["decisions"].take();
        serde_json::from_value(listed).unwrap()
    }

    /// Every decision written since the number `since`.
    async fn since(&self, since: u64) -> Vec<Decision> {
        decisions(&self.sanctum, since).await
    }

    /// Keeps the writer at one thing until something is sent, or what sends is
    /// dropped. The task ends once that is done.
    async fn has_the_writer(&self) -> (mpsc::Sender<()>, tokio::task::JoinHandle<()>) {
        let (at_work, begun) = tokio::sync::oneshot::channel();
        let (release, released) = mpsc::channel::<()>();
        let store = self.sanctum.store().clone();
        let busy = tokio::spawn(async move {
            let held = store.write(Lane::Control, move |_| {
                let _ = at_work.send(());
                let _ = released.recv();
                Ok::<_, Refusal>(())
            });
            held.await.unwrap();
        });
        begun.await.unwrap();
        (release, busy)
    }

    /// Whether the home, which is in a file, can write a decision down.
    pub(super) fn writes_decisions(&self, it_can: bool) {
        let sql = if it_can {
            "DROP TRIGGER no_decision;"
        } else {
            "CREATE TRIGGER no_decision BEFORE INSERT ON sanctum_decisions BEGIN
                 SELECT RAISE(ABORT, 'none'); END;"
        };
        let (folder, _) = self.file.as_ref().expect("the home is in a file");
        arca::testkit::by_hand(&folder.0, sql);
    }

    /// Fills the disk up while the writer is at something. Whoever looks at it
    /// goes on once the writer is done with that, and is the thread this
    /// answers.
    async fn fills_up(&self) -> std::thread::JoinHandle<()> {
        self.clock.leave_free(0);
        let store = self.sanctum.store().clone();
        let looks = std::thread::spawn(move || {
            arca::testkit::look_at_disk(&store);
        });
        let store = self.sanctum.store();
        let is_full = async {
            while store.reserve() == arca::ReserveState::Ok {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        };
        let is_full = tokio::time::timeout(Duration::from_secs(60), is_full);
        is_full.await.expect("the disk is found full");
        looks
    }

    /// Has `caller` be refused and go while that waits to be written down.
    async fn is_refused_and_goes(&self, caller: &Caller) {
        let mut call = Box::pin(self.probe(caller, raw(json!(7))));
        let comes_to_wait = async {
            while self.waits_in("audit") == 0 {
                assert!(ready(call.as_mut()).is_none());
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        };
        let waits = tokio::time::timeout(Duration::from_secs(60), comes_to_wait);
        waits.await.expect("it comes to wait");
    }

    fn waits_in(&self, lane: &str) -> usize {
        let waits = self.sanctum.store().waits();
        let lane = waits.iter().find(|(name, _)| *name == lane);
        lane.expect("the lane is there").1.jobs
    }

    /// What `call` comes to while decisions flood the home: the writer is
    /// always at one, as many more wait as may, and no other is taken. It goes
    /// on to the next only once something waits that comes before them, and
    /// `call` goes on only once it is at that.
    async fn flooded<T>(&self, call: impl Future<Output = T>) -> T {
        let store = self.sanctum.store();
        let (go, goes) = mpsc::channel::<()>();
        let (goes, begun) = (Arc::new(Mutex::new(goes)), Arc::new(AtomicUsize::new(0)));
        let mut waiting = Vec::new();
        let mut fills = || {
            loop {
                let (goes, begun) = (goes.clone(), begun.clone());
                let mut asked = Box::pin(store.write(Lane::Audit, move |_| {
                    begun.fetch_add(1, Ordering::SeqCst);
                    let _ = goes.lock().unwrap().recv();
                    Ok::<_, Refusal>(())
                }));
                // It is asked for as it is first polled, and one too many is
                // refused then.
                match ready(asked.as_mut()) {
                    None => waiting.push(asked),
                    Some(refused) => break refused.unwrap_err(),
                }
            }
        };
        let full = Refusal::from(arca::StoreError::Unavailable);
        let mut call = pin!(call);
        let floods = async {
            for at in 1.. {
                fills();
                while begun.load(Ordering::SeqCst) < at {
                    tokio::time::sleep(Duration::from_millis(1)).await;
                }
                assert_eq!(fills(), full);
                while self.waits_in("control") == 0 {
                    let step = tokio::time::sleep(Duration::from_millis(1));
                    tokio::select! {
                        came = &mut call => return came,
                        () = step => {}
                    }
                }
                go.send(()).unwrap();
            }
            unreachable!("it goes on for as long as `call` does")
        };
        let came = tokio::time::timeout(Duration::from_secs(60), floods).await;
        drop(go);
        let came = came.expect("it waits for what is never done");
        for asked in waiting {
            asked.await.unwrap();
        }
        came
    }

    /// What the home's file takes up.
    fn size(&self) -> [u64; 2] {
        let (folder, _) = self.file.as_ref().expect("the home is in a file");
        let size = |name| std::fs::metadata(folder.0.join(name)).map_or(0, |it| it.len());
        ["home.db", "home.db-wal"].map(size)
    }
}

fn nobodys() -> StandingId {
    StandingId::mint(1, [9; 10])
}

/// Of each: its name, whether it was let in, what it was refused with and how
/// many more it stands for.
fn said(written: &[Decision]) -> Vec<(&str, bool, Option<Class>, u64)> {
    let of = |it: &Decision| it.refusal.as_ref().map(|why| why.class);
    let said = written.iter();
    said.map(|it| (&*it.named, it.admitted, of(it), it.more))
        .collect()
}

const MALFORMED: Option<Class> = Some(Class::InvalidArgument);

/// Whoever is refused again and again has so many rows of it. Past those what
/// they try is still named, each name with each class once and with how many
/// there were: whoever hides behind a hundred refusals hides nothing. What
/// they subscribe to stands apart, and what others are refused has rows of
/// its own.
#[tokio::test]
async fn what_is_refused_past_so_many_rows_is_named_and_counted() {
    let home = home();
    let me = home.alice().await;
    let other = testing::by_device(testing::neighbour(&home.sanctum, 1).await);
    let gate = home.sanctum.gate();
    let malformed = || home.probe(&me, raw(json!(7)));
    let before = home.last().await;
    for _ in 0..ROWS {
        assert!(malformed().await.is_err());
    }
    assert_eq!(home.since(before).await.len(), ROWS);

    let from = home.clock.now().0;
    let subject = RawSubject(serde_json::value::to_raw_value(&json!(7)).unwrap().into());
    let refused = gate.open::<SystemCards>(&me, subject).await;
    assert!(refused.is_err());
    for nth in 0..MORE {
        home.clock.advance_ms(10);
        assert!(malformed().await.is_err());
        assert!(home.demotes(&me, "nobody").await.is_err());
        let unknown = OpName::parse(&format!("nobody.knows_{nth}")).unwrap();
        let unknown = gate.dispatch(&me, unknown, raw(json!({}))).await;
        assert!(unknown.is_err());
    }
    let until = home.clock.now().0;
    // One that a subscription of theirs is refused with is another's to count.
    let after = home.since(before + ROWS as u64).await;
    assert_eq!(said(&after), [("system.cards", false, MALFORMED, 0)]);
    assert!(after[0].stream);
    answer(home.probe(&me, raw(json!({}))).await);
    assert!(home.probe(&other, raw(json!(7))).await.is_err());

    // The hour is over.
    let before = home.last().await;
    assert_eq!(tallied(&home.sanctum).await, 3);
    let (rest, more) = (home.since(before).await, MORE as u64 - 1);
    let mut named = said(&rest);
    named.sort_by_key(|it| it.0);
    let demoted = home.demotes(&me, "nobody").await.unwrap_err().class();
    assert_eq!(
        named,
        [
            ("door.demote", false, Some(demoted), more),
            ("test.probe", false, MALFORMED, more),
            ("unknown", false, Some(Class::NotFound), more),
        ]
    );
    assert!(
        rest.iter()
            .all(|it| it.idem.is_none() && it.person == person_of(&me))
    );
    // Its person is told so, by the name they look for as well.
    for name in ["door.demote", "test.probe", "unknown"] {
        let told = home.told(&me, Some(name)).await;
        let told = told.iter().find(|it| it["more"] == json!(more));
        let told = told.unwrap_or_else(|| panic!("{name} is not told of"));
        let times = (&told["at"], &told["ended_at"]);
        assert_eq!(times, (&json!(from + 10), &json!(until)), "{name}");
    }
    assert!(
        home.told(&me, None)
            .await
            .iter()
            .any(|it| it["more"] == json!(more))
    );

    // They have rows again, and nothing is counted twice.
    let before = home.last().await;
    assert!(malformed().await.is_err());
    assert_eq!(
        said(&home.since(before).await),
        [("test.probe", false, MALFORMED, 0)]
    );
    assert_eq!(tallied(&home.sanctum).await, 0);
}

/// Past so many rows one stands for all that ended alike. It says why only
/// where all of them were told the same.
#[tokio::test]
async fn a_row_that_stands_for_many_says_why_where_all_were_told_the_same() {
    let home = home();
    let me = home.alice().await;
    let alike = [json!(7), json!(7)];
    let apart = [json!(7), json!({ "said": 7 })];
    for (calls, says_why) in [(alike, true), (apart, false)] {
        for _ in 0..ROWS {
            assert!(home.probe(&me, raw(json!(7))).await.is_err());
        }
        for args in calls {
            assert!(home.probe(&me, raw(args)).await.is_err());
        }
        assert_eq!(tallied(&home.sanctum).await, 1);
        let told = home.told(&me, Some("test.probe")).await;
        let told = (
            &told[0]["more"],
            &told[0]["class"],
            told[0]["why"].is_string(),
        );
        let expected = (&json!(1), &json!("invalid_argument"), says_why);
        assert_eq!(told, expected);
    }
}

/// A member who wears out their rows with nonsense and then tries what is an
/// administrator's is named for that.
#[tokio::test]
async fn a_member_who_tries_what_is_an_administrators_is_named_for_it() {
    let home = sessions::home_of_both();
    let me = home.alice().await;
    let bob = home.bob_comes(&me).await;
    let before = home.last().await;
    for _ in 0..=ROWS {
        assert!(home.probe(&bob, raw(json!(7))).await.is_err());
    }
    for _ in 0..MORE {
        let refused = why(home.demotes(&bob, &alice().identifier).await);
        assert_eq!((refused.0, refused.2), (Class::NotFound, Stage::Where));
    }
    assert_eq!(tallied(&home.sanctum).await, 2);
    let rest = home.since(before + ROWS as u64).await;
    let tried = ("door.demote", false, Some(Class::NotFound), MORE as u64 - 1);
    assert!(said(&rest).contains(&tried), "{:?}", said(&rest));
    assert!(rest.iter().all(|it| it.person == person_of(&bob)));
}

/// A home with no room writes down nothing of whom it refuses: its file is as
/// it was, and what is left of the disk is there for what takes authority
/// away. Once it has room, it says how often each was refused what.
#[tokio::test]
async fn a_home_with_no_room_only_counts_whom_it_refuses_until_it_has_some() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let last = home.last().await;
    home.has_room(false);
    let before = home.size();
    let no_room = at(Class::Unavailable, "storage_depleted", Stage::Room);
    for _ in 0..2 * ROWS {
        assert_eq!(why(home.probe(&me, raw(json!({}))).await), no_room);
        drop(home.cards(&me).await);
    }
    assert_eq!(home.size(), before);

    home.has_room(true);
    assert_eq!(tallied(&home.sanctum).await, 2);
    let mut counted = home.since(last).await;
    counted.sort_by(|one, other| one.named.cmp(&other.named));
    let more = 2 * ROWS as u64 - 1;
    let expected = [
        ("system.cards", true, None, more),
        ("test.probe", false, Some(Class::Unavailable), more),
    ];
    assert_eq!(said(&counted), expected);
}

/// Whether there is room is asked where a decision is written: one that
/// waited while the disk filled up, and the hour's own rows, are not, and
/// each is written once when there is room again.
#[tokio::test]
async fn what_waited_while_the_disk_filled_up_is_written_once_there_is_room() {
    let home = home_in_a_file();
    let me = home.alice().await;
    for _ in 0..ROWS + 1 {
        assert!(home.probe(&me, raw(json!(7))).await.is_err());
    }
    // A caller of their own with rows left, whose refusal waits.
    let other = testing::by_device(testing::neighbour(&home.sanctum, 1).await);
    let last = home.last().await;
    // The writer is at something that a full disk keeps nobody from.
    let (release, busy) = home.has_the_writer().await;
    let mut refused = Box::pin(home.probe(&other, raw(json!(7))));
    let mut swept = Box::pin(tokio::time::timeout(
        Duration::from_secs(60),
        testing::sweeps_tallies(&home.sanctum),
    ));
    let both_wait = async {
        while home.waits_in("audit") < 2 {
            assert!(ready(refused.as_mut()).is_none());
            assert!(ready(swept.as_mut()).is_none());
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
    };
    let both_wait = tokio::time::timeout(Duration::from_secs(60), both_wait);
    both_wait.await.expect("both come to wait");
    let looks = home.fills_up().await;
    release.send(()).unwrap();
    busy.await.unwrap();
    assert!(refused.await.is_err());
    assert!(swept.await.unwrap().is_err());
    looks.join().unwrap();
    assert_eq!(home.last().await, last);

    home.has_room(true);
    assert_eq!(tallied(&home.sanctum).await, 2);
    let written = home.since(last).await;
    let one = ("test.probe", false, MALFORMED, 0);
    assert_eq!(said(&written), [one, one]);
    let whose: BTreeSet<_> = written.iter().map(|it| it.person).collect();
    assert_eq!(whose, BTreeSet::from([&me, &other].map(person_of)));
    assert_eq!(tallied(&home.sanctum).await, 0);
}

/// What a caller takes away has a decision of its own, whatever they asked for
/// before and whether or not there is room. What finds nothing to take is
/// said as it ended, and is counted past so many: what never was as refused,
/// and what is gone already as let in.
#[tokio::test]
async fn what_is_taken_away_is_always_written_and_what_was_not_there_is_counted() {
    let home = home();
    let me = home.alice().await;
    let chats = [
        home.connects_chat(&me, "WeChat").await.0,
        home.connects_chat(&me, "Signal").await.0,
    ];
    let missing = Some(Class::NotFound);
    for (chat, room) in chats.into_iter().zip([true, false]) {
        testing::unhurried(&home.sanctum);
        home.has_room(room);
        let before = home.last().await;
        for _ in 0..ROWS + MORE {
            let refused = why(home.revokes(&me, nobodys()).await);
            assert_eq!((refused.0, refused.2), (Class::NotFound, Stage::Handler));
        }
        let rows = home.since(before).await;
        let expected = if room { ROWS } else { 0 };
        assert_eq!(
            said(&rows),
            vec![("channel.revoke", false, missing, 0); expected]
        );

        let before = home.last().await;
        answer(home.revokes(&me, chat).await);
        let taken = home.since(before).await;
        assert_eq!(said(&taken), [("channel.revoke", true, None, 0)]);
        assert!(taken[0].ended);
        // It is gone, and is taken no more by being asked for again.
        answer(home.revokes(&me, chat).await);
        assert_eq!(home.since(before).await.len(), 1);

        home.has_room(true);
        assert_eq!(tallied(&home.sanctum).await, 2);
        let mut rest = home.since(before + 1).await;
        rest.sort_by_key(|it| it.admitted);
        let refused = (ROWS + MORE - expected) as u64 - 1;
        let counted = [
            ("channel.revoke", false, missing, refused),
            ("channel.revoke", true, None, 0),
        ];
        assert_eq!(said(&rest), counted, "room: {room}");
    }
}

/// A call that takes away is told the same under its key as often as it is
/// made, and that key is no other call's: when its caller has no rows left,
/// while decisions flood the home, with no room, and once the home was shut
/// and opened again.
#[tokio::test]
async fn a_key_is_kept_with_what_was_taken_under_it() {
    let home = home_in_a_file();
    let (me, token) = home.signs_in(&alice()).await.unwrap();
    for _ in 0..ROWS {
        assert!(home.revokes(&me, nobodys()).await.is_err());
    }
    let another = alice().at_device(9);
    drop(home.lets_device_in(&another).await);
    let another = another.device_kid().to_string();
    let mut taken = Vec::new();
    for (number, (key, how)) in (2..).zip([("k1", "rows"), ("k2", "flood"), ("k3", "room")]) {
        let account = alice().at_device(number);
        drop(home.lets_device_in(&account).await);
        let device = account.device_kid().to_string();
        let card = asked(home.turns_away(&me, (key, None), &device).await);
        answer(home.signs(&me, &alice(), card).await);
        let under = (key, Some(card));
        home.has_room(how != "room");
        let first = home.turns_away(&me, under, &device);
        let first = match how {
            "flood" => home.flooded(first).await,
            _ => first.await,
        };
        let place = first.as_ref().unwrap().place;
        assert!(place.is_some(), "{how}");
        let again = home.turns_away(&me, under, &device).await.unwrap();
        assert!(again.is_repeat && again.place == place, "{how}");
        let first = answer(first);
        assert_eq!(first, json!({ "removed": { "device": device } }), "{how}");
        assert_eq!(answer(home.turns_away(&me, under, &device).await), first);
        // Another under that key is not answered as the first was: it is asked about.
        asked(home.turns_away(&me, under, &another).await);
        home.has_room(true);
        taken.push((under, device, first));
    }

    let home = home_of(Some(closed(home).await));
    let people = home.sanctum.people();
    let me = people.session(&token, ORIGIN, Ingress::Loopback).await;
    let me = Caller::from(me.unwrap());
    for (under, device, first) in taken {
        assert_eq!(answer(home.turns_away(&me, under, &device).await), first);
        asked(home.turns_away(&me, under, &another).await);
    }
}

/// A device is removed, from the asking to the end, by a person who has made
/// every call they may: while decisions flood the home, and while it has no
/// room, so that nothing can be written but what takes authority away. So is
/// a card turned down. An answer that gives waits for both.
#[tokio::test]
async fn nothing_on_the_way_holds_up_what_takes_authority_away() {
    for room in [true, false] {
        let home = home_in_a_file();
        let me = home.alice().await;
        let account = alice().at_device(2);
        drop(home.lets_device_in(&account).await);
        let given = asked(home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 1))).await);
        let turned_down = asked(home.put(&me, raw(a_key("Other", "api_key", BOT, 1))).await);
        let shown = home.card(&me, given).await;
        let signed = alice().passkey_signs(shown.signing.as_deref().unwrap());
        let signs = json!({
            "card": given, "revision": shown.revision, "verdict": "sign", "signed": signed,
        });
        while home.probe(&me, raw(json!({}))).await.is_ok() {}
        home.has_room(room);
        let before = home.last().await;
        let takes = async {
            home.removes_device(&me, &account).await;
            let cancels = json!({ "card": turned_down, "revision": 0, "verdict": "cancel" });
            answer(home.settle(&me, raw(cancels)).await);
            home.settle(&me, raw(signs)).await
        };
        let gives = match room {
            true => home.flooded(takes).await,
            false => takes.await,
        };
        assert_eq!(gives.map(drop).unwrap_err().class(), Class::RateLimited);

        let written = home.since(before).await;
        let taken = [
            ("system.settle", true, None, 0),
            ("pairing.remove", true, None, 0),
            ("system.settle", true, None, 0),
        ];
        assert_eq!(said(&written), taken, "room: {room}");
    }
}

/// Nothing is taken away without its decision: where that cannot be written
/// neither is done, whoever asked is told so, and it is done once it can be.
#[tokio::test]
async fn nothing_is_taken_where_its_decision_cannot_be_written() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let (chat, token) = home.connects_chat(&me, "WeChat").await;
    home.writes_decisions(false);
    assert!(home.revokes(&me, chat).await.is_err());
    assert!(home.by_token(&token).await.is_ok());
    home.writes_decisions(true);
    let before = home.last().await;
    answer(home.revokes(&me, chat).await);
    assert!(home.by_token(&token).await.is_err());
    assert_eq!(
        said(&home.since(before).await),
        [("channel.revoke", true, None, 0)]
    );
}

/// A flood of decisions keeps out what is not let in without one.
#[tokio::test]
async fn an_answer_that_gives_waits_for_its_decision() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let card = asked(home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 1))).await);
    let refused = home.flooded(home.signs(&me, &alice(), card)).await;
    // It never was its owner's, and may be asked again.
    let full = Refusal::from(arca::StoreError::Unavailable).at(Stage::Room);
    assert_eq!(refused.map(drop).unwrap_err().refusal(), &full);
    answer(home.signs(&me, &alice(), card).await);
}

/// An answer that was let in with no room for its decision settles nothing,
/// though there be room by the time it is given: it would have no decision,
/// and nobody who made it again would be told what it was. Its card waits, and
/// it is told to come again.
#[tokio::test]
async fn an_answer_that_was_let_in_with_no_room_settles_nothing_once_there_is() {
    let home = home();
    let me = home.alice().await;
    let card = asked(home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 1))).await);
    let shown = home.card(&me, card).await;
    let signed = alice().passkey_signs(shown.signing.as_deref().unwrap());
    let args = json!({
        "card": card, "revision": shown.revision, "verdict": "sign", "signed": signed,
    });
    home.has_room(false);
    let first = home.sanctum.clone();
    let comes_back = |call: Admitted<SystemSettle>| -> BoxFuture<'static, _> {
        home.has_room(true);
        Box::pin(async move { SystemHandlers::settle(&*first, call).await })
    };
    let gate = home.sanctum.gate();
    let args = || keyed("k", args.clone());
    let refused = gate
        .answer::<SystemSettle>(&me, args(), comes_back, sanctum::unrepeatable)
        .await;
    let no_room = Refusal::from(arca::StoreError::Depleted);
    assert_eq!(refused.map(drop).unwrap_err().refusal(), &no_room);

    let settled = answer(home.settle(&me, args()).await);
    assert_eq!(settled["settled"]["verdict"], json!("sign"));
    assert_eq!(answer(home.settle(&me, args()).await), settled);
}

/// What was only counted is written as the home closes, though there be no
/// room: whoever opens it again is told of it.
#[tokio::test]
async fn a_home_that_closes_with_no_room_says_what_it_counted_in_the_next_opening() {
    let home = home_in_a_file();
    let (me, token) = home.signs_in(&alice()).await.unwrap();
    home.has_room(false);
    for _ in 0..MORE {
        assert!(home.revokes(&me, nobodys()).await.is_err());
    }
    assert_eq!(home.told(&me, Some("channel.revoke")).await.len(), 0);
    assert_eq!(testing::sweeps_last(&home.sanctum).await, Exit::Done);

    let home = home_of(Some(closed(home).await));
    let people = home.sanctum.people();
    let me = people.session(&token, ORIGIN, Ingress::Loopback).await;
    let told = home.told(&me.unwrap().into(), Some("channel.revoke")).await;
    let [told] = &told[..] else {
        panic!("one row says it: {told:?}")
    };
    assert_eq!(told["more"], json!(MORE - 1));
    assert_eq!(told["class"], json!("not_found"));
}

/// A home that closes tries again where it cannot write what it counted, and
/// writes it once. Where it never can it says so, and is not kept from
/// closing.
#[tokio::test]
async fn a_home_that_closes_tries_again_to_say_what_it_counted() {
    let home = home_in_a_file();
    let (me, token) = home.signs_in(&alice()).await.unwrap();
    let counts = async |home: &Home, me: &Caller| {
        for _ in 0..ROWS + MORE {
            assert!(home.revokes(me, nobodys()).await.is_err());
        }
    };
    counts(&home, &me).await;
    let before = home.last().await;
    home.writes_decisions(false);
    let sanctum = home.sanctum.clone();
    let mut closing = Box::pin(testing::sweeps_last(&sanctum));
    let tried = tokio::time::timeout(Duration::from_millis(250), &mut closing).await;
    assert_eq!(tried.ok(), None);
    home.writes_decisions(true);
    assert_eq!(closing.await, Exit::Done);
    let written = home.since(before).await;
    let expected = (
        "channel.revoke",
        false,
        Some(Class::NotFound),
        MORE as u64 - 1,
    );
    assert_eq!(said(&written), [expected]);
    drop(sanctum);

    let home = home_of(Some(closed(home).await));
    let people = home.sanctum.people();
    let me = people.session(&token, ORIGIN, Ingress::Loopback).await;
    counts(&home, &me.unwrap().into()).await;
    home.writes_decisions(false);
    // It waits between two tries only, and nobody waits for that here.
    tokio::time::pause();
    let lost = Exit::Fault(Reason::new("decision_count_lost"));
    assert_eq!(testing::sweeps_last(&home.sanctum).await, lost);
}

/// A home that closes while a refusal waits to be written down waits for that:
/// it is said once in the next opening, by its own row, or as what was counted
/// where the disk filled up meanwhile.
#[tokio::test]
async fn a_home_that_closes_waits_for_what_is_to_be_written_down() {
    for room in [true, false] {
        let home = home_in_a_file();
        let (me, token) = home.signs_in(&alice()).await.unwrap();
        let before = home.last().await;
        let (release, busy) = home.has_the_writer().await;
        home.is_refused_and_goes(&me).await;
        let looks = match room {
            true => None,
            false => Some(home.fills_up().await),
        };
        let sanctum = home.sanctum.clone();
        let mut closing = Box::pin(testing::sweeps_last(&sanctum));
        let waits = tokio::time::timeout(Duration::from_millis(250), &mut closing).await;
        assert_eq!(waits.ok(), None, "room: {room}");
        release.send(()).unwrap();
        busy.await.unwrap();
        assert_eq!(closing.await, Exit::Done, "room: {room}");
        looks
            .map(std::thread::JoinHandle::join)
            .transpose()
            .unwrap();
        let once = [("test.probe", false, MALFORMED, 0)];
        assert_eq!(said(&home.since(before).await), once, "room: {room}");
        drop(sanctum);

        let home = home_of(Some(closed(home).await));
        let people = home.sanctum.people();
        let me = people.session(&token, ORIGIN, Ingress::Loopback).await;
        let told = home.told(&me.unwrap().into(), Some("test.probe")).await;
        assert_eq!(told.len(), 1, "room: {room}");
    }
}

/// So does one that is at writing the hour's own rows as it is told to close: it
/// has no longer for those than for any. Where the writer is not free in time it
/// says that they may be lost.
#[tokio::test]
async fn a_home_that_closes_has_no_longer_for_what_it_was_at() {
    for in_time in [true, false] {
        let home = home_in_a_file();
        let me = home.alice().await;
        for _ in 0..=ROWS {
            assert!(home.probe(&me, raw(json!(7))).await.is_err());
        }
        let before = home.last().await;
        let (release, busy) = home.has_the_writer().await;
        let (closes, token) = Token::new();
        let mut swept = Box::pin(testing::sweeps_until(&home.sanctum, token));
        let comes_to_wait = async {
            while home.waits_in("audit") == 0 {
                assert!(ready(swept.as_mut()).is_none());
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        };
        let waits = tokio::time::timeout(Duration::from_secs(60), comes_to_wait);
        waits.await.expect("the hour's rows come to wait");
        closes.cancel();
        if in_time {
            assert!(ready(swept.as_mut()).is_none());
            release.send(()).unwrap();
            busy.await.unwrap();
            assert_eq!(swept.await, Exit::Done);
            let once = [("test.probe", false, MALFORMED, 0)];
            assert_eq!(said(&home.since(before).await), once);
        } else {
            // Nobody waits for the clock here, and the writer is not free.
            tokio::time::pause();
            let ended = tokio::time::timeout(Duration::from_secs(60), swept).await;
            let lost = Exit::Fault(Reason::new("decision_count_lost"));
            assert_eq!(ended, Ok(lost));
            tokio::time::resume();
            release.send(()).unwrap();
            busy.await.unwrap();
        }
    }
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
    assert_eq!(said(&rest), [("system.cards", true, None, MORE as u64 - 1)]);
    assert!(rest[0].stream);
}

/// Whoever goes before a call that takes nothing is answered is written down
/// too.
#[tokio::test]
async fn a_call_that_is_dropped_before_it_is_answered_is_counted() {
    let home = home();
    let me = home.alice().await;
    let before = home.last().await;
    let gate = home.sanctum.gate();
    let (at_work, begun) = tokio::sync::oneshot::channel();
    let never = |_: Admitted<ChannelRevoke>| -> BoxFuture<'static, _> {
        at_work.send(()).unwrap();
        Box::pin(std::future::pending())
    };
    let args = raw(json!({ "channel": nobodys() }));
    let call = gate.answer::<ChannelRevoke>(&me, args, never, sanctum::unrepeatable);
    tokio::select! {
        _ = call => panic!("nobody answers it"),
        begun = begun => begun.unwrap(),
    }
    assert_eq!(tallied(&home.sanctum).await, 1);
    let written = home.since(before).await;
    assert_eq!(said(&written), [("channel.revoke", true, None, 0)]);
    assert!(!written[0].ended);
}

/// Whoever goes while what they take away waits for the writer has it taken
/// all the same, and it is said once: by its own decision where something was
/// taken, and as a call that nobody was answered where nothing was.
#[tokio::test]
async fn a_removal_whose_caller_goes_while_it_waits_is_said_once() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let (chat, _) = home.connects_chat(&me, "Signal").await;
    let before = home.last().await;
    let (release, busy) = home.has_the_writer().await;
    for (nth, channel) in [chat, nobodys()].into_iter().enumerate() {
        let mut call = Box::pin(home.revokes(&me, channel));
        let comes_to_wait = async {
            while home.waits_in("control") <= nth {
                assert!(ready(call.as_mut()).is_none());
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
        };
        let waits = tokio::time::timeout(Duration::from_secs(60), comes_to_wait);
        waits.await.expect("it comes to wait");
        drop(call);
    }
    release.send(()).unwrap();
    busy.await.unwrap();
    // Whatever waited before this is done.
    let store = home.sanctum.store();
    let after = store.write(Lane::Audit, |_| Ok::<_, Refusal>(()));
    after.await.unwrap();
    let call = ("channel.revoke", true, None, 0);
    let taken = home.since(before).await;
    assert_eq!(said(&taken), [call]);
    assert!(taken[0].ended);
    // It took something, and that is what it came to though nobody was
    // answered. What the other came to nobody says.
    assert_eq!(taken[0].came_to, Some(CameTo::Done));
    assert_eq!(AthanorErase::IF_CHANGED, Some(CameTo::Begun));
    assert_eq!(tallied(&home.sanctum).await, 1);
    let rest = home.since(before + 1).await;
    assert_eq!(said(&rest), [call]);
    assert!(!rest[0].ended);
    assert_eq!(rest[0].came_to, None);
}

/// An answer that comes too late takes the card away and is refused. That is
/// written with it, and nobody reads that it was done, though its caller has
/// gone.
#[tokio::test]
async fn an_answer_that_comes_too_late_is_written_down_as_refused() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let put = a_key("OpenAI", "api_key", KEY, 1);
    let card = asked(home.put(&me, raw(put)).await);
    let before = home.last().await;
    let (release, busy) = home.has_the_writer().await;
    let args = json!({ "card": card, "revision": 0, "verdict": "cancel" });
    let mut call = Box::pin(home.settle(&me, raw(args)));
    let comes_to_wait = async {
        while home.waits_in("control") == 0 {
            assert!(ready(call.as_mut()).is_none());
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
    };
    let waits = tokio::time::timeout(Duration::from_secs(60), comes_to_wait);
    waits.await.expect("it comes to wait");
    home.clock.advance_ms(60 * 60 * 1_000);
    drop(call);
    release.send(()).unwrap();
    busy.await.unwrap();
    let store = home.sanctum.store();
    let after = store.write(Lane::Audit, |_| Ok::<_, Refusal>(()));
    after.await.unwrap();
    assert_eq!(
        testing::card_stands(&home.sanctum, card).await,
        ("expired", 1)
    );
    let written = home.since(before).await;
    let refused = ("system.settle", true, Some(Class::Conflict), 0);
    assert_eq!(said(&written), [refused]);
    assert!(written[0].ended);
    assert_eq!(written[0].came_to, None);
}

/// Something a turn takes away once its person let it.
pub(super) struct Forget;

impl Operation for Forget {
    const NAME: OpName = OpName::declared("test.forget");
    const DECL: &'static OpDecl = &{
        let planes = &[Plane::External, Plane::Turn];
        let mut decl = declared(Self::NAME, Effect::Write, planes, None);
        decl.caller = CallerClass::Person;
        decl.turn_card = Some(TurnCard::Scoped);
        decl.reduces_authority = Reduces::Yes;
        decl
    };
    const IF_CHANGED: Option<CameTo> = Some(CameTo::Done);
    type Args = ProbeArgs;
    type Answer = ();

    fn thread(_args: &ProbeArgs) -> Option<ThreadRef> {
        None
    }
}

/// Something that gives room back.
pub(super) struct Clear;

impl Operation for Clear {
    const NAME: OpName = OpName::declared("test.clear");
    const DECL: &'static OpDecl = &{
        let mut decl = declared(Self::NAME, Effect::Destructive, &[Plane::External], None);
        decl.gives_room = true;
        decl
    };
    type Args = ProbeArgs;
    type Answer = ();

    fn thread(_args: &ProbeArgs) -> Option<ThreadRef> {
        None
    }
}

/// What gives room back is let in on a disk that is nearly full and written down
/// with its key and how it ended. It takes no authority away, and is counted among
/// its caller's calls as any other. Once what is kept for that is all there is,
/// it is refused as well.
#[tokio::test]
async fn what_gives_room_back_is_written_down_on_a_disk_that_is_nearly_full() {
    let home = home();
    let me = home.alice().await;
    let gate = home.sanctum.gate();
    let leaves = |free| {
        home.clock.leave_free(free);
        arca::testkit::look_at_disk(home.sanctum.store());
    };
    leaves(arca::testkit::MARK - 1);
    let (before, counted) = (home.last().await, home.counts().await);
    answer(done::<Clear>(gate, &me, keyed("k", json!({}))).await);
    let written = home.since(before).await;
    assert_eq!(said(&written), [("test.clear", true, None, 0)]);
    assert!(written[0].ended && written[0].idem.is_some());
    assert_eq!(home.counts().await, counted);
    // Another under the same key is not done twice.
    assert!(
        done::<Clear>(gate, &me, keyed("k", json!({})))
            .await
            .is_err()
    );

    let no_room = at(Class::Unavailable, "storage_depleted", Stage::Room);
    assert_eq!(why(done::<Probe>(gate, &me, raw(json!({}))).await), no_room);
    leaves(arca::testkit::MARK / 2);
    assert_eq!(why(done::<Clear>(gate, &me, raw(json!({}))).await), no_room);
    leaves(arca::testkit::MARK - 1);
    let mut asked = 0;
    while done::<Clear>(gate, &me, raw(json!({}))).await.is_ok() {
        asked += 1;
        assert!(asked < 10_000, "nobody counts it");
    }
}

/// What a call asked in a transaction that came to nothing, or in a part of one,
/// was asked of nobody: what it did beside that is what it came to.
#[tokio::test]
async fn an_ask_that_was_not_kept_is_not_what_a_call_came_to() {
    for in_a_part in [false, true] {
        asks_for_nothing(in_a_part).await;
    }
}

async fn asks_for_nothing(in_a_part: bool) {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("OpenAI", "api_key", KEY, 1)).await;
    let aqua = home.step_of(person_of(&me), 1);
    let before = home.last().await;
    let sanctum = home.sanctum.clone();
    let (at_work, begun) = tokio::sync::oneshot::channel();
    let first = move |call: Admitted<Forget>| -> BoxFuture<'static, _> {
        Box::pin(async move {
            let call = Arc::new(call);
            let (cards, asks) = (sanctum.cards(), call.clone());
            let lost = move |tx: &arca::WriteTx<'_>| {
                let what = super::turn_cards::about("r:local.http", "1.0.0");
                assert!(matches!(cards.turn(tx, &asks, what)?, Leave::Asked(_)));
                Err::<(), _>(Refusal::from(arca::StoreError::Internal))
            };
            let (vault, takes) = (sanctum.vault(), call.clone());
            let mut lost = Some(lost);
            if !in_a_part {
                let lost = sanctum.store().write(Lane::Normal, lost.take().unwrap());
                assert!(lost.await.is_err());
            }
            let taken = sanctum.store().write(Lane::Normal, move |tx| {
                let mine = takes.enter(tx)?;
                if let Some(lost) = lost {
                    assert!(tx.apart(|| lost(tx)).is_err());
                }
                vault.revoke(tx, &mine, EntryId::parse(KEY).unwrap())
            });
            taken.await?;
            at_work.send(()).unwrap();
            // Its caller goes before it is answered.
            std::future::pending().await
        })
    };
    let gate = home.sanctum.gate();
    let call = gate.answer::<Forget>(&aqua, raw(json!({})), first, sanctum::unrepeatable);
    tokio::select! {
        _ = call => panic!("nobody answers it"),
        begun = begun => begun.unwrap(),
    }
    let written = home.since(before).await;
    let came_to: Vec<_> = written.iter().map(|it| (&*it.named, it.came_to)).collect();
    let done = [("test.forget", Some(CameTo::Done))];
    assert_eq!(came_to, done, "{in_a_part}");
}

/// Whoever is refused and goes while that waits to be written down is counted
/// where it cannot be.
#[tokio::test]
async fn a_refusal_whose_caller_goes_while_it_waits_is_counted() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let before = home.last().await;
    home.writes_decisions(false);
    let (release, busy) = home.has_the_writer().await;
    home.is_refused_and_goes(&me).await;
    release.send(()).unwrap();
    busy.await.unwrap();
    let store = home.sanctum.store();
    let after = store.write(Lane::Audit, |_| Ok::<_, Refusal>(()));
    after.await.unwrap();
    home.writes_decisions(true);
    assert_eq!(tallied(&home.sanctum).await, 1);
    let written = home.since(before).await;
    assert_eq!(said(&written), [("test.probe", false, MALFORMED, 0)]);
}

/// A read that the catalog leaves unrecorded leaves a row where its owner
/// refuses it, and none where it is answered: whoever tries what is not
/// theirs is written down.
#[tokio::test]
async fn a_read_that_is_not_recorded_is_written_down_where_its_owner_refuses_it() {
    let home = home();
    let me = home.alice().await;
    let before = home.last().await;
    let asks = async |reference: Reference| {
        let args = raw(json!({ "reference": reference.to_string() }));
        ask!(home, &me, SystemCard, SystemHandlers::card, args)
    };
    let refused = why(asks(Reference::of("nobody's")).await);
    assert_eq!((refused.0, refused.2), (Class::NotFound, Stage::Handler));
    let written = home.since(before).await;
    assert_eq!(
        said(&written),
        [("system.card", false, Some(Class::NotFound), 0)]
    );

    // One that is hers is answered, and nothing says so.
    let card = asked(home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 1))).await);
    let before = home.last().await;
    answer(asks(Reference::of(&card.to_string())).await);
    assert_eq!(home.since(before).await.len(), 0);
}
