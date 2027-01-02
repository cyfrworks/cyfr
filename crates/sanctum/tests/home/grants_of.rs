// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a person signs for with a tool server and with a program: which
//! credentials each is given by that, to whom and where, and everything that
//! ends it.

use arca::{AthanorGrant, WriteTx};
use prima::Reason;
use prima::op::Fresh;
use prima::placement::Placement;
use prima::task::BoxFuture;
use prima::teller::{Answer, CredentialKind, Envelope, SessionOwner, TellerRefusal};
use sanctum::cards::{
    Allowed, Cards, Defined, Definition, EntryField, Program, ProgramKey, ProviderAsk, ToolServer,
};
use sanctum::testing::{
    Shown, defined, departs, disclosed, enters_anew, gives_to, lets, lets_in, makes, neighbour,
    renews, suspends,
};
use sanctum::{Addresses, Reader, VaultEntry};

use super::door::gives_back;
use super::*;

const OTHER: &str = "ent_01a09fee-045b-770b-b745-a62792bb8797";
/// Where the test's tool server is, within what its credential is bound to.
const URL: &str = "https://api.example.com/mcp?room=1";

/// Connecting a tool server, by the name and in the shape Opus declares it.
pub(super) struct Connect;
/// Adding a program, the same.
pub(super) struct Add;
/// Something else that is signed for, and shows all that connecting does.
pub(super) struct Issue;

/// Arguments as their owner reads them, which the Gate only shows.
#[derive(serde::Deserialize)]
#[serde(transparent)]
pub(super) struct Any(#[allow(dead_code, reason = "a card shows them")] Value);

impl Bounded for Any {
    fn check(&self) -> Result<(), OutOfBounds> {
        Ok(())
    }
}

const fn defining(
    name: OpName,
    (arg, kind): (&'static str, &'static str),
    labels: &'static [(&'static str, &'static str)],
) -> OpDecl {
    let resource = Some(Resource { arg, kind });
    let mut decl = declared(name, Effect::Write, &[Plane::External], resource);
    decl.fresh = Some(Fresh::ProgramDefinition);
    decl.labels = labels;
    decl
}

impl Operation for Connect {
    const NAME: OpName = OpName::declared("toolserver.create");
    const DECL: &'static OpDecl = &defining(
        Self::NAME,
        ("server", "toolserver"),
        &[("server", "Name"), ("at", "Address")],
    );
    type Args = Any;
    type Answer = ();

    fn thread(_args: &Any) -> Option<ThreadRef> {
        None
    }
}

impl Operation for Add {
    const NAME: OpName = OpName::declared("program.create");
    const DECL: &'static OpDecl = &defining(
        Self::NAME,
        ("program", "program"),
        &[
            ("program", "Name"),
            ("environment", "Environment variables"),
            ("keys", "Provider keys"),
        ],
    );
    type Args = Any;
    type Answer = ();

    fn thread(_args: &Any) -> Option<ThreadRef> {
        None
    }
}

impl Operation for Issue {
    const NAME: OpName = OpName::declared("test.issue");
    const DECL: &'static OpDecl = &{
        let mut decl = defining(Self::NAME, ("server", "toolserver"), Connect::DECL.labels);
        decl.fresh = Some(Fresh::CredentialIssuance);
        decl
    };
    type Args = Any;
    type Answer = ();

    fn thread(_args: &Any) -> Option<ThreadRef> {
        None
    }
}

fn id(entry: &str) -> EntryId {
    EntryId::parse(entry).unwrap()
}

fn digest(said: &str) -> Digest {
    Digest::of(said.as_bytes())
}

/// Every one whose definition does not have the credentials it asks for,
/// whatever it lacks.
fn not_confirmed() -> Refusal {
    Refusal::new(
        Class::Forbidden,
        Reason::new("definition_not_confirmed"),
        "Confirm this again before it uses your credential.",
    )
}

fn not_signed() -> Refusal {
    Refusal::new(
        Class::Conflict,
        Reason::new("confirmation_not_signed"),
        "This wasn't confirmed.",
    )
}

fn no_credential() -> Refusal {
    Refusal::new(
        Class::NotFound,
        Reason::new("no_credential_fits"),
        "No credential you can use fits this request.",
    )
}

fn not_for_server() -> Refusal {
    Refusal::new(
        Class::InvalidArgument,
        Reason::new("server_credential_elsewhere"),
        "There is no such credential that you can use and that may be sent to this address.",
    )
}

fn ended() -> Refusal {
    Refusal::new(
        Class::Unauthenticated,
        Reason::new("right_ended"),
        "You can no longer do this here.",
    )
    .at(Stage::Whose)
}

fn docs() -> ToolServer {
    ToolServer {
        name: "docs".to_owned(),
        definition: digest("docs, as it was signed for"),
        url: URL.to_owned(),
        entry: id(KEY),
        placement: Placement::declared("authorization: Bearer {}"),
    }
}

/// The variable `name`, which holds `field` of `entry`.
fn field(name: &str, entry: &str, field: &str) -> EntryField {
    EntryField {
        variable: name.to_owned(),
        entry: id(entry),
        named: Some(field.to_owned()),
    }
}

/// A program two variables of which are the one field of a credential, and
/// one another's.
fn coder() -> Program {
    Program {
        name: "coder".to_owned(),
        server: "srv_1".to_owned(),
        definition: digest("coder, as it was signed for"),
        environment: vec![
            field("TOKEN", OTHER, "value"),
            field("API_KEY", KEY, "value"),
            field("AGAIN", OTHER, "value"),
        ],
        keys: Vec::new(),
    }
}

/// Where the test's provider is, within what its credential is bound to.
const PROVIDER: &str = "https://api.example.com/llm";
/// What a program asks there, where a test says nothing else.
const MESSAGES: &str = "https://api.example.com/llm/v1/messages";

fn key(entry: &str, url: &str) -> ProgramKey {
    ProgramKey {
        provider: "Anthropic",
        entry: id(entry),
        url: url.to_owned(),
        placement: Placement::declared("authorization: Bearer {}"),
        asks: &[ProviderAsk {
            method: Method::Post,
            path: "/v1/messages",
            is_of_model: true,
        }],
    }
}

/// A program that is shown nothing, and asks a provider with a key.
fn thinker() -> Program {
    Program {
        name: "thinker".to_owned(),
        server: "srv_2".to_owned(),
        definition: digest("thinker, as it was signed for"),
        environment: Vec::new(),
        keys: vec![key(KEY, PROVIDER)],
    }
}

fn thinker_with_none() -> Program {
    Program {
        keys: Vec::new(),
        ..thinker()
    }
}

/// What a person sends to connect `server`, or to add `program`.
fn connects(server: &ToolServer) -> Value {
    let attached = json!({ "entry": server.entry, "header": "authorization" });
    let at = json!({ "url": { "url": server.url, "attached": attached } });
    json!({ "server": server.name, "at": at })
}

fn adds(program: &Program) -> Value {
    let variables = program.environment.iter();
    let variables: Vec<_> = variables
        .map(|it| {
            let shown = json!({ "entry": it.entry, "field": it.field() });
            json!({ "name": it.variable, "is": { "credential": shown } })
        })
        .collect();
    let keys = program.keys.iter();
    let keys: Vec<_> = keys
        .map(|it| json!({ "provider": it.provider, "url": it.url, "entry": it.entry }))
        .collect();
    json!({ "program": program.name, "environment": variables, "keys": keys })
}

/// What a person sends for `definition`.
fn sent(definition: &Definition) -> Value {
    match definition {
        Definition::ToolServer(server) => connects(server),
        Definition::Program(program) => adds(program),
    }
}

/// A home with Alice, who administers it, and Bob, who has two credentials
/// that code may see.
struct Two {
    home: Home,
    alice: Caller,
    bob: Caller,
}

impl Two {
    async fn new() -> Self {
        let home = home();
        let alice = home.alice().await;
        lets_in(&home.sanctum, &bob()).await;
        let bob = home.signs_in(&testing::bob()).await.unwrap().0;
        let two = Self { home, alice, bob };
        two.keeps(KEY, "OpenAI", true).await;
        two.keeps(OTHER, "Tokens", true).await;
        two
    }

    fn him(&self) -> PersonId {
        person_of(&self.bob)
    }

    /// Bob's vault keeps `entry`, bound to where the tool server is.
    async fn keeps(&self, entry: &str, name: &str, disclosable: bool) {
        let kind = CredentialKind::ApiKey;
        self.keeps_a(kind, entry, name, disclosable).await;
    }

    /// Bob stores `args`, and is shown the card for it first.
    async fn stores(&self, args: Value) -> Card {
        let card = asked(self.home.put(&self.bob, raw(args.clone())).await);
        let shown = self.home.card(&self.bob, card).await;
        answer(self.home.signs(&self.bob, &bob(), card).await);
        self.home.seals();
        answer(self.home.put(&self.bob, with(card, args)).await);
        shown
    }

    async fn keeps_a(&self, kind: CredentialKind, entry: &str, name: &str, disclosable: bool) {
        let mut said = a_key(name, "api_key", entry, 1);
        let entry = VaultEntry {
            entry: id(entry),
            revision: 1,
            name: name.to_owned(),
            destination: serde_json::from_value(said["destination"].take()).unwrap(),
            placement: Some(Placement::declared("authorization: Bearer {}")),
            disclosable,
            live: true,
            entered: 1,
            expires_at: None,
        };
        testing::store(&self.home.sanctum, self.him(), kind, entry).await;
    }

    /// One call of `O` with `args`, which Bob signed for.
    async fn signed<O: Operation<Args = Any, Answer = ()>>(&self, args: &Value) -> Admitted<O> {
        let gate = self.home.sanctum.gate();
        let card = asked(done::<O>(gate, &self.bob, raw(args.clone())).await);
        answer(self.home.signs(&self.bob, &bob(), card).await);
        let call = gate.admit::<O>(&self.bob, with(card, args.clone())).await;
        call.unwrap()
    }

    /// Has `definition` be given what it names, by a call of `O` with `args`
    /// that Bob signed for.
    async fn defines_under<O: Operation<Args = Any, Answer = ()>>(
        &self,
        args: Value,
        definition: &Definition,
    ) -> Result<(), Refusal> {
        let (cards, its) = (self.home.sanctum.cards(), definition.clone());
        let call = self.signed::<O>(&args).await;
        let defined = self.home.sanctum.store().write(Lane::Normal, move |tx| {
            let signed = call.consume_confirmation(tx)?;
            cards.define(tx, &call, signed, &its)
        });
        defined.await?;
        self.has(definition);
        Ok(())
    }

    /// What owns `definition` has it as it is.
    fn has(&self, definition: &Definition) {
        let named = match definition {
            Definition::ToolServer(it) => (false, it.name.clone()),
            Definition::Program(it) => (true, it.server.clone()),
        };
        let mut signed = self.home.open.signed.lock().unwrap();
        signed.insert(named, definition.clone());
    }

    /// The same, by the call that is signed for a thing of its kind.
    async fn defines_by(&self, args: Value, definition: &Definition) -> Result<(), Refusal> {
        match definition {
            Definition::ToolServer(_) => self.defines_under::<Connect>(args, definition).await,
            Definition::Program(_) => self.defines_under::<Add>(args, definition).await,
        }
    }

    async fn defines(&self, definition: &Definition) -> Result<(), Refusal> {
        self.defines_by(sent(definition), definition).await
    }

    /// Both, given what they were signed for with.
    async fn with_both() -> Self {
        let two = Self::new().await;
        for definition in both() {
            assert_eq!(two.defines(&definition).await, Ok(()));
        }
        two
    }

