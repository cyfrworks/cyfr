<!-- SPDX-License-Identifier: Apache-2.0 -->
<!-- Copyright 2026 CYFR Works Inc. -->

# Test WASM files

The WebAssembly guests that tests run: the runner's
(`apps/locus/runner/tests/`), the keeper's (`apps/locus/keeper/internal/`),
Compendium's, the image suites and the proofs. Each is checked in beside the
source it is built from.

| File | World | Is |
|---|---|---|
| `math.wasm` | none | a core module exporting `sum` and `multiply`, each over two i32s: valid WebAssembly that is no component, which the runner refuses as it compiles it |
| `echo.wasm` | `hostile` (`hostile/wit/`) | a reagent whose `compute`, at the world's root, answers its `input` unchanged |
| `spin.wasm` | `hostile` (`hostile/wit/`) | a reagent whose `compute`, at the world's root, never returns, so only the run's budget ends it, which the runner holds it to |
| `probe/` | its own, `wit/probe.wit` | the runner's test reagent, built from Rust, whose functions drive the imports of `cyfr:host` as a test asks; its `build.sh` says how it is built |
| `question_probe/` | its own, `wit/question_probe.wit` | a reagent, built from Rust, whose `api#run` asks its person before each statement it is handed (`cyfr:host/ask`) and answers what became of each; its README says how it is built |
| `chat_fixture/` | the model reagents', `wit/chat.wit` | a reagent, built from Rust, whose `chat` plays the script its request carries; its README says what a script may do |
| `step_stub/` | the model reagents', `wit/chat.wit` | a reagent, built from Rust, whose `chat` answers at once with the same few words; its README says how it is built |
| `embed/` | their own | two libraries and a reagent that embeds them, built from Rust and composed with wac; its README says how |
| `hostile/` | `hostile` (`hostile/wit/`) | reagents that push against the engine's bounds or use a refused feature, with their own `build.sh` and README |
| `json_form/` | their own, a `.wit` beside each | components made from `contracts/vectors/json_form.json`, which the runner's JSON boundary is held to and which are never run; `json_form/build.sh` says how |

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

Each folder has a `build.sh` of its own that takes the same `--check`. The Rust
guests are built by one release of Rust, which `build-fixture.sh` names, and
`embed/build.sh` for its own. `scripts/check-test-wasm.sh` holds every binary
here to its source.
