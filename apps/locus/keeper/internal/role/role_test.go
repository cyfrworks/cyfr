// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !directlaunch

package role

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runtime"
)

// overHTTP serves handler in the clear, as no role is served, for what a role does
// whatever its service.
func overHTTP(handler http.Handler, log *Log) serving {
	return func(ln net.Listener) error { return server(handler, log).Serve(listener.Accepting(ln)) }
}

// helperEnv names the service a re-run of this test binary boots as the
// runtime role (TestMain): its environment is otherwise the role's own.
const helperEnv = "ROLE_TEST_SERVICE"

// testRoles are the roles a helper boots: the runtime as the binary
// serves it (runtime_test.go plays the keeper it asks), a stand-in for it
// that asks the keeper nothing, for what the role itself does whatever its
// service, one whose owner fails outside any handler, and the builds and
// backends roles as the binary serves them (buildsrole_test.go).
var testRoles = map[string]role{
	"runtime": roles["runtime"],
	"stand-in": runtimeRole(func(_ context.Context, _ Settings, _ runtime.Keeper, log *Log) (serving, error) {
		return overHTTP(http.NotFoundHandler(), log), nil
	}),
	"failing-owner": runtimeRole(func(_ context.Context, _ Settings, _ runtime.Keeper, log *Log) (serving, error) {
		return overHTTP(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			go func() { panic("an owner of the role's state failed") }()
			w.WriteHeader(http.StatusAccepted)
		}), log), nil
	}),
	"builds":   roles["builds"],
	"backends": roles["backends"],
}

func TestMain(m *testing.M) {
	if name := os.Getenv(helperEnv); name != "" {
		role := "runtime"
		if _, its := roles[name]; its {
			role = name
		}
		os.Exit(run(role, nil, os.Environ(), os.Stdin, os.Stdout, os.Stderr, testRoles[name]))
	}
	os.Exit(m.Run())
}

var fixtures = filepath.Join("..", "..", "..", "..", "..", "contracts", "vectors")

type settingsVectors struct {
	Variables []struct {
		Name        string          `json:"name"`
		Setting     string          `json:"setting"`
		Accepted    json.RawMessage `json:"accepted"`
		Default     any             `json:"default"`
		DefaultFrom string          `json:"default_from"`
		Min         *int            `json:"min"`
		Max         *int            `json:"max"`
		MaxLength   *int            `json:"max_length"`
	} `json:"variables"`
	Environment map[string]string `json:"environment"`
	Reads       []struct {
		Environment map[string]string `json:"environment"`
		Settings    map[string]any    `json:"settings"`
		Why         string            `json:"why"`
	} `json:"reads"`
	Refusals []struct {
		Environment map[string]string `json:"environment"`
		Message     string            `json:"message"`
		Why         string            `json:"why"`
	} `json:"refusals"`
}

func loadSettings(t *testing.T) settingsVectors {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(fixtures, "locus_settings.json"))
	if err != nil {
		t.Fatal(err)
	}
	var v settingsVectors
	if err := json.Unmarshal(data, &v); err != nil {
		t.Fatal(err)
	}
	return v
}

func environ(env map[string]string) []string {
	out := make([]string, 0, len(env))
	for name, value := range env {
		out = append(out, name+"="+value)
	}
	return out
}

func (s Settings) asVector() map[string]any {
	return map[string]any{
		"service_id": s.ServiceID, "bind": s.Bind,
		"port": float64(s.Port), "idle_ttl_ms": float64(s.IdleTTLMs), "watchdog_grace_ms": float64(s.WatchdogGraceMs),
		"release_grace_ms": float64(s.ReleaseGraceMs), "attach_dir": s.AttachDir, "log_level": s.LogLevel, "log_format": s.LogFormat,
	}
}

