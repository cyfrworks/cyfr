// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package role

import (
	"bufio"
	"bytes"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/certified"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// The test build's runtime role (D13): `cyfr-locus role runtime --runner
// PATH --locus DIR`, booted without the keeper's channel, its runners the
// direct launcher's and its homes those of the folder DIR.

// helperRunner, set, has a re-run of this test binary boot as the test
// build's runtime role with that runner, its homes in helperLocus's folder.
const (
	helperRunner = "ROLE_TEST_RUNNER"
	helperLocus  = "ROLE_TEST_LOCUS"
)

// helperBuilds has a re-run of this test binary boot as the test build's
// builds role, its homes in the folder it names.
const helperBuilds = "ROLE_TEST_BUILDS"

func TestMain(m *testing.M) {
	if folder := os.Getenv(helperBuilds); folder != "" {
		os.Exit(run("builds", []string{"--locus", folder}, os.Environ(), os.Stdin, os.Stdout, os.Stderr, roles["builds"]))
	}
	if runner := os.Getenv(helperRunner); runner != "" {
		os.Exit(run("runtime", []string{"--runner", runner, "--locus", os.Getenv(helperLocus)}, os.Environ(), os.Stdin, os.Stdout, os.Stderr, roles["runtime"]))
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
// line with the port it took, takes the homes of its folder on that one
// listener, and listens nowhere else: one socket, on the address its setting
// binds.
func TestTheTestBuildsRuntimeRoleBootsWithoutTheKeeperAndListensOnlyWhereItBinds(t *testing.T) {
	role := startTagged(t)
	if status := statusOf(t, role.home, role.addr, role.folder); status.Service != "wrk_local" {
		t.Fatalf("the status is %+v", status)
	}
	equal(t, "the role's listening sockets", listening(t, role.cmd.Process.Pid), []string{"127.0.0.1:" + role.port})
}

// tagged is the test build's role booted as a process of its own: its
// address and port, a home it knows and the folder it knows it by, its
// standard input, which it reads as its
// keeper's channel, and what it printed on its standard error.
type tagged struct {
	cmd        *exec.Cmd
	addr, port string
	home       *runtimetest.Host
	folder     locushomes.Folder
	stdin      io.WriteCloser
	stderr     *bytes.Buffer
}

// startTagged boots the test build's role with the checkout's runner and
// answers once its ready line was read; its input stays open until the
// test closes it or ends.
func startTagged(t *testing.T) *tagged {
	t.Helper()
	folder := locushomes.Folder(t.TempDir())
	home := runtimetest.Start(t)
	home.Known(folder)
	cmd := exec.Command(os.Args[0])
	cmd.Env = []string{helperRunner + "=" + checkoutRunner(t), helperLocus + "=" + string(folder),
		"LOCUS_RUNTIME_PORT=0", "LOCUS_RUNTIME_BIND=127.0.0.1",
		"LOCUS_RUNTIME_ATTACH_DIR=" + t.TempDir(), "HOME=" + t.TempDir(), "GOCOVERDIR=" + t.TempDir(),
		// The runners' homes go in a folder of the test's own, removed
		// after the role and its runners have ended.
		"TMPDIR=" + t.TempDir()}
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	stderr := &bytes.Buffer{}
	cmd.Stderr = stderr
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = stdin.Close(); _ = cmd.Process.Kill(); _ = cmd.Wait() })
	read := make(chan string, 1)
	go func() {
		line, _ := bufio.NewReader(stdout).ReadString('\n')
		read <- line
	}()
	var line string
	select {
	case line = <-read:
	case <-time.After(30 * time.Second):
	}
	if !strings.HasPrefix(line, "[Locus] runtime ready on 127.0.0.1:") {
		t.Fatalf("the ready line is %q", line)
	}
	addr := strings.TrimSpace(strings.TrimPrefix(line, "[Locus] runtime ready on "))
	_, port, _ := strings.Cut(addr, ":")
	return &tagged{cmd: cmd, addr: addr, port: port, home: home, folder: folder, stdin: stdin, stderr: stderr}
}

// The test build's role ends ExitLost when its standard input ends, as a
// shipped role ends at its keeper's channel's loss, saying so, and its
// runners end with it: a suite that started it and died leaves neither
// behind.
func TestTheTestBuildsRoleEndsWithItsRunnersWhenItsInputEnds(t *testing.T) {
	role := startTagged(t)
	var pids []int
	deadline := time.Now().Add(30 * time.Second)
	for len(pids) == 0 {
		pids = childrenOf(t, role.cmd.Process.Pid)
		if len(pids) == 0 && time.Now().After(deadline) {
			t.Fatal("the role's pool spawned no runner")
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded condition's poll
	}
	_ = role.stdin.Close()
	done := make(chan struct{})
	go func() { _ = role.cmd.Wait(); close(done) }()
	select {
	case <-done:
	case <-time.After(30 * time.Second):
		t.Fatal("the role did not end when its input ended")
	}
	if code := role.cmd.ProcessState.ExitCode(); code != ExitLost {
		t.Fatalf("the role ended %d; its standard error: %s", code, role.stderr.String())
	}
	if want := "the keeper's channel is lost (its standard input ended); the runtime role ends, and every spawn it held with it"; !strings.Contains(role.stderr.String(), want) {
		t.Fatalf("the role's standard error is %q", role.stderr.String())
	}
	for _, pid := range pids {
		deadline := time.Now().Add(10 * time.Second)
		for alive(pid) {
			if time.Now().After(deadline) {
				t.Fatalf("runner process %d outlived its role", pid)
			}
			time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded condition's poll
		}
	}
}

// childrenOf are the processes pid started that run: the runners of a role
// whose keeper is its own direct launcher.
func childrenOf(t *testing.T, pid int) []int {
	t.Helper()
	threads, err := filepath.Glob(fmt.Sprintf("/proc/%d/task/*/children", pid))
	if err != nil {
		t.Fatal(err)
	}
	var pids []int
	for _, thread := range threads {
		text, err := os.ReadFile(thread)
		if err != nil {
			continue
		}
		for _, field := range strings.Fields(string(text)) {
			child, err := strconv.Atoi(field)
			if err != nil {
				t.Fatal(err)
			}
			pids = append(pids, child)
		}
	}
	return pids
}

// alive is whether process pid still runs: listed, and no zombie.
func alive(pid int) bool {
	stat, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return false
	}
	_, rest, _ := strings.Cut(string(stat), ") ")
	return !strings.HasPrefix(rest, "Z")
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

// The test build's runtime role takes the runner's absolute path and its homes'
// folder's, its builds role that folder's, and nothing else.
func TestTheTestBuildsRoleTakesTheRunnersAndTheFoldersAbsolutePathsAlone(t *testing.T) {
	for _, args := range [][]string{{"runtime"}, {"runtime", "--runner"}, {"runtime", "--runner", "/x"}, {"runtime", "--runner", "cyfr-runner", "--locus", "/y"},
		{"runtime", "--runner", "/x", "--locus", "y"}, {"runtime", "--runner", "/x", "--homes", "/y"}, {"runtime", "--runner", "/x", "--locus", "/y", "more"},
		{"runtime", "--locus", "/y"}, {"builds"}, {"builds", "--locus"}, {"builds", "--locus", "y"}, {"builds", "--homes", "/y"}, {"builds", "--locus", "/y", "more"},
		{"builds", "--runner", "/x", "--locus", "/y"}, {"backends", "--locus", "/y"}} {
		if code := Main(args); code != ExitUsage {
			t.Errorf("cyfr-locus role %q ended %d", args, code)
		}
	}
}

// The test build's role binds loopback alone, since nothing it runs is
// isolated: a bind that is not loopback refuses the boot, naming the
// variable.
func TestTheTestBuildsRoleRefusesABindThatIsNotLoopback(t *testing.T) {
	for _, bind := range []string{"0.0.0.0", "::", "192.0.2.1"} {
		var stdout, stderr bytes.Buffer
		env := []string{"LOCUS_RUNTIME_PORT=0", "LOCUS_RUNTIME_BIND=" + bind, "LOCUS_RUNTIME_ATTACH_DIR=" + t.TempDir()}
		ended := make(chan int, 1)
		go func() {
			ended <- run("runtime", []string{"--runner", "/nowhere/cyfr-runner", "--locus", "/nowhere/locus"}, env, strings.NewReader(""), &stdout, &stderr, roles["runtime"])
		}()
		var code int
		select {
		case code = <-ended:
		case <-time.After(10 * time.Second):
			t.Fatalf("a bind of %s booted the role", bind)
		}
		if code != ExitConfig || stdout.Len() != 0 ||
			stderr.String() != FatalPrefix+"LOCUS_RUNTIME_BIND="+bind+" is not a loopback address: the test build's runtime role binds loopback alone\n" {
			t.Errorf("a bind of %s ended %d, printing %q", bind, code, stderr.String())
		}
	}
}

// The test build's builds role boots with no keeper's channel on port 0,
// a port of the system's choosing its ready line names, as B4's helper
// reads it, answers health there, refuses the pool's report its launcher
// does not keep, listens on that one socket, and ends ExitLost when its
// standard input ends; a bind that is not loopback is refused, the one
// rule of a test build.
func TestTheTestBuildsBuildsRoleBootsOnPortZeroAndEndsWithItsInput(t *testing.T) {
	cmd := exec.Command(os.Args[0])
	homes := buildsHomes(t)
	cmd.Env = []string{helperBuilds + "=" + homes, "LOCUS_BUILDS_PORT=0",
		"LOCUS_BUILDS_BIND=127.0.0.1", "HOME=" + t.TempDir(), "GOCOVERDIR=" + t.TempDir(), "TMPDIR=" + t.TempDir()}
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	stderr := &bytes.Buffer{}
	cmd.Stderr = stderr
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = stdin.Close(); _ = cmd.Process.Kill(); _ = cmd.Wait() })
	line, _ := bufio.NewReader(stdout).ReadString('\n')
	addr, ok := strings.CutPrefix(strings.TrimSpace(line), "[Locus] builds ready on ")
	if _, port, _ := strings.Cut(addr, ":"); !ok || !strings.HasPrefix(addr, "127.0.0.1:") || port == "0" {
		t.Fatalf("the ready line is %q", line)
	}
	resp, err := buildsClient(t, homes).Post("https://"+addr+builderprotocol.HealthRoute, "application/json", strings.NewReader(`{"version":4}`))
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != 200 {
		t.Fatalf("health was answered %d", resp.StatusCode)
	}
	equal(t, "the role's listening sockets", listening(t, cmd.Process.Pid), []string{addr})
	_ = stdin.Close()
	done := make(chan struct{})
	go func() { _ = cmd.Wait(); close(done) }()
	select {
	case <-done:
	case <-time.After(30 * time.Second):
		t.Fatal("the role did not end when its input ended")
	}
	if code := cmd.ProcessState.ExitCode(); code != ExitLost ||
		!strings.Contains(stderr.String(), "the keeper's channel is lost (its standard input ended); the builds role ends") {
		t.Fatalf("the role ended %d; its standard error: %s", code, stderr.String())
	}
	var out, errs bytes.Buffer
	code := run("builds", []string{"--locus", "/nowhere/locus"}, []string{"LOCUS_BUILDS_PORT=0", "LOCUS_BUILDS_BIND=0.0.0.0"},
		strings.NewReader(""), &out, &errs, roles["builds"])
	if code != ExitConfig || out.Len() != 0 ||
		errs.String() != FatalPrefix+"LOCUS_BUILDS_BIND=0.0.0.0 is not a loopback address: the test build's builds role binds loopback alone\n" {
		t.Fatalf("a bind of 0.0.0.0 ended %d, printing %q", code, errs.String())
	}
}

