// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What Sanctum's commits say to others: the records its consumers are owed,
//! where one of them may work, and that the chats have changed.

use std::time::Duration;

use arca::testkit::delivered;
use arca::{
    Consumer, ConsumerSpec, Delivered, Domain, Migration, OutboxRecord, Reaction, RecordKind,
    SearchIndex, Statement, Statements, StoreError, Table, TableScope, WriteTx,
};
use prima::{AthanorId, Revision, ScopeId, Seq, SharedThreadId};
use sanctum::testing::{archive, deny, stop};
use sanctum::{
    ATHANOR_FOLLOW, ATHANOR_MADE, AthanorMade, CARD_SETTLED, CHANNELS, CardSettled, Entered,
    Followed, Following, Unfollowed,
};

use super::*;

/// A domain that keeps nothing but its consumer's place.
enum Heard {}

impl Domain for Heard {
    const PREFIX: &'static str = "heard_";
    const AFTER: &'static [&'static str] = &["sanctum_"];
    const MIGRATIONS: &'static [Migration] = &[Migration {
        name: "0001_places",
        sql: "CREATE TABLE heard_cursors (consumer TEXT NOT NULL PRIMARY KEY, \
              seq INTEGER NOT NULL) STRICT; \
              CREATE TABLE heard_parked (consumer TEXT NOT NULL, seq INTEGER NOT NULL, \
              at INTEGER NOT NULL, PRIMARY KEY (consumer, seq)) STRICT",
    }];
    const TABLES: &'static [Table] = &[
        Table {
            name: "heard_cursors",
            scope: TableScope::Home,
        },
        Table {
            name: "heard_parked",
            scope: TableScope::Home,
        },
    ];
    const SEARCH: &'static [SearchIndex] = &[];
}

impl Statements for Heard {
    const ALL: &'static [Statement] = &[];
}

/// What a record said.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Word {
    Made(AthanorMade),
    Settled(CardSettled),
}

/// Writes down where each record let it work, and what it said.
struct Ear {
    sanctum: Arc<Sanctum>,
    heard: Mutex<Vec<(AthanorId, Word)>>,
}

impl Consumer for Ear {
    type Domain = Heard;
    const SPEC: ConsumerSpec = ConsumerSpec {
        name: "heard.all",
        subscribes: &[ATHANOR_MADE, CARD_SETTLED],
        cursors: "heard_cursors",
        parked: "heard_parked",
    };

    fn react<'x>(&self, tx: &WriteTx<'x>, record: &Delivered<'x>) -> Result<Reaction, Refusal> {
        if let Entered::Athanor(grant) = self.sanctum.reactions().enter(tx, record)? {
            let word = if record.is(CARD_SETTLED) {
                Word::Settled(record.read()?)
            } else {
                Word::Made(record.read()?)
            };
            self.heard.lock().unwrap().push((grant.athanor(), word));
        }
        Ok(Reaction::Done)
    }
}

const HEARD: DomainSpec = DomainSpec::of::<Heard>().consuming(&[Ear::SPEC]);

/// One record as the home's file keeps it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Owed {
    pub(super) scope: String,
    pub(super) source: String,
    pub(super) revision: u64,
    pub(super) said: Value,
}

impl Home {
    /// Every record of `kind` the home owes since `earlier` of them, in their
    /// order. The home is in a file.
    pub(super) fn records(&self, kind: RecordKind, earlier: usize) -> Vec<Owed> {
        let (folder, _) = self.file.as_ref().expect("the home is in a file");
        let sql = format!(
            "SELECT scope_id, source_id, source_revision, payload FROM outbox \
             WHERE kind = '{}' ORDER BY seq LIMIT -1 OFFSET {earlier}",
            kind.name()
        );
        let rows = arca::testkit::read_by_hand(&folder.0, &sql).into_iter();
        rows.map(|row| {
            let [scope, source, revision, said] = [0, 1, 2, 3].map(|at| row[at].1.clone());
            Owed {
                scope,
                source,
                revision: revision.parse().unwrap(),
                said: serde_json::from_str(&said).unwrap(),
            }
        })
        .collect()
    }
}

/// A home and an ear in it, with everything said to it so far.
async fn hears(home: &Home, ear: &Arc<Ear>) -> Vec<(AthanorId, Word)> {
    while home.sanctum.store().deliver(ear).await != Ok(Delivery::Idle) {}
    std::mem::take(&mut *ear.heard.lock().unwrap())
}

