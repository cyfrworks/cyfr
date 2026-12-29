// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package mounttest gives a test mounts of its own: tests of what is done where
// something is mounted run with real ones, under the profile every Locus
// container has.
package mounttest

import (
	"os"
	"os/exec"
	"strings"
	"syscall"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/stage"
)

const inside = "CYFR_MOUNT_TEST"

// Own runs the calling test again as root in a user and mount namespace of its
// own, its temporary folders where the Locus profile lets a space mount, and
// answers true there: its caller goes on only then. It takes root, as keeper-ci's
// real-kernel step has; any failure there is the caller's.
func Own(t *testing.T) bool {
	t.Helper()
	if os.Getenv(inside) == t.Name() {
		if err := unix.Mount("", "/", "", unix.MS_REC|unix.MS_PRIVATE, ""); err != nil {
			t.Fatal(err)
		}
		if err := unix.Mount("space", stage.Root, "tmpfs", unix.MS_NOSUID|unix.MS_NODEV, "mode=0755,size=64m"); err != nil {
			t.Fatal(err)
		}
		t.Setenv("TMPDIR", stage.Root)
		return true
	}
	if os.Getuid() != 0 {
		t.Skip("mounting over a folder needs root")
	}
	if err := os.MkdirAll(stage.Root, 0o755); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(os.Args[0], "-test.run=^"+t.Name()+"$", "-test.count=1", "-test.v")
	cmd.Env = append(os.Environ(), inside+"="+t.Name())
	cmd.SysProcAttr = &syscall.SysProcAttr{
		Cloneflags:  syscall.CLONE_NEWUSER | syscall.CLONE_NEWNS,
		UidMappings: []syscall.SysProcIDMap{{ContainerID: 0, HostID: 0, Size: 1}},
		GidMappings: []syscall.SysProcIDMap{{ContainerID: 0, HostID: 0, Size: 1}},
	}
	out, err := cmd.CombinedOutput()
	if err != nil || !strings.Contains(string(out), "--- PASS: "+t.Name()+" ") {
		t.Fatalf("with mounts of its own (%v):\n%s", err, out)
	}
	return false
}

// Over mounts source, a file or a folder of the test's, over target.
func Over(t *testing.T, source, target string) {
	t.Helper()
	// Recursive: the profile lets a space make no plain one.
	mounted(t, target, unix.Mount(source, target, "", unix.MS_BIND|unix.MS_REC, ""))
}

// Another mounts a filesystem of its own at target.
func Another(t *testing.T, target string) {
	t.Helper()
	mounted(t, target, unix.Mount("another", target, "tmpfs", unix.MS_NOSUID|unix.MS_NODEV, "size=16m"))
}

func mounted(t *testing.T, target string, err error) {
	t.Helper()
	if err != nil {
		t.Fatalf("mounting over %s: %v", target, err)
	}
	t.Cleanup(func() { _ = unix.Unmount(target, unix.MNT_DETACH) })
}
