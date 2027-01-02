// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The rules of authority, held to `contracts/authority.json` cell for
//! cell, and the file held to what SECURITY.md and sanctum.md say: each
//! table against the rule that reads it, and against the same table written
//! here by hand. None of it opens a home.

use std::collections::BTreeSet;

use prima::entry::EntryKind;
use prima::op::{CallerClass, Door, Effect, Fresh, Reduces, Replay, ScopeClass, TurnCard};
use prima::{Catalog, Class, OpDecl, OpName, Plane, StreamDecl};
use sanctum::authority::{
    self, CallerKind, Card, Circumstances, Done, LineName, Machine, Settlement, StandingKind,
    Surface, tables,
};
use sanctum::ops::system::{CardKind, Verdict};
use serde_json::Value;

fn written() -> Value {
    serde_json::from_str(authority::WRITTEN).unwrap()
}

fn rows(table: &str) -> Vec<Value> {
    written()[table].as_array().unwrap().clone()
}

fn words(value: &Value) -> Vec<&str> {
    let items = value.as_array().into_iter().flatten();
    items.filter_map(Value::as_str).collect()
}

/// The word the file has for something this crate has a type for.
fn word<T: serde::Serialize>(of: T) -> String {
    serde_json::to_value(of)
        .unwrap()
        .as_str()
        .unwrap()
        .to_owned()
}

fn word_of<T: std::fmt::Debug>(of: T) -> String {
    let mut word = String::new();
    for letter in format!("{of:?}").chars() {
        if letter.is_uppercase() && !word.is_empty() {
            word.push('_');
        }
        word.extend(letter.to_lowercase());
    }
    word
}

const CLASSES: [CallerClass; 4] = [
    CallerClass::Anonymous,
    CallerClass::Person,
    CallerClass::Channel,
    CallerClass::Any,
];
const SCOPES: [ScopeClass; 5] = [
    ScopeClass::Athanor,
    ScopeClass::Shared,
    ScopeClass::Thread,
    ScopeClass::Home,
    ScopeClass::None,
];
const VERDICTS: [Verdict; 6] = [
    Verdict::Deny,
    Verdict::AllowOnce,
    Verdict::AllowAlways,
    Verdict::Cancel,
    Verdict::Sign,
    Verdict::Dismiss,
];

/// A test that reads one table names it here. A table nobody reads is one
/// no rule is held to.
#[test]
fn every_table_of_the_file_has_a_rule_that_is_held_to_it() {
    let held: BTreeSet<&str> = [
        "$comment",
        "administered",
        "callers",
        "cards",
        "ceilings",
        "fresh",
        "kernel_only",
        "lines",
        "machines",
        "refusals",
        "scopes",
        "settlements",
        "surfaces",
        "unchosen",
        "verdicts",
    ]
    .into();
    let written = written();
    let tables: BTreeSet<&str> = written
        .as_object()
        .unwrap()
        .keys()
        .map(String::as_str)
        .collect();
    assert_eq!(tables, held);
    // And it names every surface and every verdict there is.
    let surfaces: Vec<String> = Surface::ALL.into_iter().map(word_of).collect();
    assert_eq!(words(&written["surfaces"]), surfaces);
    let verdicts: BTreeSet<String> = VERDICTS.iter().map(word).collect();
    let listed = words(&written["verdicts"]);
    assert_eq!(listed.len(), verdicts.len());
    assert_eq!(
        listed
            .into_iter()
            .map(str::to_owned)
            .collect::<BTreeSet<_>>(),
        verdicts
    );
}

/// SECURITY.md §4, step three: an operation's class admits a person who is
/// there, a standing, or both; an attempt and a step act as whoever started
/// them; and nobody is admitted by the class of nobody alone.
#[test]
fn a_caller_is_admitted_by_the_classes_its_row_names() {
    let admitted = |kind: CallerKind, class: CallerClass| match (kind, class) {
        (_, CallerClass::Anonymous) | (CallerKind::Run | CallerKind::Turn, _) => true,
        (CallerKind::Anonymous, _) => false,
        (CallerKind::Session | CallerKind::Device, class) => {
            matches!(class, CallerClass::Person | CallerClass::Any)
        }
        (CallerKind::Channel, class) => {
            matches!(class, CallerClass::Channel | CallerClass::Any)
        }
    };
    let rows = rows("callers");
    assert_eq!(rows.len(), CallerKind::ALL.len());
    for kind in CallerKind::ALL {
        let row = rows.iter().find(|row| row["kind"] == word_of(kind));
        let row = row.unwrap_or_else(|| panic!("{kind:?} has no row"));
        for class in CLASSES {
            let listed = words(&row["classes"]).contains(&word_of(class).as_str());
            assert_eq!(tables().admits(kind, class), listed, "{kind:?} {class:?}");
            assert_eq!(listed, admitted(kind, class), "{kind:?} {class:?}");
        }
        let plane = match kind {
            CallerKind::Run => Plane::Run,
            CallerKind::Turn => Plane::Turn,
            CallerKind::Anonymous
            | CallerKind::Session
            | CallerKind::Device
            | CallerKind::Channel => Plane::External,
        };
        assert_eq!(tables().plane(kind), Some(plane), "{kind:?}");
        assert_eq!(row["plane"], word_of(plane));
        // Whoever is there answers from the kernel, and a standing from
        // what it is. Nothing else answers a card.
        let (standing, surface) = match kind {
            CallerKind::Session | CallerKind::Device => (None, Some(Surface::Kernel)),
            CallerKind::Channel => (Some(StandingKind::Channel), Some(Surface::Channel)),
            CallerKind::Anonymous | CallerKind::Run | CallerKind::Turn => (None, None),
        };
        assert_eq!(tables().standing(kind), standing, "{kind:?}");
        assert_eq!(tables().surface(kind), surface, "{kind:?}");
    }
}

