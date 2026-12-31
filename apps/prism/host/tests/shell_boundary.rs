// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What the packaged program grants, read from the files it is built of: on
//! any machine, whether or not one can build a window. `tests/prism-app-proof`
//! asks the program itself.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

use prism_host::commands::{
    Command, DOCUMENT_START, MAIN, SYSTEM, TRANSPORT, document_of, handlers_of,
};
use prism_host::links::SCHEME;
use serde_json::{Value, json};

fn shell(path: &str) -> PathBuf {
    let here = Path::new(env!("CARGO_MANIFEST_DIR"));
    here.join("../shell").join(path)
}

fn text(path: &Path) -> String {
    std::fs::read_to_string(path).unwrap_or_else(|why| panic!("{}: {why}", path.display()))
}

fn json_of(path: &str) -> Value {
    serde_json::from_str(&text(&shell(path))).unwrap_or_else(|why| panic!("{path}: {why}"))
}

fn toml_of(path: &Path) -> toml::Table {
    toml::from_str(&text(path)).unwrap_or_else(|why| panic!("{}: {why}", path.display()))
}

/// The names of what `folder` holds, but for what Git does not.
fn names(folder: &str) -> BTreeSet<String> {
    let entries = std::fs::read_dir(shell(folder)).unwrap();
    entries
        .map(|entry| entry.unwrap().file_name().into_string().unwrap())
        .collect()
}

/// The shell's own sources, each by its path under `src`.
fn sources() -> BTreeMap<String, String> {
    fn within(folder: &str, found: &mut BTreeMap<String, String>) {
        for name in names(folder) {
            let path = format!("{folder}/{name}");
            if shell(&path).is_dir() {
                within(&path, found);
            } else {
                let source = text(&shell(&path));
                found.insert(path["src/".len()..].to_owned(), source);
            }
        }
    }
    let mut found = BTreeMap::new();
    within("src", &mut found);
    found
}

fn set<const N: usize>(names: [&str; N]) -> BTreeSet<String> {
    names.map(str::to_owned).into()
}

/// The permission that allows `command`, as the framework names it.
fn permission(command: Command) -> String {
    format!("allow-{}", command.name().replace('_', "-"))
}

#[test]
fn each_capability_is_of_one_webview_and_its_own_commands() {
    assert_eq!(names("capabilities"), set(["main.json", "system.json"]));
    for label in [MAIN, SYSTEM] {
        let capability = json_of(&format!("capabilities/{label}.json"));
        let members: BTreeSet<String> = capability.as_object().unwrap().keys().cloned().collect();
        // It names no remote origin and no platform it is not of.
        let all = [
            "description",
            "identifier",
            "local",
            "permissions",
            "webviews",
            "windows",
        ];
        assert_eq!(members, set(all), "{label}");
        assert_eq!(capability["identifier"], label);
        assert_eq!(capability["local"], true);
        assert_eq!(
            capability["windows"],
            json!([]),
            "a window's is every WebView's in it"
        );
        assert_eq!(capability["webviews"], json!([label]));
        let own = Command::ALL.into_iter().filter(|it| it.webview() == label);
        let own: Vec<String> = own.map(permission).collect();
        let granted: Vec<&str> = capability["permissions"]
            .as_array()
            .unwrap()
            .iter()
            // One with a scope is an object, and none here has any.
            .map(|it| it.as_str().unwrap())
            .collect();
        assert_eq!(BTreeSet::from_iter(granted.clone()).len(), own.len());
        assert!(
            own.iter().all(|it| granted.contains(&it.as_str())),
            "{label}: {granted:?}"
        );
        // `core:…` and a plugin's have a colon.
        assert!(
            !granted.iter().any(|it| it.contains(':')),
            "{label}: {granted:?}"
        );
    }
}

