# Teller: secret custody

> **Path:** `crates/teller` · **Layer:** Standalone binary (`cyfr-teller`, separate process and user ID) · **Language:** Rust · **CI lane:** Kernel fortress (two review rounds)
>
> **Related:** [README](../README.md) · [Architecture](../ARCHITECTURE.md) · [Security](../SECURITY.md) §5 · [Verification](../VERIFICATION.md) · [Sanctum](sanctum.md) §4.9 · [Prism](prism.md) §4.7–§4.8 · [Prima](prima.md) · [cyfr-host](cyfr-host.md)

## 1. Purpose and non-goals

Teller is the only place in a home where a stored credential ever exists in plaintext outside a run it was explicitly disclosed to. It holds the home's keyring in a small, isolated, short-lived process—decrypting an envelope for a single job, completing that job, and clearing memory on fast exit—so the larger decision process handling untrusted input never touches key material and the custody code stays small enough to audit in full.

**Owns**

- The home keyring: master keys wrapping every envelope and the intake key pair that Prism's two trusted hosts seal secrets to.
- The key the home is known by for life, and the only thing it signs: which key answers for the home for now (§4.10).
- Opening, sealing, and rewrapping envelopes.
- Sending outbound HTTP requests with credentials attached and masking credentials from responses.
- Fetching and refreshing OAuth tokens, and the PKCE verifier of every grant from the moment it is made until its code is redeemed.
- Sealing disclosed credential values to the run or program session authorized to read them.
- Streaming output masking for any run or session that received a disclosed value.
- Verifying shared-secret signatures for webhooks and chat platform pushes.
- The generation floor: the highest home generation Teller has served.

**Never owns**

- Decisions about a person, an athanor, a line, or a run. Teller enforces only what an envelope's cryptographic binding declares.
- The database. Teller reads and writes no SQLite rows; envelopes are passed in and returned over its socket.
- DNS resolution. Teller has no resolver; it connects strictly to the pinned IP address in the job request and verifies the hostname by TLS.
- A network listener, HTTP redirect follower, cookie jar, retry policy, or general-purpose relay.
- Anything a home can perform without a secret.

## 2. Layer, language, binary, and dependency rules

Teller compiles as a small, statically linked Rust binary with a dedicated dependency allowlist and no `unsafe` code.