// The names the runtime role reads are the vector's, in its order, each
// with what it accepts, its default and its range.
func TestTheRolesVariablesAreTheVectors(t *testing.T) {
	v := loadSettings(t)
	if len(v.Variables) != len(variables) {
		t.Fatalf("%d variables for the vector's %d", len(variables), len(v.Variables))
	}
	for i, want := range v.Variables {
		got := variables[i]
		var accepted, wantAccepted any = got.Accepted, nil
		if got.Values != nil {
			list := make([]any, len(got.Values))
			for i, v := range got.Values {
				list[i] = v
			}
			accepted = list
		}
		_ = json.Unmarshal(want.Accepted, &wantAccepted)
		def := got.Default
		if n, ok := def.(int); ok {
			def = float64(n)
		}
		if got.Name != want.Name || got.Setting != want.Setting || !reflect.DeepEqual(accepted, wantAccepted) ||
			!reflect.DeepEqual(def, want.Default) {
			t.Errorf("variable %d is %+v, the vector's %+v", i, got, want)
		}
		if want.Min != nil && (got.Min != *want.Min || got.Max != *want.Max || got.MaxLength != *want.MaxLength) {
			t.Errorf("%s reads %d..%d in %d characters, the vector %d..%d in %d", got.Name, got.Min, got.Max, got.MaxLength, *want.Min, *want.Max, *want.MaxLength)
		}
		if want.DefaultFrom != "" && (want.DefaultFrom != protocol.RunDirEnv || got.Setting != "attach_dir") {
			t.Errorf("%s defaults from %s", want.Name, want.DefaultFrom)
		}
	}
}

// Every environment the vector reads is the runtime's settings it names,
// every default and range edge among them.
func TestEveryReadOfTheVectorIsTheRolesSettings(t *testing.T) {
	v := loadSettings(t)
	if len(v.Reads) < 28 {
		t.Fatalf("only %d reads", len(v.Reads))
	}
	for _, read := range v.Reads {
		s, err := Runtime(environ(read.Environment))
		if err != nil {
			t.Errorf("%s: refused: %v", read.Why, err)
			continue
		}
		if got := s.asVector(); !reflect.DeepEqual(got, read.Settings) {
			t.Errorf("%s: read as %v, the vector %v", read.Why, got, read.Settings)
		}
	}
}

// Every environment the vector refuses ends the role's boot with its
// message, on one FatalPrefix line of standard error and ExitConfig, and
// none shows a key it was given that is no setting of its.
func TestEveryRefusalOfTheVectorEndsTheBootWithItsMessage(t *testing.T) {
	v := loadSettings(t)
	if len(v.Refusals) < 54 {
		t.Fatalf("only %d refusals", len(v.Refusals))
	}
	for _, refusal := range v.Refusals {
		if _, err := Runtime(environ(refusal.Environment)); err == nil || err.Error() != refusal.Message {
			t.Errorf("%s: Runtime answers %v, the vector %q", refusal.Why, err, refusal.Message)
			continue
		}
		stdout, stderr, code := boot(t, refusal.Environment, "runtime", nil)
		if code != ExitConfig || stdout != "" || stderr != FatalPrefix+refusal.Message+"\n" {
			t.Errorf("%s: the boot ended %d, printing %q and %q", refusal.Why, code, stdout, stderr)
		}
		if key := refusal.Environment["LOCUS_RUNTIME_KEY"]; key != "" && strings.Contains(stderr, key) {
			t.Errorf("%s: the refusal shows the key", refusal.Why)
		}
	}
}

// coverDir is the setting that gives the test binary, run again as the
// role, a folder for its coverage data: built with coverage and without
// one, it ends by writing a warning to the standard error these tests
// compare whole.
func coverDir(t *testing.T) string {
	t.Helper()
	return "GOCOVERDIR=" + t.TempDir()
}

// boot runs this test binary as the role booting service, with env alone
// as its environment and channel, if any, as its fd 3, until it ends.
func boot(t *testing.T, env map[string]string, service string, channel *os.File) (stdout, stderr string, code int) {
	t.Helper()
	cmd := exec.Command(os.Args[0])
	cmd.Env = append(environ(env), helperEnv+"="+service, coverDir(t))
	if channel != nil {
		cmd.ExtraFiles = []*os.File{channel}
	}
	var out, errs bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &errs
	err := cmd.Run()
	var exit *exec.ExitError
	if err != nil && !errors.As(err, &exit) {
		t.Fatal(err)
	}
	return out.String(), errs.String(), cmd.ProcessState.ExitCode()
}

// channelPair is a connected stream pair: the test's end, and the role's,
// with the name KEEPER_CHANNEL gives it.
func channelPair(t *testing.T) (ours net.Conn, theirs *os.File, name string) {
	t.Helper()
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM|syscall.SOCK_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	mine := os.NewFile(uintptr(fds[0]), "keeper-end")
	ours, err = net.FileConn(mine)
	mine.Close()
	if err != nil {
		t.Fatal(err)
	}
	theirs = os.NewFile(uintptr(fds[1]), "role-end")
	t.Cleanup(func() { ours.Close(); theirs.Close() })
	name, err = os.Readlink("/proc/self/fd/" + strconv.Itoa(fds[1]))
	if err != nil {
		t.Fatal(err)
	}
	return ours, theirs, name
}

