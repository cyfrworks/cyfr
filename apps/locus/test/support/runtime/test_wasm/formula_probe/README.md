<!-- SPDX-License-Identifier: Apache-2.0 -->
<!-- Copyright 2026 CYFR Works Inc. -->

# formula-probe

A formula (`cyfr:formula` world) that makes the invoke calls its input
lists, in order, and answers every answer as it came. It does nothing
else. The runner crate's tests run it (`apps/locus/runner/tests/formula.rs`)
with the scripts their cases need: children called, spawned and streamed,
tasks awaited, polled and cancelled, and requests that do not read.

```jsonc
// Its input: each step one of the eight invoke functions and its argument,
// passed as it is when it is a string and as its JSON text otherwise.
{"steps": [{"fn": "spawn", "arg": {"tool": "execution", "action": "run", "args": {"reference": "…"}}},
           {"fn": "await", "arg": "task_1"},
           {"fn": "call",  "arg": "not json"}]}

// Its output: each answer as its JSON value, or as its text when it is no JSON.
{"answers": [{"task_id": "task_1"}, {"status": "completed", "output": {…}, "task_id": "task_1"}, …]}
```

The functions are `call`, `spawn`, `await`, `await-all`, `await-any`,
`poll`, `cancel` and `emit`; a step naming another answers
`{"probe_error": …}` and calls nothing.

## Rebuilding

The binary is checked in; rebuild whenever `src/lib.rs` or `Cargo.lock`
changes, or the `formula` world it is built against (`wit/formula`,
the canonical `Cargo.toml`, `Prima.CargoToml`), and record the digests the build
prints below.

```sh
apps/locus/test/support/runtime/test_wasm/formula_probe/build.sh          # build and write
apps/locus/test/support/runtime/test_wasm/formula_probe/build.sh --check  # build and compare
```

`build.sh` runs `apps/cyfr/test/support/test_wasm/build-fixture.sh`, the
suites' one recipe for a Rust fixture, which lays the crate out with the
canonical `Cargo.toml` (`Prima.CargoToml.template()`) and
the formula world's WIT, and is the one pin of the toolchain.

## Digests

```
src/lib.rs         sha256:52ff74f29c4e4899ba1ab8002b748a1938e794cbc0f4b0faa83bc008d90c7cc9
Cargo.lock         sha256:ffbbca29e41fa0f156304471e038055c13740c2e9b3d9dbdcded59be5d168054
formula_probe.wasm sha256:0ce86a5ad63dedee78a905382c8d892bb468dbf792fc599182724af67ca4fd78
```
