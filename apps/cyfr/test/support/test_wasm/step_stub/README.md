<!-- SPDX-License-Identifier: Apache-2.0 -->
<!-- Copyright 2026 CYFR Works Inc. -->

# step-stub

A reagent exporting `model:chat/chat@1.0.0`, the model reagents' own
interface (`wit/chat.wit`, a copy of the openai entry's), that answers at
once, so `Cyfr.Test.StepBench` and `mix cyfr.bench.step` time the host's
path of a turn's model step rather than a provider's. It reads no
credential.

- `describe` answers what it can do, and a 1,000,000-token window for any
  model named.
- `models` lists `step-stub`.
- `chat` emits four `text.delta`, `usage` and `stop` on its run's stream
  and answers one text block.

A `chat` whose last user message's text is a JSON object naming
`bench_fetch` first sends that request through `cyfr:host/http`, before
its first delta, reads its body to the end, and declines it
`provider-error`, with CYFR's sentence or the status, unless it is
answered 200 whole. The text is the object whole, or the object after a
display name and `": "`, as the turn loop writes a line where several
people talk; it is split at the first `": "`, since a display name holds
none. The bench sends its request that way, as its turn's message:

```jsonc
{"bench_fetch": {"method": "GET", "url": "http://127.0.0.1:…/one-byte",
                 "connection": "api_key"}}               // attached mode only
```

`method` is `GET` (when none is given) or `POST`. Any other `chat`, a
person's words or a `chat` with no messages, sends nothing and answers the
same.

The bench registers it as a reagent with an `api_key` need whose field is
`STUB_API_KEY`, which CYFR attaches to a request naming the need as its
`connection`. The masking suites register it with a disclose-only need,
allowed with a disclosed entry whose field and token CYFR hands each run, so
both are in the run's masking set; the stub writes their text and never
reads them.

## Rebuilding

The binary is checked in; rebuild whenever `src/lib.rs`, `Cargo.toml`,
`Cargo.lock` or `wit/` changes, and record the digests the build prints
below: the step bench's test holds `src/lib.rs`, `Cargo.lock` and `step_stub.wasm` to them, so a
source change without a rebuild fails.

```sh
apps/cyfr/test/support/test_wasm/step_stub/build.sh          # build and write
apps/cyfr/test/support/test_wasm/step_stub/build.sh --check  # build and compare
```

`build.sh` lays the crate out in a scratch directory with its own
`Cargo.toml` (the canonical template, `Prima.CargoToml`, and `serde_json`,
which reads the bench's request and writes the events) and the stub's
`wit/`, builds
it `--locked` to `Cargo.lock` with `cargo build --release --target
wasm32-wasip2`, and remaps the scratch directory and the Cargo home out of
the paths rustc embeds, so the bytes carry nothing of where they were
built. `build.sh` runs `apps/cyfr/test/support/test_wasm/build-fixture.sh`,
the one pin of the toolchain (rustc and its `wasm32-wasip2` target), which
refuses a missing or other one by name.

It reads crates.io for the crates `Cargo.lock` names.

## Digests

```
src/lib.rs     sha256:e122a11e2afc4eeff0cddcd0010dec168d9260f9ff86c8b0fa380a9363b3421f
Cargo.lock     sha256:d8ef3ca19ed1d0ac7a5098bd512d005e28fabf849304ad833df6ec5b4a272489
step_stub.wasm sha256:098f321f6a111d9a9fab89bb02d9195a009873823cae7e1b3dda60574da2490e
```
