# Compendium: entries and builds

> **Path:** `crates/compendium` · **Layer:** L2 domain · **Language:** Rust · **CI lane:** `kernel-fortress.yml` (`seed/` in `fast-product.yml`)
>
> **Related:** [README](../README.md) · [Architecture](../ARCHITECTURE.md) · [Security](../SECURITY.md) · [Verification](../VERIFICATION.md) · [Sanctum](sanctum.md) · [Arca](arca.md) · [Opus](opus.md) · [Canvas](canvas.md)

## 1. Purpose and non-goals

Compendium owns entries: what a reagent, a tincture, or a scroll is, which versions an athanor holds, which version is active there, and how each version was produced.

**Owns**

- Entry references and manifests: grammar, validation, and digests.
- Versions, immutable once stored, together with their provenance.
- Activation: the single version of an entry that an athanor runs.
- The registry: OCI pull and push, namespace policy, and signature verification.
- Build orders, executed on Locus through a port.
- Loading the seed entries into each athanor.

**Never owns**

- **Execution.** Reagents run in [Opus](opus.md).
- **Authorization.** Admission, seats, and lines belong to [Sanctum](sanctum.md). Compendium supplies facts through a port and accepts `Admitted<Op>`.
- **Cards.** Compendium raises none, holds no card row, and formats no card text.
- **Credentials.** Registry tokens are attached by [Teller](teller.md), reached through `sanctum::Custody`. A registry asked without one is asked by `cyfrd`, behind `sanctum::OutwardHttp`.
- **Locus wire protocols.** The builds wire belongs to Opus, behind the `BuildRunner` port.
- **What a thread shows.** That is a document of [Canvas](canvas.md), drawn by [Prism](prism.md). A tincture is an entry that is a page, and CYFR runs none.
- **What a program loads.** A scroll is a pack of files a program reads. Compendium says which ones a person uses; [Opus](opus.md) hands files to a program.

## 2. Layer, language, binary, and dependency rules

Compendium lives in the L2 domain layer as a pure-Rust crate linked into `cyfrd`, with no direct database handle or network sockets:

| Property | Value |
|---|---|
| Layer | L2 domain |
| Language | Rust |
| Path | `crates/compendium` |
| Binary | Linked into `cyfrd` |
| CI lane | `kernel-fortress.yml`; `seed/` runs in `fast-product.yml` with the seed guard |
| May depend on | `sanctum`, `arca`, `prima` |
| Must not depend on | `opus`, `aqua-core`, `aqua`, `aqua-memory`, `emissary`, `cyfrd`, `teller`, any HTTP server, any WASM engine |
| Posture | `#![forbid(unsafe_code)]`; no SQLite handle of its own; no socket of its own |

Because Compendium parses untrusted bytes, its parsers are total: every size, depth, and count is bounded, every rejection returns a typed refusal, and no input panics. Archives and source trees are opened and written, components validated, scrolls scanned, and what a registry sent hashed on the home's computing threads (`Tasks::computes`), two at a time, so none of them holds up anyone else's call. Four pulls at a time have a version's layers, up to 32 MiB each, from the first byte until they were gone through; a further one waits before it asks for them. It never executes what it parses and constructs no HTTP client. A pack's settings are read by parsers without unsafe code: JSON by Prima's, TOML by `toml`, and YAML by the events of `saphyr-parser`, which expand no alias.

## 3. Public contracts and owned state

### 3.1 Facade

Compendium exposes four facade structs covering entries, builds, sources, and seed loading:

```rust
pub struct Entries { /* Store, ports */ }

impl Entries {
    pub fn inspect(&self, tx: &AthanorTx, r: &EntryRef) -> Result<EntryView, Refusal>;
    pub async fn pull(&self, op: Admitted<EntryPull>) -> Result<VersionId, Refusal>;
    pub async fn activate(&self, op: Admitted<EntryActivate>) -> Result<Activation, Refusal>;
    // search, publish, deactivate, remove, fork: the same two shapes

    pub fn runnable(&self, tx: &AthanorTx, r: &EntryRef) -> Result<Runnable, Refusal>;      // for Opus
}

pub struct Builds;   // compile, validate, toolchains
pub struct Sources;  // editable trees a build order reads
pub struct Seed;     // seed loading and release follow
```

Compendium defines four operation families, one file each in `contracts/catalog/` ([contracts.md](contracts.md) §2): `entry.yaml` (search, inspect, pull, publish, activate, deactivate, remove, fork), `build.yaml` (compile, validate, toolchains), `source.yaml`, and `registry.yaml` (inspect, add, set, offer, defaults, search).

### 3.2 Ports

Compendium integrates with Sanctum, Opus, Arca, and `cyfrd` through four ports and one reader:

| Port | Direction | Purpose |
|---|---|---|
| `sanctum::EntryFacts` | Compendium implements | Supplies facts the Gate and `sanctum::cards` need: the version of an entry that is in use, as code that asks: its manifest digest, and which tool it is; and whose each tool of one name is |
| `compendium::BuildRunner` | Compendium declares, Opus implements | Runs a single build order on Locus's builds role and returns its artifact or refusal |
| `sanctum::OutwardHttp` | Compendium calls, `cyfrd` implements | Sends one request that carries no credential to a registry, at the pinned address and only where the home's address policy lets its host be |
| `compendium::ports::Scrolls` | Compendium offers, stateless | `active(&ReadTx<'x>, &AthanorGrant<'x>)` lists the scrolls a person uses: each entry at its version, the folder it mounts at, its archive's `BlobRef`, and each file's path, size, digest, and whether it is executable. It reads rows and no blob, and names no type of Opus |
| `arca::ConsumerSpec` | Compendium implements | Declares Compendium's two outbox consumers (`compendium.fill` and `compendium.purge`) and their cursors |

`BuildRunner` returns boxed futures so `cyfrd` can inject it as an object-safe `Arc<dyn BuildRunner>`:

```rust
pub trait BuildRunner: Send + Sync {
    fn run(&self, order: BuildOrder) -> prima::task::BoxFuture<'_, Result<BuildOutput, BuildRefusal>>;
    fn toolchains(&self, athanor: AthanorId) -> prima::task::BoxFuture<'_, Result<Option<Vec<Toolchain>>, BuildRefusal>>;
}
```

`cyfrd` passes each port at construction ([ARCHITECTURE.md](../ARCHITECTURE.md) §4.2). Whenever Compendium starts a background task (such as rerunning a crashed build order or executing seed follow), it takes `&dyn prima::task::Tasks` and never names `cyfrd`'s `Scope`.

### 3.3 Tables

Compendium registers its tables with `arca::domain!` under the `compendium_` prefix, with migrations in `crates/compendium/migrations/`. Each table has exactly one Arca scope ([arca.md](arca.md) §3.1)—`Athanor`, keyed by `athanor_id` first, unless marked otherwise—and no table mixes scopes:

| Table | Holds |
|---|---|
| `compendium_entries` | `(athanor_id, kind, namespace, name)`; origin (`seed`, `built`, `pulled`, `forked`); revision; for an entry that is switched off, the revision its last activation stood at |
| `compendium_versions` | `(athanor_id, entry, version)`; manifest (canonical JSON) and its digest; artifact digest and blob; a reagent's WIT and JSON form, and how many reagents are built into it; a scroll's file list; provenance; `source_scopes`; how many bytes these keep beside the artifact, which its person is charged for with it. Immutable after insert |
| `compendium_activations` | `(athanor_id, entry)` → version; `follows` (`release` or `pinned`); revision |
| `compendium_chosen` | `(athanor_id, entry, version)`: each version that is or was the active one, but for those later than one that was chosen since, for as long as the entry is there |
| `compendium_changes` | `(athanor_id, entry)` → what was changed of its defaults, whether a version runs or none does; its `source_scopes`; and how many bytes it is, which its person is charged for |
| `compendium_seeded` | Every entry that a release ever gave the athanor, which tells what its person removed from what they never had |
| `compendium_shipped` (`Home`) | What each version that any athanor was given of a release came to, so that a release which ships other bytes under the same version is found |
| `compendium_builds` | One build order: source revision, toolchain, state (`queued`, `running`, `ended`), outcome, artifact digest, log blob, `source_scopes` |
| `compendium_orders` (`Home`) | The build orders that have not ended, whoever's they are: what the next opening goes on with |
| `compendium_sources` | An editable source tree: files as blobs, revision, the version it was forked from, and `source_scopes` |
| `compendium_source_revisions` | The last revision the athanor gave a source. It gives none twice, so a source that was removed and made again is at none the one before it was |
| `compendium_registries` | The registry hosts one athanor uses and its namespace choices; stores no tokens |
| `compendium_registry_defaults` (`Home`) | The home's default registry hosts and namespace policy, set by the home administrator; stores no tokens |
| `compendium_outbox_cursors`, `compendium_parked` (`Home`) | Cursors and parked records for Compendium's two consumers ([arca.md](arca.md) §4.4) |

Compendium keeps nothing in a shared thread's scope, so nothing of it opens a `SharedTx`.

Every blob column is declared to Arca.

### 3.4 Events

The canonical event list lives in [arca.md](arca.md) §4.4: a record goes into the outbox only when a named consumer with a cursor must react, while a change that only wakes a reader raises Arca's in-memory signal. Compendium emits the following outbox records:

| Outbox record Compendium emits | Consumers |
|---|---|
| `compendium.entry.activated` | `sanctum.entry` withdraws what the version before waits for |
| `compendium.entry.deactivated` | `opus.entry` suspends schedules, webhooks, and feeds that run the entry |
| `compendium.entry.removed` | `opus.entry` suspends schedules, webhooks, and feeds that run it |
| `compendium.build.ended` | `aqua.work` delivers the build outcome to the waiting turn |

