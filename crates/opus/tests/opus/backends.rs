// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The client of a home's backends service against a service that hears it
//! as the real one does: what was done, what is refused by name, and what
//! nobody knows of.

use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;

use opus::testkit::locus::backends::answer::{
    DiskState, Ended, EndedBy, Greeting, HomeState, KeptHome, OwnerState, PacksHeld, PacksTaken,
    Refused, Written,
};
use opus::testkit::locus::backends::client::{Asked, Backends, Controller, Undone};
use opus::testkit::locus::backends::message::{
    Environment, Folder, HomeChange, Mode, Open, Owner, OwnerEpoch, Process, Program, Size, Sync,
};
use opus::testkit::locus::backends::{
    Code, Does, FakeBackends, Heard, Lifetime, MAX_CHUNK_BYTES, Operation, client_of,
};
use opus::testkit::locus::homes::{Homes, home};
use opus::testkit::locus::runtime::Runtime;
use opus::{LocusClient, LocusEndpoint};
use prima::digest::Digest;
use prima::locus::attested::DrawnId;
use prima::locus::pool::{Held, HolderKind, Holding};
use prima::teller::{Recipient, SessionOwner, Variable};
use prima::{AthanorId, Class, HomeId};
use sanctum::testing::recipient::seal;

const GENERATION: u64 = 3;
const SECRET: &str = "sk-canary-0123456789";

fn athanor(of: u8) -> AthanorId {
    AthanorId::mint(1, [of; 10])
}

/// A home, by its client, beside the service that runs its programs.
struct Beside {
    backends: FakeBackends,
    locus: LocusClient,
}

impl Beside {
    async fn new() -> Self {
        Self::of(FakeBackends::serve().await)
    }

    /// The home whose part of the service `backends` is.
    fn of(backends: FakeBackends) -> Self {
        let endpoint = LocusEndpoint {
            dial: Arc::new(Runtime::nowhere()),
            service: "wrk_test".to_owned(),
            root: backends.root(),
            backends: Some(backends.address()),
            builds: None,
        };
        Self {
            locus: LocusClient::new(backends.home(), Some(endpoint)),
            backends,
        }
    }

    fn client(&self) -> &Backends {
        client_of(&self.locus).unwrap()
    }

    /// This opening of the home, to the service as it is now.
    fn controller(&self) -> Controller {
        Controller {
            generation: GENERATION,
            opening: "opening_3".to_owned(),
            boot: self.backends.boot(),
        }
    }

    fn owner(&self, epoch: u64) -> SessionOwner {
        SessionOwner {
            athanor: athanor(1),
            server: "prg_one".to_owned(),
            generation: GENERATION,
            epoch,
            boot: self.backends.boot(),
        }
    }

    /// Has `programs` run for `of`, none of which is given a secret.
    async fn syncs(&self, of: &SessionOwner, programs: Vec<Program>) {
        let texts = |program: &Program| (program.name.clone(), BTreeMap::new());
        let environment = Environment::Texts(programs.iter().map(texts).collect());
        let sync = sync(of, programs, environment);
        let synced = self.client().sync(&self.controller(), sync).await;
        assert_eq!(synced.unwrap().state, OwnerState::Running);
    }

    /// Opens the process a key's `drawn` lifetime is, spoken to in lines.
    async fn opens(&self, of: &SessionOwner, drawn: u8) -> String {
        let open = in_lines(process(of, drawn));
        self.client().open(of, open).await.unwrap().session
    }
}

fn sync(of: &SessionOwner, programs: Vec<Program>, environment: Environment) -> Sync {
    Sync {
        of: epoch_of(of),
        athanor_memory_bytes: None,
        lease_ms: 30_000,
        idle_ms: 600_000,
        programs,
        environment,
    }
}

/// The service that greeted the home with `greeting`, as who reads the
/// environment of `of`.
fn reader(
    greeting: &Greeting,
    of: &SessionOwner,
    programs: BTreeMap<String, BTreeMap<String, Variable>>,
) -> Recipient {
    Recipient::Session {
        key: greeting.recipient.key.clone(),
        service: greeting.recipient.service.clone(),
        owner: of.clone(),
        programs,
    }
}

