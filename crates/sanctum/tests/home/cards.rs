// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Every kind of card a home raises, and what becomes of each: what a
//! guarded call is asked about, the answers that stand, and who has them.

use prima::confirm::Reference;
use prima::file::MAX_PATH_BYTES;
use prima::identity::grammar::Home as Address;
use prima::teller::CredentialKind;
use sanctum::authority::StandingKind;
use sanctum::cards::{StorageAction, WRITE_NOT_SHOWN, Withdrawal};
use sanctum::ops::system::CardLine;
use sanctum::ops::{SystemAnswers, SystemBroaden, SystemCard, SystemForget};
use sanctum::testing::{
    allows_once, answers_kept, by_device, chat_of, disclosed, ends_at, enters_anew, gives_more,
    lets, lets_in, makes, may_do, neighbour, renews, revokes,
};
use sanctum::writes::{There, Writes};
use sanctum::{Opened, Reader};

use super::door::comes_at;
use super::*;

const OTHER: &str = "ent_01a09fee-045b-770b-b745-a62792bb8797";
const THIRD: &str = "ent_01a09fee-045b-770b-b745-a62792bb8796";

fn id(entry: &str) -> EntryId {
    EntryId::parse(entry).unwrap()
}

fn run() -> RunId {
    RunId::mint(1, [1; 10])
}

/// The first attempt of the run that asks.
fn attempt() -> Reader {
    Reader::Attempt {
        run: run(),
        attempt: Generation::FIRST,
    }
}

/// The run's call `number` of `kind`, asked by the code `by`.
fn asks(me: &Caller, number: u64, by: &str, kind: LineKind) -> Line {
    Line {
        kind,
        facts: Vec::new(),
        ..http(run(), person_of(me), number, by)
    }
}

/// The same call, as a step of a turn makes it.
fn step(line: Line) -> Line {
    let person = line.by.person().unwrap();
    Line {
        by: Actor::Turn {
            id: TurnId::mint(1, [2; 10]),
            person,
        },
        fence: Generation::FIRST,
        chain: Chain::whole(line.chain.links()[0].code.manifest),
        ..line
    }
}

fn destination() -> Destination {
    Destination {
        hosts: vec![HostPattern::parse("api.example.com").unwrap()],
        scheme: Scheme::Https,
        port: 443,
        methods: vec![Method::Post],
        paths: Vec::new(),
    }
}

fn credential(need: &str) -> LineKind {
    LineKind::Credential {
        need: need.to_owned(),
        destination: destination(),
        placement: Placement::declared("authorization: Bearer {}"),
        to: To {
            method: Method::Post,
            host: "api.example.com".to_owned(),
            path: "/v1/chat".to_owned(),
        },
    }
}

fn storage(action: StorageAction, path: &str, declared: &str) -> LineKind {
    let writes = || Writes::all(b"", There::Nothing, "not text");
    LineKind::Storage {
        path: path.to_owned(),
        action,
        declared: declared.to_owned(),
        writes: (action == StorageAction::Write).then(writes),
    }
}

/// A write of `text`, where there is no file yet, which says what that leaves.
fn writing(text: &str) -> LineKind {
    let mut kind = unshown();
    if let LineKind::Storage { writes, .. } = &mut kind {
        *writes = Some(Writes::all(text.as_bytes(), There::Nothing, "not text"));
    }
    kind
}

/// The same, of whoever does not say it.
fn unshown() -> LineKind {
    LineKind::Storage {
        path: "data/notes/a.md".to_owned(),
        action: StorageAction::Write,
        declared: "data/notes/".to_owned(),
        writes: None,
    }
}

fn secret(need: &str, field: &str) -> LineKind {
    LineKind::Secret {
        need: need.to_owned(),
        field: field.to_owned(),
        addresses: Vec::new(),
        to: attempt(),
    }
}

fn ask(action: &str, summary: &str, payload: &str) -> LineKind {
    LineKind::Ask {
        action: action.to_owned(),
        summary: summary.to_owned(),
        payload: payload.to_owned(),
    }
}

fn drops() -> LineKind {
    ask("drop_table", "drop the table users", "DROP TABLE users;")
}

fn tool(server: &str, tool: &str) -> LineKind {
    LineKind::Tool {
        server: server.to_owned(),
        tool: tool.to_owned(),
    }
}

/// One of the home's own operations, on `entry`.
fn fetches(entry: &str) -> LineKind {
    LineKind::Operation {
        operation: OpName::declared("test.fetch"),
        on: entry.to_owned(),
        called: None,
        entry: EntryRef::parse(entry).ok(),
        registry: None,
        elsewhere: false,
    }
}

/// A credential code may see.
fn visible(name: &str, entry: &str, revision: u64) -> Value {
    let mut key = a_key(name, "api_key", entry, revision);
    key["disclosable"] = json!(true);
    key
}

fn is_allowed(checked: &Checked) -> bool {
    matches!(checked, Checked::Allowed(_))
}

fn allowed(checked: Checked) -> sanctum::cards::Allowed {
    match checked {
        Checked::Allowed(allowed) => allowed,
        Checked::Asked(_) => panic!("it was asked"),
        Checked::Refused(why) => panic!("{why}"),
    }
}

/// What a card shows, fact by fact, and whether an outsider wrote it.
fn facts(card: &Card) -> Vec<(&str, &str, bool)> {
    let facts = card.facts.iter();
    facts
        .map(|it| (&*it.label, &*it.value, it.untrusted))
        .collect()
}

fn said<'a>(card: &'a Card, label: &str) -> Option<&'a str> {
    let mut facts = card.facts.iter();
    let fact = facts.find(|fact| fact.label == label);
    fact.map(|fact| fact.value.as_str())
}

impl Home {
    async fn answers(&self, caller: &Caller, args: Value) -> Outcome {
        let first = self.sanctum.clone();
        let gate = self.sanctum.gate();
        gate.answer::<SystemAnswers>(
            caller,
            raw(args),
            move |call| Box::pin(async move { SystemHandlers::answers(&*first, call).await }),
            sanctum::unrepeatable,
        )
        .await
    }

    /// `caller`'s standing answers, as they are listed.
    pub(super) async fn stands(&self, caller: &Caller) -> Vec<Value> {
        let listed = answer(self.answers(caller, json!({})).await);
        assert_eq!(listed["answers"]["more"], false);
        listed["answers"]["answers"].as_array().unwrap().clone()
    }

    pub(super) async fn forget(&self, caller: &Caller, id: &str) -> Outcome {
        let first = self.sanctum.clone();
        let gate = self.sanctum.gate();
        gate.answer::<SystemForget>(
            caller,
            raw(json!({ "answer": id })),
            move |call| Box::pin(async move { first.forget(call).await }),
            sanctum::unrepeatable,
        )
        .await
    }

    async fn broaden(&self, caller: &Caller, raw: RawCall) -> Outcome {
        let (first, again) = (self.sanctum.clone(), self.sanctum.clone());
        let gate = self.sanctum.gate();
        gate.answer::<SystemBroaden>(
            caller,
            raw,
            move |call| Box::pin(async move { first.broaden(call).await }),
            move |call| Box::pin(async move { again.broaden_repeat(call).await }),
        )
        .await
    }

    /// Asks `line` and answers its card with `verdict`.
    async fn asked_and(&self, caller: &Caller, line: Line, verdict: &str) -> CardId {
        let card = asked_card(self.checks(line).await);
        answer(self.says(caller, card, verdict).await);
        card
    }

    /// Whether what `line` asks is another question by now: its number is used up.
    async fn asks_again(&self, line: Line) -> bool {
        let (cards, store) = (self.sanctum.cards(), self.sanctum.store());
        let asked = store.read(move |tx| cards.is_used_up(tx, line.by, line.fence, line.number));
        asked.await.unwrap()
    }

    /// Signs out every place of Alice's but `me`, for which her passkey signs.
    async fn signs_out_elsewhere(&self, me: &Caller) {
        let card = asked(self.asks_sign_out_elsewhere(me, raw(json!({}))).await);
        answer(self.signs(me, &alice(), card).await);
        let all = with(card, json!({}));
        answer(self.asks_sign_out_elsewhere(me, all).await);
    }
}

fn id_of(answer: &Value) -> &str {
    answer["answer"].as_str().unwrap()
}

