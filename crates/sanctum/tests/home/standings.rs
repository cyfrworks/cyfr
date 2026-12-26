// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What acts for a person who is not there: keys, chats and what others keep
//! an id of.

use arca::{AthanorGrant, WriteTx};
use prima::teller::CredentialKind;
use sanctum::authority::{EFFECTS, StandingKind, tables};
use sanctum::ops::{ChannelRevoke, ChannelUpdate, KeyCreate, KeyHandlers, KeyList, KeyRevoke};
use sanctum::testing::StandingFacts;
use sanctum::{Ceiling, STANDING_CHANGED, Standings};

use super::heard::Owed;
use super::*;

/// Something of the home's own, which only its administrator is asked for
/// and which any class of caller may ask.
pub(super) struct Administer;

impl Operation for Administer {
    const NAME: OpName = OpName::declared("test.administer");
    const DECL: &'static OpDecl = &{
        let mut decl = declared(Self::NAME, Effect::Write, &[Plane::External], None);
        decl.scope = ScopeClass::Home;
        decl
    };
    type Args = ProbeArgs;
    type Answer = ();

    fn thread(_args: &ProbeArgs) -> Option<ThreadRef> {
        None
    }
}

/// Makes one call of an operation Sanctum answers itself.
macro_rules! call {
    ($home:expr, $caller:expr, $op:ty, $handlers:ident :: $method:ident, $raw:expr) => {{
        let owner = $home.sanctum.clone();
        let gate = $home.sanctum.gate();
        gate.answer::<$op>(
            $caller,
            $raw,
            move |call| Box::pin(async move { $handlers::$method(&*owner, call).await }),
            sanctum::unrepeatable,
        )
        .await
    }};
}

type Why = (Class, String);

fn short(why: Refusal) -> Why {
    (why.class, why.reason.as_str().to_owned())
}

/// The refusal of whoever is nobody, or acts by what does not.
fn nobody() -> Why {
    (Class::Unauthenticated, "not_signed_in".to_owned())
}

impl Home {
    /// What `ask` comes to in `person`'s own athanor, in one transaction.
    pub(super) async fn own<T: Send + 'static>(
        &self,
        person: PersonId,
        ask: impl for<'x> FnOnce(&WriteTx<'x>, &Standings, &AthanorGrant<'x>) -> Result<T, Refusal>
        + Send
        + 'static,
    ) -> Result<T, Why> {
        let run = RunId::mint(1, [0xee; 10]);
        self.open.runs.lock().unwrap().insert((run, 1));
        let claim = Execution::Run {
            run,
            attempt: Generation::FIRST,
        };
        let sanctum = self.sanctum.clone();
        let asked = self.sanctum.store().write(Lane::Normal, move |tx| {
            let grant = sanctum.enter_execution(tx, person, claim, None)?;
            ask(tx, &sanctum.standings(), &grant)
        });
        asked.await.map_err(short)
    }

    pub(super) async fn mints(&self, person: PersonId, kind: StandingKind) -> StandingId {
        let effects = EFFECTS.to_vec();
        let made = self.own(person, move |tx, standings, me| {
            standings.mint(tx, me, Ceiling { kind, effects })
        });
        made.await.unwrap()
    }

    pub(super) async fn suspends(&self, person: PersonId, id: StandingId) -> Result<(), Why> {
        self.own(person, move |tx, standings, me| {
            standings.suspend(tx, me, id)
        })
        .await
    }

    async fn gives_back(&self, person: PersonId, id: StandingId) -> Result<(), Why> {
        self.own(person, move |tx, standings, me| {
            standings.reenable(tx, me, id, None)
        })
        .await
    }

    async fn ends(&self, person: PersonId, id: StandingId) -> Result<(), Why> {
        self.own(person, move |tx, standings, me| {
            standings.revoke(tx, me, id)
        })
        .await
    }

    /// Gives `id` back under a signature of Alice's, used up in the same
    /// transaction.
    async fn gives_back_signed(&self, me: &Caller, id: StandingId) -> Result<(), Why> {
        let args = json!({ "said": id.to_string() });
        let gate = self.sanctum.gate();
        let card = asked(done::<Remove>(gate, me, raw(args.clone())).await);
        answer(self.signs(me, &alice(), card).await);
        let call = gate.admit::<Remove>(me, with(card, args)).await.unwrap();
        let standings = self.sanctum.standings();
        let given = self.sanctum.store().write(Lane::Normal, move |tx| {
            let grant = call.enter(tx)?;
            let signed = call.consume_confirmation(tx)?;
            standings.reenable(tx, &grant, id, Some(signed))
        });
        given.await.map_err(short)
    }

    async fn facts(&self, id: StandingId) -> StandingFacts {
        testing::standing(&self.sanctum, id).await.unwrap()
    }

    /// Whether `id` acts, whose it is, and what it does at most, as whoever
    /// claims work for it finds in its own transaction.
    async fn held(&self, id: StandingId) -> Result<(PersonId, Ceiling, prima::ScopeId), Refusal> {
        let standings = self.sanctum.standings();
        let held = self.sanctum.store().write(Lane::Normal, move |tx| {
            let live = standings.hold(tx, id)?;
            let own = ScopedRead::scope(&arca::Tx::read_athanor(tx, live.grant()));
            Ok::<_, Refusal>((live.person(), live.ceiling().clone(), own))
        });
        held.await
    }

    /// Makes a key under a confirmation of its own, and answers it with its
    /// token.
    async fn makes_key(&self, me: &Caller, label: &str, may: &[&str]) -> (StandingId, String) {
        let args = json!({ "label": label, "may": may });
        let card = asked(call!(
            self,
            me,
            KeyCreate,
            KeyHandlers::create,
            raw(args.clone())
        ));
        answer(self.signs(me, &alice(), card).await);
        let made = answer(call!(
            self,
            me,
            KeyCreate,
            KeyHandlers::create,
            with(card, args)
        ));
        let made = &made["created"];
        (
            serde_json::from_value(made["key"].clone()).unwrap(),
            made["token"].as_str().unwrap().to_owned(),
        )
    }

    async fn by_key(&self, token: &str) -> Result<Caller, Refusal> {
        let token = Secret::new(token.to_owned());
        let standings = self.sanctum.standings();
        standings.key(&token, Ingress::Loopback).await
    }

    async fn revokes_key(&self, caller: &Caller, key: StandingId) -> Outcome {
        call!(
            self,
            caller,
            KeyRevoke,
            KeyHandlers::revoke,
            raw(json!({ "key": key }))
        )
    }

    async fn keys(&self, caller: &Caller) -> Vec<Value> {
        let listed = answer(call!(
            self,
            caller,
            KeyList,
            KeyHandlers::list,
            raw(json!({}))
        ));
        listed["keys"]["keys"].as_array().unwrap().clone()
    }

    async fn updates(&self, caller: &Caller, args: Value) -> Outcome {
        call!(
            self,
            caller,
            ChannelUpdate,
            ChannelHandlers::update,
            raw(args)
        )
    }

    async fn lets_go(&self, caller: &Caller, channel: StandingId) -> Outcome {
        let args = json!({ "channel": channel });
        call!(
            self,
            caller,
            ChannelRevoke,
            ChannelHandlers::revoke,
            raw(args)
        )
    }

    /// Alice with her bot in her vault, which no teller sealed: a test that
    /// asks whether the bot's token is attached stores one of its own.
    async fn with_a_bot(&self) -> Caller {
        let me = self.alice().await;
        let (bot, chat) = (EntryId::parse(BOT).unwrap(), CredentialKind::Chat);
        testing::stores(&self.sanctum, person_of(&me), bot, chat, true).await;
        me
    }

    pub(super) fn has_room(&self, room: bool) {
        let store = self.sanctum.store();
        self.clock
            .leave_free(if room { 4 * arca::testkit::MARK } else { 0 });
        arca::testkit::look_at_disk(store);
        let expected = if room {
            arca::ReserveState::Ok
        } else {
            arca::ReserveState::Depleted
        };
        assert_eq!(store.reserve(), expected);
    }
}