fn epoch_of(of: &SessionOwner) -> OwnerEpoch {
    let owner = Owner {
        athanor: of.athanor.to_string(),
        server: of.server.clone(),
    };
    OwnerEpoch {
        owner,
        epoch: of.epoch,
    }
}

fn program(folder: Folder) -> Program {
    Program {
        name: "program".to_owned(),
        command: "echo-server".to_owned(),
        env_names: Vec::new(),
        folder,
        hosts: None,
        packs: false,
    }
}

const KEPT: Folder = Folder::Kept {
    max_bytes: Some(1_024),
    shared: false,
};

fn process(of: &SessionOwner, drawn: u8) -> Process {
    Process {
        program: "program".to_owned(),
        home_id: None,
        key: "mcp".to_owned(),
        mode: Mode::Run,
        lifetime: Lifetime::new(&of.boot, [drawn; 16]),
    }
}

fn in_lines(process: Process) -> Open {
    Open {
        process,
        argv: Vec::new(),
        size: None,
        packs: None,
        apart: false,
        nonce: DrawnId::of([7; 16]),
    }
}

/// Says each line again, until it is told to end.
fn echo(heard: Heard<'_>) -> Vec<Does> {
    match heard {
        Heard::Line("bye") => vec![Does::Exits(0)],
        Heard::Line(line) => vec![Does::line(line)],
        Heard::Bytes(bytes) => vec![Does::Writes(bytes.to_vec())],
        Heard::Started(_) | Heard::Resized(_) => Vec::new(),
    }
}

/// The name a refusal has, where it is one.
fn refused<T: std::fmt::Debug>(asked: Asked<T>) -> Code {
    match asked {
        Err(Undone::Refused(refused)) => refused.code,
        other => panic!("{other:?}"),
    }
}

fn lines(of: &str) -> Vec<String> {
    of.lines().map(str::to_owned).collect()
}

#[tokio::test]
async fn a_process_is_started_spoken_to_and_closed() {
    let home = Beside::new().await;
    home.backends.plays("echo-server", || echo);
    let client = home.client();
    assert_eq!(client.health().await, Ok(()));
    let greeting = client.hello(GENERATION, "opening_3").await.unwrap();
    assert_eq!(greeting.boot, home.backends.boot());

    let of = home.owner(1);
    home.syncs(&of, vec![program(Folder::Scratch)]).await;
    let mut open = in_lines(process(&of, 1));
    open.argv = lines("--stdio");
    let opened = client.open(&of, open.clone()).await.unwrap();
    assert!(!opened.resumed);
    let [(session, start)] = home.backends.running().try_into().unwrap();
    assert_eq!((&session, &start.argv), (&opened.session, &open.argv));

    let sent = client.send(&of, &session, lines("one\ntwo"), false).await;
    assert_eq!(sent, Ok(Written::Running));
    let reading = client.recv(&of, &session, 0, 0).await.unwrap();
    let said: Vec<&str> = reading.entries.iter().map(|it| it.of.as_str()).collect();
    assert_eq!((said, reading.ended.clone()), (vec!["one", "two"], None));
    let after = reading.past(0);
    assert_eq!(after, 2);

    // What it ends with is said until its reader has heard it.
    let ended = client.send(&of, &session, lines("bye"), false).await;
    assert_eq!(ended, Ok(Written::Ended(None)));
    let exited = Ended {
        exit_code: Some(0),
        ended_by: None,
        errors: None,
    };
    for _ in 0..2 {
        let reading = client.recv(&of, &session, after, 30_000).await.unwrap();
        assert_eq!(
            (reading.entries.len(), reading.ended.clone()),
            (0, Some(exited.clone()))
        );
        assert_eq!(reading.past(after), after);
    }

    assert_eq!(client.close(&of, open.process.clone()).await, Ok(()));
    assert_eq!(refused(client.open(&of, open).await), Code::LifetimeOver);
}

