// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The authority plane of a live home, held to `contracts/authority.json`:
//! every operation and stream the catalog declares to it, asked by every
//! kind of caller, comes to what the tables say of its declaration, with the
//! whole refusal of the step that refuses it.
//!
//! What is expected of a call is computed here, from the file as JSON and
//! from the operation's own declaration, by none of the rules the home
//! decides by. An operation or a stream this file has no arguments for fails
//! by its name: it is given a line in `answered`, and its arguments in
//! `args`.
//!
//! A test that is ignored holds a cell in which a home does not do what the
//! tables or SECURITY.md say. It fails when it is run, and its reason says
//! what the home does.

use prima::confirm::Record;
use prima::identity::sign_in::Purpose;
use prima::op::{Lane as StreamLane, StreamDecl, StreamKind};
use prima::teller::CredentialKind;
use prima::{RestoreId, ShareId, SharedThreadId, StreamName};
use sanctum::Greeted;
use sanctum::authority::{self, StandingKind};
use sanctum::cards::Withdrawal;
use sanctum::ops::{
    AthanorErase, AthanorGet, AthanorHandlers, ChannelList, ChannelRevoke, ChannelUpdate,
    DecisionHandlers, DecisionList, DoorAllow, DoorDemote, DoorDeny, DoorHandlers, DoorList,
    DoorPromote, InvitationCreate, InvitationHandlers, InvitationRevoke, KeyCreate, KeyHandlers,
    KeyList, KeyRevoke, PairingHandlers, PairingReadmit, PairingRemove, PairingSettle,
    PairingWaiting, SessionEnd, SessionHandlers, SessionList, SessionLock, SessionUnlock,
    SettingsGet, SettingsHandlers, SettingsUpdate, ShareAudience, ShareCreate, ShareHandlers,
    ShareList, ShareRevoke, SharedThreadAdd, SharedThreadCreate, SharedThreadHandlers,
    SharedThreadPair, SharedThreadPeople, SharedThreadRemove, SharedThreadUpdate, SystemAnswers,
    SystemBroaden, SystemForget, SystemReenable, VaultAuthorize, VaultList, VaultRevoke,
    VaultUpdate,
};
use sanctum::testing::{
    CODE, Decision, Made, card_state, decisions, known, last_decision, lodger, numbered, signed_in,
    stands,
};

use super::frames::apps_of;
use super::sessions::{bob_and_device, device_of, proof_args};
use super::shares::lendable;
use super::standings::Administer;
use super::threads::Said;
use super::*;

/// `contracts/authority.json`, read by nothing of the home's.
struct Rules(Value);

fn words(value: &Value) -> Vec<&str> {
    let items = value.as_array().into_iter().flatten();
    items.filter_map(Value::as_str).collect()
}

/// The word the file has for something a declaration is written with.
fn word_of(of: impl std::fmt::Debug) -> String {
    let mut word = String::new();
    for letter in format!("{of:?}").chars() {
        if letter.is_uppercase() && !word.is_empty() {
            word.push('_');
        }
        word.extend(letter.to_lowercase());
    }
    word
}

fn class(word: &Value) -> Class {
    serde_json::from_value(word.clone()).unwrap()
}

impl Rules {
    fn read() -> &'static Self {
        static READ: OnceLock<Rules> = OnceLock::new();
        READ.get_or_init(|| Self(serde_json::from_str(authority::WRITTEN).unwrap()))
    }

    /// The row of `table` whose `member` is `word`.
    fn row(&self, table: &str, member: &str, word: &str) -> &Value {
        let mut rows = self.0[table].as_array().unwrap().iter();
        let row = rows.find(|row| row[member] == word);
        row.unwrap_or_else(|| panic!("{table} has no row for {word}: add what is expected of it"))
    }

    /// The class a call is refused with at `step`.
    fn refused(&self, step: &str) -> Class {
        class(&self.0["refusals"][step])
    }

    /// The row of the confirmation table the operation `name` is under.
    fn signed_under(&self, name: &str) -> Option<&str> {
        let mut rows = self.0["fresh"].as_array().unwrap().iter();
        let holds = |row: &&Value| {
            let mut signed = row["operations"].as_array().unwrap().iter();
            signed.any(|it| it["name"] == name)
        };
        rows.find(holds)?["row"].as_str()
    }

    /// Where `on` takes `machine` from `state`. None where it moves nothing.
    fn moves(&self, machine: &str, state: &str, on: &str) -> Option<&str> {
        let mut moves = self.0["machines"][machine]["moves"].as_array()?.iter();
        moves.find(|it| it["from"] == state && it["on"] == on)?["to"].as_str()
    }

    /// Who gives back a standing that is suspended for `reason`.
    fn gives_back(&self, reason: &str) -> &str {
        let reasons = &self.0["machines"]["standing"]["suspended_by"];
        let mut reasons = reasons.as_array().unwrap().iter();
        let row = reasons.find(|it| it["reason"] == reason);
        row.and_then(|it| it["reenable"].as_str()).unwrap()
    }
}

/// What a declaration says of who may ask for an operation or a stream.
struct Declared {
    name: String,
    stream: bool,
    planes: Vec<String>,
    class: String,
    scope: String,
    effect: String,
    fresh: bool,
    recorded: bool,
    /// Whether it is a run of an entry, which is all a frame asks for.
    invokes: bool,
}

impl Declared {
    fn operation(decl: &OpDecl) -> Self {
        let of_an_entry = decl.resource.as_ref().is_some_and(|it| it.kind == "entry");
        Self {
            name: decl.name.to_string(),
            stream: false,
            planes: decl.planes.iter().map(word_of).collect(),
            class: word_of(decl.caller),
            scope: word_of(decl.scope),
            effect: word_of(decl.effect),
            fresh: decl.fresh.is_some(),
            recorded: decl.recorded,
            invokes: decl.effect == Effect::Execute && of_an_entry,
        }
    }

    fn stream(decl: &StreamDecl) -> Self {
        Self {
            name: decl.name.to_string(),
            stream: true,
            planes: decl.planes.iter().map(word_of).collect(),
            class: word_of(decl.caller),
            scope: word_of(decl.scope),
            effect: "read".to_owned(),
            fresh: false,
            recorded: true,
            invokes: false,
        }
    }
}

/// What a caller is that the tables decide on.
struct Who {
    called: &'static str,
    caller: Caller,
    /// As the file names the kinds: none for a standing that calls nothing
    /// by name.
    kind: Option<&'static str>,
    /// What it holds of the effects, for a standing.
    effects: Vec<Effect>,
    /// Whether it is somebody the home lets in, by something that acts.
    stands: bool,
    administers: bool,
    /// Whether they sit in the thread the calls name.
    sits: bool,
    /// Whether its attempt or its step is the one that is open.
    open: bool,
    /// Whether its session goes on.
    goes_on: bool,
    /// Whether it is a frame's own message, and what becomes of its asking.
    frame: Option<Framed>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Framed {
    /// It is open, and asks as its person.
    Open,
    /// It is a visit to someone else's, which runs nothing.
    Visit,
    Closed,
}

/// What a call comes to.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Comes {
    In,
    /// It waits for its person's signature.
    Asked,
    Refused(Class, &'static str, Stage),
}

/// Which thread a call names.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Of {
    None,
    /// The shared one, in which some sit.
    Shared,
    /// One that is not there.
    Nowhere,
}

/// What the tables say a call of `decl` comes to: each step of SECURITY.md
/// §4 in its order, up to the first that refuses.
fn expected(rules: &Rules, decl: &Declared, of: Of, reads: bool, who: &Who) -> Comes {
    let refused = |step, reason, stage| Comes::Refused(rules.refused(step), reason, stage);
    let caller = who.kind.map(|kind| rules.row("callers", "kind", kind));
    let plane = caller.map_or("external", |row| row["plane"].as_str().unwrap());
    if !decl.planes.iter().any(|it| it == plane) {
        return refused("known", "not_offered_here", Stage::Known);
    }
    if !reads {
        return refused("shaped", "arguments_malformed", Stage::Shaped);
    }
    let admits = caller.is_some_and(|row| words(&row["classes"]).contains(&&*decl.class));
    if !admits && who.kind == Some("anonymous") {
        return refused("who_nobody", "not_signed_in", Stage::Who);
    }
    if !admits {
        return refused("who", "caller_not_allowed", Stage::Who);
    }
    if !who.stands {
        return refused("whose", "not_signed_in", Stage::Whose);
    }
    if !who.goes_on {
        return refused("whose", "right_ended", Stage::Whose);
    }
    let scope = rules.row("scopes", "scope", &decl.scope);
    let has = match scope["needs"].as_str() {
        None => true,
        Some("administrator") => who.administers,
        Some("seat") => of == Of::Shared && who.sits,
        Some("seat_where_shared") => of == Of::None || of == Of::Shared && who.sits,
        Some(needs) => panic!("nothing is said of a scope that needs {needs}"),
    };
    if !has {
        return Comes::Refused(class(&scope["without"]), "not_found", Stage::Where);
    }
    if let Some(standing) = caller.and_then(|row| row["standing"].as_str()) {
        let ceiling = rules.row("ceilings", "standing", standing);
        let names = &ceiling[if decl.stream { "streams" } else { "operations" }];
        let named = names == "any" || words(names).contains(&&*decl.name);
        let may = named
            && words(&ceiling["effects"]).contains(&&*decl.effect)
            && who.effects.iter().any(|held| word_of(held) == decl.effect)
            && (ceiling["home"] == true || decl.scope != "home");
        if !may {
            return refused("may", "above_ceiling", Stage::May);
        }
    }
    // The file has no caller for a frame: that it asks for a run of what
    // its release declares, and for nothing else, is SECURITY.md §9's.
    match who.frame {
        Some(Framed::Closed) => {
            return Comes::Refused(Class::NotFound, "frame_not_found", Stage::May);
        }
        Some(Framed::Open) if decl.invokes => {}
        Some(Framed::Open | Framed::Visit) => {
            return refused("may", "not_a_frames_to_ask", Stage::May);
        }
        None => {}
    }
    // Nor has it a class for an attempt or a step whose fence is gone.
    if !who.open {
        return Comes::Refused(Class::Stale, "execution_superseded", Stage::Who);
    }
    if decl.fresh { Comes::Asked } else { Comes::In }
}

/// What a call came to, with the refusal itself where there is one.
fn came(outcome: &Result<(), GateRejection>) -> Comes {
    let Err(why) = outcome else {
        return Comes::In;
    };
    let refusal = why.refusal();
    if why.card().is_some() {
        assert_eq!(refusal.class, Rules::read().refused("fresh"));
        assert_eq!(refusal.stage, Stage::Fresh);
        return Comes::Asked;
    }
    // A reason is the home's own constant, and there are few.
    let known = [
        "above_ceiling",
        "arguments_malformed",
        "caller_not_allowed",
        "execution_superseded",
        "frame_not_found",
        "not_a_frames_to_ask",
        "not_found",
        "not_offered_here",
        "not_signed_in",
        "right_ended",
    ];
    let known = known.iter().find(|it| **it == refusal.reason.as_str());
    let reason = known.copied().unwrap_or("another reason");
    Comes::Refused(refusal.class, reason, refusal.stage)
}

/// What is done once a call is admitted and before its owner begins.
type Between = BoxFuture<'static, ()>;

fn nothing() -> Between {
    Box::pin(async {})
}

/// Whether the Gate lets something in, or how it refuses it.
type Decides = BoxFuture<'static, Result<(), GateRejection>>;

/// One operation as this home answers it.
struct Bound {
    name: OpName,
    admit: fn(Arc<Sanctum>, Caller, RawCall) -> Decides,
    call: fn(Arc<Sanctum>, Caller, RawCall, Between) -> BoxFuture<'static, Outcome>,
}

fn admits<O: Operation>(home: Arc<Sanctum>, caller: Caller, raw: RawCall) -> Decides {
    Box::pin(async move { home.gate().admit::<O>(&caller, raw).await.map(drop) })
}

macro_rules! bound {
    (@again $home:ident, $handlers:ident) => {{
        drop($home);
        sanctum::unrepeatable
    }};
    (@again $home:ident, $handlers:ident, $again:ident) => {
        move |call| -> BoxFuture<'static, _> {
            Box::pin(async move { $handlers::$again(&*$home, call).await })
        }
    };
    ($($op:ident: $handlers:ident::$first:ident $(/ $again:ident)?;)+) => {
        vec![$(Bound {
            name: $op::NAME,
            admit: admits::<$op>,
            call: |home, caller, raw, between| {
                Box::pin(async move {
                    let (first, again) = (home.clone(), home.clone());
                    let first = move |call| -> BoxFuture<'static, _> {
                        Box::pin(async move {
                            between.await;
                            $handlers::$first(&*first, call).await
                        })
                    };
                    let again = bound!(@again again, $handlers $(, $again)?);
                    home.gate().answer::<$op>(&caller, raw, first, again).await
                })
            },
        }),+]
    };
}

