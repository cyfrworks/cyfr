# Contributing to CYFR

Thanks for your interest in improving CYFR. Issues and pull requests are welcome.

## Licensing of contributions

Every contribution is made under **Apache-2.0**, whichever file it changes. By submitting a contribution, you license it under Apache-2.0. There is no separate CLA and no sign-off requirement.

CYFR Works Inc. distributes the repository per directory (see [`LICENSE`](LICENSE) and [`FAIR_SOURCE.md`](FAIR_SOURCE.md)):

- Files under `enterprise/**`, the hosting daemon, ship as **FSL-1.1-Apache-2.0**. A contribution merged into one of them is distributed as part of that file under FSL-1.1-Apache-2.0, as section 4 of Apache-2.0 permits.
- CYFR's own files everywhere else ship as **Apache-2.0**. Third parties' code and media in the tree keep the licenses they carry.

When you write about it, say what is open source and what is not: "The CYFR core, including authentication, policy and the vault, is open source under Apache-2.0. The hosting daemon is Fair Source." Never "every file in the repository" or "everything in the images".

## New files

Open every source file with the SPDX header that matches the directory it lives in, after a shebang line if it has one, in the file's own comment syntax:

```
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
```

Use `FSL-1.1-Apache-2.0` only for files inside `enterprise/`.

The `license-lint` workflow checks this on every pull request with [`scripts/ci/license-boundary.py`](scripts/ci/license-boundary.py), whose header states every rule. Nothing outside `enterprise/` may depend on it, and each image's Dockerfile labels the image with its licence.

## What you need

| Tool | Which | For |
|---|---|---|
| Rust | The release [`rust-toolchain.toml`](rust-toolchain.toml) names, with `rustfmt` and `clippy`. rustup installs it by itself the first time you run `cargo` here | `crates/`, `apps/prism/`, the runner of reagents |
| The `wasm32-wasip2` target | `rustup target add wasm32-wasip2` | The shipped reagents and the test programs |
| Go | The release [`apps/codex/go.mod`](apps/codex/go.mod) names | `cyfr`, Locus and the hosting daemon |
| Node | 26 | Prism, the account pages and the proofs |
| Docker | Engine 28 or later with Compose, on a machine with cgroup v2 that allows unprivileged user namespaces | Running a home, and the proofs |
| `python3`, `jq`, `gh` | Any current one | The scripts |

`scripts/wasm-tools.sh install _tools` and `scripts/wac.sh install _tools` install the pinned `wasm-tools` and `wac`, for work on the test programs or on builds. On Linux, `apps/prism/` also needs `libwebkit2gtk-4.1-dev`.

A *home* is what the code and the design documents call one CYFR, with its folder, its database and its keys. What a person reads says CYFR.

## Running from source

There is no loop that rebuilds a running home as you edit. You build the image, make a home once, and start it. From the root of the checkout:

```bash
docker build --tag cyfr:dev .
scripts/prepare-home.sh --image cyfr:dev
```

`prepare-home.sh` makes a home's folders under `data/`, with their owners and the secret the home shares with its Locus, and writes `.env` with the image and the home's name. It leaves a home that is there alone. `--host` gives the home another name than `home.localhost`, and `--directory` another account service than `https://cyfr.run`.

For Locus, which runs reagents and programs, build its image too, and name it in `.env`:

```bash
echo "CYFR_LOCUS_IMAGE=$(scripts/image.sh locus)" >> .env
```

On a machine with AppArmor, load the profile Locus runs under: `scripts/ci/apparmor-profile.sh`. Its header says what it changes.

Before the first start, have the home make its setup link, which it does only while nobody serves it. Then start it:

```bash
docker compose run --rm --no-deps -T cyfrd admin setup-link --description /srv/cyfr/home/home.json
docker compose --profile domain --profile locus up --detach
```

Leave `--profile locus` out for a home without Locus. Caddy serves the home at `https://home.localhost`, with a certificate of its own authority that your browser warns about. `CYFR_HTTP_PORT` and `CYFR_HTTPS_PORT` in `.env` move its ports from 80 and 443. Whoever opens the setup link becomes the home's first person, with an account at the account service the home names.

After a change, build the image again and run the same `docker compose … up --detach`: it replaces what changed and keeps the home. `docker compose --profile domain --profile locus down` stops it. The home stays in `data/`, `.env` and the stack's volumes until you remove them.

Two shorter ways for one part:

- **Prism.** `npm ci && npm run dev` in `web/prism/` serves the screen on `127.0.0.1:4780`, against a stand-in for a home, and rebuilds it on save. [`web/prism/README.md`](web/prism/README.md) has the rest.
- **The command line.** `go build -o cyfr .` in `apps/codex/`. A `cyfr` built so has no release to fetch. `scripts/release/rehearse.sh` makes a release of the tree that goes nowhere, and `scripts/release/smoke.sh` sets a CYFR up from one with `cyfr` alone.

## Before you open a pull request

- Read [`architecture/ARCHITECTURE.md`](architecture/ARCHITECTURE.md) before you decide who owns something, or change a layer, a port, a channel or an invariant that several parts keep. A change to one of those changes that document in the same pull request. A change to one part's contract changes its document in [`architecture/modules/`](architecture/modules/), and a change to a security rule changes [`architecture/SECURITY.md`](architecture/SECURITY.md).
- Keep changes focused, and match the code around them. Documents and comments describe the system as it is.
- A test waits on an event or a bounded condition, not on a clock, and checks what somebody could observe.
- Pair every fix with a test at the lowest layer that fails without it. [`architecture/VERIFICATION.md`](architecture/VERIFICATION.md) says what the layers are.

### The checks on your machine

```bash
scripts/stage.sh save       # after an edit
scripts/stage.sh handoff    # before you say that a change is ready
```

`save` checks the format, lints and tests the crates you changed. `handoff` does so for the crates that use them too, and adds the generated files, the workspace's structure, the licence boundary, the vocabulary and the parts your change touches. Both choose from [`scripts/stages.tsv`](scripts/stages.tsv) by what you changed. A change that touches nothing they check selects few of them. `-n` prints what would run and runs none.

`cargo test -p <crate> --lib` is quicker still while you work on one crate.

Every heavy check goes through `scripts/heavy-check.sh`, which queues them. It cuts the machine into four quarters and gives a check one of them, so several people or worktrees can share a host. `scripts/heavy-check.sh --status` shows who holds which quarter and who waits. To run a heavy check by hand, put the queue before it:

```bash
scripts/heavy-check.sh -- cargo test --locked -p sanctum
```

The two stages queue their own checks, so do not put them behind it. Wait for one in the background with `scripts/await-task.sh <its output file>`.

A check that need not run here can run on a machine of GitHub's. `scripts/github-check.sh` runs one command on a commit of yours, as you have it, and brings back what it said and how it ended. The commit needs no pull request and gets no mark from it. The command and its output are public:

```bash
scripts/github-check.sh -- cargo test --locked -p sanctum
```

The pull requests' checks need the same machines, so from one computer 24 of these run at once, and 3 from one worktree. With `-a` a check takes an arm64 machine, and 40 of those run at once: fewer jobs wait for that kind, but both share the 180 that GitHub runs at once for the account. Use it for what does not depend on the processor. The rest wait their turn, and say on stderr which place they have. Put what belongs together into one command, which waits once. `scripts/await-task.sh` waits for one as for any other, and counts no time in either queue.

A run goes on when the script that waits for it is ended. The same command on the same commit, from the same worktree, takes it over, or its result for a day. `scripts/github-check.sh --stop` stops the runs of your worktree. Both find a run only under the `TMPDIR` it was started with. Do not stop checks by a pattern of their name: it finds everybody's.

Do not run the whole suite on your machine: GitHub does. Logs and scratch files live in `/var/tmp/cyfr`, on disk.

### The checks on GitHub

Two checks are required. Both must be green on the commit that is merged, even if `main` has moved since:

| Required check | Workflow | What it covers |
|---|---|---|
| **Fast product verdict** | `fast-product.yml` | Every pull request: the generated files, the workspace's structure, and the crates and screens it touches |
| **Kernel fortress verdict** | `kernel-fortress.yml` | A change that could give somebody a right: the whole workspace, a release's own build, and each suite its paths need |

`workspace-check lane` reads the change and says which it needs. A path it does not know goes to the fortress. The label `fortress` sends a change there, and no label takes one out. A generated file belongs to the lane of the family it was written from.

On a pull request the fortress runs `codex-ci.yml` for a change of the command line and `keeper-ci.yml` for one of Locus's keeper, and its verdict waits for them. A push to `main` starts each by itself when it changes one of the paths that workflow lists. Beside the two checks run `locus-arm64.yml` for Locus's image on arm64, `license-lint.yml`, `codeql.yml` for code scanning of the languages a change touches, `security.yml` for advisories, and `release-rehearsal.yml`, which makes a release and runs it. Started by hand, that one makes the desktop app too, by `desktop.yml`.

