;; SPDX-License-Identifier: Apache-2.0
;; Copyright 2026 CYFR Works Inc.
;;
;; The `echo` world's guest (wit/echo/): `api#echo` answers its
;; arguments as it received them. It imports nothing. Built by `build.sh`
;; (../README.md).
(module
  (memory (export "memory") 1)
  ;; `number: f64`, then each option as its case (0 none, 1 some) and its
  ;; value. The record `received` is answered in memory at 1024, laid out
  ;; as the Canonical ABI lays it: `number` at 0, `count`'s case at 8 and
  ;; value at 12, `flag`'s case at 16 and value at 17.
  (func (export "api#echo")
    (param $number f64) (param $count_some i32) (param $count i32)
    (param $flag_some i32) (param $flag i32) (result i32)
    (f64.store (i32.const 1024) (local.get $number))
    (i32.store8 (i32.const 1032) (local.get $count_some))
    (i32.store (i32.const 1036) (local.get $count))
    (i32.store8 (i32.const 1040) (local.get $flag_some))
    (i32.store8 (i32.const 1041) (local.get $flag))
    (i32.const 1024)))
