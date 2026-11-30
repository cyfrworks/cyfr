// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"maps"
	"net"
	"os"
	"slices"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

// The build's spawn as it leaves for the keeper, through the role's own
// client over a channel the test reads.

// channelPeer is a keeperclient.Client whose channel's other end is the
// test's.
func channelPeer(t *testing.T) (*keeperclient.Client, net.Conn, *bufio.Reader) {
	t.Helper()
	c, keeper, lines, _ := channelPeerLogged(t)
	return c, keeper, lines
}

// channelPeerLogged is channelPeer with the client's own log.
func channelPeerLogged(t *testing.T) (*keeperclient.Client, net.Conn, *bufio.Reader, *testLog) {
	t.Helper()
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM|syscall.SOCK_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	conn := func(fd int) net.Conn {
		f := os.NewFile(uintptr(fd), "channel")
		defer f.Close()
		c, err := net.FileConn(f)
		if err != nil {
			t.Fatal(err)
		}
		return c
	}
	keeper, channel := conn(fds[0]), conn(fds[1])
	// The attach directory must be its owner's alone, as the role's run
	// folder is: os.MkdirTemp makes it so.
	dir, err := os.MkdirTemp("", "builds-attach-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	log := &testLog{}
	c, err := keeperclient.New(channel, dir, log)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close(); keeper.Close() })
	return c, keeper, bufio.NewReader(keeper), log
}

// The build's spawn is the vector's build spawn, which names no bound,
// member for member: its id and attach are the client's own, and Go writes
// a request's members in its own order, so the line is compared by its
// members' bytes (keeper_vectors_test.exs:152). The capacity refusal of it
// answers the run as capacity, naming the slots' cap.
func TestTheBuildSpawnIsTheVectorsMemberForMember(t *testing.T) {
	var v struct {
		ValidRequests []json.RawMessage `json:"valid_requests"`
	}
	wiretest.Load(t, "keeper_protocol.json", &v)
	var vector map[string]json.RawMessage
	for _, raw := range v.ValidRequests {
		var m map[string]json.RawMessage
		if err := json.Unmarshal(raw, &m); err != nil {
			t.Fatal(err)
		}
		_, rlimits := m["rlimits"]
		_, control := m["control"]
		if string(m["type"]) == `"spawn"` && string(m["pool"]) == `"build"` && !rlimits && !control {
			vector = m
			break
		}
	}
	if vector == nil {
		t.Fatal("no build spawn without limits among the vectors")
	}
	var argv []string
	var env map[string]string
	if json.Unmarshal(vector["argv"], &argv) != nil || json.Unmarshal(vector["env"], &env) != nil {
		t.Fatal("the vector's argv or env")
	}
	var place string
	if err := json.Unmarshal(vector["place"], &place); err != nil {
		t.Fatal(err)
	}
	c, keeper, lines := channelPeer(t)
	plan := &Plan{language: "javascript", targetType: "tincture", argv: argv, env: env}
	done := make(chan error, 1)
	go func() {
		_, err := Run(context.Background(), Keepers(c), plan, RunOptions{Place: place, Deadline: time.Now().Add(time.Minute),
			Cap: 2, Hand: func([]byte) error { return nil }, Log: &testLog{}})
		done <- err
	}()
	_ = keeper.SetReadDeadline(time.Now().Add(10 * time.Second))
	line, err := lines.ReadBytes('\n')
	if err != nil {
		t.Fatal(err)
	}
	var sent map[string]json.RawMessage
	if err := json.Unmarshal(line, &sent); err != nil {
		t.Fatal(err)
	}
	want := maps.Clone(vector)
	want["id"], want["attach"] = sent["id"], sent["attach"]
	if got, wantKeys := slices.Sorted(maps.Keys(sent)), slices.Sorted(maps.Keys(want)); !slices.Equal(got, wantKeys) {
		t.Fatalf("members %v, the vector's %v", got, wantKeys)
	}
	for member, raw := range want {
		var a, b bytes.Buffer
		if json.Compact(&a, raw) != nil || json.Compact(&b, sent[member]) != nil || a.String() != b.String() {
			t.Errorf("%s: sent %s, the vector's %s", member, sent[member], raw)
		}
	}
	var id string
	if err := json.Unmarshal(sent["id"], &id); err != nil {
		t.Fatal(err)
	}
	reply, err := protocol.Encode(protocol.NewError(id, "", protocol.CodeCapacity))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := keeper.Write(reply); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		refusalIs(t, err, builderprotocol.Capacity(2))
	case <-time.After(10 * time.Second):
		t.Fatal("the run did not answer the capacity refusal")
	}
}
