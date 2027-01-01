// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"syscall"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/release"
	"github.com/cyfr/codex/internal/repotest"
	"github.com/cyfr/codex/internal/version"
	"gopkg.in/yaml.v3"
)

// The tests that call requireCompose are exactly the ones codex-ci.yml's
// Linux job requires to pass, so none of them can skip there unseen.
func TestComposeTestsAreTheOnesCIRequires(t *testing.T) {
	sources, err := filepath.Glob("*_test.go")
	if err != nil {
		t.Fatal(err)
	}
	var calling []string
	fset := token.NewFileSet()
	for _, name := range sources {
		file, err := parser.ParseFile(fset, name, nil, 0)
		if err != nil {
			t.Fatal(err)
		}
		for _, decl := range file.Decls {
			fn, ok := decl.(*ast.FuncDecl)
			if !ok || fn.Body == nil || !strings.HasPrefix(fn.Name.Name, "Test") {
				continue
			}
			ast.Inspect(fn.Body, func(node ast.Node) bool {
				if call, ok := node.(*ast.CallExpr); ok {
					if ident, ok := call.Fun.(*ast.Ident); ok && ident.Name == "requireCompose" {
						calling = append(calling, fn.Name.Name)
						return false
					}
				}
				return true
			})
		}
	}
	slices.Sort(calling)
	calling = slices.Compact(calling)

	data := repotest.File(t, ".github/workflows/codex-ci.yml")
	var workflow struct {
		Jobs map[string]struct {
			Steps []struct {
				Env map[string]string `yaml:"env"`
			} `yaml:"steps"`
		} `yaml:"jobs"`
	}
	if err := yaml.Unmarshal(data, &workflow); err != nil {
		t.Fatal(err)
	}
	var required []string
	for _, step := range workflow.Jobs["test"].Steps {
		required = append(required, strings.Fields(step.Env["COMPOSE_TESTS"])...)
	}
	slices.Sort(required)
	if len(calling) == 0 || !slices.Equal(calling, required) {
		t.Errorf("the tests that call requireCompose are %v; codex-ci.yml's test job requires %v", calling, required)
	}
}

// composeConfigOf runs docker with args, COMPOSE_FILE left out of its
// environment, and answers the configuration it prints.
func composeConfigOf(t *testing.T, args ...string) composeConfig {
	t.Helper()
	cmd := exec.Command("docker", args...)
	for _, entry := range os.Environ() {
		if !strings.HasPrefix(entry, "COMPOSE_FILE=") {
			cmd.Env = append(cmd.Env, entry)
		}
	}
	var stderr strings.Builder
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("docker %v: %v\n%s", args, err, &stderr)
	}
	var config composeConfig
	if err := json.Unmarshal(out, &config); err != nil {
		t.Fatal(err)
	}
	return config
}

// TestRestoreProcessHelper is `cyfr restore` in a process of its own, for
// a test to kill; it runs only under one.
func TestRestoreProcessHelper(t *testing.T) {
	snapshot := os.Getenv("CYFR_TEST_RESTORE_SNAPSHOT")
	if snapshot == "" {
		t.Skip("run by the tests that kill a restore")
	}
	dir, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	os.Setenv(folderVar, dir)
	useFakeEngine(t)
	if err := runRestore(context.Background(), snapshot, true, os.Stdout, os.Stderr); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	os.Exit(0)
}

