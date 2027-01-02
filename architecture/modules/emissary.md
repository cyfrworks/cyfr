# Emissary: the one communicator

> **Path:** `crates/emissary` (`crates/emissary/src/chat/` for the chat gateway) · **Layer:** L3 surface · **Language:** Rust · **CI lane:** `kernel-fortress.yml` (`crates/bridges/*` in `fast-product.yml`)
>
> **Related:** [README](../README.md) · [Architecture](../ARCHITECTURE.md) · [Security](../SECURITY.md) · [Verification](../VERIFICATION.md) · [Contracts](contracts.md) · [Sanctum](sanctum.md) · [Teller](teller.md) · [Opus](opus.md) · [Canvas](canvas.md) · [Prism](prism.md) · [cyfr-host](cyfr-host.md)

## 1. Purpose and non-goals

Emissary implements every protocol through which anything outside `cyfrd` reaches a home. Every incoming request executes through the same catalog operations.

**Owns**

- The HTTP/JSON API and the `/sync` WebSocket.
- Webhook transport, the OAuth callback, the device channel, and link control.
- Static serving of Prism's browser host: the kernel document, the kernel script, and the application bundle.
- The chat gateway: a single chat contract across all chat platforms.
- Framing, size bounds, rate limits, and backpressure across all of these protocols.

**Never owns**

- **Authorization or domain decisions**, beyond checking that a frame is well-formed and a body is within bounds. Every effect passes through Gate admission and the owning domain's handler.
- **Domain state.** Its tables hold how far each chat has come, and nothing anyone wrote (§3.3).
- **Credentials or MAC keys.** Teller verifies signatures and attaches credentials; Emissary passes raw bytes.
- **Listeners or TLS.** `cyfrd` binds sockets and hands over accepted connections ([cyfr-host.md](cyfr-host.md)).
- **Platform-specific bridge code.** Each chat platform lives in its own crate under `crates/bridges/`.
- **Any coupling to Aqua.** Emissary reaches Aqua just like any other domain—by operation and stream name.
- **Cards.** `sanctum::cards` alone spawns, stores, formats, and settles each card; surfaces only relay and render them.
- **A canvas route or canvas code.** The `canvas` family is served by name like every other; its assets travel over the HTTP door (§4.4).
- **Code for a native client.** The native host runs the application bundle embedded in its own signed binary ([prism.md](prism.md) §2).

## 2. Layer, language, binary, and dependency rules

Emissary sits in the L3 surface layer inside `cyfrd`, isolated from Aqua, Teller, and individual chat bridge crates:

| Property | Value |
|---|---|
| Layer | L3 surface |
| Language | Rust |
| Path | `crates/emissary`; chat gateway in `crates/emissary/src/chat/` |
| Binary | Linked into `cyfrd` |
| CI lane | `kernel-fortress.yml` (chat gateway included); `crates/bridges/*` run in `fast-product.yml` ([VERIFICATION.md](../VERIFICATION.md)) |
| May depend on | `opus`, `sanctum`, `arca`, `prima` |
| Must not depend on | **`aqua-core`**, **`aqua`**, **`aqua-memory`**, `canvas`, `compendium`, `cyfrd`, `teller`, `crates/bridges/*` |
| Posture | `#![forbid(unsafe_code)]` |

`cyfrd` builds the dispatch roster from the catalog with each domain's handlers type-erased behind it, and Emissary invokes them by name through `Gate::dispatch` so an Aqua or Canvas change never rebuilds Emissary. Entries reach it the same way: it calls nothing in Compendium. Each bridge depends on `prima` alone, and `cyfrd` passes the bridges to the gateway as `Box<dyn ChatBridge>`.

## 3. Public contracts and owned state

### 3.1 Entry

`cyfrd` constructs Emissary with its fixed ports and chat bridges ([cyfr-host.md](cyfr-host.md) §4.6), then drives it through three async entry points:

```rust
use prima::task::{BoxFuture, Tasks};   // BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>

use prima::{Ingress, AcceptedIngress};
// Ingress: the shared classification (Loopback, Proxy, Tunnel, HomeSocket). Emissary matches on it and never makes one.
// AcceptedIngress<C>: an accepted connection C with its ingress and peer. Sealed: only cyfr-host's accept loop
// can construct it (cyfr-host.md §4.5), so Emissary can read where a request came in and cannot claim it.

impl Emissary {
    pub fn new(
        sanctum: Arc<Sanctum>,
        opus: Arc<Opus>,
        bridges: Vec<Box<dyn ChatBridge>>,
        tasks: Arc<dyn Tasks>,
    ) -> Self;
    pub async fn serve<C: AsyncConn>(&self, accepted: AcceptedIngress<C>);
    pub async fn run_chat(&self);
    pub async fn drain(&self, deadline: Instant);
}
```

Emissary starts every task through `prima::task::Tasks` ([cyfr-host.md](cyfr-host.md) §4.3), never `cyfrd`'s `Scope`. Because `Emissary` is a concrete type, its async methods use plain `async fn`. Traits used behind `dyn` (`ChatBridge` and the sender inside `BridgeCx`) declare no `async fn`; each async method returns a `BoxFuture` to remain object-safe.

### 3.2 Route table

This table mirrors `contracts/admission.json` (the machine-checked SSOT) and [ARCHITECTURE.md](../ARCHITECTURE.md) §5.3 with each route's handler; an automated test compares them. Every route names one `AdmissionEntry` (the closed list evaluated before the Gate) or is one of the two doors whose messages each name an operation. Any route that is neither fails to compile:

| Route | Entry or door | Serves | Origin |
|---|---|---|---|
| `GET /`, `/login`, `/setup`, `/invite` | `ShellAssets` | The browser host's single kernel document; setup tokens and invitation codes stay in the URL fragment | — |
| `GET /_k/<hash>.js`, `/_app/<hash>/*` | `ShellAssets` | The kernel script and the application bundle: static, content-hashed, served immutable | — |
| `POST /auth/sign-in` | `SignIn` | Asks what to sign, with `borrowed` on a computer that isn't its person's ([sanctum.md](sanctum.md) §4.7), and then takes the account's signed answer; sets the session cookie | browser |
| `POST /auth/setup` | `Setup` | The same with the one-use setup token from `/setup#…` (the link printed by `apps/codex/cmd/lifecycle.go`) | browser |
| `POST /auth/invite` | `Invite` | The same with the one-use invitation code from `/invite#…` (the link the kernel shows as it is made, `web/prism/kernel/src/forms.ts`) | browser |
| `GET /auth/whose` | `HomeProof` | Which home this is (`home_proof.json`), which a device asks at the start of each connection (§4.9); kept by nobody on the way (`no-store`) | — |
| `POST /auth/device/complete` | `DeviceUnlock` | Redeems the device channel's one-use ticket (`device_unlock.json`) for a session, which the native host posts itself and keeps in process memory | browser |
| `GET /device/websocket` | `DeviceChannel` | `cyfr-device/v1`: the proof of a device that is let in, or a hello (§4.9) | machine |
| `GET`, `POST /auth/oauth/callback` | `OAuthCallback` | `GET`: the kernel document (no cookie read). `POST`: submits `{state, code}` for one pending grant, under the session that asked for it (§4.8) | `POST`: browser |
| `POST /hooks/<slug>` | `WebhookSignature` | Incoming webhook delivery, forwarded intact to Opus (§4.7) | machine |
| `GET`, `POST /chat/<platform>/<channel_id>` | `ChatSignature` | Push webhook for chat platforms (plus WhatsApp's `GET` verify-token challenge handshake); a bridge's outbound fetches fall under the same entry | machine |
| none of its own | `ChannelPairing` | Verified chat message from an unpaired sender: pairing code redemption, or one fixed reply | — |
| `GET /link/control`, and each peer; `Tunnel` ingress only | `LinkAdmit` | `cyfr-link-control/v1`, then per-request peer verification | machine |
| `GET /api/health`, `/api/health/ready` | `Health` | Liveness and readiness status | — |
| `GET /api/health/metrics`; `Loopback` ingress only | `Telemetry` | Counts and timings, with no names or content | — |
| `POST /api/v2/call/<tool>.<action>` | door | Single catalog operation over HTTP/JSON: the only door of an operation the catalog gives `door: http` (§4.4) | by credential |
| `GET /sync` | door | The single WebSocket (§4.2) | by credential |

**Origin validation follows two rules** ([SECURITY.md](../SECURITY.md) §8.1):

- **Browser requests.** Any request that reads or sets the session cookie must carry an `Origin` equal to this home's exact origin, or it is refused before any body is read. This applies to cookie-setting POST routes, every state-changing call using the session cookie, and the `/sync` upgrade. The native host is held to the same rule: it presents the home's exact `Origin` on `POST /auth/device/complete`, which gives it its session, and with that session on `POST /auth/oauth/callback`, the HTTP door, and `/sync` ([prism.md](prism.md) §4.1).
- **Machine requests.** Authenticated machine ingress requires no `Origin` header: external channel tokens (`channel.create`), signed webhooks, signed chat pushes, link control, and the device channel all omit it.
- **Machine requests carrying an `Origin`.** If an `Origin` header is present on `/api/v2/call`, `/sync`, or the device channel, it must match this home's exact origin or the request is refused. Only one credential is evaluated per request: when a bearer channel token is presented, any session cookie is ignored so neither lends the other its rights ([SECURITY.md](../SECURITY.md) §8.1).

Each door follows the credential presented: with a bearer token, the cookie is ignored. Sign-out is the `session.end` operation. It ends the session it is asked in and no other, and names it, so that one asked for again with another's cookie ends nothing; its response clears the cookie. What signs out another place, `session.revoke` and `session.revoke_others`, leaves the cookie it is asked with.

### 3.3 Owned tables

Emissary owns these `Home`-scoped tables for chat bridge transport state:

| Table | Scope | Holds |
|---|---|---|
| `emissary_bridge_cursors` | `Home` | Per channel standing: the thread followed, the place of the decision that let in the message which said so, and the stream `seq` last delivered outward; no message content |
| `emissary_bot_cursors` | `Home` | Per bot credential: the single platform queue offset (such as a Telegram update ID) shared by all standings carried by that bot so multiple chats on one bot never race for updates; no message content |
| `emissary_bridge_owed` | `Home` | What a chat is still owed of what it was told of, an item of its thread or a card: how many of its parts the platform took, and the digest of the whole; no message content |
| `emissary_bridge_sent` | `Home` | What became of each part that was sent, by the platform's own ID of it, for as long as the platform may still speak of it; no message content |
| `emissary_idle_stops` | `Home` | The key of each `/stop` that was refused or met no thread, for the seven days a platform may send it again; no message content |

Emissary deletes a chat's cursor row once its standing has ended for good, and a bot's once no chat goes by it. A paused chat keeps its row, so it goes on where it was once it is given back. But for those stops it stores no delivery IDs: webhook deduplication belongs to Opus (§4.7), and chat message deduplication belongs to the message's owner (§4.10). Sessions, keys, standings, and device certificates belong to Sanctum; webhook definitions belong to Opus.

### 3.4 Outbox records and signals

Emissary emits no outbox records and consumes none ([arca.md](arca.md) §4.4). `arca::Signal` notifies it when a stream head advances, and Emissary reads declared projections through the stream's grant rather than querying raw tables.

## 4. Core mechanics and invariants

### 4.1 One request path

Every incoming request flows through the same parsing, caller construction, and dispatch pipeline:

```
accepted connection (ingress tag)
  → parse within bounds
  → what was presented: session | external channel token | device certificate | signature | none
  → sanctum builds the Caller, or refuses
  → Gate::dispatch(caller, name, raw): decode by schema, admit, the owner's handler, encode by declaration
```

The ingress tag comes strictly from the listener that accepted the connection, and no header can change it. Self-hosted deployments use `HomeSocket` as the single canonical edge ingress.

**Who a client is** (`site::client`, `sanctum::Client`) is decided once, for every rate and every count of what one client holds, and for nothing else:

| Ingress | The client is |
|---|---|
| `HomeSocket`, `Proxy` | The last address in `X-Forwarded-For`, which the proxy or `cyfr-hostd` at the other end wrote itself. Where it wrote none that reads, whoever is at the other end of the connection: then everyone behind a proxy is one client |
| `Tunnel` | The peer's tunnel key, which `cyfr-link` names |
| `Loopback` | The address at the other end of the connection, whatever a header says |

**A proxy leads to none of the machine's own names.** The `Proxy` listener is also the one that a home in a container is published by on its own machine, at `localhost` and `127.0.0.1`, which are what says that somebody is there ([sanctum.md](sanctum.md), freshness). Whoever is comes with nothing between. So at one of a computer's own names `Site::reached` refuses a request on that listener as another host's where it carries `X-Forwarded-For` or `X-Forwarded-Proto`, whatever they say: a proxy passes on the `Host` that somebody elsewhere wrote.

**A proxy's own address is nobody's computer.** With an operator's proxy the home is published at two ports of its machine, both of which end at the `Proxy` listener: its own, which is the listener's, and another for that proxy (`access/home.go`, `published`). A proxy that passes on no `Host` writes where it goes to, as nginx does until it is told otherwise, and would bring everybody to `127.0.0.1` as if they sat there. So where the listener has a name that a proxy serves, one of the computer's own names by any port but the listener's is answered `host_unsaid` (`503`), whatever else is said. With no such name there it is answered by any port.

**A proxy says by which scheme a browser came,** once in `X-Forwarded-Proto`, as `http` or `https`. Of a WebSocket some say `ws` or `wss`, as Traefik does, which is the same. At the name it serves, the `Proxy` listener answers every request that does not say so with `scheme_unsaid` (`503`), and the home's log says each of the two once. One that sends neither header would bring whoever writes `localhost` with the home's own port there as if they sat at the machine, and nothing in such a request shows it. So a silent proxy serves nobody at its own name either, until whoever runs it has it speak (`README.md`, *Your own proxy*). What is left while one stands there silent is a stated limit ([SECURITY.md](../SECURITY.md) §1.3, 8).

An IPv4 address counts by itself, also when it is written as an IPv6 one, and an IPv6 address by the network of 64 bits it is in.

 HTTP calls, `/sync` `call` frames, and chat commands all enter the same dispatch roster, and every refusal returns a typed `Refusal`, never an empty response.

### 4.2 `/sync`

Each of Prism's trusted hosts keeps a single WebSocket with a home, and an external channel keeps its own (§4.6). It carries JSON text frames—each an object with a `t` discriminator—pinned by `sync_wire.json`:

| Direction | Frames |
|---|---|
| client → server | `hello {v, resume?}`, `sub {id, stream, args, cursor?, credit?}`, `unsub {id}`, `credit {id, n}`, `call {id, op, args, idem, confirmation?}`, `pong` |
| server → client | `ready {activation, session_id, session_expires, app, catalog, release}`, `ev {id, seq, data}`, `end {id, reason}`, `ret {id, ok \| refusal}` (`refusal.card` present if and only if `class == "confirmation_required"`), `revoke {reason}`, `ping` |

- **Opening.** With a cookie, the WebSocket upgrade requires the exact `Origin` (§3.2). The upgrade completes before session validation: without a valid session, the server responds with `revoke {reason: "no_session"}` and closes, allowing probes to distinguish a proxy that drops WebSocket upgrades from a missing session.
- **`ready`.** Reports the home's activation ID, the active `session_id` (so a host never replays pending calls or subscriptions across a different session on reconnect), the session's expiry, and `app` (the hash of the current application bundle). After a restart, a host observes a new activation and opens its streams again from the start; a newer `app` hash prompts the browser host to reload the application.
- **Catalog agreement.** Every `ready`, on a first connection and on every reconnect alike, also carries `catalog` and `release`, and both are required. `catalog` is the catalog digest that `contracts-gen` writes as one constant into `cyfrd`, both hosts, and the application: `sha256:` and 64 lowercase hexadecimal characters, pinned by `catalog_digest.json` ([contracts.md](contracts.md) §4.2). `release` is the home's version. A host checks the digest against its own before it sends anything else, and sends nothing to a home whose digest differs ([prism.md](prism.md) §4.4).
- **Lanes.** Lane `0` (`system`) carries the `system.cards` stream's `ev`, `revoke`, and `ret`; lane `1` (`interactive`) carries thread, run, and canvas change streams; lane `2` (`bulk`) carries canvas presence, lists, and memory. The writer always drains the lowest-numbered non-empty lane first. Each stream's lane is declared in the catalog.
- **Lane 0 is first in, first out.** A call's answer and a card wait in one line in the order they came, and a card has no priority in it (§4.11).
- **Credit applies to lanes 1 and 2 only.** On lanes 1 and 2, `sub` provides initial credit, `credit` adds more, and the server emits an `ev` only against outstanding credit for that `id`, queuing nothing past it. Lane 0 is exempt: `system.cards` opens without credit and delivers each item immediately, bounded by pending frame count instead (§4.11). A stream with credit is asked for its next item only once there is room for the largest frame among what waits to be written (§4.11), and that room is kept for it: an honest reader over a slow line is sent all it gave room for, and no item is written out and waits anywhere else. The application gives a stream 32 credit at a time.
- **Doors as declared.** A `call` naming an operation the catalog gives `door: http`, as `canvas.asset` does, is refused on `/sync` and never dispatched (§4.4).
- **Stream kinds.** A `journal` stream delivers facts with a monotonic `seq`. A `delta` or `bytes` stream (model tokens, terminal output) is bounded and coalesced or dropped under backpressure; the final content lives in a database row.
- **Cursor.** `sub` with a `cursor` replays a journal within its declared retention window. Outside that window, the server sends `end {reason: "gap"}`, and the client refetches via `call` before subscribing again.
- **Slow consumers.** A subscription stuck at zero credit past its replay window terminates with `gap`. A socket that has not taken the whole of a frame within 20 s is cut. Where what nobody gave credit for, as an answer or the end of a stream, finds no room among what waits (§4.11), the socket closes with 1013. In both cases the client resumes using its cursors.
- **Calls.** `idem` passes unchanged to the Gate, and Emissary stores no call table. What a client does about a lost `ret` goes by the operation's declared `replay` ([contracts.md](contracts.md) §3.2). A `safe` call is made again. A `keyed` call is made again with the same `idem` only within the 30-day idempotency retention window, where the Gate answers it as the first call was answered while its kept answer still stands; past that window—or when a kept owner answer has expired—prior execution cannot be excluded and the outcome stays `uncertain`. A `never` call is made a single time: its lost answer is reported as uncertain and it is never resent. One that its person signs for the Gate holds to once itself, so that a host may send it again: one that names no card is answered with the card, and one that was done with `already_answered` ([prism.md](prism.md) §4.4). A `keyed` call whose handler committed before `cyfrd` ended, and before the Gate wrote that the call ended, is answered `uncertain` when it is made again, and stays so: the caller reads the state the call would have changed and does not send it under a new key blind ([canvas.md](canvas.md) §4.5).
- **Revocation.** The Gate admits each `sub` once and returns a grant (`Subscription` carrying `Ends { revoked, at }`). Any standing, seat, or session sign-out ends affected subscriptions immediately with `end {reason: "revoked"}` before any further `ev` is sent, and Emissary closes quiet streams when `Ends.at` (session expiry) arrives. Ending a session sends `revoke` and closes the socket. **What is said is its reader's for as long as the right it was read by is.** An item keeps that right, with its end and its expiry, until it is out or dropped, whether or not its stream is still read or has more: once the right is over it is not written, and one that is being written has one second more to be taken. What is a socket's own to say, answers to its calls among it, goes by the right the socket is had by. The end of that drops all that waits, and leaves one second for these together: what is being written, the answer to the very `session.end` that ended it, the `revoke`, and the closing. A device's channel goes by the same rule, with its certificate's expiry. A frame cannot be broken off, so what is not taken by then goes with the connection, and the client comes back to what it still may read. An answer over HTTP is not held to this: it is the one that was asked for, and ends as every other does where nobody takes it (§4.11).
- **Liveness** (**Default**, matching [prism.md](prism.md) §4.4). The server sends `ping` every 5 s on an idle socket and closes the connection after three unanswered pings (15 s). A host reports the home `lost` after 10 s without any incoming frame, or at once when the socket closes; a connection that has brought nothing for 10 s is not live.

### 4.3 Cards

`system.cards` is a declared stream on lane 0 and the sole channel through which any surface learns of a card: a `Line`, `Ask`, `FreshConfirmation`, or `News` ([sanctum.md](sanctum.md) §4.10). A `Signal` wakes the stream and Emissary reads Sanctum's rows, wording included, without altering them. Both of Prism's hosts and every chat channel render the exact same item.

Each card goes exclusively to its target person. A `News` belongs solely to its subject—an administrator is sent their own ([sanctum.md](sanctum.md) §4.13) and nobody else's—and appears in Prism the next time that person signs in; one that tells of a device is not sent to that device.

Settlement is a declared Sanctum operation routed through the Gate—`system.settle {card, revision, verdict}`—where Sanctum enforces its table of which surfaces may issue which verdicts. `system.settle`, `system.cards`, `vault.intake`, `vault.put`, and `vault.authorize` are among the names the catalog marks `kernel_only`: only a trusted host's own code calls them, from a generated list embedded in each host, and a host refuses them from the application ([prism.md](prism.md) §3.1, §4.7).

### 4.4 The HTTP door and `door: http`

`POST /api/v2/call/<tool>.<action>` carries one catalog operation as HTTP/JSON, under the same parsing, caller construction, and dispatch as every other request (§4.1). The catalog decides which door an operation may use, and the generator writes that decision into Emissary and into both of Prism's hosts ([contracts.md](contracts.md) §3.2, §4.2):

| An operation that… | `/sync` `call` | HTTP door |
|---|---|---|
| declares no `door` | Accepted | Accepted |
| declares `door: http`, as `canvas.asset` does | Refused, and never dispatched | Accepted |

- **Assets travel over HTTP, never `/sync`.** A host reads each piece of a canvas asset with `POST /api/v2/call/canvas.asset`, under its session and the home's exact `Origin`. An answer holds one piece of at most 131,072 bytes as at most 174,764 characters of base64, inside one HTTP answer of under 176 KiB ([canvas.md](canvas.md) §4.11).
- **A call too large for one frame.** A host sends an operation's `call` over this door when its `/sync` frame would pass 256 KiB; the arguments are held to the HTTP body bound (§4.11).
- **Why assets stay off lane 0.** A call's answer waits on lane 0 ahead of any card that came after it (§4.2). Pieces read over HTTP never stand in that line.
- **No canvas route.** Emissary serves `canvas.asset` by name through the Gate like any other operation. The limits on pieces in flight, a host's and a home's, are specified in [canvas.md](canvas.md) §4.11.

### 4.5 Static serving

Emissary serves the browser host's two documents under one static policy each, verbatim, pinned by `contracts/vectors/frame_policy.json` and matching [prism.md](prism.md) §5.3. Sources written as paths expand to the home's origin with that path, because `'self'` has no meaning inside an opaque origin:

| Route | `Content-Security-Policy` |
|---|---|
| kernel document | `default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; frame-src 'self'; frame-ancestors 'none'; form-action 'none'; base-uri 'none'; require-trusted-types-for 'script'` |
| `/_app/<hash>/*` | `sandbox allow-scripts; default-src 'none'`; `script-src` its own `/_app/<hash>/` and `'wasm-unsafe-eval'`; `style-src` and `font-src` its own `/_app/<hash>/`; `img-src blob: data:`; `worker-src blob:`; `connect-src 'none'; frame-src 'none'; form-action 'none'; base-uri 'none'` |

- The kernel document also sends `Cross-Origin-Opener-Policy: same-origin` and `no-cache`, serving identical bytes to every caller. Its markup includes `data-account-directory` once, pinned by `login_directory.json`; the native host reads it from `GET /login` without running script.
- The kernel loads the application as `<iframe sandbox="allow-scripts">` with an empty `allow`, and the `sandbox` directive gives the application document an opaque origin even when navigated to directly: no cookies, no storage, and no same-origin access to the home.
- `/_k/` and `/_app/` responses are content-hashed and served immutable. `/_app/` allows cross-origin reads without credentials so the opaque origin can load its modules, and neither reads nor sets a cookie. Every static response includes `X-Content-Type-Options: nosniff` and `Referrer-Policy: no-referrer`.
- Emissary guarantees the headers. What each engine enforces beyond them is recorded in [prism.md](prism.md) §5.4.
- Any browser request marked as a frame navigation (`Sec-Fetch-Dest: iframe` or `frame`) to a route other than `/_app/` is rejected with 403 before reading a session, preventing same-site frame navigation cookies from opening anything ([prism.md](prism.md) §5.3; `tests/multi-home-smoke` enforces the same refusal).
- These routes serve browsers alone. A home supplies no code to a native client.

### 4.6 External channel tokens

External third-party bridges (such as custom chat relays) connect over `POST /api/v2/call/<name>` and `GET /sync` presenting an external channel token minted by `channel.create` (`Authorization: Bearer <token>`, SHA-256 hash stored only). Tokens are bounded strictly to the Aqua channel ceiling—never general API keys—and ignore any attached session cookie.

### 4.7 Webhooks

Opus alone owns delivery deduplication and receipt. Emissary handles only transport:

1. Read the raw body within the configured size bound; reject any body that is not valid UTF-8 text.
2. Call `opus::Webhooks::receive(raw_body, signature, delivery_id)`. Opus verifies the signature via Sanctum's `Custody` (executed by Teller), then commits the delivery ID and receipt in one transaction ([opus.md](opus.md)). A duplicate delivery finds its ID already stored and performs no action.
3. Return Opus's status: `401` for a failed signature, `200` for an accepted receipt or duplicate.

Only headers listed in `wit/host.wit` are forwarded; signature headers are never passed through.

### 4.8 OAuth callback

A provider grant returns by one protocol for both of Prism's hosts, pinned by `oauth_return.json` ([prism.md](prism.md) §4.8). The provider's registered redirect is this home's own `/auth/oauth/callback`, at an address that a browser opens ([sanctum.md](sanctum.md) §4.9), so a native client adds no redirect at any provider.

- **`state`** is `n.` for a native grant or `b.` for a browser one, followed by 32 random bytes as 43 characters of unpadded base64url: 45 characters, none of which a URL escapes. The home stores its hash, and it is good once; the pending grant is Sanctum's ([sanctum.md](sanctum.md)).
- **`GET /auth/oauth/callback`** serves the static kernel document and reads no cookie. The page clears its own address at once and reads nothing but the prefix of `state`. For `b.` it posts `{state, code}` itself, with the `SameSite=Strict` session cookie and exact `Origin`. For `n.` it shows one button, *Return to the CYFR app*, whose link is `works.cyfr.prism:/oauth?state=…&code=…` and carries nothing else; the native host that receives it posts `{state, code}` under its own session and the home's exact `Origin`.
- **`POST /auth/oauth/callback`** hands `{state, code}` and the posting session to Sanctum. Sanctum accepts them only when the posting session is the session that asked, the grant is pending and unexpired, and the `state` is unused; Teller then redeems the code with the PKCE verifier it kept ([teller.md](teller.md)). Anything else is refused, and the grant stays pending until it expires.
- Emissary stores nothing of a grant and never logs the `state` or the code.

### 4.9 Device channel and link control

- `GET /device/websocket` carries one `cyfr-device/v1` message per text frame, pinned by `device.json`, `device_cert.json`, and `device_unlock.json`; Prism's native host dials it ([prism.md](prism.md) §4.1), and its pure codecs live in `prima` ([prima.md](prima.md)). A device that is let in proves its key, to connect under the certificate it has or for a new one, which is what Prism's host asks for. One that has no certificate says hello with its public key, what it calls itself, its `holder_kind`, and any setup token or invitation code, and signs this home's challenge. One the home has let in before is `admitted` with a certificate, under which the same connection proceeds. Any other hears `waits`, with the words it shows meanwhile. It may ask for what a passkey signs to let it in (`let_in`, answered `let_in_request`) and say the passkey's answer (`let_in_answer`), and nothing else: then it is `admitted`, or refused with why, and says hello again. It waits a minute, and five from when it asked, or for as long as the link leaves it there, and is then told to come again (`try_again`), with what it brought. Over the channel the host calls `session.unlock` and redeems the one-use ticket at `POST /auth/device/complete` (§3.2). Sanctum judges every message, and as a device's last channel at an address closes, its sessions and open unlocks there end.
- **Which home it is** a device asks before it says anything: `GET /auth/whose` with what it drew and how far it reads. Sanctum answers by the key of this opening, which Teller vouched for ([sanctum.md](sanctum.md) §4.7). What a device signs then names the address, the installation it came by, as `cyfr-link` named it and not as the device says, and how far the two read of each other. How far a device reads is looked at before all else that its first message says (`FromDevice::opens`), known here or not: one that reads less than the home goes on with is told so and closed with `4426` (`too_old`).
- **How the home is reached** each device that is let in is told on its channel: as it comes, and again whenever that changes. So it comes by a domain that is new, and by a new link before the old one ends.
- `GET /link/control` is exposed on the `Tunnel` ingress alone. It negotiates `cyfr-link-control/v1` with `X-Cyfr-Link-Secret` and no `X-Cyfr-Link-Peer`, and is told how many connections the listener takes of the link service (§4.11); every other request on that ingress carries exactly one `X-Cyfr-Link-Peer`, which Sanctum admits or refuses. A request of a peer's is for the home's private name, which its lasting key gives, and for no other; link control is asked for at `cyfr-link.localhost`. Pinned by `link.json`.

### 4.10 Chat gateway

A paired channel belongs to one person and binds to their athanor as a Sanctum standing of kind `channel` ([sanctum.md](sanctum.md)). Messages arriving over it reach that person's own Aqua. Every platform bridge implements `prima::chat::ChatBridge`:

```rust
// prima::chat. Object-safe: no `async fn`, so `Box<dyn ChatBridge>` compiles.
pub trait ChatBridge: Send + Sync {
    fn platform(&self) -> Platform;
    fn transport(&self) -> Transport;                       // Poll | Socket | Webhook
    fn run<'a>(&'a self, cx: &'a BridgeCx, sink: InboundSink) -> BoxFuture<'a, Result<(), BridgeError>>;
    fn parse_push(&self, raw: &RawPush) -> Result<Vec<Pushed>, BridgeError>;
    fn reports_within(&self) -> Option<Duration>;           // how long it may still report a message lost
    fn send<'a>(&'a self, cx: &'a BridgeCx, out: Outbound, taken: usize) -> BoxFuture<'a, Result<Delivered, BridgeError>>;
}
```

`Inbound` carries a chat, user, message ID, and body; `Outbound` carries a chat and body. `Delivered` carries the platform's ID of every part it took, and why the rest did not go; `taken` is how many parts it has already. `Pushed` is an `Inbound`, or the ID of a message the platform took and what became of it. `BridgeCx` wraps an object-safe sender implemented by the gateway. All of these types live in `prima::chat` ([prima.md](prima.md)).

Emissary integrates four first-party chat platform bridges:

| Platform | Crate | Transport |
|---|---|---|
| Telegram | `bridge-telegram` | Long polling, outbound |
| Slack | `bridge-slack` | Socket Mode, outbound |
| Discord | `bridge-discord` | Gateway, outbound |
| WhatsApp Business Cloud | `bridge-whatsapp` | Webhook at `/chat/whatsapp/<channel_id>`: requires a public address or the optional stateless relay at `cyfr.run` over the link |

A bridge holds no credentials. It names the vault entry, and `BridgeCx` sends the request as an attach order through Sanctum's `Custody` to Teller, bound to the platform's address. The right to the token is asked for last, once the address was looked up, so that no lookup stands between it and the request. Because Discord's Gateway requires its token inside a WebSocket frame, it uses Teller's socket job ([teller.md](teller.md) §4.7). A socket is good for the right it was opened by, the bot's for Discord and the opener's for Slack: the right is asked for again before the token goes in, and whenever a credential or a channel changes, and the socket ends when that right has ended or is another, as after the token was entered again. Teller verifies push webhook signatures before the bridge parses the payload.

- **Pairing.** `channel.pair` (under a fresh confirmation) creates an unpaired standing and a one-use code valid for ten minutes (up to 5 tries). The person sends that code to the bot, and the gateway calls Sanctum's redeem endpoint with the platform, account, external user, chat, message ID, and code (`ChannelPairing`), committing the binding and redeeming message ID atomically so replaying the pairing update never starts an Aqua turn. Unpaired senders receive one fixed, rate-limited reply.
- **Inbound.** Bridge → `Inbound` → Sanctum resolves the standing's `Caller` → dispatches `/stop` or `message.send` to the channel's followed thread (today's Daily thread by default) via `Gate::dispatch`; `/new`, `/threads`, and `/crew` return a fixed reply directing the person to CYFR (matching the channel permission ceiling in `contracts/authority.json`). Both carry one key as `idem`, the hash of the platform, the bot, the chat and the platform's message ID, so that whoever answers them does each once, also where the chat was paired again since. A `/stop` that comes again says nothing in the chat and ends nothing that began after it, also where the chat is in another thread by then. Aqua writes one down whether or not anything went on. One that came before the chat had a thread, or was refused, Emissary notes itself (`emissary_idle_stops`), on a disk that is nearly full too, and takes the message only once that is written. The chat goes on in the thread of the message that was let in last, by the place of the Gate's decision (`sanctum::Answered::place`): one that comes again has the place it had, and takes the chat nowhere it already left. Of a chat that an older release left, no such place is known: one that comes again takes it to no thread that began before the one it is in. Emissary stores only the transport offset and per-channel cursor.
- **Outbound.** Acting as the channel's caller, the gateway opens the thread's declared stream and `system.cards`, projects items to `Outbound`, and persists the delivered `seq` in `emissary_bridge_cursors`, which only ever goes on. A card counts as shown once it went out. What went out is never sent again, and what became of a message decides what the chat is still owed:

| What the platform said, at once or in a later callback | What follows |
|---|---|
| It takes nothing until the person writes again (`CannotWriteNow`, `Undelivered`), and no part of the message arrived | Delivery pauses, and the message is sent once they write |
| It will not take the message (`Refused`) | One fixed notice in its place, that there is something to read in CYFR |
| It took a part of an answer, and not the rest, or lost a part of anything | The notice, and never the message |
| It took a part of a card, and may take the rest later | The rest, in which the buttons are. The notice once the card reads otherwise, or the rest is refused |
| It refuses the notice too, as for a person who blocked the bot | Delivery pauses; what is owed is said once they write, the message itself only where no part of it was ever taken |
| Nothing that reads, or a 2xx its interface does not name (`Uncertain`, `Malformed`) | The outcome is unknown: nothing is sent again or said to be missing |

All of this is written down and nothing of it is remembered, so the next opening of the home goes on where the last one stood, and so does a chat that was paused. It is dropped once the chat has ended for good. What is owed is a row of `emissary_bridge_owed`, which a card has for as long as it waits. An owed answer that lies further back than its thread's replay ends with the notice, and so does whatever the chat missed beyond that, as while its platform was away for long. It goes on from the end of what it missed, which is kept in the commit that owes it the notice, so one loss is told once however often the home opens. What happened in the thread and not from the chat is nothing it missed. Each part of what went out is a row of `emissary_bridge_sent` with its ID and one word: sent, arrived, failed until the person writes, refused for good, or not known. What is owed goes by those words alone: a part that arrived or is not known is never sent again, and one that was lost stays lost when the others go out. The rows are kept for as long as the platform may still report on them (`reports_within`), or until all of the parts arrived. For WhatsApp that is 37 days: Meta tries for 30 and repeats a report for 7. A callback about an ID nobody knows while a message is on its way is answered 503, and the platform reports it again. A report never holds up a pairing code that comes with it: a channel that waits for its code reads all of a delivery first, and then has a loss reported again if it still waits. What a chat is owed goes out by itself, also where it follows no thread, as after a pause. A home that ends without closing may say once more what it was sending at that moment.
- **Cards in chat.** The gateway, bridges, and Emissary impose no ceiling of their own; Sanctum's ceiling is fixed and authoritative. A channel may always Deny or Cancel any card its person could—including secret lines and `FreshConfirmation` cards—exactly as listed in `contracts/authority.json`. For positive verdicts, a channel may grant Allow once only on an eligible `Line` that is neither `secret` nor `once_only`, and only when enabled on that channel's row; it can never allow an `Ask`, never grant Always, and never give a positive verdict on a secret line or a `FreshConfirmation` (those require Prism). Rendering and tests derive from `contracts/authority.json`, never from a duplicate table in Emissary:

| Channel setting | What the bridge renders for a card |
|---|---|
| `link_only` (**Default**) | The server's preview, a link to Prism's system surface, and Deny (or Cancel on a `FreshConfirmation`) |
| `allow_once` (opt-in per channel) | The same, plus Allow once on an eligible non-secret `Line` that one message of the platform shows whole |

Rendered buttons are purely a UI convenience; Sanctum rejects any verdict above the ceiling. Pressing a button submits `system.settle` naming the card, whereas typed text that looks like a yes is treated strictly as ordinary message text.

A card that ends says how long it may be answered, by its own deadline and the home's clock as it is sent, so one that an outage held up says what is left of its time. No bridge changes a message it has sent: a card that ran out keeps its buttons, and whoever presses one is told in Sanctum's words that it has expired.

- **Where it listens.** Direct chats only. A bridge drops what is said in a platform's group, and every picture and file.
- **Ending.** A revoked or suspended standing drops the channel's subscriptions immediately. A declared restore suspends every channel, and a suspended channel receives nothing—not even a notification. The person sees their `News` in Prism after signing back in, and gives the same chat back there by *Use again* ([sanctum.md](sanctum.md) §4.13).
- **Third-party bridges.** Any third-party bridge connects as an ordinary API client presenting a channel token.

### 4.11 Bounds

No caller can raise any of these bounds. The connections of a listener are the administrator's to set ([cyfr-host.md](cyfr-host.md) §4.5), and the shares of them follow; every other number is fixed:

| Bound | Value |
|---|---|
| HTTP call, webhook, and chat push body | 1 MiB unless the operation declares a lower limit |
| `/sync` text frame | 256 KiB. An answer that is longer is refused, `answer_too_large` |
| Subscriptions per socket | 64, each with at most 1,024 credit |
| Sockets of one session or token; channels of one device | 8, and always one place fewer than the half below, from a half of two up |
| Calls one session or token waits for at once | 64 on a socket; 64 over HTTP |
| Sockets and HTTP calls of one session, token or device together | Half of what the listener takes of one peer, and never fewer than one |
| Calls of one of these that only take authority away, where that half is taken | A quarter of what the listener takes of one peer, at least one and at most 4, each with 3 s for its body. Whether a call does goes by its operation's `reduces_authority` and, where that says so, by its arguments; any other is refused. On a socket and a device's channel they go one after the other |
| Bytes waiting to be written to a socket, all three lanes together | 8 MiB, room that is kept for an item among it. Items take all but the last 256 KiB; any other frame that finds no room closes the socket |
| Lane 0 frames pending | 32 for a socket; the enqueue of a 33rd closes the socket |
| Places of clients that have proven nothing, at one listener | Half of what the listener takes of one peer, and an eighth of that half for one client: 256 and 32 by default |
| Connections `cyfr-link` makes to the home for its peers | All but an eighth of what the tunnel's listener takes, and an eighth for one peer: 448 and 64 by default |
| An answer of which nothing is taken | The connection ends after 60 s |
| Rate limits | Unauthenticated: per address and route class; authenticated: per caller and effect class |

**Clients that have proven nothing.** A listener takes so many connections of one peer, and behind a proxy the proxy is that one peer for everyone. Emissary therefore counts what each client (§4.1) holds over them by itself, in shares of the number the listener really has (`places.rs`):

- **What is a place.** One request, from its head until its body has come and its answer has been taken, or one `/sync` socket or device channel. A socket gives its place back once it is counted among its session's or its token's own, and a device channel once its device is let in. A call over the HTTP door has a place only when what it presents is nobody's. Health, metrics, and link control have none, and nor have the kernel document, its script, and any file of the application a connection takes whole (64 KiB): a page that did not begin could not say why.
- **What happens past it.** The next is refused with `429` `too_many_at_once` before its body is read for what it says and before any upgrade: that reason always means that nothing was heard. A `429` for having asked too often (`rate_limited`) may come after, and says in `Retry-After` when more is heard. Past one client's share no other client is refused. Whichever bound is met, a call that presents a valid session or token is answered from any address, and a socket that has said whose it is stays.
- **What is left of a refused request.** Up to 8 KiB of it is waited for, for a second at most, so that whoever writes it can read the answer. At most an eighth of what the listener takes of one peer waits so at once; past that a refusal ends its connection at once.
- **An answer nobody takes.** A connection that takes nothing of an answer for 60 seconds ends, and its place is free. One that goes on taking, however slowly, goes on.
- **What a person sees.** The page asks a busy door again for half a minute and says so, and a link to set up or join is as good afterwards as before. An application whose files were refused is loaded again ([prism.md](prism.md) §4.4).
- **Small listeners.** A client may hold up to half of the strangers' share where an eighth would be fewer than four. The shares leave room for another client, and for whoever has proven who they are, from 4 connections of one peer up. A home that is told to take fewer lets one stranger in at a time, and has no place for what a page asks for over HTTP, as a canvas's assets, while its socket is open.

**Sessions, tokens and devices.** Each holds its own number of sockets and calls, and together at most half of what the listener takes of one peer, so that one leaves room for others. The last place of that half is never a socket's: however many tabs are open, one of them finds a place to fetch an asset. None is counted for its person: whoever has got hold of one session cannot keep its person from ending it by another. A socket past them closes with 1013, a device's channel with `try_again`, and a call is refused with `429` `too_many_at_once` before its body is read. A place is its connection's, and is given back once that is gone. **What only takes authority away has a few places beside**, so that whoever holds all the ordinary ones cannot keep a session from being ended: a place each for the calls of one holder, from their head until their answer has been taken, with three seconds for the body. Sanctum says of the call as it stands whether it does (`Gate::only_takes_away`), by what its operation declares and, where that says so, by its arguments. On a socket or a device's channel such a call waits for the one of its kind before it.

**The tunnel.** `cyfr-link` is one peer of the home's too. The answer that opens link control says how many connections the tunnel's listener takes of it (`x-cyfr-link-connections`), and it shares those out: it closes a peer's connection past that peer's share as it is accepted, and answers `503` to a request that finds none for peers free. A place is free again once the home has ended the connection too, which gives its places back before it does. What is left is link control's, which always finds a place. A home that comes back and names a smaller number has it at once: what is open over the new shares is closed, what carries no request first. While link control is down nobody has named one, and the service makes a new connection for peers only while they have none.

**The lane-0 boundary.** Lane 0 is first in, first out (§4.2), and takes no credit: it is bounded by this count, and with the other lanes by the bytes of all three (32 of the largest frames). A socket holds at most 32 lane-0 frames that are waiting to be written, answers and cards together, and closes when a 33rd is enqueued. The client reconnects and `system.cards` resumes from its cursor, so a card is delayed and never lost. A `/sync` answer is at most one 256 KiB frame, and an operation the catalog gives `door: http` never enters the lane (§4.4).

## 5. Security rules

- **No forged witnesses, and no stored secrets.** Emissary constructs no `Admitted<Op>` and holds no `SecurityCap`: their constructors are Sanctum's own, which its `trybuild` tests hold. What a stranger or a platform hands in, as a token or a pairing code, it carries to Sanctum in `Secret<T>`, and `workspace-check` names the files that may read one ([SECURITY.md](../SECURITY.md) §13). It is given no stored secret.
- **Strict origin and credential separation.** Any request riding the session cookie is refused unless it carries the home's exact `Origin`; machine ingress is judged solely by its own credential, never by a cookie.
- **Strangers hold little.** Whoever has proven nothing holds a bounded share of a listener's connections, counted by client and never by the proxy in front of them, and what they leave lying is given up after a minute (§4.11).
- **Static serving carries no authority.** `/_app/` neither reads nor sets a cookie, the application's document has an opaque origin, and a frame navigation to any other route is refused before a session is read (§4.5).
- **Doors as declared.** An operation the catalog gives `door: http` is never dispatched from `/sync`, and the list that says so is generated, never written by hand (§4.4).
- **A callback is transport, not evidence.** `GET /auth/oauth/callback` reads no cookie, and a posted `{state, code}` completes a grant only under the session that asked (§4.8).
- **Zero secret logging.** No secret, code, `state`, or token is ever logged.
- **Chat is not the system surface.** Every chat platform is an untrusted outside party; Sanctum enforces its settlement ceiling regardless of what a bridge renders or sends.

## 6. Testing and speed budget

Emissary tests cover pure framing and header rules, in-memory sockets, protocol vectors, route-table parity, cross-protocol catalog conformance, and recorded bridge exchanges:

| Suite | Command | Budget |
|---|---|---|
| Rules: frame codec, lanes, credit, the generated `door: http` list, card rendering, headers | `cargo test -p emissary --lib` | under 1 s |
| Crate: in-process sockets, in-memory home, scripted roster; `ready` with `catalog` and `release` on connect and reconnect; `canvas.asset` refused on `/sync` and answered over HTTP; a 33rd pending lane-0 frame closing the socket; a kernel that reads nothing let go and reading on from its cursor; silent sockets, bodies that do not come, and answers nobody reads crowding out their own client alone; a grant's return posted by a browser and by a native host, and by a session that did not ask | `cargo test -p emissary` | under 10 s |
| Vectors: `sync_wire`, `oauth_return`, `device`, `device_unlock`, `home_proof`, `link`, `login_directory`, `frame_policy`, `transport_security` | `cargo test -p emissary --test emissary` | under 10 s |
| Route table against [ARCHITECTURE.md](../ARCHITECTURE.md) §5.3; Origin rules per route | in the crate run | — |
| Conformance: catalog examples through HTTP and `/sync` `call`, compared | `cargo test -p emissary --test emissary conformance::` | under 60 s |
| Bridges: recorded platform exchanges | `cargo test -p bridge-telegram` (and `-slack`, `-discord`, `-whatsapp`) | under 10 s each |

Property tests verify that no lane 1 or 2 `ev` exceeds granted credit, lane ordering is never inverted, and a revoked subscription emits no further frames. A compile test verifies `Box<dyn ChatBridge>`. No Emissary test requires Locus, a browser, or any Aqua crate (`aqua-core`, `aqua`, `aqua-memory`).

## 7. Test doubles and integration contracts

Emissary builds in parallel against test doubles from lower layers until each owning crate lands:

| Needs | Builds against until the owner lands |
|---|---|
| Sanctum's Gate and callers | `sanctum::testing` (`AllowGate`, `RefuseGate`) |
| Every domain's operations and streams, Aqua's and Canvas's included | A scripted roster: operation name in, recorded answer or stream out |
| Opus's `Webhooks::receive` | `opus::testkit` |

Other modules build against:

- `sync_wire.json` with `catalog` and `release`, `catalog_digest.json`, and `oauth_return.json`, allowing both of Prism's hosts to build against wire vectors rather than a running server ([prism.md](prism.md) §7).
- `emissary::testkit::LoopbackHome`: HTTP and `/sync` over a scripted roster.
- `prima::chat` and `prima::task::BoxFuture`, allowing all four bridges to start before the gateway exists.
