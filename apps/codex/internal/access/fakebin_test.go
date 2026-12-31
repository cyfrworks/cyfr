// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

// fakeDockerMain is the test binary as docker: it answers one call from
// the fake model in the state file at statePath, recording the call with
// the facts only a real child shows (its environment, its process group,
// the lock's descriptor), and saves the model back. `sleep-forever PIDFILE`
// writes its pid and never ends.
func fakeDockerMain(statePath string) int {
	args := os.Args[1:]
	if len(args) == 2 && args[0] == "sleep-forever" {
		writesWhole(args[1], strconv.Itoa(os.Getpid()))
		blockForever()
	}
	release := lockState(statePath)
	f := &fakeDocker{mu: &sync.Mutex{}, st: &fakeState{Marks: map[string]string{}}}
	if err := loadState(statePath, f); err != nil {
		release()
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	dir, _ := os.Getwd()
	f.dir = dir
	call := &fakeCall{Args: args, Dir: dir, OwnGroup: ownGroupNow(), LockFD: lockFDIsLock(dir)}
	for _, kv := range os.Environ() {
		name, _, _ := strings.Cut(kv, "=")
		if strings.HasPrefix(strings.ToUpper(name), "COMPOSE_") || strings.HasPrefix(name, "DOCKER_") {
			call.Env = append(call.Env, kv)
		}
	}
	if readsStdin(args) {
		data, _ := io.ReadAll(os.Stdin)
		call.Stdin = string(data)
	}
	if p := f.st.Pause; p != nil && !p.Done && strings.Contains(strings.Join(args, " "), p.Match) {
		p.Done = true
		saveState(statePath, f)
		release()
		writesWhole(p.Paused, strconv.Itoa(os.Getpid()))
		for {
			if _, err := os.Stat(p.Release); err == nil {
				break
			}
			time.Sleep(20 * time.Millisecond)
		}
		release = lockState(statePath)
		if err := loadState(statePath, f); err != nil {
			release()
			return 1
		}
	}
	a := f.handle(call)
	saveState(statePath, f)
	release()
	os.Stdout.WriteString(a.Stdout)
	os.Stderr.WriteString(a.Stderr)
	if len(args) > 0 && args[0] == "attach" && a.Code == 0 {
		blockForever()
	}
	return a.Code
}

// writesWhole has the file at path hold text. It is there with all of that or not
// at all: a test that waits for it reads it as soon as it is there.
func writesWhole(path, text string) {
	beside := path + ".new"
	os.WriteFile(beside, []byte(text), 0o600)
	os.Rename(beside, path)
}

func loadState(path string, f *fakeDocker) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return json.Unmarshal(data, f.st)
}

func saveState(path string, f *fakeDocker) {
	data, _ := json.Marshal(f.st)
	tmp := path + ".tmp"
	os.WriteFile(tmp, data, 0o600)
	os.Rename(tmp, path)
}