/// Every operation of this home's own, by the handler that answers it. An
/// operation that is declared and has no line here fails the walks by its
/// name.
fn answered() -> Vec<Bound> {
    bound! {
        AthanorErase: AthanorHandlers::erase / erase_repeat;
        AthanorGet: AthanorHandlers::get;
        ChannelList: ChannelHandlers::list;
        ChannelPair: ChannelHandlers::pair;
        ChannelRevoke: ChannelHandlers::revoke;
        ChannelUpdate: ChannelHandlers::update;
        DecisionList: DecisionHandlers::list;
        DoorAllow: DoorHandlers::allow;
        DoorDemote: DoorHandlers::demote;
        DoorDeny: DoorHandlers::deny;
        DoorList: DoorHandlers::list;
        DoorPromote: DoorHandlers::promote / promote_repeat;
        InvitationCreate: InvitationHandlers::create;
        InvitationRevoke: InvitationHandlers::revoke;
        KeyCreate: KeyHandlers::create;
        KeyList: KeyHandlers::list;
        KeyRevoke: KeyHandlers::revoke;
        PairingReadmit: PairingHandlers::readmit / readmit_repeat;
        PairingRemove: PairingHandlers::remove / remove_repeat;
        PairingSettle: PairingHandlers::settle / settle_repeat;
        PairingWaiting: PairingHandlers::waiting;
        SessionEnd: SessionHandlers::end;
        SessionList: SessionHandlers::list;
        SessionLock: SessionHandlers::lock;
        SessionUnlock: SessionHandlers::unlock;
        SettingsGet: SettingsHandlers::get;
        SettingsUpdate: SettingsHandlers::update;
        ShareAudience: ShareHandlers::audience / audience_repeat;
        ShareCreate: ShareHandlers::create / create_repeat;
        ShareList: ShareHandlers::list;
        ShareRevoke: ShareHandlers::revoke;
        SharedThreadAdd: SharedThreadHandlers::add;
        SharedThreadCreate: SharedThreadHandlers::create / create_repeat;
        SharedThreadPair: SharedThreadHandlers::pair / pair_repeat;
        SharedThreadPeople: SharedThreadHandlers::people;
        SharedThreadRemove: SharedThreadHandlers::remove;
        SharedThreadUpdate: SharedThreadHandlers::update;
        SystemAnswers: SystemHandlers::answers;
        SystemBroaden: SystemHandlers::broaden / broaden_repeat;
        SystemForget: SystemHandlers::forget;
        SystemReenable: SystemHandlers::reenable / reenable_repeat;
        SystemSettle: SystemHandlers::settle / settle_repeat;
        VaultAuthorize: VaultHandlers::authorize;
        VaultIntake: VaultHandlers::intake;
        VaultList: VaultHandlers::list;
        VaultPut: VaultHandlers::put / put_repeat;
        VaultRevoke: VaultHandlers::revoke;
        VaultUpdate: VaultHandlers::update;
    }
}

/// What a person has that a call can name: one of each.
#[derive(Clone)]
struct Things {
    /// Another for each.
    number: u64,
    /// A credential that may be shared, and a chat's bot.
    entry: EntryId,
    bot: EntryId,
    key: StandingId,
    channel: StandingId,
    /// A schedule that a restore suspended.
    suspended: StandingId,
    share: ShareId,
    /// A line that waits.
    card: CardId,
    /// A standing answer to an ask.
    answer: String,
    invitation: String,
    /// Where they sit, with `mate`.
    thread: SharedThreadId,
    mate: PersonId,
    /// Someone of the home and their account, and the account of someone who
    /// was removed from it.
    other: (PersonId, String),
    gone: String,
    /// The device each operation on one is asked of, for those it was made
    /// for (`Home::readies`).
    devices: BTreeMap<&'static str, Digest>,
}

/// The operations on a device, each with how the one it is done with stands.
const OF_A_DEVICE: [(&str, &str); 3] = [
    ("pairing.readmit", "removed"),
    ("pairing.remove", "admitted"),
    ("pairing.settle", "waiting"),
];

/// How the device the operation `name` is done with stands. None for one
/// that is done with no device.
fn device_for(name: &str) -> Option<(&'static str, &'static str)> {
    OF_A_DEVICE.into_iter().find(|(of, _)| *of == name)
}

/// The arguments of the operation `name`, about `of`.
fn args(name: &str, of: &Things) -> Value {
    let number = of.number;
    let entry = |id: EntryId, name: String| a_key(&name, "api_key", &id.to_string(), 1);
    match name {
        "athanor.erase" => json!({ "account": of.gone }),
        "athanor.get" | "channel.list" | "key.list" | "pairing.waiting" | "session.end"
        | "session.list" | "session.unlock" | "settings.get" | "share.list" | "system.answers"
        | "vault.intake" | "vault.list" => json!({}),
        "channel.pair" => json!({ "platform": "telegram", "bot": of.bot }),
        "channel.revoke" => json!({ "channel": of.channel }),
        "channel.update" => json!({ "channel": of.channel, "allow_once": true }),
        "decision.list" => json!({ "limit": 1 }),
        "door.allow" | "door.deny" | "door.demote" | "door.promote" => {
            json!({ "account": of.other.1 })
        }
        "door.list" => json!({ "show": "people" }),
        "invitation.create" => json!({ "label": format!("Guest {number}") }),
        "invitation.revoke" => json!({ "invitation": of.invitation }),
        "key.create" => json!({ "label": format!("Spare {number}"), "may": ["read"] }),
        "key.revoke" => json!({ "key": of.key }),
        "pairing.readmit" | "pairing.remove" => json!({ "device": of.devices[name] }),
        "pairing.settle" => json!({ "device": of.devices[name], "verdict": "refuse" }),
        // One that no device signed: `Home::asker` has one that was.
        "session.lock" => json!({ "proof": { "of": number } }),
        "settings.update" => json!({ "revision": 0, "caps": { "pairs_per_person": 900 } }),
        "share.audience" => json!({ "share": of.share, "audience": { "person": of.mate } }),
        "share.create" => json!({ "subject": of.entry, "audience": { "everyone": {} } }),
        "share.revoke" => json!({ "share": of.share }),
        "shared_thread.add" => json!({ "thread": of.thread, "person": of.other.0 }),
        "shared_thread.create" => json!({ "title": format!("Garden {number}") }),
        "shared_thread.pair" => json!({ "person": of.other.0 }),
        "shared_thread.people" => json!({ "thread": of.thread }),
        "shared_thread.remove" => json!({ "thread": of.thread, "person": of.mate }),
        "shared_thread.update" => {
            json!({ "thread": of.thread, "title": format!("Attic {number}") })
        }
        "system.broaden" | "system.forget" => json!({ "answer": of.answer }),
        "system.reenable" => json!({ "item": of.suspended }),
        "system.settle" => json!({ "card": of.card, "revision": 0, "verdict": "deny" }),
        "vault.authorize" => {
            let id = EntryId::mint(6, numbered(number));
            let mut asked = entry(id, format!("Account {number}"));
            let members = asked.as_object_mut().unwrap();
            for left_out in ["kind", "disclosable", "sealed"] {
                members.remove(left_out);
            }
            members.insert("provider".to_owned(), json!("example"));
            asked
        }
        "vault.put" => entry(EntryId::mint(5, numbered(number)), format!("New {number}")),
        "vault.revoke" => json!({ "entry": of.entry }),
        "vault.update" => json!({ "entry": of.entry, "name": format!("Renamed {number}") }),
        _ => panic!(
            "{name} is declared to this home and nothing is asked of it here: \
             give it a line in `answered` and its arguments in `args`"
        ),
    }
}

/// An operation or a stream of another crate's, declared as its catalog file
/// says: what a ceiling names and a plane offers that Sanctum owns none of.
macro_rules! elsewhere {
    ($($op:ident = $name:literal, $effect:ident, $scope:ident, $class:ident,
        [$($plane:ident),+], $resource:expr;)+) => {$(
        struct $op;

        impl Operation for $op {
            const NAME: OpName = OpName::declared($name);
            const DECL: &'static OpDecl = &{
                let planes = &[$(Plane::$plane),+];
                let mut decl = declared(Self::NAME, Effect::$effect, planes, $resource);
                decl.scope = ScopeClass::$scope;
                decl.caller = CallerClass::$class;
                decl
            };
            type Args = Somewhere;
            type Answer = ();

            fn thread(args: &Somewhere) -> Option<ThreadRef> {
                args.thread
            }
        }
    )+};
}
elsewhere! {
    Send = "message.send", Write, Thread, Any, [External], None;
    Stop = "thread.stop", Write, Athanor, Any, [External], None;
    Run = "run.start", Execute, Athanor, Any, [External, Turn], ENTRY;
    Show = "frame.open", Write, Thread, Person, [External], ENTRY;
}

const ENTRY: Option<Resource> = Some(Resource {
    arg: "entry",
    kind: "entry",
});

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Somewhere {
    #[serde(default)]
    thread: Option<ThreadRef>,
    #[serde(default)]
    #[allow(dead_code, reason = "the Gate reads it from the call as it came")]
    entry: Option<String>,
}

impl Bounded for Somewhere {
    fn check(&self) -> Result<(), OutOfBounds> {
        Ok(())
    }
}

/// What is said in a thread, as its owner streams it.
struct Told;

impl Stream for Told {
    const NAME: StreamName = StreamName::declared("thread.events");
    const DECL: &'static StreamDecl = &StreamDecl {
        name: Self::NAME,
        owner: "test",
        lane: StreamLane::Interactive,
        kind: StreamKind::Journal,
        replay_items: 0,
        planes: &[Plane::External],
        caller: CallerClass::Any,
        scope: ScopeClass::Thread,
        kernel_only: false,
    };
    type Subject = Somewhere;
    type Item = ();

    fn thread(subject: &Somewhere) -> Option<ThreadRef> {
        subject.thread
    }
}

/// What is asked of a home beside its own operations: another crate's, and
/// one of each kind its own have none of, on every plane.
fn beside() -> Vec<Bound> {
    macro_rules! admitted {
        ($($op:ident),+) => {
            vec![$(Bound {
                name: $op::NAME,
                admit: admits::<$op>,
                call: |home, caller, raw, _| {
                    Box::pin(async move { done::<$op>(home.gate(), &caller, raw).await })
                },
            }),+]
        };
    }
    admitted![Send, Stop, Run, Show, Probe, Administer]
}

/// The streams of a home, by what opens each.
type Opens = fn(Arc<Sanctum>, Caller, RawSubject) -> Decides;

fn streams() -> Vec<(StreamName, Opens)> {
    fn opens<S: Stream>(home: Arc<Sanctum>, caller: Caller, subject: RawSubject) -> Decides {
        Box::pin(async move {
            let opened = home.gate().open::<S>(&caller, subject).await;
            opened.map(drop).map_err(GateRejection::from)
        })
    }
    vec![
        (SystemCards::NAME, opens::<SystemCards>),
        (Said::NAME, opens::<Said>),
        (Told::NAME, opens::<Told>),
    ]
}

/// A home that has those beside its own.
fn a_home() -> Home {
    let apps = apps_of(|mut parts| {
        parts.catalog = std::mem::take(&mut parts.catalog)
            .with::<Send>()
            .with::<Stop>()
            .with::<Run>()
            .with::<Show>()
            .with::<Administer>()
            .with::<Remove>()
            .with_stream::<Said>()
            .with_stream::<Told>();
        LiveGate.sanctum(parts)
    });
    apps.home
}

/// What a catalog file says of `name`, line by line.
fn filed(file: &'static str, name: &str) -> BTreeMap<&'static str, &'static str> {
    let of_it = file
        .lines()
        .skip_while(|line| *line != format!("  {name}:"));
    let members = of_it.skip(1).take_while(|line| {
        let begins = line.starts_with("  ") && !line.starts_with("   ");
        !begins && !line.starts_with(|c: char| c.is_lowercase())
    });
    let members = members.filter_map(|line| line.strip_prefix("    ")?.split_once(": "));
    members.filter(|(name, _)| !name.starts_with(' ')).collect()
}

/// What stands here for another crate's is what its catalog file declares.
#[test]
fn what_is_of_another_crate_is_asked_as_its_catalog_file_declares_it() {
    let message = include_str!("../../../../contracts/catalog/message.yaml");
    let thread = include_str!("../../../../contracts/catalog/thread.yaml");
    let run = include_str!("../../../../contracts/catalog/run.yaml");
    let frame = include_str!("../../../../contracts/catalog/frame.yaml");
    let operation = |file, decl: &OpDecl| {
        let filed = filed(file, decl.name.as_str());
        let decl = Declared::operation(decl);
        let planes = format!("[{}]", decl.planes.join(", "));
        for (member, said) in [
            ("effect", &decl.effect),
            ("planes", &planes),
            ("caller", &decl.class),
            ("scope", &decl.scope),
            ("replay", &"keyed".to_owned()),
        ] {
            // A stop may be asked for again as often as anyone likes.
            let stop = decl.name == "thread.stop" && member == "replay";
            let said = if stop { "safe" } else { said };
            assert_eq!(filed.get(member), Some(&said), "{} {member}", decl.name);
        }
        let of = filed.get("resource") == Some(&"{ arg: entry, kind: entry }");
        assert_eq!(of, decl.name == "run.start" || decl.name == "frame.open");
        assert_eq!(filed.get("fresh"), None, "{}", decl.name);
        assert_eq!(filed.get("recorded"), Some(&"true"), "{}", decl.name);
    };
    operation(message, Send::DECL);
    operation(thread, Stop::DECL);
    operation(run, Run::DECL);
    operation(frame, Show::DECL);
    let told = filed(thread, "thread.events");
    let decl = Declared::stream(Told::DECL);
    let planes = format!("[{}]", decl.planes.join(", "));
    for (member, said) in [
        ("planes", &planes),
        ("caller", &decl.class),
        ("scope", &decl.scope),
    ] {
        assert_eq!(told.get(member), Some(&&**said), "{member}");
    }
}

impl Home {
    /// Another session of `person`, whom the home knows, at the test's
    /// address.
    pub(super) async fn session_of(&self, person: PersonId) -> Caller {
        let caller = signed_in(person).0.into();
        known(&self.sanctum, &[&caller]).await;
        caller
    }

    /// Signs out of `caller`'s session, which `session_of` made: its token
    /// is its own id.
    async fn signs_out(&self, caller: &Caller) {
        let token = Secret::new(caller.session().unwrap().id().to_string());
        let people = self.sanctum.people();
        people.sign_out(&token, ORIGIN).await.unwrap();
    }

    /// Makes the call `name`, and does `between` once it is admitted.
    async fn asks_between(
        &self,
        caller: &Caller,
        name: &str,
        raw: RawCall,
        between: Between,
    ) -> Outcome {
        let all = answered();
        let bound = all.iter().find(|it| it.name.as_str() == name);
        let bound = bound.unwrap_or_else(|| panic!("{name} has no line in `answered`"));
        // No walk here is about how often: each call is the minute's first.
        testing::unhurried(&self.sanctum).await;
        (bound.call)(self.sanctum.clone(), caller.clone(), raw, between).await
    }

    pub(super) async fn asks(&self, caller: &Caller, name: &str, raw: RawCall) -> Outcome {
        self.asks_between(caller, name, raw, nothing()).await
    }