    /// What `ask` comes to for a run of `person`'s, in their own athanor.
    async fn within<T: Send + 'static>(
        &self,
        person: PersonId,
        ask: impl for<'x> FnOnce(&WriteTx<'x>, &Cards, &AthanorGrant<'x>) -> Result<T, Refusal>
        + Send
        + 'static,
    ) -> Result<T, Refusal> {
        let run = RunId::mint(1, [0xee; 10]);
        self.home.open.runs.lock().unwrap().insert((run, 1));
        let claim = Execution::Run {
            run,
            attempt: Generation::FIRST,
        };
        let sanctum = self.home.sanctum.clone();
        let asked = self.home.sanctum.store().write(Lane::Normal, move |tx| {
            let grant = sanctum.enter_execution(tx, person, claim, None)?;
            ask(tx, &sanctum.cards(), &grant)
        });
        asked.await
    }

    /// The credential a request of `person`'s run to `server` has attached.
    async fn attaches(
        &self,
        person: PersonId,
        server: &ToolServer,
        method: Method,
    ) -> Result<Option<EntryId>, Refusal> {
        let server = server.clone();
        let leave = self.within(person, move |tx, cards, me| {
            cards.tool_server(tx, me, &server, method, digest("a request"))
        });
        let (attached, shown) = lets(leave.await?, Reader::Session(self.session()));
        assert_eq!(shown, None);
        Ok(attached)
    }

    /// The credential a request with `method` to `url` of the program
    /// `program` has attached, asked by `person`'s run with its `key`.
    async fn asks(
        &self,
        person: PersonId,
        (program, key): (&Program, &ProgramKey),
        (method, url): (Method, &str),
    ) -> Result<Option<EntryId>, Refusal> {
        let reader = Reader::Session(self.session_of(program).await);
        let (program, key, url) = (program.clone(), key.clone(), url.to_owned());
        let leave = self.within(person, move |tx, cards, me| {
            let line = digest("a request");
            cards.program_key(tx, me, (&program, &key), (method, &url), line)
        });
        let (attached, shown) = lets(leave.await?, reader);
        assert_eq!(shown, None);
        Ok(attached)
    }

    /// Bob's session of `program`, once the home's rows are free to be read.
    async fn session_of(&self, program: &Program) -> SessionOwner {
        let kept = testing::athanor_kept(&self.home.sanctum, self.him());
        Self::session_in(kept.await, program)
    }

    /// Bob's session of `coder`.
    fn session(&self) -> SessionOwner {
        Self::session_in(self.athanor(), &coder())
    }

    fn session_in(athanor: prima::AthanorId, program: &Program) -> SessionOwner {
        SessionOwner {
            athanor,
            server: program.server.clone(),
            generation: 1,
            epoch: 1,
            boot: "boot".to_owned(),
        }
    }

    fn athanor(&self) -> prima::AthanorId {
        let (him, sanctum) = (self.him(), &self.home.sanctum);
        ready(testing::athanor_kept(sanctum, him)).expect("the rows are in memory")
    }

    /// What `program` is shown in the session `to`, asked by `person`'s run.
    async fn shows(
        &self,
        person: PersonId,
        program: &Program,
        to: &SessionOwner,
    ) -> Result<Vec<Option<Shown>>, Refusal> {
        let (program, session) = (program.clone(), to.clone());
        let leaves = self.within(person, move |tx, cards, me| {
            cards.program_session(tx, me, &program, &session)
        });
        let shown = |leave: Allowed| {
            let (attached, shown) = lets(leave, Reader::Session(to.clone()));
            assert_eq!(attached, None);
            shown
        };
        Ok(leaves.await?.into_iter().map(shown).collect())
    }

    /// Whether each of the two is still given what it was: every leave there
    /// is, or the one refusal.
    async fn stands(&self, definition: &Definition) -> Result<(), Refusal> {
        match definition {
            Definition::ToolServer(server) => {
                let attached = self.attaches(self.him(), server, Method::Post).await?;
                assert_eq!(attached, Some(server.entry));
            }
            Definition::Program(program) => {
                let of = self.session_of(program).await;
                let shown = self.shows(self.him(), program, &of).await?;
                assert!(shown.iter().all(Option::is_some));
                assert_eq!(shown.len(), program.environment.len());
                let may = program.clone();
                let may = self.within(self.him(), move |tx, cards, me| {
                    cards.program_may(tx, me, &may).map(|held| held.len())
                });
                let may = may.await;
                for key in &program.keys {
                    let to = (Method::Post, &*format!("{}/v1/messages", key.url));
                    let attached = self.asks(self.him(), (program, key), to).await?;
                    assert_eq!(attached, Some(key.entry));
                }
                assert_eq!(may, Ok(program.environment.len()));
            }
        }
        Ok(())
    }

    /// Bob's standing answers, without their ids.
    async fn answers(&self) -> Vec<Value> {
        let mut stands = self.home.stands(&self.bob).await;
        for answer in &mut stands {
            answer.as_object_mut().unwrap().remove("answer");
        }
        stands
    }

    /// The home lets Bob in no more, and then again.
    async fn removes_and_lets_back(&self) {
        let (sanctum, him) = (self.home.sanctum.clone(), self.him());
        let store = self.home.sanctum.store();
        let gone = store.write(Lane::Control, move |tx| departs(&sanctum, tx, him));
        gone.await.unwrap();
        for definition in both() {
            assert_eq!(self.stands(&definition).await, Err(ended()));
        }
        super::door::lets_back(&self.home, &self.alice, &bob()).await;
    }
}

fn both() -> [Definition; 3] {
    [
        Definition::ToolServer(docs()),
        Definition::Program(coder()),
        Definition::Program(thinker()),
    ]
}

/// Each is given the credentials that were signed for with it: a server one
/// attached to its requests, a program its own disclosed to its session,
/// written down there. Its person reads both among their standing answers.
#[tokio::test]
async fn what_is_signed_for_is_given_its_credentials() {
    let two = Two::with_both().await;
    let him = two.him();
    let mut expected = vec![
        json!({
            "caller": "Tool server docs", "line": "credential",
            "about": "Use “OpenAI” at api.example.com", "may_be_for_any": false,
        }),
        json!({
            "caller": "Program coder", "line": "secret",
            "about": "Show value of “OpenAI”", "may_be_for_any": false,
        }),
        json!({
            "caller": "Program coder", "line": "secret",
            "about": "Show value of “Tokens”", "may_be_for_any": false,
        }),
        json!({
            "caller": "Program thinker", "line": "credential",
            "about": "Use “OpenAI” at api.example.com", "may_be_for_any": false,
        }),
    ];
    let mut answers = two.answers().await;
    let by_all = |it: &Value| it.to_string();
    expected.sort_by_key(by_all);
    answers.sort_by_key(by_all);
    assert_eq!(answers, expected);

    // The teller is handed the entry's own envelope, for that one request.
    let server = docs();
    let leave = two.within(him, move |tx, cards, me| {
        cards.tool_server(tx, me, &server, Method::Post, digest("a request"))
    });
    let leave = leave.await.unwrap();
    assert_eq!(leave.line(), digest("a request"));
    let head = Answer::Head {
        status: 200,
        headers: Vec::new(),
    };
    let _ = two.home.teller.clone().answers(Ok(head));
    let custody = two.home.sanctum.custody();
    let sent = testing::custody::sends(custody, leave, to_example()).await;
    assert_eq!(sent.map(|it| it.status).map_err(|why| why.class), Ok(200));
    let asked = two.home.teller.asked();
    let Some((Job::Send { binding, .. }, _)) = asked.last() else {
        panic!("{asked:?}")
    };
    assert_eq!((binding.entry, binding.athanor), (id(KEY), two.athanor()));

    // Each variable has a leave of its own, in the environment's order, and
    // one row says each thing that was shown.
    let session = two.session();
    let row = |entry, field: &str| (id(entry), 1, field.to_owned());
    let (token, key) = (row(OTHER, "value"), row(KEY, "value"));
    let reader = || Reader::Session(two.session());
    assert_eq!(disclosed(&two.home.sanctum, reader()).await, []);
    let shown = two.shows(him, &coder(), &session).await.unwrap();
    assert_eq!(
        shown,
        [Some(token.clone()), Some(key.clone()), Some(token.clone())]
    );
    let mut kept = disclosed(&two.home.sanctum, reader()).await;
    kept.sort();
    let mut expected = vec![token, key];
    expected.sort();
    assert_eq!(kept, expected);
    // Another lifetime of the service is another reader.
    let later = SessionOwner {
        boot: "another".to_owned(),
        ..session
    };
    let to_later = Reader::Session(later);
    assert_eq!(disclosed(&two.home.sanctum, to_later).await, []);
}

/// A signature gives what it showed as it showed it. One for a server
/// defines no program, which would be shown what the server was only to
/// have attached. A credential goes with the field that was shown beside it
/// and with no other one's, a server's with the address it was shown at,
/// and the thing is the one the card is of, whatever else it says.
#[tokio::test]
async fn a_definition_is_given_nothing_its_signature_showed_as_something_else() {
    const BUNDLE: &str = "ent_01a09fee-045b-770b-b745-a62792bb8792";
    const MORE: &str = "ent_01a09fee-045b-770b-b745-a62792bb8793";
    let two = Two::new().await;
    for (bundle, name) in [(BUNDLE, "App"), (MORE, "More")] {
        two.keeps_a(CredentialKind::Bundle, bundle, name, true)
            .await;
    }
    let holds = |environment: Vec<EntryField>| Program {
        environment,
        ..coder()
    };
    let program = |it: Program| Definition::Program(it);

    // A server's signature, and a program that would be shown its key.
    let shown_key = program(Program {
        name: docs().name,
        ..holds(vec![field("V0", KEY, "value")])
    });
    let by_a_server = two.defines_under::<Connect>(connects(&docs()), &shown_key);
    assert_eq!(by_a_server.await, Err(not_signed()));
    // And a program's, for a server.
    let mut named = adds(&holds(vec![field("V0", KEY, URL)]));
    named["program"] = json!(docs().name);
    let a_server = Definition::ToolServer(docs());
    let by_a_program = two.defines_under::<Add>(named, &a_server);
    assert_eq!(by_a_program.await, Err(not_signed()));

    // One field of a bundle was shown, and another is asked for.
    let signed = adds(&holds(vec![field("V0", BUNDLE, "client_id")]));
    let other_field = program(holds(vec![field("V0", BUNDLE, "client_secret")]));
    let refused = two.defines_by(signed, &other_field).await;
    assert_eq!(refused, Err(not_signed()));
    // Two were shown, each with its own field.
    let both = vec![field("V0", BUNDLE, "client_id"), field("V1", MORE, "token")];
    for others in [
        [field("V0", BUNDLE, "token"), field("V1", MORE, "client_id")],
        // And each in its own variable.
        [field("V1", BUNDLE, "client_id"), field("V0", MORE, "token")],
    ] {
        let others = program(holds(others.into()));
        let refused = two.defines_by(adds(&holds(both.clone())), &others);
        assert_eq!(refused.await, Err(not_signed()));
    }
    // Where no field was shown none is given by its name, of a bundle or of a
    // credential of one value.
    let unnamed = |entry: &str| {
        let shown = json!({ "name": "V0", "is": { "credential": { "entry": entry } } });
        json!({ "program": coder().name, "environment": [shown] })
    };
    let of_a_bundle = program(holds(vec![field("V0", BUNDLE, "client_secret")]));
    let of_one_value = program(holds(vec![field("V0", KEY, "value")]));
    for (entry, its) in [(BUNDLE, of_a_bundle), (KEY, of_one_value)] {
        let refused = two.defines_by(unnamed(entry), &its).await;
        assert_eq!(refused, Err(not_signed()), "{entry}");
    }

    // What was shown as a variable is attached nowhere, though it is called
    // by an address, and what was shown at an address is no variable's.
    let shown = |environment, keys| Program {
        environment,
        keys,
        ..coder()
    };
    let variable = shown(vec![field("V0", KEY, "value")], Vec::new());
    let attached = shown(Vec::new(), vec![key(KEY, PROVIDER)]);
    let as_a_field = shown(vec![field("Anthropic", KEY, "value")], Vec::new());
    for (signed, other) in [(&variable, &attached), (&attached, &as_a_field)] {
        let other = program(other.clone());
        let refused = two.defines_by(adds(signed), &other).await;
        assert_eq!(refused, Err(not_signed()));
    }

    // Another text of the card is not what it is of.
    let variable = program(Program {
        name: "V0".to_owned(),
        ..holds(both.clone())
    });
    let refused = two.defines_by(adds(&holds(both.clone())), &variable).await;
    assert_eq!(refused, Err(not_signed()));
    let header = Definition::ToolServer(ToolServer {
        name: "authorization".to_owned(),
        ..docs()
    });
    let refused = two.defines_by(connects(&docs()), &header).await;
    assert_eq!(refused, Err(not_signed()));
    // A credential that is shown beside an address is not shown at it.
    let beside = json!({ "server": KEY, "at": { "url": { "url": URL } } });
    let named_so = Definition::ToolServer(ToolServer {
        name: KEY.to_owned(),
        ..docs()
    });
    let refused = two.defines_by(beside, &named_so).await;
    assert_eq!(refused, Err(not_signed()));
    assert!(two.answers().await.is_empty());

    // Each as it was shown is given.
    assert_eq!(two.defines(&program(holds(both))).await, Ok(()));
    let one = program(holds(vec![EntryField {
        named: None,
        ..field("V0", KEY, "value")
    }]));
    assert_eq!(two.defines_by(unnamed(KEY), &one).await, Ok(()));
}

