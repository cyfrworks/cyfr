// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a turn's person is asked before one of the home's own operations is
//! done for them, as each says of itself (`turn_card`): nothing, a card
//! that may be allowed for good within what it says, or one that is asked
//! every time.

use prima::op::TurnCard;
use sanctum::asking::{About, Doing, Leave};
use sanctum::cards::{Registry, StorageAction};
use sanctum::ops::system::CardLine;

use super::*;

const OTHER: &str = "ent_01a09fee-045b-770b-b745-a62792bb8797";
const AT: &str = "https://registry.example";

/// Gets an entry from somewhere: it may be allowed for good.
pub(super) struct Fetch;
/// Removes one: it is asked each time.
pub(super) struct Discard;
/// Has a version of one used, by the name the tables know that by.
pub(super) struct Activate;
/// Looks at one, which nobody is asked about.
pub(super) struct Look;

/// The entry each is of.
#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct EntryArgs {
    #[allow(dead_code, reason = "the Gate reads it from the call as it came")]
    entry: String,
}

impl Bounded for EntryArgs {
    fn check(&self) -> Result<(), OutOfBounds> {
        Ok(())
    }
}

macro_rules! of_turns {
    ($($op:ident = $name:literal, $effect:ident, $card:ident, $title:literal;)+) => {$(
        impl Operation for $op {
            const NAME: OpName = OpName::declared($name);
            const DECL: &'static OpDecl = &{
                let planes = &[Plane::External, Plane::Turn];
                let of = Resource { arg: "entry", kind: "entry" };
                let mut decl = declared(Self::NAME, Effect::$effect, planes, Some(of));
                decl.caller = CallerClass::Person;
                decl.turn_card = Some(TurnCard::$card);
                decl.title = $title;
                decl.sentence = Some("What it was cannot be had again.");
                decl.labels = &[("entry", "Entry")];
                decl
            };
            type Args = EntryArgs;
            type Answer = ();

            fn thread(_args: &EntryArgs) -> Option<ThreadRef> {
                None
            }
        }
    )+};
}
of_turns! {
    Fetch = "test.fetch", External, Scoped, "Get this";
    Discard = "test.discard", Destructive, OnceOnly, "Remove this";
    Activate = "entry.activate", Write, Scoped, "Use this version";
    Look = "test.look", Read, None, "Look";
}

/// Something done to `on`, of which `exactly` is the whole.
pub(super) fn about(on: &str, exactly: &str) -> About {
    About {
        digest: Digest::of(exactly.as_bytes()),
        what: Doing::Operation {
            on: on.to_owned(),
            called: None,
            entry: EntryRef::parse(on).ok(),
            registry: None,
            elsewhere: false,
        },
        facts: vec![Fact {
            label: "Version".to_owned(),
            value: exactly.to_owned(),
            untrusted: false,
            kind: FactKind::Plain,
        }],
    }
}

/// The same with what is asked of a registry by the credential `entry`.
fn from_registry(on: &str, exactly: &str, address: &str, entry: &str) -> About {
    About {
        what: Doing::Operation {
            on: on.to_owned(),
            called: None,
            entry: EntryRef::parse(on).ok(),
            registry: Some(Registry {
                address: address.to_owned(),
                credential: Some(EntryId::parse(entry).unwrap()),
            }),
            elsewhere: false,
        },
        ..about(on, exactly)
    }
}

fn storing(path: &str, action: StorageAction, folder: &str) -> About {
    use sanctum::writes::{There, Writes};
    let writes = || Writes::all(b"", There::Nothing, "not text");
    About {
        digest: Digest::of(format!("{action:?} {path}").as_bytes()),
        what: Doing::Storage {
            path: path.to_owned(),
            action,
            folder: folder.to_owned(),
            writes: (action == StorageAction::Write).then(writes),
        },
        facts: Vec::new(),
    }
}

fn moving(path: &str, to: &str, folders: [&str; 2]) -> About {
    About {
        digest: Digest::of(format!("{path} to {to}").as_bytes()),
        what: Doing::Move {
            path: path.to_owned(),
            to: to.to_owned(),
            folders: folders.map(str::to_owned),
        },
        facts: Vec::new(),
    }
}

/// What a call comes to: done, asked about on a card, or refused for a
/// reason.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Came {
    Done,
    Asked(CardId),
    Refused(String),
}

impl Came {
    fn card(self) -> CardId {
        match self {
            Self::Asked(card) => card,
            came => panic!("{came:?}"),
        }
    }
}

