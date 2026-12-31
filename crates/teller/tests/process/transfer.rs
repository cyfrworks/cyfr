// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A home's keys on their way from one teller to another, each by the program
//! as its operator runs it: from a folder nobody serves, and from one that a
//! teller serves at that moment.

#![expect(
    clippy::disallowed_methods,
    reason = "a test starts work of its own, under no home's scope"
)]

use std::io::{BufRead as _, BufReader};
use std::os::unix::fs::MetadataExt as _;

use prima::Mark;
use serde_json::Value;

use super::*;
use support::opening;

const HOME: &str = "abcdefghijklmnop";

/// What `cyfr-teller <args>` comes to of the folder of `scratch`, told `input`.
fn runs(scratch: &Scratch, args: &str, input: &[u8]) -> Output {
    let mut child = asked(scratch, args).spawn().unwrap();
    // One that is refused before it reads has gone by then.
    let _ = child.stdin.take().unwrap().write_all(input);
    child.wait_with_output().unwrap()
}

fn asked(scratch: &Scratch, args: &str) -> Command {
    let mut args = args.split_whitespace();
    let mut command = Command::new(env!("CARGO_BIN_EXE_cyfr-teller"));
    command
        .arg(args.next().unwrap())
        .arg("--dir")
        .arg(scratch.path())
        .args(["--home-uid", &(own_user() + 1).to_string()])
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    command
}

fn of(move_: &str) -> String {
    format!("--home {HOME} --transfer {move_}")
}

/// The JSON after each `CYFR_<name>=` of what was printed.
fn printed<const N: usize>(output: &Output, names: [&str; N]) -> [Value; N] {
    let said = String::from_utf8_lossy(&output.stderr);
    assert_eq!(output.status.code(), Some(0), "{said}");
    let text = std::str::from_utf8(&output.stdout).unwrap();
    let mut lines = text.lines();
    let values = names.map(|name| {
        let line = lines.next().unwrap();
        let value = line.strip_prefix(&format!("CYFR_{name}=")).expect(line);
        serde_json::from_str(value).unwrap()
    });
    assert_eq!(lines.next(), None);
    values
}

fn import_key(there: &Scratch) -> Vec<u8> {
    let made = runs(there, &format!("import-key {}", of("move-1")), b"");
    let [key] = printed(&made, ["IMPORT_KEY"]);
    key.to_string().into_bytes()
}

fn export(here: &Scratch, key: &[u8]) -> [Value; 2] {
    let made = runs(here, &format!("export {}", of("move-1")), key);
    printed(&made, ["CUSTODY", "BUNDLE"])
}

fn import(there: &Scratch, bundle: &Value) -> Value {
    let bundle = bundle.to_string();
    let args = format!("import {}", of("move-1"));
    let [imported] = printed(&runs(there, &args, bundle.as_bytes()), ["IMPORTED"]);
    imported
}

fn file(scratch: &Scratch, name: &str) -> Option<String> {
    std::fs::read_to_string(scratch.path().join(name)).ok()
}

/// Runs `test` beside a teller that serves the folder of `scratch`, whose home
/// is this very user, until the test is over.
async fn served<T>(scratch: &Scratch, socket: &Path, test: impl Future<Output = T>) -> T {
    let config = Config {
        dir: scratch.path().to_owned(),
        socket: socket.to_owned(),
        home_uid: own_user(),
        locus_identities: None,
    };
    let long = Duration::from_secs(60);
    let done = tokio::select! {
        ended = testkit::serve_oneself(&config, None, long, long) => panic!("it ended: {ended:?}"),
        done = test => done,
    };
    // A process that ends lets go of its folder at once. What this one was at
    // does as it is next looked at, each by itself.
    let is_held = || {
        let folder = File::open(&config.dir).unwrap();
        let lock = rustix::fs::FlockOperation::NonBlockingLockExclusive;
        rustix::fs::flock(folder, lock).is_err()
    };
    while is_held() {
        tokio::task::yield_now().await;
    }
    done
}