/// Two credentials may read the same on a card: their names differ in what nobody
/// sees. The one that was on it is given, and the other one never is, to a program in
/// either way and to a tool server alike.
#[tokio::test]
async fn of_two_credentials_that_are_called_the_same_the_one_that_was_signed_for_is_given() {
    const TWIN: &str = "ent_01a09fee-045b-770b-b745-a62792bb8790";
    let two = Two::new().await;
    two.keeps(TWIN, "Open\u{200b}AI", true).await;
    let held = |entry: &str| {
        Definition::Program(Program {
            environment: vec![field("API_KEY", entry, "value")],
            ..coder()
        })
    };
    let attached = |entry: &str| {
        Definition::Program(Program {
            keys: vec![key(entry, PROVIDER)],
            ..thinker()
        })
    };
    let served = |entry: &str| {
        Definition::ToolServer(ToolServer {
            entry: id(entry),
            ..docs()
        })
    };
    for given in [&held as &dyn Fn(&str) -> Definition, &attached, &served] {
        for (shown, other) in [(KEY, TWIN), (TWIN, KEY)] {
            let (shown, other) = (given(shown), given(other));
            let refused = two.defines_by(sent(&shown), &other).await;
            assert_eq!(refused, Err(not_signed()), "{other:?}");
            assert_eq!(two.defines(&shown).await, Ok(()));
        }
    }
}

/// A key of a program is attached at the address its person was shown it at and
/// below, by the methods and the paths its credential may go by, and nowhere
/// else. One that may never be shown to code is a key like any other.
#[tokio::test]
async fn a_key_of_a_program_goes_to_the_address_it_was_signed_for_with() {
    const HIDDEN: &str = "ent_01a09fee-045b-770b-b745-a62792bb8790";
    let two = Two::new().await;
    let him = two.him();
    two.keeps(HIDDEN, "Hidden", false).await;
    let other_url = "https://api.example.com/other";
    let program = Program {
        keys: vec![key(HIDDEN, PROVIDER), key(OTHER, other_url)],
        ..thinker()
    };
    let definition = Definition::Program(program.clone());

    // Each address was shown with its own credential, and is given no other's.
    let swapped = Definition::Program(Program {
        keys: vec![key(OTHER, PROVIDER), key(HIDDEN, other_url)],
        ..program.clone()
    });
    let refused = two.defines_by(adds(&program), &swapped).await;
    assert_eq!(refused, Err(not_signed()));
    // One that goes nowhere near is none that fits, and nor is one that is to
    // be sent to another scheme or port than its own.
    for url in [
        "https://example.com/llm",
        "http://api.example.com/llm",
        "https://api.example.com:8443/llm",
        "api.example.com",
        "",
    ] {
        let elsewhere = Program {
            keys: vec![key(HIDDEN, url)],
            ..thinker()
        };
        let refused = two.defines(&Definition::Program(elsewhere)).await;
        assert_eq!(refused, Err(no_credential()), "{url}");
    }
    assert!(two.answers().await.is_empty());

    assert_eq!(two.defines(&definition).await, Ok(()));
    assert_eq!(two.stands(&definition).await, Ok(()));
    let asks = async |key: &ProgramKey, method, url: &str| {
        two.asks(him, (&program, key), (method, url)).await
    };
    let (hidden, other) = (&program.keys[0], &program.keys[1]);
    for past in ["/v1/messages", "/v1/messages?beta=true"] {
        let url = format!("{PROVIDER}{past}");
        let attached = asks(hidden, Method::Post, &url).await;
        assert_eq!(attached, Ok(Some(hidden.entry)), "{url}");
    }
    for (key, method, url) in [
        (hidden, Method::Get, format!("{PROVIDER}/v1/models")),
        (hidden, Method::Post, other_url.to_owned()),
        (other, Method::Post, format!("{PROVIDER}/v1")),
        // Nor to anything there that a program does not ask.
        (hidden, Method::Post, PROVIDER.to_owned()),
        (hidden, Method::Post, format!("{PROVIDER}/v1/files")),
        (
            hidden,
            Method::Post,
            format!("{PROVIDER}/v1/messages/batches"),
        ),
        (hidden, Method::Post, format!("{PROVIDER}more/v1")),
        (hidden, Method::Post, format!("{PROVIDER}/../other")),
        (hidden, Method::Post, format!("{PROVIDER}/%2e%2e/other")),
        (hidden, Method::Post, format!("{PROVIDER}//v1")),
        (
            hidden,
            Method::Post,
            "https://example.com/llm/v1".to_owned(),
        ),
        (hidden, Method::Post, "https://api.example.com".to_owned()),
        (hidden, Method::Post, String::new()),
    ] {
        let refused = asks(key, method, &url).await;
        assert_eq!(refused, Err(not_confirmed()), "{method:?} {url}");
    }
    // A key it was not given, and the same program defined otherwise.
    let anothers = key(KEY, PROVIDER);
    let to = (Method::Post, MESSAGES);
    let refused = two.asks(him, (&program, &anothers), to).await;
    assert_eq!(refused, Err(not_confirmed()));
    let otherwise = Program {
        definition: digest("another"),
        ..program.clone()
    };
    let refused = two.asks(him, (&otherwise, hidden), to).await;
    assert_eq!(refused, Err(not_confirmed()));
    // And nobody else's run asks with it.
    let hers = two
        .asks(person_of(&two.alice), (&program, hidden), to)
        .await;
    assert_eq!(hers, Err(not_confirmed()));

    // Two providers behind one address share the one credential of it.
    let shared = Program {
        keys: vec![key(HIDDEN, PROVIDER), key(HIDDEN, PROVIDER)],
        ..thinker()
    };
    let definition = Definition::Program(shared);
    assert_eq!(two.defines(&definition).await, Ok(()));
    assert_eq!(two.answers().await.len(), 1);
}

/// What a program asks a provider that is asked as OpenAI is.
const RESPONSES: &[ProviderAsk] = &[
    asks(Method::Post, "/responses"),
    asks(Method::Post, "/chat/completions"),
    asks(Method::Get, "/models"),
];

const fn asks(method: Method, path: &'static str) -> ProviderAsk {
    ProviderAsk {
        method,
        path,
        is_of_model: matches!(method, Method::Post),
    }
}

/// A program is given no key that may go to nothing it asks its provider, and is told
/// why. Of one that may go to some of that, its person is told to what.
#[tokio::test]
async fn a_key_is_of_use_to_something_that_its_program_asks() {
    const FILES: &str = "ent_01a09fee-045b-770b-b745-a62792bb8790";
    let program = Program {
        keys: vec![ProgramKey {
            asks: RESPONSES,
            ..key(FILES, PROVIDER)
        }],
        ..thinker()
    };
    let program = Definition::Program(program);
    for (paths, about) in [
        (vec!["/llm/files", "/llm/response"], None),
        // By no such method.
        (vec!["/llm/models"], None),
        (
            vec!["/llm/responses/x", "/llm/chat"],
            Some("/llm/chat/completions"),
        ),
        (
            vec!["/llm"],
            Some("/llm/responses and /llm/chat/completions"),
        ),
    ] {
        let two = Two::new().await;
        let mut stored = a_key("Files", "api_key", FILES, 1);
        stored["destination"]["paths"] = json!(paths);
        let entry = VaultEntry {
            entry: id(FILES),
            revision: 1,
            name: "Files".to_owned(),
            destination: serde_json::from_value(stored["destination"].take()).unwrap(),
            placement: Some(Placement::declared("authorization: Bearer {}")),
            disclosable: false,
            live: true,
            entered: 1,
            expires_at: None,
        };
        let (him, kind) = (two.him(), CredentialKind::ApiKey);
        testing::store(&two.home.sanctum, him, kind, entry).await;
        let defined = two.defines(&program).await;
        let Some(about) = about else {
            let why = defined.unwrap_err();
            assert_eq!(why.reason.as_str(), "credential_asks_no_model", "{paths:?}");
            continue;
        };
        assert_eq!(defined, Ok(()));
        let says = format!("Use “Files” at api.example.com, only for requests to {about}");
        assert_eq!(two.answers().await[0]["about"], json!(says));
    }
}

/// Why a key is not given to a program, and the way out of that: one that goes elsewhere
/// is none of that provider's, one that is sent otherwise is to be sent so, and with one
/// that only reads no model is asked. By which method a model is asked is its provider's.
#[tokio::test]
async fn a_program_is_told_why_it_is_not_given_a_key() {
    const FILES: &str = "ent_01a09fee-045b-770b-b745-a62792bb8790";
    const READ: &[ProviderAsk] = &[ProviderAsk {
        is_of_model: true,
        ..asks(Method::Get, "/ask")
    }];
    let (get, post) = (&["GET"][..], &["POST"][..]);
    let (bearer, header) = ("authorization: Bearer {}", "x-api-key: {}");
    let (here, other) = ("api.example.com", "other.example.com");
    for (host, methods, placement, asks, why) in [
        (
            here,
            get,
            bearer,
            RESPONSES,
            Some("credential_asks_no_model"),
        ),
        (
            here,
            get,
            header,
            RESPONSES,
            Some("credential_placed_elsewhere"),
        ),
        (other, get, bearer, RESPONSES, Some("no_credential_fits")),
        (here, post, bearer, RESPONSES, None),
        (here, get, bearer, READ, None),
        (here, post, bearer, READ, Some("credential_asks_no_model")),
    ] {
        let two = Two::new().await;
        let mut stored = a_key("Files", "api_key", FILES, 1);
        stored["destination"]["hosts"] = json!([host]);
        stored["destination"]["methods"] = json!(methods);
        stored["placement"] = json!(placement);
        two.stores(stored).await;
        let program = Program {
            keys: vec![ProgramKey {
                asks,
                ..key(FILES, PROVIDER)
            }],
            ..thinker()
        };
        let came = two.defines(&Definition::Program(program.clone())).await;
        let came = came.map_err(|why| why.reason.as_str().to_owned());
        assert_eq!(came.err().as_deref(), why, "{host} {methods:?} {placement}");
        let opens = two.within(two.him(), move |tx, cards, me| {
            cards.program_may(tx, me, &program)
        });
        assert_eq!(opens.await.is_ok(), why.is_none(), "{host} {methods:?}");
    }
}

/// A tool server and a program's provider are each given only a credential
/// that is bound to go where they read it in a request, and its person is
/// told where that is.
#[tokio::test]
async fn a_definition_is_given_no_credential_that_goes_elsewhere_in_a_request() {
    let two = Two::new().await;
    let elsewhere = Placement::declared("x-api-key: {}");
    let server = Definition::ToolServer(ToolServer {
        placement: elsewhere.clone(),
        ..docs()
    });
    let provider = Definition::Program(Program {
        keys: vec![ProgramKey {
            placement: elsewhere,
            ..key(KEY, PROVIDER)
        }],
        ..thinker()
    });
    for definition in [&server, &provider] {
        let refused = two.defines(definition).await.unwrap_err();
        assert_eq!(refused.reason.as_str(), "credential_placed_elsewhere");
        let said = "sent as x-api-key: {}";
        assert!(refused.message.contains(said), "{}", refused.message);
    }
    assert!(two.answers().await.is_empty());
}

/// What was given a credential that says no place in a request any more, as
/// one does that was stored before it said one, is told what mends that. To
/// confirm the definition again would not. Nothing is said of the credential.
#[tokio::test]
async fn a_definition_says_how_its_credential_is_to_be_entered_again() {
    const WORK: &str = "ent_01a09fee-045b-770b-b745-a62792bb8790";
    let post = (Method::Post, MESSAGES);
    for kind in [CredentialKind::ApiKey, CredentialKind::Oauth] {
        let mends = match kind {
            CredentialKind::Oauth => "Connect it again",
            _ => "Replace it",
        };
        let two = Two::new().await;
        two.keeps_a(kind, WORK, "Work", false).await;
        let (server, program) = (
            ToolServer {
                entry: id(WORK),
                ..docs()
            },
            Program {
                keys: vec![key(WORK, PROVIDER)],
                ..thinker()
            },
        );
        for definition in [
            Definition::ToolServer(server.clone()),
            Definition::Program(program.clone()),
        ] {
            assert_eq!(two.defines(&definition).await, Ok(()));
        }
        testing::places(&two.home.sanctum, id(WORK), None).await;
        let him = two.him();
        let its = program.clone();
        let opens = two.within(him, move |tx, cards, me| cards.program_may(tx, me, &its));
        for refused in [
            two.attaches(him, &server, Method::Post).await.map(drop),
            two.asks(him, (&program, &program.keys[0]), post)
                .await
                .map(drop),
            opens.await.map(drop),
        ] {
            let refused = refused.unwrap_err();
            assert_eq!(refused.reason.as_str(), "credential_placed_elsewhere");
            let said = &refused.message;
            let is_told = ["sent as authorization: Bearer {}", mends];
            let is_told = is_told.iter().all(|it| said.contains(it));
            assert!(is_told && !said.contains("Work"), "{said}");
        }
    }
}

