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
	"time"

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
	if err := os.Chdir(filepath.Join(volume, keptHome, "0a1b", "programs", "mcp_1")); err != nil {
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
		if err := unix.Mkfifo(filepath.Join(volume, keptHome, "0a1b", "programs", "mcp_1", "private.fifo"), 0o600); err != nil {
			t.Fatal(err)
		}
	})
	out, err := r.restore(false)
	logged := filepath.Join(filepath.Dir(r.dir), "restore-"+filepath.Base(r.dir)+".log")
	if err == nil || !strings.Contains(err.Error(), "the stack's write of the folders programs keep through its image "+readerImage+" failed (exit status 2); its programs' own lines are in "+logged) {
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
	// A second failed restore adds its lines to the same file.
	if _, err := r.restore(false); err == nil {
		t.Fatal("the second restore did not fail")
	}
	if n := strings.Count(read(t, logged), "== the stack's write of the folders programs keep"); n != 2 {
		t.Errorf("%s holds %d sections after two failed restores, want 2", logged, n)
	}
}

// The kept lines file is made new or is this account's own: a link
// another account placed at its name is not followed, and the lines are
// then said to be unkept, not written where it leads.
func TestTheKeptLinesFileFollowsNoLink(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
		volume := s.addLocus()
		keptFile(t, volume, signIn, "token-of-the-program")
		if err := unix.Mkfifo(filepath.Join(volume, keptHome, "0a1b", "programs", "mcp_1", "private.fifo"), 0o600); err != nil {
			t.Fatal(err)
		}
	})
	logged := filepath.Join(filepath.Dir(r.dir), "restore-"+filepath.Base(r.dir)+".log")
	elsewhere := filepath.Join(t.TempDir(), "elsewhere")
	if err := os.WriteFile(elsewhere, []byte("another's"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(elsewhere, logged); err != nil {
		t.Fatal(err)
	}
	out, err := r.restore(false)
	if err == nil || !strings.Contains(err.Error(), "its programs' own lines could not be kept") {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
	if got := read(t, elsewhere); got != "another's" {
		t.Errorf("the lines were written through the link: %q", got)
	}
}

// A snapshot's homes part that does not open is refused before anything stops,
// and writeHomes itself opens the file before emptying anything if permissions
// change after preflight.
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
	if err == nil || !strings.Contains(err.Error(), "its homes archive does not open") || !strings.Contains(err.Error(), "nothing was changed") {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
	r.nothingStopped()
	if got := read(t, filepath.Join(volume, filepath.FromSlash(signIn))); got != "signed in again since" {
		t.Errorf("the program's sign-in reads %q after the refused restore", got)
	}
	// Even if homes becomes unreadable after preflight, writeHomes opens it
	// before clearing the kept volume.
	direct := &restorer{
		updater: updater{ctx: t.Context(), config: &stackConfig{kept: &keptHomes{mount: composeMount{Type: "volume", Source: filepath.Base(volume)}}}},
		snap:    &snapshotFiles{dir: r.dir},
	}
	if err := direct.writeHomes(); err == nil {
		t.Fatal("writeHomes succeeded on unreadable homes part")
	}
	if got := read(t, filepath.Join(volume, filepath.FromSlash(signIn))); got != "signed in again since" {
		t.Errorf("writeHomes altered live kept folder to %q", got)
	}
}

// A kept bind whose folder this account cannot look for, its parent one it
// may not search, is no folder that is not there: the backup refuses
// before anything stops, and the folders are untouched.
func TestABackupRefusesAKeptBindItCannotLookFor(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root searches any folder")
	}
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.backupScaffold()
	parent := filepath.Join(t.TempDir(), "closed")
	kept := filepath.Join(parent, "kept")
	keptFile(t, kept, signIn, "token-of-the-program")
	s.addLocusBind(kept)
	if err := os.Chmod(parent, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(parent, 0o755) })
	out, err := s.backup()
	if err == nil || !strings.Contains(err.Error(), "cyfr backup cannot tell whether the folder "+kept+", which holds the folders programs keep, is there (") ||
		!strings.HasSuffix(err.Error(), "; nothing was stopped or changed") {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
	s.nothingStopped()
	os.Chmod(parent, 0o755)
	if got := read(t, filepath.Join(kept, filepath.FromSlash(signIn))); got != "token-of-the-program" {
		t.Errorf("the program's sign-in reads %q", got)
	}
}

// failingRestore is a restore scenario whose extraction fails (the
// stand-in writes no fifo back), so its lines are to be kept, and the
// kept lines file's name.
func failingRestore(t *testing.T) (*restoreScenario, string) {
	t.Helper()
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
		volume := s.addLocus()
		keptFile(t, volume, signIn, "token-of-the-program")
		if err := unix.Mkfifo(filepath.Join(volume, keptHome, "0a1b", "programs", "mcp_1", "private.fifo"), 0o600); err != nil {
			t.Fatal(err)
		}
	})
	return r, filepath.Join(filepath.Dir(r.dir), "restore-"+filepath.Base(r.dir)+".log")
}

// A fifo placed at the kept lines file's name never holds the restore: the
// open fails at once, with no reader, and the restore says its lines could
// not be kept.
func TestTheKeptLinesFileNeverWaitsOnAFifo(t *testing.T) {
	r, logged := failingRestore(t)
	if err := unix.Mkfifo(logged, 0o600); err != nil {
		t.Fatal(err)
	}
	type answer struct {
		out string
		err error
	}
	done := make(chan answer, 1)
	go func() {
		out, err := r.restore(false)
		done <- answer{out, err}
	}()
	select {
	case a := <-done:
		if a.err == nil || !strings.Contains(a.err.Error(), "its programs' own lines could not be kept") {
			t.Fatalf("restore answered %v\n%s", a.err, a.out)
		}
	case <-time.After(30 * time.Second):
		// The restore is left waiting on the fifo: open it to read, so it
		// ends with the test.
		if f, err := os.OpenFile(logged, os.O_RDONLY|unix.O_NONBLOCK, 0); err == nil {
			defer f.Close()
			<-done
		}
		t.Fatal("the restore waited 30 s on a fifo at the kept lines file's name")
	}
}

// A second name of another file of this account's, mode 0600, at the kept
// lines file's name is refused: the lines go into no file but its own.
func TestTheKeptLinesFileHasOneName(t *testing.T) {
	r, logged := failingRestore(t)
	other := filepath.Join(t.TempDir(), "other")
	if err := os.WriteFile(other, []byte("another file"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(other, logged); err != nil {
		t.Fatal(err)
	}
	out, err := r.restore(false)
	if err == nil || !strings.Contains(err.Error(), "its programs' own lines could not be kept") {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
	if got := read(t, other); got != "another file" {
		t.Errorf("the lines were written into another file by its second name: %q", got)
	}
}