Each outbox record is written inside the transaction that commits the underlying state change.

Compendium runs two outbox consumers:

| Compendium's consumer | Of | Reaction, committed with its cursor |
|---|---|---|
| `compendium.fill` | `sanctum.athanor.made`, `sanctum.athanor.follow` | Stores and activates the seed entries (§4.9) in a new athanor; in an existing one, stores the newer seed versions of the release and advances the activations that follow it (§4.9) |
| `compendium.purge` | `sanctum.athanor.purging` | Deletes the athanor's entries, versions, activations, builds, sources, registries, and their blobs under Arca's `PurgeCap<'x>` for it: a deletion-only capability bound to this transaction that reads no content |

## 4. Core mechanics and invariants

### 4.1 References

An entry reference has the form `kind:namespace.name[:version]`. The kind is one letter: `r`, a reagent, `t`, a tincture, or `s`, a scroll. Any other letter, a long form, and a kindless reference are refused. Without a version, a reference resolves to the athanor's active version. Prima owns the grammar, and `entry_refs.json` holds its Rust implementation to a verdict on every case.

### 4.2 The manifest

`cyfr-manifest.json` is validated in full and stored as canonical JSON (RFC 8785). Its digest serves as the version's identity for consent:

| Member | Meaning |
|---|---|
| `name`, `publisher`, `version` | Must match the reference's name, namespace, and version |
| `description`, `tags`, `category`, `examples` | Metadata for people and callers; `examples` is keyed by function (`api#read`) |
| `caps.egress` | `domains`, `methods`, `schemes` |
| `caps.storage` | `paths` and `actions` |
| `caps.limits` | `timeout`, `max_memory_bytes`, `max_request_size`, `max_response_size`, `rate_limit {requests, window}` |
| `needs.<name>` | A credential need: `type`, `reason`, `required`, `fields`, `hosts`, and `attach {in, name, template}` when attached without disclosure: the one place in a request the person's credential has to be bound to go in |
| `asks` | Action names a reagent may raise through `ask` |
| `dependencies.static` | Exact references a reagent may `invoke` |
| `defaults` | Values a person may override; overrides survive every release, and every run has them (§4.5) |

A tincture's manifest also has `tincture`, its page. **A scroll's has an empty `scroll: {}`, which declares the kind**, and may otherwise have only `description`, `tags`, and `category`: `caps`, `needs`, `asks`, `dependencies`, `examples`, `defaults`, and `tincture` are refused, since a scroll has no authority to declare. It cannot say where it mounts.

**A host may be left to the person.** In `caps.egress.domains` and in a need's `hosts`, `{base_url}` stands for the host of the default `base_url`. Such a default is an address: `https://`, one host's name, and a path if it needs one, without a port, a query, or a `/` at its end. A version that ships another value there is refused, as is a changed one, but that a person may end it in `/`: it is the same address, and a run is given it without. A credential's `{base_url}` must be reached by `caps.egress` as `{base_url}` or `*`, so changing the address never leaves a key with a host the run cannot reach.

Unknown members are refused. Any limit exceeding the platform ceiling is refused at validation and never clamped. A manifest declares what a run may attempt to reach, but grants no authority on its own.

### 4.3 Versions are immutable

- A stored version never changes—neither its manifest nor a single byte of its artifact. Any change ships as a new version.
- Storing the same `(athanor_id, entry, version)` twice with a different digest is refused within that athanor, regardless of origin; distinct athanors own independent `(athanor_id, entry, version)` rows in `compendium_versions`, so builds/pulls never collide or leak existence across tenants, and `PurgeTx` erases them cleanly.
- How a typed function is called from JSON is derived as a reagent is stored, and pinned by `json_form.json`, which the runner also reads.

### 4.4 Storing a reagent

Every incoming reagent passes through a strict validation pipeline before storage:

```
 bytes ─► bounded read ─► component parse ─► feature check ─► import check ─► WIT extract ─► JSON form ─► store
              refuse          refuse           refuse           refuse
```

- **Feature check.** A component using any refused WebAssembly feature is rejected before storage; the list and verdicts are defined in `reagent_features.json`.
- **Import check.** Every import must belong to `cyfr:host@1.0.0` (as declared in `wit/host.wit`) or the WASI 0.2 packages linked by `cyfr-runner` (excluding `wasi:sockets`). Any other import rejects the version so an unlinkable or networked reagent never reaches Locus.
- **What is built in.** How many reagents are built into a version is counted from its bytes as it is checked, whoever it is from: each part that has a memory of its own, but for the reagent itself. A run's assignment says it, two at the most, and its runner refuses a reagent that would hold more memories than that allows for. The number is a bound on what a run may hold, and no proof of where any part came from: that is said by the provenance of a version this athanor built, and by nothing for a part of one that was pulled.