#[tokio::test]
async fn a_terminal_takes_bytes_and_a_size() {
    let home = Beside::new().await;
    home.backends.plays("echo-server", || echo);
    let (client, of) = (home.client(), home.owner(1));
    home.syncs(&of, vec![program(Folder::Scratch)]).await;
    let size = Size { rows: 24, cols: 80 };
    let mut open = in_lines(process(&of, 1));
    open.process.mode = Mode::Terminal;
    open.size = Some(size);
    let session = client.open(&of, open).await.unwrap().session;
    let [(_, start)] = home.backends.running().try_into().unwrap();
    assert_eq!(start.size, Some(size));
    assert_eq!(start.environment["TERM"], "xterm-256color");

    let typed = b"\x1b[A\xff".to_vec();
    assert_eq!(
        client.input(&of, &session, typed.clone()).await,
        Ok(Written::Running)
    );
    let shown = client.output(&of, &session, 0, 0).await.unwrap();
    assert_eq!(shown.entries[0].of, typed);
    let larger = Size {
        rows: 50,
        cols: 132,
    };
    let resized = client.resize(&of, &session, larger).await;
    assert_eq!(resized, Ok(Written::Running));
    assert_eq!(home.backends.running()[0].1.size, Some(larger));

    // It is spoken to in its own way alone.
    let sent = client.send(&of, &session, lines("x"), false).await;
    assert_eq!(refused(sent), Code::BadRequest);

    // What memory ended says so.
    let starved = vec![Does::Starves(EndedBy::Machine)];
    home.backends.has(&session, starved);
    let ended = client.input(&of, &session, b"x".to_vec()).await;
    assert_eq!(ended, Ok(Written::Ended(Some(EndedBy::Machine))));
}

/// Who waits for something to read hears it as it is written.
#[tokio::test]
async fn a_reader_waits_for_what_is_written() {
    let home = Beside::new().await;
    let (client, of) = (home.client(), home.owner(1));
    home.syncs(&of, vec![program(Folder::Scratch)]).await;
    let session = home.opens(&of, 1).await;
    let reads = client.recv(&of, &session, 0, 30_000);
    let writes = async {
        home.backends.until_heard(Operation::Recv).await;
        home.backends.has(&session, vec![Does::line("at last")]);
    };
    let (reading, ()) = tokio::join!(reads, writes);
    assert_eq!(reading.unwrap().entries[0].of, "at last");
}

/// A process may end with more unread than one answer has, where what it wrote is
/// longer as an answer writes it. Its end is told with the last of it, so that
/// whoever stops there has all it wrote.
#[tokio::test]
async fn a_process_is_over_once_all_it_wrote_is_read() {
    const LINES: usize = 14;
    let home = Beside::new().await;
    let (client, of) = (home.client(), home.owner(1));
    home.syncs(&of, vec![program(Folder::Scratch)]).await;
    let session = home.opens(&of, 1).await;
    let long = "\"".repeat(500_000);
    let mut does = vec![Does::line(&long); LINES];
    does.push(Does::Exits(0));
    home.backends.has(&session, does);
    let (mut after, mut read, mut answers) = (0, 0, 0);
    loop {
        let reading = client.recv(&of, &session, after, 0).await.unwrap();
        (after, read, answers) = (
            reading.past(after),
            read + reading.entries.len(),
            answers + 1,
        );
        if reading.ended.is_some() {
            break;
        }
        assert!(!reading.entries.is_empty(), "it has more, and gives none");
    }
    assert_eq!((read, answers), (LINES, 2));
}

#[tokio::test]
async fn what_an_older_version_says_is_refused_by_name() {
    let home = Beside::new().await;
    let (client, by) = (home.client(), home.controller());
    let (first, second) = (home.owner(1), home.owner(2));
    let said = client.recv(&first, "ss_00000000000000000000000000000001", 0, 0);
    assert_eq!(refused(said.await), Code::UnknownOwner);
    home.syncs(&first, vec![program(Folder::Scratch)]).await;
    let session = home.opens(&first, 1).await;
    let ahead = client.open(&second, in_lines(process(&second, 2))).await;
    assert_eq!(refused(ahead), Code::EpochAhead);

    // The next version takes its place, and what ran for it is ended.
    home.syncs(&second, vec![program(Folder::Scratch)]).await;
    assert!(home.backends.running().is_empty());
    let sent = client.send(&first, &session, lines("x"), false).await;
    assert_eq!(refused(sent), Code::StaleEpoch);
    let earlier = client.release(&by, vec![epoch_of(&first)]);
    assert_eq!(earlier.await, Ok(Vec::new()));
    // What it asked for it still closes.
    assert_eq!(client.close(&first, process(&first, 1)).await, Ok(()));

    // Once its lease ran out nobody runs it, and it is told apart from one
    // that was let go.
    home.opens(&second, 3).await;
    home.backends.advance(Duration::from_secs(30));
    let sent = client.send(&second, &session, lines("x"), false).await;
    assert_eq!(refused(sent), Code::Lapsed);
    let renewal = client.renew(&by, 30_000, vec![epoch_of(&second)]);
    let renewal = renewal.await.unwrap();
    assert_eq!(renewal.unknown, [epoch_of(&second)]);
    let owner = epoch_of(&second).owner;
    let status = client
        .status(&by, vec![owner], DrawnId::of([8; 16]))
        .await
        .unwrap();
    assert_eq!(status[0].state, OwnerState::Draining);
    let let_go = client.reconcile(&by, Vec::new()).await;
    assert_eq!(let_go.unwrap()[0].epoch, 2);
}

