<!-- SPDX-License-Identifier: Apache-2.0 -->
<!-- Copyright 2026 CYFR Works Inc. -->

# step-stub

A reagent exporting `model:chat/chat@1.0.0`, the model reagents' own
interface (`wit/chat.wit`, a copy of the openai entry's), that answers at
once: what a run of it takes is the host's and never a provider's. It reads
no credential. The runtime image's suite runs it as `r:local.step-stub`
(`tests/locus-runtime-image/runners.py`), for a run whose events the control
plane stops taking.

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
none:

```jsonc
{"bench_fetch": {"method": "GET", "url": "http://127.0.0.1:…/one-byte",
                 "connection": "api_key"}}   // the need whose key CYFR attaches, if any
```

`method` is `GET` (when none is given) or `POST`. Any other `chat`, a
person's words or a `chat` with no messages, sends nothing and answers the
same. The suite sends it one that says "hello".

## Rebuilding

The binary is checked in; rebuild whenever `src/lib.rs`, `Cargo.toml`,
`Cargo.lock` or `wit/` changes, and record the digests the build prints
below. `scripts/check-test-wasm.sh` holds the binary to its source, so a
source change without a rebuild fails.

```sh
tests/wasm/step_stub/build.sh          # build and write
tests/wasm/step_stub/build.sh --check  # build and compare
```

`build.sh` runs `tests/wasm/build-fixture.sh`. That lays the crate out in a
scratch directory, builds it `--locked` to `Cargo.lock` with `cargo build
--release --target wasm32-wasip2`, and remaps the scratch directory and the
Cargo home out of the paths rustc embeds, so the bytes carry nothing of
where they were built. It has the one pin of the toolchain (rustc and its
`wasm32-wasip2` target), and refuses a missing or other one by name.

It reads crates.io for the crates `Cargo.lock` names.

## Digests

```
src/lib.rs     sha256:e122a11e2afc4eeff0cddcd0010dec168d9260f9ff86c8b0fa380a9363b3421f
Cargo.lock     sha256:d8ef3ca19ed1d0ac7a5098bd512d005e28fabf849304ad833df6ec5b4a272489
step_stub.wasm sha256:098f321f6a111d9a9fab89bb02d9195a009873823cae7e1b3dda60574da2490e
```
