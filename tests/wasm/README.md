<!-- SPDX-License-Identifier: Apache-2.0 -->
<!-- Copyright 2026 CYFR Works Inc. -->

# Test WASM files

The WebAssembly guests the runner's tests, the Go runtime's, the core's
end-to-end tests and the image suites run, each checked in beside the
WebAssembly text it is built from.

| File | World | Is |
|---|---|---|
| `math.wasm` | none | a core module exporting `sum` and `multiply`, each over two i32s, for the engine's and registration's refusal of a core module |
| `echo.wasm` | `hostile` (`hostile/wit/`) | a reagent whose `compute`, at the world's root, answers its `input` unchanged |
| `spin.wasm` | `hostile` (`hostile/wit/`) | a reagent whose `compute`, at the world's root, never returns, so only the run's budget ends it, which the runner holds it to |
| `probe/` | its own, `wit/probe.wit` | the runner's test reagent, built from Rust, whose functions drive the imports of `cyfr:host` as a test asks; its `build.sh` says how it is built |
| `question_probe/` | its own, `wit/question_probe.wit` | a reagent, built from Rust, whose `api#run` asks its person before each statement it is handed (`cyfr:host/ask`) and answers what became of each; its README says how it is built |
| `embed/` | their own | two libraries and a reagent that embeds them, built from Rust and composed with wac; its README says how |
| `hostile/` | `hostile` (`hostile/wit/`) | reagents that push against the engine's bounds or use a refused feature, with their own `build.sh` and README |

## Rebuilding

`build.sh` builds each binary from its `.wat` with `_tools/wasm-tools` at
the version `scripts/wasm-tools.sh` pins, and nothing else; it refuses a
missing or other `wasm-tools`, naming `scripts/wasm-tools.sh install
_tools`. A core module is parsed and stripped of its custom sections;
`echo` and `spin` are then given the world of `hostile/wit/` and made
components, which record the version of the tool that made them.
Rebuild whenever a `.wat` or `hostile/wit/` changes or the pin moves;
`build.sh --check` compares a fresh build with what is checked in, and
`scripts/check-test-wasm.sh` runs it.

```sh
tests/wasm/build.sh           # build and write
tests/wasm/build.sh --check   # compare only
```
