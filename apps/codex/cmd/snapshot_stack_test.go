// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"archive/tar"
	"bytes"
	"cmp"
	"context"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"
)

// namedLog is the fake docker's log, each run through the stack's
// container name as NAME.
func (s *updateScenario) namedLog() []string {
	name := regexp.MustCompile(`cyfr-(snapshot-read|restore-write)-[0-9a-f]{12}`)
	log := s.log()
	for i := range log {
		log[i] = name.ReplaceAllString(log[i], "NAME")
	}
	return log
}

// stackReads are the scenario's reads through the stack, in order, each
// read's container name as NAME.
func (s *updateScenario) stackReads() []string {
	var reads []string
	for _, line := range s.namedLog() {
		if strings.HasPrefix(line, "run ") && strings.Contains(line, " --name NAME ") {
			reads = append(reads, line)
		}
	}
	return reads
}

// archive is a tar stream of entries, each written as given, a file holding
// what storageFiles has by its name.
func archive(t *testing.T, entries ...*tar.Header) string {
	t.Helper()
	var buf bytes.Buffer
	tw := tar.NewWriter(&buf)
	for _, h := range entries {
		content := cmp.Or(storageFiles[h.Name], "bytes")
		if h.Typeflag == tar.TypeReg && h.Size == 0 {
			h.Size = int64(len(content))
		}
		if err := tw.WriteHeader(h); err != nil {
			t.Fatal(err)
		}
		if h.Typeflag == tar.TypeReg {
			tw.Write([]byte(content))
		}
	}
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.String()
}

// The stream comes from storage the server and its reagents write, so
// it is untrusted: a name that is absolute or climbs out, an entry under
// a link the stream holds, a hard link, and an entry in no directory the
// stream made before it each fail the snapshot, writing nothing outside
// the snapshot's folder; a device or a pipe is skipped and said.
func TestTheSnapshotRefusesAStreamThatLeavesItsFolder(t *testing.T) {
	root := &tar.Header{Name: storageAt + "/", Typeflag: tar.TypeDir, Mode: 0o755}
	for _, c := range []struct {
		name    string
		entries []*tar.Header
		says    string
	}{
		{"an absolute name", []*tar.Header{root, {Name: "/escaped", Typeflag: tar.TypeReg, Mode: 0o644}}, `holds "/escaped", which lies outside what it was asked for`},
		{"a name that climbs", []*tar.Header{root, {Name: "../escaped", Typeflag: tar.TypeReg, Mode: 0o644}}, `holds "../escaped", which lies outside what it was asked for`},
		{"a name outside the storage", []*tar.Header{root, {Name: storageAt + storageOut + "/escaped", Typeflag: tar.TypeReg, Mode: 0o644}}, "holds /escaped, which is no part of a snapshot"},
		{"an entry under a link", []*tar.Header{root, {Name: storageAt + "/out", Typeflag: tar.TypeSymlink, Linkname: "%s"}, {Name: storageAt + "/out/escaped", Typeflag: tar.TypeReg, Mode: 0o644}}, "holds /" + storageAt + "/out/escaped in no directory it holds before it"},
		{"an entry in no directory before it", []*tar.Header{root, {Name: storageAt + "/later/escaped", Typeflag: tar.TypeReg, Mode: 0o644}}, "holds /" + storageAt + "/later/escaped in no directory it holds before it"},
		{"a hard link", []*tar.Header{root, {Name: storageAt + "/hard", Typeflag: tar.TypeLink, Linkname: storageAt + "/x"}}, "holds /" + storageAt + "/hard as a hard link"},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.backupScaffold()
			outside := t.TempDir()
			for _, h := range c.entries {
				h.Linkname = strings.ReplaceAll(h.Linkname, "%s", outside)
			}
			s.answer("tar.out", archive(t, c.entries...))
			out, err := s.backup()
			if err == nil || !strings.Contains(err.Error(), c.says) || !strings.Contains(err.Error(), "The snapshot failed") {
				t.Fatalf("cyfr backup answered %v, want the snapshot failed, saying %q:\n%s", err, c.says, out)
			}
			if entries, _ := os.ReadDir(outside); len(entries) != 0 {
				t.Errorf("the stream wrote %v outside the snapshot", entries)
			}
			if _, err := os.Lstat(filepath.Join(s.project, "backups", "escaped")); !errors.Is(err, fs.ErrNotExist) {
				t.Errorf("the stream wrote beside the snapshot (%v)", err)
			}
		})
	}
	t.Run("a pipe", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.backupScaffold()
		entries := []*tar.Header{root, {Name: storageAt + "/pipe", Typeflag: tar.TypeFifo, Mode: 0o644}}
		for name := range storageFiles {
			entries = append(entries, &tar.Header{Name: name, Typeflag: tar.TypeReg, Mode: 0o600})
		}
		s.answer("tar.out", archive(t, entries...))
		out, err := s.backup()
		if err != nil || !strings.Contains(out, "Skipped /"+storageAt+"/pipe, neither a file, a directory nor a link.\n") {
			t.Fatalf("cyfr backup answered %v:\n%s", err, out)
		}
		if _, err := os.Lstat(filepath.Join(s.snapshotDir(), storagePart, "pipe")); !errors.Is(err, fs.ErrNotExist) {
			t.Errorf("the snapshot holds the pipe (%v)", err)
		}
	})
}

