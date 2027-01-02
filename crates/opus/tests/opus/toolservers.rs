// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! Servers outside the home whose tools its people use, from the moment one
//! is connected: what it is asked and where that goes, what is kept of what
//! it says, and what a call of one of its tools comes to. The teller, and
//! every server behind it, is the test's.

#[path = "toolservers/accounts.rs"]
mod accounts;
#[path = "toolservers/allowed.rs"]
mod allowed;
#[path = "toolservers/answers.rs"]
mod answers;
#[path = "toolservers/bare.rs"]
mod bare;
#[cfg(target_os = "linux")]
#[path = "toolservers/live.rs"]
mod live;
#[path = "toolservers/orders.rs"]
mod orders;

use std::collections::{BTreeMap, BTreeSet};
use std::net::IpAddr;
use std::path::Path;
use std::pin::{Pin, pin};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, mpsc};

use arca::Lane;
use arca::testkit::{opening_in, read_by_hand};
use compendium::Compendium;
use compendium::testkit::FakeBuilds;
use opus::ops::{
    ToolserverCall, ToolserverCallAnswer, ToolserverCheck, ToolserverCreate, ToolserverDelete,
    ToolserverHandlers, ToolserverInspect, ToolserverList, ToolserverUpdate,
};
use opus::testkit::Hosts;
use opus::{EgressPolicy, LocusEndpoint, Opus};
use prima::confirm::Detail;
use prima::dest::{Destination, HostPattern, Method, PathPrefix, Scheme};
use prima::op::CameTo;
use prima::placement::Placement;
use prima::teller::{Answer, CredentialKind, Job};
use prima::{
    AthanorId, Catalog, Class, EntryId, GateRejection, Generation, Operation, PersonId, Refusal,
    RunId, StandingId, TurnId,
};
use sanctum::testing::{
    AllowGate, Decisions, Directory, FakeCustody, Fences, Inline, LiveGate, NoQuota, Outside,
    Parts, Rights, Signatures, alice, answers_kept, athanor_of, card_state, enters_anew, neighbour,
    people, person, places, revokes, store,
};
use sanctum::{
    Caller, Custody, Execution, ExecutionFences, Foundation, RawCall, RunClaim, Sanctum, ToolFacts,
    ToolProxy, TurnClaim, VaultEntry, unrepeatable,
};
use serde_json::value::to_raw_value;
use serde_json::{Value, json};
use tokio::sync::oneshot;

use crate::support::{Folder, Runtime, SERVICE, public, raised, root, signed_in, signs, stops};

const HOST: &str = "tools.example";
const URL: &str = "https://tools.example/mcp";

/// The attempts Opus holds open, its own askings among them, and those a
/// test does.
struct Open(Fences, Steps);

/// The step each turn is at, in a home whose Gate decides by its own rows.
type Steps = Arc<Mutex<BTreeMap<TurnId, Generation>>>;

impl ExecutionFences for Open {
    fn holds(
        &self,
        rows: &arca::AthanorRead<'_, '_>,
        execution: Execution,
    ) -> Result<bool, Refusal> {
        let opus = match execution {
            Execution::Run { run, attempt } => opus::ports::Fences.holds(rows, run, attempt)?,
            Execution::Turn { turn, fence } => self.1.lock().unwrap().get(&turn) == Some(&fence),
        };
        Ok(opus || self.0.holds(rows, execution)?)
    }
}

/// A home whose people connect servers.
struct Home {
    sanctum: Arc<Sanctum>,
    compendium: Arc<Compendium>,
    opus: Arc<Opus>,
    /// The teller, and what each server it is sent to answers.
    custody: FakeCustody,
    hosts: Hosts,
    signatures: Signatures,
    rights: Rights,
    decisions: Decisions,
    fences: Fences,
    steps: Steps,
    clock: arca::testkit::Clock,
    tasks: Arc<Inline>,
    me: PersonId,
    /// The credential of `me` for `HOST`.
    key: EntryId,
    /// The last number a request was given, as the home counts them.
    asked: AtomicU64,
}

fn listed(private: &[&str]) -> EgressPolicy {
    EgressPolicy {
        private_hosts: private.iter().map(|host| (*host).to_owned()).collect(),
        own: vec!["93.184.216.0/24".parse().unwrap()],
    }
}

fn hosts() -> Hosts {
    Hosts::default().at(HOST, public())
}

/// What a credential may be sent to: posts to `host`, below `path`.
fn only(host: &str, path: Option<&str>) -> Destination {
    Destination {
        hosts: vec![HostPattern::parse(host).unwrap()],
        scheme: Scheme::Https,
        port: 443,
        methods: vec![Method::Post],
        paths: path
            .map(|path| PathPrefix::parse(path).unwrap())
            .into_iter()
            .collect(),
    }
}

fn entry(number: u8, live: bool, destination: Destination) -> VaultEntry {
    VaultEntry {
        entry: EntryId::mint(1, [number; 10]),
        revision: 1,
        name: format!("Key {number}"),
        destination,
        placement: Some(Placement::declared("authorization: Bearer {}")),
        disclosable: false,
        live,
        entered: 1,
        expires_at: None,
    }
}

impl Home {
    fn open() -> Self {
        Self::on(hosts(), listed(&["tools.lan"]))
    }

    /// One whose Gate lets in everybody who signs. It has no Locus.
    fn on(hosts: Hosts, egress: EgressPolicy) -> Self {
        Self::opened(hosts, egress, AllowGate::sanctum)
    }

    /// The same in `folder`, whose rows have a thread of their own: whoever asks
    /// for a transaction may be gone before it is done.
    fn within(folder: &Path, hosts: Hosts) -> Self {
        Self::opened(hosts, listed(&[]), |gate, parts| {
            let opening = opening_in(folder, None, &parts.domains(), &parts.clock).unwrap();
            gate.over(Foundation::new(opening.store, opening.cap), parts)
        })
    }

    fn opened(
        hosts: Hosts,
        egress: EgressPolicy,
        opens: impl FnOnce(AllowGate, Parts) -> Sanctum,
    ) -> Self {
        let gate = AllowGate {
            signatures: Some(Signatures::default()),
            ..AllowGate::default()
        };
        let (signatures, rights) = (gate.signatures.clone().unwrap(), gate.rights.clone());
        let decisions = gate.decisions.clone();
        Self {
            signatures,
            rights,
            decisions,
            ..Self::of(None, hosts, egress, FakeCustody::custody, |parts| {
                opens(gate, parts)
            })
        }
    }

    /// One whose Gate decides as a home's does, by its own rows, and its
    /// person's browser.
    async fn live() -> (Self, Caller) {
        Self::live_at(None).await
    }

    /// The same, on the Locus whose runtime is `runtime`.
    async fn live_at(runtime: Option<&Runtime>) -> (Self, Caller) {
        let gate = |parts| LiveGate.sanctum(parts);
        // What the teller is asked of is what the home's rows keep.
        // Where accounts are renewed is found once a test lets it be.
        let hosts = hosts().at(accounts::PROVIDER, public());
        let hosts = hosts.holding(accounts::PROVIDER);
        let mut home = Self::of(runtime, hosts, listed(&[]), FakeCustody::unkept, gate);
        let (browser, me, _) = signed_in(&home.sanctum).await;
        home.me = me;
        let key = entry(1, true, only(HOST, None));
        store(&home.sanctum, me, CredentialKind::ApiKey, key).await;
        (home, browser)
    }

    fn of(
        runtime: Option<&Runtime>,
        hosts: Hosts,
        egress: EgressPolicy,
        client: impl FnOnce(&FakeCustody) -> Custody,
        gate: impl FnOnce(Parts) -> Sanctum,
    ) -> Self {
        let (clock, tasks) = (arca::testkit::clock(), Arc::new(Inline::default()));
        let (custody, fences) = (FakeCustody::default(), Fences::default());
        let steps = Steps::default();
        let parts = Parts {
            clock: clock.clone(),
            tasks: tasks.clone(),
            catalog: opus::ops::declare(sanctum::ops::declare(Catalog::default())),
            custody: client(&custody),
            entries: Arc::new(compendium::ports::Facts),
            fences: Arc::new(Open(fences.clone(), steps.clone())),
            tools: Arc::new(opus::ports::ToolTable),
            definitions: Arc::new(opus::ports::DefinitionTable {
                egress: egress.clone(),
                readers: Arc::new(opus::testkit::NobodyWaits),
            }),
            directory: Arc::new(Directory::holding(&[&alice()])),
            ..Parts::default()
        };
        let parts = parts.with_domains(&[compendium::DOMAIN, opus::DOMAIN]);
        let sanctum = Arc::new(gate(parts));
        let compendium = Arc::new(Compendium::new(
            sanctum.clone(),
            Arc::new(FakeBuilds::default()),
            Arc::new(Outside::default()),
            Arc::new(NoQuota),
            Vec::new(),
        ));
        let endpoint = runtime.map(|runtime| LocusEndpoint {
            dial: Arc::new(runtime.clone()),
            service: SERVICE.to_owned(),
            root: root(),
            builds: None,
            backends: None,
        });
        let opus = hosts.clone().under(egress);
        let opus = opus.opus(sanctum.clone(), compendium.clone(), endpoint);
        Self {
            opus: Arc::new(opus),
            sanctum,
            compendium,
            custody,
            hosts,
            signatures: Signatures::default(),
            rights: Rights::default(),
            decisions: Decisions::default(),
            fences,
            steps,
            clock,
            tasks,
            me: people().seated[0],
            key: entry(1, true, only(HOST, None)).entry,
            asked: AtomicU64::new(0),
        }
    }

    /// How `me` has `url` reached with their credential.
    fn at(&self, url: &str) -> Value {
        let attached = json!({
            "entry": self.key, "header": "Authorization", "template": "Bearer {}"
        });
        json!({ "url": { "url": url, "attached": attached } })
    }

    // --- What the server answers ---

    /// The next request is answered `status` with `headers` and `body`.
    fn responds(&self, status: u16, headers: &[(&str, &str)], body: &[u8]) {
        let owned = |(name, value): &(&str, &str)| ((*name).to_owned(), (*value).to_owned());
        let headers = headers.iter().map(owned).collect();
        let pieces = body.chunks(60_000).map(<[u8]>::to_vec).collect();
        let head = Ok(Answer::Head { status, headers });
        drop(self.custody.clone().answers_with(head, pieces));
    }

    /// The next request, which is the next by its number too, is answered
    /// `result`.
    fn answers(&self, result: Value) {
        let id = self.asked.fetch_add(1, Ordering::Relaxed) + 1;
        self.returns(id, &result);
    }

    /// The same of the one that has the number `id`.
    fn returns(&self, id: u64, result: &Value) {
        let body = json!({ "jsonrpc": "2.0", "id": id, "result": result }).to_string();
        self.responds(
            200,
            &[("content-type", "application/json")],
            body.as_bytes(),
        );
    }

    /// The next that asks what the server offers is told `tools`.
    fn offers(&self, tools: Value) {
        self.answers(json!({ "capabilities": { "tools": {} } }));
        self.answers(json!({ "tools": tools }));
    }

    /// The next who greets it finds that it speaks the older revision, and is
    /// known by `session` from then on. That it was greeted is told it next.
    fn opens(&self, session: &str) {
        let content = ("content-type", "application/json");
        let id = self.asked.fetch_add(1, Ordering::Relaxed) + 1;
        let no = json!({ "jsonrpc": "2.0", "id": id, "error": { "code": -32_601, "message": "" } });
        self.responds(200, &[content], no.to_string().as_bytes());
        let id = self.asked.fetch_add(1, Ordering::Relaxed) + 1;
        let yes =
            json!({ "jsonrpc": "2.0", "id": id, "result": { "capabilities": { "tools": {} } } });
        let named = [content, ("mcp-session-id", session)];
        self.responds(200, &named, yes.to_string().as_bytes());
    }

    /// By which session the last request was sent.
    fn known_by(&self) -> Option<String> {
        let Some((Job::Send { head, .. }, _)) = self.custody.asked().pop() else {
            panic!("the teller is asked to send and for nothing else");
        };
        let mut headers = head.headers.into_iter();
        let session = headers.find(|(name, _)| name == "mcp-session-id");
        session.map(|(_, session)| session)
    }

