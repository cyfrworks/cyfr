// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Opus's eleven families, held to their catalog files at the Gate: every
//! generated example is read or refused as it says, for a caller on every
//! plane its operation is offered on; and every operation is let through or
//! refused for every kind of caller as `contracts/authority.json` and its
//! own declaration say.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use arca::AthanorRead;
use compendium::ports::Facts;
use opus::ops::{
    FeedDelete, FeedInspect, FeedList, FeedPause, FeedResume, FeedSet, FeedValues, FileAccept,
    FileDecline, FileDelete, FileList, FileLook, FileMove, FileOffer, FileOffers, FileRead,
    FileWithdraw, FileWrite, ProgramCreate, ProgramDelete, ProgramEmpty, ProgramErrors,
    ProgramFolder, ProgramInput, ProgramInspect, ProgramInstall, ProgramList, ProgramModels,
    ProgramOutput, ProgramRefusals, ProgramSession, ProgramStatus, ProgramUpdate, RunEvents,
    RunGet, RunList, RunStart, RunStop, RunsChanges, ScheduleDelete, ScheduleInspect, ScheduleList,
    SchedulePause, ScheduleResume, ScheduleRunsChanges, ScheduleSet, SchedulesChanges,
    ToolserverCall, ToolserverCheck, ToolserverCreate, ToolserverDelete, ToolserverInspect,
    ToolserverList, ToolserverUpdate, UsageRead, WebhookCreate, WebhookDelete, WebhookList,
};
use prima::dest::{Destination, Scheme};
use prima::op::{CallerClass, Effect, Reduces, Replay, ScopeClass};
use prima::teller::CredentialKind;
use prima::testkit::contracts_json;
use prima::{
    Catalog, Class, EntryId, GateRejection, Generation, Ingress, OpDecl, Operation, PersonId,
    Plane, Refusal, RunId, Stage, Stream, TurnId,
};
use sanctum::authority::{CallerKind, StandingKind, tables};
use sanctum::testing::{
    AllowGate, Directory, LiveGate, Parts, alice, people, person, signs_in, store,
};
use sanctum::{
    Caller, Execution, ExecutionFences, RawCall, RawSubject, RunClaim, Sanctum, TurnClaim,
    VaultEntry,
};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::value::{RawValue, to_raw_value};
use serde_json::{Value, json};

const FAMILIES: [&str; 11] = [
    "feed",
    "file",
    "program",
    "run",
    "runs",
    "schedule",
    "schedule_runs",
    "schedules",
    "toolserver",
    "usage",
    "webhook",
];

/// `value` with each `{"$repeat": [what, times]}` written out.
fn spelled(value: &Value) -> Value {
    let Some([what, times]) = value["$repeat"].as_array().map(Vec::as_slice) else {
        return match value {
            Value::Array(items) => items.iter().map(spelled).collect(),
            Value::Object(members) => {
                let member = |(name, value): (&String, &Value)| (name.clone(), spelled(value));
                members.iter().map(member).collect()
            }
            _ => value.clone(),
        };
    };
    let times = usize::try_from(times.as_u64().unwrap()).unwrap();
    match what {
        Value::String(text) => text.repeat(times).into(),
        Value::Array(items) => vec![spelled(&items[0]); times].into(),
        _ => panic!("{what} is not repeated"),
    }
}

fn raw(value: &Value) -> Arc<RawValue> {
    to_raw_value(&spelled(value)).unwrap().into()
}

/// The examples of `name`, an operation or a stream of its family's file.
fn examples(name: &str, kind: &str) -> &'static Value {
    let family = name.split_once('.').unwrap().0;
    let file = contracts_json(&format!("generated/conformance/{family}.json"));
    let found = &file[kind][name];
    assert!(found.is_object(), "{name} has no examples");
    found
}

