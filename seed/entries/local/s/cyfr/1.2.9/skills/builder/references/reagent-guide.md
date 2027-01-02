# Reagent guide

How to build, test and run a reagent. A reagent is a small program CYFR runs for you in a sealed sandbox; it reaches only what its manifest declares, and CYFR asks you at each guarded call.

It is a WebAssembly component written in Rust, built with plain Cargo for `wasm32-wasip2`. It exports typed functions of its own, and imports only what CYFR offers it. People, Aqua, schedules, webhooks and feeds call its functions with JSON, and another reagent can run it.

This guide is for people and for Aqua. An operation is written as `source.write {…}`: Aqua calls it as a tool, and a person does the same on Prism's **Entries** page.

## At a glance

1. A reagent is an *entry*, named `r:publisher.name`. Yours are `r:local.<name>`.
2. Its source is a few files: `cyfr-manifest.json`, `wit/world.wit`, `src/lib.rs` and, if you like, `Cargo.toml`.
3. `source.write` writes each file. `build.compile` builds the version the manifest names. `run.start` runs it. `entry.activate` chooses it.
4. A version never changes once it is built. The next build is the next version.

**The shortest way is to ask Aqua.** Say what the reagent should do. Aqua writes the source, builds it, reads the log when a build fails, runs it, and tells you what it will ask you for. The rest of this guide is what Aqua follows, and what you need to do it by hand.

## Names and versions

A reference is `r:publisher.name`, or `r:publisher.name:version`. `r` is the kind and is always one letter. The publisher is split from the name at the last dot, so it may be a domain: `r:example.com.weather`. A name has lowercase letters, digits and hyphens.

- Without a version, a reference means the **active** version, the one `entry.activate` chose.
- With a version, it means exactly that one.

`local` is the publisher of what you build. It never leaves your CYFR.

## The source

