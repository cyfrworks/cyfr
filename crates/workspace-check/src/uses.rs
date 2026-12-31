// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What only some of the source may do, and what a crate of pure rules does
//! nowhere (VERIFICATION §5): begin a task, read a secret as it is, say by
//! which way a connection came.

use std::collections::BTreeSet;

use crate::manifest::Workspace;
use crate::posture;
use crate::source::{self, Source};

/// Any of `words`, or pairs of them, is said in the files of `places` alone,
/// each a path or, with a slash at its end, a folder.
struct Rule {
    words: &'static [&'static str],
    what: &'static str,
    places: &'static [&'static str],
}

const RULES: &[Rule] = &[
    // cyfr-host §4.3. The home's tasks are its Scope's, but for the thread
    // that keeps its lease; Arca's threads are the ones that hold its file;
    // and the teller and the runner are each a process of its own, which Scope
    // is no part of: what the runner starts ends with it, or with the attempt
    // that holds it.
    // contracts-gen's stand-in for a home is for tests: no release has it
    // (ARCHITECTURE §2.2), and it is exempted by a stated decision.
    Rule {
        words: &[
            "spawn",
            "spawn_blocking",
            "spawn_local",
            "spawn_scoped",
            "JoinSet",
            "block_in_place",
        ],
        what: "begins a task outside of a Scope",
        places: &[
            "crates/cyfrd/src/scope.rs",
            "crates/cyfrd/src/serve.rs",
            "crates/arca/src/",
            "crates/teller/src/",
            "apps/locus/runner/src/",
            "contracts/gen/src/stub_home/",
        ],
    },
    // Prima has the codecs a key goes through, and the teller is where a
    // credential is plain. Beside them: the description's own secrets, the
    // setup link its operator is told once, a cookie that is written, and
    // what a session's and a pairing's are known by, which is a digest.
    Rule {
        words: &["expose_secret"],
        what: "reads a secret as it is",
        places: &[
            "crates/prima/src/",
            "crates/teller/src/",
            "crates/cyfrd/src/admin.rs",
            "crates/cyfrd/src/description.rs",
            "crates/emissary/src/site.rs",
            "crates/sanctum/src/people.rs",
            "crates/sanctum/src/channels.rs",
        ],
    },
    // cyfr-host §4.5: whoever accepted a connection says which way it came.
    Rule {
        words: &["AcceptedIngress::seal"],
        what: "says by which way a connection came",
        places: &["crates/cyfrd/src/listen.rs"],
    },
];

/// Crates of rules alone, which are tested with nothing under them: no
/// clock, no file, no socket, no environment and nothing they print
/// (VERIFICATION §4.1).
const PURE: [&str; 2] = ["prima", "aqua-core"];
const PRINTS: [&str; 5] = ["dbg", "eprint", "eprintln", "print", "println"];
const IMPURE: [&str; 14] = [
    "SystemTime",
    "Instant",
    "File",
    "TcpListener",
    "TcpStream",
    "UdpSocket",
    "UnixListener",
    "UnixStream",
    "std::env",
    "std::fs",
    "std::process",
    "io::stderr",
    "io::stdin",
    "io::stdout",
];

fn says(source: &Source, word: &str) -> bool {
    source.words.contains(word) || source.pairs.contains(word)
}