After a merge, `full.yml` runs all suites of `suites.yml` on amd64, and those that have an arm64 half on arm64 too. A red merge is taken back by a person, on a pull request like any other. A green one is what the try-out home runs next, where one is set up (`tryout.yml`). `fuzz.yml` runs once a week, and `layer-cache.yml` keeps the image builds' cache. `one-check.yml` runs what `scripts/github-check.sh` asks for, and nothing waits for it.

## Generated files

The operations of a home are written once, in `contracts/catalog/`, one YAML file for each family. `contracts-gen` writes everybody's side of them: the Rust types and dispatch, both of Prism's hosts and its application, the catalog's digest and the conformance examples.

```bash
cargo run -p contracts-gen -- write         # write them
cargo run -p contracts-gen -- check         # hold the tree to them
cargo run -p contracts-gen -- diff main     # what a change changes for whoever calls
```

They are committed. Never edit one by hand: `check` fails on it. [`architecture/modules/contracts.md`](architecture/modules/contracts.md) says what a family file holds.

**Vectors.** What two languages say to each other is pinned by one file in `contracts/vectors/`, which each side's tests read. Change the file first, then each side. GitHub runs every reader of a file you change. The account service at cyfr.run reads some of them too, so a change to one of those needs its side as well.

## What ships as seed

`seed/entries/` holds the reagents and the scroll every athanor begins with. Its tinctures are for tests and for proving the builder: no image carries them. `seed/aqua/` holds what Aqua is told.

**A version that shipped never changes.** An athanor holds its bytes, and other people's approvals are for exactly those. To change a reagent or the scroll, the reagent guide in it included, add a new version folder. `scripts/ci/seed-guard.sh` refuses a change inside a shipped one, and a release is held to every release before it: a version that was taken out comes back as it was, or not at all.

A seed reagent's `reagent.wasm` is the build of the source beside it. After a change to a new version's source, run `scripts/build-seed-guest.sh <version folder>`. `scripts/seed.sh` checks all of the seed, and `scripts/test-reagents.sh` runs the reagents' own tests. Name the new version in `crates/compendium/src/seed.rs`, which lists what a release loads.

The programs that tests run are in `tests/wasm/`, each with the script that builds it. `scripts/check-test-wasm.sh` holds each to its source.

## The host's nightly

Some proofs need a machine of our own, and no workflow runs them but `update-proof`, which is a suite as well. A timer on the verification host runs `scripts/nightly.sh` each night at about 04:00, on `main`'s head. It runs the `nightly` rows of `scripts/stages.tsv`, one after another:

| Row | What it does |
|---|---|
| `janitor` | Removes what earlier runs left, and images no checkout uses. Started by hand, `scripts/janitor.sh` clears Docker's build cache too, what was unused for a week, of every project on that computer; `--keep-build-cache` leaves it |
| `install-server-proof` | Installs CYFR on a fresh Ubuntu server, as a person does |
| `handle-proof` | Proves accounts and names against the real account service's code. It needs a checkout of [cyfr.run](https://github.com/cyfrworks/cyfr.run), which `CYFR_RUN_DIR` names |
| `publish-proof` | Has a person publish under their name at the real registry's code, signed and unsigned, and another CYFR get it. It needs the same checkout |
| `update-proof` | Updates an older CYFR to this tree with `cyfr update`, and finds everything its person had. The older one is the newest release whose database is as this tree's, or a commit of `main` where no release is (`tests/update-proof/choose.sh`) |

It then reports to `host-nightly.yml`: the commit, the exit status, a line for each row and where the logs are on the host. That run is red unless every row passed. A watchdog there is red when no report came within 26 hours. Each red opens an issue, or adds to it, and the next green closes it.

A host is set up once. It keeps two checkouts that nobody works in, one of this repository and one of cyfr.run, and `gh` signed in with the workflow scope. These two units go into `~/.config/systemd/user/`, with the paths of that host:

```ini
# cyfr-nightly.service
[Unit]
Description=CYFR nightly: the janitor and the host's proofs (scripts/nightly.sh)

[Service]
Type=oneshot
WorkingDirectory=%h/Projects/cyfr-nightly
Environment=PATH=/usr/local/bin:/usr/bin:/bin
Environment=CYFR_RUN_DIR=%h/Projects/cyfr.run-nightly
ExecStartPre=git -C %h/Projects/cyfr-nightly fetch -q origin
ExecStartPre=git -C %h/Projects/cyfr-nightly checkout -q --detach --force origin/main
ExecStartPre=git -C %h/Projects/cyfr-nightly clean -q -f -d
ExecStartPre=git -C %h/Projects/cyfr.run-nightly fetch -q origin
ExecStartPre=git -C %h/Projects/cyfr.run-nightly checkout -q --detach --force origin/main
ExecStartPre=git -C %h/Projects/cyfr.run-nightly clean -q -f -d
ExecStart=%h/Projects/cyfr-nightly/scripts/nightly.sh
```

```ini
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

`PATH` needs `go`, `node` and `gh`; the script finds rustup's Cargo itself. `systemctl --user enable --now cyfr-nightly.timer` turns it on, and with `loginctl enable-linger` it runs while nobody is signed in. `systemctl --user start cyfr-nightly` runs a night by hand.

## Releasing

A version is the root `Cargo.toml`'s. It changes by a pull request, as anything else does. One before a release is `-alpha.N`, `-beta.N` or `-rc.N`, since no other is in the same place among the versions to every system that installs the app:

```bash
scripts/release/bump.sh <version>          # writes it there and in each lockfile that records it
```

A candidate goes first. It makes and checks all that a release has, and finds what a tag would find only after every suite: a key that is missing, or an image that nobody can pull yet.

```bash
gh workflow run release.yml                # a candidate of main, as its head is now
```

A maintainer then checks out the commit of `main` that is to be released, and tags it with the version and a written note:

```bash
scripts/release.sh <version> --notes <file> --push
```

When the run that the tag starts is green, the release is out.

- It checks and tags, and changes nothing else. The commit has to be on `main` and declare that version, and everything GitHub ran for it has to be green, `full.yml` first of all. `main` may have moved on since.
- The note says what the release changes for a CYFR that runs, and what a person does before they update. It goes into the tag's message and is published as the release's notes. It may have 64 KiB.
- `--push` pushes the tag, which only an administrator of the repository may. The tag starts `release.yml`, which refuses a commit that is not on `main`, or whose push there started a run of `full.yml` that is not green. It builds each image once for each architecture, and runs every suite on those very images. A check that fails before publication leaves the release unpublished.
- A release's page, its downloads and the names of its images are public only once all of it is there. What was pushed and signed before that can be found, by its digest and in the public log of signatures. The release is made as a draft, with its attestation and its provenance among its files. Then one job checks that everything is there, that each signature and each proof is this workflow's at this tag and commit, and that anybody can download the images whole, and shows it. Only then do its images get their names: the version, and `:latest`.
- A candidate writes to the registry: each image is pushed there by its digest, where it stays. No name leads to one, and nothing is published. The run's summary names the images.
- The workflow signs `checksums.txt` and `release.json`, which names each image by its digest, at that tag. `cyfr` and `scripts/install.sh` accept no other signature. The workflow's file name is part of what they check, so it does not change.
- `:latest` is the highest version that is out and no pre-release. Nobody waits for a name: `cyfr` pulls by the digests in `release.json`.

**What was shown once is never made again:** the next release has the next number. Until it is shown, the same version may be made again, also by another commit, and also if its run had signed something.

When a run stops, its log says why. Then:

| It stopped because | What to do |
|---|---|
| A service was away, a machine failed, or the run was cancelled | `gh run rerun <run> --failed`, for up to 30 days |
| A test is red | Read its log, and run it again once with `gh run rerun <run> --failed`. If it is red a second time, the commit has a fault |
| A key or a setting at GitHub was missing, a key or a certificate runs out soon, or a package there is not public | Put that right, then `gh run rerun <run> --failed` |
| The commit has a fault, and the tag is there | If its run is still going, end it with `gh run cancel <run>`: the new one would wait for it. Fix the fault on `main`. Take the tag away with `git push origin :refs/tags/<version>` and `git tag -d <version>`, and tag the new commit. The old run changes nothing any more, even if it is run again |
| Another release came between, the draft was deleted by hand, or the provenance is gone, which the run keeps for five days | `gh run rerun <run>`, all of its jobs |
| The release is out, and a name of its images is missing or `:latest` is behind | `gh workflow run names.yml -f version=<version>`, at any time |
| The release is out, and bad, or is not what was checked | Make the next version. Nothing of one that is out is changed or taken away |

Before a release that changes what a person meets, somebody who does not know the change uses the product as a stranger would, and what they find is mended first.