/// An operation of this name and little else, for a ceiling that names what
/// another crate owns.
fn declared(name: &'static str, effect: Effect, scope: ScopeClass) -> OpDecl {
    OpDecl {
        name: OpName::declared(name),
        owner: "test",
        effect,
        planes: &[Plane::External],
        turn_card: None,
        caller: CallerClass::Any,
        scope,
        kernel_only: false,
        door: Door::Sync,
        fresh: None,
        replay: Replay::Safe,
        reduces_authority: Reduces::No,
        gives_room: false,
        recorded: true,
        resource: None,
        labels: &[],
        worded: &[],
        as_written: &[],
        whether: &[],
        summary: "",
        args_schema: None,
        title: "Act",
        sentence: None,
    }
}

fn own_operations() -> Vec<&'static OpDecl> {
    let catalog = sanctum::ops::declare(Catalog::default());
    catalog.operations().collect()
}

fn own_streams() -> Vec<&'static StreamDecl> {
    let catalog = sanctum::ops::declare(Catalog::default());
    catalog.streams().collect()
}

/// SECURITY.md §2.1 and §10: a standing does what its person may and its
/// ceiling allows, and never more than either.
#[test]
fn a_standing_does_no_more_than_its_ceiling() {
    let rows = rows("ceilings");
    assert_eq!(rows.len(), StandingKind::ALL.len());
    let named = |names: &Value, name: &str| words(names).contains(&name);
    let others = [
        declared("message.send", Effect::Write, ScopeClass::Thread),
        declared("thread.stop", Effect::Write, ScopeClass::Athanor),
        declared("run.start", Effect::Execute, ScopeClass::Athanor),
        declared("file.delete", Effect::Destructive, ScopeClass::Athanor),
        declared("entry.pull", Effect::External, ScopeClass::Athanor),
        declared("door.promote", Effect::Write, ScopeClass::Home),
        declared("settings.read", Effect::Read, ScopeClass::Home),
    ];
    let operations: Vec<&OpDecl> = own_operations().into_iter().chain(&others).collect();
    for kind in StandingKind::ALL {
        let row = rows.iter().find(|row| row["standing"] == word_of(kind));
        let row = row.unwrap_or_else(|| panic!("{kind:?} has no ceiling"));
        for decl in &operations {
            let effect = word_of(decl.effect);
            let expected = named(&row["operations"], decl.name.as_str())
                && words(&row["effects"]).contains(&effect.as_str())
                && decl.scope != ScopeClass::Home;
            let may = tables().may_call(kind, decl);
            assert_eq!(may, expected, "{kind:?} {}", decl.name);
        }
        for decl in own_streams() {
            let expected = named(&row["streams"], decl.name.as_str())
                && words(&row["effects"]).contains(&"read")
                && decl.scope != ScopeClass::Home;
            let may = tables().may_read(kind, decl);
            assert_eq!(may, expected, "{kind:?} {}", decl.name);
        }
        // No standing administers the home, whatever its person is.
        assert_eq!(row["home"], false, "{kind:?}");
    }

    // What the tables come to, said outright. A chat reaches its person's
    // Aqua and answers a card, and nothing else.
    let called = |kind: StandingKind| -> BTreeSet<&str> {
        let may = operations
            .iter()
            .filter(|decl| tables().may_call(kind, decl));
        may.map(|decl| decl.name.as_str()).collect()
    };
    let read = |kind| -> BTreeSet<&str> {
        let may = own_streams().into_iter();
        let may = may.filter(|decl| tables().may_read(kind, decl));
        may.map(|decl| decl.name.as_str()).collect()
    };
    for kind in StandingKind::ALL {
        let (calls, reads): (&[&str], &[&str]) = match kind {
            StandingKind::Channel => (
                &["message.send", "system.settle", "thread.stop"],
                &["system.cards"],
            ),
            // What starts work by itself calls nothing by name.
            StandingKind::Schedule | StandingKind::Webhook | StandingKind::Feed => (&[], &[]),
        };
        assert_eq!(called(kind), calls.iter().copied().collect(), "{kind:?}");
        assert_eq!(read(kind), reads.iter().copied().collect(), "{kind:?}");
    }
    // One of these names is another crate's, and a thing it does otherwise
    // than the ceiling has it is above the ceiling.
    let stops = declared("thread.stop", Effect::Destructive, ScopeClass::Athanor);
    assert!(!tables().may_call(StandingKind::Channel, &stops));
}