#[test]
fn the_program_grants_what_the_two_files_say_and_nothing_beside() {
    let root = names(".");
    let configs: Vec<&String> = root.iter().filter(|it| it.starts_with("tauri.")).collect();
    assert_eq!(
        configs,
        ["tauri.conf.json"],
        "a platform's own would be merged over it"
    );
    let config = json_of("tauri.conf.json");
    let app = &config["app"];
    assert_eq!(app["withGlobalTauri"], false);
    assert_eq!(app["windows"], json!([]), "the host has every window made");
    assert_eq!(app["security"]["capabilities"], json!([MAIN, SYSTEM]));
    assert_eq!(app["security"]["assetProtocol"]["enable"], false);
    let security: BTreeSet<String> = app["security"]
        .as_object()
        .unwrap()
        .keys()
        .cloned()
        .collect();
    assert_eq!(security, set(["assetProtocol", "capabilities", "csp"]));
    // The documents are the program's own, and no server's.
    let build: BTreeSet<String> = config["build"]
        .as_object()
        .unwrap()
        .keys()
        .cloned()
        .collect();
    assert_eq!(build, set(["frontendDist"]));
    assert!(
        !config["build"]["frontendDist"]
            .as_str()
            .unwrap()
            .contains(':')
    );
    assert!(config.get("plugins").is_none());
    // A plugin's commands are Rust's to call, and are granted by no file.
    let manifest = workspace("Cargo.toml");
    let dependencies = manifest["workspace"]["dependencies"].as_table().unwrap();
    let plugins = dependencies
        .iter()
        .filter(|(name, _)| name.starts_with("tauri-plugin-"));
    let versions: Vec<&str> = plugins
        .map(|(_, it)| it["version"].as_str().unwrap())
        .collect();
    assert_eq!(versions.len(), 4);
    assert!(
        versions.iter().all(|it| it.starts_with('=')),
        "{versions:?}"
    );
}

/// A package has the system hand the app the links the host reads, and those
/// of no other scheme.
#[test]
fn a_package_registers_the_hosts_scheme() {
    let links = json_of("../package/links.json");
    let registered = json!({"plugins": {"deep-link": {"desktop": {"schemes": [SCHEME]}}}});
    assert_eq!(links, registered);
}

#[test]
fn a_document_reaches_the_host_alone() {
    let config = json_of("tauri.conf.json");
    let policy = json!({
        "default-src": "'none'",
        "script-src": "'self' 'wasm-unsafe-eval'",
        "style-src": "'self'",
        "font-src": "'self'",
        "img-src": "blob: data:",
        "worker-src": "blob:",
        "connect-src": "ipc: http://ipc.localhost",
        "frame-src": "'none'",
        "form-action": "'none'",
        "base-uri": "'none'",
    });
    assert_eq!(config["app"]["security"]["csp"], policy);
    let documents = [MAIN, SYSTEM].map(|label| document_of(label).unwrap());
    assert!(documents.iter().all(|it| names("documents").contains(*it)));
    // The system document's own is narrower, and both hold there.
    let system = text(&shell("documents").join(document_of(SYSTEM).unwrap()));
    assert!(system.contains(
        "default-src 'none'; script-src 'self'; style-src 'self'; \
         connect-src ipc: http://ipc.localhost; require-trusted-types-for 'script'"
    ));
}

#[test]
fn every_command_is_declared_and_registered() {
    let declared: Vec<&str> = Command::ALL.map(Command::name).to_vec();
    let sources = sources();
    assert_eq!(handlers_of(&sources["lib.rs"]).as_ref(), Some(&declared));
    for (file, source) in &sources {
        let is_library = file == "lib.rs";
        assert_eq!(source.contains("generate_handler!"), is_library, "{file}");
        assert_eq!(source.contains("invoke_handler"), is_library, "{file}");
        let defined = source.matches("#[tauri::command").count();
        let commands = if file == "commands.rs" {
            declared.len()
        } else {
            0
        };
        assert_eq!(defined, commands, "{file}");
        // A capability made while the program runs is in no file.
        assert!(!source.contains("add_capability"), "{file}");
    }
}

