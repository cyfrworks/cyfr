;; SPDX-License-Identifier: Apache-2.0
;; Copyright 2026 CYFR Works Inc.
;;
;; A reagent that answers its input unchanged, beside a second memory,
;; 64-bit, of the memory64 proposal, which it never touches: no 64-bit
;; address, the declaration alone. The canonical ABI's memory stays 32-bit,
;; so the component is valid with the validator's defaults; memory64 is
;; refused (`apps/locus/runner`, `engine::REFUSED`), so its compile is
;; refused by the runner's engine and classified refused for that feature.
;; A component text, built by `build.sh` (README.md).
(component
  (core module $m
    (memory (export "memory") 1)
    (memory $wide i64 1)
    (func (export "cabi_realloc") (param i32 i32 i32 i32) (result i32) (i32.const 1024))
    (func (export "compute") (param $ptr i32) (param $len i32) (result i32)
      (i32.store (i32.const 32) (local.get $ptr))
      (i32.store offset=4 (i32.const 32) (local.get $len))
      (i32.const 32)))
  (core instance $i (instantiate $m))
  (func $compute (param "input" string) (result string)
    (canon lift (core func $i "compute")
      (memory (core memory $i "memory")) (realloc (core func $i "cabi_realloc"))))
  (export "compute" (func $compute)))
