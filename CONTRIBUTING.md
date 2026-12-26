# Contributing to CYFR

Thanks for your interest in improving CYFR. Issues and pull requests are
welcome.

## Licensing of contributions

Every contribution is made under **Apache-2.0**, whichever file it changes.
By submitting a contribution, you license it under Apache-2.0. There is no
separate CLA and no sign-off requirement.

CYFR Works Inc. distributes the repository per directory (see
[`LICENSE`](LICENSE) and [`FAIR_SOURCE.md`](FAIR_SOURCE.md)):

- Files under `apps/enterprise/**`, the hosting application, and under
  `enterprise/**`, the hosting daemon, ship as
  **FSL-1.1-Apache-2.0**. A contribution merged into one of them is
  distributed as part of that file under FSL-1.1-Apache-2.0, as section 4
  of Apache-2.0 permits.
- CYFR's own files everywhere else ship as **Apache-2.0**. Third parties'
  code and media in the tree keep the licenses they carry.

## New files

Open every source file with the SPDX header that matches the directory it
lives in, after a shebang line if it has one, in the file's own comment
syntax:

```
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
```

(use `FSL-1.1-Apache-2.0` only for files inside `apps/enterprise/` and
`enterprise/`).

The `license-lint` workflow checks this on every pull request with
[`scripts/ci/license-boundary.py`](scripts/ci/license-boundary.py). A
header is a line holding only the SPDX identifier, with at most a comment
opener before it and a closer after it. Every Elixir, Go, Python,
JavaScript and WIT file must carry exactly one header in its first five
lines, every line before it blank, a shebang, an XML declaration, a
doctype, or begun by a comment opener or closer: `FSL-1.1-Apache-2.0`
under `apps/enterprise/` and `enterprise/`, `Apache-2.0` elsewhere, but for
the paths the script names as not checked. No file outside those two may
hold an FSL header line, and none inside them a header line of another
license, but for the files the script names as examples. Nothing under
`apps/`, `crates/`, `web/` or `contracts/` may depend on either of them. Each image's Dockerfile
must set the `org.opencontainers.image.licenses` label to `Apache-2.0` on
every line that sets it, at least once after its last `FROM` line; a
comment line sets nothing.

## Running from source

`scripts/dev-stack.sh`, from the checkout, runs CYFR from source the way an
install runs it: Prism, the server and live reload from `mix phx.server`,
and Locus with its runtime, builds and backends (stdio MCP servers) roles
under `cyfr-locus`, with the shipped security options and its egress
guard, run from this tree's Locus image,
and a cyfr.run of its own on this machine as its registry and account
service. Besides the setup the next section names (the pinned
`wasm-tools`, the prebuilt binaries and the tailwind CLI), it needs Docker
with its compose plugin, `python3`, `openssl`, a host that allows
unprivileged user namespaces (`docker-compose.yml`'s `locus` service
says why), on a host with AppArmor this checkout's profile
`apps/codex/internal/apparmor/cyfr-locus` loaded under the name the file
`name` beside it holds (the loop refuses before anything starts
otherwise, naming the one command, and again after a change to that
file, which is a new name), and a checkout of
[cyfr.run](https://github.com/cyfrworks/cyfr.run) beside this one
(`../cyfr.run`), or wherever `DEV_STACK_CYFR_RUN` names.

**The local cyfr.run.** A CYFR always names a registry and calls it, and
development takes the release's path: the loop's server names
`cyfr.test` as its registry, `registry.cyfr.test` as its OCI registry and
`https://cyfr.test` as its account service, whatever `.env` says, and
prints them as it starts. They are cyfr.run's own local stack (Caddy, the
`cyfrrun` server, Zot and its PostgreSQL, as that checkout's
`docker-compose.yml` merges them), run under the compose project
`cyfr-run-dev`, which serves both names on `127.0.0.1:443`. It is built
and run from the checkout's committed HEAD: the loop exports that
commit's tracked files into
`~/.local/state/cyfr-dev-stack/cyfr-run/<commit>` and runs compose there,
and prints the commit as it starts. An uncommitted change in the
checkout is not in the stack, and a new commit there rebuilds it at the
next start. Nothing in the export reaches outside it: the loop refuses a
commit holding a symbolic link, or a compose file binding a path, whose
real path leaves the export, and it removes only the exports it made
(named for a commit and holding its marker), naming anything else it
finds there. A `.env` that is tracked in that repository is exported with
the rest and can enter the builder's cache; the loop's own env file keeps
it out of the services. The accounts, names and entries a loop makes exist
there alone, and nothing the loop does reaches the public cyfr.run. A
`mix` boot outside the loop names the public cyfr.run, as a release does,
unless `.env` names others: the loop is how a developer stays on this
machine.
Nothing is seeded: a new athanor's reagents and tinctures ship with CYFR, so
a fresh sign-in pulls nothing, and the Compendium page pushes into the local
registry when that is what you test. Its admin pages are at
https://cyfr.test/admin; the first administrator is made once at
`https://cyfr.test/admin/bootstrap?token=<ADMIN_TOKEN>`, the token the
loop mints into the machine's dev-stack directory,
`~/.local/state/cyfr-dev-stack/cyfr-run.env` (under `XDG_STATE_HOME` when
it is set, mode 0700), beside the copy of Caddy's certificate authority,
`cyfr-run-root.crt`. Nothing is written into the cyfr.run checkout, and
none of its untracked files, its `.env` among them, reaches the stack or
its images.

