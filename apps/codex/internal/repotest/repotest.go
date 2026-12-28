// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package repotest gives the module's tests the repository's files outside of
// it: the vectors every side reads, the stack and what a release ships.
package repotest

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

// root is the repository's folder, found upward from the package a test binary
// starts in, before any test changes its working directory.
var root = func() string {
	dir, err := os.Getwd()
	for err == nil {
		if _, err := os.Stat(filepath.Join(dir, "contracts", "vectors")); err == nil {
			return dir
		}
		up := filepath.Dir(dir)
		if up == dir {
			break
		}
		dir = up
	}
	return ""
}()

// Path is where the repository's file name lies, a path from its root with
// slashes.
func Path(name string) string { return filepath.Join(root, filepath.FromSlash(name)) }

// File is the repository's file name.
func File(t testing.TB, name string) []byte {
	t.Helper()
	if root == "" {
		t.Fatal("the test runs outside of the repository, whose contracts/vectors it reads")
	}
	data, err := os.ReadFile(Path(name))
	if err != nil {
		t.Fatal(err)
	}
	return data
}

// Vector is the vectors' file name in contracts/vectors.
func Vector(t testing.TB, name string) []byte {
	t.Helper()
	return File(t, "contracts/vectors/"+name)
}

// unnamedImage is CYFR's own image as docker-compose.yml names it, which a
// checkout's .env has to and a release's scaffold does.
var unnamedImage = regexp.MustCompile(`\$\{CYFRD_IMAGE:\?[^}]*\}`)

// Stack is the stack's file as a release's scaffold has it
// (scripts/release/scaffold.sh), but for a comment, each image named by its
// repository: Locus is part of every CYFR, at the one network's addresses, and
// the profiles its services run under are beside it.
func Stack(t testing.TB) []byte {
	t.Helper()
	text := string(File(t, "docker-compose.yml"))
	if !unnamedImage.MatchString(text) {
		t.Fatal("docker-compose.yml no longer names CYFR's image by CYFRD_IMAGE")
	}
	text = unnamedImage.ReplaceAllLiteralString(text, "ghcr.io/cyfrworks/cyfr:latest")
	for _, swap := range [][2]string{
		{"name: cyfr-checkout\n\n", ""},
		{"seccomp=./apps/locus/keeper/seccomp/container.json", "seccomp=./container.seccomp.json"},
		{"seccomp=./apps/locus/keeper/seccomp/keeper.json", "seccomp=./keeper.seccomp.json"},
		{"    profiles: [\"locus\"]\n", ""},
		{"${CYFR_LOCUS_IMAGE:-ghcr.io/cyfrworks/cyfr-locus:latest}", "ghcr.io/cyfrworks/cyfr-locus:latest"},
		{"${CYFR_NET:-172.16.241}", "172.16.241"},
	} {
		if !strings.Contains(text, swap[0]) {
			t.Fatalf("docker-compose.yml has no %q", swap[0])
		}
		text = strings.ReplaceAll(text, swap[0], swap[1])
	}
	return []byte(text)
}
