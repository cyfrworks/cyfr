<!-- SPDX-License-Identifier: Apache-2.0 -->
<!-- Copyright 2026 CYFR Works Inc. -->

# question-probe

A catalyst (`cyfr:catalyst` world) that asks its person before each
statement it is handed, through `cyfr:question/ask`, and reports what it
was told. It does nothing outside itself: a statement it is allowed to run
is reported `allowed` and touched no further. CYFR's tests publish it with
a manifest that declares two actions, and `component-guide.md` ("Asking
before an action") shows its source as the worked example.

```jsonc
// The manifest the tests publish it with, beside its name and version:
{"type": "catalyst",
 "asks": [{"name": "delete_table", "title": "delete a table"},
          {"name": "delete_rows",  "title": "delete rows from a table"}]}

// Its input: each statement is asked about on its own, in order.
{"operation": "run", "params": {"statements": ["DROP TABLE users", "DELETE FROM logs WHERE id = 7"]}}

// Its output: what each ask was answered.
{"status": 200, "data": {"results": [{"statement": "DROP TABLE users", "answer": "allowed"}, …]}}
```

It reads a statement only when it is exactly one of two shapes, its words
separated by single spaces: `DROP TABLE <table>`, asked under
`delete_table`, and `DELETE FROM <table> WHERE id = <id>`, asked under
`delete_rows`, a table's name being a lowercase letter then lowercase
letters, digits and underscores, and an id one to eighteen digits. Any
other statement, two statements joined, a clause it does not read, is
`declined` and nobody is asked. An answer is otherwise `allowed`,
`denied`, `unattended`, `invalid` or `unavailable`.

## Rebuilding

The binary is checked in; rebuild whenever `src/lib.rs` or `Cargo.lock`
changes, or the `catalyst` world it is built against (`wit/catalyst`,
the canonical `Cargo.toml`, `Prima.CargoToml`), and record the digests the build
prints below.

```sh
apps/locus/test/support/runtime/test_wasm/question_probe/build.sh          # build and write
apps/locus/test/support/runtime/test_wasm/question_probe/build.sh --check  # build and compare
```

`build.sh` runs `apps/cyfr/test/support/test_wasm/build-fixture.sh`, the
suites' one recipe for a Rust fixture, which
lays the crate out with the canonical `Cargo.toml` (`Prima.CargoToml.template()`) and the catalyst world's WIT, and
is the one pin of the toolchain.

## Digests

```
src/lib.rs          sha256:47a6ab7676eefe361b1d437cb5cedbbf1259b51d17f0f0e7fec2aba320befd49
Cargo.lock          sha256:ffbbca29e41fa0f156304471e038055c13740c2e9b3d9dbdcded59be5d168054
question_probe.wasm sha256:24733ad42020a0a6d9f986800c80e7fde3dae5283d6f4914640ad0683dd1c0b6
```