// roleEnv is a runtime role's environment as the keeper gives it, its run
// folder a private directory of the test's, listening on a port of its
// choosing, with more beside it.
func roleEnv(t *testing.T, channel string, more map[string]string) map[string]string {
	runDir := t.TempDir()
	if err := os.Chmod(runDir, 0o700); err != nil {
		t.Fatal(err)
	}
	env := map[string]string{
		"LOCUS_RUNTIME_PORT": "0",
		protocol.RunDirEnv:   runDir,
		protocol.ChannelEnv:  channel,
	}
	for name, value := range more {
		env[name] = value
	}
	return env
}

// started is a role booted as a process of its own, with what it printed.
type started struct {
	cmd    *exec.Cmd
	ready  string
	stderr *syncBuffer
}

// start boots service as the role with env and channel as its fd 3, and
// answers once its ready line was read.
func start(t *testing.T, env map[string]string, service string, channel *os.File) *started {
	t.Helper()
	return startWith(t, env, service, channel, nil)
}

// startWith is start with stdin, if any, as the role's standard input.
func startWith(t *testing.T, env map[string]string, service string, channel, stdin *os.File) *started {
	t.Helper()
	cmd := exec.Command(os.Args[0])
	cmd.Env = append(environ(env), helperEnv+"="+service, coverDir(t))
	cmd.ExtraFiles = []*os.File{channel}
	if stdin != nil {
		cmd.Stdin = stdin
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	stderr := &syncBuffer{}
	cmd.Stderr = stderr
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = cmd.Process.Kill(); _ = cmd.Wait() })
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
	if !strings.HasSuffix(line, "\n") {
		t.Fatalf("the role printed no ready line; its standard error: %s", stderr.String())
	}
	return &started{cmd: cmd, ready: strings.TrimSuffix(line, "\n"), stderr: stderr}
}

// port is the port a ready line names, which a ready line of any other
// form does not.
func port(t *testing.T, ready string) string {
	t.Helper()
	address, ok := strings.CutPrefix(ready, "[Locus] runtime ready on ")
	_, p, err := net.SplitHostPort(address)
	if !ok || err != nil {
		t.Fatalf("the ready line %q names no address", ready)
	}
	return p
}

// ended waits for the role's end within a bound sized for a loaded runner.
func (s *started) ended(t *testing.T) int {
	t.Helper()
	done := make(chan struct{})
	go func() { _ = s.cmd.Wait(); close(done) }()
	select {
	case <-done:
	case <-time.After(30 * time.Second):
		t.Fatalf("the role did not end; its standard error: %s", s.stderr.String())
	}
	return s.cmd.ProcessState.ExitCode()
}

// A role bound to port 0 prints the port its listener took on its ready
// line, where its listener answers; it ends ExitLost once its keeper's
// channel is lost, saying so.
func TestTheReadyLineNamesThePortTheRoleListensOn(t *testing.T) {
	keeper, theirs, name := channelPair(t)
	role := start(t, roleEnv(t, name, nil), "stand-in", theirs)
	p := port(t, role.ready)
	resp, err := http.Get("http://127.0.0.1:" + p + "/")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("the listener answered %d", resp.StatusCode)
	}
	keeper.Close()
	if code := role.ended(t); code != ExitLost {
		t.Fatalf("the role ended %d on its channel's loss; its standard error: %s", code, role.stderr.String())
	}
	if want := "[Locus] error: the keeper's channel is lost (the keeper closed it); the runtime role ends, and every spawn it held with it\n"; role.stderr.String() != want {
		t.Fatalf("the role's standard error is %q", role.stderr.String())
	}
}

