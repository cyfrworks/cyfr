// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// COMPOSE_PROJECT_NAME in .env is allowed when written literally as a valid
// Compose project name, controls the project -p passed to compose regardless
// of the folder's name, and is never taken from the caller's environment. Any
// other COMPOSE_* key or invalid, bare or interpolated COMPOSE_PROJECT_NAME
// is refused without exposing its value.
func TestComposeProjectNameInEnvIsAllowedAndControlsProject(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "folder-one")
	if err := os.Mkdir(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	writeFile(t, filepath.Join(dir, "docker-compose.yml"), repotestStack(t))
	writeFile(t, filepath.Join(dir, ".env"), append(shippedEnv(t), []byte("COMPOSE_PROJECT_NAME=cyfr-1234abcd\n")...))
	t.Setenv("COMPOSE_PROJECT_NAME", "from-shell")

	if err := CheckEnvFile(filepath.Join(dir, ".env")); err != nil {
		t.Fatalf("CheckEnvFile refused valid COMPOSE_PROJECT_NAME: %v", err)
	}

	clock := newFakeClock()
	fake := newFakeDocker(dir, clock)
	fake.st.Project = "cyfr-1234abcd"
	e, err := Open(dir, fake)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	e.clock = clock
	unlock, err := e.Lock("up")
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	if _, err := e.Start(bg, "up"); err != nil {
		t.Fatalf("Start with COMPOSE_PROJECT_NAME in .env: %v", err)
	}
	sawProject := false
	for _, call := range fake.calls() {
		if call.Args[0] == "compose" && slices.Contains(call.Args, "-p") {
			i := slices.Index(call.Args, "-p")
			if i+1 < len(call.Args) && call.Args[i+1] == "cyfr-1234abcd" {
				sawProject = true
			} else {
				t.Errorf("compose called with wrong -p: %v", call.Args)
			}
		}
	}
	if !sawProject {
		t.Fatalf("no compose call passed -p cyfr-1234abcd: %v", fake.calls())
	}

	for name, line := range map[string]string{
		"bare inherited": "COMPOSE_PROJECT_NAME",
		"interpolated":   "COMPOSE_PROJECT_NAME=${SHELL_PROJECT:-cyfr}",
		"uppercase":      "COMPOSE_PROJECT_NAME=MySecretProject",
		"leading dash":   "COMPOSE_PROJECT_NAME=-secret123",
		"space":          "COMPOSE_PROJECT_NAME=my secret",
	} {
		t.Run(name, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), ".env")
			writeFile(t, path, append(shippedEnv(t), []byte(line+"\n")...))
			err := CheckEnvFile(path)
			var r *Refusal
			if !asRefusal(err, &r) || r.Code != "compose_env_refused" || r.Payload["key"] != "COMPOSE_PROJECT_NAME" {
				t.Fatalf("%q: CheckEnvFile answered %v, want compose_env_refused naming COMPOSE_PROJECT_NAME", line, err)
			}
			if strings.Contains(r.Message(), "Secret") || strings.Contains(r.Message(), "secret") || strings.Contains(r.Message(), "SHELL_PROJECT") {
				t.Errorf("%q: refusal leaked value: %q", line, r.Message())
			}
		})
	}
}

// repotestStack is the shipped compose file for tests in this package.
func repotestStack(t *testing.T) []byte {
	t.Helper()
	h := newHome(t)
	data, err := os.ReadFile(filepath.Join(h.dir, "docker-compose.yml"))
	if err != nil {
		t.Fatal(err)
	}
	return data
}

// Two copies of a folder with the same COMPOSE_PROJECT_NAME share one project
// name on purpose: if the first is running, starting the second refuses with
// the one-CYFR-per-computer sentence naming the first folder before touching
// Docker; if the first is stopped, the second starts; and stopping is never
// refused so a moved folder can always stop its containers.
func TestStartRefusesRunningCopyWithSameComposeProjectName(t *testing.T) {
	first := filepath.Join(t.TempDir(), "cyfr")
	second := filepath.Join(t.TempDir(), "cyfr-copy")
	for _, dir := range []string{first, second} {
		if err := os.Mkdir(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		writeFile(t, filepath.Join(dir, "docker-compose.yml"), repotestStack(t))
		writeFile(t, filepath.Join(dir, ".env"), append(shippedEnv(t), []byte("COMPOSE_PROJECT_NAME=cyfr-copy1234\n")...))
	}

	clock := newFakeClock()
	fake := newFakeDocker(second, clock)
	fake.st.Project = "cyfr-copy1234"
	state := "running"
	fake.hook = func(_ context.Context, c *fakeCall) *fakeAnswer {
		if c.Args[0] == "ps" && slices.Contains(c.Args, "label="+labelProject+"=cyfr-copy1234") {
			row, _ := json.Marshal(map[string]string{
				"name":    "cyfr-copy1234-" + CyfrService + "-1",
				"service": CyfrService,
				"state":   state,
				"dir":     first,
			})
			return &fakeAnswer{Stdout: string(row) + "\n"}
		}
		return nil
	}

	e, err := Open(second, fake)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	e.clock = clock
	unlock, err := e.Lock("up")
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()

	_, err = e.Start(bg, "up")
	want := "this computer already has a CYFR, in " + first + ", and one computer holds one CYFR. A cyfr command acts on that CYFR with CYFR_FOLDER set to " + first
	if err == nil || !strings.Contains(err.Error(), want) {
		t.Fatalf("Start in running copy answered %v, want %q", err, want)
	}
	for _, call := range fake.calls() {
		if call.Args[0] == "compose" && slices.Contains(call.Args, "up") {
			t.Fatalf("Start ran compose up despite running copy in %s: %v", first, call)
		}
	}

	// Stopping is never blocked by the running copy rule.
	fake.st.Containers["cyfr-copy1234-"+CyfrService+"-1"] = &fakeContainer{Name: "cyfr-copy1234-" + CyfrService + "-1", Service: CyfrService, State: "running"}
	fake.hook = nil
	if _, err := e.Stop(bg, "down", true); err != nil {
		t.Fatalf("Stop answered %v", err)
	}

	// Once stopped (exited), starting the copy or moved folder is allowed.
	state = "exited"
	fake.hook = func(_ context.Context, c *fakeCall) *fakeAnswer {
		if c.Args[0] == "ps" && slices.Contains(c.Args, "label="+labelProject+"=cyfr-copy1234") {
			row, _ := json.Marshal(map[string]string{
				"name":    "cyfr-copy1234-" + CyfrService + "-1",
				"service": CyfrService,
				"state":   state,
				"dir":     first,
			})
			return &fakeAnswer{Stdout: string(row) + "\n"}
		}
		return nil
	}
	if _, err := e.Start(bg, "up"); err != nil {
		t.Fatalf("Start with stopped copy answered %v", err)
	}
}
