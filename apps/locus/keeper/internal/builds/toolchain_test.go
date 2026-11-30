// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"maps"
	"os"
	"path/filepath"
	"slices"
	"testing"

	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
)

// stubs writes each of names as a program on a PATH of its own, and sets
// PATH to it alone: a program that runs script.
func stubs(t *testing.T, script string, names ...string) string {
	t.Helper()
	dir := t.TempDir()
	for _, name := range names {
		if err := os.WriteFile(filepath.Join(dir, name), []byte("#!/bin/sh\n"+script), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", dir)
	return dir
}

// rustcAnswering is a stub rustc that answers its target's libdir as dir.
func rustcAnswering(dir string) string {
	return `[ "$1 $2 $3 $4" = "--print target-libdir --target wasm32-wasip2" ] || exit 2
echo "` + dir + `"
`
}

// Rust is available only where a build can run: cargo and rustc on the
// PATH, and rustc's libdir for wasm32-wasip2 a directory
// (builder_test.exs:156).
func TestRustIsAvailableOnlyWhereABuildCanRun(t *testing.T) {
	libdir := t.TempDir()
	stubs(t, rustcAnswering(filepath.Join(libdir, "missing")), "cargo", "rustc")
	if available("rust") {
		t.Error("available with a libdir that is not there")
	}
	stubs(t, rustcAnswering(libdir), "cargo", "rustc")
	if !available("rust") {
		t.Error("unavailable with cargo, rustc and the target's libdir")
	}
	stubs(t, rustcAnswering(libdir), "rustc")
	if available("rust") {
		t.Error("available with rustc alone")
	}
	stubs(t, rustcAnswering(libdir), "cargo")
	if available("rust") {
		t.Error("available with cargo alone")
	}
}

// A relative PATH names no toolchain: a program found through it is one
// relative to the role's directory, which LookPath refuses. With cargo,
// rustc, node and npm in stub and PATH=stub, neither language is available
// (where Elixir counted JavaScript available, and its Rust probe raised
// enoent, starting rustc from /); with stub's absolute path, both are.
func TestARelativePathNamesNoToolchain(t *testing.T) {
	dir := stubs(t, rustcAnswering(t.TempDir()), "cargo", "rustc", "node", "npm")
	for _, language := range []string{"rust", "javascript"} {
		if !available(language) {
			t.Fatalf("%s unavailable with its programs on an absolute PATH", language)
		}
	}
	t.Chdir(filepath.Dir(dir))
	t.Setenv("PATH", filepath.Base(dir))
	for _, language := range []string{"rust", "javascript"} {
		if available(language) {
			t.Errorf("%s available on the relative PATH %s", language, filepath.Base(dir))
		}
	}
}

// Rust's target is asked of the default toolchain, whatever directory the
// role runs in or holds its TMPDIR, and with no RUSTUP_TOOLCHAIN of the
// role's (builder_test.exs:175): a stub rustc answers the libdir only
// where neither chooses another toolchain.
func TestRustsTargetIsAskedOfTheDefaultToolchain(t *testing.T) {
	libdir := t.TempDir()
	pinned := t.TempDir()
	if err := os.WriteFile(filepath.Join(pinned, "rust-toolchain.toml"), []byte("[toolchain]\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	inside := filepath.Join(pinned, "a", "b")
	if err := os.MkdirAll(inside, 0o755); err != nil {
		t.Fatal(err)
	}
	stubs(t, `[ -z "$RUSTUP_TOOLCHAIN" ] || exit 3
[ -n "$RUSTUP_HOME" ] || exit 4
d=$(pwd)
while [ -n "$d" ]; do
  [ -e "$d/rust-toolchain.toml" ] && exit 5
  d=${d%/*}
done
`+rustcAnswering(libdir), "cargo", "rustc")
	t.Chdir(inside)
	t.Setenv("TMPDIR", inside)
	t.Setenv("RUSTUP_TOOLCHAIN", "nightly")
	t.Setenv("RUSTUP_HOME", "")
	if !available("rust") {
		t.Fatal("the target was asked where a rust-toolchain.toml or RUSTUP_TOOLCHAIN chose another toolchain")
	}
}

// JavaScript is available only with both node and npm on the PATH, and a
// language the builder does not speak has no toolchain
// (builder_test.exs:206).
func TestJavaScriptNeedsNodeAndNpmAndOtherLanguagesHaveNone(t *testing.T) {
	stubs(t, "exit 0\n", "node", "npm")
	if !available("javascript") {
		t.Error("unavailable with node and npm")
	}
	stubs(t, "exit 0\n", "node")
	if available("javascript") {
		t.Error("available with node alone")
	}
	stubs(t, "exit 0\n", "npm")
	if available("javascript") {
		t.Error("available with npm alone")
	}
	stubs(t, "exit 0\n", "cargo", "rustc", "node", "npm", "python", "go")
	for _, language := range []string{"python", "go", ""} {
		if available(language) {
			t.Errorf("%q has a toolchain", language)
		}
	}
}

// Each of the wire's languages reports whether its toolchain is here, by
// its command and description, and the health line takes them
// (builder_test.exs:140).
func TestEachLanguageReportsItsToolchain(t *testing.T) {
	stubs(t, "exit 0\n", "node", "npm")
	got := Toolchains()
	if !slices.Equal(slices.Sorted(maps.Keys(got)), []string{"javascript", "rust"}) {
		t.Fatalf("languages %v", slices.Sorted(maps.Keys(got)))
	}
	want := map[string]builderprotocol.Toolchain{
		"rust":       {Available: false, Command: "cargo", Description: "Rust -> WASM Component Model (cargo)"},
		"javascript": {Available: true, Command: "npm", Description: "JavaScript/React -> static bundle (npm + Vite)"},
	}
	if !maps.Equal(got, want) {
		t.Fatalf("%v, want %v", got, want)
	}
	if _, err := builderprotocol.EncodeHealth(got); err != nil {
		t.Fatalf("the health line refuses them: %s", err.Sentence())
	}
}

// A build is given RUSTUP_HOME, LANG and LC_ALL of the role's environment
// where they are set and not empty, RUSTUP_HOME as the role's user's
// .rustup where it is not, and no other name: no LC_CTYPE and no proxy
// setting, as the user settled (builder_env_test.exs:69).
func TestABuildIsGivenTheThreeNamesAndNoOther(t *testing.T) {
	role := map[string]string{
		"RUSTUP_HOME": "/opt/rustup", "LANG": "C.UTF-8", "LC_ALL": "", "LC_CTYPE": "C.UTF-8",
		"HTTP_PROXY": "http://proxy", "https_proxy": "http://proxy", "NO_PROXY": "x", "HOME": "/home/role",
		"LOCUS_BUILDS_KEY": "a key", "CARGO_TARGET_DIR": "/tmp/x",
	}
	got := environment(func(name string) string { return role[name] })
	if want := map[string]string{"RUSTUP_HOME": "/opt/rustup", "LANG": "C.UTF-8"}; !maps.Equal(got, want) {
		t.Fatalf("%v, want %v", got, want)
	}
	role["RUSTUP_HOME"] = ""
	if got := environment(func(name string) string { return role[name] }); got["RUSTUP_HOME"] != "/home/role/.rustup" {
		t.Fatalf("an empty RUSTUP_HOME: %v", got)
	}
	delete(role, "HOME")
	if got := environment(func(name string) string { return role[name] }); got["RUSTUP_HOME"] != "/.rustup" {
		t.Fatalf("no HOME: %v", got)
	}
}

// The probe's environment is the role's less RUSTUP_TOOLCHAIN, with a
// build's names set over it, as System.cmd/3 sets them.
func TestTheProbeTakesTheRolesEnvironmentLessItsToolchain(t *testing.T) {
	got := probeEnvironment([]string{"PATH=/bin", "RUSTUP_TOOLCHAIN=nightly", "RUSTUP_HOME=", "LANG=C", "X=y=z"},
		map[string]string{"RUSTUP_HOME": "/h/.rustup", "LANG": "C"})
	slices.Sort(got)
	if want := []string{"LANG=C", "PATH=/bin", "RUSTUP_HOME=/h/.rustup", "X=y=z"}; !slices.Equal(got, want) {
		t.Fatalf("%q, want %q", got, want)
	}
}