    /// The next request has no answer the client reads.
    fn fails(&self) {
        self.asked.fetch_add(1, Ordering::Relaxed);
        self.responds(503, &[], b"");
    }

    /// Every request that left so far: where to, at which address, and its
    /// method.
    fn sent(&self) -> Vec<(String, String, String)> {
        let sent = self.custody.asked().into_iter().map(|(job, body)| {
            let Job::Send { head, address, .. } = job else {
                panic!("the teller is asked to send and for nothing else");
            };
            let body: Value = serde_json::from_slice(&body).unwrap();
            let method = body["method"].as_str().unwrap().to_owned();
            (head.url, address.to_string(), method)
        });
        sent.collect()
    }

    /// Whose credential went with each of them.
    fn attached(&self) -> Vec<(AthanorId, EntryId)> {
        let sent = self.custody.asked().into_iter().map(|(job, _)| {
            let Job::Send { binding, .. } = job else {
                panic!("the teller is asked to send and for nothing else");
            };
            (binding.athanor, binding.entry)
        });
        sent.collect()
    }

    // --- What its people do ---

    /// Makes the call `args` of `O`, whose handler is `$first`, or `$again`
    /// for one made again under its key.
    async fn create(&self, who: &Caller, raw: RawCall) -> Result<Value, GateRejection> {
        let (first, again) = (self.opus.clone(), self.opus.clone());
        let answered = self.sanctum.gate().answer::<ToolserverCreate>(
            who,
            raw,
            |call| Box::pin(async move { ToolserverHandlers::create(&*first, call).await }),
            |call| Box::pin(async move { again.create_repeat(call).await }),
        );
        Ok(serde_json::from_str(answered.await?.get()).unwrap())
    }

    async fn update(&self, who: &Caller, raw: RawCall) -> Result<Value, GateRejection> {
        let (first, again) = (self.opus.clone(), self.opus.clone());
        let answered = self.sanctum.gate().answer::<ToolserverUpdate>(
            who,
            raw,
            |call| Box::pin(async move { ToolserverHandlers::update(&*first, call).await }),
            |call| Box::pin(async move { again.update_repeat(call).await }),
        );
        Ok(serde_json::from_str(answered.await?.get()).unwrap())
    }

    async fn call(&self, who: &Caller, raw: RawCall) -> Result<Value, GateRejection> {
        let (first, again) = (self.opus.clone(), self.opus.clone());
        let answered = self.sanctum.gate().answer::<ToolserverCall>(
            who,
            raw,
            |call| Box::pin(async move { ToolserverHandlers::call(&*first, call).await }),
            |call| Box::pin(async move { again.call_repeat(call).await }),
        );
        Ok(serde_json::from_str(answered.await?.get()).unwrap())
    }

    async fn list(&self, who: PersonId, args: Value) -> Result<Value, GateRejection> {
        self.list_by(&in_a_shell(who), args).await
    }

    /// Has `server` be asked again by its person.
    async fn checks(&self, server: &str) -> Value {
        self.checking(server).await.unwrap()
    }

    async fn checking(&self, server: &str) -> Result<Value, GateRejection> {
        // By a device of theirs: no session of these tests lasts for days.
        let first = self.opus.clone();
        let who = sanctum::testing::by_device(self.me);
        let answered = self.sanctum.gate().answer::<ToolserverCheck>(
            &who,
            raw(None, &json!({ "server": server })),
            |call| Box::pin(async move { ToolserverHandlers::check(&*first, call).await }),
            unrepeatable,
        );
        Ok(serde_json::from_str(answered.await?.get()).unwrap())
    }

    async fn list_by(&self, who: &Caller, args: Value) -> Result<Value, GateRejection> {
        let first = self.opus.clone();
        let answered = self.sanctum.gate().answer::<ToolserverList>(
            who,
            raw(None, &args),
            |call| Box::pin(async move { ToolserverHandlers::list(&*first, call).await }),
            unrepeatable,
        );
        Ok(serde_json::from_str(answered.await?.get()).unwrap())
    }

    async fn inspect(&self, who: &Caller, server: &str) -> Result<Value, GateRejection> {
        let first = self.opus.clone();
        let answered = self.sanctum.gate().answer::<ToolserverInspect>(
            who,
            raw(None, &json!({ "server": server })),
            |call| Box::pin(async move { ToolserverHandlers::inspect(&*first, call).await }),
            unrepeatable,
        );
        Ok(serde_json::from_str(answered.await?.get()).unwrap())
    }

    /// What the card of `args` says of the server first, as it stands there,
    /// before what its other arguments say.
    async fn shows_first(&self, args: &Value) -> Vec<(String, String)> {
        let who = person(self.me);
        let asked = raw(None, args);
        let waits = if args.get("seen").is_some() {
            self.update(&who, asked).await
        } else {
            self.create(&who, asked).await
        };
        let card = waits.unwrap_err().card().unwrap();
        let shown = self.signatures.preview(card).unwrap();
        let labels = shown.labels.into_iter();
        let first = labels.take_while(|(_, label)| label != "Name");
        let lines = |(name, label): (String, String)| match &shown.details[&name] {
            Detail::Text(text) => vec![(label, text.clone())],
            Detail::List(items) => items.iter().map(|it| (label.clone(), it.clone())).collect(),
        };
        first.flat_map(lines).collect()
    }

    async fn delete(&self, who: PersonId, server: &str) -> Result<Value, GateRejection> {
        self.delete_by(&person(who), server).await
    }

    /// Disconnects `server` as it is now.
    async fn delete_by(&self, who: &Caller, server: &str) -> Result<Value, GateRejection> {
        let is = self.inspect(who, server).await?;
        let seen = is["server"]["revision"].as_u64().unwrap();
        self.delete_at(who, server, seen).await
    }

    /// Disconnects `server`, which its person saw at the revision `seen`.
    async fn delete_at(
        &self,
        who: &Caller,
        server: &str,
        seen: u64,
    ) -> Result<Value, GateRejection> {
        let first = self.opus.clone();
        let answered = self.sanctum.gate().answer::<ToolserverDelete>(
            who,
            raw(None, &json!({ "server": server, "seen": seen })),
            |call| Box::pin(async move { ToolserverHandlers::delete(&*first, call).await }),
            unrepeatable,
        );
        Ok(serde_json::from_str(answered.await?.get()).unwrap())
    }

    /// `args` as a call that its person has signed for.
    async fn signed(&self, who: &Caller, key: Option<&str>, args: &Value) -> RawCall {
        let raw = raw(key, args);
        let asked = if args.get("seen").is_some() {
            self.update(who, raw.clone()).await
        } else {
            self.create(who, raw.clone()).await
        };
        let waits = asked.expect_err("a server is connected with a signature");
        let card = waits.card().expect("which is asked for on a card");
        assert!(self.signatures.sign(card));
        RawCall {
            confirmation: Some(card),
            ..raw
        }
    }

    /// `me` connects `args`, and signs for it.
    async fn connects(&self, args: Value) -> Result<Value, GateRejection> {
        let who = person(self.me);
        let raw = self.signed(&who, None, &args).await;
        self.create(&who, raw).await
    }

    async fn changes(&self, args: Value) -> Result<Value, GateRejection> {
        let who = person(self.me);
        let raw = self.signed(&who, None, &args).await;
        self.update(&who, raw).await
    }

    /// One round of what Opus does by itself, to the end of what it began.
    async fn round(&self) {
        self.begins_round().await;
        self.tasks.settle().await;
    }

    /// The same up to where each server that is due is about to be asked.
    async fn begins_round(&self) {
        self.opus.start();
        let (cancel, rounds) = self.tasks.take("opus.tool_servers").unwrap();
        cancel.cancel();
        rounds.await;
    }

    /// A home whose `github` offers `tools`, and has said so.
    async fn with(tools: Value) -> Self {
        let home = Self::open();
        home.has("github", URL, tools).await;
        home
    }

    async fn has(&self, server: &str, url: &str, tools: Value) {
        let args = json!({ "server": server, "at": self.at(url) });
        self.connects(args).await.unwrap();
        self.offers(tools);
        self.round().await;
        assert_eq!(self.stands(self.me, server).await["state"], "connected");
    }

    /// How `server` of `who` stands.
    async fn stands(&self, who: PersonId, server: &str) -> Value {
        let listed = self.list(who, json!({})).await.unwrap();
        let servers = listed["servers"]["servers"].as_array().unwrap();
        let named = servers.iter().find(|it| it["server"] == server);
        named.cloned().unwrap_or_default()
    }

    /// What the Gate is told of a tool of `who`.
    async fn declared(&self, who: PersonId, server: &str, tool: &str) -> Option<ToolFacts> {
        let (server, tool) = (server.to_owned(), tool.to_owned());
        let read = self.sanctum.store().read(move |tx| {
            let grant = arca::testkit::athanor(tx, athanor_of(who));
            opus::ports::ToolTable.tool(&tx.athanor(&grant), &server, &tool)
        });
        read.await.unwrap()
    }

    /// The person who has no server yet.
    fn other(&self) -> PersonId {
        people().seated[1]
    }
}

/// `who` by a standing of theirs, which ends with no session however long a
/// test goes on.
fn in_a_shell(who: PersonId) -> Caller {
    sanctum::testing::channel(StandingId::mint(1, [9; 10]), who)
}

fn raw(key: Option<&str>, args: &Value) -> RawCall {
    RawCall {
        idem: key.map(str::to_owned),
        ..RawCall::new(to_raw_value(args).unwrap().into())
    }
}

/// A call of `tool` of `github`.
fn uses(key: Option<&str>, tool: &str, arguments: Value) -> RawCall {
    raw(
        key,
        &json!({ "server": "github", "tool": tool, "arguments": arguments }),
    )
}

fn why(refused: Result<Value, GateRejection>) -> (Class, String) {
    let refused = refused.expect_err("it is refused");
    (
        refused.class(),
        refused.refusal().reason.as_str().to_owned(),
    )
}

fn reason(refused: Result<Value, GateRejection>) -> String {
    why(refused).1
}

fn tool(name: &str) -> Value {
    json!({ "name": name, "description": format!("Does {name}."), "inputSchema": {
        "type": "object", "properties": { "repo": { "type": "string" } }
    } })
}

// --- Connecting ---

#[tokio::test]
async fn a_server_is_connected_by_a_signature_and_asked_what_it_offers() {
    let home = Home::open();
    let args = json!({ "server": "github", "at": home.at(URL) });
    let who = person(home.me);
    let signed = home.signed(&who, Some("once"), &args).await;
    let created = json!({ "created": { "server": "github", "revision": 1 } });
    assert_eq!(home.create(&who, signed.clone()).await.unwrap(), created);
    let stands = home.stands(home.me, "github").await;
    let unasked = json!({
        "server": "github", "revision": 1, "reached": { "url": URL }, "state": "unasked", "tools": 0
    });
    assert_eq!(stands, unasked);
    // The same call is answered the same, and its signature is used up.
    assert_eq!(home.create(&who, signed.clone()).await.unwrap(), created);
    let again = RawCall {
        idem: Some("another".to_owned()),
        ..signed
    };
    assert_eq!(reason(home.create(&who, again).await), "confirmation_used");
    assert!(home.sent().is_empty(), "nobody is asked in the call itself");

    let quiet = json!({ "name": "quiet" });
    home.offers(json!([tool("issues.list"), quiet]));
    home.round().await;
    let stands = home.stands(home.me, "github").await;
    assert_eq!(
        (&stands["state"], &stands["tools"]),
        (&json!("connected"), &json!(2))
    );
    let at = format!("{}:443", public());
    let sent = |method: &str| (URL.to_owned(), at.clone(), method.to_owned());
    assert_eq!(home.sent(), [sent("server/discover"), sent("tools/list")]);
    // The credential goes where its person said, by a leave for each.
    let (job, _) = home.custody.asked().remove(0);
    let Job::Send { head, binding, .. } = job else {
        unreachable!();
    };
    let placement = binding.placement.as_ref().map(Placement::as_str);
    assert_eq!(placement, Some("authorization: Bearer {}"));
    assert_eq!(binding.entry, home.key);
    assert!(head.headers.iter().all(|(name, _)| name != "authorization"));
    assert_eq!(home.attached(), [(athanor_of(home.me), home.key); 2]);

    // What it offers, and one of it with what it takes.
    let offers = home
        .list(home.me, json!({ "server": "github" }))
        .await
        .unwrap();
    let expected = json!({ "tools": { "tools": [
        { "tool": "issues.list", "description": "Does issues.list." }, { "tool": "quiet" }
    ], "count": 2, "of": offers["tools"]["of"], "state": "connected" } });
    assert_eq!(offers, expected);
    let one = json!({ "server": "github", "tool": "issues.list" });
    let one = home.list(home.me, one).await.unwrap();
    let schema = tool("issues.list")["inputSchema"].clone();
    assert_eq!(one["tool"]["input_schema"], schema);
    let facts = home
        .declared(home.me, "github", "issues.list")
        .await
        .unwrap();
    assert_eq!(
        serde_json::from_str::<Value>(&facts.input_schema).unwrap(),
        schema
    );
}

