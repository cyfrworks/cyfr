// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
)

// request is a read request of language and target with files, in the
// order given.
func request(language, target string, resolve bool, files ...string) builderprotocol.Request {
	r := builderprotocol.Request{AthanorID: "ath_builder", Language: language, TargetType: target, Resolve: resolve, Deadline: "0"}
	for i := 0; i+1 < len(files); i += 2 {
		r.Sources = append(r.Sources, builderprotocol.Source{Path: files[i], Bytes: []byte(files[i+1])})
	}
	return r
}

// withRust and withNode put stub toolchains a build of the language takes
// as there on the PATH: nothing of them runs here.
func withRust(t *testing.T) { stubs(t, rustcAnswering(t.TempDir()), "cargo", "rustc") }
func withNode(t *testing.T) { stubs(t, "exit 0\n", "node", "npm") }

// refusalOf is err's refusal as its encoded line, or fails.
func refusalOf(t *testing.T, err error) string {
	t.Helper()
	var r *Refused
	if !errors.As(err, &r) {
		t.Fatalf("%v is no refusal", err)
	}
	line, rerr := builderprotocol.EncodeRefusal(r.Refusal)
	if rerr != nil {
		t.Fatalf("the refusal does not encode: %s", rerr.Sentence())
	}
	return string(line)
}

func refusalLine(t *testing.T, r builderprotocol.Refusal) string {
	t.Helper()
	line, err := builderprotocol.EncodeRefusal(r)
	if err != nil {
		t.Fatal(err.Sentence())
	}
	return string(line)
}

// A build whose sources lack what its language needs is malformed, and
// nothing runs (builder_test.exs:218, :230).
func TestSourcesThatMakeNoBuildAreMalformed(t *testing.T) {
	stubs(t, rustcAnswering(t.TempDir()), "cargo", "rustc", "node", "npm")
	for _, c := range []struct {
		req  builderprotocol.Request
		want string
	}{
		{request("rust", "reagent", false, "lib.rs", "x"), "a rust build needs src/lib.rs among its sources"},
		{request("javascript", "tincture", false, "index.js", "x"), "a javascript build needs package.json among its sources"},
		{request("javascript", "tincture", false, "package.json", "{}"),
			"a javascript build needs package-lock.json beside package.json: a tincture builds only from its lockfile"},
	} {
		_, err := Prepare(context.Background(), c.req, Options{})
		if got := refusalOf(t, err); got != refusalLine(t, builderprotocol.Malformed(c.want)) {
			t.Errorf("%s: %s", c.want, got)
		}
	}
}

// A source path that ends in a slash is one the request's reader admits,
// since PathSafety drops an empty segment, and that cannot be a file of
// the source archive: Prepare refuses it as malformed, where Elixir packed
// it and the build's tar made a directory of it, the source's bytes lost.
func TestASourcePathThatEndsInASlashIsMalformed(t *testing.T) {
	stubs(t, rustcAnswering(t.TempDir()), "cargo", "rustc", "node", "npm")
	tincture := []any{
		map[string]any{"path": "package.json", "base64": "e30="},
		map[string]any{"path": "package-lock.json", "base64": "e30="},
	}
	for _, c := range []struct {
		language, target string
		sources          []any
		path             string
	}{
		{"javascript", "tincture", append(slices.Clone(tincture), map[string]any{"path": "extra/", "base64": ""}), "extra/"},
		{"rust", "reagent", []any{
			map[string]any{"path": "src/lib.rs", "base64": "eA=="},
			map[string]any{"path": "a/b/", "base64": "Ynl0ZXM="}}, "a/b/"},
		{"javascript", "tincture", append(slices.Clone(tincture), map[string]any{"path": "extra//", "base64": ""}), "extra//"},
	} {
		raw, err := json.Marshal(map[string]any{"version": builderprotocol.Version, "athanor_id": "ath_builder",
			"language": c.language, "target_type": c.target, "resolve": false, "deadline": 1, "sources": c.sources})
		if err != nil {
			t.Fatal(err)
		}
		req, rerr := builderprotocol.ReadRequest(raw)
		if rerr != nil {
			t.Fatalf("%s: the reader refuses it: %s", c.path, rerr.Sentence())
		}
		_, perr := Prepare(context.Background(), req, Options{})
		want := builderprotocol.Malformed(c.path + " cannot be a file of the build's source archive")
		if got := refusalOf(t, perr); got != refusalLine(t, want) {
			t.Errorf("%s: %s", c.path, got)
		}
	}
}

