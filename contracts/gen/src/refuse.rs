// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a schema cannot say: the declarations that contradict themselves,
//! and the names that lead nowhere.
//!
//! Each rule is a line of a table: why it refuses, and what it is true of.
//! A test plants a violation of every one, and fails for a rule nobody
//! planted one of.

use std::collections::BTreeSet;

use serde_json::Value;

use crate::authority::{Authority, Settlement};
use crate::model::{Case, ComesTo, Family, Field, Object, Operation, Stream, Type, halves, pascal};
use crate::{shape, written};

/// Each owner's families: every one is one crate's, and no crate holds a
/// family that is not here.
const OWNERS: [(&str, &[&str]); 6] = [
    (
        "sanctum",
        &[
            "session",
            "athanor",
            "shared_thread",
            "channel",
            "vault",
            "share",
            "pairing",
            "system",
            "decision",
            "door",
            "invitation",
            "settings",
        ],
    ),
    ("compendium", &["entry", "build", "source", "registry"]),
    (
        "opus",
        &[
            "run",
            "schedule",
            "webhook",
            "feed",
            "program",
            "toolserver",
            "file",
            "usage",
            "runs",
            "schedules",
            "schedule_runs",
        ],
    ),
    ("canvas", &["canvas"]),
    (
        "aqua",
        &["thread", "message", "crew", "note", "tile", "tiles"],
    ),
    ("aqua-memory", &["memory"]),
];

// The schema lists every type of Prima a contract may name, each by one path.

/// Those that name a thread: either kind, the caller's own, and one they sit
/// in.
const THREAD_TYPES: [&str; 3] = [
    "prima::ThreadRef",
    "prima::ThreadId",
    "prima::SharedThreadId",
];

/// Those that may name a shared thread: the one that names nothing else, and
/// the one that names a thread of either kind.
const SEATED_TYPES: [&str; 2] = ["prima::SharedThreadId", "prima::ThreadRef"];

/// Those whose argument `audience` says whom something is shared with. A
/// shared thread it holds is those seated in it at each use, and nowhere the
/// call acts: it is its owner's to judge, under the caller's own scope. No
/// other argument of theirs is passed over. Adding a name is a decision the
/// pull request states.
const SHARED_WITH: [&str; 2] = ["share.audience", "share.create"];
const AUDIENCE: &str = "audience";

/// The one that names an athanor. Which one a call reaches is its caller's
/// own, and nothing a call says chooses it.
const ATHANOR_TYPE: &str = "prima::AthanorId";
/// What each of its ids begins with.
const ATHANOR_PREFIX: &str = "ath_";

/// Those whose answer holds a secret that is kept as a hash alone: nobody
/// can say it again.
const SAID_ONCE: [&str; 3] = ["channel.create", "channel.pair", "invitation.create"];

/// Those that give something to whoever asks a registry for it, for good.
const MADE_PUBLIC: [&str; 1] = ["entry.publish"];

/// The card of a line that is allowed once at a time and never for good.
const ASKED_EACH_TIME: &str = "line_once";

/// The one that names a card.
const CARD_TYPE: &str = "prima::CardId";

/// The operations whose arguments say whether a call only takes authority
/// away: pausing a chat or having it go on, narrowing a credential or
/// renaming it, refusing a device or letting it in.
const BY_ARGUMENTS: [&str; 2] = ["channel.update", "vault.update"];

/// What a person types into a program's terminal, as their password at its
/// maker's: it may be a secret, and that they typed is written down nowhere. It
/// is this one, and no kind of operation (SECURITY.md §1.3).
const TYPED: &str = "program.input";

/// Names of types that the generated Rust or TypeScript has of its own.
const TAKEN_TYPES: [&str; 14] = [
    "Array",
    "Box",
    "Err",
    "None",
    "Ok",
    "Operations",
    "Option",
    "Record",
    "Result",
    "Self",
    "Some",
    "Streams",
    "String",
    "Vec",
];