impl Home {
    /// Whoever acts for `person` in a step of theirs that is open.
    pub(super) fn step_of(&self, person: PersonId, nth: u8) -> Caller {
        let turn = TurnId::mint(1, [nth; 10]);
        self.open.turns.lock().unwrap().insert((turn, 1));
        Caller::Turn(TurnClaim::new(turn, Generation::FIRST, person, None))
    }

    async fn calls<O>(&self, caller: &Caller) -> Arc<Admitted<O>>
    where
        O: Operation<Args = EntryArgs>,
    {
        let gate = self.sanctum.gate();
        let call = gate.admit::<O>(caller, raw(json!({ "entry": REAGENT })));
        Arc::new(call.await.unwrap_or_else(|why| panic!("{why}")))
    }

    /// Has `call` do what `about` says, in the transaction that would.
    async fn does<O>(&self, call: &Arc<Admitted<O>>, about: About) -> Came
    where
        O: Operation<Args = EntryArgs>,
    {
        let (cards, call) = (self.sanctum.cards(), call.clone());
        let store = self.sanctum.store();
        let done = store.write(Lane::Normal, move |tx| cards.turn(tx, &call, about));
        match done.await {
            Ok(Leave::Given) => Came::Done,
            Ok(Leave::Asked(card)) => Came::Asked(card),
            Err(why) => Came::Refused(why.reason.as_str().to_owned()),
        }
    }

    /// Only looks at whether it may.
    async fn looks<O>(&self, call: &Arc<Admitted<O>>, about: About) -> Came
    where
        O: Operation<Args = EntryArgs>,
    {
        let cards = self.sanctum.cards();
        match cards.asks(call, move |_tx| Ok(Some(about))).await {
            Ok(None) => Came::Done,
            Ok(Some(card)) => Came::Asked(card),
            Err(why) => Came::Refused(why.reason.as_str().to_owned()),
        }
    }

    /// A new call of `caller`'s that does it.
    async fn done_by<O>(&self, caller: &Caller, about: About) -> Came
    where
        O: Operation<Args = EntryArgs>,
    {
        self.does(&self.calls::<O>(caller).await, about).await
    }

    /// Whether `call` is let ask a registry something by `entry`.
    async fn goes_out<O>(&self, call: &Arc<Admitted<O>>, entry: &str) -> Result<(), String>
    where
        O: Operation<Args = EntryArgs>,
    {
        let (cards, call) = (self.sanctum.cards(), call.clone());
        let entry = EntryId::parse(entry).unwrap();
        let store = self.sanctum.store();
        let allowed = store.read(move |tx| {
            cards.registry(
                tx,
                &call,
                entry,
                &Placement::declared("authorization: Bearer {}"),
            )
        });
        let allowed = allowed.await.map(drop);
        allowed.map_err(|why| why.reason.as_str().to_owned())
    }

    /// `caller`'s standing answers, by what each is about.
    async fn abouts(&self, caller: &Caller) -> Vec<String> {
        let stands = self.stands(caller).await.into_iter();
        let mut abouts: Vec<_> = stands
            .map(|it| it["about"].as_str().unwrap().to_owned())
            .collect();
        abouts.sort();
        abouts
    }
}

fn facts(card: &Card) -> Vec<(&str, &str)> {
    let facts = card.facts.iter();
    facts.map(|it| (&*it.label, &*it.value)).collect()
}

/// A person who does it themselves is asked nothing. For a turn of theirs a
/// card is raised that says what the operation's catalog file says of it, and
/// nothing is done until they answered. A yes to one use is used up by it.
#[tokio::test]
async fn a_turns_person_is_asked_in_the_operations_own_words() {
    let home = home();
    let me = home.alice().await;
    let aqua = home.step_of(person_of(&me), 1);
    let one = || about("r:local.http", "2.0.4");
    assert_eq!(home.done_by::<Fetch>(&me, one()).await, Came::Done);
    assert_eq!(home.done_by::<Discard>(&me, one()).await, Came::Done);
    assert!(home.waiting(&me).await.is_empty());

    let card = home.done_by::<Fetch>(&aqua, one()).await.card();
    let shown = home.card(&me, card).await;
    assert_eq!(
        (shown.kind, shown.line, &*shown.title),
        (CardKind::Line, Some(CardLine::Operation), "Get this")
    );
    let sentence = shown.sentence.as_deref();
    assert_eq!(sentence, Some("What it was cannot be had again."));
    let expected = [
        ("Asked by", "Your Aqua"),
        ("Entry", "r:local.http"),
        ("Version", "2.0.4"),
        ("Always allow covers", "Get this: r:local.http"),
        ("Always allow counts for", CREW_TOO),
    ];
    assert_eq!(facts(&shown), expected);
    assert_eq!(
        shown.verdicts,
        [Verdict::Deny, Verdict::AllowOnce, Verdict::AllowAlways]
    );
    // Asked for again it is the same question, by this turn and no other.
    assert_eq!(home.done_by::<Fetch>(&aqua, one()).await, Came::Asked(card));
    let another = home.step_of(person_of(&me), 2);
    let theirs = home.done_by::<Fetch>(&another, one()).await.card();
    assert_ne!(theirs, card);

    answer(home.says(&me, card, "allow_once").await);
    assert_eq!(home.done_by::<Fetch>(&aqua, one()).await, Came::Done);
    // It was for once, and the same again is another question.
    let again = home.done_by::<Fetch>(&aqua, one()).await.card();
    assert_ne!(again, card);
    // What was refused stays so, whoever asks for it how often.
    answer(home.says(&me, again, "deny").await);
    let no = Came::Refused("line_denied".to_owned());
    assert_eq!(home.done_by::<Fetch>(&aqua, one()).await, no);
    assert_eq!(home.done_by::<Fetch>(&aqua, one()).await, no);
    // The same thing done by another operation is no answer to this one.
    home.done_by::<Discard>(&aqua, one()).await.card();
    assert!(home.abouts(&me).await.is_empty());
}

