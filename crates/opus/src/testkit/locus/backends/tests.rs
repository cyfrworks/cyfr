// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The stand-in held to what the service it stands in for is held to: the
//! same requests at the same instants, and the same answers to them.

#![expect(
    clippy::disallowed_methods,
    reason = "a test has requests under way beside each other, under no home's scope"
)]

use std::collections::{BTreeMap, VecDeque};

use prima::Secret;
use prima::locus::attested::{DrawnId, Vm};
use prima::locus::pool::Held;
use prima::locus::recipient::Vouched;
use prima::mac::{WINDOW_MS, key_from_hex};
use prima::testkit::{cases, integer, text, unhex, vectors};
use serde_json::Value as Json;
use tokio::task::JoinHandle;

use super::buffer::{MAX_BUFFER_BYTES, Output, TooLong};
use super::service::{Admitted, Exit, control_header, environment, invoke_header, secrets};
use super::*;
use crate::locus::backends::Route;
use crate::locus::backends::message::{Control, Mode, Owner, Session};

fn section(name: &str) -> &'static Json {
    vectors("locus_backends").section(name)
}

fn key_of(name: &str) -> BackendsKey {
    let hex = text(section(name)).to_owned();
    BackendsKey::new(key_from_hex(&Secret::new(hex)).unwrap())
}

/// The start of the service the cases are for.
fn boot_of_all() -> String {
    text(&section("sync")["fields"]["boot"]).to_owned()
}

fn owner_of_all() -> OwnerVersion {
    let of = section("owner");
    OwnerVersion {
        owner: Owner {
            athanor: text(&of["athanor"]).to_owned(),
            server: text(&of["server"]).to_owned(),
        },
        generation: integer(&of["generation"]),
        epoch: integer(&of["epoch"]),
    }
}

/// Why the header of a request of `kind` is not heard at `now`, or the hash
/// of the body it is for.
fn heard(key: &BackendsKey, kind: &str, header: &str, now: u64) -> Result<Digest, &'static str> {
    let read = match kind {
        "control" => control_header(key, header, now).map(|(_, hash)| hash),
        "invoke" => invoke_header(key, header, now).map(|(_, hash)| hash),
        other => panic!("{other}"),
    };
    read.map_err(prima::mac::Unverified::name)
}

#[test]
fn a_header_is_heard_as_the_service_hears_it() {
    let key = key_of("key_hex");
    let headers = section("header_parse");
    for case in cases(&headers["accepted"]) {
        let (fields, header) = (&case["fields"], text(&case["header"]));
        let now = integer(&fields["ts"]);
        let hash = if text(&case["kind"]) == "control" {
            let (read, hash) = control_header(&key, header, now).unwrap();
            assert_eq!(read.home.as_str(), text(&fields["home"]));
            let said = (read.generation, read.seq, read.ts);
            let named = ["generation", "seq", "ts"].map(|it| integer(&fields[it]));
            assert_eq!([said.0, said.1, said.2], named);
            let named = ["cyfr_boot", "boot"].map(|it| text(&fields[it]));
            assert_eq!([read.opening.as_str(), read.boot.as_str()], named);
            hash
        } else {
            let (read, hash) = invoke_header(&key, header, now).unwrap();
            assert_eq!(read.home.as_str(), text(&fields["home"]));
            assert_eq!(read.of, owner_of_all());
            let named = ["boot", "nonce"].map(|it| text(&fields[it]));
            assert_eq!([read.boot.as_str(), read.nonce.as_str()], named);
            hash
        };
        assert_eq!(hash.hex(), text(&case["body_hash"]));
        // The builds service's key signs nothing of this one's.
        let builds = key_of("builds_key_hex");
        let kind = text(&case["kind"]);
        assert_eq!(heard(&builds, kind, header, now), Err("bad_mac"));
    }
    for why in ["malformed", "unknown_version"] {
        for case in cases(&headers[why]) {
            // A request without one has none to read.
            let header = case["header"].as_str().unwrap_or_default();
            let said = heard(&key, text(&case["kind"]), header, 0);
            assert_eq!(said, Err(why), "{case}");
        }
    }
    for case in vectors("locus_backends").cases("auth_rejected") {
        let (kind, header) = (text(&case["kind"]), text(&case["header"]));
        let said = heard(&key, kind, header, integer(&case["now"]));
        // A body that is not the one signed for is as badly signed.
        let body = Digest::of(text(&case["body"]).as_bytes());
        let said = said.and_then(|hash| (hash == body).then_some(()).ok_or("bad_mac"));
        assert_eq!(said, Err(text(&case["refusal"])), "{}", case["name"]);
    }
}