// The shipped role never reads its standard input: given one that holds
// bytes and then ends, it serves on, ends only at its keeper's channel's
// loss, and leaves every byte unread. Only the test build's role reads its
// input, as its keeper's channel (keeper_directlaunch.go).
func TestTheShippedRoleReadsNoStandardInputAndGoesOnWhenItEnds(t *testing.T) {
	in, out, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { in.Close() })
	if _, err := out.WriteString("unread\n"); err != nil {
		t.Fatal(err)
	}
	out.Close()
	keeper, theirs, name := channelPair(t)
	role := startWith(t, roleEnv(t, name, nil), "stand-in", theirs, in)
	resp, err := http.Get("http://127.0.0.1:" + port(t, role.ready) + "/")
	if err != nil {
		t.Fatalf("the role whose input ended does not serve: %v; its standard error: %s", err, role.stderr.String())
	}
	resp.Body.Close()
	keeper.Close()
	if code := role.ended(t); code != ExitLost {
		t.Fatalf("the role ended %d; its standard error: %s", code, role.stderr.String())
	}
	if want := "[Locus] error: the keeper's channel is lost (the keeper closed it); the runtime role ends, and every spawn it held with it\n"; role.stderr.String() != want {
		t.Fatalf("the role's standard error is %q", role.stderr.String())
	}
	if left, _ := io.ReadAll(in); string(left) != "unread\n" {
		t.Fatalf("the role read its standard input: %q is left of it", left)
	}
}

// The shipped role ends at its keeper's channel's loss though its standard
// error has lost its reader, so the line that says so cannot be written: Go
// ends a process whose write to a broken pipe on descriptor 2 fails, by
// SIGPIPE. The keeper retires a role's spawns at its end however it ended
// (serve's TestAGoRoleThatLosesItsChannelEndsAndStartsAgainAlone).
func TestTheShippedRoleEndsAtItsChannelsLossThoughItsStandardErrorHasNoReader(t *testing.T) {
	keeper, theirs, name := channelPair(t)
	errR, errW, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(os.Args[0])
	cmd.Env = append(environ(roleEnv(t, name, nil)), helperEnv+"=stand-in", coverDir(t))
	cmd.ExtraFiles = []*os.File{theirs}
	cmd.Stderr = errW
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = cmd.Process.Kill(); _ = cmd.Wait() })
	errW.Close()
	read := make(chan string, 1)
	go func() {
		line, _ := bufio.NewReader(stdout).ReadString('\n')
		read <- line
	}()
	select {
	case line := <-read:
		if !strings.HasPrefix(line, "[Locus] runtime ready on ") {
			t.Fatalf("the role printed %q", line)
		}
	case <-time.After(30 * time.Second):
		t.Fatal("the role printed no ready line")
	}
	errR.Close()
	keeper.Close()
	done := make(chan struct{})
	go func() { _ = cmd.Wait(); close(done) }()
	select {
	case <-done:
	case <-time.After(30 * time.Second):
		t.Fatal("the role whose standard error has no reader did not end at its channel's loss")
	}
	if ws, ok := cmd.ProcessState.Sys().(syscall.WaitStatus); !ok || !ws.Signaled() || ws.Signal() != syscall.SIGPIPE {
		t.Fatalf("the role ended %v, not by SIGPIPE", cmd.ProcessState)
	}
}

// A role whose listener cannot bind its port ends its boot ExitStart,
// naming the address.
func TestARoleThatCannotListenEndsItsBoot(t *testing.T) {
	taken, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer taken.Close()
	_, p, _ := net.SplitHostPort(taken.Addr().String())
	_, theirs, name := channelPair(t)
	stdout, stderr, code := boot(t, roleEnv(t, name, map[string]string{"LOCUS_RUNTIME_PORT": p}), "runtime", theirs)
	if code != ExitStart || stdout != "" || !strings.HasPrefix(stderr, FatalPrefix+"the runtime role cannot listen on 127.0.0.1:"+p+": ") || strings.Count(stderr, "\n") != 1 {
		t.Fatalf("the boot ended %d, printing %q and %q", code, stdout, stderr)
	}
}

// A role is started only by the keeper: one whose fd 3 is not the channel
// KEEPER_CHANNEL names, or with no fd 3, ends its boot ExitConfig.
func TestARoleWithoutTheKeepersChannelEndsItsBoot(t *testing.T) {
	_, theirs, name := channelPair(t)
	for _, c := range []struct {
		why     string
		channel *os.File
		named   string
	}{
		{"no fd 3", nil, name},
		{"another socket on fd 3", theirs, "socket:[1]"},
		{"no name", theirs, ""},
	} {
		stdout, stderr, code := boot(t, roleEnv(t, c.named, nil), "runtime", c.channel)
		if code != ExitConfig || stdout != "" || !strings.HasPrefix(stderr, FatalPrefix+"a Locus role runs only under cyfr-locus") {
			t.Errorf("%s: the boot ended %d, printing %q and %q", c.why, code, stdout, stderr)
		}
	}
}