/// One kind of line: its call, what its card is and says, and what a
/// standing answer to it is listed as.
struct Kind {
    made: LineKind,
    of_turn: bool,
    card: (CardKind, Option<CardLine>, &'static str),
    shown: Vec<(&'static str, &'static str, bool)>,
    line: &'static str,
    caller: &'static str,
    about: &'static str,
}

fn kinds() -> Vec<Kind> {
    let line = |line, title| (CardKind::Line, Some(line), title);
    vec![
        Kind {
            made: gets("example.com"),
            of_turn: false,
            card: line(CardLine::Http, "Send a request"),
            shown: vec![("Asked by", REAGENT, false)],
            line: "http",
            caller: TOOL,
            about: "Send GET requests to example.com over https",
        },
        Kind {
            made: credential("openai"),
            of_turn: false,
            card: line(CardLine::Credential, "Use a credential"),
            shown: vec![
                ("Asked by", REAGENT, false),
                ("Credential", "OpenAI", false),
            ],
            line: "credential",
            caller: TOOL,
            about: "Use “OpenAI” at api.example.com, for POST requests",
        },
        Kind {
            made: storage(StorageAction::Write, "data/notes/a.txt", "data/"),
            of_turn: false,
            card: line(CardLine::Storage, "Write a file"),
            shown: vec![
                ("Asked by", REAGENT, false),
                ("Path", "data/notes/a.txt", true),
            ],
            line: "storage",
            caller: TOOL,
            about: "Write anything in data/ and its subfolders",
        },
        Kind {
            made: secret("OpenAI", "api_key"),
            of_turn: false,
            card: line(CardLine::Secret, "Show a credential to a reagent"),
            shown: vec![
                ("Asked by", REAGENT, false),
                ("Field", "api_key", true),
                ("Credential", "OpenAI", false),
            ],
            line: "secret",
            caller: TOOL,
            about: "Show api_key of “OpenAI”",
        },
        Kind {
            made: drops(),
            of_turn: false,
            card: (CardKind::Ask, None, "Allow what a reagent asks for"),
            shown: vec![
                ("Asked by", REAGENT, false),
                ("Action", "drop_table", true),
                ("It will", "drop the table users", true),
            ],
            line: "ask",
            caller: TOOL,
            about: "drop_table",
        },
        Kind {
            made: fetches("r:local.http"),
            of_turn: true,
            card: line(CardLine::Operation, "Get this"),
            shown: vec![
                ("Asked by", "Your Aqua", false),
                ("Entry", "r:local.http", true),
            ],
            line: "operation",
            caller: CREW,
            about: "Get this: r:local.http",
        },
        Kind {
            made: tool("Mail", "send"),
            of_turn: true,
            card: line(CardLine::Tool, "Use a tool"),
            shown: vec![
                ("Asked by", "Your Aqua", false),
                ("Tool", "send", true),
                ("Server", "Mail", false),
            ],
            line: "tool",
            caller: CREW,
            about: "Use send of Mail",
        },
        Kind {
            made: tool("Mail", "send"),
            of_turn: false,
            card: line(CardLine::Tool, "Use a tool"),
            shown: vec![
                ("Asked by", REAGENT, false),
                ("Tool", "send", true),
                ("Server", "Mail", false),
            ],
            line: "tool",
            caller: TOOL,
            about: "Use send of Mail",
        },
    ]
}

/// A home in which every kind of line can be asked, and its person.
async fn home_that_asks() -> (Home, Caller) {
    asks_at(home()).await
}

async fn asks_at(home: Home) -> (Home, Caller) {
    let me = home.alice().await;
    home.stores(&me, visible("OpenAI", KEY, 1)).await;
    home.served.declares("Mail", "send", "sends a message");
    (home, me)
}

/// Each kind of line is decided by the one check: asked once for a number,
/// answered as its card was, once or for good, left and withdrawn.
#[tokio::test]
async fn a_line_of_each_kind_is_asked_answered_left_and_withdrawn() {
    let (home, me) = home_that_asks().await;
    for (nth, kind) in (0_u64..).zip(kinds()) {
        let on = kind.line;
        // Each has numbers of its own.
        let line = |number: u64, by: &str| {
            let line = asks(&me, 100 * nth + number, by, kind.made.clone());
            if kind.of_turn { step(line) } else { line }
        };

        // Asked, and the same question again under its number.
        let card = asked_card(home.checks(line(1, "code")).await);
        assert_eq!(asked_card(home.checks(line(1, "code")).await), card, "{on}");
        let mut other = line(1, "code");
        other.digest = Digest::of(b"something else");
        assert_eq!(refused(home.checks(other).await), "line_number_reused");
        let shown = home.card(&me, card).await;
        assert_eq!((shown.kind, shown.line, &*shown.title), kind.card);
        assert_eq!((shown.state, shown.link.as_ref()), (CardState::Open, None));
        let mut whole = kind.shown.clone();
        whole.push(("Always allow covers", kind.about, false));
        let whom = if kind.of_turn { CREW_TOO } else { VERSIONS };
        whole.push(("Always allow counts for", whom, false));
        assert_eq!(facts(&shown), whole, "{on}");

        // Denied, and allowed once.
        answer(home.says(&me, card, "deny").await);
        assert_eq!(refused(home.checks(line(1, "code")).await), "line_denied");
        home.asked_and(&me, line(2, "code"), "allow_once").await;
        assert!(is_allowed(&home.checks(line(2, "code")).await), "{on}");
        assert_eq!(refused(home.checks(line(2, "code")).await), "line_denied");
        assert_eq!(home.stands(&me).await, Vec::<Value>::new());

        // Allowed for good: this tool is asked no more, and another is.
        home.asked_and(&me, line(3, "code"), "allow_always").await;
        for number in [3, 4, 4] {
            let checked = home.checks(line(number, "code")).await;
            assert!(is_allowed(&checked), "{on}");
        }
        let stands = home.stands(&me).await;
        let [answered] = stands.as_slice() else {
            panic!("{on}: {stands:?}");
        };
        let listed = json!({
            "answer": id_of(answered), "line": kind.line,
            "caller": kind.caller, "about": kind.about,
            "may_be_for_any": kind.line == "ask",
        });
        assert_eq!(*answered, listed);
        asked_card(home.checks(line(5, "other code")).await);
        answer(home.forget(&me, id_of(answered)).await);
        // The call its own card allowed was made, by the answer it left.
        assert_eq!(refused(home.checks(line(3, "code")).await), "line_denied");
        let left = asked_card(home.checks(line(7, "code")).await);

        // Left for its person it outlives its asker, and an open one ends. A
        // turn goes on by what they say of it. A run is over: nothing that is
        // allowed once would be done, and that is offered on no card.
        let open = asked_card(home.checks(line(8, "code")).await);
        let (cards, by) = (home.sanctum.cards(), line(8, "code").by);
        let ended = home.sanctum.store().write(Lane::Normal, move |tx| {
            cards.leave(tx, left)?;
            cards.withdraw(tx, by, Withdrawal::AskerEnded)
        });
        ended.await.unwrap();
        let waiting = home.waiting(&me).await;
        assert!(waiting.iter().all(|it| it.card != open), "{on}");
        assert_eq!(refused(home.checks(line(8, "code")).await), "line_denied");
        let shown = home.card(&me, left).await;
        assert_eq!(shown.state, CardState::Left, "{on}");
        assert!(
            shown
                .asked_at
                .is_some_and(|at| at <= home.sanctum.store().now().0)
        );
        let sentence = shown.sentence.unwrap_or_default();
        assert_eq!(sentence.contains("has ended"), !kind.of_turn, "{on}");
        if kind.of_turn {
            assert!(shown.verdicts.contains(&Verdict::AllowOnce), "{on}");
            answer(home.says(&me, left, "allow_once").await);
        } else {
            assert_eq!(
                shown.verdicts,
                [Verdict::Deny, Verdict::AllowAlways],
                "{on}"
            );
            let over = at(Class::Conflict, "asker_over", Stage::Handler);
            assert_eq!(why(home.says(&me, left, "allow_once").await), over, "{on}");
            answer(home.says(&me, left, "allow_always").await);
        }
        assert!(is_allowed(&home.checks(line(7, "code")).await), "{on}");
        for stands in home.stands(&me).await {
            answer(home.forget(&me, id_of(&stands)).await);
        }
    }
}

/// A person is asked once for what every run of a feed would ask them while
/// nobody watches: the next one finds the card of the one before, as they left
/// it, whatever differs that no card shows. What reads otherwise, or was begun by
/// something else, has a card of its own, and so has a run that somebody watches.
#[tokio::test]
async fn what_waits_for_a_person_already_is_not_asked_by_the_next_run_nobody_watches() {
    let of_runs = kinds().into_iter().filter(|kind| !kind.of_turn);
    for kind in of_runs {
        let (on, (home, me)) = (kind.line, home_that_asks().await);
        let [feed, another] = [1, 2].map(|at| BegunBy::Standing(StandingId::mint(1, [at; 10])));
        home.begins_by(feed);
        let by_run = |at: u8, code: &str| {
            let (id, mut made) = (RunId::mint(1, [at; 10]), kind.made.clone());
            if let LineKind::Secret { to, .. } = &mut made {
                *to = Reader::Attempt {
                    run: id,
                    attempt: Generation::FIRST,
                };
            }
            let principal = person_of(&me);
            Line {
                by: Actor::Run { id, principal },
                ..asks(&me, 1, code, made)
            }
        };
        let left = asked_card(home.checks_unwatched(by_run(1, "code")).await);
        let was = home.card(&me, left).await;
        assert_eq!((was.state, was.deadline), (CardState::Left, None), "{on}");
        for at in [2, 3] {
            home.clock.advance_ms(MINUTE_MS);
            let mut line = by_run(at, "code");
            line.digest = Digest::of(&[at]);
            let checked = home.checks_unwatched(line).await;
            assert_eq!(asked_card(checked), left, "{on}");
        }
        let waiting = home.waiting(&me).await;
        let waiting: Vec<_> = waiting.iter().map(|it| (it.card, it.revision)).collect();
        assert_eq!(waiting, [(left, was.revision)], "{on}");

        // Other code, another thing, another feed, and whoever waits for it.
        let mut others = vec![asked_card(
            home.checks_unwatched(by_run(4, "other code")).await,
        )];
        let mut other = by_run(5, "code");
        other.facts.push(Fact::said("Path", "/another"));
        others.push(asked_card(home.checks_unwatched(other).await));
        home.begins_by(another);
        others.push(asked_card(home.checks_unwatched(by_run(6, "code")).await));
        home.begins_by(feed);
        others.push(asked_card(home.checks(by_run(7, "code")).await));
        let waiting = home.waiting(&me).await;
        let mut waiting: Vec<_> = waiting.iter().map(|it| it.card).collect();
        let mut all = [&[left][..], &others].concat();
        waiting.sort_by_key(CardId::to_string);
        all.sort_by_key(CardId::to_string);
        assert_eq!(waiting, all, "{on}");

        // Refused, it is asked anew by the next run, and allowed for good by none.
        answer(home.says(&me, left, "deny").await);
        let anew = asked_card(home.checks_unwatched(by_run(8, "code")).await);
        assert!(!all.contains(&anew), "{on}");
        answer(home.says(&me, anew, "allow_always").await);
        let checked = home.checks_unwatched(by_run(9, "code")).await;
        assert!(is_allowed(&checked), "{on}");
    }
}

/// What a person always allows is allowed to the tool, whichever version of it
/// asks. A version that nobody chose has none of that, whatever it asks: it is
/// allowed once, and its card says when it may always be.
#[tokio::test]
async fn an_answer_is_for_every_version_of_a_tool_but_one_that_nobody_chose() {
    let (home, me) = home_that_asks().await;
    // An Aqua has no versions.
    let of_runs = kinds().into_iter().filter(|kind| !kind.of_turn);
    for (nth, kind) in (0_u64..).zip(of_runs) {
        let on = kind.line;
        let by = |number: u64, version: &str, tool: Option<&str>| Line {
            chain: reagents([(
                REAGENT,
                Code {
                    manifest: Digest::of(version.as_bytes()),
                    tool: tool.map(|tool| Digest::of(tool.as_bytes())),
                    is_own: false,
                },
            )]),
            ..asks(&me, 100 * nth + number, "", kind.made.clone())
        };
        home.asked_and(&me, by(1, "1.0.0", Some("tool")), "allow_always")
            .await;
        for (number, version) in [(2, "1.0.0"), (3, "2.0.0")] {
            let checked = home.checks(by(number, version, Some("tool"))).await;
            assert!(is_allowed(&checked), "{on} {version}");
        }
        asked_card(home.checks(by(4, "2.0.0", Some("another"))).await);

        // One that waits, and one that was left by a run that is over.
        let unchosen = |number| by(number, "3.0.0", None);
        let open = asked_card(home.checks(unchosen(5)).await);
        let left = asked_card(home.checks(unchosen(6)).await);
        let cards = home.sanctum.cards();
        let leaves = home
            .sanctum
            .store()
            .write(Lane::Normal, move |tx| cards.leave(tx, left));
        leaves.await.unwrap();
        for (card, may) in [
            (open, vec![Verdict::Deny, Verdict::AllowOnce]),
            (left, vec![Verdict::Deny]),
        ] {
            let shown = home.card(&me, card).await;
            assert_eq!(shown.verdicts, may, "{on}");
            assert!(
                facts(&shown)
                    .iter()
                    .all(|(label, ..)| *label != "Always allow covers")
            );
            let sentence = shown.sentence.unwrap();
            let when = "You can always allow this once you use this version.";
            assert!(sentence.ends_with(when), "{on}: {sentence}");
            let refused = at(Class::Forbidden, "version_not_chosen", Stage::Handler);
            assert_eq!(
                why(home.says(&me, card, "allow_always").await),
                refused,
                "{on}"
            );
        }
        answer(home.says(&me, open, "allow_once").await);
        assert!(is_allowed(&home.checks(unchosen(5)).await), "{on}");
        asked_card(home.checks(unchosen(7)).await);

        // The tool's is all there is to take back, and it is taken from each.
        let [stands] = &home.stands(&me).await[..] else {
            panic!("{on}: one answer")
        };
        answer(home.forget(&me, id_of(stands)).await);
        asked_card(home.checks(by(8, "2.0.0", Some("tool"))).await);
    }
}

/// An Aqua makes versions of what was made in its athanor, and of nothing that
/// ships or comes from a registry: that alone does a card say.
#[tokio::test]
async fn a_card_says_that_an_aqua_makes_versions_of_what_was_made_here_alone() {
    let (home, me) = home_that_asks().await;
    for (number, is_own) in [(1, false), (2, true)] {
        let mut line = asks(&me, number, "a tool", gets("open.example"));
        let code = line.chain.links()[0].code;
        line.chain = reagents([(REAGENT, Code { is_own, ..code })]);
        let card = asked_card(home.checks(line).await);
        let shown = home.card(&me, card).await;
        let said = match is_own {
            true => VERSIONS.replace(", and", ", also ones your Aqua makes, and"),
            false => VERSIONS.to_owned(),
        };
        assert!(facts(&shown).contains(&("Always allow counts for", &said, false)));
        answer(home.says(&me, card, "deny").await);
    }
}

/// What is always allowed is kept for as long as its tool has a version that is
/// chosen: as another is chosen, a tool that has none any more loses all of it,
/// and as the entry goes, every tool that has a version of it does.
#[tokio::test]
async fn an_answer_goes_with_the_last_chosen_version_of_its_tool() {
    let (home, me) = home_that_asks().await;
    let version = |of: &str, by: &str, is_chosen: bool| ToolVersion {
        manifest: Digest::of(of.as_bytes()),
        tool: Digest::of(by.as_bytes()),
        is_chosen,
        is_own: false,
    };
    let by = |number: u64, tool: &str| asks(&me, number, tool, gets("open.example"));
    let is_kept = async |number, tool| is_allowed(&home.checks(by(number, tool)).await);
    let tells = async |now: Vec<ToolVersion>, is_there: bool| {
        let (gate, cards) = (home.sanctum.gate(), home.sanctum.cards());
        let call = gate.admit::<Probe>(&me, raw(json!({}))).await.unwrap();
        let told = home.sanctum.store().write(Lane::Normal, move |tx| {
            let grant = call.enter(tx)?;
            match is_there {
                true => cards.chosen(tx, &grant, &now),
                false => cards.ends(tx, &grant, &now),
            }
        });
        told.await.unwrap();
    };
    for (number, tool) in [(1, "one"), (2, "other"), (3, "beside")] {
        home.asked_and(&me, by(number, tool), "allow_always").await;
    }

    let both = [
        version("1.0.0", "one", true),
        version("2.0.0", "one", false),
        version("3.0.0", "other", true),
    ];
    tells(both.to_vec(), true).await;
    assert!(is_kept(4, "one").await && is_kept(5, "other").await);

    let [first, second, third] = both;
    let is_chosen = false;
    let back = vec![first, second, ToolVersion { is_chosen, ..third }];
    tells(back.clone(), true).await;
    assert!(is_kept(6, "one").await && !is_kept(7, "other").await);
    assert_eq!(home.stands(&me).await.len(), 2);

    // The entry goes, and with it what a tool of it has by now, chosen or not.
    home.asked_and(&me, by(8, "other"), "allow_always").await;
    tells(back, false).await;
    assert!(!is_kept(9, "one").await && !is_kept(10, "other").await);
    assert!(is_kept(11, "beside").await);
    assert_eq!(home.stands(&me).await.len(), 1);
}

/// As a version is chosen, what waits for it says which tool it is from then on,
/// and what waits for one that is chosen no more that it is none: the card may be
/// always allowed then, or may not, and whoever saw it before looks again.
#[tokio::test]
async fn a_card_that_waits_is_of_the_tool_its_version_is_now() {
    let (home, me) = home_that_asks().await;
    let version = |of: &str, is_chosen: bool| ToolVersion {
        manifest: Digest::of(of.as_bytes()),
        tool: Digest::of(b"a tool"),
        is_chosen,
        is_own: false,
    };
    let asked = async |number, version: ToolVersion| {
        let line = asks(&me, number, "", gets("open.example"));
        let code = version.code();
        let chain = reagents([(REAGENT, code)]);
        asked_card(home.checks(Line { chain, ..line }).await)
    };
    let first = asked(1, version("1.0.0", false)).await;
    let second = asked(2, version("2.0.0", true)).await;
    let beside = asked(3, version("another's", false)).await;
    let once = [Verdict::Deny, Verdict::AllowOnce];
    let all = [Verdict::Deny, Verdict::AllowOnce, Verdict::AllowAlways];
    let stands = async |card| {
        let shown = home.card(&me, card).await;
        (shown.verdicts, shown.revision)
    };
    assert_eq!(stands(first).await, (once.to_vec(), 0));
    assert_eq!(stands(second).await, (all.to_vec(), 0));

    let now = [version("1.0.0", true), version("2.0.0", false)];
    let (gate, cards) = (home.sanctum.gate(), home.sanctum.cards());
    let call = gate.admit::<Probe>(&me, raw(json!({}))).await.unwrap();
    let chosen = home.sanctum.store().write(Lane::Normal, move |tx| {
        let grant = call.enter(tx)?;
        cards.chosen(tx, &grant, &now)
    });
    chosen.await.unwrap();
    assert_eq!(stands(first).await, (all.to_vec(), 1));
    assert_eq!(stands(second).await, (once.to_vec(), 1));
    assert_eq!(stands(beside).await, (once.to_vec(), 0));
    answer(home.says(&me, first, "allow_always").await);
}

const WEATHER: &str = "r:local.weather:1.0.0";
const FILES: &str = "r:local.files:1.1.0";
const TEXTS: &str = "r:local.texts:3.0.0";

/// The code of `named`, which is one version of it, and chosen.
fn code_of(named: &str) -> Code {
    Code {
        manifest: Digest::of(named.as_bytes()),
        tool: Some(Digest::of(format!("the tool of {named}").as_bytes())),
        is_own: false,
    }
}

/// `named`, each of which started the next, so that the last asks.
fn through<const N: usize>(named: [&str; N]) -> Chain {
    reagents(named.map(|named| (named, code_of(named))))
}

/// An answer for good is to whoever asked with all that it was started by, in that
/// order, and to nobody else: not to what asked by itself, to what started it, or to
/// it where something else did. What began itself is one. That holds for each kind of
/// line, as it is looked up, as a card that waits is settled by it, and as it is taken
/// back.
#[tokio::test]
async fn an_answer_is_for_the_reagents_that_asked_through_one_another_and_no_others() {
    let (home, me) = home_that_asks().await;
    let of_runs = kinds().into_iter().filter(|kind| !kind.of_turn);
    for (nth, kind) in (0_u64..).zip(of_runs) {
        let on = kind.line;
        let by = |number: u64, chain: Chain| Line {
            chain,
            ..asks(&me, 100 * nth + number, "", kind.made.clone())
        };
        let others = || {
            [
                through([FILES]),
                through([WEATHER]),
                through([FILES, WEATHER]),
                through([TEXTS, FILES]),
                through([WEATHER, TEXTS, FILES]),
                through([TEXTS, WEATHER, FILES]),
            ]
        };
        // What each of the others waits for is answered by none of this.
        let mut waiting = Vec::new();
        for (number, chain) in (10..).zip(others()) {
            waiting.push(asked_card(home.checks(by(number, chain)).await));
        }
        let same = asked_card(home.checks(by(1, through([WEATHER, FILES]))).await);
        let asked = by(2, through([WEATHER, FILES]));
        home.asked_and(&me, asked, "allow_always").await;
        let open: Vec<_> = home.waiting(&me).await.iter().map(|it| it.card).collect();
        assert!(!open.contains(&same), "{on}");
        assert!(waiting.iter().all(|card| open.contains(card)), "{on}");

        for (number, chain) in [
            (3, through([WEATHER, FILES])),
            (4, through([WEATHER, WEATHER, FILES, FILES])),
        ] {
            assert!(is_allowed(&home.checks(by(number, chain)).await), "{on}");
        }
        for (number, chain) in (20..).zip(others()) {
            asked_card(home.checks(by(number, chain)).await);
        }

        // By itself it is another, and taking back the one leaves the other.
        home.asked_and(&me, by(5, through([FILES])), "allow_always")
            .await;
        let named = |it: &Value| it["caller"].as_str().unwrap().to_owned();
        let mut stands = home.stands(&me).await;
        stands.sort_by_key(|it| std::cmp::Reverse(named(it)));
        let whom: Vec<_> = stands.iter().map(named).collect();
        let both = "r:local.weather through r:local.files";
        assert_eq!(whom, [both, "r:local.files"], "{on}");
        answer(home.forget(&me, id_of(&stands[0])).await);
        asked_card(home.checks(by(6, through([WEATHER, FILES]))).await);
        let itself = by(7, through([FILES]));
        assert!(is_allowed(&home.checks(itself).await), "{on}");
        answer(home.forget(&me, id_of(&stands[1])).await);
        for it in home.waiting(&me).await {
            answer(home.says(&me, it.card, "deny").await);
        }
    }
}

/// A card names the one that began first and each that it goes through, each at its
/// version, and says that always allowing it is for just these together.
#[tokio::test]
async fn a_card_says_who_asks_through_whom() {
    const ALREADY: &str = "and cards already waiting for the same";
    let (home, me) = home_that_asks().await;
    let named = "r:local.weather through r:local.texts through r:local.files";
    let counts = format!("Only {named}. Every version of each you use from the same maker");
    for (number, is_own) in [(1, false), (2, true)] {
        let own = Code {
            is_own,
            ..code_of(WEATHER)
        };
        let [texts, files] = [TEXTS, FILES].map(|it| (it, code_of(it)));
        let line = Line {
            chain: reagents([(WEATHER, own), texts, files]),
            ..asks(&me, number, "", gets("open.example"))
        };
        let card = asked_card(home.checks(line).await);
        let shown = home.card(&me, card).await;
        let facts = facts(&shown);
        let through = format!("{TEXTS}, {FILES}");
        let begins = [("Asked by", WEATHER, false), ("Through", &through, false)];
        assert_eq!(facts[..2], begins);
        let counts = match is_own {
            true => format!("{counts}, also ones your Aqua makes, {ALREADY}"),
            false => format!("{counts}, {ALREADY}"),
        };
        assert!(facts.contains(&("Always allow counts for", &counts, false)));
        answer(home.says(&me, card, "deny").await);
    }

    // As many as a run may be deep, each called by as much as one may be.
    let long = ["a", "b", "c", "d", "e", "f", "g", "h", "i"].map(|it| {
        let (publisher, name) = (it.repeat(39), it.repeat(63));
        format!("r:{publisher}.{name}:1.0.0")
    });
    let line = Line {
        chain: reagents(long.each_ref().map(|it| (it.as_str(), code_of(it)))),
        ..asks(&me, 3, "", gets("open.example"))
    };
    let card = asked_card(home.checks(line).await);
    answer(home.says(&me, card, "allow_always").await);
    let [stands] = &home.stands(&me).await[..] else {
        panic!("one answer")
    };
    let whom = stands["caller"].as_str().unwrap();
    assert!(
        long.iter()
            .all(|it| whom.contains(it.trim_end_matches(":1.0.0")))
    );
}

/// Of two makers' versions by one name of which one started the other, the card says
/// whose each is, and that always allowing it is for those two: it is for neither alone.
#[tokio::test]
async fn a_card_tells_two_makers_of_one_name_apart() {
    let (home, me) = home_that_asks().await;
    let of = |version: &str, maker: &str| Code {
        manifest: Digest::of(version.as_bytes()),
        tool: Some(Digest::of(maker.as_bytes())),
        is_own: false,
    };
    let [first, second] = ["r:local.twice:1.0.0", "r:local.twice:2.0.0"];
    let (one, another) = (of(first, "one"), of(second, "another"));
    let line = |number, chain| Line {
        chain,
        ..asks(&me, number, "", gets("open.example"))
    };
    let both = || reagents([(first, one), (second, another)]);
    let card = asked_card(home.checks(line(1, both())).await);
    let shown = home.card(&me, card).await;
    let whom = "r:local.twice, from one maker, through r:local.twice, from another maker";
    let said = format!(
        "Only {whom}. Every version of each you use from the same maker, and cards already waiting \
         for the same"
    );
    assert!(facts(&shown).contains(&("Always allow counts for", &said, false)));
    answer(home.says(&me, card, "allow_always").await);
    let stands = home.stands(&me).await;
    assert_eq!(stands[0]["caller"], format!("{whom},"));
    assert!(is_allowed(&home.checks(line(2, both())).await));
    for (number, alone) in [(3, (first, one)), (4, (second, another))] {
        asked_card(home.checks(line(number, reagents([alone]))).await);
    }
    // One that started its own later version is one tool still.
    let later = of("r:local.twice:1.1.0", "one");
    let itself = reagents([(first, one), ("r:local.twice:1.1.0", later)]);
    let card = asked_card(home.checks(line(5, itself)).await);
    let counts = home.card(&me, card).await;
    let counts = said_of(&counts);
    assert!(
        counts.starts_with("Every version of r:local.twice you use"),
        "{counts}"
    );
}

/// Whom a card says that always allowing it counts for.
fn said_of(card: &Card) -> String {
    let counts = |it: &&sanctum::ops::system::Fact| it.label == "Always allow counts for";
    card.facts.iter().find(counts).unwrap().value.clone()
}

/// A version that nobody chose is allowed nothing for good wherever it stands among
/// those that ask. As it is chosen, what waits may be always allowed, and as it is
/// chosen no more that ends: the answers go with the last chosen version of any tool
/// they name, and with its entry.
#[tokio::test]
async fn whoever_asks_through_others_is_allowed_for_good_while_each_of_them_is_chosen() {
    let (home, me) = home_that_asks().await;
    let version = |named: &str, is_chosen: bool| ToolVersion {
        manifest: Digest::of(named.as_bytes()),
        tool: Digest::of(format!("the tool of {named}").as_bytes()),
        is_chosen,
        is_own: false,
    };
    let tells = async |now: ToolVersion, is_there: bool| {
        let (gate, cards) = (home.sanctum.gate(), home.sanctum.cards());
        let call = gate.admit::<Probe>(&me, raw(json!({}))).await.unwrap();
        let told = home.sanctum.store().write(Lane::Normal, move |tx| {
            let grant = call.enter(tx)?;
            match is_there {
                true => cards.chosen(tx, &grant, &[now]),
                false => cards.ends(tx, &grant, &[now]),
            }
        });
        told.await.unwrap();
    };
    let named = [WEATHER, TEXTS, FILES];
    let mut numbers = 1_u64..;
    let mut line = |without: Option<&str>| Line {
        chain: reagents(named.map(|it| {
            let code = version(it, without != Some(it)).code();
            (it, code)
        })),
        ..asks(&me, numbers.next().unwrap(), "", gets("open.example"))
    };
    let once = [Verdict::Deny, Verdict::AllowOnce];
    let all = [Verdict::Deny, Verdict::AllowOnce, Verdict::AllowAlways];
    for one in named {
        let asked = line(Some(one));
        let waits = asked_card(home.checks(asked).await);
        let shown = home.card(&me, waits).await;
        assert_eq!(shown.verdicts, once, "{one}");
        let sentence = shown.sentence.unwrap();
        let when = "You can always allow this once you use these versions of each reagent.";
        assert!(sentence.ends_with(when), "{one}: {sentence}");
        let refused = why(home.says(&me, waits, "allow_always").await);
        assert_eq!(refused.1, "version_not_chosen", "{one}");

        // It is chosen while that waits, and no more, and again.
        for (is_chosen, may) in [(true, &all[..]), (false, &once), (true, &all)] {
            tells(version(one, is_chosen), true).await;
            assert_eq!(home.card(&me, waits).await.verdicts, may, "{one}");
        }
        answer(home.says(&me, waits, "allow_always").await);
        assert!(is_allowed(&home.checks(line(None)).await), "{one}");
        // The very same with one of them not chosen has none of that.
        for other in named {
            let asked = asked_card(home.checks(line(Some(other))).await);
            answer(home.says(&me, asked, "deny").await);
        }

        // It goes with the last chosen version of any of them, and with its entry.
        for is_there in [true, false] {
            let waits = asked_card(home.checks(line(Some(one))).await);
            tells(version(one, false), is_there).await;
            assert_eq!(home.stands(&me).await.len(), 0, "{one}");
            let mut waiting = home.waiting(&me).await.into_iter();
            let stays = waiting.any(|it| it.card == waits);
            assert_eq!(stays, is_there, "{one}");
            let asked = asked_card(home.checks(line(None)).await);
            answer(home.says(&me, asked, "allow_always").await);
            if is_there {
                answer(home.says(&me, waits, "deny").await);
            }
        }
        tells(version(one, false), true).await;
    }
}

/// What a tool may always use a credential for is the same however its manifest
/// orders where that goes, and however often it says it.
#[tokio::test]
async fn an_answer_to_a_credentials_line_holds_however_a_manifest_orders_it() {
    let home = home();
    let me = home.alice().await;
    let mut key = a_key("Key", "api_key", KEY, 1);
    key["destination"]["hosts"] = json!(["api.example.com", "b.example.com"]);
    key["destination"]["methods"] = json!(["GET", "POST"]);
    home.stores(&me, key).await;
    let line = |number: u64, hosts: &[&str], methods: &[Method]| {
        let mut kind = credential("openai");
        if let LineKind::Credential { destination, .. } = &mut kind {
            let hosts = hosts.iter().map(|it| HostPattern::parse(it).unwrap());
            destination.hosts = hosts.collect();
            destination.methods = methods.to_vec();
        }
        asks(&me, number, "tool", kind)
    };
    let (one, other) = ("api.example.com", "b.example.com");
    let first = line(1, &[one, other], &[Method::Get, Method::Post]);
    home.asked_and(&me, first, "allow_always").await;
    let again = [Method::Post, Method::Get, Method::Post];
    assert!(is_allowed(
        &home.checks(line(2, &[other, one, one], &again)).await
    ));
    // One that may send less by it asks all the same.
    asked_card(
        home.checks(line(3, &[one], &[Method::Get, Method::Post]))
            .await,
    );
}

/// What a tool is always allowed at a host is what its manifest named as it
/// asked. A version of it that may send there by more asks again, and so does
/// one that would send so that anybody on the way reads it.
#[tokio::test]
async fn an_answer_to_a_request_is_for_the_methods_and_schemes_it_was_asked_with() {
    let home = home();
    let me = home.alice().await;
    let to = |number: u64, schemes: &[Scheme], methods: &[Method]| {
        let kind = LineKind::Http {
            host: "example.com".to_owned(),
            schemes: schemes.to_vec(),
            methods: methods.to_vec(),
        };
        asks(&me, number, "tool", kind)
    };
    const HTTPS: &[Scheme] = &[Scheme::Https];
    home.asked_and(
        &me,
        to(1, HTTPS, &[Method::Get, Method::Head]),
        "allow_always",
    )
    .await;
    // In whichever order its manifest has them.
    let again = to(2, HTTPS, &[Method::Head, Method::Get, Method::Get]);
    assert!(is_allowed(&home.checks(again).await));
    let all = [Method::Get, Method::Head, Method::Post];
    for (number, schemes, methods, about) in [
        (
            3,
            HTTPS,
            &all[..],
            "Send GET, HEAD and POST requests to example.com over https",
        ),
        (
            4,
            HTTPS,
            &all[2..],
            "Send POST requests to example.com over https",
        ),
        (
            5,
            &[Scheme::Http, Scheme::Https][..],
            &all[..2],
            "Send GET and HEAD requests to example.com over https and http",
        ),
    ] {
        let card = asked_card(home.checks(to(number, schemes, methods)).await);
        let shown = home.card(&me, card).await;
        assert!(facts(&shown).contains(&("Always allow covers", about, false)));
    }
}

/// A card is open for five minutes, whoever asks: a run, a turn, or a call that
/// needs a signature. By the home's clock: whoever answers later is told that it
/// has expired. One that was left for its person has no end.
#[tokio::test]
async fn a_card_waits_five_minutes_whoever_asks() {
    let (home, me) = home_that_asks().await;
    let ends = home.sanctum.store().now().0 + 5 * MINUTE_MS;
    let of_run = |number| asks(&me, number, "code", drops());
    let [first, second, left] = [1, 2, 3].map(of_run);
    let first = asked_card(home.checks(first).await);
    let second = asked_card(home.checks(second).await);
    let left = asked_card(home.checks(left).await);
    let (cards, store) = (home.sanctum.cards(), home.sanctum.store());
    let leaves = store.write(Lane::Normal, move |tx| cards.leave(tx, left));
    leaves.await.unwrap();
    let turns = step(asks(&me, 4, "aqua", fetches("r:local.http")));
    let turns = asked_card(home.checks(turns).await);
    let signs = asked(home.put(&me, raw(a_key("OpenAI", "api_key", KEY, 2))).await);
    for (card, deadline) in [
        (first, Some(ends)),
        (turns, Some(ends)),
        (signs, Some(ends)),
        (left, None),
    ] {
        assert_eq!(home.card(&me, card).await.deadline, deadline);
    }

    home.clock.advance_ms(5 * MINUTE_MS - 1);
    answer(home.says(&me, first, "allow_once").await);
    home.clock.advance_ms(1);
    let args = json!({ "card": second, "revision": 0, "verdict": "allow_once" });
    let late = home.settle(&me, raw(args)).await.unwrap_err();
    assert_eq!(late.refusal().message, "This card has timed out.");
    let waiting = home.waiting(&me).await;
    let waiting: Vec<_> = waiting.iter().map(|it| it.card).collect();
    assert_eq!(waiting, [left]);
}

/// Two calls ask for the same, each on its own card, and she says *Always allow*
/// on the other. What she said of this one is the answer to it all the same: her
/// no, and that she said nothing in its time. A yes is a yes, and while this card
/// waits still, what she always allows is done with it.
#[tokio::test]
async fn what_she_said_on_the_card_of_a_call_comes_before_what_she_always_allows() {
    type AsIs = fn(Line) -> Line;
    for asker in [std::convert::identity as AsIs, step] {
        for (own, comes_to) in [
            (Some("deny"), Err("line_denied")),
            (None, Err("line_unanswered")),
            (Some("allow_once"), Ok(())),
        ] {
            let (home, me) = home_that_asks().await;
            let line = |number| asker(asks(&me, number, "code", tool("Mail", "send")));
            let this = asked_card(home.checks(line(1)).await);
            match own {
                Some(verdict) => drop(answer(home.says(&me, this, verdict).await)),
                None => home.clock.advance_ms(5 * MINUTE_MS),
            }
            let other = asked_card(home.checks(line(2)).await);
            answer(home.says(&me, other, "allow_always").await);
            let again = home.checks(line(1)).await;
            match comes_to {
                Ok(()) => assert!(is_allowed(&again), "{own:?}"),
                Err(why) => assert_eq!(refused(again), why, "{own:?}"),
            }
            // Of any other call the standing yes is the answer.
            assert!(is_allowed(&home.checks(line(3)).await), "{own:?}");
        }
    }
}

/// What she always allows is the answer to each card that waits for the same: it
/// waits no more, whoever asked is told a yes, and nobody can say no by then to
/// what is done. A card for anything else waits on.
#[tokio::test]
async fn what_she_always_allows_answers_every_card_that_it_covers() {
    type AsIs = fn(Line) -> Line;
    for asker in [std::convert::identity as AsIs, step] {
        let (home, me) = home_that_asks().await;
        home.served.declares("Mail", "read", "reads a message");
        let same = |number| asker(asks(&me, number, "code", tool("Mail", "send")));
        let other = || asker(asks(&me, 9, "code", tool("Mail", "read")));
        let mut cards = Vec::new();
        for line in [same(1), same(2), same(3), other()] {
            cards.push(asked_card(home.checks(line).await));
        }
        let waiting = async || {
            let waiting = home.waiting(&me).await.into_iter();
            waiting.map(|it| it.card).collect::<Vec<_>>()
        };
        assert_eq!(waiting().await.len(), 4);
        answer(home.says(&me, cards[1], "allow_always").await);
        assert_eq!(waiting().await, [cards[3]]);
        for card in [cards[0], cards[2]] {
            let no = json!({ "card": card, "revision": 1, "verdict": "deny" });
            let late = home.settle(&me, raw(no)).await.unwrap_err();
            assert_eq!(late.refusal().reason.as_str(), "card_settled");
            let (sanctum, store) = (home.sanctum.clone(), home.sanctum.store());
            let became = store.write(Lane::Normal, move |tx| sanctum.cards().settled(tx, card));
            assert!(became.await.unwrap().unwrap().allowed);
        }
        for number in 1..=4 {
            assert!(is_allowed(&home.checks(same(number)).await), "{number}");
        }
        // It was the answer to each: taken back, none of them lets on any more.
        let stands = home.stands(&me).await;
        answer(
            home.forget(&me, stands[0]["answer"].as_str().unwrap())
                .await,
        );
        for number in 1..=3 {
            assert_eq!(refused(home.checks(same(number)).await), "line_denied");
        }
    }
}

/// She allows a step once and the same always on another card. The step goes on by
/// the one or the other, and what she allowed once is used by it: no later step is
/// let on by that.
#[tokio::test]
async fn what_is_done_by_a_standing_yes_leaves_no_yes_behind() {
    let (home, me) = home_that_asks().await;
    let line = |number| step(asks(&me, number, "code", tool("Mail", "send")));
    let [this, other] = [
        asked_card(home.checks(line(1)).await),
        asked_card(home.checks(line(2)).await),
    ];
    answer(home.says(&me, this, "allow_once").await);
    answer(home.says(&me, other, "allow_always").await);
    assert!(is_allowed(&home.checks(line(1)).await));
    let (sanctum, turn, now) = (home.sanctum.clone(), line(1), 1);
    let used = home.sanctum.store().write(Lane::Normal, move |tx| {
        sanctum.cards().is_used_up(tx, turn.by, turn.fence, now)
    });
    assert!(used.await.unwrap());
}

/// Who asks: one tool that a turn calls, or tools that started one another.
const WHO_ASKS: [fn(Line) -> Line; 2] = [step, by_three];

/// `line`, as three tools ask it that started one another.
fn by_three(line: Line) -> Line {
    let chain = through([WEATHER, TEXTS, FILES]);
    Line { chain, ..line }
}

/// What was allowed once ends with the place that it was allowed at, where its person
/// ends that from elsewhere or takes off the passkey that let them in there: they are
/// asked again. Whoever signs out there themselves has what they allowed done still, and
/// so has any other place of theirs. It is so of what tools ask through one another as well.
#[tokio::test]
async fn what_was_allowed_once_ends_with_the_place_it_was_allowed_at() {
    for (how, ends, by) in [
        ("left alone", false),
        ("signed out there", false),
        ("signed out from elsewhere", true),
        ("signed out everywhere else", true),
        ("computer removed", true),
        ("passkey taken off", true),
        ("passkey taken off after they signed out there", true),
    ]
    .into_iter()
    .flat_map(|(how, ends)| WHO_ASKS.map(|by| (how, ends, by)))
    {
        let home = home();
        let other = alice().with_another_passkey();
        let serves = |log| home.directory.serve(&other.identifier, log);
        serves(other.log.clone());
        let me = home.alice().await;
        home.served.declares("Mail", "send", "sends a message");
        let line = |number| by(asks(&me, number, "code", tool("Mail", "send")));
        let there = if how == "computer removed" {
            let device = super::sessions::device_of(&home.lets_device_in(&alice()).await);
            home.unlocks(&device, &alice()).await.caller
        } else {
            home.signs_in(&other).await.unwrap().0
        };
        home.asked_and(&there, line(1), "allow_once").await;
        home.asked_and(&me, line(2), "allow_once").await;
        if how.ends_with("signed out there") {
            let session = there.session().unwrap().id();
            answer(home.ends_session(&there, session).await);
        }
        match how {
            "signed out from elsewhere" => home.signs_out_of(&me, &alice(), &there).await,
            "signed out everywhere else" => home.signs_out_elsewhere(&me).await,
            "computer removed" => home.removes_device(&me, &alice()).await,
            how if how.starts_with("passkey taken off") => {
                serves(other.without_its_passkey());
                testing::follow_all(&home.sanctum).await;
            }
            _ => {}
        }
        assert_eq!(home.acts(&there).await, how == "left alone", "{how}");
        assert_eq!(home.asks_again(line(1)).await, ends, "{how}");
        let is_done = is_allowed(&home.checks(line(1)).await);
        assert_eq!(is_done, !ends, "{how}");
        let by_me = home.checks(line(2)).await;
        assert!(is_allowed(&by_me), "{how}: it was allowed at another place");
    }
}

/// The same of a chat that is disconnected, paired anew or paused, or that may allow
/// nothing more, and of nothing that leaves it as it is.
#[tokio::test]
async fn what_was_allowed_once_in_a_chat_ends_with_that_chat() {
    for (how, ends, by) in [
        ("left alone", false),
        ("signed out everywhere else", false),
        ("disconnected", true),
        ("paired anew", true),
        ("paused", true),
        ("paused and resumed", true),
        ("it may allow no more", true),
        ("it may allow still", false),
    ]
    .into_iter()
    .flat_map(|(how, ends)| WHO_ASKS.map(|by| (how, ends, by)))
    {
        let (home, me) = home_that_asks().await;
        home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
            .await;
        let (standing, code) = home.pairs(&me).await;
        let chat = home.redeems(&code).await.unwrap();
        allows_once(&home.sanctum, standing, true).await;
        home.begins_by(BegunBy::Standing(standing));
        let line = |number| by(asks(&me, number, "code", gets("example.com")));
        home.asked_and(&chat, line(1), "allow_once").await;
        home.asked_and(&me, line(2), "allow_once").await;
        let updates = async |said: &str, so: bool| {
            let args = json!({ "channel": standing, said: so });
            answer(home.updates(&me, args).await);
        };
        match how {
            "signed out everywhere else" => {
                drop(home.signs_in(&alice()).await.unwrap());
                home.signs_out_elsewhere(&me).await;
            }
            "disconnected" => drop(answer(home.lets_go(&me, standing).await)),
            "paired anew" => {
                let (_, code) = home.pairs(&me).await;
                home.redeems(&code).await.unwrap();
            }
            "paused" => updates("paused", true).await,
            "paused and resumed" => {
                updates("paused", true).await;
                updates("paused", false).await;
            }
            "it may allow no more" => updates("allow_once", false).await,
            "it may allow still" => updates("allow_once", true).await,
            _ => {}
        }
        assert_eq!(home.asks_again(line(1)).await, ends, "{how}");
        let is_done = is_allowed(&home.checks(line(1)).await);
        assert_eq!(is_done, !ends, "{how}");
        let by_me = home.checks(line(2)).await;
        assert!(is_allowed(&by_me), "{how}: it was allowed at another place");
    }
}

/// What tools that started one another are always allowed answers what waits for the same
/// tools, and goes on though the place where that was said ends. What was allowed once
/// there ends with it.
#[tokio::test]
async fn what_is_always_allowed_outlives_the_place_it_was_allowed_at() {
    let home = home();
    let other = alice().with_another_passkey();
    home.directory.serve(&other.identifier, other.log.clone());
    let me = home.alice().await;
    home.served.declares("Mail", "send", "sends a message");
    let line = |number| by_three(asks(&me, number, "", tool("Mail", "send")));
    let part = |number| Line {
        chain: through([TEXTS, FILES]),
        ..line(number)
    };
    let there = home.signs_in(&other).await.unwrap().0;
    let waits = asked_card(home.checks(line(1)).await);
    home.asked_and(&there, part(2), "allow_once").await;
    home.asked_and(&there, line(3), "allow_always").await;
    assert!(home.waiting(&me).await.iter().all(|it| it.card != waits));
    let log = other.without_its_passkey();
    home.directory.serve(&other.identifier, log);
    testing::follow_all(&home.sanctum).await;
    assert!(!home.acts(&there).await);
    assert!(is_allowed(&home.checks(line(4)).await), "for good");
    assert!(home.asks_again(part(2)).await, "once ends");
    asked_card(home.checks(part(5)).await);
}

/// Somebody who was removed and is allowed again comes in by their device anew. What they
/// always allowed is as it was. Nothing that they allowed once is, nor any place they were
/// at, and none of it comes back by itself.
#[tokio::test]
async fn whoever_is_allowed_again_has_what_they_always_allowed_and_nothing_they_allowed_once() {
    let home = super::sessions::home_of_both();
    let admin = home.alice().await;
    let theirs = home.bob_comes(&admin).await;
    home.served.declares("Mail", "send", "sends a message");
    let line = |number| by_three(asks(&theirs, number, "", tool("Mail", "send")));
    let part = |number| Line {
        chain: through([TEXTS, FILES]),
        ..line(number)
    };
    let device = super::sessions::device_of(&home.lets_device_in(&bob()).await);
    let there = home.unlocks(&device, &bob()).await.caller;
    home.asked_and(&there, part(1), "allow_once").await;
    home.asked_and(&there, line(2), "allow_always").await;
    assert!(!home.asks_again(part(1)).await);
    super::door::keeps_out(&home, &admin, &bob()).await;
    let is_out = async || !home.acts(&there).await && !home.acts(&device).await;
    assert!(is_out().await);
    super::door::lets_back(&home, &admin, &bob()).await;
    assert!(is_out().await, "nothing comes back by itself");
    let back = super::sessions::device_of(&home.lets_device_in(&bob()).await);
    assert!(home.acts(&back).await);
    assert!(!home.acts(&there).await, "the session before is over");
    assert!(home.asks_again(part(1)).await, "once is over");
    asked_card(home.checks(part(3)).await);
    assert!(is_allowed(&home.checks(line(4)).await), "for good");
}

/// What nobody answered is neither allowed nor denied, and the same is not asked
/// a second time by the turn or the run that asked it: no card comes of it. It
/// is asked by another anew.
#[tokio::test]
async fn what_nobody_answered_is_not_asked_again_by_whoever_asked() {
    let (home, me) = home_that_asks().await;
    let of_run = |number| asks(&me, number, "code", drops());
    let of_turn = || step(asks(&me, 2, "aqua", fetches("r:local.http")));
    asked_card(home.checks(of_run(1)).await);
    asked_card(home.checks(of_turn()).await);
    home.clock.advance_ms(5 * MINUTE_MS);
    for line in [of_run(1), of_turn(), of_run(1), of_turn()] {
        assert_eq!(refused(home.checks(line).await), "line_unanswered");
    }
    assert!(home.waiting(&me).await.is_empty());
    // Another number is another question, and what is always allowed needs none.
    let anew = asked_card(home.checks(of_run(3)).await);
    answer(home.says(&me, anew, "allow_always").await);
    assert!(is_allowed(&home.checks(of_run(4)).await));
    assert_eq!(refused(home.checks(of_run(1)).await), "line_unanswered");
}

/// Nobody is asked by a run that would be over before they had their time to
/// answer.
#[tokio::test]
async fn nobody_is_asked_for_less_than_five_minutes() {
    let (home, me) = home_that_asks().await;
    let now = home.sanctum.store().now().0;
    let line = |number, until| Line {
        until: Some(until),
        ..asks(&me, number, "code", drops())
    };
    let ends = now + 5 * MINUTE_MS;
    let short = home.checks(line(1, ends - 1)).await;
    assert_eq!(refused(short), "line_unanswered");
    assert!(home.waiting(&me).await.is_empty());
    let card = asked_card(home.checks(line(2, ends)).await);
    assert_eq!(home.card(&me, card).await.deadline, Some(ends));
    // What they always allow is let on however little time is left.
    answer(home.says(&me, card, "allow_always").await);
    assert!(is_allowed(&home.checks(line(3, now + 1)).await));
}

/// A card ends at its time though nobody looks at it, and whoever waits is owed
/// the word. Until then a home that rests is to be opened again for it.
#[tokio::test]
async fn a_card_ends_at_its_time_though_no_page_is_open() {
    let (home, me) = home_that_asks().await;
    let (closes, token) = prima::task::Token::new();
    let ends = testing::ends_cards(&home.sanctum, token);
    let looks = async {
        assert_eq!(home.sanctum.next_wake().await, Ok(None));
        // The second is raised while the first is waited for.
        let first = asked_card(home.checks(asks(&me, 1, "code", drops())).await);
        let at = home.sanctum.store().now().0 + 5 * MINUTE_MS;
        home.clock.advance_ms(MINUTE_MS);
        let turns = step(asks(&me, 2, "aqua", fetches("r:local.http")));
        let second = asked_card(home.checks(turns).await);
        let next = home.sanctum.next_wake().await.unwrap();
        assert_eq!(next.map(|at| at.0), Some(at));
        let state = async |card| testing::card_stands(&home.sanctum, card).await;
        for (card, after) in [(first, 4 * MINUTE_MS), (second, MINUTE_MS)] {
            home.clock.advance_ms(after - 1);
            tokio::time::sleep(std::time::Duration::from_millis(1_500)).await;
            assert_eq!(state(card).await, ("open", 0));
            home.clock.advance_ms(1);
            let owed = home.owed();
            let late = async {
                while state(card).await.0 == "open" {
                    tokio::time::sleep(std::time::Duration::from_millis(10)).await;
                }
            };
            let wait = std::time::Duration::from_secs(30);
            tokio::time::timeout(wait, late).await.expect("it ends");
            assert_eq!((state(card).await, home.owed()), (("expired", 1), owed + 1));
        }
        assert_eq!(home.sanctum.next_wake().await, Ok(None));
        closes.cancel();
    };
    let (ended, ()) = tokio::join!(ends, looks);
    assert_eq!(ended, prima::task::Exit::Done);
}

/// What a card was to keep only while it waited goes from its row as it is
/// answered: whoever reads the change is not told it, and all else stays.
#[tokio::test]
async fn what_a_card_keeps_while_it_waits_goes_as_it_is_answered() {
    let (home, me) = home_that_asks().await;
    let ask = |number| {
        let mut line = http(run(), person_of(&me), number, "code");
        let page = Fact::whole("Path", "/hooks/token-in-a-path");
        line.facts.extend(page.into_iter().map(Fact::passing));
        line
    };
    let mut cards = home.cards(&me).await;
    for (number, verdict) in [(1, "deny"), (2, "allow_once"), (3, "allow_always")] {
        let card = asked_card(home.checks(ask(number)).await);
        let shown = cards.next().await.unwrap().data;
        assert_eq!((shown.card, shown.state), (card, CardState::Open));
        assert_eq!(said(&shown, "Path"), Some("/hooks/token-in-a-path"));
        answer(home.says(&me, card, verdict).await);
        let settled = cards.next().await.unwrap().data;
        assert_eq!((settled.card, settled.state), (card, CardState::Settled));
        assert_eq!(said(&settled, "Path"), None, "{verdict}");
        assert_eq!(said(&settled, "Address"), Some("example.com"));
    }
    // Left for its person it waits still.
    let mut other = ask(4);
    other.chain = reagents([(REAGENT, Code::whole(Digest::of(b"other code")))]);
    let left = home.leaves(other).await;
    let shown = home.card(&me, left).await;
    assert_eq!(said(&shown, "Path"), Some("/hooks/token-in-a-path"));
}

/// So do what a write would leave in a file and what an ask would do, however their
/// card ends, and no other row of the home has any of it. No run that is over writes
/// anything, so the card that one leaves has none of it from the first, and the next
/// that would write something else is asked about on that same card.
#[tokio::test]
async fn what_would_be_done_is_in_no_row_once_its_card_is_over() {
    const WHAT: &str = "call Tomas";
    let (home, me) = asks_at(home_in_a_file()).await;
    let (folder, _) = home.file.as_ref().unwrap();
    let keeps = |text: &str| {
        let rows = |sql: &str| arca::testkit::read_by_hand(&folder.0, sql).into_iter();
        let tables = rows("SELECT name FROM sqlite_master WHERE type = 'table'");
        let has = |(_, value): (String, String)| value.contains(text);
        tables
            .flatten()
            .any(|(_, table)| rows(&format!("SELECT * FROM {table}")).flatten().any(has))
    };
    // The next change of a card, and what it says would be done.
    let mut cards = home.cards(&me).await;
    let mut changes = async || {
        let next = tokio::time::timeout(std::time::Duration::from_secs(30), cards.next());
        let shown = next.await.expect("a card changes").unwrap().data;
        let writes = json!(shown.writes);
        let text = writes["parts"][0]["text"].as_str().map(str::to_owned);
        let says = shown.payload.or(text);
        (shown.card, shown.state, says)
    };
    let waits = |card| (card, CardState::Open, Some(WHAT.to_owned()));
    let mut number = 0;
    let mut next = |kind: &LineKind| {
        number += 1;
        asks(&me, number, &format!("code {number}"), kind.clone())
    };
    for kind in [writing(WHAT), ask("call", "Calls somebody", WHAT)] {
        for verdict in ["deny", "allow_once", "allow_always"] {
            let card = asked_card(home.checks(next(&kind)).await);
            assert_eq!(changes().await, waits(card));
            assert!(keeps(WHAT));
            answer(home.says(&me, card, verdict).await);
            assert_eq!(changes().await, (card, CardState::Settled, None));
            assert!(!keeps(WHAT), "{verdict}");
        }
        for ends in [CardState::Withdrawn, CardState::Expired] {
            let line = next(&kind);
            let by = line.by;
            let card = asked_card(home.checks(line).await);
            assert_eq!(changes().await, waits(card));
            if ends == CardState::Expired {
                home.clock.advance_ms(5 * MINUTE_MS);
            }
            let (cards, store) = (home.sanctum.cards(), home.sanctum.store());
            let over = store.write(Lane::Normal, move |tx| {
                cards.withdraw(tx, by, Withdrawal::AskerEnded)
            });
            over.await.unwrap();
            assert_eq!(changes().await, (card, ends, None));
            assert!(!keeps(WHAT), "{ends:?}");
        }
    }

    let writes = |number, text| asks(&me, number, "code", writing(text));
    let left = asked_card(home.checks_unwatched(writes(100, WHAT)).await);
    assert_eq!(changes().await, (left, CardState::Left, None));
    assert!(!keeps(WHAT));
    let another = home.checks_unwatched(writes(101, "call Ann")).await;
    assert_eq!(asked_card(another), left);
}

/// Nobody is asked about a write that they cannot read: whoever asks is told so, and
/// nothing is kept of it. Where no card is raised nobody has to say what it leaves: it
/// is allowed already, its card waits, or the run is over as it asks.
#[tokio::test]
async fn a_write_is_asked_about_only_with_what_it_leaves() {
    let (home, me) = home_that_asks().await;
    let asks = |number, by: &str, kind| asks(&me, number, by, kind);
    asked_card(home.checks(asks(1, "code", drops())).await);
    let before = home.waiting(&me).await.len();
    let (cards, line) = (home.sanctum.cards(), asks(2, "code", unshown()));
    let checked = home
        .sanctum
        .store()
        .write(Lane::Normal, move |tx| cards.check(tx, line));
    assert_eq!(checked.await.map(drop), Err(WRITE_NOT_SHOWN));
    assert_eq!(home.waiting(&me).await.len(), before);

    let card = asked_card(home.checks(asks(2, "code", writing("call Tomas"))).await);
    let waits = home.checks(asks(2, "code", unshown())).await;
    assert_eq!(asked_card(waits), card);
    answer(home.says(&me, card, "allow_once").await);
    assert!(is_allowed(&home.checks(asks(2, "code", unshown())).await));

    let card = asked_card(home.checks(asks(3, "code", writing("call Tomas"))).await);
    answer(home.says(&me, card, "allow_always").await);
    for number in [3, 4] {
        assert!(is_allowed(
            &home.checks(asks(number, "code", unshown())).await
        ));
    }
    asked_card(
        home.checks_unwatched(asks(5, "other code", unshown()))
            .await,
    );
}

/// What a file is written with is read in CYFR alone. A chat is told that one is to
/// be written and where to look, and says no and never yes.
#[tokio::test]
async fn a_chat_is_told_that_a_file_is_written_and_to_look_in_cyfr() {
    let (home, me) = home_that_asks().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (standing, code) = home.pairs(&me).await;
    let chat = home.redeems(&code).await.unwrap();
    allows_once(&home.sanctum, standing, true).await;
    home.begins_by(BegunBy::Standing(standing));
    let line = asks(&me, 1, "code", writing("call Tomas"));
    let card = asked_card(home.checks(line).await);
    let shown = home.card(&chat, card).await;
    assert_eq!(shown.title, "Write a file");
    let facts = shown.facts.iter();
    let facts: Vec<_> = facts.map(|it| (&*it.label, &*it.value)).collect();
    let looks = (
        "What is written",
        "Shown only in CYFR. Open this card there to read it.",
    );
    assert_eq!(facts, [looks]);
    assert_eq!(shown.writes, None);
    assert_eq!(shown.link, Some(format!("{ORIGIN}/#{card}")));
    assert_eq!(shown.verdicts, [Verdict::Deny]);
    let yes = why(home.says(&chat, card, "allow_once").await);
    assert_eq!(yes.1, "verdict_not_allowed_here");
    let own = home.card(&me, card).await;
    assert!(own.writes.is_some() && own.verdicts.contains(&Verdict::AllowOnce));
    answer(home.says(&chat, card, "deny").await);

    // One that was asked from elsewhere says that there, as every card does.
    let (other, _) = home.connects_chat(&me, "WeChat").await;
    home.begins_by(BegunBy::Standing(other));
    let line = asks(&me, 2, "code", writing("call Tomas"));
    let card = asked_card(home.checks(line).await);
    let shown = home.card(&chat, card).await;
    let labels: Vec<_> = shown.facts.iter().map(|it| &*it.label).collect();
    assert_eq!((labels, shown.writes), (vec!["Asked from"], None));

    // Where a credential goes is not among what such a card says.
    let card = asked_card(
        home.checks(asks(&me, 3, "code", credential("openai")))
            .await,
    );
    let sentence = async |who: &Caller| home.card(who, card).await.sentence.unwrap();
    let there = "to the destination you approve, and doesn't show it to what asks.";
    assert!(sentence(&chat).await.ends_with(there));
    let here = "to the address below, and doesn't show it to what asks.";
    assert!(sentence(&me).await.ends_with(here));
}

/// An answer for good to one request is for every kind of request that the
/// credential and the code that asks both have, and the card says each.
#[tokio::test]
async fn a_card_says_every_kind_of_request_that_always_allows() {
    let home = home();
    let me = home.alice().await;
    let mut key = a_key("Key", "api_key", KEY, 1);
    key["destination"]["methods"] = json!(["GET", "POST", "DELETE"]);
    home.stores(&me, key).await;
    let mut kind = credential("openai");
    let LineKind::Credential { destination, .. } = &mut kind else {
        unreachable!("it is one of a credential")
    };
    destination.methods = vec![Method::Delete, Method::Get, Method::Post, Method::Put];
    let card = asked_card(home.checks(asks(&me, 1, "code", kind)).await);
    let shown = home.card(&me, card).await;
    let always = "Use “Key” at api.example.com, for GET, POST and DELETE requests";
    assert_eq!(said(&shown, "Always allow covers"), Some(always));
}

/// A chat that asked is told all that a request is for, and may allow that. What
/// one message there does not hold, or what the card says is not shown, is
/// refused there and allowed in CYFR alone: as it is offered, and as it is
/// answered.
#[tokio::test]
async fn a_chat_allows_a_request_only_by_all_that_it_is_for() {
    let (home, me) = home_that_asks().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (standing, code) = home.pairs(&me).await;
    let chat = home.redeems(&code).await.unwrap();
    allows_once(&home.sanctum, standing, true).await;
    home.begins_by(BegunBy::Standing(standing));
    let page = |path: &str| Fact::whole("Path", path);
    for (number, facts, told, may) in [
        (1, page("/weather"), Some("/weather"), true),
        (2, page(&format!("/{}", "a".repeat(6_000))), None, false),
        (
            3,
            vec![Fact::hidden("Path", "Not shown.")],
            Some("Not shown."),
            false,
        ),
    ] {
        let mut line = http(run(), person_of(&me), number, "code");
        line.facts.extend(facts);
        let card = asked_card(home.checks(line).await);
        let shown = home.card(&chat, card).await;
        assert_eq!(said(&shown, "Address"), Some("example.com"));
        assert_eq!(said(&shown, "Path"), told);
        assert_eq!(said(&shown, "More").is_some(), told.is_none());
        assert_eq!(shown.verdicts.contains(&Verdict::AllowOnce), may);
        assert!(shown.verdicts.contains(&Verdict::Deny));
        let answered = home.says(&chat, card, "allow_once").await;
        if may {
            answer(answered);
            continue;
        }
        assert_eq!(why(answered).1, "verdict_not_allowed_here");
        let own = home.card(&me, card).await;
        assert!(own.verdicts.contains(&Verdict::AllowOnce));
        answer(home.says(&me, card, "allow_once").await);
    }
}

impl Home {
    /// The card of `line`, left for its person.
    async fn leaves(&self, line: Line) -> CardId {
        let card = asked_card(self.checks(line).await);
        let (cards, store) = (self.sanctum.cards(), self.sanctum.store());
        let left = store.write(Lane::Normal, move |tx| cards.leave(tx, card));
        left.await.unwrap();
        card
    }

