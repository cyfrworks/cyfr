# Canvas: what a thread draws on

> **Path:** `crates/canvas` · **Layer:** L2 domain · **Language:** Rust · **CI lane:** `fast-product.yml`
>
> **Related:** [README](../README.md) · [Architecture](../ARCHITECTURE.md) · [Security](../SECURITY.md) · [Verification](../VERIFICATION.md) · [Contracts](contracts.md) · [Prism](prism.md) · [Aqua](aqua.md) · [Opus](opus.md) · [Sanctum](sanctum.md) · [Arca](arca.md)

## 1. Purpose and non-goals

Every thread has one canvas: a persistent document of addressable things that people and their Aquas read, point at, and change together. A person drags a note and an Aqua redraws a diagram through the same operation, and both name the same node by the same ID. The document is data. It holds structured controls, a 2D board, and 3D scenes, and nothing in it runs, loads an address, or carries authority. This document, the contract, and the code call such a thing a **node**; on screen, and in what an Aqua is told and says, it is an **item**. What a person's Aqua puts into the thread itself is a **tile**, and a **card** is the home's own question: neither is a thing of the canvas.

**Owns**

- The scene document of every own and shared thread: its nodes, their order, and their properties.
- The closed catalog of node kinds, every bound on them, and the layout rules.
- Revisions, conflicts, undo, the change stream, and where every value came from.
- Canvas assets: which `.glb`, `.vrm`, and picture bytes a canvas holds, and the inspection each passes first.
- What people did with a canvas's controls, and who is on it now.
- What a person pointed at, and how much of it still holds.

**Never owns**

- **Rendering, gestures, and picking math.** [Prism](prism.md) draws the document and casts the ray.
- **Execution.** Canvas starts no run. A generator is a reagent that a person or their Aqua runs through [Opus](opus.md), and Canvas receives its files.
- **Messages, turns, and tiles.** They belong to [Aqua](aqua.md).
- **Cards.** Canvas asks `sanctum::cards` for the one `aloud` line a turn's write may need, and holds no card, wording, or verdict.
- **Seats, flow decisions, and thread metadata.** They belong to [Sanctum](sanctum.md).

**CYFR runs no page that an entry ships.** There is no tincture frame, in a thread or on its own, and no `FrameRequest` card. What a thread shows is this document, and what a person does with it is `canvas.act`. Reagents on Locus are unaffected. Publishing a canvas as a static file is out of scope; such a file would hold no CYFR session, credential, or authority.

## 2. Layer, language, binary, and dependency rules

Canvas is its own crate at the top of L2, beside Aqua's shell:

| Property | Value |
|---|---|
| Path | `crates/canvas` |
| Binary | Linked into `cyfrd` |
| May depend on | `sanctum`, `arca`, `prima` |
| Must not depend on | `opus`, `aqua-core`, `aqua`, `aqua-memory`, `compendium`, `emissary`, `cyfrd`, `teller`, any HTTP server, any SQLite crate, any image, mesh, or script engine |
| May be depended on by | `aqua`, `cyfrd`, and `cyfr-fixture` alone |
| CI lane | `fast-product.yml`; a changed authority field, or a new use of `SeatCheck`, escalates to the fortress ([VERIFICATION.md](../VERIFICATION.md) §6.3) |
| Posture | `#![forbid(unsafe_code)]`; no socket and no SQLite handle of its own; decodes no picture and no geometry |

```text
cyfrd ─► emissary ─────────────► opus ─► compendium ─► sanctum ─► arca ─► prima
  ├────► aqua ─► canvas ─────────────────────────────► sanctum
  ├────► aqua-memory ──────────► opus
  └────► canvas
```

**Why a crate of its own.** Kinds, bounds, and layout change as often as the product does, and each alternative makes that slow or mixes concerns:

| Alternative | What it costs |
|---|---|
| A module of `compendium` | Each new kind runs the fortress lane and rebuilds Opus, Aqua, and Emissary. Documents that models draw share a crate with package signatures and WebAssembly parsing. |
| A module of `aqua` | A canvas works with no assistant involved, yet every change to its rules rebuilds the engine, and every engine change rebuilds the asset inspector. |
| A crate below `opus` | Canvas reads a person's files to bring an asset in, so the edge to Opus would become a port and an adapter. |

The `aqua` → `canvas` edge exists for two things: Aqua implements the `OwnThreads` port (§3.4), and `aqua.wake` takes what a person pressed (§4.8). Editing Aqua never rebuilds Canvas. Editing Canvas rebuilds only Aqua's shell and `cyfrd`. A turn reads and draws through the Gate like any other tool, never through that edge.

**The rosters that name this crate**, each checked by a tool and each changed by decision:

| Roster | Entry |
|---|---|
| [ARCHITECTURE.md](../ARCHITECTURE.md) §2.2 and `crates/workspace-check/src/graph.rs` | `canvas` → `sanctum`, `arca`, `prima`; `aqua` and `cyfrd` may name it; `opus`, `emissary`, and `aqua-memory` may not |
| `contracts/schema/catalog.schema.json` and `contracts/gen` | Catalog owner `canvas`, with the one family `canvas` |
| `crates/workspace-check/src/lane.rs` and [VERIFICATION.md](../VERIFICATION.md) §6.1 | `crates/canvas/` and the `canvas` family in the fast lane, under the same escalations as Aqua |
| `contracts/authority.json` | `canvas` among those that raise a `line` |
| [arca.md](arca.md) §4.4 | `canvas.acted`, `canvas.purge`, and the `canvas.changed` signal |

**How Canvas meets its neighbours:**

| Neighbour | What passes between them |
|---|---|
| [Aqua](aqua.md) | A turn calls `canvas.read` and `canvas.apply` on the `turn` plane. A press in an own thread reaches Aqua by the outbox. A message carries what its author pointed at. |
| [Opus](opus.md) | Generators run as ordinary runs and leave their files in the person's tree. Canvas copies one file at one revision. |
| [Sanctum](sanctum.md) | `Admitted<Op>`, where a turn may act, `AthanorGrant`, `SeatCheck`, and `Flow::clear`. |
| [Arca](arca.md) | `AthanorTx`, `SharedTx`, blobs and their verified pieces, the outbox, and one signal. |
| [Emissary](emissary.md) | Serves the operations and streams by name. It has no canvas route and no canvas code. |
| [Prism](prism.md) | The generated client, the vectors of §7, and nothing else. |

## 3. Public contracts and owned state

### 3.1 Facade

```rust
pub struct Canvas { /* Sanctum, Store, Blobs, Arc<dyn Files>, Arc<dyn OwnThreads>, Presence */ }

impl Canvas {
    pub fn new(sanctum: Arc<Sanctum>, files: Arc<dyn Files>, threads: Arc<dyn OwnThreads>) -> Self;

    pub async fn read(&self, op: Admitted<ops::CanvasRead>) -> Result<ops::CanvasReadAnswer, Refusal>;
    pub async fn apply(&self, op: Admitted<ops::CanvasApply>) -> Result<ops::CanvasApplyAnswer, Refusal>;
    pub async fn asset(&self, op: Admitted<ops::CanvasAsset>) -> Result<ops::CanvasAssetAnswer, Refusal>;
    pub async fn act(&self, op: Admitted<ops::CanvasAct>) -> Result<ops::CanvasActAnswer, Refusal>;
    pub async fn tell(&self, op: Admitted<ops::CanvasTell>) -> Result<ops::CanvasTellAnswer, Refusal>;

    /// A call made again under its key (§4.5). It opens no transaction that writes.
    pub async fn apply_repeat(&self, op: Repeat<ops::CanvasApply>) -> Result<ops::CanvasApplyAnswer, Refusal>;
    pub async fn act_repeat(&self, op: Repeat<ops::CanvasAct>) -> Result<ops::CanvasActAnswer, Refusal>;

    /// For `aqua.wake`, in the transaction that passes its record: what was done, once. Its row goes with it.
    pub fn take_told(&self, rows: &AthanorTx, thread: ThreadId, revision: Revision) -> Result<Option<Told>, Refusal>;
}

/// A batch that passed every rule needing no row. Nothing else reaches a transaction.
pub struct Checked { /* private */ }

pub enum Writer<'a> {
    Person(&'a Admitted<ops::CanvasApply>),  // refuses a call that a run or turn made
    Flow(&'a sanctum::Said),                 // its read_scopes, its caller, and the batch's digest
}
```

Inside the crate, `scene` is pure: it checks a batch, applies it, inverts it, lays it out, says what it discloses, and resolves a pointing. It has no clock, no I/O, and no SQLite. The committing functions take what `scene` produced and a witness:

```rust
/// The one door to a canvas's rows (§4.5). Every handler enters by it, or by its twin over a `ReadTx`.
fn open<'t, 'x, O: Operation>(call: &Admitted<O>, tx: &'t WriteTx<'x>, thread: ThreadRef) -> Result<Opened<'t, 'x>, Refusal>;
enum Opened<'t, 'x> { Own(AthanorTx<'t, 'x>, ThreadId), Shared(SharedTx<'t, 'x>) }

/// The same door for a repeat. What it gives is where the kept answer is: the caller's own athanor.
fn reopen<'t, 'x, O: Operation>(call: &Repeat<O>, tx: &'t ReadTx<'x>, thread: ThreadRef) -> Result<AthanorRead<'t, 'x>, Refusal>;

fn commit_own(tx: &AthanorTx, thread: ThreadId, by: Writer<'_>, batch: &Checked) -> Result<Wrote, Refusal>;
fn commit_shared<'x>(tx: &SharedTx<'_, 'x>, pass: Passage<'x>, batch: &Checked) -> Result<Wrote, Refusal>;
enum Passage<'x> { Hand(ByHand), Cleared(sanctum::Cleared<'x>) }   // no third way into a shared canvas
```

### 3.2 Operations

One family, `contracts/catalog/canvas.yaml`, owned by `canvas`. Every entry has `caller: person`, `scope: thread`, `kernel_only: false`, and `reduces_authority: false`:

| Operation | Effect | Planes | `turn_card` | Replay | Recorded |
|---|---|---|---|---|---|
| `canvas.read` | `read` | `external`, `turn` | `none` | `safe` | no |
| `canvas.apply` | `write` | `external`, `turn` | `scoped` | `keyed` | yes |
| `canvas.asset` | `read` | `external` | — | `safe` | no |
| `canvas.act` | `write` | `external` | — | `keyed` | yes |
| `canvas.tell` | `read` | `external` | — | `safe` | no |

- **`scoped` on `canvas.apply` asks about flow alone.** Drawing in a person's own thread asks nothing. Drawing in a shared thread raises an `aloud` line only when `sanctum::Flow` finds a wider audience (§4.6), exactly as `file.offer` does.
- **No operation is on the `run` plane.** A reagent returns a result or a file; the turn that started it decides what to draw. The canvas has one path for a model's writes.
- **`canvas.tell` is a `read`** because it stores nothing and changes nothing. A read may go unrecorded ([contracts.md](contracts.md) §3.2). This one still shows others something, which §5.1 states as an exception of its own.
- **`canvas.asset` declares `door: http`.** The generator writes that into both hosts' routing, and Emissary refuses the name on `/sync` (§4.11).
- **Channels have no canvas.** A chat reaches Aqua, and Aqua draws.

| Operation | Arguments | Answers |
|---|---|---|
| `canvas.read` | `thread`, `of?` (`Look`), `after?` | `canvas` `{revision, nodes, assets, next?}` · `outline` `{revision, nodes, next?}` · `pointed` `{revision, first, still, node?, asset?}` · `acts` `{revision, acts, next?}` · `parts` `{blob, parts, plays, next?}` |
| `canvas.apply` | `thread`, `base`, `ops` (1–256 `Op`) | `applied` `{revision, replaced, more}` · `changed` `{revision, newer, more}` · `asked` `{card}` |
| `canvas.asset` | `thread`, `blob`, `from?` | `piece` `{media, size, base64, next?}` |
| `canvas.act` | `thread`, `node`, `seen`, `did` | `acted` `{revision, told}` · `changed` `{revision}` |
| `canvas.tell` | `thread`, `screen`, `now` | `told` `{}` |

