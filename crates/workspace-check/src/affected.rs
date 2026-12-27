// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a change can break: the crates to check again, and the suites
//! outside the workspace.

use std::collections::BTreeSet;
use std::fmt;

use crate::manifest::Workspace;

/// What every crate is built from or tested against: another toolchain or
/// lockfile, the build scripts' own module, and the vectors and tables that
/// Prima reads for them all.
const OF_EVERY_CRATE: [&str; 8] = [
    "Cargo.toml",
    "Cargo.lock",
    "rust-toolchain.toml",
    "crates/build/",
    "contracts/admission.json",
    "contracts/vectors/",
    "tests/fixtures/",
    "wit/",
];

/// Files outside of a crate, and the crates that read them. The rules of
/// authority are compiled into Sanctum, which decides by them, and the
/// generator reads them each time it reads the catalog, which it holds to
/// them. What a change of any contract affects is this crate's to say, and its
/// tests hold what it says to the contracts that are there.
const READ_BY: [(&str, &[&str]); 4] = [
    ("contracts/", &["contracts-gen", "workspace-check"]),
    ("contracts/authority.json", &["sanctum"]),
    ("contracts/generated/conformance/", &["cyfrd", "emissary"]),
    ("seed/", &["aqua", "compendium", "opus"]),
];

/// What every reader of a vector is tested against again, in each language:
/// the carried vectors, the reagents' world, and Prima, whose codecs are the
/// other side of them (VERIFICATION §6.2). A contract of the fortress lane is
/// one too, and `lane::of_a_contract` says which are.
const WIRES: [&str; 3] = ["crates/prima/", "tests/fixtures/", "wit/"];

