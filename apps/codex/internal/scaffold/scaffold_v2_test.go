// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package scaffold

import (
	"archive/tar"
	"compress/gzip"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
)

// `cyfr update` refreshes the seccomp profiles and the WIT definitions, which
// are CYFR's, and writes over nothing else that is in a folder: neither what
// a person may have edited, nor what CYFR's image has itself.
func TestIsManaged(t *testing.T) {
	for _, p := range []string{"keeper.seccomp.json", "container.seccomp.json", "wit", "wit/host.wit", "wit/cyfr/oauth/token.wit"} {
		if !IsManaged(p) {
			t.Errorf("an update does not refresh %s", p)
		}
	}
	for _, p := range []string{
		"docker-compose.yml", "docker-compose.override.yml", "Caddyfile", ".env", ".env.example", ".env.locus.example",
		"data", "data/home/home.db", "data/teller/keyring.json", "aqua", "aqua/aqua.md", "aqua/scrolls/cyfr/skills/builder/SKILL.md", "configuration-guide.md",
	} {
		if IsManaged(p) {
			t.Errorf("an update writes over %s", p)
		}
	}
}

// What a release packs (scripts/v2/release/scaffold.sh) is either refreshed by
// each update or one of the few files that are a person's own once they are
// there, and the stack it packs names each profile it packs.
func TestWhatAReleasePacksIsAccountedFor(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the release is packed by a Bash script")
	}
	root := filepath.Join("..", "..", "..", "..")
	packed := filepath.Join(t.TempDir(), "cyfr-scaffold.tar.gz")
	if out, err := exec.Command(filepath.Join(root, "scripts", "v2", "release", "scaffold.sh"), packed).CombinedOutput(); err != nil {
		t.Fatalf("scaffold.sh: %v\n%s", err, out)
	}
	f, err := os.Open(packed)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	gz, err := gzip.NewReader(f)
	if err != nil {
		t.Fatal(err)
	}
	var theirs, managed []string
	stack := ""
	for tr := tar.NewReader(gz); ; {
		h, err := tr.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			t.Fatal(err)
		}
		name := strings.TrimPrefix(h.Name, "./")
		if name == "docker-compose.yml" {
			data, err := io.ReadAll(tr)
			if err != nil {
				t.Fatal(err)
			}
			stack = string(data)
		}
		switch {
		case h.Typeflag == tar.TypeDir || strings.HasPrefix(name, "LICENSE"):
		case IsManaged(name):
			managed = append(managed, name)
		default:
			theirs = append(theirs, name)
		}
	}
	slices.Sort(theirs)
	if want := []string{".env.example", ".env.locus.example", "Caddyfile", "docker-compose.yml"}; !slices.Equal(theirs, want) {
		t.Errorf("a release packs %v that no update refreshes, want %v", theirs, want)
	}
	if !slices.ContainsFunc(managed, func(name string) bool { return strings.HasPrefix(name, "wit/") }) {
		t.Errorf("a release packs no WIT definition: %v", managed)
	}
	for _, name := range SeccompProfiles {
		if !slices.Contains(managed, name) || !strings.Contains(stack, "seccomp=./"+name+"\n") {
			t.Errorf("a release does not pack %s, or its stack does not name it", name)
		}
	}
}

// An update puts this release's profiles and definitions in the place of the
// one's before, and leaves the person's own files as they are; a first run
// lays down what is not there and replaces nothing.
func TestAnUpdateRefreshesCYFRsOwnFilesAlone(t *testing.T) {
	release := &Release{entries: []entry{
		{name: "keeper.seccomp.json", mode: 0o644, data: []byte("this release's profile")},
		{name: "wit/host.wit", mode: 0o644, data: []byte("this release's definition")},
		{name: "Caddyfile", mode: 0o644, data: []byte("this release's Caddyfile")},
		{name: ".env.example", mode: 0o644, data: []byte("this release's template")},
	}}
	for update, want := range map[bool]map[string]string{
		true:  {"keeper.seccomp.json": "this release's profile", "wit/host.wit": "this release's definition", "Caddyfile": "mine", ".env.example": "this release's template"},
		false: {"keeper.seccomp.json": "the one before", "wit/host.wit": "the one before", "Caddyfile": "mine", ".env.example": "this release's template"},
	} {
		t.Chdir(t.TempDir())
		if err := os.Mkdir("wit", 0o755); err != nil {
			t.Fatal(err)
		}
		for name, content := range map[string]string{"keeper.seccomp.json": "the one before", "wit/host.wit": "the one before", "Caddyfile": "mine"} {
			if err := os.WriteFile(name, []byte(content), 0o644); err != nil {
				t.Fatal(err)
			}
		}
		if err := release.Write(update); err != nil {
			t.Fatal(err)
		}
		for name, content := range want {
			if got, err := os.ReadFile(name); err != nil || string(got) != content {
				t.Errorf("Write(%t) left %s as %q (%v), want %q", update, name, got, err, content)
			}
		}
	}
}
