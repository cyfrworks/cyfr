# Integration Guide

How to use CYFR as your application backend.

> **See also**: the [Reagent Guide](reagent-guide.md) for building reagents and the [Tincture Guide](tincture-guide.md) for tincture frontends. A reagent is a small program CYFR runs for you in a sealed sandbox; it reaches only what its manifest declares, and CYFR asks you at each guarded call. A tincture is a page that runs in its own sealed frame on your screen; it reaches only what its manifest declares, and CYFR asks you at each guarded call. The Compendium is the catalogue of everything you can run or open here. An entry is anything in the Compendium: a reagent or a tincture. An entry's name begins with its kind: r: for a reagent, t: for a tincture. This guide covers the other side — connecting your app to CYFR via HTTP, serving tinctures, and feeding data to frontend displays.

---

## How CYFR Works as an App Backend

CYFR exposes a single HTTP endpoint that speaks [MCP](https://modelcontextprotocol.io/) (Model Context Protocol) over JSON-RPC 2.0. Your application sends a POST request, CYFR authenticates it, routes it to the right reagent's function, runs it in a sandbox, and returns the result.

```
Your App                         CYFR Server                    Sandbox
───────                         ───────────                    ───────
POST /mcp  ──────────────────>  Authenticate (API key)
  Authorization: Bearer            │
  cyfr_sk_...                      ├── Resolve entry reference
                                   ├── Load its manifest's ceiling (domains, rate limits)
                                   ├── Ask its person at each guarded call
                                   │
                                   └── Execute WASM ──────────>  [Reagent]
                                                                    │
                                   <──────── Result ───────────────┘
  <──── JSON-RPC response ─────
```

Every CLI command that talks to a server (`cyfr run`, `cyfr call`, etc.) uses this same endpoint. AI agents, frontends, backend services, and CI/CD pipelines all use the same interface.

The server has one HTTP endpoint (`:4000`), and three sets of routes share it: `/mcp`, the MCP interface this guide describes; the ingress routes — sign-in and sign-out under `/auth`, tinctures under `/_s` and `/_f`, canvas pages under `/_c`, the health checks under `/api/health`, an execution's event stream (`/api/executions/:id/events`), inbound webhooks (`/hooks`), and a device's channel (`/device`); and the Prism console at `/`. A canvas is the page a thread shows. Each operation, whichever route reaches it, is admitted or refused by one gate against one table of operations, and an operation the table does not declare is refused.

---

## Authentication Methods

CYFR supports two authentication methods. Choose the one that fits your use case:

| Method | When to Use | How It Works |
|--------|-------------|--------------|
| **API Keys** | The CLI, scripts, backends, CI/CD and agents acting as you | `Authorization: Bearer cyfr_sk_...` header |
| **Browser Sessions** | People acting on CYFR's screen: a browser signed in with a passkey, or the CYFR box unlocked with its PIN | A session cookie set by the sign-in |

### API Keys

An API key is how a script, a backend or CI/CD acts as you in your athanor. There is one kind, `cyfr_sk_`: what it may do is fixed when you make it, its permissions ticked from a preset and, if you like, the only tools it may run. Left without tools, it runs any tool. Keep it out of browser code and out of source: anyone holding it acts as you within what it may do, until you revoke it.

A key carries out what you approved and never approves anything itself. A person's interactive acts — talking to Aqua, vault writes, answering a reagent's questions, defining or changing an MCP server, pushing an entry, registering a name, minting push tokens, changing a registry namespace, its tokens or members, filing a report or an appeal — take a signed-in session instead. Of the registry's, claiming a name or a publisher namespace, verifying a publisher namespace, minting push tokens and filing an appeal are requests a key of the person's account signs; the registry's other requests, for a namespace's tokens, members and entries and for reports, go under the person's stored push token, and its public reads, a search and an entry listing among them, under none. `registry.whoami` (`cyfr registry whoami`) lists the push tokens this CYFR holds for the person, by namespace, and names by its id a stored one that no longer opens; it asks the registry nothing, so a token revoked there is still listed, and the next request made under it answers the registry's refusal.

API keys are generated as cryptographically random tokens. CYFR only stores a SHA-256 hash — the raw key is shown once at creation time and cannot be retrieved later.

### Browser Sessions

People act on CYFR's screen. A browser signs in with the person's passkey, and the CYFR box's own screen unlocks with its PIN ([devices-guide.md](devices-guide.md)); either way the browser holds the session as a cookie, and a person's interactive acts (above) are made there. The command line signs no one in: it calls with an API key, passed as `--token <key>` or `CYFR_TOKEN`.

```bash
export CYFR_TOKEN=cyfr_sk_...   # a key made on CYFR's API Keys page
cyfr whoami                     # who the key acts as
```

`CYFR_SESSION_TTL_HOURS` (30 days by default) bounds a browser's sessions, never the box's, which only the box's own channel extends. `session.whoami` answers when the caller's session ends, `session_expires_at` (RFC 3339), or `null` for a caller authenticated by an API key.

### Service-to-service

Backend services and automation authenticate with an API key (`cyfr_sk_`),
narrowed to the tools they run and, for CI/CD, IP-allowlisted. See **API Key
Lifecycle** below.

---

## API Key Lifecycle

### Create

```bash
# Runs tools and reads their runs (the first preset, when --scope is omitted)
cyfr key create --name "node-backend"

# Runs one tool and nothing else, whatever its version
cyfr key create --name "web-reader" --tool "r:local.http"

# Builds and runs reagents and tinctures, from your CI runner's addresses only
# (203.0.113.0/24 is a placeholder: put the range your runner calls from)
cyfr key create --name "ci-builder" --scope "execute,entry_read,storage_read,entry_manage,storage_write" --ip-allowlist "203.0.113.0/24"

# Manages keys and webhooks
cyfr key create --name "key-admin" --scope "admin"
```

The API Keys page offers the same presets.

Or via MCP:

```json
{
  "jsonrpc": "2.0", "id": 1, "method": "tools/call",
  "params": {
    "name": "key",
    "arguments": {
      "action": "create",
      "name": "web-reader",
      "tools": ["r:local.http"]
    },
    "_meta": {
      "io.modelcontextprotocol/protocolVersion": "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities": {}
    }
  }
}
```

Making a key asks for the person's fresh confirmation first: the first call answers `-33505` `confirmation_required` ([Error Responses](#error-responses)), and once the person confirms it, the same body repeated with the answer's id beside the protocol fields, `"cyfr/confirmationId": "cnf_…"` in `params._meta`, makes the key. On a terminal, `cyfr key create` shows the request and waits for Enter: pressed once you have confirmed, it repeats the call for you; Ctrl-C there withdraws the request.

Response (the raw key is shown **only once**):

```json
{
  "api_key": "cyfr_sk_aBcDeFgHiJkLmNoPqRsTuVwXyZ012345",
  "name": "web-reader",
  "scope": ["execute", "entry_read", "storage_read"],
  "tools": ["r:local.http"],
  "created_at": "2025-02-13T..."
}
```

### Available Scopes

A key's permissions control what operations it can perform. Each is shown on the API Keys page by what it lets a key do:

| Scope | On the Page | What It Allows |
|-------|-------------|----------------|
| `execute` | Run tools | Run reagents, manage schedules, compile builds |
| `entry_read` | Read the metadata and files of reagents and tinctures, discover published ones and list the models Aqua can use | Get an entry's blobs, discover entries |
| `storage_read` | Read files, runs and logs | View execution records, a run's events and logs, call logs, enforcement logs, retention config; a key's own runs need it |
| `entry_manage` | Add, reset and delete reagents and tinctures | Pull, create, fork, reset and delete entries. Publishing, deprecating or yanking one, and changing a registry name, its tokens or its members, take a person signed in. |
| `storage_write` | Write files itself, while a reagent it runs asks you first | Set retention policies; write, move and delete files, and withdraw a file you offered. Aqua's own files are among them, its instructions, its crew and its scrolls, so a key that may write files can change how Aqua works. A scroll is a set of written instructions Aqua follows. A run the key starts is not held to this: the reagent asks you before it writes, and what you answer decides |
| `admin` | Manage keys, webhooks, programs and MCP servers | API keys (make, replace, revoke, list); webhooks (make, change, revoke, replace the secret, list, get); saved programs and MCP servers (get, test, refresh, enable, disable, delete, and restart for a program; adding or changing one takes a person signed in); `system.notify`; retention cleanup. With `storage_read` too, `resource.read` reaches every stored root. |
| `vault_read` | List OAuth clients | `oauth.list`: the names of the OAuth providers the athanor has client credentials for, who stored them and when; never the secret |

A name outside this table is refused when the key is made.

#### Presets

A key's permissions are ticked from a preset; the first is what a key made without permissions holds:

| Preset | Permissions |
|--------|-------------|
| Run tools and read their runs | `["execute", "entry_read", "storage_read"]` |
| Build reagents and tinctures | `["execute", "entry_read", "storage_read", "entry_manage", "storage_write"]` |
| Manage keys, webhooks, programs and MCP servers | `["admin"]` |

#### Tools

`tools` names the only tools a key may run: each an entry reference without its version (`r:local.http`), so the key keeps running it across updates, or an outside server's tool by the name `tools/list` gives it (`greeter:hello`). What a named tool runs as its own dependencies runs on its own manifest, and asks you as any run does. A run of any other tool (started, streamed or retried with the key), the route of a tincture not named, and a call to an outside tool not named are refused, and `tools/list` shows the key only the outside tools it names: "This API key may run only the tools named when it was made, and this is not one of them." What runs later is held to the same list: the key makes, changes, resumes or re-resolves a schedule, binds a feed, and makes, changes or rotates a webhook only for a reagent it names, and makes, changes and resumes no line for Aqua. What the key may read, pause, delete or build is not narrowed by it. Left empty, the key runs any tool.

### IP Allowlist

Restrict which IPs can use a key (recommended for CI/CD):

```bash
cyfr key create --name "ci" --ip-allowlist "203.0.113.0/24,10.0.0.1"   # placeholders: your runner's addresses
```

Supports exact IPs and CIDR notation. Both IPv4 and IPv6 are supported.

### Rotate

```bash
cyfr key rotate react-app
```

Returns a new key with the same permissions and tools, and invalidates the old one. Nothing changes what a key may do: to change it, make a new key and revoke this one.

### Revoke

```bash
cyfr key revoke react-app
```

### List

```bash
cyfr key list
```

Lists all keys with their name, permissions (`scope`), tools and creation date. Raw key values are never shown — only the 12-character prefix (e.g., `cyfr_sk_aBcD...`).

---

## API Keys vs the Vault

Two different credential types serve two different purposes: API keys authenticate your **app** to **CYFR**; **vault entries** hold the credentials **reagents** use to reach third-party APIs. A vault entry serves a reagent through its person's answer — the reagent names a *role* (a manifest `need`), the person's answer to its credential line picks which vault entry serves it, and the reagent only ever sees the fields it reads, never the vault entry itself.

| | API Keys | Vault entries (`api_key` / `bundle`) | Vault entries (`oauth`) |
|---|----------|-----------------------------------|----------------------|
| **Purpose** | Authenticate your **app** to **CYFR** | Authenticate **reagents** to **service APIs** | Authenticate **reagents** to **user-scoped APIs** |
| **Example** | `cyfr_sk_...` in your backend's env | `STRIPE_API_KEY=sk-live-...` | Google/Slack grants |
| **Who uses it** | Your app (in the `Authorization` header) | Reagents (the host attaches the entry, or the reagent reads it when its need discloses it) | Reagents (via `cyfr:host/secrets`'s `token`) |
| **Stored where** | Your app's environment | CYFR's vault (sealed, encrypted at rest) | CYFR's vault (sealed, encrypted at rest) |
| **Managed by** | `cyfr key create/revoke/rotate` | `vault` verbs + the Vault page; picked by the person's answer at a run's credential line | `vault.authorize` (browser sign-in) + `oauth.set_client` (provider app creds); picked by the person's answer |
| **Lifecycle** | Static — set once | Static — rotate without asking again | Dynamic — host auto-refreshes |

**Example flow:**

```
Your React App                    CYFR                        Stripe API
────────────                     ────                        ──────────
POST /mcp
  Authorization: Bearer          Validates your API key
  cyfr_sk_abc123...              (authenticates your app)
  Body: run stripe reagent   ──>
                                 Attaches STRIPE_API_KEY from
                                 the vault entry the person
                                 allowed always for this key
                                                          ──> GET /v1/charges
                                                              Authorization: Bearer
                                                              sk-live-xyz789...
                                 <── Result ──────────────────
  <── JSON-RPC response ────
```

A run your key starts is one nobody watches: its first request to Stripe asks the person on a card and stops there ([A run that asks](#execution-event-streaming)). Once they answer it always for your key, naming the entry, that always covers its later runs that ask the same and use the entry chosen there, if any, with no card; a run that names another entry, a gone one included, asks.

---

## Connecting from Your App

### HTTP Request Format

All requests go to a single endpoint:

```
POST /mcp HTTP/1.1
Host: h-<16 characters>.localhost:4000
Content-Type: application/json
Accept: application/json, text/event-stream
MCP-Protocol-Version: 2026-07-28
Mcp-Method: tools/call
Mcp-Name: execution
Authorization: Bearer cyfr_sk_...
```

The body is a JSON-RPC 2.0 message. Every request declares its own protocol
version and the capabilities of the client sending it — there is no handshake,
so there is nowhere else to say it:

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "method": "tools/call",
  "params": {
    "name": "execution",
    "arguments": {
      "action": "run",
      "reference": "r:local.http:2.0.4",
      "function": "api#read",
      "args": {"url": "https://example.com"}
    },
    "_meta": {
      "io.modelcontextprotocol/protocolVersion": "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities": {},
      "io.modelcontextprotocol/clientInfo": {"name": "my-app", "version": "1.0.0"}
    }
  }
}
```

`Mcp-Method` and `Mcp-Name` mirror `method` and `params.name` into headers so a
gateway can route and rate-limit without parsing the body. The server checks
that they agree with the body and refuses the request with `-32020` if they do
not — a header that can disagree with what the server executes is worse than no
header at all. `Mcp-Name` carries `params.uri` for `resources/read`, and is
omitted entirely for methods that name no subject.

### Response Format

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "result": {
    "resultType": "complete",
    "content": [
      {
        "type": "text",
        "text": "{\"status\":\"completed\",\"execution_id\":\"exec_01234567-...\",\"result\":{...}}"
      }
    ],
    "isError": false,
    "_meta": {
      "io.modelcontextprotocol/serverInfo": {"name": "CYFR", "version": "<release>"}
    }
  }
}
```

Every result carries `resultType`. It is always `"complete"`; treat any
value you do not recognise as an error rather than assuming the result is
finished.

### Required Headers

| Header | Value | When |
|--------|-------|------|
| `Content-Type` | `application/json` | Always |
| `Accept` | `application/json, text/event-stream` | Always |
| `MCP-Protocol-Version` | `2026-07-28` | Always — must equal the `_meta` version |
| `Mcp-Method` | the request's `method` | Always |
| `Mcp-Name` | `params.name`, or `params.uri` for `resources/read` | Methods that name a subject |
| `Authorization` | `Bearer cyfr_sk_...` | Always, unless calling a public action |

A value that is not plain visible ASCII travels Base64-encoded in the
specification's sentinel form, `=?base64?<encoded>?=`, and the server decodes it
before comparing against the body.

### There Is No Session To Establish

Protocol `2026-07-28` has no `initialize` handshake and no `Mcp-Session-Id`.
Every request authenticates itself and declares its own version, so:

- There is no `initialize` call to make. Sending one returns `404` with
  `-32601`.
- The server never mints or echoes a session id. Do not look for one.
- `Authorization: Bearer cyfr_sk_...` goes on **every** request. An API key is
  the one credential accepted there, checked against the database on each
  call, so revoking it takes effect on the very next call. Any other bearer,
  a browser's sign-in among them, is refused exactly as a wrong key is.

### Discovering What A Server Speaks

Optional. A client may call any method directly and handle
`-32022 UnsupportedProtocolVersion`, which carries the supported list. If you
would rather ask up front:

```json
{"jsonrpc": "2.0", "id": 1, "method": "server/discover",
 "params": {"_meta": {"io.modelcontextprotocol/protocolVersion": "2026-07-28",
                      "io.modelcontextprotocol/clientCapabilities": {}}}}
```

The result carries `supportedVersions`, `capabilities`, `instructions`, and the
caching hints below.

### Caching

`server/discover`, `tools/list`, `resources/list`, `resources/templates/list`
and `resources/read` return `ttlMs` and `cacheScope`. `ttlMs` is how long you
may treat the answer as fresh; `cacheScope` is `"private"` when the answer
depends on who asked — CYFR filters the tool list by the caller's permissions,
so a shared cache must not serve one caller's list to another.

### Error Responses

A key CYFR does not know is refused with HTTP 401 and `WWW-Authenticate: Bearer` before the body is read, so the error carries no request id:

```json
{
  "jsonrpc": "2.0",
  "id": null,
  "error": {
    "code": -33002,
    "message": "Invalid API key"
  }
}
```

**CYFR error codes.** These are CYFR's own; with the standard codes in the
table after them they are every code the server can put on the wire.

| Code | Name | Meaning |
|------|------|---------|
| -33001 | `auth_required` | Not authenticated — tool requires login (see [Public Tools](#public-tools-no-auth-required) for exceptions) |
| -33002 | `auth_invalid` | Invalid API key or token |
| -33004 | `insufficient_permissions` | Key scope doesn't cover this action, the caller is not a platform admin, or the IP is not in the allowlist |
| -33100 | `internal` | The call failed for a reason the server could not confirm — check before retrying |
| -33101 | `conflict` | The state moved on — read it again and retry |
| -33102 | `not_owner` | This server does not currently own its control plane — retry shortly |
| -33103 | `unavailable` | A service the call needs could not answer — retry shortly |
| -33104 | `corrupt` | Stored data does not match what was recorded; retrying will not help |
| -33105 | `timeout` | The call timed out |
| -33106 | `uncertain` | The call may or may not have taken effect — check before retrying |
| -33304 | `rate_limited` | Too many requests — back off and retry. Honour `Retry-After` when present |
| -33305 | `request_cancelled` | The call was cancelled |
| -33501 | `setup_required` | Something the person sets up first is missing — a key, a model, the CYFR's own setup; the message says what |
| -33505 | `confirmation_required` | A sensitive change waits for the person's fresh confirmation and nothing was changed; `error.data.payload.id` is the asking client's own secret for this request — keep it, and never log or show it. The person confirms it with a fresh proof; `confirmation.pending` lists the pending confirmation by its ref, never by that id, and names the client that asked. Once it is confirmed, repeat the same `tools/call` with `params._meta["cyfr/confirmationId"]` set to that id, never as an argument: a repeat before the proof answers the same id and changes nothing, and a value not spelled `cnf_` and 43 base64url characters is refused `-32602` at HTTP 400 ([Typed errors](#typed-errors)). `params._meta["cyfr/confirmationWithdraw"]` `true` beside that id withdraws the request instead ([Error Responses](#error-responses)); any other value, or one with no id beside it, is refused the same way |

`-33304` is the one to branch on for backoff; `-33505` is a fresh
confirmation's signal, whose `error.data` payload is described under
[Typed errors](#typed-errors). The `-331xx`
band answers a `resources/read` by the class of its refusal; a store that
cannot answer is `-33103`, never a missing resource.

A call refused before its tool ran is a JSON-RPC error by the class of its
refusal: a failed validation of the arguments, an unknown tool or a missing
`name` is `-32602` at HTTP 400. An authentication, permission or confirmation
refusal keeps its code wherever it was raised. Every JSON-RPC error `/mcp`
answers names its refusal's class in `error.data["cyfr/refusalClass"]` too: a
credential refused before the call was read, a request that could not be read
(`invalid_argument`) and an unknown method (`not_found`) among them, on the
listen stream as on any other answer; a pending confirmation's `error.data` is
its signal, whose tag is its class. Everything else a tool refuses
once it ran arrives as a **successful** JSON-RPC response whose
`result.isError` is `true`, whose content carries the sentence, and whose
`result._meta["cyfr/refusalClass"]` names the refusal's class, such as
`invalid_argument`, `not_found` or `unavailable` — including an entry that
does not resolve and a registry that is unreachable. Branch on
`result.isError` and that class for those, not on a code. Under `--json` the
command line prints either kind of refusal on standard error as one object,
`{"class": "unavailable", "message": "..."}`, and exits 1 as it does without;
a refusal `cyfr shell` meets on its device channel prints the same way. A run
that was started and broke also names its id: in
`result._meta["cyfr/executionId"]`, and as the object's `execution_id`.

**Standard codes.** JSON-RPC's own, and the ones MCP reserves:

| Code | Name | HTTP | Meaning |
|------|------|------|---------|
| -32700 | `parse_error` | 400, 415 | The body is not parseable JSON, or not sent as `application/json` |
| -32600 | `invalid_request` | 400, 405, 413 | Not a single JSON-RPC request: a batch, an HTTP method other than `POST`, or a body over the size limit |
| -32601 | `method_not_found` | 404 | Unknown method |
| -32602 | `invalid_params` | 400 | The arguments do not validate, the tool is unknown, or a required field is missing |
| -32603 | `internal_error` | 500 | The request's handler failed before it could answer |
| -32002 | `resource_not_found` | 400 | `resources/read` of a resource that does not exist |
| -32020 | `header_mismatch` | 400 | A required MCP header is missing or disagrees with the body ([Required Headers](#required-headers)) |
| -32022 | `unsupported_protocol_version` | 400 | The message lists the revisions the server speaks |

> **MCP Tool Reference**: For a complete mapping of CLI commands to MCP tool/action pairs (useful when building HTTP integrations), see [CLI → MCP Tool Reference](reagent-guide.md#cli--mcp-tool-reference) in the Reagent Guide.

### Public Tools (No Auth Required)

Almost every tool call requires authentication. An uncredentialed caller
reaches exactly the actions annotated `auth: :anonymous`, and no others —
the same set `tools/list` shows them, because discovery and dispatch read
one annotation. It is short:

| Tool | Actions | Why Public |
|------|---------|------------|
| `session` | `logout`, `read_resource` | `logout` ends only the caller's own session, which a caller of `/mcp` never holds: a key's call is told so; `read_resource` tells a caller only its own identity and permissions. A protected device introduces itself on its own channel and spends its unlock's ticket at its own HTTP entry, never through these ([devices-guide.md](devices-guide.md)) |
| `system` | `status` | Health checks |

That is the whole list, and it does **not** widen on a server without an
auth provider: a request with no credential is an unauthenticated context
either way. In particular `entry.search`/`inspect`/`categories`,
`aqua.list`/`get`, and the `registry` identity actions all need an API key.

MCP resources follow the same rule. `resources/list` and
`resources/templates/list` are open metadata, but a `resources/read` is
admitted by the one operation that declares the URI's scheme, through the
same gate as a tool call: `compendium://` by `entry.read_resource`
(`entry_read`), `opus://` by `execution.read_resource` and `arca://` by
`resource.read` (both `storage_read`), and `sanctum://identity` and
`sanctum://permissions` by `session.read_resource`, the one resource read an
uncredentialed caller may make. A read the gate refuses for authentication
or permission answers the same `-33001` or `-33004` a tool call gets; a
missing file answers the JSON-RPC `-32002` resource error; a malformed URI,
an unknown scheme or a path outside the caller's roots `-32602` (invalid
params); and any other refusal the code of its class in the table above.

A second tier sits between public and fully authenticated: actions
annotated `auth: :signed_in` serve an authenticated caller whose person
has not yet claimed a namespace: the registry's policy reads
(`registry.legal_version`, `registry.legal_page`). Those are not public —
they need a key — but they do not need a claimed identity.

Everything else — `execution.*`, `build.*`, `schedule.*`, `vault.*`, `oauth.*`, `key.*`, `webhook.*`, `question.*`, `record.*`, `call_log.*`, `policy_log.*`, `decision.*`, `retention.*`, `entry.push`, `entry.pull`, `entry.create`, `entry.delete`, `entry.get_blob`, `entry.discover`, `entry.read_resource`, `resource.read`, `system.notify` — returns error code `-33001` (`auth_required`) to a call that carries no API key.

---

## Example Scenarios

### A Script with a Key Narrowed to One Tool

A key acts as you, so it never goes into browser code. Narrowed to the one tool a script calls, a leaked key runs that tool and nothing else.

```javascript
const CYFR_URL = "https://your-cyfr-server.example.com/mcp";
const CYFR_KEY = process.env.CYFR_TOKEN; // cyfr_sk_..., made with --tool r:local.http
const PROTOCOL_VERSION = "2026-07-28";

async function runReagent(reference, fn, args = {}) {
  const response = await fetch(CYFR_URL, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "Accept": "application/json, text/event-stream",
      "MCP-Protocol-Version": PROTOCOL_VERSION,
      // Mirror the routed fields; the server refuses a header that disagrees.
      "Mcp-Method": "tools/call",
      "Mcp-Name": "execution",
      "Authorization": `Bearer ${CYFR_KEY}`,
    },
    body: JSON.stringify({
      jsonrpc: "2.0",
      id: 1,
      method: "tools/call",
      params: {
        name: "execution",
        arguments: { action: "run", reference, function: fn, args },
        _meta: {
          "io.modelcontextprotocol/protocolVersion": PROTOCOL_VERSION,
          "io.modelcontextprotocol/clientCapabilities": {},
        },
      },
    }),
  });
  return response.json();
}

// Call one of a reagent's functions with its arguments
const result = await runReagent("r:local.http:2.0.4", "api#read", { url: "https://example.com" });
```

### Node.js Backend with a Key

Keys live in environment variables, never in source code.

```javascript
// CYFR's address with /mcp: on its own machine, the private address
// `cyfr access status` prints, http://h-<16 characters>.localhost:4000/mcp.
const CYFR_URL = process.env.CYFR_URL;
const CYFR_KEY = process.env.CYFR_SECRET_KEY; // cyfr_sk_...
const PROTOCOL_VERSION = "2026-07-28";

async function cyfr(toolName, args) {
  const res = await fetch(CYFR_URL, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "Accept": "application/json, text/event-stream",
      "MCP-Protocol-Version": PROTOCOL_VERSION,
      "Mcp-Method": "tools/call",
      "Mcp-Name": toolName,
      "Authorization": `Bearer ${CYFR_KEY}`,
    },
    body: JSON.stringify({
      jsonrpc: "2.0",
      id: Date.now(),
      method: "tools/call",
      params: {
        name: toolName,
        arguments: args,
        _meta: {
          "io.modelcontextprotocol/protocolVersion": PROTOCOL_VERSION,
          "io.modelcontextprotocol/clientCapabilities": {},
        },
      },
    }),
  });

  const data = await res.json();
  if (data.error) throw new Error(`CYFR error ${data.error.code}: ${data.error.message}`);
  return data.result;
}

// Run a reagent's function
const result = await cyfr("execution", {
  action: "run",
  reference: "r:local.json-transform:1.0.0",
  function: "api#transform",
  args: { data: [1, 2, 3] },
});

// Search for reagents
const reagents = await cyfr("entry", {
  action: "search",
  query: "sentiment analysis",
  kind: "r",
});
```

### CI/CD with a Build Key

CI/CD compiles and runs reagents, which need `execute`: give it a key made from the "Build reagents and tinctures" preset, with an IP allowlist naming the addresses your runner calls from (the `ci-builder` key above). A key of `admin` alone can do neither. GitHub's hosted runners call from GitHub's published Actions ranges, which are many and change, so a fixed allowlist fits a runner with a fixed address, such as a self-hosted one.

**CLI-based (recommended):**

```yaml
# GitHub Actions example
jobs:
  deploy-reagent:
    runs-on: self-hosted   # a runner with a fixed address, the one the key's allowlist names
    steps:
      - uses: actions/checkout@v4

      - name: Build and test the reagent
        env:
          CYFR_TOKEN: ${{ secrets.CYFR_KEY }}
        run: |
          cyfr --url https://your-cyfr-server.example.com build compile r:local.my-tool:0.1.0
          cyfr --url https://your-cyfr-server.example.com run r:local.my-tool:0.1.0 api#check --args '{"test": true}'
```

**Raw HTTP alternative:**

```yaml
# GitHub Actions example
jobs:
  deploy-reagent:
    runs-on: self-hosted   # a runner with a fixed address, the one the key's allowlist names
    steps:
      - uses: actions/checkout@v4

      - name: Compile the reagent
        env:
          CYFR_URL: ${{ secrets.CYFR_URL }}
          CYFR_KEY: ${{ secrets.CYFR_KEY }}  # cyfr_sk_..., made from "Build reagents and tinctures"
        run: |
          curl -X POST "$CYFR_URL/mcp" \
            -H "Content-Type: application/json" \
            -H "Accept: application/json, text/event-stream" \
            -H "MCP-Protocol-Version: 2026-07-28" \
            -H "Mcp-Method: tools/call" \
            -H "Mcp-Name: build" \
            -H "Authorization: Bearer $CYFR_KEY" \
            -d '{
              "jsonrpc": "2.0",
              "id": 1,
              "method": "tools/call",
              "params": {
                "name": "build",
                "arguments": {
                  "action": "compile",
                  "reference": "r:local.my-tool:0.1.0"
                },
                "_meta": {
                  "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                  "io.modelcontextprotocol/clientCapabilities": {}
                }
              }
            }'
```

> **CI/CD tips**: Use `cyfr build toolchains` to verify the builds service has the required compilation toolchain. Use `cyfr build validate` to validate a pre-compiled WASM binary without compiling from source.

### Python Backend

```python
import requests
import os

# CYFR's address with /mcp: on its own machine, the private address
# `cyfr access status` prints, http://h-<16 characters>.localhost:4000/mcp.
CYFR_URL = os.environ["CYFR_URL"]
CYFR_KEY = os.environ["CYFR_SECRET_KEY"]  # cyfr_sk_...
PROTOCOL_VERSION = "2026-07-28"

def cyfr_call(tool_name, arguments):
    response = requests.post(
        CYFR_URL,
        headers={
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
            "MCP-Protocol-Version": PROTOCOL_VERSION,
            "Mcp-Method": "tools/call",
            "Mcp-Name": tool_name,
            "Authorization": f"Bearer {CYFR_KEY}",
        },
        json={
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": {
                "name": tool_name,
                "arguments": arguments,
                "_meta": {
                    "io.modelcontextprotocol/protocolVersion": PROTOCOL_VERSION,
                    "io.modelcontextprotocol/clientCapabilities": {},
                },
            },
        },
    )
    data = response.json()
    if "error" in data:
        raise Exception(f"CYFR error {data['error']['code']}: {data['error']['message']}")
    return data["result"]

# Run a reagent's function
result = cyfr_call("execution", {
    "action": "run",
    "reference": "r:local.http:2.0.4",
    "function": "api#read",
    "args": {"url": "https://example.com"},
})
```

---

## Building an Application on CYFR

The examples above show CYFR as a tool server your app calls into. But reagents map directly
to traditional backend architecture — a reagent that calls others is your controller, a reagent
that calls a service is your service client, a reagent that only computes is your utility. When
your business logic is HTTP API calls and data transformations, CYFR can serve as the primary backend.

### Reagents in an Application

If you're coming from a Next.js or Express backend, here's how your code maps to reagents:

| Traditional Backend | Reagent | Reference |
|---------------------|---------|-----------|
| `app/api/users/route.ts` (API route) | calls the reagents below | `r:local.users-api:0.1.0` |
| `lib/supabase.ts` (DB client) | calls a service with a credential CYFR attaches | `r:local.supabase:0.2.0` |
| `lib/stripe.ts` (payment client) | calls a service with a credential CYFR attaches | `r:local.stripe:0.1.0` |
| `lib/validators.ts` (input validation) | computes, reaching nothing | `r:local.user-validator:0.1.0` |
| `lib/pricing.ts` (pure calculation) | computes, reaching nothing | `r:local.price-calculator:0.1.0` |

Every one is the same kind of entry. What sets them apart is what each manifest declares:

- **Calls an external service?** → the hosts it reaches (`caps.egress`) and the credential it needs (`needs`), which CYFR attaches to the request
- **Pure computation, no side effects?** → nothing: a reagent asking for nothing reaches nothing
- **Coordinates other reagents?** → each reagent it calls, named in its manifest's `dependencies.static`; each is an edge of its manifest, and it runs them side by side with the Component Model's async calls

### Naming Conventions

- **Reagents that coordinate** — name by resource: `users-api`, `orders-api`, `auth-api`
- **Reagents that call a service** — name by service: `supabase`, `stripe`, `sendgrid`
- **Reagents that compute** — name by function: `user-validator`, `price-calculator`, `markdown-renderer`

```
data/athanors/{athanor_id}/entries/local/r/
├── users-api/0.1.0/
├── orders-api/0.1.0/
├── supabase/0.2.0/
├── stripe/0.1.0/
├── user-validator/0.1.0/
└── price-calculator/0.1.0/
```

> Use `cyfr new reagent <name>` to scaffold each one. See the [Reagent Guide](reagent-guide.md) for details.

### Execution Event Streaming

For long-running reagents (e.g., agentic loops), CYFR supports real-time event streaming so frontends can show progressive updates instead of waiting for the full result.

**Starting a streaming execution:**

Use `execution.run_stream` instead of `execution.run`. It returns as soon as the run is admitted, with an `execution_id` and `stream_url`; a run that admission refuses is answered with that refusal and leaves what `execution.run` leaves when it is refused, and no stream is opened:

```json
{
  "action": "run_stream",
  "reference": "r:local.agent:0.4.0",
  "function": "api#run",
  "args": {"task": "Build a REST API"}
}
// Response:
{"execution_id": "exec_abc123", "stream_url": "/api/executions/exec_abc123/events"}
```

**Consuming events via SSE:**

Connect to the SSE endpoint to receive events as the reagent runs:

```bash
curl -N -H "Authorization: Bearer $CYFR_TOKEN" http://h-<16 characters>.localhost:4000/api/executions/exec_abc123/events
```

Events use standard SSE format with `event:` set to the event type. An execution's lifecycle (`execution.started`, `execution.completed`, `execution.failed`, `execution.cancelled`, `execution.lapsed`, `execution.result_lost`) is durable — each is a numbered row, and its `id` is that number. What a reagent streams while it runs (`emit`) is a delta under the last durable event: its `id` is `<durable>.<n>`, and deltas are not replayed after a server restart.

```
id: 1
event: execution.started
data: {"attempt":"att_..."}

id: 1.1
event: emit
data: {"kind":"turn_start","turn":1}

id: 1.2
event: emit
data: {"kind":"text_delta","content":"Here's my approach...","turn":1}

id: 2
event: execution.completed
data: {"duration_ms":15234,"outcome":"ok","status":"completed"}
```

The endpoint supports `Last-Event-ID` for reconnection — either form of id — and sends keep-alive comments every 15 seconds. Durable events are delivered in the order they were numbered, whatever order they were published in. The connection closes on the terminal lifecycle event.

Reading a run needs `storage_read` beside `execute`: the stream, `execution.logs`, `execution.cancel` and `execution.retry` refuse a credential without it as `forbidden`, naming the permission, whatever id it asks for. With it, an unknown run and another athanor's are both `not_found`.

**A run that asks.** A run waits on its person's card at each guarded call no answer of theirs covers ([Questions](#questions-question-tool)). One your app starts with a key is a run nobody watches: at such a line it ends there, failed, and its answer, classed `confirmation_required`, and its stream's terminal `execution.failed` carry one sentence, naming the reagent and what it asked:

> The run stopped at a question: http wanted to reach example.com. Its card went to your screens in CYFR, where you answer it.

The card stays for the person. An always they give there for your key covers its later runs that ask the same and use the entry chosen there, if any, with no card; a run that names another entry, a gone one included, asks.

### Scheduling Recurring Executions

CYFR supports cron-based scheduling for recurring runs of a reagent's function. A person makes a schedule on the Schedules page, or with the MCP `schedule` tool's `create`; Aqua's `create` of a reagent's schedule makes nothing itself but offers that page's form, filled in, as a link under the person's chat, and the person's **Create** makes it; the page's **Edit** changes its name, time, input and what it runs, and the `cyfr schedule` CLI commands list, update, pause, resume and delete them. A schedule's runs are its creator's: each fire's questions go to them, and a run a schedule starts is one nobody watches, so a line no answer covers stops it there and leaves its card for its creator. A key may make, re-point (`schedule.update`'s `reference`) and remove a reagent's schedule, one made with named `tools` only of a reagent they name; only a line for Aqua and a schedule Aqua set need the person, signed in or through their turn. `cyfr schedule update` changes the name, the time, the input and the missed-run policy.

**Creating a schedule via MCP:**

```json
{
  "jsonrpc": "2.0", "id": 1, "method": "tools/call",
  "params": {
    "name": "schedule",
    "arguments": {
      "action": "create",
      "name": "daily-report",
      "cron_expression": "0 9 * * *",
      "reference": "r:local.report:1.0.0",
      "input": {"function": "api#daily", "args": {"format": "summary"}},
      "missed_runs": "catch_up",
      "catch_up_limit": 3
    },
    "_meta": {
      "io.modelcontextprotocol/protocolVersion": "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities": {}
    }
  }
}
```

A schedule's `input` is the call it makes, `{"function": …, "args": {…}}`, read strictly: nothing else may stand beside the two. A schedule that holds a line for Aqua keeps `{"line": …}`. A `create` names its `input` and a time (`cron_expression` or `at`); one that names neither, or calls a function its reagent does not have, is refused, a tincture's request before the person is asked. The function's arguments are checked when it runs.

**Where its answers go:** a run's answer comes back to its schedule, which keeps who set it (`set_by`: `agent:<name>`, `person`, `tincture:<publisher>.<name>` or `key:<id>`) and passes it on to them, once. One Aqua set, or asked the person for on the form, starts one turn of Aqua's in the workspace thread it was asked for in, or else the person's daily thread, which hands it on where a crew member's turn asked (`maker`). One the person set shows them a card on every screen, until they close it. One they approved for an app is that app's to read, on `schedule_answers.changes` ([Feeds](#feeds-feed-tool)), with no card, and nothing waits for the app. One a key set goes to nobody: read its runs. An answer that is null or blank, or the same as the last one that went, goes to nobody; an error the function answers goes, though its run completed, and so does a run that failed, but a run that stopped at a question brings the person that question's card alone, unless its schedule was for one time. An answer for Aqua waits while a turn runs or waits in the thread, not for what a program left running there, and only the newest waits. `quiet: true` at `create` or `update`, the form's tick cleared, keeps the answers with the runs. Changing what the schedule runs, setting `quiet` or deleting it drops an answer still waiting. A schedule for one time stays until its answer went. One Aqua cannot be given, its thread archived since, is said on the schedule (`refused`) and where a failed schedule shows, until its person changes what it runs, sets `quiet` or deletes it, or a later answer goes. What a schedule Aqua set runs, when, and whether it is `quiet`, only its person changes, signed in or through their turn.

The person's own waiting answers are `schedule.answers`, and `schedule.close_answer` closes one: both the person's, from their session or a paired device, never a key, a frame or a running chain.

The shipped `r:local.github-actions` answers what GitHub's checks have to tell, and null otherwise. These arguments of `create` follow one workflow on a branch, every five minutes:

```json
{
  "action": "create",
  "name": "cpython-tests",
  "cron_expression": "*/5 * * * *",
  "reference": "r:local.github-actions:1.1.0",
  "input": {
    "function": "api#watch",
    "args": {"repository": "python/cpython", "follow": {"branch": "main"}, "workflow": "Tests"}
  }
}
```

`follow` is one of `{"branch": …}`, `{"pull-request": …}`, `{"commit": …}` and `{"run": …}`; without `workflow` every run counts, and `"use-key": true` sends the person's GitHub key, which a private repository needs.

**What it may do:** the Schedules page asks, with the schedule, each line the reagent's manifest reaches: always for this schedule, for its next run alone, or left to the run, which stops at it. The answer for the next run is for every question of the first run that starts after it, whenever that is, and for no other.

**Changing, listing and deleting through the tool:** `update` names the `definition` the caller read (`get` and `list` answer it) and is refused when the schedule changed since, or when it names none; what it does not name it leaves as it stands. `list` answers a page, newest made first, with `more` (whether more remain) and `next_offset` (the `offset` to ask for next); `order: "next_run"` lists the active schedules that will run, soonest of all first. `delete` and the `feed` tool's `remove` answer what they took, by id and name; at a terminal the command line shows the act's sentence and asks for the schedule's name or the feed's binding typed before either destroys, and a script with no terminal runs unasked and prints what went.

**Missed runs:** `missed_runs` declares what becomes of due times the server missed while it was down. `skip`, the default, fires none of them: the schedule resumes at its next time. `catch_up` fires up to `catch_up_limit` of them (1 to 24, required with `catch_up` and refused with `skip`), oldest first, one after another, then resumes at its next time; a restart part-way through carries on where it stopped. A due time is missed only when it is more than about half a minute late, so a schedule that fires a few seconds late fires as usual under either policy. A due time a `forbid` schedule held back that long behind its previous, still running, run is missed too. Each due time fires at most once. `schedule.update` takes the same two arguments, and `schedule.get` and `schedule.list` show them.

**Cron expression format:** 5-field standard cron — `minute hour day-of-month month day-of-week`. Supports `*` (any), ranges (`1-5`), steps (`*/15`), and lists (`1,3,5`). Minimum interval is 1 minute.

| Expression | Meaning |
|------------|---------|
| `*/5 * * * *` | Every 5 minutes |
| `0 9 * * *` | Daily at 9:00 AM |
| `0 */2 * * 1-5` | Every 2 hours on weekdays |
| `30 8 1 * *` | 8:30 AM on the 1st of each month |

**Managing schedules:**

```bash
cyfr schedule list
cyfr schedule pause <schedule_id>
cyfr schedule resume <schedule_id>
cyfr schedule delete <schedule_id>
```

`cyfr schedule list` says when more remain (`--offset` names where to start). `cyfr schedule update` reads the schedule first and sends the definition it read. `--missed-runs` and `--catch-up-limit` declare the same policy on it, as the Schedules page does for a new schedule:

```bash
cyfr schedule update <schedule_id> --missed-runs catch_up --catch-up-limit 3
cyfr schedule update <schedule_id> --missed-runs skip
```

**Constraints:** An athanor holds at most the operator's `max_schedules_per_athanor` schedules, a paused one included (1,000 unless the operator sets it, and 0 removes the ceiling). Minimum interval is 1 minute.

**Running a failed run again:** `execution.retry` takes the `execution_id` of a failed run a schedule or a feed started and runs it again as a new run with the same pinned reagent and the input it was given. It answers as soon as the new run is admitted, `{"status": "accepted", "execution_id": …, "retry_of": …}` with the new run's id and the failed run, which stands as it was; the new run goes on by itself as a run a schedule fired does, and its outcome, completed, failed or cancelled, is the run's own, on its record and on `runs.changes`, never the retry's answer. The new run is the caller's own, recording the caller's origin. It refuses another athanor's run as not found, a run that did not fail and a run anything but a schedule or a feed started as conflicts (only those runs are repeated exactly from what they recorded: no launch's sources and no named account), a run whose outcome is uncertain as a conflict (its attempt ended without the run's own failure, such as a lapse, a lost result or a restore, so it may have completed what it did and is not known to have failed), and a run whose input is no longer kept as unavailable, each with nothing run.

### Call Log

Each call recorded as an admission decision in an athanor (see below for which calls are) has a row in the call log under the same call ID: where it came in (`via`: `mcp`, `api`, `screen`, `device`, `frame`, `webhook`, `schedule`, `assistant`, `turn` or `run`), its tool and action, its sanitized input and output, status, and duration; an argument that carries file content (a file's or an attachment's bytes, a note's body, a role file's text, a canvas's files, a WASM binary) is recorded by its length alone (`not_kept_bytes`), never its content. Inspect logs via Sanctum's `call_log` tool (service `sanctum`) or `cyfr log` CLI commands:

```bash
cyfr log list                              # Recent logs
cyfr log list --tool execution --status error  # Filter by tool and status
cyfr log get <call_id>                     # Full details for a specific log entry
cyfr log correlate <request_id>            # Find related log entries and decisions
```

Every call the server admitted or refused is also recorded once as an admission decision under its call ID — all but discovery (`tools.list`, `system.status`), the audit's own reads (every `decision`, `call_log` and `record` action) and the reads the shell makes of the caller's own state on its own initiative (`file.offers`), which are not recorded when admitted; a refusal of any call is recorded — with how the admitted work ended — whichever route it arrived by: `/mcp`, a tincture's routes, a webhook, an execution's event stream, a schedule's fire, or a running reagent's call to a tool, and a refusal made before the gate (an unknown tool, a bad credential, a rate limit) as much as one the gate makes. The entries that decide for themselves without the gate, the browser's sign-in, a device's own entries and the OAuth callback, record each refusal they make, and nothing for a request they admit. Recording never changes a call's outcome: a decision the server could not write is counted (the `cyfr_sanctum_decision_lost_total` metric), never retried, and a decision with no recorded end has an unknown outcome, not a success. Inspect decisions via Sanctum's `decision` tool (service `sanctum`) or `cyfr decision` CLI commands. An athanor's decisions are its person's; a platform admin reads the host's own, the ones made before any athanor was resolved, under **Decisions about the host** on **Settings → Platform** (`decision.list_global`), and never an athanor's:

```bash
cyfr decision list --admission refused     # Recent refusals
cyfr decision get <call_id>                # One decision
cyfr decision correlate <request_id>       # A request's decisions, logs and executions
```

### Concrete Example: User Management

A complete walkthrough of building user CRUD operations on CYFR. Each reagent's functions are in its WIT; `json` is `cyfr:host/types`'s JSON text.

#### 1. Supabase reagent (`r:local.supabase:0.2.0`)

Handles all database operations via Supabase's REST API.

**Setup:**

```bash
# Create the reagent project (if starting fresh)
cyfr new reagent supabase --version 0.2.0
```

Create the vault entry first (the Vault page, or `vault.create` with fields `SUPABASE_URL` + `SUPABASE_SERVICE_KEY`, a `destination` naming your project's host, and `disclose: true`, since the reagent reads the fields itself); its first run asks you which entry to use. If you own the Supabase project, you can skip the vault entry entirely and pass the URL and anon key as call arguments — the sealed path is for values that must not appear in logs.

**Functions:**

```
api#select(table: string, query: option<string>) -> result<list<json>, string>
api#insert(table: string, row: json) -> result<json, string>
```

#### 2. User validator reagent (`r:local.user-validator:0.1.0`)

Pure validation logic — no secrets, no network, nothing in its manifest's `caps`.

**Functions:**

```
api#validate-create(email: string, name: string) -> result<_, list<string>>
```

A JSON caller sends `{"email": "...", "name": "..."}` and receives `"ok"` or `{"err": ["email is required", ...]}`: either is the run's result, and the run completes.

#### 3. Users API reagent (`r:local.users-api:0.1.0`)

Orchestrates the validator and the database reagent.

**Setup:**

Its manifest names both in `dependencies.static`, the two edges it runs them through.

**Its function and its flow:**

```
api#create(email: string, name: string) -> result<json, failure>

1. invoke.run({reference: "r:local.user-validator:0.1.0", function: "api#validate-create",
               args: "{\"email\": \"alice@example.com\", \"name\": \"Alice\"}", need: none, connection: none})
   → {"err": errors}: return err(invalid(errors))

2. invoke.run({reference: "r:local.supabase:0.2.0", function: "api#insert",
               args: "{\"table\": \"users\", \"row\": \"{\\\"email\\\": \\\"alice@example.com\\\", \\\"name\\\": \\\"Alice\\\"}\"}",
               need: none, connection: none})
   → {"err": message}: return err(database(message))

3. return ok(the inserted row)
```

`invoke.run` takes one `child` record (`cyfr:host/invoke`), whose `args` is the arguments object as JSON text. It answers `ok` with the child's result as JSON, its `err` case included, and CYFR's `error` only when the child's run broke or was refused. A `json` parameter or result is a WIT `string`, so its JSON form is a string holding the JSON text: `row` is passed as one, and `api#create`'s `ok` carries one.

#### 4. Frontend calls it

```javascript
// Your React/Next.js app calls the reagent's function via MCP
const result = await runReagent(
  "r:local.users-api:0.1.0",
  "api#create",
  { email: "alice@example.com", name: "Alice" }
);
// the run's result → {"ok": "{\"id\": 1, \"email\": \"alice@example.com\", \"name\": \"Alice\"}"}
```

### Structuring CRUD Operations

**Option A: One reagent per resource** — simpler: one function per action, `api#create`, `api#read`, `api#update`, `api#delete`. Good for small apps (e.g., `r:local.users-api:0.1.0`).

**Option B: One reagent per action** — finer-grained policy, rate limits, and audit per action. A key is narrowed by reference, never by function, so use this when different actions need different security postures (e.g., a key narrowed to `r:local.users-list` cannot run `r:local.users-delete`).

### Where Application Data Lives

CYFR has two kinds of storage — don't confuse them:

| Storage | What Goes There | Managed By |
|---------|-----------------|------------|
| **CYFR-managed** | Vault entries, the person's answers, audit logs, API keys, sessions | CYFR |
| **Your external DB** (Supabase, Neon, PlanetScale, …) | Users, orders, products — your domain data | Your reagents |

Your application data stays in the external database. Tinctures call backend reagents via `cyfr.invoke()` — the reagent fetches from your real data source and returns results. If you stop using CYFR tomorrow, your data is still in your database where it always was. CYFR governs *access* to your data, it doesn't *store* your data.

### Sending a copy of a file (`file` tool)

Beside `list`, `read`, `write`, `delete` and `move`, the `file` tool sends a person a copy of files under `data/`. The copy is taken when the offer is made, so later edits do not follow it. It lands only in the recipient's own tree, and only once they accept it; neither person sees the other's tree. `offer`, `offers`, `accept` and `decline` need an interactive session — no API key reaches them; a key with `storage_write` may `withdraw` an offer sent from its athanor.

| Action | Key args | What it does |
|--------|----------|--------------|
| `offer` | `paths` (one to ten files under `data/`), `to` (a person id, `usr_…`) | Copy the files and offer them to a person you share an active shared thread with — never yourself. The copy counts against your storage until the offer ends. Answers the `offer_id` and its `expires_at` (after `file_offer_days`, a retention setting, 7 by default) |
| `offers` | — | `inbox` (offers sent to you, with `sender` and `folder`, the folder `accept` lands them in when you name none), `outbox` (offers you sent from this athanor, with `recipient`), each file with its `status`, `filename`, `size` and `expires_at`; and `receipts`, the files you accepted here that have not landed yet (`status` `received`) or never will (`failed`) |
| `accept` | `offer_id`, optional `folder` (under `data/`) | Take the copy into your own athanor. It needs twice the files' size free until they land. Answers the `folder` they land in: `<folder>/<offer_id>/`, under `data/inbox/<sender>/` by default (the sender's personal namespace, which is their name, or their person id), with `-2` and onward when that folder already holds files — nothing of yours is overwritten |
| `decline` | `offer_id` | Refuse an offer sent to you |
| `withdraw` | `offer_id` | Take back an offer you sent, while it is not yet accepted. An accepted copy is the recipient's |

An offer ends once: accepted, declined, withdrawn or expired, whichever lands first. Asking again after it ended answers a conflict naming how it ended. A file the sweep has not yet landed — the recipient's storage was full, or the server stopped part-way — stays in `receipts` and lands on a later retention sweep. One for which nothing was written within `file_receipt_days` (a retention setting, 7 by default) is `failed`: its copy is released, the recipient is told, and the sender must offer it again. A `failed` file stays in `receipts` for another `file_receipt_days`, then leaves.

---

## Vault Entries and Questions

A run reaches what its reagent's manifest declares, and at each guarded call within it the host asks the run's person on a card: a request to a host, a credential a request uses, a storage act, a secret the reagent reads, or an action the reagent declares (the [Reagent Guide](reagent-guide.md#questions-at-a-guarded-call) has every line, the card's answers and which entry a credential line uses). Nothing is granted beforehand: a pulled or written reagent runs at once, from the screen, `cyfr run`, a key, a schedule, a webhook, a tincture or Aqua, and so do the entries CYFR fills each athanor with. A run started from the screen waits on its card; any other is one nobody watches, which stops at a line no answer covers and leaves its card for the person ([A run that asks](#execution-event-streaming)).

### The vault (`vault` tool)

A vault entry holds credential material — sealed at rest, never returned by any API. Material flows one way: `create` and `rotate` accept field values; nothing ever returns them. An API key may use `list` and `status` alone: every other action takes a person signed in to CYFR, and refuses a key.

| Action | Key args | What it does |
|--------|----------|--------------|
| `list` | — | Enumerate entries (names, status, destination and disclosure, never material), each with what uses it (`used_by`: each reagent and caller whose standing answer allows it, by `asker` and `caller`; `null` when they cannot be read), and the athanor's default per provider |
| `status` | — | Each living entry's name, kind, status, created and updated times and whether a standing answer names it — never material or a field; a tincture that declares it may read it, a call inside a run may not |
| `set_default` | `provider_hint`, `entry_id` | Make an active entry labelled with that provider the athanor's default for it — the one a card marks as its suggestion when several entries fit a need whose type names that provider. It allows nothing, and moving it moves no answer; the first entry of a provider is its default until you move it. A key shared with you is never a default |
| `create` | `name`, `kind` (`api_key` \| `oauth` \| `bundle`), `fields`, `destination` (+ `provider_hint`, `disclose`) | Mint an entry with sealed material, bound to where it may go. Field names are any non-empty names. `provider_hint` is an optional label, fixed once created: it ranks the entry first for a need of that provider and makes it that provider's default when it has none; an OAuth entry requires it |
| `rename` | `id`, `name` | Relabel an entry — a label is unique among the athanor's living entries |
| `rotate` | `id`, `fields`, `expected_payload_rev` | Replace material, same field schema — CAS-guarded, **nothing asks again** |
| `rebind` | `id` + binding fields (`field_names`, `destination`, `disclose`) | Change what the credential *talks to* — the answers that allow it stand, and the entry is checked against each need at its next use. A widening rebind (a destination not within the stored one, disclosure turned on, or a disclosed field added) needs a fresh confirmation; a narrowing one the session alone. Scopes change only by re-authorizing; endpoints never change |
| `authorize` | `id` (re-auth, + `oauth_scopes`) or `name` + `provider_hint` + `destination` (+ `oauth_scopes`, `oauth_endpoints`, `disclose`) | Start a browser OAuth grant; the callback completes it into the entry |
| `revoke` | `id` | Kill the material; answers `affected`, the reagents whose standing answer allowed it, which ask again at their next use |
| `delete` | `id` | Remove the entry |

**Every entry names its destination.** `destination` is required at `create` and at a new entry's `authorize`, and there is no default: `hosts` (exact names, or `*.` and a name), and optionally `scheme` (`https` unless `http` is stated), `port`, `methods` and `paths` (prefixes beginning with `/`). An entry is attach-only unless `disclose` is `true`: its value is never handed to a reagent. CYFR attaches it, by the need's attach rule, to a request the reagent makes naming the need as its `connection` and bound for the entry's destination, and a reagent asking for the value itself (`cyfr:host/secrets`'s `get` or `token`) is refused `disclosure_refused`. Set `disclose: true` only for a reagent that must read the values itself. Both are binding fields, so moving either is a `rebind`. An external MCP server definition is refused, at create, at update and again when it connects, when a header names an entry whose destination does not cover its URL, or when a program's backend environment names an attach-only entry; nothing is unsealed first.

```json
{
  "jsonrpc": "2.0", "id": 1, "method": "tools/call",
  "params": {
    "name": "vault",
    "arguments": {
      "action": "create",
      "name": "stripe-live",
      "kind": "api_key",
      "fields": {"STRIPE_API_KEY": "sk-live-..."},
      "destination": {"hosts": ["api.stripe.com"]}
    },
    "_meta": {
      "io.modelcontextprotocol/protocolVersion": "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities": {}
    }
  }
}
```

Vault mutations require an interactive session — reagents, tincture frames and guest-plane callers can never reach these verbs. A tincture never takes a secret itself: `cyfr.credential(name)` has the shell prompt the person, and the shell's prompt makes the `create`.

Entering or rotating the material (`create`, `rotate`) also requires fresh
`credential_entry` confirmation for that exact change, and so does a
`rebind` that widens the binding: a destination that admits a host, port,
scheme, method or path the stored one does not, disclosure turned on, or
a disclosed field added. Its preview shows the binding it moves to and
what each moved part was, and its confirmation names the binding it was
asked over: when the entry is rebound in between, the repeat asks again.
A rebind that narrows the binding and a provider default change need
only the session; neither enters material.

**OAuth is entry-keyed, not reagent-keyed.** Provider endpoints live on the vault entry (`google` is a built-in preset), and your OAuth app's client credentials are set once per provider with `oauth.set_client` (`provider`, `client_id`, `client_secret`) — the administrator's configuration, not a manifest concern. The app lists `<return address>/auth/oauth/callback` as its redirect URI: the browser address when the server has one, otherwise `http://localhost:<CYFR_PORT>`, where the connect is finished in a browser on the server's own machine; the Vault page shows it, and `oauth.list` answers it beside the stored clients and the preset providers. An authorization for a provider with no client set is refused before anything is confirmed. The reagent declares a need of type `oauth:<provider>` with the scopes it requires, and an entry serves it only when it holds exactly those scopes and carries that provider label. With `attach`, it names the connection on its request and CYFR attaches the token; a reagent that reads the token itself, with `cyfr:host/secrets`'s `token("<provider>")`, requires an explicitly disclosed entry and receives short-lived, auto-refreshed tokens. The endpoints are immutable after creation.

### Shares (`share` tool)

A share offers one attach-only entry of your own vault, or one of your tinctures, to everyone on this CYFR or to one shared thread you sit in. It holds no material and copies nothing: it names its source, its audience and its caps. The people a key is offered to find it on a card beside their own entries when a run of theirs asks for a credential, and CYFR attaches the key to each request they allow within the entry's destination and never discloses it. The people a tincture is offered to find it listed on their desktop as "‹tincture›, ‹owner›'s", a link to its visit address, this CYFR's address followed by `/visit/<share id>`, and the list follows each share made, revoked or reached through a thread they join or leave; a visit opens your active release of it and runs it as you, in your athanor, on your answers, keys and budget, and stays among their open tinctures in the dock, named with you, until they close it or the share ends. A tincture shared with a thread posts that link there. A key or a tincture is shared, and its shares are read and managed, from your own athanor alone (`not_own_athanor` otherwise).

An entry can be shared while it is active (`entry_unavailable` otherwise), attach-only (`disclosed_not_shareable`), an `api_key` or a `bundle` (`kind_not_shareable`), and its destination names its `methods` and `paths` as well as its hosts (`destination_incomplete`: rebind the entry first). A tincture is one of your athanor's own, named by its reference without a version, `t:<publisher>.<name>` (`invalid_tincture` otherwise). One entry or tincture holds at most one active share per audience: a second is a conflict ("It is already shared with everyone on this CYFR.").

The audience is `everyone`, every active person on this CYFR, or `thread` with the `thread_id` of an active shared thread you sit in, a pair included (`not_member` otherwise); `shared_thread.list` names your threads. A thread audience is read at each use, so a person who joins the thread may use the share and one who leaves may not, with nothing written to the share. You are never in your own share's audience.

| Action | Key args | What it does |
|--------|----------|--------------|
| `create` | exactly one of `entry_id` and `tincture` (`t:<publisher>.<name>`; `source_required` otherwise), `audience` (`everyone` \| `thread`), `thread_id` for a thread, optional `person_daily`, `total_daily` | Share the entry or the tincture — needs a fresh `credential_sharing` confirmation, whose card for a tincture lists the reagents it runs and your standing answers for them. Answers the share, whose id is `shr_…`, a tincture's with its `link` |
| `list` | — | Your shares, active and revoked, oldest first: each names its entry or its tincture (a tincture's share with its `link`), audience, caps and status, with today's total use (`used_today`) |
| `set_audience` | `share_id`, `audience`, `thread_id`, `expected` (`audience`, `thread_id`: the audience you saw) | Move the share to another audience. Widening it, to everyone or to another thread, needs a fresh `credential_sharing` confirmation; narrowing it to a thread needs the session alone, and the audience it already has writes nothing. `expected` is compared with the stored audience before anything else: one that differs is a conflict ("The audience changed since it was shown, so nothing was saved."), with nothing saved and no confirmation asked |
| `set_caps` | `share_id`, `person_daily`, `total_daily`, both required | Write both daily caps: a number is the limit, `0` none and `null` no limit; a call that leaves either out is refused |
| `revoke` | `share_id` | Refuse the next request through it; an answer that allowed it covers no call any more, so the next asks again |
| `usage` | `share_id`, `days` (1–35) | Each person who used it, by id and display name, with their count by day, and the share's day totals |
| `offered` | — | The keys' shares offered to you (a tincture's share is listed on the desktop alone), each with its `owner` (their display name), the entry's kind, provider, field names and destination, and `used_today`, the requests you made through it today (never another person's) |

`list`, `usage` and `offered` are reads on both planes, so an in-chain call may read them. The other actions are the owner's writes, from an interactive session, and only `create` and a widening `set_audience` ask a confirmation. On the console's Vault page, **Share** on an entry that can be shared opens the sharing sheet, **Shared by you** lists your shares with today's use, and **Shared with you** lists what `offered` answers.

**Caps.** A share's caps are its own, each counted per UTC day: `person_daily` for each person, `total_daily` for everyone together. A cap absent or `null` is no limit, `0` admits no use, and `N` admits at most `N` uses that day. There is no platform default. Use is counted whatever the caps, so `usage` names everyone who used the share: a key's one for each request at its attach, and a tincture's one for each run a visit starts, each `cyfr.invoke` of its frame, counted as the run is admitted; opening a visit, and its frame's state and tells, count nothing. A request or a visit's run past a set cap is refused `connection_cap` until the next midnight UTC.

**Using a key shared with you.** The shares offered to you are on the card of a credential line beside your own entries, each named "Shared by" its owner, and an answer names one as `share_id`. A shared key meets only a need CYFR attaches, never one the reagent reads itself, and it is never a provider default. A request through it is refused, with nothing counted, when you do not stand, when its owner does not stand (`owner_not_standing`: "This key is not available."), when the share is revoked or no longer offered to you (`not_offered`), or when the request goes outside the entry's destination (`destination_mismatch`).

**When the owner changes the entry or the share.** Rotating the entry changes nothing for recipients, and a rebind is checked at each use as any entry's is; while the entry is shared a rebind is refused that turns disclosure on (`shared`) or leaves its destination without methods or paths (`shared_destination_incomplete`). Revoking or deleting the entry revokes every share of it. A share is never deleted: a revoked share stays, so an answer that allowed it reads it no longer offered, and sharing the entry again makes a new share. Your shares are revoked when you are denied, when a leave ends your standing here, and when your own athanor is archived. A declared restore revokes every share: share the entry again once you have rotated it, and its recipients' cards offer it again.

**The administrator's keys.** A platform administrator shares a key from their own vault with everyone, as anyone shares one, and every person's card offers it for a need it fits. An uncapped share to everyone is a key every person on this CYFR may use without limit, and the sharing sheet says so.

### Questions (`question` tool)

What a person answers, and the answers that stand. Every action is the person's own, from their session or a paired device, never a key, a frame or a running chain, so a run cannot answer its own question; a person's clients hear each question opened, answered, expired or withdrawn on `prompt.changes`.

| Action | Key args | What it does |
|--------|----------|--------------|
| `pending` | `ref` (optional) | The person's waiting questions, `open` and `left`, or the one the ref names: each its `state`, its preview (what a card draws) and, for a `credential` or `secret` line, the `entries` its card offers, the allowed first |
| `answer` | `ref`, `answer`, `entry` | Answer one: `effect` `allow` or `deny`, `lasts` `once`, `always` or `{until}`, `covers` `this_caller`, or `any_caller` for a declared `ask` alone, which needs a fresh confirmation. A credential or secret line's allow names its entry (`vault_entry_id` or `share_id`). A `left` question takes always or no alone |
| `answers` | `publisher` and `name`, or neither | The person's standing answers for one reagent, or with neither for Aqua's own tools, and the callers its questions have had |
| `set` | `publisher`, `name`, `line`, `declaration_digest`, `standing`, `entry` | Set a standing answer before any question, for a line under the declaration the person was shown |
| `forget` | `id` | Remove a standing answer |

A standing answer is tied to the reagent's publisher and name, the line and the exact caller, never the version; it answers its reagent's lines and nothing else, adds no reach beyond the manifest and satisfies no fresh confirmation. A reagent's answers go when its person uninstalls its last installed version; a reagent that only stops registering (its manifest or folder deleted, its unit pruned) keeps them, so the same reagent back is covered again.

### Typed errors

`confirmation_required` crosses every surface (MCP, HTTP, CLI, consoles) with a normative payload:

| Error | Payload | Meaning / next step |
|-------|---------|---------------------|
| `confirmation_required` | `{id, operation, expires_at}` | A sensitive change needs the person's fresh confirmation before `expires_at`; nothing was changed, and it is no denial. `id` is the asking client's own secret for this one request: keep it, and never log or show it. The person confirms it with a fresh proof; `confirmation.pending` lists the pending confirmation by its ref, derived one way from `id`, never by `id` itself, and names the client that asked. Over MCP the asking client then repeats the same `tools/call` with `params._meta["cyfr/confirmationId"]` set to `id`, which no call log records; a repeat before the proof answers the same `id` and opens nothing, and a repeat after it completes the change once. To withdraw the request instead, the asking client sends a `tools/call` with `params._meta["cyfr/confirmationWithdraw"]` `true` beside that `id`: the withdrawal is that `id`'s and the asking credential's, whatever tool and arguments the call carries, no tool runs, and the answer is `-33101` with the cancelled sentence when the request still waited (confirmed or not) and is cancelled now, or `-32602`, the confirmation not found, when nothing of that credential's waits under that `id`, whatever the reason. The CLI repeats for you on a terminal: it shows the ref and repeats each time you press Enter, and Ctrl-C withdraws the request and says in one line which answer came, or, with no answer within five seconds or at a second Ctrl-C, that the request may still wait until its deadline. A plain HTTP endpoint carries no repeat |

On the MCP wire it arrives as a protocol-level JSON-RPC error — code `-33505` (`confirmation_required`) — with `error.data` carrying `{"tag": …, "payload": {…}}` and a one-line human summary in `error.message`. A plain HTTP endpoint answers the same `data` beside its `code` and `message`, `confirmation_required` at `428 Precondition Required`. Branch on the code (or `data.tag`); the payload is the table above.

### What a manifest enforces

A run's capability is its manifest under the platform ceiling, read when the run is admitted:

- **Domains** — exact (`"api.stripe.com"`) or wildcard (`"*.stripe.com"`); deny-by-default. Schemes default to https-only.
- **Private IPs** — all private/reserved ranges blocked (SSRF prevention) unless the manifest declares `egress.private_ips`. `169.254.0.0/16` (link-local / cloud metadata) is always blocked.
- **Addresses** — the engine resolves no name. CYFR resolves each outbound host and pins the address the engine connects to, under the run's manifest (`egress_pin`); `CYFR_PRIVATE_EGRESS_TARGETS` is CYFR's own and never applies to a reagent. The engine follows no redirect: a reagent's next request to a `Location` is the redirect's next hop, pinned from the request it came from, and a hop to another scheme or host is refused as `redirect_credentials`, so a request's credentials never cross origins.
- **Storage** — declared `storage.paths` (directory prefixes end with `/`, must start with `data/` or `entries/`) and `storage.actions`; empty = hard deny. A path is spelled as storage reaches it: no empty segment (`data//secrets/`), no `.` or `..` segment, and a folder ends in exactly one `/`. A manifest spelling a path otherwise is refused when it is published.
- **Tools** — declared patterns (`"execution.run"`, `"entry.*"`, `"*"`) expand to the concrete action list when a run is admitted. Discovery via `{"tool": "tools", "action": "list"}`.
- **Limits** — `timeout`, `rate_limit`, sizes, `max_concurrent_tasks`; the manifest's, capped by the ceiling. Defaults when unasked: timeout `"3m"`, rate limit `{"requests": 100, "window": "1m"}`, memory 64 MB, request 1 MB, response 5 MB.

---

## Inbound Webhooks

A webhook (`webhook` tool, or the console's Webhooks page) is a `POST /hooks/:slug` a sender signs with HMAC-SHA256 under the webhook's secret. The signature header, `x-cyfr-signature` unless the webhook names another `signature_header`, carries `sha256=` and the lowercase hex HMAC of the exact body. A webhook that names a `timestamp_header` signs the time as well: that header carries the time the delivery is sent in Unix seconds, the HMAC is over `<time>.<body>` (the time, a dot, the body), and a time further from now than `webhook_max_skew_seconds` (300 by default) is refused as a replay.

A webhook names what each delivery runs: a reagent (`target_ref`, an `r:` reference), one of its functions (`function`, its canonical name, such as `api#on-push`) and an `args_template`, an object of arguments by parameter name (`{}` by default, at most 16 KB). A delivery calls that function in one of two forms. A function that declares a parameter `webhook` of the record `cyfr:host/types.webhook-request` receives the delivery there, beside the template's arguments: the headers CYFR passes on, lower-case and in the order received (`content-type`, `user-agent`, `x-github-event`, `x-github-delivery`, `x-gitlab-event` and `x-request-id`, never a signature header), the body, the body again when it is a JSON document, the webhook's slug and name, when the delivery was received and its request id. Any other function is an ordinary call with the template's arguments. A template that names `webhook` is refused at creation and at delivery, so no template field stands in for delivery data, and a body that is not UTF-8 text is refused `400` before any reagent runs.

```bash
# SECRET is exported, so the signer reads it from its environment: a key
# passed as an argument is readable by any local user from the command line.
body='{"event":"ping"}'
sig=$(printf '%s' "$body" | python3 -c 'import hashlib, hmac, os, sys
print(hmac.new(os.environ["SECRET"].encode(), sys.stdin.buffer.read(), hashlib.sha256).hexdigest())')
curl -X POST "https://<your CYFR>/hooks/<slug>" -H 'content-type: application/json' \
  -H "x-cyfr-signature: sha256=$sig" -d "$body"
```

The signature is verified before anything else: an unknown or disabled slug answers 404; a signature or timestamp that is missing, malformed, wrong or out of the window answers 401 with a sentence naming which, the header and the form to sign in; and a webhook store that cannot answer 503. A webhook configured with an idempotency key header (GitHub's `X-GitHub-Delivery`, a Stripe event id) runs each delivery once: a request without the header answers 400, a key already seen answers 200 `{"status": "duplicate", "first_seen_at": "..."}` without running the target again, and when the replay store cannot answer the claim the delivery answers 503 `unavailable` and runs nothing, since without the claim nothing proves the delivery has not already run. A delivery that ends non-2xx gives its claim back, so the sender's retry runs as a fresh delivery. An accepted delivery whose run fails gives its claim back the same way, but one whose run ends with its outcome unknown (its runner was lost after it may have acted, or its result was not kept) keeps it: the sender's retry answers `duplicate` and runs nothing, since the first run may already have taken effect.

---

## Tincture Routes

Tinctures are browser frontends the Prism shell opens in a sandboxed frame; the [Tincture Guide](tincture-guide.md) is their full reference. Their routes on the one endpoint:

| Route | Serves |
|-------|--------|
| `GET /_s/:credential/:publisher/:name/:version/*file` | A private tincture version's files, under the asset credential the shell mints for a person; the credential is verified on every request and opens that version's files alone |
| `POST /_f/v1/invoke`, `/_f/v1/action`; `GET /_f/v1/socket` | A frame's data requests, made by the SDK with the frame's per-open credential as a bearer, and its stream connection, whose every subscription carries the credential; each request and subscription is admitted against the tincture's declaration and recorded like any other call. A canvas's credential is refused here: a canvas's stream connection is on its own data path |
| `GET /_c/v1/<asset credential>/<frame id>` | A canvas's page, for the open the frame id names, under the asset credential the shell minted for that canvas version: the version's entry document with a `<base>` naming the version's files and the SDK first in its head, under the canvas page's one Content Security Policy |
| `GET /_f/v1/o/<frame id>/socket` | A canvas's stream connection: only the bearer of that frame id's own open is admitted, and only for the streams its version declares; a canvas path has no invoke and no action route |

A path under `/_s/` or `/_c/v1/` carries a credential: no proxy in front of CYFR may log `/_s/` or `/_c/v1/` paths (the shipped `Caddyfile` keeps no access log). Every tincture response carries `Referrer-Policy: no-referrer`; each HTML page carries the Content Security Policy derived from the tincture's declaration. The guide lists the headers, the frame's policy and the wire's shapes.

---

## Tincture Data

Tinctures don't have their own database. They get data two ways:

- **Live data** — call your backend reagents from the browser with `cyfr.invoke()` (see the SDK in the [Tincture Guide](tincture-guide.md)). The reagent fetches from your real data source server-side and returns the result; its manifest bounds it and its credentials are attached for you.
- **Static seed data** — ship a JSON file (or any served type) as a static asset in the tincture and read it client-side. It's just another shipped file; CYFR serves it like any other asset.

A typical live-data pipeline:

```
1. Reagent  (yfinance)        → fetches stock data from a market API
2. Reagent  (stock-feed)      → calls yfinance, aggregates results
3. Tincture (stock-dashboard) → cyfr.invoke("r:local.stock-feed", "api#quote", {symbol: "AAPL"})
                                 receives data, renders the chart in the browser
```

### Canvases (`canvas` tool)

A canvas is a tincture whose manifest carries the `tincture.canvas` block: the person's own page, written in HTML, CSS and JavaScript on the `vanilla` template or in React on the `react` template, which reads only the streams its block declares (the [Tincture Guide](tincture-guide.md) describes the page and its declaration). The `canvas` tool reads and writes the canvases installed in an athanor, of any publisher; `versions`, `activate` and `restore` name a canvas by its tincture's reference with no version, such as `t:local.garden` or `t:alice.garden`, and `write` writes the person's own, `t:local.<name>`. Which version a browser opens is the canvas's versions document, one per canvas in its athanor, so two publishers' canvases of one name keep two; a version is one the registry publishes, as it spells it, pre-release and build metadata included; every change publishes it at the revision it read, and a document published since refuses the change as a `conflict`, merging nothing. A version `write` creates is validated by the browser that is to show it, before anything of it opens live: the shell opens it once in a hidden frame under a validation credential, on which each declared stream the version opens is answered once from a fixture (of the stream's shape, or for a feed of the bound feed's result shape) and admits nothing, gives it ten seconds to call `cyfr.ready()`, and reports what happened to `activate` as the outcome.

| Action | Key args | What it does |
|--------|----------|--------------|
| `catalog` | — | What a canvas may read: each stream that declares a shape, with its subject grammar, shape, filter and whether it refreshes. Shapes, never values |
| `versions` | `canvas` (its reference with no version) | The canvas's versions document (`allocated`, `working`, `kept` and the last `failed` validation) and its revision. A canvas installed with none yet answers the empty document at revision 0; a bare name, or a reference that names a version, is refused |
| `write` | `name`, `template` (`vanilla` or `react`), `files` (each file's relative path to its UTF-8 text), and the parts of the canvas block the version uses, each optional: `data` (the canvas-readable streams it reads), `feeds` (the bound feeds it reads, by name), `prefs`, `chrome` (the path of its chrome declaration among `files`), `params` (the shape of what it reads of a card's `params`), `acts` (the acts on a card it sends) and `playground` (where the thread's playground window first opens), as the [Tincture Guide](tincture-guide.md#the-canvas-declaration) gives them | Hold the files and the declaration to their rules and build a `react` version, then allocate the next version, one patch above every version allocated, installed or shipped, create that version whole in one commit, never over a version that exists, and register it. `files` holds at most 64 files of 524,288 bytes together, the tool's own bound beside the athanor's storage cap, each path a safe relative one other than `cyfr-manifest.json`, `index.html` among them. A `vanilla` version's files each end in a served type, and the tool adds the card pieces, `cards.js`. A `react` version's files are `index.html` and files under `src/` and `public/`, which may also end in `.ts`, `.tsx`, `.jsx`, `.json` or `.css`; the tool adds the React template's `package.json`, `package-lock.json`, `tsconfig.json`, `vite.config.ts` and the card pieces, `src/cards.js`, builds the version on the builds service and commits its `dist/` with it. A `files` that names a file the tool adds, or a path beneath one, is refused. The manifest is the tool's: the canvas block of the parts given, and the template's entry and build. Answers the `canvas`, the `version` and the pinned `reference`. A refused file, declaration or build allocates nothing, and so does a `react` write on a server with no builds service, refused `unavailable`; a name installed as a tincture that is not a canvas is a `conflict`. It opens no stream and activates nothing: a browser validates the version first |
| `activate` | `canvas` (its reference with no version), `version`, `frame`, `outcome` (`ready`, `not_ready` or `died`) | Report a browser's trial of a version in the frame named: `ready` when the page called `cyfr.ready()` within ten seconds, `not_ready` when it did not, `died` when it failed or its frame went away. It spends that frame's validation credential for every outcome, and refuses `forbidden` (`not_validated`) without one, or with one minted for another canvas's trial, which it leaves unspent. `ready` makes the version the working one and keeps the one it replaces. `ready` changes nothing for a version of the working one's precedence, the working version or another build of it, and for a version older than the working one it changes nothing and answers `conflict`, since a newer version is working; any other outcome records the failure alone. It answers `activated` true only when the outcome is `ready` and the version named is the working one. Never from a chain |
| `restore` | `canvas` (its reference with no version) | Make the kept version the working one again and keep the one it replaces; `not_found` without a kept version, or when the kept version is no longer installed. Never from a chain |

### The layout (`layout` tool)

A person's layout names the canvas that draws the daily thread and the default canvas for workspace threads, and holds the daily thread's tinctures: per posture (`hand` or `desk`), the tinctures open over its canvas and where each stands. It is the version-4 document `Prima.Layout` defines, `{version: 4, daily, workspace, postures: {hand|desk: {tinctures: [{tincture, placement, order, minimised, ...}]}}}`. `daily` and `workspace` are each required, a canvas's versionless reference in its canonical spelling, of any publisher; one naming a canvas nobody installed is kept, and a thread it would draw shows no canvas. `workspace` draws every workspace thread whose own row names no canvas; a workspace thread's own canvas is named by its Aqua (`workspace.canvas`) and kept whatever the default becomes. Per posture the document places at most 32 tinctures, each at most once. Each has its `placement`, an `order` from 0 to 1,000,000 (the stacking order of windows, the left-to-right order of tiles) and whether it is `minimised`, and exactly the keys its placement takes: a `window` its `geometry`, `{x, y, w, h}` in hundredths of a percent of the tinctures' area, the desktop's area from the screen's top down to its foot, which the dock floats over (`x` and `y` from 0, `w` and `h` from 1, each to 10000); a `tile` its `side`, `left` or `right`, and its `share` of that area's width, 1 to 10000; a `full` one nothing more. A posture the document does not name places nothing. Each tincture is a versionless reference, so the layout follows a tincture's new versions. An unknown key anywhere, or a document of any other version, is refused. The layout names canvases, tinctures, placements and geometry and nothing else, so editing it can only arrange: it never names an operation, a stream or a credential.

A workspace thread's own tinctures are its arrangement, kept with the thread: `{postures, browser}`, `postures` in the layout's grammar and `browser`, optional, the thread's browser view placed the same way without its tincture.

| Action | Key args | What it does |
|--------|----------|--------------|
| `get` | `posture` (optional, `hand` or `desk`), `thread` (optional, a workspace thread's id) | The caller's document, its `revision` and `digest`, and `shipped_default`: a person who never arranged one gets the shipped layout, `t:local.canvas` for `daily` and for `workspace` and no tincture placed, at revision 0, and a person whose stored document is of a version this CYFR does not read gets it at that document's revision, so their next `edit` replaces it. With a `thread`, that thread's arrangement and its `revision` in the document's place, at revision 0 and placing nothing for a thread never arranged. With a `posture`, also that posture's `arrangement`: the tinctures it places in the document answered |
| `edit` | `document` (the whole document), `revision` (the one `get` answered) | Publish the document, held to its shape, at that revision. A layout published since refuses the edit as a `conflict`, merging nothing; otherwise it answers the new `revision` and `digest`. Every shell the person has open reads the layout again when the edit is announced, or on its next posture change or reconnect when the announcement does not go out |
| `arrange` | `thread`, `arrangement` (the whole arrangement), `revision` (the one `get` answered for the thread) | Write the thread's arrangement at that revision. One written since refuses it as a `conflict`, merging nothing; otherwise it answers the new `revision`. Every shell the person has open reads that thread's arrangement again when the write is announced |

A layout is a person's: a caller that is not one is refused as `invalid_argument`. `edit` and `arrange` are reached by the CLI, the API, a device paired with the person and the console, for the person: the shell writes each arrangement the person makes, the daily thread's with `edit` and a workspace thread's with `arrange`, and Preferences writes the two canvases the person picks there with `edit`. A run reaches them as an agent that is offered them and whose manifest names them exactly. No tincture declares either among its actions, a manifest of any kind but an agent's that names one in `caps.tools` is refused, and no pattern (`*`, `layout.*`) reaches either, so no other entry's manifest holds them.

### Cards (`card` tool)

A card is a piece of a thread's work, a note or a question, kept as rows of the thread: Aqua writes it, and the thread's canvas acts on it. Each has a key in its thread, like `C17`, named with its day from another daily thread (`2026-11-29/C17`); a `kind` (`task`, `question`, `note` or `group`), a `title`, a `text`, a `mark` (`open`, `done` or `dropped`), what it `asks` (`one` or `many` of its `choices`, or `words`), the card it is `inside`, those it comes `after`, and `params`, a JSON value of at most 4,096 bytes that a canvas reads by its own declaration. No model is handed a card row: Aqua reads cards with `read`.

| Action | Key args | What it does |
|--------|----------|--------------|
| `put` | `cards`, `thread` | Write 1 to 20 entries under the calling turn, every one or none, naming a refused entry by its index. An entry is a new card's fields, or an existing card's key as `card` with the fields it changes; a new card's `as` names it for the call's other entries to be `inside` or `after` it. Answers each card's `key`, how it `stands` and its `revision`. A `params` given replaces the card's whole, and `{}` clears it; `asks` `none` asks nothing, an `asks` other than `one` or `many` clears the `choices`, and an `inside` of `""` takes the card out of the one it sits in. With `thread`, a shared thread's id as `threads.list` names it, it writes that thread's cards under the person's seat, each field named with the person's Aqua: an edit of a card there names `base`, the card's revision as `read` answered it, and one over an older revision is refused `stale` with the card's current revision; a card there asks nobody, so an `asks` other than `none` is refused `invalid_argument`. Any other thread `thread` names, another of the athanor's, the Daily shelf or the calling turn's own, is `not_found`, as a shared thread without the person's seat is. Only Aqua's own turn calls it: a crew member's turn, a page's call and a reagent's call are refused `forbidden`, and so is such a call's post that names a card |
| `read` | `thread`, `card` (a key), `closed`, `cursor` | Of the calling turn's own thread, which `thread` may name too, unless `thread` names another: a workspace thread of the athanor, archived or not, which only a daily thread's turn may name, or a shared thread the person sits in, from any of their threads, read under their seat again at each call, each field named with the member who set it, by their page or by their Aqua; its list names the thread's page in `canvas` and what that page reads of a card's `params` in `params`, both from the thread's copy, so a member who never installed the page writes `params` as it lays them out. That thread's cards are read, never written; a workspace thread is recorded among the turn's read threads before the answer, even an empty one, and a shared thread, which no athanor holds, among none. Another thread named from a workspace thread's turn is refused `invalid_argument`; a daily thread, a member's thread or one the athanor does not hold is `not_found`, and so is a thread deleted while it was read; another thread the cards name deleted meanwhile refuses the read, to be read again. With `card`, that card whole: its fields, how it stands, its answer, the jobs handed on it (the member, and when each was asked, delivered and ended) and the files posted on it. Without, a page of the open cards, those waiting on the person first, then oldest first: at most 50, ending before the card that would take it past 200,000 bytes as rendered, though a first card past that bound alone is a page by itself. A read is of the thread named in `thread`, else of the turn's own; `next` continues only the list it came from: passed as `cursor` with the same `thread` and the same `closed`, it reads the page after, a named thread checked and recorded again; passed with any other, it is refused `invalid_argument` or reads another thread. `closed` lists the done, dropped and dismissed cards and those hidden inside a dismissed one, the latest changed first. Only Aqua's own turn calls it |
| `act` | `acts` | One or more acts in order, each a card's first row's id as `card` and its `act`: an `answer` with `question` and `picked`, `words` or both, `words` at most 4,096 code points; a `dismiss`; or a `change` with `set`, one or more of `title`, `text` and `params`, and `base`, the card's revision the canvas read when the edit began; a change over an older revision is refused `stale` with the card's current `revision`, nothing written. A list that does not fit that shape, an unknown field among it, is refused whole before any entry runs. A thread's canvas alone sends it: under that canvas's context the whole list is written or none, as rows that name the canvas, opens no turn and is recorded for Aqua to be told, at once when it holds an answer and otherwise once the thread's sends are five seconds quiet. In a shared thread each row also names the member whose canvas sent it, the act is admitted by the frame's credential read again in its transaction (`revoked` once that credential ended) and takes one request of the seat's allowance; a change it holds that Aqua is told of is a canvas change, and each member's Aqua whose "Tell my Aqua when a card or the canvas changes" is on, whoever made the change, is told in that person's daily thread once the thread's canvas changes are five seconds quiet. From no frame it is refused `forbidden`, and from a frame bound to no thread `invalid_argument`, with nothing written. Interactive: a signed-in person or a paired device, never an API key |

### Feeds (`feed` tool)

A feed is one function of an installed reagent, run with fixed arguments on an interval, whose result a canvas reads by the feed's name. Its result is the function's result itself, held to the shape the reagent's manifest declares for that function (`results`, the [Reagent Guide](reagent-guide.md)); a result outside that shape is refused, the run completing all the same, and a refused result changes nothing. A feed fires as a schedule does, as its creator, with the `schedule` origin, and an athanor holds at most the operator's `max_feeds_per_athanor` live feeds (1,000 unless the operator sets it, and 0 removes the ceiling), counted apart from its schedules.

| Action | Key args | What it does |
|--------|----------|--------------|
| `bind` | `name`, `label`, `reference` (versionless), `function`, `args` (a JSON object), `interval_minutes` (1, 2, 3, 4, 5, 6, 10, 12, 15, 20, 30 or 60), `actions` (up to 8 of `{name, label, kind}`: `refresh` reruns the feed, `run` runs its own `function` with its own `args` and publishes nothing, and a `run` may name in `pick` the one argument of its function, absent from its `args`, that a press's picked value fills) | Pin the installed version, copy the function's declared result shape into the binding, then create the feed. Answers its `binding` id, `feed` name, `label`, `interval_minutes` and `actions`, never its arguments. Refused `forbidden` (`feed_cap`) past the athanor's feed ceiling, `conflict` for a name a live feed holds, `not_found` for a reagent not installed, `invalid_argument` for a function with no declared result shape. It is external in kind, and the assistant binds one as any offered call |
| `list` | — | The athanor's live feeds: each `binding`, `feed`, `label`, `reference`, `function`, `interval_minutes`, `result_shape`, `actions` (`name`, `label`, `kind`), and the `revision` and time (`at`) of its last accepted result. Never a feed's arguments or a result's value |
| `remove` | `binding` | Remove the feed. Its name is free again, and binding it again is a new binding id. A fire in flight finds it gone and writes nothing |
| `press` | `binding`, `action_name`, `pick` (optional) | Run one of the feed's actions as the feed's creator. A `refresh` claims a fresh revision, accepts the run's result as a fire does and publishes it, answering the `revision`; a `run` publishes nothing and answers its `execution_id` and `status`. `pick` is given exactly when the action names a `pick`, which a refresh never does: the run's function takes it as the argument the action's `pick` names, and a press that gives a value where none is named, or none where one is, is `invalid_argument` before anything runs. A binding id that is no longer live is `not_found`. External only, never from a chain: the CLI and the API reach it as any external operation |

A canvas's code has no verb that binds, changes, refreshes or presses a feed: it reads feeds, and the CLI and the API reach `press` as any external operation.

Fourteen streams carry what a canvas reads. Each declares a shape, which `canvas.catalog` lists, and only a canvas declares a stream that declares a shape, in its canvas block's `data` or `feeds`, but `frame.state` and `frame.told`, which any tincture names in its `streams`: publish refuses any other in another tincture's declaration, and an open of any other from a frame whose version is not a canvas is refused `forbidden` (`canvas_stream`). Each keeps one delivery contract, which `canvas.catalog`'s documentation states (`Compendium.Canvas.catalog/1`) and its entries carry per stream: a subscriber is handed the stream's current items first, each marked `"refresh": true`, then `snapshot` with when the read began, then one event per change. Every payload carries `revision` and `at`: on one subscription a change of an item delivered after another carries a higher revision, whatever the clock of the member that told it, and an equal one is the same change heard twice (the revision orders delivery on that subscription alone, never across a reopen); an item is named by the field the entry's `key` names, leaves as its `removal` kind, and a change of a `reread` kind is answered with a fresh picture (`resync`, the items, `snapshot`) in its place. The picture is read again at half its `stale_after` and when the connection fell behind, beside the connection and within a deadline, and a stream that cannot be read now, whose picture reached its bound with no fresh one, or that the frame's declaration no longer covers is told so (`unavailable`, `stale`, `denied`), never left waiting; the SDK hands each to `cyfr.stream`'s handler and its handle's `state` ([Tincture Guide](tincture-guide.md#streams-and-feeds)).

| Stream | Subject | Each event |
|--------|---------|------------|
| `feed.results` | A feed's name. It selects which payloads are delivered on the athanor's one feeds topic, and only a canvas's frame opens the stream | `binding`, `feed`, `revision`, `at`, `result`, `label`, `actions` (`name`, `label`): an accepted result, published only after it was kept. Never the feed's arguments. The refresh is the feed's last accepted result |
| `runs.changes` | — | `kind` (`started`, `completed`, `failed`, `cancelled`), `execution_id`, `parent_execution_id`, `reference`, `function`, `duration_ms`, `started_at` (when the run was admitted, ISO 8601 UTC), `ended_at` (when it ended, null while it runs), `error` (`class` and `cause`, never the sentence, which may carry a reagent's own words; every cause is listed with its readable sentence as the labels of its enum in the shape `canvas.catalog` answers; a run keeps the class it failed in, so a refresh reads the cause the live event carried, and a run the reagent itself broke, by a trap, is `internal`, read as `failed`), `origin` (who started it: `interactive`, `programmatic`, `schedule` or `webhook`; null for a run another run started or a visitor's), `retryable` (whether `execution.retry` runs it again, by the rule the retry answers by), `answered` (a completed run's answer: `ok`, or `err` when the reagent answered its result's error case; null until it completes). Never a run's input or output. The refresh is the athanor's 20 newest runs that are not an agent's turn |
| `schedules.changes` | — | `kind` (`changed`, `removed`), `schedule_id`, `name`, `reference`, `cron_expression`, `status`, `next_run_at` (null while the schedule is paused), `last_run_at`, `run_count`, `error_count`: a schedule as a committed create, edit, pause, resume or run left it, and `removed` with the schedule as it was when it is deleted. Never its input. The refresh is every live schedule of the athanor, paused ones included, each as `changed` |
| `schedule_runs.changes` | — | `kind` (`fired`, `failed`), `schedule_id`, `occurrence_id`, `execution_id`, `scheduled_for`, `reason` (`class` and `cause`, listed as a run's are): an occurrence of a schedule fired or failed, keyed by its `occurrence_id`; a schedule that failed before it claimed any occurrence is told with none, a change no item holds; a feed's fire is not a schedule run. The refresh is the athanor's 20 newest occurrences of schedules, oldest first, a `failed` or `uncertain` one as `failed` and any other as `fired`, each with no `reason` |
| `activity.changes` | — | `kind` (`started`, `ended`), `id` (the job's own id, its key), `member` (the crew agent's name), `asked_by` (the asking person's public name, `Aqua` for the soul, or the asking agent's name), `title` (the short title `crew.ask` gave the job, at most 64 characters, or null), `since`, `status` (the job's turn state): a crew member's job as it is accepted, starts and ends. Never the task's text or a person's id. The refresh is every open job of the athanor's crew, oldest first, each `started` |
| `attention.changes` | The holder's own user id, supplied when the open names none | `kind` (`grant_request`, `confirmation`, `question`, `failed_run`, `failed_schedule`, `schedule_answer`, `file_offer`, or `removed` for an item that stopped waiting), `id`, `label` (the record's own name), `since`, `destination` (`kind` `page` with a `page` of the Dashboard's `executions`, `schedules` or `files`, each of which a canvas opens with `cyfr.settings(page, ref)`, and the record's `ref`, or `kind` `ref` with a confirmation's, a question's, a schedule's answer's or a request's `ref`, which the system layer already shows), `outcome` (on `removed`, how the item left: `expired` when its time ran out, `withdrawn` for a voided confirmation, a question whose run or turn ended, or whose turn was paused, before its deadline, a withdrawn offer, a deleted schedule or a request whose frame closed, and `resolved` for every other end; null on a waiting item): what waits for the person, each a reference to a record its owner keeps — a frame's request waiting in the prompt CYFR shows above every frame, by the operation it asks for, held by the shell that shows it, an open confirmation by the title its operation declares for a person ("Add the program"), a reagent's open question by the reagent's name and the action it asks about ("tables wants to delete a table"), a reference whose newest top-level run failed (its `id` the reference, settled by that reference's next run), a schedule whose latest occurrence failed (settled by its next completed run or its deletion), what a run of a schedule the person set answered (its `id` the schedule, a newer answer in its place, until they close it), an offer of files to the person. Never a message, a credential, a diagnostic sentence or an operator's item. The refresh is every item waiting now, at most 20 failed runs |
| `entries.changes` | — | `kind` (`installed`, `removed`, `pushed`, `changed`), `ref` (versionless, its kind the reference's letter), `name`, `icon`, `version`, `update_available`: the athanor's installed entries on the registry's own topic. The refresh is every installed version as `entry.list` reads it, each `installed`, with its icon hint and whether a newer shipped version exists; a live `removed` names the version by `ref`, `name` and `version`, and an `installed`, a `pushed` or a `changed` (any other registry change) reaches a canvas as a fresh picture in its place, so it holds each version whole. Whether a tincture is open over a canvas is the shell's `installed` push |
| `vault.changes` | — | `kind` (`changed`, `removed`), `name`, `type` (the entry's credential kind), `status` (`fine`, `needs_reauthorisation`): each standing vault entry as a committed write left it, `removed` by name once a delete, a revoke or a rename takes the name away. Never a value, a field, a destination or a last use. The refresh is every standing entry as `changed` |
| `threads.changes` | The holder's own user id, supplied when the open names none | `kind` (`daily` or `workspace` for a thread of the person's athanor with Aqua, `shared`, or `removed` for a thread that left the person's list), `id`, `title` (a daily thread's is its date), `tags` (a workspace thread's, free words in lower case in the order its Aqua or its person wrote them; empty for a daily or a shared thread), `people` (public names: a display name, else the `@handle`, never an email or an id), `last_activity`, `waits_on_you` (a daily or a workspace thread of the person's athanor where a turn, Aqua's or a crew member's, waits on their answer to a permission card or to a program's question, or a workspace thread one of whose cards waits on them), `unread` (how many of the thread's posts the person did not send arrived after the newest one they have had open), `archived` (whether a thread of the person's athanor is archived, or a shared thread the person archived for themselves, shown behind the list's Archived filter): the person's daily and workspace threads and the active shared threads they sit in, as a create, a message, a turn's end, an archive, a workspace thread's new title or tags or the person's own read mark left them, and `removed` on a delete, a leave, a removal or a shared thread's close; a person's own archive of a shared thread keeps it, `archived`. Never a message. The refresh is that list, the latest activity first: the latest 200 threads of the athanor not archived and the latest 200 archived, an older one found by search |
| `cards.changes` | The thread the canvas's frame is bound to, a workspace thread's id, a shared thread's id or `daily`, supplied for it; a frame bound to no thread is refused the stream | `kind` (`card`, `job`, `file` or `thread`; after a committed write of Aqua's, the person's or a canvas's moved the thread's cards, the frame's socket answers with a fresh picture, which the page hears as a resync, never as an item of its own), `id`, and the fields of its kind: a card's `card_key`, `title`, `text`, `params` (whole), `card_kind`, `mark`, `stands`, `waits`, `asks`, `choices`, `question` (the identity of the question as the card reads now, which `cyfr.card` sends back to answer it), `answer` (the labels picked, the words and when), `inside`, `after`, `order` (its rank by when it was made, its own and stable), `done` and `of` (the tasks inside it), `jobs_more`, `files_more`, `made_at`, `closed_at`; a job's, a request to a crew member, `card` (null for one that names none), `member`, `title` (null for one with none), `status`, `asked_at`, `delivered_at`, `ended_at`; a file's, posted on a card, `card`, `post`, `stored_name`, `name`, `media_type`, `size`, opened with `cyfr.show` by its `id`; a thread's `title`, `status`, `done`, `of`, `at_work`, and on the bound thread's own item `open_more`, `closed_more`, `jobs_more`, `threads_more`: the thread's cards as they stood when read. A hidden or dismissed card is never sent. The refresh is the bound thread's own item, its 200 open cards (those that wait first), the 50 closed most recently (on the daily thread, those closed today in the person's time zone), each card's 20 newest jobs and files, the 50 newest jobs that name no card, and, on the daily thread, the cards of every daily thread and the summaries of 50 workspace threads not archived, those that need the person first. A shared thread's binding reads its cards through the seat of the frame's person, whatever that person installed: no job and no file, its own item's `at_work` empty, and `reset` its only other kind |
| `frame.state` | What the frame is bound to, supplied for it: a workspace thread's id, `daily:<athanor>` for the Daily shelf (one across every day), a shared thread's id, or, for a frame bound to no thread, its tincture's scope `t:<athanor>:<key>` in its owner's athanor, the same for the owner's windows and every visit of a share of it, which opens this stream and `frame.told` alone; a subject the frame names is refused | `kind` (`set`, or `removed` with a null `value`), `key`, `value` (any JSON the page put), `by` (the person, or the Aqua, who wrote it), `by_kind` (`person` or `agent`): each key of the frame's state as a committed `cyfr.put` left it, keyed by `key`, with the key's stored revision. The refresh is every key, each `set`, and its `snapshot` names the picture's revision, so a picture with no key still says where it stands. A key rides whole, as the page named it; the log keeps it redacted |
| `frame.told` | What the frame is bound to, supplied as for `frame.state` | `value` (any JSON the page told), `from` (the person who told it): a tell of another open frame of the same binding, never kept, never recorded and never sent back to the frame that told it; each later tell carries a higher revision. The refresh is empty |
| `files.changes` | — | `kind` (`file`, `offer`, or `removed` for an item that left), `id` (a file's path in the athanor's tree, like `data/reports/q3.csv`, or an offer's id), `name` (the file's own name, or an offer's first file's), `type` (that file's media type, as the download route serves it), `changed_at` (when a file's last write or delete settled, or when an offer was made), `from` (an offer's sender by public name; `null` for a file): the person's files under `data/` as each committed write, delete or guest's settlement left them, and the offers of files waiting for the person's answer. `removed` names a file deleted, a folder deleted whole, which takes every file at or under its path, or an offer accepted, declined, withdrawn or expired, and reaches a canvas as a fresh picture in its place, since the next newest file takes a removed one's place. Only `data/` is listed: the other folders are an entry's, Aqua's, a note's or a thread's, which their own pages and streams show. Never a file's contents, a download link or a person's id. The refresh is the 20 newest files, newest first, then the waiting offers, oldest first |
| `system.changes` | — | `kind` (`changed`), `health` (`ok`, `degraded` when a service does not answer, `low_storage` when the CYFR's storage reserve is spent and it takes in no new bytes), `storage_used` and `storage_cap` (the athanor's stored bytes and its cap, `null` when none is set), `model_connected` (Aqua's own brain can answer), `crew_ready` and `crew_total` (the crew members whose brain can answer, of all of them), `version` (the running CYFR's), `update_available` (the release channel `cyfr update` reads lists a newer release; `null` until it has been read, at most once a day): one whole status, told again when a fact of it moves, rechecked every minute and at once when a key or an entry of the athanor changes. Never a key, an address or a service's own message. The refresh is the status now |

One more stream is an app's and no canvas's, so it declares no shape:

| Stream | Subject | Payload |
|--------|---------|---------|
| `schedule_answers.changes` | What the frame is bound to, supplied as for `frame.state`; a visit's frame and a shared thread's are refused it | `kind` (`answered`, or `removed`, whose every field but `schedule_id` is null), `schedule_id`, `name`, `ran_at` (when the run ended, ISO 8601 UTC), `ended` (`answer`, `error`, `failed`, `gone` or `unread`), `value` (the answer, or the function's own error; else null), `text` (the same in words): what a run of a schedule the app asked for answered, as `schedule.answers` answers the person's own. The refresh is the last one of each of the app's schedules, at most the 100 newest, oldest first, a schedule of one time that is gone since among them. It tells the answer each schedule stands at, so one overtaken before it was told is not told, and one may be told twice; `removed` says that nothing of the schedule stands, after its delete, a change of what it runs or `quiet` |

---

## Configuration

Every variable the `cyfr` server reads and every platform setting, each
with what it sets and its default, is in
[configuration-guide.md](configuration-guide.md), rendered from the
server's settings roster; this guide does not repeat them. `.env.example`
is the starting `.env`, and the Locus services' own settings, the
runtime's among them, are in `.env.locus.example`, one file for every
role. What follows is what an integrator needs beyond the values
themselves.

### Platform admins

CYFR is one product: deploy it as-is (SQLite, local FS) or configure
S3 storage / a custom registry.

The installation's first person, made by its setup, is its platform
administrator, a mark on their person that an administrator gives, takes
away or gives up (**Settings → People**), never the last one: minted
their own athanor past the server caps, never blocked, and able
to run the operator verbs (`door.*`).
The capability is over the instance: an operator works inside their
own athanor like everyone else and enters no other — opening another person's is
refused like anyone's — and there is no cross-athanor reach. They hold no seat in
a shared thread by the capability, and read one only where they sit. **Settings →
People** (the `door` tool) decides who gets in: someone comes in by an
invitation, or by the switch **Anyone with this CYFR's link can join** (`door.switch`,
the allowlist's `*`), which also admits, as a new person here, any account of the
account service this CYFR names. Every admission, setup's too, and every sign-in the
switch let in writes an allow of the account's identifier (`per_…`), by which it signs in
later, so the switch turned off keeps everyone here; a person removed (`door.remove` of
that allow) comes back only by an invitation, or while the switch is on, and is out once
it goes off. A deny (block) always wins and takes the person's allow, so one unblocked (`door.remove` of the
deny) comes back as one removed does, and a deny given a
name keeps the identifier the registry answers for it, with the name beside it. A change asked about
what a person was shown carries it (`resolved`: the identifier a name stood for, whether an allow's person had
come in, the switch as it stood; `open` beside a removal) and is refused, changing nothing, where that is
another thing by then. Nobody
asks to be let in. Adding an @name that is not here to a shared thread makes that
thread's invitation for the name, whose link the add answers.

| Action | Key args | What it does |
|--------|----------|--------------|
| `list` | — | The people let in by an allow of their own (each with their name, the administrator's mark and that allow's id), the allows waiting for someone who has not come, the denies, and whether the switch is on |
| `switch` | `open`, optional `resolved` | `true`: anyone with this CYFR's link can join; `false`: only people with an invitation; everyone with an allow of their own stays, and someone whose own allow was removed is out and signed out |
| `deny` | `value` | Block a person (`usr_…`), an identifier or an @name, someone never here too: ends their sessions, keys and apps here, archives their athanor, takes their seats in group chats and closes their private chats, which open again for both when they sign in again; every block takes back the invitations open for the person's @name and those they made |
| `remove` | `id`, `effect`, optional `resolved`, `open` | Remove a person's own allow, an allow waiting, or a deny (unblock: they come in again with an invitation, or while the switch is on); never the switch |
| `mark_admin`, `clear_admin` | `person` | Give or take the platform administrator's mark, never the last one; the mark is refused for someone blocked or no longer in this CYFR, checked where it writes their allow |

### Invitations (`invitation` tool)

An invitation is to this CYFR: its link admits the account that redeems it, making
the person here, with their own athanor, when this CYFR does not hold them yet. It works once and expires
after seven days, and its code is shown only when it is made.

| Action | Key args | What it does |
|--------|----------|--------------|
| `create` | optional `thread_id`, `name` | Make an invitation. With `thread_id`, a shared thread you sit in while it is active (never a pair), it seats its newcomer there; without, it names no thread, and only the platform administrator makes one (**Settings → People**, under **Invite someone**, **Create link**). `name` is the @name of the one person who can use it, refused while that @name is blocked here; without one, the first to open it gets in. Answers the invitation and its code once, with `invitation_url`, this CYFR's link with `/invite#<code>` that the CYFR app opens, else its browser address's; `browser_url`, the browser address's beside the app's link; `unheld: true` where the registry answers that nobody has the @name yet; and `local_only: true` while only the computer that runs CYFR opens its address, so the link opens nowhere else |
| `list` | optional `pending` | The invitations you made, or every one for the platform administrator, newest first (with `pending: true`, only those still to be used): each with its `state` (`pending`, `redeemed`, `revoked`, `expired`), when it was made (`made_at`), its expiry, the `name` it is for, once used who came in by it and when (`used_by`, `used_at`), and the `thread_id` and, to a viewer seated there, `thread_title` it names |
| `revoke` | `invitation_id` | Close a pending invitation, as its issuer or the platform administrator |

An operator keeps their keys in their own vault, as everyone does, and offers one to the people here by sharing it with everyone: the people it is offered to find it on a card beside their own entries when a run's credential line asks ([Shares](#shares-share-tool)); no share bypasses the manifest, the card or the caps, discloses the key, or lets an MCP definition name it.

### An archived athanor

A deny archives the person's own athanor: its keys are revoked and its
running work is cancelled, and its storage tree (`data/athanors/<id>/`) and
rows stay in place, so unblocking the person reopens it intact, and it is
theirs again once an invitation or the switch lets them in.

### One server per database

One server runs on a database: a second one pointed at the same database
refuses to boot, naming the live one. A server's lease is 15 s, renewed
every 5 s, so an unclean stop is taken over within 20 s and a clean one at
once. An execution whose server died is settled by the attempt lease
(180 s) and the sweeper. `cyfr update`, `cyfr backup` and `cyfr restore`
refuse while a server outside their stack holds a live slot on the
database, whatever its release.

`CYFR_HOST_API_URL` is the address a worker service reaches this server's
host API at, by a host name or an IPv4 address: a worker calls CYFR over
IPv4 alone, so an address whose host is an IPv6 literal refuses the boot.
Every assignment the server issues carries that address and its boot, and
a worker posts an attempt's host calls and its runner's exit report there,
naming that boot in every header; a boot that is not the one named
refuses the call, a lease renewal included.

### Execution workers

Reagents run on worker services CYFR reaches over HTTP (Locus's runtime
role, in the `locus` compose service). The first `cyfr up` mints the root into
`.env` and derives the runtime's key from it. Compose hands Locus the
worker's id, its key and the host API's URL from `.env`, and the keeper
hands them to the runtime's role process alone; `.env.locus.example`
documents the worker's own settings, and [Running a worker outside
Compose](#running-a-worker-outside-compose) what compose sets for it. A
Locus process holding the runtime's key refuses to start with the builds
or the backends key beside it.

CYFR and its workers speak one versioned wire. Every body and answer
carries `"v": 4` as its first field and every `x-cyfr-auth` header begins
with the version token `v1`; a header at another version is refused
`unknown_version` before its body is read, and a body without `v` or at
another version is refused `unknown_version` before its operation is read,
so a worker and a CYFR at different versions refuse each other's work
rather than misread it. The engine resolves no name: a run's outbound
address is the one CYFR pins for it under the run's manifest (see [What a
manifest enforces](#what-a-manifest-enforces)).

### Builds

Reagents and tinctures are built in Locus's builds role, which CYFR
reaches over a signed wire. Builds are on after the first `cyfr up`, which mints
`CYFR_LOCUS_BUILDS_KEY` into `.env`: with the key set, the keeper starts the
role, and CYFR reaches it at the host of `CYFR_LOCUS_BACKENDS_URL` on port
4100 (compose: `http://locus:4100`). With the key empty, CYFR builds
nothing and refuses every build; with the key and no backends URL, or a
malformed value, it refuses to boot. `.env.locus.example` documents the
role's own `LOCUS_BUILDS_*` side.

### Programs

Programs run in Locus's backends role, which CYFR reaches over a signed
wire; every compose deploy starts it. A program is a row of `programs`: one
command and one environment, with how CYFR talks to it (`talk`), set when
the program is made: `terminal`, a person at its terminal; `mcp`, CYFR's
MCP client speaking to it over the lines of a session the service runs for
it, its tools named `<row>:<tool>`; `brain`, a coding program a crew
member runs as its brain; or `browser`, the browser driver. A package that
bundles several MCP servers is a program for each. An MCP server elsewhere,
reached at its URL, is a connection, a row of `connections`, and never a
program. Adding a program, every update that changes its definition and
its removal are each confirmed by the person, who is shown the whole
definition (`program_definition`, as `programs` documents it). A program's process runs under a pooled uid of its own, or
its person's disk's, started by `cyfr-locus`, with an environment built
only from its definition and a memory bound of its own; the service keeps nothing of CYFR's, and CYFR
sends each program's definition again when the service restarts. With the URL or the key unset CYFR refuses programs; with a
malformed value it refuses to boot. `.env.locus.example` documents the service's own `LOCUS_BACKENDS_*`
side.

A program's environment may name only a single-field disclosed entry of its own athanor (`NAME=vault:entry`). An attach-only entry is refused when the definition is made and when the program starts, and a key shared with you is never available to a definition. Material is resolved in the host and sent sealed to the backends service for that server's environment, never in the command line.

Every program's session runs in a space of its own, a user, network, IPC, pid, mount and cgroup namespace with files of its own: its own loopback, and one route out, which Locus's guard makes for it before it starts, to the hosts its row named at that start or, with none, the public hosts. It lists and signals its own processes alone, under the space's first process, which ends them all when the session ends; it sees the image read-only, its own `/proc`, `/tmp` (its `TMPDIR`, charged to the session), `/var/tmp`, `/dev/shm`, `/run` and terminals, the memory cap of its own group at the root of its cgroup tree, and its own home directory, the only one it sees, with, for a kept folder, its person's `/work`, which all their programs share; and it mounts nothing. So a program's command line is read by the processes of its own session alone, never by another session's or another athanor's. The service gets this from its seccomp profile and, on a host with AppArmor, the profile `.env`'s `CYFR_LOCUS_APPARMOR` names, `cyfr-locus-` and 12 hex digits of its content's hash, which the first `cyfr up` and `cyfr update` load from `cyfr` itself and the service proves at its start it runs under. On a Linux host whose kernel enforces no AppArmor, as on Docker Desktop, the option is ignored and nothing stands in the place of Docker's masks: the keeper starts, says so once in its log, and alone, never a space, may write `/proc/sys`. A program's command runs as `/bin/sh -c command`, so the safe route for a credential is still the program's environment, where it reads the value itself. A definition whose command names `vault:` is refused: a vault reference in a command is never resolved, so the program would receive the reference's text. A command that holds one of its own vault-bound env names as an expansion (`$NAME`, `${NAME}`, `${NAME:-…}` and every other `${NAME…}` form, quoted or escaped alike), or holds, beside a vault-bound name, a form that computes a value when the shell runs it — a command substitution (`$(…)`, a backtick, `${ …; }`, `${|…;}`), an arithmetic expansion (`$((…))`, `$[…]`) or an indirection (`${!…}`) — places the value on the command line, where every process of the program's own session can read it. The administrator decides: such a definition is saved and its program starts, and CYFR warns, naming the variable, in the answer to `programs.create` and `programs.update` (their `warnings` list), in the console's flash, in `programs.get` and in the log each time its program starts. The check reads the command's text with its line continuations joined; a command with no vault-bound name carries no warning. What the program does with a value is its own: a command such as `printenv NAME | xargs …`, or a program that passes the value on the command line of a process it starts, puts it on a command line every process of that session can read, and no warning says so.

A person's sessions with their brain programs, their terminals on them among these, are on one computer: they share one loopback, so one reads the page another serves on `127.0.0.1` and two cannot listen on one port, and one `/tmp` and `/var/tmp`, on the person's disk. Both last from the first session that opens until the last one ends, and nothing in them is kept: the files are then removed, which no session waits for, and take room until they are gone. A program whose row names hosts shares neither: each of its sessions has its own, like the sessions of every program that is no brain. Files there count toward the person's disk, not a session's memory: in a virtual machine they fill the same disk as the person's folders, and otherwise the volume `homes`; a storage limit counts the program's folder alone.

On a Linux host that can run virtual machines, each person's programs run in a small computer of their own: a virtual machine, on a kernel of its own, that holds their disk. The machine needs `/dev/kvm` and `/dev/net/tun`, which `cyfr update` finds and writes to `.env` as `CYFR_LOCUS_KVM` and `CYFR_LOCUS_TUN`, saying first what it removes, and room for a first program and its computer. The keeper decides at each start; its start line in the `locus` log says why it gives spaces, and **Settings → Memory** says which the machine gives. No setting turns it on where the keeper finds it cannot.

### Running a worker outside Compose

The `cyfr-locus` image also runs without the shipped `docker-compose.yml`:
on another container platform, or on a host of its own. Its entrypoint,
`cyfr-locus serve`, starts a role process for each `--role` whose key
(`LOCUS_<ROLE>_KEY`) its environment holds, and hands each only its own
`LOCUS_<ROLE>_*` variables, so the container is given what compose's
`environment:` gives the `locus` service besides the settings of its env
example (`.env.locus.example`), the pool's numbers, and each role's processors
and each runner's (`LOCUS_CORE_RESERVE_BYTES`,
`LOCUS_SERVICE_BYTES`, `LOCUS_<ROLE>_CPU_LIMIT` and
`LOCUS_RUNTIME_RUNNER_PROCESSORS`, which the
keeper writes into its cgroups and no role is handed), and the hardening the compose file gives the service:
`cap_drop`, `cap_add`, `security_opt`, `init`, `ipc: none`, the read-only
root and its tmpfs mounts. It runs in the network namespace of its egress
guard, whose control socket the keeper names (`--guard`): the guard's
container holds `NET_ADMIN` alone, with `net.ipv4.ip_forward=1` and
`net.ipv4.icmp_ratelimit=0` in its namespace, is reached from CYFR's
network alone, and is given core's host API (`CYFR_GUARD_HOST_API`), an
address on that network, which the runtime's role process alone reaches.

The runtime takes `LOCUS_RUNTIME_SERVICE_ID`, `LOCUS_RUNTIME_KEY` and
`LOCUS_RUNTIME_HOST_API_URL` as `.env.example` documents them, and the two
below, which compose fixes for it. The runtime calls CYFR over IPv4 alone:
`LOCUS_RUNTIME_HOST_API_URL` names a host name or an IPv4 address, and one
whose host is an IPv6 literal is refused at the role's start. Its runners run under the keeper's
relay `runner` pool and, as every role and spawn does, under the keeper's
seccomp profile. CYFR lists the worker in
`CYFR_LOCUS_RUNTIME_WORKERS` under its service id at the URL of this
listener, and binds `CYFR_HOST_API_BIND` to an address the worker reaches
at `LOCUS_RUNTIME_HOST_API_URL`, or at `CYFR_HOST_API_URL` when that is
set, since every assignment carries it.

| Variable | Default | Description |
|----------|---------|-------------|
| `LOCUS_RUNTIME_BIND` | `127.0.0.1` | The address the worker's listener binds, one CYFR reaches. Compose binds every interface, since the role's space has its one route and its port is entered from the `locus` network alone |
| `LOCUS_RUNTIME_PORT` | `4200` | The port the worker's listener binds (compose: `4200`) |

The builds role takes the key compose passes it from `.env`'s
`CYFR_LOCUS_BUILDS_KEY`; CYFR reaches its listener at the host of
`CYFR_LOCUS_BACKENDS_URL`, on port 4100.

| Variable | Default | Description |
|----------|---------|-------------|
| `LOCUS_BUILDS_KEY` | — | The builds key, 64 hex digits: the same value as `CYFR_LOCUS_BUILDS_KEY`. Without it the keeper starts no builds role |

The backends role takes the key compose passes it from `.env`'s
`CYFR_LOCUS_BACKENDS_KEY`, and its programs run under the keeper's
`backends` pool and keep their folders under `--kept-homes`; CYFR's
`CYFR_LOCUS_BACKENDS_URL` names the role's listener.

| Variable | Default | Description |
|----------|---------|-------------|
| `LOCUS_BACKENDS_KEY` | — | The backends key, 64 hex digits: the same value as `CYFR_LOCUS_BACKENDS_KEY`. Without it the keeper starts no backends role, and with none of the three keys the container is never healthy |

### Docker requirement

The `locus` container holds each role to its bounds and every runner,
build and backend to a memory bound of its own, each a cgroup
`cyfr-locus` makes for it. That needs **Docker Engine 28 or later on a
cgroup v2 host** and the container's `security_opt: writable-cgroups=true`,
which the shipped `docker-compose.yml` sets and which adds no capability.
Without it nothing runs unbounded and nothing runs: `cyfr-locus` refuses
to start, saying it can make no cgroup group for a role, and the container
restart-loops, so no reagent runs, every build is
refused as `unavailable`, and no program starts.

Docker marks the `locus` container `OOMKilled` whenever a runner, a build
or a backend is ended at its own bound, though neither the container nor
its roles were touched. Read it as a runner, a build or a backend that
passed its bound (the role's log says which), not as the container running
out of memory.

---

## Quick Setup Checklist

This assumes you've completed the Quick Start in the [README](README.md) (install, first run, server running).

```bash
# 1. Start CYFR, open the setup link it prints and set up your account, then make an API
#    key on CYFR's API Keys page for the command line. Over SSH the link is for the CYFR
#    app alone. For a browser, run `cyfr access` and choose a way in: it prints the
#    browser's link
cyfr up
export CYFR_TOKEN=cyfr_sk_...

# 2a. Use the shipped reagents (e.g., the openai model reagent): nobody watches a key's
#     run, so its first request stops it, leaving a card in Prism that asks which vault
#     entry to use; answer it Always and run it again

# 2b. Or create a new reagent from scratch
cyfr new reagent my-api
#     Edit entries/local/r/my-api/0.1.0/src/src/lib.rs on the console's Files page,
#     or at a terminal with cyfr call file (reagent-guide.md, Scaffold)
cyfr build compile r:local.my-api:0.1.0

# 3. Create an API key for your app (confirm it in Prism or on the box)
cyfr key create --name "my-app"

# 4. Use the returned key in your app's Authorization header
#    Authorization: Bearer cyfr_sk_...
```

The Prism console is served at the server's private address, `http://h-<16 characters>.localhost:4000` on its own machine (`cyfr up` prints it on the machine's own screen, `cyfr access status` anywhere), and at its browser address when it has one, the same endpoint as the API: the canvas at `/`, and each athanor's pages under `/a/<athanor>/…`, each opening over the canvas, among them its executions, activities, builds and the Compendium, each updating as a run progresses.

From here, your app can POST to `/mcp` with the API key and run any reagent: a run the key starts asks you on a card at each line no answer covers and stops there, and an answer of always for the key covers its later runs that ask the same and use the entry chosen there, if any, with no card; a run that names another entry, a gone one included, asks.

### Development Workflow

**Reagents** — when iterating, the core loop is:

```
edit source → cyfr build compile <ref> → cyfr run <ref> <function> --args <json>
```

- `cyfr new reagent <name>` scaffolds a new reagent project (run once)
- `cyfr build compile` compiles, saves `reagent.wasm` with its `wit/` folder, and auto-registers it with its functions in one step
- A reagent built by hand outside `cyfr build compile` registers as its files land under `entries/`
- Reagents and tinctures installed via `cyfr pull` are written into the athanor's entry tree (`data/athanors/{athanor_id}/entries/`) and indexed automatically

**Tinctures** — vanilla (no compile step) or React (requires build):

```
Vanilla:  cyfr new tincture <name>                    → edit HTML/JS/CSS → reload (each change registers as it lands)
React:    cyfr new tincture <name> --template react   → edit src/App.tsx → cyfr build compile
```

- `cyfr new tincture <name>` scaffolds vanilla HTML/JS/CSS (SDK is auto-injected at serve time)
- `cyfr new tincture <name> --template react` scaffolds a React + TypeScript + Vite project (`cyfr build compile` builds it and registers it)
- Built tinctures run `npm ci && npm run build` via Locus, installing exactly what `package-lock.json` pins — output is static HTML/JS/CSS, no runtime dependency
- Tinctures call backend reagents via `cyfr.invoke()` — declare dependencies in manifest `dependencies.static`
- Open it from the canvas, at `/a/<athanor>`

See the [Reagent Guide](reagent-guide.md) for the full development loop and reagent authoring details.