    /// The home has a client at the provider an account is authorized at,
    /// which its administrator stores once.
    async fn keeps_a_client(&self, admin: &Caller) {
        const CLIENT: &str = "ent_01a09fee-045b-770b-b745-a62792bb8701";
        let one = raw(json!({ "entry": CLIENT }));
        if self.asks(admin, "vault.list", one).await.is_ok() {
            return;
        }
        let mut client = a_key("Example app", "oauth_client", CLIENT, 1);
        client["destination"]["hosts"] = json!(["id.example"]);
        client["provider"] = json!("example");
        client["client"] = json!({
            "id": "client-1",
            "sign_in_url": "https://id.example/authorize",
            "exchange_url": "https://id.example/token",
        });
        self.stores(admin, client).await;
    }

    /// One of each thing for `caller`, whose call `admin` helps with where
    /// it takes an administrator.
    async fn things(&self, admin: &Caller, caller: &Caller, number: u64) -> Things {
        self.keeps_a_client(admin).await;
        let (home, person) = (&self.sanctum, person_of(caller));
        let [entry, bot] = [1, 2].map(|ms| EntryId::mint(ms, numbered(number)));
        let kept =
            |name: &str, id: EntryId| lendable(&format!("{name} {number}"), &id.to_string(), 1);
        testing::store(home, person, CredentialKind::ApiKey, kept("Key", entry)).await;
        testing::store(home, person, CredentialKind::Chat, kept("Bot", bot)).await;
        let made = |kind, nth, effects: &[Effect]| Made {
            number: 1_000_000 + 2 * number + nth,
            kind,
            effects: effects.to_vec(),
            suspended: None,
            revoked: false,
        };
        let key = made(StandingKind::Key, 0, &[Effect::Read]);
        let key = stands(home, person, bot, key).await;
        let channel = made(StandingKind::Channel, 1, &[Effect::Read, Effect::Write]);
        let channel = stands(home, person, bot, channel).await;
        let suspended = Made {
            number: 3_000_000 + number,
            suspended: Some("restore"),
            ..made(StandingKind::Schedule, 0, &[])
        };
        let suspended = stands(home, person, bot, suspended).await;

        let (mate, _) = lodger(home, 3 * number, false).await;
        let other = lodger(home, 3 * number + 1, false).await;
        let (left, gone) = lodger(home, 3 * number + 2, false).await;
        let denied = json!({ "account": gone });
        answer(self.asks(admin, "door.deny", raw(denied)).await);
        // What they left has been kept as long as a home keeps it.
        testing::archived_since(home, left, 0).await;
        let guest = raw(json!({ "label": format!("Guest of {number}") }));
        let invited = answer(self.asks(admin, "invitation.create", guest).await);

        let thread = SharedThreadId::mint(1, numbered(number));
        testing::seat(home, thread, person).await;
        testing::seat(home, thread, mate).await;
        let everyone = json!({ "everyone": {} });
        let share = self.lends(person, TINCTURE, everyone).await;

        let run = RunId::mint(1, numbered(number));
        let code = format!("code {number}");
        let card = asked_card(self.checks(http(run, person, 1, &code)).await);
        let action = format!("act {number}");
        let kind = LineKind::Ask {
            action: action.clone(),
            summary: action.clone(),
            payload: action.clone(),
        };
        let line = http(run, person, 2, &code);
        let ask = asked_card(self.checks(Line { kind, ..line }).await);
        let always = json!({ "card": ask, "revision": 0, "verdict": "allow_always" });
        answer(self.settle(caller, raw(always)).await);
        let given = answer(self.asks(caller, "system.answers", raw(json!({}))).await);
        let mut given = given["answers"]["answers"].as_array().unwrap().iter();
        let given = given.find(|it| it["about"] == action).unwrap();
        Things {
            number,
            entry,
            bot,
            key,
            channel,
            suspended,
            share,
            card,
            answer: given["answer"].as_str().unwrap().to_owned(),
            invitation: invited["invited"]["invitation"]
                .as_str()
                .unwrap()
                .to_owned(),
            thread,
            mate,
            other,
            gone,
            devices: BTreeMap::new(),
        }
    }

    /// Has the operation `name`, where it is one on a device, asked of a
    /// device of `caller`'s that stands as it takes. One of `me`, who is
    /// Alice, is listed by her account's log and came here as any does.
    /// Nobody else signs here, so theirs is in the rows alone.
    async fn readies(&self, me: &Caller, caller: &Caller, name: &str, things: &mut Things) {
        let Some((name, stands)) = device_for(name) else {
            return;
        };
        let person = person_of(caller);
        let device = if person == person_of(me) {
            testing::unhurried(&self.sanctum).await;
            let device = self.adds_device(alice(), "alice-recovery");
            match stands {
                "admitted" => drop(self.lets_device_in(caller, &device).await),
                _ => drop(self.waits(&device).await),
            }
            if stands == "removed" {
                answer(self.settles(caller, &device, "refuse").await);
            }
            device
        } else {
            let number = 1_000 * things.number + things.devices.len() as u64;
            let device = alice().at_device(number);
            testing::has_device(&self.sanctum, person, &device, stands).await;
            device
        };
        things.devices.insert(name, device.device_kid());
    }

    /// The same as `things`, with the device `name` is asked of.
    async fn things_for(&self, me: &Caller, caller: &Caller, name: &str, number: u64) -> Things {
        let mut things = self.things(me, caller, number).await;
        self.readies(me, caller, name, &mut things).await;
        things
    }

    /// Who makes the call `name` where it is done for `me`, who is Alice, and
    /// what they make it with: a device of hers locks and unlocks, and a
    /// session of its own is ended.
    async fn asker(&self, me: &Caller, name: &str, things: &Things) -> (Caller, Value) {
        let args = args(name, things);
        match name {
            "session.end" => (self.signs_in(&alice()).await.unwrap().0, args),
            "session.lock" | "session.unlock" => {
                testing::unhurried(&self.sanctum).await;
                let hers = self.adds_device(alice(), "alice-recovery");
                let device = device_of(&self.lets_device_in(me, &hers).await);
                if name == "session.unlock" {
                    return (device, args);
                }
                let unlocked = self.unlocks(&device, &hers).await;
                (device, proof_args(&unlocked.lock))
            }
            _ => (me.clone(), args),
        }
    }

    /// Opens a frame of the test's tincture as `caller`, on `thread` or by
    /// `share` where one is named, and answers it as who asks.
    async fn framed(
        &self,
        caller: &Caller,
        thread: Option<SharedThreadId>,
        share: Option<ShareId>,
    ) -> (FrameId, Caller) {
        let gate = self.sanctum.gate();
        let call = gate.admit::<Probe>(caller, raw(json!({}))).await.unwrap();
        let session = call.session().unwrap().clone();
        let (home, held) = (self.sanctum.clone(), session.clone());
        let opened = self.sanctum.store().write(Lane::Normal, move |tx| {
            let (grant, frames) = (call.enter(tx)?, home.frames());
            let frame = NewFrame {
                entry: EntryRef::parse(TINCTURE).unwrap(),
                manifest: manifest(),
                binding: thread.map_or(FrameBinding::Tincture, FrameBinding::Shared),
            };
            match (thread, share) {
                (Some(thread), _) => {
                    let seat = call.seat(tx, thread)?;
                    frames.open_seated(tx, &grant, &seat, &held, frame)
                }
                (None, Some(share)) => {
                    let used = home.shares().enter(tx, call.person(), share)?;
                    frames.visit(tx, &used, &held, frame)
                }
                (None, None) => frames.open(tx, &grant, &held, frame),
            }
        });
        let frame = opened.await.unwrap();
        let asks = self.sanctum.frames().caller(&session, frame).await;
        (frame, asks.unwrap())
    }
}

/// The accounts whose keys sign here, made once: making one is most of what
/// a signature costs.
struct Signer(Account);

impl Signer {
    /// Has the account's passkey sign `card`, and settles it so.
    async fn signs(&self, home: &Home, caller: &Caller, card: CardId) {
        let shown = home.card(caller, card).await;
        let signed = self.0.passkey_signs(shown.signing.as_deref().unwrap());
        let args = json!({
            "card": card, "revision": shown.revision, "verdict": "sign", "signed": signed,
        });
        answer(home.settle(caller, raw(args)).await);
    }
}

/// Bob, let in by an invitation of `admin`'s as anyone is.
async fn bob_joins(home: &Home, admin: &Caller) -> Caller {
    let guest = raw(json!({ "label": "Bob" }));
    let invited = answer(home.asks(admin, "invitation.create", guest).await);
    let code = invited["invited"]["code"].as_str().unwrap().to_owned();
    let people = home.sanctum.people();
    let asked = people.challenge(ORIGIN).await.unwrap();
    let signed = SignInAnswer {
        signed: bob().passkey_signs(&asked.request),
        origin: ORIGIN.to_owned(),
        ingress: Ingress::Loopback,
    };
    let opened = people.join(signed, &Secret::new(code)).await.unwrap();
    let caller = people.session(&opened.token, ORIGIN, Ingress::Loopback);
    caller.await.unwrap().into()
}