/// Of the kinds a domain keeps, each from its making to its end: every move
/// raises its row's revision and ends what it started, and everything else
/// that is asked leaves the row as it was.
#[tokio::test]
async fn a_standing_is_made_paused_given_back_and_ended_by_its_person() {
    let home = home();
    let me = home.alice().await;
    let person = person_of(&me);
    let conflict = |reason: &str| Err((Class::Conflict, reason.to_owned()));
    for kind in [
        StandingKind::Schedule,
        StandingKind::Webhook,
        StandingKind::Feed,
    ] {
        let id = home.mints(person, kind).await;
        let mut expected = StandingFacts {
            ceiling: Ceiling {
                kind,
                effects: tables().effects(kind),
            },
            state: "active",
            reason: None,
            signing: None,
            rev: 1,
        };
        assert_eq!(home.facts(id).await, expected);
        let mut started = home.sanctum.watch_execution(person, Some(id));
        let mut standing = home
            .sanctum
            .store()
            .signal(Head::of(sanctum::STANDING_CHANGED));

        // Each step, what it answers, and where the standing is then. A row
        // that is moved is another revision, and one that is not is left
        // as it was.
        enum Step {
            Pause,
            GiveBack,
            Signed,
            Restore,
            End,
        }
        let steps = [
            (Step::GiveBack, Ok(()), "active", None, false),
            (Step::Pause, Ok(()), "suspended", Some("paused"), true),
            (Step::Pause, Ok(()), "suspended", Some("paused"), false),
            (Step::GiveBack, Ok(()), "active", None, true),
            (Step::Pause, Ok(()), "suspended", Some("paused"), true),
            // A restore's suspension takes the place of its person's own.
            (Step::Restore, Ok(()), "suspended", Some("restore"), true),
            (
                Step::GiveBack,
                Err((Class::Forbidden, "standing_needs_confirmation".to_owned())),
                "suspended",
                Some("restore"),
                false,
            ),
            (
                Step::Pause,
                conflict("standing_not_moved"),
                "suspended",
                Some("restore"),
                false,
            ),
            (Step::Signed, Ok(()), "active", None, true),
            (Step::Restore, Ok(()), "suspended", Some("restore"), true),
            (Step::End, Ok(()), "revoked", None, true),
            (Step::End, Ok(()), "revoked", None, false),
            (Step::Restore, Ok(()), "revoked", None, false),
            (
                Step::Pause,
                conflict("standing_not_moved"),
                "revoked",
                None,
                false,
            ),
            (
                Step::GiveBack,
                conflict("standing_not_moved"),
                "revoked",
                None,
                false,
            ),
            (
                Step::Signed,
                conflict("standing_not_moved"),
                "revoked",
                None,
                false,
            ),
        ];
        for (nth, (step, answers, state, reason, moves)) in steps.into_iter().enumerate() {
            standing.borrow_and_update();
            let answered = match step {
                Step::Pause => home.suspends(person, id).await,
                Step::GiveBack => home.gives_back(person, id).await,
                Step::Signed => home.gives_back_signed(&me, id).await,
                Step::End => home.ends(person, id).await,
                Step::Restore => {
                    testing::suspend_all(&home.sanctum, person, "restore").await;
                    Ok(())
                }
            };
            assert_eq!(answered, answers, "{kind:?} {nth}");
            expected.state = state;
            expected.reason = reason.map(str::to_owned);
            expected.rev += u64::from(moves);
            assert_eq!(home.facts(id).await, expected, "{kind:?} {nth}");
            assert_eq!(home.held(id).await.is_ok(), state == "active");
            // What it started ends with every move, and whoever watches the
            // rights of the home is told of each.
            assert_eq!(started.is_cancelled(), moves, "{kind:?} {nth}");
            assert_eq!(standing.has_changed().unwrap(), moves, "{kind:?} {nth}");
            started = home.sanctum.watch_execution(person, Some(id));
        }
    }
}

/// A key and a chat are made by what their person signs for. Nobody else's
/// standing is there to be touched, and theirs is refused as one that never
/// was.
#[tokio::test]
async fn a_standing_is_its_own_persons_alone() {
    let home = home();
    let me = person_of(&home.alice().await);
    let other = testing::neighbour(&home.sanctum, 1).await;
    for kind in [StandingKind::Key, StandingKind::Channel] {
        let made = home.own(me, move |tx, standings, me| {
            let effects = vec![Effect::Read];
            standings.mint(tx, me, Ceiling { kind, effects })
        });
        let refused = (
            Class::InvalidArgument,
            "standing_made_by_its_own_operation".to_owned(),
        );
        assert_eq!(made.await, Err(refused));
    }
    let id = home.mints(me, StandingKind::Webhook).await;
    let before = home.facts(id).await;
    let entry = EntryId::mint(1, [7; 10]);
    let signs = CredentialKind::Signing;
    testing::stores(&home.sanctum, other, entry, signs, true).await;
    let not_found = Err((Class::NotFound, "standing_not_found".to_owned()));
    for id in [id, StandingId::mint(1, [9; 10])] {
        assert_eq!(home.suspends(other, id).await, not_found);
        assert_eq!(home.gives_back(other, id).await, not_found);
        assert_eq!(home.ends(other, id).await, not_found);
        let bound = home.own(other, move |tx, standings, owner| {
            standings.sign_with(tx, owner, id, entry)
        });
        assert_eq!(bound.await, not_found);
    }
    assert_eq!(home.facts(id).await, before);
    assert_eq!(home.held(id).await.unwrap().0, me);
}

/// Whoever claims work for a standing is handed its person, the most it
/// does and its person's own rows, or one refusal that says nothing of why.
#[tokio::test]
async fn a_standing_is_held_for_nobody_once_it_or_its_person_acts_no_more() {
    let one = home();
    let me = one.alice().await;
    let person = person_of(&me);
    let never = one.held(StandingId::mint(1, [9; 10])).await.unwrap_err();
    assert_eq!(
        (short(never.clone()), never.stage),
        (nobody(), Stage::Whose)
    );

    let (key, _) = one.makes_key(&me, "ci", &["write", "read"]).await;
    let schedule = one.mints(person, StandingKind::Schedule).await;
    let (holder, ceiling, scope) = one.held(key).await.unwrap();
    assert_eq!(holder, person);
    let chosen = Ceiling {
        kind: StandingKind::Key,
        effects: vec![Effect::Read, Effect::Write],
    };
    assert_eq!(ceiling, chosen);
    let (_, ceiling, own) = one.held(schedule).await.unwrap();
    let nothing = Ceiling {
        kind: StandingKind::Schedule,
        effects: Vec::new(),
    };
    assert_eq!((ceiling, own), (nothing, scope));

    // Paused, ended, or its person's place gone: one refusal.
    one.suspends(person, schedule).await.unwrap();
    assert_eq!(one.held(schedule).await, Err(never.clone()));
    one.gives_back(person, schedule).await.unwrap();
    assert!(one.held(schedule).await.is_ok());
    one.ends(person, schedule).await.unwrap();
    assert_eq!(one.held(schedule).await, Err(never.clone()));
    testing::deny(&one.sanctum, person).await;
    assert_eq!(one.held(key).await, Err(never.clone()));

    let another = home();
    let person = person_of(&another.alice().await);
    let feed = another.mints(person, StandingKind::Feed).await;
    assert!(another.held(feed).await.is_ok());
    testing::archive(&another.sanctum, person).await;
    assert_eq!(another.held(feed).await, Err(never));
}

/// What takes a person's place away suspends all that acts for them at
/// once, and none of anyone else's.
#[tokio::test]
async fn every_standing_of_a_person_is_suspended_with_their_place() {
    let reasons = ["person_denied", "athanor_archived", "restore"];
    for reason in reasons {
        let home = home();
        let me = home.with_a_bot().await;
        let person = person_of(&me);
        let other = testing::neighbour(&home.sanctum, 1).await;
        let theirs = home.mints(other, StandingKind::Feed).await;
        let (key, token) = home.makes_key(&me, "ci", &["read"]).await;
        let paused = home.mints(person, StandingKind::Schedule).await;
        home.suspends(person, paused).await.unwrap();
        let ended = home.mints(person, StandingKind::Webhook).await;
        home.ends(person, ended).await.unwrap();
        let (waiting, code) = home.pairs(&me).await;
        let all = [key, paused, ended, waiting, theirs];
        let watched = all.map(|id| home.sanctum.watch_execution(person, Some(id)));

        testing::suspend_all(&home.sanctum, person, reason).await;
        let restored = reason == "restore";
        let mut found = Vec::new();
        for id in all {
            let facts = home.facts(id).await;
            found.push((facts.state, facts.reason, facts.rev));
        }
        let now = |kept: &str| Some(if restored { reason } else { kept }.to_owned());
        let expected = [
            ("suspended", Some(reason.to_owned()), 2),
            ("suspended", now("paused"), 2 + u64::from(restored)),
            ("revoked", None, 2),
            ("suspended", now("unpaired"), 1 + u64::from(restored)),
            ("active", None, 1),
        ];
        assert_eq!(found, expected, "{reason}");
        assert_eq!(
            cancelled(&watched),
            [true, restored, false, restored, false]
        );
        assert_eq!(
            home.by_key(&token).await.map(drop).map_err(short),
            Err(nobody())
        );
        // The code that was on its way to a chat pairs nothing any more.
        assert_eq!(home.carried().await, []);
        assert!(home.redeems(&code).await.is_err());

        // What a restore suspended is signed for. What was suspended with
        // its person's place is theirs to give back, and acts for nobody
        // until they do.
        let not_so = Err((Class::Conflict, "standing_not_given_back".to_owned()));
        if restored {
            let signed_for = (Class::Forbidden, "standing_needs_confirmation".to_owned());
            assert_eq!(home.gives_back(person, key).await, Err(signed_for));
            assert_eq!(home.gives_back_signed(&me, key).await, Ok(()));
        } else {
            assert_eq!(home.gives_back(person, key).await, Ok(()));
        }
        assert!(home.by_key(&token).await.is_ok());
        // Nor does a chat that never sent its code act by being given back.
        assert!(home.gives_back(person, waiting).await.is_err());
        assert_eq!(home.gives_back_signed(&me, waiting).await, not_so);
    }
}

