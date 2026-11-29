;; SPDX-License-Identifier: Apache-2.0
;; Copyright 2026 CYFR Works Inc.
;;
;; A reagent that runs out of memory: it grows its one memory a page (64
;; KiB) at a time until the engine answers -1, then reaches an
;; `unreachable` instruction, the one a Rust allocation failure reaches on
;; wasm32 (its abort). Its memory declares no maximum, so the refusal is
;; the store's, at the node's consented `max_memory_bytes` (the runner's
;; store, `apps/locus/runner`). Built by `build.sh` (README.md).
(module
  (memory $io (export "memory") 1)
  (global $heap (mut i32) (i32.const 1024))
  (func (export "cabi_realloc") (param $old i32) (param $old_size i32) (param $align i32) (param $new_size i32) (result i32)
    (local $ptr i32)
    (local.set $ptr (global.get $heap))
    (global.set $heap (i32.add (global.get $heap) (i32.add (local.get $new_size) (i32.const 8))))
    (local.get $ptr))
  (func (export "cyfr:reagent/compute@0.1.0#compute") (param $ptr i32) (param $len i32) (result i32)
    (loop $grow
      (br_if $grow (i32.ne (memory.grow (i32.const 1)) (i32.const -1))))
    (unreachable)))