/// Why a declaration is refused, and what it is refused for.
type Rule<T> = (&'static str, fn(&Family, &T) -> bool);

/// Why what may be a shared thread is refused under a scope that seats
/// nobody.
const UNSEATED: &str =
    "an argument may name a shared thread, or holds what may: it needs scope: shared or thread";
/// Why two threads are refused, wherever the second is held.
const TWO_THREADS: &str = "a call reaches one thread, and its arguments name more than one";

const OF_OPERATIONS: [Rule<Operation>; 46] = [
    // Its person would find out once it is done: they are asked each time,
    // and nothing they said before is taken for a yes.
    (
        "what a turn destroys its person allows each time: it needs turn_card: once_only",
        |_, op| is_on_turns(op) && op.effect == "destructive" && !is_once_only(op),
    ),
    (
        "what a turn publishes nobody takes back: it needs turn_card: once_only",
        |_, op| is_on_turns(op) && MADE_PUBLIC.contains(&&*op.name) && !is_once_only(op),
    ),
    (
        "a turn whose person is asked is told so: it needs the answer asked, with the card",
        |family, op| is_asked_about(op) && !answers_asked(family, op),
    ),
    (
        "it answers asked, and turn_card: none asks nobody",
        |family, op| is_on_turns(op) && !is_asked_about(op) && answers_asked(family, op),
    ),
    ("kernel_only needs the external plane", |_, op| {
        op.kernel_only && !is_external(&op.planes)
    }),
    (
        "door: http needs the external plane: nothing else comes by a door",
        |_, op| op.is_http_alone() && !is_external(&op.planes),
    ),
    (
        "an operation that takes a sealed secret needs caller: person",
        |family, op| op.caller != "person" && takes_secret(family, op),
    ),
    (
        "an operation that takes a sealed secret needs kernel_only: true",
        |family, op| !op.kernel_only && takes_secret(family, op),
    ),
    (
        "its answer holds a secret that is said once: it needs replay: never",
        |_, op| SAID_ONCE.contains(&&*op.name) && op.replay != "never",
    ),
    (
        "recorded: false is for a read, and for program.input alone of what does something",
        |_, op| !op.recorded && !is_read(op) && op.name != TYPED,
    ),
    // No row holds a key of it.
    (
        "program.input would be typed twice if it were asked again: it needs replay: never",
        |_, op| op.name == TYPED && op.replay != "never",
    ),
    // A person is told of each call what came of it, and only its owner knows
    // which answer says that nothing did.
    (
        "what is recorded says what came of it: comes_to needs each of its answers and no other",
        |_, op| {
            let said: BTreeSet<_> = op.comes_to.iter().map(|(name, _)| name).collect();
            op.recorded && said != op.answers.iter().map(|(name, _)| name).collect()
        },
    ),
    (
        "the answer asked comes to asked, and no other does: its person is asked, and nothing done",
        |_, op| {
            let is_asked = |comes_to: &ComesTo| *comes_to == ComesTo::Word("asked".to_owned());
            let mut said = op.comes_to.iter();
            said.any(|(answer, comes_to)| (answer == "asked") != is_asked(comes_to))
        },
    ),
    (
        "comes_to is of what is recorded: nothing is kept of any other answer",
        |_, op| !op.recorded && !op.comes_to.is_empty(),
    ),
    (
        "done_unless names a boolean that its answer always has",
        |family, op| !fails_by_a_boolean(family, op),
    ),
    ("a read reduces no authority", |_, op| {
        op.reduces_authority != "false" && is_read(op)
    }),
    (
        "reduces_authority: by_card is system.settle's alone",
        |_, op| op.reduces_authority == "by_card" && op.name != "system.settle",
    ),
    (
        "reduces_authority: by_arguments is for an operation that is listed as one whose \
         arguments say which way it goes",
        |_, op| op.reduces_authority == "by_arguments" && !BY_ARGUMENTS.contains(&&*op.name),
    ),
    // Whether an answer takes authority away is its card's and its verdict's
    // to say, and never the same for every one.
    (
        "system.settle is judged by its card: it needs reduces_authority: by_card",
        |_, op| op.name == "system.settle" && op.reduces_authority != "by_card",
    ),
    ("a read needs no confirmation", |_, op| {
        op.fresh.is_some() && is_read(op)
    }),
    (
        "fresh needs the external plane: nobody else can sign",
        |_, op| op.fresh.is_some() && !is_external(&op.planes),
    ),
    // A turn cannot sign, so the Gate does not ask it to. Its call of what is
    // signed for passes that stage only because its person is asked instead,
    // on a card of its own, each time.
    (
        "what is signed for and open to a turn has its person asked each time: it needs \
         turn_card: once_only",
        |_, op| op.fresh.is_some() && is_on_turns(op) && !is_once_only(op),
    ),
    // A run cannot sign either, and has nobody who is asked in its place.
    (
        "what is signed for is not open to a run: nobody would be asked",
        |_, op| op.fresh.is_some() && op.planes.iter().any(|plane| plane == "run"),
    ),
    // A key is its caller's own, and what it stands for is a row of theirs
    // (`Keyed`): the owner answers a repeat from it. A read leaves no such
    // row, and nobody has none to leave it in.
    (
        "a read is asked again as it is: replay: keyed is for what does something",
        |_, op| op.is_keyed() && is_read(op),
    ),
    (
        "replay: keyed needs a caller who is somebody: a key is its caller's own",
        |_, op| op.is_keyed() && op.caller == "anonymous",
    ),
    // Every scope but none is somebody's: their own athanor, a thread they sit
    // in, or the home they administer.
    (
        "caller: anonymous needs scope: none: nobody has no athanor, thread or home",
        |_, op| op.caller == "anonymous" && op.scope != "none",
    ),
    (
        "a thread's scope needs an argument that names the thread, and a shared one's a required one",
        |family, op| is_unplaced(family, &op.scope, &op.args),
    ),
    (TWO_THREADS, |family, op| {
        names_two_threads(family, &op.args, audience_of(op))
    }),
    // Whoever acts on a shared thread sits in it. Under any other scope
    // nobody would have looked: not at one that may be left out, not at one
    // of either kind, and not at one inside what an argument holds.
    (UNSEATED, |family, op| {
        !seats(&op.scope) && sits(family, &op.args, audience_of(op))
    }),
    (
        "it says whom something is shared with: it needs the argument audience, and requires it",
        |_, op| {
            let audience = op.args.field(AUDIENCE);
            SHARED_WITH.contains(&&*op.name) && !audience.is_some_and(|field| field.required)
        },
    ),
    (
        "an argument names an athanor: a call reaches its caller's own and no other",
        |family, op| names_athanor(family, &op.args),
    ),
    ("resource names no argument", |_, op| {
        let resource = op.resource.as_ref();
        resource.is_some_and(|(arg, _)| op.args.field(arg).is_none())
    }),
    // A card and a record both say what was acted on in one line of text.
    (
        "resource names an argument that is no text",
        |family, op| {
            let named = op.resource.as_ref().and_then(|(arg, _)| op.args.field(arg));
            named.is_some_and(|field| {
                let kind = family.resolved(&field.kind);
                !matches!(kind, Type::Text { .. } | Type::Enum(_))
            })
        },
    ),
    (
        "a destructive operation needs a resource whose argument is required",
        |_, op| op.effect == "destructive" && !names_resource(op),
    ),
    ("words label an argument there is none of", |family, op| {
        let mut labels = op.words.labels.keys();
        labels.any(|name| !is_member(family, &op.args, name))
    }),
    (
        "words label a member of an argument that has no label",
        |_, op| {
            let labels = &op.words.labels;
            let mut whole = labels.keys().filter_map(|name| name.split_once('.'));
            whole.any(|(argument, _)| !labels.contains_key(argument))
        },
    ),
    // A card says an argument itself or whether it came, and never both. What
    // is said whether it came may be left out, is shown to nobody, and is said
    // under a name that is no argument's.
    (
        "words say whether an argument came that is none, that may not be left out or that has \
         a label, or say it under an argument's name",
        |_, op| {
            op.words.whether.iter().any(|(name, (of, _))| {
                let is_optional = op.args.field(of).is_some_and(|field| !field.required);
                let is_taken = op.args.field(name).is_some();
                !is_optional || is_taken || op.words.labels.contains_key(of)
            })
        },
    ),
    (
        "message_content needs required plain text, an optional list, and ordered scalar ranges",
        |family, op| {
            op.args.message_content.as_ref().is_some_and(|rule| {
                let words = op.args.field(&rule.words).is_some_and(|field| {
                    field.required
                        && matches!(
                            family.resolved(&field.kind),
                            Type::Text {
                                rust: None,
                                min: 0,
                                ..
                            }
                        )
                });
                let files = op.args.field(&rule.attachments).is_some_and(|field| {
                    !field.required && matches!(family.resolved(&field.kind), Type::List { .. })
                });
                let scalars = rule.blank_ranges.iter().all(|&[first, last]| {
                    first <= last && (last < 0xd800 || first > 0xdfff) && last <= 0x10ffff
                });
                let ordered = rule
                    .blank_ranges
                    .windows(2)
                    .all(|pair| pair[0][1] < pair[1][0]);
                !words
                    || !files
                    || !scalars
                    || !ordered
                    || rule.blank_ranges.is_empty()
                    || !rule.has_words("a")
            })
        },
    ),
    (
        "a sealed secret is labelled or the resource: either is shown to a person",
        |family, op| {
            // All the arguments may be one sealed secret, and then whatever
            // is shown is a piece of it.
            let labels = op.words.labels.keys().map(String::as_str);
            let mut shown = labels.chain(op.resource.iter().map(|(arg, _)| arg.as_str()));
            shown.any(|name| {
                let field = op.args.field(name);
                op.args.sealed || field.is_some_and(|field| holds_secret(family, &field.kind))
            })
        },
    ),
    // Nothing is kept that says which call one was: no key is held to what was
    // asked under it, and no signature to what was signed for.
    (
        "x-unsealed is of what its person alone sends: it needs caller: person, and the external \
         plane alone",
        |family, op| {
            takes_unsealed(family, op) && (op.caller != "person" || op.planes != ["external"])
        },
    ),
    (
        "nothing tells one call with an x-unsealed argument from another: it is neither keyed nor \
         signed for",
        |family, op| takes_unsealed(family, op) && (op.is_keyed() || op.fresh.is_some()),
    ),
    (
        "what may be a secret is labelled or the resource: either is shown to a person",
        |family, op| {
            let labels = op.words.labels.keys().map(String::as_str);
            let mut shown = labels.chain(op.resource.iter().map(|(arg, _)| arg.as_str()));
            shown.any(|name| {
                let field = op.args.field(name);
                field.is_some_and(|field| holds_unsealed(family, &field.kind))
            })
        },
    ),
    (
        "x-unsealed is of an argument: an answer has none",
        |family, op| {
            let mut answers = op.answers.iter();
            answers.any(|(_, kind)| holds_unsealed(family, kind))
        },
    ),
    (
        "its arguments are a type of Prima's: they are its own",
        |_, op| op.args.rust.is_some(),
    ),
    (
        "an answer holds a sealed secret: nobody reads one back",
        |family, op| {
            let mut answers = op.answers.iter();
            answers.any(|(_, kind)| holds_secret(family, kind))
        },
    ),
    (
        "a case is accepted, and its schema refuses it",
        |family, op| has_refused_case(family, &op.args, &op.cases),
    ),
];

const OF_STREAMS: [Rule<Stream>; 11] = [
    ("kernel_only needs the external plane", |_, stream| {
        stream.kernel_only && !is_external(&stream.planes)
    }),
    (
        "its subject is a type of Prima's: it is its own",
        |_, stream| stream.subject.rust.is_some(),
    ),
    (
        "caller: anonymous needs scope: none: nobody has no athanor, thread or home",
        |_, stream| stream.caller == "anonymous" && stream.scope != "none",
    ),
    (
        "a thread's scope needs an argument that names the thread, and a shared one's a required one",
        |family, stream| is_unplaced(family, &stream.scope, &stream.subject),
    ),
    (TWO_THREADS, |family, stream| {
        names_two_threads(family, &stream.subject, None)
    }),
    // Whoever reads a shared thread sits in it, as whoever acts on one does.
    (UNSEATED, |family, stream| {
        !seats(&stream.scope) && sits(family, &stream.subject, None)
    }),
    (
        "an argument names an athanor: a call reaches its caller's own and no other",
        |family, stream| names_athanor(family, &stream.subject),
    ),
    ("a stream holds a sealed secret", |family, stream| {
        holds_secret(family, &stream.sent()) || stream_takes_secret(family, stream)
    }),
    (
        "x-unsealed is of an operation's argument: a stream has none",
        |family, stream| {
            let subject = Type::Object(stream.subject.clone());
            holds_unsealed(family, &stream.sent()) || holds_unsealed(family, &subject)
        },
    ),
    ("only a journal keeps items to replay", |_, stream| {
        stream.kind != "journal" && stream.replay_items > 0
    }),
    (
        "a case is accepted, and its schema refuses it",
        |family, stream| has_refused_case(family, &stream.subject, &stream.cases),
    ),
];

/// Why a declaration is refused by what `contracts/authority.json` says of
/// its name.
type Held<T> = (&'static str, fn(&Authority, &T) -> bool);

/// Why a caller class that a chat is of goes with a chat's ceiling, both ways.
const NO_STANDINGS: &str =
    "caller: channel or any is for what a ceiling names, and what a ceiling names needs either";

/// What the kernel alone sends, and what is signed for: SECURITY.md §6.2 and
/// contracts.md §3.2, as the tables have them. Without its row a change
/// would go through on a session alone, and under a row the tables do not
/// sign it for its card would say what it is not.
const OF_NAMED_OPERATIONS: [Held<Operation>; 7] = [
    (NO_STANDINGS, |authority, op| {
        admits_standings(&op.caller) != authority.is_standings(&op.name)
    }),
    (
        "the kernel alone sends this: it needs kernel_only: true",
        |authority, op| authority.is_kernels(op) && !op.kernel_only,
    ),
    (
        "kernel_only: true, and contracts/authority.json has others send this too",
        |authority, op| op.kernel_only && !authority.is_kernels(op),
    ),
    (
        "this is signed for: fresh needs its row of the confirmation table",
        |authority, op| {
            let row = authority.row_of(&op.name);
            row.is_some_and(|row| op.fresh.as_deref() != Some(row))
        },
    ),
    (
        "fresh names a row, and contracts/authority.json signs this for under none",
        |authority, op| op.fresh.is_some() && authority.row_of(&op.name).is_none(),
    ),
    (
        "it is the home's own to administer: it needs scope: home",
        |authority, op| authority.administers(&op.name) && op.scope != "home",
    ),
    (
        "it is asked each time of a kind of entry, and may be allowed for good of the others: \
         it needs turn_card: scoped",
        |authority, op| {
            authority.is_each_time_of_some(&op.name) && op.turn_card.as_deref() != Some("scoped")
        },
    ),
];

const OF_NAMED_STREAMS: [Held<Stream>; 4] = [
    (NO_STANDINGS, |authority, stream| {
        admits_standings(&stream.caller) != authority.is_standings(&stream.name)
    }),
    (
        "the kernel alone reads this: it needs kernel_only: true",
        |authority, stream| authority.reads_alone(&stream.name) && !stream.kernel_only,
    ),
    (
        "kernel_only: true, and contracts/authority.json has others read this too",
        |authority, stream| stream.kernel_only && !authority.reads_alone(&stream.name),
    ),
    (
        "it is the home's own to administer: it needs scope: home",
        |authority, stream| authority.administers(&stream.name) && stream.scope != "home",
    ),
];

fn is_external(planes: &[String]) -> bool {
    planes.iter().any(|plane| plane == "external")
}

fn is_read(op: &Operation) -> bool {
    op.effect == "read"
}

/// Whether a caller class is one that a chat is of.
fn admits_standings(caller: &str) -> bool {
    matches!(caller, "channel" | "any")
}

fn is_on_turns(op: &Operation) -> bool {
    op.planes.iter().any(|plane| plane == "turn")
}

fn is_once_only(op: &Operation) -> bool {
    op.turn_card.as_deref() == Some("once_only")
}

/// Whether a turn's person is asked before it does this.
fn is_asked_about(op: &Operation) -> bool {
    matches!(op.turn_card.as_deref(), Some("scoped" | "once_only"))
}

/// Whether it can be answered `asked`, which names the card.
fn answers_asked(family: &Family, op: &Operation) -> bool {
    let mut answers = op.answers.iter();
    answers.any(|(name, kind)| {
        let Type::Object(object) = family.resolved(kind) else {
            return false;
        };
        let card = object.field("card").filter(|card| card.required);
        let card = card.map(|card| family.resolved(&card.kind));
        name == "asked"
            && matches!(card, Some(Type::Text { rust: Some(rust), .. }) if rust == CARD_TYPE)
    })
}

/// Whether every answer that says itself that it failed does by a boolean it
/// always has.
fn fails_by_a_boolean(family: &Family, op: &Operation) -> bool {
    op.comes_to.iter().all(|(answer, comes_to)| {
        let ComesTo::DoneUnless(failed) = comes_to else {
            return true;
        };
        let kind = op.answers.iter().find(|(name, _)| name == answer);
        let Some(Type::Object(object)) = kind.map(|(_, kind)| kind) else {
            return false;
        };
        let failed = object.field(failed).filter(|failed| failed.required);
        failed.is_some_and(|failed| matches!(family.resolved(&failed.kind), Type::Boolean))
    })
}

/// Whether every call says what it acts on.
fn names_resource(op: &Operation) -> bool {
    let named = op.resource.as_ref().and_then(|(arg, _)| op.args.field(arg));
    named.is_some_and(|field| field.required)
}

fn takes_secret(family: &Family, op: &Operation) -> bool {
    holds_secret(family, &Type::Object(op.args.clone()))
}

/// Whether a call of `op` may bring a secret that nobody sealed.
pub fn takes_unsealed(family: &Family, op: &Operation) -> bool {
    holds_unsealed(family, &Type::Object(op.args.clone()))
}

fn stream_takes_secret(family: &Family, stream: &Stream) -> bool {
    holds_secret(family, &Type::Object(stream.subject.clone()))
}

fn has_refused_case(family: &Family, args: &Object, cases: &[Case]) -> bool {
    let mut accepted = cases.iter().filter(|case| case.accepted);
    accepted.any(|case| shape::read(family, args, &case.args).is_err())
}

/// The rules `declared` breaks.
fn broken<T>(rules: &[Rule<T>], family: &Family, declared: &T) -> Vec<&'static str> {
    let broken = rules.iter().filter(|(_, breaks)| breaks(family, declared));
    broken.map(|(why, _)| *why).collect()
}

/// The same of what the tables say of its name.
fn unheld<T>(rules: &[Held<T>], authority: &Authority, declared: &T) -> Vec<&'static str> {
    let broken = rules.iter();
    let broken = broken.filter(|(_, breaks)| breaks(authority, declared));
    broken.map(|(why, _)| *why).collect()
}

