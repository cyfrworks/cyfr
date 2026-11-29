;; SPDX-License-Identifier: Apache-2.0
;; Copyright 2026 CYFR Works Inc.
;;
;; `exhaust` with a memory that declares its own maximum of 16 pages (1
;; MiB), below any consent a node gives: it grows a page at a time until
;; the engine answers -1, then reaches an `unreachable` instruction. The
;; refusal is the memory's own declared maximum, not the store's bound at
;; the node's `max_memory_bytes`. Built by `build.sh` (README.md).
(module
  (memory $io (export "memory") 1 16)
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