/// What is asked again after its answer was lost is the same process, and a
/// process nobody was told of is ended by its lifetime alone.
#[tokio::test]
async fn an_answer_that_is_lost_is_asked_for_again() {
    let home = Beside::new().await;
    let (client, of) = (home.client(), home.owner(1));
    home.syncs(&of, vec![program(Folder::Scratch)]).await;
    let open = in_lines(process(&of, 1));
    home.backends.loses(Operation::Open);
    assert_eq!(client.open(&of, open.clone()).await, Err(Undone::Lost));
    assert_eq!(home.backends.running().len(), 1);
    let again = client.open(&of, open.clone()).await.unwrap();
    assert!(again.resumed);
    assert_eq!(home.backends.running()[0].0, again.session);

    home.backends.loses(Operation::Close);
    let closed = client.close(&of, open.process.clone()).await;
    assert_eq!(closed, Err(Undone::Lost));
    assert!(home.backends.running().is_empty());
    assert_eq!(client.close(&of, open.process).await, Ok(()));

    // One that is closed before its open comes is never started.
    let next = in_lines(process(&of, 2));
    assert_eq!(client.close(&of, next.process.clone()).await, Ok(()));
    assert_eq!(refused(client.open(&of, next).await), Code::LifetimeOver);

    home.backends.is_down(true);
    let nobody = client.hello(GENERATION, "opening_3").await;
    assert_eq!(nobody, Err(Undone::Lost));
    home.backends.is_down(false);
    assert!(client.hello(GENERATION, "opening_3").await.is_ok());
}

#[tokio::test]
async fn a_service_that_started_again_knows_nothing_of_before() {
    let home = Beside::new().await;
    let client = home.client();
    let (before, by) = (home.owner(1), home.controller());
    let greeted = client.hello(GENERATION, "opening_3").await.unwrap();
    home.syncs(&before, vec![program(Folder::Scratch)]).await;
    let session = home.opens(&before, 1).await;
    // Whoever was waiting is told nothing, as by a service that is gone.
    let reads = client.recv(&before, &session, 0, 30_000);
    let restarts = async {
        home.backends.until_heard(Operation::Recv).await;
        home.backends.starts_again();
    };
    let (reading, ()) = tokio::join!(reads, restarts);
    assert_eq!(reading, Err(Undone::Lost));

    let sent = client.send(&before, &session, lines("x"), false).await;
    assert_eq!(refused(sent), Code::StaleBoot);
    assert_eq!(refused(client.homes(&by).await), Code::StaleBoot);
    let greeting = client.hello(GENERATION, "opening_3").await.unwrap();
    assert_ne!(greeting.boot, by.boot);
    assert_ne!(greeting.recipient.key, greeted.recipient.key);

    // The version is the same and its environment is sealed anew: one that was
    // sealed to the start before opens to nobody.
    let after = home.owner(1);
    let none = BTreeMap::from([("program".to_owned(), BTreeMap::new())]);
    let plain = br#"{"program":{}}"#;
    for (to, of, opens) in [
        (&greeted, &before, false),
        (&greeted, &after, false),
        (&greeting, &before, false),
        (&greeting, &after, true),
    ] {
        let to = reader(to, of, none.clone());
        let environment = Environment::Sealed(seal(home.backends.home(), &to, plain));
        let sync = sync(&after, vec![program(Folder::Scratch)], environment);
        let synced = client.sync(&home.controller(), sync).await;
        if opens {
            assert_eq!(synced.unwrap().state, OwnerState::Running);
        } else {
            assert_eq!(refused(synced), Code::BadRequest);
        }
    }
    home.syncs(&after, vec![program(Folder::Scratch)]).await;
    // A lifetime of the start before is over at this one, and holds nothing.
    let of_before = in_lines(process(&before, 1));
    let again = client.open(&after, of_before.clone()).await;
    assert_eq!(refused(again), Code::LifetimeOver);
    assert_eq!(client.close(&after, of_before.process).await, Ok(()));
}