// The tagged builds role ends every build it runs when its input ends: a
// build in flight, a child of its own left in its group, is ended with that
// group, and its home under the role's TMPDIR goes with it, so nothing a
// build started runs or writes there once the role has exited.
func TestTheTestBuildsBuildsRoleEndsItsBuildsWhenItsInputEnds(t *testing.T) {
	cmd, tmp, marker := buildsRoleCommand(t)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	stderr := &bytes.Buffer{}
	cmd.Stderr = stderr
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = stdin.Close(); _ = cmd.Process.Kill(); _ = cmd.Wait() })
	child := buildInFlight(t, cmd, stdout, marker, tmp)

	_ = stdin.Close()
	endsAsLost(t, cmd, child, tmp, stderr.String)
}

// The tagged builds role held as the core's helper holds it, its input one
// pipe and its output and error another, ends as a Port's close ends it:
// both pipes closed at once. Its first line on losing its input then meets
// a closed output, and the role still ends its builds and exits as lost,
// ended by no signal.
func TestTheTestBuildsBuildsRoleEndsItsBuildsWhenItsInputAndOutputEndTogether(t *testing.T) {
	cmd, tmp, marker := buildsRoleCommand(t)
	inR, inW, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	outR, outW, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	cmd.Stdin, cmd.Stdout, cmd.Stderr = inR, outW, outW
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	inR.Close()
	outW.Close()
	t.Cleanup(func() { _ = inW.Close(); _ = outR.Close(); _ = cmd.Process.Kill(); _ = cmd.Wait() })
	child := buildInFlight(t, cmd, outR, marker, tmp)

	inW.Close()
	outR.Close()
	endsAsLost(t, cmd, child, tmp, func() string { return "(its output was closed)" })
}