#[test]
fn an_environment_is_exactly_the_programs_and_their_variables() {
    for case in vectors("locus_backends").cases("environments") {
        let sync = section("sync");
        let mut body: Json = serde_json::from_str(text(&sync["body"])).unwrap();
        body["programs"] = case["programs"].clone();
        let Control::Sync(sync) = Control::read(body.to_string().as_bytes()).unwrap() else {
            panic!("a sync")
        };
        let opened = environment(text(&case["plaintext"]).as_bytes(), &sync.programs);
        assert_eq!(Json::Bool(opened.is_some()), case["ok"], "{}", case["name"]);
        if let Some(opened) = opened {
            let expected: Vec<&str> = cases(&case["secrets"]).iter().map(text).collect();
            assert_eq!(secrets(&opened), expected, "{}", case["name"]);
        }
    }
}

/// Bytes a case writes out, or says how to make.
fn bytes(written: &Json) -> Vec<u8> {
    if let Some(text) = written.as_str() {
        return text.as_bytes().to_vec();
    }
    if let Some(text) = written.get("base64") {
        return prima::b64::decode(text.as_str().unwrap()).unwrap();
    }
    let mut bytes = written["text"]
        .as_str()
        .unwrap_or_default()
        .as_bytes()
        .to_vec();
    let more = written.get("then").unwrap_or(written);
    if let Some(count) = more.get("bytes") {
        let one = match more.get("repeat_byte") {
            Some(byte) => vec![u8::try_from(integer(byte)).unwrap()],
            None => text(&more["repeat"]).as_bytes().to_vec(),
        };
        bytes.extend(one.repeat(usize::try_from(integer(count)).unwrap()));
    }
    bytes.extend(written["last"].as_str().unwrap_or_default().as_bytes());
    bytes
}

fn output(case: &Json, mode: Mode) -> Output {
    let secrets = case["secrets"].as_array().unwrap().iter();
    Output::new(
        mode,
        secrets.map(|it| text(it).to_owned()).collect(),
        MAX_BUFFER_BYTES,
    )
}

fn entries(taken: &[answer::Entry<Vec<u8>>], said: &Json, of: &str) {
    let said = said.as_array().unwrap();
    assert_eq!(taken.len(), said.len());
    for (entry, said) in taken.iter().zip(said) {
        assert_eq!(entry.seq, integer(&said["seq"]));
        assert!(entry.of == bytes(&said[of]), "the entry {}", entry.seq);
    }
}