/// `answered` of a teller that may only begin to listen.
async fn asks(socket: &Path, job: Job) -> Answer {
    for _ in 0..400 {
        if tokio::net::UnixStream::connect(socket).await.is_ok() {
            return answered(socket, job).await;
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    panic!("it does not listen");
}

async fn blocking<T: Send + 'static>(work: impl FnOnce() -> T + Send + 'static) -> T {
    tokio::task::spawn_blocking(work).await.unwrap()
}

/// A key a home had here opens there, for an opening after the last and for
/// none before it, from the first job on. Here nothing is another.
#[tokio::test]
async fn a_home_goes_on_where_its_keys_were_moved_to() {
    let _alone = SIGNALS.lock().await;
    let (here, there, run) = (Scratch::new(), Scratch::new(), Scratch::new());
    std::fs::write(here.path().join("policy.json"), "{ }\n").unwrap();
    let socket = run.path().join("teller.sock");
    let binding = support::binding();
    let kept = served(&here, &socket, async {
        let Answer::Hello { intake, .. } = asks(&socket, greeting(Some(7))).await else {
            panic!("it is greeted");
        };
        let sealed = support::seal_as_a_browser(&intake, &binding, b"{\"value\":\"sk-1\"}");
        let seal = Job::Seal {
            generation: opening(7),
            binding: Box::new(binding.clone()),
            sealed,
        };
        match answered(&socket, seal).await {
            Answer::Sealed { envelope } => envelope,
            other => panic!("{other:?}"),
        }
    })
    .await;

    // Nobody serves it now: the program holds the folder itself.
    let names = ["floor", "keyring.json", "policy.json"];
    let before = names.map(|name| file(&here, name).unwrap());
    let key = import_key(&there);
    let refused_yet = teller(&there, own_user() + 1).output().unwrap();
    refused(&refused_yet, "import_pending");
    assert!(file(&there, "keyring.json").is_none(), "no key of its own");
    let [custody, bundle] = export(&here, &key);
    assert_eq!(custody["generation"], 7);
    assert_eq!(import(&there, &bundle)["generation"], 7);
    assert_eq!(names.map(|name| file(&here, name).unwrap()), before);
    assert_eq!(names.map(|name| file(&there, name).unwrap()), before);
    assert!(file(&there, "import.json").is_none());
    let same = runs(&there, &format!("custody --home {HOME}"), b"");
    assert_eq!(printed(&same, ["CUSTODY"]), [custody]);
    let again = runs(
        &there,
        &format!("import {}", of("move-1")),
        bundle.to_string().as_bytes(),
    );
    refused(&again, "keyring_exists");

    let rewrap = |generation| Job::Rewrap {
        generation: opening(generation),
        binding: Box::new(binding.clone()),
        envelope: kept.clone(),
        narrower: Box::new(binding.clone()),
    };
    served(&there, &socket, async {
        // Before any greeting: the floor is what was moved.
        let answers = [
            asks(&socket, rewrap(6)).await,
            asks(&socket, rewrap(7)).await,
            asks(&socket, greeting(Some(6))).await,
            asks(&socket, greeting(Some(8))).await,
        ];
        let stale = |answer: &Answer| {
            let why = prima::teller::TellerRefusal::StaleGeneration;
            matches!(answer, Answer::Refused { why: is, .. } if *is == why)
        };
        assert!(stale(&answers[0]) && stale(&answers[2]), "{answers:?}");
        assert!(matches!(answers[1], Answer::Sealed { .. }), "{answers:?}");
        let floor = Some(Mark::of(opening(7)));
        assert!(matches!(&answers[3], Answer::Hello { floor: is, .. } if *is == floor));
    })
    .await;
}

/// A teller that serves is asked for its files, and what it says is of one
/// moment, however often its home opens meanwhile.
#[tokio::test]
async fn a_teller_that_serves_seals_its_own_files() {
    let _alone = SIGNALS.lock().await;
    let (here, there, run) = (Scratch::new(), Scratch::new(), Scratch::new());
    let socket = run.path().join("teller.sock");
    let key = import_key(&there);
    let here = std::sync::Arc::new(here);
    let bundle = served(&here, &socket, async {
        asks(&socket, greeting(Some(1))).await;
        // Its folder is private and nobody else holds it.
        let control = here.path().join("control.sock");
        let about = std::fs::symlink_metadata(&control).unwrap();
        assert_eq!((about.mode() & 0o777, about.uid()), (0o600, own_user()));

        let exports = tokio::spawn({
            let (here, key) = (here.clone(), key.clone());
            async move {
                let mut last = Value::Null;
                for _ in 0..12 {
                    let (here, key) = (here.clone(), key.clone());
                    let [custody, bundle] = blocking(move || export(&here, &key)).await;
                    assert_eq!(custody["generation"], bundle["generation"]);
                    assert!(bundle["generation"].as_u64() >= last["generation"].as_u64());
                    last = bundle;
                }
                last
            }
        });
        let mut generation = 1;
        while !exports.is_finished() {
            generation += 1;
            let answer = answered(&socket, greeting(Some(generation))).await;
            assert!(matches!(answer, Answer::Hello { .. }), "{answer:?}");
            let policy = format!("{{\"private_hosts\":[\"m{generation}.lan\"]}}");
            std::fs::write(here.path().join("policy.new"), policy).unwrap();
            let new = here.path().join("policy.new");
            std::fs::rename(new, here.path().join("policy.json")).unwrap();
        }
        assert!(generation > 12, "it opened {generation} times");
        exports.await.unwrap()
    })
    .await;
    let imported = import(&there, &bundle);
    assert_eq!(imported["generation"], bundle["generation"]);
}

/// Whoever follows the teller of the folder of `scratch`, and what they are
/// told: the generation and the revision of each line.
struct Follower(TellerChild, tokio::sync::mpsc::UnboundedReceiver<String>);

impl Follower {
    fn of(scratch: &Scratch) -> Self {
        let mut child = TellerChild::spawn(&mut asked(scratch, &format!("follow --home {HOME}")));
        let mut lines = BufReader::new(child.child().stdout.take().unwrap()).lines();
        let (tell, told) = tokio::sync::mpsc::unbounded_channel();
        std::thread::spawn(move || {
            while let Some(Ok(line)) = lines.next() {
                let _ = tell.send(line);
            }
        });
        Self(child, told)
    }

    async fn told(&mut self) -> (u64, String) {
        let line = tokio::time::timeout(Duration::from_secs(20), self.1.recv()).await;
        let line = line.expect("it is told").expect("it goes on");
        let value: Value = serde_json::from_str(&line["CYFR_CUSTODY=".len()..]).unwrap();
        (
            value["generation"].as_u64().unwrap(),
            value["revision"].to_string(),
        )
    }
}

/// Whoever follows a teller is told of each change of any of its files but of
/// how often authority was taken away, and of nothing else, until it ends. They keep no teller awake, and have none
/// read a key for good.
#[tokio::test]
async fn each_change_of_a_tellers_files_is_told() {
    let _alone = SIGNALS.lock().await;
    let (here, run) = (Scratch::new(), Scratch::new());
    let socket = run.path().join("teller.sock");
    let follower = served(&here, &socket, async {
        while !here.path().join("control.sock").exists() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        // Before there is anything to tell of.
        let mut follower = Follower::of(&here);
        asks(&socket, greeting(Some(1))).await;
        let first = follower.told().await;
        assert_eq!(first.0, 1);
        // Asked with nothing changed, it says nothing: what is told next is of
        // the opening after.
        asks(&socket, greeting(None)).await;
        asks(&socket, greeting(Some(1))).await;
        asks(&socket, greeting(Some(2))).await;
        let second = follower.told().await;
        assert_eq!(second.0, 2);
        // What was taken away in the opening is on the disk, and is what the
        // home is answered from then on. Nobody is to copy the files for it:
        // what is told next is of the policy.
        let taken = Mark {
            generation: support::opening(2),
            authority_rev: 3,
        };
        let mut reduced = greeting(Some(2));
        let Job::Hello { opening, .. } = &mut reduced else {
            unreachable!()
        };
        opening.as_mut().unwrap().authority_rev = taken.authority_rev;
        asks(&socket, reduced).await;
        let floor = std::fs::read(here.path().join("floor")).unwrap();
        let floor: Value = serde_json::from_slice(&floor).unwrap();
        assert_eq!(
            (&floor["generation"], &floor["authority_rev"]),
            (&2.into(), &3.into())
        );
        let Answer::Hello { floor, .. } = asks(&socket, greeting(None)).await else {
            panic!("it is greeted");
        };
        assert_eq!(floor, Some(taken));
        // Its operator's policy, of which no teller is told.
        std::fs::write(here.path().join("policy.new"), "{}").unwrap();
        let (new, policy) = (
            here.path().join("policy.new"),
            here.path().join("policy.json"),
        );
        std::fs::rename(new, &policy).unwrap();
        let third = follower.told().await;
        std::fs::remove_file(&policy).unwrap();
        let fourth = follower.told().await;
        assert_eq!((third.0, &fourth), (2, &second));
        assert!(third != second && second != first);
        // One that is there and is no file is waited for by nobody: whoever asks
        // is refused, its home is served, and nothing is told of it.
        std::fs::write(&policy, "{}").unwrap();
        assert_eq!(follower.told().await, third);
        let fifo = here.path().join("fifo");
        let mode = rustix::fs::Mode::RUSR | rustix::fs::Mode::WUSR;
        let kind = rustix::fs::FileType::Fifo;
        rustix::fs::mknodat(rustix::fs::CWD, &fifo, kind, mode, 0).unwrap();
        std::fs::rename(&fifo, &policy).unwrap();
        let mut asks = asked(&here, &format!("custody --home {HOME}"));
        let began = Instant::now();
        let output = blocking(move || asks.output().unwrap()).await;
        refused(&output, "custody_unreadable: ");
        asks_again(&socket).await;
        assert!(began.elapsed() < Duration::from_secs(4));
        // It is looked at again while it does not read, and gone is a change
        // from the last that did.
        tokio::time::sleep(Duration::from_millis(1_500)).await;
        std::fs::remove_file(&policy).unwrap();
        assert_eq!(follower.told().await, second);
        follower
    })
    .await;
    // The teller is gone, and whoever followed it is told no more.
    let ended = follower.0.wait_for_exit(Duration::from_secs(10));
    assert_eq!(ended.code(), Some(0));
}

async fn asks_again(socket: &Path) {
    let answer = asks(socket, greeting(Some(2))).await;
    assert!(matches!(answer, Answer::Hello { .. }), "{answer:?}");
}

/// However many would follow a teller, whoever asks it once is answered.
#[tokio::test]
async fn those_who_follow_keep_nobody_from_asking() {
    let _alone = SIGNALS.lock().await;
    let (here, there, run) = (Scratch::new(), Scratch::new(), Scratch::new());
    let socket = run.path().join("teller.sock");
    let key = import_key(&there);
    let here = std::sync::Arc::new(here);
    served(&here, &socket, async {
        asks(&socket, greeting(Some(1))).await;
        let mut following: Vec<_> = (0..2).map(|_| Follower::of(&here)).collect();
        for follower in &mut following {
            assert_eq!(follower.told().await.0, 1);
        }
        following.extend((0..4).map(|_| Follower::of(&here)));
        for _ in 0..8 {
            let (here, key, began) = (here.clone(), key.clone(), Instant::now());
            blocking(move || export(&here, &key)).await;
            assert!(began.elapsed() < Duration::from_secs(4));
        }
    })
    .await;
}

/// What is handed in is read whole or refused, and never cut to what fits.
#[tokio::test]
async fn what_is_handed_in_is_taken_whole_or_refused() {
    let _alone = SIGNALS.lock().await;
    let (here, there, run) = (Scratch::new(), Scratch::new(), Scratch::new());
    here.hold_the_vectors_keyring();
    let floor = format!("{{\"home\":\"{HOME}\",\"generation\":3}}");
    std::fs::write(here.path().join("floor"), floor).unwrap();
    // As long as a policy is.
    let policy = "{}".to_owned() + &" ".repeat(1024 * 1024 - 2);
    std::fs::write(here.path().join("policy.json"), &policy).unwrap();
    let args = |name: &str| format!("{name} {}", of("move-1"));
    let padded = |text: &[u8], length: usize| {
        let mut text = text.to_vec();
        text.resize(length, b' ');
        text
    };
    let key = import_key(&there);
    let longer = runs(&here, &args("export"), &padded(&key, 1_025));
    refused(&longer, "recipient_refused: ");
    let [_, bundle] = export(&here, &padded(&key, 1_024));
    let (bundle, most) = (bundle.to_string().into_bytes(), 3 * 1024 * 1024);
    let longer = runs(&there, &args("import"), &padded(&bundle, most + 1));
    refused(&longer, "bundle_unopened: ");
    assert!(file(&there, "import.json").is_some());
    let whole = runs(&there, &args("import"), &padded(&bundle, most));
    let [imported] = printed(&whole, ["IMPORTED"]);
    assert_eq!(imported["generation"], 3);
    assert_eq!(file(&there, "policy.json"), Some(policy));
    // The longest there is, a teller serves from.
    let socket = run.path().join("teller.sock");
    served(&there, &socket, async {
        let answer = asks(&socket, greeting(Some(4))).await;
        assert!(matches!(answer, Answer::Hello { .. }), "{answer:?}");
    })
    .await;
}

/// A key that is due to be replaced is, as its home greets the teller, and
/// whoever follows is told.
#[tokio::test]
async fn a_new_intake_key_is_a_change() {
    let _alone = SIGNALS.lock().await;
    let (here, there, run) = (Scratch::new(), Scratch::new(), Scratch::new());
    here.hold_the_vectors_keyring();
    let keyring = file(&here, "keyring.json").unwrap();
    let old = keyring.replace("\"since\":1798243200", "\"since\":0");
    assert_ne!(old, keyring);
    std::fs::write(here.path().join("keyring.json"), old).unwrap();
    let floor = format!("{{\"home\":\"{HOME}\",\"generation\":3}}");
    std::fs::write(here.path().join("floor"), floor).unwrap();
    let (key, socket) = (import_key(&there), run.path().join("teller.sock"));
    let old = export(&here, &key);
    let here = std::sync::Arc::new(here);
    let new = served(&here, &socket, async {
        let live = here.clone();
        let (still, to) = (live.clone(), key.clone());
        // Asked while it is cold, it says the same, and is as cold after.
        while !here.path().join("control.sock").exists() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        let cold = blocking(move || export(&still, &to)).await;
        assert_eq!(cold[0], old[0]);
        let mut follower = Follower::of(&here);
        let first = follower.told().await;
        // A probe raises no floor.
        let before = file(&here, "keyring.json");
        asks(&socket, greeting(None)).await;
        assert_ne!(file(&here, "keyring.json"), before, "it is replaced");
        let second = follower.told().await;
        assert_eq!((first.0, second.0), (3, 3));
        assert_ne!(first.1, second.1);
        blocking(move || export(&live, &key)).await
    })
    .await;
    assert_eq!(new[0]["generation"], old[0]["generation"]);
    assert_ne!(new[0]["revision"], old[0]["revision"]);
    import(&there, &new[1]);
    assert_eq!(file(&there, "keyring.json"), file(&here, "keyring.json"));
}

/// The program as it runs, asked while the process that serves goes away: it
/// takes the folder itself then, and says no half of anything.
#[test]
fn a_teller_that_ends_meanwhile_is_not_waited_for() {
    let (here, there, run) = (Scratch::new(), Scratch::new(), Scratch::new());
    here.hold_the_vectors_keyring();
    let floor = format!("{{\"home\":\"{HOME}\",\"generation\":3}}");
    std::fs::write(here.path().join("floor"), floor).unwrap();
    let key = import_key(&there);
    let [whole, _] = export(&here, &key);
    let begins = || {
        let mut command = Command::new(env!("CARGO_BIN_EXE_cyfr-teller"));
        let socket = run.path().join("teller.sock");
        command.arg("--dir").arg(here.path());
        command.arg("--socket").arg(&socket);
        command.args(["--home-uid", &(own_user() + 1).to_string()]);
        let child = TellerChild::spawn(command.stderr(Stdio::piped()));
        connect(&socket);
        child
    };
    for wait in [0, 2, 5, 10, 20] {
        let serving = begins();
        let exporting = asked(&here, &format!("export {}", of("move-1"))).spawn();
        let mut exporting = exporting.unwrap();
        exporting.stdin.take().unwrap().write_all(&key).unwrap();
        std::thread::sleep(Duration::from_millis(wait));
        // Killed, it leaves its socket, which is in nobody's way.
        serving.crash();
        let [custody, bundle] = printed(
            &exporting.wait_with_output().unwrap(),
            ["CUSTODY", "BUNDLE"],
        );
        assert_eq!(
            (&custody, &bundle["generation"]),
            (&whole, &whole["generation"])
        );
    }
    // One that ends by itself takes it away.
    let ended = begins().stop();
    assert_eq!(ended.status.code(), Some(0));
    assert!(!here.path().join("control.sock").exists());
}

/// Nobody but the teller's own user is answered, and what is asked of it by
/// its home's socket has no such job.
#[test]
fn a_move_is_refused_by_its_name_and_nothing_is_said_of_a_key() {
    let (here, there) = (Scratch::new(), Scratch::new());
    here.hold_the_vectors_keyring();
    let master = "9Su1v_r70jb2QWOUUso7jFcb-rGciKd_jxF3aHvriro";
    assert!(file(&here, "keyring.json").unwrap().contains(master));
    let key = import_key(&there);
    let private = file(&there, "import.json").unwrap();
    let private = private.rsplit('"').nth(1).unwrap().to_owned();
    assert_eq!(private.len(), 43);
    let mut said = Vec::new();
    let mut refuses = |scratch: &Scratch, args: &str, input: &[u8], why: &str| {
        let output = runs(scratch, args, input);
        refused(&output, &format!("cyfr-teller: {why}"));
        assert!(output.stdout.is_empty(), "{why}");
        said.extend(output.stderr);
    };
    let export = format!("export {}", of("move-1"));
    refuses(&here, &export, &key, "never_served: ");
    let floor = |home: &str| format!("{{\"home\":\"{home}\",\"generation\":3}}");
    std::fs::write(here.path().join("floor"), floor("ponmlkjihgfedcba")).unwrap();
    refuses(&here, &export, &key, "other_home: ");
    std::fs::write(here.path().join("floor"), floor(HOME)).unwrap();
    refuses(&here, &export, b"{}", "recipient_refused: ");
    refuses(
        &here,
        &format!("import {}", of("move-1")),
        b"{}",
        "keyring_exists: ",
    );
    refuses(
        &here,
        &format!("import-key {}", of("move-1")),
        b"",
        "keyring_exists: ",
    );
    refuses(
        &there,
        &format!("import-key {}", of("move-2")),
        b"",
        "other_transfer: ",
    );
    refuses(
        &there,
        &format!("import {}", of("move-2")),
        b"{}",
        "no_import_key: ",
    );
    refuses(
        &there,
        &format!("import {}", of("move-1")),
        b"{}",
        "bundle_unopened: ",
    );
    refuses(&there, &export, &key, "never_served: ");
    std::fs::write(here.path().join("policy.json"), "[]").unwrap();
    refuses(&here, &export, &key, "custody_unreadable: ");
    std::fs::remove_file(here.path().join("policy.json")).unwrap();

    let made = runs(&here, &export, &key);
    said.extend([&made.stdout[..], &made.stderr, &key].concat());
    let said = String::from_utf8(said).unwrap();
    assert!(said.contains("CYFR_BUNDLE="));
    for secret in [master, &private] {
        assert!(!said.contains(secret), "a key is said");
    }
}

/// What is said of a folder goes by what is there of it. The stand-in that the
/// hosting daemon's tests have in the place of this program is held to the same
/// (enterprise/internal/fakehome).
#[test]
fn each_folder_is_answered_for_as_the_vectors_have_it() {
    let vectors = prima::testkit::own_vectors("teller_transfer");
    let waits = vectors.section("import_key");
    let case = &vectors.cases("cases")[0];
    let (key, bundle) = (waits["key"].to_string(), case["bundle"].to_string());
    for answer in vectors.cases("answers") {
        for (asked, said) in answer["said"].as_object().unwrap() {
            let folder = Scratch::new();
            for name in answer["there"].as_array().unwrap() {
                let name = name.as_str().unwrap();
                let file = match name {
                    "import.json" => &waits["file"],
                    _ => &case["files"][name],
                };
                std::fs::write(folder.path().join(name), file.as_str().unwrap()).unwrap();
            }
            let output = match asked.as_str() {
                "custody" => runs(&folder, &format!("custody --home {HOME}"), b""),
                "export" => runs(&folder, &format!("export {}", of("move-1")), key.as_bytes()),
                "import_key" => runs(&folder, &format!("import-key {}", of("move-1")), b""),
                "import_key_of_another" => {
                    runs(&folder, &format!("import-key {}", of("move-2")), b"")
                }
                "import" => runs(
                    &folder,
                    &format!("import {}", of("move-1")),
                    bundle.as_bytes(),
                ),
                "import_of_another" => runs(
                    &folder,
                    &format!("import {}", of("move-2")),
                    bundle.as_bytes(),
                ),
                "serve" => teller(&folder, own_user() + 1).output().unwrap(),
                other => panic!("nothing asks {other}"),
            };
            let (why, said) = (&answer["why"], said.as_str().unwrap());
            if said == "done" {
                let words = String::from_utf8_lossy(&output.stderr);
                assert_eq!(output.status.code(), Some(0), "{why}: {asked}: {words}");
            } else {
                let words = String::from_utf8_lossy(&output.stderr);
                assert_eq!(output.status.code(), Some(78), "{why}: {asked}: {words}");
                let begins = format!("cyfr-teller: {said}: ");
                assert!(words.starts_with(&begins), "{why}: {asked}: {words}");
            }
        }
    }
}