/// A line for each file that does what it may not.
pub fn broken(workspace: &Workspace) -> Result<Vec<String>, String> {
    let mut broken = Vec::new();
    for member in &workspace.members {
        let mut roots = posture::roots(&workspace.root, member)?;
        roots.extend(posture::build_script(&workspace.root, member)?);
        let sources = source::of(&workspace.root, &roots)?;
        // It spells every word there is a rule for.
        if member.name == "workspace-check" {
            continue;
        }
        for source in sources {
            let path = &source.path;
            for rule in RULES {
                let is_there = |place: &&str| {
                    path == place || place.ends_with('/') && path.starts_with(*place)
                };
                if rule.places.iter().any(is_there) {
                    continue;
                }
                let said = rule.words.iter().filter(|word| says(&source, word));
                broken.extend(said.map(|word| format!("{path} {}: {word}", rule.what)));
            }
            if PURE.contains(&&*member.name) {
                let said = IMPURE.iter().filter(|word| says(&source, word));
                broken.extend(said.map(|word| {
                    format!("{path} names {word}, and {} has rules alone", member.name)
                }));
                let run = PRINTS.iter().filter(|name| source.macros.contains(**name));
                broken.extend(run.map(|name| {
                    format!("{path} runs {name}!, and {} has rules alone", member.name)
                }));
            }
        }
    }
    // Multiple build scripts may reach the same source file.
    let mut seen = BTreeSet::new();
    broken.retain(|why| seen.insert(why.clone()));
    Ok(broken)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scratch::Scratch;

    /// What is said of a crate `name` whose file `file` holds `text`.
    fn of(name: &str, file: &str, text: &str) -> Vec<String> {
        let scratch = Scratch::new("uses");
        let member = format!("[workspace]\nmembers = ['crates/{name}']\n");
        scratch.write("Cargo.toml", &member);
        let manifest = format!("[package]\nname = '{name}'\n");
        scratch.write(&format!("crates/{name}/Cargo.toml"), &manifest);
        let module = file.trim_end_matches(".rs");
        let lib = format!("mod {module};\n");
        scratch.write(&format!("crates/{name}/src/lib.rs"), &lib);
        scratch.write(&format!("crates/{name}/src/{file}"), text);
        broken(&Workspace::read(&scratch.0).unwrap()).unwrap()
    }

    #[test]
    fn a_task_is_begun_by_a_scope_alone() {
        for (word, text) in [
            ("spawn", "fn f() { tokio::spawn(x); }"),
            ("spawn", "fn f() { r#tokio::r#spawn(x); }"),
            ("spawn", "fn f() { std::thread::spawn(x); }"),
            ("JoinSet", "use tokio::task::JoinSet;"),
            ("spawn_blocking", "fn f() { on.spawn_blocking(x); }"),
        ] {
            assert_eq!(
                of("sanctum", "deck.rs", text),
                [format!(
                    "crates/sanctum/src/deck.rs begins a task outside of a Scope: {word}"
                )]
            );
            for (name, file) in [
                ("cyfrd", "scope.rs"),
                ("cyfrd", "serve.rs"),
                ("arca", "engine.rs"),
                ("teller", "process.rs"),
            ] {
                assert!(of(name, file, text).is_empty(), "{name} {file}");
            }
            assert_eq!(of("cyfrd", "wiring.rs", text).len(), 1);
            // The stand-in for a home is none of a release, and the rest of
            // the generator is held like any other.
            let scratch = Scratch::new("stub-home");
            scratch.write("Cargo.toml", "[workspace]\nmembers = ['contracts/gen']\n");
            scratch.write(
                "contracts/gen/Cargo.toml",
                "[package]\nname = 'contracts-gen'\n",
            );
            scratch.write("contracts/gen/src/lib.rs", "mod load;\nmod stub_home;\n");
            scratch.write("contracts/gen/src/stub_home/mod.rs", text);
            scratch.write("contracts/gen/src/load.rs", text);
            assert_eq!(
                broken(&Workspace::read(&scratch.0).unwrap()).unwrap(),
                [format!(
                    "contracts/gen/src/load.rs begins a task outside of a Scope: {word}"
                )]
            );
            let test = format!("#[cfg(test)]\nmod tests {{ {text} }}");
            assert!(of("sanctum", "deck.rs", &test).is_empty());
        }
    }

    #[test]
    fn a_secret_is_read_where_it_has_to_be_alone() {
        for text in [
            "fn f() { key.expose_secret(); }",
            "fn f() { key.r#expose_secret(); }",
        ] {
            for (name, file) in [("aqua", "brain.rs"), ("sanctum", "deck.rs")] {
                assert_eq!(
                    of(name, file, text),
                    [format!(
                        "crates/{name}/src/{file} reads a secret as it is: expose_secret"
                    )]
                );
            }
            assert!(of("teller", "envelope.rs", text).is_empty());
            assert!(of("sanctum", "people.rs", text).is_empty());
        }
    }

    #[test]
    fn a_connection_is_sealed_where_it_is_accepted_alone() {
        for text in [
            "fn f() { AcceptedIngress::seal(way, peer, stream); }",
            "fn f() { r#AcceptedIngress::r#seal(way, peer, stream); }",
        ] {
            assert_eq!(
                of("emissary", "site.rs", text),
                [
                    "crates/emissary/src/site.rs says by which way a connection came: \
                  AcceptedIngress::seal"
                ]
            );
            assert!(of("cyfrd", "listen.rs", text).is_empty());
        }
    }

    #[test]
    fn a_seal_call_keeps_its_owner_through_aliases_and_qualified_paths() {
        for text in [
            "use prima::AcceptedIngress as A; fn f() { A::seal(way, peer, stream); }",
            "type A<C> = prima::AcceptedIngress<C>; fn f() { A::<C>::seal(way, peer, stream); }",
            "fn f() { <prima::AcceptedIngress<C>>::seal(way, peer, stream); }",
            "impl T for prima::AcceptedIngress<C> { fn f() { Self::seal(way, peer, stream); } }",
        ] {
            assert_eq!(
                of("emissary", "site.rs", text),
                [
                    "crates/emissary/src/site.rs says by which way a connection came: \
                     AcceptedIngress::seal"
                ],
                "{text}"
            );
            assert!(of("cyfrd", "listen.rs", text).is_empty(), "{text}");
        }
        let other = "impl T for Other { fn f() { Self::seal(way, peer, stream); } }";
        assert!(of("emissary", "site.rs", other).is_empty());
    }

    #[test]
    fn build_scripts_and_their_modules_are_checked() {
        let scratch = Scratch::new("build-uses");
        scratch.write("Cargo.toml", "[workspace]\nmembers = ['crates/aqua']\n");
        scratch.write("crates/aqua/src/lib.rs", "");
        scratch.write(
            "crates/aqua/build.rs",
            "#[path = \"../build/index.rs\"] mod index;",
        );
        scratch.write(
            "crates/build/index.rs",
            "fn read() { key.r#expose_secret(); }",
        );
        scratch.write(
            "crates/aqua/tools/build.rs",
            "fn main() { tokio::spawn(x); }",
        );
        let base = "[package]\nname = 'aqua'\n";
        for (build, expected) in [
            (
                "",
                &["crates/build/index.rs reads a secret as it is: expose_secret"][..],
            ),
            (
                "build = 'tools/build.rs'",
                &["crates/aqua/tools/build.rs begins a task outside of a Scope: spawn"][..],
            ),
            ("build = false", &[][..]),
        ] {
            scratch.write("crates/aqua/Cargo.toml", &format!("{base}{build}"));
            assert_eq!(
                broken(&Workspace::read(&scratch.0).unwrap()).unwrap(),
                expected
            );
        }
    }

    #[test]
    fn a_shared_build_source_reports_each_violation_once() {
        let scratch = Scratch::new("shared-build-uses");
        scratch.write(
            "Cargo.toml",
            "[workspace]\nmembers = ['crates/aqua', 'crates/compendium']\n",
        );
        for member in ["aqua", "compendium"] {
            scratch.write(
                &format!("crates/{member}/Cargo.toml"),
                &format!("[package]\nname = '{member}'\n"),
            );
            scratch.write(&format!("crates/{member}/src/lib.rs"), "");
            scratch.write(
                &format!("crates/{member}/build.rs"),
                "#[path = \"../build/index.rs\"] mod index;",
            );
        }
        scratch.write("crates/build/index.rs", "fn f() { key.expose_secret(); }");
        assert_eq!(
            broken(&Workspace::read(&scratch.0).unwrap()).unwrap(),
            ["crates/build/index.rs reads a secret as it is: expose_secret"]
        );
    }

    #[test]
    fn a_crate_of_rules_has_no_clock_and_touches_nothing() {
        for (word, text) in [
            ("SystemTime", "fn f() { std::time::SystemTime::now(); }"),
            ("std::fs", "fn f() { std::fs::read(x); }"),
            ("std::env", "fn f() { std::env::var(x); }"),
            ("TcpStream", "use tokio::net::TcpStream;"),
        ] {
            for name in PURE {
                assert_eq!(
                    of(name, "turn.rs", text),
                    [format!(
                        "crates/{name}/src/turn.rs names {word}, and {name} has rules alone"
                    )]
                );
            }
            assert!(of("aqua", "turn.rs", text).is_empty());
        }
    }

    #[test]
    fn a_crate_of_rules_prints_nothing() {
        for name in PURE {
            for print in PRINTS {
                let text = format!("fn f() {{ {print}!(\"x\"); }}");
                assert_eq!(
                    of(name, "turn.rs", &text),
                    [format!(
                        "crates/{name}/src/turn.rs runs {print}!, and {name} has rules alone"
                    )]
                );
                assert!(of("cyfrd", "turn.rs", &text).is_empty());
                let test = format!("#[cfg(test)]\nmod tests {{ {text} }}");
                assert!(of(name, "turn.rs", &test).is_empty());
            }
            let text = "fn f() { writeln!(std::io::stdout(), \"x\"); }";
            assert_eq!(of(name, "turn.rs", text).len(), 1);
            // What is written into a text goes nowhere.
            let text = "fn f() { write!(out, \"x\"); format!(\"x\"); }";
            assert!(of(name, "turn.rs", text).is_empty());
        }
    }
}
