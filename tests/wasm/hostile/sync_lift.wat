;; SPDX-License-Identifier: Apache-2.0
;; Copyright 2026 CYFR Works Inc.
;;
;; `async_lift`'s twin with the async lift, its callback and the async
;; function type taken out: the same reagent, lifted synchronously, which
;; uses no refused feature and is admitted. Its `compute` answers the
;; empty text: the return area it points at, address 0, holds a pointer
;; and a length of zero. A component text, built by `build.sh` (README.md).
(component
  (core module $m
    (memory (export "memory") 1)
    (func (export "cabi_realloc") (param i32 i32 i32 i32) (result i32) (i32.const 1024))
    (func (export "compute") (param i32 i32) (result i32) (i32.const 0)))
  (core instance $i (instantiate $m))
  (func $compute (param "input" string) (result string)
    (canon lift (core func $i "compute")
      (memory (core memory $i "memory")) (realloc (core func $i "cabi_realloc"))))
  (export "compute" (func $compute)))