/// Fails unless each size of what is declared is read and written the same.
fn written<T: DeserializeOwned + Serialize>(name: &str, sizes: &Value) {
    for size in ["least", "most"] {
        let declared = spelled(&sizes[size]);
        let read: T = serde_json::from_value(declared.clone())
            .unwrap_or_else(|why| panic!("{name} at its {size}: {why}"));
        assert_eq!(serde_json::to_value(read).unwrap(), declared, "{name}");
    }
}

fn held(name: &str, case: &Value, read: Result<(), GateRejection>) {
    let why = &case["why"];
    match (case["expect"].as_str().unwrap(), read) {
        ("accepted", Ok(())) => {}
        // Read, and refused its place: nobody of a test's home sits in the
        // shared thread an example names.
        ("accepted", Err(no)) if (no.class(), no.stage()) == (Class::NotFound, Stage::Where) => {}
        ("refused", Err(no)) => {
            let met = (no.class(), no.stage());
            assert_eq!(
                met,
                (Class::InvalidArgument, Stage::Shaped),
                "{name}: {why}"
            );
        }
        (expected, read) => panic!("{name}: {why}: expected {expected}, got {read:?}"),
    }
}

/// Who a caller of `kind` is to an operation or a stream of `class` on
/// `planes`: what they are told if it is not offered to them.
fn offered(kind: CallerKind, planes: &[Plane], class: CallerClass) -> Option<(Class, Stage)> {
    let plane = tables().plane(kind).unwrap();
    if !planes.contains(&plane) {
        Some((Class::NotFound, Stage::Known))
    } else if tables().admits(kind, class) {
        None
    } else if kind == CallerKind::Anonymous {
        Some((Class::Unauthenticated, Stage::Who))
    } else {
        Some((Class::Forbidden, Stage::Who))
    }
}

/// What each kind of caller is told of an operation that reads. The shared
/// thread an example names is one nobody sits in, and what is signed for
/// waits for its signature, whoever asks.
fn expected(kind: CallerKind, decl: &OpDecl) -> Option<(Class, Stage)> {
    let refused = offered(kind, decl.planes, decl.caller);
    refused.or(match (decl.scope, decl.fresh) {
        (ScopeClass::Shared, _) => Some((Class::NotFound, Stage::Where)),
        (_, Some(_)) => Some((Class::ConfirmationRequired, Stage::Fresh)),
        _ => None,
    })
}

/// Two homes: one that lets everybody in, for what a call may say, and one
/// that decides by its own rows, for who may say it.
struct Homes {
    open: Sanctum,
    open_callers: Vec<Caller>,
    live: Sanctum,
    live_callers: Vec<(CallerKind, Caller)>,
    /// Each name, and how many examples were made of it.
    made: BTreeMap<String, usize>,
}

/// Every run and every turn is under way.
struct UnderWay;

impl ExecutionFences for UnderWay {
    fn holds(&self, _: &AthanorRead<'_, '_>, _: Execution) -> Result<bool, Refusal> {
        Ok(true)
    }
}

/// A run and a turn of `somebody`.
fn working(somebody: PersonId) -> [Caller; 2] {
    let (run, turn) = (RunId::mint(1, [1; 10]), TurnId::mint(1, [1; 10]));
    let first = Generation::FIRST;
    [
        Caller::Run(RunClaim::new(run, first, somebody, None)),
        Caller::Turn(TurnClaim::new(turn, first, somebody, None)),
    ]
}

/// The credential that every example is given: what signs a webhook is judged
/// before its person is asked.
const ENTRY: &str = "ent_01a09fee-07cc-791f-a598-e7f90608c9e2";

fn signing() -> VaultEntry {
    VaultEntry {
        entry: EntryId::parse(ENTRY).unwrap(),
        revision: 1,
        name: "GitHub signs".to_owned(),
        destination: Destination {
            hosts: Vec::new(),
            scheme: Scheme::Https,
            port: 443,
            methods: Vec::new(),
            paths: Vec::new(),
        },
        placement: None,
        disclosable: false,
        live: true,
        entered: 1,
        expires_at: None,
    }
}