/// The key's own text is in the answer that makes it and nowhere else.
#[tokio::test]
async fn a_keys_token_is_said_once_and_kept_as_a_hash() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let args = json!({ "label": "ci", "may": ["write", "read", "write"] });
    let ask = async |card: Option<CardId>| {
        let raw = RawCall {
            idem: Some("key-1".to_owned()),
            confirmation: card,
            ..raw(args.clone())
        };
        call!(home, &me, KeyCreate, KeyHandlers::create, raw)
    };
    // It is made under a signature, whose card says what the key may do.
    let card = asked(ask(None).await);
    let shown = home.card(&me, card).await;
    assert_eq!(shown.title, "Make a key");
    let facts = shown.facts.iter();
    let facts: Vec<_> = facts.map(|it| (&*it.label, &*it.value)).collect();
    assert_eq!(
        facts,
        [("Name", "ci"), ("What it may do", "write, read, write")]
    );
    answer(home.signs(&me, &alice(), card).await);
    let made = answer(ask(Some(card)).await);
    let made = made["created"].as_object().unwrap();
    let (key, token) = (made["key"].clone(), made["token"].as_str().unwrap());
    assert_eq!(made.len(), 2);
    assert_eq!(prima::b64::decode_url(token).unwrap().len(), 32);

    // The same call again is refused, and is not told the key.
    assert_eq!(
        why(ask(Some(card)).await),
        at(Class::Conflict, "already_answered", Stage::Once)
    );
    // Nor does its signature make a second.
    let again = call!(
        home,
        &me,
        KeyCreate,
        KeyHandlers::create,
        with(card, args.clone())
    );
    assert_eq!(
        why(again),
        at(Class::Conflict, "confirmation_used", Stage::Handler)
    );
    assert!(!home.keeps(token));
    assert!(home.keeps(&Digest::of(token.as_bytes()).to_string()));

    let listed = json!({
        "key": key, "label": "ci", "made_at": home.clock.now().0, "may": ["read", "write"],
        "state": "active",
    });
    assert_eq!(home.keys(&me).await, [listed]);
    // Another is another, whatever it is called.
    let (other, another) = home.makes_key(&me, "ci", &["read"]).await;
    assert_ne!(serde_json::to_value(other).unwrap(), key);
    assert_ne!(another, token);
}

/// A key does what its person chose for it, and nothing above that.
#[tokio::test]
async fn a_key_admits_its_person_within_the_effects_they_chose() {
    let home = home();
    let me = home.alice().await;
    let gate = home.sanctum.gate();
    let above = at(Class::Forbidden, "above_ceiling", Stage::May);
    let nothing = || raw(json!({}));
    let words = ["read", "write", "execute", "destructive", "external"];
    let mut wanted: Vec<Vec<&str>> = words.iter().map(|word| vec![*word]).collect();
    wanted.push(words.to_vec());
    for may in wanted {
        let (key, token) = home.makes_key(&me, "ci", &may).await;
        let caller = home.by_key(&token).await.unwrap();
        assert_eq!(caller.person(), me.person());
        assert_eq!(caller.standing(), Some(key));
        let Caller::Standing(standing) = &caller else {
            panic!("a key is a standing")
        };
        assert_eq!(standing.ingress(), Some(Ingress::Loopback));

        let read = call!(home, &caller, KeyList, KeyHandlers::list, nothing());
        let wrote = home.probe(&caller, nothing()).await;
        let ran = done::<Start>(gate, &caller, nothing()).await;
        let ended = home
            .revokes_key(&caller, StandingId::mint(1, [9; 10]))
            .await;
        // What it ends is not there, which it is told only where it may end
        // anything.
        let ended = match why(ended) {
            refused if refused == at(Class::NotFound, "key_not_found", Stage::Handler) => {
                Ok(Vec::new())
            }
            refused => Err(refused),
        };
        let answered = [
            (
                "read",
                read.map(|_| Vec::<u8>::new()).map_err(|it| why(Err(it))),
            ),
            (
                "write",
                wrote.map(|_| Vec::new()).map_err(|it| why(Err(it))),
            ),
            (
                "execute",
                ran.map(|_| Vec::new()).map_err(|it| why(Err(it))),
            ),
            ("destructive", ended),
        ];
        for (effect, answered) in answered {
            let expected = if may.contains(&effect) {
                Ok(Vec::new())
            } else {
                Err(above.clone())
            };
            assert_eq!(answered, expected, "{effect} of {may:?}");
        }
        // It reads its person's cards where it reads.
        let subject = RawSubject(serde_json::value::to_raw_value(&json!({})).unwrap().into());
        let opened = gate.open::<SystemCards>(&caller, subject).await;
        let opened = opened.map(drop).map_err(short);
        let refused = Err((Class::Forbidden, "above_ceiling".to_owned()));
        let reads = may.contains(&"read");
        assert_eq!(opened, if reads { Ok(()) } else { refused });

        // Its person administers this home, and by a key they do not.
        assert!(done::<Administer>(gate, &me, nothing()).await.is_ok());
        assert_eq!(
            why(done::<Administer>(gate, &caller, nothing()).await),
            above
        );
        // What only a person asks for is not asked by one, whatever it may.
        let args = json!({ "label": "ci", "may": ["read"] });
        let refused = call!(home, &caller, KeyCreate, KeyHandlers::create, raw(args));
        let not_so = at(Class::Forbidden, "caller_not_allowed", Stage::Who);
        assert_eq!(why(refused), not_so);
    }
    let refused = home.revokes_key(&me, StandingId::mint(1, [9; 10])).await;
    let not_found = at(Class::NotFound, "key_not_found", Stage::Handler);
    assert_eq!(why(refused), not_found);
}

/// Whoever presents no key that acts is nobody, and is told no more: one
/// refusal, whole, for a text that is no key, a key nobody has, one that is
/// suspended or ended, and one whose person is let in no more.
#[tokio::test]
async fn every_key_that_does_not_act_is_refused_alike() {
    let home = home();
    let me = home.alice().await;
    let person = person_of(&me);
    let unknown = home.by_key(&"A".repeat(43)).await.map(drop).unwrap_err();
    assert_eq!(short(unknown.clone()), nobody());
    for text in ["", "not a key", &"x".repeat(4096), &person.to_string()] {
        assert_eq!(home.by_key(text).await.map(drop), Err(unknown.clone()));
    }

    // Nor is anyone a standing that never was.
    let gone = at(Class::Unauthenticated, "not_signed_in", Stage::Whose);
    let never = testing::channel(StandingId::mint(1, [9; 10]), person);
    assert_eq!(why(home.probe(&never, raw(json!({}))).await), gone);

    let (paused, token) = home.makes_key(&me, "paused", &["read"]).await;
    let caller = home.by_key(&token).await.unwrap();
    home.suspends(person, paused).await.unwrap();
    assert_eq!(home.by_key(&token).await.map(drop), Err(unknown.clone()));
    // Whoever was let in by it before is no more.
    let listed = call!(home, &caller, KeyList, KeyHandlers::list, raw(json!({})));
    assert_eq!(why(listed), gone);
    home.gives_back(person, paused).await.unwrap();
    assert!(home.by_key(&token).await.is_ok());

    let (ended, token) = home.makes_key(&me, "ended", &["write"]).await;
    let caller = home.by_key(&token).await.unwrap();
    let admitted = home.sanctum.gate().admit::<Probe>(&caller, raw(json!({})));
    let admitted = Arc::new(admitted.await.unwrap());
    assert_eq!(enters(&home, &admitted).await, Ok(()));
    let revoked = answer(home.revokes_key(&me, ended).await);
    assert_eq!(revoked, json!({ "revoked": { "key": ended } }));
    assert_eq!(
        enters(&home, &admitted).await,
        Err("right_ended".to_owned())
    );
    assert_eq!(why(home.probe(&caller, raw(json!({}))).await), gone);
    assert_eq!(home.by_key(&token).await.map(drop), Err(unknown.clone()));

    let (_, token) = home.makes_key(&me, "theirs", &["read"]).await;
    assert!(home.by_key(&token).await.is_ok());
    testing::deny(&home.sanctum, person).await;
    assert_eq!(home.by_key(&token).await.map(drop), Err(unknown));
}

