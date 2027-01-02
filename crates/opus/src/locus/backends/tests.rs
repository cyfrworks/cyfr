// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! The wire held to `locus_backends.json`: what a home writes, to the byte,
//! and what it reads. What the service decides is held to it beside its
//! stand-in (`testkit::locus::backends`).

use prima::Secret;
use prima::locus::envelope::AUTH_HEADER;
use prima::locus::recipient::Disclosed;
use prima::mac::{Envelope, WINDOW_MS, key_from_hex};
use prima::testkit::{self, hex, integer, text, vectors};
use serde_json::{Value as Json, json};

use super::answer::{
    Answer, Closed, DiskAnswer, Disks, EndedBy, Greeting, Opened, PacksHeld, PacksTaken, ReadBy,
    Reading, Refused, Released, Renewal, Reported, RetiredHome, Statuses, Synced, Written,
    read_answer,
};
use super::message::{
    Close, Control, Environment, Folder, Mode, Program, Say, Session, Size, Why, health_body,
    read_health,
};
use super::*;
use crate::testkit::locus::backends::answers::Told;

/// The sections that are read here and beside the stand-in, and those that
/// are not Opus's to read.
#[test]
fn every_section_has_its_reader() {
    let here = [
        "auth_header",
        "boot_header",
        "bounds",
        "capacity_held",
        "close",
        "control_key_hex",
        "disks",
        "domain",
        "ended_by",
        "hello",
        "input",
        "invalid_closes",
        "invalid_fields",
        "invalid_messages",
        "key_hex",
        "key_text",
        "label",
        "lifetime",
        "literal_env_names",
        "open",
        "open_apart",
        "open_packs",
        "open_terminal",
        "output",
        "owner",
        "owner_key_hex",
        "packs_hold",
        "packs_put",
        "reconcile",
        "recv",
        "refused_hosts",
        "refusals",
        "release",
        "remove_disk",
        "renew",
        "reserved_env_prefixes",
        "resize",
        "retire_home",
        "routes",
        "recipient",
        "seal",
        "send",
        "service",
        "status",
        "statuses",
        "sync",
        "terminal_type",
        "valid_fields",
        "version",
        "vm",
        "window_ms",
    ];
    let beside_the_stand_in = [
        "auth_rejected",
        "buffer",
        "builds_key_hex",
        "control_sequences",
        "environments",
        "fence_rejected",
        "header_parse",
        "keeper_refusals",
        "listener",
        "session_sequences",
    ];
    let elsewhere = [
        // `prima::mask`, and the teller that masks by it.
        "masking",
        "masking_order",
        "masking_stream",
        // What the service asks its keeper for, which no home sees.
        "spawns",
    ];
    let read = [&here[..], &beside_the_stand_in].concat();
    vectors("locus_backends").assert_sections(&read, &elsewhere);
}

fn read_key(hex: &Json) -> Option<BackendsKey> {
    key_from_hex(&Secret::new(text(hex).to_owned())).map(BackendsKey::new)
}

fn key() -> BackendsKey {
    read_key(vectors("locus_backends").section("key_hex")).unwrap()
}

#[test]
fn the_wire_s_own_words_are_the_vectors() {
    let vectors = vectors("locus_backends");
    assert_eq!(integer(vectors.section("version")), VERSION);
    let label = ["domain", "service"].map(|part| text(vectors.section(part)));
    assert_eq!(label.join("/"), LABEL);
    assert_eq!(text(vectors.section("label")), LABEL);
    assert_eq!(text(vectors.section("auth_header")), AUTH_HEADER);
    assert_eq!(text(vectors.section("boot_header")), BOOT_HEADER);
    assert_eq!(integer(vectors.section("window_ms")), WINDOW_MS);
    assert_eq!(text(vectors.section("terminal_type")), TERMINAL_TYPE);
    assert_eq!(vectors.texts("literal_env_names"), LITERAL_ENV_NAMES);
    assert_eq!(
        vectors.texts("reserved_env_prefixes"),
        RESERVED_ENV_PREFIXES
    );

    let routes = vectors.section("routes").as_object().unwrap();
    let named = [
        ("health", Route::Health),
        ("control", Route::Control),
        ("session", Route::Session),
        ("close", Route::Close),
    ];
    assert_eq!(routes.len(), named.len());
    for (name, route) in named {
        assert_eq!(text(&routes[name]), route.path());
    }
}