// A toolchain this machine lacks is unavailable, in the sentence the
// wire's vectors carry, and nothing runs (builder_test.exs:276).
func TestAToolchainThisMachineLacksIsUnavailable(t *testing.T) {
	t.Setenv("PATH", "/nonexistent")
	for _, c := range []struct {
		req      builderprotocol.Request
		language string
	}{
		{request("rust", "reagent", false, "src/lib.rs", "x"), "rust"},
		{request("javascript", "tincture", false, "package.json", "{}", "package-lock.json", "{}"), "javascript"},
	} {
		_, err := Prepare(context.Background(), c.req, Options{})
		want := builderprotocol.Unavailable("the " + c.language + " toolchain is not installed in this image")
		if got := refusalOf(t, err); got != refusalLine(t, want) {
			t.Errorf("%s: %s", c.language, got)
		}
	}
}

// A configured Cargo seed that is missing is a broken image: unavailable,
// naming the registry it lacks (builder_test.exs:292).
func TestAConfiguredCargoSeedThatIsMissingIsUnavailable(t *testing.T) {
	withRust(t)
	_, err := Prepare(context.Background(), request("rust", "reagent", false, "src/lib.rs", "x"), Options{CargoSeed: "/nonexistent/cargo-seed"})
	want := builderprotocol.Unavailable("the Cargo seed /nonexistent/cargo-seed/registry is missing from this image")
	if got := refusalOf(t, err); got != refusalLine(t, want) {
		t.Fatal(got)
	}
	seed := t.TempDir()
	if err := os.Mkdir(filepath.Join(seed, "registry"), 0o755); err != nil {
		t.Fatal(err)
	}
	plan, err := Prepare(context.Background(), request("rust", "reagent", false, "src/lib.rs", "x"), Options{CargoSeed: seed + "/"})
	if err != nil || plan.argv[5] != seed+"/" {
		t.Fatalf("a seed that is there: %v, %q", err, plan.argv)
	}
}

// archived is a plan's source archive, read back.
func archived(t *testing.T, plan *Plan) map[string]string {
	t.Helper()
	files, _, skipped, whole, refusal := readAll(t, plan.archive, 0, 10_000)
	if refusal != nil || !whole || len(skipped) != 0 {
		t.Fatalf("the plan's archive: %v, whole %v, skipped %q", refusal, whole, skipped)
	}
	out := map[string]string{}
	for path, b := range files {
		out[path] = string(b)
	}
	return out
}

// hostWIT is cyfr:host's WIT a reagent compiles against, by path.
func hostWIT(t *testing.T) map[string]string {
	t.Helper()
	out := map[string]string{}
	for _, w := range wit {
		if !strings.HasPrefix(w.Path, "wit/deps/cyfr-host/") {
			t.Fatalf("the host's WIT at %s, outside wit/deps/cyfr-host/", w.Path)
		}
		out[w.Path] = w.Text
	}
	if len(out) == 0 {
		t.Fatal("no WIT for a reagent")
	}
	return out
}

// A reagent's plan runs the reagent script with its WASM's file name,
// no seed and no lock; its archive holds its sources, the template where
// it carries no Cargo.toml and cyfr:host's WIT.
func TestARustPlanRunsTheReagentScriptOnItsSourcesTheTemplateAndTheWIT(t *testing.T) {
	withRust(t)
	plan, err := Prepare(context.Background(), request("rust", "reagent", false, "src/lib.rs", "pub fn f() {}"), Options{})
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"/bin/sh", "-c", reagentScript, "locus-build", "cyfr_reagent.wasm", "", ""}; !slices.Equal(plan.argv, want) {
		t.Fatalf("argv %q", plan.argv[3:])
	}
	want := hostWIT(t)
	want["src/lib.rs"] = "pub fn f() {}"
	want["Cargo.toml"] = Template
	if got := archived(t, plan); !maps.Equal(got, want) {
		t.Fatalf("archive holds %v", slices.Sorted(maps.Keys(got)))
	}
	if plan.announce != "Compiling reagent (rust)..." || plan.wasm != "cyfr_reagent.wasm" {
		t.Fatalf("announce %q, wasm %q", plan.announce, plan.wasm)
	}
}

