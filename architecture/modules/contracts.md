# Contracts: the language-neutral spine

> **Path:** `contracts/`, `wit/` · **Layer:** Above every layer (schemas, vectors, WIT, non-shipped generator) · **Language:** YAML, JSON, WIT, Rust (generator) · **CI lane:** Fortress (fast for `aqua`, `aqua-memory`, and `canvas` non-authority changes)
>
> **Related:** [README](../README.md) · [Architecture](../ARCHITECTURE.md) §8.2 · [Security](../SECURITY.md) · [Verification](../VERIFICATION.md) · [Prima](prima.md) · [Emissary](emissary.md) · [Canvas](canvas.md) · [Prism](prism.md)

## 1. Purpose and non-goals

Rust, Go, and TypeScript meet here and nowhere else. Every contract is a human-readable file that each implementation generates code from or validates against.

**Owns**

- The **catalog**: every operation and stream, including its arguments, answers, authority metadata, and user-facing copy (`words`).
- The **WIT world** that reagents compile against (`wit/host.wit`).
- The **vectors**: one fixed test-vector file for every wire implemented by two languages.
- The **generator** (`contracts-gen`) that turns the catalog into code fragments, the host lists, and the catalog digest, plus the drift check that keeps generated files in sync.
- The **conformance suite**: a single generated and hand-curated example set executed through every caller surface.

**Never owns**

- Behavior. Handlers, policy decisions, and database tables belong to their owning crates.
- Single-crate data shapes. A type read by only one crate stays private to that crate.
- Backward compatibility. Each contract has one active version in the tree; CYFR components ship together and reject older contract versions rather than maintaining shims.

## 2. Layer, language, binary, and dependency rules

The repository layout separates declarative schemas, wire vectors, WIT interfaces, and the build-time generator from all shipped binaries:

```
contracts/
  schema/catalog.schema.json     the shape of a catalog file (JSON Schema 2020-12)
  catalog/<family>.yaml          one file per operation family, written by the family's owner
  vectors/*.json                 cross-language wire vectors (§4.4)
  gen/                           the generator: a workspace crate, `contracts-gen`, never linked into a product
  admission.json                 pre-gate `AdmissionEntry` and door route table (SSOT for `prima::AdmissionEntry`, Emissary routes, and `diff`)
  authority.json                 every kind of caller by scope and effect; every legal (card, surface, verdict); the confirmation table
  generated/                     its language-neutral output, a file for each family
wit/host.wit                     cyfr:host@1.0.0, immutable (§4.7)
```

Dependency and build boundaries keep `contracts/` and `contracts-gen` isolated from product code:

| Property | Value |
|---|---|
| Paths | `contracts/`, `wit/` |
| Layer | Above every layer (build-time and test-time only; never linked into a shipped binary) |
| Language | YAML, JSON, WIT; Rust for `contracts-gen` |
| `contracts/` dependencies | None in the workspace |
| `contracts-gen` allowed dependencies | `serde`, a `serde_yaml`-class parser, `jsonschema`, and a formatter; no product crate (`prima` included) |
| Runtime readers of `catalog/` | None; shipped binaries read generated code only |
| Unsafe code | `#![forbid(unsafe_code)]` in `contracts-gen` |
| CI lane | Fortress (`aqua`, `aqua-memory`, and `canvas` non-authority edits use the fast lane) |

Generated files are committed to the repository, carry a `DO NOT EDIT` header, and are verified by regenerating and comparing. Normal builds never run the generator.

## 3. Public contracts and owned state

Contracts holds no runtime state, no database tables, and no events. Its public surface consists entirely of the files below.

### 3.1 A catalog file

Each operation family is declared in one YAML file authored by its owning crate, such as `contracts/catalog/share.yaml`:

```yaml
# contracts/catalog/share.yaml
family: share
owner: sanctum

operations:
  share.create:                   # the submit of a host page of Prism
    summary: Let someone else use a credential of yours.
    # one credential; to one person, a shared thread's people, or everyone here
    effect: write                 # read | write | execute | destructive | external
    planes: [external]            # external | run | turn
    caller: person                # anonymous | person | channel | any
    scope: athanor                # athanor | shared | thread | home | none
    fresh: credential_sharing     # a row of the confirmation table, or absent
    kernel_only: true             # only a trusted host's own code calls it, never the application
    replay: keyed                 # safe | keyed | never
    reduces_authority: false      # true | false | by_card | by_arguments
    recorded: true
    resource: { arg: subject, kind: share_subject }
    args:
      type: object
      additionalProperties: false
      required: [subject, audience]
      properties:
        subject:  { $ref: "#/$defs/Subject" }
        audience: { $ref: "#/$defs/Audience" }
    answers:
      shared:
        type: object
        additionalProperties: false
        required: [id, subject, audience]
        properties: { id: { $ref: "#/$defs/ShareId" }, subject: …, audience: … }
    words:
      title: Share this
      sentence: They can use it, and see its name, kind and hosts, also after you change them, and that it is yours. They never see the secret. You can stop sharing at any time.
      labels: { subject: What, audience: Shared with }

  share.list:                     # a read for its person alone, and for no turn
    summary: What you share, and what is shared with you.
    effect: read
    planes: [external]
    caller: person
    scope: athanor
    kernel_only: false
    replay: safe
    args: { type: object, additionalProperties: false }
    answers: { shares: { … } }

streams:
  share.changes:
    subject: { type: object, additionalProperties: false }
    item: { $ref: "#/$defs/ShareChange" }
    lane: bulk                    # system | interactive | bulk
    kind: journal                 # journal | delta | bytes
    replay_window: { items: 500 }
    planes: [external]
    caller: person
    scope: athanor
    kernel_only: false

$defs: { … }
```

### 3.2 Authority fields

Every catalog entry must explicitly declare the fields that govern admission, host isolation, and durability:

| Field | Meaning | Default |
|---|---|---|
| `planes` | Execution planes that may expose the operation (`external`, `run`, `turn`) | None (required) |
| `caller` | Caller class accepted (`anonymous`, `person`, `channel`, `any`); `channel` covers paired and external chat channels, and `any` admits either a person or a channel | None (required) |
| `scope` | Target tenancy scope: `athanor` (the caller's own), `shared` (a shared thread the caller sits in), `thread` (either, based on the named thread), `home` (administrator scope), or `none` | None (required) |
| `kernel_only` | When `true`, only a trusted host's own code may invoke it: each of Prism's hosts refuses it from the application ([prism.md](prism.md) §3.1, §4.7); applies to both operations and streams | None (required on every `external` operation and stream) |
| `turn_card` | Guard policy when invoked on the `turn` plane (`none`, `scoped`, `once_only`): `none` executes directly, `scoped` checks or raises a `Line` that can be allowed for good, and `once_only` raises a `Line` restricted to once (`allow_once` or `deny` only, never `allow_always`, and allowed on Prism's system surface alone) | Required on every operation with the `turn` plane; forbidden without `turn` |
| `fresh` | Confirmation-table row required for step-up verification | Absent |
| `refuses` | The reasons of its family's own that it is refused for and that its caller can do something about, a closed set. The generator writes them as a type of Prism's application, which has one table of words with an entry for each (`refusals.ts`) | Absent |
| `reduces_authority` | When `true`, the operation only removes or restricts authority and stays admitted when storage is depleted; `by_card` is reserved for `system.settle`, where the verdict and card decide; `by_arguments` is reserved for `channel.update` and `vault.update`, where the arguments decide ([arca.md](arca.md) §4.6) | `false` |
| `gives_room` | When `true`, the operation deletes what its person keeps, and a home whose disk is nearly full takes it all the same ([arca.md](arca.md) §4.6). It takes no authority away: its caller's calls are counted as any others, and it may not touch what the reserve keeps for that. Only for a `destructive` operation that is not `reduces_authority` | `false` |
| `effect`, `replay` | Side-effect class (`read`, `write`, `execute`, `destructive`, `external`) and retry behavior (`safe`, `keyed`, `never`) when a response is lost. Operations whose answer returns a one-time secret stored only as a hash (`channel.pair`, `channel.create`, `invitation.create`) use `replay: never`. So does `program.input`, which would be typed twice: no record holds a key of it. | None (required) |
| `recorded` | Whether calls are audit-logged, and counted among their caller's calls of a minute. `false` is allowed on a `read`, and on `program.input` by its name, since what a person types into a program may be a secret ([SECURITY.md](../SECURITY.md) §1.3) | `true` |
| `comes_to` | What each answer of a recorded operation says came of the call, which is all its record keeps of the answer ([sanctum.md](sanctum.md) §3.4): `done` is what was asked, `begun` is what goes on or what somebody has still to finish, `asked` is that nothing was done and its person is asked first, `nothing` is that nothing was changed, and `failed` is that whoever did it says that it failed, which does not say that nothing came of it. `{ done_unless: <field> }` names a boolean of the answer that says so itself. It covers every answer and no other | Absent only where `recorded: false` |

No operation accepts an athanor ID as an argument: `scope: athanor` always targets the caller's own athanor. Operations with `scope: shared` or `scope: thread` name the target thread, and the Gate verifies the caller's seat.

These fields are the **authority fields**: changing any of them runs the fortress CI lane regardless of which catalog file changed ([VERIFICATION.md](../VERIFICATION.md) §6.3).

**The `door` field.** An operation may also declare `door: http`. It is then carried by the HTTP door alone, `POST /api/v2/call/<op>`: the generator writes the name into both of Prism's hosts' routing, a host refuses it from the application as an ordinary `op`, and Emissary refuses it on `/sync` ([emissary.md](emissary.md) §4.4). `canvas.asset` declares it, so asset pieces never stand on lane 0 ahead of a card ([canvas.md](canvas.md) §4.11). An operation without `door` is served by both doors. The field has nothing to do with Sanctum's `door` family (§4.6). `door` is part of the wire: it stays in the catalog digest (§4.2), and widening the `door: http` list or the `kernel_only` list is a stated decision recorded in [SECURITY.md](../SECURITY.md) first ([prism.md](prism.md) §5.5).

**Host-only operations and streams.** A trusted host holds the session. Every operation or stream that settles or reads cards, carries secrets, decides who a credential is shared with, pairs or lets in a chat or a device, or ends or tells whose session it is, is marked `kernel_only: true`, and the application can call none of them. The catalog's field is the list: it is what the generator writes into each host's own (§4.2), and the generator refuses one that leaves it out where people can reach it.

`vault.put` and `share.create` are what a host's own secret and share pages submit from the system surface. The application may ask its host to open a page, but it never fills in or submits one ([prism.md](prism.md) §4.7).

### 3.3 What a turn is asked about

Every operation exposed on the `turn` plane declares `turn_card`:

- `none`: read-only or turn-safe operations that need no per-call user card.
- `scoped`: workspace mutations (`file.write`, `file.move`, `source.write`, `entry.fork`, `entry.activate`, `entry.deactivate`, `entry.pull`, `build.compile`, `schedule.set`, `schedule.pause`, `schedule.resume`, `feed.set`, `feed.pause`, `feed.resume`) guarded by a `Line` that can be allowed for good. `entry.activate` of a scroll is the exception: `contracts/authority.json` restricts that `Line` to once, by the operation and the entry's kind.
- `once_only`: irreversible or outward-publishing mutations (`file.delete`, `entry.remove`, `entry.publish`, `schedule.delete`, `webhook.delete`, `feed.delete`) guarded by a `Line` restricted to once: `allow_once` or `deny` only, never `allow_always`, and allowed on Prism's system surface alone. The restriction is a property of that `Line`, not another card kind ([sanctum.md](sanctum.md) §4.10).

### 3.4 What the generator refuses

`contracts-gen` rejects any contradictory or incomplete declaration before emitting code:

| Refused condition | Reason |
|---|---|
| A required field without a default is missing | Omitted metadata is never interpreted as permission |
| `kernel_only` is omitted on an operation or stream with the `external` plane | The generated host lists must never guess |
| `turn_card` is omitted on an operation with the `turn` plane, or set without `turn` | Every turn-callable operation must declare its guard explicitly |
| `turn_card` is `none` on a `destructive` turn operation, or non-`none` on a `read` | Destructive turn actions must always ask (`once_only`), and reads never ask |
| `caller: channel` or `caller: any` on `scope: home` or outside the Aqua channel ceiling | No standing reaches `scope: home`, and channels stay strictly within Aqua's ceiling |
| `kernel_only: true` without the `external` plane | A host invokes external-plane entries alone |
| `caller: channel` or `caller: any` on an operation that accepts a sealed secret (found by walking all object properties, array items, `oneOf`/`anyOf`/`allOf`, and `$defs` recursively) | Secrets are entered and sealed only inside a trusted host |
| Any operation argument carrying an athanor ID | `scope: athanor` always derives the target athanor from the caller |
| `x-rust` outside the canonical approved path allowlist, any label on a sealed secret, or annotations on `oneOf` wrapper objects | Prevents non-canonical type aliases (such as `prima::id::AthanorId`) or wrapper unwrapping from bypassing semantic checks |
| `recorded: false` on any operation but a `read` and `program.input`; `program.input` with another `replay` than `never`; `reduces_authority` on a `read`; `by_card` anywhere other than `system.settle`; `by_arguments` anywhere other than `channel.update` and `vault.update` | The combination is semantically invalid |
| A recorded operation whose `comes_to` leaves out one of its answers, or names one it does not have; `comes_to` on an unrecorded one; a `done_unless` that is no required boolean of its answer; `asked` of any other answer than `asked` | A person is told of each call what came of it, and only its owner knows which answer means that nothing did |
| `fresh` on a `read`, or on an operation without the `external` plane | Reads need no confirmation, and non-external callers cannot sign one |
| `fresh` on an operation with the `run` plane | A run cannot sign, and nobody is asked in its place |
| `scope: shared` or `scope: thread` without an argument naming the thread | The Gate has no thread to verify a seat against |

`kernel_only: true` and `caller: any` may coexist on `system.settle`, allowing a chat channel to deny (or conditionally `allow_once`) a card while the application still cannot invoke it.

**Shared objects.** The `x-rust` allowlist admits two objects (`RustObject` in `catalog.schema.json`). `prima::canvas::Pointing`: `message.send` carries it, Aqua's core reads it, and `canvas.read` resolves it ([canvas.md](canvas.md) §4.10), so the `message`, `thread`, and `canvas` families generate against one Prima type and no owner-local copy exists. `prima::dest::Destination`: where a credential may travel, as the `vault` family says it and Teller holds to it.

Among the texts it admits `prima::placement::Placement`, where in a request a credential goes: `vault.put` and `vault.authorize` take it, and what is bound, shown, and kept is that one text ([teller.md](teller.md) §3.1).

## 4. Core mechanics and invariants

### 4.1 Catalog rules

Every catalog file enforces eight structural invariants:

1. Every name has the form `family.action`, is lowercase and globally unique, and carries the same meaning for every caller.
2. Each family belongs to exactly one crate. Only that crate's owner modifies its catalog file.
3. Every object schema is closed (`additionalProperties: false`), and every string, list, and number declares explicit bounds.
4. An omitted optional argument leaves the current value unchanged, unless the operation replaces a whole definition. There it means what it means for a new one, and the family has a read, `<family>.inspect`, on the `external` plane alone. It answers the definition in the `$defs` the change takes, with the `revision` that goes back as `seen` and that nothing else of its person's ever had, and names a credential by its entry. `null` is rejected unless the schema explicitly defines what clearing it means.
5. An operation returns one of its declared answer variants. Refusals are never modeled as answer variants.
6. `words` holds every user-facing sentence for the operation, both inside and outside cards. Surfaces add no copy of their own. `labels` names each argument a person is shown, and what one holds by its path (`destination.paths`): a card calls a part without a label of its own by its name on the wire, after the argument that holds it. A document (`x-document`) is its caller's own, and a card says every member of it by its name with what it is, no two documents alike (`prima::words::in_words`). Every text in one stands between quotes, and so does a text that may be empty. An enumeration has what a person is shown for each of its values beside them (`x-words`), and the code of every crate reads it there (`said`): a card never shows a value by its code, and a type without words is refused where a person signs for one. `whether` is for an argument too long to read, where that it is there is what its person agrees to: under a name that is no argument's, it names the argument, which may be left out and has no label, and what the card calls it, and the card says yes or no by whether it came.
7. Any destructive operation names its target: it declares a `resource`, and the argument that holds it is required.
8. A stream carries either discrete ordered facts (`journal`) or bounded, droppable payload chunks (`delta`, `bytes`). Streams never grant rights.

### 4.2 Generated outputs

The generator emits isolated fragments per family, and outputs of every family together: the catalog's digest, the native host's lists, the words for a value, and Prism's test argument schemas.

| Output | Fragment | Assembled by | Contents |
|---|---|---|---|
| Rust types and declarations | `crates/<owner>/src/gen/<family>.rs` | Crate's `build.rs`, sorting `src/gen/*.rs` into `OUT_DIR` (included by a static `src/gen.rs`; no checked-in index) | Argument and answer types (object-only JSON decoding, rejecting positional arrays), `Bounded`, `Operation` and `Stream` impls, and runtime bound checks (including `x-rust` fields) |
| Dispatch roster | `crates/cyfrd/src/gen/roster/<family>.rs` | `build.rs`, including every fragment in sorted order | Operation-name-to-handler dispatch table (one entry per operation, with its `door`; a missing handler fails compilation) |
| Prism client | `web/prism/app/src/gen/<family>.ts` | Application build, via sorted glob | Typed calls, stream subscriptions, `turn_card` metadata, and `words` copy |
| Browser host lists | `web/prism/kernel/src/gen/allow/<family>.ts` | Kernel build, via sorted glob | The names the application may send (every family entry with `kernel_only: false`), and those among them that declare `door: http` |
| Native host lists | `apps/prism/host/src/gen/<family>.rs` | `prism-host`'s build | The `kernel_only` list and the `door: http` list, which `bridge_post` refuses from ([prism.md](prism.md) §5.2) |
| Catalog digest | One constant in `cyfrd`, in `apps/prism/host/src/gen/`, in `web/prism/kernel/src/gen/`, and in `web/prism/app/src/gen/` | Each build | `catalog_digest` (below) |
| Words for a value | `web/prism/shared/src/gen/words.ts`, one file of every family | The kernel's build and the application's | What a person is shown for each value of an enumeration that has words (`x-words`) |
| Conformance examples | `contracts/generated/conformance/<family>.json` | Conformance runner | Generated and hand-written cases (§4.5) |
| Prism test argument schemas | `web/prism/test/generated/call-arguments.json` | Prism test harness | Operation arguments, including identifier kinds and document byte limits |

- `contracts-gen` writes nothing for the command line (`apps/codex`), and no per-family command-line or MCP fragment exists.
- Changes to different families touch separate fragments. If edits conflict in a fragment or in an output of every family, take either side and run `write` on the merged catalog.
- **Build-time index assembly (no checked-in indexes).** No Rust crate commits a generated module index file. Each crate's `build.rs` scans `src/gen/*.rs` in sorted order and writes the module declarations into `OUT_DIR`, included by a single static `src/gen.rs`. Two concurrent changes adding different families to the same crate never touch a shared file.
- **What a turn's brain is told of an operation** (`args_schema`) is one JSON Schema, whole by itself. A choice of variants is written there as one closed object of which exactly one member is given (`minProperties` and `maxProperties` 1), and not as a `oneOf` of objects of one member each. Both take the same, and a program shows its model only so many levels: OpenCode shows eight, and a `oneOf` costs two. A test holds each operation that a turn may call to those eight.
- **Owner-local Rust types.** Operation types live in their owning crate, never in Prima, but for the shared objects of §3.4. Editing `thread.yaml` regenerates `thread` fragments in `crates/aqua`, `crates/cyfrd`, Prism's application, and both of Prism's hosts (and editing `memory.yaml` regenerates `memory` fragments in `crates/aqua-memory` and the same four places); nothing below them—nor the sibling Aqua crate—recompiles.
- **Family-scoped review and CI.** A generated fragment belongs to its family rather than to the folder where it lands, the native host's `apps/prism/host/src/gen/` included. The folder's owner accepts it without separate review because `check` verifies it, and CI routes it to the family's lane ([VERIFICATION.md](../VERIFICATION.md) §6.1).
- **No code generation during normal builds.** Builds assemble committed fragments and never invoke `contracts-gen`.

**The catalog digest.** A client and a home work together only on the same wire catalog, so every `ready` carries the home's digest and a host sends nothing to a home whose digest differs from its own ([prism.md](prism.md) §4.4, [emissary.md](emissary.md) §4.2).

- **The digest.** `catalog_digest` is `sha256:` and 64 lowercase hexadecimal characters: SHA-256 over the canonical JSON (RFC 8785) of `{"v": 1, "families": {…}}`, where each family, by name, is the **projection** of its catalog file. `contracts-gen` computes it once and writes the same constant into `cyfrd`, both hosts, and the application.
- **The projection** is the family's file as JSON, changed in two ways and no other:
  1. **Defaults are written out.** Every member of an operation or a stream that `catalog.schema.json` gives a default—`reduces_authority`, `recorded`, and any other the schema names—is set to that default where the file leaves it out. Saying a default and leaving it out are then one catalog. A member the schema gives no default is never added.
  2. **Documentation is removed at these positions, named by path:** `operations.<name>.summary`, `operations.<name>.words` (the operation's own title, sentence, and labels), `operations.<name>.cases`, `operations.<name>.comes_to` (what a home writes down of an answer, which it sends to nobody), `streams.<name>.summary`, `streams.<name>.cases`, and the `examples` and `x-words` keywords where either stands as a keyword of a schema.
- **Everything else is the wire and stays.** A payload property that happens to be called `words`, `summary`, `examples`, or `cases` is a member of some `properties` and is kept with its schema. So is every type, bound, `required` list, and `$ref`; `contentEncoding`, `x-rust`, `x-document`, and `x-sealed`; `kernel_only`, `fresh`, `replay`, `turn_card`, and every other authority member; `door`; and each stream's lane, kind, and replay window.
- **Pinned in pairs.** `catalog_digest.json` holds a base catalog, its projection, and its digest, with two sets of edits. Edits that keep the digest: an operation's `summary`, its `words`, its `cases`, its `comes_to`, a stream's `summary` and `cases`, a schema's `examples` and `x-words`, a default written out, and reordered members. Edits that change it: the type of a payload property named `words`, an `x-document` limit, `x-sealed`, `x-rust`, `door`, `kernel_only`, a `maxLength`, and a `required` entry.

Developers and CI drive `contracts-gen` with three subcommands:

```
cargo run -p contracts-gen -- write     regenerate everything
cargo run -p contracts-gen -- check     fail if anything differs, naming the file and the operation
cargo run -p contracts-gen -- diff main list operations, streams, and `admission.json` entries/doors added, removed, or changed, authority fields first
```

All three refuse a tree whose `contracts/gen/src` is not what the program was built from, and name the file that is another. A built copy may be run in any worktree, and one of other sources would write its own form, find it right, and judge a change by rules that are no longer these.

### 4.3 Changing a contract

Required follow-through depends on the type of contract change:

| Change | Required follow-through |
|---|---|
| Add an operation | Owning family YAML, handler implementation, and conformance examples |
| Change `words` or a bound | Regenerate outputs |
| Change an authority field | Run the fortress lane, and update [SECURITY.md](../SECURITY.md) if a security rule moved |
| Widen the `kernel_only` or `door: http` list | Record the decision in [SECURITY.md](../SECURITY.md) first ([prism.md](prism.md) §5.5) |
| Change anything the digest covers (§4.2) | Regenerate: the digest changes, and a host sends nothing to a home whose digest differs from its own |
| Rename or remove | Update every caller in the same pull request (`check` catches stragglers because removed generated symbols fail compilation) |
| Change a vector | Update every reader on every language side in the same pull request |

### 4.4 Vectors

All cross-language wire vectors live in `contracts/vectors/`, covering the identity, device, link, MCP, runtime, and core home protocol surfaces. Core home protocol vectors include:

| File | Protocol surface pinned | Implementing sides |
|---|---|---|
| `sync_wire.json` | `/sync` frames, lanes, credit, cursors, gaps, revocation, liveness, and `ready` with `catalog` and `release` | Rust (Emissary, `prism-host`), TypeScript (the browser kernel) |
| `catalog_digest.json` | A base catalog, its projection, and its digest, with the edits that keep the digest and the edits that change it (§4.2) | Rust (the generator, `cyfrd`), TypeScript (the browser kernel) |
| `host_bridge.json` | The `HostBridge` between the application and its host: envelopes, messages, answers, limits, and each refusal with its `prima::Refusal` class ([prism.md](prism.md) §3.1) | Rust (`prism-host`), TypeScript (the browser kernel, the application) |
| `system_port.json` | The system port between the native host and the system document ([prism.md](prism.md) §3.2) | Rust (`prism-host`), TypeScript (the system document, `web/prism/kernel/src/surface.ts`) |
| `app_packages.json` | What a release calls the packages of the native client, what `latest.json` calls each update, and names that are none ([prism.md](prism.md) §4.15) | Python (`scripts/release/app.py`), Rust (`prism-host`) |
| `native_sign_in.json` | `cyfr-native-sign-in/v3` between the native host and the account pages ([prism.md](prism.md) §4.2) | Rust (`prism-host`), TypeScript (`web/account/`) |
| `sign_up.json` | What an account is made with, from fixed keys, numbers, and times: a passkey as a platform hands it over and the ones that are refused, the two entries of its log, its recovery code, and its two signed requests to the registry, byte for byte ([prima.md](prima.md) §3.7) | Rust (`prima`, `prism-net`, `prism-host`), TypeScript (`web/account/`) |
| `oauth_return.json` | The return of a provider grant: the prefixed `state`, the callback page, and the posted `{state, code}` ([prism.md](prism.md) §4.8) | Rust (Emissary, Sanctum, `prism-host`), TypeScript (the browser kernel) |
| `canvas_scene.json` | One page with a node of every kind and its assets; change items, late pages, and what the reader has after each; presence | Rust (`canvas`), TypeScript (the application) |
| `canvas_ops.json` | A document, a batch, a writer, and the result: applied, `changed`, or refused, with undo, keyed lists, `face`, `source`, and `made_from` | Rust (`canvas`), TypeScript (the application) |
| `canvas_pointing.json` | Parts of a glTF file, `surface` from whole and broken tags, and each outcome of resolving a `Pointing` | Rust (`canvas`), TypeScript (the application) |
| `canvas_bounds.json` | How much a canvas and a file on it may hold where the home that takes it and the page that draws it say one number, and how wide a stroke is that says nothing of it | Rust (`canvas`), TypeScript (the application) |
| `canvas_layout.json` | A document and every node's rectangle: the home works them out, and Prism asserts that it draws them | Rust (`canvas`), TypeScript (the application) |
| `teller_wire.json` | Teller jobs, answers, and every refusal | Rust (two processes) |
| `placements.json` | Where in a request a credential goes, as the one text it is sealed as, and what a person may type for it | Rust (`prima`, the generator), TypeScript (the browser kernel) |
| `teller_intake.json` | HPKE sealing of a typed secret, for every kind a person can enter | TypeScript (the kernel's forms, on both hosts), Rust (Teller) |
| `host_control.json` | Home descriptions, status lines, and exit codes | Go, Rust |
| `locus_stream.json` | The one stream between a home and its Locus's runtime: frames, hello, welcome and refusals, fencing, credit, bounds, timers, and what each end asks | Rust (`prima`, `opus`), Go (`apps/locus/keeper`) |
| `locus_homes.json` | The file a Locus knows a home by, its own identity, and the public file a home takes its Locus's key from | Rust (`prima`, Teller), Go (`apps/locus/keeper`, `apps/codex`, `enterprise`) |
| `frame_policy.json` | The two browser content policies Emissary serves verbatim: the kernel document's, and the application frame's sandbox and policy ([emissary.md](emissary.md) §4.5) | Rust, TypeScript |

The `canvas_` vectors are specified in [canvas.md](canvas.md) §7. Browser sign-in stays pinned by `sign_in.json`.

`contracts/authority.json` is an authorization decision table rather than a wire vector. It defines who may call each operation, which owners raise a `line` (`canvas` among them), which surfaces may settle each card kind with which verdicts, and which operations require confirmation. Sanctum compiles it in, and the authority-plane suite verifies runtime behavior against it.

**Vector file rules:**

- State clearly which protocol surface the file pins and which implementations read it.
- Include both accepted and refused test cases.
- Require every reader to consume every section assigned to it and fail on any unknown section.
- Use fixed literal values; never generate vector values dynamically at test time.
- Keep single-implementation rules in unit tests rather than wire vectors.

### 4.5 Conformance

The generator derives one canonical example suite from the catalog: for each operation, it emits a baseline valid case, each argument omitted, `null`, empty, and at its bound, one unknown field, and each answer variant at its minimal and maximal shapes. Hand-written cases sit beside them in the family file for constraints JSON Schema cannot express. A shape that several arguments or variants reach through one `$ref`, as each canvas kind is reached from both `add` and `set`, has its cases emitted once for the shared type rather than once for each place that names it.

Every example runs at the Gate, in the tests of the crate that owns its family, and those of what a surface's tests answer themselves run over HTTP and as a `/sync` `call` too, by a session and by a chat's token. Each compares:

1. **Handler input**: decoded arguments reaching the handler, byte for byte.
2. **Refusal origin and class**: which layer rejected a refused call and with which `Refusal` class.
3. **Caller response**: what the caller received back, validated against the declared answer schema.

An operation that declares `door: http` runs through HTTP, and its `/sync` `call` is checked to be refused.

**Authority plane.** A second conformance pass calls every operation as every caller kind (the owning person, another person, a seated member, an unseated user, an administrator, each standing class, a run, and a turn) and checks admission against `authority.json`. It then settles every card kind with every verdict from every surface and verifies that only the exact triples listed in `authority.json` succeed. Any unlisted case fails because the matrices are complete by construction.

**Stub home (`contracts::stub-home`).** A small server generated from the same example suite answers every operation with its declared answers, the `canvas` family's included, letting Prism and the chat bridges build and test before any Rust domain crate exists.

### 4.6 Catalog ownership and clarity

CYFR keeps a compact, clear operation catalog designed around what users and programs actually do. `contracts-gen` enforces which crate owns each family by its one list (`OWNERS` in `contracts/gen/src/refuse.rs`), with no artificial numeric ceiling on operation count. Each family is one file of `contracts/catalog/`, which names its owner.

Opus owns the entire `file` family: a person's file tree (`list`, `read`, `write`, `move`, `delete`), `file.look`, by which a turn looks at one bounded picture, and cross-person file offers (`offer`, `offers`, `accept`, `decline`, `withdraw`), as specified in [opus.md](opus.md) §4.13. `file.look` is on the `turn` plane alone, so no person, channel, or command calls it ([canvas.md](canvas.md) §4.12).

Canvas owns the one family `canvas`: five operations (`canvas.read`, `canvas.apply`, `canvas.asset`, `canvas.act`, `canvas.tell`) and two streams (`canvas.changes`, `canvas.presence`), as specified in [canvas.md](canvas.md) §3.2–§3.3. No family serves a page that an entry ships.

Four design habits keep the catalog clear and compact:

- Give each resource family its own unambiguous operations rather than overloading unrelated families.
- Prefer one filtered `list` operation and one `update` operation over redundant query-shape or per-field setters.
- Share one operation across personal and shared threads using `scope: thread`.
- Never define a catalog operation for state that exists only on screen.

### 4.7 The WIT world

What `wit/host.wit` (`cyfr:host@1.0.0`) declares is immutable so existing reagents run unchanged: no function or type of it changes or goes away. Until the first release it may gain a function, which changes no reagent, since a component imports only the functions it calls. Every other change ships as a new WIT package version alongside it.

## 5. Security rules

Contracts enforces seven build-time and CI security invariants:

1. No authority field has a permissive default. `contracts-gen` rejects any catalog file missing a required field or containing a contradiction (§3.4).
2. The generator reads only files under `contracts/`—no network, environment variables, or clock—so identical inputs always produce identical output bytes.
3. The catalog contains no real secrets, addresses, or credential-like examples. Examples use one marked canary token format that log-scanning and secret-masking tests check for.
4. `contracts-gen check` runs in both CI lanes. Hand-edited generated files cannot merge.
5. Operation descriptions and `words` entries are plain text. No surface renders them as markup.
6. Removed operations are deleted everywhere immediately. There is no deprecated state in which a removed operation remains admitted.
7. The `kernel_only` list, the `door: http` list, and the catalog digest in each host are generated from the catalog. No host writes one by hand, and `check` fails on any that differs.

## 6. Testing and speed budget

Every contract validation check runs within a strict latency budget and assigned CI lane:

| Check | Budget | Lane |
|---|---|---|
| Catalog validation: every file parses and all names, families, and references resolve | < 1 s | Both |
| `contracts-gen check` | < 5 s | Both |
| Generator unit tests: golden output per target language | < 10 s | Fortress |
| In-process conformance, single family | < 10 s | Family owner's lane |
| Full conformance across every caller surface, all families | < 60 s | Fortress and post-merge |
| Vector readers on every implementing side | Each side's own budget | Fortress (on changes to `vectors/`) |

Edits touching only `aqua`'s, `aqua-memory`'s, or `canvas`'s family files with no authority-field changes run in the fast lane. All other changes under `contracts/` or `wit/` run in the fortress lane.

## 7. Test doubles and integration contracts

Contracts decouples surface and domain development across the workspace:

- **Stable contract spine.** `catalog.schema.json`, the generated client shapes, and `contracts::stub-home` allow surfaces and domain crates to build and test independently while individual family files evolve with their owners.
- **One file per family.** Keeping YAML inputs and generated fragments scoped per family prevents cross-family merge conflicts.
- **YAML before handlers.** Each family owner updates the catalog YAML first so Prism and the chat bridges regenerate immediately and run against the stub home.
- **Vectors before codecs.** Wire vector files land before codec implementations for the same reason.
- **Change visibility.** `contracts-gen diff` summarizes added, removed, and changed operations in every pull request—listing authority-field edits first—so downstream consumers see contract changes in one place.