/// Nothing is given that its person was not shown as they signed, by another
/// signature than the call's own, or that could not be used so. A definition
/// that is refused gives nothing, and its signature is not used up.
#[tokio::test]
async fn a_definition_is_given_only_what_was_signed_for_with_it() {
    let two = Two::new().await;
    two.keeps("ent_01a09fee-045b-770b-b745-a62792bb8790", "Hidden", false)
        .await;
    let hidden = id("ent_01a09fee-045b-770b-b745-a62792bb8790");
    let chats = id("ent_01a09fee-045b-770b-b745-a62792bb8791");
    two.keeps(&chats.to_string(), "Bot", true).await;
    makes(&two.home.sanctum, chats, CredentialKind::Chat, None, false).await;
    // Alice's own, under the same terms.
    let hers = id(BOT);
    let mut visible = a_key("Hers", "api_key", BOT, 1);
    visible["disclosable"] = json!(true);
    two.home.stores(&two.alice, visible).await;
    let nobodys = EntryId::mint(1, [9; 10]);

    let server = |change: fn(&mut ToolServer)| {
        let mut server = docs();
        change(&mut server);
        server
    };
    let holds = |entry| Program {
        environment: vec![EntryField {
            entry,
            ..field("API_KEY", KEY, "value")
        }],
        ..coder()
    };
    // Shown as they signed, and none that may be given.
    let mut cases = Vec::new();
    for entry in [hers, nobodys, chats] {
        cases.push(Definition::ToolServer(ToolServer { entry, ..docs() }));
        cases.push(Definition::Program(holds(entry)));
    }
    cases.push(Definition::Program(holds(hidden)));
    for url in [
        "https://else.example.com/mcp",
        "https://api.example.com:8443/mcp",
        "http://api.example.com/mcp",
        "https://me@api.example.com/mcp",
        "https://api.example.com/a/../mcp",
        "nowhere",
    ] {
        let url = url.to_owned();
        cases.push(Definition::ToolServer(ToolServer { url, ..docs() }));
    }
    for definition in &cases {
        let refused = two.defines(definition).await;
        let why = match definition {
            Definition::ToolServer(_) => not_for_server(),
            Definition::Program(_) => no_credential(),
        };
        assert_eq!(refused, Err(why), "{definition:?}");
    }

    // Not what was shown.
    for (args, definition) in [
        (
            connects(&docs()),
            Definition::ToolServer(server(|it| it.entry = id(OTHER))),
        ),
        (
            connects(&docs()),
            Definition::ToolServer(server(|it| it.url = URL.replace("room=1", "room=2"))),
        ),
        (
            connects(&docs()),
            Definition::ToolServer(server(|it| it.name = "other".to_owned())),
        ),
        (adds(&holds(id(KEY))), Definition::Program(coder())),
    ] {
        let refused = two.defines_by(args, &definition).await;
        assert_eq!(refused, Err(not_signed()), "{definition:?}");
    }
    // A name longer than an answer says.
    let long = Definition::ToolServer(ToolServer {
        name: "d".repeat(81),
        ..docs()
    });
    let refused = two.defines(&long).await;
    assert_eq!(
        refused.map_err(|why| why.reason.as_str().to_owned()),
        Err("line_not_shown".to_owned())
    );

    // The signature of another call, and of another kind of change.
    let mut second = connects(&docs());
    second["server"] = json!("other");
    let (one, other) = (
        two.signed::<Connect>(&connects(&docs())).await,
        two.signed::<Connect>(&second).await,
    );
    let issued = two.signed::<Issue>(&connects(&docs())).await;
    let cards = two.home.sanctum.cards();
    let one = Arc::new(one);
    let call = one.clone();
    let refused = two.home.sanctum.store().write(Lane::Normal, move |tx| {
        let definition = Definition::ToolServer(docs());
        let others = other.consume_confirmation(tx)?;
        let by_others = cards.define(tx, &call, others, &definition);
        let own = issued.consume_confirmation(tx)?;
        let by_another_kind = cards.define(tx, &issued, own, &definition);
        Ok::<_, Refusal>([by_others, by_another_kind])
    });
    assert_eq!(refused.await.unwrap(), [(); 2].map(|()| Err(not_signed())));
    assert_eq!(two.answers().await, Vec::<Value>::new());
    for definition in both() {
        assert_eq!(two.stands(&definition).await, Err(not_confirmed()));
    }

    // One that came to nothing left the signature for the change it is of.
    let cards = two.home.sanctum.cards();
    let call = one.clone();
    let undone = two.home.sanctum.store().write(Lane::Normal, move |tx| {
        let signed = call.consume_confirmation(tx)?;
        cards.define(tx, &call, signed, &Definition::ToolServer(docs()))?;
        Err::<(), _>(no_credential())
    });
    assert_eq!(undone.await, Err(no_credential()));
    assert_eq!(two.answers().await, Vec::<Value>::new());
    let cards = two.home.sanctum.cards();
    let defined = two.home.sanctum.store().write(Lane::Normal, move |tx| {
        let signed = one.consume_confirmation(tx)?;
        cards.define(tx, &one, signed, &Definition::ToolServer(docs()))
    });
    assert_eq!(defined.await, Ok(()));
    let server = Definition::ToolServer(docs());
    assert_eq!(two.stands(&server).await, Ok(()));
}

/// Whatever differs from what was signed for is refused as one that was never
/// confirmed is, and so is whatever another person asks of it. None of it is
/// written down as shown.
#[tokio::test]
async fn what_was_given_is_held_to_its_definition_its_place_and_its_person() {
    let two = Two::with_both().await;
    // One of his that is for nothing.
    two.keeps(BOT, "Else", true).await;
    let him = two.him();
    let no = || Err(not_confirmed());
    let never = ToolServer {
        name: "never".to_owned(),
        ..docs()
    };
    let refused = two.attaches(him, &never, Method::Post).await;
    assert_eq!(refused, no());
    let changes: [fn(&mut ToolServer); 5] = [
        |it| it.definition = digest("docs, changed"),
        |it| it.url = "https://api.example.com/mcp".to_owned(),
        |it| it.url = "https://api.example.com/other".to_owned(),
        |it| it.url = "https://else.example.com/mcp".to_owned(),
        |it| it.entry = id(OTHER),
    ];
    for change in changes {
        let mut server = docs();
        change(&mut server);
        let refused = two.attaches(him, &server, Method::Post).await;
        assert_eq!(refused, no(), "{}", server.url);
    }
    // A method its credential is not bound to.
    assert_eq!(two.attaches(him, &docs(), Method::Get).await, no());

    let changes: [fn(&mut Program, &mut SessionOwner); 6] = [
        |it, _| it.definition = digest("coder, changed"),
        |it, _| it.environment[0].named = Some("secret".to_owned()),
        |it, _| it.environment[0].entry = id(BOT),
        |_, to| to.server = "srv_2".to_owned(),
        // The two agree, and it is no program of his.
        |it, to| (it.server, to.server) = ("srv_2".to_owned(), "srv_2".to_owned()),
        |_, to| to.athanor = prima::AthanorId::mint(1, [9; 10]),
    ];
    for (nth, change) in changes.into_iter().enumerate() {
        let (mut program, mut to) = (coder(), two.session());
        change(&mut program, &mut to);
        assert_eq!(
            two.shows(him, &program, &to).await,
            Err(not_confirmed()),
            "{nth}"
        );
        assert_eq!(disclosed(&two.home.sanctum, Reader::Session(to)).await, []);
    }

    // Someone else of the home, who names his very own.
    let other = neighbour(&two.home.sanctum, 1).await;
    for person in [other, person_of(&two.alice)] {
        assert_eq!(two.attaches(person, &docs(), Method::Post).await, no());
        let shown = two.shows(person, &coder(), &two.session()).await;
        assert_eq!(shown, Err(not_confirmed()));
    }
    let session = Reader::Session(two.session());
    assert_eq!(disclosed(&two.home.sanctum, session).await, []);

    for definition in both() {
        assert_eq!(two.stands(&definition).await, Ok(()));
    }
}

/// How what a definition was given comes to an end.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum End {
    /// Nothing does, by which each is told from what is refused anyway.
    None,
    /// Its account's tokens were renewed, with nobody asked.
    Renewed,
    Renamed,
    Forgotten,
    Revoked,
    Replaced,
    Narrowed,
    Redefined,
    Undefined,
    Removed,
    Restored,
}

/// Whoever replaces a credential is shown each tool server and program that
/// has it, and what becomes of it: it goes on with the new one, or stops. The one signature is for just those.
#[tokio::test]
async fn a_replacement_names_whatever_has_it_and_gives_it_the_new_one() {
    let mut wider = a_key("OpenAI", "api_key", KEY, 2);
    wider["disclosable"] = json!(true);
    let mut elsewhere = wider.clone();
    elsewhere["destination"]["hosts"] = json!(["elsewhere.example"]);
    let mut narrower = wider.clone();
    // It is asked there alone.
    narrower["destination"]["paths"] = json!(["/mcp"]);
    let mut placed = wider.clone();
    placed["placement"] = json!("x-api-key: {}");
    let mut signs = a_key("OpenAI", "signing", KEY, 2);
    signs.as_object_mut().unwrap().remove("destination");
    let on = "Keeps working with the new one";
    let at = "Keeps working only where the new one may be sent";
    let stops = "Stops until you set it up again";
    let (server, coder_) = (
        "Tool server docs: Use “OpenAI” at api.example.com",
        "Program coder: Show value of “OpenAI”",
    );
    for (put, says, stands) in [
        // The program that has it for its environment is shown it anywhere.
        (wider, vec![(on, vec![coder_, server])], [true, true]),
        (narrower, vec![(on, vec![coder_, server])], [true, true]),
        (
            elsewhere,
            vec![(on, vec![coder_]), (stops, vec![server])],
            [false, true],
        ),
        // What it is attached for reads it in another place of a request.
        (
            placed.clone(),
            vec![(on, vec![coder_]), (stops, vec![server])],
            [false, true],
        ),
        (signs, vec![(stops, vec![coder_, server])], [false, false]),
    ] {
        let two = Two::new().await;
        let both = [Definition::ToolServer(docs()), Definition::Program(coder())];
        for definition in &both {
            assert_eq!(two.defines(definition).await, Ok(()));
        }
        let card = asked(two.home.put(&two.bob, raw(put.clone())).await);
        let facts = two.home.card(&two.bob, card).await.facts;
        for label in [on, at, stops] {
            let said = facts.iter().find(|fact| fact.label == label);
            let said = said.map(|fact| fact.value.clone());
            let expected = says.iter().find(|(it, _)| *it == label);
            let expected = expected.map(|(_, named)| named.join(", "));
            assert_eq!(said, expected, "{label}: {put}");
        }
        answer(two.home.signs(&two.bob, &bob(), card).await);
        two.home.seals();
        answer(two.home.put(&two.bob, with(card, put.clone())).await);
        for (definition, stands) in both.iter().zip(stands) {
            let why = if put == placed {
                Reason::new("credential_placed_elsewhere")
            } else {
                not_confirmed().reason
            };
            let expected = if stands { Ok(()) } else { Err(why) };
            let came = two.stands(definition).await.map_err(|why| why.reason);
            assert_eq!(came, expected, "{put}");
        }
    }

    // One that was given it since is on another card, and was on none before.
    let two = Two::new().await;
    let put = || a_key("OpenAI", "api_key", KEY, 2);
    let card = asked(two.home.put(&two.bob, raw(put())).await);
    answer(two.home.signs(&two.bob, &bob(), card).await);
    let given = Definition::ToolServer(docs());
    assert_eq!(two.defines(&given).await, Ok(()));
    let again = asked(two.home.put(&two.bob, with(card, put())).await);
    assert_ne!(again, card);
    let facts = two.home.card(&two.bob, again).await.facts;
    assert!(facts.iter().any(|fact| fact.label == on));
    assert_eq!(two.stands(&given).await, Ok(()));
}