One machine runs one local cyfr.run, shared by every worktree's loop: a
loop starts it when it is not running and leaves it running when it
stops, and no worktree's `down` stops it. `docker compose -p cyfr-run-dev
down` stops it for good and keeps its accounts;
`docker compose -p cyfr-run-dev down -v` resets it, deleting every
account, name and entry in it.

Three things are set once per machine, with administrator rights; the
loop checks each and never does it, and refuses with the command until it
is done:

- both names resolve to 127.0.0.1 alone (`::1` beside it is accepted), and to no other address:
  `echo '127.0.0.1 cyfr.test registry.cyfr.test' | sudo tee -a /etc/hosts`;
- Docker publishes `127.0.0.1:443`, which rootful Docker and Docker
  Desktop do as they are; rootless Docker needs
  `echo net.ipv4.ip_unprivileged_port_start=443 | sudo tee /etc/sysctl.d/90-cyfr-dev.conf && sudo sysctl --system`
  (443, since the account pages' addresses name no port);
- the operating system trusts Caddy's certificate authority, which the
  server's TLS reads (the loop prints the command: on Debian and Ubuntu,
  `sudo cp ~/.local/state/cyfr-dev-stack/cyfr-run-root.crt /usr/local/share/ca-certificates/cyfr-test-root.crt && sudo update-ca-certificates`;
  on macOS, `sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain ~/.local/state/cyfr-dev-stack/cyfr-run-root.crt`),
  and so does the browser that signs in, which the loop cannot see:
  Chrome and Chromium on Linux read their own store,
  `certutil -d sql:$HOME/.pki/nssdb -A -t C,, -n cyfr-test -i ~/.local/state/cyfr-dev-stack/cyfr-run-root.crt`
  (libnss3-tools), and Firefox its profile's. A reset of the local
  cyfr.run makes a new authority, to trust again.

**A start.** On its first run the loop makes `.env` mode 0600 and writes
into it what a `mix` boot needs and nothing sets: `CYFR_SETUP_TOKEN`, the
runtime root, the backends key and the tunnel key (`CYFR_LINK_KEY` and
`CYFR_LINK_PUBLIC`), minted as the first `cyfr up` mints them. Later runs keep
every value, so a worktree keeps its private name. The builds key, which a `mix` boot refuses without
the backends' URL only the stack sets, is minted for each run unless `.env`
sets one. It then builds the tree's Locus image with `scripts/image.sh`
when the host does not hold it already (every worktree at the same inputs
shares one), starts the containers, and runs `mix phx.server` in the
foreground at its private address, `http://h-<16 letters and
digits>.localhost:4000`, which it prints. The run that writes the setup
token prints the setup link there, `<private address>/setup#<token>`, as
`cyfr up` does: it asks for a name and a passkey at the local cyfr.run's
account pages, which set up CYFR's first person, who administers it, and
shows their recovery code. Prism and the server reload as their files
change; a change under `apps/locus` or to the Locus image's other inputs
takes effect at the next start. Ctrl-C stops the server and removes the
worktree's containers; the image stays, so a start with nothing changed
builds nothing. The image is shared, so the janitor, not the loop, removes
it once no worktree produces it and no loop uses it: run
`scripts/janitor.sh --dry-run` to see what it would remove, then
`scripts/janitor.sh` to remove it by hand. `scripts/dev-stack.sh down`
stops the server and removes the containers a killed run of the same
worktree left.