**Storing a scroll.** A scroll's artifact is every file of its pack but the manifest, in one deterministic tar (sorted paths, mode `0644`, no times or owners), so the same files always have the same digest. It is refused unless:

- it has at most 1,024 files, 1 MiB a file, and 16 MiB in all;
- every path stays below the root, spans at most 255 bytes and 8 names, and no file is also a folder (a link refuses the archive);
- it has no `.cyfr-pack.json` at its top, a name the keeper keeps;
- it is a pack: a `SKILL.md`, a `skills/<scroll>/SKILL.md`, or a plugin manifest (`.claude-plugin/`, `.codex-plugin/`, or `.cursor-plugin/plugin.json`).

Every file of a stored scroll version can be read before the version is used: `entry.inspect` at a version lists that version's files, and with `file` answers one of them, a piece at a time. Each page and piece says by the digest of the version's files which they are of, and each one after the first has to be asked for by it: a version that was removed and made again meanwhile is refused (`version_replaced`), so nobody reads a mix of the two. Without a version, `file` reads the entry's source.

A scroll mounts at `<name>` in the `local` namespace and at `<namespace>.<name>` in any other. A name holds no `.`, so no two scrolls share a folder, and nothing in a pack chooses one.

### 4.5 Activation

Each athanor keeps at most one active version per entry in `compendium_activations`:

```
 none ──activate──► active(v, follows) ──activate(v2)──► active(v2, pinned)
                         ├──deactivate──► none, every version kept
                         └──remove──────► none, nothing kept
```

- `activate` commits the new activation row and `compendium.entry.activated` in the same transaction. Runs admitted before that commit finish on the version they started with.
- An activation with `follows = release` advances automatically when a release ships a newer seed version. An activation that is `pinned`, or where the person overrode a default or forked the entry, remains unchanged and the newer version is offered instead. **Updated defaults never overwrite what a person customized.**
- **Changed defaults are the entry's, in every version of it.** `Entries::runnable` answers the version's defaults with the changes in their place, and the hosts they come to. A change that a version has no such default for, or none of that kind, does not apply to it: it runs as it ships, the change waits for a version that has it, and Prism's page and a turn's card say so. The page names the latest version that uses the change. It says so too of an address that the version in use has among its defaults and sends to no host by, where another version does (`EntryInspectAnswer.unused`). An address is not left out: a version that cannot send where its person says is not run (`changes_do_not_fit`), and neither is another one, named exactly, that knows of no such address while the version they use has it moved. It would send where they moved it from. That stays so while the entry is switched off: the row of the changes says which of them are addresses of the version in use, or used last. Nor is one run that takes for an address what no version did as it was changed, since nobody was told that it would send there. Choosing a version with the same changes again tells them, and so does saving the changes again, for which a version has to be in use. The refusal names the change, and how to undo it or, where only the telling is missing, how to be told.
- **The card says every other place.** For a turn's `entry.activate`, Compendium compares where the version that runs sends with where the new one would, each as it stands with its changes: the hosts it names, the addresses in its defaults, and where its attached credentials go. Each new place is on the card, with those that the version that runs sends to and the new one would not. None is among those that a host or a pattern of the new one still has in it, since a run may go there. With them is what stays within a wider one, as a host that `*.example.com` had in it, or at another address of the same host. What stays is new to nobody, so it is said in one fact, as many as that holds and how many more, and left out of a card that has no room for it. An address is another one by its path too, since another party may answer there. A host named by itself and the same host in an address nobody changed are one place. Where no version ran, every place is new. What is changed is changed of the versions that are run by their exact name too, so where the changes come to others than before, the stored versions are compared with themselves too: the chosen one if it could be run before, and each other one with where it went, or with nowhere if it could not be run. That adds new places alone, never one that is sent to no more. What is new for the chosen one is among its places, once, and what is new for any other is on the card under a label of its own. One that cannot run with the changes has none, and what it alone takes for an address counts as told to nobody. Every new place is there whole, and a card that has no room for one is not raised (`line_not_shown`).
- **Another place is asked about each time.** A turn's `entry.activate` that adds a place is allowed once and never for good, and no standing answer covers it ([SECURITY.md](../SECURITY.md) §6.1). The card says that an attached key goes there only where its own destination covers the host, and that a secret the code reads may be sent there, since CYFR holds that to no host.
- **An entry keeps what it was written from.** A turn may write into a source whatever it has read. So `source.write` adds the turn's `read_scopes` to the tree's `source_scopes`, in the same transaction, and they only grow while there is a source of that name. A build order has those of its source and its libraries, and all that a turn which ordered it had read. The version it makes has the order's, and so has the log. A fork has the version's it was made from, and the turn's that made it. When a pull first stores a version, that has what the turn that pulled it had read, which chose it by that, and none where its person did. Whoever pulls it again leaves that as it is. What it was written from where it was published no registry says, so nothing is recorded of that. A person's own writing and what a release ships have none.
- **Whoever is told anything of an entry has read that.** Every operation names it to the Gate before it answers or refuses: `entry.inspect`, `entry.search`, and `build.validate`, and every call that changes an entry and says how it stands. `run.start` does too, and each run of the entry begins with it (`Runnable.sources`). A program is given its person's scrolls before it hears anything, so a turn it thinks for has read what those were written from (`ActiveScroll.drew_on`).
- **Changed defaults keep what they were written from.** They have one row, whichever version runs and while none does, and `source_scopes` stands in it: all that the turn which wrote them had read, in the same transaction, and nothing for what their person wrote. An activation that says nothing of the defaults keeps both. `entry.inspect` says that its answer drew on them, and `Runnable.sources` carries them to every run.
- **A run is of the build it began with.** `Entries::began` answers a version for a run only while its manifest and its artifact are those the run was admitted with. Another made by the same name and version since is refused (`entry_made_anew`).
- `deactivate` switches an entry off. Whatever asks for it without a version is refused then as switched off (`entry_not_active`), and not as one that is not there. Its versions, source, and builds stay, and what the person changed of its defaults is kept for whichever version they choose next. No release switches it on again: a newer seed version is stored and offered. Whatever was allowed that would activate it again is dropped in the same transaction, also where the entry was off already. An activation's revision only rises while the entry is there, across `deactivate` too, so consent to one activation is never consent to a later one. A caller that names an exact version still finds it, as it finds any version that is stored and not active.
- **Scrolls in use have a common limit.** Activating a scroll is refused (`scrolls_too_large`) where all active scrolls together would pass what one program is given: 8,192 files or 128 MiB (`keeper_protocol.json`, `pack_bounds`). A release that would pass it leaves its version offered.
- **Each version of a scroll is consented to by itself.** A turn that activates one has its person asked every time, on a card that names the version, its files' digest, and the files in it that hold hooks or scripts or may bring a server ([SECURITY.md](../SECURITY.md) §6.1).
- **A stored version that is allowed no more costs itself alone.** A manifest is held to what this home allows each time it is read. One that no longer passes is refused as `version_unusable` where that version is asked for, started or switched on. Its entry is listed with what the manifest says it is, as one no version of which is in use, and can be removed or given another version; every other entry is as it was.
- **Choosing a version makes it its tool.** An activation writes the version down as chosen in its transaction, and ends there that any later one is. An older one stays chosen. What a person always allows is allowed to the tool, and holds for its chosen versions alone ([SECURITY.md](../SECURITY.md) §6.1). `Entries::code` says of a version which manifest it is and which tool, or that it is none yet, to whoever is asked for leave by it or by what it started. Each change tells Sanctum in its own transaction of every version that is stored, whose tool it is and whether it is chosen (`sanctum::cards::ToolVersion`). By `activate` (`Cards::chosen`) what waits says of each which tool it is now, and a tool that has no chosen version any more loses what it was always allowed. By `deactivate` and `remove` (`Cards::ends`) every tool of that name loses it.
- **An entry is its athanor's alone.** What a person shares is a credential ([sanctum.md](sanctum.md) §4.6), and no `AthanorTx` of an athanor is opened for anybody but its person.