/// What a program asks is of the release that runs it. One whose yes is of before, and
/// whose key is for nothing that is asked by now, is not opened.
#[tokio::test]
async fn a_program_is_not_opened_with_a_key_that_it_asks_nothing_with() {
    const FILES: &str = "ent_01a09fee-045b-770b-b745-a62792bb8790";
    const MODELS: &[ProviderAsk] = &[asks(Method::Get, "/models")];
    let two = Two::new().await;
    let mut chat = a_key("Files", "api_key", FILES, 1);
    chat["destination"]["paths"] = json!(["/llm/chat"]);
    two.stores(chat).await;
    let asks = |asks| Program {
        keys: vec![ProgramKey {
            asks,
            ..key(FILES, PROVIDER)
        }],
        ..thinker()
    };
    let defined = two.defines(&Definition::Program(asks(RESPONSES))).await;
    assert_eq!(defined, Ok(()));
    for (program, opens) in [(asks(RESPONSES), true), (asks(MODELS), false)] {
        let may = two.within(two.him(), move |tx, cards, me| {
            cards.program_may(tx, me, &program)
        });
        let expected = if opens { Ok(()) } else { Err(not_confirmed()) };
        assert_eq!(may.await.map(drop), expected);
    }
}

/// Two providers behind one address share one key: its card says to what of both it may
/// go. One that leaves either nothing stops the program, which is opened with both.
#[tokio::test]
async fn a_key_of_two_providers_is_for_what_both_are_asked() {
    const FILES: &str = "ent_01a09fee-045b-770b-b745-a62792bb8790";
    let program = Program {
        keys: vec![
            key(FILES, PROVIDER),
            ProgramKey {
                asks: RESPONSES,
                ..key(FILES, PROVIDER)
            },
        ],
        ..thinker()
    };
    let two = Two::new().await;
    let of = |paths: Value, revision| {
        let mut key = a_key("Files", "api_key", FILES, revision);
        key["destination"]["paths"] = paths;
        key
    };
    two.stores(of(json!(["/llm/v1/messages", "/llm/chat"]), 1))
        .await;
    let defined = two.defines(&Definition::Program(program)).await;
    assert_eq!(defined, Ok(()));
    let about = two.answers().await[0]["about"].clone();
    let says = "Use “Files” at api.example.com, only for requests to \
                /llm/v1/messages and /llm/chat/completions";
    assert_eq!(about, json!(says));

    let card = two.stores(of(json!(["/llm/chat"]), 2)).await;
    let mut facts = card.facts.iter();
    let stops = facts.find(|fact| fact.label == "Stops until you set it up again");
    let stops = stops.map(|fact| &*fact.value);
    assert_eq!(stops, Some(&*format!("Program thinker: {says}")));
    assert!(two.answers().await.is_empty());
}

/// A key as a person stores it: where it goes, by which methods and along which paths,
/// and which of `EVERY` a program can ask with it.
struct Kind {
    host: &'static str,
    methods: &'static [&'static str],
    paths: &'static [&'static str],
    asks: &'static [ProviderAsk],
}

const ANSWERS: ProviderAsk = asks(Method::Post, "/responses");
const CHATS: ProviderAsk = asks(Method::Post, "/chat/completions");
const READS: ProviderAsk = asks(Method::Get, "/models");
/// What is posted too, and asks no model.
const SHORTENS: ProviderAsk = ProviderAsk {
    is_of_model: false,
    ..asks(Method::Post, "/responses/compact")
};
const EVERY: &[ProviderAsk] = &[ANSWERS, SHORTENS, CHATS, READS];

const fn kind(
    methods: &'static [&'static str],
    paths: &'static [&'static str],
    asks: &'static [ProviderAsk],
) -> Kind {
    Kind {
        host: "api.example.com",
        methods,
        paths,
        asks,
    }
}

/// The keys that a program is given.
const GIVEN: &[Kind] = &[
    kind(&["GET", "POST"], &[], &[ANSWERS, SHORTENS, CHATS, READS]),
    kind(&["POST"], &[], &[ANSWERS, SHORTENS, CHATS]),
    kind(&["POST"], &["/llm/responses"], &[ANSWERS, SHORTENS]),
    kind(&["POST"], &["/llm/chat"], &[CHATS]),
    // It goes to more, which no program asks.
    kind(&["POST"], &["/llm/chat", "/llm/files"], &[CHATS]),
    // One model is not all that is read of them.
    kind(
        &["GET", "POST"],
        &["/llm/chat", "/llm/models/one"],
        &[CHATS],
    ),
];

impl Kind {
    fn stored(&self, entry: &str, revision: u64) -> Value {
        let mut key = a_key("Files", "api_key", entry, revision);
        key["destination"]["hosts"] = json!([self.host]);
        key["destination"]["methods"] = json!(self.methods);
        key["destination"]["paths"] = json!(self.paths);
        key
    }

    /// What it is given for, as its person reads it.
    fn about(&self) -> String {
        let about = "Use “Files” at api.example.com";
        if self.asks.len() == EVERY.len() {
            return about.to_owned();
        }
        format!("{about}, only for requests to {}", listed(self.asks))
    }

    /// What of it `other` is not for.
    fn beyond(&self, other: &Self) -> Vec<ProviderAsk> {
        let asks = self.asks.iter().copied();
        asks.filter(|ask| !other.asks.contains(ask)).collect()
    }
}

/// As a sentence has them.
fn listed(asks: &[ProviderAsk]) -> String {
    let paths: Vec<_> = asks.iter().map(|ask| format!("/llm{}", ask.path)).collect();
    match &*paths {
        [first @ .., last] if !first.is_empty() => format!("{} and {last}", first.join(", ")),
        paths => paths.concat(),
    }
}

/// Whoever replaces a program's key is told what the program can ask with the new one,
/// and what of that is new. What is kept of it says the same as the card, and that and
/// nothing else leaves. Of the keys that it stops with, `each_way` has each.
#[tokio::test]
async fn a_replaced_key_is_for_what_its_program_can_ask_with_it() {
    each_replaces_each(true).await;
}

/// The same of one that is not in use as it is replaced: what it was for is what it is,
/// however that stands. A restore takes each yes with the use of its key, so that one is
/// left without the other is so in this test alone.
#[tokio::test]
async fn a_replaced_key_was_for_the_same_before_it_was_suspended() {
    each_replaces_each(false).await;
}

/// Each key that a program is given, and each one in its place.
async fn each_replaces_each(in_use: bool) {
    const FILES: &str = "ent_01a09fee-045b-770b-b745-a62792bb8790";
    let program = Program {
        keys: vec![ProgramKey {
            asks: EVERY,
            ..key(FILES, PROVIDER)
        }],
        ..thinker()
    };
    let definition = Definition::Program(program.clone());
    let replaced = GIVEN.iter().flat_map(|was| {
        let new = GIVEN.iter();
        new.map(move |now| (was, now))
    });
    for (was, now) in replaced {
        let of = |it: &Kind| format!("{} {:?} {:?}", it.host, it.methods, it.paths);
        let case = format!("{} -> {}, in use: {in_use}", of(was), of(now));
        let two = Two::new().await;
        two.stores(was.stored(FILES, 1)).await;
        assert_eq!(two.defines(&definition).await, Ok(()), "{case}");
        if !in_use {
            suspends(&two.home.sanctum, id(FILES)).await;
        }
        let card = two.stores(now.stored(FILES, 2)).await;

        let about = now.about();
        let way = match was.beyond(now).is_empty() {
            true => WAYS[0],
            false => WAYS[1],
        };
        let new = now.beyond(was);
        let new = (!new.is_empty()).then(|| {
            let new = listed(&new);
            format!("Program thinker: From now on also requests to {new}")
        });
        // Each is a line of its own, in the order of their words.
        let is = format!("Program thinker: {about}");
        let mut says: Vec<_> = [Some(is), new].into_iter().flatten().collect();
        says.sort();
        let facts = card.facts.iter();
        let facts = facts.filter(|fact| WAYS.contains(&fact.label.as_str()));
        let facts: Vec<_> = facts.map(|it| (&*it.label, &*it.value)).collect();
        assert_eq!(facts, [(way, &*says.join(", "))], "{case}");

        let kept = two.answers().await;
        let kept: Vec<_> = kept.iter().map(|it| it["about"].as_str()).collect();
        assert_eq!(kept, [Some(&*about)], "{case}");
        let leaves = async |method, path: &str| {
            let to = (method, &*format!("{PROVIDER}{path}"));
            let asked = two.asks(two.him(), (&program, &program.keys[0]), to);
            asked.await.is_ok()
        };
        for ask in EVERY {
            let may = now.asks.contains(ask);
            assert_eq!(leaves(ask.method, ask.path).await, may, "{case}: {ask:?}");
        }
        // One of what is read goes as all of that does.
        let may = now.asks.contains(&READS);
        assert_eq!(leaves(Method::Get, "/models/one").await, may, "{case}");
        // And it is opened with it.
        let its = program.clone();
        let opens = two.within(two.him(), move |tx, cards, me| {
            cards.program_may(tx, me, &its)
        });
        assert!(opens.await.is_ok(), "{case}");
    }
}

/// What a card says becomes of a thing that has a credential which is replaced.
const WAYS: [&str; 3] = [
    "Keeps working with the new one",
    "Keeps working only where the new one may be sent",
    "Stops until you set it up again",
];

/// One credential of the matrix below, by all that its person says of one.
#[derive(Debug, Clone, Copy)]
struct Kept {
    kind: &'static str,
    /// Where in a request it goes, and to which host by which methods along which path.
    placed: &'static str,
    host: &'static str,
    methods: &'static [&'static str],
    path: &'static str,
    /// Whether code may see it.
    is_shown: bool,
}

const BEARER: &str = "authorization: Bearer {}";
const HEADER: &str = "x-api-key: {}";
const PLACES: [&str; 2] = [BEARER, HEADER];
const HOSTS: [&str; 2] = ["api.example.com", "other.example.com"];
const METHODS: [&[&str]; 3] = [&["GET", "POST"], &["POST"], &["GET"]];
/// None is every path. By the first three a model is asked, and by the first two what
/// stands at the matrix's tool server is.
const PATHS: [&str; 6] = [
    "",
    "/llm/chat",
    "/llm/responses",
    "/llm/responses/compact",
    "/llm/models",
    "/llm/files",
];

const A_KEY: Kept = Kept {
    kind: "api_key",
    placed: BEARER,
    host: HOSTS[0],
    methods: METHODS[0],
    path: "",
    is_shown: true,
};

impl Kept {
    /// Every key there is by what is above, and one of each other kind that is stored so.
    fn every() -> Vec<Self> {
        let mut every = Vec::new();
        for placed in PLACES {
            for host in HOSTS {
                for methods in METHODS {
                    for path in PATHS {
                        for is_shown in [true, false] {
                            every.push(Self {
                                kind: "api_key",
                                placed,
                                host,
                                methods,
                                path,
                                is_shown,
                            });
                        }
                    }
                }
            }
        }
        for (kind, is_shown) in [("bundle", true), ("signing", false), ("registry", false)] {
            every.push(Self {
                kind,
                is_shown,
                ..A_KEY
            });
        }
        every
    }

    fn stored(&self, entry: EntryId, revision: u64) -> Value {
        let name = format!("Key {entry}");
        let mut key = a_key(&name, self.kind, &entry.to_string(), revision);
        key["disclosable"] = json!(self.is_shown);
        if matches!(self.kind, "bundle" | "signing") {
            key.as_object_mut().unwrap().remove("destination");
            return key;
        }
        key["placement"] = json!(self.placed);
        key["destination"]["hosts"] = json!([self.host]);
        key["destination"]["methods"] = json!(self.methods);
        let paths: Vec<_> = Some(self.path)
            .filter(|path| !path.is_empty())
            .into_iter()
            .collect();
        key["destination"]["paths"] = json!(paths);
        key
    }

    /// Whether it is sent along one of `paths` with what reads it in `placed`.
    fn is_sent(&self, placed: &str, paths: &[&str]) -> bool {
        let goes = (self.kind, self.placed, self.host) == ("api_key", placed, HOSTS[0]);
        goes && self.methods.contains(&"POST") && paths.contains(&self.path)
    }
}

/// How something has the credential of the matrix.
#[derive(Debug, Clone, Copy)]
enum Way {
    /// A program asks its provider with it.
    Model,
    /// A program is shown this field of it in its environment.
    Shown(Option<&'static str>),
    /// A tool server is sent it.
    Server,
}

impl Way {
    /// Whether what has `kept` so goes on with it, as a person would say: the one reading
    /// of the matrix that asks nothing of the home.
    fn takes(self, kept: &Kept, placed: &str) -> bool {
        match self {
            Self::Model => kept.is_sent(placed, &PATHS[..3]),
            Self::Server => kept.is_sent(placed, &PATHS[..2]),
            Self::Shown(field) => match kept.kind {
                "api_key" => kept.is_shown && matches!(field, None | Some("value")),
                "bundle" => field.is_some(),
                _ => false,
            },
        }
    }