#[tokio::test]
async fn each_record_says_what_its_consumer_needs_and_opens_its_own_athanor() {
    let home = home_with(None, Directory::holding(&[&alice()]), &[HEARD]);
    let ear = Arc::new(Ear {
        sanctum: home.sanctum.clone(),
        heard: Mutex::default(),
    });
    assert_eq!(hears(&home, &ear).await, []);

    // An athanor is made once, by its person's first sign-in alone.
    let me = home.alice().await;
    let made = hears(&home, &ear).await;
    let person = person_of(&me);
    let [(athanor, Word::Made(AthanorMade { person: whose }))] = made[..] else {
        panic!("{made:?}")
    };
    assert_eq!(whose, person);
    home.alice().await;
    assert_eq!(hears(&home, &ear).await, []);

    // Whether a card's asker may go on is what its person said.
    let run = RunId::mint(1, [1; 10]);
    for (number, verdict, allowed) in [
        (1, "allow_once", true),
        (2, "deny", false),
        (3, "allow_always", true),
    ] {
        // Each of other code, so that no standing answer covers it.
        let line = http(run, person, number, verdict);
        let card = asked_card(home.checks(line).await);
        assert_eq!(hears(&home, &ear).await, []);
        answer(home.says(&me, card, verdict).await);
        let settled = Word::Settled(CardSettled { card, allowed });
        assert_eq!(hears(&home, &ear).await, [(athanor, settled)], "{verdict}");
    }
    let withdrawn = asked_card(home.checks(http(run, person, 4, "gone")).await);
    let cards = home.sanctum.cards();
    let by = Actor::Run {
        id: run,
        principal: person,
    };
    let withdrawing = home.sanctum.store().write(Lane::Normal, move |tx| {
        cards.withdraw(tx, by, sanctum::cards::Withdrawal::AskerEnded)
    });
    withdrawing.await.unwrap();
    let expired = asked(home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 1))).await);
    home.clock.advance_ms(10 * MINUTE_MS);
    // Whoever looks at the cards ends the one whose time is up.
    assert!(home.waiting(&me).await.is_empty());
    let ended = [withdrawn, expired].map(|card| {
        let allowed = false;
        (athanor, Word::Settled(CardSettled { card, allowed }))
    });
    assert_eq!(hears(&home, &ear).await, ended);
}

/// Where a record of `scope` lets its consumer work now.
async fn enters(home: &Home, scope: Option<ScopeId>) -> Option<AthanorId> {
    let sanctum = home.sanctum.clone();
    let entered = home.sanctum.store().write(Lane::Normal, move |tx| {
        let record = OutboxRecord {
            kind: RecordKind::new("a.test.record"),
            source_id: "1".to_owned(),
            source_revision: Revision(1),
            payload: Value::Null,
        };
        let record = delivered(tx, scope, record);
        Ok::<_, Refusal>(match sanctum.reactions().enter(tx, &record)? {
            Entered::Athanor(grant) => {
                assert_eq!(scope, Some(tx.athanor(&grant).scope()));
                Some(grant.athanor())
            }
            Entered::Seats(seats) => {
                assert!(seats.is_empty());
                None
            }
            Entered::Nothing => None,
        })
    });
    entered.await.unwrap()
}

#[tokio::test]
async fn a_consumer_works_in_an_athanor_only_while_it_is_live_and_its_person_let_in() {
    type Ends = fn(&Sanctum, PersonId) -> BoxFuture<'_, ()>;
    let ends: [Ends; 2] = [
        |sanctum, person| Box::pin(deny(sanctum, person)),
        |sanctum, person| Box::pin(archive(sanctum, person)),
    ];
    for end in ends {
        let home = home();
        let me = home.alice().await;
        let call = home.sanctum.gate().admit::<Probe>(&me, raw(json!({})));
        let call = call.await.unwrap();
        let store = home.sanctum.store();
        let own = store.read(move |tx| Ok::<_, Refusal>(call.enter(tx)?.athanor()));
        let own = own.await.unwrap();
        assert_eq!(enters(&home, Some(ScopeId::Athanor(own))).await, Some(own));
        let nobodys = AthanorId::mint(1, [9; 10]);
        let shared = SharedThreadId::mint(1, [9; 10]);
        for scope in [
            None,
            Some(ScopeId::Athanor(nobodys)),
            Some(ScopeId::Shared(shared)),
        ] {
            assert_eq!(enters(&home, scope).await, None);
        }
        end(&home.sanctum, person_of(&me)).await;
        assert_eq!(enters(&home, Some(ScopeId::Athanor(own))).await, None);
    }
}