/// Each bound the home holds a message to, and the few the service alone is
/// held to: those it has here are its stand-in's.
#[test]
fn every_bound_is_the_vectors() {
    use crate::testkit::locus::backends::bounds;
    let vectors = vectors("locus_backends");
    let held = vectors.section("bounds").as_object().unwrap();
    let ours = [
        ("close_wait_ms", CLOSE_WAIT_MS),
        ("crash_window_ms", bounds::CRASH_WINDOW_MS),
        ("line_charge_bytes", bounds::LINE_CHARGE_BYTES as u64),
        ("max_argv", MAX_ARGV as u64),
        ("max_buffer_bytes", bounds::MAX_BUFFER_BYTES as u64),
        ("max_buffer_lines", bounds::MAX_BUFFER_LINES as u64),
        ("max_chunk_bytes", MAX_CHUNK_BYTES as u64),
        ("max_command_bytes", MAX_COMMAND_BYTES as u64),
        ("max_control_bytes", MAX_CONTROL_BYTES as u64),
        ("max_idle_ms", MAX_IDLE_MS),
        ("max_key_bytes", MAX_KEY_BYTES as u64),
        ("max_lease_ms", MAX_LEASE_MS),
        ("max_line_bytes", MAX_LINE_BYTES as u64),
        ("max_nonces", bounds::MAX_NONCES as u64),
        ("max_pack_part_bytes", MAX_PACK_PART_BYTES as u64),
        ("max_programs", MAX_PROGRAMS as u64),
        ("max_pty_size", MAX_PTY_SIZE),
        ("max_recv_wait_ms", MAX_RECV_WAIT_MS),
        ("max_refused_hosts", MAX_REFUSED_HOSTS as u64),
        ("max_session_bytes", MAX_SESSION_BYTES as u64),
        ("max_sessions", bounds::MAX_SESSIONS as u64),
        ("max_status_answer_bytes", MAX_STATUS_ANSWER_BYTES as u64),
        ("max_status_owners", MAX_STATUS_OWNERS as u64),
        ("nonce_window_ms", WINDOW_MS),
        ("remove_disk_wait_ms", REMOVE_DISK_WAIT_MS),
        ("stderr_end_bytes", STDERR_END_BYTES as u64),
        ("stderr_tail_bytes", bounds::STDERR_TAIL_BYTES as u64),
        (
            "stderr_tail_slack_bytes",
            bounds::STDERR_TAIL_SLACK_BYTES as u64,
        ),
    ];
    for (name, bound) in ours {
        assert_eq!(integer(&held[name]), bound, "{name}");
    }
    let waits: Vec<u64> = testkit::cases(&held["restart_backoff_ms"])
        .iter()
        .map(integer)
        .collect();
    assert_eq!(waits, bounds::RESTART_BACKOFF_MS);
    // How long a process it ends has to end by itself is the keeper's.
    assert!(held.contains_key("stop_grace_ms"));
    assert_eq!(held.len(), ours.len() + 2);
}

/// What the keeper keeps for itself is no program's to name.
#[test]
fn the_keeper_s_own_bounds_are_the_ones_a_program_is_held_to() {
    let keeper = vectors("keeper_protocol");
    assert_eq!(keeper.texts("reserved_env"), RESERVED_ENV_NAMES);
    assert_eq!(keeper.texts("reserved_env_prefixes"), RESERVED_ENV_PREFIXES);
    let bounds = keeper.section("request_bounds");
    for (name, bound) in [
        ("max_home_bytes", MAX_HOME_BYTES),
        ("max_hosts", MAX_HOSTS as u64),
        ("max_pty_size", MAX_PTY_SIZE),
        ("max_pack_part_bytes", MAX_PACK_PART_BYTES as u64),
        ("max_pack_seq", MAX_PACK_SEQ),
    ] {
        assert_eq!(integer(&bounds[name]), bound, "{name}");
    }
}