/// SECURITY.md §4, step five, and §2.2: a seat is the only way into a
/// shared thread, for an administrator too, and whoever has none is told
/// what they would be of a thread that is not there.
#[test]
fn a_scope_is_reached_by_what_its_row_needs() {
    let rows = rows("scopes");
    assert_eq!(rows.len(), SCOPES.len());
    for scope in SCOPES {
        let (needs, without) = match scope {
            ScopeClass::Athanor | ScopeClass::None => (None, None),
            ScopeClass::Shared => (Some("seat"), Some(Class::NotFound)),
            ScopeClass::Thread => (Some("seat_where_shared"), Some(Class::NotFound)),
            // SECURITY.md §4, step five: what its caller may not reach is
            // not there for them, whatever it is.
            ScopeClass::Home => (Some("administrator"), Some(Class::NotFound)),
        };
        let row = rows.iter().find(|row| row["scope"] == word_of(scope));
        let row = row.unwrap_or_else(|| panic!("{scope:?} has no row"));
        assert_eq!(row["needs"].as_str(), needs, "{scope:?}");
        let written = row["without"].as_str().map(str::to_owned);
        assert_eq!(written, without.map(word), "{scope:?}");
        // Whose rows each reaches: its caller's own, a shared thread's and
        // never its members' own, either where a thread may be either, the
        // home's, or nobody's.
        let reaches = match scope {
            ScopeClass::Athanor => "own",
            ScopeClass::Shared => "shared_thread",
            ScopeClass::Thread => "own_or_shared_thread",
            ScopeClass::Home => "home",
            ScopeClass::None => "nothing",
        };
        assert_eq!(row["reaches"], reaches, "{scope:?}");
    }
    for (step, class) in [
        ("known", Class::NotFound),
        ("shaped", Class::InvalidArgument),
        ("who_nobody", Class::Unauthenticated),
        ("who", Class::Forbidden),
        ("whose", Class::Unauthenticated),
        ("may", Class::Forbidden),
        ("fresh", Class::ConfirmationRequired),
        ("verdict", Class::Forbidden),
    ] {
        assert_eq!(written()["refusals"][step], word(class), "{step}");
    }
    // Whoever calls what is signed for is told to have it signed: there is
    // no second answer for a caller who cannot sign.
    let refusals = written()["refusals"].as_object().unwrap().len();
    assert_eq!(refusals, 8);

    // SECURITY.md §2.2: the door, invitations and the home's settings are
    // its administrators', and so are erasing what someone who was removed
    // left behind and the registries of whoever chose none. Every operation
    // of them is of the home's scope, and no other of Sanctum's is.
    assert_eq!(
        words(&written()["administered"]),
        [
            "athanor.erase",
            "door",
            "invitation",
            "registry.defaults",
            "registry.offer",
            "settings"
        ]
    );
    for decl in own_operations() {
        let name = decl.name.as_str();
        let homes = ["door.", "invitation.", "settings."];
        let administered =
            name == "athanor.erase" || homes.iter().any(|family| name.starts_with(family));
        assert_eq!(decl.scope == ScopeClass::Home, administered, "{name}");
    }
}

/// sanctum.md §4.10, the table of who may settle what, written out. What
/// is not here settles nothing.
fn legal(card: Card, surface: Surface, allows_once: bool) -> &'static [Verdict] {
    use Verdict::{AllowAlways, AllowOnce, Cancel, Deny, Dismiss, Sign};
    match (card, surface) {
        (Card::Line | Card::LineSecret | Card::Ask, Surface::Kernel) => {
            &[Deny, AllowOnce, AllowAlways]
        }
        // What is asked about each time is never allowed for good, and by no
        // chat at all.
        (Card::LineOnce, Surface::Kernel) => &[Deny, AllowOnce],
        (Card::Line, Surface::Channel) if allows_once => &[Deny, AllowOnce],
        (Card::Line | Card::LineOnce | Card::LineSecret | Card::Ask, Surface::Channel) => &[Deny],
        (Card::FreshConfirmation, Surface::Kernel) => &[Cancel, Sign],
        (Card::FreshConfirmation, Surface::Channel) => &[Cancel],
        (Card::News, Surface::Kernel) => &[Dismiss],
        (Card::News, Surface::Channel) => &[],
    }
}

#[test]
fn a_card_is_answered_as_the_table_says_and_no_other_way() {
    let mut triples = 0;
    for card in Card::ALL {
        for surface in Surface::ALL {
            for allows_once in [false, true] {
                let now = Circumstances {
                    channel_allows_once: allows_once,
                    ..Circumstances::default()
                };
                let legal = legal(card, surface, allows_once);
                for verdict in VERDICTS {
                    let settles = tables().settles(card, surface, verdict, now);
                    let said = format!("{card:?} from {surface:?} with {verdict:?}, {now:?}");
                    assert_eq!(settles, legal.contains(&verdict), "{said}");
                }
                assert_eq!(tables().verdicts(card, surface, now), legal);
                triples += usize::from(allows_once) * legal.len();
            }
        }
    }
    // Every triple of the file is one of those, and each once.
    let listed: Vec<Settlement> = rows("settlements")
        .into_iter()
        .map(|row| serde_json::from_value(row).unwrap())
        .collect();
    assert_eq!(listed.len(), triples);
    let distinct: BTreeSet<String> = listed
        .iter()
        .map(|it| format!("{:?} {:?} {:?}", it.card, it.surface, it.verdict))
        .collect();
    assert_eq!(distinct.len(), listed.len());
    for settlement in listed {
        let legal = legal(settlement.card, settlement.surface, true);
        assert!(legal.contains(&settlement.verdict), "{settlement:?}");
    }
}

/// arca.md §4.6: while storage is depleted a card is denied or cancelled,
/// and signed for where the change only takes authority away. Nothing else
/// settles.
#[test]
fn a_depleted_home_takes_only_what_takes_authority_away() {
    for card in Card::ALL {
        for surface in Surface::ALL {
            for verdict in VERDICTS {
                for reduces_authority in [false, true] {
                    let now = Circumstances {
                        channel_allows_once: true,
                        asker_is_over: false,
                        depleted: true,
                        reduces_authority,
                    };
                    let taken = match verdict {
                        Verdict::Deny | Verdict::Cancel => true,
                        Verdict::Sign => reduces_authority,
                        Verdict::AllowOnce | Verdict::AllowAlways | Verdict::Dismiss => false,
                    };
                    let expected = taken && legal(card, surface, true).contains(&verdict);
                    let settles = tables().settles(card, surface, verdict, now);
                    assert_eq!(
                        settles, expected,
                        "{card:?} {surface:?} {verdict:?} {now:?}"
                    );
                }
            }
        }
    }
}

/// What is allowed once is allowed to whoever asked: where that goes on no
/// more it is allowed from nowhere, and every other answer is as it was.
#[test]
fn whoever_asked_and_is_over_is_allowed_nothing_once() {
    for card in Card::ALL {
        for surface in Surface::ALL {
            let mut now = Circumstances {
                channel_allows_once: true,
                ..Circumstances::default()
            };
            let mut expected = tables().verdicts(card, surface, now);
            expected.retain(|verdict| *verdict != Verdict::AllowOnce);
            now.asker_is_over = true;
            let may = tables().verdicts(card, surface, now);
            assert_eq!(may, expected, "{card:?} {surface:?}");
        }
    }
}