// A handler's panic fails its own request, its connection closed, logged
// as one error line of the role's log; the next request is answered and
// the role lives.
func TestAHandlersPanicFailsItsRequestAlone(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	var logged syncBuffer
	go func() {
		_ = overHTTP(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/fails" {
				panic("a handler failed")
			}
			w.WriteHeader(http.StatusNoContent)
		}), NewLog(&logged, "info", "json"))(ln)
	}()
	defer ln.Close()
	base := "http://" + ln.Addr().String()
	client := &http.Client{Transport: &http.Transport{DisableKeepAlives: true}}
	if resp, err := client.Get(base + "/fails"); err == nil {
		resp.Body.Close()
		t.Fatalf("the failed request was answered %d", resp.StatusCode)
	}
	resp, err := client.Get(base + "/answers")
	if err != nil {
		t.Fatalf("the next request: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("the next request was answered %d", resp.StatusCode)
	}
	lines := strings.Split(strings.TrimSuffix(logged.String(), "\n"), "\n")
	var entry map[string]string
	if len(lines) != 1 || json.Unmarshal([]byte(lines[0]), &entry) != nil || entry["level"] != "error" ||
		!strings.Contains(entry["message"], "panic serving") || !strings.Contains(entry["message"], "a handler failed") {
		t.Fatalf("the panic was logged as %q", logged.String())
	}
}

// A panic anywhere but a handler, an owner the role's service runs among
// them, is not recovered: the process ends, and the keeper's restart is
// the only restart.
func TestAPanicOutsideAHandlerEndsTheRole(t *testing.T) {
	_, theirs, name := channelPair(t)
	role := start(t, roleEnv(t, name, nil), "failing-owner", theirs)
	resp, err := http.Get("http://127.0.0.1:" + port(t, role.ready) + "/")
	if err == nil {
		resp.Body.Close()
	}
	if code := role.ended(t); code != 2 || !strings.Contains(role.stderr.String(), "panic: an owner of the role's state failed") {
		t.Fatalf("the role ended %d; its standard error: %s", code, role.stderr.String())
	}
}

// A level keeps the lines at least as severe as it, and the format is
// logx's text or JSON.
func TestTheLogKeepsItsLevelsLines(t *testing.T) {
	for _, c := range []struct {
		level string
		want  string
	}{
		{"debug", "[Locus] info: i\n[Locus] warning: w\n[Locus] error: e\n"},
		{"info", "[Locus] info: i\n[Locus] warning: w\n[Locus] error: e\n"},
		{"notice", "[Locus] warning: w\n[Locus] error: e\n"},
		{"warning", "[Locus] warning: w\n[Locus] error: e\n"},
		{"error", "[Locus] error: e\n"},
		{"critical", ""},
		{"emergency", ""},
	} {
		var out bytes.Buffer
		l := NewLog(&out, c.level, "text")
		l.Info("i")
		l.Warn("w")
		l.Error("e")
		if out.String() != c.want {
			t.Errorf("at %s the log holds %q", c.level, out.String())
		}
	}
	var out bytes.Buffer
	NewLog(&out, "info", "json").Warn("w")
	var entry map[string]string
	if err := json.Unmarshal(out.Bytes(), &entry); err != nil || entry["level"] != "warning" || entry["message"] != "w" || entry["service"] != LogComponent {
		t.Fatalf("a JSON line %q", out.String())
	}
}

// The nonce table refuses a home's nonce for two header windows from when it is
// first seen, and takes it again after; another home's is another.
func TestANonceIsFreshOnceForTwoHeaderWindows(t *testing.T) {
	const window, at = 30_000, int64(1_789_305_250_000)
	n := NewNonces(window)
	for i, c := range []struct {
		home, nonce string
		now         int64
		fresh       bool
	}{
		{"h", "n_a", at, true}, {"h", "n_a", at, false}, {"i", "n_a", at, true}, {"h", "n_b", at + 1, true}, {"h", "n_a", at + window, false},
		{"h", "n_a", at + 2*window, false}, {"h", "n_a", at + 2*window + 1, true}, {"h", "n_b", at + 2*window + 1, false}, {"h", "n_b", at + 2*window + 2, true},
	} {
		if got := n.Fresh(c.home, c.nonce, c.now); got != c.fresh {
			t.Errorf("case %d: %s's %s at %d is fresh %t", i, c.home, c.nonce, c.now-at, got)
		}
	}
}