| Property | Value |
|---|---|
| Path | `crates/teller`: a library and `main.rs` |
| Binary | `cyfr-teller`, static |
| May depend on | `prima`; `tokio` (current-thread), `hyper` (client, HTTP/1.1), `rustls` (AWS-LC provider, `tokio-rustls`, `webpki-roots` built-in roots plus operator-added roots), `aws-lc-rs` (that same provider's Ed25519, §4.10), `hpke`, `aes-gcm`, `hkdf`, `hmac`, `sha2`, `getrandom`, `zeroize`, `rustix`, `serde`, `serde_json` (dev-only: `rcgen`) |
| Must not depend on | Any other workspace crate, any database library, DNS resolver, logging exporter, or compression crate |
| Unsafe | `#![forbid(unsafe_code)]` |
| Dependency list | Its own `deny.toml`; adding a crate requires a stated decision |

The wire types live in `prima::teller`, so the client in `sanctum::custody` and the server here compile against one definition without depending on each other.

### 2.1 Where it runs

Across self-hosted, hosted, and local development setups, Teller always runs under its own OS user ID:

| Installation | Startup | Isolation boundary |
|---|---|---|
| Self-hosted (Compose) | A `teller` service from the same image with `restart: always` | Separate container and user ID; `data/teller` mounts only into Teller, `data/home` mounts only into `cyfr`, and both share only `data/run` for the Unix socket and, to read, `data/locus/public`, who the home's Locus is |
| Hosted | `cyfr-hostd` starts it when waking the home, and restarts it cold whenever it exits `0` while the home remains open ([Enterprise](enterprise.md) §3.4) | Separate user ID and cgroup per home |
| Development tree | Dev stack using the same Compose services | Same separation: separate container and user ID |

- **Separate user is mandatory everywhere:** At startup, Teller refuses to serve and exits `78` if its own UID equals `--home-uid` or if its directory is readable by any other user. Any proof or developer machine exercising custody therefore exercises the real OS boundary. Unit tests that do not want a second user use `sanctum::testing::FakeCustody`, which holds no keys and proves nothing about custody isolation.
- **Sibling directories:** `home/` and `teller/` are sibling directories ([cyfr-host](cyfr-host.md) §4.1) because a directory nested inside the home's private folder would be unreachable by another user. Nothing re-owns these directories after creation.
- **No mutual spawning:** Neither `cyfrd` nor Teller can start the other because neither holds privileges to switch UIDs. This is deliberate: a process able to spawn Teller as another user could impersonate that user.
- **Cold idle exit:** A freshly started Teller is *cold*—it binds its socket without reading the keyring. The first job loads the keyring. After `60 s` with no active job and no open mask session, Teller exits `0` so memory touched by TLS and HTTP libraries is erased by process exit, and its supervisor (Compose or `cyfr-hostd`) immediately restarts it cold.
- **Client retry window:** A client that finds the socket absent or closed before a job is read retries for up to `5 s`, then returns `unavailable`.

## 3. Public contracts and owned state

### 3.1 The wire: `cyfr-teller/v1`

Teller serves `cyfr-teller/v1` over a Unix stream socket, carrying one job per connection (pinned by `contracts/vectors/teller_wire.json`):

- **Frame format:** A 4-byte big-endian length, 1-byte kind, and payload. Control frames are canonical JSON up to 64 KiB; data frames are raw bytes up to 16 KiB. Any invalid frame immediately closes the connection.
- **Peer authentication:** Kernel peer credentials must match the home's UID (`--home-uid`). Group permissions on the socket allow the home to reach the path, while the kernel UID check enforces authentication. No other authentication layer or entry point exists.
- **Generation check:** The first frame is always the job request. Each carries `generation`, but for a `hello` that only asks. Teller refuses any job below its persisted floor with `stale_generation`.
- **Flow-control credit:** Either side pauses sending at **32 KiB** of unacknowledged data in flight (per-side backpressure with no shared cross-session buffer pool; a stalled session holds up only itself). `send` declares its exact request body length up front in `limits.request_bytes`, and response heads fit up to a 64 KiB control frame.
- **Concurrency & memory caps:** Teller admits up to **512** concurrent socket connections and **256** concurrent `mask`/`socket` sessions (raising its soft `RLIMIT_NOFILE` accordingly), running under a **128 MiB** no-swap container limit in Compose (`256 MiB` cgroup on hosted nodes).

The wire protocol defines ten job kinds:

| Job | Inputs | Answers |
|---|---|---|
| `hello` | `home`, and an `opening` (`activation`, `generation`, `authority_rev`), or none: a probe | `floor` (`generation`, `authority_rev`) before this call, current intake key (`kid`, public key), and wire version; raises the floor unless it is a probe |
| `seal` | `binding`, a trusted host's HPKE message (`kid`, `enc`, `ciphertext`) | Envelope sealed under the current master key |
| `rewrap` | Envelope, current `binding`, narrower or equal `binding` | New envelope under the updated binding |
| `send` | Envelope and `binding`, request head, pinned IP address, limits; then body as data frames. It says nothing of where the credential goes: the binding does | Masked response head, masked response body as data frames, then `end` |
| `exchange` | Grant step (`begin`, `code`, or `refresh`), client and account envelopes with bindings, pinned IP address | New envelopes, expiry, and granted scopes—never a plaintext token |
| `disclose` | List of envelopes, `binding`s, and field names (`1` for a `runner`, list for a `session`), plus the recipient: its facts, its public key, and its Locus's signature for that | HPKE's `enc` and `ciphertext`: the values sealed together for the recipient |
| `mask` | Envelopes disclosed to one attempt or session | Bidirectional stream: raw data in, masked data out |
| `verify` | Envelope, MAC scheme, signed bytes, presented signature | `valid` or `invalid` |
| `vouch` | `home`, and the public half of the key that the home drew for this opening | The home's lasting public key, its signature over the named key, and until when that answers for the home (§4.10) |
| `socket` | Same as `send` for an upgrade; then raw bytes and one message template | Relayed upgraded connection ([§4.7](#47-socket)) |

**Independent validation by Teller.** Teller never takes the home's word for binding or policy rules. On every non-probe job, it first verifies that `generation` is not below the floor and `binding.home` matches this home, then enforces the job-specific refusals below:

| Job | Refused when |
|---|---|
| `seal` | Message names a `kid` that is not an intake key Teller holds; message fails to open under this binding (`binding_mismatch`); or it opens to what is not the kind's own document, or the kind is `oauth`, which Teller alone seals (`kind_refused`, §4.3) |
| `rewrap` | New binding widens any field—a host, method, path, or turning `disclosable` on (`binding_widened`)—lowers `revision` (raising `revision` is allowed), or changes `home`, `athanor`, `entry`, `kind`, or `placement` |
| `send` | The binding has no `placement`; kind is `oauth_client`, `signing`, or `bundle` (none attaches to HTTP requests); the placement is in the path or a socket and kind is not `chat` (`kind_refused`); or any rule in §4.4 fails |
| `exchange` | Kind is not `oauth` paired with an `oauth_client`, the client's destination does not cover the token endpoint, or the endpoint or client ID does not match the binding (`client` and `account` may belong to two athanors of the same home; Sanctum enforces client access) |
| `disclose` | The recipient is another home's or athanor's, or of another opening than the job's, or no Locus that `--locus-identities` names signed for its key (`recipient_refused`, before any envelope opens); **`disclosable` is false**; kind is `oauth_client`, `registry`, `chat`, or `signing` (never disclosed); the field is a refresh token (never disclosed regardless of `disclosable`); or the requested field is absent from the envelope |
| `mask` | Any named envelope is not disclosable (undisclosed secrets never need masking, so naming one indicates a bug or attack), or 256 `mask`/`socket` sessions are already open (`busy`) |
| `verify` | Kind is not `signing` (a webhook's or chat platform's shared secret) |
| `vouch` | The key is not 32 bytes (`malformed`), or this generation has another that answers for the home (`another_key`) |
| `socket` | Kind is not `chat`, or its placement names no member of a socket's message (`kind_refused`); any rule in §4.4 fails; that member of the template is not `{}`, or it has `{}` anywhere else (`template_refused`); or 256 `mask`/`socket` sessions are already open (`busy`) |

Every refusal names only the violated rule and the entry ID—never what the envelope contains. All envelope jobs authenticate against the shared `Binding` structure from `prima::teller`:

```rust
pub struct Binding {              // prima::teller; canonical JSON of it is the associated data
    pub home: HomeId, pub athanor: AthanorId, pub entry: EntryId, pub revision: u64,
    pub kind: CredentialKind,     // api_key | bundle | oauth | oauth_client | registry | chat | signing
    pub destination: Destination, // hosts, scheme, port, methods, paths
    pub placement: Option<Placement>,  // its one place in a request; none goes in no request
    pub disclosable: bool,
    pub oauth: Option<OauthBinding>,   // client id, token endpoint. Of the kinds a host seals, an `oauth_client` alone has it
}
```

### 3.2 State on disk

All persistent state lives in the `teller/` directory, mode `0700`, owned by Teller's UID:

| File | Holds |
|---|---|
| `keyring.json` | `{primary, keys: {label: 32 random bytes}, intake: {kid: private key}, since, previous, home_key}`. `since` is when the intake key was made, and `previous` the one before it, mode `0400`. `home_key` is the seed of the key the home is known by, left out until it is first asked for. One spelt with a JSON escape is refused, since a parser would copy it into memory that is not zeroed |
| `floor` | The home, the highest generation served, and the highest `authority_rev` told of (left out while it is 0), and the key that was vouched for in that generation (left out until one is), written via temporary file, `fsync`, and atomic rename |
| `policy.json` | Operator's private host allowlist and added certificate roots (read-only to Teller) |
| `import.json` | Only while the directory waits for a home's files (§4.8): the home, the transfer, and the private half of the import key, mode `0400`. No Teller serves from a directory that holds it |
| `control.sock` | Only while a Teller serves (§4.8): the socket this program is asked for the three files above on, mode `0600`. Never part of a snapshot |

Teller owns no database tables and emits no outbox events. It logs one structured line per job containing kind, entry ID, host, outcome, status, sizes, and duration—never a header, URL path or query, or secret value.

## 4. Core mechanics and invariants

### 4.1 Envelopes

Every stored secret uses envelope format version `0x05`, authenticated against its full binding:

```
 version 0x05 │ label length │ label │ wrapped data key (12 + 32 + 16) │ nonce (12) │ ciphertext │ tag (16)
```

- Each envelope uses a fresh random 256-bit data key with AES-256-GCM throughout.
- The wrapping key is `HKDF-SHA256(master, salt = home id, info = "cyfr/v2/vault/" + kind)`.
- Payload associated data is the version byte plus the canonical JSON of `Binding`; key-wrap associated data appends the master key label. An envelope moved to another athanor, entry, revision, destination, or place in a request fails both decryption layers.
- Master-key rotation is *(Not built yet)*: a keyring is created with one master key (`k1`) and no command adds a master key, changes `primary`, or rewraps a home's envelopes. When `rewrap` receives an equal binding for an older label it rewraps only the data key under the primary label while leaving the payload ciphertext unchanged; narrowing a binding re-encrypts the payload under a fresh data key.
- Envelopes with any other version byte are rejected.

### 4.2 The floor

Teller persists a monotonic generation floor so a rolled-back database cannot reuse keys from an older opening:

```
 cyfrd takes the lease at generation g ──► hello(g) ──► g < floor?  stale_generation
                                                        else floor := g, answer the old floor
```

- The floor persists across Teller restarts, so a restarted process continues refusing older home generations.
- Before acquiring the lease, `cyfrd` calls `hello` with `probe`, which reads the floor without raising it. If the database row is below that floor and no restore is declared, the file rolled back in time and startup aborts before writing anything ([cyfr-host](cyfr-host.md) §4.2). Otherwise `cyfrd` acquires the lease at `max(row, floor) + 1`.
- If Teller fails to answer `hello` within `10 s`, home startup is refused.
- **The floor is also the rollback witness** of a home that is told of no other ([Arca](arca.md) §4.8–§4.9). `hello` carries the home's `authority_rev` beside its generation, and is said again after every commit that reduces authority. Each number rises by itself: `floor` keeps the greater of each, synced before the answer, and a lower `authority_rev` lowers nothing and is not refused, since only the home knows whether its file was put back and says so. A lower generation is `stale_generation`. Nothing off this machine detects both folders being restored simultaneously.

### 4.3 Intake

Everything Teller opens or seals with a key pair goes through one HPKE helper (`hybrid.rs`), and every caller names what it is for: a closed list of labels (`intake`, `transfer`, `runner`, `session`), none of which begins another, that starts HPKE's `info`. A message sealed for one use never opens for another, even under the same key.

A secret a person types is encrypted directly to Teller using HPKE, by the trusted host whose system surface took it, so neither `cyfrd` nor Prism's application ever handles the plaintext ([Prism](prism.md) §4.7).

**One piece of code seals, on both trusted hosts.** The kernel's form seals with WebCrypto, in the browser host's document on a home's secure origin and in the native host's system document on the program's own. For every kind a person can enter `teller_intake.json` holds it to the message, byte for byte.

| Part | Value |
|---|---|
| Key | Asked with `vault.intake` for every seal, never kept from an earlier one: `{home, athanor, kid, public_key}` |
| Suite | HPKE base mode, fixed and never negotiated: `DHKEM(P-256, HKDF-SHA256)`, `HKDF-SHA256`, `AES-256-GCM` |
| `info` | `cyfr-teller/v1/intake` followed by the `kid` |
| Associated data | The canonical JSON of the `Binding` as the sealing host built it: `{home, athanor, entry, revision, kind, destination, placement?, disclosable}`, and `oauth` for an `oauth_client` alone |
| Plaintext | The canonical JSON of the kind's own document, below |
| Sent to the home | `vault.put {entry, revision, name, kind, provider?, client?, destination?, placement?, disclosable, sealed: {kid, enc, ciphertext}}` |

| `kind` | Document that is sealed | `oauth` in the binding |
|---|---|---|
| `api_key`, `chat`, `signing`, `registry` | `{"value": <secret>}` | Absent |
| `bundle` | One member for each field of the host's page, by its `key`, each a string | Absent |
| `oauth_client` | `{"client_secret": <secret>}` | `{client_id, token_endpoint}`: the page's `client.id` and `client.exchange_url` |

An `oauth` entry, an account its person signed in to, is never sealed by a host: Teller seals what it redeemed (§4.5).

- **The binding is not the arguments.** `home` and `athanor` come from `vault.intake` and are in the binding alone. `name`, `provider`, and `client` are arguments alone. `entry`, `revision`, `kind`, `destination`, `placement`, and `disclosable` are both, and the host writes each once and uses that one value in both places. `destination` is in `prima::dest`'s one form, and `placement` in `prima::placement`'s. A `bundle` and a `signing` secret are sent nowhere: their call names neither, and the binding says `prima::dest`'s `nowhere`, with no host, method, or path, and no placement. Nor has an `oauth_client` a placement: Teller sends its secret itself, in what it asks its provider.
- **The home builds the same binding.** `seal` opens the message under the binding the home reconstructed from the call's own arguments ([Sanctum](sanctum.md) §4.9). Any difference returns `binding_mismatch`, and nothing is stored: a message sealed for anything else does not open.
- **What a document may hold.** A document has its kind's members and no other. For `api_key` and `chat` it is `{"value":"…"}` of `1..=8192` bytes with no extra fields or whitespace: `api_key` allows visible ASCII excluding `"` and `\`, and `chat` restricts characters to RFC 3986 path-segment characters (`A–Z`, `a–z`, `0–9`, `-._~!$&'()*+,=:@`) so tokens embed safely in URL paths. No text of any kind is `[REDACTED]`, or has that for its last word: masking would leave it as it was, and `cyfrd` reads off a text that comes back unchanged that no credential is in it (a file a run writes, [opus.md](opus.md) §4.6). The browser's form says before anyone signs that such a secret was hidden where it was copied. Not covered are several credentials that are made up of pieces of `[REDACTED]` and together spell it, once or more: what they are masked with is the same text again. Teller validates member names and bounds against the credential kind (`kind_refused`) and never returns a value.
- **Rotation.** The intake key rotates every 30 days. Teller keeps the previous private key for 1 day and opens a message sealed to it during that day. The host asks for the key as the page is sent and a confirmation waits five minutes for its signature, so a message opens when its person has signed for it, and a host seals once. One can still come too late: a `vault.put` that nobody answered is sent again when the connection is back, and that may be days after. A message that names a `kid` Teller holds no more is not opened: `seal` refuses it as `binding_mismatch`, and the home refuses its `vault.put`. Nothing is stored then and nothing that was stored changes, and the host that made the call says so and asks for the secret again.

### 4.4 Send

`send` validates every request in strict order; the first failure terminates the job before any network traffic is sent:

1. `generation` is not below the persisted floor.
2. The envelope opens cleanly under the supplied binding.
3. The binding has a placement its kind may have (the path and a socket are for kind `chat` alone, and a `bundle` has none: nothing in it says which field would go there)—verified before any secret text is substituted or compared.
4. The request's scheme, host, port, method, and path match `binding.destination` under Prima's destination grammar. A token placed in the path is what the path begins with, and the URL's own path comes after it: what is matched is the path as it is sent.
5. The scheme is `https`, unless the binding itself allows `http`.
6. The pinned IP address passes Prima's address policy: metadata, link-local, loopback, multicast, and unspecified addresses are always refused; private addresses are permitted only when `policy.json` lists the host.
7. Caller-supplied headers carry no credential, framing, routing, or override header, none asks for a part of the answer (`range`, `if-range`, `request-range`), and the request says nothing of its own in the credential's place: no header of its name, and no member of the query that may be read as its name (`header_refused`).
8. TLS connects to the pinned IP address using the URL's host as the verification name.

What a coding program asks its provider goes out by this same job: Opus names the address its person signed for with the key, and the driver that passed the request on is handed only the masked response ([opus.md](opus.md) §4.10).

Once connected, request and response bodies stream both ways within the job's limits. Redirects are returned as ordinary responses rather than followed, and a `101` response ends `send`.

**Edge cases**

| Case | Behavior |
|---|---|
| Upstream echoes the credential | Masked in response headers and body; any header whose *name* contains the credential is dropped |
| Credential splits across two chunks | Masked as one. A byte of the body is passed on only once a set number of bytes came behind it, by when every form that begins at it has come whole; what is kept back follows at EOF |
| Answer ends in the beginning of the credential | Passed on as any other answer of its length. The number of bytes kept back is the least power of two that the credential's longest form fits in, and at least 512: it follows from how long that form is, which is the credential's length times up to six by the characters it has. So how much of an answer has come through tells whoever chose its text which power of two that is and whether the credential holds a line feed, and nothing of what it begins with |
| Upstream answers in lines and does not end its body | A line feed passes on everything up to it at once, where no form of the credential holds one: a form that begins before it does not go on behind it. Each line, and so each event of an event stream, reaches the home as it ends, whatever it says |
| Body is not in lines, or the credential holds a line feed | Its last bytes, as many as are kept back, are passed on once the body ends. Until then the home has the answer short of them, and the job's deadline ends a body that does not end |
| Compressed upstream response | Teller sends `accept-encoding: identity`; a response encoded anyway fails with `unmaskable` and closes |
| Upstream answers with a part (`206`, or a `content-range`) | Fails with `unmaskable` and closes, asked for or not, before any of it is told, and whatever it answers: a request, an exchange or an upgrade. A credential echoed in slices is whole in none of them. A run is told that its request was answered and why the answer is not passed on |
| `cyfrd` disconnects mid-request | The job ends and the upstream connection closes; the home marks the call `uncertain` |
| Upstream never ends | The job's deadline and byte limit terminate it; the home marks the call `uncertain`, and says of the limit that the answer went past it |

### 4.5 Exchange

OAuth authorization and refresh run inside Teller so client secrets, PKCE verifiers, and refresh tokens never enter `cyfrd` or a client:

```
 begin   → makes a PKCE verifier, seals it as an `oauth_client` attempt envelope, answers the challenge
 code    → posts code + verifier + client secret to the binding's token endpoint, answers new envelopes
 refresh → posts the refresh token, answers a new envelope at revision + 1
```

- **Teller makes the verifier and never releases it.** It leaves Teller only sealed, in the attempt envelope Sanctum keeps with the pending grant, and nothing but Teller opens that. The provider URL that `vault.authorize` answers carries only the challenge.
- **One grant shape for both hosts.** A grant is asked with `returns: browser` or `returns: native`, and the provider's registered redirect is the home's own `/auth/oauth/callback`, at the address that Sanctum gives ([Prism](prism.md) §4.8). `returns` decides only how `state` and `code` travel back to the home: the kernel document posts them under its session cookie, or hands them to the native host through its return link for the host to post. `begin` and `code` are the same jobs for both, and Teller is told nothing of which it was.
- **The code is redeemed only after Sanctum's check.** Sanctum asks for `code` once the posting session is the session that asked, the grant is pending and unexpired, and its `state` is unused ([Sanctum](sanctum.md) §4.9). The authorization code passes through `cyfrd` on the way and is unusable there, as it is to anyone who intercepts a return, without the sealed verifier and the client's secret.
- **Teller seals what it redeemed.** The account's tokens come back as an `oauth` envelope. No host seals that kind, and no token is ever answered in plaintext.
- Refresh is single-flight per entry inside Teller. `cyfrd` commits the new envelope before using the new access token, so a crash loses at most one refresh. If a provider rotates refresh tokens and rejects a lost one, the entry transitions to `needs authorization`.
- The token endpoint and client ID are locked inside the binding when the entry is authorized.

### 4.6 Disclose and mask

When a run or program session requires direct access to a disclosable credential, Teller seals it for that recipient and masks outbound streams:

- **Recipient-only sealing:** whoever reads a value draws a P-256 key pair in its own process and keeps the private half there. `disclose` seals to the public half with the suite of §4.3. `cyfrd` carries what is sealed and has nothing that opens it: no key it derives has a part in this.

| Recipient | Draws its key | What the Locus signs | `info` | What the value is bound to (associated data) |
|---|---|---|---|---|
| `runner`: the answer to one `secret_get` or `oauth_token` (`host_api.json`) | For each attempt, at its first such call | The key, athanor, execution, attempt, generation, worker service, its boot, and the runner | `cyfr-teller/v1/runner` | Every field of the call: those facts, the fence, the member, the time, and the nonce |
| `session`: the environment of one program version, in `sync` (`locus_backends.json`) | For each start of the backends service | The key, the Locus's name, and the start | `cyfr-teller/v1/session` | The home, athanor, program, generation, epoch, the Locus's name, and the start |

- **The Locus says whose a key is.** The one that runs the recipient signs the public half with Ed25519, under the key by which homes know it. Its runtime role signs for its own runners and its keeper for the backends service ([locus.md](locus.md) §1). A statement is a label and its facts, one on each line; Teller builds it again from the recipient it was given, so a signature for any other key, attempt, or start does not verify.
- **Teller reads who the Locus is by itself.** `--locus-identities` names the `public/locus.json` that the Locus alone writes. On a hosting node whose homes may be placed on others it names a file of the same form that root writes for the one home, with the Locus of each node at which something of the home is, and no other ([enterprise.md](enterprise.md) §4.6). Each of those may sign for a runner, and for a session only where the session's service has the name that the file gives it. Teller opens the file for every `disclose` as a regular file, following no link and waiting for no writer, up to the bound every reader of it has. Nothing `cyfrd` sends has a part in that. With no such file, one that does not read, or no signature by a Locus it names, the answer is `recipient_refused`.
- **A signature outlives what it was for; the opening does not.** A Locus's word for a key is good for ever, and a home may have kept it. So a recipient's own generation has to be the job's, which the floor holds to the home's present opening (§4.2): a runner or a session of an earlier one is `recipient_refused`, though its key was signed for.
- **What this does not stop.** `cyfrd` decides who is shown what, so a compromised one can disclose a disclosable value to a run or a program it chose to give it away ([Security](../SECURITY.md) §1.3).
- **What `mask` keeps back:** whoever writes the text was given the values, and may be answered line by line. So `mask` keeps back only an ending that could begin a value, until the next byte settles it. `cyfrd`, which passes the text on, is told by that where a disclosable value begins, and can so read one a byte at a time ([Security](../SECURITY.md) §5.2). A response to `send` is never passed on this way (§4.4).
- **Stateless mask recovery:** `mask` rebuilds its match set from envelopes at session start—covering only fields that `disclose` may answer (for `oauth`, the access token alone, never the refresh token)—so a restarted Teller masks identically to the previous process. `cyfrd` names the envelopes from its disclosure rows.
- **Masked forms:** Raw bytes; standard and URL-safe base64 (padded and unpadded); hex in both cases; JSON string content; and form and percent encoding. Secrets shorter than four bytes are masked raw only. Every byte that a form covers is masked, and forms that overlap are one mask, as `masking_stream` of `locus_backends.json` pins; in what comes from outside, a response to `send` (§4.4) and what a socket's peer says (§4.7), forms that only touch are one mask too.

### 4.7 Socket

Discord requires sending its bot token inside an initial WebSocket *identify* message rather than in HTTP upgrade headers. Because the home must not hold that token, Teller sends that single frame and relays the rest of the connection:

- The HTTP upgrade passes all checks in §4.4 with no credential placement in headers, query, or path.
- **One frame, once, and the first:** The caller supplies a JSON text template before opening the connection. Its `{}` is the whole of the member that the credential's placement names, and is nowhere else: whoever writes the message cannot have the token said as something others are shown. For Discord that is `/d/token`, of an *identify* and of a *resume* alike, and its bots' tokens are sealed for `socket /d/token + authorization: Bot {}`. One that is sealed for no socket opens none. When `cyfrd` sends `inject`, Teller fills the template, writes it as a single masked text frame of at most 4 KiB, and zeroes the token. A second `inject`—or one arriving after `30 s`—terminates the connection, and so does anything `cyfrd` sends before the first: the platform is sent nothing ahead of the token, so no frame is left open for it to fall into. What a bridge owes a platform by then, an answer to a ping, waits in the home and goes right behind it.
- **Greeting passthrough:** Because the platform speaks first, `cyfrd` reads the greeting from the relayed bytes and tells Teller when to inject; Teller parses none of the platform's protocol messages.
- **Byte relay:** Behind it everything flows as raw bytes in both directions. Reconnecting requires a new `socket` job.
- **Inbound leak guard:** Inbound bytes are scanned for all masked forms of the credential. Because rewriting WebSocket bytes would break framing, any match closes the connection immediately. What a message says is passed on as a response body is (§4.4): a set length behind where it has come to, a line as it ends, and all of it once the message has ended. So how much of a message has passed tells the home nothing of what the token begins with.
- **Awake lifetime:** An open `socket` job keeps Teller awake past the idle timer; a home without such a channel never holds one open.

Slack's Socket Mode does not require `socket`: its token rides in an ordinary `send` request that returns a single-use URL `cyfrd` connects to directly.

### 4.8 Moving a home

A hosted home that moves to another machine takes its `teller/` directory with it, and neither machine's `cyfr-hostd` reads key material ([Enterprise](enterprise.md) §4.8). `cyfr-teller` itself does the work, in five subcommands that run under Teller's own UID. None is a socket job: `cyfrd` cannot ask for any of them. `cyfr-hostd` runs `import-key`, `export`, `import`, and `custody` as a home moves, on whichever machine each belongs, while no Teller serves the home. For a home that another node stands by for it runs `follow` beside the home's Teller, and `export` each time that says something else.

| Command | Run where | Reads and prints |
|---|---|---|
| `import-key` | The new directory | Prints `CYFR_IMPORT_KEY={kid, public_key}` |
| `export` | The home's directory | Reads that key on standard input; prints `CYFR_CUSTODY={generation, revision}`, then `CYFR_BUNDLE={…}` |
| `import` | The new directory | Reads the bundle on standard input; prints `CYFR_IMPORTED={generation}` |
| `custody` | The home's directory | Prints `CYFR_CUSTODY={generation, revision}` |
| `follow` | The home's directory | Prints that line, and again each time it changes, until the serving Teller ends |

Each takes `--dir`, `--home-uid`, and `--home`, and the first three also take `--transfer`, a name of up to 64 letters, digits, `-`, or `_`.

**One process reads the files, and it is the one that holds the directory.** The floor and the keyring are changed by the process that holds the directory's lock and by no other, so a read of all three is of one moment whenever the reader is that process:

| Directory | Who reads it for `export`, `custody`, and `follow` |
|---|---|
| No Teller serves from it | The command itself, which takes the same exclusive lock `serve` takes and holds it while it reads. A Teller started in that moment exits `1` and is started again |
| A Teller serves from it | That Teller, asked over `control.sock`. It reads the three files under the mutex every change of the floor and the keyring is made under, so no read falls between two writes. The command opens none of them |
| A Teller comes or goes meanwhile | The command tries both again, then exits `1`. One bound of 5 s is on all of it: connecting, asking, and the whole answer. It prints nothing of an answer that was cut off |

- **Confinement:** `control.sock` is mode `0600` inside a `0700` directory that only Teller's UID enters, and Teller answers a peer only if the kernel says it has that same UID, and none at all where that UID is root's. The home's UID cannot reach the path.
- **A Teller stays as it was:** asking a cold Teller leaves it cold, no one who asks counts as a job or keeps Teller from its idle exit, and four are answered at once. No more than two of them follow, so whoever asks once finds a place. A question is one whole line of at most 4 KiB, asked within 5 s, or it is answered nothing.
- **What `follow` promises:** Teller first says that it takes the follower on. Until it has, a connection that ends, or says anything else first, is tried again. From then on each change is one whole line; the command exits `0` only if Teller ends between two of them, and `1` if a line is cut off or does not read.
- **Policy:** `policy.json` belongs to the operator, who replaces it whole (a rename). An export holds the file as it is on disk, which a Teller that is already running takes up only when it next starts. A policy that does not parse is refused, never moved. Anything in the place of one of the three that is no regular file, a FIFO above all, is refused at once and waited for by nobody.

**The change signal.** `revision` is a 128-bit digest over the three files, all but the `authority_rev` and the vouched key in `floor`. It changes whenever anything else of them does and is the same for as long as nothing does, across restarts and whichever process computes it. An `authority_rev` that rises is in `floor` and is held to like any other, but no secret is lost with it and it rises as often as anybody is refused something, so nobody is to export again for it: a copy that is kept elsewhere may say less of it. Nor for the vouched key, which is of one generation: whoever goes on from a copy opens a later one. It reveals nothing about them: a master key's random bytes are among its input. `follow` prints a changed generation or keyring at once and a changed policy within a second. The policy it watches is the one it last printed, and files that do not read are looked at again each second until they do. Whoever keeps a sealed copy current learns when to export again.

**The bundle.** `export` seals the exact text of `floor`, `keyring.json`, and `policy.json` (if there is one), each up to the 1 MiB Teller reads of a file and up to 2 MiB together, to the import key:

| Part | Value |
|---|---|
| Suite | The suite of §4.3 |
| `info` | `cyfr-teller/v1/transfer` followed by the `kid` |
| Associated data | The canonical JSON of `{v, home, transfer, kid, generation}`, which the bundle also carries in the clear |
| Plaintext | The canonical JSON (RFC 8785) of one object with a member for each file, by its name, holding its text unchanged. Any other spelling is refused. It is read by the reader of a credential, so each text is only ever in memory that is zeroed |

`export` seals only files a Teller would start on, for the home it was asked about, and changes nothing. The storage claim alone decides which machine owns a home ([Arca](arca.md) §4.10), so an abandoned move goes on where it was.

**Base mode does not say who sealed.** Anyone who knows an import key can seal a bundle that opens under it. Whoever carries keys and bundles between machines vouches for where each came from: between two `cyfr-hostd`, each is in a message its node signed ([Enterprise](enterprise.md) §4.8).

**The new directory.**

- `import-key` needs a directory that holds nothing. It writes `import.json` whole or not at all, prints the same key when it is run again for the same transfer, and refuses another transfer while one is pending.
- `import` opens the bundle and checks all three files, their lengths included, before it writes any: a Teller starts on whatever it lets in. What it is handed is at most 3 MiB, as an import key handed to `export` is at most 1 KiB, and anything longer is refused rather than cut. It then writes `floor`, `policy.json`, and `keyring.json` in that order, each atomically, and deletes `import.json` last.
- While `import.json` exists, `serve` refuses to start (`import_pending`). A Teller that started there would mint new keys for a home that already has some, or serve before the keyring arrived.
- `custody`, `export`, and `follow` say `never_served` of a directory that waits and has no keyring yet: the keyring is written last, so nothing there opens a home. With one an `import` was cut off after it, and they say `import_pending` until that is run again.
- An `import` cut off at any point is run again with the same bundle, or a later one of the same transfer, and completes. One that finds the keyring and no `import.json` syncs the directory before it says `keyring_exists`: whoever asks takes that for an import that is over, and `import.json` stays away after a power cut. A bundle older than the floor already written is refused.
- Once it completes, the first Teller to start enforces the moved floor from its first job.

**Refusals** exit `78`, change nothing, and begin with their name: `keyring_exists`, `no_import_key` (none is pending for this transfer), `other_home`, `bundle_unopened` (another key, transfer, or version, anything altered, or contents that are oversized or malformed), `bundle_older`, `other_transfer`, `folder_not_empty`, `import_pending`, `never_served`, `custody_unreadable`, `custody_too_large`, and `recipient_refused`. A bundle that does not open never says which of its reasons it was.

### 4.9 Lifecycle

Teller transitions from cold socket bind to warm execution and automatic idle exit:

```
 start → limits (core 1, not dumpable, no new privileges) → lock the directory; import.json there → exit 78
   → bind control.sock (0600) → bind the socket (0660, the home's group) → Cold
 Cold ── first job ──► Warm(keys read) ── 60 s idle, no open session ──► exit 0
 any ── SIGTERM ──► refuse new jobs, finish or cut open ones at 5 s ──► exit 0
 any ── panic ──► abort. The client sees a closed socket and answers `unavailable` or `uncertain`
```

### 4.10 The key a home is known by

A home's devices know it by one Ed25519 key (`home_proof.json`), at every address and for life. Teller makes it the first time it is asked, keeps it in `keyring.json`, and uses it for one thing:

- **It signs which key answers for the home for now** (`cyfr-home-key/v1`), and nothing else. `cyfrd` draws that one for each opening, has it vouched for by `vouch`, and answers devices by it. So the key that all of them rely on is never in the process that answers them.
- **A statement lasts a day, and the home asks for the next within hours,** so a device whose clock is most of a day fast still takes the one it is shown. Whoever takes the key of an opening can answer for the home until the last statement ends, and no longer.
- **Each generation has one key that answers.** It is in `floor` before the statement is signed, so a Teller that ended and started again in the middle of an opening knows which it was, and refuses another (`another_key`).
- **It moves with the home** (§4.8), and a restored `teller/` has it. A keyring that is lost is not made anew, and neither is this key: the home does not open. There is no other for it, and no message that names a successor.

## 5. Security rules

Every change to Teller must preserve seven security invariants:

1. Every plaintext is wrapped in `Secret<Vec<u8>>` from the moment it is opened and zeroed on drop. Copies made inside `rustls` and `hyper` are erased by process exit, which is why the idle timeout is short.
2. No error, log line, or response holds a secret value, a header the caller supplied, or a decrypted length.
3. The process runs with zero capabilities, `no_new_privs`, a read-only root filesystem, swap disabled for its cgroup, and a `128 MiB` memory limit.
4. Teller opens files only in its own `teller/` directory: at startup, when it persists the floor or a new key of its own, and when its operator asks for what it keeps (§4.8). The one file it reads elsewhere is who the home's Locus is, for each `disclose` (§4.6).
5. Every allocation sized from wire input is capped before the declared size is trusted.
6. Every comparison of a tag, signature, or secret runs in constant time.
7. A job kind returning plaintext credentials does not exist and is never added; `disclose` always seals to a recipient's own key, which the home's Locus signed for.

These boundaries constrain what each compromise exposes:

| Attacker | Can obtain | Cannot obtain |
|---|---|---|
| Compromised `cyfrd` | To answer for the home as its devices ask, by the key of this opening, for at most a day after; requests sent to sealed destinations, with the credential in its sealed place; a disclosable value given away by a run or program it starts for that; whether text it supplies holds a disclosable value or ends in the beginning of one, and by that the value (`mask`) | Any attach-only stored value; a disclosed value out of what it carries, or sealed to a key of its own; a wider destination, or another place in a request; service for an older generation; the home's lasting key, or its word for another key in this opening |
| Hostile upstream | The credential bound to that destination | Any other credential |
| Someone with the database only | Ciphertext envelopes and metadata | Any plaintext value |
| Someone with both the database and `teller/` | Everything (equivalent to a full home snapshot) | — |

## 6. Testing and speed budget

Every change to `crates/teller` or `prima::teller` runs in the **kernel fortress** CI lane with two mandatory review rounds:

| Check | Budget | How |
|---|---|---|
| `cargo test -p teller --lib`: binding, envelope, placement, narrowing, mask | < 1 s | Pure unit tests |
| `cargo test -p teller` | < 10 s | Real Unix socket and local TLS server with a test root (UID separation is tested by real-stack proofs, not unit tests) |
| Vectors | Within crate budget | `teller_wire.json`, `teller_intake.json` (RFC 9180 vectors for the suite; one message of every kind a host seals, with its binding and document; and the messages a seal refuses), `teller_transfer.json` (a home's files as a bundle, sealed and opened to the same bytes; every bundle an import refuses; a typed secret and a bundle that do not open as each other; and what each command prints), `host_api.json` and `locus_backends.json` (what a Locus signs for each recipient, and a value sealed to each), `locus_homes.json` (who the Locus is) |
| Compile-fail | Within crate budget | Rejects printing, cloning, or serializing a `Secret`, or constructing a response from one |
| Property | Within crate budget | For any chunk split of any output, masked text holds no encoded form of the secret; `rewrap` never widens a binding; no input panics the frame reader |
| Canary | Subsystem, < 60 s | Sends a random secret through every job, then searches all logs, answers, errors, and `cyfrd`'s memory image for every encoded form of it |
| Fuzz | Nightly | Frame reader and HTTP response path |

## 7. Test doubles and integration contracts

Because Teller depends only on Prima, it builds independently with nothing to wait for:

- **Frozen first:** `prima::teller` (jobs, answers, `Binding`), `prima::placement`, and `teller_wire.json`.
- **For Sanctum, Opus, and Emissary:** `sanctum::testing::FakeCustody` speaks the same types in process, recording attachment requests and answering from a script.
- **For both trusted hosts:** `teller_intake.json` holds an intake key and, for every kind a person can enter, its binding, its document, and the exact HPKE message for a fixed ephemeral key. The kernel's own code seals against it without a server, and is held to the same bytes.
- **For a provider grant:** the return is pinned by `oauth_return.json` for both hosts, Emissary, and Sanctum ([Prism](prism.md) §4.8). Teller's part is `exchange` in `teller_wire.json`, the same for a `browser` and a `native` grant.
- **For `cyfr-hostd` and Compose:** The command line is `cyfr-teller --dir <folder> --socket <path> --home-uid <uid> --locus-identities <file>`. Without the last, which a home with no Locus leaves out, nothing is disclosed. Exit codes are `0` for clean idle exit and `78` for a refused configuration. The subcommands that move a home (§4.8) print the `CYFR_*=` lines and exit with the codes that `teller_transfer.json` pins.
- **Image self-check:** `cyfr-teller --self-test` seals, rewraps, and opens with a throwaway key and exits cleanly for container image checks.
