<!-- SPDX-License-Identifier: Apache-2.0 -->
<!-- Copyright 2026 CYFR Works Inc. -->

# Test WASM files

CYFR's suite's WebAssembly fixtures.

| File | Is |
|---|---|
| `guests/` | three reagents written by hand, each built from the `.wat` named for it and its own WIT folder (`guests/wit/<guest>/`) by `guests/build.sh`, and read through `Cyfr.Test.Guests`: `reagent.wasm` (`local:reagent`), whose `api#run` answers `{"ran": true}` or traps when its `trap` argument is true, `echo.wasm` (`local:echo`), whose `api#echo` answers the arguments it received, and `watch.wasm` (`local:watch`), whose `api#look` answers the `news` or the error it is given |
| `chat_fixture/` | a reagent exporting `model:chat/chat@1.0.0` that plays the script its request carries, built from Rust; its README says how |
| `step_stub/` | a reagent exporting `model:chat/chat@1.0.0` that answers at once, for timing the host's path of a model step, built from Rust; its README says how |
| `build-fixture.sh` | builds a Rust fixture from its directory's `src/lib.rs`, `Cargo.lock` and `wit/`, with its own `Cargo.toml` or, as the builder does for a crate that carries none, the canonical one (`Prima.CargoToml`): `chat_fixture/build.sh`, `step_stub/build.sh`, `tests/wasm/probe/build.sh`, `tests/wasm/question_probe/build.sh` and `apps/cyfr/test/integration/runtime/support/test_wasm/nested_probe/build.sh` each call it with their name and directory, and keep their `--check` |

Each guest keeps the WIT folder it is built from beside it, the folder a
test publishes with the binary: its own world, which includes CYFR's
`cyfr:host/reagent@1.0.0`, and a copy of CYFR's WIT under
`wit/deps/cyfr-host/`. A guest exporting `model:chat` keeps a copy of the
model reagents' `chat.wit`. The cross-language drift test holds every copy
to its original, byte for byte.

`guests/build.sh` builds each guest with `_tools/wasm-tools` at the
version `scripts/wasm-tools.sh` pins, and nothing else, and refuses a
missing or other `wasm-tools`, naming `scripts/wasm-tools.sh install
_tools`: the core module is parsed, stripped of its custom sections,
given its world's WIT from its own folder and made a component, which
records the version of the tool that made it. Rebuild whenever a `.wat`
or a guest's WIT changes or the pin moves; `guests/build.sh --check`
compares a fresh build with what is checked in.

`scripts/check-test-wasm.sh` checks that each guest and each Rust fixture
is its source's build (`--wat-only` skips the Rust builds, for a host
without their toolchain). `build-fixture.sh` refuses a missing or other
toolchain, naming it.
