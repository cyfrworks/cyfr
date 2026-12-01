<!-- SPDX-License-Identifier: Apache-2.0 -->
<!-- Copyright 2026 CYFR Works Inc. -->

# embedding fixtures

Two libraries and a reagent that embeds them, built from Rust as CYFR's
builder builds a reagent whose manifest names `embeds`
(`Prima.Manifest.Embeds`): each library alone, then the reagent with each
library's WIT laid at `wit/deps/embeds-1/` and `wit/deps/embeds-2/`, then
`wac plug` composing both into it. `build.sh` says how; it needs the
pinned rustc and `_tools/wac` (`scripts/wac.sh install _tools`).

| File | Package | Is |
|---|---|---|
| `indicators.wasm` | `test:indicators@0.1.0` | a library exporting `api`: `ema`, a moving average, and `grow`, which grows its memory by up to a count of pages until refused |
| `stats.wasm` | `test:stats@0.1.0` | a library exporting `api`: `mean`, and the same `grow` |
| `embedder.wasm` | `test:embedder@0.1.0` | the reagent with both composed into it, exporting `api`: `ema` and `mean`, each answered by its library, and `fill`, which grows the indicators library's memory, then the stats library's, then its own, each by up to its count of pages until refused, and answers the three sizes in pages |

`embedder.wasm` holds three memories, one for each of its components, and
each library's bytes nested in it verbatim, so its digest pins
(`sha256:` of `indicators.wasm` and of `stats.wasm`) are found among its
nested components. The libraries import nothing of CYFR's. The tests
that use them are the runner crate's (`apps/locus/runner/tests/`), the
runtime image suite's `memory.py`, Prima's (`Prima.WasmTest`,
`Prima.ReagentFeaturesTest`) and CYFR's embedding test.