/// An answer for good is for one operation on one thing, whatever exactly is
/// done of it, for the person's Aqua in any of its turns.
#[tokio::test]
async fn what_is_allowed_for_good_is_allowed_of_that_thing_alone() {
    let home = home();
    let me = home.alice().await;
    let [first, next] = [1, 2].map(|nth| home.step_of(person_of(&me), nth));
    let card = home
        .done_by::<Fetch>(&first, about("r:local.http", "2.0.4"))
        .await
        .card();
    answer(home.says(&me, card, "allow_always").await);
    assert_eq!(home.abouts(&me).await, ["Get this: r:local.http"]);
    for (aqua, version) in [(&first, "2.0.4"), (&first, "2.0.5"), (&next, "2.0.4")] {
        let came = home.done_by::<Fetch>(aqua, about("r:local.http", version));
        assert_eq!(came.await, Came::Done, "{version}");
    }
    home.done_by::<Fetch>(&next, about("r:local.https", "2.0.4"))
        .await
        .card();
    home.done_by::<Discard>(&next, about("r:local.http", "2.0.4"))
        .await
        .card();
    // Nor is it anyone else's.
    let them = testing::neighbour(&home.sanctum, 1).await;
    let theirs = home.step_of(them, 3);
    home.done_by::<Fetch>(&theirs, about("r:local.http", "2.0.4"))
        .await
        .card();
    // Taken back, the next one is asked about.
    let stands = home.stands(&me).await;
    answer(
        home.forget(&me, stands[0]["answer"].as_str().unwrap())
            .await,
    );
    home.done_by::<Fetch>(&next, about("r:local.http", "2.0.6"))
        .await
        .card();
}

/// What is asked each time is allowed once at a time and by its person
/// themselves: a yes for good is refused, leaves no answer and leaves the card
/// to be answered, and so is any yes of a chat's, also of one that may allow
/// other lines once. An answer that stands from when the operation was asked
/// about otherwise is not listened to.
#[tokio::test]
async fn what_is_asked_each_time_is_never_allowed_for_good() {
    let home = home();
    let me = home.alice().await;
    let person = person_of(&me);
    let aqua = home.step_of(person, 1);
    let chat = testing::chat_of(&home.sanctum, person).await;
    testing::allows_once(&home.sanctum, chat, true).await;
    let chat = testing::channel(chat, person);
    let device = testing::by_device(person);
    let thing = "r:local.http";
    let path = "data/notes/a.txt";
    let each_time = at(Class::Forbidden, "asked_each_time", Stage::Handler);
    let nobodys = at(Class::Forbidden, "verdict_not_allowed_here", Stage::Handler);

    // One operation that says so of itself, and a delete of a file.
    let operation = || home.done_by::<Discard>(&aqua, about(thing, "all of it"));
    let delete = || {
        let what = storing(path, StorageAction::Delete, "data/notes/");
        home.done_by::<Discard>(&aqua, what)
    };
    for nth in 0..4 {
        let raises = async || {
            if nth % 2 == 0 {
                operation().await
            } else {
                delete().await
            }
        };
        let card = raises().await.card();
        for by in [&me, &device, &chat] {
            let (may, no) = if std::ptr::eq(by, &chat) {
                (&[Verdict::Deny][..], &nobodys)
            } else {
                (&[Verdict::Deny, Verdict::AllowOnce][..], &each_time)
            };
            let shown = home.card(by, card).await;
            assert_eq!(shown.verdicts, may);
            assert!(
                facts(&shown)
                    .iter()
                    .all(|(label, _)| *label != "Always allow covers")
            );
            assert_eq!(why(home.says(by, card, "allow_always").await), *no);
        }
        assert_eq!(why(home.says(&chat, card, "allow_once").await), nobodys);
        assert!(home.abouts(&me).await.is_empty());
        assert_eq!(testing::card_state(&home.sanctum, card).await, "open");
        assert_eq!(raises().await, Came::Asked(card));
        answer(home.says([&me, &device][nth / 2], card, "allow_once").await);
        assert_eq!(raises().await, Came::Done);
    }
    // A chat may say no to it.
    let other = || about("r:local.other", "all of it");
    let card = home.done_by::<Discard>(&aqua, other()).await.card();
    answer(home.says(&chat, card, "deny").await);
    let denied = Came::Refused("line_denied".to_owned());
    assert_eq!(home.done_by::<Discard>(&aqua, other()).await, denied);

    // Allowed for good while it was asked about so, it stands no more.
    let card = home.done_by::<Fetch>(&aqua, about(thing, "1")).await.card();
    answer(home.says(&me, card, "allow_always").await);
    testing::stood(
        &home.sanctum,
        person,
        "operation:test.fetch:",
        "operation:test.discard:",
    )
    .await;
    let write = storing(path, StorageAction::Write, "data/notes/");
    let card = home.done_by::<Fetch>(&aqua, write).await.card();
    answer(home.says(&me, card, "allow_always").await);
    testing::stood(&home.sanctum, person, "storage:write:", "storage:delete:").await;
    assert_eq!(home.abouts(&me).await.len(), 2);
    for came in [operation().await, delete().await] {
        came.card();
    }
    // It is gone, and not only passed over.
    assert!(home.abouts(&me).await.is_empty());
}

