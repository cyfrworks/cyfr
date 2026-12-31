// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! `workspace-check lane` on whole changes (VERIFICATION §6.1's five and
//! §6.3's), each in a repository of its own whose fragments the real
//! `contracts-gen` writes and checks.

use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::OnceLock;

#[path = "lane/verdicts.rs"]
mod verdicts;

const MESSAGE: &str = r##"# SPDX-License-Identifier: Apache-2.0
family: message
owner: aqua
operations:
  message.send:
    summary: Say something.
    effect: write
    planes: [external]
    caller: any
    scope: athanor
    kernel_only: false
    replay: keyed
    reduces_authority: false
    recorded: true
    args:
      type: object
      additionalProperties: false
      required: [body]
      properties:
        body: { type: string, minLength: 1, maxLength: 40 }
    answers:
      sent: { type: object, additionalProperties: false, properties: {} }
    comes_to: { sent: done }
    words:
      title: Send
      labels: { body: Message }
"##;

/// Where `message` is written, in the order Git lists them.
const FRAGMENTS: [&str; 5] = [
    "contracts/generated/conformance/message.json",
    "crates/aqua/src/gen/message.rs",
    "crates/cyfrd/src/gen/roster/message.rs",
    "web/prism/app/src/gen/message.ts",
    "web/prism/kernel/src/gen/allow/message.ts",
];

/// Where every family is written together, for the native client.
const NATIVE: &str = "apps/prism/host/src/gen/catalog.rs";
const PRISM_ARGUMENTS: &str = "web/prism/test/generated/call-arguments.json";

fn workspace() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../..")
}

/// The generator, built beside this crate's own program.
fn contracts_gen() -> &'static Path {
    static BUILT: OnceLock<PathBuf> = OnceLock::new();
    BUILT.get_or_init(|| {
        let built = Command::new(env!("CARGO"))
            .args(["build", "--quiet", "--package", "contracts-gen"])
            .current_dir(workspace())
            .status()
            .unwrap();
        assert!(built.success());
        let program = Path::new(env!("CARGO_BIN_EXE_workspace-check"));
        program.with_file_name("contracts-gen")
    })
}

/// A repository with one family, committed on `main` with its fragments,
/// and a branch from there checked out. It is removed when its test ends.
struct Repository(PathBuf);