// A home that has as many nonces as one may is told of no other that it is fresh
// until its oldest are let go of, and another home's are taken meanwhile.
func TestTheNoncesOfAHomeAreBoundedForThatHomeAlone(t *testing.T) {
	const window, at = 30_000, int64(1_789_305_250_000)
	n := NewNonces(window)
	for i := range maxHomeNonces {
		if !n.Fresh("h", fmt.Sprint("n_", i), at+int64(i/2)) {
			t.Fatalf("nonce %d is not fresh", i)
		}
	}
	if n.Fresh("h", "one_more", at+2*window) {
		t.Error("a home at its bound was told that one more nonce is fresh")
	}
	if !n.Fresh("i", "n_0", at+2*window) || n.Fresh("i", "n_0", at+2*window) {
		t.Error("another home's nonce is not taken once while the first is at its bound")
	}
	if n.Fresh("h", "n_9", at+2*window) {
		t.Error("a nonce of the home at its bound is fresh again")
	}
	// The first two are past their windows: the home has room for as many.
	for i, fresh := range []bool{true, true, false} {
		if got := n.Fresh("h", fmt.Sprint("more_", i), at+2*window+1); got != fresh {
			t.Errorf("nonce %d past the bound, once two were let go of, is fresh %t", i, got)
		}
	}
	if !n.Fresh("j", "n", at+10*window) || len(n.until) != 1 || len(n.held) != 1 || len(n.seen) != 1 {
		t.Errorf("long after, %d nonces of %d homes are held", len(n.until), len(n.held))
	}
}

// syncBuffer is a buffer a server's goroutines write while the test reads.
type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

// A role whose listener fails once it is ready ends ExitLost, saying so:
// its listener is what it holds besides its channel.
func TestARoleWhoseListenerFailsEnds(t *testing.T) {
	// The keeper's end stays open to the test's end (channelPair).
	_, theirs, _ := channelPair(t)
	conn, err := net.FileConn(theirs)
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	if err := os.Chmod(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	var logged syncBuffer
	log := NewLog(&logged, "info", "text")
	client, err := keeperclient.New(conn, dir, log)
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ended := make(chan int, 1)
	k := keeperOf{lost: client.Lost(), cause: client.Cause, close: func() {}}
	go func() { ended <- serveUntil("runtime", ln, overHTTP(http.NotFoundHandler(), log), k, log) }()
	ln.Close()
	select {
	case code := <-ended:
		if code != ExitLost || !strings.HasPrefix(logged.String(), "[Locus] error: the runtime role's listener failed (") {
			t.Fatalf("the role ended %d, logging %q", code, logged.String())
		}
	case <-time.After(10 * time.Second):
		t.Fatalf("a role whose listener failed lives on; its log: %q", logged.String())
	}
}

// A role named nowhere, one this binary does not serve, or more than one is
// refused with the usage line and ExitUsage, the keeper's own 64.
func TestARoleOfNoNameItServesIsRefusedItsUsage(t *testing.T) {
	for _, args := range [][]string{nil, {"builds", "more"}, {"backends", "more"}, {"spare"}, {"runtime", "more"}} {
		if code := Main(args); code != ExitUsage || ExitUsage != 64 {
			t.Errorf("cyfr-locus role %q ended %d", args, code)
		}
	}
}

// Whatever a stranger words itself in what it is not taken for, it is told once an hour,
// and a home that is refused meanwhile is told of still.
func TestAStrangersWordsLeaveRoomForARefusal(t *testing.T) {
	var out bytes.Buffer
	lines := &errorLines{log: NewLog(&out, "warning", "text"), untaken: map[string]time.Time{}}
	says := func(why string) {
		_, _ = fmt.Fprintf(lines, "http: TLS handshake error from 172.18.0.9:4711: %s\n", why)
	}
	for i := range 300 {
		says(fmt.Sprintf("tls: client requested unsupported application protocols ([%q])", fmt.Sprint("p: ", i)))
		says(fmt.Sprintf("tls: client offered only unsupported versions: [%x]", i))
		says(fmt.Sprintf("tls: oversized record received with length %d", 20_000+i))
		says(fmt.Sprintf("tls: received record with version %x when expecting version %x", i, 0x303))
		says(fmt.Sprintf("remote error: tls: alert(%d)", i))
	}
	says("remote error: tls: bad certificate")
	says("remote error: tls: expired certificate")
	if told := strings.Count(out.String(), "a connection was not taken"); told != 7 ||
		!strings.Contains(out.String(), "bad certificate") || !strings.Contains(out.String(), "expired certificate") {
		t.Fatalf("%d were told:\n%s", told, out.String())
	}
}