// A project's own Cargo.toml is taken as it is and names the WASM; a lock
// builds --locked, and resolve drops it; sources with a world of their own
// get the host's WIT beside it, and sources carrying wit/deps/cyfr-host/
// get none.
func TestARustPlanTakesItsOwnManifestLockAndWIT(t *testing.T) {
	withRust(t)
	manifest := "[package]\nname = \"my-crate\"\nversion = \"0.1.0\"\n"
	plan, err := Prepare(context.Background(), request("rust", "reagent", false, "src/lib.rs", "x", "Cargo.toml", manifest,
		"Cargo.lock", "# lock", "wit/world.wit", "package a:b;"), Options{})
	if err != nil {
		t.Fatal(err)
	}
	if got := plan.argv[4:]; !slices.Equal(got, []string{"my_crate.wasm", "", "--locked"}) {
		t.Fatalf("argv %q", got)
	}
	want := hostWIT(t)
	maps.Copy(want, map[string]string{"src/lib.rs": "x", "Cargo.toml": manifest, "Cargo.lock": "# lock", "wit/world.wit": "package a:b;"})
	if got := archived(t, plan); !maps.Equal(got, want) {
		t.Fatalf("archive %v", slices.Sorted(maps.Keys(got)))
	}
	own := map[string]string{"src/lib.rs": "x", "Cargo.toml": manifest, "wit/world.wit": "package a:b;",
		"wit/deps/cyfr-host/host.wit": "package cyfr:host@1.0.0;"}
	plan, err = Prepare(context.Background(), request("rust", "reagent", false, "src/lib.rs", "x", "Cargo.toml", manifest,
		"wit/world.wit", "package a:b;", "wit/deps/cyfr-host/host.wit", "package cyfr:host@1.0.0;"), Options{})
	if err != nil {
		t.Fatal(err)
	}
	if got := archived(t, plan); !maps.Equal(got, own) {
		t.Fatalf("its own host WIT: archive %v", got)
	}
	plan, err = Prepare(context.Background(), request("rust", "reagent", true, "src/lib.rs", "x", "Cargo.lock", "# lock"), Options{})
	if err != nil {
		t.Fatal(err)
	}
	if got := archived(t, plan); plan.argv[6] != "" || got["Cargo.lock"] != "" || len(got) != len(hostWIT(t))+2 {
		t.Fatalf("resolve: argv %q, archive %v", plan.argv[4:], slices.Sorted(maps.Keys(got)))
	}
}

// withWac puts a stub wac beside the stub toolchain on the PATH.
func withWac(t *testing.T) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(os.Getenv("PATH"), "wac"), []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
		t.Fatal(err)
	}
}

// embedding is a reagent's request with two libraries, the second's WIT
// two files, and sources of its own after src/lib.rs.
func embedding(files ...string) builderprotocol.Request {
	r := request("rust", "reagent", false, append([]string{"src/lib.rs", "x"}, files...)...)
	r.Libraries = []builderprotocol.Library{
		{Reference: "r:local.indicators:0.1.0", Wasm: []byte("\x00asm indicators"),
			Wit: []builderprotocol.Source{{Path: "indicators.wit", Bytes: []byte("package test:indicators@0.1.0;")}}},
		{Reference: "r:alice.stats:1.2.0", Wasm: []byte("\x00asm stats"),
			Wit: []builderprotocol.Source{{Path: "stats.wit", Bytes: []byte("package test:stats@0.1.0;")}, {Path: "types.wit", Bytes: []byte("interface types {}")}}},
	}
	return r
}

