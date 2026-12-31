// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package builds

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/directchild"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/homekeys"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// The direct launcher's run face, and real builds through it with this
// machine's toolchains, each skipped by name where its toolchain is absent,
// as the builder's own check (available) answers.

// launched is what one direct spawn wrote and how it ended.
type launched struct {
	stdout, stderr string
	exit           protocol.Exited
}

// launch runs argv under d with env and stdin, its stdin ended, and
// answers what it wrote and its exit.
func launch(t *testing.T, d *DirectLauncher, argv []string, env map[string]string, stdin []byte) launched {
	t.Helper()
	sp, err := d.Spawn(protocol.Request{Argv: argv, Env: env})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	go func() {
		for len(stdin) > 0 {
			n := min(len(stdin), frame.MaxPayload)
			if sp.Write(ctx, frame.StreamStdin, stdin[:n]) != nil {
				return
			}
			stdin = stdin[n:]
		}
		_ = sp.EndStdin(ctx)
	}()
	var l launched
	for {
		e, err := sp.Next(ctx)
		if errors.Is(err, keeperclient.ErrSpawnDone) {
			return l
		}
		if err != nil {
			t.Fatal(err)
		}
		switch e.Kind {
		case keeperclient.EventData:
			if e.Stream == frame.StreamStdout {
				l.stdout += string(e.Data)
			} else {
				l.stderr += string(e.Data)
			}
			sp.Taken()
		case keeperclient.EventExited:
			l.exit = e.Exit
		}
	}
}

// A build sees exactly the launcher's HOME, TMPDIR, USER, LOGNAME and PATH
// and its spawn's environment, nothing of this process's, and a home of
// its own under the launcher's root, gone once it ends.
func TestADirectBuildSeesItsEnvironmentAloneAndAHomeOfItsOwn(t *testing.T) {
	root := t.TempDir()
	t.Setenv("DL_ROLE_SECRET", "not for a build")
	d := NewDirectLauncher(root, "")
	l := launch(t, d, []string{"/bin/sh", "-c", "env; echo HOME_IS=$HOME; ls -ld $HOME"}, map[string]string{"GIVEN": "1"}, nil)
	var names []string
	home := ""
	for _, line := range strings.Split(strings.TrimSpace(l.stdout), "\n") {
		if v, ok := strings.CutPrefix(line, "HOME_IS="); ok {
			home = v
			continue
		}
		if name, _, ok := strings.Cut(line, "="); ok && name != "PWD" && name != "SHLVL" && name != "_" && name != "OLDPWD" {
			names = append(names, name)
		}
	}
	sort.Strings(names)
	if want := []string{"GIVEN", "HOME", "LOGNAME", "PATH", "TMPDIR", "USER"}; !slices.Equal(names, want) {
		t.Fatalf("the build saw %q", names)
	}
	if strings.Contains(l.stdout, "not for a build") || !strings.Contains(l.stdout, "drwx------") {
		t.Fatalf("the build saw %q", l.stdout)
	}
	userHome, _ := os.UserHomeDir()
	if filepath.Dir(home) != root || home == userHome {
		t.Fatalf("its home %q, under %q", home, root)
	}
	if _, err := os.Stat(home); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("its home outlived it: %v", err)
	}
}

// A run delivers stdin, answers stdout and the exit status, and the log.
func TestADirectBuildTakesItsStdinAndAnswersItsExit(t *testing.T) {
	d := NewDirectLauncher(t.TempDir(), "")
	l := launch(t, d, []string{"/bin/sh", "-c", "wc -c; printf 'hello\\npartial' >&2; exit 3"}, nil, bytes.Repeat([]byte("s"), 200_000))
	if strings.TrimSpace(l.stdout) != "200000" || l.stderr != "hello\npartial" || l.exit.Code == nil || *l.exit.Code != 3 {
		t.Fatalf("%+v", l)
	}
}