#[tokio::test]
async fn a_key_is_ended_for_good_by_whoever_may_and_listed_as_what_it_is() {
    let home = home();
    let me = home.with_a_bot().await;
    let person = person_of(&me);
    let (chat, code) = home.pairs(&me).await;
    home.redeems(&code).await.unwrap();
    let (first, _) = home.makes_key(&me, "first", &["read"]).await;
    let (second, token) = home
        .makes_key(&me, "second", &["read", "destructive"])
        .await;
    let by_second = home.by_key(&token).await.unwrap();

    // A chat is no key, nor is anyone else's or nobody's.
    let other = testing::neighbour(&home.sanctum, 1).await;
    testing::keys(&home.sanctum, other, 1, true).await;
    let now = home.clock.now().0;
    let theirs = StandingId::mint(now, testing::numbered(0));
    assert_eq!(home.facts(theirs).await.ceiling.kind, StandingKind::Key);
    let not_found = at(Class::NotFound, "key_not_found", Stage::Handler);
    for id in [chat, theirs, StandingId::mint(1, [9; 10])] {
        assert_eq!(why(home.revokes_key(&me, id).await), not_found);
    }
    assert_eq!(home.facts(chat).await.state, "active");
    assert_eq!(home.facts(theirs).await.state, "active");

    // A key ends another where it may, and what ended is ended again
    // without a change. A home with no room left takes it all the same.
    home.has_room(false);
    answer(home.revokes_key(&by_second, first).await);
    let ended = home.facts(first).await;
    assert_eq!((ended.state, ended.rev), ("revoked", 2));
    answer(home.revokes_key(&me, first).await);
    assert_eq!(home.facts(first).await, ended);
    home.has_room(true);
    let listed = |state: [&str; 2]| {
        [
            json!({ "key": first, "label": "first", "made_at": now, "may": ["read"],
                "state": state[0] }),
            json!({ "key": second, "label": "second", "made_at": now,
                "may": ["read", "destructive"], "state": state[1] }),
        ]
    };
    let by_id =
        |keys: Vec<Value>| -> BTreeSet<String> { keys.iter().map(Value::to_string).collect() };
    let expected = by_id(listed(["revoked", "active"]).into());
    assert_eq!(by_id(home.keys(&by_second).await), expected);

    // Each reason a key is suspended for is said.
    for reason in ["paused", "person_denied", "athanor_archived", "restore"] {
        let (key, _) = home.makes_key(&me, reason, &["read"]).await;
        home.ends(person, second).await.unwrap();
        if reason == "paused" {
            home.suspends(person, key).await.unwrap();
        } else {
            testing::suspend_all(&home.sanctum, person, reason).await;
        }
        let keys = home.keys(&me).await;
        let said = keys.iter().find(|it| it["label"] == reason).unwrap();
        let expected = json!({
            "key": key, "label": reason, "made_at": now, "may": ["read"],
            "state": "suspended", "reason": reason,
        });
        assert_eq!(said, &expected);
    }
}

#[tokio::test]
async fn a_person_has_as_many_keys_as_one_listing_says() {
    let one = home();
    let me = one.alice().await;
    testing::keys(&one.sanctum, person_of(&me), 255, true).await;
    one.clock.advance_ms(1);
    let (last, _) = one.makes_key(&me, "the last", &["read"]).await;
    let args = json!({ "label": "one more", "may": ["read"] });
    let card = asked(call!(
        one,
        &me,
        KeyCreate,
        KeyHandlers::create,
        raw(args.clone())
    ));
    answer(one.signs(&me, &alice(), card).await);
    let full = call!(
        one,
        &me,
        KeyCreate,
        KeyHandlers::create,
        with(card, args.clone())
    );
    let too_many = at(Class::Conflict, "too_many_keys", Stage::Handler);
    assert_eq!(why(full), too_many);
    assert_eq!(one.keys(&me).await.len(), 256);
    // Once one has ended there is room, and the signature is still good.
    answer(one.revokes_key(&me, last).await);
    answer(call!(
        one,
        &me,
        KeyCreate,
        KeyHandlers::create,
        with(card, args)
    ));
    let keys = one.keys(&me).await;
    assert_eq!(keys.len(), 256);
    assert!(keys.iter().all(|key| key["state"] == "active"));

    // Those that ended are left out first to last, and none that has not.
    let another = home();
    let me = another.alice().await;
    let (first, _) = another.makes_key(&me, "still here", &["read"]).await;
    another.clock.advance_ms(1);
    testing::keys(&another.sanctum, person_of(&me), 257, false).await;
    let keys = another.keys(&me).await;
    assert_eq!(keys.len(), 256);
    assert_eq!(keys[0]["key"], json!(first));
    let labels: Vec<_> = keys[1..].iter().map(|key| key["label"].clone()).collect();
    let last: Vec<_> = (2..257).map(|nth| json!(format!("Key {nth}"))).collect();
    assert_eq!(labels, last);
}

/// A pull is its person's own call, and so is one by a key of theirs. A chat
/// of theirs makes none.
#[tokio::test]
async fn a_registry_credential_is_allowed_a_key_and_no_chat() {
    let home = home();
    let me = home.with_a_bot().await;
    home.stores(&me, a_key("ghcr", "registry", KEY, 1)).await;
    let (key, token) = home.makes_key(&me, "ci", &["write"]).await;
    let by_key = home.by_key(&token).await.unwrap();
    let allowed = async |call: Arc<Admitted<Probe>>, entry: &str| {
        let (cards, entry) = (home.sanctum.cards(), EntryId::parse(entry).unwrap());
        let store = home.sanctum.store();
        let allowed = store.read(move |tx| cards.registry(tx, &call, entry));
        allowed.await.map(drop).map_err(short)
    };
    let admitted = async || {
        let call = home.sanctum.gate().admit::<Probe>(&by_key, raw(json!({})));
        Arc::new(call.await.unwrap())
    };
    assert_eq!(allowed(admitted().await, KEY).await, Ok(()));
    let none = Err((Class::NotFound, "no_credential_fits".to_owned()));
    assert_eq!(allowed(admitted().await, BOT).await, none);

    let (_, code) = home.pairs(&me).await;
    let chat = home.redeems(&code).await.unwrap();
    let settle = json!({ "card": CardId::mint(1, [3; 10]), "revision": 0, "verdict": "deny" });
    let call = home
        .sanctum
        .gate()
        .admit::<SystemSettle>(&chat, raw(settle.clone()));
    let call = call.await.unwrap();
    let (cards, entry) = (home.sanctum.cards(), EntryId::parse(KEY).unwrap());
    let store = home.sanctum.store();
    let chats = store.read(move |tx| cards.registry(tx, &call, entry));
    let refused = (Class::Forbidden, "registry_not_its_person".to_owned());
    assert_eq!(chats.await.map(drop).map_err(short), Err(refused));

    // Once the key has ended, a call it was admitted for before is allowed
    // nothing.
    let late = admitted().await;
    answer(home.revokes_key(&me, key).await);
    let ended = Err((Class::Unauthenticated, "right_ended".to_owned()));
    assert_eq!(allowed(late, KEY).await, ended);
}