/// What a file's schema passes, and whoever reads the file would lose
/// without a word: a number that is not written whole, and a name that is
/// given and leads nowhere.
pub fn written(file: &str, value: &Value) -> Vec<String> {
    let mut problems = Vec::new();
    let mut waiting = vec![(String::new(), value)];
    while let Some((at, value)) = waiting.pop() {
        let mut say = |why: String| problems.push(format!("{file} at {at}: {why}"));
        match value {
            Value::Number(number) if number.is_f64() => {
                say(format!("{number} is written as a fraction"));
            }
            Value::Array(items) => {
                let items = items.iter().enumerate();
                waiting.extend(items.map(|(place, item)| (format!("{at}/{place}"), item)));
            }
            Value::Object(members) => {
                for name in lost_members(members) {
                    say(format!("requires {name}, and has no such property"));
                }
                for name in repeated_cases(members) {
                    say(format!("has two cases of the name {name}"));
                }
                // The arguments of a case are a call's, and no declaration.
                let is_declared = at.matches('/').count() == 2;
                let members = members.iter();
                let read = members.filter(|(name, _)| !(is_declared && *name == "cases"));
                waiting.extend(read.map(|(name, value)| (format!("{at}/{name}"), value)));
            }
            _ => {}
        }
    }
    problems.sort_unstable();
    problems
}

