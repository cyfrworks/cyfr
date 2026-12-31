;; SPDX-License-Identifier: Apache-2.0
;; Copyright 2026 CYFR Works Inc.
;;
;; A reagent whose `compute` answers its `input` unchanged: the text it
;; was given is the text it returns, so a run of it completes with a known
;; output. The canonical ABI of a root export `compute: func(input:
;; string) -> string` (`hostile/wit/`): the export takes the string's
;; pointer and length and answers a pointer to a return area holding the
;; result string's pointer and length.
;;
;; Built by build.sh (README.md).
(module
  (memory (export "memory") 1)
  (global $heap (mut i32) (i32.const 1024))
  (func (export "cabi_realloc") (param $old i32) (param $old_size i32) (param $align i32) (param $new_size i32) (result i32)
    (local $ptr i32)
    (local.set $ptr (global.get $heap))
    (global.set $heap (i32.add (global.get $heap) (i32.add (local.get $new_size) (i32.const 8))))
    (local.get $ptr))
  (func (export "compute") (param $ptr i32) (param $len i32) (result i32)
    (i32.store (i32.const 8) (local.get $ptr))
    (i32.store (i32.const 12) (local.get $len))
    (i32.const 8)))