// A reagent that embeds libraries is planned with the Nth library's WIT
// and bytes at wit/deps/embeds-N/, in the request's order, beside the
// sources, the template and cyfr:host's WIT, and its count given the
// script; a tincture's request that names some builds without them.
func TestARustPlanLaysEachLibraryInItsFolder(t *testing.T) {
	withRust(t)
	withWac(t)
	plan, err := Prepare(context.Background(), embedding(), Options{})
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"/bin/sh", "-c", reagentScript, "locus-build", "cyfr_reagent.wasm", "", "", "2"}; !slices.Equal(plan.argv, want) {
		t.Fatalf("argv %q", plan.argv[3:])
	}
	want := hostWIT(t)
	maps.Copy(want, map[string]string{
		"src/lib.rs": "x", "Cargo.toml": Template,
		"wit/deps/embeds-1/indicators.wit": "package test:indicators@0.1.0;", "wit/deps/embeds-1/library.wasm": "\x00asm indicators",
		"wit/deps/embeds-2/stats.wit": "package test:stats@0.1.0;", "wit/deps/embeds-2/types.wit": "interface types {}",
		"wit/deps/embeds-2/library.wasm": "\x00asm stats",
	})
	if got := archived(t, plan); !maps.Equal(got, want) {
		t.Fatalf("archive holds %v", slices.Sorted(maps.Keys(got)))
	}
	withNode(t)
	tincture := request("javascript", "tincture", false, "package.json", "{}", "package-lock.json", "{}")
	tincture.Libraries = embedding().Libraries
	plan, err = Prepare(context.Background(), tincture, Options{})
	if err != nil {
		t.Fatal(err)
	}
	if got := archived(t, plan); len(plan.argv) != 6 || !maps.Equal(got, map[string]string{"package.json": "{}", "package-lock.json": "{}"}) {
		t.Fatalf("a tincture: argv %q, archive %v", plan.argv[3:], got)
	}
}

// Sources that hold a folder the build lays a library's WIT in, in any
// spelling PathSafety reads as it, or a file at its name, are malformed,
// the least such path named; a folder no library of the request takes,
// or any where it names none, is the sources' own.
func TestSourcesThatHoldALibrarysFolderAreMalformed(t *testing.T) {
	withRust(t)
	withWac(t)
	for _, c := range []struct{ paths []string }{
		{[]string{"wit/deps/embeds-1/x.wit"}},
		{[]string{"wit//deps/embeds-2/y.wit"}},
		{[]string{"wit/deps/embeds-1"}},
		{[]string{"wit/deps/embeds-2/z.wit", "wit/deps/embeds-1/library.wasm"}},
	} {
		files := []string{}
		for _, p := range c.paths {
			files = append(files, p, "own")
		}
		_, err := Prepare(context.Background(), embedding(files...), Options{})
		first := slices.Min(c.paths)
		dir := "wit/deps/embeds-1/"
		if strings.Contains(first, "embeds-2") {
			dir = "wit/deps/embeds-2/"
		}
		want := builderprotocol.Malformed("the sources hold " + first + ", but " + dir +
			" is where the build lays the WIT of a library the reagent embeds")
		if got := refusalOf(t, err); got != refusalLine(t, want) {
			t.Errorf("%q: %s", c.paths, got)
		}
	}
	for _, req := range []builderprotocol.Request{
		embedding("wit/deps/embeds-3/x.wit", "own", "wit/deps/embeds-10/x.wit", "own"),
		request("rust", "reagent", false, "src/lib.rs", "x", "wit/deps/embeds-1/x.wit", "own"),
	} {
		if _, err := Prepare(context.Background(), req, Options{}); err != nil {
			t.Errorf("%d libraries, sources %v: %v", len(req.Libraries), req.Sources, err)
		}
	}
}

// A reagent that embeds libraries where wac is not on the PATH is
// unavailable, naming wac, and nothing runs; one that embeds none needs
// no wac.
func TestAReagentThatEmbedsLibrariesWithoutWacIsUnavailable(t *testing.T) {
	withRust(t)
	_, err := Prepare(context.Background(), embedding(), Options{})
	want := builderprotocol.Unavailable("wac is not installed in this image, and a reagent that embeds libraries is composed with it")
	if got := refusalOf(t, err); got != refusalLine(t, want) {
		t.Fatal(got)
	}
	if _, err := Prepare(context.Background(), request("rust", "reagent", false, "src/lib.rs", "x"), Options{}); err != nil {
		t.Fatal(err)
	}
}

// A tincture's plan runs the tincture script with the notices script and
// its file's name, on its sources alone.
func TestATincturePlanRunsTheTinctureScriptOnItsSources(t *testing.T) {
	withNode(t)
	plan, err := Prepare(context.Background(), request("javascript", "tincture", false, "package.json", "{}", "package-lock.json", "{}", "src/a.js", "1"), Options{})
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"/bin/sh", "-c", tinctureScript, "locus-build", noticesScript, "third-party-notices.json"}; !slices.Equal(plan.argv, want) {
		t.Fatalf("argv %q", plan.argv)
	}
	if got := archived(t, plan); !maps.Equal(got, map[string]string{"package.json": "{}", "package-lock.json": "{}", "src/a.js": "1"}) {
		t.Fatalf("archive %v", got)
	}
	if plan.announce != "Building tincture (npm ci && npm run build)..." {
		t.Fatal(plan.announce)
	}
}

