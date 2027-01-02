# CYFR Verification

This document defines how CYFR proves correctness: what each verification layer enforces, how fast each feedback loop must run, which CI lane executes it, and what gates a merge or release.

> **Related:** [ARCHITECTURE.md](ARCHITECTURE.md) (system invariants) · [SECURITY.md](SECURITY.md) (security rules and threat matrix) · [README.md](README.md) (overview, principles, and glossary) · [prism.md](modules/prism.md) and [canvas.md](modules/canvas.md) (client and canvas proofs)

## 1. Principles

1. **Speed is a numerical requirement.** Missing any budget in §2 is a defect with an owner—fix it by improving the boundary or test structure, never by tolerating slower runs.
2. **Enforce every rule at the cheapest capable layer.** Prefer compiler types over unit tests, pure rule tests over crate tests, crate tests over multi-process tests, and process tests over full-stack suites.
3. **Assert only observable behavior** on state the test itself created.
4. **Gate pre-merge runs on what changed.** Proofs unaffected by a pull request skip pre-merge execution and still run post-merge.
5. **Run full suites on GitHub, not locally.** Developer machines and the shared host run only the targeted checks needed for the current edit.
6. **Never pass silently on empty input.** Every static scan and sandbox test includes a planted control case that must fail.
7. **Flaky tests are broken tests.** Fix the root cause or remove the test; never retry a flake to green.
8. **Code is the primary context.** Prose docs state ownership, boundaries, and invariants; the code itself is the primary context engineers and agents read for subtle details—so it must stay pristine: one canonical pattern per concept, zero legacy shims or dead paths, invariants encoded in Rust witness types and concise `//!` module headers rather than buried in external prose, and each module's permanent spec kept as `architecture/modules/<name>.md`.

## 2. Speed budgets

Every loop has a hard upper bound measured as defined below:

| Feedback loop | Budget | Measurement |
|---|---|---|
| Pure business rule | **< 1 s** | `cargo test -p <crate> --lib` (execution time only) |
| Vertical module edit cycle | **< 10 s** | One-line edit followed by that crate's tests (warm cache) |
| Subsystem check | **< 60 s** | Crate plus direct dependents, or a conformance run |
| Client trusted path | **< 60 s per engine** | `scripts/rings.sh` (`web/prism/test/isolation.mjs`) on Chromium, Firefox, and WebKit; `tests/trusted-path-proof/run.sh` *(Not built yet)* (§4.6) |
| Local handoff | **< 3 min** | `scripts/stage.sh handoff` on changed paths |
| Fast pre-merge CI gate | **< 5 min** | `fast-product.yml` from push to result |
| Try-out CYFR deployment | Minutes after merge | Merge commit to running try-out home |

- **Ongoing enforcement:** The post-merge workflow compares the median of the last 20 merges with the fast lane's budget, and files an issue when it is over it. The other budgets are measured by hand (`scripts/measure/measure.py`).

### 2.1 What keeps Rust inside the budget

These structural rules exist specifically to hit the speed budgets above:

| Rule | Purpose |
|---|---|
| Generated operation types live inside their owning crate | Adding an Aqua or Memory operation does not recompile `prima` ([contracts.md](modules/contracts.md) §4.2) |
| `emissary` never depends on `aqua-core`, `aqua`, `aqua-memory`, or `canvas`; `aqua` and `aqua-memory` never depend on each other; `aqua` and `cyfrd` alone name `canvas`; handlers erase behind the dispatch roster | An edit in `aqua` or `aqua-memory` rebuilds only its own crate and relinks `cyfrd`; an edit in `canvas` rebuilds only Aqua's shell and `cyfrd` |
| Avoid public generic functions callers must instantiate (except a narrow set in `arca`) | Prevents repeated monomorphization across downstream crates |
| `crates/aqua-core` is a standalone crate depending on `prima` alone | Pure rule tests (`cargo test -p aqua-core`) run in under 1 s without SQLite, Tokio, or sockets, and edits in `aqua` or `aqua-memory` never recompile it |
| Pin heavy third-party crates to a single owner (`rusqlite` in `arca`, `hyper` server in `emissary`, `rustls` in `teller` and the pinned HTTP client) | Prevents cold builds of one crate from pulling unrelated dependency trees |
| `apps/prism/` is its own Cargo workspace with its own lockfile, joined to the home's by the one edge `prism-host` → `prima` | Tauri's dependency tree, mobile targets, and platform code never enter `cyfrd`'s lockfile or layer check ([prism.md](modules/prism.md) §2) |
| Keep proc macros out of `prima` and `arca` (aside from `serde`) | Avoids macro compile overhead in the lowest crates |
| Use a fast linker and disable dependency debuginfo in dev builds | Minimizes `cyfrd` incremental relink cost |
| Consolidate each crate's integration tests into one binary | Avoids paying link overhead once per test file |

## 3. The layers of proof

Proof responsibility climbs from zero-cost compile checks to live human walkthroughs:

| Layer | Enforces | Runtime | Environment required |
|---|---|---|---|
| **0 — Compiler** | Layer boundaries, witness types, exhaustive matching, `#![forbid(unsafe_code)]` | Every build | None |
| **1 — Rules** | Pure logic: state machines, matching, ceilings, budgets, information flow | Milliseconds | None |
| **2 — Crate** | Module behavior behind its facade using upstream `testkit` doubles | Seconds | Temp directory |
| **3 — Contracts** | Cross-language wire vectors; single operation tested across all callers | < 1 min | In-process home |
| **4 — Processes** | Real `cyfrd` + `cyfr-teller` killed at every write point; memory and log scanning | ~1 min | Both binaries |
| **5 — Stack** | Shipped container images, Locus roles, three browsers, the CLI, and the packaged Prism app on its native engines | Minutes–1 hr | GitHub Actions; for what only a person can show, the list of §8.1 |
| **6 — People** | Independent stranger walk by someone unfamiliar with the implementation | One session | Human tester |