`thread` is required of every caller. §4.5 says which one a turn may name and what its brain writes instead.

**The six things a batch does.** `Op` is one object with one member, and a batch is atomic. Condensed from the catalog file:

```yaml
Op:                                     # oneOf, one member each
  add:    { node, at?: Spot, name?, rect?: Rect, align_to?: Align, is: Kind }
  set:    { node, name?, rect?, align_to?, locked?, hidden?, to?: Kind, without?: [property] }
  place:  { node, at: Spot }            # another container, or another order
  remove: NodeId                        # with all inside it, and all that holds on to any of it
  bring:  { asset: AssetId, file: Path, seen: Revision }   # a file of the caller's own, as it was at `seen`
  undo:   Revision                      # alone in its batch
Kind:                                   # oneOf, one member each: the closed catalog of §4.2
  box | table | form | chart | inspector | slider | toggle | button | markdown
  | group | shape | note | connector | stroke | image | annotation
  | scene | solid | voxels | model | light | camera | measure
```

An example of a batch that needs no generator at all:

```json
// canvas.apply
{
  "thread": "thr_01a09fee-045b-770b-b745-a62792bb8798",
  "base": 0,
  "ops": [
    { "add": { "node": "yard", "rect": { "x": 0, "y": 0, "w": 960, "h": 540 },
               "is": { "scene": { "ground": "grid", "sky": "#8ecbff", "unit": "m" } } } },
    { "add": { "node": "sun", "at": { "inside": "yard" },
               "is": { "light": { "form": "sun", "strength": 3000, "pose": { "turn": { "x": -50000, "y": 30000, "z": 0 } } } } } },
    { "add": { "node": "hut", "at": { "inside": "yard" }, "name": "Hut",
               "is": { "voxels": { "edge": 500000,
                 "blocks": [ { "key": "plank", "material": { "color": "#a9784a", "rough": 900 } },
                             { "key": "glass", "material": { "color": "#cfefff", "opacity": 350 } } ],
                 "fills": [ { "from": { "x": 0, "y": 0, "z": 0 }, "to": { "x": 7, "y": 5, "z": 7 }, "block": "plank" },
                            { "from": { "x": 1, "y": 1, "z": 1 }, "to": { "x": 6, "y": 5, "z": 6 } },
                            { "from": { "x": 3, "y": 2, "z": 0 }, "to": { "x": 4, "y": 3, "z": 0 }, "block": "glass" } ] } } } },
    { "bring": { "asset": "mika_1", "file": "data/avatars/mika.vrm", "seen": 1 } },
    { "add": { "node": "mika", "at": { "inside": "yard" }, "name": "Mika",
               "is": { "model": { "asset": "mika_1", "face": "happy", "watches_you": true,
                                  "pose": { "at": { "x": 5000000, "y": 0, "z": 2000000 } } } } } }
  ]
}
```

### 3.3 Streams

| Stream | Kind | Lane | Replay | Item |
|---|---|---|---|---|
| `canvas.changes` | `journal` | `interactive` | 500 | `Change`: `{batch: Batch}` or `{reread: true}` |
| `canvas.presence` | `delta` | `bulk` | 0 | `Present` |

Both take `{thread}`, on the `external` plane, with `caller: person` and `scope: thread`. A lost seat ends both.

- **`canvas.changes` has one item for each revision, and `seq` is the revision.** `nodes` holds each node the batch made, changed, or moved, whole as it stands when the item is read. `gone` holds those that are not there, each with the revision that removed it last.
- **`{reread: true}` stands alone.** The batch touched more than one item holds (500 nodes, or 240 KiB as JSON). It carries no other member, and the reader begins again (§4.9).
- **Opening `canvas.presence` makes a screen, and the stream's end takes it away** (§4.9).

### 3.4 Ports

| Port | Direction | Purpose |
|---|---|---|
| `canvas::OwnThreads` | Canvas declares, `aqua::ports::Threads` implements | What kind of own thread this is, and whether it is archived |
| `arca::Consumer` with its `ConsumerSpec` | Canvas implements | `canvas.purge` and its cursor |

```rust
/// The threads people have of their own, which are kept above this crate. Whoever answers holds nothing.
pub trait OwnThreads: Send + Sync {
    fn thread(&self, rows: &AthanorRead<'_, '_>, thread: ThreadId) -> Result<Option<OwnThread>, Refusal>;
}
pub struct OwnThread { pub kind: OwnThreadKind, pub archived: bool }
```

**Canvas declares two stateless ports: `canvas::OwnThreads` and `canvas::Files`.** Compendium declares none: it draws no thread. `cyfrd` passes `aqua::ports::Threads` and an adapter over `opus::Files::at` to `Canvas::new`, where a missing port fails compilation. Both ports read through the `AthanorRead` of the caller's own transaction, which Arca opens for a read and a write alike (`Tx::read_athanor`), so a thread archived a moment ago refuses the write that is committing, and Canvas never takes a Cargo dependency on `opus`. An archived own thread's canvas can be read and takes no write. A shared thread needs no `OwnThreads` check: its `SeatCheck` already proves it is open.

**What `canvas::Files` calls in Opus** is one synchronous function, inside the caller's transaction and under its grant:

```rust
// opus::Files. No `Admitted<FileRead>`: the grant is the authority, and the bytes are read outside the transaction.
pub fn at(&self, rows: &AthanorRead<'_, '_>, path: &str) -> Result<FileAt, Refusal>;
pub struct FileAt { pub blob: BlobRef, pub revision: Revision, pub size: u64, pub drew_on: ScopeSet }
```

A file that is not there is refused as `not_found`. Canvas names the file's sources (`drew_on`) before it looks at anything of it, and then refuses one that is at another revision than the batch saw as `stale`.

### 3.5 Tables

Canvas registers its tables with `arca::domain!` under the `canvas_` prefix, `after = ["sanctum_"]`. In an `Either` table, `scope_id` is an athanor or a shared thread, so one query shape serves both:

| Table | Scope | Holds |
|---|---|---|
| `canvas_scenes` | `Either` | `thread_id` → revision, and running totals of every bound in §4.4 |
| `canvas_nodes` | `Either` | `(thread_id, node)`: kind, container, order, properties as canonical JSON, the revision and writer of each property, the `made` of each keyed entry, the revision up to which what was taken out is remembered no more (§4.4), `geometry`, laid-out rectangle, `made`, `changed` and its writer, `source_scopes` |
| `canvas_gone` | `Either` | `(thread_id, node, made)`: the revision that removed it last and, where that was an undo, the one it went by (§4.7). `made` is 0 where it is not known which of its ID it was: it is the one that this revision removed. Kept while that revision is among the newest 1,000, as what undoes one is, and at most the newest 20,000. Read only of the nodes a batch names, an undo is about, or a follower missed |
| `canvas_log` | `Either` | `(thread_id, revision)`: writer, time, and the IDs touched. The newest 500, always |
| `canvas_history` | `Either` | `(thread_id, revision)`: what undoes it, with the `source_scopes` each value had. The newest 1,000 or 16 MiB, whichever is less |
| `canvas_assets` | `Either` | `(thread_id, asset)`: blob, media, size, facts (§4.11), separate part-names column (fetched only by `Look.parts`), who brought it, `source_scopes`. Immutable after insert |
| `canvas_acts` | `Either` | `(thread_id, node, made, person)`: what that person last did with that control, and `source_scopes` |
| `canvas_answers` | `Athanor` | `(key)`, in the caller's own athanor: the thread and the answer of a keyed call. Kept 30 days, as long as the Gate keeps the key (§4.5) |
| `canvas_told` | `Athanor` | `(thread_id, revision)`: one `Told`, from the act that made it until `aqua.wake` takes it |
| `canvas_outbox_cursors`, `canvas_parked` | `Home` | Cursor and parked records of `canvas.purge` |

Each is trimmed by its own rule alone. Shortening `canvas_history` shortens undo, and touches no stream, no kept answer, and no act that is still to be told.

There is no row for a canvas nobody has drawn on: it reads as revision 0 with no nodes. No operation creates or deletes a canvas.

### 3.6 Events

| Canvas emits | Channel | Consumed by |
|---|---|---|
| `canvas.acted` | outbox, for own threads only | `aqua.wake`, which subscribes to it beside `opus.schedule.fired` and `opus.webhook.received` (§4.8) |
| `canvas.changed` | `Signal` | None: open `canvas.changes` streams read the rows again |

| Canvas's consumer | Of | Reaction, committed with its cursor |
|---|---|---|
| `canvas.purge` | `sanctum.athanor.purging`, `sanctum.shared_thread.purging` | Deletes the scope's `canvas_` rows and blob references through `PurgeTx::rows`, a bounded number at a time |

`canvas.purge` is an `arca::Consumer` whose domain is Canvas's own, with `REDUCES_AUTHORITY = true`. It answers `Reaction::More` until its last batch and passes the record then. `sanctum.purge` waits for it as for every other registered consumer, so Sanctum's rows go last, and a parked `canvas.purge` holds that barrier.

**Erasing a person leaves what they shared.** Their athanor's canvases, answers, and untaken acts go. Nodes, acts, and assets they put on a shared canvas are rows and blobs of the shared thread's scope, and stay under their person ID.

Presence raises neither. It lives in memory and is lost when `cyfrd` stops.

### 3.7 Shapes

These are the catalog's own members; `?` marks one that may be left out. Every object is closed.

| Shape | Members | Notes |
|---|---|---|
| `NodeView` | `node`, `inside?`, `order`, `name?`, `rect?`, `align_to?`, `locked?`, `hidden?`, `is`, `made`, `changed`, `by`, `face?`, `source?`, `stale?`, `geometry?`, `length?`, `acted?` | `made`, `changed`, and `by` are this node's. `rect` is absent in a scene. `face` is a control's (§4.8); `source` and `stale` are a recipe model's (§4.12); `geometry` is a `solid`'s or `voxels`' (§4.10); `length` is a measure's |
| `Outlined` | `node`, `kind`, `inside?`, `name?`, `rect?`, `changed` | A node without what it holds |
| `Asset` | `asset`, `blob`, `media`, `size`, `texture_bytes`, `width?`, `height?`, `model?` | Of fixed size: names are read with `Look.parts` |
| `ModelFacts` | `drawn`, `vertices`, `geometry_bytes`, `max_texture_edge`, `nodes`, `parts`, `plays`, `joints`, `morphs`, `surfaces`, `low`, `high` | Counts, and the corners in micrometres. `drawn` gives the rendering cost (§4.4). `max_texture_edge` is the longest edge of any picture inside, in pixels, or 0. `surfaces` says whether its face tags are whole (§4.13) |
| `Batch` | `revision`, `by`, `at`, `nodes`, `gone`, `assets` | `by` made the revision. Who wrote a node last is that node's `by` |
| `Newer` | `node`, `what`, `revision`, `by` | `what` is a property, or `gone`, `there`, `kind`, `place`, `locked`. At most 64 are told, and `more` counts the rest |
| `By` | `person`, `through` | `through` is `hand` or `aqua` |
| `Spot` | `inside?`, `after?` | The board without `inside`; first there without `after` |
| `Hold` | `node`, `side?`, `node_index?`, `part_name?`, `point?` | A place on a node |
| `Part` | `node_index`, `part_name?` | One entry of a list of parts (§4.10) |
| `Pointing` | `revision`, `nodes`, `spot?`, `row?`, `pick?` | §4.10 |
| `Pick` | `asset?`, `geometry?`, `node_index?`, `part_name?`, `surface?`, `world?`, `point?`, `normal?` | `asset` is a blob's hash, of a model; `geometry` is a `solid`'s or `voxels`' |
| `Surface` | `index`, `form` | |
| `Still` | `nodes`, `spot?`, `row?`, `pick?` | What of a `Pointing` holds now |
| `Acted` | `person`, `revision`, `at`, `did` | |
| `Filled` | `key`, `value` | `value` is `{words}`, `{picked}`, or `{yes}` |
| `Where` | `cursor?`, `picked?`, `view?`, `drags?`, `moves?` | §4.9 |
| `Present` | `you?`, `done?`, `here`, `left` | §4.9 |