    fn of(self, nth: usize, entry: EntryId, placed: &'static str) -> Definition {
        let name = match self {
            Self::Model => format!("model{nth}"),
            Self::Shown(field) => format!("shown{nth}{}", field.unwrap_or("none")),
            Self::Server => format!("server{nth}"),
        };
        let program = Program {
            server: format!("srv_{name}"),
            definition: digest(&name),
            name: name.clone(),
            ..thinker_with_none()
        };
        let placement = Placement::declared(placed);
        match self {
            Self::Model => Definition::Program(Program {
                keys: vec![ProgramKey {
                    provider: "Anthropic",
                    entry,
                    url: PROVIDER.to_owned(),
                    placement,
                    asks: EVERY,
                }],
                ..program
            }),
            Self::Shown(field) => Definition::Program(Program {
                environment: vec![EntryField {
                    variable: "KEY".to_owned(),
                    entry,
                    named: field.map(str::to_owned),
                }],
                ..program
            }),
            Self::Server => Definition::ToolServer(ToolServer {
                name,
                definition: digest("a server"),
                url: format!("{PROVIDER}{}", CHATS.path),
                entry,
                placement,
            }),
        }
    }
}

impl Two {
    /// Whether `definition` is opened now, and what it is for done: a program's session
    /// begun and shown its environment, its provider asked a model, a request sent to a
    /// server.
    async fn opens(&self, definition: &Definition, now: &Kept) -> bool {
        let program = match definition {
            Definition::ToolServer(server) => {
                return self
                    .attaches(self.him(), server, Method::Post)
                    .await
                    .is_ok();
            }
            Definition::Program(program) => program,
        };
        let its = program.clone();
        let may = self.within(self.him(), move |tx, cards, me| {
            cards.program_may(tx, me, &its).map(drop)
        });
        let may = may.await.is_ok();
        let session = self.session_of(program).await;
        let shown = self.shows(self.him(), program, &session).await;
        let Some(key) = program.keys.first() else {
            // A key is sealed as one secret, called so.
            let has = |field: &str| now.kind == "bundle" || field == "value";
            let shown = shown.is_ok_and(|all| {
                all.iter().all(|it| {
                    it.as_ref()
                        .is_some_and(|(_, revision, field)| *revision == 2 && has(field))
                })
            });
            assert_eq!(may, shown, "{definition:?}");
            return may;
        };
        let mut asked = false;
        for ask in key.asks.iter().filter(|ask| ask.is_of_model) {
            let to = (ask.method, &*format!("{}{}", key.url, ask.path));
            asked |= self.asks(self.him(), (program, key), to).await.is_ok();
        }
        assert_eq!(may, asked, "{definition:?}");
        may
    }
}

/// What the card of a replaced credential says is what comes of it, of whatever has it:
/// what "goes on" is opened right after with the new one, what "stops" is not, and the
/// yes of the one is there and that of the other gone. The credential `was` is replaced by
/// every one there may be, and each of `ways` has it. It answers how many that were.
async fn each_way(was: Kept, ways: &[Way]) -> usize {
    // A home's worth at a time: each card is found among all of its home's.
    const AT_ONCE: usize = 8;
    let mut rows = 0;
    for some in Kept::every().chunks(AT_ONCE) {
        let two = Two::new().await;
        for (nth, now) in some.iter().enumerate() {
            let entry = EntryId::mint(2, [nth as u8 + 1; 10]);
            two.stores(was.stored(entry, 1)).await;
            let has = ways
                .iter()
                .map(|way| (*way, way.of(nth, entry, was.placed)));
            let has: Vec<_> = has.collect();
            for (_, definition) in &has {
                defined(&two.home.sanctum, two.him(), definition).await;
                two.has(definition);
            }
            let card = two.stores(now.stored(entry, 2)).await;
            let answers = two.answers().await;
            for (way, definition) in &has {
                let case = format!("{way:?}: {was:?} -> {now:?}");
                let who = match definition {
                    Definition::ToolServer(it) => format!("Tool server {}", it.name),
                    Definition::Program(it) => format!("Program {}", it.name),
                };
                let says = |value: &str| {
                    let mut items = value.split(", ");
                    items.any(|item| item.starts_with(&format!("{who}: ")))
                };
                // What is long is said in several facts of one label.
                let facts = card.facts.iter().filter(|fact| says(&fact.value));
                let mut said: Vec<_> = facts.map(|fact| fact.label.as_str()).collect();
                said.dedup();
                let [said] = said[..] else {
                    panic!("{case}: {said:?}")
                };
                let goes_on = match WAYS.iter().position(|it| *it == said) {
                    Some(way) => way < 2,
                    None => panic!("{case}: {said}"),
                };
                let is_left = answers.iter().any(|it| it["caller"] == json!(who));
                let opens = two.opens(definition, now).await;
                let takes = way.takes(now, was.placed);
                assert_eq!((goes_on, is_left, opens), (takes, takes, takes), "{case}");
                rows += 1;
            }
        }
    }
    rows
}

const SHOWN: [Way; 2] = [Way::Shown(None), Way::Shown(Some("value"))];

/// 147 credentials in the place of one that is sent along every path and shown to code.
#[tokio::test]
async fn whatever_has_a_key_goes_on_just_where_its_card_says_so() {
    let [unnamed, named] = SHOWN;
    let ways = [Way::Model, Way::Server, unnamed, named];
    assert_eq!(each_way(A_KEY, &ways).await, 147 * 4);
}

/// The same of one that goes elsewhere in a request, by one method along one path.
#[tokio::test]
async fn whatever_has_a_key_of_a_header_goes_on_just_where_its_card_says_so() {
    let was = Kept {
        placed: HEADER,
        methods: METHODS[1],
        path: PATHS[1],
        ..A_KEY
    };
    let [unnamed, named] = SHOWN;
    let ways = [Way::Model, Way::Server, unnamed, named];
    assert_eq!(each_way(was, &ways).await, 147 * 4);
}

/// The same of one that code may not see, and that no tool server here is sent.
#[tokio::test]
async fn whatever_has_a_hidden_key_goes_on_just_where_its_card_says_so() {
    let was = Kept {
        methods: METHODS[1],
        path: PATHS[2],
        is_shown: false,
        ..A_KEY
    };
    assert_eq!(each_way(was, &[Way::Model]).await, 147);
}

/// The same of a bundle, of which a program is shown a field: one that is called as the
/// secret of a key is, and another.
#[tokio::test]
async fn whatever_has_a_bundle_goes_on_just_where_its_card_says_so() {
    let was = Kept {
        kind: "bundle",
        ..A_KEY
    };
    let ways = [Way::Shown(Some("value")), Way::Shown(Some("token"))];
    assert_eq!(each_way(was, &ways).await, 147 * 2);
}

/// A card is for the things that it names as they were signed for then. One that is
/// changed before the new credential is stored is not given it by that card, though it is
/// called the same and uses it at the same host; nor is one that its owner has otherwise
/// than its person signed for.
#[tokio::test]
async fn a_replacement_is_for_what_has_the_credential_as_it_was_signed_for() {
    let server = ToolServer {
        definition: digest("docs, with other tools"),
        url: "https://api.example.com/admin".to_owned(),
        ..docs()
    };
    let other = || digest("the same by its name, which runs something else");
    let programs = [coder(), thinker()].map(|it| Program {
        definition: other(),
        ..it
    });
    let [shown, asks] = programs.map(Definition::Program);
    for (was, now) in both()
        .into_iter()
        .zip([Definition::ToolServer(server), shown, asks])
    {
        let two = Two::new().await;
        assert_eq!(two.defines(&was).await, Ok(()));
        let mut put = a_key("OpenAI", "api_key", KEY, 2);
        put["disclosable"] = json!(true);
        let card = asked(two.home.put(&two.bob, raw(put.clone())).await);
        answer(two.home.signs(&two.bob, &bob(), card).await);
        assert_eq!(two.defines(&now).await, Ok(()));
        let again = asked(two.home.put(&two.bob, with(card, put.clone())).await);
        assert_ne!(again, card, "{now:?}");
        // By a card that is of it as it is now it goes on.
        answer(two.home.signs(&two.bob, &bob(), again).await);
        two.home.seals();
        answer(two.home.put(&two.bob, with(again, put)).await);
        assert_eq!(two.stands(&now).await, Ok(()), "{now:?}");

        // One that is not as it was signed for has nothing to go on with.
        let two = Two::new().await;
        assert_eq!(two.defines(&was).await, Ok(()));
        two.has(&now);
        let mut put = a_key("OpenAI", "api_key", KEY, 2);
        put["disclosable"] = json!(true);
        let card = two.stores(put).await;
        let says = |label: &str| card.facts.iter().any(|fact| fact.label == label);
        assert_eq!(WAYS.map(says), [false, false, true], "{now:?}");
        let answers = two.answers().await;
        let of_it = |it: &&Value| it["about"].as_str().unwrap().contains("OpenAI");
        assert_eq!(answers.iter().filter(of_it).count(), 0, "{now:?}");
    }
}

/// A bundle's fields are sealed with it, so its card says on what it is that a program
/// goes on with another: that the new one has the field it is shown.
#[tokio::test]
async fn the_card_of_a_bundle_says_that_it_has_to_have_the_field() {
    let two = Two::new().await;
    let program = Definition::Program(Program {
        environment: vec![EntryField {
            variable: "KEY".to_owned(),
            entry: id(KEY),
            named: Some("value".to_owned()),
        }],
        ..thinker_with_none()
    });
    assert_eq!(two.defines(&program).await, Ok(()));
    let mut put = a_key("OpenAI", "bundle", KEY, 2);
    put["disclosable"] = json!(true);
    put.as_object_mut().unwrap().remove("destination");
    let card = two.stores(put).await;
    let on = card.facts.iter().find(|fact| fact.label == WAYS[0]);
    let about = "Show value of “OpenAI”";
    let says = format!("Program thinker: {about}, if the new one has that field");
    assert_eq!(on.map(|fact| &*fact.value), Some(&*says));
    assert_eq!(two.answers().await[0]["about"], json!(about));
}

/// A key that goes elsewhere in a request stops its program, which is told of that where
/// it is opened, and not that it was not signed for: it is the key that has to be another.
#[tokio::test]
async fn a_replaced_key_that_goes_elsewhere_in_a_request_says_so() {
    let two = Two::new().await;
    let program = thinker();
    let defined = two.defines(&Definition::Program(program.clone())).await;
    assert_eq!(defined, Ok(()));
    let mut elsewhere = a_key("OpenAI", "api_key", KEY, 2);
    elsewhere["placement"] = json!("x-api-key: {}");
    let card = two.stores(elsewhere).await;
    let about = "Use “OpenAI” at api.example.com";
    let says = |label: &str| {
        let said = card.facts.iter().find(|fact| fact.label == label);
        said.map(|fact| fact.value.clone())
    };
    let stops = says("Stops until you set it up again");
    assert_eq!(stops, Some(format!("Program thinker: {about}")));
    assert_eq!(
        says("Keeps working only where the new one may be sent"),
        None
    );
    assert!(two.answers().await.is_empty());
    let opens = two.within(two.him(), move |tx, cards, me| {
        cards.program_may(tx, me, &program)
    });
    let why = opens.await.map(drop).unwrap_err();
    let says = "This needs a credential that is sent as authorization: Bearer {}";
    assert!(why.message.starts_with(says), "{why:?}");
}

/// Where a key goes in a request and what is asked with it are two reasons, and each has
/// its own answer: one that is wrong in both opens its program for neither, and that it
/// is sent otherwise is not said of a key that no model is asked with.
#[tokio::test]
async fn a_replaced_key_that_asks_no_model_is_not_told_where_it_goes() {
    let two = Two::new().await;
    let program = thinker();
    let defined = two.defines(&Definition::Program(program.clone())).await;
    assert_eq!(defined, Ok(()));
    let mut neither = a_key("OpenAI", "api_key", KEY, 2);
    neither["placement"] = json!(HEADER);
    neither["destination"]["paths"] = json!(["/llm/files"]);
    two.stores(neither).await;
    assert!(two.answers().await.is_empty());
    let opens = two.within(two.him(), move |tx, cards, me| {
        cards.program_may(tx, me, &program)
    });
    assert_eq!(opens.await.map(drop), Err(not_confirmed()));
}

/// A program is opened with no field that its key has not, whatever yes there is for it:
/// what was given before is held to the same as what is given now.
#[tokio::test]
async fn a_program_is_not_opened_with_a_field_that_its_key_has_not() {
    let two = Two::new().await;
    let of = |field: &str| Program {
        environment: vec![EntryField {
            variable: "KEY".to_owned(),
            entry: id(KEY),
            named: Some(field.to_owned()),
        }],
        ..thinker_with_none()
    };
    let defined = two.defines(&Definition::Program(of("value"))).await;
    assert_eq!(defined, Ok(()));
    for (field, opens) in [("value", true), ("token", false)] {
        // The yes is for that field by now.
        let (from, to) = match opens {
            true => ("none", "none"),
            false => (
                "secret:ent_01a09fee-045b-770b-b745-a62792bb8798:value",
                "secret:ent_01a09fee-045b-770b-b745-a62792bb8798:token",
            ),
        };
        testing::stood(&two.home.sanctum, two.him(), from, to).await;
        let program = of(field);
        let may = two.within(two.him(), move |tx, cards, me| {
            cards.program_may(tx, me, &program)
        });
        let expected = if opens { Ok(()) } else { Err(not_confirmed()) };
        assert_eq!(may.await.map(drop), expected, "{field}");
    }
}

/// Nothing is given a credential that is not in use, whatever was signed for with it and
/// however it is used, until its person gives it back.
#[tokio::test]
async fn a_credential_that_is_not_in_use_is_given_to_nothing() {
    let two = Two::with_both().await;
    for definition in both() {
        assert_eq!(two.stands(&definition).await, Ok(()), "{definition:?}");
    }
    for entry in [KEY, OTHER] {
        suspends(&two.home.sanctum, id(entry)).await;
    }
    for definition in both() {
        let stands = two.stands(&definition).await;
        assert_eq!(stands, Err(not_confirmed()), "{definition:?}");
        let (him, asked) = (two.him(), (Method::Post, MESSAGES));
        if let Definition::Program(it) = &definition {
            for key in &it.keys {
                let leaves = two.asks(him, (it, key), asked).await;
                assert_eq!(leaves, Err(not_confirmed()));
            }
            let its = it.clone();
            let opens = two.within(him, move |tx, cards, me| cards.program_may(tx, me, &its));
            assert_eq!(opens.await.map(drop), Err(not_confirmed()));
        }
        let none = match definition {
            Definition::ToolServer(_) => not_for_server(),
            Definition::Program(_) => no_credential(),
        };
        assert_eq!(two.defines(&definition).await, Err(none));
    }
}

/// A program that uses a credential in two ways is told of each, and the
/// commit gives it the new one for just what the card said goes on: one that
/// is shown to code no more, and may still be sent, is for its provider alone.
#[tokio::test]
async fn a_program_goes_on_in_each_way_its_card_said() {
    let two = Two::new().await;
    let program = Program {
        keys: vec![key(KEY, PROVIDER)],
        ..coder()
    };
    let definition = Definition::Program(program.clone());
    assert_eq!(two.defines(&definition).await, Ok(()));
    assert_eq!(two.stands(&definition).await, Ok(()));
    let put = || a_key("OpenAI", "api_key", KEY, 2);
    let card = asked(two.home.put(&two.bob, raw(put())).await);
    let facts = two.home.card(&two.bob, card).await.facts;
    let says = |label: &str| {
        let said = facts.iter().find(|fact| fact.label == label);
        said.map(|fact| fact.value.as_str())
    };
    let sent = "Program coder: Use “OpenAI” at api.example.com";
    assert_eq!(says("Keeps working with the new one"), Some(sent));
    let shown = "Program coder: Show value of “OpenAI”";
    assert_eq!(says("Stops until you set it up again"), Some(shown));
    answer(two.home.signs(&two.bob, &bob(), card).await);
    two.home.seals();
    answer(two.home.put(&two.bob, with(card, put())).await);
    let to = (Method::Post, "https://api.example.com/llm/v1/messages");
    let sent = two.asks(two.him(), (&program, &program.keys[0]), to).await;
    assert_eq!(sent, Ok(Some(id(KEY))));
    let session = two.session_of(&program).await;
    let shown = two.shows(two.him(), &program, &session).await;
    assert_eq!(shown, Err(not_confirmed()));
}

/// What has a credential is counted together, tool servers and programs alike,
/// whatever comes of each.
#[tokio::test]
async fn a_card_names_no_more_than_64_that_have_a_credential() {
    let two = Two::new().await;
    let put = || {
        let mut put = a_key("OpenAI", "api_key", KEY, 2);
        put["disclosable"] = json!(true);
        put
    };
    // Half of them are gone, and so stop. Half are programs that are shown it.
    gives_to(&two.home.sanctum, id(KEY), 32, "Use it").await;
    for nth in 0..32 {
        let program = Definition::Program(Program {
            name: format!("p{nth}"),
            server: format!("srv_p{nth}"),
            environment: vec![EntryField {
                variable: "KEY".to_owned(),
                entry: id(KEY),
                named: None,
            }],
            ..thinker_with_none()
        });
        defined(&two.home.sanctum, two.him(), &program).await;
        two.has(&program);
    }
    let card = asked(two.home.put(&two.bob, raw(put())).await);
    let facts = two.home.card(&two.bob, card).await.facts;
    let named = |label: &str| {
        let said = facts.iter().filter(|fact| fact.label == label);
        said.map(|fact| fact.value.split(", ").count())
            .sum::<usize>()
    };
    assert_eq!(named("Keeps working with the new one"), 32);
    assert_eq!(named("Stops until you set it up again"), 32);
    // One more is refused, and so are fewer that are more than it can hold.
    let too_many = (Class::Conflict, "too_many_have_it".to_owned(), Stage::Fresh);
    for (many, about) in [(65, "Use it"), (40, &*"long ".repeat(50))] {
        let two = Two::new().await;
        gives_to(&two.home.sanctum, id(KEY), many, about).await;
        let refused = why(two.home.put(&two.bob, raw(put())).await);
        assert_eq!(refused, too_many, "{many}");
    }
    // The longest list of places there may be has room beside what has it.
    let two = Two::new().await;
    gives_to(&two.home.sanctum, id(KEY), 2, "Use it").await;
    let mut long = put();
    let each = |of: fn(usize) -> String| (10..26).map(of).collect::<Vec<_>>();
    long["destination"]["hosts"] = json!(each(|at| {
        format!(
            "{at}{}.example.com",
            format!(".{}", "h".repeat(59)).repeat(3)
        )
    }));
    long["destination"]["paths"] = json!(each(|at| format!("/{at}{}", "p".repeat(252))));
    let card = asked(two.home.put(&two.bob, raw(long)).await);
    let facts = two.home.card(&two.bob, card).await.facts;
    let said = facts.iter().flat_map(|fact| fact.value.split(", "));
    assert_eq!(said.filter(|it| it.starts_with("/")).count(), 16);
}

/// Every way what was given ends ends it for a tool server and for a program,
/// and what changes nothing of what was signed for ends neither.
#[tokio::test]
async fn whatever_a_definition_stood_on_ends_what_it_was_given() {
    use End::*;
    for end in [
        None, Renewed, Renamed, Forgotten, Revoked, Replaced, Narrowed, Redefined, Undefined,
        Removed, Restored,
    ] {
        let mut two = Two::new().await;
        let sanctum = two.home.sanctum.clone();
        if end == Renewed {
            makes(
                &sanctum,
                id(KEY),
                CredentialKind::Oauth,
                Option::None,
                false,
            )
            .await;
        }
        for definition in both() {
            assert_eq!(two.defines(&definition).await, Ok(()));
            assert_eq!(two.stands(&definition).await, Ok(()), "{end:?}");
        }
        let him = two.him();
        match end {
            None => {}
            Renewed => renews(&sanctum, id(KEY)).await,
            Renamed => {
                let args = json!({ "entry": KEY, "name": "Another name" });
                answer(two.home.update(&two.bob, args).await);
            }
            Forgotten => {
                for stands in two.home.stands(&two.bob).await {
                    let id = stands["answer"].as_str().unwrap();
                    // It is his alone to take back.
                    let hers = two.home.forget(&two.alice, id).await;
                    assert_eq!(why(hers).1, "answer_not_found");
                    answer(two.home.forget(&two.bob, id).await);
                }
            }
            Revoked => drop(answer(two.home.revoke(&two.bob, KEY).await)),
            Replaced => {
                let mut args = a_key("OpenAI", "api_key", KEY, 2);
                args["disclosable"] = json!(true);
                let card = asked(two.home.put(&two.bob, raw(args.clone())).await);
                answer(two.home.signs(&two.bob, &bob(), card).await);
                two.home.seals();
                answer(two.home.put(&two.bob, with(card, args)).await);
            }
            Narrowed => {
                let mut to = a_key("OpenAI", "api_key", KEY, 1)["destination"].take();
                to["paths"] = json!(["/mcp"]);
                two.home.seals();
                let args = json!({ "entry": KEY, "destination": to });
                answer(two.home.update(&two.bob, args).await);
            }
            Redefined => {
                let definition = digest("as it was signed for later");
                let later = [
                    Definition::ToolServer(ToolServer {
                        definition,
                        ..docs()
                    }),
                    Definition::Program(Program {
                        definition,
                        ..coder()
                    }),
                    Definition::Program(Program {
                        definition,
                        ..thinker()
                    }),
                ];
                for definition in later {
                    assert_eq!(two.defines(&definition).await, Ok(()));
                    assert_eq!(two.stands(&definition).await, Ok(()));
                }
            }
            Undefined => {
                // Others of theirs, and the same of another person's, stay.
                let undefined = two.within(him, |tx, cards, me| {
                    for not_these in [
                        Defined::ToolServer("srv_1"),
                        Defined::Program("docs"),
                        Defined::Program("coder"),
                    ] {
                        cards.undefine(tx, me, not_these)?;
                    }
                    let (server, line) = (docs(), digest("a request"));
                    drop(cards.tool_server(tx, me, &server, Method::Post, line)?);
                    cards.undefine(tx, me, Defined::ToolServer("docs"))?;
                    let refused = cards.tool_server(tx, me, &server, Method::Post, line);
                    assert_eq!(refused.map(drop), Err(not_confirmed()));
                    cards.undefine(tx, me, Defined::Program("srv_2"))?;
                    cards.undefine(tx, me, Defined::Program("srv_1"))
                });
                assert_eq!(undefined.await, Ok(()));
            }
            Removed => {
                two.removes_and_lets_back().await;
                two.bob = two.home.signs_in(&bob()).await.unwrap().0;
                assert_eq!(two.answers().await, Vec::<Value>::new());
            }
            Restored => {
                let restore = prima::RestoreId::mint(3, [7; 10]);
                arca::testkit::declare_restore(sanctum.store(), restore);
                let restored = testing::beneath(&sanctum).restore(restore).await;
                restored.unwrap();
                two.bob = two.home.signs_in(&bob()).await.unwrap().0;
                for entry in [KEY, OTHER] {
                    let item = entry.to_owned();
                    answer(gives_back(&two.home, &two.bob, &bob(), item).await);
                }
            }
        }
        let stays = matches!(end, None | Renewed | Renamed | Replaced);
        for definition in both() {
            let expected = if stays { Ok(()) } else { Err(not_confirmed()) };
            assert_eq!(two.stands(&definition).await, expected, "{end:?}");
        }
        // Signed for again, it is given them again: but where there is
        // nothing to give any more.
        if !stays && end != Revoked {
            let again = Definition::ToolServer(docs());
            assert_eq!(two.defines(&again).await, Ok(()), "{end:?}");
            assert_eq!(two.stands(&again).await, Ok(()), "{end:?}");
        }
    }
}

/// Whoever is removed in the very transaction that entered their athanor is
/// given nothing in what is left of it.
#[tokio::test]
async fn whoever_was_just_removed_is_given_nothing() {
    let two = Two::with_both().await;
    let (sanctum, him, session) = (two.home.sanctum.clone(), two.him(), two.session());
    let refused = two.within(him, move |tx, cards, me| {
        departs(&sanctum, tx, him)?;
        let line = digest("a request");
        Ok([
            cards
                .tool_server(tx, me, &docs(), Method::Post, line)
                .map(drop),
            cards.program_session(tx, me, &coder(), &session).map(drop),
        ])
    });
    assert_eq!(refused.await, Ok([(); 2].map(|()| Err(ended()))));
}

/// What was given to a program or a server answers no line of a run's, and
/// what a run was allowed gives nothing to either.
#[tokio::test]
async fn what_was_given_answers_no_line_and_no_line_gives_it() {
    let two = Two::with_both().await;
    let him = two.him();
    // Code that is known by the digest the person signed for.
    let destination = Destination {
        hosts: vec![HostPattern::parse("api.example.com").unwrap()],
        scheme: Scheme::Https,
        port: 443,
        methods: vec![Method::Post],
        paths: Vec::new(),
    };
    let line = |number, tool| Line {
        chain: reagents([(REAGENT, Code::whole(tool))]),
        kind: LineKind::Credential {
            need: "openai".to_owned(),
            destination: destination.clone(),
            placement: Placement::declared("authorization: Bearer {}"),
            to: To {
                method: Method::Post,
                host: "api.example.com".to_owned(),
                path: "/mcp".to_owned(),
            },
        },
        ..http(RunId::mint(1, [1; 10]), him, number, "code")
    };
    asked_card(two.home.checks(line(1, docs().definition)).await);
    let allowed = asked_card(two.home.checks(line(2, digest("other"))).await);
    answer(two.home.says(&two.bob, allowed, "allow_always").await);
    let other = ToolServer {
        definition: digest("other"),
        ..docs()
    };
    let refused = two.attaches(him, &other, Method::Post).await;
    assert_eq!(refused, Err(not_confirmed()));
}

/// Where the provider of the test's account is.
struct There;

impl Addresses for There {
    fn pin<'a>(
        &'a self,
        _host: &'a str,
        port: u16,
    ) -> BoxFuture<'a, Result<std::net::SocketAddr, Refusal>> {
        Box::pin(async move { Ok(([192, 0, 2, 1], port).into()) })
    }
}