/// The one operation that may be allowed for good of a reagent and never of a
/// scroll, whoever asks for it and however they name it. An answer that would
/// let a scroll on is no answer, and is gone.
#[tokio::test]
async fn a_scroll_is_let_on_by_no_answer_for_good() {
    let home = home();
    let me = home.alice().await;
    let person = person_of(&me);
    let aqua = home.step_of(person, 1);
    let chat = testing::chat_of(&home.sanctum, person).await;
    testing::allows_once(&home.sanctum, chat, true).await;
    let chat = testing::channel(chat, person);
    let activates = async |what: About| home.done_by::<Activate>(&aqua, what).await;

    // Of any other entry it is a line as any.
    let card = activates(about("r:local.pack", "1.0.0")).await.card();
    answer(home.says(&me, card, "allow_always").await);
    let next = activates(about("r:local.pack", "2.0.0")).await;
    assert_eq!(next, Came::Done);

    let card = activates(about("s:local.pack", "1.0.0")).await.card();
    let shown = home.card(&me, card).await;
    assert_eq!(shown.verdicts, [Verdict::Deny, Verdict::AllowOnce]);
    let refused = home.says(&me, card, "allow_always").await;
    let each_time = at(Class::Forbidden, "asked_each_time", Stage::Handler);
    assert_eq!(why(refused), each_time);
    assert_eq!(home.card(&chat, card).await.verdicts, [Verdict::Deny]);
    answer(home.says(&me, card, "allow_once").await);
    // A yes to one version lets no other on, and is used once.
    activates(about("s:local.pack", "2.0.0")).await.card();
    assert_eq!(activates(about("s:local.pack", "1.0.0")).await, Came::Done);
    activates(about("s:local.pack", "1.0.0")).await.card();

    // One that stands all the same, for this very scroll.
    let card = home.done_by::<Fetch>(&aqua, about("s:local.pack", "1"));
    answer(home.says(&me, card.await.card(), "allow_always").await);
    testing::stood(
        &home.sanctum,
        person,
        "operation:test.fetch:",
        "operation:entry.activate:",
    )
    .await;
    assert_eq!(home.abouts(&me).await.len(), 2);
    activates(about("s:local.pack", "3.0.0")).await.card();
    assert_eq!(home.abouts(&me).await, ["Use this version: r:local.pack"]);

    // Where nobody says which entry it is of, it may be a scroll.
    let unsaid = About {
        what: Doing::Operation {
            on: "a pack".to_owned(),
            called: None,
            entry: None,
            registry: None,
            elsewhere: false,
        },
        ..about("r:local.pack", "1.0.0")
    };
    let card = activates(unsaid).await.card();
    let shown = home.card(&me, card).await;
    assert_eq!(shown.verdicts, [Verdict::Deny, Verdict::AllowOnce]);
}