type Members = serde_json::Map<String, Value>;

/// What an object's schema requires and does not describe.
fn lost_members(schema: &Members) -> Vec<&str> {
    let required = schema.get("required").and_then(Value::as_array);
    let described = schema.get("properties").and_then(Value::as_object);
    let required = required.into_iter().flatten().filter_map(Value::as_str);
    required
        .filter(|name| !described.is_some_and(|it| it.contains_key(*name)))
        .collect()
}

/// The names two cases of a `oneOf` share.
fn repeated_cases(schema: &Members) -> Vec<&String> {
    let cases = schema.get("oneOf").and_then(Value::as_array);
    let cases = cases.into_iter().flatten();
    let mut seen = BTreeSet::new();
    cases
        .filter_map(|case| case["properties"].as_object()?.keys().next())
        .filter(|name| !seen.insert(*name))
        .collect()
}

pub fn catalog(families: &[Family], authority: &Authority) -> Vec<String> {
    let mut problems = Vec::new();
    for family in families {
        of_family(family, authority, &mut problems);
    }
    problems
}

fn of_family(family: &Family, authority: &Authority, problems: &mut Vec<String>) {
    let file = format!("{}.yaml", family.name);
    let owned = OWNERS
        .iter()
        .any(|(owner, families)| *owner == family.owner && families.contains(&&*family.name));
    if !owned {
        problems.push(format!("{file}: {} does not own this family", family.owner));
    }

    let names = family.operations.iter().map(|op| &op.name);
    for name in names.chain(family.streams.iter().map(|stream| &stream.name)) {
        if halves(name).0 != family.name {
            problems.push(format!("{file}: {name} is not of this family"));
        }
    }
    let actions: Vec<&str> = family
        .operations
        .iter()
        .map(|op| halves(&op.name).1)
        .collect();
    for stream in &family.streams {
        if actions.contains(&halves(&stream.name).1) {
            problems.push(format!(
                "{file}: {} is both an operation and a stream",
                stream.name
            ));
        }
    }

    let unnamed = lost_references(family);
    if !unnamed.is_empty() {
        // What follows reads through the references.
        problems.extend(unnamed.into_iter().map(|why| format!("{file}: {why}")));
        return;
    }
    let taken = generated_types(family);
    let mut say = |name: &str, whys: Vec<&str>| {
        problems.extend(whys.into_iter().map(|why| format!("{file}: {name}: {why}")));
    };
    for op in &family.operations {
        let held = op.answers.iter().flat_map(|(_, kind)| of_type(kind));
        let mut whys = broken(&OF_OPERATIONS, family, op);
        whys.extend(unheld(&OF_NAMED_OPERATIONS, authority, op));
        whys.extend(of_object(&op.args).into_iter().chain(held));
        say(&op.name, whys);
    }
    for stream in &family.streams {
        let mut whys = broken(&OF_STREAMS, family, stream);
        whys.extend(unheld(&OF_NAMED_STREAMS, authority, stream));
        whys.extend(of_object(&stream.subject));
        say(&stream.name, whys);
    }
    for (name, kind) in &family.defs {
        let mut whys = of_type(kind);
        if TAKEN_TYPES.contains(&&**name) || taken.contains(name) {
            whys.push("the generated code has a type of this name");
        }
        say(name, whys);
    }
}