#[test]
fn what_a_process_wrote_is_kept_as_the_service_keeps_it() {
    for case in vectors("locus_backends").cases("buffer") {
        let name = text(&case["name"]);
        let writes = || case["writes"].as_array().unwrap().iter();
        let expect = &case["expect"];
        match text(&case["kind"]) {
            "lines" => {
                let mut output = output(case, Mode::Run);
                let mut wrote = Ok(());
                for write in writes() {
                    wrote = wrote.and_then(|()| output.stdout(&bytes(write)));
                }
                if case["flush"] == true {
                    wrote = wrote.and_then(|()| output.end());
                }
                let killed = Json::Bool(wrote == Err(TooLong));
                assert_eq!(killed, expect["killed"], "{name}");
                if let Some(count) = expect.get("count") {
                    assert_eq!(output.entries.len() as u64, integer(count), "{name}");
                    assert_eq!(output.bytes as u64, integer(&expect["held"]));
                    assert_eq!(output.dropped, integer(&expect["dropped"]));
                    let first = output.next - output.entries.len() as u64;
                    assert_eq!(first, integer(&expect["first_seq"]));
                } else {
                    let (taken, _, _) = output.take(0, usize::MAX);
                    entries(&taken, &expect["lines"], "text");
                }
            }
            "chunks" => {
                let mut output = output(case, Mode::Terminal);
                for write in writes() {
                    output.stdout(&bytes(write)).unwrap();
                }
                if case["end"] == true {
                    output.end().unwrap();
                }
                let (taken, _, _) = output.take(0, usize::MAX);
                entries(&taken, &expect["chunks"], "bytes");
            }
            "take" => {
                let is_run = case["mode"] == "run";
                let mode = if is_run { Mode::Run } else { Mode::Terminal };
                let mut output = output(case, mode);
                for write in writes() {
                    output.stdout(&bytes(write)).unwrap();
                }
                for take in cases(&case["takes"]) {
                    let most = usize::try_from(integer(&take["bound"])).unwrap();
                    let (taken, cost, dropped) = output.take(integer(&take["after"]), most);
                    let said = [cost as u64, dropped];
                    assert_eq!(said, ["cost", "dropped"].map(|it| integer(&take[it])));
                    let (named, of) = if is_run {
                        ("lines", "text")
                    } else {
                        ("chunks", "bytes")
                    };
                    entries(&taken, &take[named], of);
                }
            }
            "tail" => {
                let mut output = output(case, Mode::Run);
                for write in writes() {
                    if write.get("drop_stderr").is_some() {
                        output.stderr.clear();
                    } else {
                        output.complains(&bytes(write));
                    }
                }
                let kept = [output.stderr.len() as u64, output.stderr_bytes];
                let said = ["kept_bytes", "stderr_bytes"].map(|it| integer(&expect[it]));
                assert_eq!(kept, said, "{name}");
                let tail = output.stderr_tail();
                assert!(tail.as_bytes() == bytes(&expect["stderr_tail"]), "{name}");
            }
            // The service bounds what all its sessions keep together, and the
            // stand-in's are a test's few.
            "drop" | "over" => {}
            other => panic!("{other}"),
        }
    }
}

/// What the role answers an open that its keeper refused at `step` with
/// `code`.
fn as_the_keeper_refused(step: &str, code: &str, held: Option<&Json>) -> Refused {
    let refusals = cases(&section("keeper_refusals")[step]);
    let case = refusals.iter().find(|it| it["keeper_code"] == code);
    let case = case.unwrap_or_else(|| panic!("{step} {code}"));
    assert_eq!(case["held"] == true, held.is_some());
    Refused {
        code: code_named(text(&case["code"])),
        held: held.map(room),
    }
}

fn code_named(name: &str) -> Code {
    let mut all = Code::ALL.iter().copied();
    all.find(|it| it.name() == name).unwrap()
}

fn room(held: &Json) -> Held {
    let held = prima::json::read(held.to_string().as_bytes()).unwrap();
    Held::read(&held).unwrap()
}

/// Only for want of room does a refusal of the keeper's tell what holds it.
#[test]
fn every_refusal_of_the_keeper_is_one_of_the_wire() {
    for step in ["place", "spawn"] {
        for case in cases(&section("keeper_refusals")[step]) {
            let code = code_named(text(&case["code"]));
            let tells = case["held"] == true;
            assert!(!tells || code == Code::Capacity, "{case}");
            assert_eq!(tells, case["keeper_code"] == "no_memory");
        }
    }
}

/// One request, as its case gives it.
#[derive(Clone)]
struct Asked {
    now: u64,
    method: String,
    path: String,
    auth: Vec<String>,
    body: Vec<u8>,
    declared: usize,
}

