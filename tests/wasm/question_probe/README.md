<!-- SPDX-License-Identifier: Apache-2.0 -->
<!-- Copyright 2026 CYFR Works Inc. -->

# question-probe

A reagent (`wit/question_probe.wit`, which includes
`cyfr:host/reagent@1.0.0`) that asks its person before each statement it
is handed, through `cyfr:host/ask`, and reports what it was told. It does
nothing outside itself: a statement it is allowed to run is reported
`allowed` and touched no further. The card proof (`tests/card-proof/`)
publishes it with a manifest that declares two actions
(`tests/teller-proof/registry.mjs`), beside the document of its functions
(`tests/teller-proof/question_probe.json`), and answers what it asks. The
keeper's tests run it too (`apps/locus/keeper/internal/runtime/`), and
[the reagent guide](../../../seed/entries/local/s/cyfr/1.2.0/skills/builder/references/reagent-guide.md) (`cyfr:host/ask` — asking
before an action) shows its source as the worked example.

```jsonc
// What its manifest says beside its name and version: each action, by name.
{"asks": ["delete_table", "delete_rows"]}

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
`denied`, `invalid` or `unavailable`, the cases of
`outcome`.

## Rebuilding

The binary is checked in; rebuild whenever `src/lib.rs`, `wit/`,
`Cargo.toml` or `Cargo.lock` changes, and record the digests the build
prints below. `scripts/check-test-wasm.sh` holds the binary to its source.
`wit/deps/cyfr-host/host.wit` is a copy of the repository's `wit/host.wit`.

```sh
tests/wasm/question_probe/build.sh          # build and write
tests/wasm/question_probe/build.sh --check  # build and compare
```

`build.sh` builds with `tests/wasm/build-fixture.sh`,
which says how.

## Digests

```
src/lib.rs          sha256:4446962693b708349bac4b7458c59ddf1c198d9324375bcb5551f71cfcb8b02d
Cargo.lock          sha256:674f06b5033f3c930c8c884b9ace9a64799e6b456be276d2bf6a5f474dbabe1c
question_probe.wasm sha256:1ce3454879beb6271cca83bcd9c28995fa16b13a3eb4b333f16c64304809f4e2
```