// lockState takes the state file's own lock, so concurrent fake docker
// processes answer one at a time.
func lockState(path string) func() {
	for {
		f, err := os.OpenFile(path+".lock", os.O_RDWR|os.O_CREATE, 0o600)
		if err == nil {
			if busy, err := lockExclusive(f); err == nil && !busy {
				return func() { f.Close() }
			}
			f.Close()
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// binaryDocker points an engine's system docker at the fake model in a
// state file: the test binary is docker, and its own watchdog.
func binaryDocker(e *Engine, statePath string) {
	sys := e.docker.(*systemDocker)
	exe, _ := os.Executable()
	sys.binary = exe
	sys.watchdog = []string{exe, "-access.watchdog"}
	sys.environ = func() []string { return childEnv("ACCESS_FAKE_DOCKER=" + statePath) }
}

// childEnv is the environment of a test binary re-exec'd as a docker, a
// watchdog or a holder: this one's, plus extra, with the race detector's
// one-second sleep at exit turned off, which every exec would pay.
func childEnv(extra ...string) []string {
	race := strings.TrimSpace(os.Getenv("GORACE") + " atexit_sleep_ms=0")
	return append(append(os.Environ(), "GORACE="+race), extra...)
}

// childEngine is the engine of a test binary re-exec'd as a holder or a
// taker, reachable for as long as the process lives. The lock is the
// engine's open file: a child that takes the lock and then only waits
// reaches its engine no more, and a collection would close the file, so
// the kernel would let the lock go under a child still standing as its
// holder.
var childEngine *Engine

// holderMain is a cyfr command in a process of its own, its docker the
// fake model in ACCESS_HOLDER_STATE, else the real one: `DIR READY lock`,
// whose docker is a fake of its own, takes the lock and waits; `DIR READY docker ARGS…` then runs one docker
// call through the system implementation; `DIR READY switch MODE ID`
// recovers and switches to MODE, after its preview. It writes READY once
// it holds the lock, and READY.done when its work has answered. With
// ACCESS_HOLDER_STALL_RECORD it stops at its next write of the holder
// record, the one that would name a docker call's watchdog, writing that
// file first: where a test kills it.
func holderMain(args []string) int {
	dir, ready, mode := args[0], args[1], args[2]
	e, err := Open(dir, nil)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	childEngine = e
	if state := os.Getenv("ACCESS_HOLDER_STATE"); state != "" {
		binaryDocker(e, state)
	} else if mode == "lock" {
		e.docker = newFakeDocker(dir, nil)
	} else {
		exe, _ := os.Executable()
		e.docker.(*systemDocker).watchdog = []string{exe, "-access.watchdog"}
	}
	if _, err := e.Lock("holder"); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	if stalled := os.Getenv("ACCESS_HOLDER_STALL_RECORD"); stalled != "" {
		e.failWrite = func(name, _ string) error {
			if filepath.Base(name) == holderFile {
				os.WriteFile(stalled, nil, 0o600)
				blockForever()
			}
			return nil
		}
	}
	writesWhole(ready, strconv.Itoa(os.Getpid()))
	ctx := context.Background()
	var result string
	switch mode {
	case "lock":
		blockForever()
	case "docker":
		res, err := e.Docker().Run(ctx, Call{Args: args[3:], Deadline: time.Hour})
		result = fmt.Sprintf("%d %v", res.ExitCode, err)
	case "switch":
		if _, err := e.Resume(ctx); err != nil {
			result = err.Error()
			break
		}
		p, err := e.Preview(ctx, Target{Browser: args[3], Domain: os.Getenv("ACCESS_HOLDER_DOMAIN")}, "")
		if err != nil {
			result = err.Error()
			break
		}
		rc, err := e.Switch(ctx, SwitchRequest{ID: args[4], Target: Target{Browser: args[3], Domain: os.Getenv("ACCESS_HOLDER_DOMAIN")}, OldDigest: p.OldDigest, NewDigest: p.NewDigest})
		result = fmt.Sprintf("%s %s %v", rc.State, rc.Outcome, err)
	}
	writesWhole(ready+".done", result)
	blockForever()
	panic("unreachable")
}

// blockForever never returns. A child that only waits to be killed sleeps
// rather than blocking in an empty select: with no goroutine runnable and
// no timer pending, the runtime may end the process as deadlocked, with
// status 2, as it does on macOS.
func blockForever() {
	for {
		time.Sleep(time.Hour)
	}
}

func exeOrSkip(t interface{ Skip(...any) }) string {
	exe, err := os.Executable()
	if err != nil {
		t.Skip("no executable path:", err)
	}
	return filepath.Clean(exe)
}

// readsStdin is whether docker reads its standard input for args: an attach,
// compose for a file named -, and a run that is attached to one.
func readsStdin(args []string) bool {
	if len(args) == 0 {
		return false
	}
	switch args[0] {
	case "attach":
		return true
	case "compose":
		return slices.Contains(args, "-")
	case "run":
		return slices.Contains(args, "-i") && !slices.Contains(args, "-d")
	}
	return false
}