#[test]
fn every_key_is_derived_from_the_service_s_own() {
    let vectors = vectors("locus_backends");
    let is = |key: Key, section: &str| {
        let hex = Secret::new(text(vectors.section(section)).to_owned());
        assert!(key.eq_ct(&mac::key_from_hex(&hex).unwrap()), "{section}");
    };
    is(key().control().unwrap(), "control_key_hex");
    is(
        key().owner(&owner(vectors.section("owner"))).unwrap(),
        "owner_key_hex",
    );

    let written = vectors.section("key_text");
    for valid in testkit::cases(&written["valid"]) {
        let read = read_key(valid).unwrap().control().unwrap();
        is(read, "control_key_hex");
    }
    for invalid in testkit::cases(&written["invalid"]) {
        assert!(read_key(invalid).is_none(), "{invalid}");
    }
}

fn owner(fields: &Json) -> OwnerVersion {
    OwnerVersion {
        owner: Owner {
            athanor: text(&fields["athanor"]).to_owned(),
            server: text(&fields["server"]).to_owned(),
        },
        generation: integer(&fields["generation"]),
        epoch: integer(&fields["epoch"]),
    }
}

fn home(fields: &Json) -> HomeId {
    HomeId::parse(text(&fields["home"])).unwrap()
}

fn invoke(fields: &Json) -> InvokeHeader {
    InvokeHeader {
        home: home(fields),
        of: owner(fields),
        boot: text(&fields["boot"]).to_owned(),
        ts: integer(&fields["ts"]),
        nonce: text(&fields["nonce"]).to_owned(),
    }
}

