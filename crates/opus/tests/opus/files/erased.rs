// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! That nothing of an athanor or of a shared thread is left once it is
//! erased, however far the files offered in it had come, and that nobody
//! else lacks anything for it.

use arca::{Delivery, Lane, OutboxRecord, ScopedTx, StoreError};
use prima::task::Canceller;
use prima::{CardId, Revision, Seq};
use sanctum::ops::{
    AthanorErase, AthanorHandlers, DoorDeny, DoorHandlers, SystemCards, SystemHandlers,
    SystemSettle,
};
use sanctum::testing::{closes, erase, sweep};
use sanctum::{Caller, RawSubject, SEAT_CHANGED, SeatChanged};

use super::crash::{Came, Case, left_at};
use super::*;

/// How long the home keeps what nobody reads any more.
const KEPT_MS: u64 = 30 * 24 * 60 * 60 * 1_000;

/// Every table of Opus's in which the home of `folder` has a row of `scope`,
/// and whether it holds any bytes there or charges them for any, as its file
/// says once nobody has it open.
pub(super) fn left(folder: &Path, scope: &str) -> Vec<String> {
    let owned = "SELECT m.name AS name, c.name AS owner FROM sqlite_master m \
                 JOIN pragma_table_info(m.name) c WHERE m.type = 'table' \
                 AND m.name LIKE 'opus\\_%' ESCAPE '\\' \
                 AND c.name IN ('athanor_id', 'shared_thread_id', 'scope_id')";
    let owned = testkit::read_by_hand(folder, owned).into_iter();
    let mut tables: Vec<_> = owned
        .map(|row| (row[0].1.clone(), row[1].1.clone()))
        .collect();
    assert!(tables.len() > 20, "{tables:?}");
    tables.extend(["scope_id", "charged_to"].map(|of| ("blobs".to_owned(), of.to_owned())));
    let has = |(table, owner): &(String, String)| {
        let any = format!("SELECT 1 FROM {table} WHERE {owner} = '{scope}' LIMIT 1");
        !testkit::read_by_hand(folder, &any).is_empty()
    };
    let mut left: Vec<_> = tables.into_iter().filter(has).collect();
    left.sort();
    left.into_iter().map(|(table, _)| table).collect()
}

/// An account as a directory names one.
fn account() -> String {
    format!("per_{}", "ab".repeat(32))
}

/// Gives `who` that account in the home of `folder`: a test's people have
/// none that the door takes, and the door is the way out of a home.
fn is_known(folder: &Path, who: PersonId) {
    let account = account();
    let known =
        format!("UPDATE sanctum_people SET account = '{account}' WHERE person_id = '{who}'");
    testkit::by_hand(folder, &known);
}

impl Home {
    /// Lets `who`, whose account it is, in no more, which takes every seat of theirs away, and has
    /// whoever ends their offers hear of it.
    async fn denies(&self, who: PersonId) {
        let (admin, first) = (administrator(&self.sanctum).await, self.sanctum.clone());
        let args = json!({ "account": account() });
        let denied = self.sanctum.gate().answer::<DoorDeny>(
            &admin,
            RawCall::new(to_raw_value(&args).unwrap().into()),
            move |call| Box::pin(async move { DoorHandlers::deny(&*first, call).await }),
            sanctum::unrepeatable,
        );
        answer(denied.await);
        self.loses(who).await;
    }

    /// Owes the word that `who` sits in the thread no more, as the commit
    /// that takes their seat away does.
    async fn loses(&self, who: PersonId) {
        static MADE: AtomicU64 = AtomicU64::new(0);
        let (thread, made) = (self.thread, MADE.fetch_add(1, Ordering::Relaxed));
        let owed = self.sanctum.store().write(Lane::Control, move |tx| {
            let said = SeatChanged {
                thread,
                person: who,
                seated: false,
            };
            let record = OutboxRecord {
                kind: SEAT_CHANGED,
                source_id: thread.to_string(),
                // Past any the thread itself has come to.
                source_revision: Revision(1_000 + made),
                payload: serde_json::to_value(said).map_err(|_| StoreError::Internal)?,
            };
            let seat = testkit::seated(tx, thread, who);
            tx.shared(&seat).emit(record)
        });
        owed.await.unwrap();
    }

