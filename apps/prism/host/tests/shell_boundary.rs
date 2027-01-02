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
use prism_host::links::HOME_SCHEME;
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
    let documents = "../../../web/prism/native";
    assert_eq!(config["build"]["frontendDist"], documents);
    // Of the plugins one reads the configuration: the updater, and of that
    // only whose signature it takes, where from, and how it installs.
    let members = |of: Option<&Value>| -> BTreeSet<String> {
        let members = of.and_then(Value::as_object).into_iter().flatten();
        members.map(|(name, _)| name.clone()).collect()
    };
    assert!(members(config.get("plugins")).is_subset(&set(["updater"])));
    let updater = members(config.pointer("/plugins/updater"));
    let may = ["endpoints", "pubkey", "requireSignedVersion", "windows"];
    assert!(updater.is_subset(&set(may)), "{updater:?}");
}

/// Every package has the system hand the app a CYFR's links. Where what comes
/// back from the browser comes so too, `package/links.sh` puts the app's own
/// before them, which the check of each such package looks for. On a Mac it comes
/// to the session that opened it, and by no scheme that is the system's to hand
/// on.
#[test]
fn a_package_registers_the_links_of_a_home() {
    let registered =
        |schemes: &[&str]| json!({"plugins": {"deep-link": {"desktop": {"schemes": schemes}}}});
    let links = json_of("../package/links.json");
    assert_eq!(links, registered(&[HOME_SCHEME]));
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
    // The system document's own is narrower, and both hold there.
    let system = document_of(SYSTEM).unwrap();
    let system = text(&shell("../../../web/prism/kernel/static").join(system));
    assert!(system.contains(
        "default-src 'none'; script-src 'self'; style-src 'self'; font-src 'self'; \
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

/// Every crate of the workspace, and all that each is built of on every system
/// and on one, its build script among it: no list grows but by a decision. A
/// dependency is spelled by its name, each feature it is asked for, and the
/// name it goes by in its place, where it has one. The host has one crate of
/// the home's and no window, nothing but the shell has a window, and nothing
/// but the network and the updater reaches the network.
#[test]
fn each_crate_is_built_of_what_was_reviewed() {
    const LINUX: &str = r#"cfg(target_os = "linux")"#;
    let reviewed: [(&str, &str, &str, &[&str]); 9] = [
        (
            "host",
            "dependencies",
            "",
            &[
                "ed25519-dalek +zeroize",
                "getrandom",
                "p256 +ecdsa",
                "prima +default +websocket",
                "semver +std",
                "serde +default +derive",
                "serde_json +default +raw_value",
                "zeroize +alloc",
            ],
        ),
        (
            "net",
            "dependencies",
            "",
            &[
                "hyper +client +http1 +http2",
                "prism-host +default",
                "rustls +prefer-post-quantum +std +tls12",
                "rustls-platform-verifier",
                "tokio +io-util +macros +net +process +rt +sync +time",
                "tokio-rustls +aws_lc_rs +tls12",
                "zeroize +alloc",
            ],
        ),
        (
            "platform",
            "dependencies",
            "",
            &["prism-host +default", "zeroize +alloc"],
        ),
        (
            "platform",
            "dependencies",
            LINUX,
            &[
                "aes +zeroize",
                "cbc +block-padding +zeroize",
                "crypto-bigint",
                "hkdf",
                "rustix +fs +process +std",
                "sha2",
                "zbus +blocking-api +tokio",
            ],
        ),
        (
            "platform",
            "dependencies",
            "cfg(windows)",
            &[
                "webview2-com",
                "windows +Data_Xml_Dom +Security_Credentials_UI \
                 +UI_Notifications +Win32_Security_Cryptography \
                 +Win32_Storage_FileSystem \
                 +Win32_System_Com \
                 +Win32_System_DataExchange +Win32_System_JobObjects \
                 +Win32_System_Memory +Win32_System_Ole \
                 +Win32_System_Power +Win32_System_RemoteDesktop \
                 +Win32_System_Threading \
                 +Win32_System_TpmBaseServices +Win32_System_Variant \
                 +Win32_System_WinRT +Win32_UI_Accessibility \
                 +Win32_UI_Input +Win32_UI_Input_KeyboardAndMouse \
                 +Win32_UI_Shell +Win32_UI_WindowsAndMessaging +std",
                "windows-future +std",
            ],
        ),
        (
            "shell",
            "dependencies",
            "",
            &[
                "prism-host +default",
                "prism-net +default",
                "prism-platform +default",
                "reqwest +rustls-no-provider",
                "semver +std",
                "serde_json +default +raw_value",
                "tauri +common-controls-v6 +wry",
                "tauri-plugin-dialog +gtk3",
                "tauri-plugin-opener",
                "tauri-plugin-single-instance",
                "tauri-plugin-updater",
                "tokio +sync +time",
                "zeroize +alloc",
            ],
        ),
        (
            "shell",
            "dependencies",
            LINUX,
            &["gtk", "tauri-runtime-wry"],
        ),
        // Its picture beside the clock, by which the app is seen while its window is
        // closed. Linux has one over the bus it has already, and a Mac has the Dock.
        (
            "shell",
            "dependencies",
            "cfg(windows)",
            &["tauri +common-controls-v6 +tray-icon +wry"],
        ),
        (
            "shell",
            "build-dependencies",
            "",
            &[
                "prism-host +default",
                "tauri-build",
                "toml +parse +serde +std",
            ],
        ),
    ];
    let manifest = workspace("Cargo.toml");
    let shared = manifest["workspace"]["dependencies"].as_table().unwrap();
    let features = |of: Option<&toml::Value>| -> Vec<String> {
        let named = of.and_then(|it| it.get("features"));
        let named = named.and_then(toml::Value::as_array).into_iter().flatten();
        named.map(|it| it.as_str().unwrap().to_owned()).collect()
    };
    let spelled = |(name, own): (&String, &toml::Value)| {
        let said = [Some(own), shared.get(name)];
        let is_off = |it: &toml::Value| {
            it.get("default-features").and_then(toml::Value::as_bool) == Some(false)
        };
        let mut on: BTreeSet<String> = said.into_iter().flat_map(features).collect();
        if !said.into_iter().flatten().any(is_off) {
            on.insert("default".to_owned());
        }
        let on: String = on.iter().map(|it| format!(" +{it}")).collect();
        let other = said.into_iter().flatten().find_map(|it| it.get("package"));
        let other = other.map_or(String::new(), |it| format!(" is {it:?}"));
        format!("{name}{on}{other}")
    };
    let members: Vec<&str> = manifest["workspace"]["members"]
        .as_array()
        .unwrap()
        .iter()
        .map(|it| it.as_str().unwrap())
        .collect();
    assert_eq!(members, ["host", "net", "platform", "shell"]);
    let mut read = BTreeMap::new();
    for member in members {
        let manifest = workspace(&format!("{member}/Cargo.toml"));
        let systems = manifest.get("target").and_then(toml::Value::as_table);
        let systems = systems.into_iter().flatten();
        let systems = systems.map(|(system, of)| (&**system, of.as_table().unwrap()));
        for (system, of) in [("", &manifest)].into_iter().chain(systems) {
            for kind in ["dependencies", "build-dependencies"] {
                if let Some(table) = of.get(kind).and_then(toml::Value::as_table) {
                    let listed: Vec<String> = table.iter().map(spelled).collect();
                    let at = (member.to_owned(), kind, system.to_owned());
                    read.insert(at, listed);
                }
            }
        }
    }
    let reviewed: BTreeMap<_, Vec<String>> = reviewed
        .into_iter()
        .map(|(member, kind, system, listed)| {
            let listed = listed.iter().map(|it| (*it).to_owned()).collect();
            ((member.to_owned(), kind, system.to_owned()), listed)
        })
        .collect();
    assert_eq!(read, reviewed);
}

fn packages() -> Vec<toml::Value> {
    let lock = workspace("Cargo.lock");
    lock["package"].as_array().unwrap().clone()
}

/// The plugins of the framework's that are linked, `fs` by `dialog` and never
/// registered. A plugin's commands are Rust's to call, and are granted by no
/// file.
#[test]
fn the_plugins_are_four_and_what_one_of_them_brings() {
    let linked: BTreeSet<String> = packages()
        .iter()
        .map(|it| it["name"].as_str().unwrap().to_owned())
        .filter(|name| name.starts_with("tauri-plugin-"))
        .collect();
    let own = ["dialog", "opener", "single-instance", "updater"];
    let named = |of: &str| format!("tauri-plugin-{of}");
    let mut all: BTreeSet<String> = own.map(named).into();
    all.insert(named("fs"));
    assert_eq!(linked, all);
    let manifest = workspace("Cargo.toml");
    let dependencies = manifest["workspace"]["dependencies"].as_table().unwrap();
    for plugin in own.map(named) {
        let version = dependencies[&plugin]["version"].as_str().unwrap();
        assert!(version.starts_with('='), "{plugin} {version}");
    }
    for (file, source) in sources() {
        assert!(!source.contains("tauri_plugin_fs"), "{file}");
        // So made, it would have a script of its own in both documents.
        assert!(!source.contains("tauri_plugin_opener::init"), "{file}");
    }
}

/// One library does all of the program's cryptography for TLS, and it is the
/// home's: of the other that `rustls` can have, only what checks certificates
/// names it, as one that nothing here asks for.
#[test]
fn one_library_speaks_tls() {
    let packages = packages();
    let naming = |dependency: &str| -> Vec<String> {
        let names = |it: &&toml::Value| {
            let listed = it.get("dependencies").and_then(toml::Value::as_array);
            listed.into_iter().flatten().any(|of| {
                let of = of.as_str().unwrap();
                of.split(' ').next() == Some(dependency)
            })
        };
        let named = packages.iter().filter(names);
        named
            .map(|it| it["name"].as_str().unwrap().to_owned())
            .collect()
    };
    assert_eq!(naming("ring"), ["rustls-webpki"]);
    assert!(naming("aws-lc-rs").contains(&"rustls".to_owned()));
    assert!(naming("native-tls").is_empty());
    // It is provided before anything can have asked for one.
    let library = &sources()["lib.rs"];
    let run = library.split("pub fn run() {").nth(1).unwrap();
    assert!(run.trim_start().starts_with("prism_net::provide();"));
}

/// To take the front where Windows refuses it, the framework presses a key in the
/// program that has it. So on Windows no window is given the focus by it, neither as
/// it is made nor later: `prism_platform::front` asks the system alone.
#[test]
fn the_framework_gives_no_window_the_focus_on_windows() {
    let mut found = 0;
    for (name, source) in sources() {
        let lines: Vec<&str> = source.lines().map(str::trim).collect();
        for (before, line) in lines.iter().zip(&lines[1..]) {
            if line.contains("set_focus(") {
                assert_eq!(*before, "#[cfg(not(windows))]", "{name}: {line}");
                found += 1;
            }
            if line.contains(".focused(") {
                assert!(line.contains("&& !cfg!(windows)"), "{name}: {line}");
                found += 1;
            }
        }
    }
    // A window as it is made, its page then, and a window that is to have it.
    assert_eq!(found, 3);
}

/// Whatever makes a window, has it go, or has it seen or not, is in the one file where
/// that takes a turn of the thread that has the windows (`windows/turns.rs`). A list
/// that a page has open is none of them.
#[test]
fn no_window_is_touched_beside_its_turn() {
    const TOUCHES: [&str; 7] = [
        "WebviewWindowBuilder::new(",
        ".destroy()",
        ".hide()",
        ".show()",
        ".minimize()",
        ".unminimize()",
        ".request_user_attention(",
    ];
    let mut found = [0; TOUCHES.len()];
    for (name, source) in sources() {
        for (touches, found) in TOUCHES.iter().zip(&mut found) {
            let times = source.matches(touches).count();
            let is_a_list = name == "popups.rs" && *touches == ".hide()";
            let may = name == "windows.rs" || is_a_list;
            assert!(times == 0 || may, "{name}: {touches}");
            *found += times;
        }
    }
    assert!(!found.contains(&0), "{found:?}");
}

/// Whoever quits has the host end all that the system asks them, before any answer to
/// that counts. So every press to quit is the host's to hear, and the shell ends the
/// program by what the host says of it, or where no window can be had.
#[test]
fn nobody_quits_past_the_host() {
    let mut found = Vec::new();
    for (name, source) in sources() {
        let is_one = |line: &&str| {
            [".quit(", "::quit(", ".exit("]
                .iter()
                .any(|it| line.contains(it))
        };
        let ends = source.lines().filter(is_one);
        found.extend(ends.map(|it| format!("{name}: {}", it.trim())));
    }
    let all = [
        "sandbox.rs: page.state::<Shell>().quit(1);",
        // What all of them come to.
        "shell.rs: app.exit(code);",
        // For the one that is in its place now.
        "shell.rs: self.quit(0);",
        "shell.rs: dialog::says(&self.app, &why, |shell| shell.quit(1));",
        "shell.rs: Act::Quit { failed: false } => self.quit(0),",
    ];
    assert_eq!(found, all);
}

/// Unsafe code is denied in the one crate that may have some, so each place
/// says so for itself: no file lets all that is in it have some.
#[test]
fn no_file_allows_itself_unsafe_code() {
    fn within(folder: &Path) {
        for entry in std::fs::read_dir(folder).unwrap() {
            let path = entry.unwrap().path();
            if path.is_dir() {
                within(&path);
            } else if path.extension().is_some_and(|it| it == "rs") {
                let source = text(&path);
                for whole in ["#![allow", "#![expect", "#![warn"] {
                    assert!(!source.contains(whole), "{}: {whole}", path.display());
                }
            }
        }
    }
    within(&shell("../platform/src"));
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
    for (of, name, value) in [
        ("globalThis", "RTCPeerConnection", "undefined"),
        ("globalThis", "webkitRTCPeerConnection", "undefined"),
        ("globalThis", "alert", "() => undefined"),
        ("globalThis", "confirm", "() => false"),
        ("globalThis", "prompt", "() => null"),
        ("globalThis", "print", "() => undefined"),
        ("Document.prototype", "execCommand", "() => false"),
        ("globalThis", "EyeDropper", "undefined"),
        ("globalThis", "PresentationRequest", "undefined"),
        ("globalThis", "documentPictureInPicture", "undefined"),
        ("globalThis", "showDirectoryPicker", "undefined"),
        ("globalThis", "showOpenFilePicker", "undefined"),
        ("globalThis", "showSaveFilePicker", "undefined"),
        ("HTMLInputElement.prototype", "showPicker", "undefined"),
        ("HTMLSelectElement.prototype", "showPicker", "undefined"),
        ("Element.prototype", "requestFullscreen", "undefined"),
        ("Element.prototype", "requestPointerLock", "undefined"),
        ("Element.prototype", "webkitRequestFullScreen", "undefined"),
        ("Element.prototype", "webkitRequestFullscreen", "undefined"),
        ("HTMLMediaElement.prototype", "remote", "undefined"),
        (
            "HTMLMediaElement.prototype",
            "webkitShowPlaybackTargetPicker",
            "undefined",
        ),
        (
            "HTMLVideoElement.prototype",
            "requestPictureInPicture",
            "undefined",
        ),
        (
            "HTMLVideoElement.prototype",
            "webkitEnterFullScreen",
            "undefined",
        ),
        (
            "HTMLVideoElement.prototype",
            "webkitEnterFullscreen",
            "undefined",
        ),
        (
            "HTMLVideoElement.prototype",
            "webkitSetPresentationMode",
            "undefined",
        ),
        ("Navigator.prototype", "bluetooth", "undefined"),
        ("Navigator.prototype", "clipboard", "undefined"),
        ("Navigator.prototype", "credentials", "undefined"),
        ("Navigator.prototype", "hid", "undefined"),
        ("Navigator.prototype", "mediaDevices", "undefined"),
        ("Navigator.prototype", "serial", "undefined"),
        ("Navigator.prototype", "share", "undefined"),
        ("Navigator.prototype", "usb", "undefined"),
    ] {
        assert!(
            DOCUMENT_START.contains(&format!("[{of}, \"{name}\", {value}]")),
            "{name}"
        );
    }
    assert!(DOCUMENT_START.contains("writable: false, configurable: false"));
    assert!(DOCUMENT_START.contains("addEventListener(\"contextmenu\""));
    // What an engine asks leave for is refused in both, and nobody is asked.
    assert!(windows.contains(".on_permission_request(|_, _| PermissionResponse::Deny)"));
    // Each engine is told before the page is left open. What of it shows on a
    // Mac or on Windows, `shell/tests/wall` tries there.
    assert!(windows.contains("let is_told = refuse::every_window(&window);"));
    let platform = |file: &str| text(&shell("../platform").join(file));
    for (told, words) in [
        (
            source("refuse.rs"),
            &[
                "\"enter-fullscreen\"",
                "\"print\"",
                "\"run-color-chooser\"",
                "\"run-file-chooser\"",
                "\"script-dialog\"",
            ][..],
        ),
        (
            platform("swift/Refuse.swift"),
            &[
                "\"LinkDNSPrefetchEnabled\"",
                "isElementFullscreenEnabled = false",
                "false, forKey: \"allowsPictureInPictureMediaPlayback\"",
            ],
        ),
        (platform("src/linux/refuse.rs"), &["c\"LinkDNSPrefetch\""]),
        (
            platform("src/windows/refuse.rs"),
            &[
                "SetAreDefaultScriptDialogsEnabled(false)",
                "wait_with_pump(told?)??",
            ],
        ),
        (windows.clone(), &[".proxy_url("]),
    ] {
        assert!(words.iter().all(|it| told.contains(it)), "{words:?}");
    }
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
        // Registered, each of these has a script of its own in every document.
        assert!(!source.contains("tauri_plugin_opener::init"), "{file}");
        assert!(!source.contains("tauri_plugin_opener::Builder"), "{file}");
        assert!(!source.contains("plugin(tauri_plugin_dialog"), "{file}");
    }
    let tree = toml_of(&Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../Cargo.toml"));
    let version = tree["workspace"]["package"]["version"].as_str().unwrap();
    assert!(prism_host::release::named(version).is_some());
}