| File | What it is |
|---|---|
| `cyfr-manifest.json` | What the reagent is called, its version, and what it may reach |
| `wit/world.wit` | Its world: the functions it exports |
| `src/lib.rs` | The program |
| `Cargo.toml` | The crate. Without one, the build uses the one [below](#cargotoml) |
| `Cargo.lock` | Optional. A build with one is held to it. Without one, each build resolves the crates afresh |

The build lays CYFR's own WIT under `wit/deps/cyfr-host/`, so leave that folder out. A source has at most 512 files and 1 MiB in all.

**Every write names the revision it was made from.** A new source is at revision 0. `source.write` answers the new revision, which the next write names. An answer of `changed` means somebody wrote in between: read the source again before you go on.

```
source.write {"entry": "r:local.my-thing", "at": 0, "path": "cyfr-manifest.json", "content": {"text": "{\"name\":\"my-thing\",\"publisher\":\"local\",\"version\":\"0.1.0\",\"description\":\"Greets someone by name\"}"}}
```

A write replaces the file whole. `"remove": true` in place of `content` takes the file away. `entry.inspect {"entry": "r:local.my-thing"}` lists the files and the revision, and with `"file": "src/lib.rs"` it answers one of them.

### The world

`wit/world.wit` says what the reagent exports, and includes `cyfr:host` for what it imports. Its comments are what a caller reads. An optional parameter's default is your own, so say it in the comment.

```wit
package local:weather@0.1.0;

world reagent {
    include cyfr:host/reagent@1.0.0;

    /// Forecasts from the Example weather service.
    export api: interface {
        /// One day's weather in one city.
        record report {
            city: string,
            high-c: f64,
            low-c: f64,
            summary: string,
        }

        /// Why no report was given.
        variant failure {
            /// The service knows no such city.
            unknown-city,
            /// The service answered with a status outside 200 to 299.
            status(u16),
            /// CYFR refused or failed the request; the sentence says why.
            unreachable(string),
        }

        /// The forecast for a city, `days` ahead (1 when none is given).
        forecast: async func(city: string, days: option<u32>) -> result<report, failure>;

        /// A city's name as the service spells it.
        normalize: func(city: string) -> string;
    }
}
```

A function may be `async func` or `func`. An `async func` may wait for CYFR's imports. A `func` only computes. CYFR's own WIT is [`wit/host.wit`](https://github.com/cyfrworks/cyfr/blob/main/wit/host.wit).

> **From WIT to Rust:** kebab-case becomes snake_case (`high-c` is `high_c`), and a type becomes CamelCase (`unknown-city` is `UnknownCity`).

### `src/lib.rs`

```rust
wit_bindgen::generate!({ path: "wit", world: "reagent", generate_all });

mod weather; // the service's calls, below

use exports::api::{Failure, Guest, Report};

struct Reagent;

impl Guest for Reagent {
    async fn forecast(city: String, days: Option<u32>) -> Result<Report, Failure> {
        weather::forecast(&city, days.unwrap_or(1)).await
    }

    fn normalize(city: String) -> String {
        city.trim().to_lowercase()
    }
}

export!(Reagent);
```

`generate!` reads `wit/` and makes the world's bindings in place. CYFR's imports are `cyfr::host::{http, storage, secrets, events, ask, invoke, clock}`.

Return a failure as your own `err` case, never as a panic. A panic is a trap, and the run fails with the trap's words.

### `Cargo.toml`

The build uses this one when the source has none:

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

A crate may have dependencies of its own. The build fetches them from crates.io.

### An HTTP call with a key

This is `src/weather.rs`, the module above. What `generate!` made is at the crate's root, so a module names it from there.

```rust
use crate::cyfr::host::http::{self, Method, Request};
use crate::cyfr::host::types::Error;
use crate::exports::api::{Failure, Report};
use wit_bindgen::StreamResult;

pub async fn forecast(city: &str, days: u32) -> Result<Report, Failure> {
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
    read_report(&bytes?) // your reading of the service's JSON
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

### Several at once

Every import is async, so a reagent can wait for several calls together with `futures::join!`, `join_all` or `select`. This runs two other reagents side by side:

```rust
use crate::cyfr::host::invoke::{self, Child};
use futures::future::join_all;
use serde_json::json;

/// Each source's forecast for `city`, in the order of `SOURCES`.
async fn compare(city: &str) -> Vec<Result<String, String>> {
    const SOURCES: [&str; 2] = ["r:alice.weather:1.2.0", "r:bob.forecast:0.4.1"];
    let calls = SOURCES.iter().map(|reference| {
        invoke::run(Child {
            // As the manifest's `dependencies` names it, version and all.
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

To take the first of several answers, race them with `futures::future::select`. The call it drops stops its child.

## Build, run and choose

```
build.validate {"entry": "r:local.my-thing"}
build.compile  {"entry": "r:local.my-thing"}
```

`build.validate` says whether `cyfr-manifest.json` and the names in it are in order, and which version it makes. Only a build shows whether the code is right. `build.compile` orders the build. It goes on after it is answered. When Aqua ordered it, its end is said in the thread. `entry.inspect` says how the last build stands, and with `"log": "<the build's id>"` answers what it said. When it failed, fix one thing and build again. A version that is built already is not built again, so raise `version` in the manifest for a change.

Then look at what it exports, and run it at its version:

```
entry.inspect {"entry": "r:local.my-thing:0.1.0", "functions": true}
run.start     {"entry": "r:local.my-thing:0.1.0", "function": "api#greet", "input": {"name": "Ada"}}
```

Once a real run succeeds, choose the version. Until then it runs only for whoever names it:

```
entry.activate {"entry": "r:local.my-thing:0.1.0"}
```

In Prism, **Entries** has all of it: the entry's source with **New file**, **Check this source** and the build, **Use** beside each version, its functions, and a form that runs one. There, choose the version first: its page runs the one in use.

**Building needs a builder.** `build.toolchains` says what this CYFR can build with. With no builder for Rust, nothing is built here. Four builds may be open at once.

### A library

`build.compile` also takes `libraries`, at most two reagents you have, each at its version. The build composes them into yours, so their functions are called directly, with no run of their own. What a library does, it does as your reagent, under your manifest.

A library declares its interface beside its world and exports it by its name. One that is written inside the world, as `export api: interface { … }`, has no name another package can import. This is `wit/world.wit` of the library `r:local.tidy`:

```wit
package local:tidy@0.1.0;

/// Text made tidy.
interface api {
    /// `text` without the spaces around it, and with one between its words.
    line: func(text: string) -> string;
}

world reagent {
    include cyfr:host/reagent@1.0.0;

    export api;
}
```

Its `src/lib.rs`, where the interface is under its package's name:

```rust
wit_bindgen::generate!({ path: "wit", world: "reagent", generate_all });

use exports::local::tidy::api::Guest;

struct Tidy;

impl Guest for Tidy {
    fn line(text: String) -> String {
        text.split_whitespace().collect::<Vec<_>>().join(" ")
    }
}

export!(Tidy);
```

Build it like any other. A reagent that uses it, `r:local.greeter`, imports that interface by its package, its name and the package's version:

```wit
package local:greeter@0.1.0;

world reagent {
    include cyfr:host/reagent@1.0.0;
    import local:tidy/api@0.1.0;

    export api: interface {
        /// Greets someone by name.
        greet: func(name: string) -> string;
    }
}
```

```rust
wit_bindgen::generate!({ path: "wit", world: "reagent", generate_all });

use exports::api::Guest;
use local::tidy::api as tidy;

struct Greeter;

impl Guest for Greeter {
    fn greet(name: String) -> String {
        format!("Hello, {}.", tidy::line(&name))
    }
}

export!(Greeter);
```

The build lays the library's WIT beside yours, so write none of it yourself. In Prism, name the library under **Built in**, in the form that builds. Once the build has ended, run it:

```
build.compile {"entry": "r:local.greeter", "libraries": ["r:local.tidy:0.1.0"]}
run.start     {"entry": "r:local.greeter:0.1.0", "function": "api#greet", "input": {"name": "  Ada   Lovelace "}}
```

`run.get` then has its answer, `"Hello, Ada Lovelace."`.

### Testing the logic

Test it on your own machine. Put what the reagent needs from outside behind a trait of your own. Implement it once over `cyfr:host` and once with recorded answers, and run `cargo test --lib`. The shipped `http` and `files` reagents do so: their source is in [`seed/entries/local/r/`](https://github.com/cyfrworks/cyfr/tree/main/seed/entries/local/r/).

## What comes of a run

**What a function returns is the run's result**, an `err` case included: the run is `completed`. A run is not completed only where CYFR ended it.

| State | What it means |
|---|---|
| `completed` | The function returned. `run.get` has what it answered, as JSON |
| `failed` | A trap, a timeout, a bound or a refusal by CYFR. The reason is beside it |
| `parked` | It waits for an answer on a card |
| `lapsed` | Nobody watched it, and it came to a question nobody had answered. The card stays |
| `stopped` | Somebody stopped it |
| `uncertain` | It ended while something it asked for may or may not have been done. `run.get` lists what |

`run.list` lists the runs. `println!` reaches nobody: say what you want to say with [`emit`](#cyfrhostevents--emit).

A run is one of `interactive`, `programmatic`, `schedule`, `webhook` or `feed`. The last three are runs **nobody watches**.

## The JSON form

A caller passes a function's arguments as a JSON object, by parameter name, and gets the result in the same form. CYFR converts both ways, and refuses what does not fit before the reagent runs. Names are WIT's own spelling, in kebab-case.

| WIT | JSON |
|---|---|
| `bool` | `true`, `false` |
| `s8` to `s32`, `u8` to `u32` | an integer in range; `1.0` and `1e3` refused |
| `s64`, `u64` | an exact integer across the type's range, both ways. |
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

A JSON text is read strictly. A member that is there twice is refused, and so are a number past a float's range and base64 that hides set bits.

**Bytes.** A `list<u8>` costs about 98 bytes of memory for each byte on its way in. So a JSON caller can hand a function about 250 KiB of `list<u8>` and receive about 130 KiB. A function that moves larger files for JSON callers takes and returns them as padded base64 in a `string`.

**A canonical name** is the interface's name, `#`, and the function: `api#forecast`, or `model:chat/chat@1.0.0#chat` for an interface of a package. It has at most 200 characters.

## The manifest

`cyfr-manifest.json` says what the reagent is and what a run of it may try to reach. It grants nothing: within it, CYFR still asks. **A member it does not know is refused**, wherever it is. The file has at most 64 KiB.

| Member | Needed | What it says |
|---|---|---|
| `name`, `publisher`, `version` | Yes | The entry's own, as in its reference |
| `description` | | What it does, in a sentence. Search looks here |
| `tags`, `category` | | Words to find it by |
| `caps` | To reach anything | [What it may reach](#caps), and its limits |
| `needs` | To use a credential | [The credentials it uses](#needs) |
| `asks` | To ask first | The [actions it asks about](#cyfrhostask--asking-before-an-action): a list of at most 16 names, each of lowercase letters, digits and underscores, beginning with a letter |
| `dependencies` | To run another reagent | `{"static": ["r:local.http:2.0.4"]}`: each reagent it runs, at its version |
| `defaults` | To leave something to its person | [Values a person may change](#defaults), by name |
| `examples` | | Sample calls, by a function's canonical name: each has `name`, `args` and, if you like, `description` |

```json
{
  "name": "weather",
  "publisher": "local",
  "version": "0.1.0",
  "description": "Forecasts from the Example weather service",
  "needs": {
    "api_key": {
      "type": "api_key:example.com",
      "reason": "to call the Example weather service with your key",
      "fields": ["EXAMPLE_API_KEY"],
      "attach": {"in": "header", "name": "Authorization", "template": "Bearer {value}"},
      "hosts": ["api.example.com"]
    }
  },
  "caps": {
    "egress": {"domains": ["api.example.com"]},
    "limits": {"timeout": "1m"}
  },
  "examples": {
    "api#forecast": [{"name": "Lisbon", "args": {"city": "Lisbon"}}]
  }
}
```

A reagent that only computes needs `name`, `publisher`, `version` and a `description`.

### `caps`

**`egress`**: where it sends requests.

- `domains`: each exact (`api.example.com`), or `*.` and a name (`*.example.com`), or `*` for every public host. Name them exactly where you can.
- `methods`: of `GET`, `HEAD`, `POST`, `PUT`, `PATCH`, `DELETE` and `OPTIONS`. Unsaid, `GET` alone.
- `schemes`: `https` or `http`. Unsaid, `https` alone.

No manifest reaches a private address. Only the operator of a CYFR can name a private host, in `CYFR_PRIVATE_EGRESS_TARGETS`. Loopback, link-local and cloud metadata addresses are always refused.

**`storage`**: which of the person's files it touches.

- `paths`: files, or folders with a `/` at the end, all under `data/`. Every reagent shares that space, so use a folder of your own: `data/my-thing/`. `*` is every file.
- `actions`: of `read`, `write`, `append`, `list`, `delete` and `exists`.

**`limits`**: what one run may take. A limit past the most is refused, never lowered.

| Limit | Unsaid | At most |
|---|---|---|
| `timeout` | `30s` | `30m` |
| `max_memory_bytes` | 64 MiB | 256 MiB |
| `max_request_size` | 1 MiB | 10 MiB |
| `max_response_size` | 5 MiB | 50 MiB |
| `rate_limit`, as `{"requests": 100, "window": "1m"}` | 100 in 1 minute | 10,000, and a window of 30 minutes |

The timeout is for the run's own work. It stands still while the run waits at a card, and while a reagent it called does, so set it for the work alone. So do the clock your code measures by (`std::time::Instant`) and every wait on it, `clock.sleep` among them: a deadline of your own does not give up on the person. `SystemTime` is the real time. A card is open for five minutes. All of a run's waits together are 30 minutes at the most, and a run that somebody's Aqua started is over with its answer. Where a card could not be open for its five minutes any more, nobody is asked, and the call fails as if nobody had answered.

### `needs`

Each need is a credential, by a name of your own: a lowercase letter, then up to 31 lowercase letters, digits, `_` or `-`. There are at most 16.

| Member | Needed | What it says |
|---|---|---|
| `type` | Yes | The kind and whose it is: `api_key:example.com`, or `oauth:<provider>` for an account |
| `reason` | Yes | Why, for the person who is asked |
| `hosts` | With `attach` | Where it may go. Each has to be within `caps.egress.domains` |
| `attach` | | How CYFR puts it into the request: `in` is `header` or `query`, `name` is the header or the parameter, and `template` has `{value}` where the value goes. A credential fits only if it was stored to go in this very place |
| `fields` | | The names your code reads it by, for a need without `attach` |
| `required` | | `true` unless said |

**Attach it.** With `attach`, a request names the need as its `connection`, and CYFR adds the credential on the way out. The reagent never holds it, and it is masked in the answer. A credential can only be attached, unless its person lets code see it.

Without `attach`, the reagent reads the value itself with [`secrets.get`](#cyfrhostsecrets--get-and-token). That works only with a credential its person lets code see. A run that has read one starts no other run and calls no tool.

**Which credential is used.** The person's own, or one that somebody shares with them, whose destination covers the request. It fits only if it was stored to go in the very place that `attach` names. One whose provider is the need's comes first, then the one its person marked to be used first, then their own before a shared one. Where they always allowed one of these, that one is used and nobody is asked, unless the one they marked comes before it and has no answer yet: then the card asks about the marked one. The card says which it is, and which others would fit. When none fits, the call fails as `setup_required`: say in your result that a key is missing.

### `defaults`

Each has a name and the value it ships with: `{"base_url": "https://api.example.com/v1", "days": 3}`. A person changes one on the entry's page in **Entries**, to another value of the same kind: a text stays a text, and a number a number. What they changed stays through every later version, and every run has it. A version that has no such default, or one of another kind, runs as it ships, and the change waits for one that has it.

A run reads them from the environment variable `CYFR_DEFAULTS`: one JSON object with every default, those that were changed in place of yours.

```rust
let defaults = std::env::var("CYFR_DEFAULTS").map_err(|_| "no defaults")?;
```

The environment holds nothing else. Never ask for a secret this way: a default is shown to its person and kept as it was written. Name a [need](#needs) instead.

**An address.** Where a person may have your reagent ask another server, write the default's name in braces for the host, in `caps.egress.domains` and in a need's `hosts`:

```json
"caps": {"egress": {"domains": ["{base_url}"]}},
"defaults": {"base_url": "https://api.example.com/v1"}
```

The run then reaches the host of that address, and no other in its place. Such a default starts with `https://` and names one host, with a path if it needs one. It has no port and no question mark. Ship it without a `/` at its end; where its person writes one, your code is given the address without it. A key goes to a changed host only where its person allowed that key for it. A version that cannot send where its person says is not run, and says so: where you once left an address to them, go on leaving it under the same name.

## Questions at a guarded call

A call outside the manifest is refused at once. Within it, CYFR asks the run's person before each guarded call, unless they answered it for good before:

| The card is called | Before |
|---|---|
| **Send a request** | A request to a host |
| **Use a credential** | A request that names a need as its `connection` |
| **Read a file**, **Write a file**, **List a folder**, **Delete a file** | An act on a path the manifest declares |
| **Show a secret to a reagent** | A value that the reagent reads itself |
| **Allow what a reagent asks for** | An action the reagent [asks about itself](#cyfrhostask--asking-before-an-action) |

The person answers **Deny**, **Allow once** or **Always allow**. An answer of always is for this reagent as one maker makes it, and not for one version of it. It is for what the card names: that host with the manifest's methods and schemes, that credential at its hosts, or that act below the declared folder. When another version of the same maker is chosen, what was always allowed goes on, and where that version asks for something else, a list of methods that is only shorter among it, the person is asked. Who goes back to an older version has every later one ask for everything again, until it is chosen once more. What comes under the same name from another registry, or by another key, is another reagent, and asks for everything anew. A version nobody chose has none of these answers, and can be given none: while its run waits, its cards can be allowed once. **Security**, in Prism's bar, takes an answer back.

A denied call fails as `line_denied`. Do nothing more, and say so in your result.

**When nobody answers** within five minutes, nothing is done and nobody said no. The call is `refused` as `http_error`, `storage_error` or `credentials_unavailable`, and its `message` says that nobody answered the card. Your code goes on with the time it had left. Do not make the same call again to ask once more: say in your result what is left undone.

**A run nobody watches** cannot wait. At a question with no answer it ends as `lapsed`, and its card stays for the person. The run is over by then, so nobody can allow it once. If they allow it always, the next run goes through. A schedule, a webhook or a feed that names a version nobody chose does not choose it, and what such a version asks there can be allowed neither once nor always. So before you put a reagent on a schedule, choose its version, run it once by hand and always allow what it needs, and name hosts exactly.

## What CYFR offers

Every function of `cyfr:host` is async. Every one but `ask` answers `result<T, error>`:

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

`kind` is one of the names below, `message` a sentence for a person, and `remediation`, where there is one, what would let the call succeed. On `uncertain`, look before you do it again: it may have been done.

These hold for every call:

| `kind` | Why |
|---|---|
| `posts_in_flight` | The run has 16 calls under way already, or 4 requests |
| `host_budget` | There is no room for the answer beside those under way ([The run's host budget](#the-runs-host-budget)) |
| `request_too_large` | The arguments are more than the run's `max_request_size`, or than one call takes |
| `line_denied` | The person said no |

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

`send` answers once the head of the response is there. The body is a stream that you read as it comes, and `end` says how it ended. Dropping the body ends your reading, and the request keeps its place until it is over. Four requests may be under way at once.

- **CYFR follows no redirect.** A `3xx` is your answer. Send the next request to its `location` yourself: it is checked as that redirect's next step. A step to another scheme or host is refused. A run keeps its last 8 redirects.
- **CYFR resolves the host** and connects to the address it checked, and to no other.
- **With a `connection`**, the request carries no credential header of its own.
- **Headers that frame or route the request** are CYFR's: `Host`, `Content-Length`, `Transfer-Encoding`, `Connection`, `Expect`, `Forwarded`, `Via`, any `X-Forwarded-*` and the like. A request that sets one is refused.

| `kind` | Why |
|---|---|
| `invalid_request` | The request is malformed, or sets a header that CYFR sets |
| `credential_header_refused` | It names a `connection` and has a credential header of its own |
| `domain_blocked`, `method_blocked`, `scheme_blocked` | It is outside `caps.egress` |
| `private_ip_blocked` | The host is at an address no request may go to |
| `dns_error` | The host leads nowhere |
| `redirect_credentials` | A redirect leads to another scheme or host |
| `rate_limited` | Past the manifest's `rate_limit`, or past what the owner of a shared credential allows in a day |
| `timeout` | No answer within the run's time |
| `response_too_large` | Past `max_response_size` |
| `request_failed`, `http_error` | It could not be sent, or the connection failed after it was |
| `setup_required` | No credential fits the need, or an account has to be connected again |

**Reading in batches.** The shipped model reagents read a body beside a timer, and send what they get in small batches. One read stays pending while a batch goes out, since a dropped read may already have taken bytes:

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
replace: async func(path: string, was: string, contents: list<u8>) -> result<option<u64>, error>;
append: async func(path: string, contents: list<u8>) -> result<u64, error>;
%list: async func(prefix: string) -> result<list<string>, error>;
delete: async func(path: string) -> result<bool, error>;
exists: async func(path: string) -> result<bool, error>;
```

Files are the person's, under `data/`. `write` replaces a file whole. `replace` does so only where the file still holds what you read: `was` is the SHA-256 of those bytes, as `sha256:` and 64 lower-case hexadecimal digits. It answers none, and writes nothing, where the file holds something else by now or is gone. The same bytes saved again are no change. `read` the file in the same run first: a run that was not let read it, or was refused that since, is refused with `storage_denied`, and nobody is asked. `actions` has to name both `read` and `write` for it, and it is asked about as a write. `write` and `append` answer the bytes written, `list` the names directly in a folder, and `delete` whether there was a file. A folder's path ends in `/`.

| `kind` | Why |
|---|---|
| `storage_denied` | The path or the act is outside `caps.storage`, it is no path under `data/`, or a `replace` of a file the run was not let read |
| `not_found` | There is nothing there |
| `storage_conflict` | Somebody else wrote it at the same time, and nothing of yours was written. Try again |
| `storage_quota_exceeded` | The person has no room for it |
| `response_too_large` | The file is more than an answer carries |
| `storage_error` | The files could not be reached |

A `refused` or `failed` write wrote nothing. Each call asks the person anew, unless they always allow it. After `uncertain`, read the file before you write again: an `append` made twice is there twice.

Runs may overlap. To change a file by what it says, `read` it and write it with `replace`; on none, read it again. Where a run needs nothing of what was there, keep one file for each thing you follow, and `write` it whole. For text, lines, edits and searching, run `r:local.files` as a child.

### `cyfr:host/secrets` — `get` and `token`

```wit
get: async func(name: string) -> result<string, error>;
token: async func(provider: string) -> result<string, error>;
```

`get` answers one field of a need without `attach`, by the name in its `fields`. `token` answers an access token of an account, for a need of type `oauth:<provider>` without `attach`. CYFR renews it, and hides the values it handed out from what the run says and returns.

| `kind` | Why |
|---|---|
| `secret_denied`, of a `token` `denied` | No need has a field of that name, or is for that provider |
| `disclosure_refused` | The need is only ever attached, or its person does not let code see it |
| `setup_required` | No credential fits the need |
| `credentials_unavailable` | It could not be shown. `message` says why, and where the account has to be connected again |

**Reading again.** Each read asks the person anew, unless they always allow it. So read again only after `credentials_unavailable`, and once. Where the account has to be connected again, say so in your result instead. After `uncertain`, your code may have been shown the value.

**Prefer to attach.** After a read, one that `failed` too, `invoke` is refused for the rest of the run (`credential_holder`).

### `cyfr:host/events` — `emit`

```wit
emit: async func(event: json) -> result<_, error>;
```

Says one thing, a JSON object, while the run goes on. Whoever watches the run sees it, in order. An event has at most 64 KiB, and a run with everything it started may say 4,096. An event is never sent twice: after `uncertain`, it was said once or not at all.

### `cyfr:host/ask` — asking before an action

A reagent can ask its person before it does something that cannot be undone, and wait for the answer. You decide which actions those are, and you write the words.

```wit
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

The card is called **Allow what a reagent asks for**. It names your reagent, the action by its name, "It will" with your summary, and the operation, whole.

**Which actions.** Whatever cannot be undone. Name each in the manifest: `"asks": ["delete_table", "delete_rows"]`. The person reads that name, so make it say what happens to their things. Every card interrupts somebody, so ask about what matters and nothing else.

**The words.** The `summary` is one line of at most 200 characters, in lower case, that begins with a verb and names the thing and where it is: "drop the table users in the project acme". The `operation` is the exact statement or request. It keeps its line breaks and tabs. Never put a secret into either. A control or format character in one refuses the request as `invalid`.

**When.** Before any effect of that operation, and again for the next one. A batch of one action asks once, with the whole batch as its operation. When you cannot tell which action something is, ask under the harsher one, or decline it.

**What to do with the answer.** Only `allowed` lets the action go ahead. On `denied` and on `none`, do nothing and say so. `invalid` means the manifest does not name the action, or that the words cannot be shown. `unavailable` means that nobody answered within five minutes, or that CYFR could not ask just now. You are not told whether the person answered now or earlier, so never write "you allowed this just now".

More than 60 asks in a minute, counted over a run and all it started, wait their turn.

**A worked example.** [`tests/wasm/question_probe/`](https://github.com/cyfrworks/cyfr/tree/main/tests/wasm/question_probe/) asks before each statement it is handed. It reads a statement only when it is exactly one of two shapes, each one action, and declines anything else without asking.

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

### `cyfr:host/invoke` — other reagents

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

`run` runs another reagent and waits for what its function returned, in its JSON form. `error` is CYFR's alone: the child was refused, or its run broke. Dropping the call stops it.

- `reference` is one of the manifest's `dependencies`, spelt the same way, with its version.
- `function` is a canonical name, and `args` a JSON object.
- Leave `need` and `connection` out: `none` for each.
- The child runs for the same person, under its **own** manifest. Its calls ask their own questions, each as from yours through it: what its person always allows it by itself is asked once more here. Your credentials do not go with it.
- A run has at most 8 children at once and 64 in all, counted over everything it started, and they are at most 8 deep.
- When your run ends, whatever it started ends too.

`tool` would call an operation of CYFR's. No manifest can name one, so every call of it is refused as `tool_denied`.

| `kind` | Why |
|---|---|
| `invalid_request` | The reference has no version, there is no such function, or the arguments do not fit |
| `tool_denied` | The manifest has no such dependency, or the call was one of `tool` |
| `dispatch_error` | The child could not be started: you do not have that version, say |
| `child_failed` | The child's run broke. The sentence is the child's |
| `resource_limit` | Too many at once or in all, or too deep |
| `credential_holder` | Your run has read a credential |
| `connection_not_granted` | You named a `connection` |

### `cyfr:host/clock` — `sleep`

```wit
sleep: async func(milliseconds: u64) -> result<_, error>;
```

A run has one sleep at a time. A second is refused as `sleep_pending`. Race a sleep against another call to give that call a deadline of your own. It goes by [your run's own time](#caps): while a person is asked, the deadline waits with you.

### The run's host budget

Beside its own memory, a run holds what crosses between it and CYFR, and that is bounded too:

- **Calls under way.** At most 16, and 4 of them requests.
- **Room.** 24 MiB, of which the answers of the calls under way may reserve about 13 MiB. A storage read, a list or a child's answer reserves the most it may be: 5 MiB for the first two, about 1.06 MiB for a child. So two storage reads or 12 children fit at once.
- **The line.** A call whose answer has no room waits, in order. When nothing under way will give room back, it is refused as `host_budget`.
- **One crossing.** One value from the reagent to CYFR has at most 6.05 MiB. More traps the run.

**Memory.** A run has the memory its manifest says, and no more. A `memory.grow` past it answers `-1`, as WebAssembly says, which in Rust usually ends as a trap. The run then says that it most likely ran out of memory.

**Size.** A stored reagent has at most 16 MiB, and one that is run has to reach its runner whole, in about 2.8 MiB. Use `opt-level = "s"`, `lto = true` and `strip = true`.

**Refused features.** A reagent may not use the component model's async extensions, its maps and `implements`, GC, exception handling, threads, 64-bit memories or compact imports. Plain Cargo for `wasm32-wasip2` makes none of them. The base async that every import uses is allowed. WASI's interfaces are there, but for sockets.

## On a schedule, for a webhook, for a feed

Three things start a run that nobody watches. Prism has all three under **Automation**.

**A schedule** (`schedule.set`) starts one function with fixed arguments, or a note to Aqua, in a thread or under Today. What a run answers is in `run.list` and `run.get`, and comes to no thread. To have somebody told, set the schedule to start a note to Aqua, and let Aqua run the reagent and say what is new.

- Answer how things stand now, whole. No time and no moving count in it: the same standing gives the same answer, so that news is easy to tell.
- What went wrong is an `err`, in one fixed sentence.
- A run starts with nothing of the one before. What must outlast it goes into a file under `data/`.

**A webhook** (`webhook.create`) lets another service start something by sending to an address of its own, under `/hooks/`. A credential of the kind **Signing secret** checks each delivery's signature. A delivery that comes twice is taken once. The function takes a parameter called `webhook`, of the type `webhook-request`, which your interface brings in with `use cyfr:host/types@1.0.0.{webhook-request};`:

```wit
record webhook-request {
    /// Those of the delivery's headers that CYFR passes on, with lower-case
    /// names: `content-type`, `user-agent`, `x-github-event`,
    /// `x-github-delivery`, `x-gitlab-event` and `x-request-id`. The one
    /// that signs the delivery is never passed on, whichever it is.
    headers: list<tuple<string, string>>,
    /// The body as it came. One that is not UTF-8 text is refused before
    /// any reagent runs.
    body: string,
    /// The body again when it is a JSON document, none otherwise.
    body-json: option<json>,
    /// The webhook's slug, from its address.
    webhook-slug: string,
    /// The webhook's name.
    webhook-name: string,
    /// When CYFR received it, as an ISO 8601 time in UTC.
    received-at: string,
    /// CYFR's id for the delivery's request.
    request-id: string,
}
```

**A feed** (`feed.set`) keeps what one function returns fresh, for a page to read by name. It runs every so many minutes, a whole part of an hour such as 5, 15 or 30. It has fixed arguments of at most 4 KiB and a `shape`, which the result has to fit. A result that does not fit, or has more than 64 KiB, is not kept, and the one before it stays.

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

Shapes nest at most 8 deep. A function that returns a `result` answers `{"ok": …}` or `{"err": …}`, so its shape describes that object.

## Getting and publishing

`entry.search` looks through the reagents you have. `entry.pull` gets one from a registry, by its reference. It is stored and does not run until you choose it. **Settings → Registries** says which registry a publisher's reagents come from.

`entry.fork` makes a reagent of your own from a version you have, under a new local name. A reagent that shipped or was pulled brings no source with it, so to change what one does, write source for your own.

`entry.publish` makes a version you built public. It says first what would be public and where, and publishes only when it is asked again. What somebody got cannot be taken back.

**Signing what you publish.** A release goes out unsigned until your own CYFR holds your namespace to a key of yours. [`cosign`](https://docs.sigstore.dev/cosign/system_config/installation/) makes one with `cosign generate-key-pair`. In **Settings → Registries**, under **Choose where a namespace comes from**, give your namespace, its registry and what `cosign.pub` holds. From then on **Publish this** shows the release's digest and the lines that sign it, which you run on your own machine, and takes the signature. It is checked before anything is sent. Your private key, `cosign.key`, never goes into CYFR. Whoever holds your namespace to that public key in the same way gets nothing of it that the key did not sign.

## What ships

| Reagent | What it does |
|---|---|
| `r:local.http` | Reads the web: a page as Markdown, a raw request, a page's links and what it says of itself |
| `r:local.files` | Works with files: finds them by name or by what is written in them, reads and edits text and lines, and draws a folder as a tree |
| `r:local.github-actions` | Says how the checks of a pull request, a branch, a commit or a run on GitHub stand |
| `r:local.openai` | OpenAI's models |
| `r:local.openrouter` | OpenRouter's models |

**Entries** says which version of each you use. A new release brings newer ones. They become active by themselves only where you left the reagent as it shipped. Where you chose a version, changed a default or made a fork, yours stays, and **Entries** offers the newer one.

## The model reagents: `model:chat`

A crew member that thinks with a model asks it through a reagent. `r:local.openai` and `r:local.openrouter` both export one interface for it, `model:chat/chat@1.0.0`. It is theirs and not CYFR's: its WIT is [`chat.wit`](https://github.com/cyfrworks/cyfr/blob/main/seed/entries/local/r/openai/2.1.1/src/wit/chat.wit). A reagent of yours that exports the same interface can be a crew member's model too.

```wit
chat: async func(request: request) -> result<response, declined>;
describe: async func(model: option<string>) -> result<description, declined>;
models: async func() -> result<list<model>, declined>;
```

The two are one crate with two builds. Each makes the request itself and names its `api_key` need as the `connection`, so the key stays with CYFR.

**`describe`** says what the reagent can do. Asked of no model it needs no key. Asked of one, `{"model": "gpt-5.5"}`, it adds that model's limits, which `openrouter` reads from its provider's list with the person's key:

```json
{"ok": {
  "provider": "openai", "tools": true, "provider-tools": ["web_search"],
  "media-types": ["image/jpeg", "image/png", "image/gif", "image/webp", "application/pdf"],
  "streaming": true, "default-max-tokens": 16384, "options": null,
  "model": {"id": "gpt-5.5", "context-window": 1050000, "max-output-tokens": 128000, "max-input-tokens": null}
}}
```

`options` names what a caller may set in a request, each with a `name`, a `kind` and a `default`. Aqua asks `describe` of no model, and reads which kinds of picture the reagent takes from `media-types`.

**`models`** lists the provider's models. It asks with the person's key, so without one that fits it is declined `secret-denied`. OpenRouter lists its models to any key, so a list from it proves nothing of the key.

**`chat`** is one turn. Its arguments:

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

- `messages`: at least one, each with a `role` of `user`, `assistant` or `tool`, and a `content` of at least one block. `text` goes into any message, `image` and `document` into a user's, `tool-call` into an assistant's and `tool-result` into a tool's.
- `tools`: each with a `name`, a `description` and its `parameters` as JSON Schema text. Any keyword of JSON Schema may come. Fitting it to what the provider takes is the reagent's work.
- `provider-tools`: names from `describe`, which the provider runs itself, with no call through CYFR.
- `arguments`, `parameters` and `provider-data` are JSON documents as text. Send `provider-data` back as it came.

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

`stop-reason` is one of `end-turn`, `tool-call`, `max-tokens`, `content-filter` and `other`. A `tool-result` names its call by `tool-call-id`, and its place in the list means nothing.

**Declined.** When the model or its provider does not answer, that is the function's `err`, and the run completes:

```json
{"err": {"kind": "rate-limited", "message": "…", "provider": "{…the provider's body…}"}}
```

`kind` is one of `invalid-request`, `secret-denied` (no key fits), `authentication` (the provider refused the key), `rate-limited`, `overloaded`, `provider-error`, `incomplete-stream` (what came is not the whole answer) and `unknown-model`.

**While it runs**, `chat` says the answer piece by piece with `emit`, and then returns it whole:

| Event | Fields |
|-------|--------|
| `text.delta` | `text`: the next of the answer |
| `tool_call.start` | `index`, `id`, `name` |
| `tool_call.delta` | `index`, `arguments`: a piece of the call's arguments |
| `tool_call.end` | `index` |
| `usage` | `usage`, as in the response |
| `stop` | `stop_reason`, as in the response |
| `declined` | `declined`, as in the result |

Only what it returns is complete.

**Testing one.** [`contracts/vectors/model_chat.json`](https://github.com/cyfrworks/cyfr/blob/main/contracts/vectors/model_chat.json) has the calls and the results in their JSON form. Aqua's tests and the model crate's own `cargo test --lib` both read it.

## When something is refused

| Reason | What to do |
|---|---|
| `manifest_missing` | The source has no `cyfr-manifest.json` |
| `manifest_invalid` | A member CYFR does not know, or one that does not read. A need's host outside `caps.egress.domains` is one too |
| `manifest_misnamed` | The manifest's name or publisher is not the entry's |
| `limit_past_ceiling` | A limit is more than any reagent may have |
| `version_exists` | That version is built already. Raise `version` in the manifest |
| `source_versioned` | Name the source without a version |
| `source_changed` | The source changed while it was being built. Build it again |
| `builds_open` | Four builds are still running. Wait for one |
| `library_invalid` | A library is a reagent you have, at its version, named once |
| `reagent_invalid` | It is no WebAssembly component. Build for `wasm32-wasip2` |
| `reagent_feature_refused` | It uses a [refused feature](#the-runs-host-budget) |
| `reagent_import_refused` | It imports something that is neither `cyfr:host` nor WASI |
| `wit_invalid`, `wit_mismatch` | The WIT does not read, or no world of it exports what the reagent does |
| `reagent_too_large` | It is stored and too large to run |

A build that failed says why in its log. One that ended as `unavailable`, `capacity`, `timeout` or `memory` failed for a reason that is not the source's.

## Before you call it done

- [ ] A real run succeeded, at the version you chose.
- [ ] Every function, and the default of every optional parameter, is explained in `wit/world.wit`.
- [ ] Every host is named in `caps.egress.domains`, and exactly where it can be.
- [ ] Every failure is a case of the function's own result.
- [ ] Whatever cannot be undone is asked about first.
- [ ] `examples` has a call for each function.
