# Component Reference

Build, test, and run WASM components for CYFR. WASM components are sandboxed WebAssembly modules that export a single function taking JSON in, returning JSON out, built with the [Component Model](https://component-model.bytecodealliance.org/) targeting **WASI Preview 2** (`wasm32-wasip2`). Any language that compiles to WASM works — all examples use Rust, built with plain Cargo. For tinctures, see the [Tincture Reference](tincture-guide.md): A tincture is a page that runs in its own sealed frame on your screen, with only what you grant it. A canvas is the tincture beneath the others: your desktop page. Aqua's own tree, with its scrolls, follows the components' model ([Bundled Components and Upgrades](#bundled-components-and-upgrades)): A scroll is a set of written instructions Aqua follows.

---

## Quick Reference

| Prereq | Install |
|--------|---------|
| Language with Component Model + custom WIT | See table below |
| `wasm-tools` | `cargo install wasm-tools` |

**Language**: Rust, built with plain Cargo for `wasm32-wasip2` and [wit-bindgen](https://github.com/bytecodealliance/wit-bindgen) (all examples below). Other languages work if their toolchain supports custom WIT worlds.

> `rustup target add wasm32-wasip2`

```
your-project/
├── wit/                   # Canonical WIT definitions — copy into your component
│   ├── reagent/           #   Pure compute interface
│   ├── catalyst/          #   I/O interface (HTTP, secrets, storage)
│   └── formula/           #   Composition interface (invoke sub-components)
└── data/                  # Runtime state — cyfr.db plus every athanor's storage
    └── athanors/{athanor_id}/
        ├── components/    # The athanor's component tree
        │   ├── reagents/local/    #   name/version/reagent.wasm + cyfr-manifest.json
        │   ├── catalysts/local/   #   name/version/catalyst.wasm + cyfr-manifest.json + src/
        │   ├── formulas/local/    #   name/version/formula.wasm + cyfr-manifest.json + src/
        │   └── tinctures/local/   #   name/version/index.html + cyfr-manifest.json (+ React/Vite source if using build)
        ├── aqua/          # The athanor's Aqua: the soul, its crew, its packs of scrolls
        ├── threads/ # Chat attachment files
        ├── notes/         # What was kept out of a thread — host-only, never a guest scope
        ├── payloads/      # Retained execution inputs and results — host-only, by digest
        ├── staging/       # Content staged for a fenced publication — host-only, by digest
        ├── objects/       # Each guest object's generations — host-only, read through its row
        └── data/          # Files WASM components store — their `data/` scope, and yours
```

Every folder is laid when the athanor is provisioned. The Files page in the
console, and the `file` tool behind it, show this tree by tier: `data/` is
open, `components/` and `aqua/` are shaped, `threads/` is read and
deleted there, `notes/` is read-only there, and `payloads/`, `staging/` and `objects/`
are the server's own and have no name on the page. Inside `components/` and
`aqua/`, the server keeps every unit's revisions in a `.staging/` folder the
page never lists; a write, edit or delete there is refused, and a unit is
changed or removed at its own path.

Each component directory (note the double `src/` — Cargo's standard layout inside the Cargo project root):
```
data/athanors/{athanor_id}/components/catalysts/local/my-api/0.1.0/
├── cyfr-manifest.json
├── catalyst.wasm          # Built binary (committed)
└── src/                   # Cargo project root (cargo init here)
    ├── Cargo.toml
    ├── Cargo.lock
    ├── src/               # Rust source (standard Cargo layout)
    │   └── lib.rs
    └── wit/
        ├── world.wit      # Your component's world definition
        └── deps/          # Only for catalysts — only include what you import
```

**Component reference format**: `type:publisher.name` (versionless, preferred) or `type:publisher.name:version` (pinned). Shorthand prefixes: `c:` (catalyst), `r:` (reagent), `f:` (formula), `t:` (tincture). Examples: `catalyst:local.claude`, `t:local.stock-dashboard`. Versionless refs resolve to the latest version and are preferred for execution and grants — a versionless consent covers every release of the component line automatically. Use pinned refs only for `build compile` and when you need reproducibility. Publisher must match the directory name under `data/athanors/{athanor}/components/{type}s/`.

---

## Component Types

| Capability | Reagent | Catalyst | Formula | Tincture |
|------------|---------|----------|---------|----------|
| Pure compute | Yes | Yes | Yes | — |
| HTTP requests | — | `cyfr:http/fetch` | — | — |
| HTTP streaming | — | `cyfr:http/streaming` | — | — |
| Secrets | — | `cyfr:vault/read` | — | — |
| OAuth tokens | — | `cyfr:oauth/token` | — | — |
| File storage | — | `cyfr:storage/files` | — | — |
| Invoke sub-components | — | — | `cyfr:formula/invoke` | — |
| Emit events (SSE/LiveView) | — | `cyfr:emit/events` | `invoke::emit` | — |
| MCP tool access | — | — | Via `invoke::call` | `cyfr.action` (declared system actions) |
| Frontend UI | — | — | — | HTML/JS/CSS |
| Backend component invoke | — | — | — | `cyfr.invoke()` |
| Public web access | — | — | — | `/t/:athanor/:publisher/:name` (visibility via MCP) |

**Reagents** export `cyfr:reagent/compute::compute(string) -> string`. They get the sandbox every executable type gets, with no CYFR host interface, and Locus checks only their exports.

**Catalysts** export `cyfr:catalyst/run::run(string) -> string`. Import HTTP, secrets, OAuth tokens, and storage host functions. Capability-gated: egress and storage come from the consent the operator granted.

**Formulas** export `cyfr:formula/run::run(string) -> string`. Import `cyfr:formula/invoke` for orchestrating sub-components. No direct I/O — invoke catalysts for HTTP/secrets/storage.

**Tinctures** are HTML/JS/CSS frontends — not WASM. They display data in the Prism shell (authenticated) or as public web pages. They get data by invoking backend components via `cyfr.invoke()`, run the system actions they declare (`cyfr.action`), and get no secrets. See [Tincture](#tincture) section below.

---

## Build a Component

### Scaffold with `cyfr new`

The fastest way to start is with `cyfr new`, which creates the full directory structure, manifest, WIT files, Cargo.toml, and a starter `lib.rs`:

```bash
cyfr new catalyst my-api
cyfr new reagent my-transform
cyfr new formula my-workflow
cyfr new tincture stock-dashboard                    # vanilla HTML/JS/CSS
cyfr new tincture stock-dashboard --template react   # React + Vite (requires build step)
```

This creates everything under `data/athanors/{athanor}/components/{type}s/local/{name}/0.1.0/`. Use `--version` to override the default version. WASM types get Cargo/WIT scaffolding; vanilla tinctures get `index.html`, `app.js`, `style.css`; React tinctures get `package.json`, `tsconfig.json`, `vite.config.ts`, `src/App.tsx`, and a manifest with a `build` field.

You can also set up the directory structure manually — the sections below describe each file in detail.

### Cargo.toml

Every type builds with this one `Cargo.toml`, which `cyfr new` writes:

```toml
[package]
name = "my-component"
version = "0.1.0"
edition = "2021"

[lib]
crate-type = ["cdylib"]

[dependencies]
wit-bindgen = { version = "=0.63.0", default-features = false, features = ["macros", "realloc", "std"] }
serde_json = "1.0"

[profile.release]
opt-level = "s"
lto = true
codegen-units = 1
strip = true
```

It names no world: `src/lib.rs` does, in `wit_bindgen::generate!` (below).

### WIT Worlds

Your `src/wit/world.wit` defines what your component exports and imports. **Catalysts should customize `world.wit` to only import interfaces they actually use** — don't blindly copy the canonical one with all its imports.

**Reagent** — no imports:
```wit
package cyfr:reagent@0.1.0;
interface compute { compute: func(input: string) -> string; }
world reagent { export compute; }
```

**Catalyst (HTTP + secrets + streamed events)** — e.g. a catalyst that reads its own key:
```wit
package cyfr:catalyst@0.1.0;
interface run { run: func(input: string) -> string; }
world catalyst {
    export run;
    import cyfr:http/fetch@0.1.0;
    import cyfr:http/streaming@0.1.0;
    import cyfr:vault/read@0.1.0;
    import cyfr:emit/events@0.1.0;
}
```

**Catalyst (OAuth + HTTP)** — e.g. Gmail, Google Calendar, Slack — services that act on behalf of a user:
```wit
package cyfr:catalyst@0.1.0;
interface run { run: func(input: string) -> string; }
world catalyst {
    export run;
    import cyfr:http/fetch@0.1.0;
    import cyfr:oauth/token@0.1.0;
}
```

**Catalyst (storage only)** — e.g. a file manager:
```wit
package cyfr:catalyst@0.1.0;
interface run { run: func(input: string) -> string; }
world catalyst {
    export run;
    import cyfr:storage/files@0.1.0;
}
```

**Catalyst (asks before what it cannot undo)** — e.g. a database catalyst that drops tables only when its person allows it ([`cyfr:question/ask`](#cyfrquestionask--asking-before-an-action)):
```wit
package cyfr:catalyst@0.1.0;
interface run { run: func(input: string) -> string; }
world catalyst {
    export run;
    import cyfr:http/fetch@0.1.0;
    import cyfr:question/ask@0.1.0;
}
```

**Formula** — always the same (invoke is the only import):
```wit
package cyfr:formula@0.1.0;
interface run { run: func(input: string) -> string; }
world formula {
    export run;
    import invoke;
}
```
The full `invoke` interface (with `call`, `spawn`, `await`, `await-all`, `await-any`, `poll`, `cancel`, `emit`) is defined in the canonical `wit/formula/world.wit`.

> **WIT-to-Rust naming**: WIT kebab-case becomes Rust snake_case. `await-all` → `invoke::await_all()`, `await-any` → `invoke::await_any()`.

### Bindings

Every `lib.rs` starts with `wit_bindgen::generate!`, which reads `src/wit/` and its `deps/` at compile time and generates the world's bindings in place: nothing is generated into the source tree. A catalyst's world imports interfaces of other packages (`wit/deps/`), so its call adds `generate_all`.

### Minimal `lib.rs` — Reagent

```rust
wit_bindgen::generate!({ path: "wit", world: "reagent" });

use exports::cyfr::reagent::compute::Guest;

struct Component;
export!(Component);

impl Guest for Component {
    fn compute(input: String) -> String {
        let data: serde_json::Value = match serde_json::from_str(&input) {
            Ok(v) => v,
            Err(e) => return serde_json::json!({"error": e.to_string()}).to_string(),
        };
        // Pure computation here
        serde_json::to_string(&data).unwrap_or_else(|e|
            serde_json::json!({"error": e.to_string()}).to_string()
        )
    }
}
```

### Minimal `lib.rs` — Catalyst

```rust
wit_bindgen::generate!({ path: "wit", world: "catalyst", generate_all });

use exports::cyfr::catalyst::run::Guest;

struct Component;
export!(Component);

impl Guest for Component {
    fn run(input: String) -> String {
        let request: serde_json::Value = match serde_json::from_str(&input) {
            Ok(v) => v,
            Err(e) => return serde_json::json!({"error": e.to_string()}).to_string(),
        };

        // Read a credential field (projected from the bound vault entry)
        let api_key = match cyfr::vault::read::get("MY_API_KEY") {
            Ok(key) => key,
            Err(e) => return serde_json::json!({"error": e}).to_string(),
        };

        // HTTP request via host function
        let req = serde_json::json!({
            "method": "GET",
            "url": "https://api.example.com/data",
            "headers": { "Authorization": format!("Bearer {}", api_key) }
        });
        cyfr::http::fetch::request(&req.to_string())
    }
}
```

### Minimal `lib.rs` — Catalyst (OAuth)

For services that act on behalf of a user (Gmail, Slack, etc.). The host manages client credentials, refresh tokens, and automatic refresh — the catalyst only sees short-lived access tokens.

```rust
wit_bindgen::generate!({ path: "wit", world: "catalyst", generate_all });

use exports::cyfr::catalyst::run::Guest;

struct Component;
export!(Component);

impl Guest for Component {
    fn run(input: String) -> String {
        let request: serde_json::Value = match serde_json::from_str(&input) {
            Ok(v) => v,
            Err(e) => return serde_json::json!({"error": e.to_string()}).to_string(),
        };

        // Get a fresh access token from the host (auto-refreshed)
        let token = match cyfr::oauth::token::get_access_token("google") {
            Ok(t) => t,
            Err(e) => return serde_json::json!({"error": e}).to_string(),
        };

        // Use the token for API calls
        let req = serde_json::json!({
            "method": "GET",
            "url": "https://gmail.googleapis.com/gmail/v1/users/me/messages",
            "headers": { "Authorization": format!("Bearer {}", token) }
        });
        cyfr::http::fetch::request(&req.to_string())
    }
}
```

### Minimal `lib.rs` — Formula

```rust
wit_bindgen::generate!({ path: "wit", world: "formula" });

use exports::cyfr::formula::run::Guest;
use cyfr::formula::invoke;
use serde_json::{json, Value};

struct Component;
export!(Component);

impl Guest for Component {
    fn run(input: String) -> String {
        match handle_request(&input) {
            Ok(output) => output,
            Err(e) => json!({"error": e}).to_string(),
        }
    }
}

fn handle_request(input: &str) -> Result<String, String> {
    let parsed: Value = serde_json::from_str(input)
        .map_err(|e| format!("Invalid JSON: {e}"))?;

    // Invoke a sub-component via MCP execution.run
    let response_str = invoke::call(&json!({
        "tool": "execution",
        "action": "run",
        "args": {
            "reference": "catalyst:local.my-api:0.1.0",
            "input": {"operation": "models.list", "params": {}},
            "type": "catalyst"
        }
    }).to_string());

    let response: Value = serde_json::from_str(&response_str)
        .map_err(|e| format!("Failed to parse invoke response: {e}"))?;

    if let Some(err) = response.get("error") {
        return Err(format!("Invoke error: {err}"));
    }

    let data = parse_catalyst_output(&response)?;
    Ok(data.to_string())
}

/// Unwrap 3-layer invoke response: invoke result → MCP wrapper → catalyst data
fn parse_catalyst_output(result: &Value) -> Result<Value, String> {
    let output = result.get("output").cloned().unwrap_or(Value::Null);

    // MCP execution.run wraps result — check for inner result field
    let catalyst_result = if let Some(inner) = output.get("result") {
        inner.clone()
    } else {
        match &output {
            Value::String(s) => serde_json::from_str::<Value>(s).unwrap_or(output.clone()),
            _ => output,
        }
    };

    if let Some(err) = catalyst_result.get("error") {
        return Err(err.to_string());
    }

    Ok(catalyst_result.get("data").cloned().unwrap_or(catalyst_result))
}
```

> All `invoke::call` requests use MCP format: `{"tool": "...", "action": "...", "args": {...}}`. For sub-component execution use tool `"execution"` with action `"run"`. See the bundled `seed/components/formulas/local/list-models` formula for a production example.

### Build

The recommended way to compile is `cyfr build compile`, which reads the source, compiles to WASM, saves the binary, auto-registers, and auto-pulls any missing published dependencies in one step:

```bash
cyfr build compile catalyst:local.my-api:0.1.0
```

A component's first build resolves its crates and saves the `Cargo.lock` it wrote beside the source; every later build runs `--locked` against it, so a dependency the lock does not cover is refused with cargo's message. After adding or changing a dependency, compile once with `--resolve` (the `build` tool's `resolve: true`) to resolve afresh and keep the new lock:

```bash
cyfr build compile --resolve catalyst:local.my-api:0.1.0
```

**Manual build**: `cargo build --release --target wasm32-wasip2` from the `src/` directory, then `cp target/wasm32-wasip2/release/*.wasm ../{type}.wasm`, `cargo clean`, and `cyfr register`.

### Parallel Invocation (Formula)

For multiple sub-components, use `spawn` + `await-all`:

```rust
use serde_json::{json, Value};
use cyfr::formula::invoke;

fn invoke_parallel(refs: &[&str], input: &Value) -> Result<Vec<Value>, String> {
    // Phase 1: Spawn all tasks
    let mut task_ids = Vec::new();
    for reference in refs {
        let spawn_str = invoke::spawn(&json!({
            "tool": "execution",
            "action": "run",
            "args": { "reference": reference, "input": input, "type": "catalyst" }
        }).to_string());
        let resp: Value = serde_json::from_str(&spawn_str)
            .map_err(|e| format!("Spawn parse error: {e}"))?;
        if let Some(err) = resp.get("error") {
            return Err(format!("Spawn error: {err}"));
        }
        let task_id = resp.get("task_id").and_then(|v| v.as_str())
            .ok_or("Spawn response missing task_id")?;
        task_ids.push(task_id.to_string());
    }

    // Phase 2: Await all results
    let resp: Value = serde_json::from_str(
        &invoke::await_all(&json!({"task_ids": task_ids}).to_string())
    ).map_err(|e| format!("await-all parse error: {e}"))?;

    // Phase 3: Unwrap each result (ordered to match task_ids)
    let results = resp.get("results").and_then(|v| v.as_array())
        .cloned().unwrap_or_default();
    results.iter().map(|r| parse_catalyst_output(r)).collect()
}
```

> **Async error handling:**
> - `spawn` can fail — check for `"error"` before reading `"task_id"`
> - `await-all` returns mixed results — check per-result `status` (some may be `"error"` while others are `"completed"`)
> - `await-any` returns on ANY completion including errors — always check `result.status`
> - Result ordering — `await-all` results match input `task_ids` order

**`await-any` + cancel pattern** — race multiple providers, use first success:
```rust
fn race_providers(refs: &[&str], input: &Value) -> Result<Value, String> {
    let mut task_ids = Vec::new();
    for reference in refs {
        let resp: Value = serde_json::from_str(&invoke::spawn(&json!({
            "tool": "execution", "action": "run",
            "args": { "reference": reference, "input": input, "type": "catalyst" }
        }).to_string())).map_err(|e| format!("Spawn parse: {e}"))?;
        if let Some(err) = resp.get("error") {
            return Err(format!("Spawn failed: {err}"));
        }
        task_ids.push(resp["task_id"].as_str().unwrap().to_string());
    }

    // Wait for first completion (could be an error — check status)
    let winner: Value = serde_json::from_str(
        &invoke::await_any(&json!({"task_ids": task_ids}).to_string())
    ).map_err(|e| format!("await-any: {e}"))?;

    // Cancel remaining pending tasks
    if let Some(pending) = winner.get("pending").and_then(|v| v.as_array()) {
        for tid in pending { invoke::cancel(tid.as_str().unwrap_or_default()); }
    }

    let status = winner.get("result").and_then(|r| r.get("status"))
        .and_then(|s| s.as_str()).unwrap_or("error");
    if status != "completed" {
        return Err(format!("Winner failed with status: {status}"));
    }
    parse_catalyst_output(winner.get("result").unwrap_or(&Value::Null))
}
```

See the bundled `seed/components/formulas/local/list-models` formula for a production example.

---

## Manifest (`cyfr-manifest.json`)

The manifest is the component's machine-readable contract. `needs` and `caps` are the component's *ask* — rendered on the consent sheet when an operator grants the component (on the Components page, a page of the dev view: Settings, Preferences, Mode, open it and choose **Grant access**). A name-level `<ref>` grants what the newest installed version asks for; one pinned to an installed version, what that version asks for.

### Field Reference

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `name` | string | Yes | Component name — must match the directory the component lives under |
| `type` | string | Yes | `"reagent"`, `"catalyst"`, `"formula"`, or `"tincture"` |
| `version` | string | Yes | Semver version — must match the version directory |
| `publisher` | string | No | Publisher identifier — defaults to `"local"`; when present it must MATCH the directory the component lives under (a disagreeing manifest is refused) |
| `description` | string | Yes | Human-readable summary |
| `needs` | object | Catalysts (if uses credentials) | Named roles the operator satisfies with vault entries (see below) |
| `caps` | object | Catalysts/Formulas | The declared capability ask: egress, storage, tools, limits (see below) |
| `tincture` | object | Tinctures | Frontend config: `entry`, `icon`, `tagline`, `public`, `build`, `frame`, `streams`, `actions`, `connect`, `media` |
| `schema` | object | See below | WASM types: input/output JSON Schema |
| `examples` | array | Recommended | Copy-pasteable input/output pairs |
| `defaults` | object | Optional | Vendor-recommended defaults baked into the manifest (see below) |
| `dependencies` | object | Formulas/Tinctures | Static and dynamic dependency declarations |
| `license` | string | Optional | SPDX identifier for the component's own code |
| `tags` | array | Optional | Free-form discovery tags shown in search |
| `category` | string | Optional | Registry category for browsing |
| `forked_from` | string | Optional | The ref this component was forked from (`component.fork` stamps it) |
| `contracts` | string[] | Catalysts (if they answer one) | Named operation sets the component answers on its `run` export, as `family/name@major` — `model/chat@1` is the one the host reads (see [Model catalysts](#model-catalysts-the-modelchat1-contract)) |
| `agent` | object | Agents | The agent's catalyst and model; its tools, and the provider's own search as `native_search`, are in `caps.tools`. Only valid on `type` `"agent"` |
| `provides` | object | Optional | Public configuration for a need of a dependency: keyed by a `dependencies.static` reference, then the dependency's need name, each a `destination` and string `values` (at most 4 KiB). The consent shows that need as satisfied by the publisher |
| `results` | object | Optional | The shape of what each operation answers, keyed by operation name (at most 64, each 1 to 64 characters), in the shape grammar: `string`, `number`, `integer`, `boolean`, `time`, `enum`, `list`, `object` and `json`, any of them `nullable`. `results[operation]` describes the `data` of the operation's `{"status", "data"}` envelope, and a feed accepts only a 2xx envelope whose data matches. An error envelope, a non-2xx status or an output that is not an envelope is refused, for catalysts and formulas alike, so a formula feeding a canvas returns the same envelope. A feed's binding copies the shape when it is bound; it decides nothing a consent covers and is not part of the release digest |
| `asks` | object[] | Optional | The actions the catalyst asks its person about before doing them, each exactly a `name` (lowercase letters, digits and underscores, starting with a letter, at most 64 characters, once in the list) and a `title` that finishes the card's "… is trying to use <component> to …" and the page's "<component> wants to …" (Unicode letters, digits, spaces and hyphens, not blank, at most 80 characters); at most 16. Only valid on `type` `"catalyst"`, even when empty. The consent shows them as what the developer says the component asks before doing: nothing checks that it does |

### Fields by Type

| Field | Reagent | Catalyst | Formula | Tincture |
|-------|---------|----------|---------|----------|
| `name`, `type`, `version`, `publisher`, `description` | Required | Required | Required | Required |
| `tincture` | — | — | — | Required |
| `needs` | — | Yes (if uses credentials) | — | — |
| `caps` | — | Yes (if does I/O) | Yes (if calls tools) | — |
| `schema` (input/output) | Recommended | Recommended | Recommended | — |
| `examples` | Recommended | Recommended | Recommended | — |
| `dependencies.static` | — | — | Yes (if invokes sub-components) | Optional |
| `contracts` | — | Model catalysts | — | — |

### `needs` Section

Named roles the component asks the operator to satisfy with **vault entries**. Two vocabularies meet only at consent: the developer names *roles* (`api_key`, `google`, `source`, `dest`), the operator names *credentials*, and the consent maps them — a component never writes or learns a vault entry name.

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| (key) | string | Yes | The need name — the slot the operator binds a vault entry to. Lowercase, matching `^[a-z][a-z0-9_-]{0,31}$` |
| `type` | string | Yes | `kind:qualifier` — kind is a credential kind (`api_key`, `oauth`, `bundle`) or a component type (`catalyst`, `reagent`, `formula`) |
| `reason` | string | Yes | Prose the operator sees on the consent sheet instead of your key names |
| `fields` | string[] | No | The names your component reads the credential under: exactly one for an attached API key or bundle, which CYFR attaches; for a disclosed need, the names your binary passes to `cyfr:vault/read.get`. The person's entry need not use these names: the grant maps each to one of the entry's fields, by itself when the names are equal or both sides hold one field, otherwise as the person chooses |
| `scopes` | string[] | OAuth only | OAuth scopes the grant must cover. Only valid on `oauth:*` types |
| `required` | bool | No | Default `true`. Optional needs may be left unbound |
| `attach` | object | No | How CYFR attaches the value: `in` (`header` or `query`), `name`, and `template` with `{value}` exactly once. An OAuth rule without a template uses `Authorization: Bearer {value}` |
| `hosts` | string[] | Credential needs | The hosts the credential is sent to, exact or `*.` plus a hostname, within `caps.egress.domains`. Required on an `api_key`, `oauth` or `bundle` need. They decide which vault entries are offered for the need: an entry of its kind whose destination covers every host (and every path the need declares), whatever its name or label. They also prefill a new entry's destination |
| `paths` | string[] | No | Destination path prefixes beginning with `/`. An entry is offered when each falls under one of its paths; they also prefill a new entry's destination |
| `disclose` | bool | No | Default `false`; `true` asks to read the material as well. A need without `attach` is disclose-only and takes a disclosed entry alone |

```json
"needs": {
  "api_key": {
    "type": "api_key:anthropic.com",
    "reason": "to call the Anthropic API with your key",
    "fields": ["ANTHROPIC_API_KEY"],
    "attach": {"in": "header", "name": "x-api-key", "template": "{value}"},
    "hosts": ["api.anthropic.com"],
    "required": true
  }
}
```

An OAuth need declares the provider, its scopes and the hosts the token is sent to (`"type": "oauth:google"`, `"scopes": [...]`, `"hosts": [...]`, no `fields`) — provider endpoints and OAuth client credentials are operator-side. See [Needs & the Vault](#needs--the-vault).

### `caps` Section

The declared capability **ask**. `caps` is never applied by itself — it is rendered on the consent sheet and becomes effective capability only when a human commits a consent (`effective = ask ∩ operator choices ∩ platform ceiling`). Declaring more here widens what the operator is *asked* for, never what the component *gets*.

| Field | Type | Description |
|-------|------|-------------|
| `egress.domains` | string[] | Domains reachable via HTTP — exact (`"api.stripe.com"`) or wildcard (`"*.stripe.com"`) |
| `egress.methods` | string[] | HTTP methods (e.g. `["GET", "POST"]`) |
| `egress.schemes` | string[] | URL schemes. Omitted = `["https"]` at consent |
| `egress.private_ips` | string[] | Private IPs/CIDRs to reach (SSRF exception; `169.254.0.0/16` always blocked) |
| `storage.paths` | string[] | Storage paths for `cyfr:storage/files`. `"data/"` is the component-private scope and the default choice; `"components/"` reaches the athanor's real component trees (a write edits a file of an existing version directory in place, in its current revision, against the storage cap; a version directory is made by scaffold, pull, fork or publish, never by a write) — grant it only when the component genuinely manages components. Writes land only under `local/`: pulled publishers are fork-to-modify, refused at the boundary. A `local/` write grant is code-mutation power — a rewrite re-registers on the next scan and runs at the same version |
| `storage.actions` | string[] | Storage actions (`read`, `write`, `append`, `list`, `delete`, `exists`) |
| `tools` | string[] | MCP tool patterns (formulas): `"*"`, exact (`"execution.run"`), or prefix glob (`"component.*"`). `feed.bind`, `feed.remove`, `layout.edit`, `schedule.create` and `schedule.update` are an agent's alone, by exact name: a manifest of any other type naming one is refused, and no pattern grants them |
| `limits.timeout` | string | A duration like `"30s"`, `"3m"` |
| `limits.max_memory_bytes`, `.max_request_size`, `.max_response_size`, `.max_concurrent_tasks` | int | Positive integers |
| `limits.rate_limit` | object | `{"requests": N, "window": "1m"}` |

```json
"caps": {
  "egress": { "domains": ["api.anthropic.com"], "methods": ["GET", "POST"] },
  "limits": { "timeout": "3m", "rate_limit": { "requests": 100, "window": "1m" } }
}
```

Everything is optional and the vocabulary is closed — unknown keys are rejected at registration. Limits are suggestions under the platform ceiling; the operator can adjust them at commit. See [Capability Reference](#capability-reference) for semantics.

### `schema` Section

`schema.input` and `schema.output` define the JSON contract using JSON Schema. This is how users and agents know what the component accepts and returns.

Key patterns:
- **`operation` enum** — catalysts typically define an `operation` field listing all supported operations
- **`params` object** — operation-specific parameters
- **`required` array** — fields that must be present

### `examples` Section

Each example provides a copy-pasteable input/output pair for a specific operation. Fields: `name`, `description` (optional), `input`, `output`.

### `defaults` Section

Vendor-recommended default values baked into the manifest. Code reads these at runtime. Useful for API base URLs, protocol versions, or other configuration that most users shouldn't need to change.

```json
"defaults": {
  "base_url": "https://api.anthropic.com",
  "api_version": "2023-06-01"
}
```

Read in Rust: `parsed["defaults"]["base_url"].as_str().unwrap_or("https://fallback.example.com")`

### `dependencies` Section

`dependencies.static[]` — components known at build time:

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `ref` | string | Yes | Component ref: `type:namespace.name` (versionless, preferred — resolves to latest) or `type:namespace.name:version` (pinned — for CI/reproducibility) |
| `optional` | bool | No | Default `false`. If `true`, pull warns but doesn't fail |
| `reason` | string | No | Why this dependency is needed |

Behavior: `cyfr pull` and `cyfr build compile` auto-fetch missing published dependencies. `cyfr run` blocks if required deps are missing. `cyfr register` indexes deps, auto-pulls missing published deps, and warns about missing local-namespace deps. Versionless refs resolve to the latest available version.

**Versioning guidance:**

- **Unpinned refs** (`type:ns.name`) are the default. They resolve to the latest version and policies carry over across upgrades automatically.
- **Pinned refs** (`type:ns.name:version`) are opt-in for reproducibility — use in CI pipelines, audits, or when a specific compatible version is required.
- Pinned refs mean auto-pull fetches that exact version; unpinned resolves to latest at pull/registration time.

### `results` Section

`results` declares the shape of what an operation answers, so a canvas can read it through a feed. Each key is an operation name; each value is a shape, `{"type": …}` with that type's keys and, on any type, `nullable: true` to admit `null` there:

```json
"results": {
  "quote": {
    "type": "object",
    "fields": {
      "symbol": {"type": "string", "max": 16},
      "price": {"type": "number"},
      "at": {"type": "time"}
    },
    "required": ["symbol", "price", "at"]
  }
}
```

| Type | Keys |
|------|------|
| `string` | `max` code points, 1 to 4096 (default 256) |
| `number` | — |
| `integer` | — (a float, `1.0` included, is refused) |
| `boolean` | — |
| `time` | — (an ISO 8601 time with its offset) |
| `enum` | `values`, 1 to 64 distinct strings; optionally `labels`, an object naming every value and no other, each with its readable sentence of 1 to 256 characters |
| `list` | `of`, a shape, and `max` elements, 1 to 1000 (default 100) |
| `object` | `fields`, up to 64 names each mapped to a shape, and `required`, the names that must be present (default none); a key `fields` does not name is refused |
| `json` | — (any JSON value) |

Shapes nest at most 8 deep, and a manifest whose `results` does not hold this grammar is refused where it is registered or published.

**Binding a feed.** A catalyst, reagent or formula never binds a feed, and no manifest declares one: `feed.bind`, `feed.remove`, `layout.edit`, `schedule.create` and `schedule.update` are an agent's alone, named exactly in its `caps.tools`, a manifest of any other type naming one is refused, and no pattern (`*`, `feed.*`, `layout.*`, `schedule.*`) grants them. A feed is bound with the `feed` tool's `bind` (see the [Integration Guide](integration-guide.md)), by the person or by the assistant. It names an installed catalyst, reagent or formula, one of its operations, fixed arguments, an interval and labelled actions. Binding pins the installed version and copies its `results[operation]` into the binding, and an operation that declares no shape cannot be bound; the binding keeps that copy, so a changed `results` reaches a feed only when it is bound again. Each fire runs the operation under the bound profile with the input `{"operation": …, "params": <the fixed arguments>}`. Its result is the `data` of a 2xx `{"status", "data"}` envelope, held to the copied shape and to 64 KiB of JSON; anything else changes nothing. An accepted result is what a canvas that declares the feed by name reads.

### Example: Catalyst Manifest

```json
{
  "name": "my-api",
  "type": "catalyst",
  "version": "0.1.0",
  "publisher": "local",
  "description": "Example API catalyst",
  "needs": {
    "api_key": {
      "type": "api_key:example.com",
      "reason": "to call the Example API with your key",
      "fields": ["MY_API_KEY"],
      "attach": {"in": "header", "name": "Authorization", "template": "Bearer {value}"},
      "hosts": ["api.example.com"],
      "required": true
    }
  },
  "caps": {
    "egress": {
      "domains": ["api.example.com"],
      "methods": ["GET", "POST"]
    },
    "limits": { "timeout": "3m" }
  },
  "schema": {
    "input": {
      "type": "object",
      "required": ["operation"],
      "properties": {
        "operation": { "enum": ["models.list", "data.query"] },
        "params": { "type": "object" }
      }
    },
    "output": { "type": "object" }
  },
  "examples": [
    { "name": "List models", "input": { "operation": "models.list", "params": {} },
      "output": { "status": 200, "data": { "models": ["..."] } } }
  ]
}
```

### Example: Formula Manifest

```json
{
  "name": "my-formula",
  "type": "formula",
  "version": "0.1.0",
  "publisher": "local",
  "description": "Example formula orchestrating sub-components",
  "caps": {
    "tools": ["execution.run", "execution.list", "tools.list",
              "component.search", "component.list"],
    "limits": {
      "timeout": "5m",
      "max_concurrent_tasks": 5
    }
  },
  "dependencies": {
    "static": [
      { "ref": "catalyst:local.my-api", "reason": "API provider" },
      { "ref": "catalyst:local.files", "optional": true, "reason": "File operations" }
    ]
  },
  "schema": {
    "input": {
      "type": "object",
      "required": ["task"],
      "properties": {
        "task": { "type": "string" }
      }
    },
    "output": { "type": "object" }
  }
}
```

**Reagent manifests** are minimal — just `name`, `type`, `version`, `publisher`, `description`, and `schema`. No `needs`, `caps`, or `dependencies` fields needed.

---

## Host Functions

### `cyfr:http/fetch` — `request(json) -> string`
Request: `{"connection": "api_key", "method": "POST", "url": "...", "headers": {...}, "body": "..."}`
Success: `{"status": 200, "headers": {...}, "body": "..."}`
Error: `{"error": {"type": "invalid_json|invalid_request|credential_header_refused|domain_blocked|method_blocked|scheme_blocked|rate_limited|timeout|private_ip_blocked|dns_error|redirect_credentials|request_too_large|response_too_large|request_failed|http_error", "message": "..."}}`
(`invalid_json`/`invalid_request` are the same malformed-input types every host interface uses; `credential_header_refused` is an attached request carrying a credential header of its own; `request_failed` is a request the runner could not send, its execution already having as many requests in flight as its relay carries; `http_error` is a transport failure after the request was sent. CYFR's refusal of an attached request answers CYFR's own type and sentence.)

The engine resolves no name: CYFR resolves each request's host and pins the address it connects to under the run's consent, deciding every request again as it is sent, and a pin it refuses reaches the component as `domain_blocked` (a host outside the consent's domains, refused before it is resolved), `private_ip_blocked` (a metadata address, or a private one the consent does not grant), `dns_error` (a host that resolves to nothing) or `redirect_credentials`. The host follows no redirect: a `3xx` answer is the component's, and its next request to the `Location` is the redirect's next hop, pinned from the request it came from. A hop to another scheme or host is refused as `redirect_credentials`, since it would carry the request's credentials to another origin, and the engine never sends `Authorization` or `Cookie` across origins.

**Binary data** — base64 encode request body and/or request base64 response:
```json
{"method": "POST", "url": "...", "headers": {...}, "body": "<base64>", "body_encoding": "base64"}
{"method": "GET", "url": "...", "response_encoding": "base64"}
```
Response with `response_encoding: "base64"`: `{"status": 200, "headers": {...}, "body": "<base64>", "body_encoding": "base64"}`

**Multipart/form-data** — file uploads:
```json
{"method": "POST", "url": "...", "headers": {...},
 "multipart": [
   {"name": "file", "filename": "audio.mp3", "content_type": "audio/mpeg", "data": "<base64>"},
   {"name": "model", "value": "whisper-1"}
 ]}
```
Parts with `data` (base64-encoded binary) are file uploads. Parts with `value` are plain form fields. `body` and `multipart` are mutually exclusive.

Host enforces: domain allowlist, rate limits, SSRF prevention, private IP blocking, size limits.

`connection` optionally names a need the running component's consent binds.
CYFR performs that request in the host, attaches the bound value within
its destination and the component's egress, follows no redirect and masks
the value from the answer. An attached request carries no credential
header of its own. Without `connection`, the request is an ordinary pinned
fetch with the headers the caller supplied. Either way the host sets the
headers that frame or route the request: one that the request sets
(`Host`, `Content-Length`, `Transfer-Encoding`, `Connection`, `Expect`,
`Forwarded`, `Via`, any `X-Forwarded-*`, `X-Real-IP`, `True-Client-IP` and
the other method or target overrides) is refused as `invalid_request`,
naming it, and the request goes to the pinned host with that host and port
as its `Host`.

### `cyfr:http/streaming` — 3-step polling SSE
```
request(json) -> string   // Same request format as fetch → returns {"handle": "..."}
read(handle) -> string    // {"data": "...", "done": false, "status": 200} or {"data": "", "done": true, "status": 200}
close(handle) -> string   // Clean up — always call when done
```
Protocol: `request` → loop `read` until `done: true` → `close`. Same policy enforcement as fetch. A `read` waits up to 100 ms for a chunk and answers `"data": ""` when none arrived; `status` is the provider's HTTP status once its response began (a non-2xx body streams like any other), and a request that failed before any response answers `{"error": {"type": "request_failed", ...}}`.

**Buffered SSE parsing** — the standard pattern used by all LLM catalysts (claude, openai, grok, openrouter):
```rust
let handle_resp: Value = serde_json::from_str(
    &streaming::request(&req.to_string())
).map_err(|e| format!("Stream request failed: {e}"))?;
let handle = handle_resp["handle"].as_str()
    .ok_or("Missing stream handle")?;

let mut combined_text = String::new();
let mut buffer = String::new();

loop {
    let chunk: Value = serde_json::from_str(&streaming::read(handle))
        .map_err(|e| format!("Stream read failed: {e}"))?;

    let done = chunk.get("done").and_then(|v| v.as_bool()).unwrap_or(false);
    let data = chunk.get("data").and_then(|v| v.as_str()).unwrap_or("");

    if !data.is_empty() {
        buffer.push_str(data);

        // Process complete SSE lines from the buffer
        while let Some(pos) = buffer.find('\n') {
            let line = buffer[..pos].to_string();
            buffer = buffer[pos + 1..].to_string();

            let trimmed = line.trim();
            if let Some(json_str) = trimmed.strip_prefix("data: ") {
                if json_str == "[DONE]" { continue; }
                if let Ok(event) = serde_json::from_str::<Value>(json_str) {
                    // Text extraction is provider-specific — see each catalyst's
                    // extract_streaming_text() for the correct path
                    extract_streaming_text(&event, &mut combined_text);
                }
            }
        }
    }
    if done {
        // Flush any remaining partial line in the buffer
        let trimmed = buffer.trim();
        if let Some(json_str) = trimmed.strip_prefix("data: ") {
            if json_str != "[DONE]" {
                if let Ok(event) = serde_json::from_str::<Value>(json_str) {
                    extract_streaming_text(&event, &mut combined_text);
                }
            }
        }
        break;
    }
}
streaming::close(handle);
```

**Streaming error types:**

| Error | Cause |
|-------|-------|
| `stream_limit` | Max 3 concurrent streams per execution, or as many requests in flight as the execution's relay carries: a stream closed before its answer ended counts until the answer has drained |
| `timeout` | The stream outlasted the component's consented `timeout`, or no data arrived for that long, or its connection could not be made in time |
| `request_failed` | The request failed before any response (connection refused, TLS, DNS), or after it was sent |
| `stream_error` | A stream request whose method or URL is no text, or whose body is neither text nor null |
| `invalid_handle` | Unknown or already-closed handle |
| `response_too_large` | Cumulative data exceeds `max_response_size` |
| `encoding_error` | A piece of the answer that is not UTF-8 text |
| `http_error` | CYFR's own failure of an attached stream's upstream |

A stream's request is refused as a fetch's is, at the request and with no handle, but for one whose method or URL is no text, or whose body is neither text nor null, which is `stream_error`.
Request refusals: `invalid_json|invalid_request|credential_header_refused|domain_blocked|method_blocked|scheme_blocked|rate_limited|private_ip_blocked|dns_error|redirect_credentials|request_too_large`

### `cyfr:vault/read` — `get(name) -> result<string, string>`
Returns `Ok(value)` or `Err("access-denied: {name}")`. Requires a granted profile whose projection includes `name`. Private vault material is served from an entry that permits disclosure, projected to the `fields` the need declared: each name answers the value of the entry field the grant maps it to. An attach-only entry refuses the read. Public `provides` values are also readable through this interface without a vault entry.

### `cyfr:emit/events` — `emit(json-event) -> string`
Push one event (a JSON object) to the execution's event stream before `run` answers — what a caller subscribed to the execution sees as it happens. Answers `{"ok": true, "sequence": "N.n"}`, `{"ok": true}` when streamed text is held back to mask a credential across events, or `{"error": {...}}` (too large for the component's `max_request_size`, over the execution's budget of 3000 a minute, not an object). A refused event never stops the run. Model catalysts emit the `model/chat@1` stream events (see [Model catalysts](#model-catalysts-the-modelchat1-contract)).

### `cyfr:oauth/token` — `get-access-token(provider) -> result<string, string>`
Returns `Ok(access_token)` or `Err("authorization_required: ...")`. Requires an explicitly disclosed OAuth binding. The host manages client credentials, token exchange and refresh; the component receives only the short-lived token, masked in output. An attach-only binding instead names its connection on the request and receives no token.

**Requirements**: a manifest need of type `oauth:<provider>` with the required `scopes`, and an OAuth vault entry bound to it at grant time.

**Error cases:**
- `"authorization_required: ..."` — the bound vault entry has no live grant; the operator re-authorizes it from the console's Vault page
- provider mismatch — the requested provider doesn't match the bound vault entry's provider; a consent for one provider never dispenses another's token

**Usage in Rust:**
```rust
let token = cyfr::oauth::token::get_access_token("google")
    .map_err(|e| format!("OAuth error: {e}"))?;
// Use token in Authorization header for API calls
```

### `cyfr:storage/files` — `call(json) -> string`

| Action | Key fields | Response |
|--------|-----------|----------|
| `read` | `path` | `{status, path, content (base64), size, encoding: "base64"}` |
| `write` | `path`, `content` (base64) | `{status, path, written, size}` |
| `append` | `path`, `content` (base64) | `{status, path, appended, size}` |
| `list` | `path` | `{status, path, files[]}` |
| `delete` | `path` | `{status, path, deleted}` |
| `exists` | `path` | `{status, path, exists}` |

All content is base64-encoded. Host enforces: the granted storage paths and actions, path safety (canonical paths only: no empty, `.` or `..` segment), scoped to `data/` or `components/`.

Error: `{"error": {"type": "...", "message": "..."}}`.

| `type` | What it means |
|---|---|
| `storage_path_denied` | The path is outside the granted scopes, or not a path at all; or a write names a version directory that does not exist yet: "Nothing is here to write into yet: a component is created by scaffold, pull, fork or publish, and a role, the soul or a scroll by writing its own file first" |
| `action_denied` | The action is not one this component was granted |
| `request_too_large` / `response_too_large` | The request, or what a read would answer, is past the component's size limits |
| `storage_quota_exceeded` | The athanor's storage cap, or the public profile's quota, would be passed |
| `storage_unavailable` | The scope's or the athanor's storage usage could not be read, so the write was refused; asking again later is safe |
| `not_found` | Nothing is at the path |
| `invalid_request` / `invalid_json` / `invalid_base64` / `unknown_action` | The request does not parse or does not name an action |
| `storage_conflict` | The write met concurrent writers to the same path and gave up; nothing was written, and asking again is safe |
| `storage_uncertain` | The write may or may not be in the store |
| `storage_error` | The store could not be reached, or the execution is no longer current |

**Every refusal but `storage_uncertain` wrote nothing.** A `write`, `append` or `delete` that answers any other error left the path exactly as it was, so a component may retry it or give up without checking.

`storage_uncertain` is the one answer that says nothing about the store: the write was sent and its outcome was never learned — the connection failed once the request may have arrived, the store could not say what it did, or the execution stopped holding its slot while the write was in flight. **Read the path back before writing it again.** A blind retry of an `append` after `storage_uncertain` can write the bytes twice; a `write` is safe to repeat only because it replaces the object whole.

`storage_conflict` is the opposite and needs no check: it is a definite loss to another writer, nothing was written, and the same call made again is the ordinary way to resolve it.

> For extended file operations (read_lines, edit, search, grep, tree), use the `files` catalyst (`catalyst:local.files`) via formula invoke — those are catalyst-level features, not host function actions.

### `cyfr:question/ask` — asking before an action

A catalyst can ask its person before it does something it cannot undo, such as dropping a table, and wait for the answer. CYFR draws the question as a card above whatever the person has open. Its heading is one sentence of CYFR's around two names and your words:

> *aqua* is trying to use **supabase** to delete a table and it will drop the table users in the project acme.

CYFR writes who started the run by its short name in italics ("You are", "*aqua* is", "*my-board* is"), "trying to use", your component's name in bold, "to", "and it will" and the full stop; your action's title and this run's summary fill the rest, drawn apart from CYFR's words in a colour of their own, as plain text: CYFR reads no markup in them. Under the sentence, beside a countdown of how long the card still waits, *Details* opens to your operation in a block of its own, then who started it and your component by their full names with their publishers, and the time the card waits until. Asked "Allow this?", the person answers for whoever started the run, *Never*, *Just once*, *For an hour* or *Always*, or for everyone, *Always*, which asks for their passkey. Closing the card refuses once. An answer that lasts stands as a permission for that action, listed on your component's page, where the person can also answer before any card has appeared.

**You write the prompt.** Which actions your component has, what each is called, when it asks and what its summary and operation say are yours to define: CYFR adds only the frame. Everything below is about writing those words well.

The interface, imported by the catalyst world only (`import cyfr:question/ask@0.1.0;`, with its package under `wit/deps/cyfr-question`):

```wit
package cyfr:question@0.1.0;

/// Ask before an action that cannot be undone, and wait for the answer.
/// Only `allowed` lets the action go ahead.
interface ask {
    record request {
        /// A name this component's manifest declares under `asks`.
        action: string,
        /// One line, at most 200 characters, that finishes the person's
        /// card after "and it will", lower-case and with no full stop of
        /// its own: "drop the table users in the project acme".
        /// A control or format character refuses the request.
        summary: string,
        /// The exact operation, shown whole. Line breaks and
        /// tabs are kept; any other control or format character refuses it.
        operation: string,
    }

    enum unanswered {
        /// Nobody can be asked for this run, and no permission covers it.
        unattended,
        /// The action is not declared, or the request is malformed.
        invalid,
        /// CYFR could not ask or record just now.
        unavailable,
    }

    variant answer {
        /// Allowed, by the person now or by a permission of theirs.
        allowed,
        /// Denied, by the person now or by a permission of theirs.
        denied,
        none(unanswered),
    }

    ask: func(r: request) -> answer;
}
```

**Which actions to declare.** Anything your component cannot undo. Name an action for what happens to the person's things ("delete a table"), not for the call that does it. A card interrupts the person, so ask about what matters, and nothing else. Declare each one in your manifest's [`asks`](#field-reference) (it is valid on a catalyst only):

```json
"asks": [
  { "name": "delete_table", "title": "delete a table" },
  { "name": "delete_rows",  "title": "delete rows from a table" }
]
```

`name` is the action's stable name; `title` finishes "… is trying to use <your component> to …" on the card and "<your component> wants to …" on your component's page, so it is a lower-case phrase that starts with a verb ("delete a table"). It is published with the version: it cannot change under it. The consent sheet and your component's page list these as what you, the developer, say the component asks before doing.

**How to write the words.** The `summary` finishes the card's sentence after "and it will": a lower-case phrase that starts with a verb and names the thing and where it is, with no full stop of its own (the card adds one), in one line of at most 200 characters: "drop the table users in the project acme". CYFR shows it as you wrote it and rewrites nothing, so read the whole sentence aloud: "You are trying to use supabase to delete a table and it will drop the table users in the project acme." The `operation` is the exact statement or request, whole; it keeps its line breaks and tabs. Both are written at run time, and neither ever carries a secret: CYFR masks only the credentials it dispensed to the run (the card says when it did), not anything else you put there. A control or format character (a direction override, a zero-width character) in either refuses the request, `none(invalid)`.

**How to tell which action an operation is.** From what your component alone can read: the SQL statement, the method and endpoint, a parameter of its input. When it cannot tell, ask under the harsher action.

**When to ask.** Before any side effect of that operation. One answer is for one operation: ask again for the next one. A batch of one action asks once, with the whole batch as its operation, since every card interrupts the person. A batch that mixes actions is split into operations that are each described and asked, or declined. When the component still cannot tell what an operation is, it declines it.

**What to do with the answer.** Only `allowed` lets the action go ahead. On `denied`, do nothing and say so in your result. The same on `none`: `unattended` means no person could be asked, `invalid` that the request or its action is wrong (an action your manifest does not declare, a summary of two lines), and `unavailable` that CYFR could not ask or record just now, so the operation may be tried later. Your component is not told whether the person or a permission answered, or for how long, so its result never says "you approved".

**The clock.** `ask` blocks until it is answered, and the run's timeout keeps running while the person reads: there is no separate question clock, and the card shows when the run's time ends. A component that asks declares a timeout long enough for a person to answer (`caps.limits.timeout`), up to the thirty-minute ceiling; the person's own settings may change it. When the run's time ends, or the run is stopped, the question ends with it and the card goes.

**Answers that stand.** The person may let an answer stand, for an hour or always, for any caller or only the one that started this run. Your component is not told whether one stands: it asks every time, and a permission that covers the ask answers it with no card.

**A run nobody can be asked for** (started by a key, a schedule or a webhook) is told `none(unattended)` at once, unless a permission of the person it acts as covers the action, which then answers `allowed` or `denied`. A webhook's run acts as no person, so nothing can be allowed for it beforehand.

**Asking fast.** A run's asks are paced: past sixty a minute under one root, an ask waits its turn. Your component only sees a slower answer, so one that asks in a tight loop only slows itself.

**How to try it.** From your component's page, as a person: run it and the card appears. A run started with a key is unattended, and a key cannot set a permission.

**Versions.** A new version that keeps an action's name and title keeps the person's answers. A reworded title makes every allow ask again, while a deny stays; a renamed action loses its answers. When the component's last installed version is removed, its answers go with it: installed again, it asks again.

**Who can ask.** A catalyst. A reagent does nothing outside itself and a formula acts through its children and CYFR's tools, so neither imports the interface.

**What CYFR does not do.** It cannot see inside your component: it does not check that it asks, or that the words it shows match what it does. A permission adds no reach; the grant still bounds everything the component can do. For a hard "never", narrow the component's `caps`.

**A worked example.** The test catalyst CYFR runs its own checks with. It reads a statement only when it is exactly one of two shapes, each one action, asks under that action, and runs the statement only when it is allowed; any other statement, two joined into one among them, it declines without asking.

```rust
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// question-probe: a catalyst that asks its person before each statement it
// is handed (`cyfr:question/ask`), and runs a statement only when the
// answer is `allowed`. Its manifest declares the actions it asks about
// under `asks`; which action a statement is, and the words the person
// reads, are this component's own. It reads a statement only when it is
// exactly one of two shapes, each one action, and declines anything else
// without asking. It does nothing outside itself: a statement allowed is
// counted as done. CYFR's tests run it, and the component guide shows it
// as the worked example of asking.

wit_bindgen::generate!({ path: "wit", world: "catalyst", generate_all });

use cyfr::question::ask::{ask, Answer, Request, Unanswered};
use exports::cyfr::catalyst::run::Guest;

use serde_json::{json, Value};

struct Component;

impl Guest for Component {
    // Input: {"operation": "run", "params": {"statements": ["DROP TABLE users", …]}}.
    // Each statement is read, asked about on its own and run, in order.
    fn run(input: String) -> String {
        let parsed: Value = serde_json::from_str(&input).unwrap_or(Value::Null);
        let statements = parsed
            .pointer("/params/statements")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();

        let mut results = Vec::new();
        for statement in statements.iter().filter_map(Value::as_str) {
            results.push(json!({"statement": statement, "answer": run_one(statement)}));
        }

        json!({"status": 200, "data": {"results": results}}).to_string()
    }
}

export!(Component);

// One statement the probe can tell the action of, and nothing else.
enum Statement<'a> {
    // `DROP TABLE <table>`
    DropTable { table: &'a str },
    // `DELETE FROM <table> WHERE id = <id>`
    DeleteRow { table: &'a str, id: &'a str },
}

// Ask before one statement, and run it only when it is allowed.
fn run_one(statement: &str) -> &'static str {
    // A statement of any other shape (two statements, a clause the probe
    // does not read, a word it does not know) could be an action it would
    // not ask about: it is declined, and nobody is asked.
    let Some(parsed) = parse(statement) else {
        return "declined";
    };

    let request = match parsed {
        Statement::DropTable { table } => Request {
            action: "delete_table".to_string(),
            summary: format!("drop the table {table}"),
            operation: statement.to_string(),
        },
        Statement::DeleteRow { table, id } => Request {
            action: "delete_rows".to_string(),
            summary: format!("delete the row {id} from the table {table}"),
            operation: statement.to_string(),
        },
    };

    match ask(&request) {
        // Only here may the statement run. This probe touches nothing, so
        // running it is reporting that it was allowed.
        Answer::Allowed => "allowed",
        // Denied, by the person or by a permission of theirs: do nothing.
        Answer::Denied => "denied",
        // Nobody could be asked, the request or its action was wrong, or
        // CYFR could not ask just now: do nothing, and say why.
        Answer::None(Unanswered::Unattended) => "unattended",
        Answer::None(Unanswered::Invalid) => "invalid",
        Answer::None(Unanswered::Unavailable) => "unavailable",
    }
}

// The statement when it is exactly one of the two shapes, its words
// separated by single spaces: anything more, less or else is none.
fn parse(statement: &str) -> Option<Statement<'_>> {
    let words: Vec<&str> = statement.split(' ').collect();
    match words.as_slice() {
        ["DROP", "TABLE", table] if name(table) => Some(Statement::DropTable { table }),
        ["DELETE", "FROM", table, "WHERE", "id", "=", id] if name(table) && number(id) => {
            Some(Statement::DeleteRow { table, id })
        }
        _ => None,
    }
}

// A table's name: a lowercase letter, then lowercase letters, digits and
// underscores, at most 63 characters.
fn name(word: &str) -> bool {
    let mut chars = word.chars();
    matches!(chars.next(), Some('a'..='z'))
        && word.len() <= 63
        && chars.all(|c| matches!(c, 'a'..='z' | '0'..='9' | '_'))
}

// A row's id: one to eighteen decimal digits.
fn number(word: &str) -> bool {
    (1..=18).contains(&word.len()) && word.bytes().all(|b| b.is_ascii_digit())
}
```

### `cyfr:formula/invoke` — Sub-Component Orchestration

| Function | Input | Output |
|----------|-------|--------|
| `call(json)` | `{tool, action, args}` | `{status, output}` or `{error}` |
| `spawn(json)` | `{tool, action, args}` | `{task_id}` |
| `await(task_id)` | Task ID string | `{status, output, task_id, duration_ms}` |
| `await_all(json)` | `{task_ids: [...]}` | `{results: [...], count}` |
| `await_any(json)` | `{task_ids: [...]}` | `{result, task_id, pending: [...]}` |
| `poll(task_id)` | Task ID string | `{status}` or `{status, output}` |
| `cancel(task_id)` | Task ID string | `{cancelled, task_id}` |
| `emit(json)` | Any JSON event | `{ok: true, sequence}` |

**Emit event conventions** — the `kind` the host emits itself:

| `kind` | Key fields | When |
|--------|------------|------|
| `setup_required` | `component_ref`, `issues` | Sub-component missing setup (emitted by the host) |

The terminal lifecycle events (`execution.completed`, `execution.failed`, `execution.cancelled`, `execution.lapsed`, `execution.result_lost`) are emitted by the host — don't emit these yourself.

`call` blocks until complete. `spawn`/`await` for parallel execution. `emit` is fire-and-forget — broadcasts to SSE/LiveView subscribers.

**Output unwrapping** — invoke responses wrap catalyst output in two layers:
```
invoke response → {"status": "completed", "output": {"result": <catalyst_output>}}
                                                      └── MCP execution.run wrapper
catalyst_output → {"status": 200, "data": {...}}  or  {"error": {...}}
```
Use `parse_catalyst_output` (shown in the Formula lib.rs example above) to extract the inner data.

### MCP Tool Access (Formulas)

Formulas call MCP tools via `invoke::call` with `{"tool": "...", "action": "...", "args": {...}}`. Controlled by the consent's granted tool patterns (the `caps.tools` ask, deny-by-default). Discover available tools:
```rust
let tools_str = invoke::call(&json!({"tool": "tools", "action": "list", "args": {}}).to_string());
```

#### CLI → MCP Tool Reference

Every CLI command has an MCP equivalent that formulas can call programmatically:

| CLI Command | MCP Tool | Action | Key Args |
|---|---|---|---|
| `cyfr run` | `execution` | `run` | `reference`, `input`, `type` |
| `cyfr run --list` | `execution` | `list` | `status`, `limit` |
| `cyfr run --logs` | `execution` | `logs` | `execution_id` |
| `cyfr run --cancel` | `execution` | `cancel` | `execution_id` |
| `cyfr build compile` | `build` | `compile` | `reference` (auto-registers) |
| `cyfr build validate` | `build` | `validate` | `wasm_base64` |
| `cyfr build toolchains` | `build` | `toolchains` | — |
| `cyfr new` | `component` | `create` | `type`, `name`, `version`, `template` |
| `cyfr search` | `component` | `search` | `query`, `type`, `category`, `tags`, `source`, `limit` |
| `cyfr inspect` | `component` | `inspect` | `reference` |
| `cyfr list` | `component` | `list` | `type` |
| — | `component` | `setup_plan` | `reference` (shows the component's needs and whether each is bound + live) |
| — | `tools` | `list` | `component_ref` (optional — filters to the component's consented tool allowlist) |
| `cyfr schedule list` | `schedule` | `list` | `limit` |
| `cyfr schedule pause` | `schedule` | `pause` | `schedule_id` |
| `cyfr schedule resume` | `schedule` | `resume` | `schedule_id` |
| `cyfr schedule delete` | `schedule` | `delete` | `schedule_id` |
| `cyfr profile list` | `profile` | `list` | `ref` |
| — | `vault` | `list` / `create` / `rotate` / `rebind` / `authorize` / `revoke` / `delete` | `id`, `name`, `kind`, `fields`, `destination`, `disclose` |
| — | `oauth` | `set_client` | `provider`, `client_id`, `client_secret` |
| `cyfr log list` | `mcp_log` | `list` | `tool`, `status`, `limit`, `since` |
| `cyfr log get` | `mcp_log` | `get` | `id` |
| `cyfr log correlate` | `mcp_log` | `correlate` | `request_id` |

**Notes:**
- `build.compile` auto-registers the component — no separate register step is needed.
- Access is gated by the granted tool patterns (see [Capability Reference](#capability-reference)). The `vault` and `profile` verbs are operator surfaces — formulas can never call them.
- Use `component.setup_plan` to check whether a sub-component has every need bound before invoking it.

---

## Model catalysts: the `model/chat@1` contract

A model catalyst fronts an LLM provider. Beyond whatever provider operations it offers, it declares one contract in its manifest and answers it on its one `run` export, so the assistant, the console's model picker and any formula drive every model the same way:

```json
"contracts": ["model/chat@1"]
```

The contract is three operations of the ordinary catalyst envelope (`{"operation", "params"}` in, `{"status", "data"}` or `{"status", "error"}` out). The five bundled catalysts (`catalyst:local.{claude,openai,gemini,grok,openrouter}`) implement it in their `src/src/chat.rs`; the provider's request and response shapes are built and read there and never leave the binary. The HTTP call stays in the catalyst, and the key stays in the host: the catalyst names its `api_key` connection on the call and CYFR attaches the key to it, and a catalyst that reads its own key sets it on the call itself.

**`describe`** — what the catalyst can do, answered without a key:

```json
{"operation": "describe", "params": {}}
```
```json
{"status": 200, "data": {
  "contracts": ["model/chat@1"], "provider": "anthropic",
  "tools": true, "provider_tools": ["web_search"],
  "media_types": ["image/jpeg", "image/png", "image/gif", "image/webp", "application/pdf"],
  "streaming": true, "defaults": {"max_tokens": 16384}
}}
```

With a `model`, the same answer carries that model's `context_window` and, where known, `max_output_tokens`, and — optional — `max_input_tokens` where the provider bounds a request's input on its own, below what the window leaves once the output is reserved; the assistant never sends a request past it:

```json
{"operation": "describe", "params": {"model": "claude-sonnet-4-6"}}
```
```json
{"status": 200, "data": {"contracts": ["model/chat@1"], "streaming": true, "model": "claude-sonnet-4-6",
  "context_window": 200000, "max_output_tokens": 64000, "...": "the capabilities above"}}
```

The window comes from the provider's models API where it reports one (claude, gemini, openrouter — this takes the key) and from a table in the catalyst otherwise (openai, grok), which knows a model only by an id the provider documents for it (and, for openai, its dated snapshots `<id>-YYYY-MM-DD`). A model the catalyst does not know is refused as `unknown_model` (status 404), and so is a model name outside the provider's id grammar — ASCII letters, digits, `.`, `_`, `-`, plus only the separators that provider's ids use, at most 128 bytes, with no `.` or `..` segment — in `describe` and `chat` alike, before any request is made (the shipped model catalysts read no key, since CYFR attaches it to their requests). The assistant sizes every request against this answer, and a turn whose model cannot be described does not start.

**`models`** — the models the bound key can reach, in one shape:

```json
{"operation": "models", "params": {}}
```
```json
{"status": 200, "data": {"models": [
  {"id": "claude-sonnet-4-6", "name": "Claude Sonnet 4.6"},
  {"id": "gemini-2.5-pro", "name": "Gemini 2.5 Pro", "context_window": 1048576, "max_output_tokens": 65536}
]}}
```

`context_window` and `max_output_tokens` appear where the provider reports them. The console's model picker is this operation over every installed catalyst that declares the contract, each run with the key its own profile binds.

**`chat`** — one model turn:

```json
{"operation": "chat", "params": {
  "model": "claude-sonnet-4-6",
  "system": "You are the athanor's assistant.",
  "messages": [
    {"role": "user", "content": "Read a.txt"},
    {"role": "assistant", "content": [
      {"type": "text", "text": "Reading it."},
      {"type": "tool_call", "id": "call_1", "name": "files.read", "arguments": {"path": "a.txt"}}
    ]},
    {"role": "tool", "content": [
      {"type": "tool_result", "tool_call_id": "call_1", "name": "files.read", "content": "hello", "is_error": false}
    ]},
    {"role": "user", "content": [
      {"type": "text", "text": "And this?"},
      {"type": "image", "media_type": "image/png", "data": "<base64>"}
    ]}
  ],
  "tools": [{"name": "files.read", "description": "Read a file",
             "parameters": {"type": "object", "properties": {"path": {"type": "string"}}, "required": ["path"]}}],
  "provider_tools": ["web_search"],
  "max_tokens": 4096,
  "temperature": 0.2
}}
```

Request fields: `model` (required); `system`; `messages` (required, non-empty — `content` is a string or a list of blocks: `text` in any turn; `image` and `document` (`media_type`, base64 `data`, optional `filename`) in a user turn; `tool_call` (`id`, `name`, `arguments`, and `provider_data` when a response carried it — send it back unchanged) in an assistant turn; `tool_result` (`tool_call_id`, `name`, `content` as a string or text blocks, `is_error`) in a tool turn); `tools` (`name`, `description`, `parameters` as JSON Schema); `provider_tools` (names from `describe`, run inside the provider with no call through CYFR); `max_tokens`; `temperature`.

**Tool schemas.** A catalyst receives each tool's `parameters` as full JSON Schema, exactly as the platform derives it: a platform tool's schema with its `action` enum narrowed to the actions the turn offers, an external MCP server's `inputSchema` as that server declares it. The platform promises no subset — any JSON Schema keyword can arrive (`anyOf`, `oneOf`, `$ref`, `additionalProperties`, `format`, nested objects and arrays). Adapting a schema to what its provider accepts is the catalyst's work, done in its request mapping beside the rest of the provider's shape.

Response:

```json
{"status": 200, "data": {
  "model": "claude-sonnet-4-6-20260301",
  "content": [
    {"type": "text", "text": "Here is b.txt as well."},
    {"type": "tool_call", "id": "call_2", "name": "files.read", "arguments": {"path": "b.txt"}}
  ],
  "stop_reason": "tool_call",
  "usage": {"input_tokens": 1200, "output_tokens": 40, "cache_read_tokens": 1000, "cache_write_tokens": 0}
}}
```

`stop_reason` is one of `end_turn`, `tool_call`, `max_tokens`, `content_filter`, `other`. `input_tokens` counts the whole prompt; the cache counts are the part of it the provider served from its cache or wrote to it.

A response's calls are the assistant's to run, and it runs the read calls of one response beside each other. Their results reach the transcript, and the `tool` turn of the next `chat`, in the order the calls completed, which need not be the order the response listed them: a `tool_result` names its call by `tool_call_id`, and that is what pairs the two, never the position.

A refusal is typed, with the provider's own body beside it when the refusal is the provider's:

```json
{"status": 429, "error": {"type": "rate_limited", "message": "…", "provider": {"…": "the provider's body"}}}
```

`type` is one of `invalid_request` (the request is off the contract — refused before any request is made — or the provider rejected it), `secret_denied` (answered when the read is refused by a catalyst that reads its own key, one whose need it reads itself — no `attach`, or `disclose: true`; the shipped model catalysts read no key, since CYFR attaches it), `authentication`, `rate_limited`, `overloaded`, `provider_error`, `incomplete_stream` (status 502: the provider's stream ended before its closing signal, so what arrived is not the whole answer; the assistant retries it, as it does `rate_limited` and `overloaded`), `unknown_model` or `unknown_operation`.

**Streaming.** While `chat` runs, the catalyst streams the answer as events on its execution's event stream through `cyfr:emit/events.emit`, then answers the whole response as above:

| Event | Fields |
|-------|--------|
| `text.delta` | `text` — visible answer text, in order |
| `tool_call.start` | `index`, `id`, `name` — the call's id is the one the response carries |
| `tool_call.delta` | `index`, `arguments` — a fragment of the call's JSON arguments |
| `tool_call.end` | `index` |
| `usage` | `usage` — as in the response |
| `stop` | `stop_reason` — as in the response |
| `error` | `error` — `type` and `message`, as the refusal answered |

Deltas are batched: a batch goes out when it reaches 256 bytes, when it has been held 50 ms, when a read of the provider's stream finds nothing new, and before any other event. The host masks every credential the execution was handed out of each event, holding back the tail of streamed text so a credential split across two deltas is masked whole, and counts every event against the execution's emit budget (3000 a minute); a refused event never stops the run. A held tail goes out when its stream ends — a call's arguments ahead of that call's `tool_call.end`, the answer's text ahead of `stop` or `error` — so other events can pass it: a subscriber may see `usage`, or a `tool_call.start`, before the last few characters of text that were emitted ahead of it. Every text the host received is out by `stop`, or by the run's end when the catalyst sends none. An emit whose answer was lost is never sent again, since the host may already have pushed it: the catalyst is answered `uncertain`, and if the host never received it, the stream lacks that delta through the run's end, live and replayed. Only the whole response the catalyst answers is complete. The assistant shows a chat step's `text.delta` events as the answer arrives and keeps the whole response as the step's rows; tool-call fragments are not shown.

To ship a model catalyst of your own: declare the contract, answer the three operations, and cover the mapping with host-target unit tests (`cargo test` in `src/`, as the bundled ones do). A request that does not parse is refused as `invalid_request` before any request is made; `describe` answers without a key; `chat` and `models` never answer provider-shaped data.

## Needs & the Vault

A **vault entry** is a credential the operator owns — an API key, an OAuth grant, or a credential bundle, encrypted at rest and bound to a destination. A manifest `needs` block names *roles*; the operator names *credentials*; a **consent revision** maps them. The operator creates entries on the Vault page and binds them in the component's grant sheet (on the Components page, open it and choose **Grant access**). A component never writes or learns a vault entry name. Reagents cannot read credentials.

For attachment, declare `attach` and the destination `hosts` (and optionally `paths`). An API key or bundle names the one field to attach in `fields`; an OAuth need names its token's `scopes`. Name the need as `"connection": "<need>"` on the `cyfr:http` request with no credential header of your own. CYFR pins the request once under the component's egress, attaches the value in the host within the entry's destination, and masks it from the answer. The component, runner and worker service receive no attached credential. The need's hosts must also fit its egress ask; the entry's destination and the granted egress are independent bounds.

A need without `attach`, or with `disclose: true`, asks to read the material itself: `cyfr:vault/read.get("ANTHROPIC_API_KEY")` returns only the `fields` its consent maps, each from the entry field the grant names for it, and only from an entry created or rebound with `disclose: true`. A need may both attach and disclose. An attach-only entry refuses a read as `disclosure_refused`. A key another person shares is always attach-only, so it never meets a disclosed need. Code that reads a field reads it under an explicitly disclosed grant.

An app may supply a dependency's public configuration in `provides`, keyed by the exact `dependencies.static` reference and then its need name. The dependency must declare a credential need with an `attach` rule. Each provided entry contains a `destination` and a string `values` map. Its value names and string values together span at most 4 KiB; the destination is validated separately. The preview shows the destination and that the publisher supplies it; no vault entry is picked. Provided values are public, attached and read alike, and changing their values or destination changes the consent's shape.

**A key stays with the component it is for.** When a formula runs a catalyst as a child, CYFR attaches the key bound on the catalyst's *own* profile to each request that names its `api_key` connection — the formula's consent edge to it **selects** that profile (by label, `default` unless the person picked another) rather than carrying a copy. Bind the Anthropic key once on `catalyst:local.claude`; the shipped assistant, and every formula whose consent selects that profile, runs it with that key; revoke or rebind it there and every one of them follows at its next turn. A person's own formula picks the lender on its consent sheet: the `dependency_needs` rows of `profile plan` list each dependency that needs a credential and the profiles of it that bind one, and a `selections` decision (`from` defaulting to the source, `dep`, `label`) records the choice under the commit digest. The child reads under the lending profile's own field map. The plan lists one row per dependency edge, so two roles can run one catalyst with two keys under one consent. A selection that no longer resolves — the lender revoked, rebound to a differently shaped credential, or holding no key yet — refuses the child run as `setup_required` rather than lending anything else.

**The credential rule**: use attachment for a private credential a request needs, and explicit disclosure only when the component must hold it. Public-by-design configuration (URLs, anon keys) may travel in call arguments or a dependency's `provides`; owning both ends does not make a private key public.

**OAuth**: declare a need of type `oauth:<provider>` plus the `scopes` your operations require. Add `attach` and `hosts` to have CYFR attach the token; a need without `attach` asks to receive the token under explicit disclosure. Provider endpoints live on the vault entry (operator side; `google` is a built-in preset), and the OAuth app's client credentials are operator configuration via the `oauth.set_client` action. Grants start from the operator surface — `vault.authorize` opens the browser consent and the callback completes it into a vault entry; there is no component-keyed flow. An attached OAuth need names its connection on the request and CYFR attaches the token. Code that calls `cyfr:oauth/token.get-access-token("<provider>")` takes an explicitly disclosed entry and receives short-lived access tokens. A projection narrower than the entry's scopes is refused.

**When to use which need type:**
- `api_key:*` — service accounts / API keys (e.g. Anthropic, Stripe). The operator pastes the value once into a vault entry.
- `oauth:*` — user-scoped APIs that require browser consent (e.g. Gmail, Google Calendar, Slack). Host handles refresh automatically.

**What the typed errors mean to you as an author:**
- `setup_required` — a declared need has no live vault entry bound. The payload names the need (`{profile_id, node_ref, need, reason}`); surfaces render your `reason` prose and prompt the operator to grant. Nothing to fix in code — it's the operator's move.
- `consent_required` — the component's declared shape (needs + caps) changed since the operator's last approval; the payload carries the shape diff. Publishing a version that asks for more never widens an existing grant — it asks again.

**Anti-exfiltration**: An attached credential stays in the host and is sent only within both its destination and the component's granted egress. CYFR connects to the pinned address, follows no redirect with the credential and masks its value from responses and execution output. Explicit disclosure hands the named fields to the catalyst; its egress and storage grants then bound where it can send them. Private-address checks prevent ungranted private egress, rate limits bound requests, and output masking protects against accidental disclosure; they do not make a disclosed value invisible to the code that received it.

---

## Capability Reference

What a component may do at runtime comes from its consent, not from stored policy:

```
effective capability = manifest ask (caps) ∩ operator choices ∩ platform ceiling
```

All three are frozen at consent time. Nothing auto-applies the manifest's `caps` — it is rendered on the consent sheet and a human commits every widening.

### Egress (`caps.egress`)

- `domains` — exact (`"api.stripe.com"`) or wildcard (`"*.stripe.com"`). Deny-by-default.
- `methods` — HTTP methods the catalyst may use.
- `schemes` — omitted means `["https"]` at consent; declare `["https", "http"]` only if you genuinely need plain HTTP.
- `private_ips` — individual IPs or CIDR ranges (SSRF exception for on-prem services). `169.254.0.0/16` (link-local / cloud metadata) is always blocked.

### Storage (`caps.storage`)

- `paths` — directory prefixes end with `/` (e.g. `"data/"`), exact files without, or `"*"`. Paths must start with `data/` or `components/` and be canonical: no empty, `.` or `..` segment, and no spelling storage would serve under another name; a manifest naming one is refused at publish. Empty = hard deny.
- `actions` — `read`, `write`, `append`, `list`, `delete`, `exists`; each must be asked for.

### Tools (`caps.tools`)

Patterns are `"*"`, exact (`"execution.run"`), or prefix globs (`"component.*"`). Patterns expand to the concrete action list **at consent time** — a tool action added to the platform later never widens an existing consent; the operator re-grants to pick it up.

### Limits (`caps.limits`)

`timeout` (a duration like `"30s"`, `"3m"`), `max_memory_bytes`, `max_request_size`, `max_response_size`, `max_concurrent_tasks` (integers), and `rate_limit` (`{"requests": N, "window": "1m"}`). These are *suggestions under the platform ceiling* — the operator can adjust them at commit, and nothing can exceed the ceiling. The timeout when unasked is `"3m"`, for every component. A formula's `await`, `await-all` and `await-any` wait at most its `timeout`, which is also its whole run's time: a task still running then ends with the formula's run (`Execution timeout after Nms`), and the formula is not answered.

**Memory and tables.** The engine gives a run one linear memory, which grows no further than the consented `max_memory_bytes` (64 MiB when unasked, at most the platform ceiling's 256 MiB), and at most ten tables of 20,000 elements each, in at most ten instances. A component that declares a second memory, more tables, or a memory or table larger than that is refused when it is instantiated: its run fails with `Component instantiation failed: ` and the engine's own words. A `memory.grow` (or `table.grow`) past the bound is refused as WebAssembly specifies: the instruction answers the guest `-1` and the run goes on, so an allocator that cannot grow fails the way its language reports an allocation failure, usually a trap (Rust's reaches `unreachable`). Such a run reads `Component call failed for <export>: `, the trap's words, and then: `Before the trap, the component asked for more memory than its 64 MiB limit and was refused, so it most likely ran out of memory.`, with the consented limit (in MiB when it is a whole number of them, in bytes otherwise). A trap with no memory growth refused at that limit, such as a panic, reads with the trap's words alone. The runner knows of the refusal, not why the component trapped: one that handled the `-1` and later trapped for another reason reads with that sentence too. A growth refused only by a memory's own declared maximum is the component's limit, not the consent's, and adds nothing.

**Refused features.** A component may not use the component-model async features (async lifts and lowers, their callbacks, streams, futures and the other async builtins), GC or its reference types (`struct`, `array`, `externref` and the other GC-heap types), exception handling (tags, `throw`, `try_table`), or threads (atomic instructions and shared memories). Each is refused when the component is published, registered or built, and again when the runner compiles it, whose engine has every one of them off, with one sentence naming the component's digest; a component registered before a feature was refused is refused at its next run in the same sentence. A GC heap would sit outside the one linear memory above, no CYFR interface is async, and an atomic wait would park the guest's thread where its budget cannot end it. The shipped components use none of them. Check yours with `wasm-tools validate --features=-cm-async,-cm-async-stackful,-cm-more-async-builtins,-cm-error-context,-cm-threading,-gc,-gc-types,-exceptions,-legacy-exceptions,-threads <component>.wasm`.

### Versionless by default

A consent covers every release of the component line unless the operator pins a version. This is safe because the resolved capability is an allowlist: a newer release can only receive less than the consent names, never more. A release that asks for *more* triggers `consent_required` with the shape diff — the operator approves a new revision or the component doesn't run.

> **Restricted tools** — permanently blocked for formulas even with `"tools": ["*"]`:
> `session.*`, `key.*`, `vault.*`, `profile.*`,
> `mcp_log.*`, `policy_log.*`, `retention.*`, `record.*` except `record.payload`, `component.push/delete`,
> registry identity mutation, webhook/schedule mutation, `profile.publish`,
> `system.notify`, and MCP-server management.
> Formulas cannot touch auth, credentials, or the consent plane.

---

## Bundled Components and Upgrades

The components the server ships (`seed/components/`) are the default every
athanor starts from: provisioning copies each shipped version into the
athanor's own `components/` tree, registers it and mints its baseline
consent. From then on the copy is the athanor's — served from its tree,
counted in its storage. The rules:

- **A release never changes an athanor's copy.** A newer shipped version
  reads as available: the Components page offers **Update to x.y.z** beside
  the bundled version you hold, `component list` carries `shipped_versions`,
  and `component pull type:local.name` (or `:version`) copies the shipped
  version in beside what you hold — the same pull as a registry component,
  from the seed instead of a registry. Nothing is pulled behind your back.
- **Edit the copy freely.** It is yours to change in place; `component
  status` compares it with what ships and shows an edited copy as
  `bundled_modified` with the diff.
- **Delete never means revert.** Deleting a bundled copy, edited or not, is
  refused; the `component` tool's `reset` action, and the Reset button on
  the Components page, put back exactly what the release ships.
- **A shipped path is a shipped component.** Whatever bytes stand at a
  name and version the server ships, they are the bundled copy, and Reset
  replaces them with what ships. Scaffold refuses shipped names, so this
  only ever describes a copy you edited.
- **Forks report their upstream.** A fork remembers what it was cut from
  (`forked_from`); when a newer version of that upstream line is present
  locally, status flags it `upstream_superseded`.

The Aqua tree — the soul, and the crew members the athanor makes —
follows the same model: provisioning copies the shipped soul into the
athanor's `aqua/`, an edited file reads as edited by its bytes, and the
`aqua` tool's `reset` action (from the Aqua page or over MCP) restores
edited copies — one by name, or every one — while keeping the crew
members the athanor made. The scrolls are kept in packs under
`aqua/scrolls/<pack>/` and are no part of a reset: CYFR's own pack,
`cyfr`, follows the release at each boot, and every other pack is the
person's, brought in or made on the Aqua page.

### The Files page

The console's Files page is the tree above, browsed like a phone's files
rather than a desktop's disk: you see the athanor's folders and nothing of
the server's, and each folder is one of four tiers.

- **Open** — `data/`. Upload, download, edit, rename, move and delete
  anything, and make folders. Every component with a `data/` grant reads
  and writes the same space. A picture (PNG, JPEG, GIF or WebP) opens on
  the page; anything else that is not text is downloaded. A new folder
  stays on the page until a file lands in it, since storage keeps no empty
  folder.
- **Shaped** — `components/` and `aqua/`. Files are edited in place, but only
  inside a unit the folder's grammar knows: a `local` component's version
  directory, the soul, a role, a pack of scrolls. A write outside one is
  refused with the shape spelled out; a unit is created and removed by its
  own verb (scaffold, pull, fork, the Aqua page), and one the server ships
  is reset, never deleted. An edit inside a component re-registers its row;
  an edit under `aqua/` rewrites the agent index. A pack,
  `aqua/scrolls/<pack>/`, takes every change to its scrolls one way: in a pack of your
  own a write or delete is a new revision of the pack, a write under a new
  folder makes one, and a delete of the folder removes it; a brought pack
  and `cyfr` refuse every write, and so does CYFR's record of a pack,
  `.cyfr-pack.json`.
- **Read and delete** — `threads/`, the files of Aqua's threads, one folder
  per thread and one per post under it. Shown, downloaded and deleted here
  (a file, a post's folder or a thread's folder, never `threads/` itself),
  written only by the threads, and nothing moves into it. A post whose
  file was deleted says the file was removed; deleting frees its space
  against the athanor's storage limit.
- **Read-only** — `notes/`. Shown and downloaded here, written by its own
  surface.

The `file` tool (`list`, `read`, `write`, `delete`, `move`, and `offer`,
`offers`, `accept`, `decline`, `withdraw` to send a person a copy) is the
same surface on the wire; reads take `storage_read`, changes
`storage_write`. `move` takes a file or folder from `path` to `to`, a
place that holds nothing yet, both under `data/`; a rename is a move
within one folder. A move lands each file as a write would, and it
happens at once: the files are at `path` or at `to`, never both. A
source that changes while it moves, or a file that lands at `to` first,
refuses the move and loses nothing.

Pick files under `data/` and choose **Send a copy**. The recipient picker
lists the people who share a shared thread with you. The offer snapshots the
files now under the sender's storage cap; later edits do not change it,
and nothing lands in the recipient's tree until they accept. An offer
expires after `file_offer_days` (default 7).

The **Inbox** names the sender and offered files and offers **Accept**
and **Decline**. Acceptance chooses a folder under `data/` in your own
athanor; by default it is `data/inbox/<sender slug>/`, with each offer
published in its own `<offer id>/` directory. The recipient's cap is
checked for custody and publication. Outgoing offers have **Withdraw**
while they wait; an accepted copy is never recalled. Receipts still
landing stay in the Inbox, and a failed receipt says the copy could not
be delivered and asks the sender to send it again.

---

## Development Loop

### WASM Components (Catalyst, Reagent, Formula)

```
1. Scaffold    cyfr new <type> <name>                  (once — creates project structure)
2. Edit        Edit src/src/lib.rs
3. Compile     cyfr build compile <type>:local.<name>:<version>   (versioned — targets specific version)
4. Grant       on Components, open <type>:local.<name> and choose Grant access  (versionless — first time only, covers later versions)
5. Run         cyfr run <type>:local.<name> --input '{...}'       (versionless — uses latest version)
6. Iterate     Edit → compile → run (a versionless consent persists across version bumps)
```

The core loop is: **edit source → `cyfr build compile <ref>` → `cyfr run <ref>`**. Each compile validates, saves the `.wasm` binary, and re-registers automatically. A versionless consent persists across version bumps (until a release asks for more) — use versionless refs for everything except `build compile`.

For tincture development loop, see the [Tincture Reference](tincture-guide.md).

### Execution Response Format

`cyfr run` and `execution.run` return:
```json
{
  "status": "completed",
  "execution_id": "exec_abc123",
  "result": { "...catalyst/formula output..." },
  "duration_ms": 1247,
  "component_type": "catalyst",
  "reference": "catalyst:local.my-api:0.1.0",
  "policy_applied": { "allowed_domains": ["api.example.com"], "timeout": "3m" }
}
```

| Field | Description |
|-------|-------------|
| `status` | `"completed"`, `"error"`, or `"timeout"` |
| `execution_id` | Unique ID — pass to `cyfr run --logs` for debugging |
| `result` | Component output (JSON parsed from WASM return string) |
| `duration_ms` | Wall-clock execution time |
| `policy_applied` | Effective policy used for this execution |

> **`cyfr build compile` auto-registers** — if you build manually with `cargo build`, run `cyfr register` afterwards. The registry stores a SHA-256 digest and you'll get a `corrupt` error if the binary on disk doesn't match.

**Debugging**: `println!`/`eprintln!` reach nothing — a guest inherits neither stdout nor stderr, so what a component wants to say it says through [`emit`](#cyfremitevents--emitjson-event---string), which is bounded, masked and sequenced onto the execution's event stream. The console shows each execution as it runs at `/a/<athanor>/executions`.

**`register` vs `push`**: `register` indexes local components (unsigned, overwritable). `push` signs a local component and uploads it to the registry as a signed, immutable entry.

---

## Tincture

For the full tincture reference (architecture, manifest, SDK, sandbox constraints, examples), see the [Tincture Reference](tincture-guide.md).


---

## Error Reference

| Error | Context | Fix |
|-------|---------|-----|
| `wrong_world` | The binary's world does not match the type it is declared as | Build it against the world its type demands (`src/wit/world.wit`) |
| `core_module` | The binary is a core WebAssembly module, not a component | Build a component: `cargo build --target wasm32-wasip2` |
| `malformed` (`invalid_wasm`) | Not valid WebAssembly, or uses a refused feature | Verify target is `wasm32-wasip2`, update toolchain, `wasm-tools validate` with the refused features off (**Refused features** under [Limits](#limits-capslimits)) |
| `too_large` | Binary over 2,949,087 bytes, the largest a runner can fetch | Enable `lto = true`, `opt-level = "s"`, remove unused deps |
| `consent_required` | The component has no granted capabilities | Grant it: on Components, open the component and choose **Grant access** |
| `domain_blocked` | HTTP to a domain outside the consent | Declare it in `caps.egress.domains` and re-grant |
| `rate_limited` | Too many requests in window | Wait for reset, or re-grant with a higher `limits.rate_limit` |
| `secret_denied` | Name outside the vault-entry projection (its field map) | Declare the name in the need's `fields`; operator re-grants |
| `authorization_required` | OAuth vault entry has no live grant | Re-authorize the entry (console Vault page) |
| `corrupt` | The binary changed since it was registered | `cyfr register` then re-run |
| `invalid_argument` (reserved path) | A `file` write or delete named `components/.staging/` or `aqua/.staging/`, the server's store of unit revisions: "This folder holds the server's stored unit revisions and only the server changes it — edit or remove a unit at its own path, one unit at a time" | Edit the unit's own file, or remove the unit at its own path (`cyfr remove <ref>`, the Aqua page) |

For tincture-specific errors, see the [Tincture Reference](tincture-guide.md#error-reference).

### Invoke Error Types (Formula → Host)

Errors returned by `invoke::call`/`invoke::spawn` as `{"error": {"type": "...", "message": "..."}}`:

| Error Type | Cause |
|------------|-------|
| `invalid_json` | Request not valid JSON |
| `invalid_request` | Missing required fields (`tool`, `action`, `args`) |
| `request_too_large` | The request is past what the node's `max_request_size` allows |
| `setup_required` | A need with no live vault entry bound — includes `remediation` field |
| `connection_not_granted` | The call named an account (`connection`) that the formula's edge to the dependency does not bind; the default is never used in its place. Granting that account on the edge is the fix |
| `dispatch_error` | The dispatched call itself failed (bad reference, refused by the host, sub-component error) |
| `task_failed` | A spawned task ended in failure (including a sub-component panic) |
| `resource_limit` | `max_concurrent_tasks`, emit size, or emit rate exceeded |
| `timeout` | Not answered in a run: an await waits the formula's whole `timeout`, so the run ends first (`Execution timeout after Nms`) |
| `tool_denied` | MCP tool not covered by the granted tool patterns |
| `credential_holder` | The formula can read its credential (disclosed to it at attach, or a token dispensed since), so it calls no component, itself included, and no tool |
| `encoding_error` | A tool's result could not be encoded as JSON |
| `uncertain` | The call may have taken effect and no result says whether it did: its handler stopped once it may have acted ("Tool <name> crashed; its outcome is unknown", or exited, timed out or was cancelled), a component it ran was stopped with its work possibly still running ("Execution timeout after Nms", or cancelled before it completed), or the host call's answer was lost. Check before repeating it |
| `unknown` | The host produced a result in an unexpected shape |

`setup_required` errors include a `remediation` field with machine-readable fix actions (naming the unbound need, with a `fix` pointing at `profile.plan`). Formulas can surface this to users via `emit`.

---

## Before Committing (WASM)

- [ ] `wasm-tools validate` passes with the refused features off (correct exports, no forbidden imports, no async, GC, exceptions or threads)
- [ ] `cyfr-manifest.json` complete: `name`, `type`, `version`, `publisher`, `description`, `schema`, `needs`, `caps`
- [ ] For an attached key or bundle, `needs.fields` names exactly one field and requests name the need as `connection`; for a disclosed need, the fields match the names the binary passes to `cyfr:vault/read.get`. The person's entry may name its fields otherwise; the grant maps them
- [ ] Tested with `cyfr run` using representative input
- [ ] Catalysts: every egress domain declared in `caps.egress.domains`, component granted (on Components, open `c:<ref>` and choose **Grant access**)
- [ ] OAuth catalysts: need of type `oauth:<provider>` declares every scope your operations use
- [ ] `cargo clean` run (`target/` is ~500MB+ per component)
- [ ] All errors return `json!({"error": "..."}).to_string()` — never panic
- [ ] All source files (`.rs`, `.toml`, `.wit`, `.json`) are valid UTF-8 — the Rust compiler rejects non-UTF-8 source. Use `edit` (not `write`) for modifying existing files; `write` for new files only
- [ ] Storage catalysts: prefer pure Rust for base64 — many base64 crates have WASM-incompatible deps