A dev database's people are bound to the local cyfr.run their accounts
were made at, since every account names its account service. The loop
writes a random id once into the local cyfr.run's PostgreSQL volume; a
new database records it in `data/dev-stack/cyfr-run.id`, and a database
that is not new refuses to start when the running local cyfr.run has
another id (it was reset, or an older copy of its volume was put back),
or when it has none (it was made beside the stand-in an earlier loop
ran), since its people's accounts are not there; the refusal names the
ways out. A `down -v` leaves no way back, so delete the dev database
(`data/cyfr.db` unless `.env` names another) to start afresh.
`docker compose -p cyfr-run-dev down -v && rm -f data/cyfr.db*` resets
both; every other worktree's database then refuses in the same way.

Each worktree runs a loop of its own, beside the others, a test suite, a
proof or a CI-style run on the same host. Its containers are named
`cyfr-dev-<seed>`, the worktree's seed, and its ports and networks are a
slot's, one of twenty. The first loop on a host keeps port 4000, so a
lone worktree sees no change; a second worktree's loop takes the next
free slot, Prism on 4010 and so on, and prints its private address on
that port, which the worktree remembers in
`data/dev-stack.slot` for its next run. A `.env` that sets `CYFR_PORT` or
another address of the stack refuses a slot it disagrees with, by name.
With an API key made on Prism's API Keys page,
`CYFR_TOKEN=<key> scripts/dev-stack.sh check` runs a
reagent through the worktree's running loop and asserts its answer.

Aqua answers in its panel once a model provider's key is in the vault, as on
any install. While a worktree's loop runs, a second start or `down` in the
same worktree refuses, naming the run that holds it.

## Before opening a PR

- Consult [`ARCHITECTURE.md`](ARCHITECTURE.md) when deciding ownership,
  changing a layer edge, a port, a channel or an invariant two or more parts
  keep, or resolving an unclear architectural contract. A change to a
  principle, a layer edge, a port, a channel or an invariant two or more parts
  keep changes that document in the same pull request; a change to one part's
  behaviour changes that part's documentation and leaves `ARCHITECTURE.md`
  alone.
- Keep changes focused and match the surrounding code style.
- Every reagent is validated by the pinned `wasm-tools`, which the dev
  and test configurations name at `_tools/wasm-tools`, and CYFR refuses to
  start without it: install it once with
  `scripts/wasm-tools.sh install _tools` (`scripts/test-partitioned.sh`
  installs it when it is missing).
- A stage fetches the deps itself when `mix.lock` changed: `mix deps.get`,
  then `scripts/fetch-prebuilt-binaries.sh` (`scripts/lib/stage-deps.sh`).
  Outside a stage, after `mix deps.get` in a fresh checkout or after a
  change to `mix.lock`, run `scripts/fetch-prebuilt-binaries.sh` before
  the first compile; and `scripts/fetch-prebuilt-binaries.sh --tailwind`
  before the first `mix assets.deploy` or dev server: neither the deps' precompiled
  NIFs (exqlite's and lazy_html's) nor the tailwind CLI download
  through the deps' own downloads, and the script's header says why.
- The tests tagged `:requires_rust` build real reagents with plain
  Cargo, through the test build of `cyfr-locus role builds`, and the
  core's test helper excludes them where the role's health answers that
  no Rust build can run: `cargo` is not on `PATH` or rustup's default
  toolchain lacks the `wasm32-wasip2` target, the check the builder makes
  before each build. CI runs them, so install the
  target on rustup's default toolchain: a build runs outside the
  checkout, where `rust-toolchain.toml` does not choose the toolchain. A
  build of a reagent that embeds libraries composes it with the pinned
  `wac`, which the builders find on `PATH` as they find `cargo`:
  `scripts/wac.sh install _tools` installs it at `_tools/wac`, and
  `_tools` then goes on `PATH`. Checking the test
  WASM fixtures (`scripts/check-test-wasm.sh`, a handoff check too) also
  needs the Rust release their recipes pin (`rustc_version` in
  `apps/cyfr/test/support/test_wasm/build-fixture.sh`) with the same
  target, and `_tools/wac` for the embedding fixtures; a handoff check
  missing its toolchain reads `not run 69`.