impl Drop for Repository {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

impl Repository {
    fn new(name: &str) -> Self {
        let folder = std::env::temp_dir().join(format!("lane-{}-{name}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let this = Self(folder);
        for path in [
            "contracts/schema/catalog.schema.json",
            "contracts/admission.json",
            "contracts/authority.json",
        ] {
            let text = std::fs::read_to_string(workspace().join(path)).unwrap();
            this.write(path, &text);
        }
        // The generator works on the tree it was built from alone.
        this.copy("contracts/gen/src");
        this.write("Cargo.toml", "[workspace]\nmembers = [\"crates/aqua\"]\n");
        this.write(
            "crates/aqua/Cargo.toml",
            "[package]\nname = \"aqua\"\n[dependencies]\nprima = \"1\"\n\
             [target.'cfg(windows)'.dependencies]\nrand = \"2\"\n",
        );
        this.write(
            "crates/aqua/src/lib.rs",
            "//! Aqua.\n\nfn seats(_: SeatCheck) {}\n\nfn other() {}\n",
        );
        this.write("contracts/catalog/message.yaml", MESSAGE);
        this.generate();
        this.git(&["init", "--quiet", "--initial-branch=main"]);
        this.commit();
        this.git(&["checkout", "--quiet", "-b", "change"]);
        this
    }

    fn write(&self, path: &str, text: &str) {
        let at = self.0.join(path);
        std::fs::create_dir_all(at.parent().unwrap()).unwrap();
        std::fs::write(at, text).unwrap();
    }

    /// The folder at `path` as this workspace has it, with every folder in it.
    fn copy(&self, path: &str) {
        for entry in std::fs::read_dir(workspace().join(path)).unwrap() {
            let entry = entry.unwrap();
            let inner = format!("{path}/{}", entry.file_name().to_str().unwrap());
            if entry.path().is_dir() {
                self.copy(&inner);
            } else {
                self.write(&inner, &std::fs::read_to_string(entry.path()).unwrap());
            }
        }
    }

    fn edit(&self, path: &str, from: &str, to: &str) {
        let text = std::fs::read_to_string(self.0.join(path)).unwrap();
        assert!(text.contains(from), "{path} does not hold {from}");
        self.write(path, &text.replace(from, to));
    }

    fn generate(&self) {
        let wrote = Command::new(contracts_gen())
            .arg("write")
            .current_dir(&self.0)
            .output()
            .unwrap();
        assert!(wrote.status.success(), "{}", stderr(&wrote));
    }

    fn git(&self, args: &[&str]) {
        let ran = Command::new("git")
            .args(["-c", "user.name=test", "-c", "user.email=test@invalid"])
            .args(args)
            .current_dir(&self.0)
            .output()
            .unwrap();
        assert!(ran.status.success(), "{}", stderr(&ran));
    }

    fn commit(&self) {
        self.git(&["add", "--all"]);
        self.git(&["commit", "--quiet", "--no-verify", "--message=x"]);
    }

    fn check(&self, args: &[&str]) -> Output {
        Command::new(env!("CARGO_BIN_EXE_workspace-check"))
            .args(args)
            .current_dir(&self.0)
            .output()
            .unwrap()
    }

    /// The lane of what differs from `main`, and why.
    fn lane(&self) -> (String, String) {
        let generator = contracts_gen().to_str().unwrap();
        let ran = self.check(&["lane", "--base", "main", "--contracts-gen", generator]);
        assert!(ran.status.success(), "{}", stderr(&ran));
        (stdout(&ran), stderr(&ran))
    }
}

fn stdout(ran: &Output) -> String {
    String::from_utf8(ran.stdout.clone()).unwrap()
}

fn stderr(ran: &Output) -> String {
    String::from_utf8(ran.stderr.clone()).unwrap()
}

#[test]
fn an_aqua_family_in_all_five_outputs_is_fast() {
    let repository = Repository::new("five");
    let catalog = "contracts/catalog/message.yaml";
    repository.edit(catalog, "Say something.", "Say something else.");
    repository.edit(catalog, "title: Send", "title: Send it");
    repository.edit(catalog, "maxLength: 40", "maxLength: 41");
    repository.generate();
    // Committed or not, a change is the same.
    let before = repository.lane();
    assert_eq!(before.0, "fast\n", "{}", before.1);
    repository.commit();
    assert_eq!(repository.lane(), before);

    // A wire bound changes both the digest and the test argument schemas.
    for path in [
        NATIVE,
        "crates/cyfrd/src/gen/catalog_digest.rs",
        PRISM_ARGUMENTS,
    ] {
        let line = format!("fast      {path}: generated, of every family\n");
        assert!(before.1.contains(&line), "{}", before.1);
    }

    // The roster and the kernel's allowlist hold names alone, which such an
    // edit leaves, so all five are named here.
    let generator = contracts_gen().to_str().unwrap();
    let mut args = vec!["lane", "--base", "main", "--contracts-gen", generator];
    args.extend(["--files", catalog]);
    args.extend(FRAGMENTS);
    let ran = repository.check(&args);
    let why = stderr(&ran);
    assert_eq!(stdout(&ran), "fast\n", "{why}");
    for path in FRAGMENTS {
        let line = format!("fast      {path}: generated, the message family, aqua's\n");
        assert!(why.contains(&line), "{why}");
    }
}

#[test]
fn a_fragment_edited_by_hand_has_no_lane() {
    for path in FRAGMENTS.into_iter().chain([NATIVE, PRISM_ARGUMENTS]) {
        let name = path.replace('/', "-");
        let repository = Repository::new(&name);
        let text = std::fs::read_to_string(repository.0.join(path)).unwrap();
        repository.write(path, &format!("{text}\n"));
        let generator = contracts_gen().to_str().unwrap();
        let ran = repository.check(&["lane", "--base", "main", "--contracts-gen", generator]);
        assert_eq!(ran.status.code(), Some(1), "{path}");
        assert_eq!(stdout(&ran), "");
        let why = stderr(&ran);
        assert!(why.contains(&format!("differs  {path}")), "{why}");
    }
    // One the catalog has no family for, where the kernel would read it.
    let repository = Repository::new("planted");
    repository.write("web/prism/kernel/src/gen/allow/vault.ts", "export {};\n");
    let generator = contracts_gen().to_str().unwrap();
    let ran = repository.check(&["lane", "--base", "main", "--contracts-gen", generator]);
    assert_eq!(ran.status.code(), Some(1));
    assert!(stderr(&ran).contains("left     web/prism/kernel/src/gen/allow/vault.ts"));
}

#[test]
fn a_changed_authority_field_is_the_fortress_lanes() {
    for (name, from, to) in [
        ("replay", "replay: keyed", "replay: never"),
        ("kernel-only", "kernel_only: false", "kernel_only: true"),
        ("scope", "scope: athanor", "scope: none"),
    ] {
        let repository = Repository::new(name);
        repository.edit("contracts/catalog/message.yaml", from, to);
        if name == "kernel-only" {
            // The tables name whatever the kernel alone sends.
            let named = r#"["channel.update", "message.send", "#;
            repository.edit("contracts/authority.json", r#"["channel.update", "#, named);
        }
        repository.generate();
        let (lane, why) = repository.lane();
        assert_eq!(lane, "fortress\n", "{why}");
        let field = from.split(':').next().unwrap();
        // The field itself is why, and not that the tables were edited.
        let line = format!("fortress  contracts: changed  operation message.send  {field}: ");
        assert!(why.contains(&line), "{why}");
    }
}

/// Aqua's own stream, whose lane says whether it waits for its reader: the
/// native host's table has it, and it is no fast change for all that.
#[test]
fn a_streams_lane_is_the_fortress_lanes() {
    let repository = Repository::new("stream-lane");
    let catalog = "contracts/catalog/message.yaml";
    let stream = r##"streams:
  message.typing:
    summary: What is being typed.
    subject: { type: object, additionalProperties: false }
    item: { $ref: "#/$defs/Typed" }
    lane: interactive
    kind: delta
    replay_window: { items: 0 }
    planes: [external]
    caller: person
    scope: athanor
    kernel_only: false
$defs:
  Typed: { type: string, minLength: 1, maxLength: 60 }
"##;
    repository.write(catalog, &format!("{MESSAGE}{stream}"));
    repository.generate();
    repository.commit();
    repository.git(&["branch", "-f", "main", "HEAD"]);

    repository.edit(catalog, "lane: interactive", "lane: system");
    repository.generate();
    let (lane, why) = repository.lane();
    assert_eq!(lane, "fortress\n", "{why}");
    let line = "fortress  contracts: changed  stream message.typing  lane: interactive -> system\n";
    assert!(why.contains(line), "{why}");
    // The table that has it is not why.
    let table = format!("fast      {NATIVE}: generated, of every family\n");
    assert!(why.contains(&table), "{why}");

    repository.edit(catalog, "lane: system", "lane: interactive");
    repository.edit(catalog, "What is being typed.", "What is typed.");
    repository.generate();
    let (lane, why) = repository.lane();
    assert_eq!(lane, "fast\n", "{why}");
}

#[test]
fn a_new_family_is_the_fortress_lanes() {
    let repository = Repository::new("new-family");
    // No chat's ceiling names it, so it is its person's own.
    let note = MESSAGE
        .replace("message", "note")
        .replace("caller: any", "caller: person");
    repository.write("contracts/catalog/note.yaml", &note);
    repository.generate();
    let (lane, why) = repository.lane();
    assert_eq!(lane, "fortress\n", "{why}");
    assert!(
        why.contains("contracts: added    operation note.send"),
        "{why}"
    );
}

#[test]
fn an_unknown_path_is_the_fortress_lanes() {
    let repository = Repository::new("unknown");
    // Git does not track it yet, and it is part of the change all the same.
    repository.write("somewhere/new.txt", "x");
    let (lane, why) = repository.lane();
    assert_eq!(lane, "fortress\n");
    assert_eq!(why, "fortress  somewhere/new.txt: not a fast path\n");
}

#[test]
fn an_edit_of_aqua_is_fast_until_it_reaches_for_more() {
    let lib = "crates/aqua/src/lib.rs";
    let manifest = "crates/aqua/Cargo.toml";
    for (name, path, from, to, expected) in [
        ("edit", lib, "fn other", "fn another", "fast\n"),
        ("less", lib, "fn seats(_: SeatCheck) {}", "", "fast\n"),
        // As many uses as before, and one of them new.
        (
            "swap",
            lib,
            "fn seats(_: SeatCheck) {}\n\nfn other() {}",
            "\nfn other(_: SeatCheck) {}",
            "fortress\n",
        ),
        (
            "seat",
            lib,
            "//! Aqua.",
            "fn more(_: SeatCheck) {}",
            "fortress\n",
        ),
        (
            "secret",
            lib,
            "//! Aqua.",
            "fn x() { y.expose_secret() }",
            "fortress\n",
        ),
        (
            "card",
            lib,
            "//! Aqua.",
            "use sanctum::CardKind;",
            "fortress\n",
        ),
        (
            "call-seat",
            lib,
            "//! Aqua.",
            "fn f() { call.seat(tx, thread) }",
            "fortress\n",
        ),
        (
            "raw-seat",
            lib,
            "//! Aqua.",
            "fn f() { caller .\n    r#seat (tx, thread) }",
            "fortress\n",
        ),
        (
            "seat-count",
            lib,
            "//! Aqua.",
            "fn f() { thread.seat_count() }",
            "fast\n",
        ),
        (
            "line-kind",
            lib,
            "//! Aqua.",
            "use prima::r#LineKind;",
            "fortress\n",
        ),
        (
            "feature-table",
            manifest,
            "name = \"aqua\"",
            "name = \"aqua\"\n[features]\ndefault = [\"extra\"]\nextra = []",
            "fortress\n",
        ),
        (
            "about",
            manifest,
            "name = \"aqua\"",
            "name = \"aqua\"\nversion = \"2\"",
            "fast\n",
        ),
        (
            "dependency",
            manifest,
            "prima = \"1\"",
            "prima = \"1\"\nrand = \"1\"",
            "fortress\n",
        ),
        (
            "features",
            manifest,
            "\"1\"",
            "{ version = \"1\", features = [\"x\"] }",
            "fortress\n",
        ),
        // One it had, for a platform it was not for, and then for all.
        (
            "platform",
            manifest,
            "cfg(windows)",
            "cfg(unix)",
            "fortress\n",
        ),
        (
            "every platform",
            manifest,
            "prima = \"1\"",
            "prima = \"1\"\nrand = \"2\"",
            "fortress\n",
        ),
        ("fewer", manifest, "prima = \"1\"", "", "fast\n"),
    ] {
        let repository = Repository::new(name);
        repository.edit(path, from, to);
        let (lane, why) = repository.lane();
        assert_eq!(lane, expected, "{name}: {why}");
    }
}

#[test]
fn seat_tokens_promote_a_change_to_fortress() {
    let file = "crates/aqua/src/lib.rs";
    for (name, source, lane) in [
        (
            "qualified-seat",
            "fn f() { Admitted::seat(tx) }",
            "fortress\n",
        ),
        ("seat-function", "fn f() { other::seat(tx); }", "fortress\n"),
        (
            "seat-execution",
            "fn f() { call.seat_execution(tx); }",
            "fortress\n",
        ),
        (
            "commented-seat",
            "fn f() { call . /* checked here */ seat(tx); }",
            "fortress\n",
        ),
        (
            "macro-seat",
            "macro_rules! check { () => { seat(tx) } }",
            "fortress\n",
        ),
        ("seat-in-comment", "// Admitted::seat(tx);", "fast\n"),
        (
            "seat-in-string",
            "const EXAMPLE: &str = \"call.seat(tx)\";",
            "fast\n",
        ),
    ] {
        let repository = Repository::new(name);
        repository.write(file, source);
        let (actual, why) = repository.lane();
        assert_eq!(actual, lane, "{name}: {why}");
    }
}

#[test]
fn changing_only_the_qualifier_of_a_seat_call_is_fortress() {
    let repository = Repository::new("seat-qualifier");
    let file = "crates/aqua/src/lib.rs";
    repository.write(file, "fn f() {\n    let check =\n        seat(tx);\n}\n");
    repository.commit();
    repository.git(&["branch", "-f", "main", "HEAD"]);
    repository.edit(
        file,
        "let check =\n",
        "let check = call. // check the caller\n",
    );
    let (lane, why) = repository.lane();
    assert_eq!(lane, "fortress\n", "{why}");
}

#[test]
fn custom_build_script_selection_and_content_are_fortress() {
    let repository = Repository::new("custom-build");
    let manifest = "crates/aqua/Cargo.toml";
    let file = "crates/aqua/tools/prepare.rs";
    repository.write(file, "fn main() {}\n");
    repository.commit();
    repository.git(&["branch", "-f", "main", "HEAD"]);
    repository.edit(
        manifest,
        "name = \"aqua\"",
        "name = \"aqua\"\nbuild = \"tools/prepare.rs\"",
    );
    let (lane, why) = repository.lane();
    assert_eq!(lane, "fortress\n", "{why}");
    assert!(why.contains("the Cargo build script changed"), "{why}");

    repository.commit();
    repository.git(&["branch", "-f", "main", "HEAD"]);
    repository.write(
        file,
        "fn main() { println!(\"cargo::rerun-if-changed=prepare.rs\"); }\n",
    );
    let (lane, why) = repository.lane();
    assert_eq!(lane, "fortress\n", "{why}");
    assert!(why.contains(&format!("{file}: a build script")), "{why}");
    std::fs::remove_file(repository.0.join(file)).unwrap();
    assert_eq!(repository.lane().0, "fortress\n");
}

#[test]
fn a_change_is_from_where_the_branch_left() {
    let repository = Repository::new("left");
    repository.edit("crates/aqua/src/lib.rs", "Aqua.", "Your Aqua.");
    repository.commit();
    repository.git(&["checkout", "--quiet", "main"]);
    repository.write("crates/sanctum/src/gate.rs", "");
    repository.commit();
    repository.git(&["checkout", "--quiet", "change"]);
    assert_eq!(repository.lane().0, "fast\n");
}

#[test]
fn a_contract_of_the_fortress_lane_runs_every_reader_of_the_wires() {
    const READERS: &str = "suites=account codex harness keeper prism-kernel prism-native runner";
    let generator = contracts_gen().to_str().unwrap();
    let suites = |repository: &Repository, more: &[&str]| {
        let mut args = vec!["affected", "--base", "main", "--contracts-gen", generator];
        args.extend(more);
        let ran = repository.check(&args);
        assert!(ran.status.success(), "{}", stderr(&ran));
        stdout(&ran).lines().last().unwrap().to_owned()
    };
    let repository = Repository::new("contracts");
    // The family of another owner, which the generator has no part in here.
    let vault = MESSAGE
        .replace("message", "vault")
        .replace("owner: aqua", "owner: sanctum");
    repository.write("contracts/catalog/vault.yaml", &vault);
    for path in [
        "contracts/schema/catalog.schema.json",
        "contracts/catalog/vault.yaml",
        "contracts/catalog/unknown.yaml",
        "contracts/generated/conformance/vault.json",
        "contracts/vectors/rejection.json",
        "contracts/vectors/catalog_digest.json",
        "contracts/vectors/host_bridge.json",
        "contracts/vectors/native_sign_in.json",
        "contracts/vectors/oauth_return.json",
        "contracts/vectors/sync_wire.json",
        "contracts/vectors/system_port.json",
        "contracts/gen/src/main.rs",
        "contracts/admission.json",
    ] {
        // The card proof checks requestability across every catalog family,
        // and the teller proof also exercises vault operations directly.
        let expected = match path {
            "contracts/catalog/vault.yaml" => {
                "suites=account card codex harness keeper prism-kernel prism-native runner teller"
            }
            "contracts/catalog/unknown.yaml" => {
                "suites=account card codex harness keeper prism-kernel prism-native runner"
            }
            _ => READERS,
        };
        assert_eq!(suites(&repository, &["--files", path]), expected, "{path}");
    }

    // Aqua's own, until it changes who may do what.
    let repository = Repository::new("contracts-of-aqua");
    let catalog = "contracts/catalog/message.yaml";
    repository.edit(catalog, "Say something.", "Say something else.");
    repository.generate();
    assert_eq!(
        suites(&repository, &[]),
        "suites=card prism-app prism-native prism-rings"
    );
    repository.edit(catalog, "replay: keyed", "replay: never");
    repository.generate();
    assert_eq!(
        suites(&repository, &[]),
        "suites=account card codex desktop harness homes keeper prism-app prism-kernel prism-native prism-rings runner update"
    );
}

#[test]
fn files_can_be_named_and_nothing_is_no_change() {
    let repository = Repository::new("named");
    let generator = contracts_gen().to_str().unwrap();
    let lane = |args: &[&str]| {
        let mut all = vec!["lane", "--contracts-gen", generator];
        all.extend(args);
        repository.check(&all)
    };
    let catalog = "contracts/catalog/message.yaml";
    assert_eq!(
        stdout(&lane(&["--base", "main", "--files", catalog])),
        "fast\n"
    );
    // Beside the repository: in it, the list would be a changed file.
    let listed = repository.0.with_extension("paths");
    std::fs::write(&listed, format!("{catalog}\0seed/aqua/a b.md\0")).unwrap();
    let named = listed.to_str().unwrap();
    let from = lane(&["--base", "main", "--files-from", named]);
    assert_eq!(stdout(&from), "fast\n", "{}", stderr(&from));
    assert!(stderr(&from).contains("seed/aqua/a b.md: a fast path"));
    // Nothing says what the catalog was.
    assert_eq!(stdout(&lane(&["--files", catalog])), "fortress\n");
    assert_eq!(stdout(&lane(&["--files", NATIVE])), "fortress\n");
    assert_eq!(stdout(&lane(&["--files", "seed/aqua/aqua.md"])), "fast\n");
    for args in [
        &["--base", "main"][..],
        &["--files"],
        &["--files", "crates/aqua/../sanctum/src/gate.rs"],
        &["--base", "no-such-branch"],
    ] {
        let ran = lane(args);
        assert_eq!(ran.status.code(), Some(1), "{args:?}");
        assert_eq!(stdout(&ran), "");
    }
    assert_eq!(lane(&[]).status.code(), Some(64));
    let both = lane(&["--files-from", named, "--files", catalog]);
    assert_eq!(both.status.code(), Some(64));
    std::fs::remove_file(&listed).unwrap();
}

#[test]
fn a_branch_that_leaves_every_file_as_it_was_is_fast_and_needs_nothing() {
    let repository = Repository::new("nothing");
    let generator = contracts_gen().to_str().unwrap();
    let ask =
        |check: &str| repository.check(&[check, "--base", "main", "--contracts-gen", generator]);
    // Nothing is committed since, so nothing was compared.
    for check in ["lane", "affected"] {
        let ran = ask(check);
        assert_eq!(ran.status.code(), Some(1), "{check}");
        assert!(stderr(&ran).contains("nothing is changed"));
    }
    let lib = "crates/aqua/src/lib.rs";
    repository.edit(lib, "Aqua.", "Your Aqua.");
    repository.commit();
    repository.edit(lib, "Your Aqua.", "Aqua.");
    repository.commit();
    let (lane, why) = repository.lane();
    assert_eq!(lane, "fast\n");
    assert!(
        why.starts_with("fast      the change: it leaves every file as it was\n"),
        "{why}"
    );
    assert_eq!(stdout(&ask("affected")), "changed=\npackages=\nsuites=\n");
    // One that is not committed yet is a change like any other.
    repository.write("somewhere/new.txt", "x");
    assert_eq!(repository.lane().0, "fortress\n");
}
