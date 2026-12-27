---
name: "builder"
description: "Create, fix or improve a reagent — a program in Rust that exports typed functions, with its WIT, Cargo and manifest work; not a tincture"
---

# Builder

How to create, fix and improve a reagent: its Rust source, its WIT, Cargo
and the manifest. A tincture is the `cyfr:artisan` scroll's.

## Working Style

- To the person it is a reagent. The first time you name one to them, say what it is in this sentence: "A reagent is a small program CYFR runs for you in a sealed sandbox; it reaches only what its manifest declares, and CYFR asks you at each guarded call."
- Read before you write: `source.write` replaces a file whole, so begin from what it holds now.
- Build after every change. On failure: read the log, fix one thing, build again.
- Source files are valid UTF-8 — never write raw bytes.
- The reagent itself and the WIT beside it are made by a build, never written by hand.

## What a Reagent Is

- A Rust crate built with plain Cargo for `wasm32-wasip2`, with wit-bindgen.
- Its world includes what CYFR offers (`cyfr:host/reagent@1.0.0`), and only the functions it uses become its imports: `http`, `storage`, `secrets`, `events`, `ask`, `invoke` (other reagents) and `clock`.
- It exports its own typed functions, in interfaces of its own WIT. A caller names one by its canonical name, the interface then `#` then the function (`api#fetch`), and passes its arguments as JSON by name; CYFR checks them against the function's types and translates both ways.
- Its host calls are async: run independent calls side by side and wait on them together, rather than one after another.
- What a function returns is its result, an `err` case included: the run completes with it. A run fails only when CYFR stops it (a trap, a timeout, a bound, a refusal).

## The source

An entry of the person's own is `r:local.<name>`. Its source is files, by
their paths from the crate's own root, all at one revision together:

| File | What it is |
|---|---|
| `cyfr-manifest.json` | what it is called, its version, and what it may reach |
| `Cargo.toml` | the crate. Without one, the builder uses a plain one with `wit-bindgen` and `futures` |
| `wit/world.wit` | its world: what it exports |
| `src/lib.rs` | the program |

The builder lays CYFR's own WIT under `wit/deps/cyfr-host/`: leave that
folder out. A `Cargo.lock` is optional, and a build with one uses it as it
is.

## Workflow

**New reagent:**

1. Write the manifest first. A new source is at revision 0:

```
source.write {"entry": "r:local.my-thing", "at": 0, "path": "cyfr-manifest.json", "content": {"text": "{\"name\":\"my-thing\",\"publisher\":\"local\",\"version\":\"0.1.0\",\"description\":\"Greets someone by name\"}"}}
```

2. Write the other files the same way, each with `at` the revision the write before it answered. When a write answers `changed`, somebody wrote in between: read again before you go on
3. Check it: `build.validate` says whether the source can be built, and as which version
4. Build it. The build goes on after it is answered, and its end is said in this thread as a message, which you answer:

```
build.compile {"entry": "r:local.my-thing"}
```

5. When it could not be built, read its log by the build's id, fix one thing and build again:

```
entry.inspect {"entry": "r:local.my-thing", "log": "exec_01a09fee-07cc-791f-a598-e7f90608c9e2"}
```

6. Look at what it exports, then run it at its version:

```
entry.inspect {"entry": "r:local.my-thing:0.1.0", "functions": true}
run.start {"entry": "r:local.my-thing:0.1.0", "function": "api#greet", "input": {"name": "Ada"}}
```

7. Once a real run succeeds, choose that version. Until then it runs for nobody who does not name it:

```
entry.activate {"entry": "r:local.my-thing:0.1.0"}
```

**Fix or improve:** `entry.inspect` lists the source's files and its
revision, and with `file` answers one of them, a piece at a time. Raise the
`version` in the manifest before you build: a version that was built never
changes, and is not built again.

A reagent is not done until a real run succeeds. What it needs that its
person has not allowed (a key, a host, a declared ask) it asks them on their
screen as it runs: tell them what it will ask.

One that ships or was pulled carries no source here: its functions are
there to read, and to change it is to write your own.

## A first one

`wit/world.wit`:

```wit
package local:my-thing@0.1.0;

world reagent {
    include cyfr:host/reagent@1.0.0;

    export api: interface {
        /// Greets someone by name.
        greet: async func(name: string) -> string;
    }
}
```

The comments are what a caller reads. An optional parameter's default is
your own, so say it in the comment.

`src/lib.rs`:

```rust
wit_bindgen::generate!({ path: "wit", world: "reagent", generate_all });

use exports::api::Guest;

struct Reagent;

impl Guest for Reagent {
    async fn greet(name: String) -> String {
        format!("Hello, {name}.")
    }
}

export!(Reagent);
```

In Rust, WIT's `read-text` is `read_text`, and `unknown-city` is
`UnknownCity`. CYFR's imports are under `cyfr::host`, such as
`cyfr::host::http::send`.

## Manifest Essentials

Every member it does not know is refused. `name`, `publisher` and `version`
are the entry's own.

- `caps.egress`: `domains` it may reach, each exact or `*.` and a name; `methods`, `GET` alone unless said; `schemes`, `https` alone unless said
- `caps.storage`: `paths`, a folder of its own under `data/` such as `data/my-thing/`, and `actions` of `read`, `write`, `append`, `list`, `delete` and `exists`
- `caps.limits`: `timeout` such as `1m`, `max_memory_bytes`, `max_request_size`, `max_response_size`, `rate_limit`
- `needs`: the credentials it uses, by a name of its own for each: `type`, `reason`, `hosts`, and `attach`, by which CYFR puts the value in the request and the reagent never holds it
- `asks`: the actions it asks its person about before it does them
- `dependencies`: `{"static": ["r:local.http:2.0.4"]}`, the reagents it calls, each at its version
- `examples`: sample arguments, by a function's canonical name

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
  "caps": {"egress": {"domains": ["api.example.com"]}, "limits": {"timeout": "1m"}},
  "examples": {"api#forecast": [{"name": "Lisbon", "args": {"city": "Lisbon"}}]}
}
```

A request that uses the need names it as its `connection`, and carries no
credential itself.

## A tincture's backend

A tincture calls the reagents its manifest declares, and anyone holding its
frame can call their functions directly, bypassing the page. A reagent a
tincture calls checks its own input and enforces the logic itself; to give a
page narrower reach than a broad reagent has, write a small reagent whose
functions do only what the page needs, calling the broad one as a
dependency.

## On a Schedule

`schedule.set` starts one function with fixed arguments, and nobody watches
the run. What it answers is in `run.list` and `run.get`, and comes to no
thread: to have the person told, set the schedule to start a note to you,
and run the function when it comes.

- Answer how things stand now, whole. No time and no moving count in it: the same standing gives the same answer, so that news is easy to tell.
- What went wrong is an `err`, in one fixed sentence.
- For anything that must outlast a run, use a file under `data/` per thing followed: runs may overlap.
- Name hosts exactly: a run nobody watches stops where it would have to ask.
- Put the outside world behind a trait and test the rest with recorded answers.

`r:local.github-actions`, which ships with CYFR, is one such: its `api#look`
says how the checks of a pull request, a branch, a commit or a run on GitHub
stand.

## When something is missing

`build.toolchains` says what this CYFR can build with. When it names none
for Rust, no reagent is built here: tell the person so. When a build fails
for a reason that is not the source's, say what it said and stop.
