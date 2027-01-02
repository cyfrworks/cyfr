# Prima: shared types and pure rules

> **Path:** `crates/prima` · **Layer:** Layer 0 · **Language:** Rust (library in `cyfrd`, `cyfr-teller`, and Prism's native host) · **CI lane:** Kernel fortress
>
> **Related:** [README](../README.md) · [Architecture](../ARCHITECTURE.md) §2.2 · [Security](../SECURITY.md) · [Verification](../VERIFICATION.md) · [Contracts](contracts.md) · [Canvas](canvas.md) · [Prism](prism.md)

## 1. Purpose and non-goals

Prima holds the shared types, grammars, codecs, and pure functions that multiple crates must interpret identically. Code belongs here only when divergence between two crates would introduce a bug; anything used by a single crate stays in that crate.

**Owns**

- Strongly typed IDs, `Actor`, the `Operation` and `Stream` traits, and the closed `Refusal` taxonomy.
- `Secret<T>` and constant-time comparison helpers.
- Canonical JSON (RFC 8785), base64 and digest rules, and strict JSON wire parsing rules.
- The network address policy, destination grammar, placement grammar, and egress rules.
- Signing domains, MAC and seal codecs, and wire types for the Locus, Teller, device, and link protocols.
- `Pointing`: what a person picked out on a canvas, as a message carries it.
- Entry-reference, version-ordering, and path-safety grammars.
- The types of how much may be held at once and how deep calls may nest.

**Never owns**

- I/O of any kind: no filesystem, sockets, clocks, environment variables, randomness, or async tasks.
- Product policy. Rules that evolve with product behavior belong to their owning domain crate.
- Domain-local types that other crates only reference by ID.
- Convenience utilities. Being useful in two places is not enough; being wrong if two places disagree is the bar.

## 2. Layer, language, binary, and dependency rules

Prima sits at the base of the Rust workspace and allows no I/O or upward dependencies:

| Property | Value |
|---|---|
| Path | `crates/prima` |
| Layer | Layer 0 |
| Language | Rust |
| Linked into | `cyfrd`, `cyfr-teller`, `cyfr-runner`, and Prism's native host through `prism-host` |
| Allowed dependencies | `serde`, `serde_json`, `sha2`, `sha1` (for a WebSocket's opening alone, by the feature `websocket`, which `emissary` and `prism-host` turn on and the teller does not), `hmac`, `aes-gcm`, `base64`, `zeroize`, `subtle`, `ipnet`, `uuid` (parsing and formatting only) |
| Forbidden dependencies | Any workspace crate, `tokio`, `std::fs`, `std::net` sockets, `std::env`, `std::time::{SystemTime, Instant}`, `getrandom`, `tracing` |
| Unsafe code | `#![forbid(unsafe_code)]` |
| Enforcement | `clippy.toml` disallowed types and methods; workspace manifest check |

Any function requiring the current time or randomness accepts it explicitly as an argument.

**Keeping Prima small.** Because every Rust crate depends on Prima, editing it forces a full workspace rebuild. Three rules keep churn low:

1. **Generated operation types do not live here.** They are generated directly into their owning crate ([contracts.md](contracts.md) §4.2); Prima holds only the traits they implement. Editing an Aqua operation touches nothing in Prima.
2. **No generics that force callers to monomorphize.** Codecs accept and return concrete types so downstream crates do not duplicate compiled code.
3. **Foundation change cadence.** Every edit to Prima runs the kernel fortress lane, the runner's suite, and the tests of `apps/prism/`'s own workspace, and should happen a few times a month, not daily.

## 3. Public contracts and owned state

Prima owns no runtime state, no database tables, and no events.

### 3.1 Identity and calls

Core identifiers, tenancy scopes, actors, and catalog traits:

```rust
/// Printable, ordered, unforgeable-by-accident ids: a prefix and a UUIDv7.
pub struct PersonId(Id); pub struct AthanorId(Id); pub struct SharedThreadId(Id); pub struct ThreadId(Id);
pub struct RunId(Id); pub struct TurnId(Id); pub struct EntryId(Id); pub struct CardId(Id); /* … */
// No conversion between them, and none from String except `parse`.

/// Where a tenant row lives, and what a turn has read from. Never both, and there is no third kind.
pub enum ScopeId { Athanor(AthanorId), Shared(SharedThreadId) }
pub struct ScopeSet(BTreeSet<ScopeId>);   // `read_scopes`; it only grows

pub struct HomeId([u8; 16]);              // the 16 characters the Locus wires carry
pub struct Activation(Id);
pub struct Generation(NonZeroU64);

pub enum Actor {                          // who a record says acted; never a right
    Person(PersonId), Standing { id: StandingId, person: PersonId },
    Run { id: RunId, principal: PersonId }, Turn { id: TurnId, person: PersonId },
    Home,
}

pub enum Plane { External, Run, Turn }

pub trait Bounded {
    fn check(&self) -> Result<(), OutOfBounds>;
}

pub trait Operation: Send + Sync + 'static {
    const NAME: OpName; const DECL: &'static OpDecl;
    type Args: DeserializeOwned + Bounded + Send; type Answer: Serialize + Send;
}
pub trait Stream: Send + Sync + 'static {
    const NAME: StreamName; const DECL: &'static StreamDecl;
    type Subject: DeserializeOwned + Bounded + Send; type Item: Serialize + Send;
}
/// Pre-gate admission entries matching `contracts/admission.json`.
pub enum AdmissionEntry { /* closed set pinned to contracts/admission.json */ }
```

Runtime-agnostic task spawning and object-safe async futures (`prima::task`):

```rust
// prima::task: what a crate needs to start work, and to be called through `dyn`, without a runtime.
pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;
pub type Computing = Box<dyn FnOnce() + Send>;

pub trait Tasks: Send + Sync {
    /// Finishes even if nobody waits for it.
    fn effect(&self, name: &'static str, work: BoxFuture<'static, ()>);
    /// Runs blocking CPU work on a bounded pool without stalling async workers.
    fn computes(&self, name: &'static str, work: Computing);
    /// Lives until its token is cancelled, under the policy its scope gives it.
    fn run(&self, name: &'static str, work: Box<dyn Fn(Token) -> BoxFuture<'static, Exit> + Send + Sync>);
}
```

Listener-origin attestation (`prima::ingress`):

```rust
// prima::ingress: which listener a connection came in by. A fact, shared; saying it is one crate's.
pub enum Ingress { Loopback, Proxy, Tunnel, HomeSocket }
pub struct AcceptedIngress<C> { /* private: the ingress, the peer, and C, a connection Prima knows nothing of */ }
impl<C> AcceptedIngress<C> {
    pub fn ingress(&self) -> Ingress;
    pub fn peer(&self) -> &Peer;
    pub fn into_connection(self) -> C;
    pub fn seal(ingress: Ingress, peer: Peer, connection: C) -> Self;   // cyfrd's listeners alone
}
```

Any crate may read an `Ingress`, but only `cyfrd`'s `listen.rs` may call `AcceptedIngress::seal`—enforced by the same structural check that restricts `expose_secret` to allowlisted files ([VERIFICATION.md](../VERIFICATION.md) §5). Defining this type in Prima rather than `cyfrd` lets Emissary accept listener-tagged connections without an upward dependency.

Every `dyn`-dispatched port trait with asynchronous methods—`ChatBridge`, `BuildRunner`, `Handlers`, and `DirectoryTransport`—returns `BoxFuture`. An `async fn` in those traits does not compile for `dyn` trait objects.

### 3.2 Refusals

All cross-module and wire-boundary errors map to a single closed `Refusal` structure:

```rust
pub struct Refusal { pub class: Class, pub reason: Reason, pub message: Cow<'static, str>, pub stage: Stage }

pub enum Class {
    Unauthenticated, Forbidden, ConfirmationRequired, SetupRequired, InvalidArgument, NotFound,
    Conflict, Stale, RateLimited, NotOwner, Unavailable, Corrupt, Timeout, Cancelled, Uncertain, Internal,
}
```

- The `Class` enum is closed. Adding a variant affects every surface and is a contract change.
- `Class` alone determines the HTTP status code, MCP error code, and guest `types.error` variant via three total functions pinned to `guest_error.json` and `mcp_wire.json`.
- `message` is a human-readable sentence for end users. It never includes a type name, filesystem path, or debug representation.
- `Uncertain` is never converted into a failure or a success by any layer above the one that raised it.
- `Class::is_trouble` names the classes that are trouble of the home's own, which may pass. A refusal of one of them that was made before the call's owner had it says nothing of what became of the call (`GateRejection::says_nothing`), and the call can be made again under its key. The home and the native host both go by that one rule.
- Step-up confirmation replies carry the raised `CardId` in a typed Gate/wire confirmation envelope alongside `Class::ConfirmationRequired` ([sanctum.md](sanctum.md) §4.10), preserving the closed 16-variant `Class` enum.

### 3.3 Secrets

Sensitive values are boxed and zeroized on drop so accidental formatting, serialization, or stack copying is impossible:

```rust
pub struct Secret<T: Zeroize>(Box<T>);
impl<T: Zeroize> Secret<T> {
    pub fn new(value: T) -> Self;
    pub fn expose_secret(&self) -> &T;            // lint-allowed only in listed files
    pub fn eq_ct(&self, other: &Self) -> bool where T: AsRef<[u8]>;
}
impl<T: Zeroize> Drop for Secret<T> { /* zeroize */ }
// Not Clone, Copy, Debug, Display, Serialize, Hash, PartialEq, Deref or AsRef.
// Deserialize only through `secret::from_wire`, which reads into the box and zeroes the source.
```

Heap allocation (`Box<T>`) keeps secret bytes at a single memory address so moving a `Secret` leaves no stale copies behind.

### 3.4 Limits

Two limits that are read in more than one place have a type each, and neither converts to the other:

| Type | Meaning | Zero | Absent |
|---|---|---|---|
| `CapacityCeiling` | Concurrent usage limit for a person or home | Nothing may start | Explicitly unlimited |
| `DepthCap` | Maximum call-chain nesting depth | No child calls permitted | Not representable |

### 3.5 Pointing

What a person picks out on a canvas travels with their words. `message.send` carries it, Aqua's core reads it, and Canvas resolves it, so its shape is one type here:

```rust
// prima::canvas. Every number is an integer: board units, micrometres in a scene, millionths for a direction.
pub struct Pointing {
    pub revision: Revision,             // the canvas revision on the screen
    pub nodes: Vec<NodeId>,             // at most 32, the one last picked first
    pub spot: Option<Point>,            // a place on the board
    pub row: Option<Key>,               // a row of the first node, when it is a table
    pub pick: Option<Pick>,             // a place on the first node, when it is in a scene
}
pub struct Pick {
    pub asset: Option<Digest>,          // of a model: its asset's bytes
    pub geometry: Option<Digest>,       // of a `solid` or `voxels`: its `NodeView.geometry`
    pub node_index: Option<u32>,        // the part, by its place among the file's nodes
    pub part_name: Option<PartName>,    // for people and models to read; it identifies nothing
    pub surface: Option<Surface>,
    pub world: Option<Vector>,          // only where a ray met it
    pub point: Option<Vector>, pub normal: Option<Direction>,
}
pub struct Surface { pub index: NonZeroU16, pub form: SurfaceForm }   // Plane | Cylinder | Cone | Sphere | Torus
```

Prima reads it and holds it to its bounds, and nothing more. Whether a node is still there, and how much of a pick still holds, is Canvas's to say ([canvas.md](canvas.md) §4.10).

### 3.6 The device protocol

`prima::device` is everything a home and a person's devices say to each other, as bytes. Sanctum is one end and `prism-host` the other, so both read one implementation, as `cyfrd` and `cyfr-teller` do with `prima::teller`:

| Submodule | Contents |
|---|---|
| `device::wire` | `cyfr-device/v1`, the device channel's messages. A home reads `FromDevice` and writes `FromHome`; each side reads no type of its own |
| `device::cert` | `cyfr-device-cert/v2`: a home's word that a device is let in, for one athanor and a short time |
| `device::proof` | `cyfr-device-proof/v1`: a `Challenge` that names its purpose, home, athanor, device, and key, and the `Proof` that answers that one alone |
| `device::unlock` | `session.unlock`, `session.lock`, and the one-use ticket, kept by its digest |
| `device::login` | The account directory a home names on `GET /login`, written by the home and read by the host without running the page |

- **Rules alone.** The time and every nonce are arguments. A key that signs is the caller's `Signer`, and a curve is checked by the caller's `identity::Verifier`, so Prima links no curve.
- **What only one end reads stays there.** Native sign-in on the account pages is `prism-host`'s ([prism.md](prism.md) §4.2). What a home keeps of a device is a row of Sanctum's.

### 3.7 Modules

Each submodule in `crates/prima` owns a focused pure domain and pins its wire grammar to its vector files:

| Module | Contents | Vectors |
|---|---|---|
| `json`, `jcs`, `digest`, `b64` | Strict JSON parsing, RFC 8785 canonical form, `sha256:<hex>` digests, and base64 | `wire_json.json` |
| `net` | Address classification, refusal list, credential, framing, and override header rosters, and what asks for a part of an answer or is one | `authority_wire.json` (egress), `host_api.json` (pins) |
| `dest` | `Destination` (hosts, scheme, port, methods, paths), `covers`, and `is_within` | — |
| `placement` | `Placement`: where in a request a credential goes, and whether a request fills that place itself | `placements.json` |
| `mac`, `seal` | HMAC-derived keys, AES-256-GCM envelopes, and wire headers | `worker_auth.json` |
| `locus::{stream, identity}` | The home's stream to its Locus: frames, hello, fencing, and the credit ledger both ends hold each other to; and the Loci a home takes for its own | `locus_stream.json`, `locus_homes.json` |
| `locus::{worker, host_api, authority, envelope, instance, pool}` | What the home, its Locus's runtime, and a runner read alike. The wires of builds and of the backends are Opus's alone ([opus.md](opus.md) §4.11) | `worker_api.json`, `host_api.json`, `authority_wire.json`, `instance_wire.json`, `locus_pool.json` |
| `locus::{recipient, attested}` | Who a disclosed value is sealed to: what the Locus signs for a key, and what the value is bound to | `host_api.json`, `locus_backends.json` |
| `teller` | Jobs, answers, refusals, `Binding`, and `Recipient` | `teller_wire.json` |
| `identity::directory` | What an account's directory answers whoever reads its log, put together from its pages as far as one goes (`Pages`, `limits`), or sends it an entry, and the registry beside it of whose a name is. A home and the native host both read them | `directory_wire.json`, `registry_wire.json` (`answers`) |
| `identity::registry` | What the registry is asked as somebody is new: the terms of the very service that was asked, and `cyfr-registry-request/v2` to accept them and to claim a name, each signed once and good for two minutes, with the registry's refusals by name, none of which an answer of 500 or above is. While the service has no terms, nobody can make an account | `registry_wire.json` (`requests`, `codes`, `envelopes`), `sign_up.json` |
| `identity::web_authn` | A passkey's assertion, and a passkey that was just made, each held to its challenge, origin, and relying party. What an attestation claims of its maker is not judged | `identity.json`, `sign_up.json` |
| `identity::recovery` | `cyfr-recovery-code/v1`: the account and the secret that one line spells, and the line for both | `recovery_code.json` |
| `identity`, `confirm` | Key logs, sign-in requests, and confirmation records. A passkey or the recovery code changes an account, which lists no other key ([SECURITY.md](../SECURITY.md) §2.1) | Identity group ([contracts.md](contracts.md) §4.4) |
| `device::{wire, hello, cert, proof, unlock, login}` | The device protocol (§3.6) | `device.json`, `device_cert.json`, `device_unlock.json`, `login_directory.json` |
| `device::whose` | How a home shows a device which one it is, asked at the start of each connection | `home_proof.json` |
| `device::came` | How a device came on one connection, which both sides sign, and how far the two read of each other | `home_proof.json`, `device.json`, `device_cert.json` |
| `websocket` | By the feature of its name. The client's half of a WebSocket, as bytes: a home's to a chat platform, and the native host's to a home | — |
| `canvas` | `Pointing` and the shapes inside it (§3.5) | `canvas_pointing.json` (shape and bounds; [Canvas](canvas.md) reads the outcomes) |
| `link` | The link's text, `cyfr-link-control/v1`, and the name a home's lasting key gives it | `link.json` |
| `entry` | `EntryRef`, version ordering, path safety, and how long a function's name is | `entry_refs.json` |
| `file` | What a person's files may be called: as they are stored, as a run reaches them, and as a manifest names them | — |
| `answer` | How much one answer holds: 31 KiB to a turn, inside the 32 KiB it keeps of a result, and 240 KiB to anybody else, inside one `/sync` frame. A list ends early, with `next`, before it passes that, and has one item at the least. What is still longer than a turn keeps is told it in short: whatever is long in a row or a head, a text, a list or an object, is left out and named with its size (`left_out`), and where the next page or piece begins stays | — |
| `model` | Chat grammar between Aqua and a model reagent | `model_chat.json` |
| `mask` | Masked forms of a secret and streaming matcher | `locus_backends.json` (masking sections) |
| `chat` | `ChatBridge`, `Inbound`, and `Outbound` shared by bridges and the gateway ([emissary.md](emissary.md) §4) | — |
| `ingress` | `Ingress` and `AcceptedIngress` ([cyfr-host.md](cyfr-host.md) §4.5) | — |
| `task` | `Tasks` for spawning work without depending on `cyfrd` ([cyfr-host.md](cyfr-host.md) §4.3); `BoxFuture` for async `dyn` ports | — |
| `picture` | Which kind a PNG, JPEG, or WebP is and how large, by its header | — |
| `piece` | The pieces that what is longer than one answer is handed out in, each measured as it is written out. One of a file, a log or a result fits a turn, whoever reads it | — |
| `words` | What somebody wrote, as it is shown beside words of the home's; counts, values, and times in words | `names.json` |
| `limits` | How much may be held at once, and how deep calls may nest (§3.4) | — |
| `flow` | `wider(read_scopes, shared_thread, seats)`: set arithmetic computing which sources some thread participant cannot open. `sanctum::Flow::clear` applies it in the committing transaction of what a turn writes ([sanctum.md](sanctum.md) §4.11) | — |

## 4. Core mechanics and invariants

### 4.1 Parsing is total

- Every parser accepts bytes or text and returns either a valid value or a typed error; no parser panics on any input.
- Every declared length, nesting depth, and element count is checked against its bound before allocation or traversal.
- JSON is read 128 levels deep, by Prima, the runner, and the keeper alike (`max_depth` of `wire_json.json`), and to a number of values, which each counts alike (`values`), since a value written in two bytes is held in up to about a hundred. `json::read` takes 1,048,576 of them, more than the largest canvas has; whoever reads what a guest, a program, or a tool server wrote names a smaller number to `read_within`.
- Records are closed: unknown fields are hard errors, never warnings.
- For every signed or hashed format, serializing a parsed value reproduces the exact input bytes.

### 4.2 Canonical JSON

Prima implements RFC 8785 (JCS) everywhere bytes are signed, hashed, or bound: confirmation records, manifests, and bindings. Integers outside the 53-bit exact IEEE 754 range and floats in `[2^53, 10^21)` (where IEEE 754 loses unit precision) are rejected as `Inexact` rather than rounded. Prism's kernel document and the account pages implement the same specification and validate against the same vectors.

### 4.3 The address policy

`net::judge(addr, scope) -> Verdict` is the single address-classification function called by Opus before DNS pinning and by Teller before connecting. `locus-guard` enforces its own network rules for program sessions and builds, proven by its own suites.

1. Always refused before any allow rule: unspecified, loopback, link-local, multicast, broadcast, documentation ranges, cloud metadata addresses, and the home's own network ranges.
2. IPv4-mapped, NAT64, and 6to4 addresses are unwrapped and judged by their embedded address.
3. Private and unique-local ranges pass only when the operator explicitly allowlisted that host.
4. All other addresses classify as public.

### 4.4 Destinations

- A host pattern is either an exact lowercase hostname or `*.` followed by a name of two or more DNS labels. Bare `*` is refused.
- Path prefixes match whole path segments. Paths containing encoded dots, separators, percent-escapes, or parameter delimiters are refused rather than normalized so upstream servers observe the exact validated path.
- `covers(request)` checks whether a request matches a destination. `is_within(other)` checks whether one destination is no wider than another; Teller's destination-narrowing rule is `is_within` and nothing else. A destination that names no path and one that names `/` cover every path, and to both checks they are one.
- `Destination::nowhere()` names no host and no method and covers nothing. A credential that is sent nowhere is bound to it.
- A placement (`prima::placement`) is the one place of a request that a credential goes in, written with `{}` for the credential: a header, `authorization: Bearer {}`; a member of the query, `?key={}`; or what the path begins with, `/bot{}`. A chat's token that goes in a header may be a member of a socket's first message too, which a pointer before the header names: `socket /d/token + authorization: Bot {}`. It is one text of at most 512 bytes with one spelling, so what a person reads, signs, and seals is the same. A header's name is in lower case and is none that frames or routes a request or asks for a part of an answer, nor `accept-encoding`, which Teller says itself. `is_filled` says whether a request already says something in that place, and is what Opus and Teller both ask.

### 4.5 Wire versions

- Every wire protocol declares its version in its first token. A reader returns `unknown_version` before inspecting any remaining fields.
- Because CYFR components ship together, each wire carries one active version at a time; version changes replace both sides in one pull request.

### 4.6 Edge cases

Strict type and parser rules reject ambiguous inputs rather than coercing them:

| Case | Rule |
|---|---|
| Two IDs of different kinds with identical text | Distinct Rust types; comparing them fails to compile |
| Duplicate key in a JSON object | Refused |
| Number written `1.0` where an integer is expected | Refused |
| Base64 with nonzero trailing bits or wrong alphabet | Refused |
| Mixed-case HTTP header name | Compared case-insensitively in lowercase, transmitted as given |
| Hostname with a trailing dot | Refused, never trimmed |

## 5. Security rules

Prima enforces six compile-time and unit-level security invariants:

1. Pure decision functions never use wildcard fallback arms. Every `match` on a closed enum names every variant, enforced by treating `clippy::wildcard_enum_match_arm` as an error.
2. Every MAC tag, digest, and token comparison uses `eq_ct`.
3. Every key-derivation label is unique, and every framed signing domain is a constant string unique to one protocol such that no framed signing domain is a prefix of another (preserving carried Locus wire bytes while testing both invariants separately).
4. Nonces are supplied by the caller; codecs never reuse or derive nonces internally.
5. `Debug` implementations on wire types carrying keys or bodies print only their byte lengths.
6. Prima never constructs authority witnesses: `Admitted`, `WriteTx`, and similar tokens belong strictly to the crates that can honor them.

## 6. Testing and speed budget

Because Prima performs no I/O, its entire verification suite executes locally with zero external setup:

| Check | Budget | Execution |
|---|---|---|
| `cargo test -p prima` | < 1 s for pure rules; < 10 s with all vector files | Zero external setup |
| Vectors | Included above | Each module consumes every section of its assigned files; any unread section fails the test so stale vectors cannot linger |
| Property tests | Included above | `wider` returns empty when every reader can open all sources and never drops an unreadable source; codec round trips; total non-panicking parsers; `is_within` partial order; `judge` consistency across address representations; streaming masking leaks no secret form across arbitrary chunk splits |
| Compile-fail tests | Included in crate budget | Formatting, cloning, serializing, or `==`-comparing a `Secret`; substituting one ID type for another (including `AthanorId` vs `SharedThreadId`) |
| Fuzz targets | Nightly | Every parser accepting external bytes |
| Cold `cargo build -p prima` | Tracked metric | Monitored continuously because every workspace crate waits on it |

**CI lane:** kernel fortress.

## 7. Test doubles and integration contracts

Prima is the foundational Rust crate that every other workspace crate compiles against:

- **Freeze order.** Core types—IDs, `Refusal`, `Secret`, `Operation`, and `Stream`—are the stable base every crate depends on; `teller`, `dest`, and `net` form the next ring, and protocol wire modules needed only by Opus, Sanctum, and Emissary stay isolated in independent submodules.
- **Vector-driven completion.** Each wire module is complete once it passes its vector file; no crate waits on its remote peer.
- **Post-freeze changes.** Adding new submodules is non-breaking, whereas modifying any type in §3.1–§3.3 is a workspace-wide contract change.
- **One dependent outside this workspace.** `prism-host` depends on Prima by path and on no other crate of the home ([prism.md](prism.md) §2), so Prima builds for every platform Prism ships on.
- **Cross-language sharing.** Go and TypeScript never import Prima; instead, all languages read the same vector files under `contracts/vectors/`.