### 4.6 Provenance

Every version records its origin: `seed`, `built` (build order, source revision, and toolchain digest), `pulled` (registry, repository, OCI digest, signature bundle, and the fingerprint of the key that signed), or `forked`. `entry.inspect` says of each pulled version, in its list and of the one it describes, the digest its maker published it under, which is of its image manifest and not the version's own `digest`, and whether the key its namespace was held to then had signed that. Nobody else is known to have signed it. `signed: false` says that the namespace was held to no key, so no signature was looked for, and not that there is none. What `entry.search` and `entry.inspect` say of the entry itself is the origin of the version in use, or of the one stored last where none is.

**Whose tool a version is** comes of its origin, in one place (`Provenance::tool`): the entry's name with `release` for `seed`, `athanor` for `built` and `forked`, and for `pulled` the registry and the key's fingerprint, or none. What was built or forked here with the code of others (`Provenance::others`) has `athanor` and after it the registry and key of each of those. `Provenance::maker` says the same in words, for the card on which a version is chosen and for Sanctum's list of what is always allowed (`EntryFacts::makers`). A version that was let in by a signature before its key was written down has its own release's digest in the place of the key, and is a tool by itself. Two versions with the same are one tool, and what a person always allows it holds for both ([SECURITY.md](../SECURITY.md) §6.1). Nothing else compares origins for that.

### 4.7 The registry

