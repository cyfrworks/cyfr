<!-- SPDX-License-Identifier: Apache-2.0 -->
<!-- Copyright 2026 CYFR Works Inc. -->

# hostile guests

Components written in WebAssembly text that push against what the engine
lets one run hold (the runner's store, `apps/locus/runner`), what WASI
hands it, that trap, or that use a feature the runner's engine refuses
(`engine::REFUSED`). Each is a reagent of one world, `hostile` in
`wit/hostile.wit`, which includes `cyfr:host/reagent@1.0.0` and exports
one function at the root, `compute: func(input: string) -> string`: a
caller calls it as `compute`, with its `input` a text, and reads the text
it returns. `wit/deps/cyfr-host/host.wit` is a copy of the repository's
`wit/host.wit`. Each `.wat` says what it does. The validator's own
defaults leave the features of `stackful_lift`, `async_cancel`,
`error_context`, `thread_index` and `legacy_try` off, so the check answers
each of them as invalid WebAssembly rather than as a refused feature's.
`contracts/vectors/reagent_features.json` says what each is answered, and is
held to by both who check: the runner as it compiles a reagent, and
Compendium as it takes one in (`crates/compendium/src/component.rs`). The
tests that run them are the runner crate's (`apps/locus/runner/tests/`).

| Guest | World | Does |
|---|---|---|
| `extra_memory` | `hostile` | declares a second linear memory, and would answer its input unchanged; the runner, counting what its instantiation would make, refuses it before its instantiation |
| `wide_table` | `hostile` | declares a table one element past the bound, and would answer its input unchanged; the store refuses its instantiation |
| `grower` | `hostile` | grows its memory and its table until refused, and answers `{"pages":P,"table":T}`, the sizes reached |
| `trapper` | `hostile` | traps on an input of 13 bytes, as `{"trap":true}` is, and answers `{"ran":true}` to any other |
| `exhaust` | `hostile` | grows its memory until refused, then reaches `unreachable`, as a Rust allocation failure does: out of memory at the store's bound |
| `exhaust_declared` | `hostile` | `exhaust` with a memory declaring its own maximum of 1 MiB, so the refusal is the component's own, not the store's |
| `async_lift` | `hostile` | lifts `compute` async with a callback, which the engine admits (`cm-async`); the callback exits without a `task.return`, so a call traps |
| `sync_lift` | `hostile` | `async_lift` lifted synchronously; admitted, and answers the empty text |
| `gc_alloc` | `hostile` | allocates a GC struct; refused for `gc` |
| `exception_throw` | `hostile` | throws a tag and catches it with `try_table`; refused for `exceptions` |
| `externref_table` | `hostile` | declares a table of `externref`; refused for `gc-types`, GC's reference types |
| `wide_arithmetic` | `hostile` | adds two 128-bit integers with `i64.add128` and answers `{"carried":true}`; admitted |
| `socket_probe` | `hostile`, beside WASI's sockets | opens a TCP and a UDP socket through WASI and answers `{"tcp":T,"udp":U}`, what the host said to each |
| `stackful_lift` | `hostile` | lifts `compute` async without a callback; refused for `cm-async-stackful` |
| `async_cancel` | `hostile` | `sync_lift` beside a `subtask.cancel` builtin marked `async`; refused for `cm-more-async-builtins` |
| `error_context` | `hostile` | `sync_lift` beside an `error-context.drop` builtin; refused for `cm-error-context` |
| `thread_index` | `hostile` | `sync_lift` beside a `thread.index` builtin; refused for `cm-threading` |
| `legacy_try` | `hostile` | runs a legacy `try` block with a `catch_all`; refused for `legacy-exceptions` |
| `nested_output` | `hostile` | answers its input's length in nested arrays: for N bytes, N `[` and then N `]` |
| `slow_validate` | `hostile`, beside an import `a` | imports an instance of 1,500 functions and instantiates a component of it 3,000 times, and its `compute` answers its input unchanged: slow to validate, for a run whose budget ends while the compile thread works |
| `cli_probe` | `hostile`, beside WASI's command line | reads its standard input, writes its input to its standard output and error, and answers `{"stdin":S,"stdout":W,"stderr":W,"args":A,"env":E}`, what each did and how many arguments and environment variables it has |
| `http_probe` | `hostile`, beside `wasi:http` | imports `wasi:http/outgoing-handler` and the types it names, and would answer `{"instantiated":true}`; refused at instantiation, no run being given `wasi:http` |
| `many_tables` | `hostile` | defines eleven tables over three core instances, one past the store's bound, the eleventh in the last, and would answer `{"ran":true}` |
| `many_instances` | `hostile` | makes eleven core instances, one past the store's bound, and would answer `{"ran":true}` |
| `memory_twice` | `hostile` | defines one linear memory in a module it instantiates twice, one memory past the store's bound, and would answer `{"ran":true}`; the runner, counting what its instantiation would make, refuses it before its instantiation |
| `atomic_fence` | `hostile` | `wide_arithmetic` with one `atomic.fence`; refused for `threads` |
| `shared_memory` | `hostile` | answers its input unchanged beside a shared memory it never touches; refused for `threads` |
| `big_integer` | `hostile` | answers its input's length in nines: for N bytes, the N digits 99…9 |
| `unused_module` | `hostile` | defines two modules of one linear memory each and instantiates one, and answers `{"ran":true}`: the module never instantiated makes no memory, so it runs |
| `imported_module` | `hostile` | imports a core module and instantiates it, and would answer what that module's `compute` answers; the runner cannot count the memories its instantiation would make and refuses it before its instantiation |

## Rebuilding

The binaries are checked in. `build.sh` builds each from its `.wat` with
`_tools/wasm-tools` at the version `scripts/wasm-tools.sh` pins, and
nothing else, and refuses a missing or other `wasm-tools`, naming
`scripts/wasm-tools.sh install _tools`: a core module is parsed, stripped
of its custom sections, given the world of `wit/` and made a component; a
`.wat` that is a whole component is parsed as it stands. The component
records the version of the tool that made it, so another version gives
other bytes. `build.sh --check` compares a fresh build with what is
checked in, and the digests recorded below with the checked-in files, and
`scripts/check-test-wasm.sh` runs it. Rebuild whenever a `.wat` or `wit/`
changes or the pin moves, and record what the build prints below.

```sh
tests/wasm/hostile/build.sh           # build and write
tests/wasm/hostile/build.sh --check   # compare only
```

```text
extra_memory.wat           sha256:fe1be2d0a2b99eaa0703da0e7132e3f8042f8c4335082ae84402217020a2fc2e
extra_memory.wasm          sha256:a261a6d9cbc54ba708d1deb12ac9417c41ebe74157a3d9afef56b92115c383b3
wide_table.wat             sha256:181fd487ea4a651cdb84ab91769444808b7d3998d8d5a6179d3ee76c87f0a3ed
wide_table.wasm            sha256:bbf277c5f2a55e1196b2b67acd2ec0fce1a9466ad7ce55fba414becfbc34e583
grower.wat                 sha256:fcd6d7789348b0211516e2154121aa03777726c2416de47e43628b2c7b2dc200
grower.wasm                sha256:51974defa71534766e4c38711ec9aa890c0d1563aa8b98618a30ba72f37ef622
trapper.wat                sha256:9cea5c84161950aa25ee424753c547681286e19b4e6453a60fa11465681eb23a
trapper.wasm               sha256:aeb3994a89ad1a31ed1768fae7ce6be8b7c3f5957691b6a8af8af431dbd98b93
exhaust.wat                sha256:9bd14ca2036359eabccc766c6abe522716a15ebfad5cb582f18e588fb3b12ff4
exhaust.wasm               sha256:2ddaa95a8b7d63f53eccdbef96213125071d5c631e3128c660279e73910e4b23
exhaust_declared.wat       sha256:a7ccdd76baffca3e38063a07e2aeee1a12ed8d5184d8d3d95a0fe6160069cddb
exhaust_declared.wasm      sha256:f11801e1d051ac2c70599a50d12abf7b1867326ab7cae543a5bb07309ad960d4
async_lift.wat             sha256:fb518c1e50f5cc2506b9f10e2496943aea37b3b5d0d382a69f79ab187c6548c9
async_lift.wasm            sha256:c056a72598e8b9d4fc57a4684dcf2098b91b9e254e84cabf3e0baceea1fe804b
sync_lift.wat              sha256:ad4fab183de63c9ed57b4018d80ba4bbd5451bc71b95d678145bbca6c39685dd
sync_lift.wasm             sha256:1078f2b6a75782798348f38c5fd0ae97085c9e131c8d2aee83878db56591644f
gc_alloc.wat               sha256:ea7806b12b74bce14df26e34fe0f12f6e109ebea6e8c1e1be20c00d48b39b83f
gc_alloc.wasm              sha256:e88335c74501986a4405b1465a067eb115e0f01717256344d3c2d7c4ced79723
exception_throw.wat        sha256:77e9123840a6186b0ec19a0eafc883461194bf240861f6379100f12186edd1d9
exception_throw.wasm       sha256:8186f376f7b325121c1d1024579483defabde69e0d4e0b6e25370918c1618c4f
externref_table.wat        sha256:41861147b60bb0c3ddc6f96b21f90a1e5f533979aa366ac15a129fcb118f4b59
externref_table.wasm       sha256:722fa71163008aefce436afdc4eb641a0821e6aa058c1c77e6804733219f3acd
wide_arithmetic.wat        sha256:d0d7948b2ca12d7a85c55b5c163a25a14925be799f22c81b66ff262dcc4d9aa3
wide_arithmetic.wasm       sha256:6062a48809e9fedf2bfd4b8ba5192642a92e1df4e2e594a3b7a523507e2008db
socket_probe.wat           sha256:f78dd21a4978b48031fd52a1fd5cc7b9618b55d7f2a6c09224d0bae689d1818b
socket_probe.wasm          sha256:66ddcf8e6155e9153f85a40939fa431752e6280007ed78008b41c2f76c116c9d
stackful_lift.wat          sha256:4f40e1b6b018ae5d8e405f36e756d71b039f984a9d151248dc3819453e6c3f64
stackful_lift.wasm         sha256:8101b9bbf622410f8a4f7f92c7efb1aeeb09c1a8c9d22145def6f12eca2bc070
async_cancel.wat           sha256:94684c2d2843c798a3c8e59f141ae32451432a0b6cc9cabc9d36cf1754a7e495
async_cancel.wasm          sha256:e6b589b8b7f3245b133e2ee9b7ac42ea7f8987e62d36225e4a9b891ba30858b9
error_context.wat          sha256:0aaec74718cda3020048e5d743fcac06f8e083aa231f43efc66fb418529bdb29
error_context.wasm         sha256:7a7f2d9bcefc3ac45a901af43f9f92ca7ac0beff77dc12dcf2c21912b1c5933c
thread_index.wat           sha256:fe99b387fe125f62302037fb7bbd15cccd42fa93c70064ff313babc1600611ed
thread_index.wasm          sha256:524b8dc9e076c0a9d0acd41b956c88bdad1ed7df52de7ff0a9ebda1c454fc278
legacy_try.wat             sha256:fffd5773280a6ca8e9458a612ae63c8448b2761b20b48712b163555d07575987
legacy_try.wasm            sha256:c603bd4a93426385e687291854a0a02a28bd868c4b11a5a36be0d96e922a899a
nested_output.wat          sha256:cc3806f2e6823774853cfe9af61f88619d6ced44b14d005604eb23b123120e08
nested_output.wasm         sha256:48993f6dedd8bf1f74eb381a085df6bccc3e3ab506f37651aaaa37aac9af48c8
slow_validate.wat          sha256:706508f2aa0e9979ae0af21003ab386590916ef1815491055a219e0ae4d55daf
slow_validate.wasm         sha256:1a4afb3f0ccd19d02fce4d5ae76e704433e6d1975a6da0e868624e990cc551d2
cli_probe.wat              sha256:0ffedddf82ca5e10815cfb52c43882f2076cec27032a53cd778222d16fb8620f
cli_probe.wasm             sha256:9bfd69299c672054486b02d6cffaecbe9c5b77135e386048737acaeaafba38d2
http_probe.wat             sha256:b24ace633501b270182b58cc1a050292d305a9e7a31dae5e7bf8132a491588a8
http_probe.wasm            sha256:ad657b7da908bf97ee8599a0cbcec5d1e4209df727c56eaed0a98db7de72be63
many_tables.wat            sha256:53288ba0a1eb24ddf18994e5cd5c7374399159a97b3edada971bc0dbc8aba981
many_tables.wasm           sha256:2e7f65af31971572f508ba25f52053248ed087b47a6abedb898b2fa035d4f4d0
many_instances.wat         sha256:2e85d1c396d8db279732f00843d1eaa078a7ac6c078ab684b6ca8dbd986a0c6b
many_instances.wasm        sha256:86ed174c42b25b56ed98a0523b237237eb5c02754eed84d07790ade8647f910c
memory_twice.wat           sha256:a085aaa5823e0528878943e9d9183321aa7cc1cc3351e7b4ef8e43c94358157d
memory_twice.wasm          sha256:2ab2c7a0a6545378c8e590a7cfdf598941b67323a1e5893c5f9cdce294a682b1
atomic_fence.wat           sha256:1bea67bd0f3f4d760520ba74d809ed71f5133740891746558205f21761fd9527
atomic_fence.wasm          sha256:753ac92b9663f77d0991af4b47428f6336250d542ff2964e721d1efd286a429d
shared_memory.wat          sha256:66ce0b0529eb7d5bb970b90b5303e8279db3565257024dc7ca73c47a7080dfde
shared_memory.wasm         sha256:e8dd3dff9f00d7f96904737b8846fe4010a2cd792d602362e8820b9993825a86
big_integer.wat            sha256:9dfa0db1e51f55466055c64dc5a5f1b12747a4273e90b5cfc6d8b0c6fab7931a
big_integer.wasm           sha256:2f373e1c5403333f509f6f0f3f626242366efbc489f88bd7199b21ee93ed0011
unused_module.wat          sha256:4fd2c995c129069925a9fef48adc00ee1ece5c1f530b60185d5d3ef8c71a723e
unused_module.wasm         sha256:d648171ed35d6b3430659d0a5f1ba89903926059e85939928fa9c47e0f99d192
imported_module.wat        sha256:c6c0ee42e68594995436b1d58f0f8742bc6b73718c9d16779684c8fa2b5135c4
imported_module.wasm       sha256:40923ac22dd311943538a3560afbf0946e141b3b95ad35ab14ed50d4021699e6
```