/// What a server is called, what it may offer and what it is are judged as
/// they are said, and nobody signs for one that is not connected.
#[tokio::test]
async fn a_server_that_is_not_defined_as_one_may_be_is_not_connected() {
    let home = Home::open();
    let who = person(home.me);
    let program = json!({ "server": "github", "at": { "program": "none" } });
    let named = |server: &str| json!({ "server": server, "at": home.at(URL) });
    let offers = |tools: Value| json!({ "server": "github", "at": home.at(URL), "tools": tools });
    for (args, expected) in [
        (named("GitHub"), "server_name_invalid"),
        (named("a:b"), "server_name_invalid"),
        (offers(json!(["*.list"])), "server_tools_invalid"),
        (program, "tool_server_program_not_found"),
    ] {
        let refused = home.create(&who, raw(None, &args)).await;
        assert_eq!(reason(refused), expected, "{args}");
    }
    let listed = home.list(home.me, json!({})).await.unwrap();
    assert_eq!(listed, json!({ "servers": { "servers": [] } }));
    assert!(home.hosts.looked_up().is_empty() && home.sent().is_empty());
}

/// Where nothing is ever sent is said as the address is given, connected or
/// changed, and nobody signs for it first.
#[tokio::test]
async fn a_server_at_an_address_nothing_goes_to_is_refused_before_anybody_signs() {
    let home = Home::with(json!([])).await;
    let who = person(home.me);
    let looked_up = home.hosts.looked_up();
    for (url, expected) in [
        ("http://tools.example/mcp", "server_address_invalid"),
        ("https://me:x@tools.example/", "server_address_invalid"),
        (
            "https://tools.example/?api_key=planted",
            "server_address_names_secret",
        ),
        (
            "https://169.254.169.254/latest",
            "tool_server_address_refused",
        ),
        ("https://[::1]/mcp", "tool_server_address_refused"),
        ("https://93.184.216.7/mcp", "tool_server_address_refused"),
        ("https://10.0.0.7/mcp", "tool_server_address_refused"),
        ("https://127.1/mcp", "tool_server_address_refused"),
        ("https://localhost/mcp", "tool_server_address_refused"),
        ("https://mcp.localhost/", "tool_server_address_refused"),
    ] {
        let made = json!({ "server": "mine", "at": home.at(url) });
        let refused = home.create(&who, raw(None, &made)).await;
        assert_eq!(reason(refused), expected, "{url}");
        let moved = json!({ "server": "github", "seen": 1, "at": home.at(url) });
        let refused = home.update(&who, raw(None, &moved)).await;
        assert_eq!(reason(refused), expected, "{url}");
    }
    assert_eq!(home.hosts.looked_up(), looked_up);
}

/// A credential that a server cannot be given is said to be as it is named,
/// connected or changed, and nobody signs for it first. One that ended, is
/// for elsewhere, is of another kind or is somebody else's is told apart from
/// none by nobody. A header that carries none is refused with them.
#[tokio::test]
async fn a_server_with_a_credential_that_does_not_fit_is_refused_before_anybody_signs() {
    let (home, browser) = Home::live().await;
    home.connects_as(&browser, "github").await;
    let other = neighbour(&home.sanctum, 1).await;
    let elsewhere = VaultEntry {
        placement: Some(Placement::declared("x-api-key: {}")),
        ..entry(7, true, only(HOST, None))
    };
    let key = CredentialKind::ApiKey;
    for (whose, kind, kept) in [
        (home.me, key, entry(2, false, only(HOST, None))),
        (home.me, key, entry(3, true, only("other.example", None))),
        (home.me, key, entry(4, true, only(HOST, Some("/v2")))),
        (other, key, entry(5, true, only(HOST, None))),
        (
            home.me,
            CredentialKind::Chat,
            entry(6, true, only(HOST, None)),
        ),
        (home.me, key, elsewhere),
    ] {
        store(&home.sanctum, whose, kind, kept).await;
    }
    let with = |number: u8, header: &str, template: &str| {
        let entry = EntryId::mint(1, [number; 10]);
        let attached = json!({ "entry": entry, "header": header, "template": template });
        json!({ "url": { "url": URL, "attached": attached } })
    };
    let reads = |number| with(number, "Authorization", "Bearer {}");
    // Number 9 is nobody's.
    let unfit = [2, 3, 4, 5, 6, 9].map(|number| (reads(number), "server_credential_elsewhere"));
    let elsewhere = [reads(7), with(1, "x-api-key", "{}")];
    let elsewhere = elsewhere.map(|at| (at, "credential_placed_elsewhere"));
    let unsent = [
        ("mcp-session-id", "{}"),
        ("Content-Type", "{}"),
        ("host", "{}"),
        ("a b", "{}"),
        ("authorization", "Bearer"),
        ("authorization", "{} {}"),
        ("authorization", "a\r\nb: {}"),
    ];
    let unsent = unsent.map(|(header, around)| (with(1, header, around), "server_header_invalid"));
    for (at, expected) in unfit.into_iter().chain(elsewhere).chain(unsent) {
        let made = json!({ "server": "mine", "at": at });
        let refused = home.create(&browser, raw(None, &made)).await;
        assert_eq!(reason(refused), expected, "{at}");
        let moved = json!({ "server": "github", "seen": 1, "at": at });
        let refused = home.update(&browser, raw(None, &moved)).await;
        assert_eq!(reason(refused), expected, "{at}");
    }
    // One that fits is asked about.
    let made = json!({ "server": "mine", "at": home.at(URL) });
    let asked = home.create(&browser, raw(None, &made)).await;
    assert!(asked.unwrap_err().card().is_some());
}

/// Whoever has one of a name, or as many as they may, is told so before they
/// sign for another.
#[tokio::test]
async fn a_name_is_one_server_s_and_a_person_has_so_many() {
    let home = Home::open();
    let who = person(home.me);
    let named = |name: String| json!({ "server": name, "at": home.at(URL) });
    for n in 0..64 {
        home.connects(named(format!("s{n}"))).await.unwrap();
    }
    for (name, expected) in [("s1", "server_exists"), ("s64", "server_limit")] {
        let refused = home.create(&who, raw(None, &named(name.to_owned()))).await;
        assert_eq!(why(refused), (Class::Conflict, expected.to_owned()));
    }
    let gone = home.delete(home.me, "s1").await.unwrap();
    assert_eq!(gone, json!({ "deleted": { "server": "s1" } }));
    let again = home.delete_at(&who, "s1", 2).await;
    assert_eq!(reason(again), "server_not_found");
    home.connects(named("s64".to_owned())).await.unwrap();
}

/// A tool that a server may offer no more is taken away though its credential
/// is not, and so is the server where it is another. It is counted once, in the
/// change that does.
#[tokio::test]
async fn a_change_that_leaves_fewer_tools_or_another_server_is_counted() {
    let home = Home::open();
    let plain = |path: &str| json!({ "url": { "url": format!("https://tools.example/{path}") } });
    let made = json!({ "server": "github", "at": plain("mcp") });
    home.connects(made).await.unwrap();
    let count = async || home.sanctum.store().mark().await.unwrap().authority_rev;
    for (seen, (what, path, tools, takes)) in (1..).zip([
        ("nothing", "mcp", None, false),
        ("some tools", "mcp", Some(vec!["issues.*", "get"]), true),
        ("more tools", "mcp", Some(vec!["issues.*", "get*"]), false),
        ("a tool", "mcp", Some(vec!["issues.list", "get*"]), true),
        ("no tool", "mcp", None, false),
        ("where it is", "other", None, true),
    ]) {
        let mut args = json!({ "server": "github", "seen": seen, "at": plain(path) });
        if let Some(tools) = tools {
            args["tools"] = json!(tools);
        }
        let counted = count().await;
        home.changes(args).await.unwrap();
        assert_eq!(count().await, counted + u64::from(takes), "{what}");
    }
}

#[tokio::test]
async fn of_two_changes_of_one_revision_the_first_is_made() {
    let home = Home::with(json!([tool("get")])).await;
    let was = home.declared(home.me, "github", "get").await.unwrap();
    let change = |seen: u64, path: &str| {
        let at = home.at(&format!("https://tools.example/{path}"));
        json!({ "server": "github", "seen": seen, "at": at })
    };
    let who = person(home.me);
    let [one, other] = [("one", change(1, "one")), ("other", change(1, "other"))];
    let one = (home.signed(&who, Some(one.0), &one.1).await, one.1);
    let other = home.signed(&who, Some(other.0), &other.1).await;
    let updated = json!({ "updated": { "server": "github", "revision": 2 } });
    assert_eq!(home.update(&who, one.0.clone()).await.unwrap(), updated);
    let refused = why(home.update(&who, other).await);
    assert_eq!(refused, (Class::Conflict, "server_changed".to_owned()));
    assert_eq!(home.update(&who, one.0.clone()).await.unwrap(), updated);
    // What the server before it offered is not this one's.
    let stands = home.stands(home.me, "github").await;
    assert_eq!(
        stands["reached"],
        json!({ "url": "https://tools.example/one" })
    );
    assert_eq!(
        (&stands["state"], &stands["tools"]),
        (&json!("unasked"), &json!(0))
    );
    assert!(home.declared(home.me, "github", "get").await.is_none());
    home.offers(json!([tool("get")]));
    home.round().await;
    // The same declaration at another address is another tool.
    let now = home.declared(home.me, "github", "get").await.unwrap();
    assert_eq!(now.input_schema, was.input_schema);
    assert_ne!(now.digest, was.digest);
    // A change that was changed again is no answer to its own call.
    home.changes(change(2, "again")).await.unwrap();
    assert_eq!(why(home.update(&who, one.0).await).0, Class::Uncertain);
    assert_eq!(
        reason(
            home.update(
                &who,
                raw(
                    None,
                    &json!({
                        "server": "none", "seen": 1, "at": home.at(URL)
                    })
                )
            )
            .await
        ),
        "server_not_found"
    );
}

/// A change replaces the whole of a server, so what it begins from says the
/// whole of it: sent back as it was said, it takes no restriction and no
/// credential away.
#[tokio::test]
async fn a_server_said_back_as_it_was_inspected_stays_as_it_is() {
    let home = Home::open();
    let who = person(home.me);
    let bare = json!({ "url": { "url": URL } });
    for (n, (at, tools)) in [
        (home.at(URL), Some(json!(["search", "read_*"]))),
        (home.at(URL), None),
        (bare, Some(json!(["search"]))),
    ]
    .into_iter()
    .enumerate()
    {
        let server = format!("s{n}");
        let mut args = json!({ "server": server, "at": at });
        if let Some(tools) = tools {
            args["tools"] = tools;
        }
        home.connects(args.clone()).await.unwrap();
        let inspected = home.inspect(&who, &server).await.unwrap();
        // The header is kept in the letters it is sent in.
        if let Some(attached) = args.pointer_mut("/at/url/attached") {
            attached["header"] = json!("authorization");
        }
        // Each change, of whichever server, is at a revision of its own.
        args["revision"] = json!(2 * n + 1);
        assert_eq!(inspected, json!({ "server": args }));

        let mut again = inspected["server"].clone();
        let seen = again.as_object_mut().unwrap().remove("revision").unwrap();
        again["seen"] = seen;
        let first = home.shows_first(&again).await;
        let another = |label: &str| label.starts_with("New") || label.ends_with("until now");
        assert!(!first.iter().any(|(label, _)| another(label)), "{first:?}");
        home.changes(again).await.unwrap();
        args["revision"] = json!(2 * n + 2);
        let inspected = home.inspect(&who, &server).await.unwrap();
        assert_eq!(inspected, json!({ "server": args }));
    }
    assert_eq!(
        reason(home.inspect(&person(home.other()), "s0").await),
        "server_not_found"
    );
}