// The scripts a plan runs are the files under scripts/ as they are on
// disk, which Locus.Builder reads too: one definition while both builders
// exist.
func TestTheScriptsAreTheFilesBothBuildersRead(t *testing.T) {
	for name, embedded := range map[string]string{"reagent.sh": reagentScript, "tincture.sh": tinctureScript, "notices.js": noticesScript} {
		disk, err := os.ReadFile(filepath.Join("scripts", name))
		if err != nil {
			t.Fatal(err)
		}
		if string(disk) != embedded || !strings.HasPrefix(embedded, "# SPDX-License-Identifier: Apache-2.0\n") &&
			!strings.HasPrefix(embedded, "// SPDX-License-Identifier: Apache-2.0\n") {
			t.Errorf("%s: the embedded script is not the file, or carries no licence header", name)
		}
	}
}

// A plan's environment is the build's three names, an unset RUSTUP_HOME as
// its default, and nothing else of the role's.
func TestAPlanCarriesTheBuildsThreeNamesAlone(t *testing.T) {
	withNode(t)
	t.Setenv("HOME", "/home/role")
	t.Setenv("RUSTUP_HOME", "")
	t.Setenv("LANG", "C.UTF-8")
	t.Setenv("LC_ALL", "C.UTF-8")
	t.Setenv("LC_CTYPE", "C.UTF-8")
	t.Setenv("HTTP_PROXY", "http://proxy")
	t.Setenv("LOCUS_BUILDS_KEY", "a key")
	plan, err := Prepare(context.Background(), request("javascript", "tincture", false, "package.json", "{}", "package-lock.json", "{}"), Options{})
	if err != nil {
		t.Fatal(err)
	}
	if want := map[string]string{"RUSTUP_HOME": "/home/role/.rustup", "LANG": "C.UTF-8", "LC_ALL": "C.UTF-8"}; !maps.Equal(plan.env, want) {
		t.Fatalf("%v", plan.env)
	}
}

// The reagent's WASM is named after the crate, as Locus.Builder's PCRE
// names it: the first `name = "…"` at a line's start, its whitespace
// ASCII's six, vertical tab among them; hyphens as underscores;
// cyfr_reagent, the template's crate, where the manifest names none.
func TestTheReagentIsNamedAfterTheCrate(t *testing.T) {
	for manifest, want := range map[string]string{
		"[package]\nname = \"a-b-c\"\n":                                    "a_b_c",
		"[package]\n\v name\t=\f\"vt\"\n":                                  "vt",
		"[dependencies]\nname = \"first\"\n[package]\nname = \"second\"\n": "first",
		"\n\n  name=\"spans\"":                                             "spans",
		"[package]\nxname = \"no\"\n":                                      "cyfr_reagent",
		"[package]\nname = \"\"\n":                                         "cyfr_reagent",
		"[package]\r\nname = \"crlf\"\r\n":                                 "crlf",
		"name = \"multi\nline\"":                                           "multi\nline",
		"":                                                                 "cyfr_reagent",
	} {
		if got := crateName(manifest); got != want {
			t.Errorf("%q names %q, want %q", manifest, got, want)
		}
	}
}

// What a build holds of its output is the vector's, part by part
// (builds_vectors_test.exs, counted).
func TestWhatABuildHoldsIsTheVectors(t *testing.T) {
	v := loadLogVector(t)
	want := map[string]int{
		"envelope_bytes": envelopeBytes, "frame_bytes": 65_536, "held_bytes": HeldBytes,
		"log_line_bytes": builderprotocol.MaxLineBytes, "output_line_bytes": outputLineBytes,
		"progress_bytes": progressBytes, "read_bytes": readBytes,
		"result_line_bytes": builderprotocol.MaxResultLineBytes, "sent_bytes": sentBytes,
	}
	if !maps.Equal(v.Counted, want) {
		t.Fatalf("counted %v; the builder's %v", v.Counted, want)
	}
}

// ————— the output stream —————

// streamed is what an output stream made of an archive read in pieces:
// the stages said, the output lines handed, and its end.
type streamed struct {
	said    []string
	lines   []string
	outputs []builderprotocol.Output
	err     error
}