/// Nobody knows where it is while the network is away.
struct Nowhere;

impl Addresses for Nowhere {
    fn pin<'a>(
        &'a self,
        _host: &'a str,
        _port: u16,
    ) -> BoxFuture<'a, Result<std::net::SocketAddr, Refusal>> {
        let why = Reason::new("provider_unreached");
        Box::pin(async move { Err(Refusal::new(Class::Unavailable, why, "Nowhere.")) })
    }
}

/// What code is shown may go with anything, for as long as it likes: no token that
/// could not be renewed is shown to it, whatever time its asker names.
#[tokio::test]
async fn a_token_that_could_not_be_renewed_is_shown_to_no_code() {
    let mailer = Mailer::new().await;
    let vault = mailer.two.home.sanctum.vault();
    let within = Some(std::time::Duration::from_secs(1));
    let leave = mailer.leaves().await.remove(0);
    let shown = vault.renewed_for(leave, within, &Nowhere).await;
    let why = shown.map(drop).unwrap_err();
    assert_eq!(why.reason.as_str(), "provider_unreached");
}

/// A program that is shown two fields of Bob's account, whose token runs out
/// in a minute, and a key of his.
struct Mailer {
    two: Two,
    program: Program,
}

const ACCOUNT: &str = "ent_01a09fee-045b-770b-b745-a62792bb87a8";
const CLIENT: &str = "ent_01a09fee-045b-770b-b745-a62792bb87a9";