- The WASM runner's crate (`apps/locus/runner`) builds with the Rust
  release `rust-toolchain.toml` names and that release's `rustfmt` and
  `clippy` (`rustup component add rustfmt clippy`). `scripts/runner.sh
  check` runs its format check, its lints and its tests, which hold its
  wires to the vector files under `tests/fixtures`; every cargo step is
  `--locked` to its `Cargo.lock`, and the Security workflow's `cargo deny`
  admits what `apps/locus/runner/deny.toml` allows. The suites that start
  runners run them as the program this checkout built, the pair of
  `scripts/runner.sh build` (the binary and its stamp, the hash of the
  crate but its tests, `rust-toolchain.toml` and `wit/`); the core's suite
  runs the runtime and builds roles as the test build of `cyfr-locus`
  beside it, with its own stamp (`scripts/locus-bins.sh`). Each refuses a binary that is
  missing or stale: a stage builds both before its tests
  (`scripts/lib/stage-deps.sh`), and outside a stage `scripts/locus-bins.sh
  build` does. The core's suite therefore needs the Rust and Go toolchains,
  as the Go roles' tagged tests do: its test helper starts both roles at
  its boot, and without the binaries no core test runs.
- A test waits on an event or a bounded condition (`assert_receive`,
  `Prima.Test.Wait.wait_until/3`), not on a clock. A `Process.sleep` or
  `:timer.sleep` under `apps/*/test` carries its reason on its line or in
  the comment directly above it, as `# sleep-ok: <reason>`: the deadline,
  lifespan, window or backoff it waits out, the tick two timestamps need,
  the poll interval of which bounded wait, what must not happen in the
  pause, or what a stand-in is kept busy for. `mix credo --strict` refuses
  one without a reason (`tests/credo/sleep_reason.ex`, tested by
  `tests/credo/sleep-reason-test.exs`). `Process.sleep(:infinity)`, which
  keeps a stand-in alive and waits for nothing, is exempt.
