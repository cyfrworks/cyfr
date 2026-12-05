<!-- SPDX-License-Identifier: Apache-2.0 -->
<!-- Copyright 2026 CYFR Works Inc. -->

# nested-probe

A reagent (`wit/nested-probe.wit`, package `local:nested-probe`) that
drives `cyfr:host/invoke`, `events` and `clock` on command, used by
`Cyfr.Test.NestedExecution` to make **real** nested runs in tests. It
exports two functions, under the plain-named interface `api`:

- `api#echo(input)` answers `input`, a JSON document as text, calling
  nothing.
- `api#steps(steps)` runs its steps in order and answers one result per
  step, as CYFR answered it: a call's answer for `call` and `wait`, none
  for the other steps, or CYFR's error, each in the JSON form of
  `result<option<json>, error>`.

```jsonc
{"function": "api#steps", "args": {"steps": [
  {"call": {"run": {"reference": "r:local.nested-probe:0.1.0",
                    "function": "api#echo", "args": "{\"input\":\"{}\"}",
                    "need": null, "connection": null}}},
  {"start": {"tool": {"name": "notes", "action": "list", "args": "{}"}}},
  {"wait": 1},                      // the call step 1 began
  {"start": {…}}, {"drop": 3},      // dropping a begun call stops it
  {"emit": "{\"probe\":true}"},
  {"sleep": 50},
  "trap"                            // the run fails as it runs, every call
]}}                                 // begun and not settled outstanding
```

A call is `invoke.run`'s `child` (`run`) or `invoke.tool`'s arguments
(`tool`). `start` makes its call and goes on, so calls begun one after
another run side by side until a `wait` or `drop` names each by the index
of the step that began it. A call begun and neither waited for nor dropped
is dropped when the steps end. A `wait` or `drop` that names no `start`
still outstanding traps. A chain of nested runs is a `call` of the probe's
own `api#steps` whose arguments hold the next level's steps.

## Rebuilding

The binary is checked in; rebuild whenever `src/lib.rs`, `Cargo.lock` or
`wit/` changes, or the canonical `Cargo.toml` (`Prima.CargoToml`), and
record the digests the build prints below: the probe's test holds
`src/lib.rs`, `Cargo.lock` and `nested_probe.wasm` to them, so a source
change without a rebuild fails.

```sh
apps/cyfr/test/integration/runtime/support/test_wasm/nested_probe/build.sh          # build and write
apps/cyfr/test/integration/runtime/support/test_wasm/nested_probe/build.sh --check  # build and compare
```

`build.sh` lays the crate out in a scratch directory with the canonical
`Cargo.toml` (`Prima.CargoToml.template()`) and the probe's `wit/`, builds
it `--locked` to `Cargo.lock` with `cargo build --release --target
wasm32-wasip2`, and remaps the scratch directory and the Cargo home out of
the paths rustc embeds, so the bytes carry nothing of where they were
built. `build.sh` runs `apps/cyfr/test/support/test_wasm/build-fixture.sh`,
the one pin of the toolchain (rustc and its `wasm32-wasip2` target), which
refuses a missing or other one by name.

It reads crates.io for the crates `Cargo.lock` names.

## Digests

```
src/lib.rs        sha256:59ed73c22ceac9c86a20dd47b9693b7425271465bb005230de5b1921b482e73a
Cargo.lock        sha256:77a9e6640f568e934f99a1c3771201f849075bb2f4065db70261eb75c2f62172
nested_probe.wasm sha256:6cd0b6c367c6ca9eab76d5ebb34c91aba7b0f0a6d28d2c2698a2a97e30981a41
```