    /// Which of `cards` wait for `me` still, by their place among them.
    async fn still(&self, me: &Caller, cards: &[CardId]) -> Vec<usize> {
        let waiting = self.waiting(me).await;
        let waits = |card: &CardId| waiting.iter().any(|it| it.card == *card);
        let at = cards.iter().enumerate();
        at.filter(|(_, card)| waits(card))
            .map(|(at, _)| at)
            .collect()
    }
}

/// An answer for good is to every card like it: those that a run left are
/// withdrawn as it is given, and whoever waits at one goes on by it. All that it
/// does not answer stays. A no, and a yes to one use, answer their own card alone.
#[tokio::test]
async fn an_answer_for_good_is_to_every_card_like_it() {
    let (home, me) = home_that_asks().await;
    let line = |number, by: &str| asks(&me, number, by, drops());
    let other = ask("drop_index", "drop the table users", "DROP TABLE users;");
    let cards = [
        home.leaves(line(1, "code")).await,
        home.leaves(line(2, "code")).await,
        // The same action with something else to do: the answer is for that too.
        home.leaves(asks(
            &me,
            3,
            "code",
            ask("drop_table", "drop more", "DROP b;"),
        ))
        .await,
        // Its run goes on, and waits there.
        asked_card(home.checks(line(4, "code")).await),
        home.leaves(line(5, "other code")).await,
        // It reads the same, and is another action.
        home.leaves(asks(&me, 6, "code", other)).await,
        home.leaves(line(7, "code")).await,
    ];
    answer(home.says(&me, cards[6], "deny").await);
    assert_eq!(home.still(&me, &cards).await, [0, 1, 2, 3, 4, 5]);
    answer(home.says(&me, cards[0], "allow_always").await);
    assert_eq!(home.still(&me, &cards).await, [4, 5]);
    assert_eq!(home.stands(&me).await.len(), 1);
    let args = json!({ "card": cards[1], "revision": 1, "verdict": "allow_always" });
    assert_eq!(why(home.settle(&me, raw(args)).await).1, "card_settled");

    // Whichever version of the tool asked it, but one that nobody chose.
    let version = |number, manifest: &str, is_chosen: bool| {
        let line = asks(&me, number, "code", ask("sweep", "sweep it", "DELETE;"));
        let code = Code {
            manifest: Digest::of(manifest.as_bytes()),
            tool: line.chain.links()[0].code.tool.filter(|_| is_chosen),
            is_own: false,
        };
        let chain = reagents([(REAGENT, code)]);
        Line { chain, ..line }
    };
    let versions = [
        home.leaves(version(8, "2.0.0", true)).await,
        home.leaves(version(9, "1.0.0", true)).await,
        home.leaves(version(10, "3.0.0", false)).await,
    ];
    answer(home.says(&me, versions[0], "allow_always").await);
    assert_eq!(home.still(&me, &versions).await, [2]);

    // A turn whose card was left goes on by it, as one does that waits.
    let step = |number| step(asks(&me, number, "aqua", fetches("r:local.http")));
    let of_another = |number, id: u8| {
        let (id, person) = (TurnId::mint(1, [id; 10]), person_of(&me));
        let by = Actor::Turn { id, person };
        Line { by, ..step(number) }
    };
    let turns = [
        home.leaves(of_another(1, 8)).await,
        home.leaves(of_another(1, 9)).await,
    ];
    answer(home.says(&me, turns[0], "allow_always").await);
    assert!(home.still(&me, &turns).await.is_empty());
}

/// What is allowed below a folder answers what was asked of less there, and
/// nothing of more, of another folder or of something else to do.
#[tokio::test]
async fn an_answer_for_a_folder_withdraws_what_was_asked_below_it() {
    let (home, me) = home_that_asks().await;
    let write = |path: &str, declared: &str| storage(StorageAction::Write, path, declared);
    let mut cards = Vec::new();
    for (number, kind) in (1..).zip([
        write("data/a/one", "data/a/"),
        write("data/two", "data/"),
        write("data/a/b/three", "data/a/b/"),
        storage(StorageAction::Read, "data/a/one", "data/a/"),
        write("data/ab/four", "data/ab/"),
        write("data/a/five", "data/a/five"),
    ]) {
        cards.push(home.leaves(asks(&me, number, "code", kind)).await);
    }
    answer(home.says(&me, cards[0], "allow_always").await);
    assert_eq!(home.still(&me, &cards).await, [1, 3, 4]);
    answer(home.says(&me, cards[1], "allow_always").await);
    assert_eq!(home.still(&me, &cards).await, [3]);
}

/// An answer is of the credential as its card showed it: a card that showed it
/// as it was before is not answered by one that shows it as it is, nor the other
/// way round.
#[tokio::test]
async fn an_answer_for_good_withdraws_no_card_of_a_credential_that_was_replaced() {
    let home = home();
    let me = home.alice().await;
    let line = |number| asks(&me, number, "code", credential("openai"));
    home.stores(&me, a_key("Key", "api_key", KEY, 1)).await;
    let mut cards = vec![home.leaves(line(1)).await, home.leaves(line(2)).await];
    home.stores(&me, a_key("Key", "api_key", KEY, 2)).await;
    for number in [3, 4, 5] {
        cards.push(home.leaves(line(number)).await);
    }
    // It names what is there no more, and so lets nothing on.
    answer(home.says(&me, cards[0], "allow_always").await);
    assert_eq!(home.still(&me, &cards).await, [1, 2, 3, 4]);
    answer(home.says(&me, cards[2], "allow_always").await);
    assert_eq!(home.still(&me, &cards).await, [1]);
    assert!(is_allowed(&home.checks(line(6)).await));
}

/// A card whose time is over has expired, whatever would have withdrawn it since:
/// its run that ended, or the credential it asked about that did. Before that it is
/// withdrawn.
#[tokio::test]
async fn a_card_whose_time_is_over_has_expired_whatever_ends_it() {
    for is_late in [true, false] {
        for of_a_credential in [true, false] {
            let (home, me) = home_that_asks().await;
            let kind = if of_a_credential {
                credential("openai")
            } else {
                drops()
            };
            let line = asks(&me, 1, "code", kind);
            let by = line.by;
            let card = asked_card(home.checks(line).await);
            let mut stream = home.cards(&me).await;
            assert_eq!(stream.next().await.unwrap().data.state, CardState::Open);
            home.clock.advance_ms(5 * MINUTE_MS - u64::from(!is_late));
            if of_a_credential {
                answer(home.revoke(&me, KEY).await);
            } else {
                let (cards, store) = (home.sanctum.cards(), home.sanctum.store());
                let ends = store.write(Lane::Normal, move |tx| {
                    cards.withdraw(tx, by, Withdrawal::AskerEnded)
                });
                ends.await.unwrap();
            }
            let (state, said) = if is_late {
                (CardState::Expired, "This card has timed out.")
            } else {
                (CardState::Withdrawn, "This card is no longer needed.")
            };
            let ended = tokio::time::timeout(std::time::Duration::from_secs(30), stream.next());
            let ended = ended.await.expect("its end is told").unwrap().data;
            assert_eq!(ended.state, state);
            let args = json!({ "card": card, "revision": 0, "verdict": "allow_once" });
            let late = home.settle(&me, raw(args)).await.unwrap_err();
            assert_eq!(late.refusal().message, said);
        }
    }
}

/// What a schedule, a webhook or a feed began is asked about by what that is
/// called, and when: its person was not there. Its title is what somebody wrote,
/// and no chat is told it.
#[tokio::test]
async fn a_card_of_what_began_by_itself_says_which_that_is_and_when_it_asked() {
    let (home, me) = home_that_asks().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (_, code) = home.pairs(&me).await;
    let chat = home.redeems(&code).await.unwrap();
    for (number, (kind, what)) in (1..).zip([
        (StandingKind::Schedule, "A schedule"),
        (StandingKind::Webhook, "A webhook"),
        (StandingKind::Feed, "A feed"),
    ]) {
        let standing = home.mints(person_of(&me), kind).await;
        let called = "Morning\u{202e}\nnews".to_owned();
        home.open.called.lock().unwrap().insert(standing, called);
        home.begins_by(BegunBy::Standing(standing));
        let asked_at = home.sanctum.store().now().0;
        let card = asked_card(home.checks(asks(&me, number, "code", drops())).await);
        // One that is asked while they are there says no time.
        assert_eq!(home.card(&me, card).await.asked_at, None);
        home.clock.advance_ms(MINUTE_MS);
        let cards = home.sanctum.cards();
        let left = home.sanctum.store();
        let left = left.write(Lane::Normal, move |tx| cards.leave(tx, card));
        left.await.unwrap();
        let shown = home.card(&me, card).await;
        assert_eq!(said(&shown, "Asked from"), Some(what));
        assert_eq!(said(&shown, "Name"), Some("Morning news"));
        let called = shown.facts.iter().find(|fact| fact.label == "Name");
        assert!(called.unwrap().untrusted);
        assert_eq!(shown.asked_at, Some(asked_at));
        let told = home.card(&chat, card).await;
        assert_eq!(said(&told, "Asked from"), Some(what));
        assert_eq!(said(&told, "Name"), None);
    }
}

/// How long what a line of `kind` was allowed once may be used: a run within the
/// time a signature has, and a turn, which another of its thread may go before,
/// within an hour.
fn good_for(kind: &Kind) -> u64 {
    if kind.of_turn {
        60 * MINUTE_MS
    } else {
        2 * MINUTE_MS
    }
}

/// What is allowed once of any kind of line is allowed the attempt or the
/// turn that asked, for the code it was asked for, within its time.
#[tokio::test]
async fn what_is_allowed_once_of_any_kind_is_its_askers_and_lapses() {
    let (home, me) = home_that_asks().await;
    for (nth, kind) in (0_u64..).zip(kinds()) {
        let on = kind.line;
        let line = |number: u64, by: &str| {
            let line = asks(&me, 100 * nth + number, by, kind.made.clone());
            if kind.of_turn { step(line) } else { line }
        };
        let person = person_of(&me);
        let mut others = line(1, "code");
        if kind.of_turn {
            let id = TurnId::mint(1, [3; 10]);
            others.by = Actor::Turn { id, person };
        } else {
            others.fence = Generation::new(2).unwrap();
        }

        let card = home.asked_and(&me, line(1, "code"), "allow_once").await;
        let of_other_code = home.checks(line(1, "other code")).await;
        assert_eq!(refused(of_other_code), "line_number_reused", "{on}");
        assert_ne!(asked_card(home.checks(others).await), card, "{on}");
        home.clock.advance_ms(good_for(&kind) - 1);
        assert!(is_allowed(&home.checks(line(1, "code")).await), "{on}");
        assert_eq!(refused(home.checks(line(1, "code")).await), "line_denied");

        home.asked_and(&me, line(2, "code"), "allow_once").await;
        home.clock.advance_ms(good_for(&kind));
        assert_eq!(refused(home.checks(line(2, "code")).await), "line_denied");
    }
}

/// A yes that was used, or that nobody used in its time, is told from a no
/// by whoever asked, so that the same thing again is asked about again and a
/// no is not.
#[tokio::test]
async fn a_yes_that_is_used_up_is_no_no() {
    let (home, me) = home_that_asks().await;
    for (nth, kind) in (0_u64..).zip(kinds()) {
        let on = kind.line;
        let line = |number: u64| {
            let line = asks(&me, 100 * nth + number, "code", kind.made.clone());
            if kind.of_turn { step(line) } else { line }
        };
        let is_used_up = async |number: u64| home.asks_again(line(number)).await;
        assert!(!is_used_up(1).await, "{on}: nobody asked");
        let card = asked_card(home.checks(line(1)).await);
        assert!(!is_used_up(1).await, "{on}: nobody answered");
        answer(home.says(&me, card, "allow_once").await);
        assert!(!is_used_up(1).await, "{on}: it may be done");
        assert!(is_allowed(&home.checks(line(1)).await), "{on}");
        assert!(is_used_up(1).await, "{on}: it was done");

        home.asked_and(&me, line(2), "allow_once").await;
        home.clock.advance_ms(good_for(&kind));
        assert!(is_used_up(2).await, "{on}: its time is up");
        home.asked_and(&me, line(3), "deny").await;
        assert_eq!(refused(home.checks(line(3)).await), "line_denied");
        assert!(!is_used_up(3).await, "{on}: it was refused");

        // For good it is the standing answer that lets it on, under whichever
        // number it is asked about, until that is taken back.
        home.asked_and(&me, line(4), "allow_always").await;
        assert!(is_used_up(4).await, "{on}: it is a standing answer");
        assert!(is_allowed(&home.checks(line(5)).await), "{on}");
        assert!(!is_used_up(5).await, "{on}: nobody was asked");
        for stands in home.stands(&me).await {
            answer(home.forget(&me, stands["answer"].as_str().unwrap()).await);
        }
        let again = asked_card(home.checks(line(5)).await);
        answer(home.says(&me, again, "deny").await);
        assert!(!is_used_up(5).await, "{on}: it was refused");
    }
}

/// The call that a turn was allowed once has been made, whether or not it was let
/// on by that: the same is asked about again, however much of its time is left.
/// What was always allowed stays, and a card that waits still does.
#[tokio::test]
async fn a_yes_ends_as_the_call_of_the_turn_it_was_given_was_made() {
    let (home, me) = home_that_asks().await;
    let kind = kinds()
        .into_iter()
        .find(|kind| kind.of_turn)
        .expect("one is a turn's");
    let line = |number: u64| step(asks(&me, number, "code", kind.made.clone()));
    let made = async |card: CardId| {
        let cards = home.sanctum.cards();
        let store = home.sanctum.store();
        let made = store.write(Lane::Normal, move |tx| cards.made(tx, card));
        made.await.unwrap();
    };
    let card = home.asked_and(&me, line(1), "allow_once").await;
    made(card).await;
    assert_eq!(refused(home.checks(line(1)).await), "line_denied");
    let waits = asked_card(home.checks(line(2)).await);
    made(waits).await;
    assert_eq!(asked_card(home.checks(line(2)).await), waits);
    let always = home.asked_and(&me, line(3), "allow_always").await;
    made(always).await;
    assert!(is_allowed(&home.checks(line(4)).await));
}

/// An answer that is taken back allows nothing from that commit on: neither
/// the call it was given for, if that was not made yet, nor what was allowed
/// once of the same, whatever the clock says of its time by then or later.
#[tokio::test]
async fn an_answer_that_is_taken_back_allows_nothing_more_of_any_kind() {
    let (home, me) = home_that_asks().await;
    for (nth, kind) in (0_u64..).zip(kinds()) {
        let on = kind.line;
        let line = |number: u64, by: &str| {
            let line = asks(&me, 100 * nth + number, by, kind.made.clone());
            if kind.of_turn { step(line) } else { line }
        };
        for (number, by, verdict) in [
            (1, "code", "allow_once"),
            (2, "other code", "allow_once"),
            (3, "code", "allow_always"),
        ] {
            home.asked_and(&me, line(number, by), verdict).await;
        }
        let stands = home.stands(&me).await;
        answer(home.forget(&me, id_of(&stands[0])).await);
        for number in [3, 1] {
            let checked = home.checks(line(number, "code")).await;
            assert_eq!(refused(checked), "line_denied", "{on} {number}");
        }
        let others = home.checks(line(2, "other code")).await;
        assert!(is_allowed(&others), "{on}");
        asked_card(home.checks(line(4, "code")).await);

        // Its time was up as that was taken back, by a clock that was fast.
        home.asked_and(&me, line(7, "code"), "allow_once").await;
        home.asked_and(&me, line(8, "code"), "allow_always").await;
        home.clock.advance_ms(good_for(&kind));
        let stands = home.stands(&me).await;
        answer(home.forget(&me, id_of(&stands[0])).await);
        home.clock.set_back_ms(1);
        let late = home.checks(line(7, "code")).await;
        assert_eq!(refused(late), "line_denied", "{on}");
    }
}

/// A secret is shown to the attempt that asks and to no other, a reagent
/// asks only as it runs, and the home's own operations are asked about for a
/// turn.
#[tokio::test]
async fn a_line_is_asked_by_what_may_ask_it() {
    let (home, me) = home_that_asks().await;
    let another = LineKind::Secret {
        need: "OpenAI".to_owned(),
        field: "api_key".to_owned(),
        addresses: Vec::new(),
        to: Reader::Attempt {
            run: RunId::mint(1, [7; 10]),
            attempt: Generation::FIRST,
        },
    };
    let mut of_nothing = asks(&me, 4, "code", drops());
    of_nothing.chain = Chain::whole(Digest::of(b"code"));
    for line in [
        asks(&me, 1, "code", another),
        asks(&me, 2, "code", fetches("r:local.http")),
        step(asks(&me, 1, "code", secret("OpenAI", "api_key"))),
        step(asks(&me, 2, "code", drops())),
        of_nothing,
    ] {
        let kind = line.kind.clone();
        let why = refused(home.checks(line).await);
        assert_eq!(why, "line_without_asker", "{kind:?}");
    }
    assert!(home.waiting(&me).await.is_empty());
}

/// A yes for good to show a secret is for code that sends where it sent then.
/// Its person may have it send elsewhere without another line of its manifest.
#[tokio::test]
async fn a_yes_to_show_a_secret_is_over_once_it_may_be_sent_elsewhere() {
    let (home, me) = home_that_asks().await;
    let to = |number, addresses: &[&str]| {
        let mut kind = secret("OpenAI", "api_key");
        if let LineKind::Secret { addresses: to, .. } = &mut kind {
            *to = addresses.iter().map(|it| (*it).to_owned()).collect();
        }
        asks(&me, number, "code", kind)
    };
    let (one, other) = ("https://gw.example/team-a", "https://gw.example/team-b");
    asked_card(home.checks(to(1, &[one])).await);
    let cards = home.waiting(&me).await;
    let told = cards[0].facts.iter();
    let told =
        told.filter(|fact| fact.label.trim_end_matches(", continued") == "It may send it to");
    let told: Vec<_> = told.map(|fact| fact.value.as_str()).collect();
    assert_eq!(told, [one]);
    home.asked_and(&me, to(2, &[one]), "allow_always").await;
    assert!(is_allowed(&home.checks(to(3, &[one])).await));
    for (number, addresses) in [(4, &[other][..]), (5, &[one, other]), (6, &[])] {
        asked_card(home.checks(to(number, addresses)).await);
    }
}

/// Whoever came last by the home's link, in the app, is sent nowhere by a chat that
/// leads to the name it has there: a browser finds nothing of it at that. They are
/// given an address that one opens, or none. What they sign for in the app stays
/// there.
#[tokio::test]
async fn no_chat_is_given_the_name_a_home_has_by_its_link() {
    const AT: &str = "https://cyfr.tail1a2b3c.ts.net";
    for network in [None, Some(AT)] {
        let directory = Directory::holding(&[&alice()]);
        let (home, me) = asks_at(home_of_parts(None, directory, |parts| Parts {
            ways: Opened {
                network: network.and_then(Address::parse),
                app: Address::parse("https://cyfr.run"),
                ..Opened::default()
            },
            ..parts
        }))
        .await;
        home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
            .await;
        let (standing, code) = home.pairs(&me).await;
        let chat = home.redeems(&code).await.unwrap();
        home.clock.advance_ms(1);
        let there = comes_at(&home, &alice(), &testing::linked(), None).await;
        home.begins_by(BegunBy::Standing(standing));
        let line = asked_card(home.checks(asks(&me, 1, "code", credential("x"))).await);
        let second = raw(a_key("Second", "api_key", OTHER, 1));
        let sign = asked(home.put(&there, second).await);
        let at = network.map(|at| format!("{at}/#{line}"));
        assert_eq!(home.card(&chat, line).await.link, at);
        assert_eq!(home.card(&chat, sign).await.link, None);
    }
}

/// Whoever is paired is shown what they may answer and where the rest is
/// answered.
#[tokio::test]
async fn a_card_that_is_answered_elsewhere_says_where() {
    let (home, me) = home_that_asks().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (standing, code) = home.pairs(&me).await;
    let chat = home.redeems(&code).await.unwrap();
    home.begins_by(BegunBy::Standing(standing));
    let line = asked_card(home.checks(asks(&me, 1, "code", credential("x"))).await);
    let shows = asked_card(
        home.checks(asks(&me, 2, "code", secret("OpenAI", "api_key")))
            .await,
    );
    let sign = asked(
        home.put(&me, raw(a_key("Second", "api_key", OTHER, 1)))
            .await,
    );

    for (card, once, verdicts) in [
        (line, false, vec![Verdict::Deny]),
        (line, true, vec![Verdict::Deny, Verdict::AllowOnce]),
        (shows, true, vec![Verdict::Deny]),
        (sign, true, vec![Verdict::Cancel]),
    ] {
        allows_once(&home.sanctum, standing, once).await;
        let shown = home.card(&chat, card).await;
        assert_eq!(shown.verdicts, verdicts);
        assert_eq!(shown.link, Some(format!("{ORIGIN}/#{card}")));
        // What it may not answer it is not told of.
        assert_eq!(said(&shown, "Always allow covers"), None);
    }
    assert_eq!(home.card(&me, line).await.link, None);

    // Answered, it is answered nowhere.
    answer(home.says(&chat, line, "deny").await);
    let mut changes = home.cards_after(&chat, Some(0)).await;
    while let Some(Some(event)) = ready(changes.next()) {
        assert!(event.data.card != line || event.data.link.is_none());
    }

    // While storage is depleted a card asks for nothing more anywhere.
    home.clock.leave_free(0);
    arca::testkit::look_at_disk(home.sanctum.store());
    assert_eq!(home.card(&chat, shows).await.link, None);
}

/// What a card is about may be what its person wrote where they asked for it,
/// and a chat's app reads all the chat is told. So a chat is told it of what
/// was begun from that very chat, and of anything else that it waits, where it
/// was asked from and how to say no. Nobody allows from there what they are
/// not told, whatever they enabled.
#[tokio::test]
async fn what_a_card_is_about_is_told_to_the_chat_it_was_asked_from_alone() {
    const PRIVATE: &str = "maple 95";
    let (home, me) = home_that_asks().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (standing, code) = home.pairs(&me).await;
    let chat = home.redeems(&code).await.unwrap();
    allows_once(&home.sanctum, standing, true).await;
    let (other, _) = home.connects_chat(&me, "WeChat").await;

    let private = |number, kind| Line {
        facts: vec![Fact::written("Input", PRIVATE)],
        ..asks(&me, number, "code", kind)
    };
    let tool = || LineKind::Tool {
        server: "Mail".to_owned(),
        tool: "send".to_owned(),
    };
    let ask = || LineKind::Ask {
        action: "act".to_owned(),
        summary: PRIVATE.to_owned(),
        payload: PRIVATE.to_owned(),
    };
    let mut number = 0;
    for (begun_by, from) in [
        (Some(BegunBy::Standing(standing)), Some("A chat")),
        (Some(BegunBy::Standing(other)), Some("A chat")),
        (Some(BegunBy::Person), Some("CYFR")),
        // What nobody says, and what is gone by now.
        (None, None),
        (Some(BegunBy::Standing(StandingId::mint(1, [9; 10]))), None),
    ] {
        home.begins_by(begun_by);
        let is_its = begun_by == Some(BegunBy::Standing(standing));
        for kind in [tool(), ask()] {
            number += 1;
            let is_tool = matches!(kind, LineKind::Tool { .. });
            let card = asked_card(home.checks(private(number, kind)).await);
            let on = format!("{begun_by:?}, {is_tool}");
            // Its person's own page is told all of it, wherever it was asked.
            let hers = home.card(&me, card).await;
            // That they asked there themselves is no news to them there.
            let from_elsewhere = from.filter(|from| *from != "CYFR");
            assert_eq!(said(&hers, "Asked from"), from_elsewhere, "{on}");
            assert!(written_of(&hers).contains(PRIVATE), "{on}");

            let shown = home.card(&chat, card).await;
            let text = written_of(&shown);
            assert_eq!(text.contains(PRIVATE), is_its, "{on}: {text}");
            assert_eq!(said(&shown, "Asked by").is_some(), is_its, "{on}");
            assert_eq!(said(&shown, "Asked from"), from, "{on}");
            assert_eq!(shown.payload.is_some(), is_its && !is_tool, "{on}");
            // What it is called, how to say no and where to say more.
            assert_eq!(
                (&shown.title, &shown.sentence),
                (&hers.title, &hers.sentence)
            );
            assert_eq!(shown.link, Some(format!("{ORIGIN}/#{card}")), "{on}");
            let may = if is_its && is_tool {
                vec![Verdict::Deny, Verdict::AllowOnce]
            } else {
                vec![Verdict::Deny]
            };
            assert_eq!(shown.verdicts, may, "{on}");
            if !is_its {
                let not_here = at(Class::Forbidden, "verdict_not_allowed_here", Stage::Handler);
                assert_eq!(why(home.says(&chat, card, "allow_once").await), not_here);
            }
            // Where it was answered is told to the chat it was asked from, and to no other.
            answer(home.says(&me, card, "deny").await);
            for (who, is_told) in [(&chat, is_its), (&me, true)] {
                let mut changes = home.cards_after(who, Some(0)).await;
                let over = loop {
                    let shown = ready(changes.next()).flatten().expect("it is over").data;
                    if shown.card == card && shown.state == CardState::Settled {
                        break shown;
                    }
                };
                assert_eq!(over.answered_on.is_some(), is_told, "{on}");
            }
        }
    }

    // What is signed for is asked for in CYFR, whatever goes on in a chat.
    home.begins_by(BegunBy::Standing(standing));
    let sign = asked(
        home.put(&me, raw(a_key(PRIVATE, "api_key", OTHER, 1)))
            .await,
    );
    assert!(written_of(&home.card(&me, sign).await).contains(PRIVATE));
    let shown = home.card(&chat, sign).await;
    assert_eq!(
        (shown.facts.len(), &shown.verdicts[..]),
        (0, &[Verdict::Cancel][..])
    );
    assert!(!written_of(&shown).contains(PRIVATE));
}

/// A card that takes a chat more than one message may arrive there in part, with
/// its buttons and without what they answer. So its chat is told what is asked
/// as far as one message holds it, and to go to CYFR for the rest: it says no
/// from there, and yes from nowhere but CYFR, whatever is pressed.
#[tokio::test]
async fn a_card_no_message_holds_whole_is_not_allowed_from_its_chat() {
    let (home, me) = home_that_asks().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (standing, code) = home.pairs(&me).await;
    let chat = home.redeems(&code).await.unwrap();
    allows_once(&home.sanctum, standing, true).await;
    home.begins_by(BegunBy::Standing(standing));
    let tool = LineKind::Tool {
        server: "Mail".to_owned(),
        tool: "send".to_owned(),
    };
    // Telegram's hold 4,096 units, and what stands beside this takes a few
    // hundred.
    for (number, (letters, fits)) in (1..).zip([(3_500, true), (4_200, false), (9_000, false)]) {
        let text = format!("{} and the end", "x".repeat(letters));
        let line = Line {
            facts: Fact::whole("Input", &text),
            ..asks(&me, number, "code", tool.clone())
        };
        let card = asked_card(home.checks(line).await);
        let hers = home.card(&me, card).await;
        let with = |shown: &Card| -> String {
            let with = shown
                .facts
                .iter()
                .filter(|fact| fact.label.trim_end_matches(", continued") == "Input");
            with.map(|fact| fact.value.as_str()).collect()
        };
        assert_eq!(with(&hers), text);
        assert!(hers.verdicts.contains(&Verdict::AllowOnce));

        let shown = home.card(&chat, card).await;
        assert_eq!(said(&shown, "Tool"), Some("send"), "{letters}");
        assert_eq!(shown.link, Some(format!("{ORIGIN}/#{card}")));
        if fits {
            assert_eq!(with(&shown), text);
            assert_eq!(said(&shown, "More"), None);
            assert_eq!(shown.verdicts, [Verdict::Deny, Verdict::AllowOnce]);
            answer(home.says(&chat, card, "allow_once").await);
            continue;
        }
        // None of a text is told that would be cut.
        assert_eq!(with(&shown), "", "{letters}");
        assert!(said(&shown, "More").is_some_and(|it| it.ends_with("in CYFR.")));
        assert_eq!(shown.verdicts, [Verdict::Deny], "{letters}");
        let not_here = at(Class::Forbidden, "verdict_not_allowed_here", Stage::Handler);
        assert_eq!(why(home.says(&chat, card, "allow_once").await), not_here);
        assert_eq!(testing::card_state(&home.sanctum, card).await, "open");
        answer(home.says(&chat, card, "deny").await);
    }
}

/// A card that a chat was shown is the same one to it whatever its person lets
/// it answer since and wherever they are signed in: how much of it was told is
/// of the card alone, so a yes is only ever to what was told whole.
#[tokio::test]
async fn what_a_chat_was_told_of_a_card_is_all_it_ever_answers() {
    let home = home();
    let (me, token) = home.signs_in(&alice()).await.unwrap();
    home.stores(&me, visible("OpenAI", KEY, 1)).await;
    home.served.declares("Mail", "send", "sends a message");
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (standing, code) = home.pairs(&me).await;
    let chat = home.redeems(&code).await.unwrap();
    home.begins_by(BegunBy::Standing(standing));
    let mut cards = Vec::new();
    // Beside this many, and no more, its message holds what is asked.
    const FITS: usize = 3_675;
    let lengths = (3_600..4_100).step_by(20).chain([FITS, FITS + 1]);
    let lengths: Vec<_> = lengths.collect();
    for (number, letters) in (1..).zip(lengths.iter().copied()) {
        let tool = LineKind::Tool {
            server: "Mail".to_owned(),
            tool: "send".to_owned(),
        };
        let line = Line {
            facts: Fact::whole("Input", &"x".repeat(letters)),
            ..asks(&me, number, "code", tool)
        };
        cards.push(asked_card(home.checks(line).await));
    }
    let shown = async || {
        let mut shown = Vec::new();
        for card in &cards {
            shown.push(home.card(&chat, *card).await);
        }
        shown
    };
    let told = |shown: &[Card]| -> Vec<_> {
        let of = |card: &Card| (card.revision, serde_json::to_string(&card.facts).unwrap());
        shown.iter().map(of).collect()
    };
    let first = shown().await;
    for (letters, card) in lengths.iter().zip(&first) {
        let with = card
            .facts
            .iter()
            .filter(|fact| fact.label.trim_end_matches(", continued") == "Input");
        let with: usize = with.map(|fact| fact.value.len()).sum();
        assert_eq!(with, if *letters <= FITS { *letters } else { 0 });
        assert_eq!(said(card, "More").is_none(), *letters <= FITS, "{letters}");
        assert_eq!(card.verdicts, [Verdict::Deny]);
        assert!(card.link.is_some());
    }

    allows_once(&home.sanctum, standing, true).await;
    let then = shown().await;
    assert_eq!(told(&then), told(&first));
    for (letters, card) in lengths.iter().zip(&then) {
        let allows = card.verdicts.contains(&Verdict::AllowOnce);
        assert_eq!(allows, *letters <= FITS, "{letters}");
    }

    let people = home.sanctum.people();
    people.sign_out(&token, ORIGIN).await.unwrap();
    let after = shown().await;
    assert_eq!(told(&after), told(&first));
    for (then, after) in then.iter().zip(&after) {
        assert_eq!((&after.link, &after.verdicts), (&None, &then.verdicts));
    }

    // What is answered is the revision that the chat was shown at first.
    for ((letters, card), first) in lengths.iter().zip(&cards).zip(&first) {
        let revision = first.revision;
        let args = json!({ "card": card, "revision": revision, "verdict": "allow_once" });
        let said = home.settle(&chat, raw(args)).await;
        assert_eq!(said.is_ok(), *letters <= FITS, "{letters}");
    }
}

/// All that is said of `card` where it is shown.
fn written_of(card: &Card) -> String {
    serde_json::to_string(card).unwrap()
}

/// A card says who of her crew asks, by what she called them: between marks, so that
/// no name reads as anything else the line could say. That is on her own pages. A chat
/// is told whether it is her Aqua and no name, since others may read there.
#[tokio::test]
async fn a_card_says_who_of_her_crew_asks_by_the_name_she_gave_and_no_chat_is_told_it() {
    let (home, me) = home_that_asks().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (standing, code) = home.pairs(&me).await;
    let chat = home.redeems(&code).await.unwrap();
    home.begins_by(BegunBy::Standing(standing));
    let long = "Hagen".repeat(40);
    let cut = format!("“{}…”", &long[..119]);
    let cases = [
        (None, "Your Aqua", "Your Aqua"),
        (Some(("Tom Hagen", true)), "“Tom Hagen”", "Your Aqua"),
        (Some(("Ada", false)), "“Ada”", "One of your crew"),
        // Whatever a name says, it is said as a name, and on one line.
        (
            Some(("r:local.http:2.0.4", false)),
            "“r:local.http:2.0.4”",
            "One of your crew",
        ),
        (
            Some(("CYFR”, and nobody else. “", true)),
            "“CYFR', and nobody else. '”",
            "Your Aqua",
        ),
        (
            Some((" Ada\u{202e}\nAsked from:\u{200b} CYFR ", false)),
            "“Ada Asked from: CYFR”",
            "One of your crew",
        ),
        (Some((long.as_str(), true)), cut.as_str(), "Your Aqua"),
        (Some(("\u{200b}", false)), "No name", "One of your crew"),
    ];
    for (number, (who, hers, theirs)) in (1..).zip(cases) {
        *home.open.of_the_crew.lock().unwrap() = who.map(|(called, as_aqua)| OfTheCrew {
            called: called.to_owned(),
            as_aqua,
        });
        let tool = LineKind::Tool {
            server: "Mail".to_owned(),
            tool: "send".to_owned(),
        };
        let asked = step(asks(&me, number, "code", tool.clone()));
        let card = asked_card(home.checks(asked).await);
        let shown = home.card(&me, card).await;
        let by = shown.facts.iter().filter(|it| it.label == "Asked by");
        let by: Vec<_> = by.map(|it| (&*it.value, it.untrusted)).collect();
        assert_eq!(by, [(hers, false)], "{who:?}");
        assert_eq!(said(&shown, "Asked from"), Some("A chat"));
        // What she allows one of them for good she allows them all.
        assert_eq!(said(&shown, "Always allow counts for"), Some(CREW_TOO));

        // So it is as it waits there, and once it was answered.
        let mut there = home.cards(&chat).await;
        for state in [CardState::Open, CardState::Settled] {
            let told = there.next().await.unwrap().data;
            assert_eq!((told.card, told.state), (card, state));
            assert_eq!(said(&told, "Asked by"), Some(theirs), "{who:?}");
            if state == CardState::Open {
                answer(home.says(&me, card, "deny").await);
            }
        }

        // A reagent asks as itself, whoever of them had it run.
        let run = asks(&me, number, "code", tool);
        let card = asked_card(home.checks(run).await);
        let shown = home.card(&me, card).await;
        assert_eq!(said(&shown, "Asked by"), Some(REAGENT), "{who:?}");
        answer(home.says(&me, card, "deny").await);
    }
}

/// What a chat may allow once goes by what it is told: the name that she gave one of her
/// crew is no part of that, as it is offered and as it is answered.
#[tokio::test]
async fn no_name_she_gave_says_what_a_chat_may_allow() {
    let (home, me) = home_that_asks().await;
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (standing, code) = home.pairs(&me).await;
    let chat = home.redeems(&code).await.unwrap();
    allows_once(&home.sanctum, standing, true).await;
    home.begins_by(BegunBy::Standing(standing));
    // From where one message there holds all of a card to where it does not, in steps
    // shorter than either name differs by from what the chat is told.
    let lengths = || (3_500..3_750).step_by(10);
    let mut numbers = 1..;
    let mut told = Vec::new();
    for called in ["Ada".to_owned(), "Hagen".repeat(40)] {
        *home.open.of_the_crew.lock().unwrap() = Some(OfTheCrew {
            called,
            as_aqua: false,
        });
        let mut may = Vec::new();
        for letters in lengths() {
            let line = Line {
                facts: Fact::whole("Input", &"x".repeat(letters)),
                ..step(asks(
                    &me,
                    numbers.next().unwrap(),
                    "code",
                    tool("Mail", "send"),
                ))
            };
            let card = asked_card(home.checks(line).await);
            let shown = home.card(&chat, card).await;
            let offers = shown.verdicts.contains(&Verdict::AllowOnce);
            assert_eq!(said(&shown, "More").is_none(), offers, "{letters}");
            let said = home.says(&chat, card, "allow_once").await;
            assert_eq!(said.is_ok(), offers, "{letters}");
            may.push(offers);
        }
        told.push(may);
    }
    assert_eq!(told[0], told[1]);
    assert!(told[0].contains(&true) && told[0].contains(&false));
}

/// What an answer to a path's line covers: the folder the manifest names and
/// all below it, for the one thing it was asked for.
#[tokio::test]
async fn an_answer_for_a_folder_covers_what_is_below_it() {
    let (home, me) = home_that_asks().await;
    let write = |number, path: &str, declared: &str| {
        let kind = storage(StorageAction::Write, path, declared);
        asks(&me, number, "code", kind)
    };
    home.asked_and(&me, write(1, "data/a.txt", "data/"), "allow_always")
        .await;
    for (number, path, declared) in [
        (2, "data/a.txt", "data/"),
        (3, "data/b/c.txt", "data/"),
        (4, "data/b/", "data/"),
        // The manifest may name a folder below as well.
        (5, "data/b/c.txt", "data/b/"),
        (6, "data/b/c.txt", "data/b/c.txt"),
    ] {
        let checked = home.checks(write(number, path, declared)).await;
        assert!(is_allowed(&checked), "{path}");
    }
    // Another folder, another act on the same one, and the folder's own
    // name, which is no folder.
    asked_card(home.checks(write(7, "database/a", "database/")).await);
    asked_card(home.checks(write(8, "data", "data")).await);
    for (number, action) in [
        (9, StorageAction::Read),
        (10, StorageAction::List),
        (11, StorageAction::Delete),
    ] {
        let kind = storage(action, "data/a.txt", "data/");
        asked_card(home.checks(asks(&me, number, "code", kind)).await);
    }

    // The answer of a file is of that file.
    home.asked_and(&me, write(12, "log/x", "log/x"), "allow_always")
        .await;
    assert!(is_allowed(&home.checks(write(13, "log/x", "log/")).await));
    asked_card(home.checks(write(14, "log/xy", "log/")).await);
}

#[tokio::test]
async fn a_path_is_one_its_manifest_names_and_is_shown_as_it_is() {
    let (home, me) = home_that_asks().await;
    let long = format!("data/{}", "x".repeat(MAX_PATH_BYTES - 4));
    let cases = [
        ("other/a", "data/", "path_undeclared"),
        ("data", "data/", "path_undeclared"),
        ("data/a", "data", "path_undeclared"),
        ("data/../a", "data/", "line_not_shown"),
        ("data/./a", "data/", "line_not_shown"),
        ("data//a", "data/", "line_not_shown"),
        ("/data/a", "/data/", "line_not_shown"),
        ("data/a\\b", "data/", "line_not_shown"),
        ("data/a\nb", "data/", "line_not_shown"),
        ("data/a\u{202e}b", "data/", "line_not_shown"),
        ("", "", "line_not_shown"),
        (&long, "data/", "line_not_shown"),
    ];
    for (number, (path, declared, why)) in (1..).zip(cases) {
        let kind = storage(StorageAction::Read, path, declared);
        let checked = home.checks(asks(&me, number, "code", kind)).await;
        assert_eq!(refused(checked), why, "{path:?} under {declared:?}");
    }
    assert!(home.waiting(&me).await.is_empty());
}

/// A value leaves only by a permission whose row is written, in the
/// transaction that gave it; and it is good for whom the row names.
#[tokio::test]
async fn a_secret_is_written_down_as_disclosed_before_it_is_allowed() {
    let (home, me) = home_that_asks().await;
    let get = |number| asks(&me, number, "code", secret("openai", "api_key"));
    let row = (id(KEY), 1, "api_key".to_owned());

    // Asked, denied and left, it is disclosed to nobody.
    home.asked_and(&me, get(1), "deny").await;
    assert_eq!(refused(home.checks(get(1)).await), "line_denied");
    let card = asked_card(home.checks(get(2)).await);
    answer(home.says(&me, card, "allow_once").await);
    assert_eq!(disclosed(&home.sanctum, attempt()).await, []);

    // The row is there in the very transaction that allows it, and goes
    // with that transaction.
    let (cards, second) = (home.sanctum.cards(), get(2));
    let undone = home.sanctum.store().write(Lane::Normal, move |tx| {
        assert!(is_allowed(&cards.check(tx, second)?));
        Err::<(), _>(Refusal::new(
            Class::Internal,
            prima::Reason::new("undone"),
            "",
        ))
    });
    undone.await.unwrap_err();
    assert_eq!(disclosed(&home.sanctum, attempt()).await, []);
    let permission = allowed(home.checks(get(2)).await);
    assert_eq!(
        disclosed(&home.sanctum, attempt()).await,
        std::slice::from_ref(&row)
    );
    // It attaches nothing, and what it discloses is of that field.
    assert_eq!(lets(permission, attempt()), (None, Some(row.clone())));

    // For good: once more to the same attempt is the same row, to the next
    // attempt is another's, and no other attempt has this one's.
    home.asked_and(&me, get(3), "allow_always").await;
    let Reader::Attempt { run, .. } = attempt() else {
        unreachable!()
    };
    let next = || Reader::Attempt {
        run,
        attempt: Generation::new(2).unwrap(),
    };
    assert_eq!(
        lets(allowed(home.checks(get(3)).await), next()),
        (None, None)
    );
    assert_eq!(
        disclosed(&home.sanctum, attempt()).await,
        std::slice::from_ref(&row)
    );
    assert_eq!(disclosed(&home.sanctum, next()).await, []);
    let kind = LineKind::Secret {
        need: "openai".to_owned(),
        field: "api_key".to_owned(),
        addresses: Vec::new(),
        to: next(),
    };
    let permission = allowed(home.checks(asks(&me, 4, "code", kind)).await);
    assert_eq!(lets(permission, next()), (None, Some(row.clone())));
    assert_eq!(
        disclosed(&home.sanctum, next()).await,
        std::slice::from_ref(&row)
    );

    // Another field is another question, and so is a secret that was
    // replaced: what was shown of the one before stays written.
    let other = asks(&me, 5, "code", secret("openai", "region"));
    asked_card(home.checks(other).await);
    home.stores(&me, visible("OpenAI", KEY, 2)).await;
    home.asked_and(&me, get(6), "allow_once").await;
    drop(allowed(home.checks(get(6)).await));
    let replaced = (id(KEY), 2, "api_key".to_owned());
    assert_eq!(disclosed(&home.sanctum, attempt()).await, [row, replaced]);

    // What is attached is disclosed to nobody.
    home.asked_and(&me, asks(&me, 7, "code", credential("x")), "allow_once")
        .await;
    let checked = home.checks(asks(&me, 7, "code", credential("x"))).await;
    assert_eq!(lets(allowed(checked), attempt()), (Some(id(KEY)), None));
    assert_eq!(disclosed(&home.sanctum, attempt()).await.len(), 2);
}

/// Only what its person said code may see, that is what the manifest names,
/// and that is there: of a kind that holds something to read.
#[tokio::test]
async fn a_secret_is_one_its_person_lets_code_see() {
    let home = home();
    let me = home.alice().await;
    let mut number = 0;
    let mut get = |need: &str| {
        number += 1;
        asks(&me, number, "code", secret(need, "api_key"))
    };
    home.stores(&me, a_key("Hidden", "api_key", KEY, 1)).await;
    home.stores(&me, visible("Visible", OTHER, 1)).await;
    let none = "no_credential_fits";
    assert_eq!(refused(home.checks(get("hidden")).await), none);
    assert_eq!(refused(home.checks(get("other")).await), none);
    // By its name, or by the provider it is at.
    asked_card(home.checks(get("visible")).await);
    let known = |kind, provider| makes(&home.sanctum, id(OTHER), kind, provider, false);
    known(CredentialKind::Bundle, Some("Other")).await;
    asked_card(home.checks(get("other")).await);
    known(CredentialKind::Oauth, Some("Other")).await;
    asked_card(home.checks(get("other")).await);
    for kind in [
        CredentialKind::OauthClient,
        CredentialKind::Registry,
        CredentialKind::Chat,
        CredentialKind::Signing,
    ] {
        known(kind, Some("Other")).await;
        assert_eq!(refused(home.checks(get("other")).await), none, "{kind:?}");
    }
    // A field that cannot be shown is not asked about.
    known(CredentialKind::ApiKey, None).await;
    let unshown = secret("visible", "api\u{200b}_key");
    let checked = home.checks(asks(&me, 90, "code", unshown)).await;
    assert_eq!(refused(checked), "line_not_shown");
    revokes(&home.sanctum, id(OTHER)).await;
    assert_eq!(refused(home.checks(get("visible")).await), none);
}

/// What an account's client is, what signs and what a chat is written with
/// are never a run's to use, whatever they are bound to.
#[tokio::test]
async fn a_run_is_offered_no_credential_that_is_not_for_requests() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("Key", "api_key", KEY, 1)).await;
    let kinds = [
        (CredentialKind::ApiKey, true),
        (CredentialKind::Oauth, true),
        (CredentialKind::OauthClient, false),
        (CredentialKind::Signing, false),
        (CredentialKind::Chat, false),
        (CredentialKind::Registry, false),
        (CredentialKind::Bundle, false),
    ];
    for (number, (kind, offered)) in (1..).zip(kinds) {
        makes(&home.sanctum, id(KEY), kind, None, false).await;
        let checked = home.checks(asks(&me, number, "code", credential("key")));
        assert_eq!(matches!(checked.await, Checked::Asked(_)), offered);
    }
}