/// Everyone who calls a home, one of each kind in each state it can be in.
/// Whoever sits in `thread` is told of, and `admin` does not, though they
/// administer the home.
async fn callers(home: &Home, thread: SharedThreadId) -> Vec<Who> {
    const EVERYTHING: [Effect; 5] = authority::EFFECTS;
    let sanctum = &home.sanctum;
    let (admin, token) = home.signs_in(&alice()).await.unwrap();
    let people = sanctum.people();
    let proxied = people.session(&token, ORIGIN, Ingress::Proxy);
    let proxied: Caller = proxied.await.unwrap().into();
    // Each device is let in by its person, and is connected.
    let laptop = bob_and_device();
    home.directory.serve(&laptop.identifier, laptop.log.clone());
    let member = bob_joins(home, &admin).await;
    let tablet = home.adds_device(bob(), "bob-recovery");
    let phone = home.adds_device(bob(), "bob-recovery");
    let hers = device_of(&home.lets_device_in(&admin, &alice()).await);
    let theirs = device_of(&home.lets_device_in(&member, &laptop).await);
    let removed = device_of(&home.lets_device_in(&member, &tablet).await);
    home.removes_device(&member, &tablet).await;
    let closed = home.lets_device_in(&member, &phone).await;
    sanctum.devices().closed(&closed.caller).await.unwrap();
    let (a, b) = (person_of(&admin), person_of(&member));
    testing::seat(sanctum, thread, b).await;
    let person = |called, caller, kind| Who {
        called,
        caller,
        kind: Some(kind),
        effects: Vec::new(),
        stands: true,
        administers: false,
        sits: false,
        open: true,
        goes_on: true,
        frame: None,
    };
    let mut all = Vec::new();
    let mut who = |who: Who| all.push(who);
    for (called, ingress) in [
        ("nobody, on this machine", Ingress::Loopback),
        ("nobody, by a proxy", Ingress::Proxy),
    ] {
        who(person(called, Caller::Anonymous(ingress), "anonymous"));
    }
    for (called, caller, kind) in [
        ("the administrator", admin.clone(), "session"),
        ("the administrator, by a proxy", proxied, "session"),
        ("their device", hers, "device"),
    ] {
        who(Who {
            administers: true,
            ..person(called, caller, kind)
        });
    }
    for (called, caller, kind) in [
        ("a member", member.clone(), "session"),
        ("a member's device", theirs, "device"),
    ] {
        who(Who {
            sits: true,
            ..person(called, caller, kind)
        });
    }
    for (called, caller) in [
        ("a device that was removed", removed),
        ("a device whose channel closed", device_of(&closed)),
    ] {
        who(Who {
            sits: true,
            goes_on: false,
            ..person(called, caller, "device")
        });
    }
    let (third, _) = lodger(sanctum, 1_001, false).await;
    who(person("a third", home.session_of(third).await, "session"));
    let over = home.session_of(a).await;
    home.signs_out(&over).await;
    who(Who {
        administers: true,
        goes_on: false,
        ..person("a session that was signed out of", over, "session")
    });

    // Whoever has no place here any more, each in the thread as it was.
    for (number, called, by_device) in [
        (1_002, "someone who was removed", "a device of theirs"),
        (1_003, "someone whose athanor is archived", "their device"),
        (1_004, "someone who is being erased", "the device of one"),
    ] {
        let (gone, account) = lodger(sanctum, number, false).await;
        testing::seat(sanctum, thread, gone).await;
        let session = home.session_of(gone).await;
        let device = alice().at_device(number);
        let device = testing::has_device(sanctum, gone, &device, "admitted").await;
        if number == 1_003 {
            testing::archive(sanctum, gone).await;
        } else {
            let denied = raw(json!({ "account": account }));
            answer(home.asks(&admin, "door.deny", denied).await);
        }
        if number == 1_004 {
            testing::archived_since(sanctum, gone, 0).await;
            let erased = json!({ "account": account });
            let card = asked(
                home.asks(&admin, "athanor.erase", raw(erased.clone()))
                    .await,
            );
            Signer(alice()).signs(home, &admin, card).await;
            answer(home.asks(&admin, "athanor.erase", with(card, erased)).await);
        }
        for (called, caller, kind) in [(called, session, "session"), (by_device, device, "device")]
        {
            who(Who {
                stands: false,
                sits: true,
                ..person(called, caller, kind)
            });
        }
        if number == 1_002 {
            let key = made(1, StandingKind::Key, &EVERYTHING, None);
            let key = stands(sanctum, gone, EntryId::parse(BOT).unwrap(), key).await;
            who(Who {
                effects: EVERYTHING.to_vec(),
                stands: false,
                sits: true,
                ..person("their key", testing::channel(key, gone), "key")
            });
        }
    }

    // What acts for someone who is not there.
    let bot = EntryId::parse(BOT).unwrap();
    let mut number = 1;
    let mut acts = async |of, kind, effects: &[Effect], suspended| {
        number += 1;
        let made = made(number, kind, effects, suspended);
        testing::channel(stands(sanctum, of, bot, made).await, of)
    };
    let everything = EVERYTHING.as_slice();
    let chats = [Effect::Read, Effect::Write];
    who(Who {
        effects: everything.to_vec(),
        administers: true,
        ..person(
            "the administrator's key",
            acts(a, StandingKind::Key, everything, None).await,
            "key",
        )
    });
    for (called, effects) in [
        ("a member's key", everything),
        ("a key that reads", &[Effect::Read]),
        ("a key that writes", &[Effect::Write]),
        ("a key that runs", &[Effect::Execute]),
        ("a key that deletes", &[Effect::Destructive]),
        ("a key that reaches out", &[Effect::External]),
    ] {
        who(Who {
            effects: effects.to_vec(),
            sits: true,
            ..person(
                called,
                acts(b, StandingKind::Key, effects, None).await,
                "key",
            )
        });
    }
    who(Who {
        effects: chats.to_vec(),
        sits: true,
        ..person(
            "a chat",
            acts(b, StandingKind::Channel, &chats, None).await,
            "channel",
        )
    });
    for (called, kind, effects, reason) in [
        ("a paused key", StandingKind::Key, everything, "paused"),
        (
            "a key of before a restore",
            StandingKind::Key,
            everything,
            "restore",
        ),
        (
            "a denied person's key",
            StandingKind::Key,
            everything,
            "person_denied",
        ),
        (
            "a key of an archive",
            StandingKind::Key,
            everything,
            "athanor_archived",
        ),
        (
            "a chat that sent no code",
            StandingKind::Channel,
            &chats,
            "unpaired",
        ),
        ("a paused chat", StandingKind::Channel, &chats, "paused"),
        (
            "a chat of before a restore",
            StandingKind::Channel,
            &chats,
            "restore",
        ),
    ] {
        let kinds = word_of(kind);
        let kinds = ["key", "channel"].into_iter().find(|it| *it == kinds);
        who(Who {
            effects: effects.to_vec(),
            stands: false,
            sits: true,
            ..person(
                called,
                acts(b, kind, effects, Some(reason)).await,
                kinds.unwrap(),
            )
        });
    }
    let mut ended = async |called, kind, word| {
        let caller = acts(b, kind, everything, None).await;
        testing::stop(sanctum, caller.standing().unwrap(), true).await;
        Who {
            effects: everything.to_vec(),
            stands: false,
            sits: true,
            ..person(called, caller, word)
        }
    };
    who(ended("a key that was ended", StandingKind::Key, "key").await);
    who(ended("a chat that was ended", StandingKind::Channel, "channel").await);
    let revoked = ended("a schedule that was ended", StandingKind::Schedule, "key").await;
    let revoked = revoked.caller.standing().unwrap();
    // They call nothing by name, whatever they were made with.
    for (called, kind) in [
        ("a schedule", StandingKind::Schedule),
        ("a webhook", StandingKind::Webhook),
        ("a feed", StandingKind::Feed),
    ] {
        let caller = acts(b, kind, everything, None).await;
        who(Who {
            kind: None,
            effects: everything.to_vec(),
            sits: true,
            ..person(called, caller, "key")
        });
    }

    // Runs and steps: open, taken over, over, and started by what acts no
    // more or acts still.
    let (gone, _) = lodger(sanctum, 1_005, false).await;
    testing::deny(sanctum, gone).await;
    let acting = acts(b, StandingKind::Channel, &chats, None)
        .await
        .standing();
    for (nth, called, of, fence, via, stands, open) in [
        (1, "that is open", b, 1, None, true, true),
        (1, "that was taken over", b, 2, None, true, false),
        (2, "that is over", b, 1, None, true, false),
        (3, "of a chat", b, 1, acting, true, true),
        (
            4,
            "of a schedule that ended",
            b,
            1,
            Some(revoked),
            false,
            true,
        ),
        (5, "of someone who was removed", gone, 1, None, false, true),
    ] {
        let (run, turn) = (RunId::mint(2, [nth; 10]), TurnId::mint(2, [nth; 10]));
        if open {
            home.open.runs.lock().unwrap().insert((run, 1));
            home.open.turns.lock().unwrap().insert((turn, 1));
        }
        let fence = Generation::new(fence).unwrap();
        for (kind, caller) in [
            ("run", Caller::Run(RunClaim::new(run, fence, of, via))),
            ("turn", Caller::Turn(TurnClaim::new(turn, fence, of, via))),
        ] {
            who(Who {
                stands,
                open,
                sits: true,
                ..person(called, caller, kind)
            });
        }
    }

    // Frames, by each right that opens one, and one that was closed.
    let by_person = home.lends(a, TINCTURE, json!({ "person": b })).await;
    let by_seat = SharedThreadId::mint(1, numbered(9_001));
    for seated in [a, b] {
        testing::seat(sanctum, by_seat, seated).await;
    }
    let by_seat = home.lends(a, TINCTURE, json!({ "thread": by_seat })).await;
    let by_all = home.lends(a, TINCTURE, json!({ "everyone": {} })).await;
    for (called, on, share, frame) in [
        ("a frame", None, None, Framed::Open),
        ("a frame of the thread", Some(thread), None, Framed::Open),
        (
            "a visit shared with them",
            None,
            Some(by_person),
            Framed::Visit,
        ),
        (
            "a visit shared with a thread",
            None,
            Some(by_seat),
            Framed::Visit,
        ),
        ("a visit shared with all", None, Some(by_all), Framed::Visit),
        ("a frame that was closed", None, None, Framed::Closed),
    ] {
        let (id, asks) = home.framed(&member, on, share).await;
        if frame == Framed::Closed {
            let (frames, session) = (sanctum.frames(), member.session().unwrap().clone());
            let closed = move |tx: &arca::WriteTx<'_>| frames.revoke(tx, &session, id);
            sanctum.store().write(Lane::Normal, closed).await.unwrap();
        }
        who(Who {
            sits: true,
            frame: Some(frame),
            ..person(called, asks, "session")
        });
    }
    all
}

fn made(
    number: u64,
    kind: StandingKind,
    effects: &[Effect],
    suspended: Option<&'static str>,
) -> Made {
    Made {
        number,
        kind,
        effects: effects.to_vec(),
        suspended,
        revoked: false,
    }
}

/// `args` with `thread` as the one they name, where that is said.
fn naming(args: &Value, thread: Option<SharedThreadId>) -> Value {
    let mut args = args.clone();
    if let Some(thread) = thread {
        args["thread"] = json!(thread);
    }
    args
}

/// Every text of `value` that is long enough to be looked for, but for the
/// ids a decision says itself: who acts, and in which shared thread.
fn texts(value: &Value, into: &mut BTreeSet<String>) {
    match value {
        Value::String(text) => {
            let acts = ["usr_", "std_", "sth_"].iter();
            if text.len() >= 8 && !acts.clone().any(|id| text.starts_with(id)) {
                into.insert(text.clone());
            }
        }
        Value::Array(items) => items.iter().for_each(|it| texts(it, into)),
        Value::Object(members) => members.values().for_each(|it| texts(it, into)),
        Value::Null | Value::Bool(_) | Value::Number(_) => {}
    }
}

/// How a call is made: an operation's, or a subscription to a stream.
enum Asks {
    Call(Bound),
    Open(Opens),
}

/// Everything a home offers that somebody can be asked about here, with the
/// arguments it is asked with. One nothing is said of fails by its name.
fn offered(home: &Home) -> Vec<(Declared, Asks)> {
    let catalog = home.sanctum.gate().catalog();
    let mut known: Vec<_> = answered().into_iter().chain(beside()).collect();
    let mut opens = streams();
    let mut offered = Vec::new();
    for decl in catalog.operations() {
        let at = known.iter().position(|it| it.name == decl.name);
        match at {
            Some(at) => {
                let bound = known.swap_remove(at);
                offered.push((Declared::operation(decl), Asks::Call(bound)));
            }
            // What the frames' tests declare for themselves.
            None if decl.name.as_str().starts_with("test.") => {}
            None => panic!(
                "{} is declared to this home and nobody asks for it here: \
                 give it a line in `answered` and its arguments in `args`",
                decl.name
            ),
        }
    }
    for decl in catalog.streams() {
        let at = opens.iter().position(|(name, _)| *name == decl.name);
        let at = at.unwrap_or_else(|| {
            panic!(
                "{} is a stream nobody opens here: add it to `streams`",
                decl.name
            )
        });
        offered.push((Declared::stream(decl), Asks::Open(opens.swap_remove(at).1)));
    }
    assert!(known.is_empty() && opens.is_empty(), "the catalog has each");
    offered
}

/// Every operation and stream, as every caller, naming the thread some sit
/// in, one that is not there and none: each is let in, waits for a signature
/// or is refused as the tables say, and that is what is written down of
/// somebody's, whole, with nothing of what was asked.
#[tokio::test]
async fn every_call_comes_to_what_the_tables_say_and_is_written_down_so() {
    let (home, rules) = (a_home(), Rules::read());
    let sanctum = &home.sanctum;
    let thread = SharedThreadId::mint(1, numbered(9_000));
    let missing = SharedThreadId::mint(1, numbered(9_999));
    let everyone = callers(&home, thread).await;
    let find = |called: &str| everyone.iter().find(|it| it.called == called).unwrap();
    let admin = &find("the administrator").caller;
    // Whoever is asked to sign is asked about what is theirs.
    let mut own = BTreeMap::new();
    let signers = ["the administrator", "a member", "a third"];
    for (number, called) in (1..).zip(signers) {
        let caller = &find(called).caller;
        let mut things = home.things(admin, caller, number).await;
        for (name, _) in OF_A_DEVICE {
            home.readies(admin, caller, name, &mut things).await;
        }
        own.insert(person_of(caller), things);
    }
    let of_the_member = person_of(&find("a member").caller);

    let before = last_decision(sanctum).await;
    let (mut wrong, mut written) = (Vec::new(), Vec::new());
    let (mut said, mut texted) = (BTreeMap::new(), BTreeSet::new());
    let mut waits: BTreeMap<(PersonId, String), BTreeSet<CardId>> = BTreeMap::new();
    let mut cells = 0;
    for (decl, asks) in offered(&home) {
        let named: &[Of] = match &*decl.scope {
            "shared" => &[Of::Shared, Of::Nowhere],
            "thread" => &[Of::None, Of::Shared, Of::Nowhere],
            _ => &[Of::None],
        };
        let calls = named.iter().map(|of| (*of, true));
        for (of, reads) in calls.chain([(named[0], false)]) {
            for who in &everyone {
                // What does not read is refused before anything is asked of
                // whoever sent it: one of each plane shows it.
                let few = ["anonymous", "session", "key", "turn"];
                let one = who.kind.is_some_and(|kind| few.contains(&kind));
                if !reads && !(one && who.stands && who.open) {
                    continue;
                }
                let person = who.caller.person().filter(|it| own.contains_key(it));
                let things = &own[&person.unwrap_or(of_the_member)];
                let asked_of = match (&asks, &*decl.name) {
                    (_, "run.start" | "frame.open") => json!({ "entry": REAGENT }),
                    (Asks::Call(_), name)
                        if !beside().iter().any(|it| it.name.as_str() == name) =>
                    {
                        args(name, things)
                    }
                    _ => json!({}),
                };
                let on = match of {
                    Of::None => None,
                    Of::Shared => Some(thread),
                    Of::Nowhere => Some(missing),
                };
                let mut asked_of = naming(&asked_of, on);
                if !reads {
                    asked_of["x_unknown"] = json!(1);
                }
                let should = expected(rules, &decl, of, reads, who);
                texts(&asked_of, &mut texted);
                let text = serde_json::value::to_raw_value(&asked_of).unwrap();
                let (bytes, read) = (text.get().len(), prima::json::read(text.get().as_bytes()));
                let caller = who.caller.clone();
                let outcome = match &asks {
                    Asks::Call(bound) => (bound.admit)(sanctum.clone(), caller, raw(asked_of)),
                    Asks::Open(open) => open(sanctum.clone(), caller, RawSubject(text.into())),
                };
                let outcome = outcome.await;
                cells += 1;
                let comes = came(&outcome);
                if comes != should {
                    let on = format!("{} of {of:?}, reads {reads}, as {}", decl.name, who.called);
                    wrong.push(format!("{on}: {should:?}, and it came to {outcome:?}"));
                }
                // The refusal of one reason at one step is one value, whoever
                // is told it and of whatever.
                let refusal = outcome.as_ref().err().map(|why| why.refusal().clone());
                if let Some(why) = &refusal {
                    let of_reason = format!("{} at {:?}", why.reason.as_str(), why.stage);
                    let first = said.entry(of_reason).or_insert_with(|| why.clone());
                    assert_eq!(first, why, "{} as {}", decl.name, who.called);
                }
                if let (Some(card), Some(person)) =
                    (outcome.as_ref().err().and_then(GateRejection::card), person)
                {
                    let of_call = waits.entry((person, decl.name.clone())).or_default();
                    of_call.insert(card);
                }
                // Nobody's call is written down nowhere.
                let somebody = who.caller.person();
                if let Some(person) = somebody.filter(|_| refusal.is_some() || decl.recorded) {
                    let early = [Stage::Known, Stage::Shaped];
                    let met = refusal
                        .as_ref()
                        .is_none_or(|why| !early.contains(&why.stage));
                    written.push(Decision {
                        person,
                        actor: who.caller.actor(),
                        named: decl.name.clone(),
                        stream: decl.stream,
                        scope: on.filter(|_| met).map(|thread| thread.to_string()),
                        digest: Digest::of_json(&read.unwrap()).unwrap(),
                        bytes: bytes as u64,
                        idem: None,
                        admitted: refusal.is_none(),
                        // A call that was let in is its owner's to end, and
                        // nobody answered it here.
                        ended: refusal.is_some() || decl.stream,
                        refusal,
                    });
                }
            }
        }
    }
    assert!(wrong.is_empty(), "{} of {cells}: {wrong:#?}", wrong.len());
    assert!(cells > 4_000, "{cells}");

    let now = decisions(sanctum, before).await;
    let differs = now.iter().zip(&written).find(|(is, should)| is != should);
    assert_eq!(differs, None);
    assert_eq!(now.len(), written.len());
    let now = format!("{now:?}");
    assert!(texted.len() > 40);
    for text in texted {
        assert!(!now.contains(&text), "a decision says {text}");
    }

    // One card waits for each change that was asked for, however often it
    // was and from wherever its person asked, under the row the tables give
    // it.
    for called in signers {
        let caller = &find(called).caller;
        let person = person_of(caller);
        let mut confirmed = BTreeMap::new();
        for card in home.waiting(caller).await {
            if card.kind == CardKind::FreshConfirmation {
                let record = record_of(&card);
                assert_eq!(record.person, person);
                let row = rules.signed_under(record.operation.as_str());
                assert_eq!(row, Some(&*record.action), "{}", record.operation);
                let named = (person, record.operation.to_string());
                confirmed.insert(named, BTreeSet::from([card.card]));
            }
        }
        let theirs = waits.iter().filter(|((of, _), _)| *of == person);
        let theirs: BTreeMap<_, _> = theirs.map(|(of, it)| (of.clone(), it.clone())).collect();
        assert_eq!(confirmed, theirs, "{called}");
        assert!(theirs.len() >= 5, "{called}");
    }
}