/// What was allowed of one operation on an entry that stays is taken back, and
/// nothing else that was allowed of it is.
#[tokio::test]
async fn what_is_forgotten_of_one_operation_is_of_that_alone() {
    let home = home();
    let me = home.alice().await;
    let aqua = home.step_of(person_of(&me), 1);
    let pack = || about("r:local.pack", "1.0.0");
    let card = home.done_by::<Activate>(&aqua, pack()).await.card();
    answer(home.says(&me, card, "allow_always").await);
    let card = home.done_by::<Fetch>(&aqua, pack()).await.card();
    answer(home.says(&me, card, "allow_always").await);
    let other = home.done_by::<Activate>(&aqua, about("r:local.other", "1"));
    let other = other.await.card();
    let (sanctum, own) = (home.sanctum.clone(), home.athanor_of(person_of(&me)).await);
    let forgets = home.sanctum.store().write(Lane::Normal, move |tx| {
        let owner = arca::testkit::athanor(tx, own);
        let entry = EntryRef::parse("r:local.pack").unwrap();
        let doing = Some(&Activate::NAME);
        sanctum.cards().forgets(tx, &owner, &entry, doing)
    });
    forgets.await.unwrap();
    assert_eq!(home.abouts(&me).await, ["Get this: r:local.pack"]);
    home.done_by::<Activate>(&aqua, pack()).await.card();
    let state = testing::card_state(&home.sanctum, other).await;
    assert_eq!(state, "open");
}

/// An entry that is removed takes with it what was allowed for good of it, of
/// whatever has it run, and the cards that wait about it: by its name whole,
/// and of nobody else's.
#[tokio::test]
async fn an_entry_that_is_removed_takes_what_was_allowed_of_it_with_it() {
    let home = home();
    let me = home.alice().await;
    let aqua = home.step_of(person_of(&me), 1);
    let has_run = |entry: &str| About {
        what: Doing::Operation {
            on: format!("mornings, starting {entry}"),
            called: None,
            entry: EntryRef::parse(entry).ok(),
            registry: None,
            elsewhere: false,
        },
        ..about(entry, "each morning")
    };
    let done = async |what: About| home.done_by::<Fetch>(&aqua, what).await;
    for what in [
        about("r:local.http", "1.0.0"),
        has_run("r:local.http"),
        about("r:local.http-two", "1.0.0"),
        from_registry("r:local.http", "1.0.0", AT, KEY),
    ] {
        if matches!(
            &what.what,
            Doing::Operation {
                registry: Some(_),
                ..
            }
        ) {
            home.stores(&me, a_key("Registry", "registry", KEY, 1))
                .await;
        }
        let card = done(what).await.card();
        answer(home.says(&me, card, "allow_always").await);
    }
    let waits = done(about("r:local.http", "asked otherwise")).await;
    assert_eq!(waits, Came::Done, "it is allowed for good");
    let discards = home.done_by::<Discard>(&aqua, about("r:local.http", "all of it"));
    let waits = discards.await.card();
    let another = home.done_by::<Discard>(&aqua, about("r:local.http-two", "all of it"));
    let another = another.await.card();
    assert_eq!(home.abouts(&me).await.len(), 4);

    let (sanctum, own) = (home.sanctum.clone(), home.athanor_of(person_of(&me)).await);
    let forgets = home.sanctum.store().write(Lane::Normal, move |tx| {
        let owner = arca::testkit::athanor(tx, own);
        let entry = EntryRef::parse("r:local.http:2.0.4").unwrap();
        sanctum.cards().forgets(tx, &owner, &entry, None)
    });
    forgets.await.unwrap();
    assert_eq!(home.abouts(&me).await, ["Get this: r:local.http-two"]);
    let state = async |card| testing::card_state(&home.sanctum, card).await;
    assert_eq!(
        (state(waits).await, state(another).await),
        ("withdrawn", "open")
    );
    for what in [about("r:local.http", "1.0.0"), has_run("r:local.http")] {
        done(what).await.card();
    }
    assert_eq!(done(about("r:local.http-two", "2.0.0")).await, Came::Done);
}