fn parts() -> Parts {
    let parts = Parts {
        catalog: opus::ops::declare(Catalog::default()),
        entries: Arc::new(Facts),
        fences: Arc::new(UnderWay),
        directory: Arc::new(Directory::holding(&[&alice()])),
        ..Parts::default()
    };
    parts.with_domains(&[compendium::DOMAIN, opus::DOMAIN])
}

impl Homes {
    async fn new() -> Self {
        const ORIGIN: &str = "https://home.example";
        let somebody = people().seated[0];
        let [run, turn] = working(somebody);
        let open_callers = vec![person(somebody), run, turn];

        let sanctum = LiveGate.sanctum(parts());
        let session = signs_in(&sanctum, &alice(), ORIGIN).await.unwrap();
        let people = sanctum.people();
        let me = people.session(&session.token, ORIGIN, Ingress::Loopback);
        let me: Caller = me.await.unwrap().into();
        let mine = me.person().unwrap();
        store(&sanctum, mine, CredentialKind::Signing, signing()).await;
        let [run, turn] = working(mine);
        let live_callers = vec![
            (CallerKind::Anonymous, Caller::Anonymous(Ingress::Loopback)),
            (CallerKind::Session, me),
            (CallerKind::Run, run),
            (CallerKind::Turn, turn),
        ];
        Self {
            open: AllowGate::default().sanctum(parts()),
            open_callers,
            live: sanctum,
            live_callers,
            made: BTreeMap::new(),
        }
    }

    async fn operation<O: Operation<Answer: DeserializeOwned + Serialize>>(&mut self) {
        let (name, decl) = (O::NAME.to_string(), O::DECL);
        let examples = examples(&name, "operations");
        let calls = examples["calls"].as_array().unwrap();
        let callers = self.open_callers.iter();
        for caller in callers.filter(|it| decl.planes.contains(&it.plane())) {
            for case in calls {
                let call = RawCall::new(raw(&case["args"]));
                let admitted = self.open.gate().admit::<O>(caller, call).await;
                held(&name, case, admitted.map(drop));
            }
        }
        for (case, sizes) in examples["answers"].as_object().unwrap() {
            written::<O::Answer>(&format!("{name}: {case}"), sizes);
        }
        for (kind, caller) in &self.live_callers {
            let call = RawCall::new(raw(&calls[0]["args"]));
            let admitted = self.live.gate().admit::<O>(caller, call).await;
            let refused = admitted.err().map(|why| (why.class(), why.stage()));
            assert_eq!(refused, expected(*kind, decl), "{name}: {kind:?}");
        }
        self.made.insert(name, calls.len());
    }

    async fn stream<S: Stream<Item: DeserializeOwned + Serialize>>(&mut self) {
        let (name, decl) = (S::NAME.to_string(), S::DECL);
        let examples = examples(&name, "streams");
        let subjects = examples["subjects"].as_array().unwrap();
        let callers = self.open_callers.iter();
        for caller in callers.filter(|it| decl.planes.contains(&it.plane())) {
            for case in subjects {
                let subject = RawSubject(raw(&case["args"]));
                let opened = self.open.gate().open::<S>(caller, subject).await;
                held(&name, case, opened.map(drop).map_err(GateRejection::from));
            }
        }
        written::<S::Item>(&name, &examples["items"]);
        for (kind, caller) in &self.live_callers {
            let subject = RawSubject(raw(&subjects[0]["args"]));
            let opened = self.live.gate().open::<S>(caller, subject).await;
            let refused = opened.err().map(|why| (why.class, why.stage));
            assert_eq!(
                refused,
                offered(*kind, decl.planes, decl.caller),
                "{name}: {kind:?}"
            );
        }
        self.made.insert(name, subjects.len());
    }
}