    /// Starts one of the consumers that Opus or Compendium has, until what
    /// is answered is cancelled.
    fn starts(&self, consumer: &str) -> Canceller {
        let (cancel, hears) = self.tasks.take(consumer).expect("it was started");
        tokio::spawn(hears);
        cancel
    }

    /// Has the home do what it does by itself until whatever is being erased
    /// is gone.
    async fn erases(&self) {
        self.opus.start();
        self.compendium.start();
        let started = ["opus.offer", "opus.purge", "compendium.purge"];
        let started = started.map(|consumer| self.starts(consumer));
        // Sanctum's own is last, and waits for the others.
        while erase(&self.sanctum).await.unwrap() != Delivery::Idle {
            tokio::task::yield_now().await;
        }
        started.iter().for_each(Canceller::cancel);
        self.sanctum.store().collect().await.unwrap();
    }

    /// Erases what whoever was let in no more left behind.
    async fn erased(&self) {
        self.clock.advance_ms(KEPT_MS);
        let admin = administrator(&self.sanctum).await;
        let args = json!({ "account": account() });
        let asks = async |confirmation: Option<CardId>| {
            let (first, again) = (self.sanctum.clone(), self.sanctum.clone());
            let raw = RawCall {
                confirmation,
                ..RawCall::new(to_raw_value(&args).unwrap().into())
            };
            let gate = self.sanctum.gate();
            gate.answer::<AthanorErase>(
                &admin,
                raw,
                move |call| Box::pin(async move { AthanorHandlers::erase(&*first, call).await }),
                move |call| {
                    Box::pin(async move { AthanorHandlers::erase_repeat(&*again, call).await })
                },
            )
            .await
        };
        let card = asks(None).await.map(|it| it.answer).unwrap_err();
        let card = card.card().unwrap();
        self.signs(&admin, card).await;
        answer(asks(Some(card)).await);
        self.erases().await;
    }

    /// The administrator signs `card`.
    async fn signs(&self, admin: &Caller, card: CardId) {
        let subject = RawSubject(to_raw_value(&json!({})).unwrap().into());
        let gate = self.sanctum.gate();
        let grant = gate.open::<SystemCards>(admin, subject).await.unwrap();
        let cards = SystemHandlers::cards(&*self.sanctum, grant, None::<Seq>).await;
        let mut cards = cards.unwrap();
        let shown = loop {
            let shown = cards.next().await.unwrap().data;
            if shown.card == card {
                break shown;
            }
        };
        let signed = alice().passkey_signs(shown.signing.as_deref().unwrap());
        let args = json!({
            "card": card, "revision": shown.revision, "verdict": "sign", "signed": signed,
        });
        let first = self.sanctum.clone();
        let settled = gate.answer::<SystemSettle>(
            admin,
            RawCall::new(to_raw_value(&args).unwrap().into()),
            move |call| Box::pin(async move { SystemHandlers::settle(&*first, call).await }),
            sanctum::unrepeatable,
        );
        answer(settled.await);
    }
}