// A legitimate snapshot can hold a compose file that gives CYFR no bar
// (barless), which the update's own file does only after the snapshot. Kill
// restore at its read of the snapshot's configuration, before it can validate
// and reject that config.
// The compose file in place must still carry the durable bar to boot: the
// snapshot's, which does not, is read in the restore's own copy and never in
// place.
func TestRestoreKilledAtItsConfigurationReadLeavesComposeBarred(t *testing.T) {
	requireCompose(t)
	realDocker, err := exec.LookPath("docker")
	if err != nil {
		t.Fatal(err)
	}
	compose := barless(t)
	// The new release ships the repository's compose file, which gives CYFR the bar.
	r := newRestoreScenario(t, []byte(compose), nil, func(s *updateScenario) { s.composes = map[string]string{"0.8.0": compose} })
	before := read(t, filepath.Join(r.project, "docker-compose.yml"))
	if before == compose {
		t.Fatal("update did not install its new compose configuration")
	}
	r.edit("data/blobs/x", "post-update bytes")
	r.answer("config.kill", "")
	cmd := exec.Command(os.Args[0], "-test.run=^TestRestoreProcessHelper$", "-test.count=1")
	cmd.Env = append(os.Environ(), "CYFR_TEST_RESTORE_SNAPSHOT="+r.dir)
	out, err := cmd.CombinedOutput()
	var exit *exec.ExitError
	if !errors.As(err, &exit) || exit.Sys().(syscall.WaitStatus).Signal() != syscall.SIGKILL {
		t.Fatalf("restore was not killed at config: %v\n%s", err, out)
	}
	if got := read(t, filepath.Join(r.project, "docker-compose.yml")); got == compose {
		t.Fatal("the backup's compose, which gives CYFR no bar, was put in place before its configuration was read")
	}
	if copies := r.stages(); len(copies) != 1 || read(t, filepath.Join(copies[0], "snapshot", composePart)) != compose {
		t.Fatalf("the backup's compose was not read in the restore's own copy: %v", copies)
	}
	if got := read(t, filepath.Join(r.project, "data/blobs/x")); got != "post-update bytes" {
		t.Fatalf("unexpected data replacement before config: %q", got)
	}
	if snapshot, barred := restoreBarred(filepath.Join(r.project, ".env")); !barred || snapshot != r.dir {
		t.Fatalf("host marker missing: %q, %v", snapshot, barred)
	}
	r.barred() // The CLI refuses; verify the independent container route.
	cmd = exec.Command(realDocker, "compose", "--project-directory", r.project, "-f", filepath.Join(r.project, "docker-compose.yml"), "config", "--format", "json")
	var stderr strings.Builder
	cmd.Stderr = &stderr
	out, err = cmd.Output()
	if err != nil {
		t.Fatalf("real compose config: %v\n%s", err, &stderr)
	}
	var config composeConfig
	if err := json.Unmarshal(out, &config); err != nil {
		t.Fatal(err)
	}
	got := serviceSetting(config.Services[access.CyfrService].Environment, restoreBarrier)
	if got != r.dir {
		t.Fatalf("snapshot compose is live over post-update data, but real Compose gives boot %s=%q; the record bars it and declaration never ran", restoreBarrier, got)
	}

	// Run to its end, the restore refuses the snapshot whose compose file
	// gives CYFR no bar, and puts the configuration back as it was.
	if err := os.Remove(filepath.Join(r.fake, "config.kill")); err != nil {
		t.Fatal(err)
	}
	r.answer("config.nobar", "")
	if out, err := r.restore(true); err == nil || !strings.Contains(err.Error(), "reads CYFR_RESTORE_INCOMPLETE neither from .cyfr/restore.env nor from .env") {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
	if got := read(t, filepath.Join(r.project, "docker-compose.yml")); got != before {
		t.Error("the refused restore left another compose file in place")
	}
	if copies := r.stages(); len(copies) != 0 {
		t.Errorf("the restore that was killed, or the refused one, left its copy: %v", copies)
	}
}

// The configuration a restore reads before it puts the snapshot's compose files
// in place is the one compose gives CYFR from then on, by whichever of its four
// names the snapshot has an override: with the mounts and the settings the
// override adds and what it includes, and with the .env.locus it needs, which the
// folder it is put back in has not.
func TestRestoreReadsTheConfigurationComposeThenRuns(t *testing.T) {
	requireCompose(t)
	base := string(shippedCompose(t))
	for _, override := range append([]string{""}, access.ComposeOverrideFiles...) {
		t.Run(cmp.Or(override, "none"), func(t *testing.T) {
			t.Chdir(t.TempDir())
			at := t.TempDir()
			held := map[string]string{composeName: "services: {before: {image: before}}\n", ".env": "", access.RestoreRecord: restoreBarrier + "=/snapshot\n", "beside.yml": "services: {beside: {image: beside, volumes: ['./own:/own']}}\n"}
			saved := map[string]string{composePart: base, locusEnvFile: "LOCUS_OF_THE_SNAPSHOT=1\n"}
			parts := map[string]bool{composePart: true, locusEnvFile: true}
			if override != "" {
				parts[override] = true
				saved[override] = `include: [beside.yml]
services:
  ` + access.CyfrService + `:
    environment:
      CYFR_DATA_PATH: /custom-data
  locus:
    env_file: !override [{path: .env.locus, required: true}]
    volumes: ["../elsewhere:` + keptRoot + `"]
`
			}
			if err := os.Mkdir(filepath.Dir(access.RestoreRecord), 0700); err != nil {
				t.Fatal(err)
			}
			for dir, files := range map[string]map[string]string{".": held, at: saved} {
				for name, content := range files {
					if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0600); err != nil {
						t.Fatal(err)
					}
				}
			}
			snap := &snapshotFiles{dir: at, at: at, parts: parts, modes: map[string]os.FileMode{composePart: 0o644, locusEnvFile: 0o600, override: 0o600}}
			r := &restorer{updater: updater{head: access.Head{Profiles: []string{"locus"}}, engine: &fakeEngine{dir: "."}}, snap: snap}
			if err := r.holdFolder(); err != nil {
				t.Fatal(err)
			}
			if err := r.putFolderFiles(false); err != nil {
				t.Fatal(err)
			}
			staged := composeConfigOf(t, r.stagedComposeArgs("config", "--format", "json")...)
			if err := r.publishCompose(); err != nil {
				t.Fatal(err)
			}
			active := composeConfigOf(t, "compose", "-p", projectName("."), "--profile", "locus", "config", "--format", "json")
			if !reflect.DeepEqual(staged, active) {
				t.Fatalf("the restore read\n%+v\nand compose runs\n%+v", staged, active)
			}
			if _, there := active.Services["before"]; there {
				t.Error("compose runs a service of the file before")
			}
			if bar := serviceSetting(staged.Services[access.CyfrService].Environment, restoreBarrier); bar != "/snapshot" {
				t.Errorf("the configuration gives CYFR the bar %q", bar)
			}
			kept, problem := keptIn(staged)
			if problem != "" || kept == nil || (kept.mount.Type == "bind") != (override != "") {
				t.Errorf("the programs' folders are on %+v (%s)", kept, problem)
			}
			if got := serviceSetting(staged.Services["locus"].Environment, "LOCUS_OF_THE_SNAPSHOT"); got != "1" {
				t.Errorf("Locus is not given the backup's %s", locusEnvFile)
			}
		})
	}
}