#[tokio::test]
async fn every_example_of_the_eleven_families_is_met_as_it_says_by_every_caller() {
    let mut homes = Homes::new().await;
    homes.operation::<FeedDelete>().await;
    homes.operation::<FeedList>().await;
    homes.operation::<FeedSet>().await;
    homes.operation::<FileAccept>().await;
    homes.operation::<FileDecline>().await;
    homes.operation::<FileDelete>().await;
    homes.operation::<FileList>().await;
    homes.operation::<FileLook>().await;
    homes.operation::<FileMove>().await;
    homes.operation::<FileOffer>().await;
    homes.operation::<FileOffers>().await;
    homes.operation::<FileRead>().await;
    homes.operation::<FileWithdraw>().await;
    homes.operation::<FileWrite>().await;
    homes.operation::<ProgramCreate>().await;
    homes.operation::<ProgramDelete>().await;
    homes.operation::<ProgramEmpty>().await;
    homes.operation::<ProgramErrors>().await;
    homes.operation::<ProgramFolder>().await;
    homes.operation::<ProgramInput>().await;
    homes.operation::<ProgramInspect>().await;
    homes.operation::<ProgramInstall>().await;
    homes.operation::<ProgramList>().await;
    homes.operation::<ProgramModels>().await;
    homes.operation::<ProgramRefusals>().await;
    homes.operation::<ProgramSession>().await;
    homes.operation::<ProgramStatus>().await;
    homes.operation::<ProgramUpdate>().await;
    homes.operation::<RunGet>().await;
    homes.operation::<RunList>().await;
    homes.operation::<RunStart>().await;
    homes.operation::<RunStop>().await;
    homes.operation::<FeedPause>().await;
    homes.operation::<FeedResume>().await;
    homes.operation::<SchedulePause>().await;
    homes.operation::<ScheduleResume>().await;
    homes.operation::<ScheduleDelete>().await;
    homes.operation::<ScheduleList>().await;
    homes.operation::<ScheduleSet>().await;
    homes.operation::<ToolserverCall>().await;
    homes.operation::<ToolserverCheck>().await;
    homes.operation::<ToolserverCreate>().await;
    homes.operation::<ToolserverDelete>().await;
    homes.operation::<FeedInspect>().await;
    homes.operation::<ScheduleInspect>().await;
    homes.operation::<ToolserverInspect>().await;
    homes.operation::<ToolserverList>().await;
    homes.operation::<ToolserverUpdate>().await;
    homes.operation::<UsageRead>().await;
    homes.operation::<WebhookCreate>().await;
    homes.operation::<WebhookDelete>().await;
    homes.operation::<WebhookList>().await;
    homes.stream::<FeedValues>().await;
    homes.stream::<ProgramOutput>().await;
    homes.stream::<RunEvents>().await;
    homes.stream::<RunsChanges>().await;
    homes.stream::<ScheduleRunsChanges>().await;
    homes.stream::<SchedulesChanges>().await;

    // And there is no other.
    let catalog = opus::ops::declare(Catalog::default());
    let declared = catalog
        .operations()
        .map(|decl| decl.name.to_string())
        .chain(catalog.streams().map(|decl| decl.name.to_string()));
    let declared: BTreeSet<String> = declared.collect();
    assert_eq!(
        homes.made.keys().cloned().collect::<BTreeSet<_>>(),
        declared
    );
    let examples = FAMILIES.map(|family| {
        let file = contracts_json(&format!("generated/conformance/{family}.json"));
        let named = |kind: &str| file[kind].as_object().map_or(0, serde_json::Map::len);
        named("operations") + named("streams")
    });
    assert_eq!(examples.iter().sum::<usize>(), declared.len());
}