Most product and security rules belong in Layers 0 and 1. If a new rule can only be tested at Layer 4 or above, revisit where the decision lives.

## 4. What each kind of check is

### 4.1 Rules

Table-driven pure functions—`(state, event) -> (state, decisions)`, `(caller, operation) -> admitted | refused`, `(read_scopes, thread, seats) -> unprivileged readers`—where each new rule adds one table row. Rule suites have no wall clock, no SQLite, and no async runtime, enforced by crate manifests.

### 4.2 Compile-fail

Each crate owning witness types includes `trybuild` compile-fail tests verifying both build failure and expected diagnostics:

| Crate | Must fail to compile |
|---|---|
| `prima` | Printing, cloning, serializing, or comparing (`==`) `Secret<T>`; passing `AthanorId` where `SharedThreadId` is required |
| `arca` | Constructing `WriteTx` outside Arca; leaking `AthanorTx` past its closure; reusing `SeatCheck` in another transaction; executing another domain's statement; opening `SecurityTx` without `SecurityCap` |
| `sanctum` | Invoking a handler with raw arguments; reusing `Allowed`; minting `AthanorGrant` from a domain; settling a card without `Gate` |
| `teller` | Constructing a response from plaintext secret material |
| `canvas` | Calling `apply` or `act` without `Admitted<Op>`; opening a shared canvas with an `AthanorTx`; calling `commit_shared` with a `Cleared` from another transaction, or with none; building a `Checked`, a `Passage`, an `Opened`, or a `ByHand` outside its module; handing raw operations to either `commit` function ([canvas.md](modules/canvas.md) §5.1) |
| `opus`, `aqua`, `aqua-memory`, `compendium` | Performing an effect without `Admitted<Op>`; touching a shared thread without `SeatCheck`; constructing any witness directly |

Compile-fail tests are consolidated into one test target per crate and execute whenever that crate or any dependency below it changes.

### 4.3 Properties and crashes

- **Property tests (`proptest`):** Parsers never panic; canonical JSON round-trips cleanly; no lease event ordering produces two simultaneous writers; no sequence grants another user access to an athanor; `read_scopes` is monotonic; no chunk boundary splits a masked secret without masking it; revocations never expand rights; a canvas batch applied and undone returns the same document; any interleaving, repetition, and delay of canvas read pages and change items ends at the home's document; no sequence takes a scope off a canvas node that is still there; the asset inspector never panics or allocates past its bounds ([canvas.md](modules/canvas.md) §6).
- **Crash simulation:** A child process is killed at every write point across home open, close, runs, turns, builds, and vault updates. Reopening the home must leave every effect cleanly committed, rolled back, or surfaced as `uncertain`. Write points are counted so adding a new one without a crash test fails CI.
- **Deterministic time:** Clocks are passed explicitly. Tests never sleep; waiting tests block on bounded signals.

### 4.4 Conformance

One generated suite runs every catalog example across all callers ([contracts.md](modules/contracts.md) §4.5), paired with the **authority plane** driven by `contracts/authority.json`. Two exhaustive matrices guarantee zero coverage gaps:

