// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !directlaunch

package role

import (
	"bufio"
	"bytes"
	"net"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
)

// The runtime role as the shipped binary serves it: its service starts once
// the keeper answers its runner pool's size and who this Locus is, and a
// keeper that never answers ends the boot.

// playKeeper answers, on the keeper's end of the channel of the role of that
// name, each ask of its pool's size with size, and who this Locus is and what
// its homes are known by from folder, and nothing else.
func playKeeper(t *testing.T, role string, keeper net.Conn, size int, folder locushomes.Folder) {
	t.Helper()
	id, err := folder.Identity()
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		lines := bufio.NewReader(keeper)
		for {
			line, err := lines.ReadBytes('\n')
			if err != nil {
				return
			}
			req, refused := protocol.ParseRequest(line)
			if refused != nil {
				continue
			}
			var reply any
			switch req.Type {
			case protocol.TypePool:
				reply = protocol.NewPoolReply(req.ID, req.Pool, size, size, 0)
			case protocol.TypeIdentity, protocol.TypeHomeKey, protocol.TypeVouch, protocol.TypeCertify:
				reply, _ = protocol.HomesReply(folder, id, role, req)
			default:
				continue
			}
			answer, _ := protocol.Encode(reply)
			if _, err := keeper.Write(answer); err != nil {
				return
			}
		}
	}()
}

// The runtime role asks the keeper for its runner pool and its identity, and
// once answered is there for the homes the keeper knows: one that dials it is
// welcomed under the service's id and a boot of its own, and its status is
// answered with its runners counted. role-check finds it there, and says
// why it does not where it is another Locus's, or nobody is.
func TestTheRuntimeRoleServesTheHomesTheKeeperKnows(t *testing.T) {
	keeper, theirs, name := channelPair(t)
	folder := locushomes.Folder(t.TempDir())
	home := runtimetest.Start(t)
	home.Known(folder)
	playKeeper(t, "runtime", keeper, 2, folder)
	role := start(t, roleEnv(t, name, nil), "runtime", theirs)
	address := "127.0.0.1:" + port(t, role.ready)
	status := statusOf(t, home, address, folder)
	if status.Service != "wrk_local" || !strings.HasPrefix(status.Boot, "boot_") || len(status.Runners) != 4 {
		t.Fatalf("the status is %+v; the role's standard error: %s", status, role.stderr.String())
	}
	var said bytes.Buffer
	if code := check([]string{"runtime", address}, string(folder), &said); code != 0 || said.Len() != 0 {
		t.Fatalf("the role's check ended %d: %s", code, said.String())
	}
	another := locushomes.Folder(t.TempDir())
	if _, err := another.Identity(); err != nil {
		t.Fatal(err)
	}
	for why, c := range map[string]struct {
		args   []string
		folder string
		code   int
	}{
		"another Locus's homes": {[]string{"runtime", address}, string(another), 1},
		"no Locus's homes":      {[]string{"runtime", address}, t.TempDir(), 1},
		"another role's":        {[]string{"builds", address}, string(folder), 1},
		"nobody there":          {[]string{"runtime", "127.0.0.1:1"}, string(folder), 1},
		"no address":            {[]string{"runtime", "locus:4200"}, string(folder), ExitUsage},
		"no role":               {[]string{"stand-in", address}, string(folder), ExitUsage},
		"nothing":               {nil, string(folder), ExitUsage},
	} {
		said.Reset()
		if code := check(c.args, c.folder, &said); code != c.code || said.Len() == 0 {
			t.Errorf("%s: the role's check ended %d: %s", why, code, said.String())
		}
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
