;; SPDX-License-Identifier: Apache-2.0
;; Copyright 2026 CYFR Works Inc.
;;
;; The `reagent` world's guest (wit/reagent/): `api#run` answers
;; `{"ran": true}`, or reaches an `unreachable` instruction when its `trap`
;; argument is true, so a run of it fails as it runs. It imports nothing.
;; Built by `build.sh` (../README.md).
(module
  ;; `trap: option<bool>` arrives as its case (0 none, 1 some) and its
  ;; value; the record `outcome { ran }` leaves as its one field.
  (func (export "api#run") (param $some i32) (param $trap i32) (result i32)
    (if (i32.and (local.get $some) (local.get $trap))
      (then (unreachable)))
    (i32.const 1)))