/// A look says whether its person is asked, and uses up nothing they said.
/// What cannot be done, and what would do nothing, nobody is asked about.
#[tokio::test]
async fn a_look_uses_up_no_answer() {
    let home = home();
    let me = home.alice().await;
    let aqua = home.step_of(person_of(&me), 1);
    let what = || about("r:local.http", "2.0.4");
    let call = home.calls::<Fetch>(&aqua).await;
    let cards = home.sanctum.cards();
    let refused = cards.asks(&call, |_tx| Err(TAKEN)).await;
    assert_eq!(refused, Err(TAKEN));
    assert_eq!(cards.asks(&call, |_tx| Ok(None)).await, Ok(None));
    assert!(home.waiting(&me).await.is_empty());

    let card = home.looks(&call, what()).await.card();
    assert_eq!(home.looks(&call, what()).await, Came::Asked(card));
    answer(home.says(&me, card, "allow_once").await);
    for _ in 0..3 {
        assert_eq!(home.looks(&call, what()).await, Came::Done);
    }
    assert_eq!(testing::card_state(&home.sanctum, card).await, "settled");
    assert_eq!(home.does(&call, what()).await, Came::Done);
    assert_eq!(testing::card_state(&home.sanctum, card).await, "spent");
    home.looks(&call, what()).await.card();
    // A person's own call is looked at by nobody.
    let mine = home.calls::<Fetch>(&me).await;
    let asked = home.sanctum.cards().asks(&mine, |_tx| Err(TAKEN)).await;
    assert_eq!(asked, Ok(None));
}

const TAKEN: Refusal = Refusal::new(
    Class::Conflict,
    prima::Reason::new("taken"),
    "Something is there.",
);

/// An operation that asks nobody has no way to ask, and one is asked about as
/// itself and as no other.
#[tokio::test]
async fn what_asks_nobody_raises_no_card() {
    let home = home();
    let me = home.alice().await;
    let aqua = home.step_of(person_of(&me), 1);
    let looked = home.done_by::<Look>(&aqua, about("r:local.http", "2.0.4"));
    let nobody = Came::Refused("operation_asks_nobody".to_owned());
    assert_eq!(looked.await, nobody);
    // Nor is what is asked each time asked about as what could be allowed for
    // good.
    for what in [
        storing("data/a", StorageAction::Write, "data/a"),
        moving("data/a", "data/b", ["data/a", "data/b"]),
    ] {
        assert_eq!(home.done_by::<Discard>(&aqua, what).await, nobody);
    }
    let line = |operation: &str, on: &str| Line {
        by: Actor::Turn {
            id: TurnId::mint(1, [1; 10]),
            person: person_of(&me),
        },
        fence: Generation::FIRST,
        number: 1,
        code: Code::whole(Digest::of(b"aqua")),
        entry: None,
        digest: Digest::of(b"it"),
        kind: LineKind::Operation {
            operation: OpName::parse(operation).unwrap(),
            on: on.to_owned(),
            called: None,
            entry: EntryRef::parse(on).ok(),
            registry: None,
            elsewhere: false,
        },
        facts: Vec::new(),
        until: None,
    };
    for (operation, on, refused) in [
        ("test.look", "r:local.http", "operation_not_asked_about"),
        ("test.probe", "r:local.http", "operation_not_asked_about"),
        ("nothing.here", "r:local.http", "operation_not_asked_about"),
        ("test.fetch", "", "line_not_shown"),
        ("test.fetch", "r:local\u{202e}.http", "line_not_shown"),
    ] {
        let checked = home.checks(line(operation, on)).await;
        let Checked::Refused(why) = checked else {
            panic!("{operation} was decided")
        };
        assert_eq!(why.reason.as_str(), refused, "{operation} on {on:?}");
    }
    // A run asks no home's operation: it calls what its manifest names.
    let of_a_run = Line {
        kind: line("test.fetch", "r:local.http").kind,
        ..http(RunId::mint(1, [1; 10]), person_of(&me), 1, "code")
    };
    let checked = home.checks(of_a_run).await;
    assert!(
        matches!(checked, Checked::Refused(why) if why.reason.as_str() == "line_without_asker")
    );
    assert!(home.waiting(&me).await.is_empty());
}