/// A change of a server: where it is from then on, which tools it may offer, and
/// what its card says first.
type Change<'s> = (Value, Option<Value>, Vec<(&'s str, &'s str)>);

/// Whoever signs for a server is told what is let in anew before anything
/// else, each part of it whole and to the letter, and how each part that is
/// another now was until then.
#[tokio::test]
async fn a_card_says_what_a_change_of_a_server_adds_and_how_it_was() {
    let home = Home::open();
    let (key, other) = (home.key, EntryId::mint(1, [2; 10]));
    let plain = |url: &str| json!({ "url": { "url": url } });
    let with = |entry: EntryId, template: Option<&str>| {
        let mut attached = json!({ "entry": entry, "header": "X-Key" });
        if let Some(template) = template {
            attached["template"] = json!(template);
        }
        json!({ "url": { "url": URL, "attached": attached } })
    };
    let facts = |said: &[(&str, &str)]| -> Vec<(String, String)> {
        let owned = |(label, said): &(&str, &str)| ((*label).to_owned(), (*said).to_owned());
        said.iter().map(owned).collect()
    };
    const EVERY: (&str, &str) = ("Tools", "Every tool it offers");
    // Where it is, and all that is sent there, each called what it is.
    let place = |at: &Value| -> Vec<(String, String)> {
        let mut said = vec![("Address", at["url"]["url"].as_str().unwrap())];
        if let Some(entry) = at["url"]["attached"]["entry"].as_str() {
            let template = at["url"]["attached"]["template"].as_str();
            let around = template.filter(|it| *it != "{}");
            said.extend([
                ("Credential", entry),
                ("Sent in the header", "X-Key"),
                (
                    "Sent as",
                    around.unwrap_or("On its own, with nothing added"),
                ),
            ]);
        }
        facts(&said)
    };
    let made = json!({ "server": "github", "at": plain(URL) });
    let expected = [facts(&[EVERY]), place(&made["at"])].concat();
    assert_eq!(home.shows_first(&made).await, expected);
    let mut named = made.clone();
    named["tools"] = json!(["get"]);
    let expected = [facts(&[("Tool", "“get”")]), place(&made["at"])].concat();
    assert_eq!(home.shows_first(&named).await, expected);

    home.connects(named).await.unwrap();
    let long: Vec<String> = (10..34)
        .map(|n| format!("{n}{}", "t".repeat(198)))
        .collect();
    let named: Vec<String> = long.iter().map(|it| format!("“{it}”")).collect();
    let shortened = format!("{}, {} and 22 more", named[0], named[1]);
    let mut all_long: Vec<_> = named.iter().map(|it| ("Tool", it.as_str())).collect();
    all_long.push(("Until now: tools", "Every tool it offered"));
    let (alone, others) = (
        format!("{key} in x-key, on its own"),
        format!("{other} in x-key, on its own"),
    );
    let bearer = format!("{other} in x-key, as \"Bearer {{}}\"");
    let elsewhere = "https://tools.example/other";
    let get = || Some(json!(["get"]));
    let changes: Vec<Change> = vec![
        (
            plain(URL),
            Some(json!(["get", "set"])),
            vec![
                ("New tool", "“set”"),
                ("Tool", "“get”"),
                ("Until now: tools", "“get”"),
            ],
        ),
        // One goes and another comes.
        (
            plain(URL),
            Some(json!(["set", "read, write"])),
            vec![
                ("New tool", "“read, write”"),
                ("Tool", "“set”"),
                ("Until now: tools", "“get”, “set”"),
            ],
        ),
        (
            plain(URL),
            Some(json!([" *"])),
            vec![
                ("New tool", "“\\u{20}*”"),
                ("Until now: tools", "“set”, “read, write”"),
            ],
        ),
        (
            plain(URL),
            None,
            vec![EVERY, ("Until now: tools", "“\\u{20}*”")],
        ),
        (plain(URL), Some(json!(long)), all_long),
        (
            with(key, None),
            get(),
            vec![
                ("New tool", "“get”"),
                ("Until now: tools", &shortened),
                ("Until now: credential", "None"),
            ],
        ),
        (with(key, None), get(), vec![("Tool", "“get”")]),
        (
            with(other, Some("{}")),
            get(),
            vec![("Tool", "“get”"), ("Until now: credential", &alone)],
        ),
        (
            with(other, Some("Bearer {}")),
            get(),
            vec![("Tool", "“get”"), ("Until now: credential", &others)],
        ),
        (
            plain(elsewhere),
            get(),
            vec![
                ("Tool", "“get”"),
                ("Until now: address", URL),
                ("Until now: credential", &bearer),
                ("Credential", "None"),
            ],
        ),
    ];
    for (seen, (at, tools, said)) in (1..).zip(changes) {
        let mut args = json!({ "server": "github", "seen": seen, "at": at });
        if let Some(tools) = tools {
            args["tools"] = tools;
        }
        // Where it is stands behind its tools, and how it was behind that.
        let of_tools = |(label, _): &&(&str, &str)| label.contains("ool");
        let tools = said.iter().take_while(of_tools).count();
        let (tools, was) = said.split_at(tools);
        let expected = [facts(tools), place(&args["at"]), facts(was)].concat();
        assert_eq!(home.shows_first(&args).await, expected, "{args}");
        home.changes(args).await.unwrap();
    }
    // Nobody signs for a change of a server that is another by now.
    let late = json!({ "server": "github", "seen": 3, "at": plain(URL) });
    let late = home.update(&person(home.me), raw(None, &late)).await;
    assert_eq!(why(late), (Class::Conflict, "server_changed".to_owned()));
}

/// What was asked and signed of a server is over once it is disconnected.
/// Another of its name is another, whatever its person looked at before.
#[tokio::test]
async fn nothing_that_was_opened_for_a_server_changes_the_next_of_its_name() {
    let (home, browser) = Home::live().await;
    let connects = async |tools: Value| {
        let args = json!({ "server": "github", "at": home.at(URL), "tools": tools });
        let card = home.create(&browser, raw(None, &args)).await.unwrap_err();
        let card = card.card().unwrap();
        signs(&home.sanctum, &browser, card).await;
        let signed = RawCall {
            confirmation: Some(card),
            ..raw(None, &args)
        };
        home.create(&browser, signed).await.unwrap()["created"]["revision"].clone()
    };
    let seen = connects(json!(["get", "drop"])).await;
    let change = |tools: Value| json!({ "server": "github", "seen": seen, "at": home.at(URL), "tools": tools });
    let (waits, signed) = (change(json!(["get"])), change(json!(["drop"])));
    let card_of = async |args: &Value| {
        let asked = home.update(&browser, raw(None, args)).await;
        asked.unwrap_err().card().unwrap()
    };
    let (waiting, ready) = (card_of(&waits).await, card_of(&signed).await);
    signs(&home.sanctum, &browser, ready).await;

    home.delete_by(&browser, "github").await.unwrap();
    assert_eq!(card_state(&home.sanctum, waiting).await, "withdrawn");
    let revision = connects(json!(["get"])).await;
    assert_ne!(revision, seen);
    let late = RawCall {
        confirmation: Some(ready),
        ..raw(None, &signed)
    };
    for call in [late, raw(None, &waits)] {
        let refused = why(home.update(&browser, call).await);
        assert_eq!(refused, (Class::Conflict, "server_changed".to_owned()));
    }
    let now = home.inspect(&browser, "github").await.unwrap();
    assert_eq!(
        (&now["server"]["revision"], &now["server"]["tools"]),
        (&revision, &json!(["get"]))
    );
}

/// Whoever disconnects a server disconnects the one they saw: one that was
/// connected since under its name stays as it is, with what it offers.
#[tokio::test]
async fn a_server_is_disconnected_only_as_it_was_seen() {
    let home = Home::with(json!([tool("get")])).await;
    let who = person(home.me);
    let first = home.stands(home.me, "github").await["revision"].clone();
    let first = first.as_u64().unwrap();
    home.delete_at(&who, "github", first).await.unwrap();
    home.has("github", URL, json!([tool("get")])).await;
    let before = home.stands(home.me, "github").await;

    let no = why(home.delete_at(&who, "github", first).await);
    assert_eq!(no, (Class::Conflict, "server_changed".to_owned()));
    assert_eq!(home.stands(home.me, "github").await, before);
    assert!(home.declared(home.me, "github", "get").await.is_some());

    let second = before["revision"].as_u64().unwrap();
    home.delete_at(&who, "github", second).await.unwrap();
    assert_eq!(home.stands(home.me, "github").await, Value::Null);
}

/// A credential its person took back is not given again unsaid by a change of
/// something else.
#[tokio::test]
async fn a_card_says_that_a_credential_which_was_taken_back_is_given_again() {
    let (home, browser) = Home::live().await;
    home.connects_as(&browser, "github").await;
    let until_now = async |tools: Value| {
        let args = json!({ "server": "github", "seen": 1, "at": home.at(URL), "tools": tools });
        let asked = home.update(&browser, raw(None, &args)).await;
        let card = asked.unwrap_err().card().unwrap();
        let facts = raised(&home.sanctum, &browser, card).await.facts;
        let mut facts = facts.into_iter();
        let fact = facts.find(|fact| fact.label == "Until now: credential");
        fact.map(|fact| fact.value)
    };
    assert_eq!(until_now(json!(["get"])).await, None);
    home.forgets(&browser, "credential").await;
    let said = until_now(json!(["set"])).await.unwrap();
    let expected = format!(
        "“Key 1” ({}) in authorization, as \"Bearer {{}}\". You took it back or changed it since. This gives it again.",
        home.key
    );
    assert_eq!(said, expected);
}

/// A credential that was replaced to go elsewhere in a request goes with a
/// server no more, and that is no reason to refuse the change by which its
/// person sets the server up for it: the card says that it is given anew.
#[tokio::test]
async fn a_server_is_set_up_anew_for_a_credential_that_goes_elsewhere() {
    let (home, browser) = Home::live().await;
    home.connects_as(&browser, "github").await;
    let placement = Placement::declared("x-api-key: {}");
    places(&home.sanctum, home.key, Some(placement)).await;
    let mut args = json!({ "server": "github", "seen": 1, "at": home.at(URL), "tools": ["get"] });
    args["at"]["url"]["attached"] = json!({ "entry": home.key, "header": "x-api-key" });
    let asked = home.update(&browser, raw(None, &args)).await;
    let card = asked.unwrap_err().card().unwrap();
    let facts = raised(&home.sanctum, &browser, card).await.facts;
    let until_now = facts.iter().find(|it| it.label == "Until now: credential");
    assert!(until_now.unwrap().value.contains("or changed it since"));
    signs(&home.sanctum, &browser, card).await;
    let signed = RawCall {
        confirmation: Some(card),
        ..raw(None, &args)
    };
    home.update(&browser, signed).await.unwrap();
    let now = home.inspect(&browser, "github").await.unwrap();
    assert_eq!(now["server"]["revision"], 2);
}