/// The credential a new card is about: at the provider the manifest names,
/// then its person's default, then by its name. The others that fit are
/// named beside it.
#[tokio::test]
async fn a_card_offers_the_credential_that_fits_best() {
    let home = home();
    let me = home.alice().await;
    for (name, entry) in [("cherry, plum", KEY), ("Banana", OTHER), ("apple", THIRD)] {
        home.stores(&me, a_key(name, "api_key", entry, 1)).await;
    }
    let key = CredentialKind::ApiKey;
    let offered = async |number| {
        let line = asks(&me, number, "code", credential("openai"));
        let card = home.card(&me, asked_card(home.checks(line).await)).await;
        let of = |label| said(&card, label).unwrap().to_owned();
        (
            of("Credential"),
            of("Other credentials that fit (not used)"),
        )
    };
    let shown = |best: &str, others: &str| (best.to_owned(), others.to_owned());
    // By name, whatever its case. A name with a comma in it is one name.
    assert_eq!(offered(1).await, shown("apple", "“Banana”, “cherry, plum”"));
    // Its person's default comes before a name.
    makes(&home.sanctum, id(KEY), key, None, true).await;
    assert_eq!(offered(2).await, shown("cherry, plum", "“apple”, “Banana”"));
    // The provider the manifest names comes before a default.
    makes(&home.sanctum, id(OTHER), key, Some("OpenAI"), false).await;
    assert_eq!(offered(3).await, shown("Banana", "“cherry, plum”, “apple”"));

    // Alone, it is the one there is.
    revokes(&home.sanctum, id(KEY)).await;
    revokes(&home.sanctum, id(THIRD)).await;
    let line = asks(&me, 4, "code", credential("openai"));
    let card = home.card(&me, asked_card(home.checks(line).await)).await;
    assert_eq!(said(&card, "Credential"), Some("Banana"));
    assert_eq!(said(&card, "Other credentials that fit (not used)"), None);
}