/// The suites that run a part of Prism, the native client's own workspace,
/// each carried part, the stand-in for the hosting daemon, what the release
/// proofs stand on, a home's two programs as they are deployed, the slice
/// through them all, and the proofs of the hosting daemon with real homes and
/// of an update: whether it reads the wires, and its own files.
const SUITES: [(&str, bool, &[&str]); 25] = [
    ("prism-kernel", true, &["web/prism/kernel/"]),
    (
        "prism-rings",
        false,
        &[
            "web/prism/kernel/src/",
            "web/prism/kernel/static/",
            "web/prism/kernel/test/",
            "scripts/v2/rings.sh",
        ],
    ),
    ("prism-app", false, &["web/prism/app/"]),
    ("prism-sdk", false, &["web/prism/sdk/"]),
    // The native client, of a workspace apart. Its host is built of Prima and
    // reads the vectors; the rest is what its own table is written from, and
    // what its workspace is held to the home's in.
    (
        "prism-native",
        true,
        &[
            "Cargo.toml",
            "apps/prism/",
            "clippy.toml",
            "contracts/catalog/",
            "deny.toml",
            "mix.exs",
            "rust-toolchain.toml",
        ],
    ),
    ("keeper", true, &["apps/locus/"]),
    ("runner", true, &["apps/locus/", "rust-toolchain.toml"]),
    ("codex", true, &["apps/codex/"]),
    ("hostd", false, &["scripts/v2/measure/hosting/"]),
    (
        "harness",
        true,
        &[
            "tests/browser/",
            "tests/lib/",
            "tests/registry-stand-in/",
            "tests/release-boot/",
            "scripts/lib/run-names.sh",
            "scripts/v2/harness.sh",
            // What tests/lib/home.mjs seals by.
            "web/prism/kernel/src/bytes.ts",
            "web/prism/kernel/src/hpke.ts",
        ],
    ),
    (
        "stack",
        false,
        &[
            "Dockerfile.cyfrd",
            "contracts/vectors/transport_security.json",
            "crates/cyfrd/",
            // The teller's wire, and what it masks by.
            "crates/prima/src/mask.rs",
            "crates/prima/src/teller.rs",
            "crates/teller/",
            "deploy/v2/",
            "scripts/ci/retry.sh",
            "scripts/v2/stack-smoke.sh",
            // What the image is to hold, and what holds it to that.
            "seed/aqua-v2/",
            "seed/entries/",
            "tests/proxy-hsts/",
            "tests/release-boot/test_seams.py",
            "tests/tailnet-real/",
            "wit/",
        ],
    ),
    (
        "teller",
        false,
        &[
            "tests/teller-proof/",
            "tests/wasm/probe/",
            "crates/teller/",
            "crates/prima/src/teller.rs",
            "crates/prima/src/mask.rs",
            "crates/compendium/src/registry/",
            "crates/opus/src/host/",
            "contracts/catalog/vault.yaml",
        ],
    ),
    (
        "shared-thread",
        false,
        &[
            "tests/shared-thread-proof/",
            "crates/aqua-memory/",
            "crates/aqua/src/aloud.rs",
            "crates/aqua/src/cards.rs",
            "crates/aqua/src/messages.rs",
            "crates/aqua/src/threads.rs",
            "crates/aqua/src/turns.rs",
            "crates/aqua/src/engine.rs",
            "crates/aqua/src/consumers/",
            "crates/sanctum/src/shared_threads.rs",
            "crates/sanctum/src/flow.rs",
            "contracts/catalog/shared_thread.yaml",
            "contracts/catalog/card.yaml",
            "scripts/v2/slice-proof/model.mjs",
            "scripts/v2/slice-proof/asked.mjs",
        ],
    ),
    (
        "chat",
        false,
        &[
            "tests/chat-proof/",
            "crates/bridges/",
            "crates/emissary/src/chat/",
            "crates/sanctum/src/channels.rs",
            "crates/sanctum/src/standings.rs",
            "crates/prima/src/chat.rs",
            "crates/sanctum/src/door.rs",
            "contracts/catalog/channel.yaml",
            "contracts/authority.json",
            "scripts/v2/slice-proof/model.mjs",
            "scripts/v2/slice-proof/asked.mjs",
            "scripts/v2/slice-proof/websocket.mjs",
        ],
    ),
    (
        "card",
        false,
        &[
            "tests/card-proof/",
            "tests/chat-proof/bridges.mjs",
            "tests/teller-proof/registry.mjs",
            "tests/teller-proof/probe.json",
            "tests/teller-proof/question_probe.json",
            "tests/wasm/probe/",
            "tests/wasm/question_probe/",
            "tests/browser/account.mjs",
            "tests/browser/lib.mjs",
            "tests/browser/device.mjs",
            "crates/sanctum/src/cards",
            "crates/sanctum/src/deck",
            "crates/sanctum/src/restore.rs",
            "crates/sanctum/src/standings.rs",
            "crates/emissary/src/router.rs",
            "crates/emissary/src/chat/",
            "crates/bridges/telegram/",
            "contracts/catalog/",
            "contracts/authority.json",
            "scripts/v2/slice-proof/asked.mjs",
            "scripts/v2/slice-proof/websocket.mjs",
        ],
    ),
    // Of all it is a proof of, what puts the parts together. Each part has
    // suites of its own, and the whole of it runs at each full check.
    (
        "slice",
        false,
        &["crates/cyfrd/", "scripts/v2/slice-proof/"],
    ),
    // The proofs of what a person consents to, what decides it, and what they
    // stand on: the runs of two of them are of a shipped reagent, in Locus's
    // own programs. tests/handle-proof is none of these: only the host's
    // nightly can run it.
    (
        "consent",
        false,
        &[
            "crates/cyfr-fixture/",
            "crates/sanctum/",
            "scripts/locus-bins.sh",
            "seed/entries/",
            "tests/approval-proof/",
            "tests/browser/",
            "tests/file-offer-proof/",
            "tests/identity-proof/",
            "tests/join-proof/",
            "tests/lib/",
            "tests/pairing-proof/",
            "tests/registry-stand-in/",
            "tests/release-boot/",
            "tests/share-proof/",
            "web/account/",
        ],
    ),
    // The hosting daemon with real homes under it, and the image it ships in:
    // the daemon, the two programs every home of it is, and what its proof
    // stands on.
    (
        "hosting",
        false,
        &[
            "Dockerfile.cyfrd",
            "FAIR_SOURCE.md",
            "LICENSE",
            "LICENSES/",
            // What the hosting machine's image carries for a home's Locus.
            "apps/codex/internal/apparmor/name",
            "apps/locus/keeper/seccomp/container.json",
            "apps/locus/keeper/seccomp/keeper.json",
            // What a home's name is told of TLS.
            "contracts/vectors/transport_security.json",
            "crates/cyfrd/",
            "crates/teller/",
            "enterprise/",
            "scripts/lib/run-names.sh",
            "scripts/v2/release/enterprise.Dockerfile",
            "tests/lib/accounts.mjs",
            "tests/lib/home.mjs",
            "tests/multi-home-smoke/hosted.sh",
            "tests/registry-stand-in/",
            "tests/release-boot/enterprise-image.sh",
            "tests/release-boot/enterprise.sh",
            "tests/release-boot/fixture.mjs",
            "tests/release-boot/release-v2.sh",
            "tests/release-boot/release.sh",
            "tests/release-boot/test_seams.py",
        ],
    ),
    // Two homes under one daemon, kept apart in a browser: the daemon's
    // router, what a home answers by its name and its cookie, and what the
    // proof stands on.
    (
        "homes",
        false,
        &[
            "contracts/vectors/transport_security.json",
            "crates/emissary/",
            "enterprise/",
            "scripts/lib/run-names.sh",
            "tests/browser/",
            "tests/lib/accounts.mjs",
            "tests/lib/home.mjs",
            "tests/multi-home-smoke/",
            "tests/registry-stand-in/",
            "tests/release-boot/fixture.mjs",
            "tests/release-boot/release-v2.sh",
            "tests/release-boot/release.sh",
            // What tests/lib/home.mjs seals by.
            "web/prism/kernel/",
        ],
    ),
    // A home of an older release, updated to this one: the command line that
    // updates it, what a release is packed from, and every migration a home is
    // opened with (tests/update-proof/choose-v2.sh).
    (
        "update",
        false,
        &[
            ".env.locus.example",
            "Dockerfile.cyfrd",
            "Dockerfile.locus",
            "apps/codex/",
            "apps/locus/",
            "crates/aqua-memory/migrations/",
            "crates/aqua/migrations/",
            "crates/arca/src/schema/",
            "crates/canvas/migrations/",
            "crates/compendium/migrations/",
            // Which domains a home is opened with.
            "crates/cyfrd/src/opening.rs",
            "crates/emissary/migrations/",
            "crates/opus/migrations/",
            "crates/sanctum/migrations/",
            "deploy/v2/",
            "scripts/ci/apparmor-profile.sh",
            "scripts/ci/containerd-image-store.sh",
            "scripts/image.sh",
            "scripts/lib/run-names.sh",
            "scripts/v2/release/",
            "tests/lib/accounts.mjs",
            "tests/lib/candidate-release.sh",
            "tests/lib/home.mjs",
            "tests/registry-stand-in/",
            "tests/update-proof/",
            // What tests/lib/home.mjs seals a credential by.
            "web/prism/kernel/",
        ],
    ),
    (
        "locus",
        false,
        &[
            "Dockerfile.locus",
            "apps/locus/",
            "deploy/v2/docker-compose.yml",
            "scripts/ci/apparmor-profile.sh",
            "tests/fixtures/authority_wire.json",
            "tests/fixtures/host_api.json",
            "tests/fixtures/keeper_protocol.json",
            "tests/fixtures/locus_pool.json",
            "tests/fixtures/locus_roles.json",
            "tests/fixtures/locus_settings.json",
            "tests/fixtures/runner_control.json",
            "tests/fixtures/runner_relay.json",
            "tests/fixtures/worker_api.json",
            "tests/fixtures/worker_auth.json",
            "tests/imagesuite.py",
            "tests/imagesuite_test.py",
            "tests/locus-runtime-image/",
        ],
    ),
    (
        "builder",
        false,
        &[
            "Dockerfile.locus",
            "apps/locus/",
            "deploy/v2/docker-compose.yml",
            "scripts/ci/apparmor-profile.sh",
            "tests/builder-image/",
            "tests/fixtures/keeper_protocol.json",
            "tests/fixtures/locus_builds.json",
            "tests/fixtures/locus_pool.json",
            "tests/fixtures/locus_roles.json",
            "tests/fixtures/locus_settings.json",
            "tests/fixtures/residue-canary.go",
            "tests/imagesuite.py",
            "tests/imagesuite_test.py",
        ],
    ),
    (
        "backends",
        false,
        &[
            "Dockerfile.cyfrd",
            "Dockerfile.locus",
            "apps/locus/",
            "crates/cyfrd/",
            "deploy/v2/docker-compose.yml",
            "scripts/ci/apparmor-profile.sh",
            "tests/fixtures/brain_wire.json",
            "tests/fixtures/browser_frames.json",
            "tests/fixtures/locus_backends.json",
            "tests/fixtures/locus_pool.json",
            "tests/fixtures/locus_roles.json",
            "tests/fixtures/residue-canary.go",
            "tests/imagesuite.py",
            "tests/imagesuite_test.py",
            "tests/lib/",
            "tests/locus-backends-image/",
            "tests/registry-stand-in/",
        ],
    ),
    (
        "link",
        false,
        &[
            "Dockerfile.cyfrd",
            "apps/codex/",
            "apps/locus/keeper/seccomp/container.json",
            "apps/locus/keeper/seccomp/keeper.json",
            "crates/cyfrd/",
            "crates/emissary/",
            "deploy/v2/.env.example",
            "deploy/v2/docker-compose.yml",
            "scripts/ci/apparmor-profile.sh",
            "scripts/ci/retry.sh",
            "tests/browser/device.mjs",
            "tests/fixtures/link.json",
            "tests/lib/accounts.mjs",
            "tests/lib/home.mjs",
            "tests/link-proof/",
            "tests/registry-stand-in/",
        ],
    ),
    (
        "compose",
        false,
        &[
            ".env.locus.example",
            "Dockerfile.cyfrd",
            "Dockerfile.locus",
            "apps/codex/",
            "apps/locus/",
            "contracts/vectors/host_control.json",
            "contracts/vectors/transport_security.json",
            "crates/cyfrd/",
            "crates/teller/",
            "deploy/v2/.env.example",
            "deploy/v2/Caddyfile",
            "deploy/v2/docker-compose.yml",
            "scripts/ci/apparmor-profile.sh",
            "scripts/ci/containerd-image-store.sh",
            "scripts/ci/retry.sh",
            "scripts/lib/run-names.sh",
            "scripts/v2/release/",
            "tests/compose-proof/",
            "tests/fixtures/access.json",
            "tests/fixtures/locus_roles.json",
            "tests/fixtures/restore_barrier.json",
            "tests/lib/accounts.mjs",
            "tests/lib/candidate-release.sh",
            "tests/lib/home.mjs",
            "tests/registry-stand-in/",
        ],
    ),
];