/// A key answers cards from its own surface, which denies and cancels, and a
/// chat allows once where its person had it.
#[tokio::test]
async fn a_card_is_answered_from_a_key_and_a_chat_as_each_may() {
    let home = home();
    let me = home.with_a_bot().await;
    let (channel, code) = home.pairs(&me).await;
    let chat = home.redeems(&code).await.unwrap();
    let (_, token) = home.makes_key(&me, "ci", &["read", "write"]).await;
    let key = home.by_key(&token).await.unwrap();
    let (run, person) = (RunId::mint(1, [1; 10]), person_of(&me));
    let mut number = 0;
    let mut line = async || {
        number += 1;
        let code = format!("code {number}");
        asked_card(home.checks(http(run, person, number, &code)).await)
    };
    let not_here = at(Class::Forbidden, "verdict_not_allowed_here", Stage::Handler);
    let offered = async |caller: &Caller, card| home.card(caller, card).await.verdicts;

    let card = line().await;
    assert_eq!(offered(&key, card).await, [Verdict::Deny]);
    assert_eq!(offered(&chat, card).await, [Verdict::Deny]);
    for verdict in ["allow_once", "allow_always"] {
        assert_eq!(why(home.says(&key, card, verdict).await), not_here);
        assert_eq!(why(home.says(&chat, card, verdict).await), not_here);
    }
    answer(home.says(&key, card, "deny").await);
    let confirm = asked(home.pair(&me, raw(a_pairing())).await);
    assert_eq!(offered(&key, confirm).await, [Verdict::Cancel]);
    answer(home.says(&key, confirm, "cancel").await);

    // Its person has the chat allow once: a line, and still no more of it.
    // A key gains nothing by that.
    let updated = |allow_once| json!({ "updated": { "channel": channel, "allow_once": allow_once, "paused": false } });
    let args = json!({ "channel": channel, "allow_once": true });
    assert_eq!(answer(home.updates(&me, args).await), updated(true));
    let card = line().await;
    assert_eq!(
        offered(&chat, card).await,
        [Verdict::Deny, Verdict::AllowOnce]
    );
    assert_eq!(offered(&key, card).await, [Verdict::Deny]);
    assert_eq!(why(home.says(&chat, card, "allow_always").await), not_here);
    assert_eq!(why(home.says(&key, card, "allow_once").await), not_here);
    answer(home.says(&chat, card, "allow_once").await);
    let confirm = asked(home.pair(&me, raw(a_pairing())).await);
    assert_eq!(offered(&chat, confirm).await, [Verdict::Cancel]);

    // And no more, from the moment they take it back.
    let card = line().await;
    let args = json!({ "channel": channel, "allow_once": false });
    assert_eq!(answer(home.updates(&me, args).await), updated(false));
    assert_eq!(why(home.says(&chat, card, "allow_once").await), not_here);
}

/// A chat its person paused is carried by nobody, is known to nobody and
/// answers nothing, until they have it go on.
#[tokio::test]
async fn a_paused_chat_does_nothing_until_its_person_has_it_go_on() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (channel, code) = home.pairs(&me).await;
    let not_moved = at(Class::Conflict, "standing_not_moved", Stage::Handler);
    let not_given = at(Class::Conflict, "standing_not_given_back", Stage::Handler);
    let paused = |paused: bool| json!({ "channel": channel, "paused": paused });
    let updated = |paused: bool| json!({ "updated": { "channel": channel, "allow_once": false, "paused": paused } });
    // One that still waits for its code is neither paused nor had go on.
    assert_eq!(why(home.updates(&me, paused(true)).await), not_moved);
    assert_eq!(why(home.updates(&me, paused(false)).await), not_given);
    assert_eq!(home.carried().await, [(channel, false)]);

    let chat = home.redeems(&code).await.unwrap();
    let (run, person) = (RunId::mint(1, [1; 10]), person_of(&me));
    let card = asked_card(home.checks(http(run, person, 1, "code")).await);
    let shown = home.card(&chat, card).await;
    let mut carried = home.sanctum.store().signal(sanctum::CHANNELS);
    carried.borrow_and_update();
    let started = home.sanctum.watch_execution(person, Some(channel));

    // An update gives or takes by what it says. A home with no room left
    // takes what only takes away, a pause and no more allowing once, and
    // nothing that gives, whatever it takes besides.
    home.has_room(false);
    let no_room = at(Class::Unavailable, "storage_depleted", Stage::Room);
    let widens = json!({ "channel": channel, "allow_once": true });
    let both = json!({ "channel": channel, "allow_once": true, "paused": true });
    let nothing = json!({ "channel": channel });
    for args in [paused(false), widens, both, nothing] {
        assert_eq!(why(home.updates(&me, args).await), no_room);
    }
    assert_eq!(home.facts(channel).await.state, "active");
    let takes = json!({ "channel": channel, "allow_once": false, "paused": true });
    assert_eq!(answer(home.updates(&me, takes).await), updated(true));
    home.has_room(true);
    assert_eq!(answer(home.updates(&me, paused(true)).await), updated(true));

    assert!(started.is_cancelled());
    assert!(carried.has_changed().unwrap());
    assert_eq!(home.carried().await, []);
    assert!(home.wrote(&written("2")).await.is_none());
    assert!(home.sanctum.cards().channel(channel).await.is_err());
    let args = json!({ "card": card, "revision": shown.revision, "verdict": "deny" });
    let gone = at(Class::Unauthenticated, "not_signed_in", Stage::Whose);
    assert_eq!(why(home.settle(&chat, raw(args.clone())).await), gone);
    assert_eq!(home.card(&me, card).await.revision, shown.revision);

    carried.borrow_and_update();
    assert_eq!(
        answer(home.updates(&me, paused(false)).await),
        updated(false)
    );
    assert!(carried.has_changed().unwrap());
    assert_eq!(home.carried().await, [(channel, true)]);
    assert!(home.sanctum.cards().channel(channel).await.is_ok());
    assert!(home.wrote(&written("2")).await.is_some());
    answer(home.settle(&chat, raw(args)).await);

    // One a restore suspended is not had go on by that alone.
    testing::suspend_all(&home.sanctum, person, "restore").await;
    let signed_for = at(
        Class::Forbidden,
        "standing_needs_confirmation",
        Stage::Handler,
    );
    assert_eq!(why(home.updates(&me, paused(false)).await), signed_for);
    // What is asked beside something that is refused is not done either.
    let both = json!({ "channel": channel, "allow_once": true, "paused": false });
    assert_eq!(why(home.updates(&me, both).await), signed_for);
    let as_it_was = json!({ "channel": channel });
    assert_eq!(answer(home.updates(&me, as_it_was).await), updated(false));
    assert_eq!(home.gives_back_signed(&me, channel).await, Ok(()));
    assert_eq!(home.carried().await, [(channel, true)]);
}

#[tokio::test]
async fn a_chat_is_ended_for_good_and_changed_by_its_person_alone() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (channel, code) = home.pairs(&me).await;
    let chat = home.redeems(&code).await.unwrap();
    assert!(home.sanctum.cards().channel(channel).await.is_ok());
    let (ci, token) = home.makes_key(&me, "ci", &["write", "destructive"]).await;
    let key = home.by_key(&token).await.unwrap();

    // A chat has no say in what it may, nor a key in what a chat may.
    let widens = json!({ "channel": channel, "allow_once": true });
    let not_theirs = at(Class::Forbidden, "caller_not_allowed", Stage::Who);
    for caller in [&chat, &key] {
        let refused = home.updates(caller, widens.clone()).await;
        assert_eq!(why(refused), not_theirs);
    }
    let above = at(Class::Forbidden, "above_ceiling", Stage::May);
    assert_eq!(why(home.lets_go(&chat, channel).await), above);
    // What is no chat of theirs is not found.
    let not_found = at(Class::NotFound, "channel_not_found", Stage::Handler);
    for id in [ci, StandingId::mint(1, [9; 10])] {
        let refused = home.updates(&me, json!({ "channel": id, "paused": true }));
        assert_eq!(why(refused.await), not_found);
        assert_eq!(why(home.lets_go(&me, id).await), not_found);
    }
    assert_eq!(home.facts(ci).await.state, "active");

    // Ending one takes no room, and is done once however often it is asked.
    home.has_room(false);
    let revoked = json!({ "revoked": { "channel": channel } });
    assert_eq!(answer(home.lets_go(&key, channel).await), revoked);
    let facts = home.facts(channel).await;
    assert_eq!((facts.state, facts.rev), ("revoked", 3));
    assert_eq!(answer(home.lets_go(&me, channel).await), revoked);
    assert_eq!(home.facts(channel).await, facts);
    home.has_room(true);
    assert_eq!(home.carried().await, []);
    assert!(home.wrote(&written("2")).await.is_none());
    assert!(home.sanctum.cards().channel(channel).await.is_err());
    let ended = at(Class::Conflict, "channel_ended", Stage::Handler);
    for args in [widens, json!({ "channel": channel, "paused": false })] {
        assert_eq!(why(home.updates(&me, args).await), ended);
    }

    // One that waits for its code ends with it.
    let (waiting, code) = home.pairs(&me).await;
    answer(home.lets_go(&me, waiting).await);
    assert_eq!(home.carried().await, []);
    assert!(home.redeems(&code).await.is_err());
    assert_eq!(home.facts(waiting).await.state, "revoked");
}