func stream(t *testing.T, plan *Plan, archive []byte, piece int) streamed {
	t.Helper()
	o := newOutputs(plan)
	var s streamed
	say := func(stage, message string) error { s.said = append(s.said, stage+": "+message); return nil }
	hand := func(line []byte) error { s.lines = append(s.lines, string(line)); return nil }
	if piece == 0 {
		piece = max(len(archive), 1)
	}
	for i := 0; i < len(archive); i += piece {
		if s.err = o.take(archive[i:min(i+piece, len(archive))], say, hand); s.err != nil {
			return s
		}
	}
	s.outputs, s.err = o.end()
	return s
}

func tincture() *Plan { return &Plan{language: "javascript", targetType: "tincture"} }
func reagent() *Plan {
	return &Plan{language: "rust", targetType: "reagent", wasm: "cyfr_reagent.wasm"}
}

func digestOf(s string) string {
	sum := sha256.Sum256([]byte(s))
	return "sha256:" + hex.EncodeToString(sum[:])
}

func outputLine(t *testing.T, path string, seq uint64, chunk string) string {
	t.Helper()
	line, err := builderprotocol.EncodeOutput(path, seq, []byte(chunk))
	if err != nil {
		t.Fatal(err.Sentence())
	}
	return string(line)
}

// carried is the files output lines carry, each line's seq the next.
func carried(t *testing.T, lines []string) map[string]string {
	t.Helper()
	files := map[string]string{}
	for i, line := range lines {
		var o struct {
			Path  string `json:"path"`
			Seq   int    `json:"seq"`
			Bytes []byte `json:"bytes"`
		}
		if err := json.Unmarshal([]byte(line), &o); err != nil || o.Seq != i+1 {
			t.Fatalf("line %d: %v, seq %d", i, err, o.Seq)
		}
		files[o.Path] += string(o.Bytes)
	}
	return files
}

// refused is whether s ended refused at stage with message.
func refused(s streamed, stage, message string) bool {
	var r *refusedOutput
	return errors.As(s.err, &r) && r.stage == stage && r.message == message
}

// A tincture builds to the files of its dist/, each piece an output line
// in the archive's order, and its result names each with its size and
// digest; a file of no bytes leaves no line, its result naming it alone
// (builder_test.exs:303, :323).
func TestATinctureAnswersTheFilesOfItsDist(t *testing.T) {
	archive := tarOf(true, hdr{name: "src/x.js", data: []byte("not an output")},
		hdr{name: "dist/index.html", data: []byte("hi\n")}, hdr{name: "dist/empty.txt"},
		hdr{name: "dist/assets/app.js", data: []byte("js\n")}, hdr{name: "dist", typ: '5'})
	for _, piece := range pieces {
		s := stream(t, tincture(), archive, piece)
		if s.err != nil || len(s.said) != 0 {
			t.Fatalf("pieces of %d: %v, said %q", piece, s.err, s.said)
		}
		// A piece of stdout is a line of each file it holds bytes of, so
		// the lines a piece makes are its own; the files they carry are
		// the same in every piece size.
		if lines := []string{outputLine(t, "index.html", 1, "hi\n"), outputLine(t, "assets/app.js", 2, "js\n")}; piece >= block || piece == 0 {
			if !slices.Equal(s.lines, lines) {
				t.Fatalf("pieces of %d: lines %q", piece, s.lines)
			}
		}
		if got := carried(t, s.lines); !maps.Equal(got, map[string]string{"index.html": "hi\n", "assets/app.js": "js\n"}) {
			t.Fatalf("pieces of %d: the lines carry %q", piece, got)
		}
		outputs := []builderprotocol.Output{{Path: "index.html", Size: 3, Digest: digestOf("hi\n")},
			{Path: "empty.txt", Size: 0, Digest: digestOf("")}, {Path: "assets/app.js", Size: 3, Digest: digestOf("js\n")}}
		if !slices.Equal(s.outputs, outputs) {
			t.Fatalf("pieces of %d: outputs %v", piece, s.outputs)
		}
		if _, err := builderprotocol.EncodeResult("javascript", "tincture", s.outputs); err != nil {
			t.Fatalf("the result does not encode: %s", err.Sentence())
		}
	}
}