// A failed read through the stack, as with an image that is not on the
// machine (it never pulls), fails the snapshot and starts the stack again,
// naming what to run, and its container is ended and removed.
func TestAFailedStackReadNamesWhatToRun(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.backupScaffold()
	s.answer("tar.exit", "125")
	s.answer("tar.err", "docker: Error response from daemon: No such image: "+snapshotImage+".\n")
	out, err := s.backup()
	if err == nil || !strings.Contains(err.Error(), "a stack that never ran may lack the image: run 'cyfr up' or `"+composeSaid("pull "+readerService)+"` first") || !strings.Contains(err.Error(), "The stack was started again") {
		t.Fatalf("cyfr backup answered %v:\n%s", err, out)
	}
	s.removedTheStorageRead(t)
}

// removedTheStorageRead fails unless the storage's read, which did not
// finish, was ended and removed by its name after it.
func (s *updateScenario) removedTheStorageRead(t *testing.T) {
	t.Helper()
	log := s.log()
	name := regexp.MustCompile(`--name (cyfr-snapshot-read-[0-9a-f]{12})`)
	read, last := -1, ""
	for i, line := range log {
		if m := name.FindStringSubmatch(line); m != nil && (strings.Contains(line, "-T -") || strings.HasSuffix(line, " "+storageAt)) {
			read, last = i, m[1]
		}
	}
	if read < 0 || !slices.Contains(log[read+1:], "rm --force "+last) {
		t.Errorf("the storage's read %q was not ended and removed:\n%s", last, strings.Join(log, "\n"))
	}
}

// A read that streams nothing for the stall bound is ended, its container
// ended and removed, and the snapshot fails with the stack started again;
// the bound is on progress, not on the copy's whole time.
func TestAStalledStackReadIsEnded(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.backupScaffold()
	s.answer("tar.stall", "")
	saved, reads := standInAsRoot, 0
	t.Cleanup(func() { standInAsRoot = saved })
	standInAsRoot = func() func() {
		// The one that stalls comes third after the stop: names no restore writes
		// back are looked for once more, and the storage is listed.
		switch reads++; {
		case reads == readsBeforeStop+2:
			endsStalls(t, 300*time.Millisecond)
		case reads > readsBeforeStop+2:
			t.Error("a read that does its work comes after the bound for the one that stalls")
		}
		return func() {}
	}
	out, err := s.backup()
	if err == nil || !strings.Contains(err.Error(), "the stack's read of its storage made no progress for 300ms, so it was ended") || !strings.Contains(err.Error(), "The stack was started again") {
		t.Fatalf("cyfr backup answered %v:\n%s", err, out)
	}
	s.removedTheStorageRead(t)
}

// An interrupt during the read does not cut it short: the read runs to
// its end as every step from the stop on does, and the update then ends
// at the next boundary, starting the old stack again with the snapshot
// complete.
func TestAnInterruptLetsTheStackReadFinish(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.backupScaffold()
	ctx, interrupt := context.WithCancel(context.Background())
	defer interrupt()
	saved := standInAsRoot
	t.Cleanup(func() { standInAsRoot = saved })
	reads := 0
	standInAsRoot = func() func() {
		// The interrupt arrives during the snapshot's first read, after
		// those that place the database and the room's measure.
		if reads++; reads == readsBeforeStop+1 {
			interrupt()
		}
		return func() {}
	}
	out, err := s.run(ctx)
	if err == nil || !strings.Contains(err.Error(), "interrupted during the snapshot (complete at") {
		t.Fatalf("cyfr update answered %v:\n%s", err, out)
	}
	if _, err := readSnapshot(s.snapshotDir()); err != nil {
		t.Errorf("the snapshot is not whole: %v", err)
	}
	if slices.ContainsFunc(s.log(), func(l string) bool { return strings.HasPrefix(l, "rm --force cyfr-snapshot-read-") }) {
		t.Errorf("a read that finished was removed by hand:\n%s", strings.Join(s.log(), "\n"))
	}
}