/// A chat that is paired anew is carried by one channel, also where the
/// earlier one was paused: that could be given back otherwise, and every
/// message would come twice.
#[tokio::test]
async fn a_chat_paired_anew_ends_the_paused_channel_it_had() {
    let home = home();
    let me = home.with_a_bot().await;
    let (first, code) = home.pairs(&me).await;
    home.redeems(&code).await.unwrap();
    answer(
        home.updates(&me, json!({ "channel": first, "paused": true }))
            .await,
    );
    let (second, code) = home.pairs(&me).await;
    // A chat that is paused is nobody's, and what it sends is a guess like
    // any stranger's.
    for _ in 0..4 {
        assert!(home.redeems("AAAAAAAAAA").await.is_err());
    }
    home.redeems(&code).await.unwrap();
    assert_eq!(home.facts(first).await.state, "revoked");
    assert_eq!(home.carried().await, [(second, true)]);
    let back = home.updates(&me, json!({ "channel": first, "paused": false }));
    let ended = at(Class::Conflict, "channel_ended", Stage::Handler);
    assert_eq!(why(back.await), ended);
    // The message that paired it starts nothing, however often it comes.
    for _ in 0..2 {
        let (paired, was_its_code) = home.wrote(&written("1")).await.unwrap();
        assert_eq!((paired.channel, was_its_code), (second, true));
    }

    let (third, code) = home.pairs(&me).await;
    answer(
        home.updates(&me, json!({ "channel": second, "paused": true }))
            .await,
    );
    for _ in 0..5 {
        assert!(home.redeems("AAAAAAAAAA").await.is_err());
    }
    assert!(home.redeems(&code).await.is_err());
    assert_eq!(home.facts(third).await.state, "revoked");
}

/// What is sent to a webhook or a chat is signed by a secret of its own
/// person's vault that is kept for that, and by nothing else.
#[tokio::test]
async fn a_standing_is_signed_for_by_a_signing_credential_of_its_persons() {
    let home = home();
    let me = home.with_a_bot().await;
    let person = person_of(&me);
    let other = testing::neighbour(&home.sanctum, 1).await;
    let (channel, _) = home.pairs(&me).await;
    let (key, _) = home.makes_key(&me, "ci", &["read"]).await;
    let webhook = home.mints(person, StandingKind::Webhook).await;
    let schedule = home.mints(person, StandingKind::Schedule).await;
    let feed = home.mints(person, StandingKind::Feed).await;
    let [good, theirs, suspended, next] = [1, 2, 3, 4].map(|n| EntryId::mint(1, [n; 10]));
    let signs = CredentialKind::Signing;
    for (whose, entry, live) in [
        (person, good, true),
        (other, theirs, true),
        (person, suspended, false),
        (person, next, true),
    ] {
        testing::stores(&home.sanctum, whose, entry, signs, live).await;
    }
    let bind = async |standing, entry| {
        home.own(person, move |tx, standings, me| {
            standings.sign_with(tx, me, standing, entry)
        })
        .await
    };
    let before = home.facts(webhook).await;
    let none = Err((Class::NotFound, "signing_credential_not_found".to_owned()));
    let bot = EntryId::parse(BOT).unwrap();
    for entry in [theirs, suspended, bot, EntryId::mint(1, [9; 10])] {
        assert_eq!(bind(webhook, entry).await, none);
    }
    assert_eq!(home.facts(webhook).await, before);
    let unsigned = Err((Class::Conflict, "standing_takes_nothing_signed".to_owned()));
    for standing in [key, schedule, feed] {
        assert_eq!(bind(standing, good).await, unsigned);
        assert_eq!(home.facts(standing).await.signing, None);
    }
    for standing in [webhook, channel] {
        let before = home.facts(standing).await;
        for (nth, entry) in [(1, good), (2, next)] {
            assert_eq!(bind(standing, entry).await, Ok(()));
            let expected = StandingFacts {
                signing: Some(entry),
                rev: before.rev + nth,
                ..before.clone()
            };
            assert_eq!(home.facts(standing).await, expected);
        }
    }
    // What it is signed by stays through a pause, and nothing is bound to
    // one that has ended.
    home.suspends(person, webhook).await.unwrap();
    assert_eq!(home.facts(webhook).await.signing, Some(next));
    home.ends(person, webhook).await.unwrap();
    let not_so = Err((Class::Conflict, "standing_not_moved".to_owned()));
    assert_eq!(bind(webhook, good).await, not_so);
    assert_eq!(home.facts(webhook).await.signing, Some(next));
}

/// Every change to what acts for a person, and to their own place in the
/// home, is owed once to whoever reacts to it, in the scope of their athanor
/// and with whose it is. What changes nothing owes nothing, and neither does
/// a commit that fails.
#[tokio::test]
async fn each_change_of_a_right_to_act_owes_one_record() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let (person, sanctum) = (person_of(&me), &home.sanctum);
    let athanor = testing::athanor_kept(sanctum, person).await.to_string();
    let mut earlier = 0;
    let mut owed = || {
        let owed = home.records(STANDING_CHANGED, earlier);
        earlier += owed.len();
        owed
    };
    let changed = |standing: StandingId, revision: u64, change: &str| Owed {
        scope: athanor.clone(),
        source: standing.to_string(),
        revision,
        said: json!({ "person": person, "standing": standing, "change": change }),
    };

    let id = home.mints(person, StandingKind::Schedule).await;
    let (key, _) = home.makes_key(&me, "ci", &["read"]).await;
    assert_eq!(owed(), []);
    home.suspends(person, id).await.unwrap();
    assert_eq!(owed(), [changed(id, 2, "suspended")]);
    home.suspends(person, id).await.unwrap();
    assert_eq!(owed(), []);
    home.gives_back(person, id).await.unwrap();
    assert_eq!(owed(), [changed(id, 3, "reenabled")]);
    testing::suspend_all(sanctum, person, "restore").await;
    let mut both = [changed(id, 4, "suspended"), changed(key, 2, "suspended")];
    both.sort_by(|one, other| one.source.cmp(&other.source));
    assert_eq!(owed(), both);
    home.gives_back(person, id).await.unwrap_err();
    assert_eq!(owed(), []);
    home.gives_back_signed(&me, id).await.unwrap();
    assert_eq!(owed(), [changed(id, 5, "reenabled")]);
    answer(home.revokes_key(&me, key).await);
    assert_eq!(owed(), [changed(key, 3, "revoked")]);

    // It is owed by the commit that makes the change, and by no other.
    let undone = home.own(person, move |tx, standings, me| {
        standings.revoke(tx, me, id)?;
        Err::<(), _>(Refusal::new(
            Class::Conflict,
            prima::Reason::new("undone"),
            "",
        ))
    });
    assert_eq!(undone.await, Err((Class::Conflict, "undone".to_owned())));
    assert_eq!(owed(), []);
    home.ends(person, id).await.unwrap();
    home.ends(person, id).await.unwrap();
    assert_eq!(owed(), [changed(id, 6, "revoked")]);
}

/// Someone who is removed is told of once by their own place and once by each
/// standing the same commit suspends, and once more when they are let in
/// again: none of those comes back by that.
#[tokio::test]
async fn whoever_leaves_is_told_of_with_every_standing_that_ends_with_them() {
    let home = home_in_a_file();
    let me = home.alice().await;
    let him = testing::lets_in(&home.sanctum, &bob()).await;
    let athanor = testing::athanor_kept(&home.sanctum, him).await.to_string();
    let schedule = home.mints(him, StandingKind::Schedule).await;
    let feed = home.mints(him, StandingKind::Feed).await;
    let paused = home.mints(him, StandingKind::Webhook).await;
    home.suspends(him, paused).await.unwrap();
    // What is Alice's is none of his.
    home.mints(person_of(&me), StandingKind::Schedule).await;
    let before = home.records(STANDING_CHANGED, 0).len();
    let changed = |standing: Option<StandingId>, revision: u64, change: &str| {
        let source = standing.map_or_else(|| him.to_string(), |it| it.to_string());
        Owed {
            scope: athanor.clone(),
            source,
            revision,
            said: json!({ "person": him, "standing": standing, "change": change }),
        }
    };
    let by_source = |mut owed: Vec<Owed>| {
        owed.sort_by(|one, other| one.source.cmp(&other.source));
        owed
    };

    // One that does not commit owes none.
    let sanctum = home.sanctum.clone();
    let undone = home.sanctum.store().write(Lane::Control, move |tx| {
        testing::departs(&sanctum, tx, him)?;
        Err::<(), _>(Refusal::new(
            Class::Conflict,
            prima::Reason::new("undone"),
            "",
        ))
    });
    undone.await.unwrap_err();
    assert_eq!(home.records(STANDING_CHANGED, before), []);

    let account = || raw(json!({ "account": bob().identifier }));
    use sanctum::ops::{DoorAllow, DoorDeny, DoorHandlers};
    answer(call!(home, &me, DoorDeny, DoorHandlers::deny, account()));
    let expected = vec![
        changed(None, 2, "suspended"),
        changed(Some(schedule), 2, "suspended"),
        changed(Some(feed), 2, "suspended"),
    ];
    let owed = home.records(STANDING_CHANGED, before);
    assert_eq!(by_source(owed), by_source(expected));
    // Denied again, nothing of his changes.
    answer(call!(home, &me, DoorDeny, DoorHandlers::deny, account()));
    assert_eq!(home.records(STANDING_CHANGED, before + 3), []);
    for _ in 0..2 {
        answer(call!(home, &me, DoorAllow, DoorHandlers::allow, account()));
        let owed = home.records(STANDING_CHANGED, before + 3);
        assert_eq!(owed, [changed(None, 3, "reenabled")]);
    }
}