// A build the tagged builds role starts keeps SIGPIPE's default disposition,
// as the shipped keeper's spawns do: how the role keeps itself alive past a
// closed output reaches none of its children.
func TestABuildOfTheTestBuildsBuildsRoleKeepsSIGPIPEsDefault(t *testing.T) {
	cmd, tmp, marker := buildsRoleCommand(t)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	stderr := &bytes.Buffer{}
	cmd.Stderr = stderr
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = stdin.Close(); _ = cmd.Process.Kill(); _ = cmd.Wait() })
	child := buildInFlight(t, cmd, stdout, marker, tmp)

	status, err := os.ReadFile("/proc/" + strconv.Itoa(child) + "/status")
	if err != nil {
		t.Fatal(err)
	}
	ignored := ""
	for _, l := range strings.Split(string(status), "\n") {
		if v, ok := strings.CutPrefix(l, "SigIgn:"); ok {
			ignored = strings.TrimSpace(v)
		}
	}
	mask, err := strconv.ParseUint(ignored, 16, 64)
	if err != nil {
		t.Fatalf("the build's child's SigIgn is %q", ignored)
	}
	// SIGPIPE is 13: bit 12 of the mask.
	if mask&(1<<(syscall.SIGPIPE-1)) != 0 {
		t.Errorf("the build's child ignores SIGPIPE (SigIgn %s)", ignored)
	}

	_ = stdin.Close()
	endsAsLost(t, cmd, child, tmp, stderr.String)
}