/// A thread nobody sits in any more is erased unread: with nobody to enter
/// it by, its open offers were anybody's no longer, and their senders paid
/// for them until then.
#[tokio::test]
async fn a_thread_nobody_sits_in_leaves_no_offer_no_copy_and_no_charge() {
    let folder = Folder::new();
    let home = Home::within(&folder, testkit::clock()).await;
    let (me, them) = (home.sender, home.recipient);
    home.writes(me, "data/a", "ten bytes.").await;
    let offer = home.offers(&["data/a"]).await;
    home.offers(&["data/a"]).await;
    home.ask(them, "accept", home.takes(&offer, "data/inbox/"))
        .await;
    // The same is offered in another thread, where it stays.
    let elsewhere = SharedThreadId::mint(1, [2; 10]);
    sits(&home.sanctum, elsewhere, &[me, them]).await;
    let args = json!({ "thread": elsewhere, "to": them, "files": ["data/a"] });
    home.ask(me, "offer", args).await;
    assert_eq!(home.used(me).await, 30);

    sits(&home.sanctum, home.thread, &[]).await;
    closes(&home.sanctum, home.thread).await;
    for who in [me, them] {
        home.loses(who).await;
    }
    home.clock.advance_ms(KEPT_MS);
    // The home's own list is no way in where nobody sits.
    home.sweeps().await;
    assert_eq!(sweep(&home.sanctum).await, 1);
    home.erases().await;
    assert_eq!(home.used(them).await, 10);
    let thread = home.thread.to_string();
    let swept = home.used(me).await;
    home.closes().await;
    assert!(
        left(&folder, &thread).is_empty(),
        "{:?}",
        left(&folder, &thread)
    );
    // The one elsewhere ended by itself, at its time.
    assert_eq!(swept, 10);
    let state = "SELECT shared_thread_id, state FROM opus_file_offers";
    let kept = testkit::read_by_hand(&folder, state);
    let kept: Vec<_> = kept.iter().map(|row| (&*row[0].1, &*row[1].1)).collect();
    assert_eq!(kept, [(&*elsewhere.to_string(), "ended")]);
    assert_eq!(
        testkit::read_by_hand(&folder, "SELECT 1 FROM opus_file_sweeps").len(),
        0
    );
}

/// Whoever of the two is erased, and however far their offer had come. V1:
/// "the sender's athanor purged after the commit: the receipt and its custody
/// publish".
#[test]
fn an_erased_athanor_takes_what_was_its_own_and_nothing_of_the_other_s() {
    let runtime = || {
        let runtime = tokio::runtime::Builder::new_current_thread();
        { runtime }.enable_all().build().unwrap()
    };
    let states = [Came::Nowhere, Came::Received, Came::Landed];
    std::thread::scope(|scope| {
        for came in states {
            scope.spawn(move || {
                for by_sender in [true, false] {
                    let (case, offer) = left_at(came);
                    runtime().block_on(erases_one_of(&case, &offer, came, by_sender));
                }
            });
        }
    });
}

async fn erases_one_of(case: &Case, offer: &str, came: Came, by_sender: bool) {
    let how = format!("{came:?}, by its sender: {by_sender}");
    let two = [1, 2].map(|n| PersonId::mint(1, numbered(n)));
    let goes = two[usize::from(!by_sender)];
    is_known(&case.0, goes);
    let home = Home::within(&case.0, testkit::clock()).await;
    assert_eq!(two, [home.sender, home.recipient]);
    let stays = two[usize::from(by_sender)];
    home.denies(goes).await;
    // Whoever accepted had the time to finish it.
    home.clock.advance_ms(60_000);
    home.sweeps().await;
    home.erased().await;
    // What was accepted is its recipient's, whatever became of its sender,
    // and what was not has ended.
    let ends = if came == Came::Nowhere {
        "ended"
    } else {
        "accepted"
    };
    assert_eq!(home.stands(stays).await, [ends], "{how}");
    let has: Vec<_> = home.everything(stays).await.into_keys().collect();
    let expected = match (by_sender, came) {
        (true, Came::Nowhere) => vec![],
        (true, Came::Received | Came::Landed) => ["a.txt", "b.txt"]
            .map(|name| format!("data/inbox/{offer}/{name}"))
            .to_vec(),
        (false, _) => ["data/a.txt", "data/b.txt"].map(str::to_owned).to_vec(),
    };
    assert_eq!(has, expected, "{how}");
    let paid = if expected.is_empty() {
        0
    } else {
        super::crash::BYTES
    };
    home.closes().await;
    assert_eq!(super::crash::paid(&case.0, stays), paid, "{how}");
    let gone = left(&case.0, &athanor_of(goes).to_string());
    assert!(gone.is_empty(), "{how}: {gone:?}");
    let sweeps = testkit::read_by_hand(&case.0, "SELECT 1 FROM opus_file_sweeps");
    assert!(sweeps.is_empty(), "{how}");
}