- **Pull.** Compendium resolves the tag to a digest, fetches by digest, verifies the signature bundle against the identity required by the namespace policy, and validates the artifact per §4.4. Nothing is stored before every check passes.
- **Whose signature.** Only a namespace that its puller's home holds to a key is checked. Compendium reads the registry's list of what refers to the release (`referrers/<digest>`), up to eight signatures, and wants one bundle that the key signed over that digest. A signature that is not there, was taken down, is not what it hashes to or does not read, its manifest as its bundle, is passed over for another beside it. Where none is good, the pull is refused: `signature_missing` where there is none, and `signature_refused` for one that does not read as for one of another key, since nothing an unverified bundle says of itself is believed. A registry that gives no answer is not taken for one that has no signature, and neither is an answer that is no such list (`registry_answer_unknown`): only a list of nothing says that a release is not signed. Whose key holds is asked before the first request, as each request goes, and once more in the write that keeps the version: a namespace that is held to a key, or to another, while a pull of it is under way ends that pull (`registry_changed`), and it is asked for anew. The same holds for each request of a publication.
- **What there is to get.** `registry.search` asks a registry for the list CYFR's own keeps beside its repositories (`GET /v1/entries`, the `entries` section of `registry_wire.json`): 50 versions at a time, by words and by kind, the latest first. Whoever asks names the registry, one the person or the home has, before anything is sent. The credential chosen for it goes along only where its seal covers the list. Otherwise the list is asked for without one, and a registry that then wants one is told as such (`registry_list_credential_unfit`). A registry without that list is refused by name (`registry_has_no_list`), and an entry is still got from it by its reference. What a list says is an outsider's text: it is bounded, nothing of it is stored, and an entry whose reference does not read is left out. A person searches, and a turn does not.
- **A kind has its own content layer.** `registry_wire.json` pins one media type for each: a scroll is one `application/vnd.cyfr.scroll.v1.tar+gzip` layer, and an image that carries a functions or WIT layer beside it is refused.
- **Push.** Only a version built or forked by this athanor may be pushed, signed as required by policy, with the credential its person chose for the registry. Publishing makes the version public for good, so its person signs for it (`fresh: publication`, [SECURITY.md](../SECURITY.md) §6.2): the card is the host's own and says the entry at its version, the registry, the release's whole digest and whether it goes signed. That last is said by whether the call carries a signature (`words.whether`), so nothing can be signed for as signed that goes without one: the call has no other word for it, and a release goes signed with a bundle that was checked against the key its namespace is held to, or not at all. A turn's call is asked about on a card its person answers each time. What would be public is looked at first with `entry.inspect` (`release`), which sends nothing and answers the registry, the digest of the release's image manifest and whether its namespace is held to a key. `entry.publish` names that digest and publishes that release or none (`release_changed`); the signature it was signed for with is used up before anything is sent. It answers `published` with the entry, the registry, the digest and whether this call put a signature beside it; of one that stands there from a call before it says nothing. The call is `replay: keyed`: made again under its key, as a kernel does whose connection went while it was at work, it sends nothing and is answered what the first came to, the registry's no or that it is public, or that the first is still at work (`call_in_progress`). A turn's repeat is answered `answer_lost`, since its person may have been asked instead. In Prism, *Publish this* at a version of one's own reads first and says at the button what the card will say. Where the digest, or whether it is to be signed, is another by the next press, the step begins anew and says what became of a signature that was pasted. A version with a build (`+`) is not published, since a tag has none.
- **What is sent, in order.** Each part of the release as a blob that the registry does not have yet, the image manifest under its version, then for a signed release an empty config, the bundle, and the signature's manifest under what it hashes to (`registry_wire.json`, `oci.signature`): an image manifest whose `artifactType` and one layer are the Sigstore bundle of version 0.3, and whose `subject` is the release. A bundle of another version is refused before anything is sent (`signature_version_refused`). For a signed release the empty config goes first, since a registry knows no repository that nothing was put in, and then the list of what refers to the release is asked for: where the registry keeps none, or answers what is no such list, nothing of the release is sent (`registry_keeps_no_signatures`): its signature would be found by nobody. A bundle is taken only where the namespace is held to a key it is checked by; with none, a call that brings one is refused, a person's and a turn's alike (`signature_unasked`), and a release is published unsigned.
- **A release is public before its signature is.** A registry may list a release a moment after it took it, and refuses the signature until then. Compendium asks again for 15 seconds, as long apart as the registry says, puts the image manifest once more, and asks a last time. If the signature is still not taken, the call is refused with `signature_not_published`: the release is public and unsigned, a home that holds its namespace to a key does not pull it, and publishing it again, a new call that is signed for anew, finishes it without sending a part twice. What the registry says of the release meanwhile is said as that: taken down (`release_not_taken`), no such release (`release_not_there`), as many signatures as it keeps (`signatures_full`). Where no answer came, the call says that the release was taken and that nothing is known of its signature (`signature_unknown`). The manifest under its version is what makes a release public: once that is handed over, only that the registry took it or a plain no (4xx) is an answer, and anything else, a 5xx among it, is `release_unknown`, with where to look, and never that nothing was done. A registry's no to whoever publishes is `publishing_refused`, to an upload as it begins as to what is put, and never a credential to choose anew: a publishing key is for one namespace. A version it took down is said as that (`release_not_taken`), whichever request met it.
- **Who signs.** The person, outside CYFR, with a key of their own: nothing in a home holds a key that signs a release. A signature is a Sigstore bundle over an in-toto statement of the digest, or over the image manifest's bytes, and the public half of the key is what a puller names for the namespace.
- **Which registry.** The one a call names, if it is one the person or the home has, else the person's own choice for the namespace, else the home's, else the first registry of the person's, else the first of the home's. A home whose administrator chose none uses CYFR's own, `https://registry.cyfr.run`; one whose administrator chose an empty list uses none. No other is asked, whoever names it, a person's page or a turn (`registry_not_chosen`): what is asked of a registry goes out of the home.
- **Choosing one is signed for.** `registry.add` gives a person a registry, and `registry.offer` gives everyone one, each under a fresh confirmation (`registry_choice`). Its card says what else comes of it: a person's first registry goes before the home's for every namespace that neither they nor the home placed, and for one that is there already the credential is replaced, or taken off.
- **Everything else is a change of what was seen.** `registry.inspect` answers what stands and its revision. `registry.set` and `registry.defaults` take the whole of it with that revision as `seen`, and answer `changed` and do nothing where it is another by now. They order what is there, take it away, place namespaces and change a credential. They refuse an address that is not there (`registry_not_chosen`), and to take away a registry that a namespace still comes from (`registry_in_use`). A namespace makes no registry one that is asked: where its registry went from the home's list, a pull of it is refused. Each list holds 16.
- **How much at once.** One person has at most 4 pulls, publications and searches open (`MAX_OPEN` in `registry/open.rs`), and one more is refused (`pulls_open`). Of a version's own bytes the home takes 4 pulls' at once and 2 of one person's (`sanctum::fair`), so that whoever pulls from a slow registry keeps nobody else waiting. Every part of an answer is read as far as that part may span: 256 KiB for an image's manifest, 1 MiB for a list.
- **Credentials.** A person may choose a credential for a registry: a stored one of the kind `registry`, in use, and bound to the registry's address for `GET` and `HEAD`, on a path that something is asked under (`/v2/`), and sealed to go as `authorization: Bearer {}`. `registry.set` refuses any other as it is chosen (`registry_credential_unfit`). Teller attaches it to every request to that registry through `sanctum::Custody::send`. `compendium_registries` stores no tokens.
- **What is public needs none.** A registry without a chosen credential is asked without one, by `sanctum::OutwardHttp`. Each request is allowed by itself, by the call that makes it, as one with a credential is (`Cards::registry_bare`), in the one read that also finds the registry and its credential chosen as they were before its name was looked up (`registry_changed`), and a turn's person is asked first all the same. A registry that answers `401` or `403` wants a credential, and the refusal says so (`registry_credential_missing`). A push needs one, and is refused without it before anything is sent. Whatever keeps an answer from coming whole has the registry's own reasons by either way (`sanctum::Unheard`), except where the home's Teller cannot be used.
- **Namespace policy.** `local` never leaves a home and is never pulled. Dotted namespaces (`stripe.com`) are verified by the registry.

