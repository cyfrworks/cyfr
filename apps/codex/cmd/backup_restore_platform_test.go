// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
)

// pureGoDocker stands in for Docker without shelling out to bash, so a full
// backup and restore runs on every platform including Windows.
type pureGoDocker struct {
	project string
	config  map[string]any
}

func (d *pureGoDocker) Run(ctx context.Context, c access.Call) (access.Result, error) {
	if stackReadCall(c.Args) {
		return standInStackRead(ctx, c)
	}
	if len(c.Args) == 0 {
		return access.Result{}, nil
	}
	if c.Args[0] == "compose" {
		args := c.Args[1:]
		for len(args) >= 2 && (args[0] == "-p" || args[0] == "-f" || args[0] == "--project-directory" || args[0] == "--profile") {
			args = args[2:]
		}
		if len(args) == 0 {
			return access.Result{}, nil
		}
		switch args[0] {
		case "config":
			raw, err := json.Marshal(d.config)
			if err != nil {
				return access.Result{}, err
			}
			if bar, barred := restoreBarred(filepath.Join(d.project, ".env")); barred {
				raw = bytes.Replace(raw, []byte(`"environment":{`), []byte(`"environment":{"`+restoreBarrier+`":`+mustJSON(bar)+`,`), 1)
			}
			return access.Result{Stdout: raw}, nil
		case "ps":
			return access.Result{}, nil
		case "run":
			line := strings.Join(args, " ")
			if strings.Contains(line, "admin restore-declare") {
				return access.Result{Stdout: []byte(testMarked)}, nil
			}
			if os.Getenv("FAKE_LIVE_ELSEWHERE") != "" {
				return access.Result{Stdout: []byte(`CYFR_LIVE_SLOTS={"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@other-host","owner":"o2","release":"0.8.0","lease_until":"2026-10-16T12:00:12Z"}]}` + "\n")}, nil
			}
			return access.Result{Stdout: []byte(`CYFR_LIVE_SLOTS={"release":"0.8.0","slots":[]}` + "\n")}, nil
		case "rm":
			return access.Result{}, nil
		}
		return access.Result{}, nil
	}
	switch c.Args[0] {
	case "volume":
		if len(c.Args) > 1 && c.Args[1] == "inspect" {
			return access.Result{Stdout: []byte(c.Args[len(c.Args)-1] + "\n")}, nil
		}
	case "ps", "network", "image", "rm":
		return access.Result{}, nil
	}
	return access.Result{}, nil
}

func mustJSON(s string) string {
	b, err := json.Marshal(s)
	if err != nil {
		panic(err)
	}
	return string(b)
}

type pureGoEngine struct {
	*fakeEngine
	docker access.Docker
}

func (e *pureGoEngine) Docker() access.Docker { return e.docker }