/// Whoever says something about owners says it at the same time as others,
/// and each is applied, in some order: one that another overtook is said
/// again under a number of its own.
#[tokio::test]
async fn control_messages_that_overtake_each_other_are_all_applied() {
    let home = Beside::new().await;
    let (client, by, of) = (home.client(), home.controller(), home.owner(1));
    home.syncs(&of, vec![program(Folder::Scratch)]).await;
    let renew = || client.renew(&by, 30_000, vec![epoch_of(&of)]);
    home.backends.refuses(Operation::Renew, Code::StaleControl);
    // One that takes its time holds up none of those said after it.
    home.backends.holds(Operation::RemoveDisk);
    let other = athanor(2).to_string();
    let removes = client.remove_disk(&by, &other);
    let renews = async {
        home.backends.until_heard(Operation::RemoveDisk).await;
        let all = tokio::join!(renew(), renew(), renew(), renew());
        for renewal in [all.0, all.1, all.2, all.3] {
            assert_eq!(renewal.unwrap().renewed.len(), 1);
        }
        home.backends.lets_go(Operation::RemoveDisk);
    };
    let (removed, ()) = tokio::join!(removes, renews);
    assert_eq!(removed, Ok(DiskState::Removed));

    // An opening that is over is not heard again, however often it says it.
    let over = Controller {
        generation: GENERATION - 1,
        ..by
    };
    assert_eq!(refused(client.homes(&over).await), Code::StaleControl);
}

/// The service refuses by the header alone, and hangs up on a body that is
/// still on its way: its refusal is heard all the same.
#[tokio::test]
async fn a_refusal_is_heard_while_its_message_is_still_being_sent() {
    let home = Beside::new().await;
    let (client, before) = (home.client(), home.owner(1));
    home.syncs(&before, vec![program(Folder::Scratch)]).await;
    let session = home.opens(&before, 1).await;
    home.backends.starts_again();
    let many = vec!["x".repeat(1024 * 1024); 15];
    let sent = client.send(&before, &session, many, false).await;
    assert_eq!(refused(sent), Code::StaleBoot);
}

/// Nothing the service would not read leaves the home.
#[tokio::test]
async fn what_the_service_would_not_read_is_not_sent() {
    let home = Beside::new().await;
    let (client, of) = (home.client(), home.owner(1));
    home.syncs(&of, vec![program(Folder::Scratch)]).await;
    let session = home.opens(&of, 1).await;
    home.backends.is_down(true);
    let two_lines = vec!["one\ntwo".to_owned()];
    let sent = client.send(&of, &session, two_lines, false).await;
    assert_eq!(refused(sent), Code::BadRequest);
    let long = vec![0; MAX_CHUNK_BYTES + 1];
    assert_eq!(
        refused(client.input(&of, &session, long).await),
        Code::BadRequest
    );
    let many = vec!["x".repeat(1024 * 1024); 16];
    let sent = client.send(&of, &session, many, false).await;
    assert_eq!(refused(sent), Code::TooLarge);
    // What no header carries.
    let spaced = SessionOwner {
        server: "of nobody's".to_owned(),
        ..of
    };
    let sent = client.send(&spaced, &session, lines("x"), false).await;
    assert_eq!(refused(sent), Code::BadRequest);
    home.backends.is_down(false);
    assert!(home.backends.told(&session).is_empty());
}