impl Mailer {
    async fn new() -> Self {
        let two = Two::new().await;
        let ends = two.home.sanctum.store().now().0 + 60_000;
        let alice = person_of(&two.alice);
        for (owner, kind, entry, name, disclosable, expires_at) in [
            (
                alice,
                CredentialKind::OauthClient,
                CLIENT,
                "App",
                false,
                None,
            ),
            (
                two.him(),
                CredentialKind::Oauth,
                ACCOUNT,
                "Mail",
                true,
                Some(ends),
            ),
        ] {
            let mut said = a_key(name, "api_key", entry, 1);
            let entry = VaultEntry {
                entry: id(entry),
                revision: 1,
                name: name.to_owned(),
                destination: serde_json::from_value(said["destination"].take()).unwrap(),
                placement: Some(Placement::declared("authorization: Bearer {}")),
                disclosable,
                live: true,
                entered: 1,
                expires_at,
            };
            testing::store(&two.home.sanctum, owner, kind, entry).await;
        }
        let program = Program {
            environment: vec![
                field("TOKEN", ACCOUNT, "access_token"),
                field("API_KEY", KEY, "value"),
                field("ACCOUNT", ACCOUNT, "account_id"),
            ],
            ..coder()
        };
        let defined = two.defines(&Definition::Program(program.clone())).await;
        assert_eq!(defined, Ok(()));
        Self { two, program }
    }

    /// Its person signs for the program once more, with what they keep now.
    async fn confirms(&self) {
        let program = Definition::Program(self.program.clone());
        assert_eq!(self.two.defines(&program).await, Ok(()));
    }

    /// Leave to show the program its environment.
    async fn leaves(&self) -> Vec<Allowed> {
        let (program, to) = (self.program.clone(), self.two.session());
        let leaves = self.two.within(self.two.him(), move |tx, cards, me| {
            cards.program_session(tx, me, &program, &to)
        });
        leaves.await.unwrap()
    }

    /// The revision of each credential the program may be shown now, if it
    /// may.
    async fn may(&self) -> Result<Vec<(u64, u64)>, Refusal> {
        let program = self.program.clone();
        let may = self.two.within(self.two.him(), move |tx, cards, me| {
            cards.program_may(tx, me, &program)
        });
        let may = may.await?.into_iter();
        Ok(may.map(|it| (it.revision, it.entered)).collect())
    }

    /// What `leaves` come to, each once its account is good for a while.
    async fn renewed(&self, leaves: Vec<Allowed>) -> Result<Vec<Shown>, Refusal> {
        let vault = self.two.home.sanctum.vault();
        let mut shown = Vec::new();
        for leave in leaves {
            let renewed = vault.renewed(leave, &There).await?;
            let (attached, of) = lets(renewed, Reader::Session(self.two.session()));
            assert_eq!(attached, None);
            shown.push(of.expect("it is leave to show something"));
        }
        Ok(shown)
    }

    /// What is written down that the program was shown.
    async fn written(&self) -> Vec<Shown> {
        let to = Reader::Session(self.two.session());
        let mut written = disclosed(&self.two.home.sanctum, to).await;
        written.sort();
        written
    }

    /// The teller comes to `answer` as it is next asked.
    fn tells(&self, answer: Answer) {
        drop(self.two.home.teller.clone().answers(Ok(answer)));
    }

    fn renews(&self) {
        self.tells(Answer::Granted {
            envelope: Envelope("tokens 2".to_owned()),
            expires_at: Some(self.two.home.sanctum.store().now().0 + 3_600_000),
            scopes: None,
        });
    }
}

fn shown(entry: &str, revision: u64, field: &str) -> Shown {
    (id(entry), revision, field.to_owned())
}

/// Whoever is about to be shown an account whose token is about to run out is
/// shown what it is renewed to: once, however many fields of it there are, and
/// written down by then. Nobody else's leave is touched.
#[tokio::test]
async fn an_account_is_renewed_before_it_is_shown_and_written_down_as_it_is_then() {
    let mailer = Mailer::new().await;
    let leaves = mailer.leaves().await;
    let before = [
        shown(ACCOUNT, 1, "access_token"),
        shown(ACCOUNT, 1, "account_id"),
        shown(KEY, 1, "value"),
    ];
    let mut written = mailer.written().await;
    let mut expected = before.to_vec();
    expected.sort();
    assert_eq!(written, expected);
    mailer.renews();
    let of = mailer.renewed(leaves).await.unwrap();
    let now = [
        shown(ACCOUNT, 2, "access_token"),
        shown(KEY, 1, "value"),
        shown(ACCOUNT, 2, "account_id"),
    ];
    assert_eq!(of, now);
    // The teller was asked for one renewal and nothing else.
    assert_eq!(mailer.two.home.teller.asked().len(), 1);
    // Its reader may have been shown the last one before.
    expected.extend([now[0].clone(), now[2].clone()]);
    expected.sort();
    written = mailer.written().await;
    assert_eq!(written, expected);
    // The next leave is of what there is by now, and nothing is renewed.
    let of = mailer.renewed(mailer.leaves().await).await.unwrap();
    assert_eq!(of, now);
    assert_eq!(mailer.written().await, expected);
}

/// Leave is for the credential there was: what its person authorized since is
/// shown to nobody by it, and neither is one that ended or that its provider
/// did not renew.
#[tokio::test]
async fn an_account_that_is_another_since_is_shown_by_no_leave_of_before() {
    let mailer = Mailer::new().await;
    let sanctum = mailer.two.home.sanctum.clone();
    let before = mailer.leaves().await;
    let written = mailer.written().await;
    mailer.tells(Answer::Refused {
        why: TellerRefusal::GrantRefused,
        sent: true,
    });
    let refused = mailer.renewed(mailer.leaves().await).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "grant_refused");

    enters_anew(&sanctum, id(ACCOUNT)).await;
    mailer.renews();
    let refused = mailer.renewed(before).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "revision_not_next");
    assert_eq!(mailer.written().await, written);

    mailer.confirms().await;
    let leaves = mailer.leaves().await;
    answer(mailer.two.home.revoke(&mailer.two.bob, ACCOUNT).await);
    let refused = mailer.renewed(leaves).await.unwrap_err();
    assert_eq!(refused.reason.as_str(), "credential_not_found");
}

/// Whether a program may be shown its environment is told of each credential
/// as it stands: what the home renewed is the one there was, and what its
/// person authorized is another, which the program is shown once they signed
/// for it with that. Asking writes nothing down.
#[tokio::test]
async fn what_a_program_may_be_shown_tells_a_renewed_account_from_another_one() {
    let mailer = Mailer::new().await;
    let sanctum = mailer.two.home.sanctum.clone();
    assert_eq!(mailer.may().await, Ok(vec![(1, 1), (1, 1), (1, 1)]));
    renews(&sanctum, id(ACCOUNT)).await;
    assert_eq!(mailer.may().await, Ok(vec![(2, 1), (1, 1), (2, 1)]));
    // An account that is authorized anew may be another one, as a key that is
    // entered anew is another key.
    for (entry, now) in [
        (ACCOUNT, vec![(3, 3), (1, 1), (3, 3)]),
        (KEY, vec![(3, 3), (2, 2), (3, 3)]),
    ] {
        enters_anew(&sanctum, id(entry)).await;
        assert_eq!(mailer.may().await, Err(not_confirmed()));
        mailer.confirms().await;
        assert_eq!(mailer.may().await, Ok(now));
    }
    assert_eq!(mailer.written().await, []);
}

/// A confirmation whose time was up has expired, whoever comes to it first: its
/// person who answers it, or the removal of the thing it was for.
#[tokio::test]
async fn a_confirmation_that_was_late_has_expired_though_its_thing_is_removed() {
    for is_answered_first in [true, false] {
        let two = Two::new().await;
        let gate = two.home.sanctum.gate();
        let card = asked(done::<Connect>(gate, &two.bob, raw(connects(&docs()))).await);
        let stands = async || testing::card_stands(&two.home.sanctum, card).await;
        assert_eq!(stands().await, ("open", 0));
        two.home.clock.advance_ms(60 * 60 * 1_000);
        let answers = async |revision: u64| {
            let args = json!({ "card": card, "revision": revision, "verdict": "cancel" });
            let refused = two.home.settle(&two.bob, raw(args)).await.unwrap_err();
            refused.refusal().message.to_string()
        };
        if is_answered_first {
            assert_eq!(answers(0).await, "This card has timed out.");
        }
        let removed = two.within(two.him(), |tx, cards, me| {
            cards.removed(tx, me, Defined::ToolServer("docs"), "docs")
        });
        assert_eq!(removed.await, Ok(()));
        assert_eq!(stands().await, ("expired", 1), "{is_answered_first}");
        assert_eq!(answers(1).await, "This card has timed out.");
        assert_eq!(stands().await, ("expired", 1), "{is_answered_first}");
    }
}

/// A signature that nobody used is over with the thing it was for, and ends
/// once, however often that is removed.
#[tokio::test]
async fn a_signature_that_was_not_used_ends_once() {
    let two = Two::new().await;
    let gate = two.home.sanctum.gate();
    let card = asked(done::<Connect>(gate, &two.bob, raw(connects(&docs()))).await);
    answer(two.home.signs(&two.bob, &bob(), card).await);
    let stands = async || testing::card_stands(&two.home.sanctum, card).await;
    assert_eq!(stands().await, ("settled", 1));
    for _ in 0..2 {
        let removed = two.within(two.him(), |tx, cards, me| {
            cards.removed(tx, me, Defined::ToolServer("docs"), "docs")
        });
        assert_eq!(removed.await, Ok(()));
        assert_eq!(stands().await, ("settled", 2));
    }
}
