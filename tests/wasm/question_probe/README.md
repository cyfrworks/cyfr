<!-- SPDX-License-Identifier: Apache-2.0 -->
<!-- Copyright 2026 CYFR Works Inc. -->

# question-probe

A reagent (`wit/question_probe.wit`, which includes
`cyfr:host/reagent@1.0.0`) that asks its person before each statement it
is handed, through `cyfr:host/ask`, and reports what it was told. It does
nothing outside itself: a statement it is allowed to run is reported
`allowed` and touched no further. CYFR's tests publish it with a manifest
that declares two actions, and `component-guide.md` ("Asking before an
action") shows its source as the worked example.

```jsonc
// The manifest the tests publish it with, beside its name and version:
{"asks": [{"name": "delete_table", "title": "delete a table"},
          {"name": "delete_rows",  "title": "delete rows from a table"}]}

// Its one function, api#run: each statement is asked about on its own, in order.
{"function": "api#run", "args": {"statements": ["DROP TABLE users", "DELETE FROM logs WHERE id = 7"]}}

// Its result, list<asked>: what each statement came to.
[{"statement": "DROP TABLE users", "answer": "allowed"}, …]
```

It reads a statement only when it is exactly one of two shapes, its words
separated by single spaces: `DROP TABLE <table>`, asked under
`delete_table`, and `DELETE FROM <table> WHERE id = <id>`, asked under
`delete_rows`, a table's name being a lowercase letter then lowercase
letters, digits and underscores, and an id one to eighteen digits. Any
other statement, two statements joined, a clause it does not read, is
`declined` and nobody is asked. An answer is otherwise `allowed`,
`denied`, `unattended`, `invalid` or `unavailable`, the cases of
`outcome`.

## Rebuilding

The binary is checked in; rebuild whenever `src/lib.rs`, `wit/`,
`Cargo.toml` (the canonical one, `Prima.CargoToml`) or `Cargo.lock`
changes, and record the digests the build prints below.
`wit/deps/cyfr-host/host.wit` is a copy of the repository's `wit/host.wit`.

```sh
tests/wasm/question_probe/build.sh          # build and write
tests/wasm/question_probe/build.sh --check  # build and compare
```

`build.sh` builds with plain Cargo for `wasm32-wasip2`, `--locked`, at
rustc 1.93.0, the toolchain the suites' Rust fixtures are built with, in
a scratch directory whose path is remapped out of what rustc embeds.

## Digests

```
src/lib.rs          sha256:a35e5d1574e78ebeb6760586626c767074fd67d095251ad2064953998ab50742
Cargo.lock          sha256:2d3cf0870a2747a637eed8a98a675018ea2d92ba1b9a92979d6345fbaf69247c
question_probe.wasm sha256:d7bf65db6cad7c00f6f709ce3f9fe06dbd343f8efa82456f5e8d8e9957ba2950
```
