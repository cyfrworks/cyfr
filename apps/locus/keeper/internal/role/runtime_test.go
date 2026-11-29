// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !directlaunch

package role

import (
	"bufio"
	"bytes"
	"encoding/json"
	"net"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// The runtime role as the shipped binary serves it: its service starts once
// the keeper answers its runner pool's size, and a keeper that never
// answers ends the boot.

// playKeeper answers, on the keeper's end of a role's channel, each ask of
// the runner pool's size with size, and nothing else.
func playKeeper(t *testing.T, keeper net.Conn, size int) {
	go func() {
		lines := bufio.NewReader(keeper)
		for {
			line, err := lines.ReadBytes('\n')
			if err != nil {
				return
			}
			req, refused := protocol.ParseRequest(line)
			if refused != nil || req.Type != protocol.TypePool {
				continue
			}
			reply, _ := protocol.Encode(protocol.NewPoolReply(req.ID, req.Pool, size, size, 0))
			if _, err := keeper.Write(reply); err != nil {
				return
			}
		}
	}()
}

// The runtime role asks the keeper for its runner pool, and once answered
// serves the worker routes: a signed status is answered with its service,
// its boot and its runners counted.
func TestTheRuntimeRoleServesOnceTheKeeperAnswersItsPool(t *testing.T) {
	keeper, theirs, name := channelPair(t)
	playKeeper(t, keeper, 2)
	role := start(t, roleEnv(t, name, nil), "runtime", theirs)
	p := port(t, role.ready)
	key := runtimetest.ServiceKeyOf(t, "wrk_local", strings.Repeat("ab", 32))
	body := []byte(`{"args":{},"op":"status","v":3}`)
	req, err := http.NewRequest(http.MethodPost, "http://127.0.0.1:"+p+workerwire.WorkerRoute("status"), bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set(workerwire.AuthHeader, runtimetest.SignRequest(t, key, "wrk_local", "boot_any", time.Now().UnixMilli(), "n_role", body))
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var answer struct {
		V  int `json:"v"`
		Ok struct {
			Service string            `json:"service"`
			Boot    string            `json:"boot"`
			Runners map[string]uint64 `json:"runners"`
		} `json:"ok"`
	}
	if resp.StatusCode != 200 || json.NewDecoder(resp.Body).Decode(&answer) != nil || answer.Ok.Service != "wrk_local" ||
		!strings.HasPrefix(answer.Ok.Boot, "boot_") || len(answer.Ok.Runners) != 4 {
		t.Fatalf("the status was answered %d %+v; the role's standard error: %s", resp.StatusCode, answer, role.stderr.String())
	}
}

// A keeper that never answers the runner pool's size ends the boot
// ExitStart, naming the role's service, within the client's bound for a
// pool and no ready line printed.
func TestARuntimeRoleWhoseKeeperNeverAnswersItsPoolEndsItsBoot(t *testing.T) {
	_, theirs, name := channelPair(t)
	cmd := exec.Command(os.Args[0])
	cmd.Env = append(environ(roleEnv(t, name, nil)), helperEnv+"=runtime", coverDir(t))
	cmd.ExtraFiles = []*os.File{theirs}
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	ended := make(chan struct{})
	go func() { _ = cmd.Wait(); close(ended) }()
	select {
	case <-ended:
	case <-time.After(20 * time.Second):
		_ = cmd.Process.Kill()
		<-ended
		t.Fatalf("the boot did not end within 20 s; its standard error: %s", stderr.String())
	}
	if code := cmd.ProcessState.ExitCode(); code != ExitStart || stdout.String() != "" ||
		!strings.Contains(stderr.String(), FatalPrefix+"the runtime role's service: runtime: the keeper's runner pool: ") {
		t.Fatalf("the boot ended %d, printing %q and %q", code, stdout.String(), stderr.String())
	}
}