/// Whether whoever calls administers the home is what the rows say in the
/// transaction that asks: true of an administrator and of what they started
/// themselves, and of no key of theirs nor of anything a key started, which
/// no table lets reach the home's own.
#[tokio::test]
async fn whoever_calls_administers_the_home_only_while_the_rows_say_so() {
    let home = home();
    let me = home.alice().await;
    let him = testing::lets_in(&home.sanctum, &bob()).await;
    let bob = home.signs_in(&bob()).await.unwrap().0;
    let gate = home.sanctum.gate();
    let admits = async |caller: &Caller| {
        let call = gate.admit::<Probe>(caller, raw(json!({}))).await;
        call.unwrap_or_else(|why| panic!("{why}"))
    };
    let administers = async |call: Admitted<Probe>| {
        let store = home.sanctum.store();
        store.read(move |tx| call.administers(tx)).await
    };
    let ended = Refusal::new(
        Class::Unauthenticated,
        prima::Reason::new("right_ended"),
        "You can no longer do this here.",
    )
    .at(Stage::Whose);
    assert_eq!(administers(admits(&me).await).await, Ok(true));
    assert_eq!(administers(admits(&bob).await).await, Ok(false));

    // A key of hers acts for her and does not administer, as the Gate has it.
    let (key, token) = home.makes_key(&me, "all", &["read", "write"]).await;
    let by_key = home.by_key(&token).await.unwrap();
    assert_eq!(administers(admits(&by_key).await).await, Ok(false));
    let asked = async |caller: &Caller| {
        let asked = done::<Administer>(gate, caller, raw(json!({}))).await;
        asked.is_ok()
    };
    assert!(asked(&me).await && !asked(&by_key).await && !asked(&bob).await);
    // A run and a turn of hers are held to no ceiling, as at the Gate.
    let (run, turn) = (RunId::mint(1, [1; 10]), TurnId::mint(1, [1; 10]));
    home.open.runs.lock().unwrap().insert((run, 1));
    home.open.turns.lock().unwrap().insert((turn, 1));
    for (person, expected) in [(person_of(&me), true), (him, false)] {
        for acting in [
            Caller::Run(RunClaim::new(run, Generation::FIRST, person, None)),
            Caller::Turn(TurnClaim::new(turn, Generation::FIRST, person, None)),
        ] {
            assert_eq!(administers(admits(&acting).await).await, Ok(expected));
        }
    }
    // One that her key started is held to the key's.
    let (hers, first) = (person_of(&me), Generation::FIRST);
    for started in [
        Caller::Run(RunClaim::new(run, first, hers, Some(key))),
        Caller::Turn(TurnClaim::new(turn, first, hers, Some(key))),
    ] {
        assert_eq!(administers(admits(&started).await).await, Ok(false));
    }

    // He is made one, and is one no more in the transaction that says so.
    let turns = |person: PersonId, administers: bool| {
        let sanctum = home.sanctum.clone();
        home.sanctum.store().write(Lane::Normal, move |tx| {
            testing::administers(&sanctum, tx, person, administers)
        })
    };
    turns(him, true).await.unwrap();
    assert_eq!(administers(admits(&bob).await).await, Ok(true));
    let (call, sanctum) = (admits(&bob).await, home.sanctum.clone());
    let demoted = home.sanctum.store().write(Lane::Normal, move |tx| {
        let before = call.administers(tx);
        testing::administers(&sanctum, tx, him, false)?;
        Ok::<_, Refusal>((before, call.administers(tx)))
    });
    assert_eq!(demoted.await, Ok((Ok(true), Err(ended.clone()))));
    assert_eq!(administers(admits(&bob).await).await, Ok(false));

    // Someone the home lets in no more is told that and nothing else.
    turns(him, true).await.unwrap();
    let call = admits(&bob).await;
    testing::deny(&home.sanctum, him).await;
    assert_eq!(administers(call).await, Err(ended));
}

fn unread() -> Refusal {
    Refusal::new(
        Class::Unavailable,
        prima::Reason::new("directory_unread"),
        "Your account's keys could not be read just now.",
    )
    .at(Stage::Whose)
}

/// Whoever waits because their account cannot be read still ends what is
/// theirs: a key, and the session they are in. Nothing else of theirs is
/// done meanwhile.
#[tokio::test]
async fn whoever_waits_for_their_account_still_takes_away_what_is_theirs() {
    use sanctum::ops::{SessionEnd, SessionHandlers};
    let home = home();
    let me = home.alice().await;
    let (key, _) = home.makes_key(&me, "all", &["read", "write"]).await;
    home.directory.reachable(false);
    home.clock.advance_ms(24 * 60 * MINUTE_MS);
    testing::follow_all(&home.sanctum).await;
    let asked = home.probe(&me, raw(json!({}))).await;
    assert_eq!(
        asked.unwrap_err().refusal().reason.as_str(),
        "directory_unread"
    );
    let listing = why(call!(home, &me, KeyList, KeyHandlers::list, raw(json!({}))));
    assert_eq!(listing.1, "directory_unread");

    answer(home.revokes_key(&me, key).await);
    answer(call!(
        home,
        &me,
        SessionEnd,
        SessionHandlers::end,
        raw(json!({}))
    ));
    // Both are gone for good, whenever the account is read again.
    home.directory.reachable(true);
    testing::follow_all(&home.sanctum).await;
    let again = home.alice().await;
    let states: Vec<_> = home.keys(&again).await;
    let states: Vec<_> = states.iter().map(|key| key["state"].clone()).collect();
    assert_eq!(states, [json!("revoked")]);
    let ended = home.probe(&me, raw(json!({}))).await.unwrap_err();
    assert_eq!(ended.refusal().class, Class::Unauthenticated);
}

/// A person for whom only a key acts is followed as one in a session is:
/// their account is read each round, and the key waits with them once it
/// could not be for too long.
#[tokio::test]
async fn whoever_is_here_by_a_key_alone_is_followed_and_waits_as_anyone() {
    use sanctum::ops::{SessionEnd, SessionHandlers};
    let home = home();
    let me = home.alice().await;
    let (_, token) = home.makes_key(&me, "all", &["read", "write"]).await;
    let by_key = home.by_key(&token).await.unwrap();
    answer(call!(
        home,
        &me,
        SessionEnd,
        SessionHandlers::end,
        raw(json!({}))
    ));
    home.directory.asked();
    testing::follow_all(&home.sanctum).await;
    assert_eq!(home.directory.asked(), [alice().identifier]);
    answer(home.probe(&by_key, raw(json!({}))).await);

    home.directory.reachable(false);
    home.clock.advance_ms(24 * 60 * MINUTE_MS);
    testing::follow_all(&home.sanctum).await;
    let asked = home.probe(&by_key, raw(json!({}))).await;
    assert_eq!(asked.unwrap_err().refusal().clone(), unread());

    home.directory.reachable(true);
    testing::follow_all(&home.sanctum).await;
    answer(home.probe(&by_key, raw(json!({}))).await);
}

/// Whether whoever claims work for `standing` holds it.
async fn held(home: &Home, standing: StandingId) -> Result<PersonId, Refusal> {
    let standings = home.sanctum.standings();
    let held = move |tx: &WriteTx<'_>| standings.hold(tx, standing).map(|live| live.person());
    home.sanctum.store().write(Lane::Normal, held).await
}

/// Whether a bridge is given the bot's token for the chat `channel`.
async fn carries(home: &Home, channel: StandingId) -> Result<(), Refusal> {
    home.sanctum.cards().channel(channel).await.map(drop)
}