// builder is the home whose builds the tagged builds role runs here, and
// builderSecret its secret.
const builder = "abcdefghijklmnop"

var builderSecret = strings.Repeat("ab", 32)

// buildsHomes is a Locus folder that has the builder's file.
func buildsHomes(t *testing.T) string {
	t.Helper()
	folder := t.TempDir()
	home := runtimetest.Start(t)
	home.Home, home.Secret = builder, builderSecret
	home.Known(locushomes.Folder(folder))
	return folder
}

// buildsClient asks the builds role as the homes of the Locus folder do.
func buildsClient(t *testing.T, folder string) *http.Client {
	t.Helper()
	loci, err := locushomes.Folder(folder).Loci()
	if err != nil {
		t.Fatal(err)
	}
	config, err := certified.Dials("builds", loci)
	if err != nil {
		t.Fatal(err)
	}
	return &http.Client{Transport: &http.Transport{TLSClientConfig: config}}
}

// buildsRoleCommand is the tagged builds role, run as a re-run of this test
// binary, on loopback, with stubs on its PATH in place of the build's
// toolchain: its npm starts a child that outlives the build's own script,
// names it in marker, and waits; node on PATH makes JavaScript a toolchain.
// tmp is the role's TMPDIR, where the builds' homes go.
func buildsRoleCommand(t *testing.T) (cmd *exec.Cmd, tmp, marker string) {
	t.Helper()
	bin, marks := t.TempDir(), t.TempDir()
	tmp = t.TempDir()
	marker = filepath.Join(marks, "child")
	stubs := map[string]string{
		"npm":  "#!/bin/sh\n/bin/sleep 600 &\necho $! > " + marker + ".new\n/bin/mv " + marker + ".new " + marker + "\nwait\n",
		"node": "#!/bin/sh\nexit 0\n",
	}
	for name, text := range stubs {
		if err := os.WriteFile(filepath.Join(bin, name), []byte(text), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	cmd = exec.Command(os.Args[0])
	cmd.Env = []string{helperBuilds + "=" + buildsHomes(t), "LOCUS_BUILDS_PORT=0",
		"LOCUS_BUILDS_BIND=127.0.0.1", "HOME=" + t.TempDir(), "GOCOVERDIR=" + t.TempDir(), "TMPDIR=" + tmp,
		"PATH=" + bin + ":/usr/bin:/bin"}
	return cmd, tmp, marker
}

// buildInFlight reads the started role's ready line from out, posts it a
// signed tincture build, and answers the pid of the child the build's npm
// names, once the build holds its one home under tmp.
func buildInFlight(t *testing.T, cmd *exec.Cmd, out io.Reader, marker, tmp string) int {
	t.Helper()
	line, _ := bufio.NewReader(out).ReadString('\n')
	addr, ok := strings.CutPrefix(strings.TrimSpace(line), "[Locus] builds ready on ")
	if !ok {
		t.Fatalf("the ready line is %q", line)
	}
	body, err := json.Marshal(map[string]any{
		"version": builderprotocol.Version, "athanor_id": "family@example", "language": "javascript",
		"target_type": "tincture", "resolve": false, "deadline": time.Now().Add(2 * time.Minute).UnixMilli(),
		"sources": []map[string]string{
			{"path": "package.json", "base64": base64.StdEncoding.EncodeToString([]byte("{}"))},
			{"path": "package-lock.json", "base64": base64.StdEncoding.EncodeToString([]byte("{}"))},
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	root, _ := macenvelope.DecodeRoot(builderSecret)
	e := macenvelope.Envelope{Prefix: builderprotocol.Label, Kind: "request",
		Fields: []macenvelope.Field{{Name: "home", Type: macenvelope.String}, {Name: "ts", Type: macenvelope.Integer}, {Name: "nonce", Type: macenvelope.String}}}
	header, err := e.Header(locushomes.RoleKey(root, "builds", ""),
		macenvelope.Message{"home": builder, "ts": uint64(time.Now().UnixMilli()), "nonce": "role-ends-its-builds"}, body)
	if err != nil {
		t.Fatal(err)
	}
	req, err := http.NewRequest(http.MethodPost, "https://"+addr+builderprotocol.BuildRoute, bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("x-cyfr-auth", header)
	client := buildsClient(t, strings.TrimPrefix(cmd.Env[0], helperBuilds+"="))
	go func() {
		// The answer streams until the role ends; what it holds is not this
		// test's.
		if resp, err := client.Do(req); err == nil {
			_, _ = io.Copy(io.Discard, resp.Body)
			resp.Body.Close()
		}
	}()
	child := 0
	for end := time.Now().Add(30 * time.Second); child == 0; {
		if text, err := os.ReadFile(marker); err == nil {
			child, _ = strconv.Atoi(strings.TrimSpace(string(text)))
		} else if time.Now().After(end) {
			t.Fatal("the build named no child within 30 s")
		} else {
			time.Sleep(20 * time.Millisecond) // sleep-ok: a bounded wait for the build's own file
		}
	}
	if child < 2 {
		t.Fatalf("no child's pid: %d", child)
	}
	if homes := buildHomes(t, tmp); len(homes) != 1 {
		t.Fatalf("the build in flight holds %v under the role's TMPDIR", homes)
	}
	return child
}

// endsAsLost waits for the role to end, and holds that it ended as a role
// whose keeper's channel is lost, ended by no signal, with the build's child
// gone and no home left under tmp. A child still alive is ended by its
// exact pid, its command line checked first as the stub's.
func endsAsLost(t *testing.T, cmd *exec.Cmd, child int, tmp string, said func() string) {
	t.Helper()
	done := make(chan struct{})
	go func() { _ = cmd.Wait(); close(done) }()
	select {
	case <-done:
	case <-time.After(30 * time.Second):
		t.Fatal("the role did not end")
	}
	ws := cmd.ProcessState.Sys().(syscall.WaitStatus)
	if ws.Signaled() || ws.ExitStatus() != ExitLost {
		t.Errorf("the role ended %v (exit %d, signalled %v); its standard error: %s", ws, ws.ExitStatus(), ws.Signaled(), said())
	}
	if !goneWithin(child, 5*time.Second) {
		if cmdline, err := os.ReadFile("/proc/" + strconv.Itoa(child) + "/cmdline"); err == nil &&
			strings.HasPrefix(string(cmdline), "/bin/sleep\x00600") {
			_ = syscall.Kill(child, syscall.SIGKILL)
		}
		t.Errorf("the build's child %d outlived the role", child)
	}
	if homes := buildHomes(t, tmp); len(homes) != 0 {
		t.Errorf("the role left %v under its TMPDIR", homes)
	}
}

// buildHomes are the builds' homes the direct launcher made under dir.
func buildHomes(t *testing.T, dir string) []string {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	var homes []string
	for _, e := range entries {
		if strings.HasPrefix(e.Name(), "locus-build-") {
			homes = append(homes, e.Name())
		}
	}
	return homes
}

// goneWithin is whether pid has ended, gone or a zombie not yet reaped,
// within d: whoever reaps an orphan does so in its own time.
func goneWithin(pid int, d time.Duration) bool {
	for end := time.Now().Add(d); ; {
		stat, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/stat")
		if err != nil {
			return true
		}
		// The state follows the command's closing parenthesis.
		if i := bytes.LastIndexByte(stat, ')'); i > 0 && i+2 < len(stat) && stat[i+2] == 'Z' {
			return true
		}
		if time.Now().After(end) {
			return false
		}
		time.Sleep(20 * time.Millisecond) // sleep-ok: a bounded check of another process's state
	}
}
