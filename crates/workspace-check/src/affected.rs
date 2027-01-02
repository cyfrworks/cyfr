// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! What a change can break: the crates to check again, and the suites
//! outside the workspace.

use std::collections::BTreeSet;
use std::fmt;

use crate::graph;
use crate::manifest::Workspace;

/// What every crate is built from or tested against: another toolchain or
/// lockfile, the build scripts' own module, and the vectors and tables that
/// Prima reads for them all.
const OF_EVERY_CRATE: [&str; 7] = [
    "Cargo.toml",
    "Cargo.lock",
    "rust-toolchain.toml",
    "crates/build/",
    "contracts/admission.json",
    "contracts/vectors/",
    "wit/",
];

/// What is built by itself, and so is in no list of crates that Cargo is to build
/// together: the runner has a feature that nobody else may (`graph`), and the
/// suite of its name checks it, by scripts/runner.sh.
pub const APART: [&str; 1] = [graph::RUNNER];

/// Files outside of a crate, and the crates that read them. The rules of
/// authority are compiled into Sanctum, which decides by them, and the
/// generator reads them each time it reads the catalog, which it holds to
/// them. What a change of any contract affects is this crate's to say, and its
/// tests hold what it says to the contracts that are there.
const READ_BY: [(&str, &[&str]); 21] = [
    (".github/workflows/", &["workspace-check"]),
    ("Dockerfile", &["cyfrd", "workspace-check"]),
    ("Dockerfile.locus", &["workspace-check"]),
    ("architecture/modules/", &["cyfrd"]),
    ("contracts/", &["contracts-gen", "workspace-check"]),
    ("contracts/authority.json", &["sanctum"]),
    ("contracts/catalog/canvas.yaml", &["sanctum"]),
    ("contracts/catalog/message.yaml", &["sanctum"]),
    ("contracts/catalog/run.yaml", &["sanctum"]),
    ("contracts/catalog/thread.yaml", &["emissary", "sanctum"]),
    ("contracts/generated/conformance/", &["cyfrd", "emissary"]),
    ("crates/aqua/src/turns.rs", &["emissary"]),
    ("scripts/ci/world-checks.sh", &["workspace-check"]),
    (
        "scripts/release/enterprise.Dockerfile",
        &["workspace-check"],
    ),
    ("seed/", &["aqua", "compendium", "opus"]),
    ("tests/fixtures/canvas_assets/", &["aqua", "canvas"]),
    ("tests/teller-proof/probe.json", &["compendium"]),
    ("tests/teller-proof/question_probe.json", &["compendium"]),
    ("tests/wasm/", &["compendium"]),
    ("web/prism/app/src/programs.ts", &["opus"]),
    ("web/prism/app/src/unanswered.ts", &["emissary"]),
];

/// What every reader of a vector is tested against again, in each language,
/// beside the vectors: the reagents' world, and Prima, whose codecs are the
/// other side of them (VERIFICATION §6.2). A contract of the fortress lane is
/// one too, each vector among them, and `lane::of_a_contract` says which are.
const WIRES: [&str; 2] = ["crates/prima/", "wit/"];