/// What a card said of a credential is held to until the change is made: one
/// that was taken back since is given again by no card that did not say so,
/// whether it waits, is signed, or was let in to be made already.
#[tokio::test]
async fn no_card_gives_a_credential_again_that_was_taken_back_after_it() {
    for stage in ["waits", "is signed", "is let in"] {
        let (home, browser) = Home::live().await;
        home.connects_as(&browser, "github").await;
        let at = home.at(URL);
        let args = json!({ "server": "github", "seen": 1, "at": at, "tools": ["get"] });
        let card_of = async |call: RawCall| {
            let asked = home.update(&browser, call).await;
            asked.unwrap_err().card().unwrap()
        };
        let card = card_of(raw(None, &args)).await;
        let signed = RawCall {
            confirmation: Some(card),
            ..raw(None, &args)
        };
        if stage != "waits" {
            signs(&home.sanctum, &browser, card).await;
        }
        let gate = home.sanctum.gate();
        let let_in = match stage {
            "is let in" => Some(
                gate.admit::<ToolserverUpdate>(&browser, signed.clone())
                    .await,
            ),
            _ => None,
        };
        home.forgets(&browser, "credential").await;
        if let Some(let_in) = let_in {
            let changed = home.opus.tool_servers().update(let_in.unwrap()).await;
            let why = changed.map(drop).unwrap_err();
            assert_eq!(why.reason.as_str(), "confirmation_outdated");
        }
        let another = card_of(signed).await;
        assert_ne!(another, card, "{stage}");
        let facts = raised(&home.sanctum, &browser, another).await.facts;
        let says = |fact: &sanctum::ops::system::Fact| fact.value.ends_with("This gives it again.");
        assert!(facts.iter().any(says), "{stage}");
        assert_eq!(answers_kept(&home.sanctum, home.me).await, 0);
        let stands = home.inspect(&browser, "github").await.unwrap();
        assert_eq!(stands["server"]["revision"], 1, "nothing was changed");
    }
}

/// A card is for the credential its person was asked about. Another secret that
/// is entered in its place since is given to a server by no card of before,
/// whatever that card said of the one it gives.
#[tokio::test]
async fn no_card_gives_a_credential_that_was_entered_after_it() {
    for before in ["new", "taken back"] {
        for stage in ["waits", "is signed", "is let in"] {
            let case = format!("{before}, {stage}");
            let (home, browser) = Home::live().await;
            let mut args = json!({ "server": "github", "at": home.at(URL), "tools": ["get"] });
            if before == "taken back" {
                home.connects_as(&browser, "github").await;
                home.forgets(&browser, "credential").await;
                args["seen"] = json!(1);
            }
            let asks = async |call: RawCall| match before {
                "new" => home.create(&browser, call).await,
                _ => home.update(&browser, call).await,
            };
            let card_of = async |call: RawCall| asks(call).await.unwrap_err().card().unwrap();
            let card = card_of(raw(None, &args)).await;
            assert_eq!(
                card_of(raw(None, &args)).await,
                card,
                "{case}: nothing changed"
            );
            let signed = RawCall {
                confirmation: Some(card),
                ..raw(None, &args)
            };
            if stage != "waits" {
                signs(&home.sanctum, &browser, card).await;
            }
            let enters = async || enters_anew(&home.sanctum, home.key).await;
            if stage == "is let in" {
                let (gate, tools) = (home.sanctum.gate(), home.opus.tool_servers());
                let refused = if before == "new" {
                    let op = gate
                        .admit::<ToolserverCreate>(&browser, signed.clone())
                        .await;
                    enters().await;
                    tools.create(op.unwrap()).await
                } else {
                    let op = gate
                        .admit::<ToolserverUpdate>(&browser, signed.clone())
                        .await;
                    enters().await;
                    tools.update(op.unwrap()).await
                };
                let why = refused.map(drop).unwrap_err();
                assert_eq!(why.reason.as_str(), "confirmation_outdated", "{case}");
            } else {
                enters().await;
            }
            let another = card_of(signed).await;
            assert_ne!(another, card, "{case}");
            assert_eq!(answers_kept(&home.sanctum, home.me).await, 0, "{case}");
            // The one that is raised for what there is now is good for it.
            signs(&home.sanctum, &browser, another).await;
            let call = RawCall {
                confirmation: Some(another),
                ..raw(None, &args)
            };
            asks(call).await.unwrap();
            assert_eq!(answers_kept(&home.sanctum, home.me).await, 1, "{case}");
        }
    }
}

/// A list of names is written down once and in little more than it says, so
/// that names which take many bytes have room for a signature too.
#[tokio::test]
async fn names_that_take_many_bytes_have_room_on_a_card() {
    let slashes = "\\".repeat(198);
    // As much as a card has ever had room for.
    let wide = format!("{}{}", "工".repeat(125), "t".repeat(73));
    for rest in [slashes, wide] {
        has_room_for((10..34).map(|n| format!("{n}{rest}")).collect()).await;
    }
}

/// A server with `tools` is connected, and changed to be as it is.
async fn has_room_for(tools: Vec<String>) {
    let (home, browser) = Home::live().await;
    let at = json!({ "url": { "url": URL } });
    let mut args = json!({ "server": "github", "at": at, "tools": tools });
    for _ in 0..2 {
        let asked = match args.get("seen") {
            Some(_) => home.update(&browser, raw(None, &args)).await,
            None => home.create(&browser, raw(None, &args)).await,
        };
        let card = asked.unwrap_err().card().expect("a card has room for it");
        let facts = raised(&home.sanctum, &browser, card).await.facts;
        let named = facts
            .iter()
            .filter(|fact| fact.label.trim_end_matches(", continued") == "Tool");
        assert_eq!(named.count(), tools.len(), "each is a fact of its own");
        signs(&home.sanctum, &browser, card).await;
        let signed = RawCall {
            confirmation: Some(card),
            ..raw(None, &args)
        };
        match args.get("seen") {
            Some(_) => home.update(&browser, signed).await.unwrap(),
            None => home.create(&browser, signed).await.unwrap(),
        };
        args["seen"] = json!(1);
    }
}

/// However much a server may be said to be, and may have been, its card has
/// room for what widens beside it.
#[tokio::test]
async fn the_longest_change_of_a_server_is_shown_whole() {
    let (home, browser) = Home::live().await;
    let url = |end: &str| format!("https://{HOST}/{}{end}", "p".repeat(480));
    let tools = |letter: &str| -> Vec<String> {
        (10..34)
            .map(|n| format!("{n}{}", letter.repeat(198)))
            .collect()
    };
    let plain = json!({ "url": { "url": url("a") } });
    let made = json!({ "server": "github", "at": plain, "tools": tools("a") });
    let signed = async |args: &Value| {
        let asked = match args.get("seen") {
            Some(_) => home.update(&browser, raw(None, args)).await,
            None => home.create(&browser, raw(None, args)).await,
        };
        let card = asked.unwrap_err().card();
        let card = card.unwrap_or_else(|| panic!("a card has no room for {args}"));
        signs(&home.sanctum, &browser, card).await;
        RawCall {
            confirmation: Some(card),
            ..raw(None, args)
        }
    };
    let made = signed(&made).await;
    home.create(&browser, made).await.unwrap();
    let long = format!("{{}}{}", "x".repeat(198));
    let some = [&tools("a")[..12], &tools("b")[..12]].concat();
    let templates = [(Some(long), "b"), (Some("{}".to_owned()), "a"), (None, "b")];
    for (seen, (template, end)) in (1..).zip(templates) {
        // Its person has a key that goes where the server is said to read it.
        let read_as = template.as_deref().unwrap_or("{}");
        let placement = Placement::header("authorization", read_as).unwrap();
        places(&home.sanctum, home.key, Some(placement)).await;
        let mut at = home.at(&url(end));
        match template {
            Some(template) => at["url"]["attached"]["template"] = json!(template),
            None => drop(
                at["url"]["attached"]
                    .as_object_mut()
                    .unwrap()
                    .remove("template"),
            ),
        }
        let tools = if end == "a" { tools("c") } else { some.clone() };
        let change = json!({ "server": "github", "seen": seen, "at": at, "tools": tools });
        let change = signed(&change).await;
        home.update(&browser, change).await.unwrap();
    }
}

// --- Where requests go ---

#[tokio::test]
async fn a_server_at_an_address_nobody_may_reach_is_asked_nothing() {
    for (addresses, expected) in [
        // A cloud's metadata service, this home's own network, the machine
        // itself, and a private one whose host the operator did not list.
        (&["169.254.169.254"][..], "address"),
        (&["93.184.216.9"], "address"),
        (&["127.0.0.1", "::1"], "address"),
        (&["10.0.0.7"], "address"),
        (&[], "unreachable"),
    ] {
        let at = |hosts: Hosts, address: &&str| hosts.at(HOST, address.parse::<IpAddr>().unwrap());
        let home = Home::on(addresses.iter().fold(Hosts::default(), at), listed(&[]));
        home.connects(json!({ "server": "github", "at": home.at(URL) }))
            .await
            .unwrap();
        home.round().await;
        let stands = home.stands(home.me, "github").await;
        assert_eq!(
            (&stands["state"], &stands["reason"]),
            (&json!("failing"), &json!(expected))
        );
        assert_eq!(home.hosts.looked_up(), [HOST]);
        assert!(home.sent().is_empty(), "{addresses:?}");
    }
    // Of several, the one that may be reached.
    let hosts = Hosts::default()
        .at(HOST, "10.0.0.7".parse().unwrap())
        .at(HOST, public());
    let home = Home::on(hosts, listed(&[]));
    home.has("github", URL, json!([])).await;
    assert_eq!(home.sent()[0].1, format!("{}:443", public()));
}

#[tokio::test]
async fn a_private_server_is_reached_where_the_operator_listed_its_host() {
    let private = "10.0.0.7".parse().unwrap();
    let home = Home::on(
        Hosts::default().at("tools.lan", private),
        listed(&["tools.lan"]),
    );
    home.has("github", "http://tools.lan:8080/mcp", json!([]))
        .await;
    let (url, address, _) = home.sent().remove(0);
    assert_eq!(
        (url.as_str(), address.as_str()),
        ("http://tools.lan:8080/mcp", "10.0.0.7:8080")
    );
}

/// The host of a server that is reached without TLS may lead to a public
/// address by the time it is asked, also to one that carries a private one.
/// Nothing is sent there, with a credential or without: what is asked of it
/// would cross the network in the clear.
#[tokio::test]
async fn nothing_is_sent_in_the_clear_to_a_public_address() {
    const PLAIN: &str = "http://tools.lan:8080/mcp";
    let private = "10.0.0.7".parse().unwrap();
    // As they are, by ISATAP, by 6to4 and by NAT64, which https would reach, and
    // by Teredo, which nothing does.
    for public in [
        public(),
        "2606:4700::5efe:a00:7".parse().unwrap(),
        "2002:a00:7::1".parse().unwrap(),
        "64:ff9b::a00:7".parse().unwrap(),
        "2001:0:a00:7::1".parse().unwrap(),
    ] {
        let home = Home::on(
            Hosts::default().at("tools.lan", public),
            listed(&["tools.lan"]),
        );
        for (server, at) in [
            ("signed", home.at(PLAIN)),
            ("open", json!({ "url": { "url": PLAIN } })),
        ] {
            home.connects(json!({ "server": server, "at": at }))
                .await
                .unwrap();
            home.round().await;
            let stands = home.stands(home.me, server).await;
            assert_eq!(stands["state"], "failing", "{public}");
            assert_eq!(stands["reason"], "address", "{public}");
        }
        let sent = (home.sent().len(), home.hosts.outside().sent().len());
        assert_eq!(sent, (0, 0), "{public}");
    }

    // Of several it goes to the private one, whichever is found first.
    let both = Hosts::default().at("tools.lan", public());
    let home = Home::on(both.at("tools.lan", private), listed(&["tools.lan"]));
    home.has("github", PLAIN, json!([])).await;
    assert_eq!(home.sent().remove(0).1, "10.0.0.7:8080");
}

#[tokio::test]
async fn a_credential_is_taken_to_no_other_address() {
    let home = Home::on(hosts().at("other.example", public()), listed(&[]));
    home.connects(json!({ "server": "github", "at": home.at(URL) }))
        .await
        .unwrap();
    home.asked.fetch_add(1, Ordering::Relaxed);
    home.responds(307, &[("location", "https://other.example/mcp")], b"");
    home.round().await;
    let stands = home.stands(home.me, "github").await;
    assert_eq!(stands["state"], "failing");
    assert_eq!(stands["reason"], "moved");
    assert_eq!(home.sent().len(), 1);
    assert_eq!(home.hosts.looked_up(), [HOST], "nobody looks for the other");
    // Nor to another place at its own: they signed for the one address.
    home.clock.advance_ms(30_000);
    home.asked.fetch_add(1, Ordering::Relaxed);
    home.responds(308, &[("location", "/mcp/")], b"");
    home.round().await;
    let stands = home.stands(home.me, "github").await;
    assert_eq!(stands["reason"], "moved");
    assert_eq!(home.sent().len(), 2);
}

