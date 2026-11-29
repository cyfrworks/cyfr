// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package role

import (
	"bufio"
	"bytes"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/runtime"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// The test build's runtime role (D13): `cyfr-locus role runtime --runner
// PATH`, booted without the keeper's channel, its runners the direct
// launcher's, its test control on its listener alone.

// helperRunner, set, has a re-run of this test binary boot as the test
// build's runtime role with that runner.
const helperRunner = "ROLE_TEST_RUNNER"

func TestMain(m *testing.M) {
	if runner := os.Getenv(helperRunner); runner != "" {
		os.Exit(run("runtime", []string{"--runner", runner}, os.Environ(), os.Stdout, os.Stderr, services["runtime"]))
	}
	os.Exit(m.Run())
}

// checkoutRunner is the checkout's runner, refused where its pair is stale.
func checkoutRunner(t *testing.T) string {
	t.Helper()
	checkout, _ := filepath.Abs("../../../../..")
	cmd := exec.Command("/bin/bash", filepath.Join(checkout, "scripts/runner.sh"), "pair")
	cmd.Dir = checkout
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("the checkout's runner: %v", err)
	}
	return strings.TrimSpace(string(out))
}

// The test build's role boots with no keeper's channel, prints its ready
// line with the port it took, serves signed worker requests and its test
// control on that one listener, and listens nowhere else: one socket, on
// the address its setting binds.
func TestTheTestBuildsRuntimeRoleBootsWithoutTheKeeperAndListensOnlyWhereItBinds(t *testing.T) {
	keyHex := hex.EncodeToString(bytes.Repeat([]byte{0xab}, 32))
	cmd := exec.Command(os.Args[0])
	cmd.Env = []string{helperRunner + "=" + checkoutRunner(t), "LOCUS_RUNTIME_KEY=" + keyHex,
		"LOCUS_RUNTIME_HOST_API_URL=http://127.0.0.1:9", "LOCUS_RUNTIME_PORT=0", "LOCUS_RUNTIME_BIND=127.0.0.1",
		"LOCUS_RUNTIME_ATTACH_DIR=" + t.TempDir(), "HOME=" + t.TempDir(), "GOCOVERDIR=" + t.TempDir()}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = cmd.Process.Kill(); _ = cmd.Wait() })
	line, err := bufio.NewReader(stdout).ReadString('\n')
	if err != nil || !strings.HasPrefix(line, "[Locus] runtime ready on 127.0.0.1:") {
		t.Fatalf("the ready line is %q (%v); standard error: %s", line, err, stderr.String())
	}
	addr := strings.TrimSpace(strings.TrimPrefix(line, "[Locus] runtime ready on "))
	_, port, _ := strings.Cut(addr, ":")

	// The test control answers there, unsigned.
	resp, err := http.Post("http://"+addr+runtime.ControlPrefix+"runners", "application/json", nil)
	if err != nil {
		t.Fatal(err)
	}
	b, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != 200 || !strings.HasPrefix(string(b), `{"v":3,"ok":[`) {
		t.Fatalf("the control answered %d %s", resp.StatusCode, b)
	}
	// A signed status answers there too.
	key := runtimetest.ServiceKeyOf(t, "wrk_local", keyHex)
	body := []byte(`{"args":{},"op":"status","v":3}`)
	req, _ := http.NewRequest(http.MethodPost, "http://"+addr+workerwire.WorkerRoute("status"), bytes.NewReader(body))
	req.Header.Set(workerwire.AuthHeader, runtimetest.SignRequest(t, key, "wrk_local", "boot_any", time.Now().UnixMilli(), "n_tagged", body))
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != 200 {
		t.Fatalf("the status was answered %d", resp.StatusCode)
	}
	equal(t, "the role's listening sockets", listening(t, cmd.Process.Pid), []string{"127.0.0.1:" + port})
}

// listening are the TCP sockets process pid listens on, each its address.
func listening(t *testing.T, pid int) []string {
	t.Helper()
	inodes := map[string]bool{}
	fds, err := os.ReadDir(fmt.Sprintf("/proc/%d/fd", pid))
	if err != nil {
		t.Fatal(err)
	}
	for _, fd := range fds {
		target, _ := os.Readlink(fmt.Sprintf("/proc/%d/fd/%s", pid, fd.Name()))
		if inode, ok := strings.CutPrefix(target, "socket:["); ok {
			inodes[strings.TrimSuffix(inode, "]")] = true
		}
	}
	var out []string
	for _, table := range []string{"tcp", "tcp6"} {
		data, err := os.ReadFile(fmt.Sprintf("/proc/%d/net/%s", pid, table))
		if err != nil {
			continue
		}
		for _, row := range strings.Split(string(data), "\n")[1:] {
			f := strings.Fields(row)
			// local address, state 0A (listen), inode
			if len(f) < 10 || f[3] != "0A" || !inodes[f[9]] {
				continue
			}
			out = append(out, address(f[1]))
		}
	}
	return out
}

// address is a /proc/net/tcp local address, IPv4, as host:port.
func address(hexed string) string {
	ip, port, _ := strings.Cut(hexed, ":")
	if len(ip) != 8 {
		return hexed
	}
	b, _ := hex.DecodeString(ip)
	p, _ := strconv.ParseUint(port, 16, 16)
	return fmt.Sprintf("%d.%d.%d.%d:%d", b[3], b[2], b[1], b[0], p)
}

func equal(t *testing.T, what string, got, want any) {
	t.Helper()
	if fmt.Sprint(got) != fmt.Sprint(want) {
		t.Fatalf("%s: got %v; want %v", what, got, want)
	}
}

// The test build's role takes the runner's absolute path, and nothing
// else.
func TestTheTestBuildsRoleTakesTheRunnersAbsolutePathAlone(t *testing.T) {
	for _, args := range [][]string{{"runtime"}, {"runtime", "--runner"}, {"runtime", "--runner", "cyfr-runner"}, {"runtime", "--runner", "/x", "more"}} {
		if code := Main(args); code != ExitUsage {
			t.Errorf("cyfr-locus role %q ended %d", args, code)
		}
	}
}

// The test build's role binds loopback alone: its test control is
// unsigned, so a bind that is not loopback refuses the boot, naming the
// variable.
func TestTheTestBuildsRoleRefusesABindThatIsNotLoopback(t *testing.T) {
	for _, bind := range []string{"0.0.0.0", "::", "192.0.2.1"} {
		var stdout, stderr bytes.Buffer
		env := []string{"LOCUS_RUNTIME_KEY=" + strings.Repeat("ab", 32), "LOCUS_RUNTIME_HOST_API_URL=http://127.0.0.1:9",
			"LOCUS_RUNTIME_PORT=0", "LOCUS_RUNTIME_BIND=" + bind, "LOCUS_RUNTIME_ATTACH_DIR=" + t.TempDir()}
		ended := make(chan int, 1)
		go func() {
			ended <- run("runtime", []string{"--runner", "/nowhere/cyfr-runner"}, env, &stdout, &stderr, services["runtime"])
		}()
		var code int
		select {
		case code = <-ended:
		case <-time.After(10 * time.Second):
			t.Fatalf("a bind of %s booted the role", bind)
		}
		if code != ExitConfig || stdout.Len() != 0 ||
			stderr.String() != FatalPrefix+"LOCUS_RUNTIME_BIND="+bind+" is not a loopback address: the test build's runtime role, whose test control is unsigned, binds loopback alone\n" {
			t.Errorf("a bind of %s ended %d, printing %q", bind, code, stderr.String())
		}
	}
}