/// What the generator writes for each family into `cyfrd`: another entry of
/// a table, which its own tests hold, and no other program.
const ROSTER: &str = "crates/cyfrd/src/gen/";
/// The same of the kernel's allowlist: the kernel's own tests hold it, and
/// no ring is another's for it.
const ALLOWED: &str = "web/prism/kernel/src/gen/";

const PRISM: &str = "web/prism/";
/// The suites of Prism's parts there, which one job runs.
const PRISM_PARTS: [&str; 4] = ["prism-kernel", "prism-rings", "prism-app", "prism-sdk"];

#[derive(Debug, Default)]
pub struct Affected {
    changed: BTreeSet<String>,
    /// The changed crates and those that depend on one directly.
    packages: BTreeSet<String>,
    suites: BTreeSet<&'static str>,
}

impl fmt::Display for Affected {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        let names =
            |set: &BTreeSet<String>| set.iter().map(String::as_str).collect::<Vec<_>>().join(" ");
        let suites: Vec<&str> = self.suites.iter().copied().collect();
        writeln!(out, "changed={}", names(&self.changed))?;
        writeln!(out, "packages={}", names(&self.packages))?;
        writeln!(out, "suites={}", suites.join(" "))
    }
}

/// What a change of `paths` affects. `contract` is whether it is one of the
/// fortress lane's contracts.
pub fn by(workspace: &Workspace, paths: &[String], contract: bool) -> Affected {
    let mut affected = Affected::default();
    let changed = &mut affected.changed;
    let all = || workspace.members.iter().map(|member| member.name.clone());
    for path in paths {
        let member = workspace.holding(path);
        if let Some(member) = member {
            changed.insert(member.name.clone());
        }
        // A file of a crate that is gone is one all the others were beside.
        let gone = member.is_none() && path.starts_with("crates/");
        if gone || OF_EVERY_CRATE.iter().any(|it| path.starts_with(it)) {
            changed.extend(all());
        }
        for (folder, readers) in READ_BY {
            if path.starts_with(folder) {
                changed.extend(readers.iter().map(|it| (*it).to_owned()));
            }
        }
        affected.suites.extend(suites(path));
    }
    if contract {
        let readers = SUITES.iter().filter(|(_, reads_wires, _)| *reads_wires);
        affected.suites.extend(readers.map(|(name, ..)| *name));
    }
    for member in &workspace.members {
        let on = |name: &String| {
            member
                .dependencies
                .iter()
                .any(|dependency| dependency.folder.is_some() && dependency.package == *name)
        };
        if changed.contains(&member.name) || changed.iter().any(on) {
            affected.packages.insert(member.name.clone());
        }
    }
    affected
}