/// The types that the generated code declares for `family`'s own operations
/// and streams, in Rust or in TypeScript.
fn generated_types(family: &Family) -> BTreeSet<String> {
    let mut types = BTreeSet::from([format!("{}Handlers", pascal(&family.name))]);
    for op in &family.operations {
        let name = pascal(&op.name);
        types.extend([format!("{name}Args"), format!("{name}Answer"), name]);
    }
    for stream in &family.streams {
        let name = pascal(&stream.name);
        types.extend([format!("{name}Subject"), name]);
    }
    types
}

/// References to no type, types nothing refers to, and types that hold
/// themselves.
fn lost_references(family: &Family) -> Vec<String> {
    let mut problems = Vec::new();
    let mut waiting: Vec<&str> = Vec::new();
    for op in &family.operations {
        waiting.extend(op.args.refs());
        waiting.extend(op.answers.iter().flat_map(|(_, kind)| kind.refs()));
    }
    for stream in &family.streams {
        waiting.extend(stream.subject.refs());
        waiting.push(&stream.item);
    }
    let mut seen = BTreeSet::new();
    while let Some(name) = waiting.pop() {
        if !seen.insert(name) {
            continue;
        }
        match family.defs.get(name) {
            Some(kind) => waiting.extend(kind.refs()),
            None => problems.push(format!("$defs has no {name}")),
        }
    }
    for name in family.defs.keys() {
        if !seen.contains(name.as_str()) {
            problems.push(format!("nothing refers to $defs' {name}"));
        }
    }
    for name in family.defs.keys() {
        let mut inside = BTreeSet::new();
        let mut waiting = family.defs[name].refs();
        while let Some(inner) = waiting.pop() {
            if inner == name {
                problems.push(format!("$defs' {name} holds itself"));
                break;
            }
            if inside.insert(inner) {
                waiting.extend(family.defs.get(inner).map(Type::refs).unwrap_or_default());
            }
        }
    }
    problems
}

