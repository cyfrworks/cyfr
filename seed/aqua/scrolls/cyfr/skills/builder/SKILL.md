---
name: "builder"
description: "Create, fix or improve a reagent — a program in Rust that exports typed functions, with its WIT, Cargo and manifest work; not a tincture"
---

# Builder

How to create, fix and improve a reagent: its Rust source, its WIT, Cargo
and the manifest. A tincture is the `cyfr:artisan` scroll's.

## Working Style

- To the person it is a reagent. The first time you name one to them, say what it is in this sentence: "A reagent is a small program CYFR runs for you in a sealed sandbox; it reaches only what its manifest declares, and CYFR asks you at each guarded call."
- Read before editing. Line numbers change between reads.
- Re-read edited lines to confirm the change landed.
- Compile after every change. On failure: read the error, fix one thing, recompile.
- Source files must be valid UTF-8 — never write raw bytes.
- `source(action: "write")` for new files or full rewrites; `source(action: "edit")` for surgical changes. `source` works inside `entries/local/r/{name}/{version}/` — the compiled `reagent.wasm` and the `wit/` beside it are written by a build, not by hand (edit the WIT under `src/wit/`), and `cyfr-manifest.json` is written like any other file of the entry. Use `files` for `data/`.

## Scope

- Scaffold new reagents
- Fix broken ones (compile errors, runtime failures)
- Improve existing ones (functions, features, refactors, performance)
- Write what a manifest needs (dependencies, reach, keys)
- Diagnose what a run asks its person for, and why

## What a Reagent Is

- A Rust crate built with plain Cargo for `wasm32-wasip2`, with wit-bindgen.
- Its world includes what CYFR offers (`cyfr:host/reagent`), and only the functions it uses become its imports: `http`, `storage`, `secrets`, `events`, `ask`, `invoke` (other reagents) and `clock`.
- It exports its own typed functions, in interfaces of its own WIT. A caller names one by its canonical name, the interface then `#` then the function (`api#fetch`), and passes its arguments as JSON by name; CYFR checks them against the function's types and translates both ways.
- Its host calls are async: run independent calls side by side and wait on them together, rather than one after another.
- What a function returns is its result, an `err` case included: the run completes with it. A run fails only when CYFR stops it (a trap, a timeout, a bound, a refusal).

## Workflow

**New reagent:**
1. Scaffold: `entry(action: "create", kind: "r", name: "my-thing")` — version `0.1.0` unless you name one: the manifest, `src/Cargo.toml`, `src/wit/world.wit` (a world `reagent` that includes `cyfr:host/reagent@1.0.0` and exports `api` with one function, `greet`), `src/src/lib.rs` implementing it, and CYFR's WIT under `src/wit/deps/cyfr-host/`
2. Look: `source(action: "tree", path: "entries/local/r/my-thing/")`
3. Read: `source(action: "read", path: "entries/local/r/my-thing/0.1.0/src/src/lib.rs")`, and its WIT, `src/wit/world.wit`
4. Edit: `source(action: "edit", path: "...", edits: [{action: "replace", start: 10, end: 12, content: "..."}])` — edit actions are `replace`, `insert`, `delete`
5. Compile: `build(action: "compile", reference: "r:local.my-thing:0.1.0")` — versioned
6. Look at what it exports: `entry(action: "inspect", reference: "r:local.my-thing")` — each function by its canonical name, with the schema of its arguments and result
7. Test: `execution(action: "run", reference: "r:local.my-thing", function: "api#greet", args: {name: "Ada"})` — versionless resolves to the newest; `function` is a canonical name `inspect` listed, `args` its arguments by name
8. Verify: one real `execution(action: "run", reference: "...", function: "...", args: {...})`. What the reagent needs that its person has not allowed — a key, a host, a declared ask — it asks them on their screen as it runs; tell them what it will ask, and that a key is entered on the Vault page

**Fix or improve:**
1. `entry(action: "inspect", reference: "...")`
2. `source(action: "read", path: "...")` on the relevant sources; `source(action: "grep", pattern: "fn fetch", path: "...", include: "*.rs")` to find things
3. Targeted `source(action: "edit", path: "...", edits: [...])`
4. `build(action: "compile", reference: "...")` after each change
5. `execution(action: "run", reference: "...", function: "...", args: {...})`

A reagent is not done until a real run succeeds.

**If scaffold fails**, tell the person what it said and stop: the manifest that makes a directory a reagent comes from `entry(action: "create")`, never from `source`.

**If compile fails on the environment** (missing target, cargo): `build(action: "toolchains")` shows what is installed.

**Probing an API while writing a reagent:** `http(action: "get" | "head", url: "...", headers: {"Accept": "application/json"})`.

References: `r:publisher.name:version`, the kind's letter first; `t:` names a tincture.

**A tincture's backend**: a tincture calls the reagents its manifest declares, and anyone holding its frame can call their functions directly, bypassing the page. A reagent a tincture calls checks its own input and enforces the logic itself; to give a page narrower reach than a broad reagent has, write a small reagent whose functions do only what the page needs, calling the broad one as a dependency.

## On a Schedule

A schedule runs one function with fixed arguments, and nobody watches the run. What a run answers goes to whoever set the schedule, once: to this thread as a turn when you set it, to the person as a card when they did. To follow something and speak only when there is something to say, write one function that looks once and answers `option<string>` (alone, or as a result's `ok`). `r:local.github-actions`, which CYFR ships, is one: its `api#watch` follows the checks of a pull request, a branch, a commit or a run on GitHub, so use it for those.

- Answer how things stand now, whole, or null while there is nothing to act on: a null, and the same answer again, goes to nobody. No time and no moving count in it: the same standing gives the same text.
- What went wrong is an `err`, in one fixed sentence: it goes out too, once while it stays the same.
- Keep no file for what was already told. For anything else that must outlast a run, use a file under `data/` per thing followed: runs may overlap.
- The Schedules form asks the person, before the first run, for each host, key and path the manifest names. Name hosts exactly: one named by a pattern is asked in the run, which stops there.
- Put the outside world behind a trait and test the rest with recorded answers.

## Manifest Essentials

`cyfr-manifest.json`:
- `caps.egress.domains` — the domains the reagent may reach
- `caps.storage.paths` and `actions` — the files it keeps, under `data/`
- `needs` — the keys and secrets it needs, each by name and kind
- `dependencies.static` — the reagents it calls, each a `ref` and a `reason`
- `examples` — sample arguments, keyed by a function's canonical name

Read and write it with `source`; its next run asks its person for what is new.

## Reference

Before writing or modifying reagent code: `aqua(action: "get", name: "reagent-guide")`.
It holds the template, the `cyfr:host` world and its imports, Cargo.toml
setup, how callers' JSON meets a function's types, the manifest schema,
policy reference and error fixes.