#[tokio::test]
async fn a_refusal_for_room_tells_what_holds_it() {
    let home = Beside::new().await;
    let (client, of) = (home.client(), home.owner(1));
    home.syncs(&of, vec![program(Folder::Scratch)]).await;
    let held = Held {
        need: 400,
        free: 100,
        mine: vec![Holding {
            kind: HolderKind::Terminal,
            subject: Some("prg_two".to_owned()),
            bytes: 300,
        }],
        others_bytes: 200,
    };
    let full = Refused {
        code: Code::Capacity,
        held: Some(held),
    };
    home.backends.refuses(Operation::Open, full.clone());
    let open = in_lines(process(&of, 1));
    let opened = client.open(&of, open.clone()).await;
    assert_eq!(opened, Err(Undone::Refused(full)));
    // It was nothing's fault, and it may be asked for again.
    assert!(!client.open(&of, open).await.unwrap().resumed);
}

/// The home has a value disclosed to the service by a recipient it cannot
/// read, and what its process then writes comes back without it.
#[tokio::test]
async fn a_secret_reaches_its_process_and_no_line_of_it_comes_back() {
    let home = Beside::new().await;
    home.backends.plays("echo-server", || {
        |heard: Heard<'_>| match heard {
            Heard::Started(start) => vec![Does::line(&start.environment["API_TOKEN"])],
            _ => Vec::new(),
        }
    });
    let (client, of) = (home.client(), home.owner(1));
    let mut one = program(Folder::Scratch);
    one.env_names = vec!["API_TOKEN".to_owned(), "NODE_ENV".to_owned()];
    let variables = BTreeMap::from([
        ("API_TOKEN".to_owned(), Variable::Value(0)),
        ("NODE_ENV".to_owned(), Variable::Text("test".to_owned())),
    ]);
    let programs = BTreeMap::from([(one.name.clone(), variables)]);
    assert_eq!(
        Environment::of_texts(&programs),
        None,
        "the teller is asked"
    );
    let greeting = client.hello(GENERATION, "opening_3").await.unwrap();
    let to = reader(&greeting, &of, programs);
    // The teller's part.
    let plain = format!(r#"{{"program":{{"API_TOKEN":"{SECRET}","NODE_ENV":"test"}}}}"#);
    let environment = Environment::Sealed(seal(home.backends.home(), &to, plain.as_bytes()));

    let sync = sync(&of, vec![one], environment);
    client.sync(&home.controller(), sync).await.unwrap();
    let session = home.opens(&of, 1).await;
    let [(_, start)] = home.backends.running().try_into().unwrap();
    assert_eq!(start.environment["API_TOKEN"], SECRET);
    let reading = client.recv(&of, &session, 0, 0).await.unwrap();
    assert_eq!(reading.entries[0].of, "[REDACTED]");
}

#[tokio::test]
async fn a_person_s_packs_are_handed_over_once() {
    let home = Beside::new().await;
    let (client, of) = (home.client(), home.owner(1));
    let mut loads = program(Folder::Scratch);
    loads.packs = true;
    home.syncs(&of, vec![loads]).await;
    let (process, digest) = (process(&of, 1), Digest::of(b"packs"));
    let hold = || client.packs_hold(&of, process.clone(), digest);
    assert_eq!(hold().await, Ok(PacksHeld::Missing));
    let put = |seq, last, part: &[u8]| {
        client.packs_put(&of, process.clone(), digest, seq, last, part.to_vec())
    };
    assert_eq!(put(0, false, b"one ").await, Ok(PacksTaken::Taken));
    // Another of the person's processes begins while these are under way.
    assert_eq!(refused(put(0, false, b"one ").await), Code::PacksBusy);
    assert_eq!(put(1, true, b"two").await, Ok(PacksTaken::Held(digest)));
    let held = home.backends.packs(&of.athanor.to_string(), digest);
    assert_eq!(held.as_deref(), Some(&b"one two"[..]));

    assert_eq!(hold().await, Ok(PacksHeld::Held(digest)));
    let mut open = in_lines(process.clone());
    open.packs = Some(digest);
    client.open(&of, open).await.unwrap();
    assert_eq!(home.backends.running()[0].1.packs, Some(digest));
}