| One of | Cases |
|---|---|
| `Look` | `{outline: {}}` · `{nodes: [NodeId]}` (these and all inside them) · `{pointed: Pointing}` · `{acts: NodeId}` · `{parts: blob}`. Without one, every node |
| `did` | `{pressed: {}}` · `{moved: integer}` · `{switched: boolean}` · `{sent: [Filled]}` |

`Told` never crosses the wire. It is what `aqua.wake` is given:

```rust
pub struct Told { pub thread: ThreadId, pub revision: Revision, pub at: WallTime, pub person: PersonId,
                  pub node: NodeId, pub kind: ControlKind, pub label: String,        // as the person read it
                  pub drawn_by: By, pub did: Did, pub fields: Vec<(String, Value)>,  // a form's labels and values
                  pub source_scopes: ScopeSet }
```

**Everything answered fits what carries it.** An answer to a person is at most 240 KiB as JSON, inside one 256 KiB `/sync` frame. An answer to a turn is at most 31 KiB, inside the 32 KiB Aqua keeps of a result. A list ends early, with `next`, before it passes that. **One node always fits**: its `NodeView` and the `Asset` of every asset it names, a material's textures included, are together at most 24 KiB. The commit holds every node it writes to that, counting the members the home works out at their longest, so no later change of theirs can break it. `applied` and `changed` are at most 20 KiB, and a `pointed` answer at most 28 KiB.

## 4. Core mechanics and invariants

### 4.1 The document

A canvas is a flat set of nodes. Each has:

- **An ID its writer chose** (`a-z0-9_-`, up to 64), so a model can say `bracket` and mean it. An ID that is on the canvas cannot be added again, and one batch adds an ID at most once.
- **An incarnation.** `made` is the revision that added the node. A removed ID may be used again, and `made` tells the two nodes apart. Undoing a removal brings back the same node, with the `made` it had.
- **One kind**, which never changes.
- **A container and an order**: the board itself, or a `box`, `group`, or `scene`. A container is a relation between two flat nodes, never a nested value.
- **A typed bag of properties**, each carrying the revision and writer of its last write.

**Every number is an integer.** The catalog has no floating-point type, so one batch has one canonical form and one digest in every language:

| Measure | Unit | Range |
|---|---|---|
| Board position and size | Board unit: one pixel at zoom 1 | ±1,000,000; size 1–20,000 |
| Length in a scene | Micrometre | ±10 km |
| Angle | Thousandth of a degree | ±360° |
| Share (opacity, metalness, roughness) | Thousandth | 0–1,000 |
| Direction | Millionth, unit length | ±1,000,000 |
| Figure (parameter, slider, chart) | `value` with `decimals` (0–6) of its digits behind the point | Whole numbers |

**A scene is right-handed and Y-up, in metres at the asset boundary**, as glTF defines it: one metre in an asset is 1,000,000 here. `pose.turn` applies about X, then Y, then Z, each about the node's own turned axes. `scene.unit` chooses only the unit a length is shown in.

**A `set` that says nothing of its node is refused** (`set_changes_nothing`), and never answered as done: one with no member, an empty kind or rectangle, a list of nothing, or an entry that gives no more than the key of one that is there, or of a model's part no `material` and no `hidden`. What says that something is as it is already is done.

**Lists whose entries have a key merge by it.** `rows`, `columns`, `fields`, `series`, `params`, and `blocks` go by `key`, and `parts` by `node_index`. A `set` changes the entries it names and the members it gives, each entry has its own revision (`params.hole_spacing`), and `without: ["rows.r7"]` takes one out. A part's key is its place in the file, written one way (`parts.3`, never `parts.03`), and any other is refused. Two people editing two parameters both keep their edit. Every other value is replaced whole.

**What holds on to a node goes when it goes.** A `connector`, `annotation`, `measure`, or `inspector` that names a removed node, and a `slider` or `toggle` that moves a removed node's parameter or a parameter that is taken out, is removed in the same batch. A table row's `about`, an `align_to`, and a scene's `opens_at` are cleared instead. No accepted batch leaves a name that names nothing.

**A movement is one of the file that is shown.** Whenever a batch or an undo leaves a model with another `asset` or another `plays`, the two are held together as they stand then. A batch that would leave a movement the file has none of is answered `changed`, naming `plays`: its writer says another, or `without: ["plays"]`, with the file.

### 4.2 The kinds

The catalog is closed: an unknown kind or property is refused at decoding. A kind's properties are all optional in the wire type, because a `set` leaves out what it does not change; `scene` holds a new node to the **Needs** column. *Content* is worked out in §4.3.

**Structured controls:**