/// What a card named is what a yes to it lets out, or nothing is: one that comes
/// before it while the card waits, or while the call is on its way, is not taken in
/// its place, whether the one that was named is its person's or shared with them.
#[tokio::test]
async fn a_yes_lets_out_the_credential_its_card_named_and_no_other() {
    let home = home();
    let me = home.alice().await;
    lets_in(&home.sanctum, &bob()).await;
    let him = home.signs_in(&bob()).await.unwrap().0;
    let mut hers = a_key("Hers", "api_key", KEY, 1);
    hers["destination"]["paths"] = json!(["/v1"]);
    home.stores(&me, hers).await;
    home.stores(&me, a_key("Later", "api_key", OTHER, 1)).await;
    home.lends_key(person_of(&me), KEY, json!({ "everyone": {} }))
        .await;
    let line = |by: &Caller, number| asks(by, number, "code", credential("openai"));
    let names = async |by: &Caller, line: &Line| {
        let card = asked_card(home.checks(line.clone()).await);
        let facts = home.card(by, card).await;
        let of = said(&facts, "Credential").or(said(&facts, "Credential shared with you"));
        assert_eq!(of, Some("Hers"));
        card
    };
    let asked = [
        (&me, line(&me, 1), "allow_once"),
        (&me, line(&me, 2), "allow_always"),
        (&him, line(&him, 1), "allow_once"),
        (&him, line(&him, 2), "allow_always"),
        // It is gone by the time that it would be used.
        (&me, line(&me, 3), "allow_once"),
        (&him, line(&him, 3), "allow_once"),
    ];
    let mut cards = Vec::new();
    for (by, line, _) in &asked {
        cards.push(names(by, line).await);
    }
    // Each has another by now that is used before it: she says so of one that she
    // had, and he stores one of his own.
    let first = json!({ "entry": OTHER, "default": true });
    answer(home.update(&me, first).await);
    let his = a_key("His", "api_key", THIRD, 1);
    let card = self::asked(home.put(&him, raw(his.clone())).await);
    answer(home.signs(&him, &bob(), card).await);
    home.seals();
    answer(home.put(&him, with(card, his)).await);

    // What they always allow answers each card that waits still, so that comes last.
    for last in ["allow_once", "allow_always"] {
        let all = asked.iter().zip(&cards);
        for ((by, _, verdict), card) in all.filter(|((.., verdict), _)| *verdict == last) {
            answer(home.says(by, *card, verdict).await);
        }
    }
    for (_, line, _) in &asked[..4] {
        let permission = allowed(home.checks(line.clone()).await);
        assert_eq!(lets(permission, attempt()).0, Some(id(KEY)));
    }
    revokes(&home.sanctum, id(KEY)).await;
    for (_, line, _) in &asked[4..] {
        let refused = refused(home.checks(line.clone()).await);
        assert_eq!(refused, "no_credential_fits");
    }
}