#[tokio::test]
async fn whoever_carries_chats_is_told_each_time_there_are_others() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let mut changed = home.sanctum.store().signal(CHANNELS);
    changed.borrow_and_update();
    let mut rose = || {
        let rose = changed.has_changed().unwrap();
        changed.borrow_and_update();
        rose
    };

    let (first, _) = home.pairs(&me).await;
    assert!(rose());
    assert_eq!(home.carried().await, [(first, false)]);
    // A wrong code changes nothing of which chats there are.
    assert!(home.redeems("NOT-IT").await.is_err());
    assert!(!rose());
    // Another code ends the one before it.
    let (channel, code) = home.pairs(&me).await;
    assert!(rose());
    home.redeems(&code).await.unwrap();
    assert!(rose());
    assert_eq!(home.carried().await, [(channel, true)]);

    stop(&home.sanctum, channel, true).await;
    assert!(rose());
    assert_eq!(home.carried().await, []);

    // One whose time is up ends as somebody looks.
    home.pairs(&me).await;
    assert!(rose());
    home.clock.advance_ms(10 * MINUTE_MS);
    assert_eq!(home.carried().await, []);
    assert!(rose());
    deny(&home.sanctum, person_of(&me)).await;
    assert!(rose());
}

#[tokio::test]
async fn a_call_says_which_standing_started_what_makes_it() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (channel, code) = home.pairs(&me).await;
    home.redeems(&code).await.unwrap();
    let turn = TurnId::mint(1, [1; 10]);
    home.open.turns.lock().unwrap().insert((turn, 1));
    for standing in [None, Some(channel)] {
        let claim = TurnClaim::new(turn, Generation::FIRST, person_of(&me), standing);
        let (gate, step) = (home.sanctum.gate(), Caller::Turn(claim));
        let call = gate.admit::<Start>(&step, raw(json!({}))).await.unwrap();
        // It acts as the turn, and is answered for by what started that.
        assert!(matches!(call.actor(), Actor::Turn { id, .. } if id == turn));
        assert_eq!(call.standing(), standing);
    }
}

/// Someone no other test's home is said to have.
fn numbered(number: u64) -> PersonId {
    PersonId::mint(1, testing::numbered(number))
}

/// One opening after another of the home in one folder.
fn opens(folder: &Folder, clock: &Clock) -> (Sanctum, arca::LeaseKeeper) {
    let parts = Parts {
        clock: clock.clone(),
        ..Parts::default()
    };
    let opening = opening_in(&folder.0, None, &parts.domains(), clock);
    let opening = opening.unwrap_or_else(|why| panic!("{why:?}"));
    let base = Foundation::new(opening.store, opening.cap);
    (base.open(parts.ports()), opening.lease)
}

/// The place, the scope, the source and the opening of each record that has
/// an athanor follow a release.
fn follows(folder: &Folder) -> Vec<[String; 4]> {
    let sql = format!(
        "SELECT seq, scope_id, source_id, source_revision FROM outbox WHERE kind = '{}' \
         ORDER BY seq",
        ATHANOR_FOLLOW.name()
    );
    let rows = arca::testkit::read_by_hand(&folder.0, &sql).into_iter();
    rows.map(|row| [0, 1, 2, 3].map(|at| row[at].1.clone()))
        .collect()
}

/// However many the home has, and however often it was opened. One that is
/// archived is owed nothing until it is live again.
#[tokio::test]
async fn every_live_athanor_is_owed_a_record_of_its_own_at_each_opening() {
    const MANY: u64 = 230;
    let (folder, clock) = (Folder::new(), arca::testkit::clock());
    let (sanctum, lease) = opens(&folder, &clock);
    for number in 0..MANY {
        testing::resident(&sanctum, numbered(number)).await;
    }
    archive(&sanctum, numbered(7)).await;
    let live = |but: Option<u64>| {
        let live = (0..MANY).filter(move |number| Some(*number) != but);
        let live = live.map(|number| testing::athanor_of(numbered(number)).to_string());
        live.collect::<BTreeSet<_>>()
    };
    let mut earlier = 0;
    let mut owed = async |sanctum: &Sanctum, but| {
        let opening = sanctum.store().generation().get().to_string();
        sanctum.owes_follow().await.unwrap();
        let records = follows(&folder).split_off(earlier);
        earlier += records.len();
        let mut found = BTreeSet::new();
        for [_, scope, source, revision] in &records {
            assert_eq!((scope, revision), (source, &opening));
            found.insert(source.clone());
        }
        assert_eq!((found.len(), found), (records.len(), live(but)));
    };
    owed(&sanctum, Some(7)).await;
    drop(sanctum);
    lease.release().await.unwrap();
    let (sanctum, lease) = opens(&folder, &clock);
    owed(&sanctum, Some(7)).await;
    drop(sanctum);
    lease.release().await.unwrap();
    let opens_it = "UPDATE sanctum_athanors SET state = 'live', archived_at = NULL";
    arca::testkit::by_hand(&folder.0, opens_it);
    let (sanctum, _lease) = opens(&folder, &clock);
    owed(&sanctum, None).await;
}