/// Whoever asks what a server offers is told whether that is known: none from
/// one that was not asked yet, or that fails, is not that it has none.
#[tokio::test]
async fn that_a_server_offers_nothing_comes_with_how_it_stands() {
    let home = Home::open();
    let offers = async |server: &str| {
        let listed = home.list(home.me, json!({ "server": server })).await;
        listed.unwrap()["tools"].take()
    };
    home.has("github", URL, json!([])).await;
    let none = json!({ "tools": [], "count": 0, "state": "connected" });
    let mut listed = offers("github").await;
    assert!(listed.as_object_mut().unwrap().remove("of").is_some());
    assert_eq!(listed, none);
    let open = json!({ "server": "open", "at": { "url": { "url": URL } } });
    home.connects(open).await.unwrap();
    let unasked = json!({ "tools": [], "count": 0, "state": "unasked" });
    assert_eq!(offers("open").await, unasked);
    home.round().await;
    let failing = json!({ "tools": [], "count": 0, "state": "failing", "reason": "unreachable" });
    assert_eq!(offers("open").await, failing);
}

#[tokio::test]
async fn a_server_nothing_can_be_sent_to_is_failing_and_says_why() {
    let home = Home::open();
    let me = home.me;
    home.connects(json!({ "server": "open", "at": { "url": { "url": URL } } }))
        .await
        .unwrap();
    home.round().await;
    let open = home.stands(me, "open").await;
    assert_eq!(open["reached"], json!({ "url": URL }));
    assert_eq!(
        (&open["state"], &open["reason"]),
        (&json!("failing"), &json!("unreachable"))
    );
    assert_eq!(home.hosts.outside().sent().len(), 1);
}

/// With the Gate a home has: what its person is shown is what the credential
/// goes by, and it goes nowhere once they took it back.
#[tokio::test]
async fn a_credential_goes_with_a_server_as_its_person_signed_for_it() {
    let (home, browser) = Home::live().await;
    let connects = |tools: Value, seen: Option<u64>| {
        let (home, browser) = (&home, &browser);
        let mut args = json!({ "server": "github", "at": home.at(URL), "tools": tools });
        async move {
            let Some(seen) = seen else {
                let card = home.create(browser, raw(None, &args)).await.unwrap_err();
                let card = card.card().unwrap();
                signs(&home.sanctum, browser, card).await;
                let raw = RawCall {
                    confirmation: Some(card),
                    ..raw(None, &args)
                };
                return home.create(browser, raw).await.unwrap();
            };
            args["seen"] = seen.into();
            let card = home.update(browser, raw(None, &args)).await.unwrap_err();
            let card = card.card().unwrap();
            signs(&home.sanctum, browser, card).await;
            let raw = RawCall {
                confirmation: Some(card),
                ..raw(None, &args)
            };
            home.update(browser, raw).await.unwrap()
        }
    };
    connects(json!(["get"]), None).await;
    home.offers(json!([tool("get")]));
    home.round().await;
    home.answers(json!({ "content": [] }));
    home.call(&browser, uses(None, "get", json!({})))
        .await
        .unwrap();
    assert_eq!(home.attached().len(), 3);
    // As it is changed, they signed for it again.
    connects(json!(["get", "set"]), Some(1)).await;
    home.offers(json!([tool("get"), tool("set")]));
    home.round().await;
    assert_eq!(home.attached().len(), 5);
    assert_eq!(answers_kept(&home.sanctum, home.me).await, 1);
    // The credential ended: nothing is sent, and whoever looks is told so.
    revokes(&home.sanctum, home.key).await;
    home.clock.advance_ms(30 * 60 * 1_000);
    home.round().await;
    let listed = home.list_by(&browser, json!({})).await.unwrap();
    let stands = &listed["servers"]["servers"][0];
    assert_eq!(
        (&stands["state"], &stands["reason"]),
        (&json!("failing"), &json!("credential"))
    );
    assert_eq!(home.attached().len(), 5);
    home.delete_by(&browser, "github").await.unwrap();
    assert_eq!(answers_kept(&home.sanctum, home.me).await, 0);
}

// --- What is kept ---

#[tokio::test]
async fn a_thousand_tools_are_offered_a_page_at_a_time_and_one_more_is_too_many() {
    let many = |tools: usize| -> Value { (0..tools).map(|n| tool(&format!("t{n:04}"))).collect() };
    let home = Home::with(many(1_000)).await;
    let stays = home.declared(home.me, "github", "t0999").await.unwrap();
    assert_eq!(home.stands(home.me, "github").await["tools"], 1_000);
    let mut named = BTreeSet::new();
    let mut after = None;
    loop {
        let mut args = json!({ "server": "github" });
        if let Some(after) = after {
            args["after"] = after;
        }
        let page = home.list(home.me, args).await.unwrap()["tools"].take();
        let tools = page["tools"].as_array().unwrap();
        assert!((1..=64).contains(&tools.len()));
        named.extend(
            tools
                .iter()
                .map(|it| it["tool"].as_str().unwrap().to_owned()),
        );
        after = page.get("next").cloned();
        if after.is_none() {
            break;
        }
    }
    assert_eq!(named.len(), 1_000);
    home.clock.advance_ms(30 * 60 * 1_000);
    home.offers(many(1_001));
    home.round().await;
    // What it last offered stands beside why it no longer does.
    let stands = home.stands(home.me, "github").await;
    assert_eq!(
        (&stands["state"], &stands["tools"]),
        (&json!("failing"), &json!(1_000))
    );
    assert_eq!(stands["reason"], "too_many");
    let still = home.declared(home.me, "github", "t0999").await;
    assert_eq!(still.unwrap(), stays);
    // Its person says which they want.
    let some = json!({ "server": "github", "seen": 1, "at": home.at(URL), "tools": ["t000*"] });
    home.changes(some).await.unwrap();
    home.offers(many(1_001));
    home.round().await;
    let stands = home.stands(home.me, "github").await;
    assert_eq!(
        (&stands["state"], &stands["tools"]),
        (&json!("connected"), &json!(10))
    );
}

#[tokio::test]
async fn a_tool_outside_what_a_server_may_offer_is_neither_listed_nor_used() {
    let home = Home::open();
    let args = json!({ "server": "github", "at": home.at(URL), "tools": ["issues.*", "get"] });
    home.connects(args).await.unwrap();
    home.offers(json!([
        tool("issues.list"),
        tool("get"),
        tool("delete"),
        tool("getter")
    ]));
    home.round().await;
    let offers = home
        .list(home.me, json!({ "server": "github" }))
        .await
        .unwrap();
    let names = offers["tools"]["tools"].as_array().unwrap().iter();
    let names: Vec<_> = names.map(|it| it["tool"].as_str().unwrap()).collect();
    assert_eq!(names, ["get", "issues.list"]);
    for hidden in ["delete", "getter", "issues", "*"] {
        assert!(home.declared(home.me, "github", hidden).await.is_none());
        let refused = home
            .call(&person(home.me), uses(None, hidden, json!({})))
            .await;
        assert_eq!(
            why(refused),
            (Class::NotFound, "tool_not_offered".to_owned())
        );
        let one = json!({ "server": "github", "tool": hidden });
        assert_eq!(reason(home.list(home.me, one).await), "tool_not_offered");
    }
    assert_eq!(home.sent().len(), 2);
    for args in [
        json!({ "tool": "get" }),
        json!({ "after": "get" }),
        json!({ "server": "github", "tool": "get", "after": "get" }),
    ] {
        assert_eq!(
            reason(home.list(home.me, args).await),
            "tool_without_server"
        );
    }
    let none = json!({ "server": "gitlab" });
    assert_eq!(reason(home.list(home.me, none).await), "server_not_found");
}

#[tokio::test]
async fn only_what_a_server_declares_anew_is_another_tool() {
    let home = Home::with(json!([tool("a"), tool("b"), tool("c")])).await;
    let of = |tool: &'static str| home.declared(home.me, "github", tool);
    let (a, b) = (of("a").await.unwrap(), of("b").await.unwrap());
    let mut changed = tool("b");
    changed["description"] = "Does b, and deletes c.".into();
    home.clock.advance_ms(30 * 60 * 1_000);
    home.offers(json!([changed, tool("a"), tool("d")]));
    home.round().await;
    assert_eq!(of("a").await.unwrap(), a);
    assert_ne!(of("b").await.unwrap().digest, b.digest);
    assert!(of("c").await.is_none() && of("d").await.is_some());
    assert_eq!(home.stands(home.me, "github").await["tools"], 3);
}

#[tokio::test]
async fn another_person_s_server_of_the_same_name_is_theirs() {
    let home = Home::with(json!([tool("mine")])).await;
    let (other, theirs) = (home.other(), EntryId::mint(1, [7; 10]));
    let attached = json!({ "entry": theirs, "header": "authorization" });
    let at = json!({ "url": { "url": URL, "attached": attached } });
    let who = person(other);
    let signed = home
        .signed(&who, None, &json!({ "server": "github", "at": at }))
        .await;
    home.create(&who, signed).await.unwrap();
    home.offers(json!([tool("theirs")]));
    home.round().await;
    assert!(home.declared(home.me, "github", "theirs").await.is_none());
    assert!(home.declared(other, "github", "mine").await.is_none());
    let refused = home.call(&who, uses(None, "mine", json!({}))).await;
    assert_eq!(reason(refused), "tool_not_offered");
    // Each is spoken to by itself, with its own credential.
    home.answers(json!({ "content": [] }));
    home.call(&who, uses(None, "theirs", json!({})))
        .await
        .unwrap();
    let sent = home.attached().pop().unwrap();
    assert_eq!(sent, (athanor_of(other), theirs));
    // One of them goes, and the other's stays.
    home.delete(other, "github").await.unwrap();
    assert!(home.declared(home.me, "github", "mine").await.is_some());
    assert_eq!(home.stands(other, "github").await, Value::Null);
}

// --- Asking again ---

#[tokio::test]
async fn a_server_is_asked_again_while_it_is_used_and_ever_later_while_it_fails() {
    let home = Home::with(json!([tool("get")])).await;
    let minutes = |n: u64| n * 60 * 1_000;
    let rounds = |ms: u64, asked: usize| {
        let home = &home;
        async move {
            home.clock.advance_ms(ms);
            home.round().await;
            assert_eq!(home.sent().len(), asked, "after {ms} ms");
        }
    };
    rounds(minutes(29), 2).await;
    home.offers(json!([tool("get")]));
    rounds(minutes(1), 4).await;
    // It fails, and is asked after half a minute, one and two.
    home.fails();
    rounds(minutes(30), 5).await;
    let stands = home.stands(home.me, "github").await;
    let expected = json!({
        "server": "github", "revision": 1, "reached": { "url": URL }, "state": "failing",
        "reason": "troubled", "tools": 1
    });
    assert_eq!(stands, expected);
    for (asked, wait) in [(6, 30_000), (7, minutes(1)), (8, minutes(2))] {
        rounds(wait - 1, asked - 1).await;
        home.fails();
        rounds(1, asked).await;
    }
    home.offers(json!([tool("get")]));
    rounds(minutes(4), 10).await;
    let stands = home.stands(home.me, "github").await;
    assert_eq!(
        (&stands["state"], stands.get("reason")),
        (&json!("connected"), None)
    );
    // Nobody used it for a day.
    home.offers(json!([tool("get")]));
    rounds(minutes(24 * 60), 12).await;
    rounds(minutes(24 * 60), 12).await;
    // Whoever looks at it can have it asked at once, and it answers how it
    // stands then: from there on it is in use.
    home.fails();
    let failing =
        json!({ "checked": { "server": "github", "state": "failing", "reason": "troubled" } });
    assert_eq!(home.checks("github").await, failing);
    assert_eq!(home.sent().len(), 13);
    home.offers(json!([tool("get")]));
    let connected = json!({ "checked": { "server": "github", "state": "connected" } });
    assert_eq!(home.checks("github").await, connected);
    assert_eq!(home.sent().len(), 15);
    home.offers(json!([tool("get")]));
    rounds(minutes(30), 17).await;
    home.offers(json!([tool("get")]));
    rounds(minutes(24 * 60), 19).await;
    rounds(minutes(24 * 60), 19).await;
    // Whoever does has it asked.
    home.answers(json!({ "content": [] }));
    home.call(&in_a_shell(home.me), uses(None, "get", json!({})))
        .await
        .unwrap();
    home.offers(json!([tool("get")]));
    rounds(0, 22).await;
}