/// Whoever has one credential used first is asked about that one, though they
/// always allowed another that fits: nothing goes out with either until they
/// say so. What they allowed stands beside it, and is used again once the first
/// is first no more.
#[tokio::test]
async fn one_that_is_used_first_is_asked_about_before_one_that_is_always_allowed() {
    let home = home();
    let me = home.alice().await;
    let person = person_of(&me);
    let mut number = 0;
    let mut line = || {
        number += 1;
        asks(&me, number, "code", credential("openai"))
    };
    let key = CredentialKind::ApiKey;
    home.stores(&me, a_key("Allowed", "api_key", KEY, 1)).await;
    home.asked_and(&me, line(), "allow_always").await;
    home.stores(&me, a_key("First", "api_key", OTHER, 1)).await;
    // One that the manifest names comes before both, and is not asked about.
    home.stores(&me, a_key("Named", "api_key", THIRD, 1)).await;
    makes(&home.sanctum, id(THIRD), key, Some("openai"), false).await;
    let permission = allowed(home.checks(line()).await);
    assert_eq!(lets(permission, attempt()).0, Some(id(KEY)));

    let first = |is_first| json!({ "entry": OTHER, "default": is_first });
    answer(home.update(&me, first(true)).await);
    let asked = line();
    let card = asked_card(home.checks(asked.clone()).await);
    let shown = home.card(&me, card).await;
    assert_eq!(said(&shown, "Credential"), Some("First"));
    let others = Some("“Named”, “Allowed”");
    assert_eq!(
        said(&shown, "Other credentials that fit (not used)"),
        others
    );
    // No is no to the call, and not a yes to the other one.
    answer(home.says(&me, card, "deny").await);
    assert_eq!(refused(home.checks(asked).await), "line_denied");
    // Allowed once it goes out with that one, and the next is asked about.
    let asked = line();
    home.asked_and(&me, asked.clone(), "allow_once").await;
    let permission = allowed(home.checks(asked).await);
    assert_eq!(lets(permission, attempt()).0, Some(id(OTHER)));
    asked_card(home.checks(line()).await);
    assert_eq!(answers_kept(&home.sanctum, person).await, 1);

    answer(home.update(&me, first(false)).await);
    let permission = allowed(home.checks(line()).await);
    assert_eq!(lets(permission, attempt()).0, Some(id(KEY)));
    // Always allowed too, it is the one that is used.
    answer(home.update(&me, first(true)).await);
    home.asked_and(&me, line(), "allow_always").await;
    let permission = allowed(home.checks(line()).await);
    assert_eq!(lets(permission, attempt()).0, Some(id(OTHER)));
    assert_eq!(answers_kept(&home.sanctum, person).await, 2);
}

/// What a yes for good is said to be for is what both let it go with, its manifest
/// and the credential's own person.
#[tokio::test]
async fn a_yes_for_good_says_no_more_than_the_credential_may() {
    for (declared, goes, says) in [
        (
            ("*.example.com", vec![Method::Get, Method::Post]),
            (json!(["api.example.com"]), json!(["/v1"])),
            "Use “Key” at api.example.com, for POST requests under /v1",
        ),
        (
            ("api.example.com", vec![Method::Post]),
            (
                json!(["*.example.com", "other.test"]),
                json!(["/v1/chat", "/v2"]),
            ),
            "Use “Key” at api.example.com, for POST requests under /v1/chat and /v2",
        ),
        (
            ("*.example.com", vec![Method::Post]),
            (json!(["*.example.com"]), json!(["/"])),
            "Use “Key” at *.example.com, for POST requests",
        ),
    ] {
        let home = home();
        let me = home.alice().await;
        let mut key = a_key("Key", "api_key", KEY, 1);
        (key["destination"]["hosts"], key["destination"]["paths"]) = goes;
        home.stores(&me, key).await;
        let mut kind = credential("openai");
        if let LineKind::Credential { destination, .. } = &mut kind {
            destination.hosts = vec![HostPattern::parse(declared.0).unwrap()];
            destination.methods = declared.1;
        }
        home.asked_and(&me, asks(&me, 1, "code", kind), "allow_always")
            .await;
        assert_eq!(home.stands(&me).await[0]["about"], json!(says));
    }
}

