// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// The snapshot reads the storage through one-off containers of the image
// the cyfr service runs, each mount of the service read only, never
// pulling, with no network or log, as the container's root holding no
// capability but reading past permissions, its entrypoint skipped: before
// the stop it resolves the database's links (realpath) and looks at it;
// after it, it lists the storage root, archives the database and its log,
// and archives the storage root by the list it made.
func TestTheSnapshotReadsTheStorageThroughTheStack(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.backupScaffold()
	if out, err := s.backup(); err != nil {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
	want := append(append(s.placeReads(), s.roomRead()), s.snapshotReads()...)
	if got := s.stackReads(); !slices.Equal(got, want) {
		t.Errorf("the snapshot read the storage with\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
	log := s.log()
	if placed, stopped := slices.IndexFunc(log, func(l string) bool { return strings.Contains(l, "--entrypoint realpath") }), at(log, profiles+"stop"); placed < 0 || stopped < placed {
		t.Errorf("the database was not placed before the stop:\n%s", strings.Join(log, "\n"))
	}
	// Each read asks that its container not outlive it, by the name it
	// runs under; no other call of the backup asks it.
	for _, c := range s.engine.calls {
		name := ""
		if i := slices.Index(c.Args, "--name"); i >= 0 && stackReadCall(c.Args) {
			name = c.Args[i+1]
		}
		if c.RemoveOnEnd != name {
			t.Errorf("docker %s asks to remove %q, want %q", strings.Join(c.Args, " "), c.RemoveOnEnd, name)
		}
	}
}

// stackRun is the start of the scenario's read through the stack that
// runs program, its name NAME: every mount of the cyfr service, read only.
func (s *updateScenario) stackRun(stdin bool, program string) string {
	line := "run --ulimit core=1:1 --rm --name NAME --pull never --network none --log-driver none --user 0:0 --cap-drop ALL --cap-add DAC_READ_SEARCH --security-opt no-new-privileges --read-only"
	if stdin {
		line += " -i"
	}
	return line + " --entrypoint " + program +
		" --mount type=bind,source=" + filepath.Join(s.project, "data") + ",target=/app/data,readonly" +
		" --mount type=bind,source=" + filepath.Join(s.project, "aqua") + ",target=/app/seed/aqua,readonly " + stackImage
}

// placeReads are the scenario's reads through the stack before the stop,
// which place the database.
func (s *updateScenario) placeReads() []string {
	return []string{
		s.stackRun(false, "realpath") + " -e -- /app/data/cyfr.db",
		s.stackRun(false, "find") + ` /app/data -maxdepth 1 -printf %D %i %y %s %p\0`,
	}
}

// roomRead is the scenario's read through the stack, before the stop,
// that measures what the snapshot will take of the storage root.
func (s *updateScenario) roomRead() string {
	return s.stackRun(false, "du") + " -s -c -B1 -- /app/data"
}

// snapshotReads are the scenario's reads through the stack for the
// snapshot: the storage root's listing, the database's archive and the
// storage's.
func (s *updateScenario) snapshotReads() []string {
	return []string{
		s.stackRun(false, "find") + ` /app/data -printf %D %i %y %s %p\0`,
		s.stackRun(false, "tar") + " --dereference --hard-dereference -C / -cf - -- app/data/cyfr.db app/data/cyfr.db-wal",
		s.stackRun(true, "tar") + " --hard-dereference --no-recursion --null --verbatim-files-from -C / -cf - -T -",
	}
}