impl Asked {
    fn of(step: &Json) -> Self {
        let named = |name: &str| step.get(name).and_then(Json::as_str);
        let route = |name| match name {
            "health" => Route::Health,
            "control" => Route::Control,
            "session" => Route::Session,
            "close" => Route::Close,
            other => panic!("{other}"),
        };
        let path = named("path").or(named("route").map(|it| route(it).path()));
        let headers = step.get("headers").map(|it| it.as_array().unwrap());
        let headers = headers.into_iter().flatten();
        let headers = headers.map(|it| (text(&it[0]), text(&it[1])));
        let auth = headers.filter(|(name, _)| name.eq_ignore_ascii_case(AUTH_HEADER));
        let auth = auth.map(|(_, value)| value);
        let body = bytes(&step["body"]);
        let declared = step.get("declared").map(integer);
        Self {
            now: integer(&step["now"]),
            method: named("method").unwrap_or("POST").to_owned(),
            path: path.unwrap().to_owned(),
            auth: auth.chain(named("header")).map(str::to_owned).collect(),
            declared: declared.map_or(body.len(), |it| usize::try_from(it).unwrap()),
            body,
        }
    }

    fn admitted(&self, service: &Service) -> Result<Admitted, Answered> {
        let auth: Vec<&str> = self.auth.iter().map(String::as_str).collect();
        let admitted = service.admits(self.now, &self.method, &self.path, &auth);
        let refused = |code: Code| Answered::refused(&code.into(), true);
        let admitted = admitted.map_err(refused)?;
        if self.declared > admitted.most() || self.body.len() > admitted.most() {
            service.withdraw(&admitted);
            return Err(refused(Code::TooLarge));
        }
        Ok(admitted)
    }

    async fn answered(self, service: Arc<Service>) -> Option<Answered> {
        match self.admitted(&service) {
            Ok(admitted) => service.answers(admitted, &self.body).await,
            Err(refused) => Some(refused),
        }
    }
}

/// Every task that can go on does, and time stands still.
async fn settled() {
    for _ in 0..64 {
        tokio::task::yield_now().await;
    }
}

async fn advances(ms: u64) {
    settled().await;
    tokio::time::advance(Duration::from_millis(ms)).await;
    settled().await;
}

/// The start `boot` of the service, which reads by the key the vectors have.
fn began_at(boot: String) -> Arc<Began> {
    let vectors = vectors("locus_backends");
    let of = vectors.section("recipient");
    let said = |name: &str| text(&of[name]).to_owned();
    let key = Vouched {
        public_key: said("public_key"),
        signature: said("signature"),
    };
    let read_by = answer::ReadBy {
        key,
        service: said("service"),
    };
    Arc::new(Began::told(boot, &unhex(&of["private_key_hex"]), read_by))
}

/// One case of the service's, played on a stand-in.
struct Case {
    name: &'static str,
    service: Arc<Service>,
    pending: BTreeMap<&'static str, JoinHandle<Option<Answered>>>,
    /// What each kept home measures, as it is first opened.
    measures: VecDeque<&'static Json>,
    /// How many starts the keeper is to refuse.
    refused_spawns: usize,
}

impl Case {
    fn new(case: &'static Json, first: u64) -> Self {
        let given = case.get("given").unwrap_or(&Json::Null);
        let key = (given["keyless"] != true).then(|| key_of("key_hex"));
        let boot = given["boot"].as_str().map(str::to_owned);
        let boot = boot.unwrap_or_else(boot_of_all);
        let service = Service::new(key, began_at(boot), first, Arc::default());
        if let Some(held) = given.get("nonces_held") {
            let held = usize::try_from(integer(held)).unwrap();
            service.holds_nonces(&owner_of_all(), held, first + WINDOW_MS);
        }
        for (at, id) in given["session_ids"]
            .as_array()
            .into_iter()
            .flatten()
            .enumerate()
        {
            assert_eq!(text(id), format!("ss_{:032x}", at + 1));
        }
        let mut played = Self {
            name: text(&case["name"]),
            service: Arc::new(service),
            pending: BTreeMap::new(),
            measures: VecDeque::new(),
            refused_spawns: 0,
        };
        for (what, says) in given["keeper"].as_object().into_iter().flatten() {
            played.keeper(what, says);
        }
        played
    }

    fn says(&self, operation: Operation, says: Says) {
        let mut state = self.service.state();
        state.says.entry(operation).or_default().push_back(says);
    }