/// The suites that run a part of Prism, the native client's own workspace,
/// each program that is no crate, the stand-in for the hosting daemon, what the
/// release proofs stand on, a home's two programs as they are deployed, the slice
/// through them all, the proofs of the hosting daemon with real homes and of
/// an update, the account pages, what is shipped as seed, and what CI and the
/// host are run with: whether it reads the wires, and its own places. A place is
/// a file, a folder where it ends in `/`, or, where it ends in `*`, whatever
/// begins so.
const SUITES: [(&str, bool, &[&str]); 28] = [
    (
        "prism-kernel",
        true,
        &["web/prism/kernel/", "web/prism/shared/"],
    ),
    (
        "prism-rings",
        false,
        &[
            "web/prism/app/",
            "web/prism/kernel/src/",
            "web/prism/kernel/static/",
            "web/prism/kernel/test/",
            "web/prism/shared/",
            "scripts/rings.sh",
            "tests/browser/launch.mjs",
        ],
    ),
    (
        "prism-app",
        false,
        &[
            "web/prism/app/",
            "web/prism/shared/",
            // The providers each driver asks with a key, which its form offers.
            "apps/locus/keeper/internal/drivers/drivers.json",
            // What the faces of a crew are drawn from, and what reads it.
            "seed/entries/local/s/cyfr/",
            "web/prism/drawings.mjs",
        ],
    ),
    // The native client, of a workspace apart. Its host is built of Prima and
    // reads the vectors; the rest is what its own table is written from, what
    // its workspace is held to the home's in, and what writes the documents
    // its shell embeds.
    (
        "prism-native",
        true,
        &[
            "Cargo.toml",
            "apps/prism/",
            "clippy.toml",
            "contracts/catalog/",
            "deny.toml",
            "rust-toolchain.toml",
            "seed/entries/local/s/cyfr/",
            "web/prism/build.mjs",
            "web/prism/drawings.mjs",
            "web/prism/kernel/static/system.html",
        ],
    ),
    (
        "keeper",
        true,
        &[
            ".github/workflows/keeper-ci.yml",
            // The profile its tests run under on a real kernel, and what loads it.
            "apps/codex/internal/apparmor/",
            "apps/locus/",
            // What its guard refuses, which Prima has too.
            "contracts/vectors/egress_blocks.json",
            "scripts/ci/apparmor-profile.sh",
            // A program its machines' tests run, which it formats.
            "tests/fixtures/residue-canary.go",
        ],
    ),
    // The runner, the runtime role on it and the builds role with real
    // toolchains, and the programs they are tested with, each of which is what
    // its source builds to.
    (
        "runner",
        true,
        &[
            ".github/actions/locus-bins/",
            "Cargo.lock",
            "Cargo.toml",
            "apps/locus/",
            "crates/prima/",
            "rust-toolchain.toml",
            "scripts/check-test-wasm.sh",
            "scripts/locus-bins.sh",
            "scripts/runner.sh",
            "scripts/wac.sh",
            "scripts/wasm-tools.sh",
            // The reagents that ship, which it runs.
            "seed/entries/local/r/",
            "tests/runner-pair-test.sh",
            "tests/wac-test.sh",
            "tests/wasm-tools-test.sh",
            "tests/wasm/",
        ],
    ),
    (
        "codex",
        true,
        &[
            ".github/workflows/codex-ci.yml",
            "apps/codex/",
            // The command that loads Locus's profile, which both name, and the
            // guard's own beside it.
            "apps/locus/keeper/internal/stage/confinement_linux.go",
            "apps/locus/keeper/seccomp/container.json",
            // The steps at which a database may be found unread, each of which
            // it tells a person of.
            "crates/arca/src/",
            // What it lays down and updates, and what packs it.
            ".env.example",
            "docker-compose.yml",
            "scripts/release/publish.py",
            "scripts/release/scaffold.sh",
            // What a release is rehearsed by.
            "tests/ci-release-rehearsal.sh",
            "tests/lib/release_standin.py",
            // The site it writes for a person's own proxy.
            "README.md",
            // The document it finds a home's account service in.
            "web/prism/kernel/static/index.html",
            // What the desktop app is called, by which it finds its folders.
            "apps/prism/shell/tauri.conf.json",
        ],
    ),
    // The account pages: their source and its build, the colours they have from
    // Prism, the vectors their tests read, and what they say of a home.
    (
        "account",
        true,
        &[
            "crates/sanctum/src/people.rs",
            "scripts/account.sh",
            "web/account/",
            "web/prism/kernel/src/tokens.css",
        ],
    ),
    // What is shipped as seed, and what its reagents and its built tinctures
    // are tested and built with.
    (
        "seed",
        false,
        &[
            ".dockerignore",
            "Dockerfile.locus",
            "apps/locus/keeper/internal/builds/",
            "rust-toolchain.toml",
            "scripts/build-seed-guest.sh",
            "scripts/check-seed-canvas.sh",
            "scripts/lib/contain.sh",
            "scripts/test-reagents.sh",
            "scripts/seed.sh",
            "seed/",
            "contracts/vectors/model_chat.json",
        ],
    ),
    // What CI and the host are run with: each workflow and script, their
    // tests, and what those read.
    (
        "tooling",
        false,
        &[
            "tests/image-pin-test.sh",
            ".github/",
            "Dockerfile*",
            "apps/codex/.goreleaser.yml",
            // What a release has of the desktop app.
            "apps/prism/package/released.json",
            "docker-compose.yml",
            "scripts/",
            "tests/apt-key-*",
            "tests/browser/harness.sh",
            "tests/ci-guards-test.sh",
            "tests/ci-publish-test.sh",
            "tests/ci-release-cut-test.py",
            "tests/ci-release-graph.py",
            "tests/ci-release-proofs-test.py",
            "tests/release-proofs/",
            "tests/compose-proof/run.sh",
            "tests/compose-proof/tailscale-standin/proof.sh",
            "tests/contain-test.sh",
            "tests/containerd-image-store-test.sh",
            "contracts/vectors/app_packages.json",
            "contracts/vectors/release_manifest.json",
            "tests/handle-proof/front.sh",
            "tests/heavy-check-test.sh",
            "tests/image-stub.sh",
            "tests/image-test.sh",
            "tests/imagesuite.py",
            "tests/install-screen-proof/base-image.sh",
            "tests/install-screen-proof/lib.sh",
            "tests/install-screen-proof/prepare.sh",
            "tests/janitor-test.sh",
            "tests/locus-backends-image/vm.py",
            "tests/proxy-hsts/run.sh",
            "tests/release-boot/boot.sh",
            "tests/run-names-test.sh",
            "tests/update-proof/run.sh",
        ],
    ),
    ("hostd", false, &["scripts/measure/hosting/"]),
    (
        "harness",
        true,
        &[
            "Dockerfile",
            "Dockerfile.locus",
            "scripts/lib/image-pin.sh",
            "tests/browser/",
            // How the proof of a server's install reads what `cyfr` prints, and
            // which release there is to install.
            "tests/install-screen-proof/printed*",
            "tests/install-screen-proof/published*",
            "scripts/install.sh",
            "tests/lib/",
            "tests/registry-stand-in/",
            "tests/release-boot/",
            "scripts/lib/run-names.sh",
            "scripts/harness.sh",
            // The pages the stand-in of the account service serves.
            "web/account/dist/",
            // What tests/lib/home.mjs seals by.
            "web/prism/kernel/src/bytes.ts",
            "web/prism/kernel/src/hpke.ts",
        ],
    ),
    (
        "stack",
        false,
        &[
            "scripts/lib/image-pin.sh",
            // What the scan of an image passes over, and what it takes for a
            // secret; and with the image's own file, what it is built from.
            ".trivyignore.yaml",
            "trivy-secret.yaml",
            // How it is given the image that home-image built.
            ".github/actions/built-image/",
            "Cargo.lock",
            "Dockerfile",
            "Dockerfile.dockerignore",
            "apps/codex/go.mod",
            "apps/codex/go.sum",
            "apps/locus/runner/Cargo.toml",
            "web/prism/package-lock.json",
            "contracts/vectors/transport_security.json",
            "crates/cyfrd/",
            // The teller's wire, and what it masks by.
            "crates/prima/src/mask.rs",
            "crates/prima/src/placement.rs",
            "crates/prima/src/teller.rs",
            "crates/teller/",
            ".env.example",
            "Caddyfile",
            "docker-compose.yml",
            "scripts/ci/image-boots.sh",
            "scripts/ci/retry.sh",
            "scripts/prepare-home.sh",
            "scripts/stack-files",
            "scripts/stack-smoke.sh",
            "tests/browser/launch.mjs",
            // What the image is to hold, and what holds it to that.
            "seed/aqua/",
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
            "crates/prima/src/placement.rs",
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
            "crates/aqua/src/tiles.rs",
            "crates/aqua/src/messages.rs",
            "crates/aqua/src/threads.rs",
            "crates/aqua/src/turns.rs",
            "crates/aqua/src/engine.rs",
            "crates/aqua/src/consumers/",
            "crates/sanctum/src/shared_threads.rs",
            "crates/sanctum/src/flow.rs",
            "contracts/catalog/shared_thread.yaml",
            "contracts/catalog/tile.yaml",
            "tests/slice-proof/model.mjs",
            "tests/slice-proof/asked.mjs",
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
            "tests/slice-proof/model.mjs",
            "tests/slice-proof/asked.mjs",
            "tests/slice-proof/websocket.mjs",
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
            "tests/browser/launch.mjs",
            "tests/browser/lib.mjs",
            "tests/browser/device.mjs",
            "crates/sanctum/src/cards*",
            "crates/sanctum/src/deck*",
            "crates/sanctum/src/restore.rs",
            "crates/sanctum/src/standings.rs",
            "crates/emissary/src/chat/",
            "crates/bridges/telegram/",
            "contracts/catalog/",
            "contracts/authority.json",
            "tests/slice-proof/asked.mjs",
            "tests/slice-proof/websocket.mjs",
        ],
    ),
    // Of all it is a proof of, what puts the parts together. Each part has
    // suites of its own, and the whole of it runs at each full check.
    (
        "slice",
        false,
        &[
            "Dockerfile",
            "crates/cyfrd/",
            "scripts/lib/image-pin.sh",
            "tests/slice-proof/",
        ],
    ),
    // The same of the desktop app: its shell; its host and the kernel, which
    // keep two homes apart; and what its proof stands on.
    (
        "desktop",
        false,
        &[
            "Dockerfile",
            "scripts/lib/image-pin.sh",
            "apps/prism/host/",
            "apps/prism/package/linux/",
            "apps/prism/platform/",
            "apps/prism/shell/",
            "tests/prism-app-proof/",
            "tests/slice-proof/stack.mjs",
            "web/prism/kernel/",
            "web/prism/test/browser.mjs",
        ],
    ),
    // The proofs of what a person consents to, what decides it, and what they
    // stand on: the runs of two of them are of a shipped reagent, in Locus's
    // own programs. tests/handle-proof is none of these: only the host's
    // nightly can run it.
    (
        "consent",
        false,
        &[
            "Dockerfile",
            "Dockerfile.locus",
            "scripts/lib/image-pin.sh",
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
            "Dockerfile.locus",
            "scripts/lib/image-pin.sh",
            ".trivyignore.yaml",
            "trivy-secret.yaml",
            "Cargo.lock",
            ".dockerignore",
            "Dockerfile",
            "Dockerfile.dockerignore",
            "apps/codex/go.mod",
            "apps/codex/go.sum",
            "seed/aqua/",
            "seed/entries/",
            "web/prism/package-lock.json",
            "FAIR_SOURCE.md",
            "LICENSE",
            "LICENSES/",
            // What the hosting machine's image carries for the machine's Locus.
            "apps/codex/internal/apparmor/name",
            "apps/locus/keeper/seccomp/container.json",
            "apps/locus/keeper/seccomp/keeper.json",
            "docker-compose.yml",
            // What a home's name is told of TLS.
            "contracts/vectors/transport_security.json",
            "crates/cyfrd/",
            "crates/teller/",
            "enterprise/",
            "scripts/ci/image-boots.sh",
            "scripts/lib/run-names.sh",
            "scripts/release/enterprise.Dockerfile",
            "scripts/release/hosting-image.sh",
            "tests/lib/accounts.mjs",
            "tests/lib/home.mjs",
            "tests/multi-home-smoke/hosted.sh",
            "tests/registry-stand-in/",
            "tests/release-boot/enterprise-compose.sh",
            "tests/release-boot/enterprise-image.sh",
            "tests/release-boot/enterprise.sh",
            "tests/release-boot/fixture.mjs",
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
            "Dockerfile",
            "Dockerfile.locus",
            "scripts/lib/image-pin.sh",
            "contracts/vectors/transport_security.json",
            "crates/emissary/",
            "enterprise/",
            "scripts/lib/run-names.sh",
            // The image the daemon runs from, which is made there too.
            "scripts/release/enterprise.Dockerfile",
            "scripts/release/hosting-image.sh",
            "tests/browser/",
            "tests/lib/accounts.mjs",
            "tests/lib/home.mjs",
            "tests/multi-home-smoke/",
            "tests/registry-stand-in/",
            "tests/release-boot/fixture.mjs",
            "tests/release-boot/release.sh",
            // What tests/lib/home.mjs seals by.
            "web/prism/kernel/",
        ],
    ),
    // A home of an older release, updated to this one: the command line that
    // updates it, what a release is packed from, and every migration a home is
    // opened with (tests/update-proof/choose.sh).
    (
        "update",
        false,
        &[
            ".env.locus.example",
            "Dockerfile",
            "Dockerfile.dockerignore",
            ".dockerignore",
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
            ".env.example",
            "Caddyfile",
            "docker-compose.yml",
            "scripts/ci/apparmor-profile.sh",
            "scripts/ci/containerd-image-store.sh",
            // Which release is the last one, and its schema.
            "scripts/ci/last-schema.sh",
            "scripts/ci/proved-against.sh",
            "scripts/ci/published-releases.sh",
            "scripts/image.sh",
            "scripts/lib/run-names.sh",
            "scripts/release/",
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
            ".trivyignore.yaml",
            "trivy-secret.yaml",
            ".dockerignore",
            "Cargo.lock",
            "Cargo.toml",
            "Dockerfile.locus",
            "rust-toolchain.toml",
            "apps/codex/internal/apparmor/",
            "apps/locus/",
            // What its runner is built of.
            "crates/prima/",
            "wit/",
            "docker-compose.yml",
            "scripts/ci/apparmor-profile.sh",
            "contracts/vectors/authority_wire.json",
            "contracts/vectors/host_api.json",
            "contracts/vectors/keeper_protocol.json",
            "contracts/vectors/locus_pool.json",
            "contracts/vectors/locus_roles.json",
            "contracts/vectors/locus_settings.json",
            "contracts/vectors/runner_control.json",
            "contracts/vectors/runner_relay.json",
            "contracts/vectors/worker_api.json",
            "contracts/vectors/worker_auth.json",
            "tests/imagesuite.py",
            "tests/imagesuite_test.py",
            "tests/lib/redaction.json",
            "tests/locus-runtime-image/",
        ],
    ),
    (
        "builder",
        false,
        &[
            "scripts/lib/image-pin.sh",
            ".dockerignore",
            "Dockerfile.locus",
            "apps/codex/internal/apparmor/",
            "apps/locus/",
            "docker-compose.yml",
            "scripts/builder-smoke.py",
            "scripts/ci/apparmor-profile.sh",
            "scripts/ci/image-boots.sh",
            "tests/builder-image/",
            "contracts/vectors/keeper_protocol.json",
            "contracts/vectors/locus_builds.json",
            "contracts/vectors/locus_pool.json",
            "contracts/vectors/locus_roles.json",
            "contracts/vectors/locus_settings.json",
            "tests/fixtures/residue-canary.go",
            "tests/imagesuite.py",
            "tests/imagesuite_test.py",
            "tests/lib/redaction.json",
        ],
    ),
    (
        "backends",
        false,
        &[
            "scripts/lib/image-pin.sh",
            "Dockerfile",
            "Dockerfile.dockerignore",
            ".dockerignore",
            "Dockerfile.locus",
            "apps/codex/internal/apparmor/",
            "apps/locus/",
            "crates/cyfrd/",
            // What a home asks of these backends, and the programs they run: one
            // job of the suite has a home beside them.
            "crates/opus/src/locus.rs",
            "crates/opus/src/locus/",
            "crates/opus/src/programs/",
            "docker-compose.yml",
            "scripts/ci/apparmor-profile.sh",
            "contracts/vectors/brain_wire.json",
            "contracts/vectors/locus_backends.json",
            "contracts/vectors/locus_pool.json",
            "contracts/vectors/locus_roles.json",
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
            "Dockerfile.locus",
            "scripts/lib/image-pin.sh",
            "Dockerfile",
            "Dockerfile.dockerignore",
            "apps/codex/",
            "apps/locus/keeper/seccomp/container.json",
            "apps/locus/keeper/seccomp/keeper.json",
            "crates/cyfrd/",
            "crates/emissary/",
            ".env.example",
            "docker-compose.yml",
            "scripts/ci/apparmor-profile.sh",
            "scripts/ci/retry.sh",
            "tests/browser/device.mjs",
            "tests/browser/lib.mjs",
            "tests/browser/redact.mjs",
            "contracts/vectors/link.json",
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
            "scripts/lib/image-pin.sh",
            ".env.locus.example",
            "Dockerfile",
            "Dockerfile.dockerignore",
            ".dockerignore",
            "Dockerfile.locus",
            "apps/codex/",
            "apps/locus/",
            "contracts/vectors/host_control.json",
            "contracts/vectors/transport_security.json",
            "crates/cyfrd/",
            "crates/teller/",
            ".env.example",
            "Caddyfile",
            "docker-compose.yml",
            "scripts/ci/apparmor-profile.sh",
            "scripts/ci/containerd-image-store.sh",
            "scripts/ci/retry.sh",
            "scripts/lib/run-names.sh",
            "scripts/release/",
            "tests/browser/lib.mjs",
            "tests/browser/redact.mjs",
            "tests/compose-proof/",
            "contracts/vectors/access.json",
            "contracts/vectors/locus_roles.json",
            "contracts/vectors/restore_barrier.json",
            "tests/lib/accounts.mjs",
            "tests/lib/candidate-release.sh",
            "tests/lib/home.mjs",
            "tests/registry-stand-in/",
        ],
    ),
];