/// What the build writes of the declared commands: one file each, whose
/// permissions name that command and no other.
#[test]
fn each_permission_is_of_one_command() {
    assert_eq!(names("permissions"), set(["autogenerated"]));
    let files: BTreeSet<String> = Command::ALL
        .iter()
        .map(|command| format!("{}.toml", command.name()))
        .collect();
    assert_eq!(names("permissions/autogenerated"), files);
    for command in Command::ALL {
        let file = format!("permissions/autogenerated/{}.toml", command.name());
        let file = toml_of(&shell(&file));
        assert_eq!(
            file.keys().collect::<Vec<_>>(),
            ["permission"],
            "{command:?}"
        );
        let of = |permission: &toml::Value, list: &str| {
            let commands = permission.get("commands")?.get(list)?.as_array()?;
            Some(
                commands
                    .iter()
                    .map(|it| it.as_str().unwrap().to_owned())
                    .collect::<Vec<_>>(),
            )
        };
        let read: BTreeMap<String, _> = file["permission"]
            .as_array()
            .unwrap()
            .iter()
            .map(|it| {
                let name = it["identifier"].as_str().unwrap().to_owned();
                (name, (of(it, "allow"), of(it, "deny")))
            })
            .collect();
        let name = vec![command.name().to_owned()];
        let allow = permission(command);
        let deny = allow.replacen("allow", "deny", 1);
        let all = BTreeMap::from([
            (allow, (Some(name.clone()), None)),
            (deny, (None, Some(name))),
        ]);
        assert_eq!(read, all);
    }
}

fn workspace(path: &str) -> toml::Table {
    let here = Path::new(env!("CARGO_MANIFEST_DIR"));
    toml_of(&here.join("..").join(path))
}

/// The channel's transport command is outside the permission tables, so the
/// framework is held to the one version it was read in.
#[test]
fn the_channels_transport_is_the_pinned_one() {
    let manifest = workspace("Cargo.toml");
    let tauri = manifest["workspace"]["dependencies"]["tauri"]["version"].as_str();
    assert_eq!(tauri, Some(&*format!("={}", TRANSPORT.tauri)));
    let lock = workspace("Cargo.lock");
    let locked: Vec<&str> = lock["package"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|it| it["name"].as_str() == Some("tauri"))
        .map(|it| it["version"].as_str().unwrap())
        .collect();
    assert_eq!(locked, [TRANSPORT.tauri]);
    assert!(
        !Command::ALL
            .iter()
            .any(|it| TRANSPORT.command.contains(it.name()))
    );
}

/// What each crate is built of, on every system and on one: no list grows but
/// by a decision. The host has one crate of the home's and no window, nothing
/// but the shell has a window, and nothing but the network and the updater
/// reaches the network. The four plugins are of the framework's own.
#[test]
fn each_crate_is_built_of_what_was_reviewed() {
    let depends = |table: &toml::Table| -> BTreeSet<String> {
        let dependencies = table["dependencies"].as_table().unwrap();
        dependencies.keys().cloned().collect()
    };
    let everywhere = [
        (
            "host",
            set([
                "ed25519-dalek",
                "getrandom",
                "hpke",
                "p256",
                "prima",
                "semver",
                "serde",
                "serde_json",
                "zeroize",
            ]),
        ),
        (
            "net",
            set([
                "hyper",
                "prism-host",
                "rustls",
                "rustls-platform-verifier",
                "tokio",
                "tokio-rustls",
                "zeroize",
            ]),
        ),
        (
            "platform",
            set(["ed25519-dalek", "getrandom", "prism-host", "zeroize"]),
        ),
        (
            "shell",
            set([
                "prism-host",
                "prism-net",
                "prism-platform",
                "semver",
                "tauri",
                "tauri-plugin-dialog",
                "tauri-plugin-opener",
                "tauri-plugin-single-instance",
                "tauri-plugin-updater",
                "tokio",
                "zeroize",
            ]),
        ),
    ];
    let linux = r#"cfg(target_os = "linux")"#;
    let of_one = BTreeMap::from([
        (("platform", linux), set(["zbus"])),
        (("platform", "cfg(windows)"), set(["windows"])),
        (("shell", linux), set(["gtk"])),
    ]);
    let mut read = BTreeMap::new();
    for (name, reviewed) in &everywhere {
        let manifest = workspace(&format!("{name}/Cargo.toml"));
        assert_eq!(depends(&manifest), *reviewed, "{name}");
        let targets = manifest.get("target").and_then(toml::Value::as_table);
        for (system, table) in targets.into_iter().flatten() {
            let table = depends(table.as_table().unwrap());
            read.insert((*name, system.clone()), table);
        }
    }
    let of_one: BTreeMap<_, _> = of_one
        .into_iter()
        .map(|((name, system), reviewed)| ((name, system.to_owned()), reviewed))
        .collect();
    assert_eq!(read, of_one);
}