/// The type of Prima by which `kind` names a thread, or none.
pub fn thread_type<'a>(family: &'a Family, kind: &'a Type) -> Option<&'a str> {
    match family.resolved(kind) {
        Type::Text {
            rust: Some(rust), ..
        } if THREAD_TYPES.contains(&rust.as_str()) => Some(rust),
        _ => None,
    }
}

/// The arguments that name a thread, each with the type it names one by.
fn threads<'a>(
    family: &'a Family,
    object: &'a Object,
) -> impl Iterator<Item = (&'a Field, &'a str)> {
    let fields = object.fields.iter();
    fields.filter_map(|field| Some((field, thread_type(family, &field.kind)?)))
}

/// Whether a thread's scope is declared and a call of it may name none it
/// could reach. Under `thread` one that names none reaches its caller's own.
/// Under `shared` there is no such thread to fall back on, and one of the
/// caller's own is no shared one.
fn is_unplaced(family: &Family, scope: &str, object: &Object) -> bool {
    let mut threads = threads(family, object);
    match scope {
        "thread" => threads.next().is_none(),
        "shared" => !threads.any(|(field, kind)| field.required && kind != "prima::ThreadId"),
        _ => false,
    }
}

/// Whether whoever calls under `scope` is looked for among those seated in
/// the thread the call names.
fn seats(scope: &str) -> bool {
    matches!(scope, "shared" | "thread")
}

/// The argument of `op` that is an audience and no thread the call acts in,
/// if it has one.
fn audience_of(op: &Operation) -> Option<&'static str> {
    SHARED_WITH.contains(&&*op.name).then_some(AUDIENCE)
}

/// The arguments but for the one called `apart`.
fn but_for<'a>(object: &'a Object, apart: Option<&'a str>) -> impl Iterator<Item = &'a Field> {
    let fields = object.fields.iter();
    fields.filter(move |field| Some(field.name.as_str()) != apart)
}

/// Whether an argument may name a shared thread, or anything it holds may,
/// however deep, required or not. `apart` is passed over.
fn sits(family: &Family, object: &Object, apart: Option<&str>) -> bool {
    but_for(object, apart).any(|field| {
        holds(family, "", &field.kind, &|_, kind| {
            thread_type(family, kind).is_some_and(|kind| SEATED_TYPES.contains(&kind))
        })
    })
}

/// Whether more than one thread is named: by an argument or by anything one
/// holds, however deep. A list of them is more than one wherever it is.
/// `apart` is passed over.
fn names_two_threads(family: &Family, object: &Object, apart: Option<&str>) -> bool {
    let named = but_for(object, apart).map(|field| threads_within(family, &field.kind, false));
    named.sum::<usize>() > 1
}

