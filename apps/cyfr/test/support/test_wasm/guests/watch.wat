;; SPDX-License-Identifier: Apache-2.0
;; Copyright 2026 CYFR Works Inc.
;;
;; The `watch` world's guest (wit/watch/): `api#look` answers the news it
;; was asked to tell, or the error. It imports nothing. Built by
;; `build.sh` (../README.md).
(module
  (memory (export "memory") 2)
  (global $free (mut i32) (i32.const 4096))
  ;; Each argument's text is laid after the one before it; nothing is
  ;; given back, a run being one call.
  (func (export "cabi_realloc")
    (param $old i32) (param $old_size i32) (param $align i32) (param $size i32) (result i32)
    (local $at i32)
    (local.set $at
      (i32.and
        (i32.add (global.get $free) (i32.sub (local.get $align) (i32.const 1)))
        (i32.sub (i32.const 0) (local.get $align))))
    (global.set $free (i32.add (local.get $at) (local.get $size)))
    (local.get $at))
  ;; The result is answered in memory at 1024, laid out as the Canonical
  ;; ABI lays it: its case at 0 (0 ok, 1 err), then the ok's option (its
  ;; case at 4, its text's place and length at 8 and 12) or the err's text
  ;; (its place and length at 4 and 8).
  (func (export "api#look")
    (param $news_some i32) (param $news i32) (param $news_length i32)
    (param $error_some i32) (param $error i32) (param $error_length i32) (result i32)
    (i32.store8 (i32.const 1024) (local.get $error_some))
    (if (local.get $error_some)
      (then
        (i32.store (i32.const 1028) (local.get $error))
        (i32.store (i32.const 1032) (local.get $error_length)))
      (else
        (i32.store8 (i32.const 1028) (local.get $news_some))
        (i32.store (i32.const 1032) (local.get $news))
        (i32.store (i32.const 1036) (local.get $news_length))))
    (i32.const 1024)))