    /// What the case's keeper says, in the order it is asked.
    fn keeper(&mut self, what: &str, says: &'static Json) {
        let unavailable = || Says::Refuses(Code::Unavailable.into());
        let each = || says.as_array().unwrap().iter();
        match what {
            "pool" => match says.get("free") {
                Some(free) => {
                    let (size, free) = (integer(&says["size"]), integer(free));
                    self.service.state().uids = Uids { size, free };
                }
                None => {
                    self.says(Operation::Hello, unavailable());
                    self.says(Operation::Open, unavailable());
                }
            },
            "places" => {
                for place in each() {
                    let held = place.get("no_memory");
                    let says = match held.map_or_else(|| text(place), |_| "no_memory") {
                        "held" => Says::Waits,
                        code => Says::Refuses(as_the_keeper_refused("place", code, held)),
                    };
                    self.says(Operation::Open, says);
                }
            }
            "spawns" => {
                for spawn in each().map(text) {
                    let says = if spawn == "spawned" {
                        Says::Goes
                    } else {
                        self.refused_spawns += 1;
                        Says::Refuses(as_the_keeper_refused("spawn", spawn, None))
                    };
                    self.says(Operation::Open, says);
                }
            }
            "disk_list" => {
                let pages = each().flat_map(|page| cases(&page["disks"]));
                let disks = pages.map(|disk| answer::Disk {
                    athanor: text(&disk["athanor"]).to_owned(),
                    home_ids: disk["homes"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .map(|id| text(id).to_owned())
                        .collect(),
                });
                self.service.state().disks_are(disks);
            }
            "homes" => {
                assert_eq!(says, false);
                self.says(Operation::Disks, unavailable());
            }
            "home_measure" => self.measures = each().collect(),
            "attests" => {
                let attests = each().map(|says| match says {
                    Json::String(code) => {
                        assert_eq!(code, "unavailable");
                        None
                    }
                    Json::Null => Some(None),
                    said => Some(Some(answer::Attested {
                        vm: Vm {
                            disk: DrawnId::read(text(&said["disk_incarnation"])).unwrap(),
                            checkpoint: integer(&said["checkpoint_seq"]),
                            id: DrawnId::read(text(&said["vm_id"])).unwrap(),
                        },
                        signature: text(&said["signature"]).to_owned(),
                    })),
                });
                self.service.state().attests = attests.collect();
            }
            "disk_remove" | "home_retire" | "packs_hold" | "packs_put" => {
                let operation = match what {
                    "disk_remove" => Operation::RemoveDisk,
                    "home_retire" => Operation::RetireHome,
                    "packs_hold" => Operation::PacksHold,
                    _ => Operation::PacksPut,
                };
                for says in each().map(text) {
                    let says = match (what, says) {
                        // What it holds of a person's packs the stand-in
                        // knows by itself.
                        ("packs_hold", "missing") | ("packs_put", "held") => Says::Goes,
                        (_, "held") => Says::Waits,
                        (_, "removed" | "retired") => Says::Goes,
                        (_, code) => Says::Refuses(code_named(code).into()),
                    };
                    self.says(operation, says);
                }
            }
            other => panic!("{}: {other}", self.name),
        }
    }

    /// The case's clock is at `now`, and what was due before has come.
    async fn at(&self, now: u64) {
        let clock = self.service.now();
        if now > clock {
            advances(now - clock).await;
        }
    }

    /// Sends the request of `step`, and leaves it under way.
    async fn asks(&mut self, step: &Json) -> JoinHandle<Option<Answered>> {
        let asked = Asked::of(step);
        self.at(asked.now).await;
        let body = asked.body.clone();
        let under_way = tokio::spawn(asked.answered(self.service.clone()));
        settled().await;
        if let Ok(session) = Session::read(&body)
            && let message::Say::Open(open) = session.say
            && let Some(home_id) = open.process.home_id
            && let Some(measured) = self.measures.pop_front()
            && let Some(bytes) = measured.get("bytes")
        {
            self.service.state().measures(&home_id, integer(bytes));
        }
        under_way
    }

    /// The answer of what is under way is there, and is the one of `step`.
    async fn hears(&self, step: &Json, under_way: JoinHandle<Option<Answered>>) {
        let name = self.name;
        assert!(under_way.is_finished(), "{name}: nothing answered {step}");
        let answered = under_way.await.unwrap().unwrap();
        let said = (u64::from(answered.status), answered.body.as_str());
        let expected = (integer(&step["status"]), text(&step["answer"]));
        assert_eq!(said, expected, "{name}");
        assert_eq!(answered.closes, step["closes"] == true, "{name}: {step}");
    }

    /// What the keeper tells of the process a step names.
    async fn process(&self, said: &Json) {
        let session = text(&said["session"]);
        for (what, told) in said.as_object().unwrap() {
            match what.as_str() {
                "session" | "exited" | "released" => {}
                "stdout" => self.service.has(session, vec![Does::Writes(bytes(told))]),
                "stderr" => self
                    .service
                    .has(session, vec![Does::Complains(bytes(told))]),
                "relay" => self.service.loses(session),
                other => panic!("{other}"),
            }
        }
        if let Some(exited) = said.get("exited") {
            let memory = |by: &EndedBy| exited["memory"] == by.name();
            let exit = Exit {
                code: exited["code"].as_u64().map(|it| u8::try_from(it).unwrap()),
                signal: exited["signal"].as_str().map(str::to_owned),
                memory: EndedBy::ALL.iter().copied().find(memory),
            };
            self.service.exits(session, exit);
        }
        if said["released"] == true {
            self.service.is_gone(session);
        }
        settled().await;
    }

    /// What the service asked of its keeper, as far as the stand-in, which
    /// has none, counts it.
    fn saw(&self, saw: &Json) {
        let asked = self.service.state().asked;
        for (what, count) in saw.as_object().unwrap() {
            let counted = match what.as_str() {
                "places" => asked.places,
                "spawns" => asked.spawns + self.refused_spawns,
                "releases" => asked.releases,
                "disk_removes" => asked.disk_removes,
                "packs" => asked.packs,
                // How long each has to end by itself, how it is told that its
                // terminal changed, and by which signal it is ended.
                "graces" => {
                    assert_eq!(count.as_array().unwrap().len(), asked.releases);
                    continue;
                }
                "resizes" | "signals" => continue,
                other => panic!("{other}"),
            };
            assert_eq!(counted as u64, integer(count), "{}: {what}", self.name);
        }
    }

    async fn step(&mut self, step: &'static Json) {
        if step.get("now").is_some() {
            let under_way = self.asks(step).await;
            if let Some(id) = step.get("id") {
                assert!(!under_way.is_finished(), "{}: {step}", self.name);
                self.pending.insert(text(id), under_way);
            } else {
                self.hears(step, under_way).await;
            }
        } else if let Some(ms) = step.get("advance_ms") {
            advances(integer(ms)).await;
        } else if let Some(process) = step.get("process") {
            self.process(process).await;
        } else if let Some(what) = step.get("keeper_answers") {
            let operation = match (text(what), text(&step["answer"])) {
                ("place", "placed") => Operation::Open,
                ("home_retire", "retired") => Operation::RetireHome,
                ("disk_remove", "removed") => Operation::RemoveDisk,
                other => panic!("{other:?}"),
            };
            self.service.lets_go(operation, Ok(()));
            settled().await;
        } else if let Some(id) = step.get("answer_of") {
            let under_way = self.pending.remove(text(id)).unwrap();
            self.hears(step, under_way).await;
        } else if let Some(id) = step.get("awaiting") {
            assert!(
                !self.pending[text(id)].is_finished(),
                "{}: {step}",
                self.name
            );
        } else if let Some(saw) = step.get("keeper_saw") {
            self.saw(saw);
        } else {
            panic!("{}: {step}", self.name);
        }
    }
}

/// The service bounds what it answers at once over all its answers, and the
/// stand-in answers a test's few.
const OF_THE_ANSWERS_BOUND: [&str; 3] = [
    "a_status_given_no_room_to_answer_is_unavailable_at_close_wait_ms",
    "a_reader_waits_for_room_within_its_wait",
    "a_reader_given_no_room_reports_the_session_as_it_stands_at_its_end",
];

async fn plays(section: &str) -> usize {
    let mut played = 0;
    for case in vectors("locus_backends").cases(section) {
        let steps = cases(&case["steps"]);
        let name = text(&case["name"]);
        let is_bounded = case["given"].get("answer_room").is_some();
        assert_eq!(is_bounded, OF_THE_ANSWERS_BOUND.contains(&name), "{name}");
        if is_bounded {
            continue;
        }
        let first = steps.iter().find_map(|it| it.get("now")).unwrap();
        let mut run = Case::new(case, integer(first));
        run.service.state().lingers = true;
        for step in steps {
            run.step(step).await;
        }
        if let Some(saw) = case.get("keeper_saw") {
            run.saw(saw);
        }
        assert!(run.pending.is_empty(), "{name}");
        played += 1;
    }
    played
}

#[tokio::test(start_paused = true)]
async fn the_listener_refuses_what_the_service_refuses() {
    assert_eq!(plays("listener").await, 21);
}

#[tokio::test(start_paused = true)]
async fn owners_are_held_as_the_service_holds_them() {
    assert_eq!(plays("control_sequences").await, 45);
}

#[tokio::test(start_paused = true)]
async fn processes_are_held_as_the_service_holds_them() {
    assert_eq!(plays("session_sequences").await, 34);
}

/// Each case is one message past others of its own: what is of an earlier
/// start, an earlier version or a number that was passed is refused.
#[tokio::test(start_paused = true)]
async fn what_is_past_is_fenced_off_as_the_service_fences_it() {
    for case in vectors("locus_backends").cases("fence_rejected") {
        let sequence = cases(&case["sequence"]);
        let first = sequence.iter().find_map(|it| it.get("now")).unwrap();
        let mut run = Case::new(case, integer(first));
        let name = run.name;
        let given = case.get("given").unwrap_or(&Json::Null);
        if let Some(pool) = given.get("pool") {
            run.keeper("pool", pool);
        }
        if let Some(held) = given.get("room") {
            run.says(Operation::Open, Says::Goes);
            let full = as_the_keeper_refused("place", "no_memory", Some(held));
            run.says(Operation::Open, Says::Refuses(full));
        }
        if let Some(count) = given.get("stderr_bytes") {
            let count = usize::try_from(integer(count)).unwrap();
            for step in sequence {
                let body = step["body"].as_str().unwrap_or_default();
                let Ok(Control::Sync(sync)) = Control::read(body.as_bytes()) else {
                    continue;
                };
                for program in sync.programs {
                    let part = move |heard: Heard<'_>| match heard {
                        Heard::Started(_) => vec![Does::Complains(vec![b'e'; count])],
                        _ => Vec::new(),
                    };
                    let part = Arc::new(move || Box::new(part) as Box<dyn Plays>);
                    run.service.parts().insert(program.command, part);
                }
            }
        }

        let mut held = None;
        let mut last = None;
        for step in sequence {
            if let Some(ms) = step.get("advance_ms") {
                advances(integer(ms)).await;
                continue;
            }
            if step["hold"] == true {
                // Its head is heard now, and its body once all that comes
                // after it is answered.
                let asked = Asked::of(step);
                run.at(asked.now).await;
                held = Some((step, asked.admitted(&run.service).unwrap(), asked.body));
                continue;
            }
            let under_way = run.asks(step).await;
            assert!(under_way.is_finished(), "{name}: {step}");
            let answered = under_way.await.unwrap().unwrap();
            match step.get("status") {
                Some(status) => {
                    assert_eq!(u64::from(answered.status), integer(status), "{name}");
                }
                None => last = Some((step, answered)),
            }
        }
        if let Some((step, admitted, body)) = held {
            let answered = run.service.answers(admitted, &body).await.unwrap();
            last = Some((step, answered));
        }
        let (step, answered) = last.unwrap();
        let refused = Refused::read(answered.body.as_bytes()).unwrap();
        assert_eq!(refused.code.name(), text(&case["refusal"]), "{name}");
        assert_eq!(answered.status, refused.code.status(), "{name}");
        assert_eq!(answered.closes, step["read_body"] == false, "{name}");
        assert_eq!(refused.held, given.get("room").map(room), "{name}");
    }
}