/// Whoever is to sign for a change sees all of it first: a definition with
/// everything it may have is shown on its card, and no name an argument goes
/// by is taken for a secret's.
#[tokio::test]
async fn whatever_its_person_signs_for_can_be_shown_to_them_whole() {
    let homes = Homes::new().await;
    let mut asked = BTreeSet::new();
    let thread = "thr_01a09fee-045b-770b-b745-a62792bb8798";
    let sent = json!({ "delivery": "x-github-delivery", "header": "x-hub-signature-256", "prefix": "sha256=" });
    let webhook = |starts: Value| json!({ "sent": sent, "signed_with": ENTRY, "starts": starts, "title": "Pushes" });
    let input = json!({ "branch": "main", "labels": ["one", "two"], "deep": { "enough": true } });
    let reagent = json!({ "entry": "r:local.http", "function": "api#fetch", "input": input });
    let note = json!({ "note": "n".repeat(512), "thread": thread });
    let reached = json!({ "url": {
        "url": format!("https://tools.example/{}", "p".repeat(490)),
        "attached": { "entry": ENTRY, "header": "authorization", "template": "Bearer {}" },
    } });
    let tools = vec!["t".repeat(200); 24];
    let name = "N".repeat(64);
    let shown = json!({ "credential": { "entry": ENTRY, "field": "f".repeat(64) } });
    let mut environment = vec![json!({ "name": name, "is": { "text": "t".repeat(400) } }); 7];
    environment.extend(vec![json!({ "name": name, "is": shown }); 7]);
    let program = json!({
        "command": "c".repeat(512),
        "environment": environment,
        "folder": { "kept": { "megabytes": 2_048 } },
        "hosts": vec!["h".repeat(255); 12],
        "program": "server",
    });
    let and = |whole: &Value, more: Value| {
        let mut whole = whole.clone();
        let more = more.as_object().unwrap().clone();
        whole.as_object_mut().unwrap().extend(more);
        whole
    };
    let created = json!({ "server": "github", "at": reached, "tools": tools });
    for (name, args) in [
        ("webhook.create", webhook(json!({ "reagent": reagent }))),
        ("webhook.create", webhook(json!({ "thread": note }))),
        ("toolserver.create", created.clone()),
        ("toolserver.update", and(&created, json!({ "seen": 3 }))),
        ("program.create", and(&program, json!({ "way": "brain" }))),
        ("program.update", and(&program, json!({ "seen": 3 }))),
    ] {
        let (_, me) = &homes.live_callers[1];
        let raw = |args: &Value| RawCall::new(raw(args));
        let gate = homes.live.gate();
        let waits = match name {
            "webhook.create" => gate.admit::<WebhookCreate>(me, raw(&args)).await.err(),
            "toolserver.create" => gate.admit::<ToolserverCreate>(me, raw(&args)).await.err(),
            "toolserver.update" => gate.admit::<ToolserverUpdate>(me, raw(&args)).await.err(),
            "program.create" => gate.admit::<ProgramCreate>(me, raw(&args)).await.err(),
            _ => gate.admit::<ProgramUpdate>(me, raw(&args)).await.err(),
        };
        let waits = waits.map(|why| (why.class(), why.stage()));
        let signs = Some((Class::ConfirmationRequired, Stage::Fresh));
        assert_eq!(waits, signs, "{name}: {args}");
        asked.insert(name.to_owned());
    }
    let catalog = opus::ops::declare(Catalog::default());
    let fresh = catalog.operations().filter(|decl| decl.fresh.is_some());
    assert_eq!(asked, fresh.map(|decl| decl.name.to_string()).collect());
}

