<!-- SPDX-License-Identifier: Apache-2.0 -->
<!-- Copyright 2026 CYFR Works Inc. -->

# chat-fixture

A reagent exporting `model:chat/chat@1.0.0`, the model reagents' own
interface (`wit/chat.wit`, a copy of the openai entry's), whose `chat`
plays the script its request carries and reports what it was given, so a
test drives everything a model reagent can emit and answer through the
real engine, the wire and a turn. It holds no test logic: the events, the
answer, a decline, a trap, a wait and the one request a step may make are
all the script's. Nothing is dialled but that request. It is test support
and never seed media. `Cyfr.Test.ChatFixture` lays it as `r:local.openai`
at a test version, since Aqua's brains are a fixed list of names, with an
`api_key` need whose field is `FIXTURE_API_KEY`, in one of two modes the
test names: `disclosed`, where the need declares no attach rule and the
fixture reads the key bound to it, or `attach`, where the need attaches
the key as `x-api-key` to a loopback upstream the helper owns, and the
fixture never reads it.

`describe` answers what it can do, and a 1,000,000-token window for any
model named; `models` lists `chat-fixture`. Neither reads a key.

## The script

The script is a JSON object in a fenced block, opened by
`` ```chat-fixture `` and closed by `` ``` ``, in a `text` block of a
`user` message of the request: a person's own line, which is what a turn
sends a brain. The last block of the last `user` message that carries one
is the script (a turn that left the model nothing to read is followed by
the person's next line in the same `user` message), and the step played is
`steps[n]` where `n` is how many `assistant` messages follow that message,
so each `chat` of a turn plays the next step with nothing kept between
calls. A request with no script plays a greeting: two `text.delta`,
`usage`, `stop`, and one text block. A script that is not JSON, that has
no step `n`, or whose answer or decline is not in its type's JSON form, is
declined `invalid-request`.

```jsonc
{"steps": [
  {
    "attached_request": {           // first, through cyfr:host/http, on the
      "method": "POST",             // connection `api_key` (unless it names
      "url": "http://127.0.0.1:…/v1/…", // its own); then the step plays on
      "headers": {"content-type": "application/json"},
      "body": "…"
    },
    "emit": [                       // in order, through cyfr:host/events
      {"type": "text.delta", "text": "Looking."},
      {"type": "tool_call.start", "index": 0, "id": "c1", "name": "notes"},
      {"$repeat": 3, "event": {"type": "text.delta", "text": "."}}
    ],
    "sleep_ms": 0,                  // then wait this long, through cyfr:host/clock
    "then": "trap",                 // then trap, answering nothing
    "report": "answer",             // or answer the report as the answer's text
    "decline": {"kind": "rate-limited", "message": "…", "provider": null},
                                    // or decline, in `declined`'s JSON form
    "answer": {"model": "…", "content": [{"text": "…"}], "stop-reason": "end-turn",
               "usage": {"input-tokens": 1, "output-tokens": 2,
                         "cache-read-tokens": 0, "cache-write-tokens": 0}}
                                    // or answer this, in `response`'s JSON form
  }
]}
```

A step with an `attached_request` plays in attach mode: CYFR attaches the
key to the request, and the fixture reads no key, so the key words below
play as nothing in that step. CYFR's error on the request ends the step as
the chat's `declined`, `provider-error` with CYFR's sentence and, as the
provider's account, the error's JSON form; nothing is emitted. A step
without one reads `FIXTURE_API_KEY` first, as a reagent holding a
disclosed key does, and is declined `secret-denied` when it cannot.

An event is emitted as it stands: the fixture checks nothing about it.
Three words are the fixture's own, in `emit`, `decline` and `answer`
alike:

| Word | Played as |
|------|-----------|
| `{{key}}` in a string | the bound key |
| `{{key:a:b}}` in a string | the key's bytes `a..b`; either bound may be left out |
| `{"$fill": text, "bytes": n}` as a value | `text` repeated to `n` bytes |

so a script names the key without holding it, and an event past the size
bound is made in the guest. An `emit` item `{"$repeat": n, "event": {…}}`
emits the event `n` times.

## The report

A step that answers or declines first emits its report as the last event
on its run's stream:

```jsonc
{
  "type": "fixture.report",
  "step": 0,
  "received": {…},                  // the request whole, in its JSON form
  "emitted": [                      // one per emit item, in order: CYFR's
    "ok",                           // answer in `result<_, error>`'s JSON form
    {"err": {"refused": {"kind": "…", "message": "…", "remediation": null}}},
    {"repeat": 3, "accepted": 3, "refused": 0, "first_refusal": null}
  ],
  "attached": {"status": 200, "headers": [["content-type", "…"]], "body": "…"}
                                    // the attached request's answer, in
                                    // attach mode alone
}
```

A step whose events used up the run's emit budget could not emit it: a
step with `"report": "answer"` answers the report, without its `type`, as
its answer's one text block instead, and emits nothing more.

## Rebuilding

The binary is checked in; rebuild whenever `src/lib.rs`, `Cargo.toml`,
`Cargo.lock` or `wit/` changes, and record the digests the build prints
below: the contract test holds
`src/lib.rs`, `Cargo.lock` and `chat_fixture.wasm` to them, so a source
change without a rebuild fails.

```sh
apps/cyfr/test/support/test_wasm/chat_fixture/build.sh          # build and write
apps/cyfr/test/support/test_wasm/chat_fixture/build.sh --check  # build and compare
```

`build.sh` lays the crate out in a scratch directory with its own
`Cargo.toml` (the canonical template, `Prima.CargoToml`, and `serde_json`,
which reads the script and writes the report) and the fixture's `wit/`,
builds it `--locked` to `Cargo.lock` with `cargo build --release --target
wasm32-wasip2`, and remaps the scratch directory and the Cargo home out of
the paths rustc embeds, so the bytes carry nothing of where they were
built. `build.sh` runs `apps/cyfr/test/support/test_wasm/build-fixture.sh`,
the one pin of the toolchain (rustc and its `wasm32-wasip2` target), which
refuses a missing or other one by name.

It reads crates.io for the crates `Cargo.lock` names.

## Digests

```
src/lib.rs        sha256:86d93dba57175c3459e9b4fef49907a06416c1496fdb1c05b86e6eb200f20ace
Cargo.lock        sha256:377ee4191bc7886a28a7680d9db591a9568857aaa82bfc880a4198939e935cb0
chat_fixture.wasm sha256:0e5bb3f5329c0a934c1a3750ed2c2caa06baf7d47950cc5ae303d08bf6a26bad
```
