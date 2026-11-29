<!-- SPDX-License-Identifier: Apache-2.0 -->
<!-- Copyright 2026 CYFR Works Inc. -->

# step-stub

A `model/chat@1` catalyst (`cyfr:catalyst` world) that answers at once, so
`Cyfr.Test.StepBench` and `mix cyfr.bench.step` time the host's path of a
turn's model step rather than a provider's. It reads no credential.

Input selects the operation:

```jsonc
{"operation": "describe", "params": {}}                  // capabilities
{"operation": "describe", "params": {"model": "…"}}      // + a 1,000,000-token window
{"operation": "models",   "params": {}}
{"operation": "chat",     "params": {…}}                 // emits four text.delta, usage
                                                         // and stop, and answers one
                                                         // text block
```

A `chat` whose last user message's text is a JSON object naming
`bench_fetch` first makes that request through `cyfr:http/fetch`, before
its first delta, and refuses with the host's error, or `http_error`,
unless it is answered 200. The text is the object whole, or the object
after a display name and `": "`, as the turn loop writes a line where
several people talk; it is split at the first `": "`, since a display
name holds none. The bench sends its request that way, as its turn's
message:

```jsonc
{"bench_fetch": {"method": "GET", "url": "http://127.0.0.1:…/one-byte",
                 "connection": "api_key"}}               // attached mode only
```

Any other `chat`, a person's words or a `chat` with no messages, makes no
request and answers the same.

The bench registers it as `catalyst:local.step-stub:0.1.0` with an
`api_key` need whose field is `STUB_API_KEY`, which CYFR attaches to a
request naming the need as its `connection`. The masking suites register
it with a disclose-only need, bound to a disclosed entry whose field and
token CYFR hands each run, so both are in the run's masking set; the stub
writes their text and never reads them.

## Rebuilding

The binary is checked in; rebuild whenever `src/lib.rs` or `Cargo.lock`
changes, or the `catalyst` world it is built against (`wit/catalyst`,
the canonical `Cargo.toml`, `Prima.CargoToml`), and record the digests the build prints below: the step bench's
test holds `src/lib.rs`, `Cargo.lock` and `step_stub.wasm` to them, so a
source change without a rebuild fails.

```sh
apps/cyfr/test/support/test_wasm/step_stub/build.sh          # build and write
apps/cyfr/test/support/test_wasm/step_stub/build.sh --check  # build and compare
```

`build.sh` lays the crate out in a scratch directory with the canonical `Cargo.toml` (`Prima.CargoToml.template()`) and the
catalyst world's WIT (`wit/catalyst`), builds it `--locked` to `Cargo.lock`
with `cargo build --release --target wasm32-wasip2`, and remaps
the scratch directory and the Cargo home out of the paths rustc embeds, so
the bytes carry nothing of where they were built. `build.sh` runs
`apps/cyfr/test/support/test_wasm/build-fixture.sh`, the one pin of the
toolchain (rustc and its `wasm32-wasip2` target), which
refuses a missing or other one by name.

It reads crates.io for the crates `Cargo.lock` names.

## Digests

```
src/lib.rs     sha256:a751d715230d841d3c3bc48f2ee39b7ee97a994d049f6c94cf305beefcb0f992
Cargo.lock     sha256:ffbbca29e41fa0f156304471e038055c13740c2e9b3d9dbdcded59be5d168054
step_stub.wasm sha256:297e882b8eaa0eed73a26283767dcf4f74ab0433cd67d221a7f2e79497bf800b
```
