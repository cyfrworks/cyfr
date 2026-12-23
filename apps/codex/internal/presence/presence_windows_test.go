// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package presence

import (
	"testing"
	"unsafe"

	"golang.org/x/sys/windows"
)

// What a method answers reaches its caller wherever the stack ends: each
// depth makes the call from a goroutine of its own, whose stack is small, so
// at some of them it grows, and moves, inside the call.
func TestAMethodsAnswerReachesItsCallerAtEveryDepth(t *testing.T) {
	const answered = 7
	move := windows.NewLazySystemDLL("kernel32.dll").NewProc("RtlMoveMemory")
	object := &comObject{vtable: &[10]uintptr{checkAvailability: windows.NewCallback(func(_, answer uintptr) uintptr {
		value := int32(answered)
		move.Call(answer, uintptr(unsafe.Pointer(&value)), unsafe.Sizeof(value))
		return 0
	})}}
	for depth := range 256 {
		got := make(chan int32)
		go below(depth, func() {
			var answer int32
			if err := object.call(checkAvailability, uintptr(unsafe.Pointer(&answer))); err != nil {
				t.Error(err)
			}
			got <- answer
		})
		if answer := <-got; answer != answered {
			t.Errorf("at depth %d the caller read %d, not %d", depth, answer, answered)
		}
	}
}

// below runs f under depth frames of the stack.
//
//go:noinline
func below(depth int, f func()) {
	if depth == 0 {
		f()
		return
	}
	below(depth-1, f)
}