/// What the file has `system.cards` call `card`.
fn shown_as(card: Card) -> CardKind {
    let rows = rows("cards");
    let row = rows.iter().find(|row| row["card"] == word_of(card));
    let row = row.unwrap_or_else(|| panic!("{card:?} has no row"));
    serde_json::from_value(row["kind"].clone()).unwrap()
}

/// SECURITY.md §6.1: whatever a version asks that nobody chose is allowed once
/// where its person is, and nowhere for good.
#[test]
fn what_a_version_asks_that_nobody_chose_is_never_allowed_for_good() {
    let card = tables().unchosen();
    assert_eq!(word_of(card), written()["unchosen"]);
    for surface in Surface::ALL {
        let so = Circumstances {
            channel_allows_once: true,
            ..Circumstances::default()
        };
        let may = tables().verdicts(card, surface, so);
        let expected: &[Verdict] = match surface {
            Surface::Kernel => &[Verdict::Deny, Verdict::AllowOnce],
            Surface::Channel => &[Verdict::Deny],
        };
        assert_eq!(may, expected, "{surface:?}");
    }
}

/// SECURITY.md §6.1: each kind of guarded call, the card it is asked on
/// and what a standing answer to it names.
#[test]
fn a_line_is_asked_on_its_card() {
    assert_eq!(rows("lines").len(), LineName::ALL.len());
    for line in LineName::ALL {
        let (card, names): (Card, &[&str]) = match line {
            LineName::Operation => (Card::Line, &["operation", "resource", "registry", "caller"]),
            LineName::Http => (Card::Line, &["host", "schemes", "methods", "caller"]),
            LineName::Credential => (Card::Line, &["entry_or_share", "destination", "caller"]),
            LineName::Storage => (Card::Line, &["path_prefix", "action", "caller"]),
            LineName::Secret => (Card::LineSecret, &["entry", "field", "addresses", "caller"]),
            LineName::Ask => (Card::Ask, &["action", "caller"]),
            LineName::Tool => (Card::Line, &["tool", "caller"]),
            LineName::Aloud => (
                Card::Line,
                &["source", "shared_thread", "caller", "audience"],
            ),
        };
        let scoped = Some(TurnCard::Scoped);
        assert_eq!(
            tables().card_of(
                line,
                Done {
                    turn_card: scoped,
                    ..Done::default()
                }
            ),
            Some(card),
            "{line:?}"
        );
        let rows = rows("lines");
        let row = rows.iter().find(|row| row["line"] == word_of(line));
        let row = row.unwrap_or_else(|| panic!("{line:?} has no row"));
        assert_eq!(words(&row["standing_answer"]), names, "{line:?}");
        // Only an ask is ever answered for any caller, and that is signed
        // for.
        let any = (line == LineName::Ask).then_some(Fresh::QuestionAlwaysAny);
        assert_eq!(tables().any_caller(line), any, "{line:?}");
    }
    // What is allowed once at a time: a delete of storage, whoever asks, and
    // each operation that says so of itself. One that says nothing is asked
    // about no less.
    let storage = |act| {
        tables().card_of(
            LineName::Storage,
            Done {
                what: act,
                ..Done::default()
            },
        )
    };
    assert_eq!(storage("delete"), Some(Card::LineOnce));
    for act in ["read", "write", "list"] {
        assert_eq!(storage(act), Some(Card::Line), "{act}");
    }
    for (turn_card, card) in [
        (Some(TurnCard::Scoped), Card::Line),
        (Some(TurnCard::OnceOnly), Card::LineOnce),
        (Some(TurnCard::None), Card::LineOnce),
        (None, Card::LineOnce),
    ] {
        let asked = tables().card_of(
            LineName::Operation,
            Done {
                what: "entry.remove",
                turn_card,
                ..Done::default()
            },
        );
        assert_eq!(asked, Some(card), "{turn_card:?}");
    }
    // Having a version of a scroll used is, whatever its declaration says of
    // any other entry. One of which nobody says what it is may be a scroll.
    let activates = |kind, elsewhere| {
        let scoped = Some(TurnCard::Scoped);
        let asked = tables().card_of(
            LineName::Operation,
            Done {
                what: "entry.activate",
                turn_card: scoped,
                entry: kind,
                elsewhere,
            },
        );
        asked.unwrap()
    };
    assert_eq!(activates(Some(EntryKind::Scroll), false), Card::LineOnce);
    assert_eq!(activates(None, false), Card::LineOnce);
    for kind in [EntryKind::Reagent, EntryKind::Tincture] {
        assert_eq!(activates(Some(kind), false), Card::Line, "{kind:?}");
        // Nor is any that would send where it does not now.
        assert_eq!(activates(Some(kind), true), Card::LineOnce, "{kind:?}");
    }
    // Whatever else is done to a scroll is allowed as it says itself.
    for named in [
        "entry.deactivate",
        "entry.fork",
        "entry.pull",
        "source.write",
    ] {
        let scoped = Some(TurnCard::Scoped);
        let kind = Some(EntryKind::Scroll);
        let asked = tables().card_of(
            LineName::Operation,
            Done {
                what: named,
                turn_card: scoped,
                entry: kind,
                elsewhere: true,
            },
        );
        assert_eq!(asked, Some(Card::Line), "{named}");
    }
    assert_eq!(rows("cards").len(), Card::ALL.len());
    for card in Card::ALL {
        let shown = match card {
            Card::Line | Card::LineOnce | Card::LineSecret => CardKind::Line,
            Card::Ask => CardKind::Ask,
            Card::FreshConfirmation => CardKind::FreshConfirmation,
            Card::News => CardKind::News,
        };
        assert_eq!(shown_as(card), shown, "{card:?}");
        // Who raises each: a line is asked by whoever makes the guarded
        // call, an ask and a secret's line by a run alone, and what is
        // signed for and a restore's checklist by Sanctum itself.
        let raises: &[&str] = match card {
            Card::Line => &["aqua", "canvas", "compendium", "opus"],
            Card::LineOnce => &["compendium", "opus"],
            Card::LineSecret | Card::Ask => &["opus"],
            Card::FreshConfirmation | Card::News => &["sanctum"],
        };
        let rows = rows("cards");
        let row = rows.iter().find(|row| row["card"] == word_of(card));
        let row = row.unwrap_or_else(|| panic!("{card:?} has no row"));
        assert_eq!(words(&row["raised_by"]), raises, "{card:?}");
    }
}