- Checks run in stages. `scripts/stages.tsv` names what each stage runs,
  and `scripts/stage.sh STAGE` runs it, queuing its checks through
  `scripts/heavy-check.sh` for the quarters the table names; a check of
  a few seconds that starts no build, container or test runner takes no
  quarter and runs at once. Before any check that uses a build folder,
  the stage fetches the deps when `mix.lock` changed, and when its checks
  use two build folders or more it compiles them into each stale folder
  on one quarter; a warm checkout does neither and starts no Mix. In `save`
  and `handoff` the checks that use one build folder (`_build/dev` or
  `test`, the table's folder column) run one after
  another on one queue ticket and the rest side by side, each on its own,
  so one stage can hold several quarters; a touched test
  that two test checks of one folder name runs once, in the one that names
  it. The nightly runs its checks one after another. A stage's
  summary lists every check in the table's order. The
  host answers while you edit and keeps itself; GitHub proves the tree:
  - `save`, after an edit: the format and credo checks, an incremental
    compile with warnings as errors, and the touched tests on SQLite;
  - `handoff`, before you report a change ready, on SQLite, one quarter
    for each build folder's checks and for each other check that takes
    one: the format and credo checks, a compile with warnings as errors
    (unforced: a warning or Boundary violation compiled earlier still
    fails it), the generated files' checks, the touched tests and the
    tests that name what the change defines (all of `apps/arca/test` when
    Arca changed), the roster tests that read the whole source tree (the
    boundaries, the test seams, Sanctum's gate rosters, the restore order,
    the cross-language drift, the router's route map and the export
    declarations) and CI's vocabulary scan (`scripts/ci/vocabulary.sh`) on
    every change, the configuration check when an `apps` source changed,
    `go test` of the keeper when a path its workflow watches changed, the CYFR app's unit tests (`desktop-js`) when the app,
    the account pages' code it bundles or their shared fixtures changed,
    the shipped reagents' `cargo test`, the runner crate's check and the
    test WASM fixtures' check when their sources changed, and the light self-test of
    every harness script you touched. Dialyzer, the CLI's `go test`
    (Codex CI), the runtime role's tagged Go tests (the Test workflow's),
    the apps compiled and tested alone (CI's island jobs), the proofs under `tests/`
    and the tests no change reaches run on every pull request whose paths
    select them, and the install proof in the nightly. The table names the checks only the pull
    request selects (`named`): one runs here only to reproduce a red of
    the pull request's run, with that run's id,
    `scripts/stage.sh handoff --reproduce RUN dialyzer
    [-- <test paths>]`, and the receipt records both;
  - `nightly`: `scripts/janitor.sh`, then the install proof, the handle
    proof and the update proof (an install of the newest published release
    on main's schema, or of that schema's base, updated to main's head by
    `cyfr update`, its header says how), which no workflow runs, each on one quarter. The host's
    timer runs it once a day on main's head through `scripts/nightly.sh`, which
    reports the night to GitHub (the nightly, below).

  Codex CI's `desktop-native` job builds the CYFR app's package from the
  tree's `cyfr` on Linux and Windows, each on amd64 and arm64, and on
  macOS on Apple silicon (arm64; CYFR builds nothing for Intel Macs),
  installs it as a person does (DEB, DMG, MSI) and runs
  `tests/desktop-proof/native/smoke.sh` against the installed app with no
  CYFR server and no signing credentials: the refused switches,
  startup with the window on the screen and the chooser on
  127.0.0.1:7340, the profile under the run's own HOME on Linux and
  macOS, the renderers' sandbox on Linux, a second launch, a lost
  renderer or `cyfr`, an occupied port and the app's end. Its header
  names what the smoke leaves to the real-CYFR proofs and to a person at
  the machine.

  That install and smoke are `tests/desktop-proof/native/linux.sh`,
  `mac.sh` and `windows.ps1`, which Release runs too on the five
  installers the tag publishes (`linux-package`, `mac-package` through
  `desktop-mac.yml`, which alone receives the Apple inputs, and
  `windows-package`). The macOS leg also installs, upgrades and removes
  the Homebrew cask the release writes from the DMG
  (`tests/desktop-proof/native/brew-tap.sh`), and Codex CI's
  `release-rehearsal` runs the release's GoReleaser on stand-ins for the
  five (`tests/ci-release-rehearsal.sh`). Release's `installers` job is
  the one check before anything is published: it takes the five, writes
  the cask from the DMG, checks them together and hands that set on to
  the merge of the images and the CLI release, which both need it, and
  the job that installs each package reads its app and `cyfr` as built
  for its architecture (`tests/desktop-proof/native/installed-machine.sh`).
  The images and the installers build beside the six checks the tag's
  run repeats, and each job that publishes needs all six itself. A tag
  whose check goes red, whose installer fails, or whose installers or
  cask that check refuses, publishes no release, no checksums, no cask
  and no image tag; the images job may already have pushed the images by
  digest, which no tag names, and the package jobs leave the run's
  one-day artifacts.

  On Linux the same job runs `tests/desktop-proof/screen/app.sh` on the
  package: the app as the box's screen (`--screen-project`) under Ubuntu
  26.04's labwc in a container, beside the screen's keyboard and watches,
  with no CYFR: its page painted in one frameless window that covers the
  output, the list of CYFRs at its left, a switch on that list closing
  the window as a lock does, a watch lost hiding it, `cyfr` or the app
  killed and started
  again locked, a project not named explicitly refused. It needs Docker
  and binds no port of the machine.

  Codex CI's `screen-idle` job runs `tests/desktop-proof/screen/idle.sh`:
  the device screen's idle watch under Ubuntu 26.04's labwc, beside the
  CYFR app's engine (Electron at the version its package pins), whose
  page, and whose sandboxed frame, plays a video a tap started, and the suspend watch with the real swayidle on a stand-in
  logind, subscribed and not. It needs Docker and Go and binds no port of the machine, so here
  it runs as `scripts/heavy-check.sh -- bash tests/desktop-proof/screen/idle.sh`.

  The Test workflow's `desktop-home` jobs, one per architecture, run those
  proofs on Linux amd64 and arm64 (`tests/desktop-proof/home.sh`, its
  README), each proof in a leg of its own on a runner of its own: this tree's DEB
  installed in a client container with no Docker, and each tracked
  `tests/desktop-proof/*/run.sh` against a CYFR of the shape its folder
  names (its own or another account service) from the run's app image of the same architecture. Run here, it needs
  127.0.0.1:7340 free on this machine for its whole run, so not beside
  another such proof or the native smoke, which binds that port on purpose. The
  box's screen with two CYFRs (`tests/desktop-proof/box/box.sh`), a leg of
  its own, is given the machine's Docker socket and runs on GitHub's
  disposable runners alone.
  The Go tests do not: each gives the commands that serve it a port of its
  own.

  Another leg of the same jobs runs `tests/setup-proof/app.sh` (its header
  names the rows): the DEB in a client of Ubuntu 26.04 with the runner's Docker
  behind it, whose app process lacks the docker group its account has,
  sets CYFR up in a folder from the setup screen, quits during the
  download, sets it up again and makes its first person. It too binds
  127.0.0.1:7340 on the host's network, so here it runs inside
  `flock /var/tmp/cyfr/port-7340.lock`, one at a time.

  Past `handoff`, the pull request's run on GitHub is the check, and it
  runs every check in parallel; a CI job is reproduced here by running
  that job's own commands. Whoever merges reads the push runs on main
  that cover the merge with
  `python3 -I scripts/ci/main-run.py [-n] [COMMIT]`, again until it
  exits 0: it reruns a red run's failed jobs once, and its exit status
  says whether every run is green, one still runs, a rerun started, or
  one is red twice, which opens a regression job. It reads only the
  runs GitHub made, so a run that was due and never made is not
  detected. A Test run, a pull request's or a push's on main, that
  fails its first attempt has its failed jobs rerun once without a
  person (`.github/workflows/rerun.yml`, which decides through
  `scripts/ci/reds.py`), so `main-run.py` usually reads such a run
  already rerun, green or red twice. A rerun that passes is a flake:
  it adds a comment naming the run, the commit, the jobs that failed
  and the failing tests their logs name to the open issue "Flaky
  tests". A rerun that fails again on main adds one to "Test is red
  twice on main"; on a pull request it stands for its author. An
  intermittent defect in the product gets the same second chance to
  pass as a flaky test, and the flake record is what keeps it visible.

  The touched tests are the changed test files and, for each changed or
  deleted `apps/<app>/lib/<path>.ex`, `apps/<app>/test/<path>_test.exs`
  where it exists. Handoff adds the test files, in any app, that name a
  module or protocol a changed `lib` or `test/support` file declares (an
  implementation's protocol and target among them), or hold the file name
  of another changed file (a fixture, a configuration file); a
  changed `test_helper.exs` stands for its app's suite. The names with the
  fewest such files come first, within a budget of added seconds the
  script's `SELECT_BUDGET` states, and each name left out is named, on the
  stage's stderr and at the top of the test checks' logs, as left to the
  pull request's run. A module a macro defines, and a test that reaches a
  changed module only through another it names, are beyond it. Name
  others after `--`. `scripts/stage.sh -n STAGE` lists what it would run.
  A branch stacked on another sets `STAGE_BASE` to that branch, so the
  handoff stage runs its own changes alone rather than everything since
  `origin/main`.

  A handoff ends with a receipt in its log folder and one line on stderr
  naming its result, HEAD's commit at the end, that commit's tree and one
  word for the two snapshots the receipt file holds: the working files'
  tree when the stage started, before it read its table, and when it
  ended. It reads committed when that commit's tree is both, uncommitted
  when both are one other tree, and moved when they differ; the ready
  report carries that line. A log folder inside the checkout (`-l`) must
  be one Git ignores, or its files count as uncommitted. An input Git ignores or is told to
  assume unchanged, a file changed and restored in between, and a
  submodule's contents are outside the snapshots. The receipt is evidence,
  not a lock: nothing refuses a push without one.

  The self-tests a workflow runs and no handoff row does, and `go test
  -race` of the Codex module and of the keeper's cmd/cyfr-acp, are the
  pull request's run's alone (the keeper's other packages run under the
  race detector in handoff): a defect in one shows
  there. A pull request's run starts
  the host and partitions harness self-test jobs only when it changes a
  path their scripts read (`scripts/ci/self-test-scope.sh` holds each
  job's paths); it shows a job it leaves out as skipped, not needed, and
  a push to main, a release and the nightly run both. To reproduce a red
  of one, run its workflow step's command here on one quarter:
  `scripts/heavy-check.sh bash tests/heavy-check-test.sh`, or
  `scripts/heavy-check.sh bash -c 'cd apps/codex && go test ./... -race'`.

  The Compose proof's update cases (`tests/compose-proof/run.sh --case
  update`, `update-refused`, `update-fail` and `update-interrupt`: `cyfr
  update` between two releases made from the tree) run on main's push
  run, a release's and the nightly, never on a pull request's run; main's
  push run is their check. To reproduce one here, with an app image and a
  Locus image of the tree (`scripts/image.sh app`, `scripts/image.sh
  locus`), one at a time on a host, since the shipped compose file's
  subnets are fixed:
  `scripts/heavy-check.sh env COMPOSE_PROOF_IMAGE=cyfr:in-H
  COMPOSE_PROOF_SKIP_BUILD=1 tests/compose-proof/run.sh --case update
  --locus-image cyfr-locus:in-H`.
- A release tag is cut on a tree its run on GitHub proved green, and
  that run is the release's proof: `scripts/release.sh`, which runs only
  on origin's main head (a detached checkout of it will do), reads HEAD's
  check runs through `gh` before it tags HEAD, or HEAD plus a bump commit
  holding the version lines alone, which the tag's own workflow checks
  again before it publishes. `--notes <file>` is required: the file is the
  release's written note (what the release changes for a running CYFR and
  what a person does before updating), which goes into the annotated tag's
  message and which the tag's workflow publishes as the release's notes,
  refusing a tag that carries none or that no longer names the commit its
  push started the run for (`scripts/ci/release-note.sh`). A note is at
  most 64 KiB, and a longer one is refused before anything is made;
  `--push` pushes main and the tag together,
  by full refs, in one atomic push. Right before it tags it runs the
  dependency audits again (`scripts/dependency-audit.sh`, the same ones
  CI runs), because the advisory feeds they read change independently of
  the tree, and a tag whose own run fails them publishes nothing. The
  tag's GoReleaser run checks every command line binary it builds before
  archiving any (`scripts/ci/release-binary-check.sh`,
  each build's post hook): one built with a build tag, or holding the
  update proof's code or the tests' cheap key derivation, fails the
  release.
- `scripts/heavy-check.sh` queues the checks of everyone sharing a host.
  It cuts the machine's cores into four quarters of whole cores, and a
  check takes one: named test paths in one or two partitions (two for
  a broad selection, `scripts/test-partitioned.sh`'s header says when), a compile,
  dialyzer, credo, a self-test, a proof, an image suite or build, a
  release boot. Four run side by side, each on its own quarter's
  processors, which it is told as `HEAVY_CHECK_CPUS` for the containers it
  starts. Nothing here takes the whole machine: a full suite, the Codex module's `go test -race` and the harness self-tests
  that would are the pull request's run's. A freed quarter goes to the first check to
  arrive. `scripts/heavy-check.sh --status`
  shows who holds which quarters and who waits, and every check that
  queued leaves a line in `/var/tmp/cyfr/heavy-check.log` (its header
  gives the fields).
- Logs and scratch live on disk in `/var/tmp/cyfr`, never in the
  memory-backed `/tmp`: the stages' logs (`cyfr-stage.*`), the partition
  runner's run directories (`cyfr-t.*`), the proofs' evidence, and the
  `TMPDIR` a check gets when its caller set none. Make a scratch copy of
  a tree there too. The nightly janitor removes what has not changed for
  a week (`scripts/janitor.sh`, its rule 5).
- Local runs take the Locus and app images from `scripts/image.sh locus`
  and `scripts/image.sh app`, which tag each by a hash of its inputs, so
  every checkout at the same inputs shares one build.
  `scripts/janitor.sh --dry-run` lists what the nightly janitor would
  remove.
- The nightly runs on GitHub (`.github/workflows/nightly.yml`), each day
  at 02:37 Taipei time and on demand: one run of the Test workflow on
  main's head under its `nightly` input, in which each test shard runs
  its suite twice with the timing formatter, beside the other workflows a
  release tag's run calls, which a pull request and a push to main run
  only when their paths change (Dialyzer, Codex CI, Keeper CI, License
  lint and Security), then a job that runs
  `scripts/lib/nightly.py` over every shard's two runs. Its summary and artifacts carry the flake list
  (each test that failed in one run and passed in the other, or failed in
  both) and the regenerated `scripts/test-partition-weights.tsv`. When
  the table differs from the tracked one, the job force-pushes it, on
  main's head, to the branch `nightly/weights` and prints the
  `gh pr create` command for its owner: a pull request opened with the
  job's own token would get no Test run. The weights are seconds on CI's
  four-vCPU runners, relative, which is all the split reads.
- The host has a nightly of its own, from a user timer at about 04:00,
  in two checkouts kept for the timer alone: `~/Projects/cyfr-nightly`, a
  detached worktree of this repository, and `~/Projects/cyfr.run-nightly`,
  a detached worktree of a cyfr.run checkout, which the handle proof builds
  its registry from (`CYFR_RUN_DIR`). Nobody works in either: before each
  night the unit moves both to their origin's main and removes whatever
  else they hold but ignored build output. `scripts/nightly.sh` then runs
  the nightly stage there, the janitor and the host's proofs (the
  install, handle and update proofs, and the canvas proof's row
  `canvas-proof`, both viewports held to the `reference` class's p95
  budget, `tests/canvas-proof/README.md`),
  and triggers `.github/workflows/host-nightly.yml` with the commit, the
  stage's exit, its row lines and its logs' path on the host. That run
  fails unless the exit is 0, a check that did not run included, and
  GitHub tells the account that triggered it, the one `gh` is logged in as
  here, of a failed run as of any it triggered. The workflow's watchdog
  fails each day no report has arrived from the host within 26 hours, as
  after a night the unit could not fetch, which runs and reports nothing.
  A failed report also comments on the open issue "Host nightly is red",
  or opens it, with the commit, the rows that did not pass and the logs'
  folder on the host, and the next passing report closes it; the
  watchdog does the same under "Host nightly sent no report". A
  host sets it up by making the two worktrees (`git -C ~/Projects/cyfr
  worktree add --detach ~/Projects/cyfr-nightly origin/main`, and the same
  from its cyfr.run checkout), logging `gh` in with the workflow scope, and
  copying these two units into `~/.config/systemd/user/` with its own
  paths and the PATH its `mix`, `go` and `gh` are on, then `systemctl
  --user enable --now cyfr-nightly.timer` (with `loginctl enable-linger`
  it runs without a session). `systemctl --user start cyfr-nightly` runs a
  night by hand:

  ```ini
  # cyfr-nightly.service
  [Unit]
  Description=CYFR nightly: the janitor and the host's proofs (scripts/nightly.sh)

  [Service]
  Type=oneshot
  WorkingDirectory=%h/Projects/cyfr-nightly
  Environment=PATH=%h/.local/share/mise/shims:/usr/local/bin:/usr/bin:/bin
  Environment=CYFR_RUN_DIR=%h/Projects/cyfr.run-nightly
  ExecStartPre=git -C %h/Projects/cyfr-nightly fetch -q origin
  ExecStartPre=git -C %h/Projects/cyfr-nightly checkout -q --detach --force origin/main
  ExecStartPre=git -C %h/Projects/cyfr-nightly clean -q -f -d
  ExecStartPre=git -C %h/Projects/cyfr.run-nightly fetch -q origin
  ExecStartPre=git -C %h/Projects/cyfr.run-nightly checkout -q --detach --force origin/main
  ExecStartPre=git -C %h/Projects/cyfr.run-nightly clean -q -f -d
  ExecStart=%h/Projects/cyfr-nightly/scripts/nightly.sh

  # cyfr-nightly.timer
  [Unit]
  Description=CYFR nightly at about 04:00

  [Timer]
  OnCalendar=*-*-* 04:00
  RandomizedDelaySec=10min
  Persistent=true

  [Install]
  WantedBy=timers.target
  ```
- The tests run as operating-system partitions:
  `scripts/test-partitioned.sh <test paths>`, which the handoff's rows run
  for you. CI runs the whole suite across four runners: `--shard I/N`
  runs only shard I's partitions of the whole split, so a shard is CI's
  split of the suite between machines, not the local one, which runs it
  whole. After a run, `scripts/test-partitioned.sh -- --failed` reruns
  exactly the failures every partition recorded, the record
  `mix test --failed` reads too. The split
  weighs each file by `scripts/test-partition-weights.tsv`, which the
  nightly regenerates; to regenerate it by hand, with the table in place
  (a file's timing does not depend on the split), make two runs of
  `CYFR_TEST_TIMINGS_DIR=<absolute dir> scripts/test-partitioned.sh -n 8 -- --formatter ExUnit.CLIFormatter --formatter Prima.Test.TimingFormatter`,
  each into a fresh directory, and keep each file's larger
  `elixir scripts/test-timings.exs weights <dir>` value, as its header
  says.
- Dialyzer runs on the pull request whenever a `lib` file changes, and here
  as the handoff's `dialyzer` check to reproduce its red. The findings it
  reports are recorded in [`.dialyzer_ignore.exs`](.dialyzer_ignore.exs)
  — fixing one means deleting its line and its reason there, since a filter
  that matches nothing also fails the build.
- Say what is open source and what is not, as
  [`FAIR_SOURCE.md`](FAIR_SOURCE.md) does: "The CYFR core, including
  authentication, policy and the vault, is open source under Apache-2.0.
  The hosting application and the hosting daemon are Fair Source." Never
  "every file in the repository" or "everything in the images".
