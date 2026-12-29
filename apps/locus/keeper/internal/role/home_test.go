// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package role

import (
	"context"
	"encoding/json"
	"io"
	"os"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
)

// status is a runtime's as its home reads it.
type status struct {
	Service string            `json:"service"`
	Boot    string            `json:"boot"`
	Runners map[string]uint64 `json:"runners"`
}

// statusOf is the status of the runtime at address, asked for over the stream
// home makes to it: to the Locus of folder, and no other.
func statusOf(t *testing.T, home *runtimetest.Host, address string, folder locushomes.Folder) status {
	t.Helper()
	public, err := os.ReadFile(folder.Public())
	if err != nil {
		t.Fatal(err)
	}
	loci, err := locushomes.ReadPublic(public)
	if err != nil {
		t.Fatal(err)
	}
	welcome, s, err := home.Dial(address, loci, home.Key("wrk_local"))
	if err != nil {
		t.Fatalf("the home was not welcomed: %v", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	reply, err := s.Ask(ctx, "status", "", []byte(`{"v":4,"op":"status","args":{}}`))
	if err != nil {
		t.Fatal(err)
	}
	body, err := io.ReadAll(reply.Body)
	if err != nil {
		t.Fatal(err)
	}
	var answer struct {
		Ok status `json:"ok"`
	}
	if reply.Status != 200 || json.Unmarshal(body, &answer) != nil || answer.Ok.Boot != welcome.Boot || answer.Ok.Service != welcome.Service {
		t.Fatalf("the status was answered %d %s to a home welcomed by %+v", reply.Status, body, welcome)
	}
	return answer.Ok
}