// The restore's staged read selects what the engine's own compose calls
// select but the file: the same project and the same profiles of the
// head, through the real engine and Docker Compose.
func TestRestoreStagedReadSelectsAsTheEngine(t *testing.T) {
	requireCompose(t)
	dir := filepath.Join(t.TempDir(), "_My.Home-1")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	t.Chdir(dir)
	for name, content := range map[string]string{
		"docker-compose.yml": string(shippedCompose(t)),
		".env":               scenarioEnv,
	} {
		if err := os.WriteFile(name, []byte(content), 0600); err != nil {
			t.Fatal(err)
		}
	}
	useRealEngine(t, nil)
	e, err := openEngine(".")
	if err != nil {
		t.Fatal(err)
	}
	unlock, err := e.Lock("test")
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	head, err := e.Head()
	if err != nil {
		t.Fatal(err)
	}
	engine, err := e.ComposeArgs(context.Background(), head, "ps")
	if err != nil {
		t.Fatal(err)
	}
	staged := (&restorer{updater: updater{head: head, engine: e}, snap: &snapshotFiles{}}).stagedComposeArgs("ps")
	selection := func(args []string) []string {
		var kept []string
		for i := 0; i+1 < len(args); i++ {
			if args[i] == "-p" || args[i] == "--profile" || args[i] == "--project-directory" {
				kept = append(kept, args[i], args[i+1])
			}
		}
		return kept
	}
	if got, want := selection(staged), selection(engine); !slices.Equal(got, want) || !slices.Contains(want, "domain") {
		t.Errorf("the staged read selects %v, the engine's compose calls %v", got, want)
	}
}