/// Every operation the file has signed for: its name, its row, and whether
/// the kernel alone sends it.
fn signed() -> Vec<(String, Fresh, bool)> {
    let mut signed = Vec::new();
    for row in rows("fresh") {
        let under = Fresh::of(row["row"].as_str().unwrap()).unwrap();
        for it in row["operations"].as_array().unwrap() {
            let name = it["name"].as_str().unwrap().to_owned();
            signed.push((name, under, it["kernel_only"].as_bool().unwrap()));
        }
    }
    signed
}

fn signed_under(name: &str) -> Option<Fresh> {
    let mut signed = signed().into_iter();
    signed.find(|it| it.0 == name).map(|it| it.1)
}

/// Whether the file has the kernel alone send the operation of this name:
/// it is listed, signed for as the kernel's, or of a family and a verb
/// that admit someone.
fn is_kernels(name: &str) -> bool {
    let (family, action) = name.split_once('.').unwrap_or((name, ""));
    let verb = action.split('_').next().unwrap_or_default();
    let kernels = &written()["kernel_only"];
    let admitting = &kernels["admitting"];
    words(&kernels["operations"]).contains(&name)
        || signed().iter().any(|it| it.0 == name && it.2)
        || words(&admitting["families"]).contains(&family)
            && words(&admitting["verbs"]).contains(&verb)
}

/// Whether the file has the kernel alone read the stream of this name.
fn reads_alone(name: &str) -> bool {
    words(&written()["kernel_only"]["streams"]).contains(&name)
}

/// SECURITY.md §6.2, row for row: what is signed for, under which row, and
/// whether the kernel alone sends it.
#[test]
fn what_is_signed_for_is_signed_for_under_its_row() {
    let table: [(Fresh, &[(&str, bool)]); 13] = [
        (
            Fresh::ChannelPairing,
            &[("channel.create", true), ("channel.pair", true)],
        ),
        (
            Fresh::CredentialEntry,
            &[("vault.authorize", true), ("vault.put", true)],
        ),
        (Fresh::CredentialIssuance, &[("webhook.create", false)]),
        (
            Fresh::CredentialSharing,
            &[("share.audience", true), ("share.create", true)],
        ),
        (Fresh::DiskRemoval, &[("athanor.erase", false)]),
        (Fresh::PairingRevocation, &[("pairing.remove", false)]),
        (Fresh::PlatformAdminMarking, &[("door.promote", false)]),
        (
            Fresh::ProgramDefinition,
            &[
                ("program.create", false),
                ("program.update", false),
                ("toolserver.create", false),
                ("toolserver.update", false),
            ],
        ),
        (Fresh::Publication, &[("entry.publish", false)]),
        (Fresh::QuestionAlwaysAny, &[("system.broaden", true)]),
        (
            Fresh::RegistryChoice,
            &[("registry.add", false), ("registry.offer", false)],
        ),
        (Fresh::RestoreReenable, &[("system.reenable", true)]),
        (
            Fresh::SessionRevocation,
            &[("session.revoke", true), ("session.revoke_others", true)],
        ),
    ];
    assert_eq!(table.map(|(row, _)| row), Fresh::ALL);
    let signed = signed();
    let expected = table.iter().flat_map(|(row, signed)| {
        let signed = signed.iter();
        signed.map(move |(name, kernels)| ((*name).to_owned(), *row, *kernels))
    });
    assert_eq!(signed, expected.collect::<Vec<_>>());
    let written: Vec<Value> = rows("fresh");
    let listed: Vec<&str> = written
        .iter()
        .filter_map(|row| row["row"].as_str())
        .collect();
    assert_eq!(listed, Fresh::ALL.map(Fresh::word));
    for (name, _, kernels) in &signed {
        assert_eq!(is_kernels(name), *kernels, "{name}");
    }
    assert_eq!(signed_under("vault.list"), None);

    // The catalog this crate was generated from says the same of every
    // operation of its own: no row but its own, and none without.
    for decl in own_operations() {
        let name = decl.name.as_str();
        assert_eq!(decl.fresh, signed_under(name), "{name}");
        if is_kernels(name) {
            assert!(decl.kernel_only, "{name}");
        }
    }
    for decl in own_streams() {
        if reads_alone(decl.name.as_str()) {
            assert!(decl.kernel_only, "{}", decl.name);
        }
    }
    // contracts.md §3.2: what settles or reads a card, carries a secret,
    // chooses who something is shared with, pairs or lets in.
    for name in [
        "session.end",
        "session.lock",
        "session.revoke",
        "session.revoke_others",
        "session.whose",
        "system.answers",
        "system.broaden",
        "system.forget",
        "system.settle",
        "vault.intake",
        "vault.put",
        "vault.authorize",
        "share.create",
        "share.audience",
        "invitation.create",
        "pairing.refuse",
        "session.unlock",
        "channel.pair",
        "channel.update",
        "channel.create",
        "pairing.pair",
    ] {
        assert!(is_kernels(name), "{name}");
    }
    for name in [
        "channel.revoke",
        "channel.list",
        "vault.list",
        "thread.create",
        "run.start",
    ] {
        assert!(!is_kernels(name), "{name}");
    }
    assert!(reads_alone("system.cards"));
    assert!(!reads_alone("thread.events"));
}