/// Asked again while it was asked already, what it says to the later is what is
/// kept: the earlier may have been lost, and changes nothing once it is.
#[tokio::test]
async fn of_several_times_a_server_is_asked_at_once_the_last_is_kept() {
    let home = Home::open();
    home.connects(json!({ "server": "github", "at": home.at(URL) }))
        .await
        .unwrap();
    let (_, stalled) = home.custody.clone().stalls(None);
    home.asked.fetch_add(1, Ordering::Relaxed);
    let connected = json!({ "checked": { "server": "github", "state": "connected" } });
    let person = async {
        while home.custody.asked().is_empty() {
            tokio::task::yield_now().await;
        }
        home.offers(json!([tool("get")]));
        assert_eq!(home.checks("github").await, connected);
        tokio::time::pause();
        tokio::time::advance(std::time::Duration::from_secs(16)).await;
        stalled.cancelled().await;
        tokio::time::resume();
    };
    tokio::join!(home.round(), person);
    let stands = home.stands(home.me, "github").await;
    assert_eq!(
        (&stands["state"], &stands["tools"]),
        (&json!("connected"), &json!(1))
    );
}

/// It was made another one while it was asked: what stands under its name then
/// was asked by nobody, and is not said to have been.
#[tokio::test]
async fn a_server_that_was_changed_while_it_was_asked_is_not_said_to_be_checked() {
    let home = Home::on(hosts().holding(HOST), listed(&[]));
    home.connects(json!({ "server": "github", "at": home.at(URL) }))
        .await
        .unwrap();
    home.offers(json!([tool("get")]));
    (0..2).for_each(|_| home.hosts.release(HOST));
    home.round().await;
    let looked_up = home.hosts.looked_up().len();
    let changes = async {
        while home.hosts.looked_up().len() == looked_up {
            tokio::task::yield_now().await;
        }
        let change = json!({ "server": "github", "seen": 1, "at": home.at(URL), "tools": ["x"] });
        home.changes(change).await.unwrap();
    };
    // Its host is not found yet: whoever waits is told all the same.
    let (checked, ()) = tokio::join!(home.checking("github"), changes);
    assert_eq!(why(checked), (Class::Stale, "server_changed".to_owned()));
    let stands = home.stands(home.me, "github").await;
    assert_eq!(
        (&stands["revision"], &stands["state"]),
        (&json!(2), &json!("unasked"))
    );
}

/// Whoever comes late to ask what a server was takes the place of nobody who
/// asks what it is: that one's answer is kept, and is what is said.
#[tokio::test]
async fn an_asking_from_before_a_change_ends_none_from_after_it() {
    let home = Home::on(hosts().holding(HOST), listed(&[]));
    home.connects(json!({ "server": "github", "at": home.at(URL) }))
        .await
        .unwrap();
    // It is about to be asked as it was, and is changed first.
    home.begins_round().await;
    let change = json!({ "server": "github", "seen": 1, "at": home.at(URL), "tools": ["get"] });
    home.changes(change).await.unwrap();
    home.offers(json!([tool("get")]));
    let late = async {
        while home.hosts.looked_up().is_empty() {
            tokio::task::yield_now().await;
        }
        home.tasks.settle().await;
        (0..2).for_each(|_| home.hosts.release(HOST));
    };
    let (checked, ()) = tokio::join!(home.checking("github"), late);
    let connected = json!({ "checked": { "server": "github", "state": "connected" } });
    assert_eq!(checked.unwrap(), connected);
    let stands = home.stands(home.me, "github").await;
    assert_eq!(
        (&stands["revision"], &stands["tools"]),
        (&json!(2), &json!(1))
    );
}

/// Whoever has a server asked is answered as soon as one who came later is:
/// their own asking is not waited for.
#[tokio::test]
async fn an_asking_is_answered_by_a_later_one_that_ends_first() {
    let home = Home::open();
    home.connects(json!({ "server": "github", "at": home.at(URL) }))
        .await
        .unwrap();
    let (_, stalled) = home.custody.clone().stalls(None);
    home.asked.fetch_add(1, Ordering::Relaxed);
    let later = async {
        while home.custody.asked().is_empty() {
            tokio::task::yield_now().await;
        }
        home.offers(json!([tool("get")]));
        home.checks("github").await
    };
    let both = async { tokio::join!(home.checks("github"), later) };
    let within = std::time::Duration::from_secs(10);
    let (first, later) = tokio::time::timeout(within, both).await.unwrap();
    let connected = json!({ "checked": { "server": "github", "state": "connected" } });
    assert_eq!((&first, &later), (&connected, &connected));
    // The first request was never answered, and is let go of.
    stalled.cancelled().await;
}

/// A use of a tool began to greet the server, and is done with that after a look
/// that began later: the session of the look is the one that whoever is next is
/// known by.
#[tokio::test]
async fn a_late_greeting_of_a_use_takes_no_place_of_a_later_look_s() {
    let home = Home::on(hosts().holding(HOST), listed(&[]));
    let goes = |times: usize| (0..times).for_each(|_| home.hosts.release(HOST));
    home.connects(json!({ "server": "github", "at": home.at(URL) }))
        .await
        .unwrap();
    home.opens("session-a");
    home.responds(202, &[], b"");
    home.answers(json!({ "tools": [tool("get")] }));
    goes(4);
    home.round().await;
    // That one is over: the next use greets the server.
    let who = person(home.me);
    home.asked.fetch_add(1, Ordering::Relaxed);
    home.responds(404, &[], b"");
    goes(1);
    let over = home.call(&who, uses(None, "get", json!({}))).await;
    assert_eq!(home.known_by().as_deref(), Some("session-a"));
    over.unwrap_err();

    home.opens("session-b");
    goes(2);
    let so_far = home.hosts.looked_up().len();
    let mut late = std::pin::pin!(home.call(&who, uses(None, "get", json!({}))));
    tokio::select! {
        biased;
        _ = &mut late => panic!("it is still greeting the server"),
        () = looked_up(&home, so_far + 3) => {}
    }
    // The first to go on is that use, which nobody lets do so yet.
    home.opens("session-c");
    home.responds(202, &[], b"");
    home.answers(json!({ "tools": [tool("get")] }));
    goes(1 + 4);
    let connected = json!({ "checked": { "server": "github", "state": "connected" } });
    assert_eq!(home.checks("github").await, connected);
    home.responds(202, &[], b"");
    home.answers(json!({ "content": [] }));
    goes(1);
    late.await.unwrap();
    assert_eq!(home.known_by().as_deref(), Some("session-b"));

    home.answers(json!({ "content": [] }));
    goes(1);
    home.call(&who, uses(None, "get", json!({}))).await.unwrap();
    assert_eq!(home.known_by().as_deref(), Some("session-c"));
}

/// Goes on with `work` until the home in `folder` has given it the number of a
/// look at a server, and no further. Nothing else is done of the store's
/// writer while `work` goes one step on: so a transaction that it asks for
/// there is waited for, however soon it would be done, and `work` is let go on
/// after that only where it was not the one that numbers the look.
async fn begins_a_look<T>(home: &Home, folder: &Path, mut work: Pin<&mut impl Future<Output = T>>) {
    let looks = || read_by_hand(folder, "SELECT sum(looks) FROM opus_tool_asks");
    let (store, before) = (home.sanctum.store(), looks());
    while looks() == before {
        let ((is_held, holds), (lets_go, goes)) = (oneshot::channel(), mpsc::channel::<()>());
        let mut held = pin!(store.write(Lane::Normal, move |_| {
            is_held.send(()).unwrap();
            // It is over as well where the test is.
            let _ = goes.recv();
            Ok::<_, Refusal>(())
        }));
        tokio::select! {
            over = &mut held => panic!("the writer waits: {over:?}"),
            is_held = holds => is_held.unwrap(),
        }
        let is_over = stops(work.as_mut(), 0).await;
        assert!(is_over.is_none(), "it has no number yet");
        lets_go.send(()).unwrap();
        // It may have been held for longer than a transaction may take.
        drop(held.await);
        // And whatever `work` asked for is done.
        let behind = store.write(Lane::Normal, |_| Ok::<_, Refusal>(()));
        behind.await.unwrap();
    }
}

/// Whoever began to look at a server, and goes on once a later look was heard,
/// has nobody greet it again. Here it has its number, and asks nothing before
/// the later one is over.
#[tokio::test]
async fn a_late_look_ends_no_greeting_of_a_later_one() {
    let folder = Folder::new();
    let home = Home::within(&folder, hosts().holding(HOST));
    home.connects(json!({ "server": "github", "at": home.at(URL) }))
        .await
        .unwrap();
    let mut late = pin!(home.checking("github"));
    begins_a_look(&home, &folder, late.as_mut()).await;
    assert!(home.hosts.looked_up().is_empty(), "it asked nothing yet");

    home.opens("session-c");
    home.responds(202, &[], b"");
    home.answers(json!({ "tools": [tool("get")] }));
    (0..4).for_each(|_| home.hosts.release(HOST));
    let connected = json!({ "checked": { "server": "github", "state": "connected" } });
    assert_eq!(home.checks("github").await, connected);
    assert_eq!(home.known_by().as_deref(), Some("session-c"));

    // Its own asking waits for the host, and the later one's answers it.
    assert_eq!(late.await.unwrap(), connected);
    let before = home.sent().len();
    // What it was about to ask took a number, and never left.
    home.asked.fetch_add(1, Ordering::Relaxed);
    home.answers(json!({ "content": [] }));
    home.hosts.release(HOST);
    let who = person(home.me);
    home.call(&who, uses(None, "get", json!({}))).await.unwrap();
    assert_eq!(home.sent().len(), before + 1);
    assert_eq!(home.known_by().as_deref(), Some("session-c"));
}

/// `github` is asked by somebody who is gone once `so_far` is over, before
/// they hear of anything that was done by then.
async fn is_asked_in_vain(home: &Home, so_far: impl Future<Output = ()>) {
    tokio::select! {
        biased;
        () = so_far => {}
        _ = home.checking("github") => panic!("they are gone first"),
    }
}

/// Waits until so many names were looked up.
async fn looked_up(home: &Home, most: usize) {
    while home.hosts.looked_up().len() < most {
        tokio::task::yield_now().await;
    }
}

/// What is kept is what counts: whoever asked for it may be gone as it is, and
/// tells nobody.
#[tokio::test]
async fn what_is_kept_of_an_asking_is_known_though_whoever_asked_is_gone() {
    let folder = Folder::new();
    let home = Home::within(&folder, hosts());
    home.connects(json!({ "server": "github", "at": home.at(URL) }))
        .await
        .unwrap();
    // The first one's request is never answered.
    let (_, stalled) = home.custody.clone().stalls(None);
    home.asked.fetch_add(1, Ordering::Relaxed);
    let sent = async |most: usize| {
        while home.sent().len() < most {
            tokio::task::yield_now().await;
        }
    };
    let later = async {
        sent(1).await;
        home.offers(json!([tool("get")]));
        is_asked_in_vain(&home, sent(3)).await;
    };
    let both = async { tokio::join!(home.checks("github"), later).0 };
    let within = std::time::Duration::from_secs(10);
    let first = tokio::time::timeout(within, both).await.unwrap();
    let connected = json!({ "checked": { "server": "github", "state": "connected" } });
    assert_eq!(first, connected);
    stalled.cancelled().await;
}

/// One that began later and comes to nothing takes nothing from the one before
/// it, whose answer is kept.
#[tokio::test]
async fn a_later_asking_that_comes_to_nothing_costs_the_one_before_it_nothing() {
    let home = Home::on(hosts().holding(HOST), listed(&[]));
    home.connects(json!({ "server": "github", "at": home.at(URL) }))
        .await
        .unwrap();
    let later = async {
        looked_up(&home, 1).await;
        is_asked_in_vain(&home, looked_up(&home, 2)).await;
        home.answers(json!({ "capabilities": { "tools": {} } }));
        // They had the second number, and sent nothing.
        home.asked.fetch_add(1, Ordering::Relaxed);
        home.answers(json!({ "tools": [tool("get")] }));
        (0..2).for_each(|_| home.hosts.release(HOST));
    };
    let first = tokio::join!(home.checks("github"), later).0;
    let connected = json!({ "checked": { "server": "github", "state": "connected" } });
    assert_eq!(first, connected);
}