| Kind | Properties | Needs | Made w × h |
|---|---|---|---|
| `box` | `title`, `text`, `tone`, `shows` (a tile), `layout` | `title` or `shows` | 320 × content |
| `table` | `columns` (`words`, `figure`, `date`), `rows` (`cells`, `about`: the thing a row describes), `sort_by`, `falling` | `columns`, and `cells` in each new row | 480 × 320 |
| `form` | `title`, `fields` (`words`, `figure`, `date`, `one`, `many`, `yes_or_no`), `send` | `fields`, `send` | 360 × content |
| `chart` | `title`, `drawn_as` (`line`, `bar`, `area`, `scatter`, `pie`), `along`, `series`, `decimals`, `unit` | `drawn_as`, `series` | 480 × 320 |
| `inspector` | `of` (a node), `shows` (its properties) | `of` | 320 × content |
| `slider` | `label`, `moves` (a model's parameter) or `value`, `least`, `most`, `step`, `decimals`, `unit`; `tells` | `label`, and `moves` or the range | 320 × 64 |
| `toggle` | `label`, `moves` or `is_on`; `tells` | `label` | 240 × 40 |
| `button` | `label`, `tone` | `label` | 160 × 40 |
| `markdown` | `text` | `text` | 480 × content |

The shape follows A2UI: a flat list of components from a closed host catalog, bound to data, with no code. Two of its features have no counterpart here. Nothing like `sendDataModel` exists: only what a person sends leaves their screen. No renderer `functions` exist: a control names no function, operation, or address. **No kind takes a secret**, and `form` has no masked field.

**`box.shows` is an ID and nothing more.** The tile stays Aqua's. Whoever draws the node reads it with `tile.list {thread, tile}` for the same thread and under their own right, and answers it with `tile.act`. Prism reads it again whenever `tiles.changes` says that the thread's tiles changed, and says whose Aqua put it there. Where the home stops that stream, the thread says why, with the way to read it again: over the messages, or over the canvas while those are out of sight, and it moves as the window is made narrower or wider. In a node it is read and no more: its person opens it whole, over the board, to answer or dismiss it, since a node may leave less room than the tile says. Before a dismissal is pressed a second time it names every tile inside that one that goes with it, read with `tile.list {thread, inside}`. One that is not in this thread, or is gone, is drawn as a placeholder, and one that could not be read as a failure with the way to read it again. Canvas neither reads nor checks it.

**2D board:**

| Kind | Properties | Needs | Made w × h |
|---|---|---|---|
| `group` | `title`, `fill`, `layout`; `pose` inside a scene | — | content |
| `shape` | `form` (`rectangle`, `rounded`, `ellipse`, `diamond`, `triangle`, `hexagon`, `cylinder`, `slanted`), `text`, `fill`, `line`, `width`, `dashed` | `form` | 160 × 96 |
| `note` | `text`, `fill` | `text` | 200 × 200 |
| `connector` | `from`, `to` (`Hold`), `form`, `heads`, `label`, `line`, `width`, `dashed` | `from`, `to` | from its ends |
| `stroke` | `points` (x and y in turn), `pen`, `line`, `width` | `points` | from its points |
| `image` | `asset`, `says` (what it shows, in words), `fit` | `asset`, `says` | from its picture |
| `annotation` | `about` (`Hold`), `text`, `tone`, `resolved` | `about`, `text` | 240 × content |

**3D scene:**

| Kind | Properties | Needs |
|---|---|---|
| `scene` | `ground`, `sky`, `unit`, `opens_at` (a camera) | — (made 640 × 400) |
| `solid` | `form` (`cuboid`, `sphere`, `cylinder`, `cone`, `capsule`, `torus`, `plane`, `wedge`), `size`, `pose`, `material`, `again` (a grid of copies) | `form`, `size` |
| `voxels` | `pose`, `edge`, `blocks` (a palette of materials), `fills` (corner to corner, in order; without a block it empties) | `edge`, `blocks` |
| `model` | `pose`, `asset`, `made_from`, `recipe`, `params`, `parts` (material or hidden, by `node_index`), `plays`, `face`, `watches_you` | `asset` or `recipe` |
| `light` | `form` (`sun`, `sky`, `point`, `spot`), `color`, `strength`, `pose`, `cone` | `form` |
| `camera` | `eye`, `looks_at`, `field` | `eye`, `looks_at` |
| `measure` | `from`, `to` (`Hold` with a `point`), `along` | `from`, `to` |

- **A `Hold` is a place on a node**: the node, and a part of its model, a point in its own space, or both. An `annotation` holds a 2D note to a place in a scene, and a `connector` can join a table to a part.
- **A material** is colour, metalness, roughness, opacity, glow, and a texture asset, with `blocky` for hard-edged pixels. No property carries a shader.
- **A light** needs its `form` alone, and what it leaves out never leaves a scene dark. Without a `turn` a sun shines from above and a little from the side, and a spot at the middle of the scene; without an `at` a point and a spot stand above it; without a `strength` each is bright enough where it falls. A scene that names other lights and no sky has a faint one, and one that names no light a sun and a sky. The renderer says each of these in one place (`web/prism/app/src/canvas/lights3d.ts`), and the `canvas` skill tells a model the same.
- **A colour** is `#rrggbb` or a theme colour's name, which stays legible in light and dark.
- **What holds what.** A `box`, or a `group` on the board, holds any board kind. A `scene`, or a `group` inside one, holds `solid`, `voxels`, `model`, `light`, `camera`, `measure`, `annotation`, and `group`. Nothing moves between the board and a scene.

### 4.3 Layout: relations before coordinates

A model is poor at coordinates and good at relations, so it states relations and the home works out the rectangles:

- **A container's `layout`** sets `flow` to `free`, `stack`, `row`, or `grid`, with `columns`, `gap`, `pad`, and `line_up`.
- **`align_to`** places a node beside another in the same `free` container: `above`, `below`, `left_of`, `right_of`, or `over`, with `line_up` and `gap`. A chain that comes back to itself is refused.
- **A size nobody wrote** follows the content, or the kind's own size.

`scene::layout` is one pure function over integers, run inside the commit. The result is the node's `rect`, in the space of its container, so reading and writing mean the same thing. **The home's rectangle is the only one.** Prism measures real text to draw it, scrolls what does not fit inside the rectangle, and never sends a measured size back. Two people with different fonts see the same board, and a pick lands on the same node.

**Content sizes need no font.** Text is counted in cells: a code point below U+1100 is one cell, any other is two, and a cell is 8 units wide. For a node of width `w`, `fit = max(1, (w − 32) div 8)`, and `lines(text)` adds up `max(1, ⌈cells ÷ fit⌉)` over the text's line-feed-separated pieces. A node's height is 32, plus its parts, plus 8 between one part and the next:

| Kind | Its parts, from the top |
|---|---|
| `box` | `title` 28 · `text` 20 a line · `shows` 160 · what is inside, as its layout leaves it |
| `form` | `title` 28 · each field: 20 for its label, and 36, or 28 for each choice of `one` and `many` · `send` 36 |
| `inspector` | 28 for the node's name · 28 for each property in `shows`, or for eight without it |
| `markdown`, `annotation` | `text` 20 a line |
| `group` | `title` 28 · what is inside. An empty one is 160 × 96 |

| Kind | Its rectangle |
|---|---|
| `image` | `w = min(640, picture width)`, `h = max(1, picture height × w div picture width)` |
| `stroke` | The greatest x and y of its points, each and `width` |
| `connector` | The least rectangle around its two ends, at least 1 × 1. An end is the middle of the side it holds, or of the node for `auto`; an end inside a scene is the middle of the scene |

A content height is held to 40–1,200, and a container's to 40–20,000. `pad` is 16 and `gap` 8 where a layout gives none, and `columns` is 2.

**Four passes, each settling what the next one needs.** No width depends on a height, and no pass goes back:

1. **Own widths, from the inside out.** A node's own width is the one written, or its kind's. A `group` without one takes its contents' and `pad` on both sides: in a `stack`, its widest child; in a `row`, all of them and the gaps; in a `grid`, `columns` times its widest child and the gaps; when `free`, its child that reaches furthest right. Children count at their own widths, as if nothing stretched them, and an aligned one stands where its target's own width puts it.
2. **Settled widths, from the outside in.** Every container's width is settled before its children's, and they do not change it. A `grid`'s column is `max(1, (inner width − (columns − 1) × gap) div columns)`. `stretch` gives a child of a `stack` the inner width, and one of a `grid` its column, unless its own is written.
3. **Heights, from the inside out**, at the settled widths, by the tables above. A `row` and each line of a `grid` are as high as their tallest child, and `stretch` in a `row` then gives a child without a written height that much.
4. **Places.** A `stack` puts children one below the other and a `row` one beside the other, in order. `center` puts a child at half the space left over, `end` at all of it, and where none is left over both put it at the start.

Every division rounds down. No side is under 1 or over 20,000. What is wider or higher than its container keeps its size and reaches past the edge, where a `box` and a `scene` clip it and a `group` does not; it never makes a written size larger. A child at a negative place counts for nothing in its container's size. A `connector` takes no place in a `stack`, `row`, or `grid`, sizes nothing, and is laid last.

**What is worked out again.** A change of a node's size, place, or order lays out its container, then the container above that, and stops at the first whose rectangle comes out as it was. A changed target moves the nodes aligned to it, in the order of their chain, and the connectors that end on any of them. `canvas_layout.json` pins all of it: text in three scripts, a `group` that takes its width from a `grid`, stretched children, a column with no room left, and content past an edge.

### 4.4 Bounds

Every bound is checked against the whole canvas as the batch would leave it. A scene is held to its own only by a batch that did something to a thing in it as it is then: what is written beside a scene neither waits for its sum nor is refused for it, and a scene that is past a bound can be emptied bit by bit. A batch that would pass one is refused whole, naming the bound. All are **Default**s of the release, and no caller raises one:

| Bound | Value |
|---|---|
| Nodes; canonical bytes of the document | 5,000; 4 MiB |
| One node as it is read, with the facts of every asset it names; one batch | 24 KiB (§3.7); 256 operations, 64 `bring`s, 20,000 changes, and 128 KiB |
| Depth of containers; children of one | 8; 500 |
| `markdown` text; other text | 16 KiB; 4 KiB |
| Rows and columns of a table; points of a stroke | 200 and 24; 1,000 |
| One person's answer to a form | 16 fields and 4 KiB together, each at most 2,000 characters |
| People whose acts one node keeps | 1,000, the newest |
| Scenes; nodes in one; lights in one | 8; 1,000; 8 |
| `voxels`: fills; edge length in blocks; blocks left standing | 300; 256; 262,144 |
| Rows of blocks that all fills of one batch go over, with those there are at the end | 20,000,000 |
| Copies made by one `again`; by one scene | 10,000; 50,000 |
| Assets of a canvas; their bytes together | 64; 200 MB |
| Files looked into and batches' fills worked out at once, in the home; for one person | 2; 1 |
| One asset; one picture's edge | 20 MB; 4,096 pixels |
| Rendering cost and vertices of one asset; rendering cost in one scene | 1,000,000 and 1,000,000; 3,000,000 |
| Texture memory once decoded, of one asset; of one scene | 192 MiB; 256 MiB |
| Geometry memory, of one asset; of one scene | 96 MiB; 256 MiB (what a desk holds of it, below) |
| glTF nodes; joints of a skin; movements; morph targets of a mesh; part names total | 4,096; 256; 64; 128; 256 KiB |

**What was taken out is remembered as far as there is room**, so that whoever writes it from an older reading is told that it went. Each node keeps 2 KiB of such marks beside its 24 KiB, the newest first. Of the others it keeps one revision, up to which anything may have been taken out: a batch or an undo that goes by something older, and names what is not there and has no mark, is told that it changed, at revision 0, as of a node nobody remembers. What undoes a removal keeps no more of them than the node does. The marks count toward no bound, and no batch is refused for them. Taking out what is not there leaves none.

A triangle costs two. Each drawn index of a point or line primitive costs one, as does each vertex of an unindexed point or line primitive. The count includes each node that draws a mesh, each solid copy, each standing block's visible faces, and every use of an asset. Scene memory counts each blob once, however many nodes show it, and a picture of the scene's materials once for each way they read it, blocky and smooth, as a graphics card holds it. The 3D figures are Prism's desk budgets, and both sides hold a file to them by one count, so a desk draws whatever a home accepts, and a handheld decides from an asset's facts before it asks for a byte. Text refuses control characters other than line feed and tab, and refuses bidirectional overrides.

### 4.5 One batch

```text
 decode ─► check ─► fills ─► read, inspect and stage each `bring` ─► one write transaction ─► signal
 closed     scene::check,        outside any transaction;               │
 schema     no row read          fills worked out, bytes copied         │
                                                                        ├ enter: live right, live fence, this thread (below)
                                                                        ├ each brought file still that revision and hash
                                                                        ├ everything the batch touches, against `base` and locks
                                                                        ├ apply, lay out, check every bound
                                                                        ├ a turn in a shared thread: Flow::clear (§4.6)
                                                                        └ nodes, log, history, blobs, answer, revision + 1
```

**Which thread a call may reach.** A live seat says that a person may be in a thread. It does not say that this turn was asked to act there, so the transaction asks both:

| Caller | `thread` may be |
|---|---|
| A person | Any own thread, or a shared thread they sit in |
| A turn | Its own thread, or the one shared thread it was asked beside |

- **Where a turn may act is Aqua's fact, read under its fence.** `sanctum::ExecutionFences` answers `place(rows, execution)` with the turn's own thread and its `beside`, from the same row that holds the live fence, as it already answers `read_scopes`. `Admitted::acts_in(tx, thread)` compares it with a thread inside the transaction; a person's call has none.
- **`open` is the one door.** It asks that of `thread`, then takes the `AthanorGrant` or the `SeatCheck`. A turn that names any other thread is answered `not_found`, whatever seats its person has. A turn that ended, or whose step was taken over, fails its fence first. A seat lost since admission fails the last check. Reads and writes go through the same door.
- **Nothing is left out on the wire.** `thread` is required, so the Gate decides and records the scope the call really has. A brain never writes a thread ID: its form of both operations has `beside: true` in place of `thread`, as its tiles do. Without it, Aqua's core fills in the turn's own thread, also when the turn was asked beside another. With it and no thread beside, the call is refused before the Gate.

**Which revisions a batch may name.** `base` is a revision this canvas has reached, or 0. A higher one is refused as `revision_unknown`, and the caller reads again. Every container, target, part, parameter, and asset a batch names must be there, and every node among them must have been `made` at or before `base`, or in the batch; otherwise the answer is `changed`.

**A batch touches more than it names.** Before anything is compared, the commit works out everything the batch would write, move, clear, drop, or remove in the document as it stands now, and follows each consequence until there is no new one:

| Because the batch… | It also touches |
|---|---|
| removes a node | Everything inside it, at any depth |
| removes a node, or takes a parameter out | Everything that holds on to either: a control, a connector, an annotation, a measure, an inspector to be removed; an `about`, an `align_to`, an `opens_at` to be cleared |
| gives a model another `asset` | Each of its `parts` overrides, and each `Hold` anywhere on a part of it, whether carried over or dropped (§4.10) |
| touches anything by one of these | Whatever these say of that |

**This set is what conflicts and locks are asked of**, not the list of operations. A rectangle that only moves because something beside it did is not in it: nobody wrote it.

**The order of commits is the order of the canvas.** Each batch makes one revision. There is no merge type: the newest write of a property stands. A hand and a turn differ in what happens when something in the set is newer than `base`:

| In the set | By a person's hand | By a turn |
|---|---|---|
| Something was written after `base`: a property, a place, any property of what is removed, an override or a `Hold` that is dropped | Done; told in `replaced` | Nothing is done; told in `changed` |
| Somebody used a control after `base` that is removed | Removed; told in `replaced` | `changed` |
| A node was `made` after `base`: another of the same ID | `changed` | `changed` |
| Something named is gone, or an ID to be added is there | `changed` | `changed` |
| A node is not of the kind the batch takes it for, or does not hold what is put in it | `changed`, as `kind` | `changed`, as `kind` |
| Something is `locked` | `changed`, as `locked`, unless this batch unlocks it first | `changed`, as `locked`; a turn unlocks nothing |

A person watching the screen has the last word. A model works from what it read some seconds ago, so it never writes over newer work: it reads again and decides again.

**One key, one answer.** `canvas.apply` and `canvas.act` are `keyed`:

- **Every answer is kept**, `changed` and `asked` included, in `canvas_answers` under the caller's own key, in the transaction that decided it. No history bound touches it.
- **A repeat is let in as the first call was.** The Gate hands a repeat over as a `Repeat<O>`, which only reads. `Repeat::acts_in(tx, thread)` fails as `Admitted::acts_in` does. In the one snapshot that reads the kept answer, `reopen` asks that, under the turn's live fence, and has `Repeat::read` take the live seat of a shared thread. Only then does it open the caller's own athanor, where the row must be of this thread. A turn that ended, another turn of the same person that was asked elsewhere, and a seat lost since the first call get what a first call would: a refusal, and nothing of the answer.
- **Asking again after a yes is another call.** A turn whose card is settled makes the call again as a new step, with a new key and the same content. It is decided afresh, and `Flow::clear` finds the answer by content (§4.6). A lost reply to the first call still replays as `asked`, with the same card.
- **What a crash leaves is `uncertain`.** The Gate writes that a call ended, and what its answer was read from, after the handler's commit. If `cyfrd` ends between the two, the batch stands and the Gate cannot vouch for its answer: a repeat is refused as `uncertain`, and Canvas does not answer in its place. The caller reads the canvas, where the revision and its writer say whether it was done. A turn's step ends `uncertain` the same way ([aqua.md](aqua.md) §4.5).
- **A key lasts 30 days**, by Sanctum's one constant for both rows. If the kept answer goes first, a repeat is `uncertain`. If the Gate's record goes first, the key is free, the next call under it is a first call, and its answer replaces the row that stood there.

**A hand's pace.** The Gate counts a person's recorded writes across all operations, 120 a minute. A client keeps one `canvas.apply` in flight and folds what the hand does meanwhile into the next, so handwriting and long drags stay within it.

### 4.6 Drawing where others can read

A shared canvas has no owner. Every seated person draws on it, and each person's Aqua draws under that person's live seat:

- **A person's hand** takes `Writer::Person`. They chose to speak, so nothing is cleared.
- **A turn** takes `Writer::Flow`. The committing transaction calls `sanctum::Flow::clear` with the turn's `read_scopes`, the scopes of every brought file, and the batch's digest. `commit_shared` accepts only the `Cleared<'x>` made in its own transaction, and compares its digest and thread before writing.
- **One batch asks once.** When the audience is wider, nothing is written, and one `aloud` line is raised for the whole batch. The turn is answered `asked` and waits.

**The card shows all of it, or the batch is refused.** `scene::disclosure` writes out, in the batch's own order, everything the batch would put in front of others, in words and not as JSON: each operation with its node, and the kind and name of what stands there once the operations before it are done; every property it writes, in full, coordinates and points included; and, for each brought file, its path, kind, size in bytes, hash, picture size, and the name of every part and movement. What follows from the operations comes after them. Whatever falls with something else is told as gone, also where the batch gives its name to another node. Whatever stays and ends otherwise than the card has said so far is told as it ends, also where an earlier operation of the batch set it. An undo says what it moves. One thing is not told: that what the batch adds itself is lost again within it. Sanctum puts its own facts first (where, who reads there, what was drawn on). If the rest does not fit what is left of the card's 32 facts of 512 characters, no card is raised. The batch is refused as `disclosure_too_long`, in fixed words that name the card's limit, and the turn draws less at a time or leaves it to its person. Nothing is counted in place of being shown.

This binds only what widens. A batch that everyone seated could have been told already, or that a standing `aloud` answer covers, raises no card and has the bounds of §4.4 alone.

**One decision covers one thing.** The batch's digest is over the thread, `base`, every operation, each brought file's hash, size, media, and facts, and the disclosure itself. The question a card asks is that digest, the caller, the sources, and the audience as it stood. A yes is no answer to another question: a changed batch, a source beyond those it showed, a changed file, another member seated meanwhile, or another turn asks again. A file that changed since is caught twice, by its hash in the digest and by its revision in the commit.

**Every value remembers where it came from.** The rule is one union, and it only grows:

| What | Its `source_scopes` |
|---|---|
| A write by a turn in an own thread | The turn's `read_scopes`; for a brought file also its athanor and what the file drew on |
| A write by a hand in an own thread | Nothing; for a brought file, what the file drew on |
| Any write on a shared canvas, once it is committed | `{Shared(thread)}` alone: a person said it there, or it was cleared for everyone there |
| A node | The union of every write it ever took, replaced properties included, for as long as it is there |
| A model, or what points at a part of one, whose file is replaced | Those of the old file and of the new as well, where an override or a hold is carried over by the names in both or falls away for want of one |
| An asset | Those of the batch that brought it |
| What `undo` puts back | Those the value had, and the node's |
| An act, and its `Told` | The node's, and the act's own |

**Every answer to a turn carries it.** Before it answers, Canvas calls `Admitted::drew_on` with the thread's scope and the sources of everything the answer was worked out from: each node told, its containers and the siblings laid out with it, the nodes it holds on to, its asset, and its acts. Of a batch that was done, that is every node it touched as it stood before and as it stands, so an asset that was swapped, or went with its node, counts as well. The Gate gives those with the answer, and Aqua's core joins them to the turn's `read_scopes` with the result. An outline, a pointing, a list of parts, `applied` with its `replaced`, and `changed` with its `newer` are answers like any other. A press reaches a turn as a home note written from its `Told`, which adds the same. People's own reading is not tracked, as nowhere in CYFR.

**A refusal says next to nothing of what is on the canvas.** It is a fixed reason and fixed words, with at most the place of an operation in the batch and names the caller wrote in that very call. It never has a stored name, value, writer, count, or revision. Whatever depends on a particular node (it is gone, newer, locked, of another kind, or was made from something else) is `changed`, a typed answer, and never a refusal, but for a row that is new to its table (`row_without_cells`), a change that says nothing of what is there (`set_changes_nothing`), and a bound that is passed. What a refusal does tell comes with its sources: whatever a batch is refused for, its turn has read the nodes and the assets that the batch names, and all there is on the canvas where a bound is passed, a revision is not reached or something is undone. One for a brought file, that it changed, is too large, or is not what it has to be, comes with that file's. A brought file is looked at when it is copied and again when the batch is written, and counts with what it was written from at both. A bound that would be passed is named with its fixed limit, and not with how much there is.

**`asked` is a card's ID and nothing else.** Canvas calls `drew_on` for it too, with the sources of all the batch touches and of every brought file, and the Gate gives them with it. Aqua's core takes them in on `CardRaised { call, card, read }`, before it waits, so the turn has them whether its person says yes, says no, or never answers. They widen nothing the card did not show: what stands on a shared canvas draws on that thread alone, and a brought file's scopes are among the sources the card names. What the card shows of stored nodes, their names and kinds, goes to the person. The turn learns that it was allowed, or a fixed refusal.

A file lives in its person's athanor, so bringing one in from a turn draws on that athanor. A generated model reaches a shared thread through one `aloud` line, or through a standing answer the person already gave for that audience.

### 4.7 Undo and history

`undo: 41` reverses the batch that made revision 41. It is itself a batch, with its own revision, and undoing it is redo. What it is held against is what happened since revision 41, not since `base`.

- **It goes back in pieces, and each piece whole or not at all.** A piece is one property (with a model's `asset`, `made_from`, and carried-over part overrides moving as one), one place, one node that was added with what that batch added inside it (never deleting pre-existing nodes moved into it), or one node that was removed with what was inside it and what held on to it. For each piece the commit works out all it would touch (§4.5). It is left as it is if anything there was written, attached, or used by anyone since the batch, or is locked; if a node it brings back has its ID taken, or its container, its target, or what it held on to is not there; or if it needs a piece that is left. A node somebody has since tied a connector to therefore stays, with the connector.
- **An undo writes and removes nothing of its own.** What it puts back is still what an earlier revision wrote, and what it has gone again went by the revision that had removed it before. Each property, place, and removed node keeps which one that is, beside when it was put back or taken out. A thing goes back only where what stands there is what the undone revision left, by that, whichever window or person it was done from. So whoever undoes one batch after another, the newest first, gets back to how it all began, a step whose work was taken back is not taken back again, and nothing somebody undid or removed comes back by another's undo. To a batch, what an undo did is as new as the undo is: whoever had read what stood there before is told.
- **What it brings back is what was there.** A removed node returns with its `made`, and a keyed entry with its own. Whatever is left is told in `replaced`, and nobody's later work is rewound. If every piece is left, the answer is `changed`. The whole is held to §4.1 and §4.4 like any batch.
- **It is each person's own.** A person undoes what their hand or their Aqua did. A turn undoes only what its person's Aqua did. Anything else is refused.
- **It reaches as far as the kept history**, and one past it is refused as `history_gone`. A node that went before the newest 20,000 that are remembered stays gone, and is told so. The nodes are the snapshot, so trimming loses nothing but older undo. An asset is released when no node names it and no kept history could bring it back. Its ID is free again then, which is why everything that must mean one file says its hash.

### 4.8 Clicks are speech

`canvas.act` records what a person did with a control: `pressed` (button), `moved` (slider), `switched` (toggle), or `sent` (form). It runs no operation, starts no run, and settles nothing.

1. **It answers what was on the screen.** Every control has a `face`: a digest over its ID, `made`, and kind, everything it shows or asks (labels, title, fields, choices, range, step, unit), whether it `tells`, and, where it `moves` a parameter, that node's ID and `made` and the parameter's key, label, range, step, and unit. Its current value is not part of it. `seen` is the `face` the person had in front of them. If the control has another now, or none, the call is answered `changed`, and nothing is recorded or told.
2. **A form is private until it is sent.** What a person types or picks stays on their screen. No operation carries a half-filled form, presence included. `sent` carries every field at once. A `field` that is `needed` and missing, a choice there is none of, or a value of another type refuses the whole.
3. **It commits as a batch.** A slider or toggle writes its value, or the model parameter it `moves`; that write is undone like any other. A control that `moves` a parameter keeps no value of its own.
4. **It is told, or it stands.** In an own thread, a press or a sent form writes a `Told` and emits `canvas.acted`. `aqua.wake` takes the `Told` in the transaction that passes the record, posts a home note naming the person, the control's label as they saw it, who drew it (the last to write anything the `face` takes in, a parameter's label, range, step, and unit among it; moving that parameter is none of it), and the values, and a turn begins. A slider or toggle does so only with `tells: true`. In a shared thread nobody's Aqua is started: the act stands on the node, attributed, and an Aqua asked beside the thread reads it with `Look.acts`.

A `Told` waits for as long as its record does. A wake that comes after the control was changed, removed, or trimmed from history still says what the person read when they pressed it.

**There is no hidden payload.** A button has a label and nothing else, so what Aqua hears is what the person read. The note is the home's, not the person's words, and its values are quoted as data. Anything consequential that Aqua then does passes the Gate and raises its own card.

### 4.9 Reading and following

A client opens a canvas in two steps: it reads pages with `canvas.read`, then opens `canvas.changes` after the first page's `revision`. The two together, up to the next time it starts over, are one **reading**.

**One rule merges them.** For each node ID the reader keeps the highest revision it was told anything at: `changed` of a view, `at` of a `gone`. It takes a view or a `gone` only at a higher revision than that, whichever way it came. A `gone` leaves its revision behind, so a page that was on its way when the node was removed cannot bring it back; the reader may forget those once the reading's last page is in. Pages run in ID order and need not agree on a revision. Any interleaving of pages and items ends at the home's document, because the home raises `changed` with every state a node takes and keeps a removal's revision for 500 more. Where so many went since that it is kept no more, the item is `{reread: true}`.

**Attribution is the node's.** An item is read after its revision, so a node in it may already carry a later one. Its own `changed` and `by` say who wrote it last. The item's `by` says only who made that revision.

**A reading starts over**, from the first page and with nothing kept, on `gap`, on `{reread: true}`, when a stream that ended is opened again without a cursor, and when `/sync`'s `ready` names another activation. An answer that an earlier reading asked for is dropped. A cursor resumes within the newest 500 revisions, whatever became of undo.

**`canvas.read` is Aqua's sight.** A turn gets the same document a person sees: resolved rectangles, part names, stale models, lengths of measures, and what each person last answered. Its pages are small (§3.7), so it reads the outline first and then the nodes it needs. It gets no screenshot.

**Presence.** `canvas.presence` says who has a canvas open and where they are:

| `Where` | Holds |
|---|---|
| `cursor?` | `{board: Point}` or `{scene: {scene, point}}` |
| `picked?` | Up to 32 node IDs |
| `view?` | `{board: {center, zoom}}` or `{scene: {scene, eye, looks_at}}`, sent only while its person lets others follow. Otherwise a camera stays on its own screen |
| `drags?` | Up to 16 of `{node, rect?, pose?}`: where something is held before it is let go |
| `moves?` | `{node, value}`: a slider before it is let go |

- **A screen is a subscription.** Opening `canvas.presence` makes one, and its first item names it in `you`. `canvas.tell` names that screen, and is refused unless the same session or device connection holds the subscription still. Unsubscribing, a closed socket, a signed-out session, and a lost seat each end the subscription, and the screen with it: the next item to the others has it in `left`.
- **Who is there comes first, in as many items as it takes.** The first item has `you`. Every screen there as the stream opened is in exactly one `here`, and the last of these items has `done: true`, also when there is nobody. No item before it tells of a move or has a `left`: what changes meanwhile comes after it. A reader that has `done` has everyone, and no later item has it.
- **Both ends are authorized.** Each `canvas.tell` reads its sender's session and seat afresh. Each reader's grant ends before another item goes out once their own right does. The person on an item is the admitted caller, never a member of `Where`.
- **`Where` is checked, not trusted.** It holds IDs and integers alone: no text, kind, or asset. An ID that is not on the canvas is left out of what is passed on. No turn can call `canvas.tell`, so a model's unpublished work has no path to anyone else's screen.
- **It is bounded.** A message is at most 8 KiB, and `Where` is whole each time. A screen is heard 20 times a second, and a client waits for each answer before the next. A person has at most 8 screens on a canvas, a canvas at most 64, and a home hears at most 1,000 messages a second; what is over is dropped. Every item, those up to `done` included, is at most 65,536 bytes as JSON. After `done` a reader is sent at most ten a second, each with the newest of the screens that moved; what does not fit goes first in the next. A screen that says nothing for 15 s is told as `left`, and is there again with its next message.
- **Reconnecting makes a new screen.** Nothing is resumed or replayed: it begins again with `you`, and everyone up to `done`.

### 4.10 Pointing

What a person picks out travels with their words. `Pointing` is defined once as `prima::canvas::Pointing`, so `message.send` carries it, Aqua's core reads it, and `canvas.read` resolves it:

| Member | Meaning |
|---|---|
| `revision` | The canvas revision on the screen |
| `nodes` | Up to 32 node IDs, the one last picked first |
| `spot` | A place on the board: "put it here" |
| `row` | A row of the first node, when it is a table |
| `pick.asset` | Of a model: the hash of the asset that was on the screen |
| `pick.geometry` | Of a `solid` or `voxels`: the `NodeView.geometry` that was on the screen |
| `pick.node_index` | The part that was picked: the index of its node in that file's `nodes` |
| `pick.part_name` | That node's name in the file, when it has one. It identifies nothing |
| `pick.surface` | `{index, form}`: a tagged face of that part, by its place among the part's faces from 1, and its form (`plane`, `cylinder`, `cone`, `sphere`, `torus`) |
| `pick.world` | Where a ray met it, in the scene's space |
| `pick.point`, `pick.normal` | The same place, and which way the face looks, in the canvas node's own space: for a model, its asset's root space, before `pose` |

```json
// pointing
{
  "revision": 57,
  "nodes": ["bracket"],
  "pick": {
    "asset": "sha256:9f2c1b7e0d4a6385c9e1f0a7b3d25846e7c8091a2b3c4d5e6f708192a3b4c5d6",
    "node_index": 3, "part_name": "plate",
    "surface": { "index": 4, "form": "cylinder" },
    "world": { "x": 217500, "y": 804000, "z": -12000 },
    "point": { "x": 17500, "y": 4000, "z": -12000 },
    "normal": { "x": 0, "y": 0, "z": 1000000 }
  }
}
```

**A part is a glTF node that draws a mesh.** `node_index` is its place in the file's `nodes`. It is unique in the file, and with the file's hash it names one part forever. `part_name` is the node's own name, as the file has it, for people and models to read. Two parts may share a name, a name may look like anything, and nothing is ever found by name alone. One longer than 128 characters is left out.

**A shape has a name of its own.** `NodeView.geometry` is a digest over what a `solid` or `voxels` is made of: `form`, `size`, and `again`, or `edge` and `fills`. Colour, material, and pose are not part of it. A model's is its asset's hash. A pick says which one it was made on, so whether the shape is still that one is a comparison with the node as it is now, and never a search in history.

**Nobody invents a place.** `world`, `point`, and `normal` are there only when a ray met the geometry. Picking from the outline or by keyboard gives the node and, where one was chosen, the part and face. On a part that was not at rest on the screen (skinned, morphed, or moved by `plays`), the pick has `world` alone of the three, since no point of the file corresponds to it.

**A pick never lands on the wrong thing.** `revision` is one this canvas has reached; a higher one is refused as `revision_unknown`. A node counts as the one that was picked only if it was `made` at or before it. Everything the answer needs is kept with the node itself: its `made` and `changed`, those of its containers, its `geometry` or asset, and the `made` of each row. Trimming undo changes no answer. `Look.pointed` says how the first node stands and returns in `still` only what holds:

| `first` | When | What `still` has of the pick |
|---|---|---|
| `same` | Neither it nor a container of it changed since `revision` | Everything |
| `changed` | It or a container changed, and its shape is the same: `pick.asset` or `pick.geometry` equals the node's now | Part, face, `point`, and `normal`. `world` is worked out anew from the poses now, and only from a `point` |
| `remade` | Its shape is another, or it changed and the pick does not say which shape it was made on | The part of the new file, if the picked part's name is on exactly one part of the old file and exactly one of the new. Never a face or a place |
| `gone` | It was removed, or its ID belongs to a newer node | Nothing |

- **The old file may be released.** Then nothing says whether the name was its only one, and `remade` returns no part. Wherever evidence is missing, the answer is the lesser one.
- **A row holds** if the table has a row of that key whose own `made`, kept with it in the table, is at or before `revision`. One that was taken out, or taken out and added again, is left out. One that an undo brought back is the same row.
- **Other nodes** in `nodes` stay if they are the same incarnation, and are left out otherwise. `spot` always holds.

After `remade`, Aqua goes by the part and the recipe, or asks the person to point again. It does not guess a face.

**The same rule carries `parts` and `Hold` over.** They name parts of the asset the node shows. When `asset` changes, an entry moves to the new file's part of that name if the name is unique in both, and is dropped otherwise: an override goes, and a `Hold` falls back to the node. Whatever was dropped is told in `replaced`.

### 4.11 Assets

A model or picture enters a canvas one way, whoever made it: it is a file of the caller's own, and a batch brings it in.

```text
 file at `seen` ─► bounded read ─► container check ─► inspect ─► facts ─► copy staged in the thread's scope ─► committed
                      refuse           refuse          refuse
```

- **Bytes decide the kind, never the name.** Accepted: `.glb`, `.vrm`, PNG, JPEG, WebP, and KTX2. KTX2 is a texture only, never an `image`.
- **An asset is immutable.** Its ID names one blob while it is held, and bringing other bytes under it is refused. A new version is a new asset (`bracket_r4`) and a `set` on the node.
- **The thread holds its own copy**, charged to whoever brought it. Changing or deleting the file afterwards changes nothing here.
- **A canvas names no address.** An asset is reached only as `(thread, blob)`.

**The inspector** is a total, bounded parser. It runs off the writer thread, checks every sum for overflow before it is used, and reads structure without decoding a pixel or a compressed vertex:

- **Container.** One `glTF` 2.0 container whose lengths agree with the file, one JSON chunk of at most 4 MiB and 64 levels, and at most one binary chunk. Any `uri` on a buffer or picture is refused, `data:` included.
- **Accessors.** At most 16,384 of at most 3,000,000 elements each, sparse ones included, every one inside its view and the binary chunk. Every index names a vertex there is, every position and factor is finite, and what all of them take in memory is within §4.4.
- **Starting shapes.** Morphed positions are computed once for each mesh and distinct set of starting weights. The bounds come from placing each morphed point by its node or by the joints that hold it. One file takes at most 8,000,000 position adjustments, one per point per active position target each time a morphed shape is computed.
- **Structure.** The node graph is a tree. At most 1,024 meshes, 2,048 primitives, 256 materials, 128 textures, 64 pictures, 32 skins, 4,096 animation channels, and 1,000,000 keyframes in all. A VRM has at most 256 springs, 1,024 spring joints, and 256 colliders.
- **Pictures.** PNG, JPEG, and WebP sizes are read from their headers and counted as 4 bytes a pixel and a third more for smaller copies.
- **What a renderer does not draw by.** A movement's channel without a node, a set of texture places after the fourth, and an attribute of the file's own are taken, and draw nothing.
- **KTX2.** A 2D picture (`pixelDepth` 0, `layerCount` 0, `faceCount` 1) of 1 to 13 levels, no more than its longer edge can have, with both edges a multiple of 4. `vkFormat` is undefined, `KTXorientation` is `rd` or absent, and `KTXswizzle` is `rgba` or absent. Its data format descriptor is one basic block of one sample, or of two where ETC1S has alpha. A level is `max(1, w >> level)` by `max(1, h >> level)` pixels and `⌈w ÷ 4⌉ × ⌈h ÷ 4⌉` blocks, and its bytes lie inside the file. The rest goes by the encoding, and any other is refused:

| Encoding | `supercompressionScheme` | Every level's `uncompressedByteLength` |
|---|---|---|
| ETC1S under BasisLZ | 1, with its global data inside the file | 0. The size once decoded comes from the dimensions alone |
| UASTC, plain | 0 | Its blocks × 16, and `byteLength` the same |
| UASTC under Zstandard | 2 | Its blocks × 16. What unpacks it stops at that size, and refuses a stream that is longer or shorter |

`texture_bytes` counts a picture once for each way the materials of its file read it (its sampler, and whether as a colour), since a graphics card holds one for each, and once where none does. It counts a KTX2 picture at 16 bytes a block over all its levels, the most a block-compressed format takes. Which format it becomes is each device's to pick, so a renderer charges the actual bytes of the format it picked: 8 or 16 bytes a block for compressed formats, or 4 bytes a pixel across its uploaded levels where it falls back to plain RGBA.

**`geometry_bytes` is what a desk holds of a file's geometry**, and the home (`inspect::model::geometry`) and Prism (`geometryBytes`) come to the same sum:

- each accessor once, `count` times the size of its element, whether or not a part names it, but for those that only morph targets name;
- for each primitive and each of its targets, 16 bytes a point for where it goes, where any target says `POSITION` or `NORMAL`, and 16 more for how it turns, where any says `NORMAL`;
- for a strip or a fan, the triangles it is written out to, at three places of 2 bytes each, or of 4 past 65,535 points.

What depends on the graphics card, the rows it fills up in a texture of shapes, is in neither sum. A renderer's ledger is charged for it, and no file is refused for it.

**The glTF extensions there are**, and no others:

| For | Extensions |
|---|---|
| Materials | `KHR_materials_unlit`, `KHR_materials_emissive_strength`, `KHR_materials_ior`, `KHR_materials_specular`, `KHR_materials_clearcoat`, `KHR_materials_sheen`, `KHR_materials_transmission` |
| Textures | `KHR_texture_basisu`, `KHR_texture_transform` |
| Avatars | `VRM`, `VRMC_vrm`, `VRMC_materials_mtoon`, `VRMC_springBone`, `VRMC_node_constraint` |

- **A file that requires another is refused.** `extensionsRequired` must be within the list. Quantized and compressed geometry are outside it, so every index and position can be checked without running a decoder.
- **A file that only uses another is accepted, and it is ignored.** An entry of `extensionsUsed` outside the list has no effect in the home or on any screen: neither reads its object, and the file draws as core glTF says it does without it.
- **One on the list is held to its own rules** where it appears: its factors in range, its textures ones the file has.

What the inspector learns becomes the asset's **facts** (`Asset` and `ModelFacts` in §3.7), which decide every budget before a byte is sent. `max_texture_edge` and `texture_bytes` tell a handheld what it would have to scale down. Names are read a page at a time with `Look.parts`.

**A hash is a name, not a right.** `canvas.asset` answers each piece by asking three things in one snapshot: the caller's session, their live right to this thread, and whether this thread's canvas holds this blob now. A blob that another thread holds, or that was released, is `not_found`. A host may keep bytes by their hash. Whether it may give them to a screen is asked for one home, session, and thread at a time:

- **While a stream covers the thread**, meaning an admitted `canvas.changes` or `canvas.presence` of it is open on this session's live connection, one admitted piece of the blob stands for the rest of that stream. The home ends the stream with the right, so its end is the notice. A connection that has brought nothing for 10 s is not live ([emissary.md](emissary.md) §4.2), which is the longest a lost right can go unnoticed.
- **Without one, every handing over is asked again.** The host reads one piece of the blob, any of them, and gives out what it kept only once that piece was admitted. No time of its own stands in for asking.
- **When the last covering stream ends**, for whatever reason, or the connection is lost or no longer agrees with the home, the host stops what is in flight and holds no right to anything of that thread.

| Member | Rule |
|---|---|
| `blob` | `sha256:` and 64 lowercase hexadecimal digits |
| `from` | A multiple of 131,072 below the asset's size; 0 without it. Anything else is refused |
| `base64` | The 131,072 bytes from there, or what is left; standard alphabet, padded; at most 174,764 characters |
| `next` | Where the next piece begins. Absent on the last |
| `media`, `size` | Of the whole asset: `glb`, `vrm`, `png`, `jpeg`, `webp`, or `ktx2`, and its bytes |

The host checks the whole against the hash it asked for before it hands over any of it.

**A piece costs one piece.** Arca hashes every blob by 128 KiB pieces as it is staged, and keeps that list beside the blob's own hash. `Blobs::piece(&BlobRef, index)` reads one piece from disk, checks it against its hash, and answers it. No request reads or hashes the rest: a 20 MB asset is 153 pieces and 20 MB of reading.

**Assets travel over HTTP, never `/sync`.** Both hosts route `canvas.asset` to `POST /api/v2/call/canvas.asset`, by the catalog's `door: http`, and Emissary refuses it on `/sync`. **A host has at most four pieces outstanding with a home**, over all its threads and assets together. The home holds its own line beside that: four at once for a session or device connection and 32 in all, and one more is refused as `rate_limited`.

**Everything else of the family fits a frame.** A batch is at most 128 KiB and an answer at most 240 KiB, so each is one `/sync` frame of at most 256 KiB in either direction and needs no other framing. An asset's piece is under 176 KiB, inside one HTTP answer.

**What that says of cards, and what it does not.** Lane 0 is first in, first out. Every call's answer and every card wait in it in the order they came, and a card has no way past an answer that is already there. The lane holds 32 waiting frames, and a 33rd closes the socket ([emissary.md](emissary.md) §4.2, §4.11; `crates/emissary/src/outbox.rs`). Keeping assets off it, and reading a canvas one page at a time, leaves at most one canvas page of 240 KiB for each open canvas ahead of a card. How long a card then takes is the connection's to say.

### 4.12 Making 3D

The viewport takes declarative primitives, `.glb`, and `.vrm`, and knows nothing of what made them:

| To make | Use | It gives |
|---|---|---|
| Block worlds, rooms, simple props, quick scenes | `solid`, `voxels`, `light`: no generator | Nodes, at once |
| Mechanical and other measured parts | **Sculta**, or any CAD reagent | `.glb` with tagged faces; optional `.step` and `.stl` |
| Characters and organic shapes | A 3D-generation reagent, or an avatar tool | `.glb` or `.vrm`, with movements and faces |
| Anything already made | The person's own file | `.glb` or `.vrm` |

**Source and result stay apart.** A `model` node holds the source, if it has one, beside the result:

- `recipe` is `{made_with, source}`: the generator it is for, by a name its reader knows, and up to 16 KiB of its script. `params` are the named figures the script reads. To Canvas both are inert text and numbers.
- `NodeView.source` is what a result is made from, as one digest over `made_with`, the script, and the `key`, `value`, `decimals`, and `unit` of every parameter in the order of their keys. Labels and ranges are not part of it.
- `asset` is the result, and `made_from` is the `source` it was made from.
- `stale` is `made_from` differing from `source` now. The old result stays on the screen, marked, until the new one lands.

Deleting the recipe leaves a model that still draws. Replacing the generator changes no kind, no operation, and no client.

**The loop**, for "move these holes 5 mm apart" with a face picked:

1. The message carries the `Pointing`. The turn resolves it with `Look.pointed` and gets the part, the face, the recipe, and its parameters.
2. The turn sets `params.hole_spacing`, or edits the recipe, and reads the node's new `source`. Everyone sees the model marked stale.
3. The turn starts the generator with that recipe and those parameters: an ordinary run in its person's athanor, under their budgets and cards.
4. The generator writes `bracket.glb`, any `.step` or `.stl`, and a preview picture of at most 128 KiB to the person's files, and returns its measures and checks.
5. The turn looks at the preview. If it is wrong, it corrects the recipe and runs again; nobody else has seen anything.
6. One batch brings the file and sets the result:

```json
// canvas.apply
{
  "thread": "sth_01a09fee-045b-770b-b745-a62792bb8798",
  "base": 58,
  "ops": [
    { "bring": { "asset": "bracket_r4", "file": "data/cad/bracket/bracket.glb", "seen": 4 } },
    { "set": { "node": "bracket", "to": { "model": {
        "asset": "bracket_r4",
        "made_from": "sha256:41d7a90c5be2f6381c07d9e4ab52f8036e1d9c7b84a05f3e2d6c1b0a9f8e7d65" } } } }
  ]
}
```

**A result fits its source or it is not taken.** A batch that sets `asset` on a model with a recipe must give `made_from`, and it must equal the node's `source` as that batch leaves it. This holds for a hand and a turn alike, in the committing transaction:

- **A result of an earlier recipe, or one that does not say, is answered `changed`.** Someone moved the slider, edited the script, or took a parameter out while the generator ran. Nothing is written, the asset is not brought, and the file stays in the person's tree. The turn reads the new source and runs again.
- **Going by content makes undo right.** Undoing the slider gives back the `source` it had, and the result made from it fits again.
- **Another node of the same ID** is caught before that, by its `made` (§4.5).
- **It is a claim, not a proof.** The home checks that what the writer says it was made from is what the node says now. It cannot tell whether a generator did what it was asked.

**Deliverables stay files.** `.step` and `.stl` are for other programs. They stay in the person's tree and reach someone else by a file offer ([opus.md](opus.md) §4.13).

**A generator is a reagent.** It exports one function, `generator#make`, whose JSON form is:

| | Members |
|---|---|
| Asked | `source`, `params: [{key, value, decimals, unit}]`, `folder` (under `data/`) |
| Answered, at most 16 KiB | `model?`, `preview?`, `files: [path]`, `measures: [{key, value, decimals, unit}]`, `checks: [{says, passed}]` |

An **offline generator** is one whose manifest says so, and needs no trust in what it says of itself:

| Manifest member | An offline generator's |
|---|---|
| `caps.egress`, `needs`, `asks`, `dependencies.static` | Empty |
| `caps.storage` | Paths under one folder, such as `data/cad/`; actions `read`, `write`, `append` |
| `caps.limits` | `timeout` at most 120 s, `max_memory_bytes` at most 256 MiB, `max_request_size` at most 10 MiB; a larger file is written and appended to |

`cyfr-runner` has no network whatever a manifest says, and Opus refuses what the manifest does not declare ([opus.md](opus.md) §4.4). A generator that calls a service over the network is an ordinary reagent with ordinary `http` and `credential` lines. A program session is not a generator: its network and its folder are its own to configure, and nothing here bounds them.

**How a turn looks at a picture.** What a tool answers is text, so a picture goes beside it, as an image the model's own form already has:

| Step | Rule |
|---|---|
| Asking | `file.look {path, seen?}`, an operation of Opus's `file` family: `read`, on the `turn` plane alone, `turn_card: none` |
| What may be looked at | PNG, JPEG, or WebP of at most 128 KiB and 2,048 pixels an edge, decided from its header. The home decodes nothing |
| The answer | `{revision, blob, media_type, size, width, height}`. The athanor and all the file drew on join the turn's `read_scopes` before it is given |
| What the turn keeps | A reference: path, revision, and hash. Never the bytes. At most one picture a result, and only the newest of a turn is sent; an older one is named in words |
| What fits | 128 KiB is 174,764 characters of base64, so a picture leaves about 85 KiB of the 262,144 bytes that `run.start` takes for the words, the tools, and what was said. It counts toward that limit like everything else: what was said longest ago is left out first, and if the rest still has no room, the picture is, and the result says so |
| What the model is sent | The result as text, then a user message with the home's words naming that call and one `prima::model::Block::Image`. A program brain gets the same two in its `BrainPost`: a `BrainBlock::Text`, then a `BrainBlock::File { media_type, bytes }`, which the brain wire writes as its `image` block. Both are held to the same 128 KiB |
| A model that takes no pictures | One whose `media_types` lack the picture's kind is told so in the result. The loop goes on by `measures` and `checks`, and the turn says that it did not see the result |
| A picture gone since | The result says so. Nothing else is shown in its place |

### 4.13 Sculta

[Sculta](https://github.com/wrong-nebula/sculta) is a headless solid modeller: a short declarative script in, geometry out. It suits measured parts and is one generator among many.

- **It is never part of CYFR.** Its licence is GPL-3.0-or-later. It is linked into neither `cyfrd`, `cyfr-runner`, nor any client, and no release image or seed carries it. A person pulls an entry that contains it, and whoever publishes that entry carries its licence terms.
- **It runs on Locus alone**, as an offline generator. Its scripts are written by models, and geometry kernels fail badly on bad input. The run's limits contain both.
- **Its adapter is a small reagent.** Sculta's engine is a WebAssembly module with no imports. The entry is a component of the `cyfr:host` world that carries that module inside: it exports `generator#make`, gives the engine the script with the parameters bound, and writes what comes back through `storage`.
- **It writes what the loop needs:** `.glb`, `.step`, `.stl`, and a PNG from its own software renderer. It exports no skeletons, morph targets, or animation, so characters come from elsewhere.

**How its faces become `pick.surface`.** As of Sculta 0.5.1:

| Where in the `.glb` | Shape | Use |
|---|---|---|
| `meshes[i].extras.sculta_surfaces` | A list of faces, each with `k`: `plane`, `cyl`, `cone`, `sphere`, or `torus`, placed in the mesh's own metres | `surface.form`, and the highlight |
| `meshes[i].primitives[j].extras.sculta_tri_surfaces` | Runs of `[count, code]` over the triangles in order. The size of `code` is a place in the list from 1; its sign is the facing; 0 is untagged | The hit triangle's run gives `surface.index` |

**Tags are whole or they are nothing.** The inspector takes a file's tags only if every list has at most 65,535 faces of the five forms, every count is at least 1, every code is within its list, and each primitive's counts add up to its triangles. Otherwise the asset is accepted with `surfaces: false`, and neither the home nor a screen reads any tag of it. An asset without tags still picks by part, point, and normal.

**Axes.** Sculta works Z-up in the script's own unit. Its export writes `(x, y, z)` as `(x, z, −y)`, scaled to metres. A picked `point` `(X, Y, Z)` is therefore `(X, −Z, Y)` in the script, divided back into its unit.

**Digests do not compare across builds.** The same script can differ in its last bit between Sculta's native and WebAssembly builds. A blob's hash identifies bytes and never proves that two results are the same design.

## 5. Security rules

### 5.1 Rules

- **Effects require a witness.** Every operation takes `Admitted<Op>`. Rows open only through `open`, which gives an `AthanorTx` or a `SharedTx`, never by a bare ID.
- **A turn acts where it was asked, and nowhere else.** Its place is read under its live fence in the same transaction as the rows (§4.5).
- **A seat is read where it counts.** Every read, write, act, tell, and asset piece in a shared thread reads the live seat in its own transaction or snapshot. Administrators have no way in.
- **A turn's write into a shared thread needs `Cleared<'x>`** from its own transaction, for exactly the batch being written, and a person is asked only about what the card shows in full.
- **Sources only accumulate.** No edit, undo, or trim takes a scope off a value that is still there.
- **The document is inert.** No kind has code, a shader, an expression, an address that is fetched, or the name of an operation. A link in text is text; following one is the host's, after a person's own click.
- **No kind asks for a secret, and none looks like authority to the home.** Pressing anything on a canvas can only make a `canvas.act`. `system.settle` takes a card's ID, which no node holds.
- **Who drew it is never in the drawing.** `by` comes from the admitted caller. Prism shows it, and who will read an answer, outside anything a node draws.
- **Untrusted bytes are parsed, never run.** The inspector refuses what it cannot bound, and `cyfrd` holds no decoder of pictures, textures, or geometry.
- **Outsiders get `not_found`**, the same for a thread, a node, an asset, and a blob.
- **A refusal tells a turn nothing it did not write itself but what §4.6 names:** of a file it brings, that an asset has a name already or is of another kind, that a revision to undo is somebody else's, and that a bound is passed, a row is new or a change says nothing. All of it comes with the sources of what it may have been found in. A revision is refused too that the canvas has not reached, which says how far it has come and comes with all of its sources, or that is past what is kept to undo. Whatever depends on what is drawn otherwise is an answer, and carries its own sources.
- **Nothing is logged of a canvas** but IDs, counts, sizes, and refusal classes.

**The one unrecorded disclosure.** `canvas.tell` shows other people where someone is looking, and no decision record says that it did. It is `read` in the catalog because it changes no state, and that word says nothing of who learns what. It is allowed because it is a person's own live act, among people seated with them, of positions alone, and gone when their screen is. No other operation shows anything to others unrecorded, and this one stays off the `turn` and `run` planes.

`trybuild` compile-fail cases: calling `apply` or `act` without `Admitted<Op>`; opening a shared canvas with an `AthanorTx`; calling `commit_shared` with a `Cleared` from another transaction, or with none; building a `Checked`, a `Passage`, an `Opened`, or a `ByHand` outside its module; handing raw operations to either `commit` function.

### 5.2 Stated limits

1. **A canvas can draw a look-alike.** A board or a scene can picture a card pixel for pixel. No rule on content prevents that. It authorizes nothing, and Prism keeps cards outside the canvas's region ([prism.md](prism.md)).
2. **A card names a file; it does not show what the file looks like.** Every word, number, and coordinate of a batch is on its `aloud` card. A picture or a model is there by path, hash, size, and the names inside it. What its pixels or its shape say, the person sees by opening their own file before they answer.
3. **What was read stays read.** A person who loses their seat gets no further piece or change. What their device already holds is theirs.
4. **People can write anything.** A form can ask for a password in plain words. No field masks it, every answer is attributed and visible to all who can read the thread, and Prism says so beside the form.
5. **Presence is seen by everyone seated**, live and without a record. Closing the canvas is the way out of it; a followed view is shared only by choice.
6. **A decoder can be wrong.** The inspector proves structure and size, not that a browser's picture or texture decoder is free of flaws.

### 5.3 Threats

| Threat | Defence | Verified by |
|---|---|---|
| A prompt injection draws a fake card | Drawing carries no authority; a press is a `canvas.act`; the trusted surface is elsewhere | Rule tests; `web/prism/test/isolation.mjs` and `web/prism/test/proof.mjs` (browser host); Prism's `trusted-path-proof` *(Not built yet)* |
| A turn acts in, or reads an old answer from, another thread its person sits in | Its place, read under its fence in the transaction, for a first call and a repeat alike | The destination cases of §6 |
| A button's label hides what it does | A button has nothing but its label, and `seen` is a digest of all the person was shown | `canvas_ops.json` |
| A model reaches out through a drawing | No address is fetched; assets are inspected copies; no `uri` in glTF | Inspector tests |
| A model shows a shared thread what it read privately | `Flow::clear` in the committing transaction; a card that shows all of it; no turn path to presence | Compile-fail cases; disclosure tests; `shared-thread-proof` |
| An unrelated edit washes a value's sources off, or a refusal tells it without them | The union of §4.6; refusals of fixed words | Provenance properties |
| A huge or crafted model exhausts a device or the home | Bounds on every count and sum before commit; one piece read for one piece asked | Inspector property tests; read tests |
| A flood of edits or cursors exhausts the home | Batch and document bounds, the Gate's write count, one item per revision, presence limits | Bound tests |
| A stale run replaces newer work | `made_from` equal to `source` in the commit | `canvas_ops.json` |
| A removed member keeps drawing, watching, or fetching | The seat, read every time; the grant's end; a kept copy that is given out only under a live stream or a fresh yes | Seat race tests; the authority plane |

## 6. Testing and speed budget

| Level | What | Budget | Command |
|---|---|---|---|
| Rules | Every kind's needs and bounds, what a batch touches, who wins, undo, layout, `face` and `source`, sources, disclosure, pointing, the asset inspector (pure) | under 1 s | `cargo test -p canvas --lib` |
| Crate | Handlers on `arca::testkit`, `sanctum::testing`, and `opus::testkit` (cases below) | under 10 s | `cargo test -p canvas` |
| Compile-fail | The cases of §5.1 | in the crate's budget | `cargo test -p canvas --test compile_fail` |
| Conformance | Catalog examples of the `canvas` family, in-process | under 10 s, the single-family budget of [contracts.md](contracts.md) §6 | `cargo test -p canvas --test canvas canvas::conformance` |
| Vectors | `canvas_ops.json`, `canvas_scene.json`, `canvas_pointing.json`, `canvas_layout.json` (all four in `--lib`; non-fixture `canvas_ops.json` cases also replayed against handlers in `canvas::double`) | in the rules and crate runs | `cargo test -p canvas --lib`; `cargo test -p canvas --test canvas canvas::double` |
| Real stack | `tests/slice-proof` (mounts `cyfrd`, `cyfr-teller`, and Prism of the home's image, and Locus, into `node:22-slim` containers; in Chrome on one person's own thread, Aqua draws a canvas form, the person submits `canvas.act`, Aqua wakes with the answer, and the recorded answer persists across restart); shared-canvas real-stack coverage (two seated people and an Aqua on one canvas, a generated model, a pick, and mid-run seat removal) is *(Not built yet)* | CI | Post-merge `full.yml` (and pre-merge Fortress when `slice-proof` paths change) |

**Cases the crate suite holds**, each with a control that succeeds:

- **Destination.** A turn names its own thread, the one beside it, another own thread, another shared thread its person sits in, and one beside a turn that was asked beside none. A turn that ended, a step that was taken over, and a seat lost between admission and commit. Each for `canvas.read` and `canvas.apply`, and for a repeat of `canvas.apply`: by the same turn, by another turn of the same person asked elsewhere, after the turn ended, and after the seat was lost.
- **Answers.** A repeat of an `applied`, a `changed`, and an `asked` call, after their history was trimmed. A process ended between the commit and the Gate's ending, answered `uncertain` with the batch drawn once. A key used again after its 30 days, with either row gone first. A second call after a yes. A card answered for a batch, a file, a member, or a turn that is another by then.
- **Consequences.** A parameter taken out under a newer slider, an asset replaced under a newer override and a newer `Hold`, a container removed with a newer or locked node deep inside, and an undone `add` that something was tied to since: each by a hand and by a turn.
- **Refusals.** Every refusal of a canvas whose nodes hold marked text, with none of it in any, and `asked` leaving its sources in the turn after a no.
- **Told.** A wake taken after its control was removed and its history trimmed; one parked and resolved; one repeated.
- **Purge.** A purge of more rows than one batch; one that is parked, with `sanctum.purge` waiting; an author's athanor erased while their nodes and assets stand in a shared thread.
- **Presence.** A screen of another session, one after its stream ended, and one after its seat did. 64 screens at their largest as a stream opens, with one moving and one leaving before `done`.
- **Pages.** For a turn, a model with a full recipe and as many textures as it may name; a node at the bound and one past it.
- **Assets.** A blob of another thread, a released one, a `from` that is no piece, and a piece whose bytes changed on the disk. A whole 20 MB asset reads 20 MB.

**Properties**, each over generated batches:

- Applying a batch and undoing it, with nothing between, gives back the same document.
- Any interleaving, repetition, and delay of read pages and change items ends at the home's document.
- No accepted sequence leaves a bound passed, a container cycle, an alignment cycle, or a name that names nothing.
- A turn's batch never replaces or removes anything newer than its `base`.
- No sequence takes a scope off a node that is still there, and no answer to a turn names a node whose sources it did not add.
- What a disclosure shows, read back, is the batch.
- Layout is total and ends in its four passes, and the same input gives the same rectangles.
- The inspector never panics or allocates past its bounds, on arbitrary bytes and on valid files with bytes changed.
- No answer passes the size of §3.7, at any bound of §4.4, and every page but the last names a node.
- A pick resolves the same before and after all history is trimmed.

**Speed** (**Default**), asserted at the bounds of §4.4 by ignored optimized tests—`CARGO_PROFILE_TEST_OPT_LEVEL=3 cargo test -p canvas --test canvas bounds -- --ignored --nocapture` for the batch, read, asset-piece, and propagation budgets, `CARGO_PROFILE_TEST_OPT_LEVEL=3 cargo test -p canvas --lib -- --ignored --nocapture a_full_file` for 20 MB model inspection, and `CARGO_PROFILE_TEST_OPT_LEVEL=3 cargo test -p canvas --lib speed -- --ignored --nocapture` for pure scene batch/undo/layout speed:

| Step | Budget |
|---|---|
| The transaction of a full batch on a full canvas | under 100 ms, of the 2 s Arca gives a transaction, each of whose statements has 250 ms ([arca.md](arca.md) §4.2) |
| One page of `canvas.read`; one asset piece | under 20 ms; under 5 ms |
| Inspecting a 20 MB asset, off the writer thread | under 300 ms |
| From commit to another reader's change item, on one machine | under 50 ms |

No Canvas test needs Locus, a browser, or a GPU.

## 7. Test doubles and integration contracts

**What Canvas publishes:**

| Published | For | What it gives |
|---|---|---|
| `contracts/catalog/canvas.yaml` | Everyone | The generated client and types; `contracts::stub-home` answers every canvas operation |
| `canvas_scene.json` | Rust, TypeScript | One page with a node of every kind and its assets; change items, late pages, and what the reader has after each; presence |
| `canvas_ops.json` | Rust, TypeScript | A document, a batch, a writer, and the result: applied, `changed`, or refused, with the nodes that follow. Both columns of §4.5, undo, keyed lists, `face`, `source`, and `made_from` |
| `canvas_pointing.json` | Rust, TypeScript | Parts of a glTF file with repeated, empty, and misleading names; `surface` from whole and broken tags; each outcome of §4.10 |
| `canvas_bounds.json` | Rust, TypeScript | The bounds of a file, of a scene and of a canvas that both ends say, and the width of a stroke that names none |
| `canvas_layout.json` | Rust, TypeScript | A document and every node's rectangle. The home works them out; Prism asserts that it draws them |
| `canvas::testkit::FakeCanvas` | Aqua, `cyfrd` | The real `scene` rules over memory, behind the handler trait: read, apply, and act with no store, a scripted second writer, and a scripted `asked` |
| `tests/fixtures/canvas_assets/` | Every suite, as files: Rust and TypeScript read them by path, and no crate depends on another for them | Small valid `.glb`, `.vrm`, and `.ktx2` files, one broken file for each refusal, one that keeps and one that breaks each rule that two readers could take otherwise, and `index.json` with the verdict and facts of each |

**What Canvas takes from its neighbours, and what stands in for each in its tests:**

| From | Contract | Double |
|---|---|---|
| Sanctum | The Gate, `Admitted::acts_in` and `Repeat::acts_in`, seats, `Flow::clear`, and cards that refuse what they cannot show | `sanctum::testing` (`AllowGate`, `RefuseGate`, `lines(script)`), with a scripted place |
| Arca | Scoped transactions, the outbox, `Blobs::stage` and `Blobs::piece` | Arca's in-memory home |
| Opus | `Files::at` (§3.4) | `opus::testkit` |
| Aqua | `OwnThreads` | A map of threads in `canvas::testkit` |

**What Aqua provides:**

- **`message.send` takes `pointing?: Pointing`**, from a person and never from a channel. It is of the thread the message names, is stored with the message, comes back in `thread.events`, and reaches the brain as data beside the words. A message sent `aside` points at the shared thread's canvas, which its turn reads with `beside: true`.
- **`aqua::ports::Fences` answers `place`** from the row that holds a turn's fence.
- **`TurnEvent::CardRaised` carries `read`**, and the core joins it to `read_scopes` before it waits.
- **A brain's form of `canvas.read` and `canvas.apply`** has `beside` in place of `thread`.
- **`aqua.wake` consumes `canvas.acted`**, and a tool result can carry the reference of a picture (§4.12).

**These are stable for every reader:** the names and shapes of §3.2, §3.3, and §3.7; `Pointing` and the identity of a part; the units of §4.1; the sizes of §4.3; the extensions of §4.11; and the four vectors.