### 4.8 Build orders

A build order is `(source revision, toolchain)` within one athanor. Compendium validates the sources, inserts the `queued` row, and calls `BuildRunner::run` outside any transaction. The returned build output is verified inside the transaction that finalizes the order:

- The artifact digest matches what the builds role reported, and embedded libraries are named by reference and digest within the bounds of `locus_builds.json`. Whose code those brought is kept with the version (`Provenance::others`), as of a fork whose it was, and of whatever is built by the fork's name after it (`rows::forked_from`), and makes it another tool than what was made here alone ([SECURITY.md](../SECURITY.md) §6.1).
- The artifact passes §4.4 validation like any other untrusted bytes; locally built artifacts receive no implicit trust.

A scroll, and a tincture that names no build tool, have the toolchain `static`: the source is the artifact, checked and stored in-process, and no order reaches Locus. A source holds at most 512 files and 1 MiB. A larger scroll can be pulled and activated, and cannot be forked or edited here (`scroll_too_large_to_change`).

A version of a tincture holds its pages, not all that a build tool made them from. A fork of one this athanor built has the source it was built from, while that is as it was then. Any other fork's source is the pages, with no build tool named, so it is built as it is.

An order that the home's own trouble left open—a crash, a database that could not be read or written—is run again: by one supervised task, as the home starts and half a minute after a build was left. An order whose person was let in no more ends as `abandoned` as soon as they are let in again. Build execution is replay-safe. An order that ends with no version needs no room, so a full disk does not hold it open; one whose version the disk or its person's storage has no room for ends as `storage_depleted` or `storage_quota_reached`, also where the room goes as it is stored, and is not built again for that.