/// What its person signs of `card`.
fn record_of(card: &Card) -> Record {
    let request = testing::request(card.signing.as_deref().unwrap());
    match request.purpose {
        Purpose::Confirm {
            record: Some(record),
            ..
        } => *record,
        Purpose::Confirm { record: None, .. } | Purpose::SignIn => panic!("it is of no change"),
    }
}

/// The class, the reason and the step a call's outcome refuses it with.
fn why_not(outcome: &Outcome) -> Option<(Class, String, Stage)> {
    let refusal = outcome.as_ref().err()?.refusal();
    Some((
        refusal.class,
        refusal.reason.as_str().to_owned(),
        refusal.stage,
    ))
}

/// The operations this home answers, as their catalog file declares each.
fn each(home: &Home) -> Vec<&'static OpDecl> {
    let own = sanctum::ops::declare(Catalog::default());
    let own: Vec<_> = own.operations().collect();
    for decl in &own {
        let bound = answered().iter().any(|it| it.name == decl.name);
        assert!(bound, "{} has no line in `answered`", decl.name);
    }
    let catalog = home.sanctum.gate().catalog();
    assert!(own.iter().all(|it| catalog.operation(&it.name).is_some()));
    own
}

impl Home {
    /// Has the teller answer the one job `name` hands it, where it hands it
    /// any.
    fn helps(&self, name: &str) {
        // What an earlier call was refused before it asked the teller is
        // no answer to this one.
        self.teller.forgets();
        let answer = match name {
            "vault.put" => Answer::Sealed {
                envelope: Envelope(SEALED.to_owned()),
            },
            "vault.authorize" => Answer::Begun {
                attempt: Envelope("an attempt".to_owned()),
                challenge: "c".repeat(43),
            },
            "vault.intake" => Answer::Hello {
                v: VERSION.to_owned(),
                floor: None,
                intake: IntakeKey {
                    kid: "intake-1".to_owned(),
                    public_key: "p".repeat(87),
                },
            },
            _ => return,
        };
        let _ = self.teller.clone().answers(Ok(answer));
    }

    /// Asks for `name` as its person, who signs for it where the tables have
    /// it signed for. It answers the card.
    async fn signed_for(
        &self,
        signer: &Signer,
        caller: &Caller,
        name: &str,
        args: &Value,
    ) -> Option<CardId> {
        Rules::read().signed_under(name)?;
        let card = asked(self.asks(caller, name, raw(args.clone())).await);
        signer.signs(self, caller, card).await;
        Some(card)
    }
}

fn under(key: &str, card: Option<CardId>, args: &Value) -> RawCall {
    RawCall {
        idem: Some(key.to_owned()),
        confirmation: card,
        ..raw(args.clone())
    }
}

/// Every operation, done for its person: what is signed for is done under
/// the signature that is for it and under no other's, and once. Its key is
/// what its declaration says of it: a call that is safe to make again is made
/// again, one that is keyed is answered what it was and done once, and one
/// that is never made again is not.
#[tokio::test]
async fn every_operation_is_done_once_by_its_key_and_by_its_signature() {
    let (home, signer) = (a_home(), Signer(alice()));
    let sanctum = &home.sanctum;
    let me = home.alice().await;
    let (visitor, _) = lodger(sanctum, 1_000, false).await;
    let visitor = home.session_of(visitor).await;
    let key_taken = at(Class::Conflict, "idempotency_key_reused", Stage::Once);
    let answered_already = at(Class::Conflict, "already_answered", Stage::Once);

    // What its person signed for another change.
    let others = home.things(&me, &me, 1_000).await;
    let decoy = args("vault.put", &others);
    let decoy = home.signed_for(&signer, &me, "vault.put", &decoy).await;
    let mut secrets = Vec::new();
    let (mut replays, mut of_the_home) = (BTreeSet::new(), 0);
    for (number, decl) in (1..).zip(each(&home)) {
        let name = decl.name.as_str();
        let things = home.things_for(&me, &me, name, number).await;
        let (caller, args) = home.asker(&me, name, &things).await;
        let (taken, own) = (format!("{name}/taken"), format!("{name}/own"));
        assert!(home.probe(&me, keyed(&taken, json!({}))).await.is_ok());

        let mut card = None;
        if decl.fresh.is_some() {
            let waits = asked(home.asks(&me, name, raw(args.clone())).await);
            for named in [decoy, Some(waits), Some(things.card)] {
                let unsigned = home.asks(&me, name, under(&own, named, &args)).await;
                assert_eq!(asked(unsigned), waits, "{name}");
            }
            signer.signs(&home, &me, waits).await;
            assert_eq!(card_state(sanctum, waits).await, "settled", "{name}");
            // Nobody else's call is let on by it, as far as its owner.
            let theirs = home.asks(&visitor, name, with(waits, args.clone())).await;
            let theirs = theirs.unwrap_err();
            let gates = [Stage::Fresh, Stage::Where].contains(&theirs.refusal().stage);
            assert!(gates && theirs.card() != Some(waits), "{name}: {theirs:?}");
            card = Some(waits);
        }

        let since = last_decision(sanctum).await;
        home.helps(name);
        let first = home.asks(&caller, name, under(&taken, card, &args)).await;
        replays.insert(word_of(decl.replay));
        if decl.replay == Replay::Safe {
            // It holds no key, whoever's that is.
            assert!(first.is_ok(), "{name}: {first:?}");
            // Whoever signed out calls no more.
            let stays = if name == "session.end" {
                Stage::Whose
            } else {
                Stage::Handler
            };
            for key in [&taken, &own, &own] {
                home.helps(name);
                let again = home.asks(&caller, name, under(key, card, &args)).await;
                let stage = why_not(&again).map(|(.., stage)| stage);
                assert!(stage.is_none_or(|stage| stage == stays), "{name}");
            }
            let probe = keyed(&own, json!({}));
            assert!(home.probe(&me, probe).await.is_ok(), "{name}");
            continue;
        }
        // Its key was another call's, and what was signed is not used up.
        assert_eq!(why(first), key_taken, "{name}");
        let done = answer(home.asks(&caller, name, under(&own, card, &args)).await);
        for of in ["code", "token"] {
            let said = done.as_object().unwrap().values().find_map(|it| it.get(of));
            secrets.extend(said.and_then(Value::as_str).map(str::to_owned));
        }
        if let Some(card) = card {
            assert_eq!(card_state(sanctum, card).await, "spent", "{name}");
        }
        // Whoever makes the same call has the same of it, and nothing is
        // done.
        let again = home.asks(&caller, name, under(&own, card, &args)).await;
        if decl.scope == ScopeClass::Home && decl.replay == Replay::Keyed {
            // Held to its declaration by itself
            // (`a_repeat_of_what_administers_the_home_is_answered_as_its_first`).
            of_the_home += 1;
        } else if decl.replay == Replay::Keyed {
            assert_eq!(answer(again), done, "{name}");
        } else {
            assert_eq!(why(again), answered_already, "{name}");
        }
        assert_eq!(
            why(home.probe(&me, keyed(&own, json!({}))).await),
            key_taken
        );
        // Another person's key is their own.
        assert!(home.probe(&visitor, keyed(&own, json!({}))).await.is_ok());
        if let Some(card) = card {
            // The signature is used up.
            home.helps(name);
            let twice = home.asks(&me, name, with(card, args.clone())).await;
            let twice = twice.unwrap_err();
            assert_eq!(
                (twice.card(), twice.refusal().stage),
                (None, Stage::Handler),
                "{name}"
            );
        }
        // One call was made, and ended well: a repeat is no other. That a
        // refused one is written down is held by itself
        // (`a_repeat_that_is_refused_is_written_down`).
        let written = decisions(sanctum, since).await;
        let of_it = |it: &&Decision| it.idem.as_ref() == Some(&own) && it.named == name;
        let mut made = written.iter().filter(of_it).filter(|it| it.admitted);
        let ended = made.next().map(|it| (it.ended, it.refusal.clone()));
        assert_eq!((ended, made.count()), (Some((true, None)), 0), "{name}");
    }
    assert_eq!(
        replays,
        ["keyed", "never", "safe"].map(str::to_owned).into()
    );
    assert_eq!(of_the_home, 2);

    let decoy = decoy.unwrap();
    assert_eq!(card_state(sanctum, decoy).await, "settled");
    let written = format!("{:?}", decisions(sanctum, 0).await);
    assert!(secrets.len() >= 3);
    assert!(secrets.iter().all(|secret| !written.contains(secret)));
}

/// While storage is depleted a home reads, and does what its declaration
/// says only takes authority away. It asks nobody to sign for anything else,
/// and does nothing else that was signed for before.
#[tokio::test]
async fn a_depleted_home_does_what_only_takes_authority_away_and_reads() {
    let (home, signer) = (a_home(), Signer(alice()));
    let me = home.alice().await;
    let mut all = Vec::new();
    for (number, decl) in (1..).zip(each(&home)) {
        let name = decl.name.as_str();
        let things = home.things_for(&me, &me, name, number).await;
        let (caller, args) = home.asker(&me, name, &things).await;
        let card = home.signed_for(&signer, &me, name, &args).await;
        // Another of the same, which nobody was asked about yet.
        let other = home.things_for(&me, &me, name, 100 + number).await;
        let other = self::args(name, &other);
        all.push((decl, caller, args, card, other));
    }
    home.depletes();
    let full = at(Class::Unavailable, "storage_depleted", Stage::Room);
    let mut done = BTreeMap::new();
    for (decl, caller, args, card, other) in all {
        let name = decl.name.as_str();
        // A denial is one of what a card's own answer decides. Of those
        // whose arguments decide, `args` has a device refused, which takes
        // away, a chat let allow once and a credential renamed, which give.
        let takes = match decl.reduces_authority {
            _ if decl.effect == Effect::Read => true,
            Reduces::Yes | Reduces::ByCard => true,
            Reduces::ByArguments => name == "pairing.settle",
            Reduces::No => false,
        };
        if card.is_some() {
            let asks = home.asks(&me, name, raw(other)).await;
            let refused = asks.unwrap_err();
            assert_eq!(refused.card().is_some(), takes, "{name}: {refused:?}");
            if !takes {
                assert_eq!(why(Err(refused)), full, "{name}");
            }
        }
        home.helps(name);
        let came = home.asks(&caller, name, under(name, card, &args)).await;
        assert_eq!(why_not(&came), (!takes).then(|| full.clone()), "{name}");
        *done.entry(takes).or_insert(0) += 1;
    }
    assert!(done[&true] > 15 && done[&false] > 10, "{done:?}");
}

/// How a right ends between a call's admission and its owner's transaction.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Way {
    /// Its person signed out.
    SignedOut,
    /// Its person was removed from the home.
    Removed,
    /// They administer the home no more.
    Demoted,
    /// The key it was made by was ended.
    KeyEnded,
    /// The seat it was let in by was taken away.
    Unseated,
}

