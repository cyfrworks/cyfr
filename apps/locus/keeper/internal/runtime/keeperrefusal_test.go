// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"reflect"
	"testing"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/workerapi"
)

// A keeper's refusal for room answers with what held the memory as the
// keeper wrote it: need, free, every holding (a subject only where it has
// one) and others' bytes; a refusal without a held carries none.
func TestAKeepersRefusalForRoomCarriesItsHeldAsTheKeeperWroteIt(t *testing.T) {
	held := &protocol.Held{Need: 41943040, Free: 1, Others: 2, Mine: []protocol.Holding{
		{Kind: protocol.KindRun, Subject: "exec_1", Bytes: 7},
		{Kind: protocol.KindWarm, Bytes: 9},
	}}
	got := keeperRefusal(&keeperclient.Refusal{Code: protocol.CodeNoMemory, Held: held})
	want := workerapi.KeeperRefusal(protocol.CodeNoMemory, map[string]any{
		"need": uint64(41943040), "free": uint64(1), "others_bytes": uint64(2),
		"mine": []any{
			map[string]any{"kind": "run", "subject": "exec_1", "bytes": uint64(7)},
			map[string]any{"kind": "warm", "bytes": uint64(9)},
		},
	})
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("the refusal for room is %+v; the keeper's held makes %+v", got, want)
	}
	if none := keeperRefusal(&keeperclient.Refusal{Code: protocol.CodeNoMemory}); none.Held != nil {
		t.Fatalf("a refusal without a held carries %+v", none.Held)
	}
}