/// sanctum.md §4.5, §4.6 and §4.10: where each thing may go from where it
/// is, and that what has ended stays ended.
#[test]
fn a_state_moves_only_as_its_machine_says() {
    let written = written();
    for (machine, name) in [
        (Machine::Standing, "standing"),
        (Machine::Share, "share"),
        (Machine::Card, "card"),
    ] {
        let table = &written["machines"][name];
        let states = words(&table["states"]);
        assert_eq!(tables().states(machine), states);
        let moves = table["moves"].as_array().unwrap();
        let events: BTreeSet<&str> = moves.iter().filter_map(|it| it["on"].as_str()).collect();
        for from in &states {
            for on in &events {
                let listed = moves
                    .iter()
                    .find(|it| it["from"] == *from && it["on"] == *on);
                let to = listed.and_then(|it| it["to"].as_str());
                assert_eq!(tables().moved(machine, from, on), to, "{name} {from} {on}");
            }
        }
        assert_eq!(tables().moved(machine, "nowhere", "settle"), None);
    }
    // Each machine is these moves and no other: from every state it has,
    // on everything that happens to it, it goes where this says or nowhere.
    let moves = |machine, table: &[(&str, &str, &str)], finals: &[&str], events: &[&str]| {
        let name = format!("{machine:?}").to_lowercase();
        let listed = written["machines"][name.as_str()]["moves"].as_array();
        assert_eq!(listed.map(Vec::len), Some(table.len()), "{name}");
        let happens: BTreeSet<&str> = table.iter().map(|(_, on, _)| *on).collect();
        assert_eq!(happens, events.iter().copied().collect(), "{name}");
        for from in tables().states(machine) {
            for on in events {
                let listed = table.iter().find(|(of, when, _)| of == from && when == on);
                let to = listed.map(|(.., to)| *to);
                assert_eq!(tables().moved(machine, from, on), to, "{name} {from} {on}");
                assert!(
                    to.is_none() || !finals.contains(&from.as_str()),
                    "{name} {from}"
                );
            }
        }
    };
    moves(
        Machine::Card,
        &[
            ("open", "settle", "settled"),
            ("open", "leave", "left"),
            ("open", "deadline", "expired"),
            ("open", "withdraw", "withdrawn"),
            ("left", "settle", "settled"),
            ("left", "withdraw", "withdrawn"),
            ("settled", "use", "spent"),
        ],
        &["spent", "expired", "withdrawn"],
        &["settle", "leave", "deadline", "withdraw", "use"],
    );
    // A card that was left waits for its person: no deadline ends it.
    assert_eq!(tables().moved(Machine::Card, "left", "deadline"), None);
    // A card is settled once, and what it allowed is done once: nothing is
    // done under a card nobody settled, one that was left least of all.
    assert_eq!(tables().moved(Machine::Card, "settled", "settle"), None);
    assert_eq!(tables().moved(Machine::Card, "open", "use"), None);
    assert_eq!(tables().moved(Machine::Card, "left", "use"), None);
    let spends = written["machines"]["card"]["moves"].as_array().unwrap();
    let spends: Vec<_> = spends.iter().filter(|it| it["to"] == "spent").collect();
    assert_eq!(spends.len(), 1);
    assert_eq!(
        (&spends[0]["from"], &spends[0]["on"]),
        (&"settled".into(), &"use".into())
    );
    moves(
        Machine::Standing,
        &[
            ("active", "suspend", "suspended"),
            // A restore suspends whatever acts, and what its person had
            // paused already is suspended by it all the same.
            ("active", "restore", "suspended"),
            ("suspended", "restore", "suspended"),
            ("suspended", "reenable", "active"),
            ("active", "revoke", "revoked"),
            ("suspended", "revoke", "revoked"),
        ],
        &["revoked"],
        &["suspend", "restore", "reenable", "revoke"],
    );
    // Revoking never adds a right.
    moves(
        Machine::Share,
        &[("live", "revoke", "revoked")],
        &["revoked"],
        &["revoke"],
    );
    // What a restore suspended comes back under a signature, and under
    // nothing less.
    for (reason, by) in [
        ("unpaired", "redeemed"),
        ("paused", "person"),
        ("person_denied", "person"),
        ("athanor_archived", "person"),
        ("restore", "restore_reenable"),
    ] {
        assert_eq!(tables().reenabled_by(reason), Some(by), "{reason}");
    }
    assert_eq!(Fresh::of("restore_reenable"), Some(Fresh::RestoreReenable));
    assert_eq!(tables().reenabled_by("anything"), None);
    let reasons = written["machines"]["standing"]["suspended_by"].as_array();
    assert_eq!(reasons.map(Vec::len), Some(5));
}

