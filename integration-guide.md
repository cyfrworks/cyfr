# Integration Guide

How to use CYFR as your application backend.

> **See also**: the [Reagent Guide](reagent-guide.md) for building reagents and the [Tincture Guide](tincture-guide.md) for tincture frontends. A reagent is a small program CYFR runs for you in a sealed sandbox; it reaches only what you grant it. A tincture is a page that runs in its own sealed frame on your screen, with only what you grant it. The Compendium is the catalogue of everything you can run or open here. An entry is anything in the Compendium: a reagent or a tincture. An entry's name begins with its kind: r: for a reagent, t: for a tincture. This guide covers the other side — connecting your app to CYFR via HTTP, serving tinctures, and feeding data to frontend displays.

---

## How CYFR Works as an App Backend

CYFR exposes a single HTTP endpoint that speaks [MCP](https://modelcontextprotocol.io/) (Model Context Protocol) over JSON-RPC 2.0. Your application sends a POST request, CYFR authenticates it, routes it to the right reagent's function, runs it in a sandbox, and returns the result.

```
Your App                         CYFR Server                    Sandbox
───────                         ───────────                    ───────
POST /mcp  ──────────────────>  Authenticate (API key / session)
  Authorization: Bearer            │
  cyfr_sk_...                      ├── Resolve entry reference
                                   ├── Load the granted capability (domains, rate limits)
                                   ├── Resolve bound vault entries (credentials)
                                   │
                                   └── Execute WASM ──────────>  [Reagent]
                                                                    │
                                   <──────── Result ───────────────┘
  <──── JSON-RPC response ─────
```

Every CLI command that talks to a server (`cyfr run`, `cyfr call`, etc.) uses this same endpoint. AI agents, frontends, backend services, and CI/CD pipelines all use the same interface.

The server has one HTTP endpoint (`:4000`), and three sets of routes share it: `/mcp`, the MCP interface this guide describes; the ingress routes — sign-in and sign-out under `/auth`, tinctures under `/t`, `/_s` and `/_f`, canvas pages under `/_c`, the health checks under `/api/health`, an execution's event stream (`/api/executions/:id/events`), inbound webhooks (`/hooks`), and a device's channel (`/device`); and the Prism console at `/`. A canvas is the tincture beneath the others: what fills your screen. Each operation, whichever route reaches it, is admitted or refused by one gate against one table of operations, and an operation the table does not declare is refused.

---

## Authentication Methods

CYFR supports two authentication methods. Choose the one that fits your use case:

| Method | When to Use | How It Works |
|--------|-------------|--------------|
| **API Keys** | The CLI, scripts, backends, CI/CD and agents acting as you | `Authorization: Bearer cyfr_sk_...` header |
| **Browser Sessions** | People acting on CYFR's screen: a browser signed in with a passkey, or the CYFR box unlocked with its PIN | A session cookie set by the sign-in |

### API Keys

An API key is how a script, a backend or CI/CD acts as you in your athanor. There is one kind, `cyfr_sk_`: what it may do is fixed when you make it, its permissions ticked from a preset and, if you like, the only tools it may run. Left without tools, it runs any tool you granted. Keep it out of browser code and out of source: anyone holding it acts as you within what it may do, until you revoke it.

A key carries out what you approved and never approves anything itself. A person's interactive acts — vault writes, consent grants, defining or changing an MCP server, pushing an entry, registering a name, minting push tokens, changing a registry namespace, its tokens or members, filing a report or an appeal — take a signed-in session instead. Of the registry's, claiming a name or a publisher namespace, verifying a publisher namespace, minting push tokens and filing an appeal are requests a key of the person's account signs; the registry's other requests, for a namespace's tokens, members and entries and for reports, go under the person's stored push token.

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

The API Keys page offers the same presets, in both modes.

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
| `entry_read` | Read reagents and tinctures | Get an entry's blobs, discover entries |
| `storage_read` | Read files, runs and logs | View execution records, a run's events and logs, MCP logs, enforcement logs, retention config; a key's own runs need it |
| `entry_manage` | Build and publish reagents and tinctures | Pull, push, register, create, fork, delete, reset, deprecate and yank entries; claim and verify publishers, mint and manage registry push tokens and members; change Aqua souls, roles, guides and scrolls and their skills. A scroll is a set of written instructions Aqua follows. |
| `storage_write` | Write files | Set retention policies; write, edit and delete an entry's source; write, delete, offer, accept, decline and withdraw files |
| `admin` | Manage keys, webhooks and programs | API key management, webhooks, retention cleanup, operating saved MCP servers (get, test, refresh, restart, enable, disable, delete) |
| `vault_read` | List OAuth clients | `oauth.list`: the names of the OAuth providers the athanor has client credentials for, who stored them and when; never the secret |

A name outside this table is refused when the key is made.

#### Presets

A key's permissions are ticked from a preset; the first is what a key made without permissions holds:

| Preset | Permissions |
|--------|-------------|
| Run tools and read their runs | `["execute", "entry_read", "storage_read"]` |
| Build reagents and tinctures | `["execute", "entry_read", "storage_read", "entry_manage", "storage_write"]` |
| Manage keys and webhooks | `["admin"]` |

#### Tools

`tools` names the only tools a key may run: each an entry reference without its version (`r:local.http`), so the key keeps running it across updates, or an outside server's tool by the name `tools/list` gives it (`greeter:hello`). What a named tool runs as its own dependencies stands on your grant of it. A run of any other tool (started, streamed or retried with the key), the route of a tincture not named, and a call to an outside tool not named are refused, and `tools/list` shows the key only the outside tools it names: "This API key may run only the tools named when it was made, and this is not one of them." Left empty, the key runs any tool you granted.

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

Two different credential types serve two different purposes: API keys authenticate your **app** to **CYFR**; **vault entries** hold the credentials **reagents** use to reach third-party APIs. A vault entry is bound to a reagent through a consent revision — the reagent names a *role* (a manifest `need`), the operator picks which vault entry satisfies it, and the reagent only ever sees the projected fields, never the vault entry itself.

| | API Keys | Vault entries (`api_key` / `bundle`) | Vault entries (`oauth`) |
|---|----------|-----------------------------------|----------------------|
| **Purpose** | Authenticate your **app** to **CYFR** | Authenticate **reagents** to **service APIs** | Authenticate **reagents** to **user-scoped APIs** |
| **Example** | `cyfr_sk_...` in your backend's env | `STRIPE_API_KEY=sk-live-...` | Google/Slack grants |
| **Who uses it** | Your app (in the `Authorization` header) | Reagents (the host attaches the entry, or the reagent reads it when its need discloses it) | Reagents (via `cyfr:host/secrets`'s `token`) |
| **Stored where** | Your app's environment | CYFR's vault (sealed, encrypted at rest) | CYFR's vault (sealed, encrypted at rest) |
| **Managed by** | `cyfr key create/revoke/rotate` | `vault` verbs + console Vault page; bound on the Compendium page's **Grant access** (a page of the dev view: Settings, Preferences, Mode) | `vault.authorize` (browser grant) + `oauth.set_client` (provider app creds); bound on the Compendium page's **Grant access** |
| **Lifecycle** | Static — set once | Static — rotate without re-consent | Dynamic — host auto-refreshes |

**Example flow:**

```
Your React App                    CYFR                        Stripe API
────────────                     ────                        ──────────
POST /mcp
  Authorization: Bearer          Validates your API key
  cyfr_sk_abc123...              (authenticates your app)
  Body: run stripe reagent   ──>
                                 Resolves STRIPE_API_KEY from
                                 the vault entry bound to the
                                 reagent's need at consent
                                                          ──> GET /v1/charges
                                                              Authorization: Bearer
                                                              sk-live-xyz789...
                                 <── Result ──────────────────
  <── JSON-RPC response ────
```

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
- `Authorization: Bearer ...` goes on **every** request. Both an API key and a
  Sanctum session token are accepted in that header, and both are checked
  against the database on each call: revoking either takes effect on the very
  next call. A session token is accepted only at the address it was
  signed in at: one from the browser address is refused on this machine's
  loopback, and one from the private address is refused through the proxy.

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
| -33501 | `setup_required` | A dependency needs configuring before this can run ([Readiness and typed errors](#readiness-and-typed-errors)) |
| -33502 | `consent_required` | The caller has no consent for this entry |
| -33503 | `consent_conflict` | Consent exists but does not cover what was asked |
| -33505 | `confirmation_required` | A sensitive change waits for the person's fresh confirmation and nothing was changed; `error.data.payload.id` is the asking client's own secret for this request — keep it, and never log or show it. The person confirms it with a fresh proof; `confirmation.pending` lists the pending confirmation by its ref, never by that id, and names the client that asked. Once it is confirmed, repeat the same `tools/call` with `params._meta["cyfr/confirmationId"]` set to that id, never as an argument: a repeat before the proof answers the same id and changes nothing, and a value not spelled `cnf_` and 43 base64url characters is refused `-32602` at HTTP 400 ([Readiness and typed errors](#readiness-and-typed-errors)). `params._meta["cyfr/confirmationWithdraw"]` `true` beside that id withdraws the request instead ([Error Responses](#error-responses)); any other value, or one with no id beside it, is refused the same way |

`-33304` is the one to branch on for backoff; the `-335xx` band is the
consent signals, whose `error.data` payload is described under
[Readiness and typed errors](#readiness-and-typed-errors). The `-331xx`
band answers a `resources/read` by the class of its refusal; a store that
cannot answer is `-33103`, never a missing resource.

A call refused before its tool ran is a JSON-RPC error by the class of its
refusal: a failed validation of the arguments, an unknown tool or a missing
`name` is `-32602` at HTTP 400. An authentication, permission or consent
refusal keeps its code wherever it was raised. Everything else a tool refuses
once it ran arrives as a **successful** JSON-RPC response whose
`result.isError` is `true` and whose content carries the sentence —
including an entry that does not resolve and a registry that is
unreachable. Branch on `result.isError` for those, not on a code.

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
| -32022 | `unsupported_protocol_version` | 400 | `error.data.supported` lists the revisions the server speaks |

> **MCP Tool Reference**: For a complete mapping of CLI commands to MCP tool/action pairs (useful when building HTTP integrations), see [CLI → MCP Tool Reference](reagent-guide.md#cli--mcp-tool-reference) in the Reagent Guide.

### Public Tools (No Auth Required)

Almost every tool call requires authentication. An uncredentialed caller
reaches exactly the actions annotated `auth: :anonymous`, and no others —
the same set `tools/list` shows them, because discovery and dispatch read
one annotation. It is short:

| Tool | Actions | Why Public |
|------|---------|------------|
| `session` | `logout`, `read_resource` | `logout` ends only the caller's own session; `read_resource` tells a caller only its own identity and permissions. A protected device introduces itself on its own channel and spends its unlock's ticket at its own HTTP entry, never through these ([devices-guide.md](devices-guide.md)) |
| `system` | `status` | Health checks |
| `tincture` | `invoke_public` | A published tincture is public by definition: named by its public address (`athanor`, the URL's `@namespace`, with `publisher` and `tincture_name`), the call runs one of its declared dependencies under its active public profile, as its public page does; the address confers no authority, and one with no active public profile answers `not_found` |

That is the whole list, and it does **not** widen on a server without an
auth provider: a request with no credential is an unauthenticated context
either way. In particular `entry.search`/`inspect`/`categories`,
`aqua.list`/`get`, and the `registry` identity actions all need a session
or an API key.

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
annotated `auth: :signed_in` serve a caller holding a live session that
has not yet claimed a namespace: the registry's policy reads
(`registry.legal_version`, `registry.legal_page`). Those are not public —
they need the session — but they do not need a claimed identity.

Everything else — `execution.*`, `build.*`, `schedule.*`, `vault.*`, `oauth.*`, `key.*`, `webhook.*`, `profile.*`, `record.*`, `mcp_log.*`, `policy_log.*`, `decision.*`, `retention.*`, `entry.register`, `entry.push`, `entry.pull`, `entry.create`, `entry.delete`, `entry.get_blob`, `entry.discover`, `entry.read_resource`, `resource.read`, `system.notify` — returns error code `-33001` (`auth_required`) if the session is not authenticated.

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

      - name: Compile and register the reagent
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

Every one is the same kind of entry. What sets them apart is what each manifest asks for and its grant holds:

- **Calls an external service?** → the hosts it reaches (`caps.egress`) and the credential it needs (`needs`), which CYFR attaches to the request
- **Pure computation, no side effects?** → nothing: a reagent asking for nothing reaches nothing
- **Coordinates other reagents?** → each reagent it calls, named in its manifest's `dependencies.static`; each is an edge of its grant, and it runs them side by side with the Component Model's async calls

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

**Setup required events (during streaming):**

When a reagent calls a child whose consent isn't satisfiable — a need with no live vault entry bound, or a shape that drifted past its approved consent — the system automatically emits a `setup_required` event with machine-readable fix instructions:

```
id: 1.5
event: emit
data: {"kind":"setup_required","entry_ref":"r:local.stripe:0.1.0","issues":[{"type":"unbound_need","need":"api_key","message":"The need \"api_key\" has no live credential bound","fix":{"tool":"profile","action":"plan","args":{"ref":"r:local.stripe:0.1.0"}}}],"message":"Setup required: r:local.stripe:0.1.0 needs a vault entry for \"api_key\" — grant it a profile first"}
```

Each issue's `fix` object contains the MCP tool, action, and args to start the consent walk. Frontends can use these to render one-click fix buttons. A run with no grant to stand on surfaces the same way with issue type `consent_required`, its message saying why: never granted, revoked, or asking for more than the grant holds. The child's call still answers CYFR's error — the event is informational so consumers can act on it.

**Checking readiness up front** — `entry.setup_plan` answers "can this run?" from the consent. Its `consent` section carries the profile (`profile_id`, `revision`, `scope`) and one row per need — `satisfied` plus a human-readable `detail` ("bound to my-anthropic-key", "no vault entry bound for 'api_key' — grant one to continue", "was rebound since this consent — re-approve to continue"). Top-level `ready` is true only when the profile is active and every need is bound to a live, digest-matching vault entry.

### Scheduling Recurring Executions

CYFR supports cron-based scheduling for recurring runs of a reagent's function. A person makes a schedule on the Schedules page, or with the MCP `schedule` tool's `create`; Aqua's `create` of a reagent's schedule makes nothing itself but offers that page's form, filled in, as a link under the person's chat, which opens by itself on their screen when their own message to Aqua asked for it, and the person's **Create** makes it; the page's **Edit** changes its name, time, input and what it runs, and the `cyfr schedule` CLI commands list, update, pause, resume and delete them. Each schedule is bound to a consented execution profile by `profile_id`, which `schedule.get` and `schedule.list` show; `cyfr profile list <ref>` shows that reagent's profile IDs. Pointing a schedule at another reagent or profile (`schedule.update`'s `reference` or `profile_id`) is the same act as binding it, which a person does on the page and no API key can, so `cyfr schedule update` changes only the name, the time, the input and the missed-run policy.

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
      "profile_id": "prof_...",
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

A schedule's `input` is the call it makes, `{"function": …, "args": {…}}`, read strictly: nothing else may stand beside the two. A schedule that holds a line for Aqua keeps `{"line": …}`.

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

`--missed-runs` and `--catch-up-limit` declare the same policy on `cyfr schedule update`, as the Schedules page does for a new schedule:

```bash
cyfr schedule update <schedule_id> --missed-runs catch_up --catch-up-limit 3
cyfr schedule update <schedule_id> --missed-runs skip
```

**Constraints:** An athanor holds at most the operator's `max_schedules_per_athanor` schedules, a paused one included (1,000 unless the operator sets it, and 0 removes the ceiling). Minimum interval is 1 minute.

**Running a failed run again:** `execution.retry` takes the `execution_id` of a failed run a schedule or a feed started and runs it again as a new run with the same pinned reagent, the input it was given and its profile, at the consent revision it ran under. It answers as soon as the new run is admitted, `{"status": "accepted", "execution_id": …, "retry_of": …}` with the new run's id and the failed run, which stands as it was; the new run goes on by itself as a run a schedule fired does, and its outcome, completed, failed or cancelled, is the run's own, on its record and on `runs.changes`, never the retry's answer. The new run is the caller's own, recording the caller's origin. It refuses another athanor's run as not found, a run that did not fail and a run anything but a schedule or a feed started as conflicts (only those runs are repeated exactly from what they recorded: no launch's sources and no named account), a run whose outcome is uncertain as a conflict (its attempt ended without the run's own failure, such as a lapse, a lost result or a restore, so it may have completed what it did and is not known to have failed), a run whose input is no longer kept as unavailable, and a run whose grant has changed since (a new revision, or a profile that no longer stands) as a conflict, each with nothing run. A canvas may offer it as a control ([Tincture Guide](tincture-guide.md)).

### MCP Request Logs

Every MCP tool call is recorded with its input and output, status, and duration; an argument that carries file content (a file's or an attachment's bytes, a note's body, a role file's text, a canvas's files, a WASM binary) is recorded as its size and SHA-256 digest, never its content. Inspect logs via Sanctum's `mcp_log` tool (service `sanctum`) or `cyfr log` CLI commands:

```bash
cyfr log list                              # Recent logs
cyfr log list --tool execution --status error  # Filter by tool and status
cyfr log get <call_id>                     # Full details for a specific log entry
cyfr log correlate <request_id>            # Find related log entries and decisions
```

Every call the server admitted or refused is also recorded once as an admission decision under its call ID — all but discovery (`tools.list`, `system.status`), the audit's own reads (every `decision`, `mcp_log` and `record` action) and the reads the shell makes of the caller's own state on its own initiative (`file.offers`), which are not recorded when admitted; a refusal of any call is recorded — with how the admitted work ended — whichever route it arrived by: `/mcp`, a tincture's routes, a webhook, an execution's event stream, a schedule's fire, or a running reagent's call to a tool, and a refusal made before the gate (an unknown tool, a bad credential, a rate limit) as much as one the gate makes. The entries that decide for themselves without the gate, the browser's sign-in, a device's own entries and the OAuth callback, record each refusal they make, and nothing for a request they admit. Recording never changes a call's outcome: a decision the server could not write is counted (the `cyfr_sanctum_decision_lost_total` metric), never retried, and a decision with no recorded end has an unknown outcome, not a success. Inspect decisions via Sanctum's `decision` tool (service `sanctum`) or `cyfr decision` CLI commands. An athanor's decisions are its person's; a platform admin reads the host's own, the ones made before any athanor was resolved, under **Decisions about the host** on the Settings page (`decision.list_global`), and never an athanor's:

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

Grant it on the Compendium page: open `r:local.supabase` and choose **Grant access**, then pick a vault entry for each need and approve the capability ask.

Create the vault entry first (console Vault page, or `vault.create` with fields `SUPABASE_URL` + `SUPABASE_SERVICE_KEY`, a `destination` naming your project's host, and `disclose: true`, since the reagent reads the fields itself). If you own the Supabase project, you can skip the vault entry entirely and pass the URL and anon key as call arguments — the sealed path is for values that must not appear in logs.

**Functions:**

```
api#select(table: string, query: option<string>) -> result<list<json>, string>
api#insert(table: string, row: json) -> result<json, string>
```

#### 2. User validator reagent (`r:local.user-validator:0.1.0`)

Pure validation logic — no secrets, no network, nothing in its grant.

**Functions:**

```
api#validate-create(email: string, name: string) -> result<_, list<string>>
```

A JSON caller sends `{"email": "...", "name": "..."}` and receives `"ok"` or `{"err": ["email is required", ...]}`: either is the run's result, and the run completes.

#### 3. Users API reagent (`r:local.users-api:0.1.0`)

Orchestrates the validator and the database reagent.

**Setup:**

Its manifest names both in `dependencies.static`; granting it on the Compendium page (open `r:local.users-api` and choose **Grant access**) approves those two edges.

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
| **CYFR-managed** | Vault entries, consents, audit logs, API keys, sessions | CYFR |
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

## Granting Reagents: Vault Entries & Consent

Before a reagent can run, an operator grants it: which **vault entries** satisfy its manifest `needs`, and how much of its `caps` ask to approve. The manifest is an ask, and a person commits every grant but one kind: when CYFR provisions an athanor it grants the entries it ships with (the shipped HTTP reagent among them) what their manifests declare, so Aqua works on a new athanor, and the person revokes each like any other grant; once a person has revoked one, CYFR never grants it again. The interactive path is the Compendium page: open the reagent and choose **Grant access**; everything below is the same flow over MCP.

`cyfr register` scans and registers local entries, auto-pulling any missing published dependencies. Grant each reagent afterwards — a reagent with nothing granted is rejected with a `consent_required` or `setup_required` error. Every root run needs a granted profile.

### The vault (`vault` tool)

A vault entry holds credential material — sealed at rest, never returned by any API. Material flows one way: `create` and `rotate` accept field values; nothing ever returns them.

| Action | Key args | What it does |
|--------|----------|--------------|
| `list` | — | Enumerate entries (names, status, destination and disclosure, never material), each with the grants that bind it (`used_by`: each active profile whose head binds it, by `profile_id`, `source_ref` and `label`; `null` when they cannot be read), and the athanor's default per provider |
| `status` | — | Each living entry's name, kind, status, created and updated times and whether a consent binds it — never material or a field; on both planes, under no consent class, so a tincture that declares it and an in-chain call may read it |
| `set_default` | `provider_hint`, `entry_id` | Make an active entry labelled with that provider the athanor's default for it — the one a consent suggests when several entries meet a need whose type names that provider. It binds nothing, and moving it moves no consent; the first entry of a provider is its default until you move it. A key shared with you is never a default |
| `create` | `name`, `kind` (`api_key` \| `oauth` \| `bundle`), `fields`, `destination` (+ `provider_hint`, `disclose`) | Mint an entry with sealed material, bound to where it may go. Field names are any non-empty names. `provider_hint` is an optional label, fixed once created: it ranks the entry first for a need of that provider and makes it that provider's default when it has none; an OAuth entry requires it |
| `rename` | `id`, `name` | Relabel an entry — a label is unique among the athanor's living entries |
| `rotate` | `id`, `fields`, `expected_payload_rev` | Replace material, same field schema — CAS-guarded, **no re-consent needed** |
| `rebind` | `id` + binding fields (`field_names`, `destination`, `disclose`) | Change what the credential *talks to* — dependent consents stop being ready until re-approved. A widening rebind (a destination not within the stored one, disclosure turned on, or a disclosed field added) needs a fresh confirmation; a narrowing one the session alone. Scopes change only by re-authorizing; endpoints never change |
| `authorize` | `id` (re-auth, + `oauth_scopes`) or `name` + `provider_hint` + `destination` (+ `oauth_scopes`, `oauth_endpoints`, `disclose`) | Start a browser OAuth grant; the callback completes it into the entry |
| `revoke` | `id` | Kill the material; dependent profiles report not-ready |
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

Vault mutations require an interactive session — reagents, tincture frames and guest-plane callers can never reach these verbs; `list` needs a surface that could finish a consent walk. A tincture never takes a secret itself: `cyfr.credential(name)` has the shell prompt the person, and the shell's prompt makes the `create`.

Entering or rotating the material (`create`, `rotate`) also requires fresh
`credential_entry` confirmation for that exact change, and so does a
`rebind` that widens the binding: a destination that admits a host, port,
scheme, method or path the stored one does not, disclosure turned on, or
a disclosed field added. Its preview shows the binding it moves to and
what each moved part was, and its confirmation names the binding it was
asked over: when the entry is rebound in between, the repeat asks again.
A rebind that narrows the binding, a grant that binds an existing entry
and a provider default change need only the session; none enters
material or grants an unbound reagent access.

**OAuth is entry-keyed, not reagent-keyed.** Provider endpoints live on the vault entry (`google` is a built-in preset), and your OAuth app's client credentials are set once per provider with `oauth.set_client` (`provider`, `client_id`, `client_secret`) — operator configuration, not a manifest concern. The app lists `<return address>/auth/oauth/callback` as its redirect URI: the browser address when the server has one, otherwise `http://localhost:<CYFR_PORT>`, where the connect is finished in a browser on the server's own machine; the Vault page shows it, and `oauth.list` answers it beside the stored clients and the preset providers. A grant for a provider with no client set is refused for it before anything is confirmed. The reagent declares a need of type `oauth:<provider>` with the scopes it requires. With `attach`, it names the connection on its request and CYFR attaches the token; a reagent that reads the token itself, with `cyfr:host/secrets`'s `token("<provider>")`, requires an explicitly disclosed entry and receives short-lived, auto-refreshed tokens. The endpoints are immutable after creation. A projection narrower than the entry's scopes is refused.

### Shares (`share` tool)

A share offers one attach-only entry of your own vault to everyone on this CYFR or to one shared thread you sit in. It holds no material and copies nothing: it names the entry, its audience and its caps. The people it is offered to grant it to their own reagents, and CYFR attaches the key to each of their requests within the entry's destination and never discloses it. A key is shared, and its shares are read and managed, from your own athanor alone (`not_own_athanor` otherwise).

An entry can be shared while it is active (`entry_unavailable` otherwise), attach-only (`disclosed_not_shareable`), an `api_key` or a `bundle` (`kind_not_shareable`), and its destination names its `methods` and `paths` as well as its hosts (`destination_incomplete`: rebind the entry first). One entry holds at most one active share per audience (`already_shared`).

The audience is `everyone`, every active person on this CYFR, or `thread` with the `thread_id` of an active shared thread you sit in, a pair included (`not_member` otherwise); `shared_thread.list` names your threads. A thread audience is read at each use, so a person who joins the thread may use the key and one who leaves may not, with nothing written to the share. You are never in your own share's audience.

| Action | Key args | What it does |
|--------|----------|--------------|
| `create` | `entry_id`, `audience` (`everyone` \| `thread`), `thread_id` for a thread, optional `person_daily`, `total_daily` | Share the entry — needs a fresh `credential_sharing` confirmation. Answers the share, whose id is `shr_…` |
| `list` | — | Your shares, active and revoked, oldest first: each names its entry, audience, caps and status, with today's total use (`used_today`) |
| `set_audience` | `share_id`, `audience`, `thread_id`, `expected` (`audience`, `thread_id`: the audience you saw) | Move the share to another audience. Widening it, to everyone or to another thread, needs a fresh `credential_sharing` confirmation; narrowing it to a thread needs the session alone, and the audience it already has writes nothing. `expected` is compared with the stored audience before anything else: one that differs is a conflict ("The audience changed since it was shown, so nothing was saved."), with nothing saved and no confirmation asked |
| `set_caps` | `share_id`, `person_daily`, `total_daily` | Write both daily caps; a cap omitted or `null` is no limit |
| `revoke` | `share_id` | Refuse the next request through it; every grant that binds it, in every athanor, stops being ready until it is given again |
| `usage` | `share_id`, `days` (1–35) | Each person who used it, by id and display name, with their count by day, and the share's day totals |
| `offered` | — | The shares offered to you, each with its `owner` (their display name), the entry's kind, provider, field names and destination, and `used_today`, the requests you made through it today (never another person's) |

`list`, `usage` and `offered` are reads on both planes, so an in-chain call may read them. The other actions are the owner's writes, from an interactive session, and only `create` and a widening `set_audience` ask a confirmation. On the console's Vault page, **Share** on an entry that can be shared opens the sharing sheet, **Shared by you** lists your shares with today's use, and **Shared with you** lists what `offered` answers.

**Caps.** A share's caps are its own, each counted per UTC day: `person_daily` for each person, `total_daily` for everyone together. A cap absent or `null` is no limit, `0` admits no use, and `N` admits at most `N` requests that day. There is no platform default. Use is counted in requests at each attach whatever the caps, so `usage` names everyone who used the share. A request past a set cap is refused `connection_cap` until the next midnight UTC.

**Using a key shared with you.** Grant the reagent in your own athanor. The shares offered to you are candidates on your grant sheet, each named "Shared by" its owner, and a binding names one as `share_id` ([the consent walk](#the-consent-walk-profile-tool)). A shared key meets only a need CYFR attaches, never one the reagent reads itself, and it is never a provider default. A request through it is refused, with nothing counted, when you do not stand, when its owner does not stand (`owner_not_standing`: "This key is not available."), when the share is revoked or no longer offered to you (`not_offered`), when its entry moved from the digest your grant approved, or when the request goes outside the entry's destination (`destination_mismatch`).

**When the owner changes the entry or the share.** Rotating the entry changes nothing for recipients. Rebinding it blocks every grant that binds one of its shares, in every athanor, until it is given again, and while the entry is shared a rebind is refused that turns disclosure on (`shared`) or leaves its destination without methods or paths (`shared_destination_incomplete`). Revoking or deleting the entry revokes every share of it. A share is never deleted: a revoked share stays, so a grant that bound it reads it no longer offered, and sharing the entry again makes a new share. Your shares are revoked when you are denied, when a leave ends your standing here, and when your own athanor is archived. A declared restore revokes every share: share the entry again once you have rotated it, and its recipients grant again.

**The administrator's keys.** A platform administrator shares a key from their own vault with everyone, as anyone shares one. A new person's first sign-in to their own athanor binds a shipped model reagent's key, its one need that CYFR attaches, to the newest of the administrator's active shares to everyone that fits it: of the need's kind, with a destination that covers the hosts and paths the need declares, and with fields the automatic map covers. When none fits, the sign-in binds nothing. An uncapped share to everyone is a key every person on this CYFR may use without limit, and the sharing sheet says so.

### The consent walk (`profile` tool)

Granting is a three-step walk — nothing is granted outside it:

```
plan     {ref}                            → the reagent's needs + caps ask as
                                            preview rows, candidate vault
                                            entries, a plan_token
preview  {decisions}                      → the grant as typed rows, the head's
                                            bindings it removes, commit_digest
commit   {decisions, plan_token, proof,
          commit_digest,
          expected_consent_revision}      → an immutable consent revision
```

`preview` exists so the approval proof binds the exact commit digest that was rendered — a decision changed after approval cannot ride on the old approval. `commit` CAS-checks the head revision, so concurrent grants conflict instead of clobbering. Decisions carry the bindings (`[{need, entry_id | share_id, name, lifetime, renew, fields, scopes}]`), the selections that fill a dependency's need (`[{dep, from, label | entry_id | share_id, need, name, fields, lifetime, renew}]`), the scope (`versionless` covers every release of the line — the default; `pinned` names one), a `subset` that narrows the ask per reagent and resource kind (exact domains, methods, schemes, private ranges, storage paths and actions, tools, and limits under the ask and the ceiling; a superset is refused). A grant says what the reagent may reach and use, never who may start it. A binding's or an entry selection's `fields` is its field map, an object from each field the need reads to the entry field that answers it: absent, it is the automatic map (each name to itself when the entry holds every one, or the need's one field to the entry's one field), and a binding with none is refused `fields_unmapped`; a map that misses or adds a need field, or names a field the entry lacks, is refused `invalid_field_map`. A label selection names no `fields`: the dependency reads under the lending profile's own map. The preview's credential rows show each map and the commit digest covers it.

**Each need's choice.** In the plan, every need and every need of a dependency lists its `candidates`: your active entries and the keys shared with you (`share_id`, each naming its `owner`) of the need's kind whose destination covers the hosts the need declares, and each path it declares, whatever the entry's name or label (an `api_key` need for `api.openai.com` is met by an `api_key` entry whose hosts are `api.openai.com` or `*.openai.com`), each with its `source` (`own` or `share`), destination, `fit` (`exact` when every need host is one of the entry's hosts as written, `wildcard` when one is matched only by a `*.` host), `label_match` (its label is the need type's qualifier), whether it is disclosed, its `field_names` and `fields`, the automatic map, `null` when the person must choose one. An entry holding no field is no candidate for a need that reads one. A need the reagent reads itself — one that declares no `attach` rule, or `disclose: true` — is met by a disclosed entry of yours alone, never by a shared key, and the plan names the newer shipped version (`newer_shipped`) where an update would attach it instead. Candidates come ranked: a label equal to the need type's qualifier first, then an exact fit before a wildcard one, your own entries before shared keys, then by name. `suggested` is the athanor's default for the need type's qualifier when it is a candidate (`vault/set_default`), else the only candidate (a shared key is never a default); `choice_required` is true only when several match and none is suggested, and only then is the person asked. A dependency's need the reagent's own `provides` covers answers `source: "provided"` with its destination and no candidates. Each declared need, the reagent's and a dependency's, also names its `kind` and `provider`, `disclose_only` (it declares no `attach` rule), `disclose` (it declares `disclose: true`), and the `hosts` and `paths` it declares (`null` for paths it declares none of), which a surface prefills a new entry from. A need the reagent reads itself names `attach_only_held`, true when it has no candidate because the entries of yours that fit it are attach-only. A dependency's lending profiles (its row's `candidates`) each name the field map (`fields`, `{}` for none) and the OAuth `scopes` (`[]` for none) their binding lends. A plan for a profile with a head names `head_bindings`: each binding's `binding_key`, the field map the head holds for it (`fields`, absent for a lent binding), what it binds (its `entry_id`, `share_id` or a lending profile's `label`, and which of them as `source`: `own`, `share` or `label`), where it sits (the `node` and `edge` its key names, the `dep` a dependency's edge reaches and the account's `connection`, as a preview's `removed` names them), the `need` it was bound for (absent when that cannot be told), its `lifetime` and whether a root has `consumed` it, so a consumed `once` binding can be granted again with `renew`; a binding whose key cannot be read names none of `source`, `node`, `edge`, `dep`, `connection` and `need`. `head_narrowing` names the head's narrowing per reagent in the decisions' `subset` shape, clamped to the current ask. A re-grant opens from that narrowing: a method newly asked for, or a newly added dependency, opens off. `head_decisions` names what the head decided that a walk's choices do not restate, in the decisions' shape: its `invoke_mode` and, for a reagent, its `tool_servers`, each by `server_name` and `tool_patterns` (an agent's are its own tools', never chosen). A decision left out is its default (`open_inert`, no tool servers), so a re-grant sends these with its choices to renew them as they were. A head's tool server the athanor can no longer grant (removed, or its configuration no longer digests) is left out of them and named in `head_tool_servers_gone`: the re-grant renews without it, and the sheet lists it among what the grant removes. When the shape moved, `shape_diff` compares every reagent of the narrowed head with the current ask; each difference names its reagent (`node`) and marks a new or dropped dependency (`new`, `dropped`).

**Binding.** A binding names exactly one of `entry_id` and `share_id`; an entry of another kind, or whose destination does not cover the hosts and paths the need declares, is refused `entry_mismatch`, an attach-only entry bound where the reagent reads the value `disclosure_refused`, a shared key not offered to you `share_not_offered`, one whose owner does not stand `owner_not_standing`, a binding with no field map and none automatic `fields_unmapped`, and a map that is not total over the need's fields or names a field the entry lacks `invalid_field_map`, each naming the need. A grant's bindings fill one need: one names no `name` and is the default, and each other names its account (`name`) and rides beside it, so a call can name one. Each binding, and each selection, carries its `lifetime` — `{"kind": "standing"}` (the default), `{"kind": "until", "until": "<RFC 3339 UTC, at most 24 hours ahead>"}` or `{"kind": "once"}` (one root run) — and `renew: true` makes a consumed `once` binding usable again; both are part of what the commit digest binds. A selection names a lender profile by `label`, or binds an entry to the dependency's edge directly (`entry_id` or `share_id`, with `need` when the dependency declares several); a need the reagent provides takes no selection. A dependency's edge may bind named accounts as the reagent's own calls do: one selection of the edge names no `name` and is its default, an entry chosen here, and each other names its account (`name`, 1 to 128 bytes of text without a `|` or a control character) and an entry (never a `label`) for the default's need, checked as the default is and with a lifetime of its own, so a call through that edge can name one. A name used twice on one edge, compared by Unicode's full lowercase mapping, accounts beside no default or beside a key a lending profile lends, and accounts for another need than the default's are each refused as `invalid_argument`, naming the dependency; `profile/grant` re-issues the head's named accounts as they stand, and `publish` refuses an edge it would keep that carries them.

**Naming an account on a call.** A reagent's child call names the account it asks its dependency's edge for as `connection`, beside `reference`, `function` and `args` in `cyfr:host/invoke`'s `child`: `{reference: "r:local.mailer:1.0.0", function: "api#send", args: "{…}", need: none, connection: some("Work")}`. The child holds that account's binding where it would hold the edge's default, and a call naming none holds the default. Names compare by Unicode's full lowercase mapping, as a grant compares them, so a call naming `work` holds the account bound as `Work`. CYFR decides which names are one account, by its own Unicode tables: a command line built on other tables may send two spellings of one account in a grant, and CYFR then refuses that grant as `invalid_argument`, naming both spellings. An account the edge does not bind is refused `connection_not_granted`, a grant to make, and no default is used in its place. A run started outside a chain (`execution.run` over MCP or the API) names the account its own calls use the same way: its root holds the binding its profile binds under that name for the reagent's own calls, in place of the default, and that binding's lifetime is the one checked and, for `once`, consumed. A name the profile does not bind is refused `connection_not_granted` before anything runs, never run under the default. `execution.run_stream` declares no `connection`, and one naming it is refused as an unknown argument.

**An assistant's launch.** An `execution.run` an agent proposes for a reagent is a launch. It is refused when the agent is not offered `execution.run`, and an offered launch runs with nothing asked, as the turn's person, on the reagent's own grant: a reagent with no grant answers `consent_required`, with its setup path. A launch naming an account (`connection`) has it resolved on the reagent's own profile as it is decided: the decision binds the name as its binding stores it, whatever case the launch spelled it in, and the entry it resolved to. Before the launch runs, the name is resolved again. A damaged or lost head refuses the launch as damage, with its human-readable refusal sentence, never as a stale decision or setup to make. A store that cannot answer refuses as unavailable. An account on a readable head that now resolves to another entry or another stored name, or is no longer bound, refuses as a stale decision with nothing run, to be proposed again. A name the reagent's profile does not bind ends the turn as setup required, naming the account: the person grants it on the reagent's own profile, and the retry is a new turn.

**The preview is typed rows.** It answers `v`, `rows`, `removed` and `commit_digest` (the `Prima.ConsentPreview` document, whose shape `tests/fixtures/consent_preview.json` pins), beside the `proof` and `expected_consent_revision` a commit presents. `removed` lists every binding of the profile's head the revision drops, empty when it drops none: a binding whose key the revision no longer binds, or binds for another need, as a grant for another need of the reagent's own calls drops its default and its accounts. Each item names its `binding_key`, the `node` and `edge` it sits on, its `connection` for a named account, the `need` it was bound for (`null` when that cannot be told), exactly one of `entry_id`, `share_id` or `via` (the lending profile's label), and the entry's `name` and `source` when the entry can be read; items are sorted by `binding_key`, and the commit digest covers them, so a commit whose preview did not show a removal is refused. Each row is one resource an edge of the grant gives — a credential and its projection, egress, storage, tools, tool servers, limits, and for a tincture its frame capabilities, placement, background permission and the addresses its page may send to (`connect`), its streams and system actions, and for a canvas its controls, each with its label, the operation it runs, whether it declares arguments of its own (`fixed_args`, never the arguments) and where its one choice is picked from, and the acts on a card it declares, sorted, one row that holds exactly those and that a canvas declaring none does not have — with the entry it belongs to and whether a decision narrowed it. Render the rows yourself; there is no prose summary. Explanatory text, such as a need's reason, is shown but not bound, so rewording it invalidates no grant.

**Origins.** Every run records the origin of the path that admitted it, whatever credential it holds: `interactive` for Prism under a session or a paired device (a tincture's frame and a public tincture's page included), `programmatic` for the HTTP API and MCP, `schedule` for a schedule's fire, `webhook` for a webhook delivery. A child runs under its root's origin. The origin is for the record: a run stands on the grant of the person it acts as, whatever started it, so a reagent you granted runs from the screen, from a script with your key, on a schedule you made and from a webhook you made.

| Action | Key args | Returns |
|--------|----------|---------|
| `plan` | `ref` | needs and dependency needs, each with its `kind`, `provider`, `disclose_only`, `disclose`, `hosts`, `paths`, `candidates`, `suggested`, `choice_required` and `source`; the head's `head_bindings`, `head_narrowing` (its narrowing clamped to the current ask) and `head_decisions` (its invoke mode and a reagent's tool servers) with `head_tool_servers_gone`, and `shape_diff` when the shape moved; caps ask, candidate vault entries, `plan_token` |
| `preview` | `decisions` | `v`, `rows`, `removed`, `commit_digest`, `proof`, `expected_consent_revision` |
| `commit` | `decisions`, `plan_token`, `proof`, `commit_digest`, `expected_consent_revision` | the new consent revision |
| `grant` | `profile_id`, `bindings`, `expected_consent_revision` | the new consent revision and `removed` — binds vault entries to needs on an active owner profile whose reagent has not changed shape, CAS-checked like `commit`; a moved shape needs the walk again. The grant's full decisions are the bindings it names with the head's dependency selections and narrowing, which it re-issues, so `removed` lists what the whole revision drops, as `preview` lists it for those decisions, and never a dependency's binding the grant carries |
| `publish` | `profile_id`, `need_ids`, `durable_storage` | a `plan_token` for `commit` — stages a public profile from an owner profile, keeping credentials only for `need_ids`, and only a standing binding of your own entry: a binding that lives `until` a time or `once`, named accounts and a key shared with you are refused. A canvas is refused as `invalid_argument`: it is the person's own data page, so no public profile is staged for one. `commit` finishes it under a person's own signed-in session or a paired device, never an API key: with the session's token as the bearer, `publish`, then `preview` with the `decisions` it answered, then `commit` with those decisions, its `plan_token` and the preview's `proof`, `commit_digest` and `expected_consent_revision` makes the public profile, and revoking the entry's last active public profile makes it private again. No page in Prism, the CYFR app or the command line makes a tincture public yet, and none hands a program the session |
| `list` | `ref` | profiles + head revisions |
| `grants` | one of `domain`, `path`, `entry_id` | the athanor's active grants whose resources reach that egress domain, storage path or vault entry, read as the enforcement point admits them: wildcard domains included, a path by prefix, an entry by the revision's vault references, and a narrowed grant only as far as it was narrowed |
| `revoke` | `profile_id` | revoked — effective on the next run. Once you have said no to an entry's default grant, only your own consent grants it again; CYFR never does it for you, however many updates, removals and installs follow |

An API key may run `publish` and `preview`; its `commit` is refused (`This key carries no consent capability`): finishing needs a signed-in session or a paired device.

**Which runs used a grant.** `execution.usage` with a `profile_id` lists the root runs that profile admitted, newest first (`limit`, 20 by default, at most 1,000), each with its origin, its root and its time. A revoked profile's runs still answer, as history; another athanor's profile, or an unknown one, is refused as not found.

### Readiness and typed errors

`entry.setup_plan` answers "can this run?" before you invoke: its `consent` section lists the profile and one row per need (`satisfied` + a human-readable `detail`), and top-level `ready` is true only when the profile is active and every need is bound to a live, digest-matching vault entry.

Four typed errors cross every surface (MCP, HTTP, CLI, consoles) with normative payloads:

| Error | Payload | Meaning / next step |
|-------|---------|---------------------|
| `setup_required` | `{profile_id, node_ref, need, reason}` | Names the unbound need — grant a vault entry for it (`profile.plan`, or the entry's **Grant access** on the Compendium page) |
| `consent_required` | `{cause, ref}` | The run has no grant to stand on, and `cause` says why, for the entry `ref` names: `no_grant` when nobody has granted it or its default grant was ended only by removing the entry, `revoked` when you have ever revoked its default grant, `shape_moved` when its ask changed since approval. A `shape_moved` payload also carries the head's `profile_id`, `current_revision` and `shape_diff`, which shows each reagent's changes, naming its `node` and marking new or dropped dependencies with `new` or `dropped`. Grant it, or review and grant again. A reference that names no entry is `not_found` instead |
| `consent_conflict` | `{expected_revision, actual_revision, cause}` | `stale_plan` → re-run plan; `digest_changed` → re-run preview; `race` → retry commit |
| `confirmation_required` | `{id, operation, expires_at}` | A sensitive change needs the person's fresh confirmation before `expires_at`; nothing was changed, and it is no denial. `id` is the asking client's own secret for this one request: keep it, and never log or show it. The person confirms it with a fresh proof; `confirmation.pending` lists the pending confirmation by its ref, derived one way from `id`, never by `id` itself, and names the client that asked. Over MCP the asking client then repeats the same `tools/call` with `params._meta["cyfr/confirmationId"]` set to `id`, which no request log records; a repeat before the proof answers the same `id` and opens nothing, and a repeat after it completes the change once. To withdraw the request instead, the asking client sends a `tools/call` with `params._meta["cyfr/confirmationWithdraw"]` `true` beside that `id`: the withdrawal is that `id`'s and the asking credential's, whatever tool and arguments the call carries, no tool runs, and the answer is `-33101` with the cancelled sentence when the request still waited (confirmed or not) and is cancelled now, or `-32602`, the confirmation not found, when nothing of that credential's waits under that `id`, whatever the reason. The CLI repeats for you on a terminal: it shows the ref and repeats each time you press Enter, and Ctrl-C withdraws the request and says in one line which answer came, or, with no answer within five seconds or at a second Ctrl-C, that the request may still wait until its deadline. A plain HTTP endpoint carries no repeat |

On the MCP wire each arrives as a protocol-level JSON-RPC error — codes `-33501` (`setup_required`), `-33502` (`consent_required`), `-33503` (`consent_conflict`), `-33505` (`confirmation_required`) — with `error.data` carrying `{"tag": …, "payload": {…}}` and a one-line human summary in `error.message`. A plain HTTP endpoint answers the same `data` beside its `code` and `message`, `confirmation_required` at `428 Precondition Required`. Branch on the code (or `data.tag`); the payload is the table above.

### What a grant enforces

The committed consent is the runtime capability — `ask ∩ operator choices ∩ platform ceiling`, frozen at commit:

- **Domains** — exact (`"api.stripe.com"`) or wildcard (`"*.stripe.com"`); deny-by-default. Schemes default to https-only.
- **Private IPs** — all private/reserved ranges blocked (SSRF prevention) unless the ask carried `egress.private_ips` and the operator approved it. `169.254.0.0/16` (link-local / cloud metadata) is always blocked.
- **Addresses** — the engine resolves no name. CYFR resolves each outbound host and pins the address the engine connects to, under the execution's grant (`egress_pin`); `CYFR_PRIVATE_EGRESS_TARGETS` is CYFR's own and never applies to a reagent. The engine follows no redirect: a reagent's next request to a `Location` is the redirect's next hop, pinned from the request it came from, and a hop to another scheme or host is refused as `redirect_credentials`, so a request's credentials never cross origins.
- **Storage** — granted `storage.paths` (directory prefixes end with `/`, must start with `data/` or `entries/`) and `storage.actions`; empty = hard deny. A path is spelled as storage reaches it: no empty segment (`data//secrets/`), no `.` or `..` segment, and a folder ends in exactly one `/`. A manifest spelling a path otherwise is refused when it is published, and a grant already stored under such a spelling is refused at every run until it is granted again; the server lists those grants at boot and tells each athanor that holds one.
- **Tools** — granted patterns (`"execution.run"`, `"entry.*"`, `"*"`) expand to the concrete action list at commit; a tool added to the platform later never widens an existing consent. Discovery via `{"tool": "tools", "action": "list"}`.
- **Limits** — `timeout`, `rate_limit`, sizes, `max_concurrent_tasks`; the manifest's suggestions as adjusted by the operator, capped by the ceiling. Defaults when unasked: timeout `"3m"`, rate limit `{"requests": 100, "window": "1m"}`, memory 64 MB, request 1 MB, response 5 MB.

---

## Inbound Webhooks

A webhook (`webhook` tool, or the console's Webhooks page) is a `POST /hooks/:slug` a sender signs with HMAC-SHA256 under the webhook's secret. The signature header, `x-cyfr-signature` unless the webhook names another `signature_header`, carries `sha256=` and the lowercase hex HMAC of the exact body. A webhook that names a `timestamp_header` signs the time as well: that header carries the time the delivery is sent in Unix seconds, the HMAC is over `<time>.<body>` (the time, a dot, the body), and a time further from now than `webhook_max_skew_seconds` (300 by default) is refused as a replay.

A webhook names what each delivery runs: a reagent (`target_ref`, an `r:` reference), one of its functions (`function`, its canonical name, such as `api#on-push`), the profile its deliveries run under (`profile_id`) and an `args_template`, an object of arguments by parameter name (`{}` by default, at most 16 KB). A delivery calls that function in one of two forms. A function that declares a parameter `webhook` of the record `cyfr:host/types.webhook-request` receives the delivery there, beside the template's arguments: the headers CYFR passes on, lower-case and in the order received (`content-type`, `user-agent`, `x-github-event`, `x-github-delivery`, `x-gitlab-event` and `x-request-id`, never a signature header), the body, the body again when it is a JSON document, the webhook's slug and name, when the delivery was received and its request id. Any other function is an ordinary call with the template's arguments. A template that names `webhook` is refused at creation and at delivery, so no template field stands in for delivery data, and a body that is not UTF-8 text is refused `400` before any reagent runs.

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
| `GET /t/:athanor/:publisher/:tincture_name` and `…/*path` | A public tincture's entry page and files, to anyone. A tincture is public while it has an active public consent profile: make one by the `profile` tool's whole publish walk (`publish`, `preview`, `commit`, above), revoke it with `profile.revoke` (the route serves until the last active one is revoked), and read the current answer with `tincture_visibility.get`. The route serves no canvas: a canvas's address and files answer not found, as a private tincture's do |
| `GET /_s/:credential/:publisher/:name/:version/*file` | A private tincture version's files, under the asset credential the shell mints for a person; the credential is verified on every request and opens that version's files alone |
| `POST /_f/v1/invoke`, `/_f/v1/action`; `GET /_f/v1/socket` | A frame's data requests, made by the SDK with the frame's per-open credential as a bearer, or by a public tincture's page naming itself, and its stream connection, whose every subscription carries the credential; each request and subscription is admitted against the tincture's declaration and recorded like any other call. A canvas's credential is refused here: a canvas's stream connection is on its own data path |
| `GET /_c/v1/<asset credential>/<frame id>` | A canvas's page, for the open the frame id names, under the asset credential the shell minted for that canvas version: the version's entry document with a `<base>` naming the version's files and the SDK first in its head, under the canvas page's one Content Security Policy |
| `GET /_f/v1/o/<frame id>/socket` | A canvas's stream connection: only the bearer of that frame id's own open is admitted, and only for the streams its version declares; a canvas path has no invoke and no action route |

A path under `/_s/` or `/_c/v1/` carries a credential: no proxy in front of CYFR may log `/_s/` or `/_c/v1/` paths (the shipped `Caddyfile` keeps no access log). Every tincture response carries `Referrer-Policy: no-referrer`; each HTML page carries the Content Security Policy derived from the tincture's declaration. The guide lists the headers, the frame's policy and the wire's shapes.

---

## Tincture Data

Tinctures don't have their own database. They get data two ways:

- **Live data** — call your backend reagents from the browser with `cyfr.invoke()` (see the SDK in the [Tincture Guide](tincture-guide.md)). The reagent fetches from your real data source server-side and returns the result; credentials and consent are enforced for you.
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
| `write` | `name`, `template` (`vanilla` or `react`), `files` (each file's relative path to its UTF-8 text), and the parts of the canvas block the version uses, each optional: `data` (the canvas-readable streams it reads), `feeds` (the bound feeds it reads, by name), `controls`, `prefs`, `chrome` (the path of its chrome declaration among `files`), `params` (the shape of what it reads of a card's `params`) and `acts` (the acts on a card it sends), as the [Tincture Guide](tincture-guide.md#the-canvas-declaration) gives them | Hold the files and the declaration to their rules and build a `react` version, then allocate the next version, one patch above every version allocated, installed or shipped, create that version whole in one commit, never over a version that exists, and register it. `files` holds at most 64 files of 524,288 bytes together, the tool's own bound beside the athanor's storage cap, each path a safe relative one other than `cyfr-manifest.json`, `index.html` among them. A `vanilla` version's files each end in a served type, and the tool adds the card pieces, `cards.js`. A `react` version's files are `index.html` and files under `src/` and `public/`, which may also end in `.ts`, `.tsx`, `.jsx`, `.json` or `.css`; the tool adds the React template's `package.json`, `package-lock.json`, `tsconfig.json`, `vite.config.ts` and the card pieces, `src/cards.js`, builds the version on the builds service and commits its `dist/` with it. A `files` that names a file the tool adds, or a path beneath one, is refused. The manifest is the tool's: the canvas block of the parts given, and the template's entry and build. Answers the `canvas`, the `version` and the pinned `reference`. A refused file, declaration or build allocates nothing, and so does a `react` write on a server with no builds service, refused `unavailable`; a name installed as a tincture that is not a canvas is a `conflict`. It opens no stream and activates nothing: a browser validates the version first |
| `activate` | `canvas` (its reference with no version), `version`, `frame`, `outcome` (`ready`, `not_ready` or `died`) | Report a browser's trial of a version in the frame named: `ready` when the page called `cyfr.ready()` within ten seconds, `not_ready` when it did not, `died` when it failed or its frame went away. It spends that frame's validation credential for every outcome, and refuses `forbidden` (`not_validated`) without one, or with one minted for another canvas's trial, which it leaves unspent. `ready` makes the version the working one and keeps the one it replaces, once the canvas's grant is current (`consent_required` otherwise). `ready` changes nothing for a version of the working one's precedence, the working version or another build of it, and for a version older than the working one it changes nothing and answers `conflict`, since a newer version is working; any other outcome records the failure alone. It answers `activated` true only when the outcome is `ready` and the version named is the working one. Never from a chain |
| `restore` | `canvas` (its reference with no version) | Make the kept version the working one again and keep the one it replaces, under today's grant (`consent_required` otherwise); `not_found` without a kept version, or when the kept version is no longer installed. Never from a chain |

### The layout (`layout` tool)

A person's layout names the canvas that draws the daily thread and the default canvas for workspace threads, and holds the daily thread's tinctures: per posture (`hand` or `desk`), the tinctures open over its canvas and where each stands. It is the version-4 document `Prima.Layout` defines, `{version: 4, daily, workspace, postures: {hand|desk: {tinctures: [{tincture, placement, order, minimised, ...}]}}}`. `daily` and `workspace` are each required, a canvas's versionless reference in its canonical spelling, of any publisher; one naming a canvas nobody installed is kept, and a thread it would draw shows no canvas. `workspace` draws every workspace thread whose own row names no canvas; a workspace thread's own canvas is named by its Aqua (`workspace.canvas`) and kept whatever the default becomes. Per posture the document places at most 32 tinctures, each at most once. Each has its `placement`, an `order` from 0 to 1,000,000 (the stacking order of windows, the left-to-right order of tiles) and whether it is `minimised`, and exactly the keys its placement takes: a `window` its `geometry`, `{x, y, w, h}` in hundredths of a percent of the tinctures' area, the screen between the top bar and the shelf (`x` and `y` from 0, `w` and `h` from 1, each to 10000); a `tile` its `side`, `left` or `right`, and its `share` of that area's width, 1 to 10000; a `full` one nothing more. A posture the document does not name places nothing. Each tincture is a versionless reference, so the layout follows a tincture's new versions. An unknown key anywhere, or a document of any other version, is refused. The layout names canvases, tinctures, placements and geometry and nothing else, so editing it can only arrange: it never names an operation, a stream or a grant.

A workspace thread's own tinctures are its arrangement, kept with the thread: `{postures, browser}`, `postures` in the layout's grammar and `browser`, optional, the thread's browser view placed the same way without its tincture.

| Action | Key args | What it does |
|--------|----------|--------------|
| `get` | `posture` (optional, `hand` or `desk`), `thread` (optional, a workspace thread's id) | The caller's document, its `revision` and `digest`, and `shipped_default`: a person who never arranged one gets the shipped layout, `t:local.canvas` for `daily` and for `workspace` and no tincture placed, at revision 0, and a person whose stored document is of a version this CYFR does not read gets it at that document's revision, so their next `edit` replaces it. With a `thread`, that thread's arrangement and its `revision` in the document's place, at revision 0 and placing nothing for a thread never arranged. With a `posture`, also that posture's `arrangement`: the tinctures it places in the document answered |
| `edit` | `document` (the whole document), `revision` (the one `get` answered) | Publish the document, held to its shape, at that revision. A layout published since refuses the edit as a `conflict`, merging nothing; otherwise it answers the new `revision` and `digest`. Every shell the person has open reads the layout again when the edit is announced, or on its next posture change or reconnect when the announcement does not go out |
| `arrange` | `thread`, `arrangement` (the whole arrangement), `revision` (the one `get` answered for the thread) | Write the thread's arrangement at that revision. One written since refuses it as a `conflict`, merging nothing; otherwise it answers the new `revision`. Every shell the person has open reads that thread's arrangement again when the write is announced |

A layout is a person's: a caller that is not one is refused as `invalid_argument`. `edit` and `arrange` are reached by the CLI, the API, a device paired with the person and the console, for the person: the shell writes each arrangement the person makes, the daily thread's with `edit` and a workspace thread's with `arrange`, and Aqua's page writes the two canvases the person picks there with `edit`. A run reaches them as an agent that is offered them and whose grant names them exactly. No tincture declares either among its actions, a manifest of any kind but an agent's that names one in `caps.tools` is refused, and no pattern (`*`, `layout.*`) grants either, so no other entry's grant holds them.

### Cards (`card` tool)

A card is a piece of a thread's work, a note or a question, kept as rows of the thread: Aqua writes it, and the thread's canvas acts on it. Each has a key in its thread, like `C17`, named with its day from another daily thread (`2026-11-29/C17`); a `kind` (`task`, `question`, `note` or `group`), a `title`, a `text`, a `mark` (`open`, `done` or `dropped`), what it `asks` (`one` or `many` of its `choices`, or `words`), the card it is `inside`, those it comes `after`, and `params`, a JSON value of at most 4,096 bytes that a canvas reads by its own declaration. No model is handed a card row: Aqua reads cards with `read`.

| Action | Key args | What it does |
|--------|----------|--------------|
| `put` | `cards` | Write 1 to 20 entries under the calling turn, every one or none, naming a refused entry by its index. An entry is a new card's fields, or an existing card's key as `card` with the fields it changes; a new card's `as` names it for the call's other entries to be `inside` or `after` it. Answers each card's `key`, how it `stands` and its `revision`. A `params` given replaces the card's whole, and `{}` clears it; `asks` `none` asks nothing, an `asks` other than `one` or `many` clears the `choices`, and an `inside` of `""` takes the card out of the one it sits in. Only Aqua's own turn calls it: a crew member's turn, a page's call and a reagent's call are refused `forbidden`, and so is such a call's post that names a card |
| `read` | `thread`, `card` (a key), `closed`, `cursor` | Of the calling turn's own thread, which `thread` may name too, unless `thread` names another: a workspace thread of the athanor, archived or not, which only a daily thread's turn may name. That thread's cards are read, never written, and the thread is recorded among the turn's read threads before the answer, even an empty one. Another thread named from a workspace thread's turn is refused `invalid_argument`; a daily thread, a member's thread or one the athanor does not hold is `not_found`, and so is a thread deleted while it was read; another thread the cards name deleted meanwhile refuses the read, to be read again. With `card`, that card whole: its fields, how it stands, its answer, the jobs handed on it (the member, and when each was asked, delivered and ended) and the files posted on it. Without, a page of the open cards, those waiting on the person first, then oldest first: at most 50, ending before the card that would take it past 200,000 bytes as rendered, though a first card past that bound alone is a page by itself. A read is of the thread named in `thread`, else of the turn's own; `next` continues only the list it came from: passed as `cursor` with the same `thread` and the same `closed`, it reads the page after, a named thread checked and recorded again; passed with any other, it is refused `invalid_argument` or reads another thread. `closed` lists the done, dropped and dismissed cards and those hidden inside a dismissed one, the latest changed first. Only Aqua's own turn calls it |
| `act` | `acts` | One or more acts in order, each a card's first row's id as `card` and its `act`: an `answer` with `question` and `picked`, `words` or both, `words` at most 4,096 code points; a `dismiss`; or a `change` with `set`, one or more of `title`, `text` and `params`. A list that does not fit that shape, an unknown field among it, is refused whole before any entry runs. A thread's canvas alone sends it: under that canvas's context the whole list is written or none, as rows that name the canvas, opens no turn and is recorded for Aqua to be told, at once when it holds an answer and otherwise once the thread's sends are five seconds quiet. From no frame it is refused `forbidden`, and from a frame bound to no thread `invalid_argument`, with nothing written. Interactive: a signed-in person or a paired device, never an API key |

### Feeds (`feed` tool)

A feed is one function of an installed reagent, run with fixed arguments on an interval, whose result a canvas reads by the feed's name. Its result is the function's result itself, held to the shape the reagent's manifest declares for that function (`results`, the [Reagent Guide](reagent-guide.md)); a result outside that shape is refused, the run completing all the same, and a refused result changes nothing. A feed fires as a schedule does, under its profile, with the `schedule` origin, and an athanor holds at most the operator's `max_feeds_per_athanor` live feeds (1,000 unless the operator sets it, and 0 removes the ceiling), counted apart from its schedules.

| Action | Key args | What it does |
|--------|----------|--------------|
| `bind` | `name`, `label`, `reference` (versionless), `profile_id`, `function`, `args` (a JSON object), `interval_minutes` (1, 2, 3, 4, 5, 6, 10, 12, 15, 20, 30 or 60), `actions` (up to 8 of `{name, label, kind}`: `refresh` reruns the feed, `run` runs its own `function` with its own `args` and publishes nothing, and a `run` may name in `pick` the one argument of its function, absent from its `args`, that a press's picked value fills) | Pin the installed version, copy the function's declared result shape into the binding, check that the caller may bind the profile, whose grant its fires stand on, then create the feed. Answers its `binding` id, `feed` name, `label`, `interval_minutes` and `actions`, never its arguments. Refused `forbidden` (`feed_cap`) past the athanor's feed ceiling, `conflict` for a name a live feed holds, `not_found` for a reagent not installed, `invalid_argument` for a function with no declared result shape. It is external in kind, and the assistant binds one as any offered call |
| `list` | — | The athanor's live feeds: each `binding`, `feed`, `label`, `reference`, `function`, `interval_minutes`, `result_shape`, `actions` (`name`, `label`, `kind`), and the `revision` and time (`at`) of its last accepted result. Never a feed's arguments or a result's value |
| `remove` | `binding` | Remove the feed. Its name is free again, and binding it again is a new binding id. A fire in flight finds it gone and writes nothing |
| `press` | `binding`, `action_name`, `pick` (optional) | Run one of the feed's actions under the feed's profile. A `refresh` claims a fresh revision, accepts the run's result as a fire does and publishes it, answering the `revision`; a `run` publishes nothing and answers its `execution_id` and `status`. `pick` is the value a canvas's control picked, given exactly when the action names a `pick`, which a refresh never does: the run's function takes it as the argument the action's `pick` names, and a press that gives a value where none is named, or none where one is, is `invalid_argument` before anything runs. A binding id that is no longer live is `not_found`, so a control drawn before a removal or rebind never presses the new binding. External only, never from a chain: from a canvas it runs only on a press of the visible canvas that the shell forwards within moments of the person's own input, never from a script on its own, and sends here, and the CLI and the API reach it as any external operation |

A canvas's code has no verb that binds, changes or refreshes a feed: it reads feeds, and from a canvas only a press the shell forwards within moments of the person's own input, never from a script on its own, reaches `press`; the CLI and the API reach `press` as any external operation.

Twelve streams carry what a canvas reads. Each declares a shape, which `canvas.catalog` lists, and only a canvas declares a stream that declares a shape, in its canvas block's `data` or `feeds`: publish refuses one in any other tincture's declaration, and an open from a frame whose version is not a canvas is refused `forbidden` (`canvas_stream`). Each keeps one delivery contract, which `canvas.catalog`'s documentation states (`Compendium.Canvas.catalog/1`) and its entries carry per stream: a subscriber is handed the stream's current items first, each marked `"refresh": true`, then `snapshot` with when the read began, then one event per change. Every payload carries `revision` and `at`: on one subscription a change of an item delivered after another carries a higher revision, whatever the clock of the member that told it, and an equal one is the same change heard twice (the revision orders delivery on that subscription alone, never across a reopen); an item is named by the field the entry's `key` names, leaves as its `removal` kind, and a change of a `reread` kind is answered with a fresh picture (`resync`, the items, `snapshot`) in its place. The picture is read again at half its `stale_after` and when the connection fell behind, beside the connection and within a deadline, and a stream that cannot be read now, whose picture reached its bound with no fresh one, or that the frame's grant no longer covers is told so (`unavailable`, `stale`, `denied`), never left waiting; the SDK hands each to `cyfr.stream`'s handler and its handle's `state` ([Tincture Guide](tincture-guide.md#streams-and-feeds)).

| Stream | Subject | Each event |
|--------|---------|------------|
| `feed.results` | A feed's name. It selects which payloads are delivered on the athanor's one feeds topic, and only a canvas's frame opens the stream | `binding`, `feed`, `revision`, `at`, `result`, `label`, `actions` (`name`, `label`): an accepted result, published only after it was kept. Never the feed's arguments. The refresh is the feed's last accepted result |
| `runs.changes` | — | `kind` (`started`, `completed`, `failed`, `cancelled`), `execution_id`, `parent_execution_id`, `reference`, `function`, `duration_ms`, `started_at` (when the run was admitted, ISO 8601 UTC), `ended_at` (when it ended, null while it runs), `error` (`class` and `cause`, never the sentence, which may carry a reagent's own words; every cause is listed with its readable sentence as the labels of its enum in the shape `canvas.catalog` answers; a run keeps the class it failed in, so a refresh reads the cause the live event carried, and a run the reagent itself broke, by a trap, is `internal`, read as `failed`), `origin` (who started it: `interactive`, `programmatic`, `schedule` or `webhook`; null for a run another run started), `retryable` (whether `execution.retry` runs it again, by the rule the retry answers by). Never a run's input or output. The refresh is the athanor's 20 newest runs that are not an agent's turn |
| `schedules.changes` | — | `kind` (`changed`, `removed`), `schedule_id`, `name`, `reference`, `cron_expression`, `status`, `next_run_at` (null while the schedule is paused), `last_run_at`, `run_count`, `error_count`: a schedule as a committed create, edit, pause, resume or run left it, and `removed` with the schedule as it was when it is deleted. Never its input, metadata or profile. The refresh is every live schedule of the athanor, paused ones included, each as `changed` |
| `schedule_runs.changes` | — | `kind` (`fired`, `failed`), `schedule_id`, `occurrence_id`, `execution_id`, `scheduled_for`, `reason` (`class` and `cause`, listed as a run's are): an occurrence of a schedule fired or failed, keyed by its `occurrence_id`; a schedule that failed before it claimed any occurrence is told with none, a change no item holds; a feed's fire is not a schedule run. The refresh is the athanor's 20 newest occurrences of schedules, oldest first, a `failed` or `uncertain` one as `failed` and any other as `fired`, each with no `reason` |
| `activity.changes` | — | `kind` (`started`, `ended`), `id` (the job's own id, its key), `member` (the crew agent's name), `asked_by` (the asking person's public name, `Aqua` for the soul, or the asking agent's name), `title` (the short title `crew.ask` gave the job, at most 64 characters, or null), `since`, `status` (the job's turn state): a crew member's job as it is accepted, starts and ends. Never the task's text or a person's id. The refresh is every open job of the athanor's crew, oldest first, each `started` |
| `attention.changes` | The holder's own user id, supplied when the open names none | `kind` (`grant_request`, `confirmation`, `question`, `failed_run`, `failed_schedule`, `file_offer`, or `removed` for an item that stopped waiting), `id`, `label` (the record's own name), `since`, `destination` (`kind` `page` with a `page` of the Dashboard's `executions`, `schedules` or `files`, each of which a canvas opens with `cyfr.settings(page, ref)`, and the record's `ref`, or `kind` `ref` with a confirmation's, a question's or a request's `ref`, which the system layer already shows), `outcome` (on `removed`, how the item left: `expired` when its time ran out, `withdrawn` for a voided confirmation, a question whose run ended before its deadline, a withdrawn offer, a deleted schedule or a request whose frame closed, and `resolved` for every other end; null on a waiting item): what waits for the person, each a reference to a record its owner keeps — a frame's request waiting in the prompt CYFR shows above every frame, by the operation it asks for (or the entry a grant names), held by the shell that shows it, an open confirmation by the title its operation declares for a person ("Add the program"), a reagent's open question by the reagent's name and the action it asks about ("tables wants to delete a table"), a reference whose newest top-level run failed (its `id` the reference, settled by that reference's next run), a schedule whose latest occurrence failed (settled by its next completed run or its deletion), an offer of files to the person. Never a message, a credential, a diagnostic sentence or an operator's item. The refresh is every item waiting now, at most 20 failed runs |
| `entries.changes` | — | `kind` (`installed`, `removed`, `pushed`, `changed`), `ref` (versionless, its kind the reference's letter), `name`, `icon`, `version`, `update_available`, `grant_current`: the athanor's installed entries on the registry's own topic. The refresh is every installed version as `entry.list` reads it, each `installed`, with its icon hint, whether a newer shipped version exists and whether a tincture's grant is current (`null` for a reagent, granted through profiles); a live `removed` names the version by `ref`, `name` and `version`, and an `installed`, a `pushed` or a `changed` (a grant committed or revoked, or any other registry change) reaches a canvas as a fresh picture in its place, so it holds each version whole. Whether a tincture is open over a canvas is the shell's `installed` push |
| `vault.changes` | — | `kind` (`changed`, `removed`), `name`, `type` (the entry's credential kind), `status` (`fine`, `needs_reauthorisation`): each standing vault entry as a committed write left it, `removed` by name once a delete, a revoke or a rename takes the name away. Never a value, a field, a destination or a last use. The refresh is every standing entry as `changed` |
| `threads.changes` | The holder's own user id, supplied when the open names none | `kind` (`daily` or `workspace` for a thread of the person's athanor with Aqua, `shared`, or `removed` for a thread that left the person's list), `id`, `title` (a daily thread's is its date), `tags` (a workspace thread's, free words in lower case in the order its Aqua or its person wrote them; empty for a daily or a shared thread), `people` (public names: a display name, else the `@handle`, never an email or an id), `last_activity`, `waits_on_you` (a workspace thread of the person's athanor that needs them), `unread` (how many of the thread's posts the person did not send arrived after the newest one they have had open), `archived` (whether a thread of the person's athanor is archived, shown behind the list's Archived filter; null for a shared thread): the person's daily and workspace threads and the active shared threads they sit in, as a create, a message, a turn's end, an archive, a workspace thread's new title or tags or the person's own read mark left them, and `removed` on a delete, a shared thread's archive or a leave. Never a message. The refresh is that list, the latest activity first: the latest 200 threads of the athanor not archived and the latest 200 archived, an older one found by search |
| `cards.changes` | The thread the canvas's frame is bound to, a workspace thread's id or `daily`, supplied for it; a frame bound to no thread is refused the stream | `kind` (`card`, `job`, `file` or `thread`; after a committed write of Aqua's, the person's or a canvas's moved the thread's cards, the frame's socket answers with a fresh picture, which the page hears as a resync, never as an item of its own), `id`, and the fields of its kind: a card's `card_key`, `title`, `text`, `params` (whole), `card_kind`, `mark`, `stands`, `waits`, `asks`, `choices`, `question` (the identity of the question as the card reads now, which `cyfr.card` sends back to answer it), `answer` (the labels picked, the words and when), `inside`, `after`, `order` (its rank by when it was made, its own and stable), `done` and `of` (the tasks inside it), `jobs_more`, `files_more`, `made_at`, `closed_at`; a job's, a request to a crew member, `card` (null for one that names none), `member`, `title` (null for one with none), `status`, `asked_at`, `delivered_at`, `ended_at`; a file's, posted on a card, `card`, `post`, `stored_name`, `name`, `media_type`, `size`, opened with `cyfr.show` by its `id`; a thread's `title`, `status`, `done`, `of`, `at_work`, and on the bound thread's own item `open_more`, `closed_more`, `jobs_more`, `threads_more`: the thread's cards as they stood when read. A hidden or dismissed card is never sent. The refresh is the bound thread's own item, its 200 open cards (those that wait first), the 50 closed most recently (on the daily thread, those closed today in the person's time zone), each card's 20 newest jobs and files, the 50 newest jobs that name no card, and, on the daily thread, the cards of every daily thread and the summaries of 50 workspace threads not archived, those that need the person first |
| `files.changes` | — | `kind` (`file`, `offer`, or `removed` for an item that left), `id` (a file's path in the athanor's tree, like `data/reports/q3.csv`, or an offer's id), `name` (the file's own name, or an offer's first file's), `type` (that file's media type, as the download route serves it), `changed_at` (when a file's last write or delete settled, or when an offer was made), `from` (an offer's sender by public name; `null` for a file): the person's files under `data/` as each committed write, delete or guest's settlement left them, and the offers of files waiting for the person's answer. `removed` names a file deleted, a folder deleted whole, which takes every file at or under its path, or an offer accepted, declined, withdrawn or expired, and reaches a canvas as a fresh picture in its place, since the next newest file takes a removed one's place. Only `data/` is listed: the other folders are an entry's, Aqua's, a note's or a thread's, which their own pages and streams show. Never a file's contents, a download link or a person's id. The refresh is the 20 newest files, newest first, then the waiting offers, oldest first |
| `system.changes` | — | `kind` (`changed`), `health` (`ok`, `degraded` when a service does not answer, `low_storage` when the CYFR's storage reserve is spent and it takes in no new bytes), `storage_used` and `storage_cap` (the athanor's stored bytes and its cap, `null` when none is set), `model_connected` (Aqua's own brain can answer), `crew_ready` and `crew_total` (the crew members whose brain can answer, of all of them), `version` (the running CYFR's), `update_available` (the release channel `cyfr update` reads lists a newer release; `null` until it has been read, at most once a day): one whole status, told again when a fact of it moves, rechecked every minute and at once when a key or an entry of the athanor changes. Never a key, an address or a service's own message. The refresh is the status now |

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
administrator, a mark on their person that no other
path writes: minted
their own athanor past the server caps, never denied by the allowlist, and able
to run the operator verbs (`door.*`).
The capability is over the instance: an operator works inside their
own athanor like everyone else and enters no other — opening another person's is
refused like anyone's — and there is no cross-athanor reach. They hold no seat in
a shared thread by the capability, and read one only where they sit. The **server allowlist** (Settings → Server allowlist,
whose Allow and Deny take a name or `*`) judges accounts: one its setup or an invitation
admitted signs in by the allow of its identifier (`per_…`) that admission wrote, and
any other when `*` or an allow naming its identifier admits it, unless a deny names it.
An entry given a name keeps the identifier the registry answers for it, with the name
beside it. `*` also admits, as a new person here, any account of the account service
this CYFR names. An invitation's redemption writes an allow of the account's
identifier, unless a deny names it, and a deny always outranks an allow. Threads never
widen the allowlist otherwise: adding an unknown identifier to a shared thread leaves
an invitation that activates at that account's first admitted sign-in and, when the
allowlist would refuse it, a request for the operator.

### Invitations (`invitation` tool)

An invitation is to this CYFR: its link admits the account that redeems it, making
the person here, with their own athanor, when this CYFR does not hold them yet. It works once and expires
after seven days, and its code is shown only when it is made.

| Action | Key args | What it does |
|--------|----------|--------------|
| `create` | optional `thread_id`, `name` | Make an invitation. With `thread_id`, a shared thread you sit in while it is active (never a pair), it seats its newcomer there; without, it names no thread, and only the platform administrator makes one (**Settings**, under **Invitation links**, **Create an invitation link**). `name` is the name the new account page fills in. Answers the invitation and `invitation_url`, once, and `local_only: true` while CYFR's address is this computer's alone, so the link opens nowhere else |
| `list` | — | The invitations you made, or every one for the platform administrator, newest first: each with its `state` (`pending`, `redeemed`, `revoked`, `expired`), its expiry, the `name` it offers, the `thread_id` and, to a viewer seated there, `thread_title` it names, and, for a private invitation, the `app_code` the CYFR app it admits shows |
| `revoke` | `invitation_id` | Close a pending invitation, as its issuer or the platform administrator |

An operator keeps their keys in their own vault, as everyone does, and offers one to the people here by sharing it with everyone: such a share is what a new person's first sign-in binds when it fits ([Shares](#shares-share-tool)). The people it is offered to grant it through the same consent walk as their own entries; no share bypasses consent, egress or caps, discloses the key, or lets an MCP definition name it.

### An archived athanor

A deny archives the person's own athanor: its keys are revoked and its
running work is cancelled, and its storage tree (`data/athanors/<id>/`) and
rows stay in place, so allowing the person on the allowlist again reopens it
intact.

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
address is the one CYFR pins for it under the run's grant (see [What a
grant enforces](#what-a-grant-enforces)).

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
wire; every compose deploy starts it. A program row (`"transport": "program"`) is one command and one
environment, marked by how it is spoken to: `mcp`, CYFR's MCP client
speaking to it over the lines of a session the service runs for it, its
tools named `<row>:<tool>`, or `driven`, a program a person or a brain
runs. A package that bundles several MCP servers is a row for each. A
tool server elsewhere is an `http` row. Adding a program, every update
that changes its definition and its removal, an update that makes it a
tool server elsewhere included, are each confirmed by the person, who is
shown the whole definition (`program_definition`, as `mcp_servers`
documents it). A program's process runs under a pooled uid of its own, or
its person's disk's, started by `cyfr-locus`, with an environment built
only from its definition and a memory bound of its own; the service keeps nothing of CYFR's, and CYFR
sends each program's definition again when the service restarts. With the URL or the key unset CYFR refuses programs; with a
malformed value it refuses to boot. `.env.locus.example` documents the service's own `LOCUS_BACKENDS_*`
side.

A program's environment may name only a single-field disclosed entry of its own athanor (`NAME=vault:entry`). An attach-only entry is refused when the definition is made and when the program starts, and a key shared with you is never available to a definition. Material is resolved in the host and sent sealed to the backends service for that server's environment, never in the command line.

Every program's session runs in a space of its own, a user, network, IPC, pid, mount and cgroup namespace with files of its own: its own loopback, which no other session shares (two sessions of one kept folder each bind a port of their own there), and one route out, which Locus's guard makes for it before it starts, to the hosts its row named at that start or, with none, the public hosts. It lists and signals its own processes alone, under the space's first process, which ends them all when the session ends; it sees the image read-only, its own `/proc`, `/tmp` (its `TMPDIR`, charged to the session), `/dev/shm`, `/run` and terminals, the memory cap of its own group at the root of its cgroup tree, and its own home directory, the only one it sees, with, for a kept folder, its person's `/work`, which all their programs share; and it mounts nothing. So a program's command line is read by the processes of its own session alone, never by another session's or another athanor's. The service gets this from its seccomp profile and, on a host with AppArmor, the profile `.env`'s `CYFR_LOCUS_APPARMOR` names, `cyfr-locus-` and 12 hex digits of its content's hash, which the first `cyfr up` and `cyfr update` load from `cyfr` itself and the service proves at its start it runs under. On a Linux host whose kernel enforces no AppArmor, as on Docker Desktop, the option is ignored and nothing stands in the place of Docker's masks: the keeper starts, says so once in its log, and alone, never a space, may write `/proc/sys`. A program's command runs as `/bin/sh -c command`, so the safe route for a credential is still the program's environment, where it reads the value itself. A definition whose command names `vault:` is refused: a vault reference in a command is never resolved, so the program would receive the reference's text. A command that holds one of its own vault-bound env names as an expansion (`$NAME`, `${NAME}`, `${NAME:-…}` and every other `${NAME…}` form, quoted or escaped alike), or holds, beside a vault-bound name, a form that computes a value when the shell runs it — a command substitution (`$(…)`, a backtick, `${ …; }`, `${|…;}`), an arithmetic expansion (`$((…))`, `$[…]`) or an indirection (`${!…}`) — places the value on the command line, where every process of the program's own session can read it. The administrator decides: such a definition is saved and its program starts, and CYFR warns, naming the variable, in the answer to `mcp_servers.create` and `mcp_servers.update` (their `warnings` list), in the console's flash, in `mcp_servers.get` and in the log each time its program starts. The check reads the command's text with its line continuations joined; a command with no vault-bound name carries no warning. What the program does with a value is its own: a command such as `printenv NAME | xargs …`, or a program that passes the value on the command line of a process it starts, puts it on a command line every process of that session can read, and no warning says so.

On a Linux host that can run virtual machines, each person's programs run in a small computer of their own: a virtual machine, on a kernel of its own, that holds their disk. The machine needs `/dev/kvm` and `/dev/net/tun`, which `cyfr update` finds and writes to `.env` as `CYFR_LOCUS_KVM` and `CYFR_LOCUS_TUN`, saying first what it removes, and room for a first program and its computer. The keeper decides at each start; its start line in the `locus` log says why it gives spaces, and Settings says which the machine gives. No setting turns it on where the keeper finds it cannot.

### Running a worker outside Compose

The `cyfr-locus` image also runs without the shipped `docker-compose.yml`:
on another container platform, or on a host of its own. Its entrypoint,
`cyfr-locus serve`, starts a role process for each `--role` whose key
(`LOCUS_<ROLE>_KEY`) its environment holds, and hands each only its own
`LOCUS_<ROLE>_*` variables, so the container is given what compose's
`environment:` gives the `locus` service besides the settings of its env
example (`.env.locus.example`), the pool's numbers, each role's processors
and each runner's, and the runners' count (`LOCUS_CORE_RESERVE_BYTES`,
`LOCUS_SERVICE_BYTES`, `LOCUS_<ROLE>_CPU_LIMIT`,
`LOCUS_RUNTIME_RUNNER_PROCESSORS` and `LOCUS_RUNTIME_RUNNERS`, which the
keeper writes into its cgroups and its pool and no role is handed), and the hardening the compose file gives the service:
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
# 1. Start CYFR, open the setup link it prints in a browser and set up your account,
#    then make an API key on CYFR's API Keys page for the command line
cyfr up
export CYFR_TOKEN=cyfr_sk_...

# 2a. Use the shipped reagents (e.g., the openai model reagent)
cyfr register
#     Grant it: on Compendium, open r:local.openai and choose Grant access

# 2b. Or create a new reagent from scratch
cyfr new reagent my-api
#     Edit data/athanors/{athanor_id}/entries/local/r/my-api/0.1.0/src/src/lib.rs
cyfr build compile r:local.my-api:0.1.0
#     Grant it: on Compendium, open r:local.my-api and choose Grant access

# 3. Create an API key for your app (confirm it in Prism or on the box)
cyfr key create --name "my-app"

# 4. Use the returned key in your app's Authorization header
#    Authorization: Bearer cyfr_sk_...
```

The Prism console is served at the server's private address, `http://h-<16 characters>.localhost:4000` on its own machine (`cyfr up` prints it on the machine's own screen, `cyfr access status` anywhere), and at its browser address when it has one, the same endpoint as the API: the canvas at `/`, and each athanor's pages under `/a/<athanor>/…`, each opening over the canvas, among them its executions, activities, builds and the Compendium, each updating as a run progresses.

From here, your app can POST to `/mcp` with the API key and run any reagent you've granted.

### Development Workflow

**Reagents** — when iterating, the core loop is:

```
edit source → cyfr build compile <ref> → cyfr run <ref> <function> --args <json>
```

- `cyfr new reagent <name>` scaffolds a new reagent project (run once)
- `cyfr build compile` compiles, saves `reagent.wasm` with its `wit/` folder, and auto-registers it with its functions in one step
- `cyfr register` is only needed if you build reagents manually outside of `cyfr build compile`
- Reagents and tinctures installed via `cyfr pull` are written into the athanor's entry tree (`data/athanors/{athanor_id}/entries/`) and indexed automatically

**Tinctures** — vanilla (no compile step) or React (requires build):

```
Vanilla:  cyfr new tincture <name>                    → edit HTML/JS/CSS → reload (cyfr register only for files changed on disk outside CYFR)
React:    cyfr new tincture <name> --template react   → edit src/App.tsx → cyfr build compile
```

- `cyfr new tincture <name>` scaffolds vanilla HTML/JS/CSS (SDK is auto-injected at serve time)
- `cyfr new tincture <name> --template react` scaffolds a React + TypeScript + Vite project (`cyfr build compile` builds it and registers it)
- Built tinctures run `npm ci && npm run build` via Locus, installing exactly what `package-lock.json` pins — output is static HTML/JS/CSS, no runtime dependency
- Tinctures call backend reagents via `cyfr.invoke()` — declare dependencies in manifest `dependencies.static`
- Open it from the canvas, at `/a/<athanor>`

See the [Reagent Guide](reagent-guide.md) for the full development loop and reagent authoring details.