#[tokio::test]
async fn a_kept_home_is_emptied_taken_away_and_goes_with_its_disk() {
    let home = Beside::new().await;
    let (client, by, of) = (home.client(), home.controller(), home.owner(1));
    home.syncs(&of, vec![program(KEPT)]).await;
    let mut inside = process(&of, 1);
    inside.home_id = Some("hom_one".to_owned());
    client.open(&of, in_lines(inside.clone())).await.unwrap();
    let kept = KeptHome {
        athanor: of.athanor.to_string(),
        home_id: "hom_one".to_owned(),
    };
    assert_eq!(client.homes(&by).await, Ok(vec![kept.clone()]));

    // One that holds more than it may starts nothing until it is emptied.
    home.backends.measures("hom_one", 2_048);
    inside.key = "another".to_owned();
    let full = client.open(&of, in_lines(inside.clone())).await;
    assert_eq!(refused(full), Code::HomeOverCap);
    let owner = epoch_of(&of).owner;
    let status = client
        .status(&by, vec![owner], DrawnId::of([8; 16]))
        .await
        .unwrap();
    let report = &status[0].programs[0];
    assert_eq!((report.home_bytes, report.over_cap), (Some(2_048), true));
    let emptied = client
        .home(&by, HomeChange::Reset, kept.clone(), None)
        .await;
    assert_eq!(emptied, Ok(HomeState::Empty));
    assert!(home.backends.running().is_empty());
    client.open(&of, in_lines(inside)).await.unwrap();

    // Another's is nobody else's to change.
    let of_another = KeptHome {
        athanor: athanor(2).to_string(),
        ..kept.clone()
    };
    let changed = client.home(&by, HomeChange::Retire, of_another, None);
    assert_eq!(refused(changed.await), Code::Conflict);
    let gone = client.home(&by, HomeChange::Retire, kept, None).await;
    assert_eq!(gone, Ok(HomeState::Absent));

    let removed = client.remove_disk(&by, &of.athanor.to_string()).await;
    assert_eq!(removed, Ok(DiskState::Removed));
    let sent = client.recv(&of, "ss_00000000000000000000000000000001", 0, 0);
    assert_eq!(refused(sent.await), Code::UnknownOwner);
}

/// Two homes of one service, each with an owner, a process, a kept folder and
/// packs that have the other's names. What one says is of its own alone.
#[tokio::test]
async fn what_one_home_says_reaches_nothing_of_anothers() {
    let ids = [1, 2].map(|n| HomeId::mint([n; 10]));
    let known = Homes::of(ids.into_iter().zip([[3; 32], [4; 32]]));
    let service = FakeBackends::serving(known).await;
    let [one, other] = ids.map(|id| Beside::of(service.of(id)));
    let of = one.owner(1);
    let kept = KeptHome {
        athanor: of.athanor.to_string(),
        home_id: "hom_one".to_owned(),
    };
    for home in [&one, &other] {
        home.syncs(&of, vec![program(KEPT)]).await;
        let mut inside = process(&of, 1);
        inside.home_id = Some(kept.home_id.clone());
        home.client().open(&of, in_lines(inside)).await.unwrap();
    }
    let (client, by) = (one.client(), one.controller());
    assert_eq!(client.homes(&by).await, Ok(vec![kept.clone()]));
    let released = client.reconcile(&by, Vec::new()).await.unwrap();
    assert_eq!(released.len(), 1);
    one.backends.until_running(0).await;
    let gone = client.home(&by, HomeChange::Retire, kept.clone(), None);
    assert_eq!(gone.await, Ok(HomeState::Absent));
    let removed = client.remove_disk(&by, &kept.athanor).await;
    assert_eq!(removed, Ok(DiskState::Removed));
    assert_eq!(client.homes(&by).await, Ok(Vec::new()));

    let (client, by) = (other.client(), other.controller());
    assert_eq!(client.homes(&by).await, Ok(vec![kept]));
    let session = other.backends.running().remove(0).0;
    let written = client.send(&of, &session, lines("still"), false).await;
    assert_eq!(written, Ok(Written::Running));
}

/// A home without the service opens like any other, and runs no program.
#[test]
fn a_home_may_have_no_backends_service() {
    let locus = LocusClient::new(home(), None);
    let refused = client_of(&locus).map(drop).unwrap_err();
    assert_eq!(refused.class, Class::Unavailable);
}