/// contracts.md §4.6 and opus.md §3.1, §4: how many there are, who is
/// offered each, and what is signed for.
#[test]
fn the_eleven_families_keep_to_their_ceiling_and_to_what_their_person_signs_for() {
    let catalog = opus::ops::declare(Catalog::default());
    let operations: Vec<_> = catalog.operations().collect();
    assert_eq!(operations.len(), 49);
    let named = |picked: &dyn Fn(&OpDecl) -> bool| -> BTreeSet<String> {
        let picked = operations.iter().filter(|decl| picked(decl));
        picked.map(|decl| decl.name.to_string()).collect()
    };
    let these = |names: &[&str]| -> BTreeSet<String> {
        names.iter().map(|name| (*name).to_owned()).collect()
    };
    for decl in &operations {
        let name = decl.name.to_string();
        let family = name.split_once('.').unwrap().0;
        assert!(FAMILIES.contains(&family), "{name}");
        assert!(!decl.kernel_only, "{name}");
        // Each is a person's own call, and nothing that acts for them while
        // they are away makes it by name.
        assert_eq!(decl.caller, CallerClass::Person, "{name}");
        assert!(decl.scope != ScopeClass::Home, "{name}");
        for standing in StandingKind::ALL {
            assert!(!tables().may_call(standing, decl), "{name}");
        }
    }
    assert_eq!(
        named(&|decl| decl.fresh.is_some()),
        these(&[
            "program.create",
            "program.update",
            "toolserver.create",
            "toolserver.update",
            "webhook.create",
        ])
    );
    // What only takes away is let through though the disk is nearly full.
    assert_eq!(
        named(&|decl| decl.reduces_authority == Reduces::Yes),
        these(&[
            "feed.delete",
            "feed.pause",
            "file.decline",
            "file.withdraw",
            "program.delete",
            "program.empty",
            "run.stop",
            "schedule.delete",
            "schedule.pause",
            "toolserver.delete",
            "webhook.delete",
        ])
    );
    // A run calls the tools its manifest names and nothing else of these.
    let on = |plane: Plane| move |decl: &OpDecl| decl.planes.contains(&plane);
    assert_eq!(named(&on(Plane::Run)), these(&["toolserver.call"]));
    // What its person alone does: what is signed for, what ends one of
    // those, what a change of one begins from, a terminal, what a program
    // keeps and wrote and was refused, whose it is to take or turn down a file,
    // and how much was used.
    assert_eq!(
        named(&|decl| !decl.planes.contains(&Plane::Turn)),
        these(&[
            "feed.inspect",
            "file.accept",
            "file.decline",
            "program.create",
            "program.delete",
            "program.empty",
            "program.errors",
            "program.folder",
            "program.input",
            "program.inspect",
            "program.install",
            "program.models",
            "program.refusals",
            "program.session",
            "program.status",
            "program.update",
            "schedule.inspect",
            "toolserver.check",
            "toolserver.create",
            "toolserver.delete",
            "toolserver.inspect",
            "toolserver.update",
            "usage.read",
            "webhook.create",
        ])
    );
    assert_eq!(
        named(&|decl| decl.scope == ScopeClass::Shared),
        these(&[
            "file.accept",
            "file.decline",
            "file.offer",
            "file.offers",
            "file.withdraw",
        ])
    );
    assert_eq!(
        named(&|decl| decl.effect == Effect::External),
        these(&["toolserver.call"])
    );
    // What starts something by itself is as much as starting it.
    assert_eq!(
        named(&|decl| decl.effect == Effect::Execute),
        these(&[
            "feed.resume",
            "feed.set",
            "program.input",
            "program.install",
            "program.models",
            "program.session",
            "program.status",
            "run.start",
            "schedule.resume",
            "schedule.set",
            "toolserver.check",
        ])
    );
    // What may not be done twice is held to its key.
    assert_eq!(
        named(&|decl| decl.replay == Replay::Keyed),
        these(&[
            "file.offer",
            "program.create",
            "program.install",
            "program.session",
            "program.update",
            "run.start",
            "schedule.set",
            "toolserver.call",
            "toolserver.create",
            "toolserver.update",
            "webhook.create",
        ])
    );
    // What is typed is no act of its own: it goes on with the terminal its
    // person opened, so nothing holds a key of it, and nobody sends it again.
    assert_eq!(
        named(&|decl| decl.replay == Replay::Never),
        these(&["program.input"])
    );
    assert_eq!(
        named(&|decl| !decl.recorded && decl.effect != Effect::Read),
        these(&["program.input"])
    );
}