/// How many threads a value of `kind` can name. Each of a list's is counted
/// twice: there is no saying how many it holds.
fn threads_within(family: &Family, kind: &Type, listed: bool) -> usize {
    let kind = family.resolved(kind);
    if thread_type(family, kind).is_some() {
        return if listed { 2 } else { 1 };
    }
    match kind {
        Type::Object(object) => {
            let fields = object.fields.iter();
            fields
                .map(|field| threads_within(family, &field.kind, listed))
                .sum()
        }
        Type::List { items, .. } => threads_within(family, items, true),
        // A value is one of its cases, and names what the one that names the
        // most does.
        Type::OneOf(cases) => {
            let cases = cases.iter();
            let most = cases.map(|(_, kind)| threads_within(family, kind, listed));
            most.max().unwrap_or(0)
        }
        Type::Ref(_)
        | Type::Text { .. }
        | Type::Enum(_)
        | Type::Integer { .. }
        | Type::Boolean
        | Type::Document { .. } => 0,
    }
}

/// Whether an argument names an athanor: a text that is of the one type that
/// does, that is called one, or whose own example is one. Without its type it
/// is an id all the same, and nothing would hold it to its caller's own. What
/// is no text names none, whatever it is called: a yes or no, or one of a few
/// words.
fn names_athanor(family: &Family, args: &Object) -> bool {
    holds(family, "", &Type::Object(args.clone()), &|path, kind| {
        let Type::Text { rust, examples, .. } = kind else {
            return false;
        };
        let one = path.strip_suffix('s').unwrap_or(path);
        rust.as_deref() == Some(ATHANOR_TYPE)
            || one.ends_with("_athanor")
            || one.ends_with("_athanor_id")
            || examples.iter().any(|it| it.starts_with(ATHANOR_PREFIX))
    })
}

/// Whether `kind`, or anything a value of it holds, is sealed.
/// Whether `args` has what `path` names: an argument, or what it holds, each
/// name after a dot a member or a case of the one before.
fn is_member(family: &Family, args: &Object, path: &str) -> bool {
    let mut names = path.split('.');
    let first = names.next().and_then(|name| args.field(name));
    let mut found = first.map(|field| &field.kind);
    for name in names {
        found = found.and_then(|kind| match family.resolved(kind) {
            Type::Object(object) => object.field(name).map(|field| &field.kind),
            Type::OneOf(cases) => {
                let case = cases.iter().find(|(case, _)| case == name);
                case.map(|(_, kind)| kind)
            }
            Type::Ref(_)
            | Type::Text { .. }
            | Type::Enum(_)
            | Type::Integer { .. }
            | Type::Boolean
            | Type::List { .. }
            | Type::Document { .. } => None,
        });
    }
    found.is_some()
}

fn holds_secret(family: &Family, kind: &Type) -> bool {
    holds(
        family,
        "",
        kind,
        &|_, kind| matches!(kind, Type::Object(object) if object.sealed),
    )
}

/// Whether `kind`, or anything a value of it holds, may be a secret that
/// nobody sealed.
fn holds_unsealed(family: &Family, kind: &Type) -> bool {
    holds(
        family,
        "",
        kind,
        &|_, kind| matches!(kind, Type::Text { unsealed, .. } | Type::Document { unsealed, .. } if *unsealed),
    )
}

/// Whether `found` is so of `kind` or of anything a value of it can hold:
/// through every reference, member, item and case. There is no other way for
/// a type to hold one, since the schema has no `anyOf` and no `allOf`. Each is
/// asked of with the names it is held by, from the outermost, each after a
/// `_`: `athanor` and `id` in it are `_athanor_id`, as one name of the two is.
fn holds(family: &Family, path: &str, kind: &Type, found: &dyn Fn(&str, &Type) -> bool) -> bool {
    let kind = family.resolved(kind);
    let within = |name: &str, kind: &Type| holds(family, &format!("{path}_{name}"), kind, found);
    found(path, kind)
        || match kind {
            Type::Object(object) => {
                let mut fields = object.fields.iter();
                fields.any(|field| within(&field.name, &field.kind))
            }
            Type::List { items, .. } => holds(family, path, items, found),
            Type::OneOf(cases) => cases.iter().any(|(name, kind)| within(name, kind)),
            Type::Ref(_)
            | Type::Text { .. }
            | Type::Enum(_)
            | Type::Integer { .. }
            | Type::Boolean
            | Type::Document { .. } => false,
        }
}

fn of_object(object: &Object) -> Vec<&'static str> {
    object
        .fields
        .iter()
        .flat_map(|field| of_type(&field.kind))
        .collect()
}