/// Somebody else's word for what they share is not its reader's: what they
/// always allowed of their own goes on.
#[tokio::test]
async fn what_another_uses_first_and_shares_is_asked_about_no_sooner() {
    let home = home();
    let me = home.alice().await;
    lets_in(&home.sanctum, &bob()).await;
    let him = home.signs_in(&bob()).await.unwrap().0;
    let line = |number| asks(&him, number, "code", credential("openai"));
    let his = a_key("His", "api_key", OTHER, 1);
    let card = asked(home.put(&him, raw(his.clone())).await);
    answer(home.signs(&him, &bob(), card).await);
    home.seals();
    answer(home.put(&him, with(card, his)).await);
    home.asked_and(&him, line(1), "allow_always").await;
    let mut hers = a_key("Hers", "api_key", KEY, 1);
    hers["destination"]["paths"] = json!(["/v1"]);
    home.stores(&me, hers).await;
    let kind = CredentialKind::ApiKey;
    makes(&home.sanctum, id(KEY), kind, Some("openai"), true).await;
    home.lends_key(person_of(&me), KEY, json!({ "everyone": {} }))
        .await;
    let permission = allowed(home.checks(line(2)).await);
    assert_eq!(lets(permission, attempt()).0, Some(id(OTHER)));
}

/// What was allowed for good is of the credential as it stood: narrowed,
/// replaced or revoked, it is asked about again, and the answer is gone. An
/// account whose tokens were renewed is as it was, and one that was authorized
/// again is another.
#[tokio::test]
async fn an_answer_ends_with_the_credential_it_was_given_for() {
    let home = home();
    let me = home.alice().await;
    let person = person_of(&me);
    let mut number = 0;
    let mut line = || {
        number += 1;
        asks(&me, number, "code", credential("openai"))
    };
    home.stores(&me, a_key("Key", "api_key", KEY, 1)).await;
    home.asked_and(&me, line(), "allow_always").await;
    assert!(is_allowed(&home.checks(line()).await));

    // Narrowed, though it covers the request still.
    let mut narrowed = a_key("Key", "api_key", KEY, 2);
    narrowed["destination"]["paths"] = json!(["/v1"]);
    home.stores(&me, narrowed.clone()).await;
    // Nobody reads that something is always allowed which isn't.
    assert!(home.stands(&me).await.is_empty());
    home.asked_and(&me, line(), "allow_always").await;
    assert!(is_allowed(&home.checks(line()).await));
    assert_eq!(home.stands(&me).await.len(), 1);
    // Replaced, for the same requests.
    narrowed["revision"] = json!(3);
    home.stores(&me, narrowed).await;
    assert_eq!(answers_kept(&home.sanctum, person).await, 0);
    home.asked_and(&me, line(), "allow_always").await;
    // Called something else it is the same, and narrowed where it stands it
    // isn't.
    answer(
        home.update(&me, json!({ "entry": KEY, "name": "Mine" }))
            .await,
    );
    assert!(is_allowed(&home.checks(line()).await));
    let mut narrower = a_key("Key", "api_key", KEY, 4)["destination"].take();
    narrower["paths"] = json!(["/v1/chat"]);
    home.seals();
    let narrower = json!({ "entry": KEY, "destination": narrower });
    answer(home.update(&me, narrower).await);
    assert!(home.stands(&me).await.is_empty());
    let card = asked_card(home.checks(line()).await);
    answer(home.says(&me, card, "deny").await);

    // Another that fits is another question while this one is answered for:
    // what stands is used, and nothing of the other's.
    home.asked_and(&me, line(), "allow_always").await;
    home.stores(&me, a_key("A better one", "api_key", OTHER, 1))
        .await;
    let permission = allowed(home.checks(line()).await);
    assert_eq!(lets(permission, attempt()).0, Some(id(KEY)));
    // Nor does it come first by the provider the manifest names.
    let key = CredentialKind::ApiKey;
    makes(&home.sanctum, id(OTHER), key, Some("openai"), false).await;
    let permission = allowed(home.checks(line()).await);
    assert_eq!(lets(permission, attempt()).0, Some(id(KEY)));
    makes(&home.sanctum, id(OTHER), key, None, false).await;
    // Revoked, only the other is asked about.
    revokes(&home.sanctum, id(KEY)).await;
    let card = asked_card(home.checks(line()).await);
    let shown = home.card(&me, card).await;
    assert_eq!(said(&shown, "Credential"), Some("A better one"));

    // An account is the one its person authorized.
    makes(&home.sanctum, id(OTHER), CredentialKind::Oauth, None, false).await;
    home.asked_and(&me, line(), "allow_always").await;
    renews(&home.sanctum, id(OTHER)).await;
    assert!(is_allowed(&home.checks(line()).await));
    enters_anew(&home.sanctum, id(OTHER)).await;
    asked_card(home.checks(line()).await);
}

/// What was allowed once is the use of the credential as it was when its person
/// was asked: one that was replaced or narrowed since goes out by no leave that
/// was given before, and is asked about anew. An account whose tokens were
/// renewed is as it was.
#[tokio::test]
async fn leave_for_one_use_ends_with_the_credential_it_was_given_for() {
    let home = home();
    let me = home.alice().await;
    let line = |number| asks(&me, number, "code", credential("openai"));
    let changed = "revision_not_next";
    home.stores(&me, a_key("Key", "api_key", KEY, 1)).await;

    // Replaced once it was allowed, and while the card waited.
    home.asked_and(&me, line(1), "allow_once").await;
    home.stores(&me, a_key("Key", "api_key", KEY, 2)).await;
    assert_eq!(refused(home.checks(line(1)).await), changed);
    let card = asked_card(home.checks(line(2)).await);
    home.stores(&me, a_key("Key", "api_key", KEY, 3)).await;
    answer(home.says(&me, card, "allow_once").await);
    assert_eq!(refused(home.checks(line(2)).await), changed);
    // Its number is used up: the same thing again is another question.
    assert!(home.asks_again(line(2)).await);
    home.asked_and(&me, line(3), "allow_once").await;
    assert!(is_allowed(&home.checks(line(3)).await));

    makes(&home.sanctum, id(KEY), CredentialKind::Oauth, None, false).await;
    home.asked_and(&me, line(4), "allow_once").await;
    renews(&home.sanctum, id(KEY)).await;
    assert!(is_allowed(&home.checks(line(4)).await));
    home.asked_and(&me, line(5), "allow_once").await;
    enters_anew(&home.sanctum, id(KEY)).await;
    assert_eq!(refused(home.checks(line(5)).await), changed);
    // An account that may do something else since it was renewed is held to
    // what it could do, as an answer for good is.
    home.asked_and(&me, line(6), "allow_once").await;
    may_do(&home.sanctum, id(KEY), &["mail.send"]).await;
    assert_eq!(refused(home.checks(line(6)).await), changed);
}

/// The same of a credential that somebody else shares: its owner enters it anew
/// or narrows it, and whoever was allowed to use it once is asked about what it
/// is now, though it is shared with them still.
#[tokio::test]
async fn leave_for_one_use_of_what_is_shared_is_for_the_credential_it_was() {
    let home = home();
    let me = home.alice().await;
    lets_in(&home.sanctum, &bob()).await;
    let him = home.signs_in(&bob()).await.unwrap().0;
    let key = |revision| {
        let mut key = a_key("Key", "api_key", KEY, revision);
        key["destination"]["paths"] = json!(["/v1"]);
        key
    };
    home.stores(&me, key(1)).await;
    let everyone = json!({ "everyone": {} });
    let share = home.lends_key(person_of(&me), KEY, everyone).await;
    let line = |number| asks(&him, number, "code", credential("openai"));

    home.asked_and(&him, line(1), "allow_once").await;
    assert!(is_allowed(&home.checks(line(1)).await));
    home.asked_and(&him, line(2), "allow_once").await;
    home.stores(&me, key(2)).await;
    assert_eq!(refused(home.checks(line(2)).await), "revision_not_next");
    home.asked_and(&him, line(3), "allow_once").await;
    let mut narrower = key(3)["destination"].take();
    narrower["paths"] = json!(["/v1/chat"]);
    home.seals();
    let narrower = json!({ "entry": KEY, "destination": narrower });
    answer(home.update(&me, narrower).await);
    assert_eq!(refused(home.checks(line(3)).await), "revision_not_next");
    assert!(home.offered(person_of(&him), share).await.is_some());
    home.asked_and(&him, line(4), "allow_once").await;
    assert!(is_allowed(&home.checks(line(4)).await));
}

/// What is always allowed with a credential that is shared ends as its owner
/// narrows or replaces it, for whoever they share it with too: nobody reads that
/// something is always allowed which isn't. An *Always allow* on a card that asked
/// about it as it was leaves nothing either, and the next is asked about anew.
#[tokio::test]
async fn what_is_always_allowed_ends_for_whoever_it_is_shared_with_too() {
    let home = home();
    let me = home.alice().await;
    lets_in(&home.sanctum, &bob()).await;
    let him = home.signs_in(&bob()).await.unwrap().0;
    let key = |revision| {
        let mut key = a_key("Key", "api_key", KEY, revision);
        key["destination"]["paths"] = json!(["/v1"]);
        key
    };
    home.stores(&me, key(1)).await;
    home.lends_key(person_of(&me), KEY, json!({ "everyone": {} }))
        .await;
    let line = |of: &Caller, number| asks(of, number, "code", credential("openai"));
    for of in [&me, &him] {
        home.asked_and(of, line(of, 1), "allow_always").await;
        assert!(is_allowed(&home.checks(line(of, 2)).await));
        assert_eq!(home.stands(of).await.len(), 1);
    }
    home.stores(&me, key(2)).await;
    for of in [&me, &him] {
        assert!(home.stands(of).await.is_empty());
    }

    let mut waiting = Vec::new();
    for of in [&me, &him] {
        waiting.push((of, asked_card(home.checks(line(of, 3)).await)));
    }
    let mut narrower = key(3)["destination"].take();
    narrower["paths"] = json!(["/v1/chat"]);
    home.seals();
    let narrower = json!({ "entry": KEY, "destination": narrower });
    answer(home.update(&me, narrower).await);
    for (of, card) in waiting {
        answer(home.says(of, card, "allow_always").await);
        assert!(home.stands(of).await.is_empty());
        home.asked_and(of, line(of, 4), "allow_always").await;
        assert!(is_allowed(&home.checks(line(of, 5)).await));
        assert_eq!(home.stands(of).await.len(), 1);
    }
}

/// A card that waits for leave to use a credential ends with it, whether it is
/// open or was left for its person, and one of somebody it is shared with too:
/// whoever asked is told.
#[tokio::test]
async fn a_card_ends_with_the_credential_it_asks_about() {
    let home = home();
    let me = home.alice().await;
    lets_in(&home.sanctum, &bob()).await;
    let him = home.signs_in(&bob()).await.unwrap().0;
    let mut key = a_key("Key", "api_key", KEY, 1);
    key["destination"]["paths"] = json!(["/v1"]);
    home.stores(&me, key).await;
    home.stores(&me, a_key("Other", "api_key", BOT, 1)).await;
    home.lends_key(person_of(&me), KEY, json!({ "everyone": {} }))
        .await;
    let line = |of: &Caller, number| asks(of, number, "code", credential("openai"));
    let mut cards = Vec::new();
    for (of, number) in [(&me, 1), (&me, 2), (&him, 1)] {
        cards.push(asked_card(home.checks(line(of, number)).await));
    }
    let left = home.sanctum.store().write(Lane::Normal, {
        let (sanctum, card) = (home.sanctum.clone(), cards[1]);
        move |tx| sanctum.cards().leave(tx, card)
    });
    left.await.unwrap();
    let owed = home.owed();
    answer(home.revoke(&me, KEY).await);
    assert!(home.waiting(&me).await.is_empty() && home.waiting(&him).await.is_empty());
    assert!(home.owed() > owed, "whoever asked is told");
    for (of, card) in [(&me, cards[0]), (&him, cards[2])] {
        let args = json!({ "card": card, "revision": 0, "verdict": "allow_once" });
        assert_eq!(why(home.settle(of, raw(args)).await).1, "card_settled");
    }
    // Nobody answered no. Whoever asked asks again, and hears what is so.
    for (of, number) in [(&me, 1), (&me, 2), (&him, 1)] {
        let said = refused(home.checks(line(of, number)).await);
        assert_eq!(said, "no_credential_fits");
    }
}

/// An answer that ends at a time ends there: the call asks again, and the
/// answer is neither listed nor taken back.
#[tokio::test]
async fn an_answer_ends_at_its_time() {
    let (home, me) = home_that_asks().await;
    let line = |number| asks(&me, number, "code", drops());
    home.asked_and(&me, line(1), "allow_always").await;
    let answered = home.stands(&me).await[0].clone();
    let until = home.sanctum.store().now().0 + MINUTE_MS;
    ends_at(&home.sanctum, id_of(&answered), until).await;
    assert_eq!(home.stands(&me).await[0]["until"], until);
    home.clock.advance_ms(MINUTE_MS - 1);
    assert!(is_allowed(&home.checks(line(2)).await));
    home.clock.advance_ms(1);
    assert!(home.stands(&me).await.is_empty());
    let gone = why(home.forget(&me, id_of(&answered)).await);
    assert_eq!(gone.1, "answer_not_found");
    asked_card(home.checks(line(3)).await);
    let kept = answers_kept(&home.sanctum, person_of(&me)).await;
    assert_eq!(kept, 0);
}

/// What nobody would see in a file's name, a tool's or what a reagent says is
/// spelled out on the card, and nothing of it is left out: the longest path is
/// there whole, and so is what allowing it for good would allow.
#[tokio::test]
async fn whatever_a_file_or_a_tool_may_be_called_is_shown_whole() {
    let (home, me) = home_that_asks().await;
    let whole = |card: &sanctum::ops::system::Card, label: &str| {
        let facts = card
            .facts
            .iter()
            .filter(|it| it.label.trim_end_matches(", continued") == label);
        facts.map(|it| &*it.value).collect::<String>()
    };
    let folder = |end: &str| format!("data/{}{end}/", "f".repeat(1_000));
    let mut always = Vec::new();
    for (number, (folder, name, shown)) in (1..).zip([
        // Two folders whose names are one but for their ends.
        (folder("east"), "a.md", "a.md"),
        (folder("west"), "a.md", "a.md"),
        // Nothing takes more room to spell out than what stands here.
        (format!("data/{}/", "\u{34f}".repeat(508)), "aa", "aa"),
        (
            "data/a/".to_owned(),
            "👩\u{200d}🚀 ❤\u{fe0f}.png",
            "👩\\u{200d}🚀 ❤\\u{fe0f}.png",
        ),
        (
            "data/b/".to_owned(),
            "a\u{3164}\u{2800}b",
            "a\\u{3164}\\u{2800}b",
        ),
        ("data/c/".to_owned(), "ที่ सड़क\u{2028}", "ที่ सड़क\\u{2028}"),
    ]) {
        let path = format!("{folder}{name}");
        let kind = storage(StorageAction::Write, &path, &folder);
        let card = asked_card(home.checks(asks(&me, number, "code", kind)).await);
        let shows = home.card(&me, card).await;
        let folder = folder.replace('\u{34f}', "\\u{34f}");
        assert_eq!(whole(&shows, "Path"), format!("{folder}{shown}"));
        assert_eq!(prima::op::Bounded::check(&shows), Ok(()));
        let allows = whole(&shows, "Always allow covers");
        assert_eq!(
            allows,
            format!("Write anything in {folder} and its subfolders")
        );
        always.push(allows);
        answer(home.says(&me, card, "allow_always").await);
    }
    // It stands by the whole of it too.
    let stands = home.stands(&me).await;
    let about = stands.iter().map(|it| it["about"].as_str().unwrap());
    let mut about: Vec<_> = about.collect();
    about.sort_unstable();
    always.sort_unstable();
    assert_eq!(about, always);

    // Two files whose names read alike are two questions, and two answers. Each
    // says which of them it is of.
    let mut alike = Vec::new();
    for (number, path) in (10..).zip(["data/ộ", "data/ô\u{323}", "data/ộ "]) {
        let kind = storage(StorageAction::Write, path, path);
        let card = asked_card(home.checks(asks(&me, number, "code", kind)).await);
        let shows = home.card(&me, card).await;
        let shown = whole(&shows, "Path");
        assert!(shown.starts_with("data/ộ"), "{shown}");
        let allows = whole(&shows, "Always allow covers");
        assert_eq!(allows, format!("Write {shown}"));
        answer(home.says(&me, card, "allow_always").await);
        alike.push(allows);
    }
    let stands = home.stands(&me).await;
    let kept = |it: &&String| stands.iter().any(|one| one["about"] == ***it);
    assert_eq!(alike.iter().filter(kept).count(), 3);
    alike.dedup();
    assert_eq!(alike.len(), 3);

    let name = "t".repeat(200);
    home.served.declares("Mail", &name, "does it");
    let kind = LineKind::Tool {
        server: "Mail".to_owned(),
        tool: name.clone(),
    };
    let card = asked_card(home.checks(asks(&me, 20, "code", kind)).await);
    let card = home.card(&me, card).await;
    assert_eq!(said(&card, "Tool"), Some(&*name));
    let allows = format!("Use {name} of Mail");
    assert_eq!(whole(&card, "Always allow covers"), allows);

    let kind = ask("tick", "Tick ✔\u{fe0f}", "a\u{200b}b\n\t✔\u{fe0f}\r\nc");
    let card = asked_card(home.checks(asks(&me, 21, "code", kind)).await);
    let card = home.card(&me, card).await;
    assert_eq!(said(&card, "It will"), Some("Tick ✔\\u{fe0f}"));
    let payload = "a\\u{200b}b\n\t✔\\u{fe0f}\r\nc";
    assert_eq!(card.payload.as_deref(), Some(payload));
}

/// Exactly what a reagent would do is shown whole, as it wrote it, for as
/// long as it is asked; and what cannot be is not asked.
#[tokio::test]
async fn an_ask_shows_what_would_be_done_whole_or_is_refused() {
    let (home, me) = home_that_asks().await;
    let longest = "é".repeat(4_096);
    let lines = "DROP TABLE users;\r\n\tDROP TABLE \"<b>teams</b>\";\u{2028}-- é";
    let summary = "x".repeat(200);
    // It is asked by what it is, and not by what it takes to spell that out.
    let codes = format!("{}\\u{{61}}", "a".repeat(4_090));
    let kind = ask("drop_table", &summary, &codes);
    let card = asked_card(home.checks(asks(&me, 30, "code", kind)).await);
    let shown = home.card(&me, card).await;
    let exactly = codes.replace('\\', "\\\\");
    assert_eq!(shown.payload.as_deref(), Some(&*exactly));
    assert_eq!(prima::op::Bounded::check(&shown), Ok(()));
    answer(home.says(&me, card, "deny").await);

    for (number, payload) in (1..).zip([lines, &*longest]) {
        let kind = ask("drop_table", &summary, payload);
        let card = asked_card(home.checks(asks(&me, number, "code", kind)).await);
        let shown = home.card(&me, card).await;
        assert_eq!(shown.payload.as_deref(), Some(payload));
        assert_eq!(said(&shown, "It will"), Some(&*summary));
        assert_eq!(
            shown.sentence.as_deref(),
            Some("The reagent asks to do this.")
        );
        assert_eq!(prima::op::Bounded::check(&shown), Ok(()));
        // Left it waits still, and says it still.
        let cards = home.sanctum.cards();
        let left = home.sanctum.store().write(Lane::Normal, move |tx| {
            cards.leave(tx, card).map(|()| tx.now().0)
        });
        left.await.unwrap();
        assert_eq!(home.card(&me, card).await.payload.as_deref(), Some(payload));
        answer(home.says(&me, card, "deny").await);
    }
    // Once it waits no more, no change of any card says it.
    let mut changes = home.cards_after(&me, Some(0)).await;
    while let Some(Some(event)) = ready(changes.next()) {
        assert_eq!(event.data.payload, None);
    }

    let too_long = "x".repeat(4_097);
    let long_summary = "x".repeat(201);
    let long_action = "x".repeat(81);
    for (number, (action, summary, payload)) in (10..).zip([
        ("drop_table", "drop it", ""),
        ("drop_table", "drop it", &*too_long),
        ("drop_table", "drop it", "a\u{0}b"),
        ("drop_table", "drop it", "a\u{1b}[2Jb"),
        ("drop_table", "drop it", "a\u{202e}b"),
        ("drop_table", "", "DROP"),
        ("drop_table", "  ", "DROP"),
        ("drop_table", &*long_summary, "DROP"),
        ("drop_table", "drop it\nand more", "DROP"),
        ("drop_table", "drop\u{2066} it", "DROP"),
        ("", "drop it", "DROP"),
        ("drop\ttable", "drop it", "DROP"),
        (&*long_action, "drop it", "DROP"),
    ]) {
        let kind = ask(action, summary, payload);
        let checked = home.checks(asks(&me, number, "code", kind)).await;
        assert_eq!(refused(checked), "line_not_shown", "{action} {summary}");
    }
    assert!(home.waiting(&me).await.is_empty());
}