// A release with no grace kills the build's whole group, its children
// among them, before its exit is told.
func TestADirectReleaseKillsTheBuildsGroup(t *testing.T) {
	d := NewDirectLauncher(t.TempDir(), "")
	sp, err := d.Spawn(protocol.Request{Argv: []string{"/bin/sh", "-c", "sleep 30 & echo $!; sleep 30"}})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	child := 0
	var exit protocol.Exited
	start := time.Now()
	for {
		e, err := sp.Next(ctx)
		if errors.Is(err, keeperclient.ErrSpawnDone) {
			break
		}
		if err != nil {
			t.Fatal(err)
		}
		switch e.Kind {
		case keeperclient.EventData:
			if child == 0 {
				child, _ = strconv.Atoi(strings.TrimSpace(string(e.Data)))
				sp.Release(0)
			}
			sp.Taken()
		case keeperclient.EventExited:
			exit = e.Exit
		}
	}
	if exit.Signal == nil || *exit.Signal != "SIGKILL" || time.Since(start) > 10*time.Second {
		t.Fatalf("exit %+v after %v", exit, time.Since(start))
	}
	if child < 2 {
		t.Fatalf("no child's pid: %d", child)
	}
	// Killed is gone or a zombie not yet reaped: whoever reaps an orphan
	// does so in its own time, which this test does not hold.
	if !deadWithin(child, 5*time.Second) {
		t.Fatalf("the build's child %d outlived its group's kill", child)
	}
}

// A build whose output a process outside its group holds open is answered
// all the same: its streams are given up once they have waited
// directchild.PipeBound past its exit, its exit is told and its release
// follows, where the process it left would hold them for 20 s.
func TestADirectBuildWhoseOutputOutlivesItsGroupIsAnsweredWithinItsBound(t *testing.T) {
	d := NewDirectLauncher(t.TempDir(), "")
	// The process it leaves writes its pid once it has left the group, and
	// only then does the build say it and exit.
	script := `setsid sh -c 'echo $$ >"$HOME/left"; exec sleep 20' & ` +
		`while [ ! -s "$HOME/left" ]; do sleep 0.01; done; cat "$HOME/left"; exit 0`
	sp, err := d.Spawn(protocol.Request{Argv: []string{"/bin/sh", "-c", script}})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	start := time.Now()
	var exit *protocol.Exited
	for {
		e, err := sp.Next(ctx)
		if errors.Is(err, keeperclient.ErrSpawnDone) {
			break
		}
		if err != nil {
			t.Fatalf("the build was not answered: %v", err)
		}
		switch e.Kind {
		case keeperclient.EventData:
			// The process it left, ended by its own pid through a handle
			// taken while it runs, so no later process of that number.
			if pid, err := strconv.Atoi(strings.TrimSpace(string(e.Data))); err == nil && pid > 1 && exit == nil {
				if p, err := os.FindProcess(pid); err == nil {
					t.Cleanup(func() { _ = p.Kill() })
				}
			}
			sp.Taken()
		case keeperclient.EventExited:
			exit = &e.Exit
		}
	}
	if exit == nil || exit.Code == nil || *exit.Code != 0 {
		t.Fatalf("the build ended %+v", exit)
	}
	if took := time.Since(start); took < directchild.PipeBound || took > directchild.PipeBound+5*time.Second {
		t.Fatalf("the build was answered after %v; its streams' bound is %v", took, directchild.PipeBound)
	}
}