/// Each of Sanctum's operations by what decides who may call it, as its
/// catalog file declares it: its caller's class, its scope, its effect, its
/// planes, and whether it is the kernel's alone, signed for, and one that
/// only takes authority away. A change of any is a change of authority, and
/// is made here as well.
#[test]
fn every_operation_of_sanctums_declares_who_may_call_it() {
    let roster: [(&str, &str); 55] = [
        (
            "athanor.erase",
            "person home destructive external fresh reduces",
        ),
        ("athanor.get", "person athanor read external"),
        (
            "channel.create",
            "person athanor write external kernel fresh",
        ),
        ("channel.list", "person athanor read external"),
        ("channel.pair", "person athanor write external kernel fresh"),
        (
            "channel.revoke",
            "person athanor destructive external reduces",
        ),
        (
            "channel.update",
            "person athanor write external kernel by_arguments",
        ),
        ("decision.list", "person athanor read external"),
        ("door.allow", "person home write external kernel"),
        ("door.demote", "person home write external reduces"),
        ("door.deny", "person home write external reduces"),
        ("door.expect", "person home write external kernel"),
        ("door.list", "person home read external"),
        ("door.promote", "person home write external fresh"),
        ("invitation.create", "person home write external kernel"),
        ("invitation.revoke", "person home write external reduces"),
        ("pairing.expect", "person athanor write external kernel"),
        (
            "pairing.refuse",
            "person athanor write external kernel reduces",
        ),
        (
            "pairing.remove",
            "person athanor write external fresh reduces",
        ),
        ("pairing.waiting", "person athanor read external"),
        (
            "session.end",
            "person athanor write external kernel reduces",
        ),
        ("session.list", "person athanor read external"),
        (
            "session.lock",
            "person athanor write external kernel reduces",
        ),
        (
            "session.revoke",
            "person athanor write external kernel fresh reduces",
        ),
        (
            "session.revoke_others",
            "person athanor write external kernel fresh reduces",
        ),
        ("session.unlock", "person athanor write external kernel"),
        ("session.whose", "person athanor read external kernel"),
        ("settings.get", "person home read external"),
        ("settings.update", "person home write external"),
        ("settings.ways", "person home read external"),
        (
            "share.audience",
            "person athanor write external kernel fresh",
        ),
        ("share.create", "person athanor write external kernel fresh"),
        ("share.list", "person athanor read external"),
        ("share.revoke", "person athanor write external reduces"),
        ("shared_thread.add", "person shared write external"),
        ("shared_thread.create", "person athanor write external"),
        ("shared_thread.everyone", "person athanor read external"),
        ("shared_thread.list", "person athanor read external"),
        ("shared_thread.pair", "person athanor write external"),
        ("shared_thread.people", "person shared read external"),
        (
            "shared_thread.remove",
            "person shared write external reduces",
        ),
        ("shared_thread.update", "person shared write external"),
        ("system.answers", "person athanor read external kernel"),
        (
            "system.broaden",
            "person athanor write external kernel fresh",
        ),
        ("system.card", "person athanor read external kernel"),
        (
            "system.forget",
            "person athanor write external kernel reduces",
        ),
        (
            "system.reenable",
            "person athanor write external kernel fresh",
        ),
        ("system.settle", "any athanor write external kernel by_card"),
        (
            "vault.authorize",
            "person athanor write external kernel fresh",
        ),
        ("vault.intake", "person athanor read external kernel"),
        ("vault.list", "person athanor read external"),
        ("vault.providers", "person athanor read external"),
        ("vault.put", "person athanor write external kernel fresh"),
        (
            "vault.revoke",
            "person athanor destructive external reduces",
        ),
        ("vault.update", "person athanor write external by_arguments"),
    ];
    let declared = own_operations();
    let declared: Vec<(&str, String)> = declared
        .iter()
        .map(|decl| {
            let mut said = vec![
                word_of(decl.caller),
                word_of(decl.scope),
                word_of(decl.effect),
            ];
            said.extend(decl.planes.iter().map(|plane| word_of(*plane)));
            said.extend(decl.kernel_only.then(|| "kernel".to_owned()));
            said.extend(decl.fresh.map(|_| "fresh".to_owned()));
            said.extend(match decl.reduces_authority {
                Reduces::No => None,
                Reduces::Yes => Some("reduces".to_owned()),
                Reduces::ByCard => Some("by_card".to_owned()),
                Reduces::ByArguments => Some("by_arguments".to_owned()),
            });
            (decl.name.as_str(), said.join(" "))
        })
        .collect();
    let roster: Vec<(&str, String)> = roster.map(|(name, said)| (name, said.to_owned())).into();
    assert_eq!(declared, roster);
    let streams: Vec<_> = own_streams()
        .iter()
        .map(|decl| {
            (
                decl.name.as_str(),
                decl.caller,
                decl.scope,
                decl.kernel_only,
            )
        })
        .collect();
    let sessions = (
        "session.changes",
        CallerClass::Person,
        ScopeClass::Athanor,
        true,
    );
    let cards = ("system.cards", CallerClass::Any, ScopeClass::Athanor, true);
    assert_eq!(streams, [sessions, cards]);
}