// A refused update changes nothing before its refusal: an access switch an
// interrupted command left is not recovered (no docker call, the stack not
// stopped or started, the journal as it was), and the lock writes no
// state, since the schema read and its refusal come before the lock.
func TestUpdateRefusesBeforeTheLockAndAnyRecovery(t *testing.T) {
	requireCompose(t)
	d, dir, _ := interruptedSwitch(t)
	bootedHere(t)
	useRealEngine(t, d)
	savedVersion, savedFetch, savedRead := version.Version, fetchManifest, schemaDocker
	t.Cleanup(func() { version.Version, fetchManifest, schemaDocker = savedVersion, savedFetch, savedRead })
	version.Version = testVersion
	fetchManifest = func(context.Context, string) (*release.Manifest, error) {
		return &release.Manifest{Version: testVersion, Images: testImages, SchemaFingerprint: schemaRelease}, nil
	}
	var reads [][]string
	schemaDocker = func(ctx context.Context, env []string, args ...string) (string, error) {
		reads = append(reads, args)
		if args[0] == "ps" {
			return "c0ffee\n", nil
		}
		return "CYFR_SCHEMA=" + schemaOther + "\n", nil
	}
	before := treeOf(t, dir)

	var out bytes.Buffer
	err := runHomeUpdate(context.Background(), &out, &out, updateOptions{yes: true})
	if err == nil || !strings.HasPrefix(err.Error(), "Release "+version.Version+" cannot use the database of your CYFR, so ") {
		t.Fatalf("the update answered %v\n%s", err, out.String())
	}
	if len(reads) != 2 || reads[0][0] != "ps" || strings.Join(reads[1], " ") != "exec c0ffee "+schemaAsk {
		t.Errorf("the schema read ran %q", reads)
	}
	if calls := d.calls(); !slices.Equal(calls, []string{""}) {
		t.Errorf("the update ran docker through the engine before its refusal:\n%s", strings.Join(calls, "\n"))
	}
	if running := d.running(); !slices.Equal(running, []string{access.CyfrService}) {
		t.Errorf("the stack runs %q, want CYFR as it ran", running)
	}
	if after := treeOf(t, dir); !maps.Equal(after, before) {
		t.Errorf("the project changed before the refusal:\nbefore %v\nafter  %v", before, after)
	}
}

// Real Compose gives cyfrd the bar over a snapshot that is in place undeclared, by
// the shipped compose file and by the one of an earlier release alike, also where
// the restore that is run again ends by force at its first reading of the
// configuration.
func TestARetryCutShortKeepsTheBarInRealCompose(t *testing.T) {
	requireCompose(t)
	realDocker, err := exec.LookPath("docker")
	if err != nil {
		t.Fatal(err)
	}
	for name, compose := range map[string][]byte{"shipped": shippedCompose(t), "earlier": askingEnv(t)} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, compose, nil, nil)
			barred := func(when string) {
				t.Helper()
				cmd := exec.Command(realDocker, "compose", "--project-directory", r.project, "-f", composeName, "config", "--format", "json")
				cmd.Env = slices.DeleteFunc(os.Environ(), func(v string) bool {
					return strings.HasPrefix(v, "CYFR") || strings.HasPrefix(v, "COMPOSE_")
				})
				raw, err := cmd.Output()
				if err != nil {
					t.Fatalf("%s: real compose config: %v", when, err)
				}
				var config composeConfig
				if err := json.Unmarshal(raw, &config); err != nil {
					t.Fatal(err)
				}
				if got := serviceSetting(config.Services[access.CyfrService].Environment, restoreBarrier); got != r.dir {
					t.Errorf("%s, compose gives cyfrd the bar %q", when, got)
				}
				r.barred()
			}
			r.answer("mark.exit", "1")
			if _, err := r.restore(true); err == nil || !strings.Contains(err.Error(), "could not be told that it was restored") {
				t.Fatalf("cyfr restore answered %v", err)
			}
			barred("undeclared")
			r.answer("config.kill", "")
			cmd := exec.Command(os.Args[0], "-test.run=^TestRestoreProcessHelper$", "-test.count=1")
			cmd.Env = append(os.Environ(), "CYFR_TEST_RESTORE_SNAPSHOT="+r.dir)
			out, err := cmd.CombinedOutput()
			var exit *exec.ExitError
			if !errors.As(err, &exit) || exit.Sys().(syscall.WaitStatus).Signal() != syscall.SIGKILL {
				t.Fatalf("the restore run again was not killed: %v\n%s", err, out)
			}
			barred("run again and cut short")
		})
	}
}