/// What starts the one release cell and its outside world for the proofs of
/// `CELL_PROOFS`.
const CELL: [&str; 18] = [
    "Dockerfile",
    "Dockerfile.locus",
    "tests/teller-proof/cell.sh",
    "tests/teller-proof/home.mjs",
    "tests/lib/home.mjs",
    "tests/lib/accounts.mjs",
    "tests/release-boot/fixture.mjs",
    "tests/release-boot/release.sh",
    "tests/registry-stand-in/standin.py",
    "crates/cyfr-fixture/",
    "crates/cyfrd/",
    "crates/emissary/src/sync.rs",
    "crates/sanctum/src/gate.rs",
    "crates/sanctum/src/authority.rs",
    "crates/sanctum/src/live.rs",
    "crates/sanctum/src/custody.rs",
    "scripts/lib/image-pin.sh",
    "scripts/locus-bins.sh",
];
const CELL_PROOFS: [&str; 4] = ["teller", "shared-thread", "chat", "card"];

/// What the generator writes for each family into `cyfrd`: another entry of
/// a table, which its own tests hold, and no other program.
const ROSTER: &str = "crates/cyfrd/src/gen/";
/// The same of the kernel's allowlist: the kernel's own tests hold it, and
/// no ring is another's for it.
const ALLOWED: &str = "web/prism/kernel/src/gen/";