/// Who asks, whose the right is that ends, and what ends it: the operation,
/// asked by whom, with what.
type Ends = (Caller, Things, (&'static str, Caller, Value));

impl Home {
    /// Someone who asks, whose right `way` ends.
    async fn ends_by(&self, me: &Caller, way: Way, name: &str, number: u64) -> Ends {
        let sanctum = &self.sanctum;
        let (caller, account) = if way == Way::SignedOut {
            (me.clone(), alice().identifier)
        } else {
            let administers = way == Way::Demoted;
            let (person, account) = lodger(sanctum, 100_000 + number, administers).await;
            (self.session_of(person).await, account)
        };
        let person = person_of(&caller);
        let things = self.things_for(me, &caller, name, number).await;
        let account = json!({ "account": account });
        match way {
            Way::SignedOut => (caller, things, ("sign_out", me.clone(), json!({}))),
            Way::Removed => (caller, things, ("door.deny", me.clone(), account)),
            Way::Demoted => (caller, things, ("door.demote", me.clone(), account)),
            Way::KeyEnded => {
                let number = 2_000_000 + number;
                let key = made(number, StandingKind::Key, &authority::EFFECTS, None);
                let key = stands(sanctum, person, things.bot, key).await;
                let ends = json!({ "key": key });
                let by_key = testing::channel(key, person);
                (by_key, things, ("key.revoke", caller, ends))
            }
            Way::Unseated => {
                let mate = self.session_of(things.mate).await;
                let ends = json!({ "thread": things.thread, "person": person });
                (caller, things, ("shared_thread.remove", mate, ends))
            }
        }
    }
}

/// What a call was admitted by is read again by its owner's own transaction:
/// where the right has ended meanwhile, by any of the ways it ends, the call
/// is refused, what was signed for it is not used up, and what it asked for
/// is still to be done.
#[tokio::test]
async fn a_right_that_ends_after_a_call_is_admitted_ends_the_call() {
    let (home, signer) = (a_home(), Signer(alice()));
    let sanctum = &home.sanctum;
    let me = home.alice().await;
    let ended = at(Class::Unauthenticated, "right_ended", Stage::Whose);
    let nowhere = at(Class::NotFound, "not_found", Stage::Where);
    let mut cells = BTreeMap::new();
    let mut number = 0;
    for decl in each(&home) {
        let name = decl.name.as_str();
        let of_the_home = decl.scope == ScopeClass::Home;
        // Only the home's administrator signs here, so what is signed for is
        // asked in a session of theirs.
        let signed = decl.fresh.is_some();
        let by_key = matches!(decl.caller, CallerClass::Any | CallerClass::Key);
        let ways = [
            (Way::SignedOut, true),
            (Way::Removed, !of_the_home && !signed),
            (Way::Demoted, of_the_home && !signed),
            (Way::KeyEnded, by_key),
            (Way::Unseated, decl.scope == ScopeClass::Shared),
        ];
        for (way, _) in ways.into_iter().filter(|(_, applies)| *applies) {
            number += 1;
            let (mut caller, things, (ending, mut by, how)) =
                home.ends_by(&me, way, name, number).await;
            let args = args(name, &things);
            let card = home.signed_for(&signer, &me, name, &args).await;
            if way == Way::SignedOut {
                // Another session of theirs. It is opened once they have
                // signed: what is read of their account then ends every one
                // that no key of it opened.
                caller = home.session_of(person_of(&me)).await;
                by = caller.clone();
            }
            // A key to seal with is asked of nobody once the right is gone.
            if name != "vault.intake" {
                home.helps(name);
            }
            let bound = answered().into_iter().find(|it| it.name.as_str() == ending);
            let held = sanctum.clone();
            let token = by.session().map(|it| Secret::new(it.id().to_string()));
            let between: Between = Box::pin(async move {
                match bound {
                    Some(bound) => {
                        answer((bound.call)(held, by, raw(how), nothing()).await);
                    }
                    None => {
                        let people = held.people();
                        people.sign_out(&token.unwrap(), ORIGIN).await.unwrap();
                    }
                }
            });
            let since = last_decision(sanctum).await;
            let call = under("one-call", card, &args);
            let came = home.asks_between(&caller, name, call, between).await;
            let should = if way == Way::Unseated {
                &nowhere
            } else {
                &ended
            };
            assert_eq!(why_not(&came).as_ref(), Some(should), "{name}, {way:?}");
            if let Some(card) = card {
                assert_eq!(card_state(sanctum, card).await, "settled", "{name}");
                // The same signature does it for whoever still may.
                home.helps(name);
                let done = home.asks(&me, name, with(card, args)).await;
                assert!(done.is_ok(), "{name}: {done:?}");
            }
            if decl.recorded {
                // It was let in, and is written down as what it ended in.
                let written = decisions(sanctum, since).await;
                let it = written.iter().find(|it| it.idem.is_some()).unwrap();
                let refusal = it.refusal.as_ref().map(|why| why.class);
                let is = (it.admitted, it.ended, refusal);
                assert_eq!(is, (true, true, Some(should.0)), "{name}, {way:?}");
            }
            *cells.entry(way).or_insert(0) += 1;
        }
    }
    // An owner of another crate's reads the seat by the call it was handed.
    let (caller, things, (ending, mate, how)) = home
        .ends_by(&me, Way::Unseated, Send::NAME.as_str(), 1_000)
        .await;
    let gate = sanctum.gate();
    let named = json!({ "thread": things.thread });
    let call = gate.admit::<Send>(&caller, raw(named)).await.unwrap();
    let call = Arc::new(call);
    let seats = async || {
        let call = call.clone();
        let seat = sanctum.store().read(move |tx| {
            let seat = call.seat(tx, things.thread).map(drop);
            Ok::<_, Refusal>(seat.map_err(|why| at(why.class, why.reason.as_str(), why.stage)))
        });
        seat.await.unwrap()
    };
    assert_eq!(seats().await, Ok(()));
    answer(home.asks(&mate, ending, raw(how)).await);
    assert_eq!(seats().await, Err(nowhere));

    assert_eq!(cells.len(), 5, "{cells:?}");
    assert!(cells.values().all(|count| *count >= 4), "{cells:?}");
}

/// A call that was let in, up to where its owner begins it, and what its
/// owner then answers.
type LetOn = (OpName, BoxFuture<'static, Result<Value, Refusal>>);

macro_rules! let_on {
    ($home:expr, $caller:expr, $op:ty, $handlers:ident::$first:ident, $raw:expr) => {{
        let call = $home.sanctum.gate().admit::<$op>($caller, $raw).await;
        let (call, first) = (call.unwrap(), $home.sanctum.clone());
        let answers: LetOn = (
            <$op>::NAME,
            Box::pin(async move {
                let answer = $handlers::$first(&*first, call).await?;
                Ok(serde_json::to_value(answer).unwrap())
            }),
        );
        answers
    }};
}

/// Bob in a home of Alice's that is kept in a file, with a device in each
/// state one can be in for him to change, and what he signed for it.
struct Bobs {
    home: Home,
    /// Two devices of his that are let in and connected.
    laptop: (Account, Caller),
    phone: (Account, Caller),
    removed: (Value, CardId),
    admitted: (Value, CardId),
    waiting: [Value; 2],
}

impl Bobs {
    /// He is there with the session he does all of it in.
    async fn here() -> (Self, Caller) {
        let home = home_in_a_file();
        let laptop = bob_and_device();
        let served = laptop.log.clone();
        home.directory.serve(&laptop.identifier, served);
        let me = bob_joins(&home, &home.alice().await).await;
        let mut others = Vec::new();
        for _ in 0..4 {
            others.push(home.adds_device(bob(), "bob-recovery"));
        }
        let [phone, removed, admits, refuses] = others.try_into().ok().unwrap();
        let by_laptop = device_of(&home.lets_device_in(&me, &laptop).await);
        let by_phone = device_of(&home.lets_device_in(&me, &phone).await);
        drop(home.lets_device_in(&me, &removed).await);
        home.removes_device(&me, &removed).await;
        for device in [&admits, &refuses] {
            drop(home.waits(device).await);
        }
        let signs = async |name: &str, device: &Account| {
            let args = json!({ "device": device.device_kid() });
            let card = asked(home.asks(&me, name, raw(args.clone())).await);
            answer(home.signs(&me, &bob(), card).await);
            (args, card)
        };
        let removed = signs("pairing.readmit", &removed).await;
        let admitted = signs("pairing.remove", &phone).await;
        let waiting = [
            json!({ "device": admits.device_kid(), "verdict": "admit" }),
            json!({ "device": refuses.device_kid(), "verdict": "refuse" }),
        ];
        let bob = Self {
            home,
            laptop: (laptop, by_laptop),
            phone: (phone, by_phone),
            removed,
            admitted,
            waiting,
        };
        (bob, me)
    }

    /// Every change of a device, let on for `caller`, and the end of the
    /// session they are in where they are in one.
    async fn asks_by(&self, caller: &Caller) -> Vec<LetOn> {
        let home = &self.home;
        testing::unhurried(&home.sanctum).await;
        let signed = |(args, card): &(Value, CardId)| with(*card, args.clone());
        let (removed, admitted) = (signed(&self.removed), signed(&self.admitted));
        let [admit, refuse] = self.waiting.clone().map(raw);
        let mut all = vec![
            let_on!(
                home,
                caller,
                PairingReadmit,
                PairingHandlers::readmit,
                removed
            ),
            let_on!(
                home,
                caller,
                PairingRemove,
                PairingHandlers::remove,
                admitted
            ),
            let_on!(home, caller, PairingSettle, PairingHandlers::settle, admit),
            let_on!(home, caller, PairingSettle, PairingHandlers::settle, refuse),
        ];
        if caller.session().is_some() {
            all.push(let_on!(
                home,
                caller,
                SessionEnd,
                SessionHandlers::end,
                raw(json!({}))
            ));
        }
        all
    }

    /// What a device does with a session, let on: it proves the challenge of
    /// an unlock, begins another and locks the session this answers too.
    async fn unlocks_by(&self, (account, device): &(Account, Caller)) -> (Vec<LetOn>, Caller) {
        let home = &self.home;
        testing::unhurried(&home.sanctum).await;
        let unlocked = home.unlocks(device, account).await;
        let challenge = home.begins(device).await;
        let proves = raw(proof_args(&account.device_proves(&challenge)));
        let (begins, locks) = (raw(json!({})), raw(proof_args(&unlocked.lock)));
        let all = vec![
            let_on!(home, device, SessionUnlock, SessionHandlers::unlock, proves),
            let_on!(home, device, SessionUnlock, SessionHandlers::unlock, begins),
            let_on!(home, device, SessionLock, SessionHandlers::lock, locks),
        ];
        (all, unlocked.caller)
    }

    /// Everything that is asked by a device and in the session it unlocked.
    async fn all_by(&self, device: &(Account, Caller)) -> Vec<LetOn> {
        let (mut all, unlocked) = self.unlocks_by(device).await;
        all.extend(self.asks_by(&device.1).await);
        all.extend(self.asks_by(&unlocked).await);
        all
    }

    /// Everything the home's file says, table by table.
    fn says(&self) -> BTreeMap<String, Vec<Vec<(String, String)>>> {
        let (folder, _) = self.home.file.as_ref().unwrap();
        let asks = |sql: &str| arca::testkit::read_by_hand(&folder.0, sql);
        let tables = asks("SELECT name FROM sqlite_schema WHERE type = 'table'");
        let says = tables.into_iter().map(|mut row| {
            let table = row.remove(0).1;
            let rows = asks(&format!("SELECT * FROM \"{table}\""));
            (table, rows)
        });
        says.collect()
    }

    /// Each of `all` is refused for the right it was let in by, and the
    /// home's file says not one thing more or less.
    async fn is_refused(&self, all: Vec<LetOn>, once: &str) {
        let before = self.says();
        assert_eq!(before["sanctum_devices"].len(), 5);
        let ended = at(Class::Unauthenticated, "right_ended", Stage::Whose);
        for (name, answers) in all {
            let why = answers.await.unwrap_err();
            let why = at(why.class, why.reason.as_str(), why.stage);
            assert_eq!(why, ended, "{name}, once {once}");
        }
        assert_eq!(self.says(), before, "once {once}");
    }
}

/// What is done with a device and by one stands on the right it was let in
/// by until its owner's own transaction: once the session is signed out of,
/// the device's channel closed, the device is removed or its person is
/// denied, the call is refused and nothing is written.
#[tokio::test]
async fn nothing_of_a_device_is_written_once_the_right_it_was_asked_by_is_gone() {
    // Each does what it is for while its right goes on, so that nothing but
    // the end of that right refuses it below. What an unlock waits for is in
    // no row.
    let (bob, me) = Bobs::here().await;
    let (mut all, _) = bob.unlocks_by(&bob.laptop).await;
    all.extend(bob.asks_by(&me).await);
    let mut did = BTreeSet::new();
    for (name, answers) in all {
        let before = bob.says();
        let answer = answers.await;
        assert!(answer.is_ok(), "{name}: {answer:?}");
        let writes = name != SessionUnlock::NAME;
        assert_eq!(bob.says() != before, writes, "{name}");
        did.insert(name);
    }
    assert_eq!(did.len(), 6);

    // Nothing is done below, so what is asked for is there to do each time.
    let (mut bob, me) = Bobs::here().await;
    let another = bob.home.session_of(person_of(&me)).await;
    let all = bob.asks_by(&another).await;
    bob.home.signs_out(&another).await;
    bob.is_refused(all, "he signed out").await;

    let all = bob.all_by(&bob.laptop).await;
    let Caller::Person(device) = &bob.laptop.1 else {
        panic!("a device is a person's")
    };
    let closed = bob.home.sanctum.devices().closed(device).await;
    closed.unwrap();
    bob.is_refused(all, "its channel closed").await;

    let greeted = bob.home.says_hello_as(&bob.laptop.0, "laptop").await;
    let Ok(Greeted::LetIn(again)) = greeted else {
        panic!("it is let in still")
    };
    bob.laptop.1 = device_of(&again);
    let all = bob.all_by(&bob.laptop).await;
    bob.home.removes_device(&me, &bob.laptop.0).await;
    bob.is_refused(all, "it was removed").await;

    let mut all = bob.all_by(&bob.phone).await;
    all.extend(bob.asks_by(&me).await);
    let alice = bob.home.alice().await;
    let account = json!({ "account": bob.laptop.0.identifier });
    answer(bob.home.asks(&alice, "door.deny", raw(account)).await);
    bob.is_refused(all, "he was denied").await;
}

/// Whatever somebody names that is another's comes to what it does where
/// there is no such thing, whoever they are to the home, and nothing of the
/// other's changes: the same refusal whole, and before that the same card to
/// sign.
#[tokio::test]
async fn what_is_anothers_is_refused_as_what_is_not_there() {
    let (home, signer) = (a_home(), Signer(alice()));
    let sanctum = &home.sanctum;
    let me = home.alice().await;
    let (owner, _) = lodger(sanctum, 1_000, false).await;
    let owner = home.session_of(owner).await;
    let mut theirs = home.things(&me, &owner, 1).await;
    for (name, _) in OF_A_DEVICE {
        home.readies(&me, &owner, name, &mut theirs).await;
    }
    let nobodys = |(name, _)| (name, Digest::of(b"a device nobody has"));
    let nowhere = Things {
        entry: EntryId::mint(9, numbered(1)),
        bot: EntryId::mint(9, numbered(2)),
        key: StandingId::mint(9, numbered(1)),
        channel: StandingId::mint(9, numbered(2)),
        suspended: StandingId::mint(9, numbered(3)),
        share: ShareId::mint(9, numbered(1)),
        card: CardId::mint(9, numbered(1)),
        answer: format!("ans_{}", "0".repeat(44)),
        thread: SharedThreadId::mint(9, numbered(1)),
        devices: OF_A_DEVICE.map(nobodys).into(),
        ..theirs.clone()
    };
    let key = made(9, StandingKind::Key, &authority::EFFECTS, None);
    let key = stands(sanctum, person_of(&me), theirs.bot, key).await;
    let by_key = testing::channel(key, person_of(&me));
    let has = async || {
        let mut has = Vec::new();
        for name in [
            "vault.list",
            "key.list",
            "channel.list",
            "share.list",
            "system.answers",
            "session.list",
            "pairing.waiting",
        ] {
            has.push(answer(home.asks(&owner, name, raw(json!({}))).await));
        }
        let people = args("shared_thread.people", &theirs);
        has.push(answer(
            home.asks(&owner, "shared_thread.people", raw(people)).await,
        ));
        has.push(json!(card_state(sanctum, theirs.card).await));
        let chat = testing::standing(sanctum, theirs.channel).await.unwrap();
        has.push(json!([chat.state, chat.rev]));
        has
    };
    let before = has().await;

    // The one list that names a thing of somebody's beside those of `args`.
    let more = |of: &Things| {
        [
            ("vault.list", json!({ "entry": of.entry })),
            ("share.list", json!({ "share": of.share })),
        ]
    };
    let mut named = Vec::new();
    for decl in each(&home) {
        let name = decl.name.as_str();
        named.push((name, args(name, &theirs), args(name, &nowhere)));
    }
    for ((name, theirs), (_, nowhere)) in more(&theirs).into_iter().zip(more(&nowhere)) {
        named.push((name, theirs, nowhere));
    }
    let mut compared = BTreeSet::new();
    for (name, theirs, nowhere) in named {
        if theirs == nowhere {
            continue;
        }
        let decl = sanctum
            .gate()
            .catalog()
            .operation(&OpName::parse(name).unwrap());
        let callers = match decl.unwrap().caller {
            CallerClass::Any => vec![&me, &by_key],
            _ => vec![&me],
        };
        for caller in callers {
            let mut came = Vec::new();
            for args in [&theirs, &nowhere] {
                let mut card = None;
                if Rules::read().signed_under(name).is_some() {
                    let waits = home
                        .asks(caller, name, raw(args.clone()))
                        .await
                        .unwrap_err();
                    if let Some(waits) = waits.card() {
                        signer.signs(&home, &me, waits).await;
                        card = Some(waits);
                    }
                }
                let call = RawCall {
                    confirmation: card,
                    ..raw(args.clone())
                };
                let came_to = home.asks(caller, name, call).await;
                came.push((card.is_some(), came_to.unwrap_err().refusal().clone()));
            }
            assert_eq!(came[0], came[1], "{name}");
            assert_eq!(came[0].1.class, Class::NotFound, "{name}");
        }
        compared.insert(name.to_owned());
    }
    assert_eq!(has().await, before);
    let expected = [
        "channel.pair",
        "channel.revoke",
        "channel.update",
        "key.revoke",
        "pairing.readmit",
        "pairing.remove",
        "pairing.settle",
        "share.audience",
        "share.create",
        "share.list",
        "share.revoke",
        "shared_thread.add",
        "shared_thread.people",
        "shared_thread.remove",
        "shared_thread.update",
        "system.broaden",
        "system.forget",
        "system.reenable",
        "system.settle",
        "vault.list",
        "vault.revoke",
    ];
    for name in expected {
        assert!(compared.contains(name), "{name} names nothing of anyone's");
    }
}

/// What happens to a standing, by whoever has it happen.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Turn {
    Pause,
    /// Its person asks for it back.
    GiveBack,
    /// They sign for that.
    GiveBackSigned,
    /// Its chat sends the code it was asked for.
    Redeem,
    Revoke,
    Restore,
}

/// Where a standing is, by the words of the tables.
type Stands = (String, Option<String>);

/// Where `turn` leaves a standing that is in `state`, for `reason` where it
/// is suspended, as the tables move it: where it was, where they do not.
fn turned(rules: &Rules, (state, reason): (&str, Option<&str>), turn: Turn) -> Stands {
    let by = reason.map(|reason| rules.gives_back(reason));
    let (on, why, whose) = match turn {
        Turn::Pause => ("suspend", Some("paused"), true),
        Turn::Restore => ("restore", Some("restore"), true),
        Turn::Revoke => ("revoke", None, true),
        Turn::GiveBack => ("reenable", None, by == Some("person")),
        Turn::Redeem => ("reenable", None, by == Some("redeemed")),
        Turn::GiveBackSigned => {
            let signs = ["person", "restore_reenable"].map(Some);
            ("reenable", None, signs.contains(&by))
        }
    };
    let to = rules.moves("standing", state, on).filter(|_| whose);
    let there = to.map(|to| (to.to_owned(), why.map(str::to_owned)));
    there.unwrap_or_else(|| (state.to_owned(), reason.map(str::to_owned)))
}

impl Home {
    async fn stands_at(&self, id: StandingId) -> (Stands, u64) {
        let facts = testing::standing(&self.sanctum, id).await.unwrap();
        ((facts.state.to_owned(), facts.reason), facts.rev)
    }

    /// Has `turn` happen to a standing of `me`'s, by its operation where it
    /// has one of its own, and by its owner's facade where it has none. It
    /// says whether it was refused.
    async fn turns(
        &self,
        me: &Caller,
        (kind, id, bot): (StandingKind, StandingId, EntryId),
        turn: Turn,
        signed: Option<CardId>,
    ) -> bool {
        let chat = kind == StandingKind::Channel;
        let by_name = match (kind, turn) {
            (StandingKind::Channel, Turn::Pause | Turn::GiveBack) => {
                let paused = turn == Turn::Pause;
                Some(("channel.update", json!({ "channel": id, "paused": paused })))
            }
            (StandingKind::Channel, Turn::Revoke) => {
                Some(("channel.revoke", json!({ "channel": id })))
            }
            (StandingKind::Key, Turn::Revoke) => Some(("key.revoke", json!({ "key": id }))),
            _ => None,
        };
        if let Some((name, args)) = by_name {
            return self.asks(me, name, raw(args)).await.is_err();
        }
        if turn == Turn::Redeem {
            assert!(chat, "a code is a chat's to send");
            let written = Written {
                bot,
                chat: format!("another {id}"),
                ..written("1")
            };
            return self.redeems_in(&written, CODE).await.is_err();
        }
        let (gate, standings) = (self.sanctum.gate(), self.sanctum.standings());
        let store = self.sanctum.store();
        if turn == Turn::GiveBackSigned {
            let call = with(signed.unwrap(), json!({ "said": "give it back" }));
            let call = gate.admit::<Remove>(me, call).await.unwrap();
            let given = store.write(Lane::Normal, move |tx| {
                let grant = call.enter(tx)?;
                let signed = call.consume_confirmation(tx)?;
                standings.reenable(tx, &grant, id, Some(signed))
            });
            return given.await.is_err();
        }
        let call = gate.admit::<Probe>(me, raw(json!({}))).await.unwrap();
        let turned = store.write(Lane::Normal, move |tx| {
            let grant = call.enter(tx)?;
            match turn {
                Turn::Pause => standings.suspend(tx, &grant, id),
                Turn::GiveBack => standings.reenable(tx, &grant, id, None),
                Turn::Revoke => standings.revoke(tx, &grant, id),
                Turn::GiveBackSigned | Turn::Redeem | Turn::Restore => unreachable!(),
            }
        });
        turned.await.is_err()
    }

    /// The home was put back from a snapshot, as it stands.
    pub(super) async fn is_restored(&self) {
        let id = RestoreId::mint(3, [7; 10]);
        arca::testkit::declare_restore(self.sanctum.store(), id);
        testing::beneath(&self.sanctum).restore(id).await.unwrap();
    }
}

/// A state of a standing, and why it is suspended where it is.
type State = (&'static str, Option<&'static str>);

/// Every state a standing of `kind` can be in, with why it is suspended:
/// only a chat waits for a code.
fn states(rules: &'static Rules, kind: StandingKind) -> Vec<State> {
    let machine = &rules.0["machines"]["standing"];
    assert_eq!(
        words(&machine["states"]),
        ["active", "suspended", "revoked"]
    );
    let reasons = machine["suspended_by"].as_array().unwrap().iter();
    let reasons = reasons.map(|row| row["reason"].as_str().unwrap());
    let reasons = reasons.filter(|it| kind == StandingKind::Channel || *it != "unpaired");
    let suspended = reasons.map(|reason| ("suspended", Some(reason)));
    let others = [("active", None), ("revoked", None)];
    others.into_iter().chain(suspended).collect()
}

/// A standing of each kind, in each state it can be in, goes where the
/// tables move it on each thing that happens to one, and stays where it was,
/// row and revision, on everything they list no move for.
#[tokio::test]
async fn a_standing_moves_as_its_machine_says_and_no_other_way() {
    let (home, rules, signer) = (a_home(), Rules::read(), Signer(alice()));
    let sanctum = &home.sanctum;
    let me = home.alice().await;
    let person = person_of(&me);
    let mut number = 0;
    let mut seeded = async |kind, (state, reason): State| {
        number += 1;
        let (made, bot) = (
            Made {
                suspended: reason,
                revoked: state == "revoked",
                ..made(number, kind, &authority::tables().effects(kind), None)
            },
            EntryId::mint(1, numbered(number)),
        );
        (kind, stands(sanctum, person, bot, made).await, bot)
    };
    let (mut signed, mut moved, mut stayed) = (None, 0, 0);
    for kind in StandingKind::ALL {
        for state in states(rules, kind) {
            for turn in [
                Turn::Pause,
                Turn::GiveBack,
                Turn::GiveBackSigned,
                Turn::Redeem,
                Turn::Revoke,
            ] {
                if turn == Turn::Redeem && kind != StandingKind::Channel {
                    continue;
                }
                let gives_back = matches!(turn, Turn::GiveBack | Turn::GiveBackSigned);
                let left = [Some("person_denied"), Some("athanor_archived")];
                if gives_back && left.contains(&state.1) {
                    // Held to the tables by itself
                    // (`what_ended_with_a_persons_place_is_theirs_to_give_back`).
                    continue;
                }
                let of = seeded(kind, state).await;
                if turn == Turn::GiveBackSigned && signed.is_none() {
                    let args = json!({ "said": "give it back" });
                    let card = asked(done::<Remove>(sanctum.gate(), &me, raw(args)).await);
                    signer.signs(&home, &me, card).await;
                    signed = Some(card);
                }
                let refused = home.turns(&me, of, turn, signed).await;
                let should = turned(rules, state, turn);
                let is = (state.0.to_owned(), state.1.map(str::to_owned));
                let moves = should != is;
                let on = format!("{kind:?} {state:?} {turn:?}");
                let found = home.stands_at(of.1).await;
                assert_eq!(found, (should, 1 + u64::from(moves)), "{on}");
                assert!(!(moves && refused), "{on}");
                if moves {
                    moved += 1;
                } else {
                    stayed += 1;
                }
                if turn == Turn::GiveBackSigned && !refused {
                    // What was signed is used up with what it was signed for.
                    signed = None;
                }
            }
        }
    }
    assert!(moved > 25 && stayed > 40, "{moved} {stayed}");

    // A restore happens to all of them at once.
    let mut all = Vec::new();
    for kind in StandingKind::ALL {
        for state in states(rules, kind) {
            all.push((kind, state, seeded(kind, state).await.1));
        }
    }
    home.is_restored().await;
    for (kind, state, id) in all {
        let should = turned(rules, state, Turn::Restore);
        assert_eq!(home.stands_at(id).await.0, should, "{kind:?} {state:?}");
    }
}

/// A share ends by its owner's word, with what it is of and by a restore,
/// and by nothing that happens to one is it ever live again.
#[tokio::test]
async fn a_share_moves_as_its_machine_says_and_no_other_way() {
    let (home, rules, signer) = (a_home(), Rules::read(), Signer(alice()));
    let mut me = home.alice().await;
    let is = async |me: &Caller, share: ShareId| {
        let listed = answer(home.asks(me, "share.list", raw(json!({}))).await);
        let mut yours = listed["shares"]["yours"].as_array().unwrap().iter();
        let row = yours.find(|it| it["share"] == json!(share)).unwrap();
        row["state"].as_str().unwrap().to_owned()
    };
    let machine = &rules.0["machines"]["share"];
    assert_eq!(words(&machine["states"]), ["live", "revoked"]);
    let ends = rules.moves("share", "live", "revoke").unwrap();
    assert_eq!(rules.moves("share", ends, "revoke"), None);

    let mut made = Vec::new();
    for (number, way) in (1..).zip(["share.revoke", "vault.revoke", "restore"]) {
        let things = home.things(&me, &me, number).await;
        let everyone = json!({ "everyone": {} });
        let entry = things.entry.to_string();
        let share = home.lends(person_of(&me), &entry, everyone).await;
        assert_eq!(is(&me, share).await, "live", "{way}");
        // Another audience is no end of it, and is signed for.
        let audience = args(
            "share.audience",
            &Things {
                share,
                ..things.clone()
            },
        );
        let card = home
            .signed_for(&signer, &me, "share.audience", &audience)
            .await;
        let call = with(card.unwrap(), audience);
        answer(home.asks(&me, "share.audience", call).await);
        assert_eq!(is(&me, share).await, "live", "{way}");
        match way {
            "share.revoke" => {
                let args = raw(json!({ "share": share }));
                answer(home.asks(&me, way, args).await);
            }
            "vault.revoke" => {
                answer(home.asks(&me, way, raw(json!({ "entry": entry }))).await);
            }
            _ => {
                home.is_restored().await;
                me = home.alice().await;
            }
        }
        assert_eq!(is(&me, share).await, ends, "{way}");
        made.push((share, things));
    }
    // Neither its end again nor another audience brings one back.
    let over = at(Class::Conflict, "share_ended", Stage::Handler);
    for (share, things) in made {
        let args = raw(json!({ "share": share }));
        answer(home.asks(&me, "share.revoke", args).await);
        let audience = self::args("share.audience", &Things { share, ..things });
        let card = home
            .signed_for(&signer, &me, "share.audience", &audience)
            .await;
        let call = with(card.unwrap(), audience);
        assert_eq!(why(home.asks(&me, "share.audience", call).await), over);
        assert_eq!(is(&me, share).await, ends);
    }
}

/// A card of the test's: what asked it, and how it is asked again.
struct Waits {
    card: CardId,
    /// The number of its line's own run, or of the key it asks to make.
    number: u64,
    line: bool,
}

/// A card goes where the tables move it on each thing that happens to one,
/// from each state it can be in, and stays where it was on everything they
/// list no move for: a line, which waits for as long as it takes, and a
/// confirmation, which nobody leaves and whose time runs out.
#[tokio::test]
async fn a_card_moves_as_its_machine_says_and_no_other_way() {
    let (home, rules, signer) = (a_home(), Rules::read(), Signer(alice()));
    let sanctum = &home.sanctum;
    let me = home.alice().await;
    let person = person_of(&me);
    let line_of = |number| {
        let run = RunId::mint(3, numbered(number));
        http(run, person, 1, &format!("card {number}"))
    };
    let key_of = |number: u64| json!({ "label": format!("Card {number}"), "may": ["read"] });
    // A card in `state`, as what happens to one brought it there.
    let raises = async |line: bool, state: &str, number: u64| {
        let card = if line {
            asked_card(home.checks(line_of(number)).await)
        } else {
            asked(home.asks(&me, "key.create", raw(key_of(number))).await)
        };
        let it = Waits { card, number, line };
        let steps: &[&str] = match state {
            "open" => &[],
            "left" => &["leave"],
            "settled" => &["allow"],
            "spent" => &["allow", "use"],
            "withdrawn" => &["withdraw"],
            "expired" => &["deadline"],
            _ => panic!("{state} is a state nothing here brings a card to"),
        };
        (it, steps)
    };
    // It says whether the card was settled or used, and nothing of the rest.
    let happens = async |it: &Waits, on: &str| {
        let revision = async || {
            let waiting = home.waiting(&me).await;
            let shown = waiting.iter().find(|shown| shown.card == it.card);
            shown.map_or(0, |shown| shown.revision)
        };
        let settles = async |verdict: &str| {
            let args = json!({
                "card": it.card, "revision": revision().await, "verdict": verdict,
            });
            home.settle(&me, raw(args)).await.is_ok()
        };
        match (on, it.line) {
            ("allow", true) => settles("allow_once").await,
            ("allow", false) => {
                signer.signs(&home, &me, it.card).await;
                true
            }
            ("settle", line) => settles(if line { "deny" } else { "cancel" }).await,
            ("use", true) => {
                let checked = home.checks(line_of(it.number)).await;
                matches!(checked, Checked::Allowed(_))
            }
            ("use", false) => {
                let call = with(it.card, key_of(it.number));
                home.asks(&me, "key.create", call).await.is_ok()
            }
            ("leave" | "withdraw", _) => {
                let (cards, card, on) = (sanctum.cards(), it.card, on.to_owned());
                let by = line_of(it.number).by;
                let done = sanctum.store().write(Lane::Normal, move |tx| {
                    if on == "leave" {
                        cards.leave(tx, card)
                    } else {
                        cards.withdraw(tx, by, Withdrawal::Superseded)
                    }
                });
                done.await.unwrap();
                false
            }
            ("deadline", _) => {
                home.clock.advance_ms(6 * MINUTE_MS);
                home.waiting(&me).await;
                false
            }
            _ => panic!("{on} is nothing that happens to a card here"),
        }
    };

    let machine = &rules.0["machines"]["card"];
    let all = words(&machine["states"]);
    let moves = machine["moves"].as_array().unwrap().iter();
    let events: BTreeSet<&str> = moves.map(|it| it["on"].as_str().unwrap()).collect();
    let (mut number, mut moved, mut met) = (0, BTreeSet::new(), BTreeSet::new());
    for line in [true, false] {
        for state in &all {
            // A line has no time to run out, only what a run or a turn asked
            // is left, and a confirmation is withdrawn with the frame or by
            // the restore that ends it.
            let never = if line { "expired" } else { "left" };
            if *state == never || !line && *state == "withdrawn" {
                continue;
            }
            met.insert(*state);
            for on in &events {
                let nothing_happens = if line { "deadline" } else { "leave" };
                number += 1;
                let (it, steps) = raises(line, state, number).await;
                for step in steps {
                    happens(&it, step).await;
                }
                let what = format!("line {line}, {state}, {on}");
                assert_eq!(card_state(sanctum, it.card).await, *state, "{what}");
                let did = happens(&it, on).await;
                let to = rules.moves("card", state, on);
                // It is withdrawn by its asker, which is a run or a turn.
                let to = to.filter(|_| *on != nothing_happens && (line || *on != "withdraw"));
                let now = card_state(sanctum, it.card).await;
                assert_eq!(now, to.unwrap_or(state), "{what}");
                let answered = ["settle", "use"].contains(on);
                assert_eq!(did, answered && to.is_some(), "{what}");
                moved.extend(to.map(|to| (*state, *on, to)));
            }
        }
    }
    assert_eq!(met, all.iter().copied().collect());
    let listed = machine["moves"].as_array().unwrap().iter();
    let word = |it: &Value| it.as_str().unwrap().to_owned();
    let listed: BTreeSet<_> = listed
        .map(|it| (word(&it["from"]), word(&it["on"]), word(&it["to"])))
        .collect();
    let owned =
        |(from, on, to): (&str, &str, &str)| (from.to_owned(), on.to_owned(), to.to_owned());
    let moved: BTreeSet<_> = moved.into_iter().map(owned).collect();
    assert_eq!(moved, listed);

    // What was denied allows nothing, though it was settled.
    let (it, _) = raises(true, "open", 1_000).await;
    assert!(happens(&it, "settle").await && !happens(&it, "use").await);
    assert_eq!(card_state(sanctum, it.card).await, "settled");
}

/// SECURITY.md §2.3: one commit ends everything a person had when they are
/// removed. Their standings are suspended, their shares end, their cards are
/// withdrawn and their seats are gone, and none of it is there again once
/// they are let in again.
#[tokio::test]
async fn whoever_is_removed_leaves_nothing_behind_that_acts() {
    let home = a_home();
    let sanctum = &home.sanctum;
    let me = home.alice().await;
    let (person, account) = lodger(sanctum, 1_000, false).await;
    let caller = home.session_of(person).await;
    let things = home.things(&me, &caller, 1).await;
    let schedule = made(9, StandingKind::Schedule, &[], None);
    let schedule = stands(sanctum, person, things.bot, schedule).await;
    let with_me = raw(json!({ "person": person_of(&me) }));
    let pair = answer(home.asks(&caller, "shared_thread.pair", with_me).await);
    let pair: SharedThreadId = serde_json::from_value(pair["paired"]["thread"].clone()).unwrap();
    let offered = async || {
        let listed = answer(home.asks(&me, "share.list", raw(json!({}))).await);
        let offered = listed["shares"]["offered"].as_array().unwrap().clone();
        offered.iter().any(|it| it["share"] == json!(things.share))
    };
    assert!(offered().await);

    let named = || raw(json!({ "account": account }));
    answer(home.asks(&me, "door.deny", named()).await);
    let mut left = Vec::new();
    for (what, id) in [
        ("key", things.key),
        ("chat", things.channel),
        ("schedule", schedule),
    ] {
        let should = ("suspended".to_owned(), Some("person_denied".to_owned()));
        if home.stands_at(id).await.0 != should {
            left.push(format!("their {what} is not suspended"));
        }
    }
    if card_state(sanctum, things.card).await != "withdrawn" {
        left.push("their card waits".to_owned());
    }
    let threads = testing::kept_threads(sanctum, vec![things.thread, pair]).await;
    for (what, thread) in [("group", things.thread), ("pair", pair)] {
        if threads[&thread]
            .seats
            .iter()
            .any(|(who, ..)| *who == person)
        {
            left.push(format!("they sit in the {what}"));
        }
    }
    if threads[&pair].open {
        left.push("the pair is open".to_owned());
    }

    // Let in again, nothing they had acts.
    answer(home.asks(&me, "door.allow", named()).await);
    let key = testing::channel(things.key, person);
    if home.asks(&key, "athanor.get", raw(json!({}))).await.is_ok() {
        left.push("the key they had calls again".to_owned());
    }
    if offered().await {
        left.push("what they shared is shared again".to_owned());
    }
    assert!(left.is_empty(), "{left:#?}");
}

/// `suspended_by` and sanctum.md §4.5: a standing that was suspended with its
/// person's place in the home is theirs to give back, once they are let in.
#[tokio::test]
async fn what_ended_with_a_persons_place_is_theirs_to_give_back() {
    let (home, rules) = (a_home(), Rules::read());
    let me = home.alice().await;
    let mut wrong = Vec::new();
    let mut number = 0;
    for kind in StandingKind::ALL {
        for reason in ["person_denied", "athanor_archived"] {
            number += 1;
            let bot = EntryId::mint(1, numbered(number));
            let effects = authority::tables().effects(kind);
            let made = made(number, kind, &effects, Some(reason));
            let id = stands(&home.sanctum, person_of(&me), bot, made).await;
            let refused = home.turns(&me, (kind, id, bot), Turn::GiveBack, None).await;
            let should = turned(rules, ("suspended", Some(reason)), Turn::GiveBack);
            assert_eq!(should.0, "active");
            if refused || home.stands_at(id).await.0 != should {
                wrong.push(format!("{kind:?}, {reason}"));
            }
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}

/// `refusals.fresh`: a change that waits for its signature is answered so
/// whoever its caller is, a person's device as their session. `settlements`:
/// a device answers from the kernel, where a change is signed.
#[tokio::test]
async fn a_device_is_asked_to_sign_as_a_session_is() {
    let home = a_home();
    let me = home.alice().await;
    let mut things = home.things(&me, &me, 1).await;
    // A device its person let in, connected under its certificate.
    let device = device_of(&home.lets_device_in(&me, &alice()).await);
    let mut wrong = Vec::new();
    for decl in each(&home).into_iter().filter(|it| it.fresh.is_some()) {
        let name = decl.name.as_str();
        home.readies(&me, &me, name, &mut things).await;
        let came = home.asks(&device, name, raw(args(name, &things))).await;
        if came.as_ref().err().and_then(GateRejection::card).is_none() {
            wrong.push(format!("{name}: {:?}", why_not(&came)));
        }
    }
    // One their session raised, signed by the device's own key.
    let card = asked(
        home.asks(&me, "key.create", raw(args("key.create", &things)))
            .await,
    );
    let signing = home.card(&me, card).await.signing.unwrap();
    let signed = json!({
        "card": card, "revision": 0, "verdict": "sign", "signed": alice().device_signs(&signing),
    });
    let came = home.settle(&device, raw(signed)).await;
    if came.is_err() {
        wrong.push(format!("system.settle, sign: {:?}", why_not(&came)));
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}

/// SECURITY.md §4: the first step that fails ends the call. Whoever calls in
/// a session that is over is told that, and nothing of who sits where.
#[tokio::test]
async fn a_session_that_is_over_is_told_so_before_anything_else() {
    let home = a_home();
    let me = home.alice().await;
    let over = home.session_of(person_of(&me)).await;
    home.signs_out(&over).await;
    let (sits, not) = [1, 2].map(|n| SharedThreadId::mint(1, numbered(n))).into();
    testing::seat(&home.sanctum, sits, person_of(&me)).await;
    let mut came = Vec::new();
    for thread in [sits, not] {
        let args = raw(json!({ "thread": thread }));
        came.push(why_not(
            &home.asks(&over, "shared_thread.people", args).await,
        ));
    }
    let ended = at(Class::Unauthenticated, "right_ended", Stage::Whose);
    assert_eq!(came, [Some(ended.clone()), Some(ended)]);
}

/// sanctum.md §5: nobody is told why something of another's is not theirs. A
/// credential that is stored under the id of somebody else's is refused as
/// anything of theirs is.
#[tokio::test]
async fn an_id_that_is_anothers_credential_is_told_to_nobody() {
    let (home, signer) = (a_home(), Signer(alice()));
    let me = home.alice().await;
    let (owner, _) = lodger(&home.sanctum, 1_000, false).await;
    let owner = home.session_of(owner).await;
    let theirs = home.things(&me, &owner, 1).await;
    // The second revision of what is another's, and of what never was.
    let mut came = Vec::new();
    for entry in [theirs.entry, EntryId::mint(9, numbered(9))] {
        let args = a_key("Mine", "api_key", &entry.to_string(), 2);
        let card = home.signed_for(&signer, &me, "vault.put", &args).await;
        let call = with(card.unwrap(), args);
        came.push(why_not(&home.asks(&me, "vault.put", call).await));
    }
    assert_eq!(came[0], came[1]);
}

/// `replay: keyed`: whoever makes a call again under its key is answered
/// what the first was, where it administers the home as anywhere.
#[tokio::test]
async fn a_repeat_of_what_administers_the_home_is_answered_as_its_first() {
    let (home, signer) = (a_home(), Signer(alice()));
    let me = home.alice().await;
    let mut wrong = Vec::new();
    for (number, decl) in (1..).zip(each(&home)) {
        if decl.scope != ScopeClass::Home || decl.replay != Replay::Keyed {
            continue;
        }
        let name = decl.name.as_str();
        let args = args(name, &home.things(&me, &me, number).await);
        let card = home.signed_for(&signer, &me, name, &args).await;
        let first = answer(home.asks(&me, name, under(name, card, &args)).await);
        let again = home.asks(&me, name, under(name, card, &args)).await;
        let refused = why_not(&again);
        if refused.is_some() || answer(again) != first {
            wrong.push(format!("{name}: {refused:?}"));
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}

/// Every refusal of somebody's call is recorded. One that a repeat is refused
/// with is one.
#[tokio::test]
async fn a_repeat_that_is_refused_is_written_down() {
    let home = a_home();
    let me = home.alice().await;
    let guest = || keyed("one", json!({ "label": "A guest" }));
    answer(home.asks(&me, "invitation.create", guest()).await);
    let since = last_decision(&home.sanctum).await;
    let refused = home
        .asks(&me, "invitation.create", guest())
        .await
        .unwrap_err();
    let written = decisions(&home.sanctum, since).await;
    let written: Vec<_> = written.into_iter().map(|it| it.refusal).collect();
    assert_eq!(written, [Some(refused.refusal().clone())]);
}
