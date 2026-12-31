// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// plantPacks makes a packs folder as the keeper binds one: two packs, and
// what is no pack (a file, a link, a dot name).
func plantPacks(t *testing.T) string {
	t.Helper()
	root := filepath.Join(t.TempDir(), "packs")
	for _, dir := range []string{"pstack/.claude-plugin", "taste-skill/skills/taste-skill", ".hidden"} {
		if err := os.MkdirAll(filepath.Join(root, dir), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	for _, file := range []string{"pstack/.claude-plugin/plugin.json", "taste-skill/skills/taste-skill/SKILL.md", "README"} {
		if err := os.WriteFile(filepath.Join(root, file), []byte("x\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(t.TempDir(), filepath.Join(root, "linked")); err != nil {
		t.Fatal(err)
	}
	return root
}

// treeOf is every path under root with its mode and content.
func treeOf(t *testing.T, root string) map[string]string {
	t.Helper()
	out := map[string]string{}
	_ = filepath.Walk(root, func(p string, info os.FileInfo, err error) error {
		if err != nil {
			return nil
		}
		rel, _ := filepath.Rel(root, p)
		b, _ := os.ReadFile(p)
		out[rel] = info.Mode().String() + " " + string(b)
		return nil
	})
	return out
}

// Each pack folder in the space is one of a start's packs, in name order,
// fresh or resuming; a file, a link and a dot name are not. Nothing under the
// packs or the home's own skills changes.
func TestEachPackFolderIsAStartsPack(t *testing.T) {
	root := plantPacks(t)
	was := brainwire.PacksRoot
	brainwire.PacksRoot = root
	t.Cleanup(func() { brainwire.PacksRoot = was })
	before := treeOf(t, root)
	want := []any{filepath.Join(root, "pstack"), filepath.Join(root, "taste-skill")}
	s := startDriver(t)
	session := startFresh(s, map[string]any{})
	s.end()
	again := startDriverIn(t, s.home)
	again.expect("hello")
	again.send(map[string]any{"t": "start", "gen": 3, "session": session, "config": map[string]any{}})
	again.expect("started")
	for _, job := range again.jobs() {
		if job["op"] == "start" && !reflect.DeepEqual(job["packs"], want) {
			t.Fatalf("the start carries each pack's folder: %v", job)
		}
	}
	again.end()
	if !reflect.DeepEqual(treeOf(t, root), before) {
		t.Fatal("nothing under the packs changes")
	}
	if _, err := os.Lstat(filepath.Join(s.home, ".claude", "skills")); !os.IsNotExist(err) {
		t.Fatalf("nothing is written in the program's own skills: %v", err)
	}
}