// A reagent answers its WASM, its lock and its crate's WIT files under
// wit/, said validating as its archive begins, and nothing else the
// archive holds (builder_test.exs:713).
func TestAReagentAnswersItsWASMLockAndWIT(t *testing.T) {
	archive := tarOf(true, hdr{name: "other.wasm", data: []byte("no")},
		hdr{name: "cyfr_reagent.wasm", data: []byte("\x00asm")}, hdr{name: "Cargo.lock", data: []byte("# lock")},
		hdr{name: "wit/world.wit", data: []byte("world w {}")}, hdr{name: "wit/notes.md", data: []byte("no")},
		hdr{name: "wit/deps/cyfr-host/host.wit", data: []byte("package cyfr:host@1.0.0;")},
		hdr{name: "src/other.wit", data: []byte("no")}, hdr{name: "reagent.wasm", data: []byte("no")})
	s := stream(t, reagent(), archive, 512)
	if s.err != nil || !slices.Equal(s.said, []string{"validating: Validating WASM binary..."}) {
		t.Fatalf("%v, said %q", s.err, s.said)
	}
	if want := []string{outputLine(t, "reagent.wasm", 1, "\x00asm"), outputLine(t, "Cargo.lock", 2, "# lock"),
		outputLine(t, "wit/world.wit", 3, "world w {}"),
		outputLine(t, "wit/deps/cyfr-host/host.wit", 4, "package cyfr:host@1.0.0;")}; !slices.Equal(s.lines, want) {
		t.Fatalf("lines %q", s.lines)
	}
	if _, err := builderprotocol.EncodeResult("rust", "reagent", s.outputs); err != nil {
		t.Fatal(err.Sentence())
	}
}

// Each refusal of an output, said at its stage, which the build answers
// failed with status 0 after whatever lines went before it
// (builder_test.exs:361-408, builder.ex:729-766).
func TestEachOutputRefusalIsSaidAtItsStage(t *testing.T) {
	big := hdr{name: "dist/big", size: strconv.FormatUint(builderprotocol.MaxOutputBytes+1, 8), data: []byte("x"), short: 1}
	var tooMany []hdr
	for i := range builderprotocol.MaxOutputFiles + 1 {
		tooMany = append(tooMany, hdr{name: fmt.Sprintf("dist/%d", i), data: []byte("x")})
	}
	a := hdr{name: "dist/a", data: []byte("a")}
	for _, c := range []struct {
		name    string
		plan    *Plan
		archive []byte
		stage   string
		message string
		lines   int
	}{
		{"no dist", tincture(), tarOf(true, hdr{name: "index.html", data: []byte("x")}), "compiling", "the build produced no output files in dist/", 0},
		{"no output at all", tincture(), nil, "compiling", "the build produced no output files in dist/", 0},
		{"no WASM", reagent(), tarOf(true, hdr{name: "Cargo.lock", data: []byte("x")}), "compiling", "cargo exited 0 without producing cyfr_reagent.wasm", 1},
		{"a name that is no UTF-8", tincture(), tarOf(true, hdr{name: "dist/a\xff", data: []byte("x")}), "compiling", "the build's output names an unsafe path", 0},
		{"past the count", tincture(), tarOf(true, tooMany...), "compiling", "the build produced more than 500 files", 500},
		{"past the bytes at its header", tincture(), tarOf(false, big), "validating",
			"the build's outputs total 67108865 bytes; at most 67108864 are answered", 0},
		{"cut short", tincture(), tarOf(false, a), "compiling", "the build's output archive is unreadable", 1},
		{"a checksum not its own", tincture(), tarOf(true, a, hdr{name: "dist/b", data: []byte("b"), sum: 1}), "compiling",
			"the build's output archive is unreadable", 1},
		{"a path the wire does not carry", tincture(), tarOf(true, a, hdr{name: "dist/b\x01", data: []byte("b")}), "compiling",
			"the build's output names a path the wire does not carry", 1},
		{"a file of no bytes the wire does not carry", tincture(), tarOf(true, a, hdr{name: "dist//b"}), "compiling",
			"the build's output names a path the wire does not carry", 1},
		{"a path named twice", tincture(), tarOf(true, a, hdr{name: "dist/a", data: []byte("again")}), "compiling",
			"the build's output names a path twice", 1},
		{"a path named twice in another spelling", tincture(), tarOf(true, hdr{name: "dist/a/b", data: []byte("1")}, hdr{name: "dist/a//b", data: []byte("2")}),
			"compiling", "the build's output names a path twice", 1},
		{"a file of no bytes named twice", tincture(), tarOf(true, hdr{name: "dist/e"}, hdr{name: "dist/e/"}), "compiling",
			"the build's output names a path twice", 0},
		{"a lock named twice", reagent(), tarOf(true, hdr{name: "Cargo.lock", data: []byte("1")}, hdr{name: "Cargo.lock", data: []byte("2")}),
			"compiling", "the build's output names a path twice", 1},
	} {
		s := stream(t, c.plan, c.archive, 512)
		if !refused(s, c.stage, c.message) || len(s.lines) != c.lines {
			t.Errorf("%s: %v (%+v), %d lines", c.name, s.err, s.err, len(s.lines))
		}
	}
}

