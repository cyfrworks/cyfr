# Reagent Guide

Build, test and run reagents for CYFR. A reagent is a small program CYFR runs for you in a sealed sandbox; it reaches only what its manifest declares, and CYFR asks you at each guarded call. It is a WebAssembly component built with plain Cargo for `wasm32-wasip2`, on the [Component Model](https://component-model.bytecodealliance.org/) and its native async: it exports typed functions of its own, and imports only what CYFR offers it, the world `cyfr:host`. Agents, tinctures and the command line call its functions with JSON, which CYFR translates at the runner; another reagent calls them typed. An entry is anything in the Compendium: a reagent or a tincture. The Compendium is the catalogue of everything you can run or open here. An entry's name begins with its kind: r: for a reagent, t: for a tincture. For tinctures, see the [Tincture Reference](tincture-guide.md): A tincture is a finished page you use and share; it runs in its own sealed frame on your screen, reaches only the reagents its manifest names, and CYFR asks you at each guarded call. A canvas is the page a thread shows. Aqua's own tree, with its scrolls, follows the entries' model ([Shipped Entries and Upgrades](#shipped-entries-and-upgrades)): A scroll is a set of written instructions Aqua follows.

---

## Quick Reference

| Prereq | Install |
|--------|---------|
| Rust with the `wasm32-wasip2` target | `rustup target add wasm32-wasip2` |
| `wasm-tools` 1.263.0, the version CYFR validates with | `cargo install wasm-tools@1.263.0` |

**Language**: Rust, built with plain Cargo for `wasm32-wasip2` and [wit-bindgen](https://github.com/bytecodealliance/wit-bindgen) 0.64.0 with its `async` feature. Rust is the one language CYFR builds reagents in.

```
your-project/
├── wit/                   # CYFR's WIT, cyfr:host@1.0.0: what CYFR offers a reagent
│   └── host.wit
└── data/                  # Runtime state — cyfr.db plus every athanor's storage
    └── athanors/{athanor_id}/
        ├── entries/       # The athanor's entries, by publisher, kind, name and version
        │   └── local/
        │       ├── r/     #   name/version/reagent.wasm + cyfr-manifest.json + wit/ + src/
        │       └── t/     #   name/version/index.html + cyfr-manifest.json (+ React/Vite source if using build)
        ├── aqua/          # The athanor's Aqua: the soul, its crew, its packs of scrolls
        ├── threads/       # Chat attachment files
        ├── notes/         # What was kept out of a thread — host-only, never a guest scope
        ├── payloads/      # Retained execution inputs and results — host-only, by digest
        ├── staging/       # Content staged for a fenced publication — host-only, by digest
        ├── objects/       # Each guest object's generations — host-only, read through its row
        └── data/          # Files reagents store — their `data/` scope, and yours
```

Every folder is laid when the athanor is provisioned. The Files page in the
console, and the `file` tool behind it, show this tree by tier: `data/` is
open, `entries/` and `aqua/` are shaped, `threads/` is read and
deleted there, `notes/` is read-only there, and `payloads/`, `staging/` and `objects/`
are the server's own and have no name on the page. Inside `entries/` and
`aqua/`, the server keeps every unit's revisions in a `.staging/` folder the
page never lists; a write, edit or delete there is refused, and a unit is
changed or removed at its own path.

Each reagent version directory (note the double `src/` — Cargo's standard layout inside the Cargo project root):
```
data/athanors/{athanor_id}/entries/local/r/my-api/0.1.0/
├── cyfr-manifest.json
├── reagent.wasm           # Built binary
├── wit/                   # The WIT the build read, registered with the binary — build output: edit src/wit/
│   ├── world.wit
│   └── deps/cyfr-host/host.wit
└── src/                   # Cargo project root
    ├── Cargo.toml
    ├── Cargo.lock
    ├── src/               # Rust source (standard Cargo layout)
    │   └── lib.rs
    └── wit/
        ├── world.wit      # Your reagent's world: what it exports, and cyfr:host
        └── deps/
            └── cyfr-host/
                └── host.wit
```

**References**: `kind:publisher.name` (versionless, preferred) or `kind:publisher.name:version` (pinned). The kind is one letter and the only spelling: `r` for a reagent, `t` for a tincture; `s` is kept for scrolls and refused until scrolls are entries. Examples: `r:local.openai`, `r:alice.weather:1.2.0`, `t:local.canvas`. The publisher is split from the name at the last dot, so a publisher may be a domain (`r:example.com.weather`) and a name has no dot. A reagent and a tincture may share a name: `t:alice.weather` and `r:alice.weather` are two entries, a page and its backend. A versionless reference resolves to the newest installed version and is preferred for runs — a person's answers cover every release of the line. Use a pinned reference for `cyfr build compile` and when you need reproducibility. The publisher must match the directory under `data/athanors/{athanor}/entries/`.

---

## What a Reagent Is

There is one kind of WebAssembly unit, the reagent. What it may do is decided by its manifest and its person's answers, never by a kind: a reagent that calls the web, holds a key, stores files, asks its person, runs other reagents and calls CYFR's tools is the same kind as one that only computes. The world `cyfr:host/reagent@1.0.0` holds everything CYFR offers, and a reagent's own world includes it; only the functions it uses become its imports.

| Interface | What it offers | Shown in |
|---|---|---|
| `cyfr:host/http` | HTTP requests to the hosts its manifest declares, a credential attached by CYFR | [`cyfr:host/http`](#cyfrhosthttp--send) |
| `cyfr:host/storage` | Files under the paths its manifest declares | [`cyfr:host/storage`](#cyfrhoststorage--files) |
| `cyfr:host/secrets` | A credential's field, or an OAuth token, of an entry that discloses it | [`cyfr:host/secrets`](#cyfrhostsecrets--get-and-token) |
| `cyfr:host/events` | Events on the run's stream | [`cyfr:host/events`](#cyfrhostevents--emit) |
| `cyfr:host/ask` | Asking a person before an action that cannot be undone | [`cyfr:host/ask`](#cyfrhostask--asking-before-an-action) |
| `cyfr:host/invoke` | Other reagents, and CYFR's catalog tools | [`cyfr:host/invoke`](#cyfrhostinvoke--children-and-tools) |
| `cyfr:host/clock` | Waiting | [`cyfr:host/clock`](#cyfrhostclock--sleep) |

**A reagent exports its own interfaces.** CYFR reads none of them: its runtime, registry and publish checks know nothing of what a reagent offers its callers. A function is named by its **canonical name**: the exported interface's name as the component gives it, `#`, and the function, as `api#forecast` for a plain-named export or `model:chat/chat@1.0.0#chat` for a qualified one; a function the world exports itself is named by its own name. Two interfaces may both export `read`. A canonical name is at most 512 bytes.

**Every import is async.** Each waits on CYFR, the relay or time, and a reagent awaits several at once with the Component Model's own async calls (`futures::join!`, `join_all`, `select`), with no task map or handle to poll. A run holds at most 16 calls in flight, 4 of them HTTP requests; the next is refused (see [The run's host budget](#the-runs-host-budget)).

**A reagent's result completes its run.** CYFR stores what a function returns and hands it back, and does not read it to class, badge or count the run: an `err` case is the reagent's result, as much as an `ok`. Only CYFR's own errors fail a run: a build that fails, a trap, a timeout, a bound, a refusal by CYFR. An agent receives `completed` and the result's JSON form, `{"err": …}` included; a page's `cyfr.invoke` resolves with it; a parent reagent receives it as `ok`. A run that broke shows failed, with CYFR's error.

### The JSON form

A JSON caller (an agent's `execution.run`, a page's `cyfr.invoke`, `cyfr run`, a schedule, a feed, a webhook) calls a function with its arguments as a JSON object keyed by parameter name, and receives the result in its JSON form. CYFR converts both ways at the runner and refuses a misfit with its path, before the reagent runs. Names are WIT's own spelling: kebab-case, with a `%` escape dropped.

| WIT | JSON |
|---|---|
| `bool` | `true`, `false` |
| `s8` to `s32`, `u8` to `u32` | an integer in range; `1.0` and `1e3` refused |
| `s64`, `u64` | an exact integer across the type's range, both ways. A page's JavaScript reads a value beyond 2^53 as the nearest double |
| `f32`, `f64` | a number read correctly rounded; `"NaN"`, `"Infinity"`, `"-Infinity"`; `-0.0` keeps its sign, and the integer spelling `-0` reads as 0 |
| `char`, `string` | a string; a char is one scalar |
| `list<u8>` | a padded base64 string |
| `list<T>`, `tuple` | an array; a tuple of its exact length |
| `record` | an object of its fields; an unknown field is refused; an `option` field may be left out; on output every field is written, none as `null` |
| `variant`, `result` | `"case"` for a case with no value, `{"case": value}` for one with |
| `enum` | `"case"` |
| `flags` | an array of names in declared order, no repeat |
| `option<T>` | `null` or T's form |
| an option inside an option | none is `null`; some is `{"some": <inner>}` |
| `resource`, `own`, `borrow`, `stream`, `future`, `error-context` | no JSON form: such a function is listed without a schema, refused from JSON, and callable from another reagent |
| parameters | an object keyed by name; an `option` parameter may be left out; the result in its form, `null` when there is none |

A JSON text entering CYFR is read strictly: a member repeated in any object is refused, and so are a finite number past a float's range and base64 that hides set bits. `entry inspect` (the `entry` tool's `inspect`) lists each function with its docs and the JSON Schema of its arguments and result, derived from its types; nothing else derives a schema.

**Bytes.** A `list<u8>` costs about 98 bytes of the runner's memory per byte on its way in, so a JSON caller can hand a function about 250 KiB of `list<u8>` (255,922 bytes) and receive about 130 KiB (132,058 elements) back. A function that moves larger files for JSON callers takes and returns them as padded base64 in a `string`, which crosses as one value: the shipped files and http reagents do. A reagent calling another reagent typed pays no such cost.

---

## Build a Reagent

### Scaffold with `cyfr new`

The fastest way to start is `cyfr new`, which creates the version directory, the manifest, the crate's `Cargo.toml`, its world with `cyfr:host` under `wit/deps/`, and a starter `lib.rs`:

```bash
cyfr new reagent my-api
cyfr new tincture stock-dashboard                # vanilla HTML/JS/CSS
cyfr new tincture stock-chart --template react   # React, built by Vite
cyfr new tincture stock-chart --template vite    # HTML, JS and CSS, built by Vite
```

This creates everything under `data/athanors/{athanor}/entries/local/{kind}/{name}/0.1.0/` (the `entry` tool's `create`, with `kind` `r` or `t`). Use `--version` to override the default version. A vanilla tincture gets `index.html`, `app.js`, `style.css` and the card pieces, `cards.js`; a Vite one gets `package.json`, `vite.config.js`, `src/main.js`, `src/style.css`, the card pieces and a manifest with a `build` field; a React tincture gets `package.json`, `tsconfig.json`, `vite.config.ts`, `src/App.tsx`, the card pieces, `src/cards.js`, and a manifest with a `build` field. A reagent gets `cyfr-manifest.json` and its crate: `src/Cargo.toml`, `src/src/lib.rs`, CYFR's WIT under `src/wit/deps/cyfr-host/`, and `src/wit/world.wit`, whose world exports one plain-named interface with one example function, `api#greet`:

```wit
package local:reagent;

world reagent {
    include cyfr:host/reagent@1.0.0;

    /// What this reagent does. Each function's doc comment is the
    /// description its callers read, and its types are the arguments a
    /// JSON caller sends.
    export api: interface {
        /// Greet `name`.
        greet: func(name: string) -> string;
    }
}
```

It runs once it is compiled, the last of the next steps `cyfr new` prints: `cyfr build compile r:local.my-api:0.1.0` builds it and registers what it built. Then `cyfr run r:local.my-api api#greet --args '{"name": "world"}'` answers `"Hello, world!"`.

Edit the files on the console's Files page, or at a terminal with the `file` tool, which reads and writes a file whole. To edit the source in your own editor, read it into a file of yours, change it there and write it back (`jq` puts it in the call):

```bash
SOURCE=entries/local/r/my-api/0.1.0/src/src/lib.rs
cyfr call file '{"action":"read","path":"'$SOURCE'"}' | jq -j .content > lib.rs
cyfr call file "$(jq -n --arg path $SOURCE --rawfile content lib.rs '{action: "write", $path, $content}')"
```

`{"action":"list","path":"entries/local/r/my-api/0.1.0"}` lists a folder. A key reads with the permission `storage_read` and writes with `storage_write`, which the preset **Build reagents and tinctures** gives. The sections below describe each file.

### Cargo.toml

Every reagent starts from this one `Cargo.toml`, which `cyfr new` writes:

```toml
[package]
name = "cyfr-reagent"
version = "0.1.0"
edition = "2021"

[lib]
crate-type = ["cdylib"]

[dependencies]
wit-bindgen = { version = "=0.64.0", default-features = false, features = ["macros", "realloc", "async", "std"] }
futures = "0.3.31"

[lints.cargo]
unused_dependencies = "allow"

[profile.release]
opt-level = "s"
lto = true
codegen-units = 1
strip = true
```

It names no world: `src/lib.rs` does, in `wit_bindgen::generate!`. wit-bindgen's `async` feature generates the Component Model's native async calls, and `futures` joins them. A crate may add dependencies of its own (`serde_json` for JSON, as the example of children below uses; the shipped http reagent adds `htmd` and `base64`), each pinned by its `Cargo.lock`. The builder uses a crate's own `Cargo.toml`, and this template only when the source carries none.

### The World

`src/wit/world.wit` says what your reagent exports, and includes `cyfr:host` for what it imports. Its doc comments are what a caller reads: every reagent version carries its WIT folder, `entry inspect` shows each function's comment as its description and the comments of the types and fields it takes and answers, never the interface's own, and registration refuses a folder whose exported types differ from the binary's. An optional parameter's default is your reagent's own, so say it in the comment.

```wit
package local:weather@0.1.0;

world reagent {
    include cyfr:host/reagent@1.0.0;

    /// Forecasts from the Example weather service.
    export api: interface {
        record forecast {
            city: string,
            high-c: f64,
            low-c: f64,
            summary: string,
        }

        /// Why a forecast was not given.
        variant failure {
            /// The service knows no such city.
            unknown-city,
            /// The service answered with a status outside 200 to 299.
            status(u16),
            /// CYFR refused or failed the request; the sentence says why.
            unreachable(string),
        }

        /// The forecast for a city, `days` ahead (1 when none is given).
        forecast: async func(city: string, days: option<u32>) -> result<forecast, failure>;

        /// A city's name as the service spells it.
        normalize: func(city: string) -> string;
    }
}
```

`cyfr:host` itself is `wit/host.wit` in this repository, and each crate keeps a copy under `src/wit/deps/cyfr-host/host.wit`; `cyfr new` and the builder write that copy. A world that includes it but calls no import imports nothing of it. A function may be `async func` or `func`: an `async func` may await CYFR's imports, a `func` only computes.

> **WIT-to-Rust naming**: kebab-case becomes snake_case (`high-c` → `high_c`, `read-text` → `read_text`), and a type becomes CamelCase (`unknown-city` → `UnknownCity`). An `async func` is an `async fn` in Rust.

### Minimal `lib.rs`

```rust
wit_bindgen::generate!({ path: "wit", world: "reagent", generate_all });

mod weather; // the service's calls, below

use exports::api::{Failure, Forecast, Guest};

struct Reagent;

impl Guest for Reagent {
    async fn forecast(city: String, days: Option<u32>) -> Result<Forecast, Failure> {
        weather::forecast(&city, days.unwrap_or(1)).await
    }

    fn normalize(city: String) -> String {
        city.trim().to_lowercase()
    }
}

export!(Reagent);
```

`wit_bindgen::generate!` reads `src/wit/` and its `deps/` at compile time and generates the world's bindings in place: nothing is generated into the source tree. `generate_all` generates the interfaces of `cyfr:host`, which the world includes from another package. CYFR's imports are `cyfr::host::{http, storage, secrets, events, ask, invoke, clock}`.

A function answers whatever its type says. Return a failure as your own `err` case, never as a panic: a panic is a trap, which CYFR records as the run's error with the trap's words.

### An HTTP call with an attached key

```rust
use cyfr::host::http::{self, Method, Request};
use cyfr::host::types::Error;
use exports::api::{Failure, Forecast};
use wit_bindgen::StreamResult;

pub async fn forecast(city: &str, days: u32) -> Result<Forecast, Failure> {
    let request = Request {
        method: Method::Get,
        url: format!("https://api.example.com/v1/forecast?city={city}&days={days}"),
        headers: vec![("accept".into(), "application/json".into())],
        body: Vec::new(),
        // The need whose key CYFR attaches; this reagent never holds it.
        connection: Some("api_key".into()),
    };
    let response = http::send(request).await.map_err(failure_of)?;
    if !(200..300).contains(&response.status) {
        return Err(Failure::Status(response.status));
    }
    let mut body = response.body;
    let bytes = read_to_end(&mut body, 1 << 20).await;
    drop(body);
    response.end.await.map_err(failure_of)?;
    read_forecast(&bytes?) // your reading of the service's JSON
}

/// The body to its end, or none past `cap` bytes.
async fn read_to_end(body: &mut wit_bindgen::StreamReader<u8>, cap: usize) -> Result<Vec<u8>, Failure> {
    let mut buf = Vec::with_capacity(64 * 1024);
    loop {
        let (result, read) = body.read(buf).await;
        buf = read;
        if buf.len() > cap {
            return Err(Failure::Unreachable("the answer is past 1 MiB".into()));
        }
        if !matches!(result, StreamResult::Complete(_)) {
            return Ok(buf);
        }
        buf.reserve(64 * 1024);
    }
}

fn failure_of(error: Error) -> Failure {
    Failure::Unreachable(match error {
        Error::Refused(r) | Error::Failed(r) => format!("{} ({})", r.message, r.kind),
        Error::Uncertain(operation) => format!("{operation}: its answer was lost"),
    })
}
```

### Running children at once

A reagent runs another as a child with `invoke::run`, which answers the child's result in its JSON form. Calls made together run together, and dropping a call stops its child:

```rust
use cyfr::host::invoke::{self, Child};
use futures::future::join_all;
use serde_json::json;

/// Each source's forecast for `city`, in the order of `SOURCES`.
async fn compare(city: &str) -> Vec<Result<String, String>> {
    const SOURCES: [&str; 2] = ["r:alice.weather", "r:bob.forecast"];
    let calls = SOURCES.iter().map(|reference| {
        invoke::run(Child {
            // As the manifest's `dependencies` names it.
            reference: (*reference).into(),
            function: "api#forecast".into(),
            args: json!({"city": city}).to_string(),
            need: None,
            connection: None,
        })
    });
    join_all(calls)
        .await
        .into_iter()
        // `Ok` is the child's result as JSON text, `{"ok": …}` or `{"err": …}`
        // for a `result`; `Err` is CYFR's: the child was refused, or its run broke.
        .map(|answer| answer.map_err(|error| format!("{error:?}")))
        .collect()
}
```

To take the first of several answers, race them with `futures::future::select`: the call it drops stops its child. A child runs under its own manifest, reached only through a dependency its parent declares, and each child and tool call holds a place in the root run's budget (`max_concurrent_tasks`) until it ends.

### Build

The recommended way to compile is `cyfr build compile`, which reads the source, compiles it, saves `reagent.wasm` and the crate's `wit/` folder, and registers the version, in one step; a published dependency the version names and this CYFR lacks is pulled by `cyfr pull`:

```bash
cyfr build compile r:local.my-api:0.1.0
```

A build answers `reagent.wasm`, at most its `Cargo.lock`, and the crate's `wit/**/*.wit` files; nothing else leaves the build. A reagent's first build resolves its crates and saves the `Cargo.lock` it wrote beside the source; every later build runs `--locked` against it, so a dependency the lock does not cover is refused with cargo's message. After adding or changing a dependency, compile once with `--resolve` (the `build` tool's `resolve: true`) to resolve afresh and keep the new lock:

```bash
cyfr build compile --resolve r:local.my-api:0.1.0
```

**Manual build**: `cargo build --release --target wasm32-wasip2` from the `src/` directory, then `cp target/wasm32-wasip2/release/*.wasm ../reagent.wasm`, copy `src/wit/` to `../wit/` and `cargo clean`; the version registers as its files land under `entries/`, as every change there does.

**Registration** checks the binary and its WIT together. `wasm-tools component wit` reads both; the binary decides which functions exist, and the folder's world whose exports have the binary's names must match it function by function. A version with no `wit/` folder, or one whose world does not describe the component, is refused (`wit_mismatch`); a folder wasm-tools cannot read is refused (`wit_invalid`); a component whose names do not read whole is refused (`reagent_unreadable`). The version's `wit/` is the build's output: a hand edit there is refused, so edit `src/wit/` and build again.

---

## Manifest (`cyfr-manifest.json`)

The manifest is the entry's machine-readable contract. Its kind comes from its blocks: a `tincture` block makes it a tincture, and a manifest without one is a reagent's. `needs` and `caps` are the reagent's ceiling: a run reaches what its version's manifest declares and nothing else, and at each guarded call within it the host asks the person ([Questions at a guarded call](#questions-at-a-guarded-call)). What the reagent exports is in its WIT, never in its manifest.

### Field Reference

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `name` | string | Yes | The entry's name — must match the directory it lives under |
| `version` | string | Yes | Semver version — must match the version directory |
| `publisher` | string | No | Publisher identifier — defaults to `"local"`; when present it must MATCH the directory the entry lives under (a disagreeing manifest is refused) |
| `description` | string | Yes | Human-readable summary |
| `needs` | object | If it uses credentials or runs another reagent | Named roles the person's vault entries serve, or reagents it runs (see below) |
| `caps` | object | If it reaches anything | The declared capability ask: egress, storage, tools, limits (see below) |
| `tincture` | object | Tinctures | Frontend config: `entry`, `icon`, `tagline`, `build`, `frame`, `streams`, `actions`, `media`. A manifest with this block is a tincture's |
| `examples` | object | Recommended | Copy-pasteable calls, keyed by canonical function name (see below) |
| `defaults` | object | Optional | Vendor-recommended defaults baked into the manifest (see below) |
| `dependencies` | object | If it runs other reagents | Static and dynamic dependency declarations |
| `embeds` | object[] | If it embeds libraries | The libraries composed into the reagent when it is built, at most 2, each exactly a `reference` (a reagent's, with its version) and the `digest` of its bytes (see below) |
| `license` | string | Optional | SPDX identifier for the entry's own code |
| `tags` | array | Optional | Free-form discovery tags shown in search |
| `category` | string | Optional | Registry category for browsing |
| `forked_from` | string | Optional | The reference this entry was forked from (`entry.fork` stamps it) |
| `agent` | object | Agents | An Aqua agent's declared shape: its `brain` (a reagent's reference at its name) and `model`; its tools, and the provider's own search as `native_search`, are in `caps.tools`. A manifest with this block and a `tincture` block is refused |
| `results` | object | Optional | The shape of what each function answers, keyed by its canonical name (at most 64), in the shape grammar: `string`, `number`, `integer`, `boolean`, `time`, `enum`, `list`, `object` and `json`, any of them `nullable`. `results[function]` describes the function's result in its JSON form, and a feed accepts only a result that matches. A feed's binding copies the shape when it is bound; it bounds no call and is not part of the release digest |
| `asks` | object[] | Optional | The actions the reagent asks its person about before doing them, each exactly a `name` (lowercase letters, digits and underscores, starting with a letter, at most 64 characters, once in the list) and a `title` that finishes the card's "… is trying to use <reagent> to …" and the page's "<reagent> wants to …" (Unicode letters, digits, spaces and hyphens, not blank, at most 80 characters); at most 16. Valid on a reagent only, even when empty. The reagent's page shows them as what the developer says the reagent asks before doing: nothing checks that it does |

Every key is in this table, and an unknown key is refused where the manifest is registered or published.

### `needs` Section

Named roles the reagent's calls use **vault entries** for. Two vocabularies meet only on the person's card: the developer names *roles* (`api_key`, `google`, `source`, `dest`), the person names *credentials*, and the person's answer picks the entry a role uses — a reagent never writes or learns a vault entry name.

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| (key) | string | Yes | The need name — the role a credential line names (`credential <need> <host>`, `secret <need>`). Lowercase, matching `^[a-z][a-z0-9_-]{0,31}$` |
| `type` | string | Yes | `kind:qualifier` — kind is a credential kind (`api_key`, `oauth`, `bundle`) or `reagent` for a need that names a reagent the reagent runs |
| `reason` | string | Yes | Prose the person sees beside your need's name |
| `fields` | string[] | No | The names your reagent reads the credential under: exactly one for an attached API key or bundle, which CYFR attaches; for a disclosed need, the names your binary passes to `cyfr:host/secrets.get`. An entry serves the need when it holds every one of these names, or when the need reads one field and the entry holds one, which is read under the need's name |
| `scopes` | string[] | OAuth only | OAuth scopes the entry must hold, exactly these. Only valid on `oauth:*` types |
| `required` | bool | No | Default `true`. A need is asked for only at a call that uses it |
| `attach` | object | No | How CYFR attaches the value: `in` (`header` or `query`), `name`, and `template` with `{value}` exactly once. An OAuth rule without a template uses `Authorization: Bearer {value}` |
| `hosts` | string[] | Credential needs | The hosts the credential is sent to, exact or `*.` plus a hostname, within `caps.egress.domains`. Required on an `api_key`, `oauth` or `bundle` need. They decide which vault entries a card offers for the need: an entry of its kind whose destination covers every host (and every path the need declares), whatever its name; its provider label only ranks it, but decides for an OAuth need and a `secret` line. They also prefill a new entry's destination |
| `paths` | string[] | No | Destination path prefixes beginning with `/`. An entry is offered when each falls under one of its paths; they also prefill a new entry's destination |
| `disclose` | bool | No | Default `false`; `true` asks to read the material as well. A need without `attach` is disclose-only and takes a disclosed entry alone |

```json
"needs": {
  "api_key": {
    "type": "api_key:openai.com",
    "reason": "to call the OpenAI API with your key",
    "fields": ["OPENAI_API_KEY"],
    "attach": {"in": "header", "name": "Authorization", "template": "Bearer {value}"},
    "hosts": ["api.openai.com"],
    "required": true
  }
}
```

An OAuth need declares the provider, its scopes and the hosts the token is sent to (`"type": "oauth:google"`, `"scopes": [...]`, `"hosts": [...]`, no `fields`) — provider endpoints live on the person's vault entry, and OAuth client credentials are the administrator's. See [Needs & the Vault](#needs--the-vault).

### `caps` Section

The run's ceiling, under the platform's: a run reaches what `caps` declares and nothing beyond it, and within it the host asks the person before each request to a host, each storage act and each credential it uses ([Questions at a guarded call](#questions-at-a-guarded-call)). Declaring more here widens what the person may be *asked*, never what a run *gets* unasked.

| Field | Type | Description |
|-------|------|-------------|
| `egress.domains` | string[] | Domains reachable via HTTP — exact (`"api.stripe.com"`) or wildcard (`"*.stripe.com"`) |
| `egress.methods` | string[] | HTTP methods (e.g. `["GET", "POST"]`) |
| `egress.schemes` | string[] | URL schemes. Omitted = `["https"]` |
| `egress.private_ips` | string[] | Private IPs/CIDRs to reach (SSRF exception; `169.254.0.0/16` always blocked) |
| `storage.paths` | string[] | Storage paths for `cyfr:host/storage`. `"data/"` is the athanor's open space, which every reagent that declares it shares, so keep to a folder named for yours (`"data/my-reagent/"`); `"entries/"` reaches the athanor's real entry trees (a write edits a file of an existing version directory in place, in its current revision, against the storage cap; a version directory is made by scaffold, pull, fork or publish, never by a write) — declare it only when the reagent genuinely manages entries. Writes land only under `local/`: pulled publishers are fork-to-modify, refused at the boundary. A `local/` write is code-mutation power — a rewrite re-registers on the next scan and runs at the same version |
| `storage.actions` | string[] | Storage actions (`read`, `write`, `append`, `list`, `delete`, `exists`) |
| `tools` | string[] | Catalog tool patterns a reagent calls through `cyfr:host/invoke.tool`: `"*"`, exact (`"execution.run"`), or prefix glob (`"entry.*"`). `feed.bind`, `feed.remove`, `layout.arrange`, `layout.edit`, `schedule.create` and `schedule.update` are an agent's alone, by exact name: a reagent's manifest naming one is refused, and no pattern reaches them |
| `limits.timeout` | string | A duration like `"30s"`, `"3m"` |
| `limits.max_memory_bytes`, `.max_request_size`, `.max_response_size`, `.max_concurrent_tasks` | int | Positive integers |
| `limits.rate_limit` | object | `{"requests": N, "window": "1m"}` |

```json
"caps": {
  "egress": { "domains": ["api.openai.com"], "methods": ["GET", "POST"] },
  "limits": { "timeout": "3m", "rate_limit": { "requests": 100, "window": "1m" } }
}
```

Everything is optional and the vocabulary is closed — unknown keys are rejected at registration. Limits hold under the platform ceiling, which clamps each. See [Capability Reference](#capability-reference) for semantics.

### `examples` Section

Copy-pasteable calls, keyed by a function's canonical name, at most 16 for each function. Each is an object with its `args` as the function's arguments in their JSON form, a `name`, and optionally a `description`:

```json
"examples": {
  "api#forecast": [
    { "name": "Tomorrow in Lisbon", "args": { "city": "Lisbon" } },
    { "name": "Three days ahead", "description": "days counts from today", "args": { "city": "Lisbon", "days": 3 } }
  ]
}
```

### `defaults` Section

Vendor-recommended default values baked into the manifest. Code reads these at runtime. Useful for API base URLs, protocol versions, or other configuration that most users shouldn't need to change.

```json
"defaults": {
  "base_url": "https://api.openai.com"
}
```

### `dependencies` Section

`dependencies.static[]` — the reagents this one runs, known at build time:

| Field | Type | Required | Description |
|-------|------|----------|-------------|
| `ref` | string | Yes | The reagent's reference: `r:publisher.name` (versionless, preferred — resolves to the newest) or `r:publisher.name:version` (pinned — for CI and reproducibility) |
| `optional` | bool | No | Default `false`. If `true`, pull warns but doesn't fail |
| `reason` | string | No | Why this dependency is needed |

Behavior: `cyfr pull` fetches missing published dependencies. `cyfr run` blocks if required dependencies are missing. `dependencies.dynamic` names no dependency: a reagent it names is never pulled, and a call to it is refused. A reagent runs a child by the reference its `dependencies.static` names, through the edge its manifest declares to it.

**Versioning guidance:**

- **Unpinned references** (`r:ns.name`) are the default. They resolve to the newest version, and the person's answers carry over across upgrades.
- **Pinned references** (`r:ns.name:version`) are opt-in for reproducibility — use them in CI pipelines, audits, or when a specific compatible version is required.
- A pinned reference fetches that exact version; an unpinned one resolves to the newest at pull or registration.

### `embeds` Section

A reagent may build up to two libraries into itself: reagents of your own athanor that it calls through their typed interfaces, composed into its one file when it is built, so it runs with no child run, no edge and no call through CYFR. `embeds` pins each one by reference and digest:

```json
"embeds": [
  {"reference": "r:local.indicators:0.1.0", "digest": "sha256:716b…"},
  {"reference": "r:local.stats:0.1.0", "digest": "sha256:d6ac…"}
]
```

**What may be embedded.** A library is a reagent that asks for nothing: its manifest, when it has one, declares no `needs`, `caps`, `asks`, static `dependencies` or `embeds`, and everything it imports is WASI 0.2 (`wasi:…@0.2.N`), nothing of `cyfr:host`. Its calls become your reagent's own, under your reagent's manifest, so a library that asked for something would hold it through you. `cyfr list --embeddable` and `cyfr search <words> --embeddable` (the entry tool's `embeddable` filter) list the reagents of your athanor that may be embedded, each by its reference, and `cyfr inspect <reference>` prints a library's digest, the one `embeds` pins, on its `digest` line.

**How it is built.** `cyfr build compile` reads `embeds`, finds each library in your own athanor's Compendium, checks that its bytes are the digest pinned and that it may be embedded, and sends its bytes and its own package's WIT, the `.wit` files at the top of its `wit/` folder, to the builder with your sources. The builder lays each library's WIT at `wit/deps/embeds-1/`, `wit/deps/embeds-2/` in the order `embeds` names them, builds your crate, and composes the libraries into it (`wac plug`). Your world imports each library's interface by its own package name, and `generate_all` generates its bindings:

```wit
package local:averages;

world reagent {
    import test:indicators/api@0.1.0;
    import test:stats/api@0.1.0;
    export api;
}
```

```rust
wit_bindgen::generate!({ path: "wit", world: "reagent", generate_all });

let averaged = test::indicators::api::ema(&series, 10);
```

The library's interface is gone from the outside of the built file: callers see your reagent's exports alone. A library's fix reaches your reagent when you rebuild it with the new digest pinned.

**Limits.**

- At most two libraries. A run holds one memory for your reagent and one for each library, under one total: the declared `max_memory_bytes` bounds all of them together, as it bounds one memory alone (see [Limits](#limits-capslimits)).
- The sources and the libraries are the build's inputs together, at most 1,048,576 bytes (1 MiB): your sources, and each library's bytes and its WIT together. A library of a few tens of KiB leaves room; a large one may not (the shipped http reagent alone is 762 KiB).
- A library's package is sent as at most 64 WIT files. The build refuses a library with more before anything is sent: write its package in fewer files.
- A library's own package is sent alone, without the packages under its `wit/deps/`. Your crate's WIT resolves against `cyfr:host`, which the build lays at `wit/deps/cyfr-host/` when your sources hold no such folder, and against your own `wit/deps/`, so every other package a library's WIT names must be in your `wit/deps/`, at the version it names. A library whose interface uses `wasi:clocks/wall-clock@0.2.0` needs the `wasi:clocks@0.2.0` package in your `wit/deps/` (at `wit/deps/clocks/`, say); without it the build fails naming the package: `package 'wasi:clocks@0.2.0' not found`.

**What registration proves.** Every time the reagent is registered, a rebuild at the same version included, the registry finds each pinned library among the components nested in its file by its digest, and checks that each imports only WASI 0.2; the count of libraries the run may hold memories for is the number of pins, all found, read from the same row as the bytes they were found in. A reagent pulled already composed carries only what its bytes prove: the libraries' own manifests, and the athanor they came from, are checked when it is built, not when it is pulled.

**What you may read.**

| When | Sentence |
|---|---|
| a pin that does not read as a reference | `The manifest is refused: embeds pins "indicators", which is no valid reference: an embeds reference is a reagent's with its version, as r:publisher.name:1.0.0.` |
| a pin whose name is not valid | `The manifest is refused: embeds pins "r:local.BAD:1.0.0", which is no valid reference: name must be lowercase alphanumeric with hyphens, cannot start/end with hyphen.` |
| a pin whose publisher is not valid | `The manifest is refused: embeds pins "r:Alice.indicators:0.1.0", which is no valid reference: its publisher must be a personal name such as alice, or a domain such as stripe.com.` |
| a pin of your reagent itself, here or under the name a push publishes it as | `The manifest is refused: embeds pins "r:local.averages:0.1.0", which is this reagent itself; a reagent embeds other reagents, never itself.` |
| a third library | `The manifest is refused: embeds names 3 libraries; a reagent embeds at most 2, so name 2 or fewer.` |
| a library not in your athanor's Compendium (another person's included) | `embeds pins r:local.indicators:0.1.0, which is not in this athanor's Compendium.` |
| a digest that is not the library's | `embeds pins r:local.indicators:0.1.0 at sha256:…, and this athanor's r:local.indicators:0.1.0 is sha256:…; pin the digest it holds, or the version that has the bytes you want.` |
| a library that asks for something | `r:local.indicators:0.1.0 cannot be embedded: it declares needs, and an embedded library asks for nothing.` |
| a library whose stored imports cannot be read | `r:local.indicators:0.1.0 cannot be embedded: its imports could not be read; register it again.` |
| a library that imports beyond WASI 0.2 | `r:local.indicators:0.1.0 cannot be embedded: it imports cyfr:host/http@1.0.0, and an embedded library imports nothing beyond WASI 0.2.` |
| the inputs past their bound | `The sources (… bytes) and the libraries r:local.indicators:0.1.0 (… bytes of WASM and WIT) come to … bytes, and a build reads at most 1048576 bytes (1 MiB) of sources and libraries together; embed a smaller library or fewer, or make the sources smaller.` |
| a library of more than 64 WIT files | `r:local.indicators:0.1.0 has 65 WIT files at the top of its wit/ folder, and a build sends at most 64 of one library; put its package in 64 files or fewer.` |
| a registered file that does not hold a pin | `The reagent does not hold r:local.indicators:0.1.0 at sha256:…, which its embeds pins; build it with the libraries embeds names.` |
| a run of a file holding more memories than its libraries allow | `The reagent r:local.averages:0.1.0 holds 3 memories, and the 1 library CYFR verified in it allows at most 2.` |
| a run of a file that instantiates a module it imports | `The reagent r:local.averages:0.1.0 instantiates a module it imports, so the memories it would hold cannot be counted before it runs; build it with every module it instantiates inside it.` |

### `results` Section

`results` declares the shape of what a function answers, so a canvas can read it through a feed. Each key is a canonical function name; each value is a shape, `{"type": …}` with that type's keys and, on any type, `nullable: true` to admit `null` there:

```json
"results": {
  "api#quote": {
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

Shapes nest at most 8 deep, and a manifest whose `results` does not hold this grammar is refused where it is registered or published. A function that returns a `result` answers `{"ok": …}` or `{"err": …}` in its JSON form, so its shape describes that object.

**Binding a feed.** A reagent never binds a feed, and no manifest declares one: `feed.bind`, `feed.remove`, `layout.arrange`, `layout.edit`, `schedule.create` and `schedule.update` are an agent's alone, named exactly in its `caps.tools`, a reagent's manifest naming one is refused, and no pattern (`*`, `feed.*`, `layout.*`, `schedule.*`) reaches them. A feed is bound with the `feed` tool's `bind` (see the [Integration Guide](integration-guide.md)), by the person or by the assistant. It names an installed reagent, one of its functions, fixed arguments, an interval and labelled actions. Binding pins the installed version and copies its `results[function]` into the binding, and a function that declares no shape cannot be bound; the binding keeps that copy, so a changed `results` reaches a feed only when it is bound again. Each fire runs the function as the feed's creator with the fixed arguments, and its questions go to them. Its result, as the run answered it, is held to the copied shape and to 64 KiB of JSON; a result that does not fit, or a run that failed, changes nothing. An accepted result is what a canvas that declares the feed by name reads.

### Example Manifest

```json
{
  "name": "weather",
  "version": "0.1.0",
  "publisher": "local",
  "description": "Forecasts from the Example weather service",
  "needs": {
    "api_key": {
      "type": "api_key:example.com",
      "reason": "to call the Example weather service with your key",
      "fields": ["EXAMPLE_API_KEY"],
      "attach": {"in": "header", "name": "Authorization", "template": "Bearer {value}"},
      "hosts": ["api.example.com"],
      "required": true
    }
  },
  "caps": {
    "egress": {
      "domains": ["api.example.com"],
      "methods": ["GET"]
    },
    "limits": { "timeout": "1m" }
  },
  "examples": {
    "api#forecast": [
      { "name": "Tomorrow in Lisbon", "args": { "city": "Lisbon" } }
    ]
  }
}
```

A reagent that runs others names them and the tools it calls:

```json
{
  "name": "compare-weather",
  "version": "0.1.0",
  "publisher": "local",
  "description": "Two services' forecasts side by side",
  "caps": {
    "tools": ["entry.search", "entry.inspect"],
    "limits": { "timeout": "3m", "max_concurrent_tasks": 5 }
  },
  "dependencies": {
    "static": [
      { "ref": "r:alice.weather", "reason": "the first forecast" },
      { "ref": "r:bob.forecast", "reason": "the second forecast" }
    ]
  }
}
```

A reagent that only computes needs `name`, `version`, `publisher` and `description`, and nothing else.

---

## Host Functions

Every function of `cyfr:host` is async, and every one but `ask` answers `result<T, error>`, where `error` (`cyfr:host/types`) is CYFR's account of a call that did not succeed:

```wit
record refusal {
    kind: string,
    message: string,
    remediation: option<json>,
}

variant error {
    /// Refused before anything was done.
    refused(refusal),
    /// Done or begun, and failed: an upstream's answer, a timeout, a bound.
    failed(refusal),
    /// It may have had its effect; CYFR's answer was lost.
    uncertain(string),
}
```

`kind` is a name from the tables below, `message` a sentence for a person, and `remediation`, where CYFR knows one, what would let the call succeed. `uncertain` names the operation that was asked; read before repeating anything it may have done. Every refusal CYFR makes is decided under the run's manifest, while the run still holds its slot.

The runner refuses some calls itself, before CYFR is asked:

| `kind` | Cause |
|--------|-------|
| `posts_in_flight` | The run already has 16 calls in flight, or 4 HTTP requests |
| `host_budget` | The room the call's answer needs will not come while the run's calls in flight hold theirs (see [The run's host budget](#the-runs-host-budget)) |
| `request_too_large` | The call's arguments are past what the run's `max_request_size`, or one host call, allows |
| `invalid_request` | The call's arguments do not read |

### `cyfr:host/http` — `send`

```wit
record request {
    method: method,
    url: string,
    headers: list<tuple<string, string>>,
    body: list<u8>,
    connection: option<string>,
}

record response {
    status: u16,
    headers: list<tuple<string, string>>,
    body: stream<u8>,
    end: future<result<_, error>>,
}

send: async func(request: request) -> result<response, error>;
```

`send` answers once the response's head arrives; the body is a `stream<u8>` the reagent reads as it arrives, and `end` says how it ended: whole, or why not. Dropping the body ends the reagent's reading; the request may still drain, and it keeps its place among the run's four requests until it ends. Headers are name and value pairs, in order, and a name may repeat. A body is bytes: send base64 or multipart by building those bytes yourself.

Host enforces: the manifest's domains, methods and schemes, rate limits, SSRF prevention, private IP blocking, size limits; then it asks the request's line, `http <host>` (or `credential <need> <host>` for a request naming a `connection`), unless an answer of the person's covers it, and a no reaches the reagent as `line_denied`.

The engine resolves no name: CYFR resolves each request's host and pins the address it connects to under the run's manifest, deciding every request again as it is sent, and a pin it refuses reaches the reagent as `domain_blocked` (a host outside the manifest's domains, refused before it is resolved), `private_ip_blocked` (a metadata address, or a private one the manifest does not declare) or `redirect_credentials`, each as `refused`; a host that resolves to nothing fails as `dns_error`, the network's failure. The host follows no redirect: a `3xx` answer is the reagent's, and its next request to the `location` is the redirect's next hop, pinned from the request it came from; a run keeps its latest 8 redirects. A hop to another scheme or host is refused as `redirect_credentials`, since it would carry the request's credentials to another origin, and the engine never sends `Authorization` or `Cookie` across origins.

`connection` optionally names a need the reagent's manifest declares
with an `attach` rule; any other name is refused `connection_not_granted`.
The host asks the request's `credential <need> <host>` line, whose answer
picks the entry ([Questions at a guarded call](#questions-at-a-guarded-call)),
performs the request itself, attaches the entry's value within its
destination and the manifest's egress, follows no redirect and masks the
value from the answer. An attached request carries no credential
header of its own. Without `connection`, the request is an ordinary pinned
fetch with the headers the reagent supplied, which may carry a value built
from a credential disclosed to it. Either way the host sets the
headers that frame or route the request: one that the request sets
(`Host`, `Content-Length`, `Transfer-Encoding`, `Connection`, `Expect`,
`Forwarded`, `Via`, any `X-Forwarded-*`, `X-Real-IP`, `True-Client-IP` and
the other method or target overrides) is refused as `invalid_request`,
naming it, and the request goes to the pinned host with that host and port
as its `Host`.

**Refusal kinds:** `invalid_request|credential_header_refused|domain_blocked|method_blocked|scheme_blocked|rate_limited|timeout|private_ip_blocked|dns_error|redirect_credentials|request_too_large|response_too_large|request_failed|http_error|line_denied`

| `kind` | Cause |
|--------|-------|
| `invalid_request` | The request is malformed, or sets a header the host sets |
| `credential_header_refused` | A request naming a `connection` carries a credential header of its own |
| `domain_blocked`, `method_blocked`, `scheme_blocked` | The host, method or scheme is outside the manifest's `caps.egress` |
| `private_ip_blocked` | A metadata address, or a private one the manifest does not declare |
| `dns_error` | Failed: the host resolves to nothing. Refused: the host's pinned address could not be taken or kept |
| `redirect_credentials` | A redirect's next hop goes to another scheme or host |
| `rate_limited` | Past the manifest's `rate_limit` |
| `timeout` | No answer, or no more of it, within the run's time |
| `request_too_large`, `response_too_large` | Past `max_request_size`, or past `max_response_size` |
| `request_failed` | The request could not be sent: refused, TLS, the run's relay full |
| `http_error` | A transport failure after the request was sent, or CYFR's own failure of an attached request's upstream |
| `line_denied` | The person answered no to the request's line |

**Reading a stream.** A body read with a timer beside it is how the shipped model reagents batch the deltas they stream: one read stays pending across a flush, since a dropped read may already have taken bytes, and a `clock.sleep` ends a batch held through a quiet interval. A stream read is not `Unpin`, so box the pending read to keep it across turns of the loop:

```rust
use std::future::Future;
use std::pin::{pin, Pin};
use futures::future::{select, Either};
use wit_bindgen::StreamReader;

// One pending read that owns the body and gives it back with what it read.
fn next_read(mut body: StreamReader<u8>) -> Pin<Box<impl Future<Output = (StreamReader<u8>, Vec<u8>)>>> {
    Box::pin(async move {
        let (_, chunk) = body.read(Vec::with_capacity(65_536)).await;
        (body, chunk)
    })
}

let mut pending = next_read(response.body);
loop {
    let (body, chunk) = match batch.due_in() {      // Some(ms) while a batch is held
        None => (&mut pending).await,
        Some(ms) => match select(&mut pending, pin!(clock::sleep(ms))).await {
            Either::Left((read, _)) => read,
            Either::Right(_) => { batch.flush().await; continue } // the same read stays pending
        },
    };
    if chunk.is_empty() { break }
    batch.feed(&chunk).await;
    pending = next_read(body);
}
batch.flush().await;
let ended = response.end.await;                     // how the body ended
```

### `cyfr:host/storage` — files

```wit
read: async func(path: string) -> result<list<u8>, error>;
write: async func(path: string, contents: list<u8>) -> result<u64, error>;
append: async func(path: string, contents: list<u8>) -> result<u64, error>;
%list: async func(prefix: string) -> result<list<string>, error>;
delete: async func(path: string) -> result<bool, error>;
exists: async func(path: string) -> result<bool, error>;
```

`write` and `append` answer the bytes written; `list` the paths directly under `prefix`; `delete` whether there was a file to delete. A directory's path ends in `/`. Host enforces: the manifest's storage paths and actions, path safety (canonical paths only: no empty, `.` or `..` segment), scoped to `data/` or `entries/`; then it asks the act's line, `storage <act> <declared path>`, unless an answer of the person's covers it.

| `kind` | What it means |
|---|---|
| `storage_path_denied` | The path is outside the declared paths, or not a path at all; or a write names a version directory that does not exist yet: "Nothing is here to write into yet: an entry is created by scaffold, pull, fork or publish, and a role, the soul or a scroll by writing its own file first" |
| `action_denied` | The action is not one this reagent's manifest declares |
| `line_denied` | The person answered no to the act's line |
| `request_too_large` / `response_too_large` | The request, or what a read would answer, is past the reagent's size limits |
| `storage_quota_exceeded` | The athanor's storage cap would be passed |
| `storage_unavailable` | The scope's or the athanor's storage usage could not be read, so the write was refused; asking again later is safe |
| `not_found` | Nothing is at the path |
| `storage_conflict` | The write met concurrent writers to the same path and gave up; nothing was written, and asking again is safe |
| `storage_error` | The store could not be reached, or the run no longer holds its slot |

**Every `refused` and `failed` answer wrote nothing.** A `write`, `append` or `delete` that answers either left the path exactly as it was, so a reagent may retry it or give up without checking.

`uncertain` is the one answer that says nothing about the store: the write was sent and its outcome was never learned — the connection failed once the request may have arrived, the store could not say what it did, or the run stopped holding its slot while the write was in flight. **Read the path back before writing it again.** A blind retry of an `append` after `uncertain` can write the bytes twice; a `write` is safe to repeat only because it replaces the object whole.

`storage_conflict` is the opposite and needs no check: it is a definite loss to another writer, nothing was written, and the same call made again is the ordinary way to resolve it.

> For text, lines, edits, globbing, searching and a tree, run the shipped files reagent (`r:local.files`) as a child, or call it from an agent.

### `cyfr:host/secrets` — `get` and `token`

```wit
get: async func(name: string) -> result<string, error>;
token: async func(provider: string) -> result<string, error>;
```

`get` answers a field of a credential the reagent reads itself. `name` is a field of a need the manifest declares without an `attach` rule, or with `disclose: true`, the first by name of the needs holding it that the reagent reads itself: a field no declared need holds is refused `secret_denied`, and one whose every need CYFR only attaches `disclosure_refused`, each recorded first. Every `get` asks its line, `secret <need>`, unless an answer of the person's covers it; the answer picks the entry, which must disclose its value and hold the field (by its own name, or the entry's one field for a need of one), and a no is `line_denied`. The host adds the value to the run's masked set and marks the run as holding a credential before it answers.

`token` answers a current OAuth access token for `provider`, from the first need by name of type `oauth:<provider>` that the reagent reads itself (no `attach` rule, or `disclose: true`): a provider no need declares is refused `oauth_error`, and one whose every need CYFR only attaches `disclosure_refused`, recorded first. It asks the line `credential <need> <provider>`, and the entry the answer picks must disclose its value, be labelled with that provider and hold exactly the need's scopes. The host manages client credentials, token exchange and refresh; the reagent receives only the short-lived token, masked in output. An attach-only entry instead serves a request naming its need as `connection`, and the reagent receives no token. An entry whose OAuth authorization lapsed is refused as `authorization_required` (the person re-authorizes it from the Vault page).

**Requirements**: a manifest need of type `oauth:<provider>` with the required `scopes`, and a disclosed OAuth vault entry of that provider holding them.

```rust
let token = cyfr::host::secrets::token("google".into()).await?;
// Use the token in an Authorization header
```

### `cyfr:host/events` — `emit`

```wit
emit: async func(event: json) -> result<_, error>;
```

Push one event, a JSON object, to the run's event stream, in call order — what a caller subscribed to the run sees as it happens. CYFR checks its size against the reagent's `max_request_size` and the run's emit budget (3000 a minute, shared by every run under its root), masks every credential the run was handed out of it, and numbers it. Success carries nothing: not the event's number on the stream, and not whether masking held part of it back. A refused event never stops the run. An event is never sent twice: a lost answer is `uncertain`, and the event is then on the stream once or not at all.

The terminal lifecycle events (`execution.completed`, `execution.failed`, `execution.cancelled`, `execution.lapsed`, `execution.result_lost`) are CYFR's — don't emit these yourself. The model reagents emit the stream events of [`model:chat`](#the-model-reagents-modelchat).

### `cyfr:host/ask` — asking before an action

A reagent can ask its person before it does something it cannot undo, such as dropping a table, and wait for the answer. CYFR draws the question as a card above whatever the person has open. Its heading is one sentence of CYFR's around two names and your words:

> *aqua* is trying to use **supabase** to delete a table and it will drop the table users in the project acme.

CYFR writes who started the run by its short name in italics ("You are", "*aqua* is", "*my-board* is"), "trying to use", your reagent's name in bold, "to", "and it will" and the full stop; your action's title and this run's summary fill the rest, drawn apart from CYFR's words in a colour of their own, as plain text: CYFR reads no markup in them. Under the sentence, beside a countdown of how long the card still waits, *Details* opens to your operation in a block of its own, then who started it and your reagent by their full names with their publishers, and the time the card waits until. Asked "Allow this?", the person answers for whoever started the run, *This time only*, *For the next* so many *minutes* or *Always*, or *Don't allow*, which is no this once. An *Always*, or the minutes while they last, stands as a permission for that action, listed on your reagent's page, where the person can also answer before any card has appeared.

**You write the prompt.** Which actions your reagent has, what each is called, when it asks and what its summary and operation say are yours to define: CYFR adds only the frame. Everything below is about writing those words well.

The interface, in `cyfr:host`:

```wit
/// Ask a person before an action that cannot be undone, and wait for the
/// answer. Only `allowed` lets the action go ahead. An ask has no
/// `error`: an ask CYFR could not make or record, or whose answer was
/// lost, is `none(unavailable)`. In a run nobody watches, an ask no
/// permission covers ends the run, its question left for the person.
interface ask {
    record request {
        /// A name the reagent's manifest declares under `asks`.
        action: string,
        /// One line, at most 200 characters, that finishes the person's
        /// card after "and it will", lower-case and with no full stop of
        /// its own: "drop the table users in the project acme". A control
        /// or format character refuses the request.
        summary: string,
        /// The exact operation, shown whole. Line breaks and tabs are
        /// kept; any other control or format character refuses it.
        operation: string,
    }

    enum unanswered {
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

    ask: async func(request: request) -> answer;
}
```

**Which actions to declare.** Anything your reagent cannot undo. Name an action for what happens to the person's things ("delete a table"), not for the call that does it. A card interrupts the person, so ask about what matters, and nothing else. Declare each one in your manifest's [`asks`](#field-reference):

```json
"asks": [
  { "name": "delete_table", "title": "delete a table" },
  { "name": "delete_rows",  "title": "delete rows from a table" }
]
```

`name` is the action's stable name; `title` finishes "… is trying to use <your reagent> to …" on the card and "<your reagent> wants to …" on your reagent's page, so it is a lower-case phrase that starts with a verb ("delete a table"). It is published with the version: it cannot change under it. Your reagent's page lists these as what you, the developer, say the reagent asks before doing.

**How to write the words.** The `summary` finishes the card's sentence after "and it will": a lower-case phrase that starts with a verb and names the thing and where it is, with no full stop of its own (the card adds one), in one line of at most 200 characters: "drop the table users in the project acme". CYFR shows it as you wrote it and rewrites nothing, so read the whole sentence aloud: "You are trying to use supabase to delete a table and it will drop the table users in the project acme." The `operation` is the exact statement or request, whole; it keeps its line breaks and tabs. Both are written at run time, and neither ever carries a secret: CYFR masks only the credentials it dispensed to the run (the card says when it did), not anything else you put there. A control or format character (a direction override, a zero-width character) in either refuses the request, `none(invalid)`.

**How to tell which action an operation is.** From what your reagent alone can read: the SQL statement, the method and endpoint, an argument. When it cannot tell, ask under the harsher action.

**When to ask.** Before any side effect of that operation. One answer is for one operation: ask again for the next one. A batch of one action asks once, with the whole batch as its operation, since every card interrupts the person. A batch that mixes actions is split into operations that are each described and asked, or declined. When the reagent still cannot tell what an operation is, it declines it.

**What to do with the answer.** Only `allowed` lets the action go ahead. On `denied`, do nothing and say so in your result. The same on `none`: `invalid` means the request or its action is wrong (an action your manifest does not declare, a summary of two lines), and `unavailable` that CYFR could not ask or record just now, so the operation may be tried later. Your reagent is not told whether the person or a permission answered, or for how long, so its result never says "you approved".

**The clock.** `ask` waits until it is answered, and the run's timeout keeps running while the person reads: there is no separate question clock, and the card shows when the run's time ends. A reagent that asks declares a timeout long enough for a person to answer (`caps.limits.timeout`), up to the thirty-minute ceiling. When the run is stopped, the question ends with it and the card goes. When the run's time ends, the card stays: it takes *always* or *no* for the runs after it, and starts nothing again. The run left at its question closes failed, saying that the call it waited on was not done. One that had made a web request, reached for a child or a tool, or was started by another reagent may close `uncertain` instead: CYFR cannot say all it did.

**Answers that stand.** The person may let an answer stand, for a time or always, for any caller or only the one that started this run. Your reagent is not told whether one stands: it asks every time, and a permission that covers the ask answers it with no card.

**A run nobody watches** (started by a key, a schedule or a webhook) is answered by a permission of the person it asks when one covers the action. When none does, the run ends there, failed, and its card stays for that person, who may still allow it always or say no. The card says the attempt ended at the question, guessing no reason and promising no next run, since a schedule that fires once has none. An always lets matching calls through from now on, if any come; a no holds for this run only, so a later run asks again. A webhook's run asks the webhook's creator.

**Asking fast.** A run's asks are paced: past sixty a minute under one root, an ask waits its turn. Your reagent only sees a slower answer, so one that asks in a tight loop only slows itself.

**How to try it.** From your reagent's page, as a person: run it and the card appears. A run started with a key is one nobody watches, and a key cannot set a permission.

**Versions.** A new version that keeps an action's name and title keeps the person's answers. A reworded title makes every allow ask again, while a deny stays; a renamed action loses its answers. When the person uninstalls the reagent's last installed version, its answers go with it: installed again, it asks again. A reagent that only stops registering, its manifest or folder deleted or its unit pruned, keeps them, so the same reagent back is covered again.

**Who can ask.** Any reagent that declares the action under `asks`.

**What CYFR does not do.** It cannot see inside your reagent: it does not check that it asks, or that the words it shows match what it does. A permission adds no reach; the manifest still bounds everything the reagent can do. For a hard "never", narrow the reagent's `caps`.

**A worked example.** The test reagent CYFR runs its own checks with (`tests/wasm/question_probe`). It reads a statement only when it is exactly one of two shapes, each one action, asks under that action, and runs the statement only when it is allowed; any other statement, two joined into one among them, it declines without asking.

```wit
package test:question-probe@0.1.0;

/// The question probe: a reagent that asks its person before each
/// statement it is handed (`cyfr:host/ask`), and reports each answer.
world reagent {
    include cyfr:host/reagent@1.0.0;

    export api: interface {
        /// What became of one statement.
        enum outcome {
            /// Not one of the two shapes the probe reads: nobody was asked.
            declined,
            /// Allowed, by the person or by a permission of theirs: the
            /// statement counts as run.
            allowed,
            /// Denied, by the person or by a permission of theirs.
            denied,
            /// Nobody can be asked for the run, and no permission covers it.
            unattended,
            /// The action is not declared, or the request is malformed.
            invalid,
            /// CYFR could not ask or record just now.
            unavailable,
        }

        /// One statement and what became of it.
        record asked {
            statement: string,
            answer: outcome,
        }

        /// Ask about each statement on its own, in order, and run each
        /// one allowed.
        run: async func(statements: list<string>) -> list<asked>;
    }
}
```

```rust
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// question-probe: a reagent that asks its person before each statement it
// is handed (`cyfr:host/ask`), and runs a statement only when the answer
// is `allowed`. Its manifest declares the actions it asks about under
// `asks`; which action a statement is, and the words the person reads, are
// this reagent's own. It reads a statement only when it is exactly one of
// two shapes, each one action, and declines anything else without asking.
// It does nothing outside itself: a statement allowed is counted as done.
// CYFR's tests run it, and the reagent guide shows it as the worked
// example of asking.

wit_bindgen::generate!({ path: "wit", world: "reagent", generate_all });

use cyfr::host::ask::{ask, Answer, Request, Unanswered};
use exports::api::{Asked, Guest, Outcome};

struct Component;

impl Guest for Component {
    // Each statement is read, asked about on its own and run, in order.
    async fn run(statements: Vec<String>) -> Vec<Asked> {
        let mut results = Vec::with_capacity(statements.len());
        for statement in statements {
            let answer = run_one(&statement).await;
            results.push(Asked { statement, answer });
        }
        results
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
async fn run_one(statement: &str) -> Outcome {
    // A statement of any other shape (two statements, a clause the probe
    // does not read, a word it does not know) could be an action it would
    // not ask about: it is declined, and nobody is asked.
    let Some(parsed) = parse(statement) else {
        return Outcome::Declined;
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

    match ask(request).await {
        // Only here may the statement run. This probe touches nothing, so
        // running it is reporting that it was allowed.
        Answer::Allowed => Outcome::Allowed,
        // Denied, by the person or by a permission of theirs: do nothing.
        Answer::Denied => Outcome::Denied,
        // The request or its action was wrong, or CYFR could not ask just
        // now: do nothing, and say why.
        Answer::None(Unanswered::Invalid) => Outcome::Invalid,
        Answer::None(Unanswered::Unavailable) => Outcome::Unavailable,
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

### `cyfr:host/invoke` — children and tools

```wit
record child {
    /// The reagent, as the manifest's `dependencies` names it.
    reference: string,
    /// The function's canonical name, as `api#forecast`.
    function: string,
    /// The arguments, as a JSON object keyed by parameter name.
    args: json,
    /// The need whose edge the child runs through, when the manifest names one.
    need: option<string>,
    /// The account the child's own edge binds, by name; none for the edge's default.
    connection: option<string>,
}

run: async func(child: child) -> result<json, error>;
tool: async func(name: string, action: string, args: json) -> result<json, error>;
```

`run` runs a child and waits for its result, the JSON form of what its function returned, an `err` case included. `error` is CYFR's alone: the child was refused, or its run broke. Dropping the call stops the child. A child's events go on its own stream; its parent sees only its result. No credential travels in `args`: the child's own calls ask its own lines, answered by the person the root's run asks. `connection` names one of the person's own vault entries, by name, for the child's run to use where a credential need of its fits; a name that is none of them is refused `connection_not_granted`.

`tool` calls a catalog tool the manifest names (`caps.tools`), as `name` and `action`, with `args` a JSON object, and answers the tool's result. For a built-in operation the action is `action`'s alone: `args` holding an `action` member is refused `invalid_argument`. An outside server's tool (a `name` holding a colon, `server:tool`) is passed to the gate as given, its `args` unread, and the guest reads the gate's refusal, `dispatch_error`. Each child and tool call takes a place in the root run's budget (`max_concurrent_tasks`) until it ends; past it, the next is refused as `resource_limit`.

When a parent's run ends — completed, failed, cancelled or lapsed — every descendant still live under it ends with it and gives its place back.

#### Invoke Refusal Kinds

What `run` and `tool` are refused or failed with, as the refusal's `kind`:

| `kind` | Cause |
|------------|-------|
| `invalid_request` | The call is malformed: no such function, arguments that do not fit its types (with the path), a reference that does not parse |
| `invalid_argument` | A built-in operation's tool call: its `args` hold `action`, which its `action` already names, or its `name` or `action` is not a tool's or an action's name. An outside server's tool (a `name` holding a colon) is not refused so: the gate's refusal is `dispatch_error` |
| `request_too_large` | The call is past what the run's `max_request_size` allows |
| `connection_not_granted` | The call named an entry (`connection`) that is none of the person's own vault entries; no other entry is used in its place. A revoked entry's name passes, and its credential line asks, unless the person's standing "don't allow" for that caller refuses it |
| `credential_holder` | The run read a credential (`secrets.get`) or was dispensed a token, so it calls no reagent, itself included, and no tool |
| `dispatch_error` | The dispatched call itself failed (a bad reference, refused by the host) |
| `child_failed` | The child's run broke: a trap, a timeout, a bound, a refusal by CYFR. Its sentence is the child's error |
| `resource_limit` | The root run's `max_concurrent_tasks` children and tool calls are all live, or the emit size or rate was exceeded |
| `tool_denied` | The tool is not covered by the manifest's tool patterns |
| `encoding_error` | A tool's result could not be encoded as JSON |

| Case | Cause |
|------------|-------|
| `uncertain` | The call may have taken effect and no result says whether it did: its handler stopped once it may have acted (it crashed, exited, timed out or was cancelled), a child it ran was stopped with its work possibly still running, or the host call's answer was lost. The case names only the operation that was asked; CYFR's sentence for why goes to its log. Check before repeating it |

### `cyfr:host/clock` — `sleep`

```wit
sleep: async func(milliseconds: u64) -> result<_, error>;
```

Wait so many milliseconds. A run has one sleep at a time: a second while one is pending is refused as `sleep_pending`. Race a sleep against another call with `futures::future::select` to give that call a deadline of your own.

### Catalog Tools

A reagent calls CYFR's catalog tools through `cyfr:host/invoke.tool`, under its manifest's tool patterns (`caps.tools`, deny-by-default). Discover the tools you may call:

```rust
let tools = invoke::tool("tools".into(), "list".into(), "{}".into()).await?;
```

#### CLI → MCP Tool Reference

These CLI commands have a tool equivalent that an HTTP client can call; a command that acts on this computer alone, such as `cyfr context list`, has none. A reagent or an agent reaches fewer of them, the ones `tools.list` names to it, and a reagent never any of `vault`, `oauth` or `call_log`:

| CLI Command | MCP Tool | Action | Key Args |
|---|---|---|---|
| `cyfr run` | `execution` | `run` | `reference`, `function`, `args` |
| `cyfr run --list` | `execution` | `list` | `status`, `limit` |
| `cyfr run --logs` | `execution` | `logs` | `execution_id` |
| `cyfr run --cancel` | `execution` | `cancel` | `execution_id` |
| `cyfr build compile` | `build` | `compile` | `reference` (registers) |
| `cyfr build validate` | `build` | `validate` | `wasm_base64` |
| `cyfr build toolchains` | `build` | `toolchains` | — |
| `cyfr new` | `entry` | `create` | `kind`, `name`, `version`, `template` |
| `cyfr search` | `entry` | `search` | `query`, `kind`, `embeddable`, `category`, `tags`, `source`, `limit` |
| `cyfr inspect` | `entry` | `inspect` | `reference` |
| `cyfr list` | `entry` | `list` | `kind`, `embeddable` |
| — | `tools` | `list` | `entry_ref` (optional — the tools as that reagent sees them) |
| `cyfr schedule list` | `schedule` | `list` | `limit` |
| `cyfr schedule pause` | `schedule` | `pause` | `schedule_id` |
| `cyfr schedule resume` | `schedule` | `resume` | `schedule_id` |
| `cyfr schedule delete` | `schedule` | `delete` | `schedule_id` |
| — | `vault` | `list` / `create` / `rotate` / `rebind` / `authorize` / `revoke` / `delete` | `id`, `name`, `kind`, `fields`, `destination`, `disclose` |
| — | `oauth` | `set_client` | `provider`, `client_id`, `client_secret` |
| `cyfr log list` | `call_log` | `list` | `tool`, `status`, `limit`, `since` |
| `cyfr log get` | `call_log` | `get` | `id` |
| `cyfr log correlate` | `call_log` | `correlate` | `request_id` |

**Notes:**
- `build.compile` registers the reagent — no separate register step is needed.
- Access is gated by the manifest's tool patterns (see [Capability Reference](#capability-reference)). The `vault` and `question` verbs are the person's own — a reagent can never call them.

---

## The Model Reagents: `model:chat`

Aqua's brains are the two model reagents that ship with every installation: `r:local.openai`, for OpenAI's API, and `r:local.openrouter`, for OpenRouter's. Aqua holds them in a fixed list and offers no other reagent as a brain. Both export one interface, `model:chat/chat@1.0.0`, which is theirs, not CYFR's: its WIT lives in the openai entry's crate (`seed/entries/local/r/openai/2.0.3/src/wit/chat.wit`) and is published in that entry's WIT folder, and CYFR's runtime, registry and publish checks read none of it. Aqua calls it by its qualified names, as any caller would, through the same JSON boundary, and so may your own reagent or agent. A reagent of yours that exports `model:chat` is an ordinary reagent: copy `chat.wit` to speak it too.

The two are one crate with two builds: a Cargo feature picks the provider, and each build is its own entry and its own `reagent.wasm`. Each makes the HTTP call itself, and the key stays in the host: the reagent names its `api_key` connection on the request, and CYFR attaches the key the person's answer to its credential line picks. OpenAI's own models are reached with an OpenAI key; Anthropic's, Google's and xAI's through OpenRouter.

The interface's three functions:

```wit
chat: async func(request: request) -> result<response, declined>;
describe: async func(model: option<string>) -> result<description, declined>;
models: async func() -> result<list<model>, declined>;
```

**`describe`** — what the reagent can do. Asked of no model, it answers without a key; asked of one, it adds that model's limits, from the provider's own listing where it reports them (OpenRouter's, which needs no key) and from a table in the reagent otherwise (OpenAI, which knows a model only by an id the provider documents for it and its dated snapshots `<id>-YYYY-MM-DD`). A call of `model:chat/chat@1.0.0#describe`:

```json
{"model": "gpt-5.5"}
```

answers:

```json
{"ok": {
  "provider": "openai", "tools": true, "provider-tools": ["web_search"],
  "media-types": ["image/jpeg", "image/png", "image/gif", "image/webp", "application/pdf"],
  "streaming": true, "default-max-tokens": 16384, "options": null,
  "model": {"id": "gpt-5.5", "context-window": 1050000, "max-output-tokens": 128000, "max-input-tokens": null}
}}
```

`model` carries the model's `context-window` and, where known, `max-output-tokens`, and `max-input-tokens` where the provider bounds a request's input on its own, below what the window leaves once the output is reserved; the assistant never sends a request past it. `options` declares what a caller may set per request (each a `name`, a `kind` — one of an `enum`'s values, a `string`, an `integer` or a `boolean` — and an optional `default`). A model the reagent does not know is declined `unknown-model`, and so is a model name outside the provider's id grammar — ASCII letters, digits, `.`, `_`, `-`, plus only the separators that provider's ids use, at most 128 bytes, with no `.` or `..` segment — in `describe` and `chat` alike, before any request is made. Aqua reads `model`'s `context-window` (which it requires), `max-output-tokens` and `max-input-tokens`, and `provider-tools`, `media-types`, `streaming`, `default-max-tokens` and `options` (each one's `name`, `kind` and `default`); it sizes every request against this answer, and a turn whose model cannot be described does not start.

**`models`** — the models the provider lists. OpenAI's listing takes the key and lists what it reaches; OpenRouter's needs no key and lists its models to any key, a made-up one included, so a listing proves nothing of an OpenRouter key:

```json
{"ok": [
  {"id": "gpt-5.5", "name": "gpt-5.5", "context-window": null, "max-output-tokens": null},
  {"id": "anthropic/claude-sonnet-4.6", "name": "Anthropic: Claude Sonnet 4.6", "context-window": 1000000, "max-output-tokens": 64000}
]}
```

`context-window` and `max-output-tokens` are given where the provider reports them. Aqua's model picker is this function over each listed brain, each run asking for its key as any run does.

**`chat`** — one model turn. The call's arguments:

```json
{"request": {
  "model": "gpt-5.5",
  "system": "You are the athanor's assistant.",
  "messages": [
    {"role": "user", "content": [{"text": "Read a.txt"}]},
    {"role": "assistant", "content": [
      {"text": "Reading it."},
      {"tool-call": {"id": "call_1", "name": "files.read", "arguments": "{\"path\":\"a.txt\"}"}}
    ]},
    {"role": "tool", "content": [
      {"tool-result": {"tool-call-id": "call_1", "name": "files.read", "content": "hello", "is-error": false}}
    ]},
    {"role": "user", "content": [
      {"text": "And this?"},
      {"image": {"media-type": "image/png", "data": "<base64>"}}
    ]}
  ],
  "tools": [{"name": "files.read", "description": "Read a file",
             "parameters": "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}"}],
  "provider-tools": ["web_search"],
  "max-tokens": 4096,
  "temperature": 0.2
}}
```

Request fields: `model`; `system`; `messages` (at least one; each a `role` — `user`, `assistant` or `tool` — and `content`, a list of at least one block: `text` in any message; `image` and `document` (`media-type`, base64 `data`, a document's optional `filename`) in a user message; `tool-call` (`id`, `name`, `arguments` as JSON text, and `provider-data` when a response carried it — send it back unchanged) in an assistant message; `tool-result` (`tool-call-id`, `name`, `content`, `is-error`) in a tool message); `tools` (`name`, `description`, `parameters` as JSON Schema text); `provider-tools` (names from `describe`, run inside the provider with no call through CYFR); `max-tokens` (at least 1; 16384 when none is given); `temperature`; `options` (settings of what `describe` declares). A free-form value of the provider's or the caller's (`arguments`, `parameters`, `provider-data`, a decline's `provider`) is a JSON document as text.

**Tool schemas.** A model reagent receives each tool's `parameters` as full JSON Schema, exactly as the platform derives it: a platform tool's schema narrowed to the actions the turn offers, its `action` enum naming those alone and its properties, `required`, descriptions and bounds those of their arguments, an external MCP server's `inputSchema` as that server declares it. The platform promises no subset — any JSON Schema keyword can arrive (`anyOf`, `oneOf`, `$ref`, `additionalProperties`, `format`, nested objects and arrays). Adapting a schema to what its provider accepts is the reagent's work, done in its request mapping beside the rest of the provider's shape.

The result:

```json
{"ok": {
  "model": "gpt-5.5-2026-03-01",
  "content": [
    {"text": "Here is b.txt as well."},
    {"tool-call": {"id": "call_2", "name": "files.read", "arguments": "{\"path\":\"b.txt\"}", "provider-data": null}}
  ],
  "stop-reason": "tool-call",
  "usage": {"input-tokens": 1200, "output-tokens": 40, "cache-read-tokens": 1000, "cache-write-tokens": 0}
}}
```

`stop-reason` is one of `end-turn`, `tool-call`, `max-tokens`, `content-filter`, `other`. `input-tokens` counts the whole prompt; the cache counts are the part of it the provider served from its cache or wrote to it.

A response's calls are the assistant's to run, and it runs the read calls of one response beside each other. Their results reach the transcript, and the `tool` message of the next `chat`, in the order the calls completed, which need not be the order the response listed them: a `tool-result` names its call by `tool-call-id`, and that is what pairs the two, never the position.

**Declined.** When the model or its provider does not answer, the reagent's result is its `err` case, `declined`: the run completes, and Aqua reads it as the model's refusal.

```json
{"err": {"kind": "rate-limited", "message": "…", "provider": "{…the provider's body…}"}}
```

`kind` is one of `invalid-request` (the request does not hold to the interface — refused before any request is made — or the provider rejected it as malformed), `secret-denied` (no key is bound for the reagent's `api_key` need), `authentication` (the provider refused the key), `rate-limited`, `overloaded`, `provider-error` (any other failure of the provider's, or CYFR's refusal of the request), `incomplete-stream` (the provider's stream ended before its closing signal, so what arrived is not the whole answer; the assistant retries it, as it does `rate-limited` and `overloaded`) or `unknown-model`. `provider` is the provider's own account, when it gave one. `message` is the provider's own words too, carried once: its error's message when its error object gives one that says something, whatever status carried the object (a success carrying one is the provider's error too), with `provider` beside it; otherwise any other body whole after its status (`the provider answered 502: <html>…`), with no `provider` repeating it, or `the provider answered 503 with no body`. An answer the transport broke off says so with the transport's reason before what arrived (`the provider answered 502, then its answer broke off (HTTP request failed: closed): …`); a stream's error, named or not, is its message or its JSON text whole. Past 512 KiB as JSON writes it, an error is cut there and its message says so with its full length. A refusal of CYFR's is CYFR's own sentence.

**Streaming.** While `chat` runs, the reagent streams the answer as events on its run's stream through `cyfr:host/events.emit`, then answers the whole response as above. Each event is a JSON object whose members are spelt as CYFR's chat grammar (`Prima.Model`) spells them (`input_tokens`, `end_turn`):

| Event | Fields |
|-------|--------|
| `text.delta` | `text` — visible answer text, in order |
| `tool_call.start` | `index`, `id`, `name` — the call's id is the one the response carries |
| `tool_call.delta` | `index`, `arguments` — a fragment of the call's JSON arguments |
| `tool_call.end` | `index` |
| `usage` | `usage` — as in the response |
| `stop` | `stop_reason` — as in the response |
| `declined` | `declined` — the decline's JSON form, as the result carries it |

Deltas are batched: a batch goes out when it reaches 256 bytes, when it has been held 50 ms, and before any other event. The host masks every credential the run was handed out of each event, holding back the tail of streamed text so a credential split across two deltas is masked whole, and counts every event against the run's emit budget; a refused event never stops the run. A held tail goes out when its stream ends — a call's arguments ahead of that call's `tool_call.end`, the answer's text ahead of `stop` or `declined` — so other events can pass it: a subscriber may see `usage`, or a `tool_call.start`, before the last few characters of text that were emitted ahead of it. Every text the host received is out by `stop`, or by the run's end when the reagent sends none. An emit whose answer was lost is never sent again: the reagent is answered `uncertain`, and the stream then holds that delta once or not at all. Only the whole response the reagent answers is complete. The assistant shows a chat step's `text.delta` events as the answer arrives and keeps the whole response as the step's rows; tool-call fragments are not shown.

**Testing a model reagent.** `tests/fixtures/model_chat.json` holds the calls Aqua sends and the results it expects, in their JSON form. Aqua's tests read it, and so does the model crate's `cargo test --lib`, run once for each of its features: every call is accepted and answered against a scripted host, and every result reads back to the same document.

## Questions at a guarded call

A run reaches what its version's manifest declares and nothing else: a call outside it, to a host, method, path, act, tool, credential, field or child the manifest does not declare, is refused at once, with no question. Within it, the host asks the run's person before each guarded call, one numbered call at a time, and the call waits for the answer:

| Line | Asked before |
|---|---|
| `http <host>` | a request to a host |
| `credential <need> <host or provider>` | a request that names a need as its `connection`, or an OAuth token |
| `storage <act> <declared path>` | a storage act under a path the manifest declares |
| `secret <need>` | each read of a field the reagent reads itself |
| `ask <action>` | an action the reagent declares and asks about itself ([`cyfr:host/ask`](#cyfrhostask--asking-before-an-action)) |

**The card.** CYFR draws the question as a card wherever the person is, naming who started the run, your reagent and the line: the host, the entry and its host, the act with the actual path and the declared path it falls under, or the secret. It offers *this time only*, *for the next* so many *minutes*, the number the person's (from 1 to 1,440), *always for this caller* and *no*. "Always" lets the same caller's next call on that line through with no card, on a credential line a call that uses the entry chosen there; it is tied to your reagent's publisher and name, the line and that exact caller (the person, their Aqua, a tincture, a key, a schedule or a webhook), never the version, and no card offers it for every caller. The minutes cover the same, counted from the answer, and then it asks again. An always for a storage line covers its declared path, the most specific of several, for that act. Under the buttons the card says in one line what these two cover and where the person takes it back. An always settles the same question wherever another run already waits at it, and that run goes on; a question about a key that names none waits for its own answer. A no reaches your reagent as `line_denied`, and its next call asks again. A declared `ask` keeps its own choices ([`cyfr:host/ask`](#cyfrhostask--asking-before-an-action)). The person lists, sets and removes their answers on your reagent's page, or with the `question` tool; those for Aqua's own tools stand on the Aqua page, under **Tool Permissions**.

**Which entry a credential line uses.** A run may name one of the person's own vault entries as its `connection` (`execution.run`, `cyfr run --connection`, a child call's `connection`); a name that is none of the person's own entries is refused before anything runs, `connection_not_granted`, and a revoked entry is still one of them, so its name passes and its line asks, unless the person's standing "don't allow" for that caller refuses it. The name applies at a line whose need its entry fits; elsewhere the run is unnamed. A named entry the person allowed is used, and one not allowed raises the card for it, chosen as the card opens. A named entry that is gone by the line (revoked, deleted after the run began, or waiting to be authorized again) raises the card as for a first use, unless the person's standing "don't allow" for that caller refuses it: no entry allowed before answers in its place, and an unwatched run stops there. A revoked entry's name, or the name of one waiting to be authorized again, passes the start of each run, and its line asks each time; a deleted entry's name asks only in a run already started, and the next start refuses it, `connection_not_granted`, with no card. Unnamed, the one allowed entry is used; several allowed raise the card with the allowed first, and the choice covers this call; none allowed raises the card with every entry that fits, ranked by the need's provider label, an exact destination before a wildcard, the person's own before a key shared with them, then the name, the athanor's default for the provider marked as a suggestion. An entry fits when its kind and destination serve the need and it holds the need's fields; for an OAuth need it also carries the need's provider label and exactly its scopes, and for a `secret` line the provider label. An always for a credential line allows one entry or shared key, and several may be allowed; it covers a call only when the run uses that entry.

**Who is asked.** The run's person; for a schedule's or a feed's run, its creator; for a webhook's, the webhook's creator. Only they answer, from their own session or paired device.

**A run nobody watches.** A run started from the screen (origin `interactive`: Prism, a paired device, a tincture's frame), and its children, wait on the card until the run's deadline. Any other run, started by a key over MCP or the API, by a schedule or by a webhook, is one nobody watches: at a line no answer covers, a declared `ask` included, the run ends there, failed, and its card stays, `left`, for the person; a line in a child of such a run ends the root so. A watched run whose deadline passes leaves its card too. A left card takes *always* or *no* alone, says the attempt ended at the question, waits on the person's screens past the run's end, and closes when answered or covered. An always lets matching calls through from now on, if any come, on a credential or `secret` line those that use the entry it allowed; a no holds for this run only, so a later run that meets the line asks again, on a new card.

**Secrets.** Only the host hands a secret to a run, after the person's answer and the entry's checks, adding the value to the run's masked set and marking the run as holding a credential before it answers. A run that read a credential, or was dispensed a token, calls no reagent, itself included, and no tool (`credential_holder`).

## A Reagent on a Schedule

A person puts any function of a reagent on a schedule (see the [Integration Guide](integration-guide.md)); the reagent declares nothing for it and is not told that a schedule runs it, nor whose. Its runs are ones nobody watches, so a line no answer covers stops the run there. The Schedules form therefore asks each line the manifest reaches, and each action it declares, before the first run: always for that schedule, or for its next run alone. A line whose host the manifest names by a pattern, and what a child reaches, are asked in the run.

**Its answers.** What a run on a schedule answers goes to whoever set the schedule, once: to Aqua as a turn in the thread it was set from, to a person as a card. The function needs no type for it: any answer goes. A `null`, a blank text or no answer at all goes to nobody, and neither does an answer that is the same as the last one that went.

`r:local.github-actions`, which CYFR ships, is made for a schedule: it follows GitHub Actions. Its function, shortened from the `wit/world.wit` in its folder:

```wit
variant subject {
    pull-request(u32),
    branch(string),
    commit(string),
    run(u64),
}

/// What to tell a person who waits, or null while there is nothing.
watch: async func(repository: string, follow: subject, workflow: option<string>, use-key: option<bool>) -> result<option<string>, failure>;
```

The [Integration Guide](integration-guide.md) shows a schedule of it.

- **Answer how things stand now, whole**, not the last event. A newer answer takes the place of one that still waits, so whoever reads it must be able to act on it alone.
- **The same standing gives the same answer.** A time, a count that moves or an order that changes in it makes it another one, which goes out at every run.
- **Null while there is nothing to act on.** It goes to nobody and forgets nothing: the answer that went before it does not go again after it.
- **An `err` is an answer.** It goes out as an error, once while it stays the same, so give a failure one fixed sentence too. The run itself completed.
- Text reads best. Aqua gets at most 4,000 characters and a person the whole; both get it as text from outside, never as the person's word.

**Remembering between runs.** A run starts with nothing of the one before. To say what is new, keep nothing: answer how things stand, and CYFR compares. For anything else keep a file under `data/`: all of the athanor's runs of the reagent share it, two of them may overlap, and there is no write that depends on what was read, so give each thing followed a file of its own and write it whole.

**Time and chance.** Rust's `std::time` reads the clock of the machine the run is on, and the usual crates get real randomness; neither is a guarded call. To judge how old something of another service is, compare its times with that service's own (its answer's `Date` header), not with this clock.

**Tests.** Put what the reagent needs from outside behind a trait of your own (`async fn send(&self, …)`), implement it once over `cyfr:host` and once with recorded answers, and test the rest on your machine with `cargo test --lib`.

## Needs & the Vault

A **vault entry** is a credential the person owns: an API key, an OAuth grant, or a credential bundle, encrypted at rest and bound to a destination. A manifest `needs` block names *roles*; the person names *credentials* on the Vault page; at a call that uses a role, the person's answer to its line picks the entry ([Questions at a guarded call](#questions-at-a-guarded-call)). A reagent never writes or learns a vault entry's name.

For attachment, declare `attach` and the destination `hosts` (and optionally `paths`). An API key or bundle names the one field to attach in `fields`; an OAuth need names its token's `scopes`. Name the need as the request's `connection` with no credential header of your own. CYFR pins the request once under the manifest's egress, attaches the value in the host within the vault entry's destination, and masks it from the answer. The reagent, runner and worker service receive no attached credential. The need's hosts must also fit its egress; the vault entry's destination and the manifest's egress are independent bounds.

A need without `attach`, or with `disclose: true`, asks to read the material itself: `cyfr:host/secrets.get("OPENAI_API_KEY")` returns a field the need declares, read from the entry the person's answer picks, and only an entry created or rebound with `disclose: true` serves it. A need may both attach and disclose. A key another person shares is always attach-only, so it never serves a read.

**A key stays with the reagent it is for.** When a reagent runs another as a child, the child's own requests ask their own credential lines, and the person's answer picks the entry: the parent's key never travels to the child. A parent may name one of the person's entries for the child's run as the call's `connection`.

**The credential rule**: use attachment for a private credential a request needs, and explicit disclosure only when the reagent must hold it. A reagent that can read its credential runs no other reagent, itself included, and calls no tool (`credential_holder`). Public-by-design configuration (URLs, anon keys) may travel in call arguments; owning both ends does not make a private key public.

**OAuth**: declare a need of type `oauth:<provider>` plus the `scopes` your functions require. Add `attach` and `hosts` to have CYFR attach the token; a need without `attach` asks to receive the token under explicit disclosure. Provider endpoints live on the vault entry (`google` is a built-in preset), and the OAuth app's client credentials are the administrator's configuration via the `oauth.set_client` action. An OAuth entry starts on the Vault page: `vault.authorize` opens the provider's sign-in in the browser and the callback completes it into a vault entry; there is no reagent-keyed flow. An attached OAuth need names its connection on the request and CYFR attaches the token. Code that calls `cyfr:host/secrets.token("<provider>")` takes an explicitly disclosed vault entry and receives short-lived access tokens. An entry serves the need only when it holds exactly the need's scopes.

**When to use which need type:**
- `api_key:*` — service accounts / API keys (e.g. OpenAI, Stripe). The person pastes the value once into a vault entry.
- `oauth:*` — user-scoped APIs that sign in through the provider's browser page (e.g. Gmail, Google Calendar, Slack). Host handles refresh automatically.
- `reagent:*` — a reagent this one runs, through the edge its manifest declares.

**What the line refusals mean to you as an author:**
- `line_denied` — the person answered no to the call's line. Do nothing and say so in your result; the next call asks again unless they answered always.
- A run nobody watches that meets a line no answer covers ends there before your code sees an answer: nothing to fix in code, the person's card waits.

**Anti-exfiltration**: An attached credential stays in the host and is sent only within both its destination and the manifest's egress. CYFR connects to the pinned address, follows no redirect with the credential and masks its value from responses and run output. Explicit disclosure hands the named fields to the reagent; its manifest's egress and storage then bound where it can send them. Private-address checks prevent undeclared private egress, rate limits bound requests, and output masking protects against accidental disclosure; they do not make a disclosed value invisible to the code that received it.

---

## Capability Reference

What a reagent may do at runtime comes from its manifest, not from stored policy:

```
effective capability = manifest (caps, needs, dependencies) ∩ platform ceiling
```

Within it, the host asks the person at each guarded call ([Questions at a guarded call](#questions-at-a-guarded-call)). Nothing widens it but a new version's manifest.

### Egress (`caps.egress`)

- `domains` — exact (`"api.stripe.com"`) or wildcard (`"*.stripe.com"`). Deny-by-default.
- `methods` — HTTP methods the reagent may use.
- `schemes` — omitted means `["https"]`; declare `["https", "http"]` only if you genuinely need plain HTTP.
- `private_ips` — individual IPs or CIDR ranges (SSRF exception for on-prem services). `169.254.0.0/16` (link-local / cloud metadata) is always blocked.

### Storage (`caps.storage`)

- `paths` — directory prefixes end with `/` (e.g. `"data/"`), exact files without, or `"*"`. Paths must start with `data/` or `entries/` and be canonical: no empty, `.` or `..` segment, and no spelling storage would serve under another name; a manifest naming one is refused at publish. Empty = hard deny.
- `actions` — `read`, `write`, `append`, `list`, `delete`, `exists`; each must be asked for.

### Tools (`caps.tools`)

Patterns are `"*"`, exact (`"execution.run"`), or prefix globs (`"entry.*"`). Patterns expand to the concrete action list when a run is admitted, against the tools the platform has then.

> **Restricted tools** — permanently blocked for reagents even with `"tools": ["*"]`:
> `session.*`, `key.*`, `vault.*`, `question.*`,
> `call_log.*`, `policy_log.*`, `retention.*`, `record.*` except `record.payload`, `entry.push/delete`,
> registry identity mutation, webhook/schedule mutation,
> `system.notify`, and MCP-server management.
> A reagent cannot touch auth, credentials, or the person's answers.

### Limits (`caps.limits`)

`timeout` (a duration like `"30s"`, `"3m"`), `max_memory_bytes`, `max_request_size`, `max_response_size`, `max_concurrent_tasks` (integers), and `rate_limit` (`{"requests": N, "window": "1m"}`). The platform ceiling clamps each; nothing exceeds it. The timeout when unasked is `"3m"`. `max_concurrent_tasks` is the root run's budget: how many children and tool calls may be live under one root at once, the root's own included in its tree.

**Memory and tables.** The engine gives a run one linear memory, and one more for each library composed into the reagent as CYFR verified it at registration (see [`embeds`](#embeds-section)); together they grow no further than the declared `max_memory_bytes` (64 MiB when unasked, at most the platform ceiling's 256 MiB). It gives at most ten tables of 20,000 elements each, in at most ten instances. A reagent whose instantiation would make more memories than its libraries allow (each memory of each module it instantiates, once per instantiation) is refused before it is instantiated: its run fails with `The reagent <ref> holds <n> memories, and the <c> libraries CYFR verified in it allow at most <c+1>.` A reagent holding fewer runs: the count is a ceiling. A reagent that instantiates a module it imports cannot be counted beforehand and is refused before it is instantiated: its run fails with `The reagent <ref> instantiates a module it imports, so the memories it would hold cannot be counted before it runs; build it with every module it instantiates inside it.` One that makes more tables or instances, or a memory or table larger than that, is refused when it is instantiated: its run fails with `Reagent instantiation failed: ` and the engine's own words. A `memory.grow` (or `table.grow`) past the bound is refused as WebAssembly specifies: the instruction answers the guest `-1` and the run goes on, so an allocator that cannot grow fails the way its language reports an allocation failure, usually a trap (Rust's reaches `unreachable`). Such a run reads `Reagent call failed for <function>: `, the trap's words, and then: `Before the trap, the reagent asked for more memory than its 64 MiB limit and was refused, so it most likely ran out of memory.`, with the declared limit (in MiB when it is a whole number of them, in bytes otherwise). A trap with no memory growth refused at that limit, such as a panic, reads with the trap's words alone. The runner knows of the refusal, not why the reagent trapped: one that handled the `-1` and later trapped for another reason reads with that sentence too. A growth refused only by a memory's own declared maximum is the reagent's own limit, not the manifest's, and adds nothing.

### The run's host budget

Beside its own memory, a run holds what crosses between it and CYFR in the runner's memory, and that is bounded too:

- **Calls in flight.** At most 16 calls at once, 4 of them HTTP requests; the next is refused `posts_in_flight`.
- **The budget.** A run's host budget is 24 MiB, of which its calls in flight may reserve at most about 13 MiB together. An answer's room is reserved for its call: 5 MiB for a storage read, a list or a tool's answer; about 1.06 MiB for a child's result; 64 KiB otherwise. So a run holds at once 12 children, or two storage reads or tool answers; or one storage read beside three requests and one child.
- **The waiting line.** A call whose answer's room does not fit waits in arrival order, holding its place; the first proceeds when its room fits. When no call is left to give room back and the first still does not fit, it is refused `host_budget` at once. A call the reagent drops leaves the line.
- **Arguments.** A call's arguments are counted at its first poll and refused at once when they do not fit. A function's own arguments hold their room for as long as the call lasts, so a call with large arguments leaves its calls in flight what is left.
- **One crossing.** A value crossing from the reagent to CYFR may take at most 6.05 MiB (a 5 MiB body and its head); one past it traps the run, which reads that the value was past the bytes one crossing may take.
- **A JSON caller's bytes.** A JSON call whose arguments take more than the calls' share to hold is refused with its path: about 255,922 bytes of a `list<u8>` argument, and a `list<u8>` result of more than 132,058 elements (see [Bytes](#the-json-form)).

**Refused features.** A reagent may not use the Component Model's async extensions (`cm-async-stackful`, `cm-more-async-builtins`, `cm-error-context`, `cm-threading`), its map type and `implements` annotation (`cm-map`, `cm-implements`), GC or its reference types (`gc`, `gc-types`), exception handling (`exceptions`, `legacy-exceptions`), threads (atomic instructions and shared memories), 64-bit memories (`memory64`) or compact import sections (`compact-imports`). The Component Model's base async (`cm-async`), which every reagent's imports use, is admitted. Each refused feature is refused when the reagent is published, registered or built, and again when the runner compiles it, whose engine has every one of them off, with one sentence naming the reagent's digest (`reagent_feature_refused`). A GC heap would sit outside the one linear memory above, and an atomic wait would park the guest's thread where its budget cannot end it. Check yours with `wasm-tools validate --features=-cm-async-stackful,-cm-more-async-builtins,-cm-error-context,-cm-threading,-cm-map,-cm-implements,-gc,-gc-types,-exceptions,-legacy-exceptions,-threads,-memory64,-compact-imports reagent.wasm`.

### Answers across versions

A person's answers are tied to the reagent's publisher and name, the line and the exact caller, never the version: a new release keeps them and reaches only what its own manifest declares. An allow for an `ask` line is tied to its action's name and title as well, so a reworded title asks again.

---

## Shipped Entries and Upgrades

The entries the server ships (`seed/entries/`) are the default every
athanor starts from: provisioning copies each shipped version into the
athanor's own `entries/` tree and registers it, and it runs at once
like any entry. From then on the copy is the athanor's — served from its tree,
counted in its storage. The shipped reagents are `r:local.openai` 2.0.3 and
`r:local.openrouter` 2.0.4 (the [model reagents](#the-model-reagents-modelchat)),
`r:local.http` 2.0.4 (reading the web: a page as Markdown, a raw request,
a page's links and its metadata), `r:local.files` 1.0.3 (text, bytes,
lines, edits, globbing, searching and a tree in the athanor's storage) and
`r:local.github-actions` 1.1.0 (how the runs of a pull request, a branch,
a commit or one run stand on GitHub Actions, and what in it a schedule
that waits should tell).
The rules:

- **A release never changes an athanor's copy.** A newer shipped version
  reads as available: the Compendium page offers **Update to x.y.z** beside
  the shipped version you hold, also when a later release has retired that
  version from its bundle. An entry a later release adds is offered too:
  the page lists it under **Comes with CYFR, not installed**, with
  **Install**. `entry list` and `entry search` carry both as `offered`,
  apart from what is installed, and `entry pull` of an offer's reference
  copies the shipped version in beside what you hold — the same pull as a
  registry entry, from the seed instead of a registry. Nothing is pulled behind your back,
  and nothing is pulled over your work: a version you already hold
  anything of, a draft included, is refused with nothing written. Runs
  that name no version use the newest installed copy; your older copy
  keeps its edits.
- **Edit the copy freely.** It is yours to change in place; `entry
  status` compares it with what ships and shows an edited copy as
  `bundled_modified` with the diff.
- **Delete never means revert.** Deleting a shipped copy, edited or not, is
  refused; the `entry` tool's `reset` action, and the Reset button on
  the Compendium page, put back exactly what the release ships.
- **A shipped path is a shipped entry.** Whatever bytes stand at a
  name and version the server ships, they are the shipped copy, and Reset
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
  anything, and make folders. Every reagent that declares `data/` reads
  and writes the same space. A picture (PNG, JPEG, GIF or WebP) opens on
  the page; anything else that is not text is downloaded. A new folder
  stays on the page until a file lands in it, since storage keeps no empty
  folder.
- **Shaped** — `entries/` and `aqua/`. Files are edited in place, but only
  inside a unit the folder's grammar knows: a `local` entry's version
  directory, the soul, a role, a pack of scrolls. A write outside one is
  refused with the shape spelled out; a unit is created and removed by its
  own verb (scaffold, pull, fork, the Aqua page), and one the server ships
  is reset, never deleted. A row whose delete the store would refuse, for
  any reason, offers no Delete and says the store's own reason. An edit inside an entry re-registers its row;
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

### Reagents

```
1. Scaffold    cyfr new reagent <name>                       (once — creates the crate)
2. Edit        src/wit/world.wit and src/src/lib.rs
3. Compile     cyfr build compile r:local.<name>:<version>   (versioned — targets one version)
4. Run         cyfr run r:local.<name> api#<function> --args '{...}'     (versionless — runs the newest version)
5. Iterate     Edit → compile → run (your answers to its questions carry across version bumps)
```

The core loop is: **edit source → `cyfr build compile <ref>` → `cyfr run <ref> <function>`**. Each compile validates, saves `reagent.wasm` and its WIT, and registers the version. A run asks the person at each guarded call, and an answer of always carries across version bumps: use versionless references for everything except `build compile`. `cyfr inspect <ref>` lists the functions with their arguments' schemas, which `--args` must hold to.

For the tincture development loop, see the [Tincture Reference](tincture-guide.md).

### Run Response Format

`cyfr run` and `execution.run` return:
```json
{
  "status": "completed",
  "execution_id": "exec_abc123",
  "result": { "ok": { "city": "Lisbon", "high-c": 21.5, "low-c": 14.0, "summary": "Sunny" } },
  "duration_ms": 1247,
  "reference": "r:local.weather:0.1.0",
  "policy_applied": { "allowed_domains": ["api.example.com"], "timeout": "1m" }
}
```

| Field | Description |
|-------|-------------|
| `status` | `"completed"`: the function returned, whatever its result |
| `execution_id` | Unique ID — pass to `cyfr run --logs` for debugging |
| `result` | The function's result in its JSON form |
| `duration_ms` | Wall-clock run time |
| `reference` | The reagent that ran, as the call named it: with no version when the call gave none |
| `policy_applied` | Effective policy used for this run |

A run that broke answers no such object: `cyfr run` says why on standard error, with the `cyfr run --logs` command that reads its record, which a key needs `storage_read` for, and exits 1. Under `--json` that is `{"class": "...", "message": "...", "execution_id": "exec_abc123"}`; over MCP, a failed tool result with the id in `_meta["cyfr/executionId"]`.

> **`cyfr build compile` registers** — a version built by hand with `cargo build` registers as its files land under `entries/`. The registry stores a SHA-256 digest and you'll get a `corrupt` refusal if the binary on disk doesn't match.

**Debugging**: `println!`/`eprintln!` reach nothing — a guest inherits neither stdout nor stderr, so what a reagent wants to say it says through [`emit`](#cyfrhostevents--emit), which is bounded, masked and sequenced onto the run's event stream. The console shows each run as it runs at `/a/<athanor>/executions`.

**Registering vs pushing**: a local version registers as it is built or written, and you can write over it. `push` uploads it to the registry under your own name, as a version that never changes: its binary, functions and WIT folder, with its README and `src/` when it has them. A push signs nothing, so an entry pulled from it says `signature_verified: false`.

**Testing**: write your reagent's logic over a small trait of what it needs from CYFR (the shipped http and files reagents do), and run it with `cargo test --lib` on the host target against a stand-in.

---

## Tincture

For the full tincture reference (architecture, manifest, SDK, sandbox constraints, examples), see the [Tincture Reference](tincture-guide.md). A page calls a reagent's function with `cyfr.invoke("r:alice.weather:1.2.0", "api#forecast", {"city": "Lisbon"})`.

---

## Error Reference

| Error | Context | Fix |
|-------|---------|-----|
| `core_module` | The binary is a core WebAssembly module, not a component | Build a component: `cargo build --target wasm32-wasip2` |
| `malformed` (`invalid_wasm`) | Not valid WebAssembly | Verify the target is `wasm32-wasip2`, update the toolchain, `wasm-tools validate` |
| `reagent_feature_refused` | The reagent uses a refused feature | `wasm-tools validate` with the refused features off (**Refused features** under [Limits](#limits-capslimits)) |
| `too_large` | Binary over 2,949,087 bytes, the largest a runner can fetch | Enable `lto = true`, `opt-level = "s"`, remove unused deps |
| `wit_mismatch` | The version has no `wit/` folder, or no world of it describes the binary's exports function by function | Register the `wit/` folder the build read, beside `reagent.wasm` |
| `wit_invalid` | wasm-tools cannot read the `wit/` folder | `wasm-tools component wit wit/` names the fault |
| `reagent_unreadable` | The binary's names do not read whole | Build it again with the pinned toolchain |
| `domain_blocked` | HTTP to a domain outside the manifest | Declare it in `caps.egress.domains` and build a new version |
| `rate_limited` | Too many requests in window | Wait for reset, or declare a higher `limits.rate_limit` in a new version |
| `secret_denied` | A field no declared need holds | Declare the name in the need's `fields` |
| `line_denied` | The person answered no to the call's line | Say so in the result; the next call asks again |
| `authorization_required` | The OAuth vault entry's authorization lapsed | Re-authorize it (Vault page) |
| `corrupt` | The binary changed since it was registered | Build it again with `cyfr build compile` |
| `invalid_argument` (reserved path) | A `file` write or delete named `entries/.staging/` or `aqua/.staging/`, the server's store of unit revisions: "This folder holds the server's stored unit revisions and only the server changes it — edit or remove a unit at its own path, one unit at a time" | Edit the unit's own file, or remove the unit at its own path (`cyfr remove <ref>`, the Aqua page) |

For tincture-specific errors, see the [Tincture Reference](tincture-guide.md#error-reference). The refusals a reagent's own calls meet are under [Host Functions](#host-functions).

---

## Before Committing

- [ ] `wasm-tools validate` passes with the refused features off
- [ ] `src/wit/world.wit` includes `cyfr:host/reagent@1.0.0` and documents every exported function, its parameters' defaults included
- [ ] `cyfr-manifest.json` complete: `name`, `version`, `publisher`, `description`, `needs`, `caps`, and `examples` keyed by canonical function name
- [ ] For an attached key or bundle, `needs.fields` names exactly one field and requests name the need as `connection`; for a disclosed need, the fields match the names the binary passes to `cyfr:host/secrets.get`. A vault entry serves the need when it holds those names, or one field for a need of one
- [ ] Tested with `cargo test --lib` and with `cyfr run` on representative arguments
- [ ] Every egress domain declared in `caps.egress.domains`, and the reagent run once from the screen, answering its cards
- [ ] OAuth: a need of type `oauth:<provider>` declares every scope your functions use
- [ ] `cargo clean` run (`target/` is ~500MB+ per crate)
- [ ] Every failure is a case of the function's own result type — never a panic
- [ ] All source files (`.rs`, `.toml`, `.wit`, `.json`) are valid UTF-8 — the Rust compiler rejects non-UTF-8 source. Use `edit` (not `write`) for modifying existing files; `write` for new files only