/// A card at its longest is carried in one frame of `/sync`, whatever its
/// texts hold: JSON writes a control character in six bytes, and a card
/// whose every character is one, at every bound its schema has, is under
/// the 262,144 bytes a frame holds, with room for what is around it there.
#[test]
fn a_card_of_nothing_but_control_characters_fits_a_frame() {
    use sanctum::ops::system::{
        AnsweredOn, AnsweredOnKind, Card as Item, CardLine, CardState, Fact, NewsDevice,
    };
    let text = |chars: usize| "\u{0}".repeat(chars);
    let document = |bytes: usize| {
        let filled = "a".repeat(bytes - r#"{"a":""}"#.len());
        prima::json::Document::parse(&format!(r#"{{"a":"{filled}"}}"#)).unwrap()
    };
    let fact = || Fact {
        aside: Some(true),
        label: text(80),
        untrusted: true,
        value: text(512),
    };
    let widest = Item {
        answered_on: Some(AnsweredOn {
            kind: AnsweredOnKind::Browser,
            name: text(280),
        }),
        asked_at: Some(9_007_199_254_740_991),
        card: prima::CardId::mint(u64::MAX >> 16, [0xff; 10]),
        deadline: Some(9_007_199_254_740_991),
        device: Some(NewsDevice {
            key: text(71),
            name: text(64),
        }),
        facts: (0..32).map(|_| fact()).collect(),
        kind: CardKind::FreshConfirmation,
        line: Some(CardLine::Credential),
        link: Some(text(512)),
        payload: Some(text(6_144)),
        revision: 9_007_199_254_740_991,
        sentence: Some(text(400)),
        signing: Some("a".repeat(16_384)),
        state: CardState::Withdrawn,
        title: text(300),
        undone: Some(text(200)),
        verdict: Some(Verdict::AllowAlways),
        verdicts: vec![Verdict::AllowAlways; 6],
        writes: Some(document(65_536)),
    };
    prima::op::Bounded::check(&widest).unwrap();
    let written = serde_json::to_string(&widest).unwrap();
    assert!(written.contains("\\u0000") && !written.contains('\u{0}'));
    // An item's frame says its kind, its stream and its place around it.
    let around = r#"{"t":"ev","id":9007199254740991,"seq":9007199254740991,"data":}"#.len();
    assert!(written.len() + around < 262_144, "{}", written.len());
    // And it is the bounds that hold it there: one character more of
    // anything is refused before it is written.
    let longer = Item {
        payload: Some(text(6_145)),
        ..widest.clone()
    };
    assert!(prima::op::Bounded::check(&longer).is_err());
    let more = Item {
        facts: (0..33).map(|_| fact()).collect(),
        ..widest
    };
    assert!(prima::op::Bounded::check(&more).is_err());
}

/// Whether a card's document is what this home would say a file is written with.
fn read_as_written(writes: &prima::json::Document) -> bool {
    let writes = serde_json::to_string(writes).unwrap();
    serde_json::from_str::<sanctum::writes::Writes>(&writes).is_ok()
}

/// `contracts/vectors/system_cards.json`: each card a surface shows is one
/// of the catalog's own type, within its bounds, and is written back as it
/// was; what is no card is read as none.
#[test]
fn the_cards_a_surface_shows_are_the_catalogs() {
    use sanctum::ops::system::Card as Item;
    let vector = include_str!("../../../../contracts/vectors/system_cards.json");
    let vector: Value = serde_json::from_str(vector).unwrap();
    let sections: BTreeSet<&str> = vector
        .as_object()
        .unwrap()
        .keys()
        .map(String::as_str)
        .collect();
    let told = ["bounds", "comment", "limits", "refused", "shown", "unshown"];
    assert_eq!(sections, told.into());
    let mut kinds = BTreeSet::new();
    for case in vector["shown"].as_array().unwrap() {
        let why = &case["why"];
        let card: Item = serde_json::from_value(case["card"].clone())
            .unwrap_or_else(|unread| panic!("{why}: {unread}"));
        prima::op::Bounded::check(&card).unwrap_or_else(|out| panic!("{why}: {out:?}"));
        assert_eq!(serde_json::to_value(&card).unwrap(), case["card"], "{why}");
        let writes = card.writes.as_ref().map(read_as_written);
        assert!(writes.is_none_or(|it| it), "{why}");
        // No surface is offered more than the tables let any surface give.
        let answered: Vec<Card> = Card::ALL
            .into_iter()
            .filter(|of| shown_as(*of) == card.kind)
            .collect();
        for verdict in &card.verdicts {
            let anywhere = answered.iter().any(|of| {
                let now = Circumstances {
                    channel_allows_once: true,
                    ..Circumstances::default()
                };
                let mut surfaces = Surface::ALL.into_iter();
                surfaces.any(|surface| tables().settles(*of, surface, *verdict, now))
            });
            assert!(anywhere, "{why}: {verdict:?}");
        }
        kinds.insert(word(card.kind));
    }
    assert_eq!(kinds.len(), 4, "a card of every kind is shown");
    for case in vector["refused"].as_array().unwrap() {
        let read = serde_json::from_value::<Item>(case["card"].clone());
        let within = read
            .map_err(drop)
            .and_then(|card| prima::op::Bounded::check(&card).map_err(drop));
        assert!(within.is_err(), "{}", case["why"]);
    }
    // These the schema lets by, which is why a surface looks for itself.
    for case in vector["unshown"].as_array().unwrap() {
        let why = &case["why"];
        let card: Item = serde_json::from_value(case["card"].clone())
            .unwrap_or_else(|unread| panic!("{why}: {unread}"));
        prima::op::Bounded::check(&card).unwrap_or_else(|out| panic!("{why}: {out:?}"));
        assert!(!card.writes.as_ref().is_some_and(read_as_written), "{why}");
    }
}

/// The same file: no more of a file than its `limits` is on a card, by the home that
/// makes one, by the contract, and by whoever receives it, each of which reads `bounds`.
#[test]
fn a_file_s_card_has_the_limits_that_its_receivers_hold_it_to() {
    use sanctum::ops::system::Card as Item;
    use sanctum::writes::{MAX_BESIDE, MAX_BYTES, MAX_PARTS};
    use serde_json::json;
    let vector = include_str!("../../../../contracts/vectors/system_cards.json");
    let vector: Value = serde_json::from_str(vector).unwrap();
    let limits = json!({ "bytes": MAX_BYTES, "parts": MAX_PARTS, "beside": MAX_BESIDE });
    assert_eq!(vector["limits"], limits);
    for case in vector["bounds"].as_array().unwrap() {
        let times = |it: &Value| usize::try_from(it.as_u64().unwrap()).unwrap();
        let text = case["each"][0].as_str().unwrap();
        let part = json!({ "is": "new", "text": text.repeat(times(&case["each"][1])) });
        let (parts, beside) = (times(&case["parts"]), case.get("beside").map(times));
        let mut writes = json!({ "parts": vec![part; parts] });
        if let Some(chars) = beside {
            writes["beside"] = "a".repeat(chars).into();
        }
        let is_said = parts <= MAX_PARTS && beside.is_none_or(|it| (1..=MAX_BESIDE).contains(&it));
        let mut card = vector["shown"][0]["card"].clone();
        card["writes"] = writes;
        let card: Item = serde_json::from_str(&card.to_string()).unwrap();
        let fits = is_said && prima::op::Bounded::check(&card).is_ok();
        assert_eq!(Value::from(fits), case["fits"], "{}", case["why"]);
    }
}