/// A chat waits with its person while their account cannot be read: no
/// bridge is given its bot's token, as nobody holds it. Read again, it goes
/// on.
#[tokio::test]
async fn a_chat_is_carried_nothing_while_its_persons_account_cannot_be_read() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (channel, code) = home.pairs(&me).await;
    home.redeems(&code).await.unwrap();
    home.directory.reachable(false);
    home.clock.advance_ms(24 * 60 * MINUTE_MS - 1);
    testing::follow_all(&home.sanctum).await;
    assert_eq!(carries(&home, channel).await, Ok(()));
    assert_eq!(held(&home, channel).await, Ok(person_of(&me)));

    home.clock.advance_ms(1);
    testing::follow_all(&home.sanctum).await;
    assert_eq!(carries(&home, channel).await, Err(unread()));
    assert_eq!(held(&home, channel).await, Err(unread()));

    home.directory.reachable(true);
    testing::follow_all(&home.sanctum).await;
    assert_eq!(carries(&home, channel).await, Ok(()));
    assert_eq!(held(&home, channel).await, Ok(person_of(&me)));
}

/// On a home its person reaches from its own machine alone, what they are
/// reached by from outside waits while their account cannot be read: a key
/// and a chat. They go on themselves, and so does what acts from the home.
#[tokio::test]
async fn on_a_home_nobody_else_reaches_only_what_is_reached_from_outside_waits() {
    const LOCAL: &str = "http://127.0.0.1:4000";
    let home = home();
    let me = door::comes_at(&home, &alice(), LOCAL, None).await;
    let person = person_of(&me);
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (key, token) = home.makes_key(&me, "all", &["read", "write"]).await;
    let by_key = home.by_key(&token).await.unwrap();
    let (channel, code) = home.pairs(&me).await;
    home.redeems(&code).await.unwrap();
    let schedule = home.mints(person, StandingKind::Schedule).await;
    let asks = async |caller: &Caller| {
        let asked = home.probe(caller, raw(json!({}))).await;
        asked.map(drop).map_err(|why| why.refusal().clone())
    };

    home.directory.reachable(false);
    home.clock.advance_ms(24 * 60 * MINUTE_MS);
    testing::follow_all(&home.sanctum).await;
    assert_eq!(asks(&me).await, Ok(()));
    assert_eq!(held(&home, schedule).await, Ok(person));
    assert_eq!(asks(&by_key).await, Err(unread()));
    for reached in [key, channel] {
        assert_eq!(held(&home, reached).await, Err(unread()));
    }
    assert_eq!(carries(&home, channel).await, Err(unread()));

    home.directory.reachable(true);
    testing::follow_all(&home.sanctum).await;
    assert_eq!(asks(&by_key).await, Ok(()));
    for acts in [key, channel, schedule] {
        assert_eq!(held(&home, acts).await, Ok(person));
    }
    assert_eq!(carries(&home, channel).await, Ok(()));
}

/// A person finds each chat of theirs by its id, as it stands: one that
/// waits for its code, one that is paired, paused, and ended. A key of
/// theirs that reads is told the same, and nobody is told of another's. A
/// paired one is said with the chat app's identifier for the chat. Nothing
/// of the code is said, of its hash or of any secret.
#[tokio::test]
async fn a_person_finds_each_chat_of_theirs_as_it_stands_and_nobody_elses() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let made_at = home.clock.now().0;
    let (channel, code) = home.pairs(&me).await;
    let listed =
        async |caller: &Caller| answer(home.chats(caller).await)["channels"]["channels"].clone();
    let a_chat = |state: &str, reason: Option<&str>, allow_once: bool| {
        let mut listed = json!({
            "channel": channel, "platform": "telegram", "bot": BOT, "state": state,
            "allow_once": allow_once, "made_at": made_at,
        });
        if let Some(reason) = reason {
            listed["reason"] = json!(reason);
        }
        listed
    };
    let with_its_chat = |mut listed: Value| {
        listed["chat"] = json!("chat-1");
        listed
    };
    let waits = a_chat("suspended", Some("unpaired"), false);
    assert_eq!(listed(&me).await, json!([waits]));
    let chat = home.redeems(&code).await.unwrap();
    let active = with_its_chat(a_chat("active", None, false));
    assert_eq!(listed(&me).await, json!([active]));
    // The chat itself is told nothing of it.
    let above = at(Class::Forbidden, "above_ceiling", Stage::May);
    assert_eq!(why(home.chats(&chat).await), above);
    answer(
        home.updates(&me, json!({ "channel": channel, "allow_once": true }))
            .await,
    );
    answer(
        home.updates(&me, json!({ "channel": channel, "paused": true }))
            .await,
    );
    let paused = with_its_chat(a_chat("suspended", Some("paused"), true));
    assert_eq!(listed(&me).await, json!([paused]));

    // A key of hers that reads is told the same.
    let (_, token) = home.makes_key(&me, "ci", &["read"]).await;
    let key = home.by_key(&token).await.unwrap();
    assert_eq!(listed(&key).await, json!([paused]));

    // Somebody else has none of hers, and she none of theirs.
    testing::lets_in(&home.sanctum, &bob()).await;
    let him = home.signs_in(&bob()).await.unwrap().0;
    assert_eq!(listed(&him).await, json!([]));
    let (bot, kind) = (EntryId::parse(KEY).unwrap(), CredentialKind::Chat);
    testing::stores(&home.sanctum, person_of(&him), bot, kind, true).await;
    let theirs = home.mints(person_of(&him), StandingKind::Schedule).await;
    assert_eq!(listed(&him).await, json!([]));
    assert_eq!(listed(&me).await, json!([paused]));
    let not_found = at(Class::NotFound, "channel_not_found", Stage::Handler);
    assert_eq!(why(home.lets_go(&him, channel).await), not_found);
    assert_eq!(why(home.lets_go(&me, theirs).await), not_found);

    // One that ended is listed as that.
    answer(home.lets_go(&me, channel).await);
    let ended = with_its_chat(a_chat("revoked", None, true));
    assert_eq!(listed(&me).await, json!([ended]));
    let whole = answer(home.chats(&me).await);
    assert_eq!(whole["channels"]["more"], json!(false));
    // No member of it says a code, a hash of one or who wrote in the chat.
    let said = whole["channels"]["channels"][0].as_object().unwrap();
    let mut members: Vec<_> = said.keys().map(String::as_str).collect();
    members.sort_unstable();
    let told = [
        "allow_once",
        "bot",
        "channel",
        "chat",
        "made_at",
        "platform",
        "state",
    ];
    assert_eq!(members, told);
}

/// A person with more chats than one page holds is told of every one of
/// them, page after page in one order, however each stands: none is left
/// out and none is said twice.
#[tokio::test]
async fn a_person_with_many_chats_is_told_of_every_one_page_after_page() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    // The first is paired, and stays so. Each code after it ends the one
    // before: all of those have ended but the last, which waits.
    let (paired, code) = home.pairs(&me).await;
    home.redeems(&code).await.unwrap();
    let mut asked_for = vec![paired];
    for number in 0..260 {
        // As many as a person asks for in a minute, and then the next.
        if number % 30 == 0 {
            home.clock.advance_ms(MINUTE_MS);
        }
        asked_for.push(home.pairs(&me).await.0);
    }
    let (mut listed, mut after, mut pages) = (Vec::new(), None, Vec::new());
    loop {
        let page = answer(home.chats_after(&me, after.as_ref()).await)["channels"].take();
        let chats = page["channels"].as_array().unwrap().clone();
        pages.push(chats.len());
        after = chats.last().map(|last| last["channel"].clone());
        listed.extend(chats);
        if page["more"] == json!(false) {
            break;
        }
    }
    assert_eq!(pages, [100, 100, 61]);
    let ids = |listed: &[Value]| -> Vec<String> {
        let id = |chat: &Value| chat["channel"].as_str().unwrap().to_owned();
        listed.iter().map(id).collect()
    };
    let mut every: Vec<_> = asked_for.iter().map(ToString::to_string).collect();
    every.sort_unstable();
    assert_eq!(ids(&listed), every);
    let standing = |state: &str| {
        let stands = |chat: &&Value| chat["state"] == json!(state);
        ids(&listed.iter().filter(stands).cloned().collect::<Vec<_>>())
    };
    assert_eq!(standing("active"), [paired.to_string()]);
    assert_eq!(standing("suspended"), [asked_for[260].to_string()]);
    assert_eq!(standing("revoked").len(), 259);
    // Past the last of them there is nothing more.
    let past = answer(home.chats_after(&me, after.as_ref()).await);
    assert_eq!(
        past,
        json!({ "channels": { "channels": [], "more": false } })
    );
}