/// What the home's workspace holds every crate to.
#[test]
fn the_workspace_is_held_to_the_homes() {
    let (ours, home) = (workspace("Cargo.toml"), workspace("../../Cargo.toml"));
    let of = |manifest: &toml::Table, name: &str| manifest["workspace"][name].clone();
    assert_eq!(of(&ours, "lints"), of(&home, "lints"));
    assert_eq!(of(&ours, "resolver"), of(&home, "resolver"));
    for name in ["edition", "rust-version", "license", "publish"] {
        assert_eq!(
            of(&ours, "package")[name],
            of(&home, "package")[name],
            "{name}"
        );
    }
    let (ours, home) = (of(&ours, "dependencies"), of(&home, "dependencies"));
    for (name, dependency) in ours.as_table().unwrap() {
        if let Some(homes) = home.get(name)
            && dependency.get("path").is_none()
        {
            let version = |it: &toml::Value| it.get("version").unwrap_or(it).clone();
            assert_eq!(version(dependency), version(homes), "{name}");
        }
    }
}

/// The licenses are the home's, and beside them six crates of Tauri's own by
/// name, each for the one license it has.
#[test]
fn six_crates_of_tauris_are_excepted_and_no_license_is() {
    let (mut ours, mut home) = (workspace("deny.toml"), workspace("../../deny.toml"));
    let excepted = |of: &mut toml::Table| {
        let licenses = of["licenses"].as_table_mut().unwrap();
        licenses.remove("exceptions").unwrap()
    };
    let exceptions = excepted(&mut ours);
    // The home's are of what its runner is built of, and admit nothing here.
    excepted(&mut home);
    assert_eq!(
        ours, home,
        "but for the exceptions of each it is the home's"
    );
    let read: Vec<(&str, Vec<&str>)> = exceptions
        .as_array()
        .unwrap()
        .iter()
        .map(|it| {
            assert_eq!(it.as_table().unwrap().len(), 2);
            let allow = it["allow"].as_array().unwrap().iter();
            (
                it["crate"].as_str().unwrap(),
                allow.map(|it| it.as_str().unwrap()).collect(),
            )
        })
        .collect();
    let mpl = || vec!["MPL-2.0"];
    let six = [
        ("cssparser", mpl()),
        ("cssparser-macros", mpl()),
        ("dtoa-short", mpl()),
        ("option-ext", mpl()),
        ("selectors", mpl()),
        ("target-lexicon", vec!["Apache-2.0 WITH LLVM-exception"]),
    ];
    assert_eq!(read, six);
}

/// What the shell does that no headless machine can watch it do.
#[test]
fn the_shell_carries_out_what_the_host_decides() {
    let source = |file: &str| text(&shell("src").join(file));
    let (library, windows, state) = (source("lib.rs"), source("windows.rs"), source("shell.rs"));
    // A program without a window goes on until it is quit.
    assert!(library.contains("RunEvent::ExitRequested") && library.contains("prevent_exit()"));
    // Peer connections and the system's dialogs are gone before a document
    // runs, in every frame, and it can put none of them back.
    assert!(windows.contains(".initialization_script_for_all_frames(DOCUMENT_START)"));
    for (name, value) in [
        ("RTCPeerConnection", "undefined"),
        ("webkitRTCPeerConnection", "undefined"),
        ("alert", "() => undefined"),
        ("confirm", "() => false"),
        ("prompt", "() => null"),
    ] {
        assert!(
            DOCUMENT_START.contains(&format!("[\"{name}\", {value}]")),
            "{name}"
        );
    }
    assert!(DOCUMENT_START.contains("writable: false, configurable: false"));
    // Every WebView is private, and has a folder of its own where one counts.
    assert!(windows.contains(".incognito(true)"));
    let folders = windows
        .matches("#[cfg(any(target_os = \"linux\", windows))]")
        .count();
    assert_eq!(folders, 3);
    // A window is destroyed by the generation it was told, not by its label,
    // and whoever waits to be told is woken under the lock they look under.
    assert!(state.contains("told_of(window) == Some(generation)"));
    assert_eq!(state.matches("notify_all").count(), 1);
    // The release is the tree's, and never a crate's own 0.0.0.
    assert!(state.contains("env!(\"CYFR_RELEASE\")"));
    for (file, source) in sources() {
        assert!(!source.contains("CARGO_PKG_VERSION"), "{file}");
    }
    let tree = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../Cargo.toml");
    assert!(prism_host::release::declared(&text(&tree)).is_some());
}
