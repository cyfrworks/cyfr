;; SPDX-License-Identifier: Apache-2.0
;; Copyright 2026 CYFR Works Inc.
;;
;; A reagent whose bytes define one linear memory, in a module it
;; instantiates twice. The runner's reading of its bytes counts the one
;; memory they define, which a reagent with no libraries may hold; its
;; second instance makes a second memory, and the run's store, holding one
;; (`apps/locus/runner`, `imports::Guest`), refuses it at the count it
;; reached, 2. Were it run, it would answer {"ran":true}. A component
;; text, built by `build.sh` (README.md).
(component
  (core module $m
    (memory (export "memory") 1)
    (data (i32.const 64) "{\22ran\22:true}")
    (func (export "cabi_realloc") (param i32 i32 i32 i32) (result i32) (i32.const 1024))
    (func (export "compute") (param i32 i32) (result i32)
      (i32.store (i32.const 32) (i32.const 64))
      (i32.store offset=4 (i32.const 32) (i32.const 12))
      (i32.const 32)))
  (core instance $i (instantiate $m))
  (core instance (instantiate $m))
  (func $compute (param "input" string) (result string)
    (canon lift (core func $i "compute")
      (memory (core memory $i "memory")) (realloc (core func $i "cabi_realloc"))))
  (export "compute" (func $compute)))