fn suites(path: &str) -> impl Iterator<Item = &'static str> {
    let is_in = move |places: &[&str]| places.iter().any(|place| path.starts_with(place));
    // These four proofs start the same release cell and its outside world.
    let cell = is_in(&[
        "tests/teller-proof/cell.sh",
        "tests/teller-proof/home.mjs",
        "tests/lib/home.mjs",
        "tests/lib/accounts.mjs",
        "tests/release-boot/fixture.mjs",
        "tests/release-boot/release.sh",
        "tests/release-boot/release-v2.sh",
        "tests/registry-stand-in/standin.py",
        "crates/cyfr-fixture/",
        "crates/cyfrd/",
        "crates/emissary/src/sync.rs",
        "crates/sanctum/src/gate.rs",
        "crates/sanctum/src/authority.rs",
        "crates/sanctum/src/live.rs",
        "crates/sanctum/src/custody.rs",
        "scripts/locus-bins.sh",
    ]);
    // What is of no one part of Prism is of them all: its build, its types
    // and the tests of the three together.
    let shared = path.starts_with(PRISM) && !SUITES.iter().any(|(.., places)| is_in(places));
    SUITES
        .into_iter()
        .filter(move |(name, reads_wires, places)| {
            if path.starts_with(ROSTER) || path.starts_with(ALLOWED) && *name == "prism-rings" {
                return false;
            }
            (cell && matches!(*name, "teller" | "shared-thread" | "chat" | "card"))
                || (shared && PRISM_PARTS.contains(name))
                || (*reads_wires && is_in(&WIRES))
                || is_in(places)
        })
        .map(|(name, ..)| name)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scratch::Scratch;

    fn of(paths: &[&str]) -> [String; 3] {
        with(paths, false)
    }

    /// The changed crates, those to check and the suites.
    fn with(paths: &[&str], contract: bool) -> [String; 3] {
        let scratch = Scratch::new("affected");
        let crates: [(&str, &str, &[&str]); 7] = [
            ("prima", "crates/prima", &[]),
            ("sanctum", "crates/sanctum", &["prima"]),
            ("aqua-core", "crates/aqua-core", &["prima"]),
            ("aqua", "crates/aqua", &["aqua-core", "sanctum", "prima"]),
            (
                "cyfrd",
                "crates/cyfrd",
                &["aqua", "aqua-core", "sanctum", "prima"],
            ),
            ("contracts-gen", "contracts/gen", &[]),
            ("workspace-check", "crates/workspace-check", &[]),
        ];
        let folders: Vec<&str> = crates.iter().map(|(_, folder, _)| *folder).collect();
        scratch.write(
            "Cargo.toml",
            &format!("[workspace]\nmembers = {folders:?}\n"),
        );
        for (name, folder, on) in crates {
            let mut manifest = format!("[package]\nname = '{name}'\n[dependencies]\n");
            for on in on {
                manifest += &format!("{on} = {{ path = '../{on}' }}\n");
            }
            scratch.write(&format!("{folder}/Cargo.toml"), &manifest);
        }
        let paths: Vec<String> = paths.iter().map(|it| (*it).to_owned()).collect();
        let said = by(&Workspace::read(&scratch.0).unwrap(), &paths, contract).to_string();
        let mut values = said
            .lines()
            .map(|line| line.split_once('=').unwrap().1.to_owned());
        [(); 3].map(|()| values.next().unwrap())
    }

    const WIRED: &str = "codex harness keeper prism-kernel prism-native runner";
    const WIRED_AND_STACK: &str = "codex harness keeper prism-kernel prism-native runner stack";
    const ALL: &str = "aqua aqua-core contracts-gen cyfrd prima sanctum workspace-check";

    #[test]
    fn a_crate_is_checked_with_those_that_depend_on_it_directly() {
        for (path, packages) in [
            ("crates/aqua-core/src/turn.rs", "aqua aqua-core cyfrd"),
            ("crates/aqua/src/lib.rs", "aqua cyfrd"),
            ("crates/cyfrd/src/main.rs", "cyfrd"),
            ("contracts/gen/src/main.rs", "contracts-gen workspace-check"),
            (
                "contracts/generated/conformance/thread.json",
                "contracts-gen cyfrd workspace-check",
            ),
            (
                "contracts/authority.json",
                "aqua contracts-gen cyfrd sanctum workspace-check",
            ),
            ("Cargo.lock", ALL),
            ("crates/build/index.rs", ALL),
            ("crates/gone/src/lib.rs", ALL),
            ("README.md", ""),
        ] {
            assert_eq!(of(&[path])[1], packages, "{path}");
        }
    }

    /// Sanctum is built from the rules of authority and the generator holds
    /// the catalog to them: a change of them is a change of both, and of what
    /// reads every contract. The catalog beside them is the generator's to
    /// read, and this crate's to say whom it affects.
    #[test]
    fn the_rules_of_authority_change_whoever_reads_them() {
        let said = of(&["contracts/authority.json"]);
        assert_eq!(said[0], "contracts-gen sanctum workspace-check");
        assert_eq!(said[1], "aqua contracts-gen cyfrd sanctum workspace-check");
        let beside = of(&["contracts/catalog/thread.yaml"]);
        let readers = "contracts-gen workspace-check";
        assert_eq!(beside[..2], [readers, readers]);
    }

    /// The catalog's examples are what each surface is held to: the program
    /// and what it is reached by.
    #[test]
    fn the_examples_change_whoever_is_held_to_them() {
        let said = of(&["contracts/generated/conformance/thread.json"]);
        assert_eq!(said[0], "contracts-gen cyfrd emissary workspace-check");
    }

    #[test]
    fn a_dependent_is_not_changed() {
        let said = of(&["crates/aqua-core/src/turn.rs"]);
        assert_eq!(said, ["aqua-core", "aqua aqua-core cyfrd", ""]);
    }

    #[test]
    fn release_proofs_follow_their_shared_drivers_and_only_their_own_cases() {
        for (path, expected) in [
            ("tests/teller-proof/proof.mjs", "teller"),
            ("tests/shared-thread-proof/run.sh", "shared-thread"),
            ("tests/chat-proof/proof.mjs", "chat"),
            ("tests/card-proof/frame.mjs", "card"),
            (
                "tests/teller-proof/cell.sh",
                "card chat shared-thread teller",
            ),
            (
                "tests/teller-proof/home.mjs",
                "card chat shared-thread teller",
            ),
            ("tests/chat-proof/bridges.mjs", "card chat"),
            ("tests/browser/account.mjs", "card consent harness homes"),
            ("tests/browser/lib.mjs", "card consent harness homes"),
            ("contracts/authority.json", "card chat"),
            ("tests/teller-proof/registry.mjs", "card teller"),
            (
                "crates/sanctum/src/live.rs",
                "card chat consent shared-thread teller",
            ),
            (
                "crates/sanctum/src/custody.rs",
                "card chat consent shared-thread teller",
            ),
            ("crates/sanctum/src/standings.rs", "card chat consent"),
            ("crates/sanctum/src/flow.rs", "consent shared-thread"),
            ("crates/aqua/src/cards.rs", "shared-thread"),
            (
                "contracts/catalog/card.yaml",
                "card prism-native shared-thread",
            ),
            (
                "tests/release-boot/release.sh",
                "card chat consent harness homes hosting shared-thread teller",
            ),
            (
                "tests/release-boot/release-v2.sh",
                "card chat consent harness homes hosting shared-thread teller",
            ),
            ("tests/release-boot/release-v2-test.sh", "consent harness"),
            ("crates/bridges/slack/src/lib.rs", "chat"),
            (
                "scripts/v2/slice-proof/model.mjs",
                "chat shared-thread slice",
            ),
            ("tests/card-proof-extra/run.sh", ""),
            ("tests/chat-proof.sh", ""),
            ("tests/shared-thread/README.md", ""),
            ("tests/teller-proofing/proof.mjs", ""),
        ] {
            assert_eq!(of(&[path])[2], expected, "{path}");
        }
    }

    #[test]
    fn a_suite_runs_for_its_own_part_and_for_what_it_reads() {
        for (path, suites) in [
            ("crates/aqua-core/src/turn.rs", ""),
            ("contracts/catalog/thread.yaml", "card prism-native"),
            ("apps/codex/cmd/up.go", "codex compose link update"),
            (
                "apps/codex/internal/ops/field.go",
                "codex compose link update",
            ),
            ("apps/codex/go.mod", "codex compose link update"),
            (
                "apps/locus/keeper/main.go",
                "backends builder compose keeper locus runner update",
            ),
            (
                "apps/locus/runner/src/main.rs",
                "backends builder compose keeper locus runner update",
            ),
            (
                "apps/locus/health.sh",
                "backends builder compose keeper locus runner update",
            ),
            ("Dockerfile.locus", "backends builder compose locus update"),
            (
                "scripts/ci/apparmor-profile.sh",
                "backends builder compose link locus update",
            ),
            ("wit/host.wit", WIRED_AND_STACK),
            ("tests/fixtures/x.json", WIRED),
            ("crates/prima/src/json.rs", WIRED),
            // An operation's own files are no wire.
            ("contracts/generated/conformance/message.json", ""),
            ("crates/primary/src/lib.rs", ""),
            (
                "web/prism/kernel/src/frames.ts",
                "homes prism-kernel prism-rings update",
            ),
            (
                "web/prism/kernel/src/gen/allow/thread.ts",
                "homes prism-kernel update",
            ),
            (
                "contracts/vectors/transport_security.json",
                "compose homes hosting stack",
            ),
            ("contracts/vectors/host_control.json", "compose"),
            (
                "web/prism/kernel/src/bytes.ts",
                "harness homes prism-kernel prism-rings update",
            ),
            (
                "web/prism/kernel/src/hpke.ts",
                "harness homes prism-kernel prism-rings update",
            ),
            ("scripts/v2/rings.sh", "prism-rings"),
            ("scripts/v2/measure/hosting/hostd/main.go", "hostd"),
            ("scripts/v2/measure/measure.py", ""),
            ("scripts/v2/slice-proof/proof.mjs", "slice"),
            ("scripts/v2/harness.sh", "harness"),
            ("tests/browser/harness-v2.sh", "consent harness homes"),
            (
                "tests/browser/device.mjs",
                "card consent harness homes link",
            ),
            (
                "tests/lib/home.mjs",
                "backends card chat compose consent harness homes hosting link shared-thread teller update",
            ),
            (
                "tests/lib/accounts.mjs",
                "backends card chat compose consent harness homes hosting link shared-thread teller update",
            ),
            (
                "scripts/lib/run-names.sh",
                "compose harness homes hosting update",
            ),
            (
                "tests/lib/candidate-release.sh",
                "backends compose consent harness update",
            ),
            (
                "tests/registry-stand-in/standin.py",
                "backends card chat compose consent harness homes hosting link shared-thread teller update",
            ),
            ("tests/release-boot/fixture-test.mjs", "consent harness"),
            (
                "tests/release-boot/test_seams.py",
                "consent harness hosting stack",
            ),
            (
                "tests/release-boot/release-v2.sh",
                "card chat consent harness homes hosting shared-thread teller",
            ),
            (
                "tests/release-boot/enterprise.sh",
                "consent harness hosting",
            ),
            (
                "tests/release-boot/enterprise-image.sh",
                "consent harness hosting",
            ),
            ("tests/multi-home-smoke/hosted.sh", "homes hosting"),
            ("tests/multi-home-smoke/smoke.mjs", "homes"),
            ("tests/update-proof/run-v2.sh", "update"),
            ("tests/install-screen-proof/run-v2.sh", ""),
            ("enterprise/internal/route/route.go", "homes hosting"),
            (
                "scripts/v2/release/enterprise.Dockerfile",
                "compose hosting update",
            ),
            ("scripts/v2/release/scaffold.sh", "compose update"),
            ("crates/emissary/src/site.rs", "homes link"),
            (
                "crates/emissary/migrations/0001_bridge_cursors.sql",
                "homes link update",
            ),
            ("crates/arca/src/schema/0003_outbox_age.sql", "update"),
            ("crates/canvas/migrations/0001_canvas.sql", "update"),
            (
                "crates/sanctum/migrations/0002_setup_and_link.sql",
                "consent update",
            ),
            // What no home has.
            ("crates/arca/migrations/0001_notes.sql", ""),
            (
                "crates/cyfr-fixture/src/seed.rs",
                "card chat consent shared-thread teller",
            ),
            ("tests/identity-proof/run-v2-lib.sh", "consent"),
            ("tests/approval-proof/proof-v2.mjs", "consent"),
            ("tests/handle-proof/run-v2.sh", ""),
            ("tests/canvas-proof/proof.mjs", ""),
            ("web/account/dist/new.html", "consent"),
            ("seed/aqua-v2/aqua.md", "stack"),
            (
                "seed/entries/local/t/canvas/0.15.6/index.html",
                "consent stack",
            ),
            (
                "seed/entries/local/r/openai/2.0.3/reagent.wasm",
                "consent stack",
            ),
            ("crates/sanctum/src/people.rs", "consent"),
            ("crates/sanctum/src/shares.rs", "consent"),
            (
                "crates/sanctum/migrations/0001_authority.sql",
                "consent update",
            ),
            (
                "scripts/locus-bins.sh",
                "card chat consent shared-thread teller",
            ),
            ("seed/aqua/aqua.md", ""),
            ("tests/release-boot-test.sh", ""),
            (
                "crates/teller/src/process.rs",
                "compose hosting stack teller",
            ),
            (
                "crates/prima/src/teller.rs",
                "codex harness keeper prism-kernel prism-native runner stack teller",
            ),
            (
                "crates/cyfrd/src/listen.rs",
                "backends card chat compose hosting link shared-thread slice stack teller",
            ),
            (
                "crates/cyfrd/src/opening.rs",
                "backends card chat compose hosting link shared-thread slice stack teller update",
            ),
            (
                "crates/cyfrd/Cargo.toml",
                "backends card chat compose hosting link shared-thread slice stack teller",
            ),
            ("crates/cyfrd/src/gen/roster/thread.rs", ""),
            ("crates/emissary/src/http.rs", "homes link"),
            (
                "Dockerfile.cyfrd",
                "backends compose hosting link stack update",
            ),
            (
                "Dockerfile.cyfrd.dockerignore",
                "backends compose hosting link stack update",
            ),
            (".env.locus.example", "compose update"),
            ("scripts/image.sh", "update"),
            ("scripts/ci/containerd-image-store.sh", "compose update"),
            ("scripts/ci/retry.sh", "compose link stack"),
            (
                "apps/locus/keeper/seccomp/keeper.json",
                "backends builder compose hosting keeper link locus runner update",
            ),
            (
                "apps/locus/keeper/seccomp/container.json",
                "backends builder compose hosting keeper link locus runner update",
            ),
            (
                "apps/codex/internal/apparmor/name",
                "codex compose hosting link update",
            ),
            ("FAIR_SOURCE.md", "hosting"),
            ("LICENSE", "hosting"),
            ("LICENSES/FSL-1.1-Apache-2.0.txt", "hosting"),
            // The native client is a part of no proof here, and has a suite.
            ("apps/prism/host/src/realm.rs", "prism-native"),
            ("apps/prism/host/src/gen/catalog.rs", "prism-native"),
            ("apps/prism/shell/capabilities/main.json", "prism-native"),
            ("apps/prism/Cargo.lock", "prism-native"),
            ("apps/prisma/src/lib.rs", ""),
            // What the client's workspace is held to the home's in.
            ("Cargo.toml", "prism-native"),
            ("Cargo.lock", ""),
            ("deny.toml", "prism-native"),
            ("rust-toolchain.toml", "prism-native runner"),
            ("deploy/v2/prepare.sh", "stack update"),
            ("deploy/v2/.env.example", "compose link stack update"),
            (
                "deploy/v2/docker-compose.yml",
                "backends builder compose link locus stack update",
            ),
            ("deploy/v2/Caddyfile", "compose stack update"),
            (
                "tests/fixtures/locus_pool.json",
                "backends builder codex harness keeper locus prism-kernel prism-native runner",
            ),
            (
                "tests/fixtures/locus_roles.json",
                "backends builder codex compose harness keeper locus prism-kernel prism-native runner",
            ),
            (
                "tests/fixtures/locus_backends.json",
                "backends codex harness keeper prism-kernel prism-native runner",
            ),
            (
                "tests/fixtures/locus_builds.json",
                "builder codex harness keeper prism-kernel prism-native runner",
            ),
            (
                "tests/fixtures/worker_auth.json",
                "codex harness keeper locus prism-kernel prism-native runner",
            ),
            (
                "tests/fixtures/access.json",
                "codex compose harness keeper prism-kernel prism-native runner",
            ),
            (
                "tests/fixtures/link.json",
                "codex harness keeper link prism-kernel prism-native runner",
            ),
            ("tests/proxy-hsts/run.sh", "stack"),
            ("tests/tailnet-real/run.sh", "stack"),
            ("tests/link-proof/run.sh", "link"),
            (
                "apps/codex/cmd/cyfr-link/main.go",
                "codex compose link update",
            ),
            ("tests/compose-proof/v2.sh", "compose"),
            ("tests/imagesuite.py", "backends builder locus"),
            ("tests/imagesuite_test.py", "backends builder locus"),
            ("tests/builder-image/stack.py", "builder"),
            ("tests/locus-backends-image/e2e.py", "backends"),
            ("tests/locus-runtime-image/stack.py", "locus"),
            ("web/prism/app/src/gen/thread.ts", "prism-app"),
            (
                "web/prism/package.json",
                "prism-app prism-kernel prism-rings prism-sdk",
            ),
            (
                "web/prism/test/rings.test.ts",
                "prism-app prism-kernel prism-rings prism-sdk",
            ),
        ] {
            assert_eq!(of(&[path])[2], suites, "{path}");
        }
        // What a contract is, and which are the fortress lane's, is not told
        // by a path alone (tests/lane.rs).
        assert_eq!(with(&["contracts/vectors/x.json"], true)[2], WIRED);
        let two = of(&["web/prism/sdk/x.ts", "web/prism/app/x.ts"]);
        assert_eq!(two[2], "prism-app prism-sdk");
    }

    /// Each suite of Prism's is of the native client or of one of the parts,
    /// and the job that runs those is started by each of them by its whole
    /// name: one that is added to `SUITES` alone is a suite no job runs.
    /// main's run is of the native client whatever changed.
    #[test]
    fn a_job_runs_each_suite_of_prisms() {
        let suites = SUITES.iter().map(|(name, ..)| *name);
        let (native, parts): (Vec<&str>, Vec<&str>) = suites
            .filter(|name| name.starts_with("prism"))
            .partition(|name| *name == "prism-native");
        assert_eq!(native, ["prism-native"]);
        assert_eq!(parts, PRISM_PARTS);

        let workflow: serde_yaml_ng::Value = serde_yaml_ng::from_str(include_str!(
            "../../../.github/workflows/v2-fast-product.yml"
        ))
        .unwrap();
        let written = |output: &str| {
            let text = workflow["jobs"]["classify"]["outputs"][output].as_str();
            let words: Vec<&str> = text.unwrap().split_whitespace().collect();
            words.join(" ")
        };
        let is_one = |suite: &str| {
            format!("contains(format(' {{0}} ', steps.change.outputs.suites), ' {suite} ')")
        };
        let any = PRISM_PARTS.map(is_one).join(" || ");
        assert_eq!(written("run_prism"), format!("${{{{ {any} }}}}"));
        let native = is_one("prism-native");
        assert_eq!(
            written("run_prism_native"),
            format!("${{{{ github.event_name == 'push' || {native} }}}}")
        );
    }
}