// platformScenario is a CYFR in the folder project, the working directory, which
// holds managed files under wit/, the person's own files beside its compose file
// and folders programs keep, with a Docker that needs no shell. It answers what
// writes a file of it.
func platformScenario(t *testing.T, project string) (write func(rel, content string, mode os.FileMode)) {
	t.Helper()
	fake := t.TempDir()
	t.Chdir(project)
	t.Setenv(folderVar, project)
	t.Setenv("FAKE_DOCKER_DIR", fake)

	// A stub on PATH, which is looked for and never run.
	dockerStub := filepath.Join(fake, "docker")
	if runtime.GOOS == "windows" {
		dockerStub += ".cmd"
	}
	if err := os.WriteFile(dockerStub, []byte("@echo off\r\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", fake+string(os.PathListSeparator)+os.Getenv("PATH"))

	write = func(rel, content string, mode os.FileMode) {
		t.Helper()
		p := filepath.Join(project, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		err := os.WriteFile(p, []byte(content), mode)
		if err == nil {
			// The mode, not the umask's narrowing of it.
			err = os.Chmod(p, mode)
		}
		if err != nil {
			t.Fatal(err)
		}
	}
	write(".env", scenarioEnv, 0o600)
	write("docker-compose.yml", string(shippedCompose(t)), 0o644)
	write("keeper.seccomp.json", `{"defaultAction":"SCMP_ACT_ERRNO","release":"0.8.0"}`+"\n", 0o644)
	write("container.seccomp.json", `{"defaultAction":"SCMP_ACT_ERRNO","release":"0.8.0"}`+"\n", 0o644)
	write("wit/host.wit", "package cyfr:host;\n", 0o644)
	write("wit/cyfr/added.wit", "package cyfr:added;\n", 0o644)
	write("Caddyfile", "# operator caddyfile\n", 0o644)
	write(".env.locus", "LOCUS_CUSTOM=kept-value\n", 0o600)
	write("docker-compose.override.yml", "services:\n  cyfrd:\n    labels:\n      cyfr.custom: 'yes'\n", 0o600)
	write(databaseAt, sqliteBytes, 0o600)
	write("data/home/home.json", scenarioDescription, 0o400)
	write("data/home/blobs/ab/x", "blob-bytes", 0o600)
	write("data/teller/keyring.json", scenarioRing, 0o600)
	write("data/teller/floor", scenarioFloor, 0o600)
	write("data/teller/policy.json", `{"private_hosts":[],"certificate_roots":[]}`, 0o400)
	write("kept/"+signIn, "token-of-the-program", 0o600)

	docker := &pureGoDocker{project: project, config: scenarioConfig(&updateScenario{project: project}, nil)}
	stack := useFakeEngine(t)
	savedOpen, savedNow, savedWindow, savedPoll := openEngine, updateNow, liveSlotsWindow, liveSlotsPoll
	t.Cleanup(func() {
		openEngine, updateNow, liveSlotsWindow, liveSlotsPoll = savedOpen, savedNow, savedWindow, savedPoll
	})
	liveSlotsWindow, liveSlotsPoll = 400*time.Millisecond, 20*time.Millisecond
	updateNow = func() time.Time { return takenAt }
	openEngine = func(dir string) (stackEngine, error) {
		abs, err := filepath.Abs(dir)
		if err != nil {
			return nil, err
		}
		return &pureGoEngine{fakeEngine: &fakeEngine{s: stack, dir: abs}, docker: docker}, nil
	}
	askedOf(t, false, strings.NewReader(""))
	return write
}

// A full backup and restore of a CYFR with files under wit/ and the person's own
// files beside its compose file goes through on every platform: snapshot.json
// has the names with forward slashes, and every file comes back with its bytes.
func TestBackupAndRestoreOnEveryPlatform(t *testing.T) {
	project := t.TempDir()
	write := platformScenario(t, project)
	var out bytes.Buffer
	if err := runBackup(t.Context(), &out, &out); err != nil {
		t.Fatalf("runBackup: %v\n%s", err, out.String())
	}

	snapDir := filepath.Join(project, "backups", "20261016T120000Z")
	rawManifest, err := os.ReadFile(filepath.Join(snapDir, "snapshot.json"))
	if err != nil {
		t.Fatalf("read snapshot.json: %v", err)
	}
	var manifest struct {
		Parts       []string `json:"parts"`
		Scaffold    []string `json:"scaffold"`
		HomesSize   *int64   `json:"homes_size"`
		HomesSHA256 string   `json:"homes_sha256"`
	}
	if err := json.Unmarshal(rawManifest, &manifest); err != nil {
		t.Fatalf("unmarshal snapshot.json: %v", err)
	}
	for _, want := range []string{"wit/cyfr/added.wit", "wit/host.wit", "keeper.seccomp.json", "container.seccomp.json"} {
		if !slices.Contains(manifest.Scaffold, want) {
			t.Errorf("snapshot.json scaffold %v lacks %q", manifest.Scaffold, want)
		}
	}
	for _, part := range []string{"Caddyfile", ".env.locus", "docker-compose.override.yml"} {
		if !slices.Contains(manifest.Parts, part) {
			t.Errorf("snapshot.json parts %v lacks %q", manifest.Parts, part)
		}
	}
	homesBytes, err := os.ReadFile(filepath.Join(snapDir, "homes"))
	if err != nil {
		t.Fatalf("read homes: %v", err)
	}
	homesSum := sha256.Sum256(homesBytes)
	if manifest.HomesSize == nil || *manifest.HomesSize != int64(len(homesBytes)) {
		t.Errorf("snapshot.json homes_size = %v, want %d", manifest.HomesSize, len(homesBytes))
	}
	if manifest.HomesSHA256 != hex.EncodeToString(homesSum[:]) {
		t.Errorf("snapshot.json homes_sha256 = %q, want %q", manifest.HomesSHA256, hex.EncodeToString(homesSum[:]))
	}

	// Mutate live files and verify restore brings every part back.
	write("wit/host.wit", "changed host\n", 0o644)
	write("Caddyfile", "# changed caddyfile\n", 0o644)
	if err := os.Remove(filepath.Join(project, ".env.locus")); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(filepath.Join(project, "docker-compose.override.yml")); err != nil {
		t.Fatal(err)
	}
	write(databaseAt, migratedDatabase, 0o600)
	write("kept/"+signIn, "changed-token", 0o600)

	out.Reset()
	if err := runRestore(t.Context(), snapDir, false, &out, &out); err != nil {
		t.Fatalf("runRestore: %v\n%s", err, out.String())
	}
	for rel, want := range map[string]string{
		"wit/host.wit":                "package cyfr:host;\n",
		"wit/cyfr/added.wit":          "package cyfr:added;\n",
		"Caddyfile":                   "# operator caddyfile\n",
		".env.locus":                  "LOCUS_CUSTOM=kept-value\n",
		"docker-compose.override.yml": "services:\n  cyfrd:\n    labels:\n      cyfr.custom: 'yes'\n",
		databaseAt:                    sqliteBytes,
		"kept/" + signIn:              "token-of-the-program",
	} {
		if got := read(t, filepath.Join(project, filepath.FromSlash(rel))); got != want {
			t.Errorf("after restore, %s = %q, want %q", rel, got, want)
		}
	}
	if runtime.GOOS != "windows" {
		if info, err := os.Stat(filepath.Join(project, "Caddyfile")); err != nil || info.Mode().Perm() != 0o644 {
			t.Errorf("restored Caddyfile mode = %v (%v), want 0644", info, err)
		}
		if info, err := os.Stat(filepath.Join(project, ".env.locus")); err != nil || info.Mode().Perm() != 0o600 {
			t.Errorf("restored .env.locus mode = %v (%v), want 0600", info, err)
		}
	}
}

// checkScaffoldPart accepts clean forward-slash managed names and refuses
// backslashes, absolute paths, dot segments and traversal on every platform.
func TestCheckScaffoldPartRejectsBackslashAndNonCleanPaths(t *testing.T) {
	dir := t.TempDir()
	scaffoldDir := filepath.Join(dir, "scaffold")
	if err := os.MkdirAll(filepath.Join(scaffoldDir, "wit"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(scaffoldDir, "wit", "host.wit"), []byte("ok\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	good := &snapshotFiles{
		at:       dir,
		manifest: snapshotManifest{Scaffold: []string{"wit/host.wit"}},
	}
	if err := checkScaffoldPart(good); err != nil {
		t.Fatalf("checkScaffoldPart refused valid slash path: %v", err)
	}
	for _, bad := range []string{`wit\host.wit`, "../wit/host.wit", "/wit/host.wit", "./wit/host.wit", "wit//host.wit", "."} {
		snap := &snapshotFiles{
			at:       dir,
			manifest: snapshotManifest{Scaffold: []string{bad}},
		}
		err := checkScaffoldPart(snap)
		if err == nil || !strings.Contains(err.Error(), "which is not inside CYFR's folder") {
			t.Errorf("checkScaffoldPart(%q) = %v, want 'which is not inside CYFR's folder'", bad, err)
		}
	}
}