// A file past the bound is refused at its header, before any of its bytes
// leave: only the files before it have lines (builder_test.exs:408).
func TestAFilePastTheBoundIsRefusedBeforeItsBytesLeave(t *testing.T) {
	archive := tarOf(false, hdr{name: "dist/a", data: []byte("small")},
		hdr{name: "dist/big", size: strconv.FormatUint(builderprotocol.MaxOutputBytes, 8), data: make([]byte, 4096), short: 4096})
	s := stream(t, tincture(), archive, 0)
	var r *refusedOutput
	if !errors.As(s.err, &r) || !strings.Contains(r.message, "outputs total") || len(s.lines) != 1 ||
		!strings.Contains(s.lines[0], `"path":"a"`) {
		t.Fatalf("%v, lines %q", s.err, s.lines)
	}
}

// A taker that takes no more ends the stream with its own word, as a
// stage refused does.
func TestATakersRefusalEndsTheStream(t *testing.T) {
	stop := errors.New("gone")
	o := newOutputs(reagent())
	err := o.take(tarOf(true, hdr{name: "cyfr_reagent.wasm", data: []byte("w")}),
		func(string, string) error { return stop }, func([]byte) error { return nil })
	if !errors.Is(err, stop) {
		t.Fatalf("a stage refused: %v", err)
	}
	o = newOutputs(tincture())
	err = o.take(tarOf(true, hdr{name: "dist/a", data: []byte("a")}, hdr{name: "dist/b", data: []byte("b")}),
		func(string, string) error { return nil }, func([]byte) error { return stop })
	if !errors.Is(err, stop) || len(o.sent) != 0 {
		t.Fatalf("a line refused: %v, sent %v", err, o.sent)
	}
}

// Every refusal the builder answers names its class alone in its error:
// no sentence, path or byte of the request.
func TestARefusalsErrorNamesItsClassAlone(t *testing.T) {
	err := malformed("../../secret is not a safe relative path")
	if got := err.Error(); got != "builds: the build is refused as malformed" {
		t.Fatal(got)
	}
	if got := (&refusedOutput{stage: "compiling", message: "dist/secret"}).Error(); strings.Contains(got, "secret") {
		t.Fatal(got)
	}
}

// The vector's paths are the ones the request reader refuses, so the
// builder, which trusts its reader, never sees one: each of the Elixir
// builder's request checks that B1's reader holds is refused there.
func TestTheRequestChecksPrepareLeavesToTheReaderAreTheReaders(t *testing.T) {
	for _, c := range []struct {
		name string
		body map[string]any
	}{
		{"no sources", map[string]any{"sources": []any{}}},
		{"sources past the bound", map[string]any{"sources": []any{
			map[string]any{"path": "a", "base64": strings.Repeat("QUFB", 200_000)},
			map[string]any{"path": "b", "base64": strings.Repeat("QUFB", 200_000)}}}},
		{"a source path that leaves the build", map[string]any{"sources": []any{
			map[string]any{"path": "../../../../tmp/escape.rs", "base64": "eA=="}}}},
		{"a type built from the other language", map[string]any{"language": "javascript"}},
	} {
		body := map[string]any{"version": builderprotocol.Version, "athanor_id": "ath_builder", "language": "rust",
			"target_type": "reagent", "resolve": false, "deadline": 1,
			"sources": []any{map[string]any{"path": "src/lib.rs", "base64": "eA=="}}}
		maps.Copy(body, c.body)
		raw, err := json.Marshal(body)
		if err != nil {
			t.Fatal(err)
		}
		if _, rerr := builderprotocol.ReadRequest(raw); rerr == nil {
			t.Errorf("%s: read", c.name)
		}
	}
}