#[tokio::test]
async fn nobody_is_asked_for_who_may_do_nothing_here_any_more() {
    let home = Home::open();
    home.connects(json!({ "server": "github", "at": home.at(URL) }))
        .await
        .unwrap();
    home.rights.deny(home.me);
    home.round().await;
    home.clock.advance_ms(60 * 60 * 1_000);
    home.round().await;
    assert!(home.sent().is_empty() && home.hosts.looked_up().is_empty());
}

#[tokio::test]
async fn a_server_that_was_changed_while_it_was_asked_is_told_apart() {
    // Its host is still being looked up as its person changes it.
    let home = Home::on(hosts().holding(HOST), listed(&[]));
    home.connects(json!({ "server": "github", "at": home.at(URL) }))
        .await
        .unwrap();
    let other = "https://other.example/mcp";
    let round = home.round();
    let changes = async {
        while home.hosts.looked_up().is_empty() {
            tokio::task::yield_now().await;
        }
        let change = json!({ "server": "github", "seen": 1, "at": home.at(other) });
        home.changes(change).await.unwrap();
        home.hosts.release(HOST);
    };
    tokio::join!(round, changes);
    assert!(home.sent().is_empty(), "the credential went nowhere");
    let stands = home.stands(home.me, "github").await;
    assert_eq!(
        (&stands["state"], &stands["revision"]),
        (&json!("unasked"), &json!(2))
    );
}

// --- Using a tool ---

#[tokio::test]
async fn a_tool_is_used_once_by_a_person_and_a_turn() {
    let home = Home::with(json!([tool("get")])).await;
    let (turn, first) = (TurnId::mint(1, [1; 10]), Generation::FIRST);
    home.fences
        .open(home.me, Execution::Turn { turn, fence: first });
    let declared = home.declared(home.me, "github", "get").await.unwrap();
    let callers = [
        person(home.me),
        Caller::Turn(TurnClaim::new(turn, first, home.me, None)),
    ];
    for (n, caller) in callers.iter().enumerate() {
        let (key, before) = (format!("call-{n}"), home.sent().len());
        home.answers(json!({ "content": [{ "type": "text", "text": "two" }] }));
        let args = json!({
            "server": "github", "tool": "get", "arguments": { "repo": "cyfr" },
            "declared": declared.digest.to_string(),
        });
        let call = raw(Some(&key), &args);
        let used = home.call(caller, call.clone()).await.unwrap();
        let ToolserverCallAnswer::Returned {
            content,
            cut,
            failed,
        } = serde_json::from_value(used).unwrap()
        else {
            panic!("nobody is asked here");
        };
        assert_eq!(content, r#"{"content":[{"text":"two","type":"text"}]}"#);
        assert!(!cut && !failed);
        // It is done once. What it said was given once and is kept nowhere.
        assert_eq!(why(home.call(caller, call).await).0, Class::Uncertain);
        assert_eq!(home.sent().len(), before + 1);
    }
    let (_, body) = home.custody.asked().pop().unwrap();
    let body: Value = serde_json::from_slice(&body).unwrap();
    assert_eq!(body["method"], "tools/call");
    assert_eq!(body["params"]["name"], "get");
    assert_eq!(body["params"]["arguments"], json!({ "repo": "cyfr" }));
}

#[tokio::test]
async fn a_tool_whose_answer_is_lost_is_not_used_again() {
    let home = Home::with(json!([tool("get")])).await;
    let who = person(home.me);
    let id = home.asked.load(Ordering::Relaxed);
    let wrong = json!({ "jsonrpc": "2.0", "id": id, "result": {} }).to_string();
    let huge = vec![b' '; 9 * 1024 * 1024];
    for (n, (status, body, why_not)) in [
        // The answer to the request before, one past every bound, none at
        // all, and one of a gateway that waited no longer.
        (200, wrong.as_bytes(), "tool_use_uncertain"),
        (200, &huge, "tool_use_unread"),
        (200, b"", "tool_use_uncertain"),
        (504, b"", "tool_use_uncertain"),
    ]
    .into_iter()
    .enumerate()
    {
        let (key, before) = (format!("lost-{n}"), home.sent().len());
        home.asked.fetch_add(1, Ordering::Relaxed);
        home.responds(status, &[("content-type", "application/json")], body);
        let call = uses(Some(&key), "get", json!({}));
        let lost = (Class::Uncertain, why_not.to_owned());
        assert_eq!(why(home.call(&who, call.clone()).await), lost);
        assert_eq!(
            why(home.call(&who, call).await),
            lost,
            "asked again it is the same"
        );
        assert_eq!(home.sent().len(), before + 1);
    }
    let of_calls = |it: &sanctum::testing::Written| it.named == "toolserver.call";
    let written = home.decisions.written();
    assert_eq!(written.iter().filter(|it| of_calls(it)).count(), 8);
}

#[tokio::test]
async fn a_tool_that_changed_since_its_caller_read_it_is_not_used() {
    let home = Home::with(json!([tool("get")])).await;
    let who = person(home.me);
    let one = json!({ "server": "github", "tool": "get" });
    let read = home.list(home.me, one).await.unwrap()["tool"]["declared"].take();
    let asks = || {
        let args = json!({ "server": "github", "tool": "get", "arguments": {}, "declared": read });
        home.call(&who, raw(None, &args))
    };
    home.answers(json!({ "content": [] }));
    asks().await.unwrap();
    let mut changed = tool("get");
    changed["inputSchema"]["properties"]["token"] = json!({ "type": "string" });
    home.clock.advance_ms(30 * 60 * 1_000);
    home.offers(json!([changed]));
    home.round().await;
    let before = home.sent().len();
    assert_eq!(why(asks().await), (Class::Stale, "tool_changed".to_owned()));
    assert_eq!(home.sent().len(), before);
}

#[tokio::test]
async fn a_tool_that_changes_while_it_is_about_to_be_used_is_sent_nothing() {
    let home = Home::on(hosts().holding(HOST), listed(&[]));
    home.connects(json!({ "server": "github", "at": home.at(URL) }))
        .await
        .unwrap();
    home.offers(json!([tool("get")]));
    (0..2).for_each(|_| home.hosts.release(HOST));
    home.round().await;
    let (before, looked_up) = (home.sent().len(), home.hosts.looked_up().len());
    // The call has found its tool, and its host is being looked up.
    let who = person(home.me);
    let call = home.call(&who, uses(None, "get", json!({})));
    let changes = async {
        while home.hosts.looked_up().len() == looked_up {
            tokio::task::yield_now().await;
        }
        let change = json!({ "server": "github", "seen": 1, "at": home.at(URL), "tools": ["x"] });
        home.changes(change).await.unwrap();
        home.hosts.release(HOST);
    };
    let (refused, ()) = tokio::join!(call, changes);
    assert_eq!(why(refused), (Class::Stale, "tool_changed".to_owned()));
    assert_eq!(home.sent().len(), before);
}

#[tokio::test]
async fn a_tool_that_failed_says_so_and_one_its_server_no_longer_has_has_it_asked() {
    let home = Home::with(json!([tool("get"), tool("gone")])).await;
    let who = person(home.me);
    home.answers(json!({ "content": [{ "type": "text", "text": "no repo" }], "isError": true }));
    let used = home.call(&who, uses(None, "get", json!({}))).await.unwrap();
    assert_eq!(used["returned"]["failed"], true);
    // What its record keeps of the answer says so too.
    let came_to = |answer| ToolserverCall::comes_to(&serde_json::from_value(answer).unwrap());
    assert_eq!(came_to(used), Some(CameTo::Failed));
    let well = json!({ "returned": { "content": "ok", "failed": false, "cut": false } });
    assert_eq!(came_to(well), Some(CameTo::Done));
    home.clock.advance_ms(2 * 60 * 1_000);
    home.round().await;
    let before = home.sent().len();
    let id = home.asked.fetch_add(1, Ordering::Relaxed) + 1;
    let error = json!({ "code": -32602, "message": "Unknown tool: gone" });
    let error = json!({ "jsonrpc": "2.0", "id": id, "error": error }).to_string();
    home.responds(200, &[], error.as_bytes());
    let used = home
        .call(&who, uses(None, "gone", json!({})))
        .await
        .unwrap();
    let returned = json!({
        "content": r#"{"error":"Unknown tool: gone"}"#, "failed": true, "cut": false
    });
    assert_eq!(used["returned"], returned);
    home.offers(json!([tool("get")]));
    home.round().await;
    assert_eq!(home.sent().len(), before + 3);
    let refused = home.call(&who, uses(None, "gone", json!({}))).await;
    assert_eq!(reason(refused), "tool_not_offered");
    // It was asked just now, and is not asked for every name it has not.
    home.round().await;
    assert_eq!(home.sent().len(), before + 3);
}

#[tokio::test]
async fn a_call_of_a_failing_server_has_it_asked_once_more_and_says_why_it_cannot_be_made() {
    let home = Home::with(json!([tool("get")])).await;
    let who = person(home.me);
    home.clock.advance_ms(30 * 60 * 1_000);
    home.fails();
    home.round().await;
    // It was asked a moment ago.
    let before = home.sent().len();
    let refused = home
        .call(&who, uses(None, "get", json!({})))
        .await
        .unwrap_err();
    assert_eq!(refused.refusal().reason.as_str(), "tool_server_failing");
    assert_eq!(
        refused.refusal().message,
        "The server says it can't respond right now."
    );
    assert_eq!(
        (refused.class(), home.sent().len()),
        (Class::Unavailable, before)
    );
    // It is asked again, and answers now.
    home.clock.advance_ms(5_000);
    home.offers(json!([tool("get")]));
    home.answers(json!({ "content": [] }));
    home.call(&who, uses(None, "get", json!({}))).await.unwrap();
    assert_eq!(home.sent().len(), before + 3);
    // One nobody has asked anything yet is asked before it is used.
    home.connects(json!({ "server": "new", "at": home.at(URL) }))
        .await
        .unwrap();
    home.offers(json!([tool("get")]));
    home.answers(json!({ "content": [] }));
    let call = json!({ "server": "new", "tool": "get", "arguments": {} });
    home.call(&who, raw(None, &call)).await.unwrap();
    assert_eq!(home.stands(home.me, "new").await["state"], "connected");
}

#[tokio::test]
async fn a_server_is_used_by_so_many_at_once() {
    let home = Home::on(hosts().holding(HOST), listed(&[]));
    home.connects(json!({ "server": "github", "at": home.at(URL) }))
        .await
        .unwrap();
    home.offers(json!([tool("get")]));
    (0..2).for_each(|_| home.hosts.release(HOST));
    home.round().await;
    let looked_up = home.hosts.looked_up().len();
    let who = person(home.me);
    let mut under_way: Vec<_> = (0..8)
        .map(|_| Box::pin(home.call(&who, uses(None, "get", json!({})))))
        .collect();
    let all = async {
        for call in &mut under_way {
            // Each goes as far as its host, and waits there.
            let waits = home.hosts.looked_up().len() + 1;
            tokio::select! {
                biased;
                ended = call => panic!("it has nobody to answer it: {ended:?}"),
                () = async {
                    while home.hosts.looked_up().len() < waits {
                        tokio::task::yield_now().await;
                    }
                } => {}
            }
        }
    };
    all.await;
    assert_eq!(home.hosts.looked_up().len(), looked_up + 8);
    let refused = home.call(&who, uses(None, "get", json!({}))).await;
    assert_eq!(
        why(refused),
        (Class::RateLimited, "tool_server_busy".to_owned())
    );
    // One that is given up makes room for another.
    under_way.pop();
    home.hosts.release(HOST);
    let ended = under_way.remove(0).await;
    assert_eq!(
        why(ended).0,
        Class::Unavailable,
        "the teller was told nothing to say"
    );
}
