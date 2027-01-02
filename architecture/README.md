# CYFR Architecture & Module Guide

CYFR is a personal workspace for working with AI and collaborating with other people on infrastructure you control. Each open home runs as a dedicated Rust control-plane process (`cyfrd`) paired with an isolated credential-custody process (`cyfr-teller`) under a separate OS user ID, reached through one client, `Prism`: one application and canvas renderer run by a Tauri 2 native host on desktop and mobile, or by a small browser host the home serves for link-based access. Untrusted execution runs on a separate execution island (`Locus` and `cyfr-runner`), while multi-home hosting places `cyfr-hostd` in front to route by hostname and wake or evict idle homes without reading home content.

### Architecture at a glance

One home runs as one `cyfrd` process paired with one `cyfr-teller` process under a separate OS user ID. Self-hosted and hosted deployments run the exact same `cyfrd`; hosting adds `cyfr-hostd` in front to route by hostname and wake or evict idle homes without reading home content.

```text
  DEVICE        Prism (native host or browser host, one application)          cyfr CLI         Chat apps
                     │ HTTPS / WSS (`/sync`, `/api/v2/call/*`, `/device`)     │ host ops       │ webhook / poll
  ───────────────────┼───────────────────────────────────────────────────────┼────────────────┼────────────────
  HOST MACHINE       ▼                                                       ▼                ▼
                [cyfr-hostd]   (hosting only: TLS, Host routing, wake/evict — reads no content)
                     │ Unix socket per home
               ┌─────▼────────────────────── ONE HOME (dedicated uids, cgroup, folder) ───────┐
               │  cyfrd         Gate, athanors, shared threads, runs, Aqua, API, /sync, files │
               │   │ Unix socket (peer uid verified)                                          │
               │  cyfr-teller   SEPARATE UID: keyring only; seals, attaches, discloses, masks │
               └─────┼────────────────────────────────────────────────────────────────────────┘
                     │ signed, sealed, versioned wires (island network)
               ┌─────▼────────────────────── LOCUS (untrusted execution island) ──────────────┐
               │  cyfr-locus keeper · locus-guard (NET_ADMIN) · cyfr-runner · programs / VMs  │
               └──────────────────────────────────────────────────────────────────────────────┘
```

Inside `cyfrd`, Cargo dependencies flow strictly downward across five layers (`cyfrd` → `emissary` → `opus` → `compendium` → `sanctum` → `arca` → `prima`, with `cyfrd` also wiring `aqua` → `{canvas, opus}`, `canvas` → `sanctum`, `aqua-memory` → `opus`, and `{aqua, aqua-memory}` → `aqua-core` → `prima`): `emissary` never depends on `canvas` or any Aqua crate (reaching them only through the Gate dispatch roster), and `aqua` and `aqua-memory` never depend on each other, so routine assistant and canvas work stays in the under-5-minute fast CI lane. The native client is a Cargo workspace of its own (`apps/prism/`) whose host crate depends on `prima` alone ([ARCHITECTURE.md](ARCHITECTURE.md) §2).

## 1. Read in this order

Start here, then read only as deep as your task requires:

1. **This index (`README.md`)** — system overview, key principles, module map, and shared vocabulary.
2. **[ARCHITECTURE.md](ARCHITECTURE.md)** — subsystem ownership, dependency layers, ports, channels, tenancy, and reliability invariants.
3. **[SECURITY.md](SECURITY.md)** and **[VERIFICATION.md](VERIFICATION.md)** — trust boundaries, witness types, threat model, proof layers, CI lanes, and speed budgets.
4. **The module spec** under `modules/` for the exact component you are reading or changing.

## 2. Key design principles

- **Code is the primary context.** Prose docs state ownership, boundaries, and invariants; the code itself is the primary context engineers and agents read for subtle details—so it must stay pristine: one canonical pattern per concept, zero legacy shims or dead paths, and invariants encoded in Rust witness types and concise `//!` module headers rather than buried in external prose.
- **One person, one athanor, one Aqua; collaboration happens in shared threads.** Every action in CYFR has exactly one accountable person. Every person owns one permanent, private athanor and one personal Aqua that neither administrators nor groups can read. Pairs and groups collaborate in shared threads of equal seated members—rich surfaces carrying messages, copied files, tiles, and one canvas that every member draws on, with no execution principal or assistant of their own. A person's Aqua acts in a shared thread strictly under that person's live seat, standing, vault, shares, and consent cards; losing the seat stops it immediately.
- **Single-owner sharing and read-scope tracking.** Sharing is always explicit with one owner: an attach-only vault share to named people, a shared thread's seated members, or everyone on the home. Every run and turn tracks `read_scopes` and prompts the acting person before writing into a shared thread whose current members could not all read those sources.
- **Compiler-enforced authority and single card owner.** Ungated handlers (`Admitted<Op>`), unfenced writes (`WriteTx`), cross-athanor queries (`AthanorTx`), unseated shared-thread access (`SeatCheck`), printable secrets (`Secret<T>`), and `#![forbid(unsafe_code)]` fail compilation. `sanctum::cards` alone raises, stores, streams (`system.cards`), enforces surface ceilings on, and settles (`system.settle`) every authoritative card.
- **Separate-UID credential custody.** Stored secrets are HPKE-sealed by Prism's trusted host, in the browser kernel or the native host, directly to `cyfr-teller`, stored as opaque ciphertext by `cyfrd`, and decrypted exclusively inside `cyfr-teller` under a separate OS user ID.
- **A trusted host, a constrained application, and a canvas of data.** Prism runs one TypeScript application and canvas renderer (`web/prism/app/`) under either a Tauri 2 native host (`apps/prism/`) or a zero-dependency browser host (`web/prism/kernel/`). The trusted host holds the session, the device key, `/sync`, secret sealing, and the system surface where every card is shown; the application holds one `HostBridge` port, serves one home at a time, and never holds a credential. A thread's canvas is a document of structured controls, a 2D board, and 3D scenes: everything a model, a reagent, or another person contributes reaches the application as data, and Prism executes no page, script, or shader that a thread carries ([prism.md](modules/prism.md), [canvas.md](modules/canvas.md)).
- **Language-neutral contracts spine.** `contracts/` declares operations, streams, authority rules, and wire vectors once and generates per-family code fragments for Rust dispatch, both Prism hosts and the application, the catalog digest, and one cross-caller conformance suite.
- **One process per open home.** Self-hosted and hosted deployments run the identical `cyfrd` binary; closed homes consume zero RAM, and no API inside `cyfrd` accepts a home ID.

## 3. Modules

Each module specification under `modules/` follows a uniform seven-section outline—(1) purpose and non-goals; (2) layer, language, binary, and dependency rules; (3) public contracts and owned state; (4) core mechanics and invariants; (5) security rules; (6) testing and speed budget; (7) test doubles and integration contracts. A module's permanent spec is `architecture/modules/<name>.md`.

| Module | Role | Path | Language | CI lane |
|---|---|---|---|---|
| [contracts](modules/contracts.md) | Catalog, WIT, vectors, generators | `contracts/`, `wit/` | YAML, JSON, WIT | fortress |
| [prima](modules/prima.md) | Pure types, codecs, rules | `crates/prima` | Rust | fortress |
| [arca](modules/arca.md) | Persistence toolkit | `crates/arca` | Rust | fortress |
| [sanctum](modules/sanctum.md) | Identity, athanors, shared-thread seats, shares, cards, Gate | `crates/sanctum` | Rust | fortress |
| [teller](modules/teller.md) | Sole process that opens stored credentials | `crates/teller` | Rust | fortress |
| [compendium](modules/compendium.md) | Entries, versions, activation, builds | `crates/compendium` | Rust | fortress |
| [opus](modules/opus.md) | Runs, schedules, programs, files and offers, Locus wires | `crates/opus` | Rust | fortress |
| [canvas](modules/canvas.md) | Each thread's canvas: the document, its kinds and bounds, changes, assets, acts, presence, pointing | `crates/canvas` | Rust | fast; authority fields fortress |
| [aqua](modules/aqua.md) | Each person's assistant, thread content, Memory | `crates/aqua-core`, `crates/aqua`, `crates/aqua-memory` | Rust | fast |
| [emissary](modules/emissary.md) | API, `/sync`, webhooks, OAuth, device channel, the browser host's static files, chat | `crates/emissary`, `crates/bridges` | Rust | fortress; bridges fast |
| [cyfr-host](modules/cyfr-host.md) | `cyfrd`: wiring, listeners, opening, closing | `crates/cyfrd` | Rust | fortress |
| [locus](modules/locus.md) | What a Locus holds of each home and person, and a person's VM | `apps/locus` | Go, Rust | fortress |
| [enterprise](modules/enterprise.md) | `cyfr-hostd`: multi-home hosting on one node | `enterprise/` | Go | fortress |
| [prism](modules/prism.md) | The one client: native host, browser host, and the shared application and canvas renderer | `apps/prism/`, `web/prism/` | Rust, TypeScript, thin Swift and Kotlin | `apps/prism/` and `web/prism/kernel/` fortress; `web/prism/app/` fast |

## 4. Glossary

Shared vocabulary used across CYFR's documentation:

| Term | Meaning |
|---|---|
| **Home** | One CYFR installation with its own directory, SQLite database, keyring, door policy, and `cyfrd` + `cyfr-teller` process pair. |
| **Hub** | An ordinary home kept always online so external accounts can collaborate in shared threads there. |
| **Athanor** | One person's private, permanent workspace and data scope inside a home (`AthanorId` / `AthanorTx`). |
| **Shared thread** | A collaborative thread (pair or group) of equal seated members, with messages, copied files, tiles, and a canvas (`SharedThreadId` / `SeatCheck` / `SharedTx`). |
| **Canvas** | The one persistent document every own and shared thread has: addressable nodes (structured controls, a 2D board, 3D scenes) that people and their Aquas read, point at, and change through the same operations. It is data: nothing in it runs, loads an address, or carries authority ([canvas.md](modules/canvas.md)). |
| **Standing** | A person's delegated authority that acts when they are away—an API key, schedule, webhook, feed, or paired chat channel—governed by one table and state machine. |
| **Card** | CYFR's own question to its person, and nothing else that is drawn: an authoritative decision prompt owned solely by `sanctum::cards` (`Line`, `Ask`, `FreshConfirmation`, or `News`), shown only on a trusted host's system surface. |
| **Tile** | What a person's Aqua puts into a thread beside what is said (`TileId`, the `tile` family): a task, a question, a note, or a group. It carries no authority, and on screen each is called by what it is. |
| **Item** | Whatever stands on a canvas, as a person and their Aqua call it. The canvas's contract and its code name the same thing a node (`NodeId`). |
| **Trusted host** | The part of Prism that holds the credential, `/sync`, secret sealing, and the system surface: the native Rust host, or the browser's kernel document. The application asks it for everything and holds no credential. |
| **Teller** | The dedicated secret-custody binary (`cyfr-teller`) running under a separate OS user ID. |
| **Prism** | The single CYFR client: one TypeScript application and canvas renderer run by either the Tauri 2 native host (`apps/prism/`, desktop and mobile, holding one Ed25519 device key whose seed is sealed at rest, by hardware wherever the device has it) or the browser host (`web/prism/kernel/`) ([prism.md](modules/prism.md)). |
| **Door** | A home's admission policy (allow/deny rules and invitations) controlled by home administrators. |
| **Lane** | A pre-merge CI workflow (`fast-product.yml` or `kernel-fortress.yml`). |
