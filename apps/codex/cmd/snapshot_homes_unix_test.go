// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !windows

package cmd

import (
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

// A socket in a person's folder is left out of the snapshot, said as a
// count; tar's line for it, which names it, reaches no output.
func TestASocketIsLeftOutAsACountAndItsNameIsNotSaid(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.backupScaffold()
	volume := s.addLocus()
	keptFile(t, volume, signIn, "token-of-the-program")
	// A socket by its relative name, since a temporary folder's path can
	// pass a socket address's bound (104 bytes on macOS), and kept open, so
	// it stays there.
	here, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Chdir(filepath.Join(volume, "0a1b", "programs", "mcp_1")); err != nil {
		t.Fatal(err)
	}
	listener, err := net.Listen("unix", "agent.sock")
	if cerr := os.Chdir(here); cerr != nil {
		t.Fatal(cerr)
	}
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })
	out, err := s.backup()
	if err != nil {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
	if !strings.Contains(out, "Left out 1 socket of the folders programs keep, which no snapshot holds.") || strings.Contains(out, "agent.sock") || strings.Contains(out, "0a1b") {
		t.Errorf("the backup said\n%s", out)
	}
}

// An extraction that fails says so in the command's own words and names
// the one file, mode 0600, beside the snapshot, that holds tar's own
// lines; no name from inside a person's folder reaches the output.
func TestAFailedExtractionKeepsItsLinesInAFileBesideTheSnapshot(t *testing.T) {
	var volume string
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
		volume = s.addLocus()
		keptFile(t, volume, signIn, "token-of-the-program")
		// The stand-in's extraction writes no fifo back, and says so with
		// its name, as GNU tar names what it cannot write.
		if err := unix.Mkfifo(filepath.Join(volume, "0a1b", "programs", "mcp_1", "private.fifo"), 0o600); err != nil {
			t.Fatal(err)
		}
	})
	out, err := r.restore(false)
	logged := filepath.Join(filepath.Dir(r.dir), "restore-"+filepath.Base(r.dir)+".log")
	if err == nil || !strings.Contains(err.Error(), "the stack's write of the folders programs keep through its image "+stackImage+" failed (exit status 2); its programs' own lines are in "+logged) {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
	if strings.Contains(out+err.Error(), "private.fifo") || strings.Contains(out+err.Error(), "0a1b") {
		t.Errorf("the restore said a name from a person's folder:\n%v\n%s", err, out)
	}
	if !strings.Contains(read(t, logged), "private.fifo") {
		t.Errorf("%s does not hold tar's own lines: %q", logged, read(t, logged))
	}
	if info, err := os.Stat(logged); err != nil || info.Mode().Perm() != 0o600 {
		t.Errorf("%s is %v (%v), want mode 0600", logged, info, err)
	}
	if _, err := readSnapshot(r.dir); err != nil {
		t.Errorf("the snapshot no longer reads after the failed restore: %v", err)
	}
}

// A snapshot's part that does not open empties nothing: the volume is as
// it was when the restore fails.
func TestAHomesPartThatDoesNotOpenLeavesTheFoldersAsTheyAre(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root opens any file")
	}
	var volume string
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
		volume = s.addLocus()
		keptFile(t, volume, signIn, "token-of-the-program")
	})
	keptFile(t, volume, signIn, "signed in again since")
	part := filepath.Join(r.dir, "homes")
	if err := os.Chmod(part, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(part, 0o600) })
	out, err := r.restore(false)
	if err == nil || !strings.Contains(err.Error(), "Putting the snapshot back failed") {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
	if got := read(t, filepath.Join(volume, filepath.FromSlash(signIn))); got != "signed in again since" {
		t.Errorf("the program's sign-in reads %q after the failed restore", got)
	}
}