// deadWithin is whether pid is gone, or a zombie, within d.
func deadWithin(pid int, d time.Duration) bool {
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

// directRun runs plan through Run under a direct launcher, answering what
// it built, its error, the files its output lines carried and its log, each
// progress line as a client keeps it, "stage: message"
// (Prima.BuilderProtocol.diagnostic/2).
func directRun(t *testing.T, plan *Plan, deadline time.Duration) (Built, error, map[string]string, []string) {
	t.Helper()
	var lines, log []string
	built, err := Run(context.Background(), NewDirectLauncher(t.TempDir(), ""), plan, RunOptions{Place: "build-direct",
		Deadline: time.Now().Add(deadline), BudgetMs: uint64(deadline.Milliseconds()), Cap: 2, Log: &testLog{},
		Hand: func(line []byte) error {
			var progress struct{ Type, Stage, Message string }
			switch {
			case strings.Contains(string(line), `"type":"output"`):
				lines = append(lines, string(line))
			case json.Unmarshal(line, &progress) == nil && progress.Type == "progress":
				log = append(log, progress.Stage+": "+progress.Message)
			}
			return nil
		}})
	return built, err, carried(t, lines), log
}

// A build past its deadline has its group killed and answers timeout,
// within a bound.
func TestADirectBuildPastItsDeadlineIsKilledAndATimeout(t *testing.T) {
	start := time.Now()
	plan := &Plan{language: "javascript", targetType: "tincture", argv: []string{"/bin/sh", "-c", "exec sleep 30"}}
	_, err, _, _ := directRun(t, plan, 300*time.Millisecond)
	refusalIs(t, err, builderprotocol.Timeout(300))
	if took := time.Since(start); took > 10*time.Second {
		t.Fatalf("answered after %v", took)
	}
}

// A tincture builds for real, from its lockfile, with npm, its dist/ its
// outputs and its build's environment holding no setting of the role's and no
// credential.
func TestATinctureBuildsWithNpm(t *testing.T) {
	if !availableHere("javascript") {
		t.Skip("the javascript toolchain is not here: node and npm are not both on PATH")
	}
	t.Setenv("LOCUS_BUILDS_TIMEOUT_MS", "270001")
	t.Setenv("NPM_TOKEN", "an-npm-token")
	manifest := `{"name":"t","version":"1.0.0","scripts":{"build":"mkdir -p dist && echo hi > dist/index.html && env > dist/env.txt"}}`
	lock := `{"name":"t","version":"1.0.0","lockfileVersion":3,"requires":true,"packages":{"":{"name":"t","version":"1.0.0"}}}`
	plan, err := Prepare(context.Background(), request("javascript", "tincture", false, "package.json", manifest, "package-lock.json", lock), Options{})
	if err != nil {
		t.Fatal(err)
	}
	built, err, files, _ := directRun(t, plan, 5*time.Minute)
	if err != nil {
		t.Fatalf("%v: %v", err, built)
	}
	if files["index.html"] != "hi\n" || !strings.Contains(files["env.txt"], "HOME=") ||
		strings.Contains(files["env.txt"], "an-npm-token") || strings.Contains(files["env.txt"], "LOCUS_BUILDS_TIMEOUT_MS") {
		t.Fatalf("built %v; env %q", built.Outputs, files["env.txt"])
	}
}

// A reagent builds for real with plain Cargo for wasm32-wasip2, from the
// template, its own world and cyfr:host's WIT, answering its WASM, the lock
// it resolved and the WIT folder it compiled against.
func TestAReagentBuildsWithCargo(t *testing.T) {
	if !availableHere("rust") {
		t.Skip("the rust toolchain is not here: cargo and rustc with the wasm32-wasip2 target")
	}
	world := `package test:echo@0.1.0;

world reagent {
    include cyfr:host/reagent@1.0.0;

    /// Answers what it is given.
    export api: interface {
        echo: async func(input: string) -> string;
    }
}
`
	lib := `wit_bindgen::generate!({ path: "wit", world: "reagent", generate_all });

struct Echo;
export!(Echo);

impl exports::api::Guest for Echo {
    async fn echo(input: String) -> String {
        input
    }
}
`
	plan, err := Prepare(context.Background(), request("rust", "reagent", false, "src/lib.rs", lib, "wit/world.wit", world), Options{})
	if err != nil {
		t.Fatal(err)
	}
	built, err, files, _ := directRun(t, plan, 15*time.Minute)
	if err != nil {
		t.Fatalf("%v", err)
	}
	paths := []string{}
	for _, o := range built.Outputs {
		paths = append(paths, o.Path)
	}
	// The WIT folder the build compiled against, in byte order after the
	// WASM and the lock: the reagent's own world and cyfr:host's, as the
	// builder placed it.
	wits := hostWIT(t)
	wits["wit/world.wit"] = world
	want := append([]string{builderprotocol.ReagentWasm, builderprotocol.ReagentLockfile}, slices.Sorted(maps.Keys(wits))...)
	wasm := files[builderprotocol.ReagentWasm]
	// A Component Model binary's preamble: the WASM magic and the
	// component layer.
	if !slices.Equal(paths, want) || !strings.HasPrefix(wasm, "\x00asm\x0d\x00\x01\x00") ||
		!strings.Contains(files[builderprotocol.ReagentLockfile], "name = \"wit-bindgen\"\nversion = \"0.64.0\"\n") {
		t.Fatalf("built %v, a WASM of %d bytes", paths, len(wasm))
	}
	for path, text := range wits {
		if files[path] != text {
			t.Errorf("%s: built %q", path, files[path])
		}
	}
}

// nestedDigests are the digests of the components nested at a component's
// top level, in section order (Prima.Wasm's components): each section of
// id 4 after the 8-byte preamble, its size a LEB128 before its bytes.
func nestedDigests(t *testing.T, wasm []byte) []string {
	t.Helper()
	var digests []string
	for rest := wasm[8:]; len(rest) > 0; {
		id := rest[0]
		size, n := uint64(0), 1
		for shift := 0; ; shift += 7 {
			if n >= len(rest) || shift > 28 {
				t.Fatal("a section's size does not read")
			}
			b := rest[n]
			n++
			size |= uint64(b&0x7f) << shift
			if b&0x80 == 0 {
				break
			}
		}
		if uint64(len(rest)-n) < size {
			t.Fatal("a section runs past the file")
		}
		if id == 4 {
			h := sha256.Sum256(rest[n : n+int(size)])
			digests = append(digests, "sha256:"+hex.EncodeToString(h[:]))
		}
		rest = rest[n+int(size):]
	}
	return digests
}

// A reagent that embeds two libraries builds for real with plain Cargo and
// is composed with wac: tests/wasm/embed's embedder, its own Cargo.toml and
// lock, with indicators and stats, each its bytes and its WIT. Its
// reagent.wasm nests each library's bytes as a component at its top
// level, and its WIT folder is its own world, cyfr:host's and each
// library's where the build laid it, the libraries' bytes among no output.
func TestAReagentThatEmbedsLibrariesBuildsWithCargoAndWac(t *testing.T) {
	if !availableHere("rust") {
		t.Skip("the rust toolchain is not here: cargo and rustc with the wasm32-wasip2 target")
	}
	if !composerAvailable() {
		t.Skip("wac is not on PATH (scripts/wac.sh install _tools)")
	}
	embed := filepath.Join("..", "..", "..", "..", "..", "tests", "wasm", "embed")
	read := func(path string) []byte {
		t.Helper()
		b, err := os.ReadFile(filepath.Join(embed, path))
		if err != nil {
			t.Fatal(err)
		}
		return b
	}
	req := request("rust", "reagent", false)
	for _, path := range []string{"src/lib.rs", "wit/embedder.wit", "Cargo.toml", "Cargo.lock"} {
		req.Sources = append(req.Sources, builderprotocol.Source{Path: path, Bytes: read("embedder/" + path)})
	}
	wits := hostWIT(t)
	wits["wit/embedder.wit"] = string(read("embedder/wit/embedder.wit"))
	for i, name := range []string{"indicators", "stats"} {
		wasm := read(name + ".wasm")
		h := sha256.Sum256(wasm)
		wit := read(name + "/wit/" + name + ".wit")
		req.Libraries = append(req.Libraries, builderprotocol.Library{Reference: "r:local." + name + ":0.1.0",
			Digest: "sha256:" + hex.EncodeToString(h[:]), Wasm: wasm,
			Wit: []builderprotocol.Source{{Path: name + ".wit", Bytes: wit}}})
		wits["wit/deps/embeds-"+strconv.Itoa(i+1)+"/"+name+".wit"] = string(wit)
	}
	plan, err := Prepare(context.Background(), req, Options{})
	if err != nil {
		t.Fatal(err)
	}
	built, err, files, _ := directRun(t, plan, 15*time.Minute)
	if err != nil {
		t.Fatalf("%v", err)
	}
	paths := []string{}
	for _, o := range built.Outputs {
		paths = append(paths, o.Path)
	}
	want := append([]string{builderprotocol.ReagentWasm, builderprotocol.ReagentLockfile}, slices.Sorted(maps.Keys(wits))...)
	if !slices.Equal(paths, want) {
		t.Fatalf("built %v", paths)
	}
	for path, text := range wits {
		if files[path] != text {
			t.Errorf("%s: built %q", path, files[path])
		}
	}
	nested := nestedDigests(t, []byte(files[builderprotocol.ReagentWasm]))
	for _, l := range req.Libraries {
		if !slices.Contains(nested, l.Digest) {
			t.Errorf("%s (%s) is not among the reagent's nested components %v", l.Reference, l.Digest, nested)
		}
	}
}

// The build lays a library's own package alone, so a package its WIT uses
// is the embedding reagent's to supply, as the builder supplies only
// cyfr:host's. A library whose WIT, a file named with a space, uses
// wasi:clocks is built here as a reagent with that package in its
// wit/deps; a reagent that embeds it without the package fails to compile,
// its log naming the package missing, and the same reagent whose own
// wit/deps carry it builds and is composed with the library.
func TestALibrarysWITUsesOnlyWhatTheEmbeddingReagentSupplies(t *testing.T) {
	if !availableHere("rust") {
		t.Skip("the rust toolchain is not here: cargo and rustc with the wasm32-wasip2 target")
	}
	if !composerAvailable() {
		t.Skip("wac is not on PATH (scripts/wac.sh install _tools)")
	}
	clocks := `package wasi:clocks@0.2.0;

interface wall-clock {
    record datetime {
        seconds: u64,
        nanoseconds: u32,
    }
}
`
	clock := `package local:clock@1.0.0;

interface api {
    use wasi:clocks/wall-clock@0.2.0.{datetime};

    stamp: func() -> datetime;
}

world library {
    export api;
}
`
	library := `wit_bindgen::generate!({ path: "wit", world: "library", generate_all });

use exports::local::clock::api::{Datetime, Guest};

struct Clock;
export!(Clock);

impl Guest for Clock {
    fn stamp() -> Datetime {
        Datetime { seconds: 7, nanoseconds: 0 }
    }
}
`
	plan, err := Prepare(context.Background(), request("rust", "reagent", false, "src/lib.rs", library,
		"wit/my clock.wit", clock, "wit/deps/clocks/wall-clock.wit", clocks), Options{})
	if err != nil {
		t.Fatal(err)
	}
	_, err, lib, log := directRun(t, plan, 15*time.Minute)
	if err != nil {
		t.Fatalf("the library: %v\n%s", err, strings.Join(log, "\n"))
	}
	wasm := []byte(lib[builderprotocol.ReagentWasm])
	h := sha256.Sum256(wasm)
	digest := "sha256:" + hex.EncodeToString(h[:])
	world := `package local:consumer@0.1.0;

world reagent {
    import local:clock/api@1.0.0;

    export api: interface {
        seconds: func() -> u64;
    }
}
`
	consumer := `wit_bindgen::generate!({ path: "wit", world: "reagent", generate_all });

struct Consumer;
export!(Consumer);

impl exports::api::Guest for Consumer {
    fn seconds() -> u64 {
        local::clock::api::stamp().seconds
    }
}
`
	embedding := func(files ...string) builderprotocol.Request {
		req := request("rust", "reagent", false, append([]string{"src/lib.rs", consumer, "wit/world.wit", world,
			"Cargo.lock", lib[builderprotocol.ReagentLockfile]}, files...)...)
		req.Libraries = []builderprotocol.Library{{Reference: "r:local.clock:1.0.0", Digest: digest, Wasm: wasm,
			Wit: []builderprotocol.Source{{Path: "my clock.wit", Bytes: []byte(clock)}}}}
		return req
	}
	plan, err = Prepare(context.Background(), embedding(), Options{})
	if err != nil {
		t.Fatal(err)
	}
	_, err, _, log = directRun(t, plan, 15*time.Minute)
	refusalIs(t, err, builderprotocol.FailedStatus(101))
	missing := "package 'wasi:clocks@0.2.0' not found"
	named := slices.IndexFunc(log, func(line string) bool { return strings.Contains(line, missing) })
	if named < 0 {
		t.Fatalf("no line of the log names %s:\n%s", missing, strings.Join(log, "\n"))
	}
	t.Logf("the line naming the package: %q", log[named])
	plan, err = Prepare(context.Background(), embedding("wit/deps/clocks/wall-clock.wit", clocks), Options{})
	if err != nil {
		t.Fatal(err)
	}
	_, err, files, log := directRun(t, plan, 15*time.Minute)
	if err != nil {
		t.Fatalf("with wasi:clocks supplied: %v\n%s", err, strings.Join(log, "\n"))
	}
	if files["wit/deps/embeds-1/my clock.wit"] != clock || files["wit/deps/clocks/wall-clock.wit"] != clocks {
		t.Fatalf("the WIT folder built against: %v", slices.Sorted(maps.Keys(files)))
	}
	if nested := nestedDigests(t, []byte(files[builderprotocol.ReagentWasm])); !slices.Contains(nested, digest) {
		t.Fatalf("the library (%s) is not among the reagent's nested components %v", digest, nested)
	}
}

// Two builds' homes, Cargo homes and npm caches are each their own, under
// the launcher's root, and go with their build: a stub cargo, the first
// program the real reagent script runs once its sources are extracted,
// says them and leaves a file in its home.
func TestTwoBuildsHomesCargoHomesAndNpmCachesAreTheirOwnAndGoWithThem(t *testing.T) {
	stubs := t.TempDir()
	libdir := t.TempDir()
	for name, body := range map[string]string{"cargo": "env >&2\ntouch \"$HOME/left-behind\"\nexit 1\n", "rustc": "echo " + libdir + "\n"} {
		if err := os.WriteFile(filepath.Join(stubs, name), []byte("#!/bin/sh\n"+body), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", stubs+":/usr/bin:/bin")
	root := t.TempDir()
	d := NewDirectLauncher(root, "")
	names := []string{"HOME", "CARGO_HOME", "npm_config_cache"}
	var builds []map[string]string
	for range 2 {
		plan, err := Prepare(context.Background(), request("rust", "reagent", false, "src/lib.rs", "pub fn f() {}"), Options{})
		if err != nil {
			t.Fatal(err)
		}
		got := map[string]string{}
		_, err = Run(context.Background(), d, plan, RunOptions{Place: "build-direct",
			Deadline: time.Now().Add(time.Minute), BudgetMs: 60_000, Cap: 2, Log: &testLog{},
			Hand: func(line []byte) error {
				var p struct {
					Stage   string `json:"stage"`
					Message string `json:"message"`
				}
				if json.Unmarshal(line, &p) == nil && p.Stage == "output" {
					if name, value, ok := strings.Cut(p.Message, "="); ok && slices.Contains(names, name) {
						got[name] = filepath.Clean(value)
					}
				}
				return nil
			}})
		refusalIs(t, err, builderprotocol.FailedStatus(1))
		builds = append(builds, got)
	}
	userHome, _ := os.UserHomeDir()
	for _, name := range names {
		first, second := builds[0][name], builds[1][name]
		if first == "" || first == second || !strings.HasPrefix(first, root+"/") || !strings.HasPrefix(second, root+"/") {
			t.Fatalf("%s: %q, then %q, under %q", name, first, second, root)
		}
		for _, dir := range []string{first, second} {
			if _, err := os.Stat(dir); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("%s %q outlived its build: %v", name, dir, err)
			}
		}
	}
	if builds[0]["HOME"] == userHome {
		t.Fatalf("a build's home is this process's: %q", userHome)
	}
}

// The environment a launched build received is the keeper's five names and
// the build's three of the role's, nothing else of the role's: a stub
// cargo, the first program the real reagent script runs after it has
// extracted its sources, says what it was given.
func TestALaunchedBuildReceivesTheThreeNamesAndNoOther(t *testing.T) {
	stubs := t.TempDir()
	libdir := t.TempDir()
	for name, body := range map[string]string{"cargo": "env >&2\nexit 1\n", "rustc": "echo " + libdir + "\n"} {
		if err := os.WriteFile(filepath.Join(stubs, name), []byte("#!/bin/sh\n"+body), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", stubs+":/usr/bin:/bin")
	t.Setenv("RUSTUP_HOME", "/opt/rustup")
	t.Setenv("LANG", "C.UTF-8")
	t.Setenv("LC_ALL", "C.UTF-8")
	t.Setenv("LC_CTYPE", "C.UTF-8")
	t.Setenv("HTTP_PROXY", "http://proxy.invalid")
	t.Setenv("LOCUS_BUILDS_TIMEOUT_MS", "270001")
	plan, err := Prepare(context.Background(), request("rust", "reagent", false, "src/lib.rs", "pub fn f() {}"), Options{})
	if err != nil {
		t.Fatal(err)
	}
	var said []string
	_, err = Run(context.Background(), NewDirectLauncher(t.TempDir(), ""), plan, RunOptions{Place: "build-direct",
		Deadline: time.Now().Add(time.Minute), BudgetMs: 60_000, Cap: 2, Log: &testLog{},
		Hand: func(line []byte) error {
			var p struct {
				Stage   string `json:"stage"`
				Message string `json:"message"`
			}
			if json.Unmarshal(line, &p) == nil && p.Stage == "output" {
				said = append(said, p.Message)
			}
			return nil
		}})
	refusalIs(t, err, builderprotocol.FailedStatus(1))
	got := map[string]string{}
	for _, line := range said {
		if name, value, ok := strings.Cut(line, "="); ok {
			got[name] = value
		}
	}
	for _, name := range []string{"PWD", "SHLVL", "_", "OLDPWD"} {
		delete(got, name)
	}
	names := slices.Sorted(maps.Keys(got))
	// HOME, TMPDIR, USER, LOGNAME and PATH are the keeper's; CARGO_HOME
	// and npm_config_cache the script's own; the three are the role's.
	want := []string{"CARGO_HOME", "HOME", "LANG", "LC_ALL", "LOGNAME", "PATH", "RUSTUP_HOME", "TMPDIR", "USER", "npm_config_cache"}
	if !slices.Equal(names, want) || got["RUSTUP_HOME"] != "/opt/rustup" || got["LANG"] != "C.UTF-8" {
		t.Fatalf("the build received %v", got)
	}
}

// A build in flight when its launcher closes, a child of its own left in
// its group, is ended with its whole group, and Close returns once it is
// reaped and its home removed: nothing a build started runs or writes under
// the launcher's root once Close has returned. A start after Close is
// refused.
func TestABuildInFlightIsEndedWithItsGroupAndItsHomeAtClose(t *testing.T) {
	root := t.TempDir()
	d := NewDirectLauncher(root, "")
	t.Cleanup(d.Close)
	sp, err := d.Spawn(protocol.Request{Argv: []string{"/bin/sh", "-c", "sleep 600 & echo $!; sleep 600"}})
	if err != nil {
		t.Fatal(err)
	}
	s := sp.(*directSpawn)
	// Ended, if the launcher left it running, by a kill that signals
	// nothing once it is reaped.
	t.Cleanup(s.child.Kill)
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	child := 0
	for child == 0 {
		e, err := sp.Next(ctx)
		if err != nil {
			t.Fatalf("the build did not name its child: %v", err)
		}
		if e.Kind == keeperclient.EventData {
			child, _ = strconv.Atoi(strings.TrimSpace(string(e.Data)))
			sp.Taken()
		}
	}
	if child < 2 {
		t.Fatalf("no child's pid: %d", child)
	}
	closed := make(chan struct{})
	go func() { d.Close(); close(closed) }()
	select {
	case <-closed:
	case <-time.After(10 * time.Second):
		t.Fatal("Close did not return within 10 s with a build in flight")
	}
	select {
	case <-s.child.Done():
	default:
		t.Fatal("Close returned with the build unreaped")
	}
	// Killed is gone or a zombie not yet reaped: whoever reaps an orphan
	// does so in its own time, which this test does not hold.
	if !deadWithin(child, 5*time.Second) {
		t.Fatalf("the build's child %d outlived the launcher's Close", child)
	}
	if left, err := os.ReadDir(root); err != nil || len(left) != 0 {
		t.Fatalf("Close left %v under the launcher's root (%v)", left, err)
	}
	if sp, err := d.Spawn(protocol.Request{Argv: []string{"/bin/true"}}); err == nil {
		t.Fatalf("a start after Close was answered %v", sp)
	}
}

// A start in flight when the launcher closes, its build started but not yet
// registered, is refused, and its build is reaped and its home removed
// before the start answers, which Close waits for: once Close has returned,
// nothing the launcher started lives.
func TestAStartInFlightWhenTheLauncherClosesLeavesNoBuild(t *testing.T) {
	root := t.TempDir()
	d := NewDirectLauncher(root, "")
	t.Cleanup(d.Close)
	started := make(chan *directSpawn, 1)
	goOn := make(chan struct{})
	d.start = func(id, root string, argv []string, env map[string]string, forget func(*directSpawn)) (*directSpawn, error) {
		s, err := startDirect(id, root, argv, env, forget)
		if err == nil {
			started <- s
			<-goOn
		}
		return s, err
	}
	type answer struct {
		spawn Spawn
		err   error
	}
	answered := make(chan answer, 1)
	go func() {
		sp, err := d.Spawn(protocol.Request{Argv: []string{"/bin/sh", "-c", "exec sleep 60"}})
		answered <- answer{sp, err}
	}()
	var s *directSpawn
	select {
	case s = <-started:
	case <-time.After(10 * time.Second):
		t.Fatal("the build did not start within 10 s")
	}
	t.Cleanup(s.child.Kill)
	closed := make(chan struct{})
	go func() { d.Close(); close(closed) }()
	// The start goes on only once Close has ended the launcher, which it
	// does before it waits for the start.
	for end := time.Now().Add(10 * time.Second); ; {
		d.mu.Lock()
		ended := d.ended
		d.mu.Unlock()
		if ended {
			break
		}
		if time.Now().After(end) {
			t.Fatal("Close did not end the launcher within 10 s")
		}
		time.Sleep(time.Millisecond) // sleep-ok: a bounded wait for Close's first step
	}
	close(goOn)
	select {
	case <-closed:
	case <-time.After(10 * time.Second):
		t.Fatal("Close did not return within 10 s")
	}
	var a answer
	select {
	case a = <-answered:
	case <-time.After(10 * time.Second):
		t.Fatal("the start did not answer within 10 s")
	}
	if a.err == nil {
		t.Errorf("a start the launcher's Close met in flight was answered %v", a.spawn)
	}
	select {
	case <-s.child.Done():
	default:
		t.Fatalf("build %s outlived the launcher's Close and its start's answer", s.id)
	}
	if left, err := os.ReadDir(root); err != nil || len(left) != 0 {
		t.Fatalf("the refused start left %v under the launcher's root (%v)", left, err)
	}
}

// Close returns only once a start it met in flight has been refused, its
// build reaped and its home removed: the role exits on Close's return, so a
// build left to its start's own refusal would never be ended.
func TestCloseReturnsOnlyOnceAStartItMetInFlightIsReapedAndItsHomeGone(t *testing.T) {
	root := t.TempDir()
	d := NewDirectLauncher(root, "")
	started := make(chan *directSpawn, 1)
	goOn := make(chan struct{})
	d.start = func(id, root string, argv []string, env map[string]string, forget func(*directSpawn)) (*directSpawn, error) {
		s, err := startDirect(id, root, argv, env, forget)
		if err == nil {
			started <- s
			<-goOn
		}
		return s, err
	}
	go func() { _, _ = d.Spawn(protocol.Request{Argv: []string{"/bin/sh", "-c", "exec sleep 60"}}) }()
	var s *directSpawn
	select {
	case s = <-started:
	case <-time.After(10 * time.Second):
		t.Fatal("the build did not start within 10 s")
	}
	t.Cleanup(s.child.Kill)
	closed := make(chan struct{})
	go func() { d.Close(); close(closed) }()
	select {
	case <-closed:
		select {
		case <-s.child.Done():
		default:
			entries, _ := os.ReadDir(root)
			t.Errorf("Close returned with build %s, met in flight, unreaped and %d homes under its root", s.id, len(entries))
		}
	case <-time.After(500 * time.Millisecond): // the start is held: Close waits for it
	}
	close(goOn)
	select {
	case <-closed:
	case <-time.After(10 * time.Second):
		t.Fatal("Close did not return once the start went on")
	}
	select {
	case <-s.child.Done():
	default:
		t.Fatal("Close returned with the start's build unreaped")
	}
	if left, _ := os.ReadDir(root); len(left) != 0 {
		t.Fatalf("Close left %v under its root", left)
	}
}

// The direct launcher says what a home is known by from the folder it was made
// with, as the keeper does: the key of the builds role, a home without a file
// unknown. It keeps no report.
func TestTheDirectLauncherKnowsTheHomesOfItsFolder(t *testing.T) {
	folder := t.TempDir()
	if err := os.Mkdir(filepath.Join(folder, "homes"), 0o700); err != nil {
		t.Fatal(err)
	}
	secret := strings.Repeat("5c", 32)
	file := `{"memory_bytes":null,"processors":null,"secret":"` + secret + `","v":1}`
	if err := os.WriteFile(filepath.Join(folder, "homes", vectorHome+".json"), []byte(file), 0o400); err != nil {
		t.Fatal(err)
	}
	keys := homekeys.New(NewDirectLauncher(t.TempDir(), locushomes.Folder(folder)), "")
	root, _ := macenvelope.DecodeRoot(secret)
	if known, err := keys.Of(context.Background(), vectorHome); err != nil || !known.Key.Equal(locushomes.RoleKey(root, "builds", "")) {
		t.Fatalf("the home is known by %v, %v", known, err)
	}
	if _, err := keys.Of(context.Background(), otherHome); !errors.Is(err, homekeys.ErrUnknown) {
		t.Fatalf("a home without a file: %v", err)
	}
	after := protocol.AfterRev(0)
	if reply, err := NewDirectLauncher(t.TempDir(), "").Ask(context.Background(), protocol.Request{Type: protocol.TypeReport, After: after}); err == nil {
		t.Fatalf("a report: %+v", reply)
	}
}
