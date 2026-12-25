// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package ops

import "testing"

func TestMessageSendIsOffered(t *testing.T) {
	for _, operation := range All() {
		if operation.Name != MessageSend {
			continue
		}
		if operation.Replay != "keyed" || operation.Confirm != "" || len(operation.Arguments) != 2 {
			t.Fatalf("not the catalog's: %+v", operation)
		}
		return
	}
	t.Fatalf("%s is not among %v", MessageSend, All())
}