const PRISM: &str = "web/prism/";
/// The suites of Prism's parts there, which one job runs.
const PRISM_PARTS: [&str; 3] = ["prism-kernel", "prism-rings", "prism-app"];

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
        if gone || OF_EVERY_CRATE.iter().any(|it| is_at(path, it)) {
            changed.extend(all());
        }
        for (folder, readers) in READ_BY {
            if is_at(path, folder) {
                changed.extend(readers.iter().map(|it| (*it).to_owned()));
            }
        }
        affected.suites.extend(suites(path));
    }
    if contract {
        let readers = SUITES.iter().filter(|(_, reads_wires, _)| *reads_wires);
        affected.suites.extend(readers.map(|(name, ..)| *name));
    }
    changed.retain(|name| !APART.contains(&&**name));
    for member in &workspace.members {
        if APART.contains(&&*member.name) {
            continue;
        }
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

/// Whether `path` is of `place`: that file, in that folder, or begins so.
fn is_at(path: &str, place: &str) -> bool {
    match place.strip_suffix('*') {
        Some(begins) => path.starts_with(begins),
        None if place.ends_with('/') => path.starts_with(place),
        None => path == place,
    }
}

fn suites(path: &str) -> impl Iterator<Item = &'static str> {
    let is_in = move |places: &[&str]| places.iter().any(|place| is_at(path, place));
    let cell = is_in(&CELL);
    // What is of no one part of Prism is of them all, whoever else reads it:
    // its build, its types and the tests of the three together.
    let of_a_part =
        |(name, _, places): &(&str, bool, &[&str])| PRISM_PARTS.contains(name) && is_in(places);
    let shared = path.starts_with(PRISM) && !SUITES.iter().any(of_a_part);
    SUITES
        .into_iter()
        .filter(move |(name, reads_wires, places)| {
            if path.starts_with(ROSTER) || path.starts_with(ALLOWED) && *name == "prism-rings" {
                return false;
            }
            (cell && CELL_PROOFS.contains(name))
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
        let crates: [(&str, &str, &[&str]); 8] = [
            ("cyfr-runner", "apps/locus/runner", &["prima"]),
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
                let up = "../".repeat(folder.split('/').count());
                manifest += &format!("{on} = {{ path = '{up}crates/{on}' }}\n");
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

    const WIRED: &str = "account codex harness keeper prism-kernel prism-native runner";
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

    /// The runner is built by itself: its suite is told of a change of it, or of
    /// what it is built of, and no list of crates is.
    #[test]
    fn the_runner_is_checked_by_its_suite_and_named_among_no_crates() {
        let its_own = of(&["apps/locus/runner/src/main.rs"]);
        assert_eq!(its_own[..2], ["", ""]);
        for path in [
            "apps/locus/runner/src/main.rs",
            "crates/prima/Cargo.toml",
            "crates/prima/src/seal.rs",
            "crates/prima/src/locus/worker.rs",
            "Cargo.toml",
            "Cargo.lock",
            "rust-toolchain.toml",
            "wit/host.wit",
        ] {
            let [changed, packages, suites] = of(&[path]);
            assert!(suites.split(' ').any(|it| it == "runner"), "{path}");
            assert!(!format!("{changed} {packages}").contains("cyfr-runner"));
        }
        // Its image too, whose build has the lockfile and the whole of Prima.
        for path in [
            "Cargo.toml",
            "Cargo.lock",
            "crates/prima/Cargo.toml",
            "crates/prima/src/net.rs",
            "crates/prima/src/seal.rs",
            "crates/prima/src/locus/worker.rs",
            "wit/host.wit",
        ] {
            let [_, _, suites] = of(&[path]);
            assert!(suites.split(' ').any(|it| it == "locus"), "{path}");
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
        let beside = of(&["contracts/catalog/note.yaml"]);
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
            (
                "tests/browser/lib.mjs",
                "card compose consent harness homes link",
            ),
            ("crates/opus/src/locus/backends/mod.rs", "backends"),
            ("crates/opus/src/programs/server.rs", "backends"),
            ("crates/opus/src/rows.rs", ""),
            (
                "apps/prism/platform/src/linux/keyring.rs",
                "desktop prism-native",
            ),
            (
                "tests/browser/launch.mjs",
                "card consent harness homes prism-rings stack",
            ),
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
            ("crates/aqua/src/tiles.rs", "shared-thread"),
            (
                "contracts/catalog/tile.yaml",
                "card prism-native shared-thread",
            ),
            (
                "tests/release-boot/release.sh",
                "card chat consent harness homes hosting shared-thread teller",
            ),
            ("tests/release-boot/release-test.sh", "consent harness"),
            ("crates/bridges/slack/src/lib.rs", "chat"),
            ("tests/slice-proof/model.mjs", "chat shared-thread slice"),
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
            (
                "apps/codex/go.mod",
                "codex compose hosting link stack update",
            ),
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
            (
                "Dockerfile.locus",
                "backends builder card chat compose consent harness homes hosting link locus seed shared-thread teller tooling update",
            ),
            (
                ".dockerignore",
                "backends builder compose hosting locus seed update",
            ),
            (
                "scripts/ci/apparmor-profile.sh",
                "backends builder compose keeper link locus tooling update",
            ),
            (
                "wit/host.wit",
                "account codex harness keeper locus prism-kernel prism-native runner stack",
            ),
            (
                "crates/prima/src/json.rs",
                "account codex harness keeper locus prism-kernel prism-native runner",
            ),
            // An operation's own files are no wire.
            ("contracts/generated/conformance/message.json", ""),
            ("crates/primary/src/lib.rs", ""),
            (
                "web/prism/kernel/src/shell.ts",
                "desktop homes prism-kernel prism-rings update",
            ),
            // The account pages have their colours from it.
            (
                "web/prism/kernel/src/tokens.css",
                "account desktop homes prism-kernel prism-rings update",
            ),
            (
                "web/prism/kernel/src/gen/allow/thread.ts",
                "desktop homes prism-kernel update",
            ),
            (
                "contracts/vectors/transport_security.json",
                "compose homes hosting stack",
            ),
            ("contracts/vectors/host_control.json", "compose"),
            (
                "web/prism/kernel/src/bytes.ts",
                "desktop harness homes prism-kernel prism-rings update",
            ),
            (
                "web/prism/kernel/src/hpke.ts",
                "desktop harness homes prism-kernel prism-rings update",
            ),
            ("scripts/rings.sh", "prism-rings tooling"),
            ("scripts/measure/hosting/hostd/main.go", "hostd tooling"),
            ("scripts/measure/measure.py", "tooling"),
            ("tests/slice-proof/proof.mjs", "slice"),
            ("tests/slice-proof/stack.mjs", "desktop slice"),
            ("tests/prism-app-proof/hand.py", "desktop"),
            ("scripts/harness.sh", "harness tooling"),
            ("tests/browser/harness.sh", "consent harness homes tooling"),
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
                "compose harness homes hosting tooling update",
            ),
            ("tests/image-pin-test.sh", "tooling"),
            (
                "scripts/lib/image-pin.sh",
                "backends builder card chat compose consent desktop harness homes hosting link shared-thread slice stack teller tooling",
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
                "tests/release-boot/enterprise.sh",
                "consent harness hosting",
            ),
            (
                "tests/release-boot/enterprise-compose.sh",
                "consent harness hosting",
            ),
            (
                "tests/release-boot/enterprise-image.sh",
                "consent harness hosting",
            ),
            ("tests/multi-home-smoke/hosted.sh", "homes hosting"),
            ("tests/multi-home-smoke/smoke.mjs", "homes"),
            ("tests/update-proof/run.sh", "tooling update"),
            ("tests/install-screen-proof/run.sh", ""),
            ("enterprise/internal/route/route.go", "homes hosting"),
            (
                "scripts/release/enterprise.Dockerfile",
                "compose homes hosting tooling update",
            ),
            (
                "scripts/release/hosting-image.sh",
                "compose homes hosting tooling update",
            ),
            (
                "scripts/release/scaffold.sh",
                "codex compose tooling update",
            ),
            (
                "web/prism/kernel/static/index.html",
                "codex desktop homes prism-kernel prism-rings update",
            ),
            (
                "web/prism/package-lock.json",
                "hosting prism-app prism-kernel prism-rings stack",
            ),
            ("crates/emissary/src/site.rs", "homes link"),
            (
                "crates/emissary/migrations/0001_bridge_cursors.sql",
                "homes link update",
            ),
            ("crates/arca/src/schema/0003_outbox_age.sql", "codex update"),
            ("crates/arca/src/open.rs", "codex"),
            ("crates/arca/tests/open.rs", ""),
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
            ("tests/identity-proof/lib.sh", "consent"),
            ("tests/approval-proof/proof.mjs", "consent"),
            ("tests/handle-proof/run.sh", ""),
            ("web/account/dist/new.html", "account consent harness"),
            ("seed/aqua/aqua.md", "hosting seed stack"),
            (
                "seed/entries/local/t/canvas/0.15.6/index.html",
                "consent hosting seed stack",
            ),
            (
                "seed/entries/local/r/openai/2.1.1/reagent.wasm",
                "consent hosting runner seed stack",
            ),
            ("crates/sanctum/src/people.rs", "account consent"),
            ("crates/sanctum/src/shares.rs", "consent"),
            (
                "crates/sanctum/migrations/0001_authority.sql",
                "consent update",
            ),
            (
                "scripts/locus-bins.sh",
                "card chat consent runner shared-thread teller tooling",
            ),
            ("tests/release-boot-test.sh", ""),
            (
                "crates/teller/src/process.rs",
                "compose hosting stack teller",
            ),
            (
                "crates/prima/src/placement.rs",
                "account codex harness keeper locus prism-kernel prism-native runner stack teller",
            ),
            (
                "crates/prima/src/teller.rs",
                "account codex harness keeper locus prism-kernel prism-native runner stack teller",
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
                "Dockerfile",
                "backends card chat compose consent desktop harness homes hosting link shared-thread slice stack teller tooling update",
            ),
            (
                "Dockerfile.dockerignore",
                "backends compose hosting link stack tooling update",
            ),
            (".env.locus.example", "compose update"),
            ("scripts/image.sh", "tooling update"),
            (
                "scripts/ci/containerd-image-store.sh",
                "compose tooling update",
            ),
            ("scripts/ci/retry.sh", "compose link stack tooling"),
            ("scripts/ci/last-schema.sh", "tooling update"),
            ("scripts/ci/proved-against.sh", "tooling update"),
            ("scripts/ci/published-releases.sh", "tooling update"),
            (
                "apps/locus/keeper/seccomp/keeper.json",
                "backends builder compose hosting keeper link locus runner update",
            ),
            (
                "apps/locus/keeper/seccomp/container.json",
                "backends builder codex compose hosting keeper link locus runner update",
            ),
            (
                "apps/codex/internal/apparmor/name",
                "backends builder codex compose hosting keeper link locus update",
            ),
            // Each holds the other to what it names: the command that loads the
            // profile, and the profile's own name and rules.
            (
                "apps/locus/keeper/internal/stage/confinement_linux.go",
                "backends builder codex compose keeper locus runner update",
            ),
            (
                "apps/locus/keeper/internal/stage/space_linux.go",
                "backends builder compose keeper locus runner update",
            ),
            (
                "apps/codex/internal/apparmor/cyfr-locus",
                "backends builder codex compose keeper link locus update",
            ),
            (
                "seed/entries/local/t/canvas/0.15.6/package-lock.json",
                "consent hosting seed stack",
            ),
            (
                "seed/entries/local/r/http/2.0.4/src/Cargo.lock",
                "consent hosting runner seed stack",
            ),
            ("README.md", "codex"),
            (".github/logo.png", "tooling"),
            ("FAIR_SOURCE.md", "hosting"),
            ("LICENSE", "hosting"),
            ("LICENSES/FSL-1.1-Apache-2.0.txt", "hosting"),
            // The native client is a part of no proof here, and has a suite.
            ("apps/prism/host/src/realm.rs", "desktop prism-native"),
            ("apps/prism/host/src/gen/catalog.rs", "desktop prism-native"),
            (
                "apps/prism/shell/capabilities/main.json",
                "desktop prism-native",
            ),
            (
                "apps/prism/shell/tauri.conf.json",
                "codex desktop prism-native",
            ),
            ("apps/prism/Cargo.lock", "prism-native"),
            ("apps/prisma/src/lib.rs", ""),
            // What the client's workspace is held to the home's in.
            ("Cargo.toml", "locus prism-native runner"),
            ("Cargo.lock", "hosting locus runner stack"),
            ("deny.toml", "prism-native"),
            ("rust-toolchain.toml", "locus prism-native runner seed"),
            ("scripts/prepare-home.sh", "stack tooling"),
            (".env.example", "codex compose link stack update"),
            (
                "docker-compose.yml",
                "backends builder codex compose hosting link locus stack tooling update",
            ),
            ("Caddyfile", "compose stack update"),
            // A vector's own readers; that it is a contract is told below.
            (
                "contracts/vectors/locus_pool.json",
                "backends builder locus",
            ),
            (
                "contracts/vectors/locus_roles.json",
                "backends builder compose locus",
            ),
            ("contracts/vectors/locus_backends.json", "backends"),
            ("contracts/vectors/locus_builds.json", "builder"),
            ("contracts/vectors/worker_auth.json", "locus"),
            ("contracts/vectors/access.json", "compose"),
            ("contracts/vectors/link.json", "link"),
            ("tests/proxy-hsts/run.sh", "stack tooling"),
            // A scan of an image reads both.
            (".trivyignore.yaml", "hosting locus stack"),
            ("trivy-secret.yaml", "hosting locus stack"),
            // A program's own workflow is run by its suite, and each is CI's.
            (".github/workflows/codex-ci.yml", "codex tooling"),
            (".github/workflows/keeper-ci.yml", "keeper tooling"),
            (".github/workflows/suites.yml", "tooling"),
            (".github/dependabot.yml", "tooling"),
            (".github/actions/locus-bins/action.yml", "runner tooling"),
            (".github/actions/built-image/action.yml", "stack tooling"),
            ("scripts/janitor.sh", "tooling"),
            ("scripts/runner.sh", "runner tooling"),
            ("scripts/wac.sh", "runner tooling"),
            ("scripts/test-reagents.sh", "seed tooling"),
            ("scripts/lib/contain.sh", "seed tooling"),
            ("scripts/builder-smoke.py", "builder tooling"),
            ("scripts/ci/image-boots.sh", "builder hosting stack tooling"),
            ("tests/janitor-test.sh", "tooling"),
            ("tests/apt-key-release/InRelease", "tooling"),
            ("tests/wac-test.sh", "runner"),
            ("tests/wasm/probe/src/lib.rs", "card runner teller"),
            (
                "apps/locus/keeper/internal/builds/builder.go",
                "backends builder compose keeper locus runner seed update",
            ),
            ("tests/install-screen-proof/printed.sh", "harness"),
            ("tests/install-screen-proof/published.sh", "harness"),
            ("scripts/install.sh", "harness tooling"),
            // The account pages, and what they say of a home.
            ("web/account/src/pages/new.js", "account consent"),
            ("web/account/test/pages.test.mjs", "account consent"),
            ("web/accounts/src/pages/new.js", ""),
            ("web/account/build.mjs", "account consent"),
            ("tests/tailnet-real/run.sh", "stack"),
            ("tests/link-proof/run.sh", "link"),
            (
                "apps/codex/cmd/cyfr-link/main.go",
                "codex compose link update",
            ),
            ("tests/compose-proof/run.sh", "compose tooling"),
            ("tests/imagesuite.py", "backends builder locus tooling"),
            ("tests/imagesuite_test.py", "backends builder locus"),
            ("tests/builder-image/stack.py", "builder"),
            ("tests/locus-backends-image/e2e.py", "backends"),
            ("tests/locus-runtime-image/stack.py", "locus"),
            ("web/prism/app/src/gen/thread.ts", "prism-app prism-rings"),
            (
                "web/prism/package.json",
                "prism-app prism-kernel prism-rings",
            ),
            (
                "web/prism/test/rings.test.ts",
                "prism-app prism-kernel prism-rings",
            ),
        ] {
            assert_eq!(of(&[path])[2], suites, "{path}");
        }
        // What a contract is, and which are the fortress lane's, is not told
        // by a path alone (tests/lane.rs).
        assert_eq!(with(&["contracts/vectors/x.json"], true)[2], WIRED);
        let two = of(&["web/prism/kernel/src/main.ts", "web/prism/app/x.ts"]);
        assert_eq!(
            two[2],
            "desktop homes prism-app prism-kernel prism-rings update"
        );
    }

    /// The tracked files `specs` match, by git, whose patterns they are.
    fn tracked(specs: &[&str]) -> Vec<String> {
        let listed = std::process::Command::new("git")
            .args(["-C", concat!(env!("CARGO_MANIFEST_DIR"), "/../..")])
            .args(["ls-files", "-z", "--"])
            .args(specs)
            .output()
            .unwrap();
        assert!(listed.status.success() && !listed.stdout.is_empty());
        let listed = String::from_utf8(listed.stdout).unwrap();
        listed.split_terminator('\0').map(str::to_owned).collect()
    }

    /// The files a Dockerfile copies out of the checkout, and itself.
    fn copied(name: &str, dockerfile: &str) -> Vec<String> {
        let mut files = vec![name.to_owned()];
        for line in dockerfile.lines() {
            let Some(copy) = line.strip_prefix("COPY ") else {
                continue;
            };
            let (flags, mut paths): (Vec<&str>, Vec<&str>) = copy
                .split_whitespace()
                .partition(|word| word.starts_with("--"));
            paths.pop().unwrap();
            let from = flags.iter().find_map(|flag| flag.strip_prefix("--from="));
            let context = match from {
                None => "",
                // The build context that is the hosting daemon's module.
                Some("hosting") => "enterprise/",
                Some(_) => continue,
            };
            files.extend(paths.iter().map(|path| format!("{context}{path}")));
        }
        files
    }

    /// The suites that scan an image `path` goes into.
    fn scanned_with(path: &str) -> Vec<&'static str> {
        let home = copied("Dockerfile", include_str!("../../../Dockerfile"));
        let locus = copied(
            "Dockerfile.locus",
            include_str!("../../../Dockerfile.locus"),
        );
        let daemon = "scripts/release/enterprise.Dockerfile";
        let daemon = copied(
            daemon,
            include_str!("../../../scripts/release/enterprise.Dockerfile"),
        );
        let is_in = |files: &[String]| {
            files.iter().any(|file| {
                path == file || path.starts_with(&format!("{}/", file.trim_end_matches('/')))
            })
        };
        // The hosting machine's image is the home's, and what hosting adds.
        [
            ("hosting", is_in(&home) || is_in(&daemon)),
            ("locus", is_in(&locus)),
            ("stack", is_in(&home)),
        ]
        .into_iter()
        .filter_map(|(suite, is_in)| is_in.then_some(suite))
        .collect()
    }

    /// Whether the scan of an image blocks a change is by the files of
    /// scripts/ci/world-checks.sh, and whether it runs is by the suites here.
    /// Each file that makes it block starts the scan of every image it goes
    /// into, and each that says which release of what an image is built of makes
    /// it block: by the Dockerfiles, so that no list is kept of either.
    #[test]
    fn what_makes_a_scan_block_and_what_starts_it_are_the_same() {
        for (path, images) in [
            ("Cargo.lock", &["hosting", "locus", "stack"][..]),
            ("apps/codex/go.mod", &["hosting", "stack"]),
            ("web/prism/package-lock.json", &["hosting", "stack"]),
            (
                "seed/entries/local/r/x/1.0.0/src/Cargo.lock",
                &["hosting", "stack"],
            ),
            // No home is given a tincture.
            ("seed/entries/local/t/x/1.0.0/package-lock.json", &[]),
            ("enterprise/go.mod", &["hosting"]),
            ("scripts/release/enterprise.Dockerfile", &["hosting"]),
            ("rust-toolchain.toml", &["locus"]),
            // The native client is in none.
            ("apps/prism/Cargo.lock", &[]),
            ("Cargo.lock.bak", &[]),
        ] {
            assert_eq!(scanned_with(path), images, "{path}");
        }

        let script = include_str!("../../../scripts/ci/world-checks.sh");
        let (_, specs) = script
            .split_once("git diff --quiet HEAD^1 HEAD -- ")
            .unwrap();
        let (specs, _) = specs.split_once("; then").unwrap();
        let specs: Vec<&str> = specs
            .split_whitespace()
            .filter(|word| *word != "\\")
            .map(|word| word.trim_matches('\''))
            .collect();
        let blocks = tracked(&specs);
        for path in &blocks {
            let suites = &of(&[path])[2];
            for image in scanned_with(path) {
                assert!(
                    suites.split(' ').any(|suite| suite == image),
                    "{path} makes a scan block and does not start {image}, but: {suites}"
                );
            }
        }

        // A go.sum chooses nothing: go.mod names the release of each module.
        let pins = tracked(&[
            ":(glob)**/Cargo.lock",
            ":(glob)**/go.mod",
            ":(glob)**/package-lock.json",
            ":(glob)**/rust-toolchain.toml",
        ]);
        for path in pins {
            // A crate's fuzzing has a lockfile of its own beside it, which no
            // program of an image is built by.
            let fuzzing = path.starts_with("crates/") && path.ends_with("/fuzz/Cargo.lock");
            if !fuzzing && !scanned_with(&path).is_empty() {
                assert!(blocks.contains(&path), "{path} makes no scan block");
            }
        }
    }

    const FAST: &str = include_str!("../../../.github/workflows/fast-product.yml");

    /// What an output of the fast lane's `classify` is, on one line.
    fn written(output: &str) -> String {
        let workflow: serde_yaml_ng::Value = serde_yaml_ng::from_str(FAST).unwrap();
        let text = workflow["jobs"]["classify"]["outputs"][output].as_str();
        let words: Vec<&str> = text.unwrap().split_whitespace().collect();
        words.join(" ")
    }

    fn is_one(suite: &str) -> String {
        format!("contains(format(' {{0}} ', steps.change.outputs.suites), ' {suite} ')")
    }

    /// Two suites are workflows of their own, which main starts by paths that
    /// they name themselves: each of those starts the suite on a pull request.
    #[test]
    fn what_starts_a_workflow_on_main_starts_its_suite_before() {
        for (suite, workflow) in [
            (
                "codex",
                include_str!("../../../.github/workflows/codex-ci.yml"),
            ),
            (
                "keeper",
                include_str!("../../../.github/workflows/keeper-ci.yml"),
            ),
        ] {
            let workflow: serde_yaml_ng::Value = serde_yaml_ng::from_str(workflow).unwrap();
            let paths = workflow["on"]["push"]["paths"].as_sequence().unwrap();
            assert!(!paths.is_empty());
            for path in paths {
                let path = path.as_str().unwrap().replace("/**", "/any");
                let suites = &with(&[&path], path.starts_with("contracts/"))[2];
                assert!(
                    suites.split(' ').any(|it| it == suite),
                    "{path} starts {suite} on main, and before a merge: {suites}"
                );
            }
        }
    }

    /// The account pages have a job of the fast lane, and each suite that is
    /// neither theirs nor Prism's has one of suites.yml, by its whole name.
    #[test]
    fn each_other_suite_has_a_job() {
        let account = format!("${{{{ {} }}}}", is_one("account"));
        assert_eq!(written("run_account"), account);
        let suites = include_str!("../../../.github/workflows/suites.yml");
        let suites: serde_yaml_ng::Value = serde_yaml_ng::from_str(suites).unwrap();
        let jobs = suites["jobs"].as_mapping().unwrap();
        for (name, ..) in SUITES {
            if name == "account" || name.starts_with("prism-") && name != "prism-rings" {
                continue;
            }
            let word = format!("contains(format(' {{0}} ', inputs.suites), ' {name} ')");
            assert!(
                jobs.values().any(|job| job["if"] == word.as_str()),
                "{name}"
            );
        }
    }

    /// A place that is not there selects nothing and says nothing of it. Each
    /// is in this tree: a folder where it ends as one, some file or folder that
    /// begins so where it ends in `*`, and else that file.
    #[test]
    fn every_place_is_in_this_tree() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
        let is_there = |place: &str| {
            let Some(begins) = place.strip_suffix('*') else {
                let at = root.join(place);
                return if place.ends_with('/') {
                    at.is_dir()
                } else {
                    at.is_file()
                };
            };
            let (folder, name) = begins.rsplit_once('/').unwrap_or((".", begins));
            std::fs::read_dir(root.join(folder)).is_ok_and(|entries| {
                entries
                    .flatten()
                    .any(|entry| entry.file_name().to_string_lossy().starts_with(name))
            })
        };
        for gone in [
            "crates/gone/",
            "Cargo.toml/",
            "tests/gone.sh",
            "tests/gone*",
            "gone/lib.rs",
            "Cargo",
            "crates/sanctum",
        ] {
            assert!(!is_there(gone), "{gone}");
        }
        let places = OF_EVERY_CRATE
            .into_iter()
            .chain(READ_BY.map(|(place, _)| place))
            .chain(WIRES)
            .chain(
                SUITES
                    .into_iter()
                    .flat_map(|(.., places)| places.iter().copied()),
            )
            .chain(CELL)
            .chain([ROSTER, ALLOWED, PRISM]);
        let gone: Vec<&str> = places.filter(|place| !is_there(place)).collect();
        assert_eq!(gone, [""; 0], "they are not in this tree");
    }

    /// Whatever a crate is built or tested from, outside of its own folder,
    /// changes that crate.
    #[test]
    fn a_file_that_a_crate_includes_changes_it() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
        let root = root.canonicalize().unwrap();
        let workspace = Workspace::read(&root).unwrap();
        let (mut sources, mut read, mut unsaid) = (vec![root.join("crates")], 0, Vec::new());
        while let Some(at) = sources.pop() {
            if at.is_dir() {
                let entries = std::fs::read_dir(at).unwrap();
                sources.extend(entries.map(|entry| entry.unwrap().path()));
                continue;
            }
            if at.extension().is_none_or(|it| it != "rs") {
                continue;
            }
            let text = std::fs::read_to_string(&at).unwrap();
            let named = |from: &std::path::Path| {
                from.strip_prefix(&root)
                    .unwrap()
                    .to_string_lossy()
                    .into_owned()
            };
            // What is of no crate is of every one (`OF_EVERY_CRATE`).
            let Some(reader) = workspace.holding(&named(&at)) else {
                continue;
            };
            let reader = &reader.name;
            for included in included(&text) {
                let Ok(file) = at.parent().unwrap().join(included).canonicalize() else {
                    continue;
                };
                let file = named(&file);
                read += 1;
                if !by(&workspace, std::slice::from_ref(&file), false)
                    .changed
                    .contains(reader)
                {
                    unsaid.push(format!("{file} is read by {reader}"));
                }
            }
        }
        assert!(read > 30, "{read}");
        assert_eq!(unsaid, [""; 0]);
    }

    /// What `text` has the compiler read in, each as it is written.
    fn included(text: &str) -> impl Iterator<Item = &str> {
        let calls = ["include_str!(", "include_bytes!("];
        let calls = calls.into_iter().flat_map(|call| text.split(call).skip(1));
        calls.filter_map(|rest| rest.trim_start().strip_prefix('"')?.split('"').next())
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

        let any = PRISM_PARTS.map(is_one).join(" || ");
        assert_eq!(written("run_prism"), format!("${{{{ {any} }}}}"));
        let native = is_one("prism-native");
        assert_eq!(
            written("run_prism_native"),
            format!("${{{{ github.event_name == 'push' || {native} }}}}")
        );
    }
}