/// What `owed` comes to for a consumer that is handed what `delivered` says,
/// and how many of those it asked for.
async fn passed(
    owed: &Following,
    delivered: Vec<Result<Delivery, StoreError>>,
) -> (Result<Followed, Unfollowed>, usize) {
    let (all, mut left) = (delivered.len(), delivered.into_iter());
    let next = || std::future::ready(left.next().expect("it asks for no more"));
    let came = owed.passed_by("one", &Arc::default(), next).await;
    (came, all - left.len())
}

/// What each record of a consumer comes to for the opening that waits for it.
#[tokio::test(start_paused = true)]
async fn an_opening_waits_for_its_own_records_and_ends_with_one_that_is_given_up_on() {
    let (folder, clock) = (Folder::new(), arca::testkit::clock());
    let (sanctum, _lease) = opens(&folder, &clock);
    // Nobody is here yet, and nobody is waited for.
    let owed = sanctum.owes_follow().await.unwrap();
    assert_eq!(passed(&owed, vec![]).await, (Ok(Followed::default()), 0));

    for number in [1, 2] {
        testing::resident(&sanctum, numbered(number)).await;
    }
    let owed = sanctum.owes_follow().await.unwrap();
    let records = follows(&folder);
    let [first, last] = [0, 1].map(|at| Seq(records[at][0].parse().unwrap()));
    let earlier = Seq(first.0 - 1);
    let nothing = Followed::default();
    // Whoever nobody came to before the disk was full waits for the next.
    let unstored = |unstored| Followed {
        unstored,
        ..nothing
    };
    let began = tokio::time::Instant::now();
    for (delivered, asked, came) in [
        // What is of something else, or of an opening before this, ends
        // nothing.
        (
            vec![
                Ok(Delivery::Passed(earlier)),
                Ok(Delivery::Parked(earlier)),
                Ok(Delivery::Passed(first)),
                Ok(Delivery::More(last)),
                Ok(Delivery::Passed(last)),
                Ok(Delivery::Idle),
            ],
            5,
            nothing,
        ),
        (
            vec![Ok(Delivery::Idle), Ok(Delivery::Passed(last))],
            1,
            nothing,
        ),
        // Whoever frees room has to be let in.
        (
            vec![Err(StoreError::Depleted), Ok(Delivery::Passed(last))],
            1,
            unstored(2),
        ),
        (
            vec![Ok(Delivery::Passed(first)), Err(StoreError::Depleted)],
            2,
            unstored(1),
        ),
    ] {
        assert_eq!(passed(&owed, delivered).await, (Ok(came), asked));
    }
    assert_eq!(began.elapsed(), Duration::ZERO);
    // One that failed is tried again a while later, and later each time.
    let mut waited = Duration::ZERO;
    for times in [1, 5] {
        let began = tokio::time::Instant::now();
        let failed = Ok(Delivery::Failed(first, times));
        let (came, asked) = passed(&owed, vec![failed, Ok(Delivery::Idle)]).await;
        assert_eq!((came, asked), (Ok(nothing), 2));
        assert!(began.elapsed() > waited);
        waited = began.elapsed();
    }
    for (seq, [_, scope, ..]) in [first, last].into_iter().zip(&records) {
        let (gave_up, _) = passed(&owed, vec![Ok(Delivery::Parked(seq))]).await;
        let gone = Unfollowed::GaveUp {
            consumer: "one",
            athanor: AthanorId::parse(scope).unwrap(),
            why: None,
        };
        assert_eq!(gave_up, Err(gone));
    }
    let (lost, _) = passed(&owed, vec![Err(StoreError::NotOwner)]).await;
    let not_owned = Refusal::from(StoreError::NotOwner);
    assert_eq!(lost, Err(Unfollowed::Failed(not_owned)));
}

#[tokio::test]
async fn a_home_whose_disk_is_full_owes_nobody_a_release() {
    let (folder, clock) = (Folder::new(), arca::testkit::clock());
    let (sanctum, lease) = opens(&folder, &clock);
    testing::resident(&sanctum, numbered(1)).await;
    drop(sanctum);
    lease.release().await.unwrap();
    clock.leave_free(0);
    let (sanctum, lease) = opens(&folder, &clock);
    let owed = sanctum.owes_follow().await.unwrap();
    let (came, asked) = passed(&owed, vec![Err(StoreError::Depleted)]).await;
    assert_eq!((came, asked), (Ok(Followed::default()), 0));
    assert!(follows(&folder).is_empty());
    drop(sanctum);
    lease.release().await.unwrap();
    // Once there is room again, the next opening does.
    clock.leave_free(1 << 40);
    let (sanctum, _lease) = opens(&folder, &clock);
    sanctum.owes_follow().await.unwrap();
    assert_eq!(follows(&folder).len(), 1);
}