- **`callers × operations`:** Owner, another user, seated member, unseated member, administrator, each standing kind, reagent run, and Aqua turn.
- **`cards × verdicts × surfaces`:** All four card kinds—`Line`, `Ask`, `FreshConfirmation`, and `News`, with `secret` lines and `once_only` lines each separated from other lines—crossed against every verdict and every surface (Prism's system surface, on each of its two hosts; chat channel with and without `allow_once`). Every listed triple must settle; every unlisted triple must be rejected. A `once_only` `Line` is exercised as its own row: `allow_once` settles from Prism alone, `allow_always` is rejected from every surface and leaves no standing answer, and a chat channel settles only `deny`, with `allow_once` enabled for it or not.

### 4.5 Vectors

Every wire format shared across languages is pinned by a single vector file under `contracts/vectors/` tested by every implementation ([contracts.md](modules/contracts.md) §4.4). Editing any vector triggers all readers across Rust (the home's workspace and `apps/prism/`), Go, and TypeScript before merge.

### 4.6 Real-stack proofs

Real-stack proofs assert observable behavior against the shipped `cyfrd`, `cyfr-teller`, `cyfr-hostd`, `cyfr-link`, and Locus container images, the headless `cyfr` CLI, and the packaged Prism app. Proof families cover:

- **Identity, consent, sharing, and files:** `identity-proof`, `handle-proof` and `publish-proof` (host nightly), `join-proof`, `pairing-proof`, `approval-proof`, `share-proof`, `file-offer-proof`, and `tests/browser/run.sh` (the account's own pages, and what each browser does with the cookies of two homes).
- **Locus, stack, and hosting:** `locus-runtime-image`, `locus-backends-image`, `builder-image`, `compose-proof`, `link-proof`, `tailnet-real`, `proxy-hsts`, `release-boot` (incl. `enterprise.sh` and `enterprise-image.sh`), `multi-home-smoke` (two homes under one `cyfr-hostd`), headless clean-Ubuntu server install/setup (`install-screen-proof` server half), `update-proof` (which first opens, on this tree, the database that the last published release archived, by a digest signed for its tag, and refuses a tree that changed a migration which shipped).
- **Client and canvas:** `scripts/stack-smoke.sh --browsers` (starts the built `cyfr` container image via Compose and connects Chromium, Firefox, and WebKit to it); `multi-home-smoke` via the `tests/browser/` harness (two homes under the hosting machine's image that `HOSTED_IMAGE` names, or one made here on the home's); `slice-proof` (taking `cyfrd`, `cyfr-teller`, Prism, and the seed out of `RELEASE_BOOT_IMAGE`, or building them on the host without one, and mounting them with Locus into `node:22-slim` containers, driven by Chrome through a live canvas form and restart); and `scripts/rings.sh` (Prism's ring isolation in Chromium, Firefox, and WebKit against a stub home). `prism-app-proof` (the desktop app's package on Linux, a Mac, and Windows; a pull request runs it on Linux, and `desktop.yml` on each system's package before a release has it). `trusted-path-proof`, `engine-proof`, and a dedicated multi-user canvas proof are *(Not built yet)*.
- **Control-plane isolation and multi-surface security:**

| Proof | Proves |
|---|---|
| `teller-proof` | With `cyfr-teller` under its own OS user ID, zero plaintext secrets appear in `cyfrd`'s memory or logs across intake, attach, and disclosure, up to where a run answers with what it was shown: that answer passes `cyfrd` on its way to the mask, and its memory is looked through before it (reagent probes provisioned via real `entry.pull` + `entry.activate`) |
| `shared-thread-proof` | Administrators cannot read athanors; only seated members access shared threads; after a seat is revoked, each open stream, one that waits for credit among them, ends as `revoked` within 5 seconds and says nothing after, resubscription is refused, subsequent writes and `memory.list` on that thread fail `not_found`, personal `memory.list` and `memory.recall` succeed while omitting items derived from the shared thread, and a message sent as the seat goes is not delivered to the removed member; `aloud` cards re-prompt on join and not on leave |
| `chat-proof` | Pairing, channel ceilings, and revocation verified against Telegram, Discord, WhatsApp, and real TLS Slack Socket Mode stand-ins |
| `card-proof` | Backend system-card verification across `/api/v2/call/system.settle`, `/sync`, and chat bridges: live `Line` (ordinary, secret, once-only), `Ask`, `FreshConfirmation`, and `News` (which never reaches suspended chat channels after declared restore) |
| `slice-proof` | A person in Chrome against `cyfrd`, `cyfr-teller`, and Prism of the home's image, and Locus, mounted into `node:22-slim` containers: setup, vault intake, Aqua turns, cards, a live canvas form and `canvas.act`, chat bridges, custody scan, and restart |
| Multi-user canvas proof *(Not built yet)* | Two seated people and an Aqua on one canvas, with a generated model, a pick, and a seat removed mid-run ([canvas.md](modules/canvas.md) §6) |
| `trusted-path-proof` *(Not built yet)* | With a hostile application bundle and a hostile canvas payload planted against a stub home, and a positive control that the real surface settles: no command settles, seals, or signs, and a dead or foreign token is dropped; nothing draws over, scripts, or sends input to the system surface, and assistive focus cannot enter the application while it is open; a press begun before arming, a held key, a repeating key, and a press spanning a transition each settle nothing; a card settled elsewhere, withdrawn, or expired closes with its reason, and the next card starts guarded; no window, navigation, pointer lock, or element fullscreen opens; the emitted content policies and each engine-egress row equal [prism.md](modules/prism.md) §5.3 and §5.4 |
| `engine-proof` *(Not built yet)* | The renderer holds on each engine: a 200,000-triangle `.glb` beside a 500-node board, forced context loss, keyboard and inset changes, and touch gestures |
| `prism-app-proof` | The desktop app's package, as a person is given it, on Linux, a Mac, and Windows: installed, opened, driven by mouse and keyboard alone and read as a screen reader reads it, against two homes made of the parts of `slice-proof` and the account pages as they are served. On each system: a home given by its setup link before anybody is signed in, for which the passkey signs at `/account/sign`; what it signed, which stands nowhere in the browser's page, brought back by the app's link; whose it is and for which home asked there before the home hears of it, and both done by one press; sign-in at `/account/app` by itself, and a picture picked in the system's own window for files, which the thread shows at once and again after a restart; the window closed while the app goes on, which says so once and opens again as it was, and closed for good where its person turns that off; a sign-out with that home open, after which the app asks its person to sign in, also as it is started once more, and is at that home again once they have; the computer locked by the system's own lock, at which the app leaves its homes and stays away until it is opened, and an app opened while it is locked, which goes to no home; and a package of the same sources whose application was taken over (`taken/`), which tries all that §5 of [prism.md](modules/prism.md) refuses it, over a question of the host's, with a press of its person's and without: it gets none of it, sends nothing out to where a request of the computer's own is seen to come, takes no press and no key, and leaves nothing for the page after it, at the other home or once the app was closed; and an app of the same sources that says it is of an older version, which is offered nothing that is no newer, takes no update that is unsigned, changed since, signed by another key, or signed as another file, and becomes the package that is proven once that is signed by the key it was built with (the test key, whatever the package itself trusts), with its account and its homes. GitHub is stood in for there. Where the system can be asked whether the person is there, as Linux, a Mac and Windows 11 can and a Windows Server cannot: a secret sealed by the engine's own WebCrypto and signed for by the system's own window, which its person first calls off, so that nothing is signed and the card is there still, and after which one press is enough for what CYFR then says, a turn's card answered on the system surface by no hand, as a screen reader does, which comes to nothing while its person is at their browser, and on Windows 11 a card that Narrator itself goes to and allows, a second home, added and gone to by the menu at the name of the one that is shown, that shows nothing of the first and whose folder does not name it, a card of the home that is not shown, which comes in the place of that menu, says whose it is, and is counted in the window's title while it is set aside, the thread that its person left as they come back to a home, a restart at the home it was at, and a signature asked for as the computer is locked, which is asked for anew once it is opened. There a card that comes while its person reads that the app goes on waits with it, out of sight. On Linux: what comes while the window is closed, by notices and by the dot of its picture in a panel, a link that nobody asked for, the panel that goes, whose app comes back before nobody, and a newer app put in its place; a sleep; and what the desktop is told to show of the app (`notices.py` stands in for what shows it): that CYFR has something for whoever is not before it, and that their home is open, that an answer came at the home that is not shown, a press on which leads there, and that something is asked while its person is at their browser, each gone as they come, and none that says more; no notice while the computer is locked, and none of an application that was taken over but the app's own sentences. The `.deb` is installed at a desktop of Ubuntu's, whose locker tells the login manager, and the `.rpm` at one of Fedora's with Xfce's, which the app asks itself. Each has an X server's screen, and in a run of its own a Wayland compositor's, where all but the lock and the sleep is shown again. `machine/` runs the homes in one small emulated Linux where a system has no containers. *(Not built yet:)* the inventories of [prism.md](modules/prism.md) §5.2 read out of the package, with a large binary delivery; a provider grant through the real account pages; sign-in from a cold start and cancelled; the time a switch takes, recorded; an account change and the removal of a home; and what Android leaves on disk between a process death and the next start |
| `prism-app-proof`, somebody new | The same package on Linux, but for one file: a passkey of the proof's own stands in the place of a system's window for one, which a Mac alone has and which no proof presses (`newcomer.mjs`). Somebody who gives the address of their CYFR and has no passkey gets a name, a passkey and a recovery code in the app, and is in that CYFR by two touches. Somebody who closes the app as the account service is out of reach finds their account at the next start, leaves it there, comes back to it, and finishes it by two touches. No file of theirs has any of the code in it. The passkey is in no release: a release build refuses it (`scripts/release-guards.sh`), and so does what packs one |

Three-browser ring isolation runs via `scripts/rings.sh`; of the native client's proof rows, `trusted-path-proof` and `engine-proof` are *(Not built yet)*, and of `prism-app-proof` what its row says ([prism.md](modules/prism.md) §6.2):

| Engine | Driver | Runs |
|---|---|---|
| Chromium, Firefox, WebKit browsers | Chrome DevTools (Chromium) and Playwright (Firefox, WebKit) via `scripts/rings.sh`; full `trusted-path-proof` *(Not built yet)* | Changes to `web/prism/app/`, `web/prism/kernel/{src,static,test}/` (excluding `kernel/src/gen/`), shared `web/prism/` files, or `scripts/rings.sh` |
| WebKitGTK (X11 and Wayland) *(Not built yet)* | `tauri-driver` over WebKitWebDriver | Every change to `apps/prism/` or `web/prism/` |
| WebView2 *(Not built yet)* | `tauri-driver` over Edge WebDriver | The same |
| `WKWebView`, macOS *(Not built yet)* | XCUITest | The same |
| `WKWebView`, iOS simulator; Android emulator *(Not built yet)* | XCUITest; UI Automator | After merge |
| iOS and Android hardware (biometrics, key-store level, real context loss, memory pressure, process death) *(Not built yet)* | By hand, recorded | As the list of §8.1 has it |

Replication is proven in the fortress lane: Arca's own replication and crash suites ([arca.md](modules/arca.md) §6), and `enterprise/` against an S3 stand-in that enforces conditional writes, with the real `cyfrd` in `enterprise/test/boot.sh`. A home's transfer is proven there too: between two nodes, each stopped and killed at every step, and with the real `cyfrd` and `cyfr-teller`. So is its takeover by a node that stands by, with a primary that is cut off for longer than the claim has to stand and then comes back. What becomes of a home whose files were put back is proven in the kernel lane for every row of [arca.md](modules/arca.md) §4.8, with a hosting witness and with the real `cyfr-teller`. `enterprise/test/boot.sh` proves the same of the real programs with `cyfr-hostd` as the witness: with both folders put back together, after a transfer, and at a takeover.

### 4.7 Preparing a home, and proving the shipped one

**CYFR's shipped binaries have no backdoor, feature flag, or command for injecting state.** Proof setup and execution use separate binaries that never run concurrently:

```text
 cyfr-fixture ──writes──► a home's folder ──opened by──► the shipped cyfrd and teller ◄──public API── the proof
 (never shipped)                                         (the images that will be released)
```

- **`cyfr-fixture` (`crates/cyfr-fixture`):** A workspace-only tool linking the same crates as `cyfrd` (permitted by name in `workspace-check`, forbidden as a dependency of any shipped crate; [ARCHITECTURE.md](ARCHITECTURE.md) §2.2). It initializes an empty home folder through the exact same Gate and facades as `cyfrd`, closes cleanly, and exits—never writing rows a facade would reject.
- **Zero fixture secrets:** Teller initializes its own folder when booted; proofs inject credentials afterward through the sealed public intake API just like real users.
- **Real sign-in:** `tests/lib/accounts.mjs` registers test users on the account stand-in and passes their keys to `cyfr-fixture` (which stays strictly offline on the home folder) and the proof; the proof signs in via `POST /auth/sign-in` on every run.
- **Public API only once booted:** After `cyfrd` starts, proofs interact exclusively through public endpoints (including second-user actions and answers to cards).
- **No clock manipulation:** Time-dependent proofs use real short configuration intervals (such as short key-freshness windows).
- **Compile-time `testkit` exclusion:** Release builds fail if any `testkit` feature is enabled, and the release check scans every shipped binary for testkit markers.

## 5. The structure checks

Fast static checks bundled in `workspace-check` (alongside `contracts-gen`) enforce invariants the Rust compiler cannot. They run in both CI lanes in under 5 seconds total:

| Check | Fails when |
|---|---|
| Dependency graph | Any Cargo edge violates [ARCHITECTURE.md](ARCHITECTURE.md) §2.2, references a *never shipped* crate, or duplicates an exclusive crate dependency; a command that names no package would build `cyfr-runner` or leave out another crate; or the crates `cyfr-runner` is built from hold two versions of one crate that is not on the check's list |
| Prism workspace | `apps/prism/` has any edge into the home's workspace but `prism-host` → `prima`; its lint table or `rust-version` differs from the home workspace's, or a crate of it does not inherit them; its `Cargo.lock` is not committed; or its `deny.toml` admits a source other than crates.io, a git source, a license outside the home workspace's list, or an open advisory ([prism.md](modules/prism.md) §2) |
| Unsafe code | Any control-plane crate, `canvas`, or `prism-host` omits `#![forbid(unsafe_code)]`; or `cyfr-runner`, which denies it, holds any but the one block that adopts the descriptors its keeper handed it |
| SQL statements | `arca::testkit::check::<D>()` fails for any domain `D` |
| Outbox coverage | Any outbox record lacks a consumer or any consumer names an unemitted record against the closed composition set ([arca.md](modules/arca.md) §4.4) |
| Route admission | Any route omits an `AdmissionEntry` (and is not a door), or `contracts/admission.json`, `prima::AdmissionEntry`, and Emissary's route table diverge (tests of `contracts-gen` and `emissary`) |
| Task spawning | Any task spawns outside `Scope`, `cyfr-runner` excepted, which holds no home and whose whole process its keeper ends |
| Secret exposure | `expose_secret` or `AcceptedIngress::seal` appears outside its allowlisted files |
| Generated drift | Working tree differs from `contracts-gen write` |
| Test artifacts | `testkit` is reachable from release builds, or `cyfr-fixture` appears in any image or release archive |
| User vocabulary | Prohibited internal terms appear in user-facing text (`scripts/ci/vocabulary.sh`) |
| License separation | Any Apache-licensed component depends on `enterprise/` (`scripts/ci/license-boundary.py`) |
| Documentation links | Any broken relative link or section reference across official docs, or one of those documents is not there |
| Proofs that run | A proof in `tests/` is reached by no workflow and by no `nightly` row of `scripts/stages.tsv`, and does not say in its first lines that it is run by hand |

Every check carries a planted violation test proving it actually fails on bad input, and errors out if zero files were scanned. Allowlists are widened only by explicit decision.

## 6. The two lanes

### 6.1 Which lane

Pre-merge CI routes every PR to either the fast lane or the fortress lane based on changed paths:

| Lane | Workflow | Covered paths | Target time |
|---|---|---|---|
| **Fast** | `fast-product.yml` | `crates/aqua-core`, `crates/aqua`, `crates/aqua-memory`, `crates/canvas`, `crates/bridges`, `web/prism/app`, `seed/`, the Aqua, Memory, and `canvas` catalog families and all fragments generated from them, and the documents beside the code: those at the root, and each README of a crate or a part of Prism | < 5 min |
| **Fortress** | `kernel-fortress.yml` | All other `contracts/`, `wit/`, `crates/{prima,arca,sanctum,teller,compendium,opus,emissary,cyfrd}`, `apps/prism`, `web/prism/{kernel,shared}`, `enterprise/`, `docker-compose.yml`, `Dockerfile`, `apps/locus`, `apps/codex`, `architecture/`, and workflows | Path-gated proofs |

A PR touching both sets runs both lanes. Any unrecognized path defaults to the fortress lane. `crates/canvas` and the `canvas` family are in the fast lane under the same escalations as Aqua (§6.3).

**Classifying generated fragments by owning family.** Editing an Aqua or `canvas` catalog family regenerates fragments inside fortress directories (`crates/cyfrd/src/gen/roster/` and `web/prism/kernel/src/gen/allow/`). A dedicated lane classifier program handles this safely rather than relying on fragile path globs:

1. **Identify generated files.** A file counts as generated only if it matches one of the five per-family generator output patterns or is an output shared by every family ([contracts.md](modules/contracts.md) §4.2):

   | Output | Path pattern |
   |---|---|
   | Rust types | `crates/*/src/gen/<family>.rs` |
   | Dispatch roster | `crates/cyfrd/src/gen/roster/<family>.rs` |
   | Prism client | `web/prism/app/src/gen/<family>.ts` |
   | Browser host lists | `web/prism/kernel/src/gen/allow/<family>.ts` |
   | Conformance examples | `contracts/generated/conformance/<family>.json` |

   Generated fragments inherit their family owner's lane. The browser host's fragment holds what that family adds to the `kernel_only` and `door: http` lists. The native host's two lists (`apps/prism/host/src/gen/catalog.rs`), the catalog digest and Prism test argument schemas (`web/prism/test/generated/call-arguments.json`) are shared outputs. The changes to the catalog that regenerate them determine the lane. Each Rust crate's `build.rs` sorts `src/gen/*.rs` into `OUT_DIR`, included by a static `src/gen.rs`. There are no checked-in module index files to classify.
2. **Verify generator fidelity.** Run `contracts-gen check` first; any hand-edited fragment inside a fortress directory fails immediately rather than sneaking through as generated output.
3. **Check authority impact.** Run `contracts-gen diff main`; if any authority field changed, any operation crossed the `kernel_only` boundary, or any operation gained or lost `door: http`, escalate to the fortress lane regardless of family.

This keeps Aqua and Canvas edits fast without opening any bypass into either host's lists. The classifier itself is tested on five cases: an Aqua family spanning all five outputs, a hand-edited fragment, a modified authority field, a new family, and an unknown path.

### 6.2 What each runs

**Fast lane:** Formatting and lints on modified crates, `workspace-check`, Layers 0–2 for modified crates, conformance for modified catalog families, and `seed-guard`. A change to `web/prism/app` also runs `scripts/prism.sh` (type check, unit tests, build checks for bundle budgets, inventory, and network scan, and ring integration tests) and triggers `scripts/rings.sh` across Chromium, Firefox, and WebKit via `suites.yml` ([prism.md](modules/prism.md) §6.1).

**Why Fast is safe:** Nothing in fast-lane paths can mint authority. A bug in Aqua can generate poor assistant replies, and a bug in Canvas or the application can draw the wrong thing, but none can bypass Gate admission, reach another athanor, access an unseated thread, read secrets, or reach a host that was not allowed through the home—all enforced by fortress-protected crates and, on the device, by Prism's trusted hosts. **One exception is documented and no lane closes it:** where an engine leaves peer connections outside content policy, a compromised application package can send out what its session reads ([SECURITY.md](SECURITY.md) §1.3 item 13). The build's network scan is defense in depth there, not a boundary.

**Fortress lane:** Everything in Fast, plus full Layer 3, Layer 4, and path-gated stack suites:

| Changed area | Additional suites triggered |
|---|---|
| `prima`, `contracts/`, `wit/` | All vector readers (Rust, Go, TypeScript); Locus runner and keeper suites, and its runtime image's for `prima` and `wit/`; the `apps/prism/` workspace's tests |
| `arca` | Statement checks across all domains; crash suites |
| `sanctum` | Full authority plane; `card-proof`; `approval-proof`; identity, share, and pairing proofs |
| `teller` | Secret canary; two-user `teller-proof` |
| `compendium` | `teller-proof` for its registry (`src/registry/`), `update-proof` for its migrations |
| `opus` | The backends image suite, which has a home beside its Locus, for `src/locus/` and `src/programs/`; `teller-proof` for `src/host/`; `update-proof` for its migrations |
| `emissary` | Cross-caller conformance; route, chat, and link proofs |
| `cyfrd` | `release-boot`, `compose-proof`, `slice` |
| `apps/prism/` | `prism-native` (`cargo fmt`, `cargo clippy --locked --workspace --all-targets`, `cargo test --locked --workspace`—including `host_bridge.json`, `system_port.json`, `shell/build.rs` checking command registration against `Command::ALL`, and `shell/tests/wall`, on macOS and Windows there and on Linux at the desktop of `prism-app-proof`, where a real press opens no window from a page, no word of a page's opens the menu at a CYFR's name without one, no press on that menu goes through to the page on Windows, no list or menu of a page's stays over what the host asks, no document that a page can make has more than the page, a page reaches no listener, nothing pressed or typed comes to it while the host asks, what the host asks stays as the application's window goes and comes back by a start from where it was put away with it, and a home that opens late leaves the keyboard where it is—and `cargo deny`), plus workspace and enterprise checks in the fortress lane |
| `web/prism/{kernel,shared}/` | `scripts/prism.sh` (including `host_bridge.json` replay and bundle/ring tests), `scripts/rings.sh` in Chromium, Firefox, and WebKit (on `src/`, `static/`, and `test/`, excluding `src/gen/`), `multi-home-smoke`, `update-proof`, `harness` when `bytes.ts` or `hpke.ts` changes, and `codex` when `static/index.html` changes |
| `crates/canvas` or the `canvas` family, once escalated (§6.3) | `crates/canvas` and its direct dependents; `card-proof` and `prism-native` on catalog changes (plus wire-reader suites on authority escalation); `update-proof` on migrations; `slice-proof` in post-merge `full.yml`; multi-user canvas proof *(Not built yet)* |
| `apps/locus` | Keeper and runner suites, image and VM suites, arm64 build |
| `apps/codex` | CLI, `cyfr-link`, and `cyfr-dial` suites (`compose-proof`, `link-proof`, `update-proof`) |
| `docker-compose.yml`, `Dockerfile` | Each suite that starts the stack: `compose-proof`, `link-proof`, `update-proof`, the stack's own smoke and, for the compose file, the three Locus image suites |
| `enterprise/` | Race-enabled Go suite; `release-boot` enterprise script |

### 6.3 When a fast change is not fast

Three conditions escalate any PR to the fortress lane regardless of path:

1. Any catalog authority field changed ([contracts.md](modules/contracts.md) §3.2), detected by `contracts-gen diff`.
2. Any new crate dependency, or any new use of `expose_secret`, `SeatCheck`, or card kinds.
3. A manual fortress label added by the author (escalation only; no label can downgrade a fortress PR to fast).

The first two are what escalate a change to `crates/canvas` or the `canvas` family: a changed authority field, or a new use of `SeatCheck` ([canvas.md](modules/canvas.md) §2).

### 6.4 After merge

Every merge to `main` runs `full.yml`, whatever changed: every suite of `suites.yml` on amd64, and those that have an arm64 half on arm64 too. Prism, the account pages, the scripts and the wording are its suite `parts`, and the native client is its suite `prism-native`:

- **Failure response.** When post-merge checks fail, CI marks `main` red and notifies the author. A person takes a red merge back, on a pull request like any other; CI reverts nothing by itself.
- **Try-out CYFR deployment.** On green, and where the repository has the settings of a try-out host, `full.yml` calls `tryout.yml`. While `main` has not moved on, it builds the image `cyfr-tryout:<commit>`, tests it with `scripts/stack-smoke.sh`, and has `scripts/tryout.sh` send that same image to the try-out home over SSH. The home runs it only once the image there has the ID of the one that was tested. It goes to no registry.
- **Strictly separate from releases.** `cyfr` installs and updates only images signed by `release.yml` for a release tag; try-out builds are unsigned and can never be mistaken for releases.
- **Fuzzers.** `fuzz.yml` runs them once a week.
- **Nightly runs.** Each night the host runs the `nightly` rows of `scripts/stages.tsv` on `main`'s head: the janitor, `install-server-proof`, `handle-proof`, `publish-proof`, and `update-proof`.

### 6.5 Merging

A PR merges once its required CI lanes are green and code review passes on that exact commit, even if `main` has moved since: the branch need not be brought up to date first. What two changes break together, `full.yml` finds after the merge (§6.4). Changes touching identity, tenancy, authority, credentials, or isolation require two review rounds; all others require one. Reviews run concurrently with CI.

## 7. On this machine

Because this host is shared, never run the full suite locally:

| Command | When to run | Coverage |
|---|---|---|
| `cargo test -p <crate> --lib`, `npm test --prefix <part>` | While editing | Pure rule tests |
| `scripts/stage.sh save` | After edits | Format, lints, and tests for changed files |
| `scripts/stage.sh handoff` | Before marking ready | `workspace-check`, changed crates, direct dependents, and affected conformance families |

- Both staging commands read entries from `scripts/stages.tsv` and queue heavy builds on the shared host slices.
- Keep one `target/` directory per worktree. Shared build caches are performance aids only and never authoritative—GitHub always compiles fresh.
- Wait on long commands using `scripts/await-task.sh`.
- Benchmark budgets reproducibly with `scripts/measure/`.

## 8. Before a release

Every CYFR release requires all six gates:

1. Full post-merge run is green on the exact release commit: the run its push to `main` started, in its last attempt. A run started by hand or for a pull request proves nothing here. `release.yml` asks this first (`scripts/ci/release-commit.sh`), as `scripts/release.sh` does before it tags, and makes nothing of a commit that is not on `main`, that this run has not passed, or whose seed has a version with other bytes than any published release shipped it with. It asks again right before it signs, since GitHub keeps the first answer when a run's failed jobs are run again; and it signs nothing where another release was published since the suites opened a home of the last one (`scripts/ci/proved-against.sh`), nor a release that is published already. It asks both once more as it shows the release.
2. Every real-stack proof passes against the exact candidate images (seeded by `cyfr-fixture`, served by the release images). `release.yml` builds each image once for each architecture, pushes it by digest alone, scans and starts it on that architecture as the digest pulls it, runs the suites of `suites.yml` on those digests, and publishes those same digests. Each program of ours that a proof runs comes out of them, but for the test builds of §8.2. The release is made as a draft, which nobody sees who may not write to the repository: with the signed `release.json` and `checksums.txt`, the attestation of those checksums, and the provenance of every file they name. Then one job, which does nothing else, holds the draft to all of that, and shows it (`scripts/release/publish.py`): each proof by its own verifier, bound to this repository, this workflow, the tag, and the commit (`tests/ci-release-proofs-test.py`); both signed lists by a run at that commit too; each image by its signed digest, whose configuration and every layer for both architectures it downloads as somebody who is not signed in; and the tag, which has to name the run's commit still. Once it is shown, it is compared with what was checked. So whatever ends a run, somebody outside sees nothing of the release or all of it, a run that is begun again finishes it, and one whose tag was given to another commit changes nothing (`tests/ci-release-cut-test.py` cuts one off at every write). The images get their names after that, from the public signed `release.json` alone: the version, and `:latest` for the highest version that is no pre-release. `names.yml` gives them, can be started at any time, and comes to the same each time. One publication runs at a time. Started by hand it makes a candidate the same way, its advisories read too: that pushes each image by its digest, which stays at the registry with no name, and publishes nothing.
3. Each system that the release has the native client for has passed the native platform gate (§8.1). `apps/prism/package/released.json` names those, and says of each other why it is left out. `release.yml` makes the app by `desktop.yml` before anything is merged or signed, and each package is installed, opened, and held to the signatures it is to have there, on a machine that has no signing key. `release-rehearsal.yml`, started by hand on `main`, makes the same packages and packs and sums them as a release's, and publishes nothing.
4. A stranger walk sized to user-visible changes completes with all discovered defects fixed (`.claude/skills/stranger-walk/SKILL.md`).
5. The release verification check passes: zero `testkit` markers in binaries, zero `cyfr-fixture` in images, all images signed and digest-pinned, the schema archived for the releases after it (`cyfr-schema.tar.gz`: every migration's digest, and the empty database this release makes with them; `scripts/release/schema-archive.py`), `release.json` verified directly by `cyfr` (exact four fields and five images), and the browser kernel's digest and every desktop artifact's digest listed in the signed `checksums.txt`.
6. The owner's explicit word to tag and release.

### 8.1 The native platform gate

A system gets the native client once GitHub's machines have shown three things there, and a person has pressed what those machines cannot show: both on the package a person installs, and never on a development build. No simulator or emulator shows one. Each system passes for itself, and each of its processors: `apps/prism/package/released.json` then says `true` of it. One that has not passed is left out by name, with the reason, in the release's note, and holds back no other.

| # | A machine shows | Passes when |
|---|---|---|
| 1 | **The wall between the web views** | While the system surface is open, a hostile application bundle draws nothing over it, scripts and reads nothing of it, sends it no input, and takes no focus from it. It reaches nothing of another home, and after a switch nothing of the earlier one is left. Nothing it does settles, seals, or signs. The application is that of a package made for it from the same sources (§8.2). |
| 2 | **The lock** | From the system's own word that the computer is locked, or on Linux under X11 that it sleeps, the app leaves each of its homes and goes to none, and so nothing is renewed. One that is opened meanwhile goes to none either. Where the machine can ask whether its person is there, as a Windows Server cannot, a signature that was asked for is not made. After it is unlocked the app goes on by itself. |
| 3 | **An update** | The app becomes the newer release that its key signed, and keeps its homes and its account. It refuses one that is not signed, is signed by another key, is no newer, or is another system's. On Linux the app verifies the package, and the system installs it over the older one, by `apt` or by `dnf`. |

`tests/prism-app-proof` shows them, by jobs of `desktop.yml` that a release waits for: on a Mac; on Windows 11 for ARM with the installer of each processor, where its person signs by a PIN of Windows Hello's; on a Windows Server with the x64 one, which that runs on its own processor; and on Linux on each processor for the `.deb` at a desktop of Ubuntu's and the `.rpm` at one of Fedora's, each under X11 and, but for the lock, under Wayland. The Windows Server cannot ask for presence, and has one home in it: what is signed for and what a switch leaves are shown on the others. The sleep, on Linux under X11, is the login manager's word for one: no machine goes to sleep. That the home ends the session of an app that is locked is shown by none of them *(Not built yet)*: they see that the app has left its home.

| System | A person presses, before its `true` | Passes when |
|---|---|---|
| **Linux** | The lock and a sleep under Wayland | Row 2 holds, with a signature asked for as it locks. |
| **Mac** | The signed package, which `main` alone makes | The jobs of `main` have shown the three rows on it. Installed as a person installs it, it opens without a warning and becomes the next one. |
| **Mac** | A sleep, by the lid or the menu | Row 2 holds. |
| **Windows** | A sleep | Row 2 holds. |

**What else only a person can show** is a list, and holds no release back. Whoever has the device tries it on the release's own package, and the release's note names what nobody has tried:

| What | Holds when |
|---|---|
| **Presence and keys** | A real passkey signs in, Touch ID confirms a card, as a face or a finger does by Windows Hello, and a cancelled prompt settles nothing. The seed of the device's key is sealed by the Secure Enclave or the TPM 2.0 where there is one. |
| **200,000 triangles** | After 10 s of warm-up, a scripted 60 s orbit holds a median of 50 frames per second with the 95th-percentile frame under 33 ms, on a hardware renderer; the first frame is there within 2 s of the bytes, and a pick resolves within 50 ms. |
| **The pick-to-edit loop** | Aqua writes a parametric part; a reagent emits its `.glb`; a person presses a face; Aqua receives the part and surface and changes the parameter; a second seated member sees the new part within 1 s of its commit, over 20 runs; removing the first member's seat mid-run stops the write; a pick made before the part was made again resolves as `remade`, never keeping the face. |
| **Input methods and accessibility** | The text and keyboard criteria of [prism.md](modules/prism.md) §6.3 hold on the system's engine, and VoiceOver, NVDA, or Orca completes the row above without a pointer. |
| **Handhelds** *(no package yet: Not built yet)* | After 60 s in the background under memory pressure the viewport returns within 2 s with no black frame; after 20 forced losses the ledger and the JavaScript heap are within 10 % of their values after the first, and resident memory has grown by no more than 50 MB; a `FreshConfirmation` signs with Face ID and with a fingerprint; locking the phone stops its signatures; Android reports a hardware-backed key. |

**The devices to try them on** (**Default**): Linux on integrated graphics (Intel N100 class, 8 GB, Mesa) under X11 and under Wayland, and on NVIDIA's proprietary driver under Wayland; macOS on an 8 GB Apple-silicon laptop; Windows on integrated graphics (Iris Xe class, 8 GB); an iPhone with 4 GB and Face ID; an Android 12 phone with 6 GB and a class-3 fingerprint sensor.

**Kept with the release for each that was tried:** the package's digest, the device model, the operating system and engine versions, the renderer string the engine reports, the frame-time trace, the time a switch of home took, and a screen recording of each biometric and return-link step.

### 8.2 What a proof has that no release has

A proof runs the release's own images and programs. Where one cannot do without a build that only a test has, it is here, with what proves the shipped program instead. No proof changes an image and then speaks of the one it was made on.

| Only a test has | Which proofs | The shipped one is proved by |
|---|---|---|
| Locus's runtime role with the build tag `directlaunch`, which starts each runner itself and needs no right to. The runner it starts is the release's | `slice-proof`; the Locus of `release-boot`, which `teller-proof`, `shared-thread-proof`, `chat-proof`, `card-proof`, `approval-proof`, and `share-proof` have beside a home; the role's own tests | `locus-runtime-image`, `locus-backends-image`, `builder-image`, `compose-proof` (`runtime`), and `scripts/stack-smoke.sh --locus`, on Locus's image |
| The desktop app with an application that was taken over (`taken`), and one that says it is of version 0.0.1 and knows an update by the test key (`older`), each packed from the release's sources | `prism-app-proof` | The same proof on the release's own package for all else, which is also what `older` becomes. The wall is shown on `taken` alone |
| `cyfr` with the build tag `releaseproof`, which reads unsigned releases from a folder | `update-proof`; `compose-proof` (`update`, `update-refused`, `update-fail`, `update-interrupt`) | `scripts/ci/release-binary-check.sh`, on each `cyfr` as it is built for a release; the tests of its signatures in `apps/codex` |
| `cyfr` as the proof builds it from the release's commit, since a release compiles its own last | `compose-proof`, `link-proof` | The same check, and the provenance of the release's |
| A home that is written before it is opened (`cyfr-fixture`), and the custody proof's stand-in for `cyfrd` (`examples/home.rs`) | `release-boot` and the proofs that start homes with it; `custody-proof` | `compose-proof`, `update-proof`, and `slice-proof`, where a person sets the home up by its link; `teller-proof`, where the teller has the release's `cyfrd` |
| An older release's image, made on this one so that it has another digest, and one whose program does not start | `update-proof`; `compose-proof` (the four above) | The same proofs: the release they end on is of the very image the run was given, by its digest |
| `cyfr-hostd` as its own tests compile it, beside the homes of the release's programs that they kill, move, and take over | `enterprise/test/boot.sh` | `release-boot` (`enterprise.sh`, `enterprise-image.sh`) and `multi-home-smoke`, on the hosting machine's image |
| Stand-ins for what is not ours: a model, an account service, a registry, chat platforms, a relay, Tailscale | Each proof that needs one | `handle-proof` for accounts, `publish-proof` for a registry, and `tailnet-real` for Tailscale |

## 9. When a test fails

1. Verify whether the test expectation itself is right; if not, explain why and fix the test.
2. If the test is right, fix the defect in the owning module.
3. Never widen an allowlist, extend a timeout, or add a retry to paper over a failure.
4. Pair every fix with a regression test at the lowest layer that fails without the fix.