An order keeps the place of what ordered it among the home's outbox records (`compendium_orders.record`). One whose person's account was closed after that ends as `abandoned` and stores nothing, whether it waits or runs as that happens, and whether the account is closed still or served again as somebody comes to it. It takes no place of one that is ordered anew (`ExecutionFences::asked_by`, [Sanctum](sanctum.md) §4.7).

### 4.9 Seed loading

The release loads six entries of `seed/entries/local/`: five reagents (`files` 1.1.1, `github-actions` 1.1.0, `http` 2.0.4, `openai` 2.1.1, and `openrouter` 2.1.1) and one scroll (`cyfr` 1.2.9), CYFR's own instructions and the reagent guide. The home's image holds these kinds alone. The folder's tinctures are what tests read and what the builder is proven with; no home is given one, and those an athanor stores already stay as they are.

- When a new athanor is created, the `compendium.fill` consumer of `sanctum.athanor.made` has it follow the release (`Seed::follow`) as any other does: it has met none of the entries, so each seed version is copied into it (about 2 MB total) and activated with `follows = release`, in the same transaction that advances its cursor. Heard of late, it brings back nothing that its person removed since.
- On startup under a newer release, `sanctum::follow` emits `sanctum.athanor.follow` for existing live athanors; `compendium.fill` stores the newer seed versions (recording `compendium_seeded`) and advances activations that still follow the release, skipping cleanly on quota or low-disk pressure without parking. Bytes are charged until they are collected, so the first athanor of an opening with no room has the store collect what nobody holds, and is staged for once more: what the home let go of as it opened makes room for what the release brings.
- **What there is no room for waits.** An entry of a release that an athanor still has no room for is not stored, whoever shipped it: a release has no quota of its own. The home opens without it, says how many athanors wait, and keeps all else as it was. The next opening owes that athanor the entry again, and stores and activates it once there is room.
- Stored seed versions are compared by manifest, artifact, and reagent WIT digests. Any mismatch halts startup with exit `78`—indicating a shipped version was modified, which `scripts/ci/seed-guard.sh` prevents before release.

## 5. Security rules

- **Effects require a witness.** Every mutating function takes `Admitted<Op>`; every read takes an `AthanorTx`, never a bare ID.
- **One athanor per statement.** `arca::testkit::check::<CompendiumTables>()` rejects any statement on an athanor-scoped table that is not bound to its athanor.
- **Outsiders receive a not-found refusal**, using the exact wording returned for a nonexistent entry.
- **Parse, never execute.** No bytes from a manifest, archive, or WebAssembly component execute inside `cyfrd`.
- **Digest before trust.** Artifacts are addressed by digest at every hop. A registry tag is never the identity, and locally built artifacts pass the same checks as pulled artifacts.
- **No credentials in memory.** No type in the crate contains a `Secret<T>`.
- **Declared, never granted.** A manifest says what a run may attempt to reach. That grants nothing; Sanctum's Gate and cards decide.
- **Publication is explicit.** Only `publish` transmits an athanor's bytes outside the home.

`trybuild` compile-fail cases: calling `activate` without `Admitted<EntryActivate>`; reading an entry through a `SharedTx`.

## 6. Testing and speed budget

Compendium's test pyramid spans pure rule checks, in-memory crate tests, catalog conformance, vector pinning, and full-stack proofs:

| Level | What | Budget | Command |
|---|---|---|---|
| Rules | Reference grammar, manifest validation, activation transitions, and seed follow (pure) | under 1 s | `cargo test -p compendium --lib` |
| Crate | Facade on `arca::testkit` with `FakeBuilds`, `sanctum::testing`, and a fake registry | under 10 s | `cargo test -p compendium` |
| Conformance | Catalog examples for its four families across every caller | under 60 s | `cargo test -p compendium --test conformance` |
| Vectors | `entry_refs.json`, `json_form.json`, `reagent_features.json`, `locus_builds.json`, `registry_wire.json`, `keeper_protocol.json` (`pack_bounds`) | in the rules run | same |
| Real stack | `tests/builder-image` and `tests/registry-stand-in` | CI | Fortress |

CI lane: `kernel-fortress.yml`; `seed/` itself runs in `fast-product.yml` with the seed guard.

## 7. Test doubles and integration contracts

Compendium publishes its contracts and test doubles:

- **Types.** `EntryRef`, `Manifest`, `VersionId`, `Runnable`, `BuildOrder`, and `BuildOutput`, with their serde representations frozen by vectors.
- **`compendium::testkit::Shelf`.** An in-memory `Entries` preloaded with every version in the release's seed folder, answering `runnable` from the real manifests. Opus and Aqua build against it.
- **`compendium::testkit::FakeBuilds`.** A `BuildRunner` returning a fixed artifact for a known source and every refusal defined in `locus_builds.json`.
- **`compendium::testkit::facts()`.** A table-driven `sanctum::EntryFacts` backed by `Shelf`.