/// What a turn is let ask a registry goes with the credential its person was
/// shown, for that one call of it and from the commit that allowed it on.
#[tokio::test]
async fn a_turn_asks_a_registry_only_with_what_its_person_allowed() {
    let home = home();
    let me = home.alice().await;
    for (name, entry) in [("ghcr", KEY), ("another", OTHER)] {
        home.stores(&me, a_key(name, "registry", entry, 1)).await;
    }
    let aqua = home.step_of(person_of(&me), 1);
    let what = |entry: &str| from_registry("r:acme.http", "2.0.4", AT, entry);
    let not_theirs = || Err("registry_not_its_person".to_owned());

    let call = home.calls::<Fetch>(&aqua).await;
    assert_eq!(home.goes_out(&call, KEY).await, not_theirs());
    let card = home.does(&call, what(KEY)).await.card();
    let shown = home.card(&me, card).await;
    let expected = [
        ("Asked by", "Your Aqua"),
        ("Entry", "r:acme.http"),
        ("Registry", AT),
        ("Credential", "ghcr"),
        ("Version", "2.0.4"),
        (
            "Always allow covers",
            "Get this with the credential “ghcr”: r:acme.http at https://registry.example",
        ),
        ("Always allow counts for", CREW_TOO),
    ];
    assert_eq!(facts(&shown), expected);
    // Asked, it goes nowhere, and allowed not before it is done.
    assert_eq!(home.goes_out(&call, KEY).await, not_theirs());
    answer(home.says(&me, card, "allow_once").await);
    assert_eq!(home.goes_out(&call, KEY).await, not_theirs());
    assert_eq!(home.looks(&call, what(KEY)).await, Came::Done);
    assert_eq!(home.goes_out(&call, KEY).await, not_theirs());
    assert_eq!(home.does(&call, what(KEY)).await, Came::Done);
    for _ in 0..3 {
        assert_eq!(home.goes_out(&call, KEY).await, Ok(()));
    }
    // With that credential and no other, and no other call of the turn's.
    assert_eq!(home.goes_out(&call, OTHER).await, not_theirs());
    let next = home.calls::<Fetch>(&aqua).await;
    assert_eq!(home.goes_out(&next, KEY).await, not_theirs());
    // Its person needs no leave, and a run has none.
    let mine = home.calls::<Fetch>(&me).await;
    assert_eq!(home.goes_out(&mine, KEY).await, Ok(()));

    // Replaced after it was let out, it is another: what is on its way asks
    // for nothing more with it.
    home.stores(&me, a_key("ghcr", "registry", KEY, 2)).await;
    let changed = || Err("revision_not_next".to_owned());
    assert_eq!(home.goes_out(&call, KEY).await, changed());
    // And a yes that was not used yet is asked for anew.
    let card = home.does(&next, what(KEY)).await.card();
    answer(home.says(&me, card, "allow_once").await);
    home.stores(&me, a_key("ghcr", "registry", KEY, 3)).await;
    let again = home.does(&next, what(KEY)).await.card();
    assert_ne!(again, card);
    answer(home.says(&me, again, "allow_once").await);
    assert_eq!(home.does(&next, what(KEY)).await, Came::Done);

    // Allowed for good, it is so of that registry with that credential.
    let card = home.does(&next, what(KEY)).await.card();
    answer(home.says(&me, card, "allow_always").await);
    assert_eq!(home.does(&next, what(KEY)).await, Came::Done);
    home.done_by::<Fetch>(&aqua, what(OTHER)).await.card();
    let elsewhere = from_registry("r:acme.http", "2.0.4", "https://other.example", KEY);
    home.done_by::<Fetch>(&aqua, elsewhere).await.card();
    // A step that is over asks nothing more of anyone.
    home.open.turns.lock().unwrap().clear();
    let over = home.goes_out(&next, KEY).await;
    assert_eq!(over, Err("execution_superseded".to_owned()));
    // What is kept for no registry goes to none.
    let aqua = home.step_of(person_of(&me), 1);
    home.stores(&me, a_key("a key", "api_key", BOT, 1)).await;
    let no = Came::Refused("registry_credential_gone".to_owned());
    assert_eq!(home.done_by::<Fetch>(&aqua, what(BOT)).await, no);
}

/// What was allowed for good with a credential and what was without one are
/// two answers, and their person reads which is which where they take one
/// back.
#[tokio::test]
async fn a_registrys_standing_answers_say_what_goes_with_each() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("ghcr", "registry", KEY, 1)).await;
    let aqua = home.step_of(person_of(&me), 1);
    // As long as each may be, and past what is shown of an answer.
    let (on, at) = (
        format!("r:acme.{}", "h".repeat(170)),
        format!("https://{}.example", "a.".repeat(60) + "registry"),
    );
    let with = || from_registry(&on, "2.0.4", &at, KEY);
    let bare = || About {
        what: Doing::Operation {
            on: on.clone(),
            called: None,
            entry: EntryRef::parse(&on).ok(),
            registry: Some(Registry {
                address: at.clone(),
                credential: None,
            }),
            elsewhere: false,
        },
        ..about(&on, "2.0.4")
    };
    for what in [with(), bare()] {
        let card = home.done_by::<Fetch>(&aqua, what).await.card();
        answer(home.says(&me, card, "allow_always").await);
    }
    let abouts = home.abouts(&me).await;
    let [credential, none] = &abouts[..] else {
        panic!("two answers")
    };
    assert!(credential.starts_with("Get this with the credential “ghcr”: r:acme.hhh"));
    assert!(none.starts_with("Get this without a credential: r:acme.hhh"));
    let (credential, none) = (credential.clone(), none.clone());
    // The call that goes out bare is let out so, and with none that is kept.
    let call = home.calls::<Fetch>(&aqua).await;
    assert_eq!(home.does(&call, bare()).await, Came::Done);
    let (cards, asks) = (home.sanctum.cards(), call.clone());
    let store = home.sanctum.store();
    let out = store.read(move |tx| cards.registry_bare(tx, &asks));
    out.await.unwrap();
    assert!(home.goes_out(&call, KEY).await.is_err());

    let stands = home.stands(&me).await;
    let of_none = stands.iter().find(|it| it["about"] == *none).unwrap();
    answer(home.forget(&me, of_none["answer"].as_str().unwrap()).await);
    assert_eq!(home.abouts(&me).await, [credential]);
    assert_eq!(home.done_by::<Fetch>(&aqua, with()).await, Came::Done);
    home.done_by::<Fetch>(&aqua, bare()).await.card();
}