/// The faults that are there.
fn unless<const N: usize>(faults: [(bool, &'static str); N]) -> Vec<&'static str> {
    let there = faults.into_iter().filter(|(there, _)| *there);
    there.map(|(_, why)| why).collect()
}

/// Bounds no value meets, and examples outside them.
fn of_type(kind: &Type) -> Vec<&'static str> {
    match kind {
        Type::Text {
            min,
            max,
            rust,
            examples,
            ..
        } => {
            let within = |text: &String| (*min..=*max).contains(&(text.chars().count() as u64));
            let is_one = |text: &String| {
                let rust = rust.as_deref();
                rust.is_none_or(|rust| written::is_text(rust, text) == Some(true))
            };
            unless([
                (min > max, "minLength is past maxLength"),
                (
                    !examples.iter().all(within),
                    "an example is outside its bounds",
                ),
                (
                    !examples.iter().all(is_one),
                    "an example is not written as its type is",
                ),
            ])
        }
        Type::Integer { min, max, example } => unless([
            (min > max, "minimum is past maximum"),
            (
                example.is_some_and(|example| !(*min..=*max).contains(&example)),
                "an example is outside its bounds",
            ),
        ]),
        Type::List { items, min, max } => {
            let mut problems = unless([(min > max, "minItems is past maxItems")]);
            problems.extend(of_type(items));
            problems
        }
        Type::Object(object) => of_object(object),
        Type::OneOf(cases) => cases.iter().flat_map(|(_, kind)| of_type(kind)).collect(),
        Type::Ref(_) | Type::Enum(_) | Type::Boolean | Type::Document { .. } => Vec::new(),
    }
}

/// What the tables say twice, and what one of them names that another does
/// not have. `rows` are those of the confirmation table, as the schema
/// lists them: each has its row here, and no other is one.
pub fn authority(table: &Authority, rows: &[&str]) -> Vec<String> {
    let mut problems = Vec::new();
    let mut say = |why: String| problems.push(format!("{}: {why}", crate::load::AUTHORITY));
    let twice = |names: Vec<String>| -> Vec<String> {
        let mut seen = BTreeSet::new();
        let again = names.into_iter().filter(|name| !seen.insert(name.clone()));
        again.collect()
    };
    let named = |of: &str, names: Vec<String>, say: &mut dyn FnMut(String)| {
        for name in twice(names) {
            say(format!("{of} {name} is named twice"));
        }
    };

    let kinds = table.callers.iter().map(|it| it.kind.clone()).collect();
    named("the caller", kinds, &mut say);
    let scopes = table.scopes.iter().map(|it| it.scope.clone()).collect();
    named("the scope", scopes, &mut say);
    let standings = table.ceilings.iter().map(|it| it.standing.clone());
    named("the standing", standings.collect(), &mut say);
    let lines = table.lines.iter().map(|it| it.line.clone()).collect();
    named("the line", lines, &mut say);
    let cards: Vec<String> = table.cards.iter().map(|it| it.card.clone()).collect();
    named("the card", cards.clone(), &mut say);
    for caller in &table.callers {
        let standing = caller.standing.as_deref();
        if standing.is_some_and(|it| table.ceiling(it).is_none()) {
            say(format!("the caller {} has no ceiling", caller.kind));
        }
        let surface = caller.surface.as_ref();
        if surface.is_some_and(|it| !table.surfaces.contains(it)) {
            say(format!(
                "the caller {} answers from no surface",
                caller.kind
            ));
        }
    }

    let is_card = |card: &String| cards.contains(card);
    for line in &table.lines {
        if !is_card(&line.card) {
            say(format!("the line {} is asked on no card", line.line));
        }
    }
    // What is asked each time is worth asking only if no answer stands. Any
    // line may be: a version that nobody chose asks all of them so.
    if !is_card(&table.unchosen) {
        say("what is allowed once at a time is asked on no card".to_owned());
    }
    let for_good = |it: &&Settlement| it.card == ASKED_EACH_TIME && it.verdict == "allow_always";
    if let Some(settlement) = table.settlements.iter().find(for_good) {
        let surface = &settlement.surface;
        say(format!(
            "{ASKED_EACH_TIME} is allowed for good from {surface}, and it is asked each time"
        ));
    }
    let triple = |it: &Settlement| format!("{} from {} with {}", it.card, it.surface, it.verdict);
    named(
        "the settlement of",
        table.settlements.iter().map(triple).collect(),
        &mut say,
    );
    for settlement in &table.settlements {
        let known = is_card(&settlement.card)
            && table.surfaces.contains(&settlement.surface)
            && table.verdicts.contains(&settlement.verdict);
        if !known {
            let triple = triple(settlement);
            say(format!(
                "the settlement of {triple} names what no table has"
            ));
        }
    }

    let listed: Vec<&str> = table.fresh.iter().map(|row| row.row.as_str()).collect();
    if listed != rows {
        say("fresh is not the confirmation table, row for row and in its order".to_owned());
    }
    let signed: Vec<String> = table.signed().map(|(_, it)| it.name.clone()).collect();
    named("the signed operation", signed.clone(), &mut say);
    let kernels = &table.kernel_only.operations;
    for name in kernels.iter().filter(|name| signed.contains(name)) {
        say(format!(
            "{name} is signed for, and its row says whose it is"
        ));
    }

    let machines = &table.machines;
    for (of, states, moves) in [
        (
            "standing",
            &machines.standing.states,
            &machines.standing.moves,
        ),
        ("share", &machines.share.states, &machines.share.moves),
        ("card", &machines.card.states, &machines.card.moves),
    ] {
        let steps = moves.iter().map(|it| format!("{} on {}", it.from, it.on));
        named(
            &format!("the move of a {of} from"),
            steps.collect(),
            &mut say,
        );
        let mut ends = moves.iter().flat_map(|it| [&it.from, &it.to]);
        if ends.any(|state| !states.contains(state)) {
            say(format!("a move of a {of} is between states it has none of"));
        }
    }
    problems
}

/// Entries and routes named twice.
pub fn admission(table: &Value) -> Vec<String> {
    let entries = table["entries"].as_array().into_iter().flatten();
    let doors = table["doors"].as_array().into_iter().flatten();
    let mut names: Vec<&str> = entries
        .clone()
        .filter_map(|entry| entry["name"].as_str())
        .collect();
    let routes = entries.flat_map(|entry| entry["routes"].as_array().into_iter().flatten());
    names.extend(routes.filter_map(Value::as_str));
    names.extend(doors.filter_map(|door| door["route"].as_str()));
    let mut seen = BTreeSet::new();
    names
        .into_iter()
        .filter(|name| !seen.insert(*name))
        .map(|name| format!("{}: {name} is named twice", crate::load::ADMISSION))
        .collect()
}

#[cfg(test)]
mod tests;
