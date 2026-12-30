// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The race detector has what is allocated hold more than it does.

//go:build !race

package runtime

import (
	"bufio"
	"fmt"
	"net/textproto"
	goruntime "runtime"
	"strings"
	"testing"
)

// A head's fields hold no more beside their text than is counted for each, however many
// there are and however short.
func TestAFieldHoldsNoMoreThanIsCounted(t *testing.T) {
	for _, n := range []int{8, 15, 57, 113, 225} {
		var b strings.Builder
		for i := range n {
			fmt.Fprintf(&b, "a%x: %s\r\n", i, strings.Repeat("v", 17))
		}
		text := b.String() + "\r\n"
		const times = 50
		var before, after goruntime.MemStats
		kept := make([]any, 0, times)
		goruntime.GC()
		goruntime.ReadMemStats(&before)
		for range times {
			h, err := textproto.NewReader(bufio.NewReader(strings.NewReader(text))).ReadMIMEHeader()
			if err != nil {
				t.Fatal(err)
			}
			kept = append(kept, h)
		}
		goruntime.GC()
		goruntime.ReadMemStats(&after)
		if holds := (int64(after.HeapAlloc) - int64(before.HeapAlloc)) / times; holds > int64(len(text)+n*headerHolds) {
			t.Errorf("%d fields of %d bytes hold %d", n, len(text), holds)
		}
		goruntime.KeepAlive(kept)
	}
}