/// Having a file somewhere else is writing at both places: it is allowed
/// where both are, an answer for good is one to each, and a no to either is
/// a no to it.
#[tokio::test]
async fn a_move_is_allowed_where_both_its_places_are() {
    let home = home();
    let me = home.alice().await;
    let aqua = home.step_of(person_of(&me), 1);
    let write = |path: &str, folder: &str| storing(path, StorageAction::Write, folder);
    let moves =
        |path: &str, to: &str, folders| home.done_by::<Fetch>(&aqua, moving(path, to, folders));

    // Notes may be written for good, and nothing else.
    let card = home
        .done_by::<Fetch>(&aqua, write("data/notes/a", "data/notes/"))
        .await
        .card();
    answer(home.says(&me, card, "allow_always").await);
    let within = moves("data/notes/a", "data/notes/b", ["data/notes/"; 2]).await;
    assert_eq!(within, Came::Done);
    let below = ["data/notes/", "data/notes/old/"];
    let below = moves("data/notes/a", "data/notes/old/a", below).await;
    assert_eq!(below, Came::Done);
    // Out of there and into it are each another place's too.
    let out = || moves("data/notes/a", "data/b/a", ["data/notes/", "data/b/"]);
    let card = out().await.card();
    moves("data/b/a", "data/notes/c", ["data/b/", "data/notes/"])
        .await
        .card();
    let shown = home.card(&me, card).await;
    assert_eq!(
        (&*shown.title, shown.line),
        ("Move a file", Some(CardLine::Storage))
    );
    let expected = [
        ("Asked by", "Your Aqua"),
        ("From", "data/notes/a"),
        ("To", "data/b/a"),
        (
            "Always allow covers",
            "Write anything in data/notes/ and its subfolders",
        ),
        (
            "Always allow covers",
            "Write anything in data/b/ and its subfolders",
        ),
        ("Always allow counts for", CREW_TOO),
    ];
    assert_eq!(facts(&shown), expected);
    answer(home.says(&me, card, "allow_always").await);
    assert_eq!(
        home.abouts(&me).await,
        [
            "Write anything in data/b/ and its subfolders",
            "Write anything in data/notes/ and its subfolders"
        ]
    );
    assert_eq!(out().await, Came::Done);
    let new = home.done_by::<Fetch>(&aqua, write("data/b/new", "data/b/"));
    assert_eq!(new.await, Came::Done);

    // A folder is moved as itself.
    let folder = ["data/c/", "data/d/"];
    let card = moves("data/c/", "data/d/", folder).await.card();
    assert_eq!(home.card(&me, card).await.title, "Move a folder");
    answer(home.says(&me, card, "allow_once").await);
    assert_eq!(moves("data/c/", "data/d/", folder).await, Came::Done);

    // One of the two is taken back.
    let stands = home.stands(&me).await;
    let of_b = stands
        .iter()
        .find(|it| it["about"] == "Write anything in data/b/ and its subfolders")
        .unwrap();
    answer(home.forget(&me, of_b["answer"].as_str().unwrap()).await);
    assert_eq!(within_notes(&home, &aqua).await, Came::Done);
    out().await.card();
    // Each place is one its own folder covers, and is shown as it is.
    let undeclared = Came::Refused("path_undeclared".to_owned());
    let elsewhere = moves("data/b/a", "data/e/a", ["data/b/", "data/b/"]);
    assert_eq!(elsewhere.await, undeclared);
    let hidden = moves("data/b/a", "data/b/../a", ["data/b/", "data/b/"]);
    assert_eq!(hidden.await, Came::Refused("line_not_shown".to_owned()));
}

async fn within_notes(home: &Home, aqua: &Caller) -> Came {
    let within = moving("data/notes/x", "data/notes/y", ["data/notes/"; 2]);
    home.done_by::<Fetch>(aqua, within).await
}