/// The string a header's MAC covers, and the header, are the case's own.
fn signs(case: &Json, envelope: &Envelope, fields: &[Field<'_>], key: &Key) {
    let body = text(&case["body"]);
    let hash = Digest::of(body.as_bytes()).hex();
    let canonical = envelope.canonical(fields, &hash).unwrap();
    assert_eq!(canonical, text(&case["canonical"]));
    let header = envelope.sign(key, fields, body.as_bytes()).unwrap();
    assert_eq!(header, text(&case["header"]));
    assert!(header.ends_with(&format!("mac={}", text(&case["mac"]))));
}

/// `answer` reads, and is written back to its bytes.
fn answers<A: Answer + Told>(answer: &Json) -> A {
    let answer = text(answer);
    let read: A = read_answer(answer.as_bytes()).unwrap();
    assert_eq!(read.body(), answer);
    read
}

#[test]
fn every_control_message_is_signed_read_and_written_as_the_vectors_say() {
    let vectors = vectors("locus_backends");
    for operation in Operation::CONTROL {
        let case = vectors.section(operation.name());
        let fields = &case["fields"];
        let header = ControlHeader {
            home: home(fields),
            generation: integer(&fields["generation"]),
            seq: integer(&fields["seq"]),
            opening: text(&fields["cyfr_boot"]).to_owned(),
            boot: text(&fields["boot"]).to_owned(),
            ts: integer(&case["ts"]),
        };
        assert_eq!(fields["ts"], case["ts"]);
        let key = key().control().unwrap();
        signs(case, &CONTROL, &header.fields(), &key);
        let body = text(&case["body"]);
        assert_eq!(
            header.sign(&key, body.as_bytes()).unwrap(),
            text(&case["header"])
        );

        let read = Control::read(body.as_bytes()).unwrap();
        assert_eq!(read.operation(), operation);
        assert_eq!(read.body().unwrap(), body);
        assert_eq!(header.boot == NO_BOOT, operation == Operation::Hello);
        let answer = &case["answer"];
        match operation {
            Operation::Hello => {
                let greeting: Greeting = answers(answer);
                assert_eq!((greeting.pool.size, greeting.pool.free), (64, 64));
                let its = vectors.section("recipient");
                assert_eq!(greeting.boot, text(&its["boot"]));
                let ReadBy { key, service } = greeting.recipient;
                assert_eq!(service, text(&its["service"]));
                assert_eq!(key.public_key, text(&its["public_key"]));
                assert_eq!(key.signature, text(&its["signature"]));
            }
            Operation::Reconcile => {
                let Released(released) = answers(answer);
                assert_eq!((released[0].generation, released[0].epoch), (2, 4));
            }
            Operation::Release => {
                let Released(released) = answers(answer);
                assert_eq!(released, [owner(vectors.section("owner"))]);
            }
            Operation::Sync => {
                let synced: Synced = answers(answer);
                assert_eq!(synced.programs[0].name, "fetch");
                let Control::Sync(sync) = read else {
                    panic!("a sync")
                };
                let sealed = vectors.section("seal");
                let part = |name: &str| text(&sealed[name]).to_owned();
                let sealed = Disclosed {
                    enc: part("enc"),
                    ciphertext: part("ciphertext"),
                };
                assert_eq!(sync.environment, Environment::Sealed(sealed));
                assert!(sync.programs[0].hosts.is_some());
            }
            Operation::Renew => {
                let renewal: Renewal = answers(answer);
                assert_eq!((renewal.renewed.len(), renewal.unknown.len()), (1, 1));
            }
            Operation::Status => {
                let Statuses(owners) = answers(answer);
                let program = &owners[0].programs[0];
                assert_eq!((owners[0].lease_ms_left, program.restarts), (28_500, 1));
                assert!(matches!(program.errors, Reported::Scratch { .. }));
                let Statuses(owners) = answers(&case["answer_kept"]);
                let program = &owners[0].programs[0];
                assert!(matches!(program.errors, Reported::Kept { .. }));
                assert_eq!(program.home_bytes, Some(1_048_576));
                assert_eq!(owners[0].vm, None);
                let Statuses(owners) = answers(&case["answer_vm"]);
                assert!(
                    owners[0]
                        .vm
                        .as_ref()
                        .is_some_and(|it| it.vm.checkpoint == 3)
                );
            }
            Operation::RetireHome => drop(answers::<RetiredHome>(answer)),
            Operation::Disks => {
                let Disks(disks) = answers(answer);
                let homes: Vec<usize> = disks.iter().map(|it| it.home_ids.len()).collect();
                assert_eq!(homes, [2, 0]);
                unread::<Disks>(&case["invalid_answers"]);
            }
            _ => drop(answers::<DiskAnswer>(answer)),
        }
    }
}

/// Each of `cases` is refused by the name it gives.
fn unread<A: Answer>(cases: &Json) {
    for case in testkit::cases(cases) {
        let read = read_answer::<A>(text(&case["answer"]).as_bytes()).err();
        let why = read.map(|unread| unread.why.name());
        assert_eq!(why, Some(text(&case["error"])), "{}", case["name"]);
    }
}

/// What is said of a VM is read whole or the answer is none: a session whose
/// home could not tell would go on with it.
#[test]
fn what_is_said_of_a_vm_reads_whole_or_not_at_all() {
    let vectors = vectors("locus_backends");
    let opened: Opened = answers(&vectors.section("open")["answer_vm"]);
    let (vm, said) = (opened.vm.unwrap(), &vectors.section("vm")["said"][1]);
    assert!(opened.resumed && !opened.is_over);
    assert_eq!(vm.vm.id.as_str(), text(&said["vm_id"]));
    assert_eq!(vm.vm.checkpoint, integer(&said["checkpoint_seq"]));
    assert_eq!(vm.vm.disk.as_str(), text(&said["disk_incarnation"]));
    assert_eq!(vm.signature, text(&said["signature"]));
    let ended: Opened = answers(&vectors.section("open")["answer_ended"]);
    assert!(ended.is_over && ended.vm.is_none());
    unread::<Opened>(&vectors.section("vm")["invalid"]);
}

#[test]
fn every_session_message_is_signed_read_and_written_as_the_vectors_say() {
    let vectors = vectors("locus_backends");
    let sections = ["open_apart", "open_terminal", "open_packs"];
    let sections = Operation::SESSION
        .map(Operation::name)
        .into_iter()
        .chain(sections);
    for section in sections {
        let case = vectors.section(section);
        let header = invoke(&case["fields"]);
        let key = key().owner(&header.of).unwrap();
        signs(case, &INVOKE, &header.fields(), &key);
        let body = text(&case["body"]);
        assert_eq!(
            header.sign(&key, body.as_bytes()).unwrap(),
            text(&case["header"])
        );

        let read = Session::read(body.as_bytes()).unwrap();
        assert_eq!(
            (&read.of.owner, read.of.epoch),
            (&header.of.owner, header.of.epoch)
        );
        assert!(section.starts_with(read.say.operation().name()));
        assert_eq!(read.body().unwrap(), body, "{section}");
        let answer = &case["answer"];
        match read.say {
            Say::Open(open) => {
                let opened: Opened = answers(answer);
                assert!(!opened.resumed && !opened.is_over && opened.vm.is_none());
                let terminal = Size {
                    rows: 40,
                    cols: 120,
                };
                let is_terminal = section == "open_terminal";
                assert_eq!(open.size, is_terminal.then_some(terminal));
                assert_eq!(open.process.mode == Mode::Terminal, is_terminal);
                assert_eq!(open.packs.is_some(), section == "open_packs");
                assert_eq!(open.apart, section == "open_apart");
            }
            Say::Send { rests, .. } => {
                assert!(rests);
                assert_eq!(answers::<Written>(answer), Written::Running);
                let ended = Written::Ended(Some(EndedBy::Either));
                assert_eq!(answers::<Written>(&case["answer_memory"]), ended);
            }
            Say::Recv { .. } => {
                let reading = reads::<String>(case);
                assert_eq!((reading.entries[0].seq, reading.dropped), (2, 1));
                let errors = |answer: &str| {
                    let ended = answers::<Reading<String>>(&case[answer]).ended;
                    ended.unwrap().errors
                };
                let stderr_tail = "token [REDACTED] refused\n".to_owned();
                let kept = Reported::Kept { stderr_bytes: 26 };
                assert_eq!(errors("answer_ended"), None);
                assert_eq!(
                    errors("answer_errors"),
                    Some(Reported::Scratch { stderr_tail })
                );
                assert_eq!(errors("answer_errors_kept"), Some(kept));
            }
            Say::Output { .. } => {
                let reading = reads::<Vec<u8>>(case);
                assert_eq!(reading.entries[1].of, b"\xff\xfe raw \r\n");
            }
            Say::Input { bytes, .. } => {
                assert_eq!(bytes, b"y\r");
                assert_eq!(answers::<Written>(answer), Written::Running);
            }
            Say::Resize { .. } => assert_eq!(answers::<Written>(answer), Written::Running),
            Say::PacksHold { digest, .. } => {
                assert_eq!(answers::<PacksHeld>(answer), PacksHeld::Missing);
                let held = answers::<PacksHeld>(&case["answer_held"]);
                assert_eq!(held, PacksHeld::Held(digest));
                unread::<PacksHeld>(&case["invalid_answers"]);
            }
            Say::PacksPut {
                digest,
                part,
                last,
                seq,
                ..
            } => {
                assert_eq!((part.as_slice(), last, seq), (&b"hello"[..], true, 0));
                assert_eq!(answers::<PacksTaken>(answer), PacksTaken::Held(digest));
            }
        }
    }
}

/// The three answers a reader's case has: of one that runs, of one that
/// ended itself, and of one that memory ended.
fn reads<T>(case: &Json) -> Reading<T>
where
    Reading<T>: Answer + Told,
{
    let ended: Reading<T> = answers(&case["answer_ended"]);
    let ended = ended.ended.unwrap();
    assert_eq!((ended.exit_code, ended.ended_by), (Some(0), None));
    let starved: Reading<T> = answers(&case["answer_memory"]);
    let starved = starved.ended.unwrap();
    assert!(starved.exit_code.is_none() && starved.ended_by.is_some());
    let reading: Reading<T> = answers(&case["answer"]);
    assert_eq!(reading.ended, None);
    assert_eq!(reading.past(0), reading.entries.last().unwrap().seq);
    reading
}

#[test]
fn a_close_is_signed_as_the_version_that_opened() {
    let vectors = vectors("locus_backends");
    let case = vectors.section("close");
    let header = invoke(&case["fields"]);
    let key = key().owner(&header.of).unwrap();
    signs(case, &INVOKE, &header.fields(), &key);
    let body = text(&case["body"]);
    let read = Close::read(body.as_bytes()).unwrap();
    assert_eq!(read.body().unwrap(), body);
    assert_eq!(answers::<Closed>(&case["answer"]), Closed);
}

#[test]
fn an_answer_says_the_hosts_its_process_was_refused() {
    let vectors = vectors("locus_backends");
    let section = vectors.section("refused_hosts");
    let read = |case: &Json| {
        let body = text(&case["body"]).as_bytes();
        match text(&case["type"]) {
            "recv" => read_answer::<Reading<String>>(body).map(|it| it.refused_hosts),
            "output" => read_answer::<Reading<Vec<u8>>>(body).map(|it| it.refused_hosts),
            other => panic!("{other}"),
        }
    };
    for case in testkit::cases(&section["valid"]) {
        let hosts = read(case).unwrap();
        let hosts = hosts
            .iter()
            .map(|it| json!({ "host": it.host, "reason": it.reason.name() }));
        assert_eq!(hosts.collect::<Json>(), case["hosts"]);
        let written = match text(&case["type"]) {
            "recv" => answers::<Reading<String>>(&case["body"]).body(),
            _ => answers::<Reading<Vec<u8>>>(&case["body"]).body(),
        };
        assert_eq!(written, text(&case["body"]));
    }
    for case in testkit::cases(&section["invalid"]) {
        let unread = read(case).unwrap_err();
        let why = (unread.why.name(), unread.of);
        assert_eq!(
            why,
            (text(&case["error"]), "refused_hosts"),
            "{}",
            case["name"]
        );
    }
}

#[test]
fn a_terminal_answer_may_say_what_ended_the_process() {
    let vectors = vectors("locus_backends");
    let section = vectors.section("ended_by");
    fn by(kind: &str, body: &str) -> Result<Option<EndedBy>, Unread> {
        let body = body.as_bytes();
        let of = |ended: Option<answer::Ended>| ended.and_then(|it| it.ended_by);
        match kind {
            "recv" => read_answer::<Reading<String>>(body).map(|it| of(it.ended)),
            "output" => read_answer::<Reading<Vec<u8>>>(body).map(|it| of(it.ended)),
            "send" | "input" | "resize" => read_answer::<Written>(body).map(|it| match it {
                Written::Ended(by) => by,
                Written::Running => None,
            }),
            other => panic!("{other}"),
        }
    }
    use super::message::Unread;
    for case in testkit::cases(&section["valid"]) {
        let (kind, body) = (text(&case["type"]), text(&case["body"]));
        let read = by(kind, body).unwrap();
        assert_eq!(read.map(EndedBy::name), case["ended_by"].as_str());
        let written = match kind {
            "recv" => answers::<Reading<String>>(&case["body"]).body(),
            "output" => answers::<Reading<Vec<u8>>>(&case["body"]).body(),
            _ => answers::<Written>(&case["body"]).body(),
        };
        assert_eq!(written, body);
    }
    for case in testkit::cases(&section["invalid"]) {
        let unread = by(text(&case["type"]), text(&case["body"])).unwrap_err();
        let why = (unread.why.name(), unread.of);
        assert_eq!(why, ("invalid_field", "ended_by"), "{}", case["name"]);
    }
}

#[test]
fn a_message_the_service_would_not_read_is_refused_by_name() {
    let vectors = vectors("locus_backends");
    // A message that is of no type of either is refused by both alike.
    let sessions = |body: &str| {
        let typed: Option<Json> = serde_json::from_str(body).ok();
        let typed = typed.and_then(|it| it.get("type")?.as_str().map(str::to_owned));
        let of = |operations: &[Operation]| {
            let typed = typed.as_deref();
            operations.iter().any(|it| Some(it.name()) == typed)
        };
        (!of(&Operation::CONTROL), !of(&Operation::SESSION))
    };
    for case in vectors.cases("invalid_messages") {
        let body = text(&case["body"]);
        let expected = (text(&case["error"]), text(&case["refusal"]));
        let (no_control, no_session) = sessions(body);
        let control = Control::read(body.as_bytes()).err();
        let session = Session::read(body.as_bytes()).err();
        let both = [(control, no_control), (session, no_session)];
        let its = if no_control && no_session {
            both.to_vec()
        } else {
            both.into_iter().filter(|(_, not)| !not).collect()
        };
        for (read, _) in its {
            let read = read.unwrap_or_else(|| panic!("{} reads", case["name"]));
            let said = (read.why.name(), read.code().name());
            assert_eq!(said, expected, "{}", case["name"]);
        }
    }
    for case in vectors.cases("invalid_closes") {
        let read = Close::read(text(&case["body"]).as_bytes()).unwrap_err();
        let expected = (text(&case["error"]), text(&case["refusal"]));
        let said = (read.why.name(), read.code().name());
        assert_eq!(said, expected, "{}", case["name"]);
    }
}

/// What a header names is held to the same rule wherever it stands. A value
/// of another type than the field's is one this wire's types do not have.
#[test]
fn a_header_carries_the_values_the_vectors_say_and_no_others() {
    let vectors = vectors("locus_backends");
    let signed = |case: &Json| {
        let mut header = invoke(&vectors.section("open")["fields"]);
        let (field, value) = (text(&case["field"]), &case["value"]);
        let of = |it: &str| it.to_owned();
        match (field, value.as_str(), value.as_u64()) {
            ("athanor", Some(it), _) => header.of.owner.athanor = of(it),
            ("server", Some(it), _) => header.of.owner.server = of(it),
            ("nonce", Some(it), _) => header.nonce = of(it),
            ("generation", _, Some(it)) => header.of.generation = it,
            ("epoch", _, Some(it)) => header.of.epoch = it,
            ("ts", _, Some(it)) => header.ts = it,
            _ => return None,
        }
        let key = key().control().unwrap();
        Some(header.sign(&key, b"").is_ok())
    };
    for case in vectors.cases("valid_fields") {
        assert_eq!(signed(case), Some(true), "{case}");
    }
    let invalid: Vec<_> = vectors.cases("invalid_fields").iter().map(signed).collect();
    assert!(!invalid.contains(&Some(true)), "{invalid:?}");
    let written = invalid.iter().filter(|it| it.is_some());
    assert_eq!(written.count(), 6);
}

#[test]
fn every_refusal_is_known_at_its_own_status() {
    let vectors = vectors("locus_backends");
    let statuses = vectors.section("statuses").as_object().unwrap();
    assert_eq!(statuses.len(), Code::ALL.len());
    for code in Code::ALL {
        assert_eq!(integer(&statuses[code.name()]), u64::from(code.status()));
    }
    let refusals = vectors.cases("refusals");
    assert_eq!(refusals.len(), Code::ALL.len());
    for case in refusals {
        let body = text(&case["body"]);
        let read = Refused::read(body.as_bytes()).unwrap();
        assert_eq!(read.code.name(), text(&case["code"]));
        assert_eq!(u64::from(read.code.status()), integer(&case["status"]));
        assert_eq!((read.held.is_none(), read.body().as_str()), (true, body));
    }
}

#[test]
fn a_refusal_for_room_says_what_held_it_and_no_other_does() {
    let vectors = vectors("locus_backends");
    let section = vectors.section("capacity_held");
    let body = text(&section["body"]);
    let read = Refused::read(body.as_bytes()).unwrap();
    assert_eq!(read.code, Code::Capacity);
    let (held, said) = (read.held.as_ref().unwrap(), &section["held"]);
    let figures = [held.need, held.free, held.others_bytes, held.mine[0].bytes];
    let mine = &said["mine"][0];
    let expected = [
        &said["need"],
        &said["free"],
        &said["others_bytes"],
        &mine["bytes"],
    ];
    assert_eq!(figures, expected.map(integer));
    assert_eq!(held.mine[0].subject.as_deref(), mine["subject"].as_str());
    assert_eq!(read.body(), body);
    for case in testkit::cases(&section["invalid"]) {
        let read = Refused::read(text(&case["body"]).as_bytes()).unwrap_err();
        assert_eq!(read.why.name(), text(&case["error"]), "{case}");
    }
}

#[test]
fn a_lifetime_is_of_the_one_start_it_was_minted_for() {
    let vectors = vectors("locus_backends");
    let case = vectors.section("lifetime");
    let boot = text(&case["boot"]);
    let drawn = testkit::unhex(&case["random_hex"]).try_into().unwrap();
    let lifetime = Lifetime::new(boot, drawn);
    assert_eq!(lifetime.as_str(), text(&case["text"]));
    assert_eq!(Lifetime::read(lifetime.as_str()), Some(lifetime.clone()));
    assert!(lifetime.is_of(boot));
    assert!(!lifetime.is_of("bb_another") && !lifetime.is_of(""));
    let (tag, drawn) = (&lifetime.as_str()[3..35], hex(&drawn));
    for text in [
        format!("lt_{tag}_{drawn}0"),
        format!("lt_{tag}{drawn}"),
        format!("ss_{tag}_{drawn}"),
        format!("lt_{}_{drawn}", tag.to_uppercase()),
        "lt_".to_owned(),
        String::new(),
    ] {
        assert_eq!(Lifetime::read(&text), None, "{text}");
    }
}

#[test]
fn whoever_asks_if_the_service_is_there_says_its_version_alone() {
    assert_eq!(health_body(), format!(r#"{{"version":{VERSION}}}"#));
    assert_eq!(read_health(health_body().as_bytes()), Ok(()));
    let more = format!(r#"{{"key":1,"version":{VERSION}}}"#);
    assert!(read_health(more.as_bytes()).is_err());
}

/// Whoever writes a program down is told at once what would keep it from
/// running.
#[test]
fn a_program_is_checked_before_it_is_synced() {
    let good = Program {
        name: "program".to_owned(),
        command: "npx -y server".to_owned(),
        env_names: vec!["API_TOKEN".to_owned()],
        folder: Folder::Scratch,
        hosts: Some(vec!["api_1.example.com".to_owned()]),
        packs: false,
    };
    assert_eq!(good.check(), Ok(()));
    let why = |change: &dyn Fn(&mut Program)| {
        let mut program = good.clone();
        change(&mut program);
        program.check().map_err(|unread| unread.why)
    };
    let hosts = |hosts: &[&str]| {
        let hosts: Vec<String> = hosts.iter().map(|it| (*it).to_owned()).collect();
        why(&|it| it.hosts = Some(hosts.clone()))
    };
    assert_eq!(hosts(&["10.0.0.1"]), Err(Why::InvalidField));
    assert_eq!(hosts(&["-a.example"]), Err(Why::InvalidField));
    let many: Vec<String> = (0..=MAX_HOSTS).map(|at| format!("h{at}.example")).collect();
    let many: Vec<&str> = many.iter().map(String::as_str).collect();
    assert_eq!(hosts(&many[..MAX_HOSTS]), Ok(()));
    assert_eq!(hosts(&many), Err(Why::InvalidField));
    let command = |command: &str| why(&|it| it.command = command.to_owned());
    assert_eq!(command(" \t"), Err(Why::InvalidField));
    assert_eq!(command("run --key Vault:gh"), Err(Why::VaultReference));
    assert_eq!(
        command(&"x".repeat(MAX_COMMAND_BYTES + 1)),
        Err(Why::TooLarge)
    );
    let named = |name: &str| why(&|it| it.env_names = vec![name.to_owned()]);
    assert_eq!(named("PATH"), Err(Why::ReservedEnvName));
    assert_eq!(named("LOCUS_KEY"), Err(Why::ReservedEnvName));
    assert_eq!(named("lower"), Err(Why::InvalidField));
    let most = |max_bytes| {
        let shared = false;
        why(&|it| it.folder = Folder::Kept { max_bytes, shared })
    };
    assert_eq!(most(Some(MAX_HOME_BYTES)), Ok(()));
    assert_eq!(most(Some(MAX_HOME_BYTES + 1)), Err(Why::InvalidField));
    assert_eq!(most(Some(0)), Err(Why::InvalidField));
}

/// What a person wrote and what is sealed are in no line of a log.
#[test]
fn a_message_is_printed_without_what_it_says() {
    let vectors = vectors("locus_backends");
    for section in ["sync", "send", "input", "open", "packs_put"] {
        let body = text(&vectors.section(section)["body"]).as_bytes();
        let said = if section == "sync" {
            format!("{:?}", Control::read(body).unwrap())
        } else {
            format!("{:?}", Session::read(body).unwrap())
        };
        let sealed = text(&vectors.section("seal")["ciphertext"]);
        for hidden in ["npx", "tools/list", "--stdio", "[121, 13]", "hello", sealed] {
            assert!(!said.contains(hidden), "{section}: {said}");
        }
    }
}
