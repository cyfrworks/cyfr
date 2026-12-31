;; SPDX-License-Identifier: Apache-2.0
;; Copyright 2026 CYFR Works Inc.
;;
;; A reagent that imports a core module and instantiates it. How many
;; memories its instantiation would make depends on the module it is
;; given, so the engine cannot count them beforehand, and the runner
;; (`apps/locus/runner`) refuses it before its instantiation, in its own
;; sentence; nothing of it runs. Were it given a module and run, it would
;; answer what that module's `compute` answers. A component text, built by
;; `build.sh` (README.md).
(component
  (import "m" (core module $m
    (export "memory" (memory 1))
    (export "cabi_realloc" (func (param i32 i32 i32 i32) (result i32)))
    (export "compute" (func (param i32 i32) (result i32)))))
  (core instance $i (instantiate $m))
  (func $compute (param "input" string) (result string)
    (canon lift (core func $i "compute")
      (memory (core memory $i "memory")) (realloc (core func $i "cabi_realloc"))))
  (export "compute" (func $compute)))