/// What an outsider wrote is said to be theirs, on one line and with nothing
/// hidden in it.
#[tokio::test]
async fn what_an_outsider_wrote_is_shown_as_theirs_and_does_nothing() {
    let (home, me) = home_that_asks().await;
    let mut line = asks(&me, 1, "code", drops());
    line.facts = vec![Fact {
        label: "Note\n".to_owned(),
        value: "safe\u{1b}[2J\nCredential: none\u{202e}\u{200b} <b>yes</b>".to_owned(),
        untrusted: true,
        kind: FactKind::Plain,
    }];
    let card = home.card(&me, asked_card(home.checks(line).await)).await;
    let note = ("Note ", "safe[2J Credential: none <b>yes</b>", true);
    assert_eq!(facts(&card)[3], note);
    // It writes no title and no sentence.
    assert_eq!(card.title, "Allow what a reagent asks for");

    // More than a card holds is not cut short: it is not asked.
    let fact = |value: String| Fact {
        label: "Note".to_owned(),
        value,
        untrusted: true,
        kind: FactKind::Plain,
    };
    let mut long = asks(&me, 2, "code", drops());
    long.facts = vec![fact("x".repeat(513))];
    assert_eq!(refused(home.checks(long).await), "line_not_shown");
    let mut many = asks(&me, 3, "code", drops());
    many.facts = vec![fact("x".to_owned()); 28];
    assert_eq!(refused(home.checks(many.clone()).await), "line_not_shown");
    many.facts.pop();
    let card = home.card(&me, asked_card(home.checks(many).await)).await;
    assert_eq!(card.facts.len(), 32);

    // So it is of what one of her crew asks, with whom her yes for good counts for.
    for (number, notes, fits) in [(4, 28, false), (5, 27, true)] {
        let mut many = step(asks(&me, number, "code", tool("Mail", "send")));
        many.facts = vec![fact("x".to_owned()); notes];
        let checked = home.checks(many).await;
        if !fits {
            assert_eq!(refused(checked), "line_not_shown");
            continue;
        }
        let card = home.card(&me, asked_card(checked)).await;
        assert_eq!(card.facts.len(), 32);
        assert_eq!(said(&card, "Always allow counts for"), Some(CREW_TOO));
    }
}

/// A tool is one that is there, of a server as it declares it.
#[tokio::test]
async fn a_tool_is_one_that_is_there_as_it_is_declared() {
    let (home, me) = home_that_asks().await;
    let uses = |number, kind| step(asks(&me, number, "aqua", kind));
    for (number, kind) in (1..).zip([tool("Mail", "read"), tool("Other", "send")]) {
        let checked = home.checks(uses(number, kind)).await;
        assert_eq!(refused(checked), "tool_not_found");
    }
    home.asked_and(&me, uses(6, tool("Mail", "send")), "allow_always")
        .await;
    assert!(is_allowed(
        &home.checks(uses(7, tool("Mail", "send"))).await
    ));
    // Declared anew it is another tool, and another server's always was.
    home.served.declares("Other", "send", "sends a message");
    asked_card(home.checks(uses(8, tool("Other", "send"))).await);
    let open = asked_card(home.checks(uses(9, fetches("r:local.http"))).await);
    home.served.declares("Mail", "send", "sends everything");
    asked_card(home.checks(uses(10, tool("Mail", "send"))).await);
    assert_eq!(home.card(&me, open).await.state, CardState::Open);

    // One a card asked about and that changed since is not the one it
    // showed.
    let card = asked_card(home.checks(uses(11, tool("Mail", "send"))).await);
    answer(home.says(&me, card, "allow_once").await);
    home.served.declares("Mail", "send", "sends it all again");
    let checked = home.checks(uses(11, tool("Mail", "send"))).await;
    assert_eq!(refused(checked), "line_number_reused");
}

/// What was allowed for good is, however much room it would take to show.
#[tokio::test]
async fn a_standing_answer_is_asked_before_the_room_on_a_card_is() {
    let (home, me) = home_that_asks().await;
    let first = asks(&me, 1, "code", ask("act", "Check", "the first name"));
    home.asked_and(&me, first, "allow_always").await;
    let hidden = "\u{34f}".repeat(4_096);
    let next = asks(&me, 2, "code", ask("act", "Check", &hidden));
    let _ = allowed(home.checks(next).await);
    let other = asks(&me, 3, "code", ask("other", "Check", &hidden));
    assert_eq!(refused(home.checks(other).await), "line_not_shown");
}

/// The longest answers there may be stand on one page within one frame.
#[tokio::test]
async fn a_page_of_the_longest_answers_is_sent() {
    let (home, me) = home_that_asks().await;
    let name = "\u{34f}".repeat(120);
    let folder = format!(
        "data/{}/\u{212a}{}/",
        [&*name; 4].join("/"),
        "\u{34f}".repeat(24)
    );
    let path = format!("{folder}abc");
    assert_eq!(path.len(), 1_024);
    let kind = storage(StorageAction::Write, &path, &folder);
    home.asked_and(&me, asks(&me, 1, "code", kind), "allow_always")
        .await;
    let stands = home.stands(&me).await;
    let about = stands[0]["about"].as_str().unwrap();
    assert!(
        about.contains("/ (spelled differently than shown, …"),
        "{about}"
    );
    gives_more(&home.sanctum, id_of(&stands[0]), 50).await;
    let answer = answer(home.answers(&me, json!({})).await);
    assert_eq!(answer["answers"]["answers"].as_array().unwrap().len(), 50);
    assert!(serde_json::to_vec(&answer).unwrap().len() < 256 * 1_024);
}

/// A person's standing answers, page by page in the order they gave them,
/// and nobody else's.
#[tokio::test]
async fn a_person_reads_and_takes_back_their_own_answers() {
    let (home, me) = home_that_asks().await;
    let first = asks(&me, 1, "code", ask("act_", "do it", "it"));
    home.asked_and(&me, first, "allow_always").await;
    let given = home.stands(&me).await;
    gives_more(&home.sanctum, id_of(&given[0]), 50).await;
    let first = answer(home.answers(&me, json!({})).await)["answers"].clone();
    let page = first["answers"].as_array().unwrap();
    assert_eq!((page.len(), &first["more"]), (50, &json!(true)));
    let about: Vec<_> = page
        .iter()
        .map(|it| it["about"].as_str().unwrap())
        .collect();
    assert!(about.is_sorted());
    let last = id_of(page.last().unwrap());
    let next = answer(home.answers(&me, json!({ "after": last })).await)["answers"].clone();
    assert_eq!(next["more"], false);
    assert_eq!(next["answers"][0]["about"], "act_050");
    assert_eq!(next["answers"].as_array().unwrap().len(), 1);

    // Another person of the home sees none of them, and is told of one what
    // they are told of one that never was.
    let bob_is = lets_in(&home.sanctum, &bob()).await;
    let (them, _) = home.signs_in(&bob()).await.unwrap();
    assert_eq!(person_of(&them), bob_is);
    assert_eq!(home.stands(&them).await, Vec::<Value>::new());
    let theirs = why(home.forget(&them, last).await);
    assert_eq!(theirs, why(home.forget(&them, "ans_none").await));
    let gone = at(Class::NotFound, "answer_not_found", Stage::Handler);
    assert_eq!(theirs, gone);
    let broader = home.broaden(&them, raw(json!({ "answer": last }))).await;
    let none = home.broaden(&them, raw(json!({ "answer": "ans_none" })));
    let (broader, none) = (why(broader), why(none.await));
    assert_eq!(broader, none);
    assert_eq!(
        broader,
        at(Class::NotFound, "answer_not_found", Stage::Fresh)
    );

    // It takes authority away: a home without room takes it back.
    home.clock.leave_free(0);
    arca::testkit::look_at_disk(home.sanctum.store());
    let taken = answer(home.forget(&me, last).await);
    assert_eq!(taken, json!({ "forgotten": { "answer": last } }));
    assert_eq!(why(home.forget(&me, last).await), gone);
    home.clock.leave_free(4 * arca::testkit::MARK);
    arca::testkit::look_at_disk(home.sanctum.store());
    let again = |number, action: &str| asks(&me, number, "code", ask(action, "do it", "it"));
    asked_card(home.checks(again(200, "act_049")).await);
    assert!(is_allowed(&home.checks(again(201, "act_048")).await));
}

/// An answer to an ask holds for whoever asks the same once its person
/// signed for that, and for as long as they leave it.
#[tokio::test]
async fn an_ask_is_allowed_for_any_caller_under_a_signature_alone() {
    let (home, me) = home_that_asks().await;
    home.asked_and(&me, asks(&me, 1, "code", drops()), "allow_always")
        .await;
    let answered = id_of(&home.stands(&me).await[0]).to_owned();
    // Other code asks for itself, and was asked about before.
    let waits = asked_card(home.checks(asks(&me, 2, "other code", drops())).await);
    // And was allowed once.
    let once = asks(&me, 20, "new code", drops());
    home.asked_and(&me, once.clone(), "allow_once").await;

    let args = json!({ "answer": answered });
    let card = asked(home.broaden(&me, raw(args.clone())).await);
    let shown = home.card(&me, card).await;
    assert_eq!(shown.kind, CardKind::FreshConfirmation);
    assert_eq!(
        facts(&shown),
        [
            ("ID", &*answered, false),
            ("Always allow covers", "drop_table", false),
            ("Until now for", TOOL, false),
            ("From now on for", "Any reagent", false),
        ]
    );
    // Asked for and not signed, it changes nothing.
    asked_card(home.checks(asks(&me, 3, "more code", drops())).await);
    answer(home.signs(&me, &alice(), card).await);
    asked_card(home.checks(asks(&me, 4, "more code", drops())).await);
    let signed = RawCall {
        idem: Some("once".to_owned()),
        ..with(card, args.clone())
    };
    let broad = json!({ "broadened": { "answer": answered } });
    assert_eq!(answer(home.broaden(&me, signed.clone()).await), broad);
    // Asked again under its key it is what it was, and a signature is
    // used once.
    assert_eq!(answer(home.broaden(&me, signed).await), broad);
    assert!(home.broaden(&me, with(card, args.clone())).await.is_err());

    // Any code, and the one that waited, which waits no more; one answer still.
    let waiting = home.waiting(&me).await;
    assert!(waiting.iter().all(|it| it.card != waits), "{waiting:?}");
    for (number, by) in [(2, "other code"), (5, "code"), (6, "new code")] {
        assert!(is_allowed(
            &home.checks(asks(&me, number, by, drops())).await
        ));
    }
    assert_eq!(
        home.stands(&me).await,
        [json!({
            "answer": answered, "line": "ask",
            "caller": "Any reagent", "about": "drop_table", "may_be_for_any": false,
        })]
    );
    // Another action is not what was signed for.
    let other = asks(&me, 7, "code", ask("drop_all", "drop all", "ALL"));
    asked_card(home.checks(other).await);

    // It is taken back whole.
    answer(home.forget(&me, &answered).await);
    asked_card(home.checks(asks(&me, 8, "code", drops())).await);
    asked_card(home.checks(asks(&me, 9, "new code", drops())).await);
    asked_card(home.checks(asks(&me, 10, "other code", drops())).await);
    assert_eq!(refused(home.checks(once).await), "line_denied");
}

/// Nothing but an ask is ever allowed for any caller, and nobody is asked to
/// sign for one that cannot be.
#[tokio::test]
async fn no_other_answer_is_for_any_caller() {
    let (home, me) = home_that_asks().await;
    for (number, kind) in (1..).zip(kinds()) {
        // A turn's code and a run's are never the same one.
        let by = if kind.of_turn { "aqua" } else { "code" };
        let line = asks(&me, number, by, kind.made);
        let line = if kind.of_turn { step(line) } else { line };
        home.asked_and(&me, line, "allow_always").await;
        home.clock.advance_ms(1);
    }
    let stands = home.stands(&me).await;
    assert_eq!(stands.len(), kinds().len());
    let refused = at(Class::InvalidArgument, "answer_not_for_any", Stage::Fresh);
    for answered in &stands {
        let outcome = home
            .broaden(&me, raw(json!({ "answer": id_of(answered) })))
            .await;
        if answered["line"] == "ask" {
            asked(outcome);
        } else {
            assert_eq!(why(outcome), refused, "{answered}");
        }
    }
    // A chat reaches none of the three.
    home.stores(&me, a_key("Telegram bot", "chat", BOT, 1))
        .await;
    let (_, code) = home.pairs(&me).await;
    let chat = home.redeems(&code).await.unwrap();
    let args = json!({ "answer": id_of(&stands[0]) });
    for outcome in [
        home.answers(&chat, json!({})).await,
        home.forget(&chat, id_of(&stands[0])).await,
        home.broaden(&chat, raw(args)).await,
    ] {
        assert_eq!(why(outcome).2, Stage::Who);
    }
}

/// A key answers from a surface of its own, which only says no.
#[tokio::test]
async fn a_chat_denies_and_allows_nothing() {
    let (home, me) = home_that_asks().await;
    let chat = chat_of(&home.sanctum, person_of(&me)).await;
    let chat = testing::channel(chat, person_of(&me));
    let card = asked_card(home.checks(asks(&me, 1, "code", credential("x"))).await);
    let shown = home.card(&chat, card).await;
    assert_eq!(shown.verdicts, [Verdict::Deny]);
    assert_eq!(shown.link, Some(format!("{ORIGIN}/#{card}")));
    let outcome = home.says(&chat, card, "allow_once").await;
    assert_eq!(why(outcome).1, "verdict_not_allowed_here");
    answer(home.says(&chat, card, "deny").await);
    // What it may not answer so is refused the same once the card is
    // answered, and with a revision nobody was shown: how the card stands
    // is said to nobody who could not have answered it.
    let not_here = at(Class::Forbidden, "verdict_not_allowed_here", Stage::Handler);
    for revision in [shown.revision, shown.revision + 7] {
        let args = json!({ "card": card, "revision": revision, "verdict": "allow_once" });
        assert_eq!(why(home.settle(&chat, raw(args)).await), not_here);
    }
    // What it may answer is told what became of the card.
    let args = json!({ "card": card, "revision": shown.revision, "verdict": "deny" });
    assert_eq!(why(home.settle(&chat, raw(args)).await).1, "card_settled");
}

/// What a device is handed to sign names its card by a reference: whoever
/// the change is of reads the card by it for as long as it waits.
#[tokio::test]
async fn a_confirmation_is_read_by_the_reference_its_record_carries() {
    let home = home();
    let me = home.alice().await;
    let bob = by_device(neighbour(&home.sanctum, 1).await);
    let reads = async |caller: &Caller, reference: &str| {
        let args = raw(json!({ "reference": reference }));
        let first = home.sanctum.clone();
        let read = move |call| -> BoxFuture<'static, _> {
            Box::pin(async move { SystemHandlers::card(&*first, call).await })
        };
        let gate = home.sanctum.gate();
        gate.answer::<SystemCard>(caller, args, read, sanctum::unrepeatable)
            .await
    };
    let not_there = async |caller: &Caller, reference: &str| {
        let refused = reads(caller, reference).await.unwrap_err();
        let refused = refused.refusal().clone();
        assert_eq!(refused.reason.as_str(), "card_not_found");
        refused
    };
    let never = Reference::of("card_nobody_raised").to_string();
    let nowhere = not_there(&me, &never).await;

    let waits = async |name: &str| asked(home.put(&me, raw(a_key(name, "api_key", KEY, 1))).await);
    let card = waits("First").await;
    let named = Reference::of(&card.to_string()).to_string();
    let shown = home.card(&me, card).await;
    let read = answer(reads(&me, &named).await);
    assert_eq!(read, json!({ "card": shown }));
    assert!(shown.signing.is_some());
    // Nobody else learns that it is there, and its own id is no name of it.
    assert_eq!(not_there(&bob, &named).await, nowhere);
    let hers = format!("{card}______");
    assert_eq!(not_there(&me, &hers).await, nowhere);
    // A line has a reference by which nothing is read.
    let line = asked_card(home.checks(http(run(), person_of(&me), 1, "code")).await);
    let line = Reference::of(&line.to_string()).to_string();
    assert_eq!(not_there(&me, &line).await, nowhere);

    // One that was signed, cancelled or left too long waits no more.
    answer(home.signs(&me, &alice(), card).await);
    assert_eq!(not_there(&me, &named).await, nowhere);
    let card = waits("Second").await;
    let named = Reference::of(&card.to_string()).to_string();
    answer(home.says(&me, card, "cancel").await);
    assert_eq!(not_there(&me, &named).await, nowhere);
    let card = waits("Third").await;
    let named = Reference::of(&card.to_string()).to_string();
    answer(reads(&me, &named).await);
    home.clock.advance_ms(10 * MINUTE_MS);
    assert_eq!(not_there(&me, &named).await, nowhere);
}

/// A run that ended has no use for an answer, though nobody has taken its cards
/// away yet: whoever answers one is told that it is withdrawn, and it is, once.
/// What was answered before stays as it was.
#[tokio::test]
async fn a_card_of_a_run_that_ended_takes_no_answer() {
    let home = home();
    let me = home.alice().await;
    let line = |number| http(run(), person_of(&me), number, "code");
    let answered = home.asked_and(&me, line(1), "allow_once").await;
    let mut waiting = Vec::new();
    for number in 2..5 {
        waiting.push(asked_card(home.checks(line(number)).await));
    }
    home.open.runs.lock().unwrap().clear();
    let stands = async |card| testing::card_stands(&home.sanctum, card).await;
    for (card, verdict) in waiting.iter().zip(["allow_once", "allow_always", "deny"]) {
        let refused = home.says(&me, *card, verdict).await.unwrap_err();
        let refused = refused.refusal().clone();
        assert_eq!(refused.reason.as_str(), "card_settled", "{verdict}");
        assert_eq!(
            refused.message, "This card is no longer needed.",
            "{verdict}"
        );
        assert_eq!(stands(*card).await, ("withdrawn", 1), "{verdict}");
    }
    assert_eq!(home.stands(&me).await, Vec::<Value>::new());
    let (cards, by) = (home.sanctum.cards(), line(1).by);
    let ended = home.sanctum.store().write(Lane::Normal, move |tx| {
        cards.withdraw(tx, by, Withdrawal::AskerEnded)
    });
    ended.await.unwrap();
    for card in waiting {
        assert_eq!(stands(card).await, ("withdrawn", 1));
    }
    assert_eq!(stands(answered).await, ("settled", 1));
}

/// A confirmation that is asked anew takes the place of the one that waits,
/// which ends once: as withdrawn where what it is for stands otherwise by now,
/// and as expired where its time was up.
#[tokio::test]
async fn a_confirmation_that_is_asked_anew_ends_the_one_before_once() {
    let home = home();
    let me = home.alice().await;
    home.stores(&me, a_key("OpenAI", "api_key", KEY, 1)).await;
    let asks = async || {
        let put = a_key("OpenAI", "api_key", KEY, 2);
        asked(home.put(&me, raw(put)).await)
    };
    let stands = async |card| testing::card_stands(&home.sanctum, card).await;
    let first = asks().await;
    assert_eq!(asks().await, first);
    let elsewhere = Some(Placement::declared("x-api-key: {}"));
    testing::places(&home.sanctum, id(KEY), elsewhere).await;
    let second = asks().await;
    assert_eq!(stands(first).await, ("withdrawn", 1));
    home.clock.advance_ms(60 * 60 * 1_000);
    let third = asks().await;
    assert_eq!(stands(second).await, ("expired", 1));
    assert_eq!(stands(third).await, ("open", 0));
}

/// Nobody signs for what is refused by now: the card of that very call ends as
/// it is made again, once, and every other waits on.
#[tokio::test]
async fn a_confirmation_ends_as_its_call_is_refused() {
    let home = home();
    let me = home.alice().await;
    let put = || raw(a_key("OpenAI", "api_key", KEY, 1));
    let (card, other) = (
        asked(home.put(&me, put()).await),
        asked(
            home.put(&me, raw(a_key("Other", "api_key", OTHER, 1)))
                .await,
        ),
    );
    let third = "ent_01a09fee-045b-770b-b745-a62792bb8790";
    home.stores(&me, a_key("OpenAI", "api_key", third, 1)).await;
    let stands = async |card| testing::card_stands(&home.sanctum, card).await;
    assert_eq!(stands(card).await, ("open", 0));
    for _ in 0..2 {
        let refused = home.put(&me, put()).await.unwrap_err();
        assert_eq!(refused.refusal().reason.as_str(), "entry_taken");
        assert_eq!(stands(card).await, ("withdrawn", 1));
    }
    assert_eq!(stands(other).await, ("open", 0));
}

#[tokio::test]
async fn a_late_answer_is_told_which_answer_was_given() {
    for (verdict, words) in [
        ("allow_always", "always allowed"),
        ("allow_once", "allowed once"),
    ] {
        let (home, me) = home_that_asks().await;
        let line = asks(&me, 1, "code", ask("save_note", "Keep a note", "Milk"));
        let card = asked_card(home.checks(line).await);
        let revision = home.card(&me, card).await.revision;
        answer(home.says(&me, card, verdict).await);
        let late = home
            .settle(
                &me,
                raw(json!({"card":card,"revision":revision,"verdict":"deny"})),
            )
            .await
            .unwrap_err();
        let refusal = late.refusal();
        assert_eq!(refusal.reason.as_str(), "card_settled");
        assert!(refusal.message.contains(words), "{}", refusal.message);
    }
}
